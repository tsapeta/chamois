import CChamoisABI
import ChamoisCore

/// Makes the C code of one call tree: a loop of a function together with the functions that it calls.
///
/// The builder follows the instructions of the loop one time, in their order, and writes C code for them. It goes into
/// the methods that the loop calls. Each register has a `TreeValue`, and `TreeFacts` has what is known at this point:
/// so a second check of the same object, or a second read of the same property, needs no code. Where two ways meet, a
/// value that is different on the two ways gets a C variable, and only the facts of both ways stay.
///
/// A check that fails goes to an exit. An exit has the values of all registers of all functions at a `Checkpoint`: the
/// last point without an effect after it. The interpreter and the general code then do the instructions after the
/// checkpoint again.
// @ref LLP 0004#exits-of-call-trees -- a checkpoint ends at each store, and nothing between them has an effect
final class CallTreeBuilder {
    // MARK: - Types

    /// A piece of C code with one start and one end.
    private final class Block {
        let id: Int
        var text = ""
        var facts: TreeFacts
        var checkpoint: Checkpoint?

        init(id: Int, facts: TreeFacts, checkpoint: Checkpoint?) {
            self.id = id
            self.facts = facts
            self.checkpoint = checkpoint
        }
    }

    private final class Checkpoint {
        struct Frame {
            let function: Int
            let pc: Int
            let dst: Int
            let argc: Int
            let this: TreeValue?
            let closure: Closure
            let registers: [(Int, TreeValue)]
        }
        /// The frame of the function with the tree comes first.
        let frames: [Frame]
        var number: Int?
        init(frames: [Frame]) { self.frames = frames }
    }

    private enum Closure {
        case root
        case method(word: Int)
        case value(TreeValue)
    }

    /// A function that the tree is in.
    private final class Activation {
        struct Edge {
            let block: Block
            let registers: [TreeValue]
        }
        struct Loop {
            let header: Block
            let variables: [(register: Int, value: TreeValue)]
            /// The registers at the start of the loop, and the stores that its facts allow.
            let registers: [TreeValue]
            let effects: TreeEffects
            var backEdges = 0
        }

        let function: TreeFunction
        let caller: Activation?
        /// The call in the caller: the register for the result, and the instruction after the call.
        let dst: Int
        let callPc: Int
        let resumePc: Int
        let argc: Int
        let this: TreeValue?
        let closure: Closure
        var registers: [TreeValue]
        var edges: [Int: [Edge]] = [:]
        var loops: [Int: Loop] = [:]
        var results: [(Block, TreeValue)] = []
        let depth: Int
        let loopDepth: Int

        init(function: TreeFunction, caller: Activation?, dst: Int, callPc: Int, resumePc: Int, argc: Int, this: TreeValue?,
             closure: Closure, registers: [TreeValue], loopDepth: Int) {
            self.function = function
            self.caller = caller
            self.dst = dst
            self.callPc = callPc
            self.resumePc = resumePc
            self.argc = argc
            self.this = this
            self.closure = closure
            self.registers = registers
            self.depth = (caller?.depth ?? -1) + 1
            self.loopDepth = loopDepth
        }
    }

    /// The objects of one constructor, and what the tree uses of them.
    private final class ObjectClass {
        let index: Int
        let constructor: Int
        let slots: [Int: Int]
        var usedSlots: [Int: Bool] = [:]
        var methods: [(name: Int, function: Int, word: Int)] = []

        init(index: Int, constructor: Int, slots: [Int: Int]) {
            self.index = index
            self.constructor = constructor
            self.slots = slots
        }
    }

    /// The tree needs a check that this attempt did not have, or less facts in a loop. The next attempt has it from the start.
    private struct Restart: Error {}

    /// What an attempt found out about the program for the next one.
    private struct Lessons {
        /// A store changes the number in a cell, so each read must make sure that its value is not such a cell.
        var checksReads = false
        /// The variables of loops that start as an integer and are not integers later: function, start of the loop, register.
        var fractions: Set<[Int]> = []
        /// The variables of loops that get values of different kinds, for example a number and an object.
        var mixed: Set<[Int]> = []
        /// Stores and variables in loops that the analysis did not find: function, start of the loop (, register).
        var effects: [[Int]: TreeEffects] = [:]
        var variables: Set<[Int]> = []
    }

    static let maxDepth = Int(CH_TREE_MAX_FRAMES) - 1
    static let maxInlinedWords = 5000
    static let maxExits = 1500
    static let maxPlaces = 64
    private static let thisInput = -1

    // MARK: - State

    private let program: TreeProgram
    private let root: TreeFunction
    /// The first and the last instruction of the loop.
    private let start: Int
    private let range: ClosedRange<Int>
    private let prefix: String
    private var flow: ObjectFlow { program.flow }

    private var blocks: [Block] = []
    private var current: Block?
    private var active: Activation!
    private var pc = 0
    private var nextValue = 0
    private var variables = ""
    private var entry = ""
    private var exits: [Checkpoint] = []
    private var classes: [Int: ObjectClass] = [:]
    private var classOrder: [ObjectClass] = []
    private var wordCount = 0
    private var globals: [Int: TreeValue] = [:]
    private var globalAtoms: [Int] = []
    private var globalInts: [Int: TreeValue] = [:]
    private var globalIds: Set<Int> = []
    /// The registers at the start of the loop. The tree reads only the ones that it uses.
    private var startRegisters: [TreeValue] = []
    private var unusedInputs: [Int: Int] = [:]
    private var inputs: [Int] = []
    private var ends: [Tree.End] = []
    /// The instructions at which the function can continue after an exit.
    private var places: [Int] = []
    private var inlinedWords = 0
    private var maxFrames = 0
    private var maxRegisters = 0
    private var constants: [TreeValue.Rep: [String: TreeValue]] = [:]
    private var lessons: Lessons
    private var needsRestart = false

    /// The calls, for the decision if the tree is useful.
    private var callsInLoops = 0

    private init(program: TreeProgram, root: TreeFunction, start: Int, prefix: String, lessons: Lessons) {
        self.program = program
        self.root = root
        self.start = start
        self.range = start...root.loops[start]!.lastPc
        self.prefix = prefix
        self.lessons = lessons
    }

    // MARK: - The result

    struct Tree {
        /// A place after the loop where the function continues, and the registers that the loop changed.
        struct End {
            let pc: Int
            let registers: [Int]
        }

        let fnId: Int
        /// The first instruction of the loop.
        let startPc: Int
        /// The tables and the C function `<prefix>_tree_<id>_<pc>`.
        let code: String
        /// The number of values that the C function writes to its buffer.
        let bufferSize: Int
        /// The registers that the C function gets, or -1 for `this`.
        let inputs: [Int]
        /// The registers that get a new value when the general code must run a step.
        let changedRegisters: [Int]
        let ends: [End]
        /// The instructions at which the function continues after an exit, and the registers that it uses then.
        let exits: [(pc: Int, live: AOTEmitter.RegSet)]
        let liveAtStart: AOTEmitter.RegSet
        let maxFrames: Int
        let maxRegisters: Int
        /// The first instructions of all loops in the tree, by function.
        let loops: [Int: Set<Int>]

        /// The labels that the function needs for the tree.
        var labels: [Int] { ends.map(\.pc) + exits.map(\.pc) }

        /// The code at the start of the loop that runs the tree. `clearCaches` forgets what the function knows about objects.
        func emitCall(prefix: String, registerCount: Int, isRegisterEntry: Bool, clearCaches: String, into out: inout String) {
            let name = "\(prefix)_tree_\(fnId)_\(startPc)", rests = "_noTree_\(startPc)"
            // The general code comes first in the layout: it runs again and again when the tree does not.
            out += "    if (__builtin_expect(\(rests) < 4u && !ch_tree_is_off(&\(name)_isOff) && fp + \(maxFrames)u < vm->frameEnd && fregs + \(registerCount + maxRegisters)u <= vm->regEnd, 0)) {\n"
            out += "        uint64_t _tb[\(max(bufferSize, inputs.count, 1))];\n"
            for (i, r) in inputs.enumerated() { out += "        _tb[\(i)] = \(r >= 0 ? "r\(r)" : isRegisterEntry ? "_curThisVal" : "fp->thisVal");\n" }
            out += "        ChTree *_tree = NULL;\n"
            out += "        const int32_t _te = \(name)(vm, _curFnId, _curClOff, _tb, &_tree);\n"
            out += "        if (_te != CH_TREE_DID_NOT_RUN) { \(clearCaches) }\n"
            out += "        switch (_te) {\n"
            out += "            case CH_TREE_DID_NOT_RUN: \(rests)++; break;\n"
            out += "            case CH_TREE_REPEATS:\n"
            for (i, r) in changedRegisters.enumerated() { out += "                r\(r) = _tb[\(i)];\n" }
            out += "                break;\n"
            out += "            case CH_TREE_RETURNS: CH_RET_OK(_tb[0]);\n"
            for (k, end) in ends.enumerated() {
                out += "            case CH_TREE_ENDS + \(k):\n"
                for (i, r) in end.registers.enumerated() { out += "                r\(r) = _tb[\(i)];\n" }
                out += "                goto L_pc_\(end.pc);\n"
            }
            if !exits.isEmpty {
                out += "            default: {\n"
                out += "                CH_ENSURE_FRAME();\n"
                for r in 0..<registerCount { out += "                fregs[\(r)] = \(liveAtStart.contains(r) ? "r\(r)" : "CH_ETAG_UNDEFINED");\n" }
                out += "                const uint32_t _tx = (uint32_t)(_te - (CH_TREE_ENDS + \(ends.count)));\n"
                out += "                const int32_t _ts = vm->aotHelpers->treeExit(vm, fp, _tree, _tx, _tb);\n"
                out += "                cage = vm->cageBase;\n"
                out += "                _curClOff = fp->closure;\n"
                out += "                CH_RELOAD_THIS();\n"
                out += "                if (__builtin_expect(_ts != CH_DISPATCH_OK, 0)) CH_LEAVE(_ts);\n"
                out += "                switch (\(name)_places[_tx]) {\n"
                for (k, exit) in exits.enumerated() {
                    out += "                    \(k == exits.count - 1 ? "default" : "case \(k)"):\n"
                    exit.live.forEach { r in out += "                        r\(r) = fregs[\(r)];\n" }
                    out += "                        goto L_pc_\(exit.pc);\n"
                }
                out += "                }\n            }\n"
            }
            out += "        }\n"
            out += "    }\n"
        }
    }

