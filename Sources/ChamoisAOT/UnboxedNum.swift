import CChamoisABI
import ChamoisCore

/// Guarded direct call target resolved inside an `UnboxedNumSpec`.
enum UnboxedNumCallTarget: Equatable {
    case unboxedFn(targetFnId: Int)
    case mathBuiltin(op: UnboxedMathOp, mathGlobalIC: UInt32, methodIC: UInt32)
}

/// Supported pure IEEE-754 `Math.*` builtins for unboxed C `double` emission.
enum UnboxedMathOp: Hashable {
    case sqrt, abs, floor, ceil, trunc, round
    /// The number of arguments is 2, 3, or 4.
    case min(Int), max(Int)
    case pow2, sin, cos, log, exp, atan2, imul2, clz32

    var arity: Int {
        switch self {
        case .min(let count), .max(let count): return count
        case .pow2, .atan2, .imul2: return 2
        default: return 1
        }
    }

    var nativeFastKindMacro: String {
        switch self {
        case .sqrt: return "CH_NATIVE_FAST_MATH_SQRT"
        case .abs: return "CH_NATIVE_FAST_MATH_ABS"
        case .floor: return "CH_NATIVE_FAST_MATH_FLOOR"
        case .ceil: return "CH_NATIVE_FAST_MATH_CEIL"
        case .trunc: return "CH_NATIVE_FAST_MATH_TRUNC"
        case .round: return "CH_NATIVE_FAST_MATH_ROUND"
        case .min: return "CH_NATIVE_FAST_MATH_MIN"
        case .max: return "CH_NATIVE_FAST_MATH_MAX"
        case .pow2: return "CH_NATIVE_FAST_MATH_POW"
        case .sin: return "CH_NATIVE_FAST_MATH_SIN"
        case .cos: return "CH_NATIVE_FAST_MATH_COS"
        case .log: return "CH_NATIVE_FAST_MATH_LOG"
        case .exp: return "CH_NATIVE_FAST_MATH_EXP"
        case .atan2: return "CH_NATIVE_FAST_MATH_ATAN2"
        case .imul2: return "CH_NATIVE_FAST_MATH_IMUL"
        case .clz32: return "CH_NATIVE_FAST_MATH_CLZ32"
        }
    }

    static func match(name: String, argc: Int) -> UnboxedMathOp? {
        switch (name, argc) {
        case ("sqrt", 1): return .sqrt
        case ("abs", 1): return .abs
        case ("floor", 1): return .floor
        case ("ceil", 1): return .ceil
        case ("trunc", 1): return .trunc
        case ("round", 1): return .round
        case ("min", 2...4): return .min(argc)
        case ("max", 2...4): return .max(argc)
        case ("pow", 2): return .pow2
        case ("sin", 1): return .sin
        case ("cos", 1): return .cos
        case ("log", 1): return .log
        case ("exp", 1): return .exp
        case ("atan2", 2): return .atan2
        case ("imul", 2): return .imul2
        case ("clz32", 1): return .clz32
        default: return nil
        }
    }

    func emitExpr(_ args: [String]) -> String {
        switch self {
        case .sqrt: return "sqrt(\(args[0]))"
        case .abs: return "fabs(\(args[0]))"
        case .floor: return "floor(\(args[0]))"
        case .ceil: return "ceil(\(args[0]))"
        case .trunc: return "trunc(\(args[0]))"
        case .round: return "ch_js_math_round(\(args[0]))"
        case .min: return args.dropFirst().reduce(args[0]) { "ch_js_math_min2(\($0), \($1))" }
        case .max: return args.dropFirst().reduce(args[0]) { "ch_js_math_max2(\($0), \($1))" }
        case .pow2: return "ch_js_math_pow(\(args[0]), \(args[1]))"
        case .sin: return "sin(\(args[0]))"
        case .cos: return "cos(\(args[0]))"
        case .log: return "log(\(args[0]))"
        case .exp: return "exp(\(args[0]))"
        case .atan2: return "atan2(\(args[0]), \(args[1]))"
        case .imul2: return "ch_js_math_imul(\(args[0]), \(args[1]))"
        case .clz32: return "ch_js_math_clz32(\(args[0]))"
        }
    }
}

/// The function that `ownerFnId` calls is in a global variable or in a captured variable (`source`).
struct UnboxedCalleeCheck: Hashable {
    let ownerFnId: Int
    let source: LoopOperand
    let expectedTargetFnId: Int

    /// Whether the check needs the closure of `ownerFnId`.
    var readsClosure: Bool {
        if case .global = source { return false }
        return true
    }
}

