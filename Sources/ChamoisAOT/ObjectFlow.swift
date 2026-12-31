import CChamoisABI
import ChamoisCore

/// Which objects the values of a module probably are: a flow analysis of all functions of the module, without types.
///
/// The analysis follows closures, prototypes, the objects of constructors, arrays, and captured variables through
/// registers, parameters, results, properties, and globals until nothing changes. The results are only guesses: other
/// code can store other values. Each use must check the value at run time.
// @ref LLP 0004#call-trees -- the classes, fields, and methods for which call trees make code
final class ObjectFlow {
    /// One thing that a value can be.
    struct Item: Hashable, Comparable {
        enum Kind: UInt64 {
            /// The closure of a function (`a` = function).
            case function = 1
            /// The object that a function has as its `prototype` when nobody replaced it (`a` = function).
            case prototype
            /// An object that `new` made with a function (`a` = function).
            case instance
            /// An object, an array, or a variable cell that one instruction makes (`a` = function, `b` = pc).
            case object, array, cell
            /// A string constant (`a` = name) and a global that the module does not define (`a` = name).
            case string, builtin
            /// A number that is probably an integer, and a number that is probably not.
            case integer, fraction
        }

        let bits: UInt64

        init(_ kind: Kind, _ a: Int, _ b: Int = 0) {
            bits = kind.rawValue << 56 | UInt64(a) << 24 | UInt64(b & 0xff_ffff)
        }

        var kind: Kind { Kind(rawValue: bits >> 56)! }
        var a: Int { Int(bits >> 24 & 0xffff_ffff) }

        static func < (l: Item, r: Item) -> Bool { l.bits < r.bits }
    }

    /// The index of a set of items. 0 is the empty set: nothing is known.
    typealias SetID = Int32

    /// The sets of a number.
    private(set) var integer: SetID = 0
    private(set) var fraction: SetID = 0

    /// A place that keeps values between instructions.
    private struct Place: Hashable {
        enum Kind: UInt8 { case global, field, parent, upvalue, parameter, this, result, content }
        let kind: Kind
        let a: UInt64
        let b: Int
    }

    static let maxItems = 8

    private let module: BytecodeModule
    private let closureTargets: ClosureTargets
    private var insts: [[DecodedInst]?]
    private var labels: [Set<Int>?]

    private var sets: [[Item]] = [[]]
    private var setIds: [[Item]: SetID] = [[]: 0]
    private var unions: [UInt64: SetID] = [:]
    private var places: [Place: SetID] = [:]
    private var changed = false

    private var names: [String: Int] = [:]
    private var atomNames: [Int] = []
    private var stringNames: [Int] = []

    private let nameOfPrototype: Int
    private let nameOfConstructor: Int

    init(_ module: BytecodeModule, closureTargets: ClosureTargets) {
        self.module = module
        self.closureTargets = closureTargets
        insts = Array(repeating: nil, count: module.functions.count)
        labels = Array(repeating: nil, count: module.functions.count)
        var names: [String: Int] = [:]
        func name(_ s: String) -> Int {
            if let id = names[s] { return id }
            names[s] = names.count
            return names.count - 1
        }
        atomNames = module.atoms.map(name)
        stringNames = module.strings.map(name)
        nameOfPrototype = name("prototype")
        nameOfConstructor = name("constructor")
        self.names = names
        integer = set(Item(.integer, 0))
        fraction = set(Item(.fraction, 0))
    }

    /// The instructions of a function without the changes of `joinMethodTailCalls` in the instructions that it keeps.
    func instructions(_ fnId: Int) -> [DecodedInst] {
        if let known = insts[fnId] { return known }
        let decoded = decodeInstructions(module.functions[fnId].code)
        insts[fnId] = decoded
        return decoded
    }