    /// The first instructions of the loops of a function that the other passes have a version of.
    struct OtherLoops {
        /// Loops with numbers and arrays. No tree contains one of them.
        var numeric: Set<Int> = []
        /// Loops that follow the links of objects. A tree does not start at one of them, but it can contain them.
        var lists: Set<Int> = []
    }

    /// The trees of all functions of a module that are useful, by function id.
    /// `otherLoops` gives the loops of a function that the other passes have a version of.
    static func trees(
        of module: BytecodeModule, compiled: [Bool], closureTargets: ClosureTargets, prefix: String, otherLoops: (Int) -> OtherLoops
    ) -> [Int: [Tree]] {
        let flow = ObjectFlow(module, closureTargets: closureTargets)
        let roots = module.functions.indices.filter { compiled[$0] && hasLoopWithCalls(flow.instructions($0)) }
        guard !roots.isEmpty, flow.run() else { return [:] }
        let program = TreeProgram(module: module, flow: flow, compiled: compiled)
        var result: [Int: [Tree]] = [:]
        for id in roots {
            guard let root = program.functionWithLoops(id) else { continue }
            var trees: [Tree] = [], end = -1
            // The outer loops first. When a loop has no tree, the loops inside it can have one.
            for start in root.loops.keys.sorted() where start > end && root.loops[start]!.canStart {
                // @ref LLP 0004#call-trees -- the versions of the other passes (vectors, 64-bit integers) are faster than a loop in a tree
                if let tree = build(root, loopAt: start, program: program, prefix: prefix),
                   !otherLoops(id).lists.contains(start), !tree.loops.contains(where: { !otherLoops($0.key).numeric.isDisjoint(with: $0.value) }) {
                    trees.append(tree)
                    end = root.loops[start]!.lastPc
                }
            }
            if !trees.isEmpty { result[id] = trees }
        }
        return result
    }

    private static func hasLoopWithCalls(_ insts: [DecodedInst]) -> Bool {
        let calls = insts.filter { $0.op == UInt32(CH_OP_CALL_METHOD.rawValue) || $0.op == UInt32(CH_OP_CALL.rawValue) || $0.op == UInt32(CH_OP_CALL_THIS.rawValue) }
        return insts.contains { ins in
            guard let target = TreeFunction.jumpTarget(ins), target <= ins.pc else { return false }
            return calls.contains { $0.pc >= target && $0.pc <= ins.pc }
        }
    }

    /// The tree of a loop, or nil when it would not be useful.
    private static func build(_ root: TreeFunction, loopAt start: Int, program: TreeProgram, prefix: String) -> Tree? {
        var lessons = Lessons()
        for _ in 0..<8 {
            let builder = CallTreeBuilder(program: program, root: root, start: start, prefix: prefix, lessons: lessons)
            do {
                return try builder.build()
            } catch {
                lessons = builder.lessons
            }
        }
        return nil
    }

    private func build() throws -> Tree? {
        let fn = root.fn
        let first = Block(id: 0, facts: TreeFacts(), checkpoint: nil)
        blocks = [first]
        current = first

        var registers = Array(repeating: constant(.undefined), count: Int(fn.numRegs))
        let guesses = root.loopValues[start] ?? []
        for r in registers.indices where root.isLive(r, at: start) { registers[r] = input(r, guess: r < guesses.count ? guesses[r] : 0) }
        startRegisters = registers
        let this = input(Self.thisInput, guess: flow.this(root.id))
        first.facts.objects.insert(this.id)
        active = Activation(function: root, caller: nil, dst: 0, callPc: 0, resumePc: 0, argc: 0, this: this, closure: .root,
                            registers: registers, loopDepth: 1)
        try run()
        if needsRestart { throw Restart() }
        for (block, value) in active.results {
            current = block
            write("b[0] = \(boxed(value));")
            write("T->steps += steps; return CH_TREE_RETURNS;")
        }
        guard callsInLoops > 0, let loop = active.loops[start], loop.backEdges > 0, exits.count <= Self.maxExits else { return nil }
        let code = emit(loop)
        guard places.count <= Self.maxPlaces else { return nil }
        return Tree(
            fnId: root.id, startPc: start, code: code, bufferSize: bufferSize, inputs: inputs,
            changedRegisters: loop.variables.map(\.register), ends: ends,
            exits: places.map { pc in (pc, root.liveness.liveIn[root.indexOfPc[pc]!]) },
            liveAtStart: root.liveness.liveIn[root.indexOfPc[start]!], maxFrames: maxFrames, maxRegisters: maxRegisters, loops: loopsInside
        )
    }

    private var bufferSize = 1
    private var loopsInside: [Int: Set<Int>] = [:]

    // MARK: - Values

    private func newId() -> Int {
        nextValue += 1
        return nextValue
    }

    private func constant(_ c: TreeValue.Constant) -> TreeValue {
        let rep: TreeValue.Rep
        let text: String
        var range = TreeValue.anyInt
        switch c {
        case .undefined: (rep, text) = (.value, "15u")
        case .null: (rep, text) = (.value, "23u")
        case .empty: (rep, text) = (.value, "7u")
        case .bool(let b): (rep, text) = (.bool, b ? "1" : "0")
        case .int(let i):
            (rep, text) = (.int, i == .min ? "INT32_MIN" : i < 0 ? "(\(i))" : "\(i)")
            range = Int64(i)...Int64(i)
        case .double(let bits): (rep, text) = (.double, "ch_u64_to_f64(UINT64_C(0x\(String(bits, radix: 16))))")
        }
        if let known = constants[rep]?[text] { return known }
        let value = TreeValue(id: newId(), text: text, rep: rep, constant: c, range: range)
        constants[rep, default: [:]][text] = value
        return value
    }

    private func constant(_ d: Double) -> TreeValue {
        if let i = Int32(exactly: d), !(d == 0 && d.sign == .minus) { return constant(.int(i)) }
        return constant(.double(d.isNaN ? 0x7ff8_0000_0000_0000 : d.bitPattern))
    }

    private static func type(_ rep: TreeValue.Rep) -> String {
        switch rep {
        case .value: return "uint32_t"
        case .int: return "int32_t"
        case .double: return "double"
        case .bool: return "int"
        }
    }

    private func write(_ line: String) { current!.text += "    " + line + "\n" }

    private func define(_ rep: TreeValue.Rep, _ expression: String, range: ClosedRange<Int64> = TreeValue.anyInt,
                        guess: ObjectFlow.SetID = 0, methodWord: Int? = nil) -> TreeValue {
        let id = newId()
        write("const \(Self.type(rep)) v\(id) = \(expression);")
        return TreeValue(id: id, text: "v\(id)", rep: rep, range: range, guess: guess, methodWord: methodWord)
    }

    private func newVariable(_ rep: TreeValue.Rep, range: ClosedRange<Int64>, guess: ObjectFlow.SetID) -> TreeValue {
        let id = newId()
        variables += "    \(Self.type(rep)) p\(id) = 0;\n"
        return TreeValue(id: id, text: "p\(id)", rep: rep, range: range, guess: guess)
    }

    /// The value of a register at the start of the loop.
    private func input(_ register: Int, guess: ObjectFlow.SetID) -> TreeValue {
        let id = newId()
        let place = [root.id, start, register]
        let rep: TreeValue.Rep = lessons.mixed.contains(place) ? .value : lessons.fractions.contains(place) || hasFraction(guess) ? .double
            : guess == flow.integer ? .int : .value
        unusedInputs[id] = register
        return TreeValue(id: id, text: "v\(id)", rep: rep, guess: guess)
    }

    /// Reads the register of an input before its first use. The code is at the start of the tree.
    @discardableResult
    private func use(_ v: TreeValue) -> TreeValue {
        guard let register = unusedInputs.removeValue(forKey: v.id) else { return v }
        let place = "b[\(inputs.count)], &\(v.text)"
        inputs.append(register)
        entry += "    \(Self.type(v.rep)) \(v.text);\n"
        switch v.rep {
        case .int: entry += "    if (!ch_tree_register_int(\(place))) return ch_tree_refuse(T);\n"
        case .double: entry += "    if (!ch_tree_register_f64(\(place))) return ch_tree_refuse(T);\n"
        default: entry += "    if (!ch_try_pack_sv_noalloc(\(place))) return ch_tree_refuse(T);\n"
        }
        if register == Self.thisInput { entry += "    if ((\(v.text) & 7u) != 0u) return ch_tree_refuse(T);\n" }
        return v
    }

    /// The value that this one is the same object as.
    private func canonical(_ value: TreeValue) -> TreeValue { current!.facts.aliases[value.id] ?? value }

    /// The JavaScript value as 64 bits.
    private func boxed(_ v: TreeValue) -> String {
        use(v)
        switch v.rep {
        case .value: return "ch_unpack_sv(cage, \(v.text))"
        case .int: return "ch_f64_to_u64_nonan((double)\(v.text))"
        case .double: return "ch_f64_to_u64(\(v.text))"
        case .bool: return "(\(v.text) ? CH_ETAG_TRUE : CH_ETAG_FALSE)"
        }
    }

    // MARK: - Exits

    private func frame(_ a: Activation, pc: Int, registers: [TreeValue], without dst: Int?) -> Checkpoint.Frame {
        // The frame of a function starts with undefined registers. The frame with the loop has the registers of its start.
        let before = a.caller == nil ? startRegisters : []
        var live: [(Int, TreeValue)] = []
        for r in 0..<registers.count where r != dst && a.function.isLive(r, at: pc) {
            if a.caller == nil ? registers[r] !== before[r] : registers[r].constant != .undefined { live.append((r, registers[r])) }
        }
        return Checkpoint.Frame(function: a.function.id, pc: pc, dst: a.dst, argc: min(a.argc, 255), this: a.this, closure: a.closure, registers: live)
    }