struct UnboxedMathCheck: Hashable {
    let ownerFnId: Int
    let mathGlobalIC: UInt32
    let methodIC: UInt32
    let op: UnboxedMathOp
}

/// Pure TypeScript `: number` function (possibly calling other `UnboxedNumSpec` functions or
/// `Math.*` builtins, with loops or recursion) lowered to a direct C `static double` function.
///
/// Soundness: every call site and function entry verifies `!vm->hasFuelLimit`, all argument tags
/// (`ch_is_number`), and every transitive global/Math PIC binding before invoking the C helper.
/// Because an `UnboxedNumSpec` performs zero mutations, allocations, or arbitrary JS calls, no
/// checked global or Math binding can change during execution of its entire call tree.
struct UnboxedNumSpec {
    let fnId: Int
    let numParams: Int
    let numRegs: Int
    let insts: [DecodedInst]
    let consts: [Double]
    let reachable: [Bool]
    let callTargets: [Int: UnboxedNumCallTarget] // pc -> target
    let directCalleeChecks: [UnboxedCalleeCheck]
    let directMathChecks: [UnboxedMathCheck]
    let directCallees: Set<Int>
    /// The other functions that the function calls with `CH_OP_TAIL_CALL`.
    let tailCallees: Set<Int>
    /// The checks of the call tree. A function is the target of a check before it is the owner of one.
    var transitiveCalleeChecks: [UnboxedCalleeCheck] = []
    var transitiveMathChecks: [UnboxedMathCheck] = []
    var isCyclic: Bool = false

    var hasGuards: Bool { !transitiveCalleeChecks.isEmpty || !transitiveMathChecks.isEmpty }
}

enum UnboxedNumOpt {
    private enum ValKind: Equatable {
        case top
        case num
        case bool
        /// `source` is nil for the function itself (the name of a function expression).
        case function(targetFnId: Int, source: LoopOperand?)
        /// The cell of a captured variable.
        case cell(upvalue: Int)
        case globalMath(ic: UInt32)
        /// A property of `Math` that strict code calls with `CH_OP_TAIL_CALL` (`return Math.floor(x)`).
        case mathFunction(name: String, mathIC: UInt32, methodIC: UInt32)
        case bottom

        static func meet(_ a: ValKind, _ b: ValKind) -> ValKind {
            if a == .top { return b }
            if b == .top { return a }
            if a == b { return a }
            return .bottom
        }
    }

    static func analyzeModule(
        _ module: BytecodeModule,
        compiled: [Bool],
        globalCandidates: [String: [Int]],
        upvalCandidates: [Int: [Int: [Int]]]
    ) -> [Int: UnboxedNumSpec] {
        let nf = module.functions.count
        var candidateIds = Set<Int>()
        var decodedById: [Int: [DecodedInst]] = [:]

        for id in 0..<nf where compiled[id] {
            let fn = module.functions[id]
            guard !fn.isClassConstructor && !fn.isTopLevel && fn.generatorKind == 0 &&
                  !fn.hasNonSimpleParams else { continue }
            let np = Int(fn.numParams)
            guard np <= 8 && fn.numRegs <= 32 else { continue }
            let insts = decodeInstructions(fn.code)
            guard !insts.isEmpty && insts.count <= 240 else { continue }
            let hasNumericHints: Bool
            if np > 0 {
                hasNumericHints = fn.paramTypeHints.count >= np &&
                    (0..<np).allSatisfy { fn.paramTypeHints[$0] == .number }
            } else {
                hasNumericHints = fn.returnTypeHint == .number
            }
            if !hasNumericHints {
                // Also specialize untyped JS numeric compute functions (loops, recursion, or
                // multi-op arithmetic/bitwise/Math kernels) behind runtime number-tag guards.
                guard np >= 1 else { continue }
                var arithOps = 0
                var hasLoopOrCall = false
                for ins in insts {
                    switch ins.op {
                    case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                         UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                         UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                         UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                         UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                         UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_NEG.rawValue),
                         UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                         UInt32(CH_OP_DEC_REG.rawValue):
                        arithOps += 1
                    case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                         UInt32(CH_OP_JMP_TRUE.rawValue):
                        if ins.sbx < 0 { hasLoopOrCall = true }
                    case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                        hasLoopOrCall = true
                    default:
                        break
                    }
                }
                guard arithOps >= 2 || hasLoopOrCall else { continue }
            }
            candidateIds.insert(id)
            decodedById[id] = insts
        }

        guard !candidateIds.isEmpty else { return [:] }