    private func labelPcs(_ fnId: Int) -> Set<Int> {
        if let known = labels[fnId] { return known }
        var result: Set<Int> = []
        for ins in instructions(fnId) {
            switch ins.op {
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue):
                result.insert(ins.pc + ins.len + ins.sbx)
            default:
                result.formUnion(ins.switchTargets)
            }
        }
        labels[fnId] = result
        return result
    }

    // MARK: - Names

    func name(ofAtom atom: UInt32) -> Int { Int(atom) < atomNames.count ? atomNames[Int(atom)] : -1 }
    func name(_ text: String) -> Int? { names[text] }

    /// The first atom of the module with this name.
    private(set) lazy var atoms: [Int: Int] = Dictionary(atomNames.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
    /// The global variables, functions, and classes that the module declares or writes.
    private(set) var definedGlobals: Set<Int> = []

    // MARK: - Sets

    func items(_ id: SetID) -> [Item] { sets[Int(id)] }

    func set(_ items: [Item]) -> SetID {
        guard !items.isEmpty, items.count <= Self.maxItems else { return 0 }
        let sorted = items.sorted()
        if let id = setIds[sorted] { return id }
        let id = SetID(sets.count)
        sets.append(sorted)
        setIds[sorted] = id
        return id
    }

    private func set(_ item: Item) -> SetID { set([item]) }

    /// The union, or the first set when the union has too many items. So a set never gets smaller.
    func union(_ a: SetID, _ b: SetID) -> SetID {
        if a == b || b == 0 { return a }
        if a == 0 { return b }
        let key = UInt64(UInt32(bitPattern: a)) << 32 | UInt64(UInt32(bitPattern: b))
        if let known = unions[key] { return known }
        var items = sets[Int(a)]
        for item in sets[Int(b)] where !items.contains(item) { items.append(item) }
        let result = items.count > Self.maxItems ? a : set(items)
        unions[key] = result
        return result
    }

    // MARK: - Places

    private func get(_ kind: Place.Kind, _ a: UInt64, _ b: Int = 0) -> SetID { places[Place(kind: kind, a: a, b: b)] ?? 0 }

    private func add(_ kind: Place.Kind, _ a: UInt64, _ b: Int, _ value: SetID) {
        guard value != 0 else { return }
        let place = Place(kind: kind, a: a, b: b)
        let old = places[place] ?? 0
        let new = union(old, value)
        if new != old {
            places[place] = new
            changed = true
        }
    }

    func global(_ name: Int) -> SetID { get(.global, UInt64(name)) }
    func parameter(_ fnId: Int, _ index: Int) -> SetID { get(.parameter, UInt64(fnId), index) }
    func this(_ fnId: Int) -> SetID { get(.this, UInt64(fnId)) }
    func result(_ fnId: Int) -> SetID { get(.result, UInt64(fnId)) }
    func upvalue(_ fnId: Int, _ index: Int) -> SetID { get(.upvalue, UInt64(fnId), index) }

    /// The values in the variables, the elements, or the property `name` of the items.
    func contents(_ id: SetID) -> SetID {
        var result: SetID = 0
        for item in items(id) where item.kind == .cell || item.kind == .array { result = union(result, get(.content, item.bits)) }
        return result
    }

    /// The objects that the instances of a class or an object have as their prototype.
    private func prototypes(of item: Item) -> SetID {
        switch item.kind {
        case .instance: return prototypeProperty(item.a)
        case .prototype, .object, .function: return get(.parent, item.bits)
        default: return 0
        }
    }

    private func prototypeProperty(_ fnId: Int) -> SetID {
        let replaced = get(.field, Item(.function, fnId).bits, nameOfPrototype)
        return replaced != 0 ? replaced : set(Item(.prototype, fnId))
    }

    /// The property `name` of an object: its own property, or else the property of its prototypes.
    func property(of item: Item, _ name: Int) -> SetID {
        if item.kind == .function && name == nameOfPrototype { return prototypeProperty(item.a) }
        var result = get(.field, item.bits, name)
        if result != 0 { return result }
        var level = prototypes(of: item), depth = 0
        while level != 0 && depth < 16 {
            var next: SetID = 0
            for proto in items(level) {
                result = union(result, get(.field, proto.bits, name))
                next = union(next, prototypes(of: proto))
            }
            if result != 0 { return result }
            level = next
            depth += 1
        }
        return 0
    }

    /// The property that an object has itself.
    func ownProperty(of item: Item, _ name: Int) -> SetID { get(.field, item.bits, name) }

    func property(_ id: SetID, _ name: Int) -> SetID {
        var result: SetID = 0
        for item in items(id) { result = union(result, property(of: item, name)) }
        return result
    }

    // MARK: - The analysis

    /// Runs the analysis. Returns false for a module that is too large for it.
    func run() -> Bool {
        let words = module.functions.reduce(0) { $0 + $1.code.count }
        guard words <= 2_000_000 else { return false }
        for _ in 0..<8 {
            changed = false
            for id in module.functions.indices where module.functions[id].lazyDesc == nil { walk(id) { _, _ in } }
            if !changed { break }
        }
        countConstructors()
        return true
    }

    /// The classes with one `new` in the module, which is not in a loop: often all their objects are the same one.
    private(set) var singletons: Set<Int> = []
    /// All functions that `new` calls, in the order of their ids.
    private(set) var classes: [Int] = []

    private func countConstructors() {
        // For each function: the functions that call it or make objects with it, and if that is in a loop.
        var callers: [Int: [(caller: Int, isInLoop: Bool)]] = [:], constructors: [Int: [(caller: Int, isInLoop: Bool)]] = [:]
        for id in module.functions.indices where module.functions[id].lazyDesc == nil {
            let loops = instructions(id).filter(Self.isBackwardJump).map { ($0.pc + $0.len + $0.sbx)...$0.pc }
            walk(id) { ins, regs in
                let isInLoop = loops.contains { $0.contains(ins.pc) }
                switch ins.op {
                case UInt32(CH_OP_CONSTRUCT.rawValue):
                    for item in items(regs[ins.b]) where item.kind == .function { constructors[item.a, default: []].append((id, isInLoop)) }
                case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                    for item in items(regs[ins.b]) where item.kind == .function { callers[item.a, default: []].append((id, isInLoop)) }
                case UInt32(CH_OP_CALL_METHOD.rawValue):
                    for item in items(property(regs[ins.b], name(ofAtom: ins.extAtom))) where item.kind == .function {
                        callers[item.a, default: []].append((id, isInLoop))
                    }
                default:
                    break
                }
            }
        }
        // How often a function runs: 1 for one time (or when no caller is known), 2 for more.
        var runs: [Int: Int] = [:]
        func count(_ sites: [(caller: Int, isInLoop: Bool)]) -> Int { sites.reduce(0) { min(2, $0 + ($1.isInLoop ? 2 : runCount($1.caller))) } }
        func runCount(_ id: Int) -> Int {
            if let known = runs[id] { return known }
            runs[id] = 2 // A recursive function.
            let result = callers[id].map(count) ?? 1
            runs[id] = result
            return result
        }
        classes = constructors.keys.sorted()
        singletons = Set(classes.filter { count(constructors[$0]!) == 1 })
    }

    private static func isBackwardJump(_ ins: DecodedInst) -> Bool {
        ins.sbx < 0 && (ins.op == UInt32(CH_OP_JMP.rawValue) || ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue))
    }

    /// Follows the values through the registers of a function. `visit` gets each instruction with the values before it.
    func walk(_ fnId: Int, visit: (DecodedInst, [SetID]) -> Void) {
        let fn = module.functions[fnId]
        let insts = instructions(fnId), labels = labelPcs(fnId)
        let nregs = Int(fn.numRegs)
        var regs = [SetID](repeating: 0, count: nregs)
        for p in 0..<min(Int(fn.numParams), nregs) { regs[p] = parameter(fnId, p) }
        var states: [Int: [SetID]] = [:]
        var isReachable = true

        func flow(to pc: Int) {
            if var state = states[pc] {
                for r in 0..<nregs where state[r] != regs[r] { state[r] = union(state[r], regs[r]) }
                states[pc] = state
            } else {
                states[pc] = regs
            }
        }

        // The values at the start of a loop come from the end of the loop too, so loops need a second pass.
        let passes = insts.contains(where: Self.isBackwardJump) ? 2 : 1
        for pass in 1...passes {
            let isLast = pass == passes
            isReachable = true
            for r in 0..<nregs { regs[r] = r < Int(fn.numParams) ? parameter(fnId, r) : 0 }
            for ins in insts {
                if labels.contains(ins.pc) {
                    if isReachable { flow(to: ins.pc) }
                    if let state = states[ins.pc] {
                        regs = state
                        isReachable = true
                    } else {
                        for r in 0..<nregs { regs[r] = 0 }
                    }
                }
                if isLast { visit(ins, regs) }
                switch ins.op {
                case UInt32(CH_OP_JMP.rawValue):
                    flow(to: ins.pc + ins.len + ins.sbx)
                    isReachable = false
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_ENTER_TRY.rawValue):
                    flow(to: ins.pc + ins.len + ins.sbx)
                case UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
                    for target in ins.switchTargets { flow(to: target) }
                    isReachable = false
                case UInt32(CH_OP_RET.rawValue):
                    add(.result, UInt64(fnId), 0, regs[ins.a])
                    isReachable = false
                case UInt32(CH_OP_THROW.rawValue):
                    isReachable = false
                default:
                    step(ins, in: fnId, &regs)
                }
            }
        }
    }

    private func step(_ ins: DecodedInst, in fnId: Int, _ regs: inout [SetID]) {
        let fn = module.functions[fnId]
        switch ins.op {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue):
            break
        case UInt32(CH_OP_MOVE.rawValue):
            regs[ins.a] = regs[ins.b]
        case UInt32(CH_OP_SUPER_INIT.rawValue):
            regs[ins.a] = this(fnId)
        case UInt32(CH_OP_LOAD_STR.rawValue):
            regs[ins.a] = ins.bx < stringNames.count ? set(Item(.string, stringNames[ins.bx])) : 0
        case UInt32(CH_OP_NEW_CLOSURE.rawValue):
            let target = closureTargets.id(fn, ins.bx)
            regs[ins.a] = target < module.functions.count ? set(Item(.function, target)) : 0
        case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
            for item in items(regs[ins.a]) where item.kind == .function { add(.upvalue, UInt64(item.a), ins.b, regs[ins.c]) }
        case UInt32(CH_OP_GET_UPVAL.rawValue):
            regs[ins.a] = upvalue(fnId, ins.b)
        case UInt32(CH_OP_NEW_CELL.rawValue):
            let cell = Item(.cell, fnId, ins.pc)
            add(.content, cell.bits, 0, regs[ins.b])
            regs[ins.a] = set(cell)
        case UInt32(CH_OP_LOAD_CELL.rawValue):
            regs[ins.a] = contents(regs[ins.b])
        case UInt32(CH_OP_STORE_CELL.rawValue):
            for item in items(regs[ins.a]) where item.kind == .cell { add(.content, item.bits, 0, regs[ins.b]) }
        case UInt32(CH_OP_GET_GLOBAL.rawValue):
            let name = name(ofAtom: ins.extAtom)
            let known = global(name)
            regs[ins.a] = known != 0 ? known : set(Item(.builtin, name))
        case UInt32(CH_OP_SET_GLOBAL.rawValue):
            definedGlobals.insert(name(ofAtom: ins.extAtom))
            add(.global, UInt64(name(ofAtom: ins.extAtom)), 0, regs[ins.a])
        case UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
            regs[ins.a] = set(Item(.object, fnId, ins.pc))
        case UInt32(CH_OP_NEW_ARRAY.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue):
            regs[ins.a] = set(Item(.array, fnId, ins.pc))
        case UInt32(CH_OP_ARRAY_PUSH.rawValue):
            for item in items(regs[ins.a]) where item.kind == .array { add(.content, item.bits, 0, regs[ins.b]) }
        case UInt32(CH_OP_GET_ELEM.rawValue):
            regs[ins.a] = contents(set(items(regs[ins.b]).filter { $0.kind == .array }))
        case UInt32(CH_OP_SET_ELEM.rawValue):
            for item in items(regs[ins.a]) where item.kind == .array { add(.content, item.bits, 0, regs[ins.c]) }
        case UInt32(CH_OP_GET_PROP.rawValue):
            regs[ins.a] = property(regs[ins.b], name(ofAtom: ins.extAtom))
        case UInt32(CH_OP_SET_PROP.rawValue):
            let name = name(ofAtom: ins.extAtom)
            for item in items(regs[ins.a]) { setProperty(item, name, regs[ins.b]) }
        case UInt32(CH_OP_LOAD_THIS.rawValue):
            regs[ins.a] = ins.b <= 1 ? this(fnId) : ins.b == 2 ? set(Item(.function, fnId)) : 0
        case UInt32(CH_OP_CONSTRUCT.rawValue):
            var made: SetID = 0
            let args = arguments(ins.b + 1, ins.c, regs)
            for item in items(regs[ins.b]) {
                if item.kind == .function {
                    let instance = set(Item(.instance, item.a))
                    add(.this, UInt64(item.a), 0, instance)
                    pass(args, to: item.a)
                    made = union(made, instance)
                } else if item.kind == .builtin && item.a == names["Array"] {
                    let array = Item(.array, fnId, ins.pc)
                    if args.count > 1 { for arg in args { add(.content, array.bits, 0, arg) } }
                    made = union(made, set(array))
                }
            }
            regs[ins.a] = made
        case UInt32(CH_OP_CALL.rawValue):
            regs[ins.a] = call(regs[ins.b], this: 0, arguments(ins.b + 1, ins.c, regs), at: ins, in: fnId)
        case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
            regs[ins.a] = call(regs[ins.b], this: regs[ins.b + 1], arguments(ins.b + 2, ins.c, regs), at: ins, in: fnId)
        case UInt32(CH_OP_CALL_METHOD.rawValue):
            regs[ins.a] = callMethod(ins, regs, in: fnId)
        case UInt32(CH_OP_SET_PROTO.rawValue):
            for item in items(regs[ins.a]) { add(.parent, item.bits, 0, regs[ins.b]) }
        case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
            regs[ins.a] = number(regs[ins.a], regs[ins.a])
            if ins.c == Int(CH_UPDATE_KEEP_OLD) { regs[ins.b] = regs[ins.a] }
        case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
             UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_SHL.rawValue),
             UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue):
            regs[ins.a] = integer
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            let d = ins.bx < fn.consts.count ? fn.consts[ins.bx] : 0
            regs[ins.a] = Int32(exactly: d) != nil ? integer : fraction
        case UInt32(CH_OP_DIV.rawValue):
            regs[ins.a] = fraction
        case UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_MOD.rawValue):
            regs[ins.a] = number(regs[ins.b], regs[ins.c])
        case UInt32(CH_OP_NEG.rawValue):
            regs[ins.a] = number(regs[ins.b], regs[ins.b])
        case UInt32(CH_OP_ADD.rawValue):
            // The sum can also be a string.
            let isNumber = { (id: SetID) in id == self.integer || id == self.fraction }
            regs[ins.a] = isNumber(regs[ins.b]) && isNumber(regs[ins.c]) ? number(regs[ins.b], regs[ins.c]) : 0
        default:
            // All other instructions give a value that is not an object of the module.
            regs[ins.a] = 0
        }
    }

    /// The result of an operation with two numbers.
    private func number(_ a: SetID, _ b: SetID) -> SetID {
        let isFraction = [a, b].contains { items($0).contains { $0.kind == .fraction } }
        return isFraction ? fraction : integer
    }

    private func arguments(_ first: Int, _ count: Int, _ regs: [SetID]) -> [SetID] {
        first + count <= regs.count ? Array(regs[first..<(first + count)]) : []
    }

    private func setProperty(_ item: Item, _ name: Int, _ value: SetID) {
        switch item.kind {
        case .function, .prototype, .instance, .object:
            // The class of `constructor` is known, and the property is often written by hand.
            if name != nameOfConstructor { add(.field, item.bits, name, value) }
        default:
            break
        }
    }

    private func pass(_ args: [SetID], to fnId: Int) {
        for (i, arg) in args.prefix(Int(module.functions[fnId].numParams)).enumerated() {
            add(.parameter, UInt64(fnId), i, arg)
        }
    }

    private func call(_ callee: SetID, this: SetID, _ args: [SetID], at ins: DecodedInst, in fnId: Int) -> SetID {
        var result: SetID = 0
        for item in items(callee) {
            if item.kind == .function {
                pass(args, to: item.a)
                add(.this, UInt64(item.a), 0, this)
                result = union(result, self.result(item.a))
            } else if item.kind == .builtin {
                result = union(result, callBuiltin(item.a, args, in: fnId))
            }
        }
        return result
    }

    /// The functions that compiled code calls for declarations and classes.
    private func callBuiltin(_ name: Int, _ args: [SetID], in fnId: Int) -> SetID {
        func text(_ i: Int) -> Int? {
            guard i < args.count else { return nil }
            let known = items(args[i])
            return known.count == 1 && known[0].kind == .string ? known[0].a : nil
        }
        if name == names["__ch_decl_lex"] || name == names["__ch_decl_func"] {
            if let variable = text(0), args.count > 1 {
                definedGlobals.insert(variable)
                add(.global, UInt64(variable), 0, args[1])
            }
        } else if name == names["__ch_def_method"] {
            if let method = text(1), args.count > 2 {
                for item in items(args[0]) { setProperty(item, method, args[2]) }
            }
        } else if name == names["__ch_class_extends"], args.count >= 3 {
            for item in items(args[1]) { add(.parent, item.bits, 0, property(args[2], nameOfPrototype)) }
            for item in items(args[0]) where item.kind == .function { add(.parent, item.bits, 0, args[2]) }
        } else if name == names["__ch_get_super_ctor"], let first = args.first {
            return items(first).reduce(0) { union($0, get(.parent, $1.bits)) }
        } else if name == names["__ch_construct_args"], args.count >= 2 {
            // `super(...)`: the base constructor, `new.target`, and the arguments.
            for item in items(args[0]) where item.kind == .function {
                pass(Array(args.dropFirst(2)), to: item.a)
                add(.this, UInt64(item.a), 0, this(fnId))
            }
            return this(fnId)
        } else if name == names["__ch_bind_this_cell"], args.count == 2 {
            for item in items(args[0]) where item.kind == .cell { add(.content, item.bits, 0, args[1]) }
            return args[1]
        } else if name == names["__ch_peek_this_cell"], let cell = args.first {
            return contents(cell)
        } else if name == names["__ch_super_get"], let method = text(2) {
            // `super.name`: the search starts at the prototype of the object that has the method.
            return items(args[0]).reduce(0) { union($0, property(prototypes(of: $1), method)) }
        }
        return 0
    }

    private func callMethod(_ ins: DecodedInst, _ regs: [SetID], in fnId: Int) -> SetID {
        let name = name(ofAtom: ins.extAtom)
        let args = arguments(ins.b + 1, ins.c, regs)
        var result: SetID = 0
        for receiver in items(regs[ins.b]) {
            let methods = property(of: receiver, name)
            for method in items(methods) where method.kind == .function {
                pass(args, to: method.a)
                add(.this, UInt64(method.a), 0, set(receiver))
                result = union(result, self.result(method.a))
            }
            if methods != 0 { continue }
            switch receiver.kind {
            case .function where name == names["call"]:
                let callee = set(receiver)
                result = union(result, call(callee, this: args.first ?? 0, Array(args.dropFirst()), at: ins, in: fnId))
            case .function where name == names["apply"]:
                // The arguments are often `arguments` of this function.
                let own = (0..<Int(module.functions[fnId].numParams)).map { parameter(fnId, $0) }
                result = union(result, call(set(receiver), this: args.first ?? 0, own, at: ins, in: fnId))
            case .function where name == names["bind"]:
                result = union(result, set(receiver))
            case .builtin where receiver.a == names["Object"] && name == names["create"]:
                let object = Item(.object, fnId, ins.pc)
                if let parent = args.first { add(.parent, object.bits, 0, parent) }
                result = union(result, set(object))
            case .builtin where receiver.a == names["Object"] && name == names["setPrototypeOf"]:
                if args.count >= 2 { for item in items(args[0]) { add(.parent, item.bits, 0, args[1]) } }
                result = union(result, args.first ?? 0)
            case .array:
                if name == names["push"] || name == names["unshift"] {
                    for arg in args { add(.content, receiver.bits, 0, arg) }
                } else if name == names["pop"] || name == names["shift"] || name == names["find"] || name == names["at"] {
                    result = union(result, get(.content, receiver.bits))
                } else if name == names["slice"] || name == names["filter"] || name == names["concat"] || name == names["reverse"] || name == names["sort"] {
                    result = union(result, set(receiver))
                }
                if name == names["forEach"] || name == names["map"] || name == names["filter"] || name == names["some"] ||
                    name == names["every"] || name == names["find"] {
                    for callback in args.first.map(items) ?? [] where callback.kind == .function {
                        pass([get(.content, receiver.bits)], to: callback.a)
                    }
                }
            default:
                break
            }
        }
        return result
    }

    /// The functions that are the value of a property with this name in some object.
    func functionsByPropertyName() -> [Int: Set<Int>] {
        var result: [Int: Set<Int>] = [:]
        for (place, value) in places where place.kind == .field {
            for item in items(value) where item.kind == .function { result[place.b, default: []].insert(item.a) }
        }
        return result
    }

    // MARK: - Fields in the order of their slots

    private var orders: [Int: [Int]] = [:]

    /// The names of the properties that `new` gives an object of the class, in the order in which the constructor adds
    /// them. This is also the order of their slots.
    func fields(ofClass fnId: Int) -> [Int] {
        if let known = orders[fnId] { return known }
        var order: [Int] = []
        addFields(of: fnId, instance: Item(.instance, fnId), depth: 0, to: &order)
        orders[fnId] = order
        return order
    }

    private func addFields(of fnId: Int, instance: Item, depth: Int, to order: inout [Int]) {
        guard depth < 8, module.functions[fnId].lazyDesc == nil else { return }
        // The registers with `this`. The sets of the analysis are not enough: a parameter can have the same class.
        var own: Set<Int> = [], ownCells: Set<Item> = []
        walk(fnId) { ins, regs in
            func isThis(_ r: Int) -> Bool { own.contains(r) }
            func addCallees(_ callees: SetID) {
                for item in items(callees) where item.kind == .function {
                    addFields(of: item.a, instance: instance, depth: depth + 1, to: &order)
                    break
                }
            }
            switch ins.op {
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if ins.b <= 1 { own.insert(ins.a) } else { own.remove(ins.a) }
            case UInt32(CH_OP_SUPER_INIT.rawValue):
                own.insert(ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                if own.contains(ins.b) { own.insert(ins.a) } else { own.remove(ins.a) }
            case UInt32(CH_OP_SET_PROP.rawValue):
                let name = name(ofAtom: ins.extAtom)
                if isThis(ins.a) && !order.contains(name) { order.append(name) }
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                let name = name(ofAtom: ins.extAtom)
                if isThis(ins.b) {
                    addCallees(property(of: instance, name))
                } else if (name == names["call"] || name == names["apply"]) && ins.c > 0 && isThis(ins.b + 1) {
                    addCallees(regs[ins.b])
                }
                own.remove(ins.a)
            case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                if isThis(ins.b + 1) { addCallees(regs[ins.b]) }
                own.remove(ins.a)
            case UInt32(CH_OP_CALL.rawValue):
                own.remove(ins.a)
                let callee = items(regs[ins.b])
                guard callee.count == 1, callee[0].kind == .builtin, ins.c >= 1 else { break }
                if callee[0].a == names["__ch_construct_args"] {
                    addCallees(regs[ins.b + 1])
                    own.insert(ins.a)
                } else if callee[0].a == names["__ch_bind_this_cell"] {
                    ownCells.formUnion(items(regs[ins.b + 1]))
                    own.insert(ins.a)
                }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                if items(regs[ins.b]).contains(where: ownCells.contains) { own.insert(ins.a) } else { own.remove(ins.a) }
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue),
                 UInt32(CH_OP_SET_CL_UPVAL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
                 UInt32(CH_OP_SET_PROTO.rawValue), UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue),
                 UInt32(CH_OP_SWITCH_STR.rawValue):
                break
            default:
                own.remove(ins.a)
            }
        }
    }
}