    private func newCheckpoint(_ a: Activation, pc: Int, registers: [TreeValue]) -> Checkpoint {
        var frames = [frame(a, pc: pc, registers: registers, without: nil)]
        var inner = a
        while let caller = inner.caller {
            frames.append(frame(caller, pc: inner.resumePc, registers: caller.registers, without: inner.dst))
            inner = caller
        }
        return Checkpoint(frames: frames.reversed())
    }

    /// The checkpoint for a check in the current instruction.
    private func checkpoint() -> Checkpoint {
        if let known = current!.checkpoint { return known }
        let made = newCheckpoint(active, pc: pc, registers: active.registers)
        current!.checkpoint = made
        return made
    }

    private func label(_ checkpoint: Checkpoint) -> String {
        if checkpoint.number == nil {
            exits.append(checkpoint)
            checkpoint.number = exits.count
        }
        return "X\(checkpoint.number!)"
    }

    private func exit(if condition: String) {
        write("if (CH_TREE_FAILS(\(condition))) goto \(label(checkpoint()));")
    }

    /// The tree has no code for the rest of this way.
    private func leave() {
        guard current != nil else { return }
        write("goto \(label(checkpoint()));")
        current = nil
    }

    /// A store happened: the next check needs a new checkpoint.
    private func endCheckpoint() {
        write("hasStores = 1;")
        current!.checkpoint = nil
    }

    // MARK: - Blocks

    private func newBlock(_ facts: TreeFacts, _ checkpoint: Checkpoint?) -> Block {
        let block = Block(id: blocks.count, facts: facts, checkpoint: checkpoint)
        blocks.append(block)
        return block
    }

    private func branch(_ condition: String) -> (Block, Block) {
        let from = current!
        let yes = newBlock(from.facts, from.checkpoint), no = newBlock(from.facts, from.checkpoint)
        write("if (\(condition)) goto B\(yes.id);")
        write("goto B\(no.id);")
        return (yes, no)
    }

    /// Goes to the instruction at `target` from the end of `block`.
    private func jump(from block: Block, to target: Int) {
        if active.caller == nil && !range.contains(target) {
            end(block, active.registers, at: target)
        } else if target <= pc {
            current = block
            // Code that jumps into the middle of a loop has no header here.
            if active.loops[target] != nil { closeLoop(target) } else { leave() }
        } else {
            active.edges[target, default: []].append(Activation.Edge(block: block, registers: active.registers))
        }
    }

    /// The loop ends, and the function continues at `target`.
    private func end(_ block: Block, _ registers: [TreeValue], at target: Int) {
        let place = [root.id, start]
        let changed = registers.indices.filter { r in
            root.isLive(r, at: target) && (root.loops[start]!.assigned.contains(r) || lessons.variables.contains(place + [r]))
        }
        for r in registers.indices where registers[r] !== startRegisters[r] && root.isLive(r, at: target) && !changed.contains(r) {
            lessons.variables.insert(place + [r])
            needsRestart = true
        }
        let index = ends.firstIndex { $0.pc == target } ?? ends.count
        if index == ends.count { ends.append(Tree.End(pc: target, registers: changed)) }
        bufferSize = max(bufferSize, changed.count)
        for (i, r) in changed.enumerated() { block.text += "    b[\(i)] = \(boxed(registers[r]));\n" }
        block.text += "    T->steps += steps; return CH_TREE_ENDS + \(index);\n"
    }

    /// Runs `body` at the end of another block. A check in it uses the state at `pc` with these registers.
    private func atEnd<T>(of block: Block, pc: Int, registers: [TreeValue], _ body: () -> T) -> T {
        let saved = (current, self.pc, active.registers)
        current = block
        self.pc = pc
        active.registers = registers
        let result = body()
        (current, self.pc, active.registers) = saved
        return result
    }

    /// Continues where some ways meet. Values that are different get a variable.
    private func merge(_ edges: [Activation.Edge], at target: Int) {
        if edges.count == 1 {
            current = edges[0].block
            active.registers = edges[0].registers
            return
        }
        var registers = active.registers
        for r in registers.indices {
            registers[r] = active.function.isLive(r, at: target)
                ? meet(edges.map { ($0.block, $0.registers[r]) }) { edge, body in
                    self.atEnd(of: edges[edge].block, pc: target, registers: edges[edge].registers, body)
                }
                : constant(.undefined)
        }
        current = join(edges.map(\.block))
        active.registers = registers
        addFacts(edges.map(\.block), pairs: registers.indices.map { r in (registers[r], edges.map { $0.registers[r] }) })
    }

    /// A new block that follows all these blocks.
    private func join(_ from: [Block]) -> Block {
        var facts = from[0].facts
        for block in from.dropFirst() { facts = facts.intersection(block.facts) }
        let checkpoint = from.allSatisfy { $0.checkpoint === from[0].checkpoint } ? from[0].checkpoint : nil
        let result = newBlock(facts, checkpoint)
        for block in from { block.text += "    goto B\(result.id);\n" }
        return result
    }

    /// The facts about a variable that are true for all its values.
    private func addFacts(_ from: [Block], pairs: [(TreeValue, [TreeValue])]) {
        for (value, parts) in pairs where value.rep == .value && value.constant == nil && !parts.contains(where: { $0 === value }) {
            let facts = zip(from, parts).map { block, part in (block.facts, block.facts.aliases[part.id] ?? part) }
            if facts.allSatisfy({ $0.objects.contains($1.id) }) { current!.facts.objects.insert(value.id) }
            if facts.allSatisfy({ $0.unboxed.contains($1.id) || $1.rep != .value || $1.constant != nil || $0.objects.contains($1.id) }) {
                current!.facts.unboxed.insert(value.id)
            }
            if let c = facts[0].0.classes[facts[0].1.id], facts.allSatisfy({ $0.classes[$1.id] == c }) { current!.facts.classes[value.id] = c }
            if let c = facts[0].0.prototypes[facts[0].1.id], facts.allSatisfy({ $0.prototypes[$1.id] == c }) { current!.facts.prototypes[value.id] = c }
        }
    }

    /// One value for the values that some ways have. `atEnd` runs code at the end of the way with that number.
    private func meet(_ values: [(Block, TreeValue)], atEnd: (Int, () -> TreeValue) -> TreeValue) -> TreeValue {
        let parts = values.map(\.1)
        if parts.allSatisfy({ $0 === parts[0] }) { return parts[0] }
        let rep: TreeValue.Rep
        if parts.allSatisfy({ $0.rep == .int || ($0.rep == .value && $0.guess == flow.integer) }) {
            rep = .int
        } else if parts.allSatisfy({ $0.rep == .int || $0.rep == .double }) {
            rep = .double
        } else if parts.allSatisfy({ $0.rep == .bool }) {
            rep = .bool
        } else {
            rep = .value
        }
        let low = parts.map(\.range.lowerBound).min()!, high = parts.map(\.range.upperBound).max()!
        let guess = parts.reduce(0) { flow.union($0, $1.guess) }
        let result = newVariable(rep, range: rep == .int ? low...high : TreeValue.anyInt, guess: guess)
        for (i, (block, value)) in values.enumerated() {
            let converted = atEnd(i) { self.convert(value, to: rep) }
            block.text += "    \(result.text) = \(converted.text);\n"
        }
        return result
    }

    // MARK: - Loops

    private func openLoop(_ loop: TreeFunction.Loop, at header: Int) {
        let from = current!
        // A variable that starts as null or undefined: the analysis knows its later values.
        let laterValues = active.function.loopValues[header] ?? []
        var variables: [(register: Int, value: TreeValue)] = []
        let place = [active.function.id, header]
        for r in active.registers.indices
        where (loop.assigned.contains(r) || lessons.variables.contains(place + [r])) && active.function.isLive(r, at: header) {
            var start = use(canonical(active.registers[r]))
            let guess = r < laterValues.count ? flow.union(start.guess, laterValues[r]) : start.guess
            if lessons.mixed.contains(place + [r]) {
                start = slotValue(start)
            } else if lessons.fractions.contains(place + [r]) || hasFraction(guess) && start.rep != .value {
                start = double(start)
            } else if start.rep == .value && start.constant == nil && guess == flow.integer {
                start = int(start)
            }
            let variable = newVariable(start.rep, range: TreeValue.anyInt, guess: guess)
            write("\(variable.text) = \(start.text);")
            variables.append((r, variable))
        }
        var facts = from.facts
        var effects = loop.effects
        if let more = lessons.effects[place] { effects.formUnion(more) }
        facts.forget(effects)
        let block = newBlock(facts, nil)
        from.text += "    goto B\(block.id);\n"
        current = block
        if active.caller == nil && header == start {
            // A debugger or a profiler can start while the loop runs.
            write("if (__builtin_expect(ch_tree_must_stop(vm), 0)) goto REPEAT;")
            write("steps++; hasStores = 0;")
        }
        for (r, variable) in variables { active.registers[r] = variable }
        active.loops[header] = Activation.Loop(header: block, variables: variables, registers: active.registers, effects: effects)
    }

    private func closeLoop(_ header: Int) {
        let loop = active.loops[header]!
        let registers = active.registers
        let saved = pc
        pc = header
        if active.caller != nil || header != start { exit(if: "ch_tree_must_stop(vm)") }
        for r in registers.indices where registers[r] !== loop.registers[r] && active.function.isLive(r, at: header) {
            if loop.variables.contains(where: { $0.register == r }) { continue }
            lessons.variables.insert([active.function.id, header, r])
            needsRestart = true
        }
        var copies = "", assignments = ""
        for (r, variable) in loop.variables {
            if isOtherKind(registers[r], than: variable.rep) {
                // The next attempt has a `SmallValue` for this variable.
                lessons.mixed.insert([active.function.id, header, r])
                needsRestart = true
            } else if variable.rep == .int && registers[r].rep == .double {
                // The next attempt has a `double`.
                lessons.fractions.insert([active.function.id, header, r])
                needsRestart = true
            }
            let value = convert(registers[r], to: variable.rep)
            if value === variable { continue }
            copies += "const \(Self.type(variable.rep)) t\(variable.id) = \(value.text); "
            assignments += "\(variable.text) = t\(variable.id); "
        }
        write("{ \(copies)\(assignments)goto B\(loop.header.id); }")
        pc = saved
        current = nil
        active.loops[header]!.backEdges += 1
    }