        // Fixed-point pruning: a function stays in `specs` iff every reachable instruction and
        // every callee it calls stays in `candidateIds`.
        var specs: [Int: UnboxedNumSpec] = [:]
        var changed = true
        while changed {
            changed = false
            specs.removeAll(keepingCapacity: true)
            for id in candidateIds.sorted() {
                if let spec = analyzeFunction(
                    fn: module.functions[id],
                    fnId: id,
                    insts: decodedById[id]!,
                    module: module,
                    activeCandidates: candidateIds,
                    globalCandidates: globalCandidates,
                    upvalCandidates: upvalCandidates[id] ?? [:]
                ) {
                    specs[id] = spec
                } else {
                    candidateIds.remove(id)
                    changed = true
                }
            }
        }

        // Compute transitive PIC guards and cycle detection (self or mutual recursion).
        var guardPruned = true
        while guardPruned {
            guardPruned = false
            for id in Array(specs.keys) {
                var visited: Set<Int> = [id]
                var queue = [id]
                var next = 0
                var gChecks: [UnboxedCalleeCheck] = []
                var mChecks: [UnboxedMathCheck] = []
                while next < queue.count {
                    let cur = specs[queue[next]]
                    next += 1
                    guard let cur else { continue }
                    gChecks += cur.directCalleeChecks
                    mChecks += cur.directMathChecks
                    for check in cur.directCalleeChecks where visited.insert(check.expectedTargetFnId).inserted {
                        queue.append(check.expectedTargetFnId)
                    }
                }

                // Functions that call each other with tail calls can do this any number of times. A helper would use
                // the C stack for each call, stop at the depth limit, and start again.
                let hasTailCycle = specs[id]?.tailCallees.contains { canReach(id, from: $0, specs: specs) } ?? false
                if gChecks.count + mChecks.count > 12 || hasTailCycle {
                    specs.removeValue(forKey: id)
                    candidateIds.remove(id)
                    guardPruned = true
                    continue
                }

                let cyclic = canReachCycle(from: id, specs: specs)
                specs[id]?.transitiveCalleeChecks = gChecks
                specs[id]?.transitiveMathChecks = mChecks
                specs[id]?.isCyclic = cyclic
            }
            if guardPruned {
                // Remove the callers of the functions that were removed.
                var recheck = true
                while recheck {
                    recheck = false
                    for (id, spec) in specs {
                        if !spec.directCallees.allSatisfy({ specs[$0] != nil }) {
                            specs.removeValue(forKey: id)
                            recheck = true
                        }
                    }
                }
            }
        }