    /// A variable of this C type probably cannot hold the value.
    private func isOtherKind(_ v: TreeValue, than rep: TreeValue.Rep) -> Bool {
        guard rep != .value else { return false }
        if v.rep == .value { return v.isNullish || flow.items(v.guess).contains { $0.kind != .integer && $0.kind != .fraction } }
        return (v.rep == .bool) != (rep == .bool)
    }

    // MARK: - Conversions

    /// The same JavaScript value in another C type.
    private func convert(_ v: TreeValue, to rep: TreeValue.Rep) -> TreeValue {
        use(v)
        if v.rep == rep { return v }
        switch (rep, v.rep) {
        case (.value, _):
            return slotValue(v)
        case (.int, .value):
            return int(v)
        case (.int, .double):
            exit(if: "!ch_tree_is_int(\(v.text))")
            return define(.int, "(int32_t)\(v.text)")
        case (.double, .int):
            return TreeValue(id: newId(), text: "(double)\(v.text)", rep: .double)
        case (.double, .value):
            return double(v)
        case (.bool, .value):
            exit(if: "\(v.text) != 31u && \(v.text) != 39u")
            return define(.bool, "\(v.text) == 39u")
        default:
            // A number is never a boolean.
            exit(if: "1")
            return constant(rep == .double ? .double(0) : rep == .int ? .int(0) : .bool(false))
        }
    }

    /// The value as a `SmallValue`.
    private func slotValue(_ v: TreeValue) -> TreeValue {
        if let bits = v.constantBits { return TreeValue(id: v.id, text: "\(bits)u", rep: .value, constant: v.constant) }
        switch v.rep {
        case .value:
            return v
        case .int:
            if !(TreeValue.smallInt.lowerBound <= v.range.lowerBound && v.range.upperBound <= TreeValue.smallInt.upperBound) {
                exit(if: "(uint32_t)\(v.text) + 0x10000000u >= 0x20000000u")
            }
            return TreeValue(id: v.id, text: "((uint32_t)\(v.text) << 3 | 3u)", rep: .value, range: v.range)
        case .bool:
            return TreeValue(id: v.id, text: "(\(v.text) ? 39u : 31u)", rep: .value)
        case .double:
            exit(if: "!ch_tree_is_small_int(\(v.text))")
            return define(.value, "(uint32_t)(int32_t)\(v.text) << 3 | 3u")
        }
    }

    /// A value that can be in a slot: a number that needs a cell of its own leaves the tree.
    private func storable(_ v: TreeValue) -> TreeValue {
        if v.rep == .value && v.constant == nil {
            let facts = current!.facts
            if !facts.objects.contains(v.id) && !facts.unboxed.contains(v.id) && facts.ints[v.id] == nil && v.methodWord == nil {
                exit(if: "(\(v.text) & 7u) == 2u")
                current!.facts.unboxed.insert(v.id)
            }
        }
        return slotValue(v)
    }

    /// A value that the tree expects to be a small integer.
    private func int(_ v: TreeValue) -> TreeValue {
        switch v.rep {
        case .int:
            return v
        case .bool:
            return define(.int, v.text, range: 0...1)
        case .double:
            exit(if: "!ch_tree_is_int(\(v.text))")
            return define(.int, "(int32_t)\(v.text)")
        case .value:
            if let known = current!.facts.ints[v.id] ?? globalInts[v.id] { return known }
            if v.constant != nil {
                exit(if: "1")
                return constant(.int(0))
            }
            let result: TreeValue
            if globalIds.contains(v.id) {
                // All uses of this variable want an integer, so one check at the start is enough.
                let id = newId()
                entry += "    if ((\(v.text) & 7u) != 3u) return ch_tree_refuse(T);\n    const int32_t v\(id) = (int32_t)\(v.text) >> 3;\n"
                result = TreeValue(id: id, text: "v\(id)", rep: .int, range: TreeValue.smallInt)
                globalInts[v.id] = result
            } else {
                exit(if: "(\(v.text) & 7u) != 3u")
                result = define(.int, "(int32_t)\(v.text) >> 3", range: TreeValue.smallInt)
                current!.facts.ints[v.id] = result
            }
            return result
        }
    }

    private func double(_ v: TreeValue) -> TreeValue {
        switch v.rep {
        case .double: return v
        case .int, .bool: return TreeValue(id: newId(), text: "(double)\(v.text)", rep: .double)
        case .value:
            if let known = current!.facts.doubles[v.id] { return known }
            if let known = current!.facts.ints[v.id] ?? globalInts[v.id] { return double(known) }
            let id = newId()
            write("double v\(id);")
            exit(if: "!ch_tree_to_f64(cage, \(v.text), &v\(id))")
            let result = TreeValue(id: id, text: "v\(id)", rep: .double)
            current!.facts.doubles[v.id] = result
            return result
        }
    }

    /// The operands of an arithmetic operation, both as integers or both as numbers.
    private func numbers(_ a: TreeValue, _ b: TreeValue) -> (TreeValue, TreeValue, Bool) {
        if [a, b].contains(where: { $0.rep == .double || ($0.rep == .value && (hasFraction($0.guess) || current!.facts.doubles[$0.id] != nil)) }) {
            return (double(a), double(b), false)
        }
        return (int(a), int(b), true)
    }

    private func hasFraction(_ guess: ObjectFlow.SetID) -> Bool { guess != 0 && flow.items(guess).contains { $0.kind == .fraction } }

    private func truthy(_ v: TreeValue) -> TreeValue {
        switch v.constant {
        case .undefined?, .null?, .empty?: return constant(.bool(false))
        case .bool(let b)?: return constant(.bool(b))
        case .int(let i)?: return constant(.bool(i != 0))
        case .double(let bits)?:
            let d = Double(bitPattern: bits)
            return constant(.bool(d != 0 && !d.isNaN))
        case nil: break
        }
        switch v.rep {
        case .bool: return v
        case .int: return define(.bool, "\(v.text) != 0")
        case .double: return define(.bool, "\(v.text) == \(v.text) && \(v.text) != 0.0")
        case .value:
            if current!.facts.objects.contains(v.id) { return constant(.bool(true)) }
            if current!.facts.ints[v.id] != nil || v.guess == flow.integer { return define(.bool, "\(int(v).text) != 0") }
            let result = define(.bool, "ch_tree_truthy(\(v.text))")
            exit(if: "\(result.text) < 0")
            return result
        }
    }

    // MARK: - Instructions

    /// The operations that a tree can have and that use their operands. (`MOVE` does not need the value.)
    private static let operations = Set([
        CH_OP_ADD, CH_OP_SUB, CH_OP_MUL, CH_OP_DIV, CH_OP_MOD, CH_OP_NEG, CH_OP_NOT, CH_OP_BIT_AND, CH_OP_BIT_OR, CH_OP_BIT_XOR,
        CH_OP_BIT_NOT, CH_OP_SHL, CH_OP_SHR, CH_OP_USHR, CH_OP_LT, CH_OP_LE, CH_OP_GT, CH_OP_GE, CH_OP_EQ, CH_OP_NEQ, CH_OP_STRICT_EQ,
        CH_OP_STRICT_NEQ, CH_OP_JMP_FALSE, CH_OP_JMP_TRUE, CH_OP_GET_PROP, CH_OP_SET_PROP, CH_OP_GET_ELEM, CH_OP_SET_ELEM,
        CH_OP_GET_LENGTH, CH_OP_LOAD_CELL, CH_OP_STORE_CELL, CH_OP_CALL, CH_OP_CALL_METHOD, CH_OP_CALL_THIS, CH_OP_TAIL_CALL,
        CH_OP_INC_REG, CH_OP_DEC_REG, CH_OP_RET,
    ].map { UInt32($0.rawValue) })

    /// Writes the code for the active function. The results are in `active.results`.
    private func run() throws {
        let function = active.function
        for ins in function.insts where active.caller != nil || range.contains(ins.pc) {
            pc = ins.pc
            if let edges = active.edges.removeValue(forKey: ins.pc) {
                merge(current == nil ? edges : [Activation.Edge(block: current!, registers: active.registers)] + edges, at: ins.pc)
            }
            guard current != nil else { continue }
            if let loop = function.loops[ins.pc] {
                openLoop(loop, at: ins.pc)
                loopsInside[function.id, default: []].insert(ins.pc)
            }
            if function.methodReads.contains(ins.pc) { _ = checkpoint() }
            try step(ins)
        }
        if let block = current, active.caller == nil {
            let last = function.insts[function.indexOfPc[range.upperBound]!]
            end(block, active.registers, at: last.pc + last.len)
        }
        current = nil
    }

    private func set(_ register: Int, _ value: TreeValue) { active.registers[register] = value }

    private func step(_ ins: DecodedInst) throws {
        let registers = active.registers
        if Self.operations.contains(ins.op) {
            active.function.liveness.uses[active.function.indexOfPc[ins.pc]!].forEach { use(registers[$0]) }
        }
        switch ins.op {
        case UInt32(CH_OP_NOP.rawValue):
            break
        case UInt32(CH_OP_MOVE.rawValue):
            set(ins.a, registers[ins.b])
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            set(ins.a, constant(active.function.fn.consts[ins.bx]))
        case UInt32(CH_OP_LOAD_INT.rawValue):
            set(ins.a, constant(.int(Int32(ins.sbx))))
        case UInt32(CH_OP_LOAD_IMM.rawValue):
            set(ins.a, constant(ins.b == 1 ? .null : ins.b == 2 ? .bool(false) : ins.b == 3 ? .bool(true) : ins.b == 4 ? .empty : .undefined))
        case UInt32(CH_OP_LOAD_THIS.rawValue):
            loadThis(ins)
        case UInt32(CH_OP_GET_GLOBAL.rawValue):
            guard let value = global(flow.name(ofAtom: ins.extAtom), atom: Int(ins.extAtom)) else { return leave() }
            set(ins.a, value)
        case UInt32(CH_OP_GET_UPVAL.rawValue):
            set(ins.a, upvalue(ins.b))
        case UInt32(CH_OP_LOAD_CELL.rawValue):
            let cell = registers[ins.b]
            guard cell.rep == .value, cell.constant == nil else { return leave() }
            if let known = current!.facts.cells[cell.id] { return set(ins.a, known) }
            let value = define(.value, "ch_tree_load(cage, (\(cell.text) & ~7u) + 8u)", guess: flow.contents(cell.guess))
            // A variable without a value yet, and a number that a later store can change.
            exit(if: lessons.checksReads ? "\(value.text) == 7u || (\(value.text) & 7u) == 2u" : "\(value.text) == 7u")
            if lessons.checksReads { current!.facts.unboxed.insert(value.id) }
            current!.facts.cells[cell.id] = value
            set(ins.a, value)
        case UInt32(CH_OP_STORE_CELL.rawValue):
            let cell = registers[ins.a]
            guard cell.rep == .value, cell.constant == nil else { return leave() }
            store(registers[ins.b], in: "(\(cell.text) & ~7u)", slot: "(\(cell.text) & ~7u) + 8u")
            didStore(cells: true)
            current!.facts.cells = [cell.id: registers[ins.b]]
        case UInt32(CH_OP_GET_PROP.rawValue):
            guard let value = try property(registers[ins.b], flow.name(ofAtom: ins.extAtom)) else { return leave() }
            set(ins.a, value)
        case UInt32(CH_OP_SET_PROP.rawValue):
            guard ins.c == 0 else { return leave() }
            try setProperty(registers[ins.a], flow.name(ofAtom: ins.extAtom), registers[ins.b])
        case UInt32(CH_OP_GET_ELEM.rawValue):
            guard let value = element(registers[ins.b], registers[ins.c]) else { return leave() }
            set(ins.a, value)
        case UInt32(CH_OP_SET_ELEM.rawValue):
            setElement(registers[ins.a], registers[ins.b], registers[ins.c])
        case UInt32(CH_OP_GET_LENGTH.rawValue):
            let array = canonical(registers[ins.b])
            guard flow.items(array.guess).contains(where: { $0.kind == .array }), let facts = arrayFacts(array) else { return leave() }
            exit(if: "(int32_t)\(facts.length) < 0")
            set(ins.a, define(.int, "(int32_t)\(facts.length)", range: 0...Int64(Int32.max)))
        case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
             UInt32(CH_OP_MOD.rawValue):
            guard let value = arithmetic(ins.op, registers[ins.b], registers[ins.c]) else { return leave() }
            set(ins.a, value)
        case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
            let old = registers[ins.a].rep == .double ? registers[ins.a] : int(registers[ins.a])
            if ins.c == Int(CH_UPDATE_KEEP_OLD) { set(ins.b, old) }
            let op = ins.op == UInt32(CH_OP_INC_REG.rawValue) ? CH_OP_ADD.rawValue : CH_OP_SUB.rawValue
            guard let value = arithmetic(UInt32(op), old, constant(.int(1))) else { return leave() }
            set(ins.a, value)
        case UInt32(CH_OP_NEG.rawValue):
            let v = registers[ins.b]
            if v.rep == .double {
                set(ins.a, define(.double, "-\(v.text)"))
            } else {
                let i = int(v)
                if i.range.contains(0) || i.range.lowerBound == Int64(Int32.min) { exit(if: "\(i.text) == 0 || \(i.text) == INT32_MIN") }
                set(ins.a, define(.int, "-\(i.text)", range: clipped(-i.range.upperBound, -i.range.lowerBound)))
            }
        case UInt32(CH_OP_BIT_NOT.rawValue):
            let i = bits(registers[ins.b])
            set(ins.a, define(.int, "~\(i.text)", range: (-i.range.upperBound - 1)...(-i.range.lowerBound - 1)))
        case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
             UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
            set(ins.a, bitOperation(ins.op, registers[ins.b], registers[ins.c]))
        case UInt32(CH_OP_NOT.rawValue):
            let v = truthy(registers[ins.b])
            if case .bool(let b)? = v.constant { set(ins.a, constant(.bool(!b))) } else { set(ins.a, define(.bool, "!\(v.text)")) }
        case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
            let (l, r, _) = numbers(registers[ins.b], registers[ins.c])
            let sign = ins.op == UInt32(CH_OP_LT.rawValue) ? "<" : ins.op == UInt32(CH_OP_LE.rawValue) ? "<=" : ins.op == UInt32(CH_OP_GT.rawValue) ? ">" : ">="
            set(ins.a, define(.bool, "\(l.text) \(sign) \(r.text)"))
        case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
            let isStrict = ins.op == UInt32(CH_OP_STRICT_EQ.rawValue) || ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
            let isNot = ins.op == UInt32(CH_OP_NEQ.rawValue) || ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
            set(ins.a, equal(registers[ins.b], registers[ins.c], isStrict: isStrict, isNot: isNot))
        case UInt32(CH_OP_JMP.rawValue):
            let block = current!
            current = nil
            jump(from: block, to: ins.pc + ins.len + ins.sbx)
        case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
            let target = ins.pc + ins.len + ins.sbx
            let jumpsIf = ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)
            let condition = truthy(registers[ins.a])
            if case .bool(let b)? = condition.constant {
                if b == jumpsIf {
                    let block = current!
                    current = nil
                    jump(from: block, to: target)
                }
                return
            }
            let (yes, no) = branch(condition.text)
            let (taken, next) = jumpsIf ? (yes, no) : (no, yes)
            current = nil
            jump(from: taken, to: target)
            current = next
        case UInt32(CH_OP_CALL_METHOD.rawValue):
            try callMethod(ins)
        case UInt32(CH_OP_CALL.rawValue):
            try call(ins, callee: registers[ins.b], this: nil, firstArgument: ins.b + 1)
        case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
            try call(ins, callee: registers[ins.b], this: registers[ins.b + 1], firstArgument: ins.b + 2)
        case UInt32(CH_OP_RET.rawValue):
            active.results.append((current!, registers[ins.a]))
            current = nil
        default:
            leave()
        }
    }

    private func loadThis(_ ins: DecodedInst) {
        switch ins.b {
        case 0, 1:
            if let this = active.this {
                use(this)
                // Sloppy code gets an object for a value that is not one.
                guard ins.b == 1 || current!.facts.objects.contains(canonical(this).id) else { return leave() }
                set(ins.a, this)
            } else if ins.b == 1 {
                set(ins.a, constant(.undefined))
            } else {
                leave()
            }
        case 2:
            // A function expression with a name, or a function that uses itself.
            switch active.closure {
            case .value(let closure):
                set(ins.a, closure)
            case .method(let word):
                set(ins.a, methodClosure(active.function.id, word: word))
            case .root:
                leave()
            }
        default:
            leave()
        }
    }

    // MARK: - Numbers

    /// The part of a range that an `int32_t` can hold. The code leaves the tree for all other values.
    private func clipped(_ low: Int64, _ high: Int64) -> ClosedRange<Int64> {
        func clip(_ i: Int64) -> Int64 { min(max(i, Int64(Int32.min)), Int64(Int32.max)) }
        return clip(low)...clip(high)
    }

    private func arithmetic(_ op: UInt32, _ x: TreeValue, _ y: TreeValue) -> TreeValue? {
        if op == UInt32(CH_OP_DIV.rawValue) { return define(.double, "\(double(x).text) / \(double(y).text)") }
        let (a, b, isInt) = numbers(x, y)
        guard isInt else {
            switch op {
            case UInt32(CH_OP_ADD.rawValue): return define(.double, "\(a.text) + \(b.text)")
            case UInt32(CH_OP_SUB.rawValue): return define(.double, "\(a.text) - \(b.text)")
            case UInt32(CH_OP_MUL.rawValue): return define(.double, "\(a.text) * \(b.text)")
            default: return nil
            }
        }
        if op == UInt32(CH_OP_MOD.rawValue) {
            exit(if: "\(b.text) <= 0 || \(a.text) < 0")
            return define(.int, "\(a.text) % \(b.text)", range: 0...max(b.range.upperBound, 1))
        }
        let low: Int64, high: Int64, sign: String, builtin: String
        switch op {
        case UInt32(CH_OP_ADD.rawValue):
            (low, high) = (a.range.lowerBound + b.range.lowerBound, a.range.upperBound + b.range.upperBound)
            (sign, builtin) = ("+", "add")
        case UInt32(CH_OP_SUB.rawValue):
            (low, high) = (a.range.lowerBound - b.range.upperBound, a.range.upperBound - b.range.lowerBound)
            (sign, builtin) = ("-", "sub")
        default:
            let products = [a.range.lowerBound * b.range.lowerBound, a.range.lowerBound * b.range.upperBound,
                            a.range.upperBound * b.range.lowerBound, a.range.upperBound * b.range.upperBound]
            (low, high) = (products.min()!, products.max()!)
            (sign, builtin) = ("*", "mul")
            // The product of 0 and a negative number is -0.
            if (a.range.lowerBound < 0 && b.range.contains(0)) || (b.range.lowerBound < 0 && a.range.contains(0)) {
                exit(if: "(\(a.text) == 0 || \(b.text) == 0) && (\(a.text) | \(b.text)) < 0")
            }
        }
        let range = clipped(low, high)
        if low >= Int64(Int32.min) && high <= Int64(Int32.max) { return define(.int, "\(a.text) \(sign) \(b.text)", range: range) }
        let id = newId()
        write("int32_t v\(id);")
        exit(if: "__builtin_\(builtin)_overflow(\(a.text), \(b.text), &v\(id))")
        return TreeValue(id: id, text: "v\(id)", rep: .int, range: range)
    }

    /// The operand of a bit operation.
    private func bits(_ v: TreeValue) -> TreeValue {
        switch v.constant {
        case .undefined?, .null?: return constant(.int(0))
        default: break
        }
        guard v.rep == .double else { return int(v) }
        return define(.int, "ch_f64_to_i32(\(v.text))")
    }

    private func bitOperation(_ op: UInt32, _ x: TreeValue, _ y: TreeValue) -> TreeValue {
        let a = bits(x), b = bits(y)
        func shift() -> Int64? {
            if case .int(let i)? = b.constant { return Int64(i & 31) }
            return nil
        }
        switch op {
        case UInt32(CH_OP_BIT_AND.rawValue):
            // A result of `x & n` with n >= 0 is between 0 and n.
            let high = [a, b].filter { $0.range.lowerBound >= 0 }.map(\.range.upperBound).min()
            return define(.int, "\(a.text) & \(b.text)", range: high.map { 0...$0 } ?? smallRange(a, b))
        case UInt32(CH_OP_BIT_OR.rawValue):
            return define(.int, "\(a.text) | \(b.text)", range: smallRange(a, b))
        case UInt32(CH_OP_BIT_XOR.rawValue):
            return define(.int, "\(a.text) ^ \(b.text)", range: smallRange(a, b))
        case UInt32(CH_OP_SHL.rawValue):
            return define(.int, "(int32_t)((uint32_t)\(a.text) << (\(b.text) & 31))")
        case UInt32(CH_OP_SHR.rawValue):
            let s = shift() ?? 0
            return define(.int, "\(a.text) >> (\(b.text) & 31)", range: s > 0 ? (a.range.lowerBound >> s)...(a.range.upperBound >> s) : clipped(min(a.range.lowerBound, 0), max(a.range.upperBound, 0)))
        default:
            let s = shift() ?? 0
            let result = define(.int, "(int32_t)((uint32_t)\(a.text) >> (\(b.text) & 31))", range: 0...(Int64(UInt32.max) >> max(s, 1)))
            if s == 0 && a.range.lowerBound < 0 { exit(if: "\(result.text) < 0") }
            return result
        }
    }

    /// The range of a bit operation: the operands and the result need the same number of bits.
    private func smallRange(_ a: TreeValue, _ b: TreeValue) -> ClosedRange<Int64> {
        var bits: Int64 = 1
        while bits < 31 && ![a, b].allSatisfy({ $0.range.lowerBound >= -(1 << bits) && $0.range.upperBound < 1 << bits }) { bits += 1 }
        return -(1 << bits)...((1 << bits) - 1)
    }

    private func equal(_ x: TreeValue, _ y: TreeValue, isStrict: Bool, isNot: Bool) -> TreeValue {
        func result(_ text: String) -> TreeValue { define(.bool, isNot ? "!(\(text))" : text) }
        func known(_ b: Bool) -> TreeValue { constant(.bool(b != isNot)) }
        let a = canonical(x), b = canonical(y)
        if a.isNullish || b.isNullish {
            let (fixed, other) = a.isNullish ? (a, b) : (b, a)
            if other.isNullish { return known(!isStrict || fixed.constant == other.constant) }
            if other.rep != .value || current!.facts.objects.contains(other.id) || current!.facts.ints[other.id] != nil { return known(false) }
            return result(isStrict ? "\(other.text) == \(fixed.text)" : "ch_tree_is_nullish(\(other.text))")
        }
        let isNumber = { (v: TreeValue) in v.rep == .int || v.rep == .double }
        if isNumber(a) && isNumber(b) { return result("\(a.text) == \(b.text)") }
        if a.rep == .bool && b.rep == .bool { return result("\(a.text) == \(b.text)") }
        if a === b && current!.facts.objects.contains(a.id) { return known(true) }
        if a.rep == .value && b.rep == .value && a.guess == flow.integer && b.guess == flow.integer {
            return equal(int(a), int(b), isStrict: isStrict, isNot: isNot)
        }
        for (number, other) in [(a, b), (b, a)] where number.rep == .int && other.rep == .value {
            if let i = current!.facts.ints[other.id] ?? globalInts[other.id] { return result("\(number.text) == \(i.text)") }
            // null and undefined are not equal to a number. All other values need a conversion.
            exit(if: "(\(other.text) & 7u) != 3u && !ch_tree_is_nullish(\(other.text))")
            return result("(\(other.text) & 7u) == 3u && (int32_t)\(other.text) >> 3 == \(number.text)")
        }
        if let i = current!.facts.ints[a.id] ?? globalInts[a.id], b.rep == .value { return equal(i, b, isStrict: isStrict, isNot: isNot) }
        if let i = current!.facts.ints[b.id] ?? globalInts[b.id], a.rep == .value { return equal(a, i, isStrict: isStrict, isNot: isNot) }
        let l = slotValue(a), r = slotValue(b)
        let value = define(.bool, "ch_tree_equal(\(l.text), \(r.text), \(isStrict ? 1 : 0))")
        exit(if: "\(value.text) < 0")
        return isNot ? define(.bool, "!\(value.text)") : value
    }

    // MARK: - Variables

    private func global(_ name: Int, atom: Int) -> TreeValue? {
        if let known = globals[name] { return globalInts[known.id] ?? known }
        // Only the variables of the module: the functions and objects of the host have no use here.
        guard flow.definedGlobals.contains(name) else { return nil }
        let id = newId()
        entry += "    const uint32_t v\(id) = g[\(globalAtoms.count)];\n"
        let value = TreeValue(id: id, text: "v\(id)", rep: .value, guess: flow.global(name))
        globalAtoms.append(atom)
        globals[name] = value
        globalIds.insert(value.id)
        // A constant of the program.
        return value.guess == flow.integer ? int(value) : value
    }

    private func closureOffset(_ closure: Closure) -> String {
        switch closure {
        case .root: return "cl"
        case .method(let word): return "W[\(word)]"
        case .value(let v): return "(\(v.text) & ~7u)"
        }
    }

    private func upvalue(_ index: Int) -> TreeValue {
        let key: TreeFacts.Property
        switch active.closure {
        case .root: key = .init(object: -1, name: index)
        case .method(let word): key = .init(object: -2 - word, name: index)
        case .value(let v): key = .init(object: v.id, name: index)
        }
        if let known = current!.facts.upvalues[key] { return known }
        let value = define(.value, "ch_tree_load(cage, \(closureOffset(active.closure)) + \(16 + 4 * index)u)",
                           guess: flow.upvalue(active.function.id, index))
        current!.facts.upvalues[key] = value
        return value
    }

    // MARK: - Classes

    /// The class of the objects of a constructor, or nil when the tree cannot use its objects.
    private func objectClass(_ constructor: Int) -> ObjectClass? {
        if let known = classes[constructor] { return known }
        let fields = flow.fields(ofClass: constructor)
        guard fields.count <= 128 else { return nil }
        var slots: [Int: Int] = [:]
        for (slot, name) in fields.enumerated() { slots[name] = slot }
        let made = ObjectClass(index: classOrder.count, constructor: constructor, slots: slots)
        classes[constructor] = made
        classOrder.append(made)
        return made
    }

    private func constructors(_ guess: ObjectFlow.SetID) -> [Int] {
        flow.items(guess).compactMap { $0.kind == .instance ? $0.a : nil }
    }

    /// The classes that an object with the property `name` can have.
    private func candidates(_ object: TreeValue, field name: Int) -> [Int] {
        if let known = current!.facts.classes[object.id] { return flow.fields(ofClass: known).contains(name) ? [known] : [] }
        let probable = constructors(object.guess).filter { flow.fields(ofClass: $0).contains(name) }
        if !probable.isEmpty { return probable }
        return flow.classes.filter { flow.fields(ofClass: $0).contains(name) }
    }

    /// The one function that a method of a class is.
    private func method(_ name: Int, of constructor: Int) -> Int? {
        guard !flow.fields(ofClass: constructor).contains(name) else { return nil }
        let items = flow.items(flow.property(of: ObjectFlow.Item(.instance, constructor), name))
        return items.count == 1 && items[0].kind == .function ? items[0].a : nil
    }

    private func word(of method: Int, named name: Int, in c: ObjectClass) -> Int {
        if let known = c.methods.first(where: { $0.name == name }) { return known.word }
        c.methods.append((name, method, wordCount))
        wordCount += 1
        return wordCount - 1
    }

    private func checkObject(_ v: TreeValue) {
        guard !current!.facts.objects.contains(v.id) else { return }
        exit(if: "(\(v.text) & 7u) != 0u")
        current!.facts.objects.insert(v.id)
    }

    private func classCheck(_ c: ObjectClass, _ v: TreeValue) -> String {
        "vm->aotHelpers->treeClass(vm, T, T->spec, \(c.index)u, \(v.text))"
    }

    /// Makes sure that the value is an object of the class. Returns the value that the facts about the object have.
    private func check(_ value: TreeValue, is c: ObjectClass, needsPrototype: Bool) -> TreeValue {
        var v = canonical(value)
        let id = c.constructor
        if current!.facts.classes[v.id] != id, flow.singletons.contains(id), let same = current!.facts.singletons[id], same !== v {
            // Probably the object that the tree knows already. One comparison then replaces all other checks and reads.
            exit(if: "\(v.text) != \(same.text)")
            current!.facts.aliases[v.id] = same
            v = same
        }
        let needsClass = current!.facts.classes[v.id] != id
        let needsProto = needsPrototype && current!.facts.prototypes[v.id] != id
        guard needsClass || needsProto else { return v }
        checkObject(v)
        var tests: [String] = []
        if needsClass { tests.append("ch_tree_header(cage, \(v.text)) != T->classes[\(c.index)].header") }
        if needsProto { tests.append("ch_tree_load(cage, \(v.text) + 12u) != T->classes[\(c.index)].proto") }
        exit(if: "(\(tests.joined(separator: " || "))) && !\(classCheck(c, v))")
        current!.facts.classes[v.id] = id
        if needsPrototype { current!.facts.prototypes[v.id] = id }
        if flow.singletons.contains(id) && current!.facts.singletons[id] == nil { current!.facts.singletons[id] = v }
        return v
    }

    /// Runs `body` for each class that the object can have, and then continues with the result of all of them.
    private func dispatch(_ v: TreeValue, _ candidates: [ObjectClass], byPrototype: Bool, body: (ObjectClass) throws -> TreeValue?) rethrows -> TreeValue? {
        checkObject(v)
        let failure = label(checkpoint())
        let from = current!
        let cases = candidates.map { _ in newBlock(from.facts, from.checkpoint) }
        let key = newId()
        write(byPrototype ? "const uint32_t v\(key) = ch_tree_load(cage, \(v.text) + 12u);" : "const uint64_t v\(key) = ch_tree_header(cage, \(v.text));")
        for (c, block) in zip(candidates, cases) { write("if (v\(key) == T->classes[\(c.index)].\(byPrototype ? "proto" : "header")) goto B\(block.id);") }
        for (c, block) in zip(candidates, cases) { write("if (\(classCheck(c, v))) goto B\(block.id);") }
        write("goto \(failure);")
        var results: [(Block, TreeValue)] = []
        let registers = active.registers
        for (c, block) in zip(candidates, cases) {
            current = block
            active.registers = registers
            if byPrototype {
                exit(if: "ch_tree_header(cage, \(v.text)) != T->classes[\(c.index)].header && !\(classCheck(c, v))")
                block.facts.prototypes[v.id] = c.constructor
            }
            block.facts.classes[v.id] = c.constructor
            if let value = try body(c), let end = current { results.append((end, value)) }
        }
        active.registers = registers
        return meetResults(results)
    }

    /// Continues after a call, or after the code for some classes, with the result of the ways that arrive here.
    private func meetResults(_ results: [(Block, TreeValue)]) -> TreeValue? {
        guard !results.isEmpty else {
            current = nil
            return nil
        }
        if results.count == 1 {
            current = results[0].0
            return results[0].1
        }
        let registers = active.registers
        let ins = active.function.insts[active.function.indexOfPc[pc]!]
        let value = meet(results) { i, convert in
            // The state after the instruction, with its result in register A.
            var after = registers
            after[ins.a] = results[i].1
            return self.atEnd(of: results[i].0, pc: ins.pc + ins.len, registers: after, convert)
        }
        current = join(results.map(\.0))
        addFacts(results.map(\.0), pairs: [(value, results.map(\.1))])
        return value
    }

    // MARK: - Properties

    private func property(_ object: TreeValue, _ name: Int) throws -> TreeValue? {
        guard object.rep == .value, object.constant == nil else { return nil }
        let v = canonical(object)
        let known = candidates(v, field: name)
        if known.isEmpty {
            // A method as a value, for a call after it.
            let owners = constructors(v.guess).filter { method(name, of: $0) != nil }
            guard owners.count == 1, let c = objectClass(owners[0]), let function = method(name, of: owners[0]),
                  program.compiled[function] else { return nil }
            _ = check(v, is: c, needsPrototype: true)
            return methodClosure(function, word: word(of: function, named: name, in: c))
        }
        guard known.count <= 4 else { return nil }
        let owners = known.compactMap(objectClass)
        guard owners.count == known.count else { return nil }
        if owners.count == 1 { return field(check(v, is: owners[0], needsPrototype: false), name, owners[0]) }
        if let value = current!.facts.properties[.init(object: v.id, name: name)] { return value }
        let value = dispatch(v, owners, byPrototype: false) { field(v, name, $0) }
        if let value { current!.facts.properties[.init(object: v.id, name: name)] = value }
        return value
    }

    /// The closure of a method that the tables have.
    private func methodClosure(_ function: Int, word: Int) -> TreeValue {
        let value = define(.value, "W[\(word)] | 4u", guess: flow.set([ObjectFlow.Item(.function, function)]), methodWord: word)
        current!.facts.functions[value.id] = function
        return value
    }

    private func field(_ v: TreeValue, _ name: Int, _ c: ObjectClass) -> TreeValue {
        if let known = current!.facts.properties[.init(object: v.id, name: name)] { return known }
        let slot = c.slots[name]!
        if c.usedSlots[name] == nil { c.usedSlots[name] = false }
        let value = define(.value, "ch_tree_load(cage, \(v.text) + \(16 + 4 * slot)u)",
                           guess: flow.ownProperty(of: ObjectFlow.Item(.instance, c.constructor), name))
        if lessons.checksReads {
            exit(if: "(\(value.text) & 7u) == 2u")
            current!.facts.unboxed.insert(value.id)
        }
        current!.facts.properties[.init(object: v.id, name: name)] = value
        return value
    }

    private func setProperty(_ object: TreeValue, _ name: Int, _ value: TreeValue) throws {
        guard object.rep == .value, object.constant == nil else { return leave() }
        let v = canonical(object)
        let known = candidates(v, field: name)
        guard !known.isEmpty, known.count <= 4 else { return leave() }
        let owners = known.compactMap(objectClass)
        guard owners.count == known.count else { return leave() }
        func set(_ object: TreeValue, _ c: ObjectClass) {
            c.usedSlots[name] = true
            store(value, in: object.text, slot: "\(object.text) + \(16 + 4 * c.slots[name]!)u")
        }
        let target: TreeValue
        if owners.count == 1 {
            target = check(v, is: owners[0], needsPrototype: false)
            set(target, owners[0])
        } else {
            target = v
            guard dispatch(v, owners, byPrototype: false, body: { c in
                set(v, c)
                return constant(.undefined)
            }) != nil else { return }
        }
        guard current != nil else { return }
        didStore(names: [name])
        // The same property of another object can be the same slot.
        current!.facts.properties = current!.facts.properties.filter { $0.key.name != name }
        current!.facts.properties[.init(object: target.id, name: name)] = value
    }

    /// Writes a value to a slot of a cell.
    private func store(_ value: TreeValue, in cell: String, slot: String) {
        if value.rep == .double && value.constant == nil {
            if !lessons.checksReads {
                lessons.checksReads = true
                needsRestart = true
            }
            write("if (CH_TREE_STORE_FAILS(!ch_tree_store_f64(cage, \(slot), \(value.text)))) goto \(label(checkpoint()));")
            return endCheckpoint()
        }
        let v = canonical(value)
        let stored = storable(v)
        if stored.constant != nil || v.rep != .value || current!.facts.ints[v.id] != nil {
            write("ch_tree_put(cage, \(slot), \(stored.text));")
        } else {
            write("ch_tree_store(vm, cage, \(cell), \(slot), \(stored.text));")
        }
        endCheckpoint()
    }

    /// Writes down that the code has a store. The facts at the start of all loops around it must allow the store.
    // @ref LLP 0004#call-trees -- the analysis gives only guesses, so it cannot decide which stores a loop has
    private func didStore(names: Set<Int> = [], elements: Bool = false, cells: Bool = false) {
        var a: Activation? = active, position = pc
        while let activation = a {
            for (start, loop) in activation.loops where start <= position && position <= activation.function.loops[start]!.lastPc {
                if names.isSubset(of: loop.effects.names) && (!elements || loop.effects.writesElements) && (!cells || loop.effects.writesCells) { continue }
                var more = TreeEffects()
                (more.names, more.writesElements, more.writesCells) = (names, elements, cells)
                lessons.effects[[activation.function.id, start], default: TreeEffects()].formUnion(more)
                needsRestart = true
            }
            position = activation.callPc
            a = activation.caller
        }
    }

    // MARK: - Arrays

    private func arrayFacts(_ v: TreeValue, forStore: Bool = false) -> TreeFacts.Array? {
        guard v.rep == .value, v.constant == nil else { return nil }
        if var known = current!.facts.arrays[v.id] {
            if forStore && !known.takesStores {
                exit(if: "(cage[\(v.text) + 1u] & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) != 0u")
                known.takesStores = true
                current!.facts.arrays[v.id] = known
            }
            return known
        }
        checkObject(v)
        let id = newId()
        write("uint64_t h\(id); memcpy(&h\(id), cage + \(v.text), 8);")
        exit(if: "(h\(id) & 0xffff\(forStore ? "a0" : "00")ffu) != (CH_CELL_ARRAY | CH_ELEM_PACKED_SV << 16)")
        write("const uint32_t n\(id) = (uint32_t)(h\(id) >> 32), s\(id) = ch_tree_load(cage, \(v.text) + 8u);")
        exit(if: "s\(id) == 0u")
        write("const uint32_t l\(id) = ch_tree_load(cage, s\(id) + 8u), m\(id) = l\(id) < n\(id) ? l\(id) : n\(id);")
        let facts = TreeFacts.Array(storage: "s\(id)", limit: "m\(id)", length: "n\(id)", takesStores: forStore)
        current!.facts.arrays[v.id] = facts
        return facts
    }

    private func element(_ object: TreeValue, _ key: TreeValue) -> TreeValue? {
        let v = canonical(object)
        guard key.rep != .bool, key.constant == nil || key.rep == .int, let array = arrayFacts(v) else { return nil }
        let index = int(key)
        let place = TreeFacts.Property(object: v.id, name: index.id)
        if let known = current!.facts.elements[place] { return known }
        exit(if: "(uint32_t)\(index.text) >= \(array.limit)")
        let value = define(.value, "ch_tree_load(cage, \(array.storage) + 16u + (uint32_t)\(index.text) * 4u)", guess: flow.contents(v.guess))
        exit(if: lessons.checksReads ? "\(value.text) == 7u || (\(value.text) & 7u) == 2u" : "\(value.text) == 7u")
        if lessons.checksReads { current!.facts.unboxed.insert(value.id) }
        current!.facts.elements[place] = value
        return value
    }

    private func setElement(_ object: TreeValue, _ key: TreeValue, _ value: TreeValue) {
        let v = canonical(object)
        guard key.rep != .bool, key.constant == nil || key.rep == .int, let array = arrayFacts(v, forStore: true) else { return leave() }
        let index = int(key)
        exit(if: "(uint32_t)\(index.text) >= \(array.limit)")
        let slot = define(.value, "\(array.storage) + 16u + (uint32_t)\(index.text) * 4u")
        exit(if: "ch_tree_load(cage, \(slot.text)) == 7u && !vm->aotHelpers->treeFillsHole(vm, \(v.text))")
        store(value, in: array.storage, slot: slot.text)
        didStore(elements: true)
        current!.facts.elements = [.init(object: v.id, name: index.id): value]
    }

    // MARK: - Calls

    private func callMethod(_ ins: DecodedInst) throws {
        let name = flow.name(ofAtom: ins.extAtom)
        let receiver = active.registers[ins.b]
        guard receiver.rep == .value, receiver.constant == nil else { return leave() }
        let v = canonical(receiver)
        let args = Array(active.registers[(ins.b + 1)..<(ins.b + 1 + ins.c)])
        var known: [Int]
        if let c = current!.facts.prototypes[v.id] ?? current!.facts.classes[v.id] {
            known = [c]
        } else {
            known = constructors(v.guess)
            if known.isEmpty { known = flow.classes }
        }
        known = known.filter { method(name, of: $0) != nil }
        let owners = known.count <= 6 ? known.compactMap(objectClass) : []
        guard !owners.isEmpty, owners.count == known.count else { return leave() }

        func run(_ this: TreeValue, _ c: ObjectClass) throws -> TreeValue? {
            let function = method(name, of: c.constructor)!
            guard canInline(function) else {
                leave()
                return nil
            }
            let word = word(of: function, named: name, in: c)
            return try inline(function, ins, this: this, args: args, closure: .method(word: word))
        }
        let result: TreeValue?
        if owners.count == 1 {
            result = try run(check(v, is: owners[0], needsPrototype: true), owners[0])
        } else {
            guard owners.contains(where: { canInline(method(name, of: $0.constructor)!) }) else { return leave() }
            result = try dispatch(v, owners, byPrototype: true) { try run(v, $0) }
        }
        if let result { set(ins.a, result) }
    }

    private func call(_ ins: DecodedInst, callee: TreeValue, this: TreeValue?, firstArgument: Int) throws {
        guard callee.rep == .value, callee.constant == nil else { return leave() }
        let items = flow.items(callee.guess)
        guard items.count == 1, items[0].kind == .function, canInline(items[0].a) else { return leave() }
        let function = items[0].a
        if current!.facts.functions[callee.id] == nil {
            exit(if: "(\(callee.text) & 7u) != 4u || ch_tree_load(cage, \(callee.text)) != T->baseFn + \(function)u")
            current!.facts.functions[callee.id] = function
        }
        plainFunctions.insert(function)
        let args = Array(active.registers[firstArgument..<(firstArgument + ins.c)])
        let closure: Closure = callee.methodWord.map { .method(word: $0) } ?? .value(callee)
        if let result = try inline(function, ins, this: this?.constant == .undefined ? nil : this, args: args, closure: closure) { set(ins.a, result) }
    }

    /// The functions that no class has as a method: the tables must know that they are ready.
    private var plainFunctions: Set<Int> = []

    private func canInline(_ id: Int) -> Bool {
        guard active.depth < Self.maxDepth, let function = program.function(id), !function.fn.isTopLevel,
              inlinedWords + function.fn.code.count <= Self.maxInlinedWords else { return false }
        var a: Activation? = active
        while let next = a {
            if next.function.id == id { return false }
            a = next.caller
        }
        return true
    }

    /// Writes the code of a function in the place of a call. Returns its result, or nil when no way comes back.
    private func inline(_ id: Int, _ ins: DecodedInst, this: TreeValue?, args: [TreeValue], closure: Closure) throws -> TreeValue? {
        let function = program.function(id)!
        inlinedWords += function.fn.code.count
        let isInLoop = active.loopDepth > 0 || active.function.loops.contains { $0.key <= ins.pc && ins.pc <= $0.value.lastPc }
        if isInLoop { callsInLoops += 1 }
        var registers = Array(repeating: constant(.undefined), count: Int(function.fn.numRegs))
        for (i, arg) in args.prefix(Int(function.fn.numParams)).enumerated() { registers[i] = arg }
        let caller = active!
        let savedPc = pc
        active = Activation(function: function, caller: caller, dst: ins.a, callPc: ins.pc, resumePc: ins.pc + ins.len, argc: args.count,
                            this: this, closure: closure, registers: registers, loopDepth: caller.loopDepth + (isInLoop ? 1 : 0))
        var frames = 0, words = 0, a: Activation? = active
        while let next = a, next.caller != nil {
            frames += 1
            words += Int(next.function.fn.numRegs)
            a = next.caller
        }
        maxFrames = max(maxFrames, frames)
        maxRegisters = max(maxRegisters, words)
        try run()
        if needsRestart { throw Restart() }
        let results = active.results
        active = caller
        pc = savedPc
        return meetResults(results)
    }

    // MARK: - The C code

    /// The tables and the C function. `loop` is the loop of the tree.
    private func emit(_ loop: Activation.Loop) -> String {
        let name = "\(prefix)_tree_\(root.id)_\(start)"
        var out = ""
        func table(_ suffix: String, _ words: [UInt32]) {
            out += "static const uint32_t \(name)_\(suffix)[\(max(words.count, 1))] = {"
            for (i, w) in words.enumerated() { out += (i % 12 == 0 ? "\n    " : " ") + "\(w)u," }
            out += words.isEmpty ? " 0u };\n" : "\n};\n"
        }

        // The states of the exits. The first word is not used, because exit numbers start at 1.
        var states: [UInt32] = [], starts: [UInt32] = [0], placeOfExit: [UInt32] = [0], end = ""
        for checkpoint in exits {
            starts.append(UInt32(states.count))
            states.append(UInt32(checkpoint.frames.count))
            let pc = checkpoint.frames[0].pc, place = places.firstIndex(of: pc) ?? places.count
            if place == places.count { places.append(pc) }
            placeOfExit.append(UInt32(place))
            var values: [Int: Int] = [:], stores = ""
            func add(_ v: TreeValue, register: Int) {
                let head = UInt32(register)
                if let bits = v.constantBits {
                    states += [head | CH_TREE_VALUE_CONST << 8, bits]
                    return
                }
                use(v)
                let kind: UInt32
                switch v.rep {
                case .value: kind = CH_TREE_VALUE_SV
                case .int: kind = CH_TREE_VALUE_INT
                case .double: kind = CH_TREE_VALUE_F64
                case .bool: kind = CH_TREE_VALUE_BOOL
                }
                let index: Int
                if let known = values[v.id] {
                    index = known
                } else {
                    index = values.count
                    values[v.id] = index
                    stores += " b[\(index)] = \(v.rep == .double ? "ch_f64_to_u64(\(v.text))" : "(uint32_t)\(v.text)");"
                }
                states.append(head | kind << 8 | UInt32(index) << 16)
            }
            for (i, frame) in checkpoint.frames.enumerated() {
                states += [UInt32(frame.function), UInt32(frame.pc), UInt32(frame.dst) | UInt32(frame.argc) << 8 | UInt32(frame.registers.count) << 16]
                if i > 0 {
                    if let this = frame.this { add(this, register: 0) } else { states += [CH_TREE_VALUE_CONST << 8, CH_SV_UNDEFINED] }
                    switch frame.closure {
                    case .method(let word): states.append(CH_TREE_VALUE_WORD << 8 | UInt32(word) << 16)
                    case .value(let v): add(v, register: 0)
                    case .root: states += [CH_TREE_VALUE_CONST << 8, CH_SV_UNDEFINED]
                    }
                }
                for (register, value) in frame.registers { add(value, register: register) }
            }
            bufferSize = max(bufferSize, values.count)
            end += "X\(checkpoint.number!): if (ch_tree_can_repeat(T, hasStores)) goto FAIL;\(stores)"
            end += " ch_tree_count_exit(T, steps, CH_TREE_IS_TEST); return CH_TREE_ENDS + \(ends.count + checkpoint.number!);\n"
        }
        if !exits.isEmpty { end += "FAIL: ch_tree_count_exit(T, steps, CH_TREE_IS_TEST); steps = 0;\n" }
        // The variables of the loop keep the values of the start of a step until its end.
        end += "REPEAT: T->steps += steps;\n"
        for (i, variable) in loop.variables.enumerated() { end += "    b[\(i)] = \(boxed(variable.value));\n" }
        end += "    return CH_TREE_REPEATS;\n"
        bufferSize = max(bufferSize, loop.variables.count)

        for c in classOrder {
            var words: [UInt32] = []
            for (name, isWritten) in c.usedSlots.sorted(by: { c.slots[$0.key]! < c.slots[$1.key]! }) {
                words += [UInt32(flow.atoms[name]!), UInt32(c.slots[name]!) | (isWritten ? CH_TREE_PROP_WRITTEN : 0)]
            }
            for method in c.methods { words += [UInt32(flow.atoms[method.name]!), UInt32(method.function), UInt32(method.word)] }
            table("c\(c.index)", words)
        }
        out += "static const ChTreeClassSpec \(name)_classes[\(max(classOrder.count, 1))] = {\n"
        for c in classOrder { out += "    { \(name)_c\(c.index), \(c.usedSlots.count)u, \(c.methods.count)u },\n" }
        if classOrder.isEmpty { out += "    { NULL, 0u, 0u }\n" }
        out += "};\n"
        table("globals", globalAtoms.map(UInt32.init))
        table("functions", plainFunctions.sorted().map(UInt32.init))
        table("exits", starts)
        table("places", placeOfExit)
        table("states", states)
        out += "static uint32_t \(name)_isOff;\n"
        out += "static const ChTreeSpec \(name)_spec = {\n"
        out += "    \(root.id)u, \(classOrder.count)u, \(wordCount)u, \(globalAtoms.count)u, \(plainFunctions.count)u, CH_TREE_IS_TEST,\n"
        out += "    \(name)_classes, \(name)_globals, \(name)_functions, \(name)_exits, \(name)_states, &\(name)_isOff\n};\n"

        out += "static CH_NOINLINE int32_t \(name)(ChVmState * __restrict vm, uint32_t fnId, uint32_t cl, uint64_t * __restrict b, ChTree **outTree) {\n"
        out += "    uint32_t g[\(max(globalAtoms.count, 1))];\n"
        out += "    ChTree *const T = vm->aotHelpers->treeEnter(vm, &\(name)_spec, fnId, g);\n"
        out += "    if (T == NULL) return CH_TREE_DID_NOT_RUN;\n"
        out += "    *outTree = T;\n"
        out += "    uint8_t *const cage = vm->cageBase;\n"
        out += "    const uint32_t *const W = CH_TREE_WORDS(T, \(classOrder.count)u);\n"
        out += "    uint32_t steps = 0u;\n    int hasStores = 0;\n"
        out += "    (void)cl; (void)W; (void)g; (void)cage; (void)hasStores;\n"
        out += entry
        out += variables
        out += "    goto B0;\n"
        for block in blocks { out += "B\(block.id):;\n" + block.text }
        out += end
        out += "}\n\n"
        return out
    }
}