        return specs
    }

    private static func canReach(_ target: Int, from start: Int, specs: [Int: UnboxedNumSpec]) -> Bool {
        var seen: Set<Int> = [start]
        var stack = [start]
        while let id = stack.popLast() {
            if id == target { return true }
            for callee in specs[id]?.directCallees ?? [] where seen.insert(callee).inserted { stack.append(callee) }
        }
        return false
    }

    private static func canReachCycle(from start: Int, specs: [Int: UnboxedNumSpec]) -> Bool {
        // 0 = unvisited, 1 = on current DFS stack, 2 = finished
        var state: [Int: Int] = [:]
        func dfs(_ u: Int) -> Bool {
            state[u] = 1
            if let s = specs[u] {
                for v in s.directCallees where specs[v] != nil {
                    let st = state[v] ?? 0
                    if st == 1 { return true }
                    if st == 0 && dfs(v) { return true }
                }
            }
            state[u] = 2
            return false
        }
        return dfs(start)
    }

    private static func analyzeFunction(
        fn: FunctionBytecode,
        fnId: Int,
        insts: [DecodedInst],
        module: BytecodeModule,
        activeCandidates: Set<Int>,
        globalCandidates: [String: [Int]],
        upvalCandidates: [Int: [Int]]
    ) -> UnboxedNumSpec? {
        let count = insts.count
        let nregs = Int(fn.numRegs)
        let np = Int(fn.numParams)

        var pcToIdx: [Int: Int] = [:]
        pcToIdx.reserveCapacity(count)
        for i in 0..<count { pcToIdx[insts[i].pc] = i }

        var preds = Array(repeating: [Int](), count: count)
        var succs = Array(repeating: [Int](), count: count)
        for i in 0..<count {
            let ins = insts[i]
            switch ins.op {
            case UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue):
                break
            case UInt32(CH_OP_JMP.rawValue):
                guard let t = pcToIdx[ins.pc + ins.len + ins.sbx] else { return nil }
                succs[i].append(t); preds[t].append(i)
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                if i + 1 < count { succs[i].append(i + 1); preds[i + 1].append(i) }
                guard let t = pcToIdx[ins.pc + ins.len + ins.sbx] else { return nil }
                succs[i].append(t); preds[t].append(i)
            case UInt32(CH_OP_ENTER_TRY.rawValue):
                return nil
            default:
                if i + 1 < count { succs[i].append(i + 1); preds[i + 1].append(i) }
            }
        }

        // Reachability from pc 0
        var reachable = Array(repeating: false, count: count)
        var queue = [0]
        reachable[0] = true
        var qHead = 0
        while qHead < queue.count {
            let cur = queue[qHead]; qHead += 1
            for s in succs[cur] where !reachable[s] {
                reachable[s] = true
                queue.append(s)
            }
        }

        var entryState = Array(repeating: ValKind.bottom, count: nregs)
        for r in 0..<np { entryState[r] = .num }
        let topState = Array(repeating: ValKind.top, count: nregs)

        var stateIn = Array(repeating: topState, count: count)
        var stateOut = Array(repeating: topState, count: count)
        stateIn[0] = entryState

        /// A captured variable that gets only one function in the module. The guards check it at run time.
        func capturedFunction(_ u: Int, source: LoopOperand) -> ValKind {
            guard let cands = upvalCandidates[u], cands.count == 1, activeCandidates.contains(cands[0]) else { return .bottom }
            return .function(targetFnId: cands[0], source: source)
        }

        /// The function that a call instruction calls. A method has its receiver in register `b`, the other calls have
        /// the function there.
        func callTarget(_ ins: DecodedInst, _ state: [ValKind]) -> (target: UnboxedNumCallTarget, source: LoopOperand?)? {
            func math(_ name: String, _ mathIC: UInt32, _ methodIC: UInt32) -> (UnboxedNumCallTarget, LoopOperand?)? {
                UnboxedMathOp.match(name: name, argc: ins.c).map { (.mathBuiltin(op: $0, mathGlobalIC: mathIC, methodIC: methodIC), nil) }
            }
            switch state[ins.b] {
            case .function(let target, let source) where ins.op != UInt32(CH_OP_CALL_METHOD.rawValue):
                guard activeCandidates.contains(target), ins.c == Int(module.functions[target].numParams) else { return nil }
                return (.unboxedFn(targetFnId: target), source)
            case .mathFunction(let name, let mathIC, let methodIC) where ins.op == UInt32(CH_OP_TAIL_CALL.rawValue):
                return math(name, mathIC, methodIC)
            case .globalMath(let mathIC) where ins.op == UInt32(CH_OP_CALL_METHOD.rawValue):
                guard Int(ins.extAtom) < module.atoms.count else { return nil }
                return math(module.atoms[Int(ins.extAtom)], mathIC, ins.extIC)
            default:
                return nil
            }
        }

        func transfer(_ ins: DecodedInst, _ inS: [ValKind]) -> [ValKind]? {
            var out = inS
            let a = ins.a, b = ins.b, c = ins.c
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue):
                break
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue):
                out[a] = .num
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                if b == 2 || b == 3 {
                    out[a] = .bool
                } else {
                    out[a] = .bottom
                }
            case UInt32(CH_OP_MOVE.rawValue):
                out[a] = inS[b]
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue):
                if (inS[b] != .num && inS[b] != .top) || (inS[c] != .num && inS[c] != .top) { return nil }
                out[a] = .num
            case UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                if inS[b] != .num && inS[b] != .top { return nil }
                out[a] = .num
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                if inS[a] != .num && inS[a] != .top { return nil }
                out[a] = .num
            case UInt32(CH_OP_NOT.rawValue):
                if inS[b] != .num && inS[b] != .bool && inS[b] != .top { return nil }
                out[a] = .bool
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                if (inS[b] != .num && inS[b] != .top) || (inS[c] != .num && inS[c] != .top) { return nil }
                out[a] = .bool
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                if inS[a] != .num && inS[a] != .bool && inS[a] != .top { return nil }
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                let atomIdx = Int(ins.extAtom)
                guard atomIdx < module.atoms.count else { return nil }
                let atomName = module.atoms[atomIdx]
                if atomName == "Math" {
                    out[a] = .globalMath(ic: ins.extIC)
                } else if let cands = globalCandidates[atomName],
                          cands.count == 1,
                          activeCandidates.contains(cands[0]) {
                    out[a] = .function(targetFnId: cands[0], source: .global(ic: ins.extIC))
                } else {
                    // The read can throw or call a getter, also when nothing uses the value.
                    return nil
                }
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                out[a] = b == 2 ? .function(targetFnId: fnId, source: nil) : .bottom
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                // The next instruction says if the variable has a cell.
                let hasCell = pcToIdx[ins.pc + ins.len].map { insts[$0].op == UInt32(CH_OP_LOAD_CELL.rawValue) && insts[$0].b == a } ?? false
                if hasCell {
                    out[a] = .cell(upvalue: b)
                } else {
                    out[a] = capturedFunction(b, source: .upvalue(b))
                }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                // A read of a variable without a value yet throws, also when nothing uses the value.
                guard case .cell(let u) = inS[b], case .function = capturedFunction(u, source: .upvalueCell(u)) else { return nil }
                out[a] = capturedFunction(u, source: .upvalueCell(u))
            case UInt32(CH_OP_GET_PROP.rawValue):
                guard case .globalMath(let mathIC) = inS[b], Int(ins.extAtom) < module.atoms.count else { return nil }
                out[a] = .mathFunction(name: module.atoms[Int(ins.extAtom)], mathIC: mathIC, methodIC: ins.extIC)
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                guard callTarget(ins, inS) != nil,
                      callArguments(ins).allSatisfy({ inS[$0] == .num || inS[$0] == .top }) else { return nil }
                out[a] = .num
            case UInt32(CH_OP_RET.rawValue):
                if inS[a] != .num && inS[a] != .top { return nil }
            default:
                return nil
            }
            return out
        }

        // Fixed-point forward dataflow
        var changed = true
        var iter = 0
        while changed {
            changed = false
            iter += 1
            if iter > 64 { return nil }
            for i in 0..<count where reachable[i] {
                var merged: [ValKind]
                if i == 0 {
                    merged = entryState
                    for p in preds[0] where reachable[p] {
                        for r in 0..<nregs {
                            merged[r] = ValKind.meet(merged[r], stateOut[p][r])
                        }
                    }
                } else {
                    merged = topState
                    for p in preds[i] where reachable[p] {
                        for r in 0..<nregs {
                            merged[r] = ValKind.meet(merged[r], stateOut[p][r])
                        }
                    }
                }
                guard let out = transfer(insts[i], merged) else { return nil }
                if merged != stateIn[i] || out != stateOut[i] {
                    stateIn[i] = merged
                    stateOut[i] = out
                    changed = true
                }
            }
        }

        // Final strict validation pass + call target collection (ensures no `.top` or `.bottom`
        // inputs remain on any reachable instruction and at least one reachable RET exists).
        var callTargets: [Int: UnboxedNumCallTarget] = [:]
        var directCalleeChecks: [UnboxedCalleeCheck] = []
        var directMathChecks: [UnboxedMathCheck] = []
        var directMathSeen = Set<UnboxedMathCheck>()
        var directCallees = Set<Int>()
        var tailCallees = Set<Int>()
        var sawReachableRet = false

        for i in 0..<count where reachable[i] {
            let ins = insts[i]
            let inS = stateIn[i]
            switch ins.op {
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue),
                 UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                guard inS[ins.b] == .num && inS[ins.c] == .num else { return nil }
            case UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                guard inS[ins.b] == .num else { return nil }
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                guard inS[ins.a] == .num else { return nil }
            case UInt32(CH_OP_NOT.rawValue):
                guard inS[ins.b] == .num || inS[ins.b] == .bool else { return nil }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                guard inS[ins.a] == .num || inS[ins.a] == .bool else { return nil }
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                guard let (target, source) = callTarget(ins, inS), callArguments(ins).allSatisfy({ inS[$0] == .num }) else { return nil }
                callTargets[ins.pc] = target
                switch target {
                case .unboxedFn(let targetFnId):
                    if let source {
                        let check = UnboxedCalleeCheck(ownerFnId: fnId, source: source, expectedTargetFnId: targetFnId)
                        if !directCalleeChecks.contains(check) { directCalleeChecks.append(check) }
                    }
                    // A tail call of the function itself is a loop.
                    if ins.op != UInt32(CH_OP_TAIL_CALL.rawValue) {
                        directCallees.insert(targetFnId)
                    } else if targetFnId != fnId {
                        directCallees.insert(targetFnId)
                        tailCallees.insert(targetFnId)
                    }
                case .mathBuiltin(let op, let mathIC, let methodIC):
                    let check = UnboxedMathCheck(ownerFnId: fnId, mathGlobalIC: mathIC, methodIC: methodIC, op: op)
                    if directMathSeen.insert(check).inserted { directMathChecks.append(check) }
                }
            case UInt32(CH_OP_RET.rawValue):
                guard inS[ins.a] == .num else { return nil }
                sawReachableRet = true
            default:
                break
            }
        }

        guard sawReachableRet else { return nil }

        return UnboxedNumSpec(
            fnId: fnId,
            numParams: np,
            numRegs: nregs,
            insts: insts,
            consts: fn.consts,
            reachable: reachable,
            callTargets: callTargets,
            directCalleeChecks: directCalleeChecks,
            directMathChecks: directMathChecks,
            directCallees: directCallees,
            tailCallees: tailCallees
        )
    }

    // MARK: - C11 Emission

    /// The registers of the arguments of a call.
    private static func callArguments(_ ins: DecodedInst) -> Range<Int> {
        let first = ins.b + (ins.op == UInt32(CH_OP_TAIL_CALL.rawValue) ? 2 : 1)
        return first..<first + ins.c
    }

    private static func signatureHeader(_ spec: UnboxedNumSpec, prefix: String) -> String {
        let storage = spec.isCyclic ? "static CH_LINE_ALIGNED" : spec.insts.count <= 64 ? "static inline" : "static"
        var params: [String] = (0..<spec.numParams).map { "double p\($0)" }
        if spec.isCyclic {
            params.append("int _depth")
            params.append("int *_ovf")
        }
        let paramStr = params.isEmpty ? "void" : params.joined(separator: ", ")
        return "\(storage) double \(prefix)_unboxed_\(spec.fnId)(\(paramStr))"
    }

    static func emitForwardDecl(_ spec: UnboxedNumSpec, prefix: String, into out: inout String) {
        out += "\(signatureHeader(spec, prefix: prefix));\n"
    }

    static func emitHelper(
        _ spec: UnboxedNumSpec,
        allSpecs: [Int: UnboxedNumSpec],
        int64Leaf: Int64LeafSpec?,
        prefix: String,
        into out: inout String
    ) {
        out += "\(signatureHeader(spec, prefix: prefix)) {\n"
        if spec.isCyclic {
            out += "    if (__builtin_expect(_depth <= 0, 0)) { *_ovf = 1; return 0.0; }\n"
        }
        if let int64Leaf {
            // `int64_t` has no -0, so -0 must use the code with `double` values.
            out += "    if (__builtin_expect(p0 >= -32768.0 && p0 <= \(int64Leaf.maxInput).0 && (double)(int32_t)p0 == p0 && ch_f64_to_u64(p0) != UINT64_C(0x8000000000000000), 1)) {\n"
            out += "        return (double)\(prefix)_intleaf_\(spec.fnId)((int64_t)(int32_t)p0);\n"
            out += "    }\n"
        }
        for r in 0..<spec.numRegs {
            if r < spec.numParams {
                out += "    double d\(r) = p\(r);\n"
            } else {
                out += "    double d\(r) = 0.0; (void)d\(r);\n"
            }
        }
        var labelPcs: Set<Int> = []
        for (i, ins) in spec.insts.enumerated() where spec.reachable[i] {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        let loopTops = Set(spec.insts.filter { $0.op == UInt32(CH_OP_JMP.rawValue) && $0.sbx < 0 }.map { $0.pc + $0.len + $0.sbx })
        func isSelfTailCall(_ ins: DecodedInst) -> Bool {
            ins.op == UInt32(CH_OP_TAIL_CALL.rawValue) && spec.callTargets[ins.pc] == .unboxedFn(targetFnId: spec.fnId)
        }
        if zip(spec.insts, spec.reachable).contains(where: { $1 && isSelfTailCall($0) }) { out += "L_un_start:;\n" }
        for (i, ins) in spec.insts.enumerated() where spec.reachable[i] {
            if labelPcs.contains(ins.pc) {
                out += "L_un_\(ins.pc):\n"
                if loopTops.contains(ins.pc) { LoopOpt.emitHelperLoop(spec, allSpecs: allSpecs, loopTopPc: ins.pc, into: &out) }
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                 UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_GET_PROP.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                let bits = spec.consts[ins.bx].bitPattern
                out += "    d\(ins.a) = ch_u64_to_f64(UINT64_C(0x\(String(bits, radix: 16))));\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "    d\(ins.a) = (double)\(ins.sbx);\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                out += "    d\(ins.a) = \(ins.b == 3 ? "1.0" : "0.0");\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if ins.a != ins.b { out += "    d\(ins.a) = d\(ins.b);\n" }
            case UInt32(CH_OP_ADD.rawValue):
                out += "    d\(ins.a) = d\(ins.b) + d\(ins.c);\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "    d\(ins.a) = d\(ins.b) - d\(ins.c);\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "    d\(ins.a) = d\(ins.b) * d\(ins.c);\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "    d\(ins.a) = d\(ins.b) / d\(ins.c);\n"
            case UInt32(CH_OP_MOD.rawValue):
                out += "    d\(ins.a) = fmod(d\(ins.b), d\(ins.c));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    d\(ins.a) = -d\(ins.b);\n"
            case UInt32(CH_OP_NOT.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) == 0.0 || isnan(d\(ins.b))) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_BIT_NOT.rawValue):
                out += "    d\(ins.a) = (double)(~ch_f64_to_i32(d\(ins.b)));\n"
            case UInt32(CH_OP_BIT_AND.rawValue):
                out += "    d\(ins.a) = (double)(ch_f64_to_i32(d\(ins.b)) & ch_f64_to_i32(d\(ins.c)));\n"
            case UInt32(CH_OP_BIT_OR.rawValue):
                out += "    d\(ins.a) = (double)(ch_f64_to_i32(d\(ins.b)) | ch_f64_to_i32(d\(ins.c)));\n"
            case UInt32(CH_OP_BIT_XOR.rawValue):
                out += "    d\(ins.a) = (double)(ch_f64_to_i32(d\(ins.b)) ^ ch_f64_to_i32(d\(ins.c)));\n"
            case UInt32(CH_OP_SHL.rawValue):
                out += "    d\(ins.a) = (double)(int32_t)((uint32_t)ch_f64_to_i32(d\(ins.b)) << (ch_f64_to_u32(d\(ins.c)) & 31u));\n"
            case UInt32(CH_OP_SHR.rawValue):
                out += "    d\(ins.a) = (double)(ch_f64_to_i32(d\(ins.b)) >> (ch_f64_to_u32(d\(ins.c)) & 31u));\n"
            case UInt32(CH_OP_USHR.rawValue):
                out += "    d\(ins.a) = (double)(ch_f64_to_u32(d\(ins.b)) >> (ch_f64_to_u32(d\(ins.c)) & 31u));\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "    d\(ins.a) += 1.0;\n"
            case UInt32(CH_OP_DEC_REG.rawValue):
                out += "    d\(ins.a) -= 1.0;\n"
            case UInt32(CH_OP_LT.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) < d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_LE.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) <= d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_GT.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) > d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_GE.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) >= d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) == d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) != d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_JMP.rawValue):
                out += "    goto L_un_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                out += "    if (d\(ins.a) == 0.0 || isnan(d\(ins.a))) goto L_un_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                out += "    if (d\(ins.a) != 0.0 && !isnan(d\(ins.a))) goto L_un_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                var args = callArguments(ins).map { "d\($0)" }
                if isSelfTailCall(ins) {
                    // Strict code can do this any number of times, so it must not use the C stack.
                    let copies = args.enumerated().map { "double _a\($0.offset) = \($0.element);" } + args.indices.map { "d\($0) = _a\($0);" }
                    out += "    { \(copies.joined(separator: " ")) goto L_un_start; }\n"
                } else if case .mathBuiltin(let op, _, _) = spec.callTargets[ins.pc] {
                    out += "    d\(ins.a) = \(op.emitExpr(args));\n"
                } else if case .unboxedFn(let tid) = spec.callTargets[ins.pc], let calleeSpec = allSpecs[tid] {
                    if calleeSpec.isCyclic { args += ["_depth - 1", "_ovf"] }
                    out += "    d\(ins.a) = \(prefix)_unboxed_\(tid)(\(args.joined(separator: ", ")));\n"
                    if calleeSpec.isCyclic { out += "    if (__builtin_expect(*_ovf, 0)) return 0.0;\n" }
                }
            case UInt32(CH_OP_RET.rawValue):
                out += "    return d\(ins.a);\n"
            default:
                break
            }
        }
        out += "    return 0.0;\n"
        out += "}\n\n"
    }

    /// Emit transitive PIC guards setting `okVar = 0` on any mismatch.
    /// Expects `vm`, `cage`, and `baseFnExpr` (`fp->fnId - curFnId`) in scope. `rootClosure` is the offset of the
    /// closure of `spec`.
    // @ref LLP 0004#numeric-helpers -- one function can have closures with different captured variables
    static func emitTransitiveGuards(
        _ spec: UnboxedNumSpec,
        baseFnExpr: String,
        rootClosure: String,
        okVar: String,
        indent: String,
        into out: inout String
    ) {
        if !spec.hasGuards { return }
        out += "\(indent)uint32_t _ubBase = \(baseFnExpr);\n"
        // The functions whose captured variables the checks read. Each one must always be the same closure.
        let closureOwners = Set(spec.transitiveCalleeChecks.filter(\.readsClosure).map(\.ownerFnId))
        for id in closureOwners.sorted() {
            out += "\(indent)uint32_t _ubCl\(id) = \(id == spec.fnId ? rootClosure : "0u");\n"
        }
        var known: Set<Int> = [spec.fnId]
        for (i, check) in spec.transitiveCalleeChecks.enumerated() {
            let target = check.expectedTargetFnId
            out += "\(indent)if (__builtin_expect(\(okVar), 1)) {\n"
            if case .global(let ic) = check.source {
                out += "\(indent)    ChPic4 *_gics\(i) = vm->funcs[_ubBase + \(check.ownerFnId)u].ics;\n"
                out += "\(indent)    uint64_t _ugv\(i) = CH_ETAG_UNDEFINED;\n"
                out += "\(indent)    if (__builtin_expect(_gics\(i) == NULL || !ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &_gics\(i)[\(ic)], &_ugv\(i)), 0)) \(okVar) = 0;\n"
            } else {
                check.source.emitLoad(into: "_ugv\(i)", ok: okVar, closure: "_ubCl\(check.ownerFnId)", indent: indent + "    ", to: &out)
            }
            var condition = "!ch_is_closure(_ugv\(i)) || ch_closure_fn_id(cage, _ugv\(i)) != _ubBase + \(target)u"
            var update = ""
            if closureOwners.contains(target) {
                if known.insert(target).inserted {
                    update = " else _ubCl\(target) = ch_as_ptr(_ugv\(i));"
                } else {
                    condition += " || ch_as_ptr(_ugv\(i)) != _ubCl\(target)"
                }
            }
            out += "\(indent)    if (__builtin_expect(\(condition), 0)) { \(okVar) = 0; }\(update)\n"
            out += "\(indent)}\n"
        }
        for (i, mc) in spec.transitiveMathChecks.enumerated() {
            out += "\(indent)if (__builtin_expect(\(okVar), 1)) {\n"
            out += "\(indent)    ChPic4 *_mics\(i) = vm->funcs[_ubBase + \(mc.ownerFnId)u].ics;\n"
            out += "\(indent)    uint64_t _mgv\(i) = CH_ETAG_UNDEFINED, _mfv\(i) = CH_ETAG_UNDEFINED; uint32_t _macc\(i) = 0;\n"
            out += "\(indent)    if (__builtin_expect(_mics\(i) == NULL || !ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &_mics\(i)[\(mc.mathGlobalIC)], &_mgv\(i)) || ch_aot_get_method(vm, cage, vm->picEpoch, _mgv\(i), &_mics\(i)[\(mc.methodIC)], &_mfv\(i), &_macc\(i)) != 1 || !ch_is_native_fast_kind(cage, _mfv\(i), \(mc.op.nativeFastKindMacro)), 0)) { \(okVar) = 0; }\n"
            out += "\(indent)}\n"
        }
    }

    /// Emit direct unboxed entry guard at the top of `prefix_fn_<fnId>`.
    static func emitEntryGuard(_ spec: UnboxedNumSpec, prefix: String, into out: inout String) {
        var condParts = ["!vm->hasFuelLimit", "vm->debugFlags == 0"]
        for i in 0..<spec.numParams {
            condParts.append("ch_is_number(r\(i))")
        }
        out += "    /* Unboxed numeric entry guard (100% sound via runtime tag, debug & PIC checks) */\n"
        out += "    if (__builtin_expect(\(condParts.joined(separator: " && ")), 1)) {\n"
        let hasGuards = spec.hasGuards
        if hasGuards {
            out += "        int _ubOk = 1;\n"
            emitTransitiveGuards(spec, baseFnExpr: "_curFnId - \(spec.fnId)u", rootClosure: "_curClOff", okVar: "_ubOk", indent: "        ", into: &out)
            out += "        if (__builtin_expect(_ubOk, 1)) {\n"
        }
        let bodyIndent = hasGuards ? "            " : "        "
        var args = (0..<spec.numParams).map { "ch_u64_to_f64(r\($0))" }
        if spec.isCyclic {
            out += "\(bodyIndent)int _ubOvf = 0;\n"
            args.append("250")
            args.append("&_ubOvf")
            out += "\(bodyIndent)double _ubRes = \(prefix)_unboxed_\(spec.fnId)(\(args.joined(separator: ", ")));\n"
            out += "\(bodyIndent)if (__builtin_expect(!_ubOvf, 1)) { CH_RET_OK(ch_f64_to_u64(_ubRes)); }\n"
        } else {
            out += "\(bodyIndent)CH_RET_OK(ch_f64_to_u64(\(prefix)_unboxed_\(spec.fnId)(\(args.joined(separator: ", ")))));\n"
        }
        if hasGuards {
            out += "        }\n"
        }
        out += "    }\n\n"
    }
}
