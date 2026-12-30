import CChamoisABI
import ChamoisCore

/// `async` functions, generators, and async generators.
///
/// The parser changes the body of such a function into a small outer function and a step function:
///
///     function f(a) {                          function* g(a) {
///         const p = <new promise>;                 return __ch_make_generator((cmd, arg) => { body });
///         ((value, isThrow) => { body })();    }
///         return p;
///     }
///
/// The step function is an arrow function with the unchanged body, so `this`, `arguments`, `super`,
/// and `new.target` have their usual meaning. The compiler emits the body with the same code as the
/// body of any other function. At each `await` and `yield` the step function returns, and the next
/// call of it continues there:
///
///   - `emitSuspension` writes a jump at each suspension point. The code after it finds the new
///     values in the parameters r0 and r1.
///   - `finishStep` finds the registers that the code needs after each suspension point
///     (RegisterFlow.swift). It adds code that saves them in cells before the function returns, code
///     that restores them, and a jump table at the start of the function that goes to that code.
///
/// @ref LLP 0007#resumable-functions -- registers, not variables, are the state of a suspended function
enum ResumableFunctions {
    enum Kind {
        case async, generator, asyncGenerator

        /// The name of the step function. Script code cannot read it.
        var stepName: String {
            switch self {
            case .async: return "$ch_a_step"
            case .generator: return "$ch_g_step"
            case .asyncGenerator: return "$ch_h_step"
            }
        }

        init?(stepName: String) {
            switch stepName {
            case "$ch_a_step": self = .async
            case "$ch_g_step": self = .generator
            case "$ch_h_step": self = .asyncGenerator
            default: return nil
            }
        }
    }

    // MARK: - Lowering

    /// The body of an `async` function, method, or arrow function. `preamble` has the statements for
    /// default values and destructuring of the parameters.
    static func lowerAsync(preamble: [Stmt] = [], body: [Stmt]) -> [Stmt] {
        var (out, rest) = splitDirectives(body)
        if !preamble.isEmpty {
            out.append(.tryCatch(
                tryBody: [.varDecl(kind: .varKind, name: "__ch_param_scope_start", initExpr: nil)]
                    + preamble
                    + [.varDecl(kind: .varKind, name: "__ch_param_scope_end", initExpr: nil)],
                catchVar: "$ch_a_pe",
                catchBody: [.returnStmt(.call(.identifier("__ch_promise_reject"), [.identifier("$ch_a_pe")]))],
                finallyBody: nil
            ))
            out.append(.varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil))
        }
        guard containsSuspension(rest) else {
            // No step function: a `return` in this `try` returns a new promise that is resolved with
            // its value (`FuncBuilder.returnsPromise`). The function declarations stay outside.
            func isFunction(_ s: Stmt) -> Bool { if case .funcDecl = s { return true }; return false }
            out += rest.filter(isFunction)
            rest.removeAll(where: isFunction)
            rest.append(.returnStmt(nil))
            out.append(.tryCatch(
                tryBody: rest,
                catchVar: promiseBodyCatchName,
                catchBody: [.returnStmt(.call(.identifier("__ch_promise_reject"), [.identifier(promiseBodyCatchName)]))],
                finallyBody: nil,
                keepOuterScope: true
            ))
            return out
        }
        out.append(.varDecl(kind: .constKind, name: promiseName, initExpr: .call(.identifier("__ch_async_promise"), [])))
        out.append(.expr(.call(stepFunction(.async, params: ["$ch_a_v", "$ch_a_throw"], body: rest), [])))
        out.append(.returnStmt(.identifier(promiseName)))
        return out
    }

    /// The body of a generator function or method.
    static func lowerGenerator(preamble: [Stmt], body: [Stmt], isAsync: Bool) -> [Stmt] {
        var (out, rest) = splitDirectives(body)
        if !preamble.isEmpty {
            out += preamble
            out.append(.varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil))
        }
        let step = stepFunction(isAsync ? .asyncGenerator : .generator, params: ["$ch_g_cmd", "$ch_g_arg"], body: rest)
        let make = isAsync ? "__ch_make_async_generator" : "__ch_make_generator"
        out.append(.returnStmt(.call(.identifier(make), [step])))
        return out
    }

    /// The promise of an `async` function with a step function.
    static let promiseName = "__ch_a_p"
    /// The `catch` parameter of the `try` around the body of an `async` function without `await`.
    static let promiseBodyCatchName = "$ch_a_err"

    private static func stepFunction(_ kind: Kind, params: [String], body: [Stmt]) -> Expr {
        .functionExpr(name: kind.stepName, params: params, body: body, isArrow: true, isNonConstructor: true)
    }

    /// Splits off the directives (`"use strict"`), so that they stay at the start of the outer
    /// function. A source position marker can stand before each of them.
    private static func splitDirectives(_ body: [Stmt]) -> (directives: [Stmt], rest: [Stmt]) {
        var end = 0
        var i = 0
        while i < body.count {
            if case .sourcePos = body[i] { i += 1; continue }
            guard case .expr(.string) = body[i] else { break }
            i += 1
            end = i
        }
        return (Array(body[..<end]), Array(body[end...]))
    }

    /// The index of the statement with the step function in the body that `lowerAsync` or
    /// `lowerGenerator` returned, nil for each other function body.
    static func stepStatement(in body: [Stmt]) -> Int? {
        func isStep(_ e: Expr) -> Bool {
            guard case .functionExpr(let name?, _, _, _, _, true, _, _, _, _, _, _, _) = e else { return false }
            return Kind(stepName: name) != nil
        }
        for i in body.indices.suffix(2) {
            switch body[i] {
            case .expr(.call(let callee, _)) where isStep(callee): return i
            case .returnStmt(.some(.call(.identifier, let args))) where args.count == 1 && isStep(args[0]): return i
            default: continue
            }
        }
        return nil
    }

    // MARK: - Syntax tree queries

    /// Whether the statements have an `await`, a `yield`, or a `for await` that belongs to the
    /// function itself (not to a function in it).
    static func containsSuspension(_ stmts: [Stmt]) -> Bool {
        var found = false
        func visitClass(_ superClass: Expr?, _ methods: [ClassMethod], _ fields: [ClassField]) {
            // The heritage and the computed names of a class run in the function around it.
            if let superClass { visit(superClass) }
            for m in methods { if let k = m.keyExpr { visit(k) } }
            for f in fields { if let k = f.keyExpr { visit(k) } }
        }
        func onExpr(_ e: Expr) -> Bool {
            switch e {
            case .awaitExpr, .yieldExpr: found = true
            case .classExpr(_, let superClass, _, let methods, let fields, _, _): visitClass(superClass, methods, fields)
            default: break
            }
            return !found
        }
        func onStmt(_ s: Stmt) -> Bool {
            switch s {
            case .forAwaitOfStmt: found = true
            case .classDecl(_, let superClass, _, let methods, let fields, _, _): visitClass(superClass, methods, fields)
            default: break
            }
            return !found
        }
        func visit(_ e: Expr) { srVisitExpr(e, intoFunctions: false, onExpr: onExpr, onStmt: onStmt) }
        for s in stmts where !found { srVisitStmt(s, intoFunctions: false, onExpr: onExpr, onStmt: onStmt) }
        return found
    }

    /// The names that functions and classes in the statements refer to or declare.
    static func namesInNestedFunctions(_ stmts: [Stmt]) -> Set<String> {
        var names: Set<String> = []
        for s in stmts {
            srVisitStmt(s, intoFunctions: false, onExpr: { e in
                switch e {
                case .functionExpr, .classExpr:
                    srDeepNames(e, into: &names)
                    return false
                default:
                    return true
                }
            }, onStmt: { s in
                switch s {
                case .funcDecl, .classDecl:
                    srDeepNamesStmt(s, into: &names)
                    return false
                default:
                    return true
                }
            })
        }
        return names
    }

    /// Whether the evaluation of the expression can read `name`. It does not look into functions,
    /// and it returns true for each class, because computed names in a class run here.
    static func usesIdentifier(_ name: String, in expr: Expr) -> Bool {
        var found = false
        srVisitExpr(expr, intoFunctions: false, onExpr: { e in
            switch e {
            case .identifier(name), .classExpr: found = true
            default: break
            }
            return !found
        }, onStmt: { _ in !found })
        return found
    }
}

/// The state of the compiler for one step function.
struct StepState {
    let kind: ResumableFunctions.Kind
    var suspensions: [SuspensionPoint] = []
    /// Where the code of the body starts, after the handler of an `async` function.
    var bodyStart = 0
    /// Leaves room for long jumps at the suspension points (see `finishStep`).
    var reservesLongJumps = false

    /// The code for a `return` that comes from the caller of a generator (`generator.return(v)`).
    /// The `yield`s of one `try` statement and loop share it.
    struct ReturnPath {
        /// The register with the value to return.
        let reg: UInt8
        /// Where the code awaits the value first (async generators).
        let awaitEntry: Int
        let entry: Int
    }
    struct ReturnKey: Hashable {
        let tryId: Int
        let loopId: Int
    }
    var returnPaths: [ReturnKey: ReturnPath] = [:]
}

/// The code of a step function is longer than one jump can cross. `compileFunction` compiles the
/// function again and reserves room for long jumps.
struct StepNeedsLongJumps: Error {}

extension JSCompiler {
    // MARK: - Start and end of a step function

    /// Declares the parameters of the outer function in the step function and, for an `async`
    /// function, emits the handler that rejects the promise.
    ///
    /// Each parameter that the body uses becomes a local variable of the step function with the
    /// value of the parameter. This is possible when no other code can see a change of the
    /// parameters. If other code can (`sharesParamsWithStep`), the step function uses the variables of
    /// the outer function.
    @inline(never)
    func beginStep(_ kind: ResumableFunctions.Kind, body: [Stmt], reservesLongJumps: Bool, fb: FuncBuilder) throws {
        fb.step = StepState(kind: kind, reservesLongJumps: reservesLongJumps)
        if kind == .async {
            let excReg = try fb.allocReg()
            let enterPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            let jmpBody = fb.emit(Insn.asbx(CH_OP_JMP, sbx: 0))
            fb.patchJump(at: enterPc, target: fb.code.count)
            let tmp = try fb.allocReg()
            fb.addLocal(.init(name: "$ch_a_err", reg: excReg, isBoxed: false, isConst: true, declKind: .constKind, depth: 0))
            try emitExpr(.call(.identifier("__ch_async_reject"), [.identifier(ResumableFunctions.promiseName), .identifier("$ch_a_err")]), into: tmp, fb: fb)
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmp, b: 0))
            fb.emit(Insn.abc(CH_OP_RET, a: tmp))
            fb.nextReg = tmp
            fb.patchJump(at: jmpBody, target: fb.code.count)
            fb.pushTry()
        }
        fb.step?.bodyStart = fb.code.count

        guard let outer = fb.parent else { return }
        let params = Self.outerParamNames(outer)
        guard !params.isEmpty else { return }
        var declared = Set(Self.collectHoistedVars(in: body))
        for stmt in body {
            if case .funcDecl(let name, _, _, _, _, _, _, _, _, _) = stmt { declared.insert(name) }
        }
        var copied = declared
        if outer.sharesParamsWithStep {
            if !outer.hasParamBodySplit {
                // `var a` and `function a() {}` do not make a new variable for a parameter `a`.
                fb.sharedParams = declared.intersection(params)
                return
            }
        } else if emitDebugLocals {
            // The debugger shows all parameters.
            copied.formUnion(params)
        } else {
            for stmt in body { srDeepNamesStmt(stmt, into: &copied) }
        }
        for name in params where copied.contains(name) {
            guard let uv = fb.resolveUpvalue(name) else { continue }
            let r = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: r, b: uv.index))
            if uv.isBoxed { fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: r, b: r)) }
            let boxed = fb.shouldBox(name)
            if boxed {
                let tmp = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: tmp, b: r))
                fb.emit(Insn.abc(CH_OP_MOVE, a: r, b: tmp))
                fb.nextReg = tmp
            }
            fb.addLocal(.init(name: name, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0, isParam: true))
        }
    }

    /// The parameters of the outer function of a step function, the names that its parameters
    /// bind, and `arguments`.
    static func outerParamNames(_ outer: FuncBuilder) -> [String] {
        outer.locals.filter {
            $0.depth == 0 && $0.declKind == .varKind && !$0.name.hasPrefix("__ch_") && !$0.name.hasPrefix("$ch_")
        }.map(\.name)
    }

    /// The end of the body, where a function returns undefined.
    func endStep(fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let r = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
        try emitAbruptTryCleanup(targetLoopIdx: -1, fb: fb)
        try emitStepCompletion(r, fb: fb)
        if fb.step?.kind == .async { fb.tryStack.removeLast() }
        fb.nextReg = saved
    }

    /// `return expr` in a step function.
    @inline(never)
    func emitStepReturn(_ expr: Expr?, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let r = try fb.allocReg()
        if let expr {
            if fb.step?.kind == .asyncGenerator {
                try emitAwait(into: r, fb: fb) { try self.emitExpr(expr, into: $0, fb: fb) }
            } else {
                try emitExpr(expr, into: r, fb: fb)
            }
        } else {
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
        }
        try emitAbruptTryCleanup(targetLoopIdx: -1, fb: fb)
        try emitStepCompletion(r, fb: fb)
        fb.nextReg = saved
    }

    /// Ends the async function or generator with the value in `reg`.
    private func emitStepCompletion(_ reg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let tmp = try fb.allocReg()
        if fb.step?.kind == .async {
            try emitHelperCall("__ch_async_resolve", [.name(ResumableFunctions.promiseName), .reg(reg)], into: tmp, fb: fb)
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmp, b: 0))
        } else {
            try emitResultObject(value: reg, "done", true, into: tmp, fb: fb)
        }
        fb.emit(Insn.abc(CH_OP_RET, a: tmp))
        fb.nextReg = saved
    }

    // MARK: - Await

    /// Awaits the value that `operand` writes into the register it gets, and writes the result to `dst`.
    func emitAwait(into dst: UInt8, fb: FuncBuilder, operand: (UInt8) throws -> Void) throws {
        let saved = fb.nextReg
        if fb.step?.kind == .async {
            // `__ch_await_then(value, <this step function>)`. The step function gets `(value)` or
            // `(reason, true)`.
            let base = try fb.allocContiguous(3)
            try operand(base &+ 1)
            try emitExpr(.identifier("__ch_await_then"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: base &+ 2, b: 2))
            fb.emit(Insn.abc(CH_OP_CALL, a: base, b: base, c: 2))
            emitSuspension(result: base, fb: fb)
            fb.nextReg = saved
            let jmpOk = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: 1, sbx: 0))
            fb.emit(Insn.abc(CH_OP_THROW, a: 0))
            fb.patchJump(at: jmpOk, target: fb.code.count)
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: 0))
        } else {
            // The generator's queue awaits the value of `{ value, __ch_await: true }`. The command
            // is 0 for a value and not 0 for a rejection.
            let base = try fb.allocContiguous(2)
            try operand(base)
            try emitResultObject(value: base, "__ch_await", true, into: base &+ 1, fb: fb)
            emitSuspension(result: base &+ 1, fb: fb)
            fb.nextReg = saved
            let jmpOk = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: 0, sbx: 0))
            fb.emit(Insn.abc(CH_OP_THROW, a: 1))
            fb.patchJump(at: jmpOk, target: fb.code.count)
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: 1))
        }
    }

    @inline(never)
    func emitAwaitExpr(_ operand: Expr, into dst: UInt8, fb: FuncBuilder) throws {
        guard let kind = fb.step?.kind, kind != .generator else {
            throw CompileError.codegenError("SyntaxError: 'await' is only valid in async functions")
        }
        try emitAwait(into: dst, fb: fb) { try self.emitExpr(operand, into: $0, fb: fb) }
    }

    private func emitAwait(_ reg: UInt8, into dst: UInt8, fb: FuncBuilder) throws {
        try emitAwait(into: dst, fb: fb) { fb.emit(Insn.abc(CH_OP_MOVE, a: $0, b: reg)) }
    }

    /// Calls a helper and awaits the value that it returns.
    private func emitAwaitedHelperCall(_ name: String, _ args: [HelperArg], into dst: UInt8, fb: FuncBuilder) throws {
        try emitAwait(into: dst, fb: fb) { try self.emitHelperCall(name, args, into: $0, fb: fb) }
    }

    /// The step function returns the value in `result` here and continues with the next call.
    private func emitSuspension(result: UInt8, fb: FuncBuilder) {
        var debugRegs: [UInt8] = []
        if fb.trackDebugLocals {
            // A register of an uninitialized `let` can hold the TDZ value, which LOAD_CELL rejects.
            debugRegs = fb.locals.filter { $0.debugLocalIdx >= 0 && ($0.isBoxed || !$0.isUninitialized) }.map(\.reg)
        }
        let reserved = fb.step?.reservesLongJumps == true ? Self.longJumpWords - 1 : 0
        let pc = fb.emit(Insn.asbx(CH_OP_JMP, sbx: Int16(reserved)))
        for _ in 0..<reserved { fb.emit(Insn.abc(CH_OP_NOP)) }
        fb.step?.suspensions.append(SuspensionPoint(jumpPc: pc, result: result, debugRegs: debugRegs))
    }

    // MARK: - Yield

    @inline(never)
    func emitYieldExpr(_ operand: Expr?, delegate: Bool, into dst: UInt8, fb: FuncBuilder) throws {
        guard let kind = fb.step?.kind, kind != .async else {
            throw CompileError.codegenError("SyntaxError: 'yield' is only valid in generator functions")
        }
        let saved = fb.nextReg
        defer { fb.nextReg = saved }
        if delegate {
            if kind == .asyncGenerator {
                try emitAsyncYieldDelegate(operand ?? .undefined, into: dst, fb: fb)
            } else {
                try emitYieldDelegate(operand ?? .undefined, into: dst, fb: fb)
            }
            return
        }
        let base = try fb.allocContiguous(2)
        if kind == .asyncGenerator {
            try emitAwait(into: base, fb: fb) { try self.emitExpr(operand ?? .undefined, into: $0, fb: fb) }
        } else {
            try emitExpr(operand ?? .undefined, into: base, fb: fb)
        }
        try emitResultObject(value: base, "done", false, into: base &+ 1, fb: fb)
        emitSuspension(result: base &+ 1, fb: fb)
        // r0 is the command (0: next, 1: return, 2: throw), and r1 is its value.
        let jmpNext = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: 0, sbx: 0))
        let jmpReturn = try emitJumpUnlessThrowCommand(fb: fb)
        fb.emit(Insn.abc(CH_OP_THROW, a: 1))
        fb.patchJump(at: jmpReturn, target: fb.code.count)
        try emitResumedReturn(1, awaitsValue: kind == .asyncGenerator, fb: fb)
        fb.patchJump(at: jmpNext, target: fb.code.count)
        fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: 1))
    }

    /// Jumps when the command in r0 is not 2 (throw).
    private func emitJumpUnlessThrowCommand(fb: FuncBuilder) throws -> Int {
        let tmp = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: tmp, sbx: 2))
        fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: tmp, b: 0, c: tmp))
        fb.nextReg = tmp
        return fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: tmp, sbx: 0))
    }

    /// `return` with the value in `reg` at a `yield`: runs the `finally` blocks, closes the
    /// iterators, and ends the generator. Two `yield`s in the same `try` statement and loop do the
    /// same, so the second one jumps to the code of the first one.
    private func emitResumedReturn(_ reg: UInt8, awaitsValue: Bool, fb: FuncBuilder) throws {
        guard let step = fb.step else { return }
        let saved = fb.nextReg
        let key = StepState.ReturnKey(
            tryId: fb.tryStack.last?.id ?? 0,
            loopId: fb.loopStack.last { $0.iterReg != nil }?.id ?? 0
        )
        if let path = step.returnPaths[key], fb.code.count - path.awaitEntry < 30_000 {
            fb.emit(Insn.abc(CH_OP_MOVE, a: path.reg, b: reg))
            let jmp = fb.emit(Insn.asbx(CH_OP_JMP, sbx: 0))
            fb.patchJump(at: jmp, target: awaitsValue ? path.awaitEntry : path.entry)
            return
        }
        let position = fb.positions.last
        let r = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_MOVE, a: r, b: reg))
        let jmpEntry = !awaitsValue && step.kind == .asyncGenerator ? fb.emit(Insn.asbx(CH_OP_JMP, sbx: 0)) : nil
        let awaitEntry = fb.code.count
        if step.kind == .asyncGenerator { try emitAwait(r, into: r, fb: fb) }
        let entry = fb.code.count
        if let jmpEntry { fb.patchJump(at: jmpEntry, target: entry) }
        fb.step?.returnPaths[key] = .init(reg: r, awaitEntry: awaitEntry, entry: entry)
        try emitAbruptTryCleanup(targetLoopIdx: -1, fb: fb)
        try emitStepCompletion(r, fb: fb)
        // The code after this belongs to the statement with the `yield` again.
        if let position { fb.notePosition(line: position.line, column: position.column) }
        fb.nextReg = saved
    }

    /// `yield* iterable` in a generator.
    private func emitYieldDelegate(_ iterable: Expr, into dst: UInt8, fb: FuncBuilder) throws {
        let iter = try fb.allocReg()
        try emitExpr(.call(.identifier("__ch_get_iter"), [iterable]), into: iter, fb: fb)
        let next = try fb.allocReg()
        emitGetProp("next", of: iter, into: next, fb: fb)
        let step = try fb.allocReg()
        let tmp = try fb.allocReg()
        try emitHelperCall("__ch_iter_step_arg", [.reg(iter), .reg(next), .undefined], into: step, fb: fb)

        let check = fb.code.count
        emitGetProp("done", of: step, into: tmp, fb: fb)
        let jmpFinished = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: tmp, sbx: 0))
        let yield = fb.code.count
        // The result object of the inner iterator goes to the caller without a change.
        emitSuspension(result: step, fb: fb)
        let jmpNext = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: 0, sbx: 0))
        let jmpReturn = try emitJumpUnlessThrowCommand(fb: fb)
        try emitHelperCall("__ch_iter_throw_or_close", [.reg(iter), .reg(1)], into: step, fb: fb)
        emitJump(to: check, fb: fb)

        fb.patchJump(at: jmpReturn, target: fb.code.count)
        try emitHelperCall("__ch_iter_return_or_done", [.reg(iter), .reg(1)], into: step, fb: fb)
        // undefined: the inner iterator has no `return` method.
        let jmpHasStep = try emitJumpUnlessUndefined(step, fb: fb)
        try emitResumedReturn(1, awaitsValue: false, fb: fb)
        fb.patchJump(at: jmpHasStep, target: fb.code.count)
        emitGetProp("done", of: step, into: tmp, fb: fb)
        emitJump(CH_OP_JMP_FALSE, a: tmp, to: yield, fb: fb)
        emitGetProp("value", of: step, into: tmp, fb: fb)
        try emitResumedReturn(tmp, awaitsValue: false, fb: fb)

        fb.patchJump(at: jmpNext, target: fb.code.count)
        try emitHelperCall("__ch_iter_step_arg", [.reg(iter), .reg(next), .reg(1)], into: step, fb: fb)
        emitJump(to: check, fb: fb)

        fb.patchJump(at: jmpFinished, target: fb.code.count)
        emitGetProp("value", of: step, into: dst, fb: fb)
    }

    /// `yield* iterable` in an async generator (ES 15.5.5, with `Await` after each call of a method).
    private func emitAsyncYieldDelegate(_ iterable: Expr, into dst: UInt8, fb: FuncBuilder) throws {
        let iter = try fb.allocReg()
        try emitExpr(.call(.identifier("__ch_get_async_iter"), [iterable]), into: iter, fb: fb)
        let next = try fb.allocReg()
        emitGetProp("next", of: iter, into: next, fb: fb)
        let step = try fb.allocReg()
        let arg = try fb.allocReg()
        let method = try fb.allocReg()
        let tmp = try fb.allocReg()
        /// `step = Await(method.call(iter, arg))`, and a check that it is an object.
        func callStep(_ fn: UInt8, _ args: [HelperArg]) throws {
            try emitAwaitedHelperCall("__ch_async_call_method", [.reg(iter), .reg(fn)] + args, into: step, fb: fb)
            try emitHelperCall("__ch_async_iter_step_check", [.reg(step)], into: step, fb: fb)
        }
        try callStep(next, [.undefined])

        let check = fb.code.count
        emitGetProp("done", of: step, into: tmp, fb: fb)
        let jmpFinished = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: tmp, sbx: 0))
        let yield = fb.code.count
        emitGetProp("value", of: step, into: tmp, fb: fb)
        try emitResultObject(value: tmp, "done", false, into: step, fb: fb)
        emitSuspension(result: step, fb: fb)
        let jmpNext = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: 0, sbx: 0))
        fb.emit(Insn.abc(CH_OP_MOVE, a: arg, b: 1))
        let jmpReturn = try emitJumpUnlessThrowCommand(fb: fb)

        // throw
        let throwBranch = fb.code.count
        try emitHelperCall("__ch_async_get_method", [.reg(iter), .string("throw")], into: method, fb: fb)
        let jmpHasThrow = try emitJumpUnlessUndefined(method, fb: fb)
        try emitHelperCall("__ch_async_get_method", [.reg(iter), .string("return")], into: method, fb: fb)
        let jmpHasReturn = try emitJumpUnlessUndefined(method, fb: fb)
        let jmpTypeError = fb.emit(Insn.asbx(CH_OP_JMP, sbx: 0))
        fb.patchJump(at: jmpHasReturn, target: fb.code.count)
        try callStep(method, [])
        fb.patchJump(at: jmpTypeError, target: fb.code.count)
        try emitExpr(.newExpr(.identifier("TypeError"), [.string("The iterator does not provide a 'throw' method")]), into: tmp, fb: fb)
        fb.emit(Insn.abc(CH_OP_THROW, a: tmp))
        fb.patchJump(at: jmpHasThrow, target: fb.code.count)
        try callStep(method, [.reg(arg)])
        emitJump(to: check, fb: fb)

        // return: the value is awaited first, and a rejection of it goes to the inner iterator as a throw.
        fb.patchJump(at: jmpReturn, target: fb.code.count)
        let excReg = try fb.allocReg()
        let enterPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
        fb.pushTry()
        try emitAwait(arg, into: arg, fb: fb)
        fb.tryStack.removeLast()
        fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
        let jmpAwaited = fb.emit(Insn.asbx(CH_OP_JMP, sbx: 0))
        fb.patchJump(at: enterPc, target: fb.code.count)
        fb.emit(Insn.abc(CH_OP_MOVE, a: arg, b: excReg))
        emitJump(to: throwBranch, fb: fb)
        fb.patchJump(at: jmpAwaited, target: fb.code.count)
        try emitHelperCall("__ch_async_get_method", [.reg(iter), .string("return")], into: method, fb: fb)
        let jmpCallReturn = try emitJumpUnlessUndefined(method, fb: fb)
        try emitResumedReturn(arg, awaitsValue: true, fb: fb)
        fb.patchJump(at: jmpCallReturn, target: fb.code.count)
        try callStep(method, [.reg(arg)])
        emitGetProp("done", of: step, into: tmp, fb: fb)
        emitJump(CH_OP_JMP_FALSE, a: tmp, to: yield, fb: fb)
        emitGetProp("value", of: step, into: tmp, fb: fb)
        try emitResumedReturn(tmp, awaitsValue: false, fb: fb)

        // next
        fb.patchJump(at: jmpNext, target: fb.code.count)
        try callStep(next, [.reg(1)])
        emitJump(to: check, fb: fb)

        fb.patchJump(at: jmpFinished, target: fb.code.count)
        emitGetProp("value", of: step, into: dst, fb: fb)
    }

    // MARK: - Async iteration

    /// One step of `for await`: `Await(next.call(iter))`, and a check that the result is an object.
    func emitAsyncIterStep(iterReg: UInt8, nextReg: UInt8, into step: UInt8, fb: FuncBuilder) throws {
        try emitAwaitedHelperCall("__ch_async_call_method", [.reg(iterReg), .reg(nextReg)], into: step, fb: fb)
        try emitHelperCall("__ch_async_iter_step_check", [.reg(step)], into: step, fb: fb)
    }

    /// Closes the iterator of a `for await` loop that `break`, `return`, or `continue` leaves.
    func emitAsyncIterClose(iterReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let method = try fb.allocReg()
        try emitHelperCall("__ch_async_get_method", [.reg(iterReg), .string("return")], into: method, fb: fb)
        let jmpCall = try emitJumpUnlessUndefined(method, fb: fb)
        let jmpEnd = fb.emit(Insn.asbx(CH_OP_JMP, sbx: 0))
        fb.patchJump(at: jmpCall, target: fb.code.count)
        try emitAwaitedHelperCall("__ch_async_call_method", [.reg(iterReg), .reg(method)], into: method, fb: fb)
        try emitHelperCall("__ch_async_iter_step_check", [.reg(method)], into: method, fb: fb)
        fb.patchJump(at: jmpEnd, target: fb.code.count)
        fb.nextReg = saved
    }

    /// Closes the iterator of a `for await` loop after an error in its body, and ignores the errors
    /// of the `return` method.
    func emitAsyncIterCloseQuiet(iterReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let excReg = try fb.allocReg()
        let method = try fb.allocReg()
        let enterPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
        fb.pushTry()
        try emitHelperCall("__ch_async_get_method", [.reg(iterReg), .string("return")], into: method, fb: fb)
        let jmpCall = try emitJumpUnlessUndefined(method, fb: fb)
        let jmpEnd = fb.emit(Insn.asbx(CH_OP_JMP, sbx: 0))
        fb.patchJump(at: jmpCall, target: fb.code.count)
        try emitAwaitedHelperCall("__ch_async_call_method", [.reg(iterReg), .reg(method)], into: method, fb: fb)
        fb.patchJump(at: jmpEnd, target: fb.code.count)
        fb.tryStack.removeLast()
        fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
        fb.patchJump(at: enterPc, target: fb.code.count)
        fb.nextReg = saved
    }

    // MARK: - Small emitters

    enum HelperArg {
        case reg(UInt8)
        case name(String)
        case string(String)
        case undefined
    }

    /// Calls the helper function `name` of the runtime.
    func emitHelperCall(_ name: String, _ args: [HelperArg], into dst: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let base = try fb.allocContiguous(1 + args.count)
        try emitExpr(.identifier(name), into: base, fb: fb)
        for (i, arg) in args.enumerated() {
            let r = base &+ 1 &+ UInt8(i)
            switch arg {
            case .reg(let src): fb.emit(Insn.abc(CH_OP_MOVE, a: r, b: src))
            case .name(let n): try emitExpr(.identifier(n), into: r, fb: fb)
            case .string(let s): try emitExpr(.string(s), into: r, fb: fb)
            case .undefined: fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
            }
        }
        fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: UInt8(args.count)))
        fb.nextReg = saved
    }

    private func emitGetProp(_ name: String, of obj: UInt8, into dst: UInt8, fb: FuncBuilder) {
        let atom = internAtom(name)
        let ic = fb.allocIC()
        fb.emit(Insn.abc(CH_OP_GET_PROP, a: dst, b: obj))
        fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
    }

    /// `{ value: <value>, <flagName>: <flag> }`
    private func emitResultObject(value: UInt8, _ flagName: String, _ flag: Bool, into dst: UInt8, fb: FuncBuilder) throws {
        let count = fb.locals.count
        fb.addLocal(.init(name: "$ch_value", reg: value, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
        try emitExpr(.object([("value", .identifier("$ch_value")), (flagName, .bool(flag))]), into: dst, fb: fb)
        fb.popLocals(to: count)
    }

    private func emitJump(_ op: ChOpcode = CH_OP_JMP, a: UInt8 = 0, to target: Int, fb: FuncBuilder) {
        let pc = fb.emit(Insn.asbx(op, a: a, sbx: 0))
        fb.patchJump(at: pc, target: target)
    }

    private func emitJumpUnlessUndefined(_ reg: UInt8, fb: FuncBuilder) throws -> Int {
        let tmp = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmp, b: 0))
        fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: tmp, b: reg, c: tmp))
        fb.nextReg = tmp
        return fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: tmp, sbx: 0))
    }

    // MARK: - Save and restore

    /// The words of a jump that is not limited to 32,767 words: `LOAD_INT tmp, 0` and a SWITCH_INT
    /// whose targets are all the same.
    static let longJumpWords = 8
    /// With more saved registers than this, one array holds the values instead of one cell for each.
    private static let maxSaveCells = 64

    /// Adds the code that saves and restores registers at the suspension points to the finished code
    /// of a step function, and emits the code of the outer function that makes the cells for them.
    ///
    /// The new code of the function:
    ///
    ///     [ENTER_TRY of an async function]
    ///     dispatch: a SWITCH_INT on the state cell
    ///     [handler of an async function]
    ///     for each suspension point: enter the `try` blocks, restore registers, jump into the body
    ///     body
    ///     for each suspension point: save registers, set the state, return
    ///
    /// All jumps from the added code go forward, as SWITCH_INT requires. This is the last step that
    /// can fail, because the outer function must not get code for a step function that is compiled
    /// again.
    @inline(never)
    func finishStep(fb: FuncBuilder, outer: FuncBuilder) throws {
        guard let step = fb.step, !step.suspensions.isEmpty else { return }
        guard let flow = RegisterFlow(code: fb.code, suspensions: step.suspensions) else {
            throw CompileError.codegenError("Inconsistent exception handlers in function '\(fb.name)'")
        }
        let plan = flow.plan()
        let points: [(suspension: SuspensionPoint, plan: ResumePlan.Point)] = zip(step.suspensions, plan.points).compactMap { s, p in
            p.map { (s, $0) }
        }
        guard !points.isEmpty else { return }

        // Registers for the added code: above all others.
        let tmp = fb.maxRegs
        let tmp2 = fb.maxRegs &+ 1
        guard fb.maxRegs <= 250 else {
            throw CompileError.codegenError("Register overflow in function '\(fb.name)'")
        }

        // The cells, or the array, that keep the values. They are captured variables without a name.
        let savedRegs = plan.savedRegs
        let usesArray = savedRegs.count > Self.maxSaveCells || fb.upvalues.count + 1 + savedRegs.count > 256
            || Int(outer.nextReg) + savedRegs.count + 2 > 250
        guard fb.upvalues.count + (usesArray ? 2 : 1 + savedRegs.count) <= 256 else {
            fb.operandOverflow = "captured variables"
            return
        }
        let stateUpval = UInt8(fb.upvalues.count)
        var slotOf = [UInt8: Int]()
        for (i, r) in savedRegs.enumerated() { slotOf[r] = i }
        func slot(of reg: UInt8) -> Int {
            guard let i = slotOf[reg] else { preconditionFailure("Register r\(reg) has no place to save it") }
            return i
        }
        func emitSave(_ value: UInt8, for reg: UInt8, to out: inout [UInt32]) {
            let slot = slot(of: reg)
            if usesArray {
                out.append(Insn.abc(CH_OP_GET_UPVAL, a: tmp, b: stateUpval &+ 1))
                out.append(Insn.asbx(CH_OP_LOAD_INT, a: tmp2, sbx: Int16(slot)))
                out.append(Insn.abc(CH_OP_SET_ELEM, a: tmp, b: tmp2, c: value))
            } else {
                out.append(Insn.abc(CH_OP_GET_UPVAL, a: tmp, b: stateUpval &+ 1 &+ UInt8(slot)))
                out.append(Insn.abc(CH_OP_STORE_CELL, a: tmp, b: value))
            }
        }
        func emitRestore(_ reg: UInt8, to out: inout [UInt32]) {
            let slot = slot(of: reg)
            if usesArray {
                out.append(Insn.abc(CH_OP_GET_UPVAL, a: tmp, b: stateUpval &+ 1))
                out.append(Insn.asbx(CH_OP_LOAD_INT, a: tmp2, sbx: Int16(slot)))
                out.append(Insn.abc(CH_OP_GET_ELEM, a: reg, b: tmp, c: tmp2))
            } else {
                out.append(Insn.abc(CH_OP_GET_UPVAL, a: reg, b: stateUpval &+ 1 &+ UInt8(slot)))
                out.append(Insn.abc(CH_OP_LOAD_CELL, a: reg, b: reg))
            }
        }

        enum Target {
            case body(Int)
            case resume(Int)
            case save(Int)
            case next
        }
        let old = fb.code
        let isAsync = step.kind == .async
        /// Builds the new code. `long` uses jumps without a length limit. Returns nil when a short
        /// jump would be too long.
        func build(long: Bool) -> (code: [UInt32], bodyShift: Int)? {
            var out: [UInt32] = []
            out.reserveCapacity(old.count + points.count * 16)
            var shortFixups: [(pc: Int, target: Target)] = []
            var wideFixups: [(word: Int, base: Int, target: Target)] = []
            /// SWITCH_INT whose entry `i` goes to `targets[i]`.
            func emitSwitch(min: Int, targets: [Target], other: Target) {
                let range = max(4, targets.count)
                let base = out.count + 3 + range
                out.append(Insn.abx(CH_OP_SWITCH_INT, a: tmp, bx: UInt16(range)))
                out.append(UInt32(bitPattern: Int32(min)))
                for t in [other] + targets + Array(repeating: other, count: range - targets.count) {
                    wideFixups.append((out.count, base, t))
                    out.append(0)
                }
            }
            func emitJump(to target: Target) {
                if long {
                    out.append(Insn.asbx(CH_OP_LOAD_INT, a: tmp, sbx: 0))
                    emitSwitch(min: 0, targets: [], other: target)
                } else {
                    shortFixups.append((out.count, target))
                    out.append(Insn.asbx(CH_OP_JMP, sbx: 0))
                }
            }

            var bodyStart = 0
            if isAsync {
                // The dispatch code replaces the jump over the handler.
                let handler = 1 + 1 + Int(Int16(truncatingIfNeeded: Int32(bitPattern: old[0]) >> 16)) - 1
                bodyStart = step.bodyStart
                out.append(old[0])
                emitDispatch()
                let rel = out.count - 1
                out[0] = Insn.asbx(CH_OP_ENTER_TRY, a: UInt8(truncatingIfNeeded: old[0] >> 8), sbx: Int16(rel))
                out += old[handler..<bodyStart]
            } else {
                emitDispatch()
            }
            func emitDispatch() {
                out.append(Insn.abc(CH_OP_GET_UPVAL, a: tmp, b: stateUpval))
                out.append(Insn.abc(CH_OP_LOAD_CELL, a: tmp, b: tmp))
                var first = 0
                while first < points.count {
                    let count = min(1024, points.count - first)
                    let isLast = first + count == points.count
                    emitSwitch(min: first + 1, targets: (first..<first + count).map { .resume($0) },
                               other: isLast ? .body(bodyStart) : .next)
                    first += count
                }
            }

            var resumePcs: [Int] = []
            for (suspension, point) in points {
                resumePcs.append(out.count)
                // The dispatch code of an async function already entered the outermost handler.
                var trampolines: [(enterPc: Int, handler: Int)] = []
                for enterPc in point.handlers.dropFirst(isAsync ? 1 : 0) {
                    let handler = enterPc + 1 + Int(Int16(truncatingIfNeeded: Int32(bitPattern: old[enterPc]) >> 16))
                    if long {
                        trampolines.append((out.count, handler))
                    } else {
                        shortFixups.append((out.count, .body(handler)))
                    }
                    out.append(old[enterPc] & 0xffff)
                }
                for (reg, constant) in point.restore {
                    if let constant {
                        out.append(constant | (UInt32(reg) << 8))
                    } else {
                        emitRestore(reg, to: &out)
                    }
                }
                let after = suspension.jumpPc + 1 + (step.reservesLongJumps ? Self.longJumpWords - 1 : 0)
                emitJump(to: .body(after))
                for (enterPc, handler) in trampolines {
                    out[enterPc] = Insn.asbx(CH_OP_ENTER_TRY, a: UInt8(truncatingIfNeeded: out[enterPc] >> 8), sbx: Int16(truncatingIfNeeded: out.count - enterPc - 1))
                    emitJump(to: .body(handler))
                }
            }

            let bodyShift = out.count - bodyStart
            out += old[bodyStart...]
            for (k, point) in points.enumerated() {
                let pc = point.suspension.jumpPc + bodyShift
                if long {
                    out[pc] = Insn.asbx(CH_OP_LOAD_INT, a: tmp, sbx: 0)
                    out[pc + 1] = Insn.abx(CH_OP_SWITCH_INT, a: tmp, bx: 4)
                    out[pc + 2] = 0
                    for i in 3..<Self.longJumpWords { wideFixups.append((pc + i, pc + Self.longJumpWords, .save(k))) }
                } else {
                    shortFixups.append((pc, .save(k)))
                }
            }

            var savePcs: [Int] = []
            for (k, point) in points.enumerated() {
                savePcs.append(out.count)
                for reg in point.plan.save { emitSave(reg, for: reg, to: &out) }
                if !point.plan.clear.isEmpty {
                    // `tmp2` is in use when the values are in an array.
                    let undef = usesArray ? tmp2 &+ 1 : tmp2
                    out.append(Insn.abc(CH_OP_LOAD_IMM, a: undef, b: 0))
                    for reg in point.plan.clear { emitSave(undef, for: reg, to: &out) }
                }
                out.append(Insn.asbx(CH_OP_LOAD_INT, a: tmp2, sbx: Int16(truncatingIfNeeded: k + 1)))
                out.append(Insn.abc(CH_OP_GET_UPVAL, a: tmp, b: stateUpval))
                out.append(Insn.abc(CH_OP_STORE_CELL, a: tmp, b: tmp2))
                out.append(Insn.abc(CH_OP_RET, a: point.suspension.result))
            }
            if !long && out.count > Int(Int16.max) { return nil }

            func pc(of target: Target, base: Int) -> Int {
                switch target {
                case .body(let pc): return pc + bodyShift
                case .resume(let k): return resumePcs[k]
                case .save(let k): return savePcs[k]
                case .next: return base
                }
            }
            for (at, target) in shortFixups {
                let rel = pc(of: target, base: 0) - (at + 1)
                out[at] = (out[at] & 0xffff) | (UInt32(UInt16(bitPattern: Int16(rel))) << 16)
            }
            for (word, base, target) in wideFixups {
                out[word] = UInt32(bitPattern: Int32(pc(of: target, base: base) - base))
            }
            return (out, bodyShift)
        }

        guard let (code, bodyShift) = build(long: step.reservesLongJumps) else { throw StepNeedsLongJumps() }
        guard points.count <= Int(Int16.max) else {
            fb.operandOverflow = "suspension points"
            return
        }
        fb.code = code
        fb.maxRegs = fb.maxRegs &+ (usesArray ? 3 : 2)
        func shifted(_ pc: UInt32) -> UInt32 { UInt32(clamping: max(Int(pc), step.bodyStart) + bodyShift) }
        fb.positions = fb.positions.map { .init(pc: shifted($0.pc), line: $0.line, column: $0.column) }
        for i in fb.debugLocals.indices {
            fb.debugLocals[i].startPc = shifted(fb.debugLocals[i].startPc)
            fb.debugLocals[i].endPc = shifted(fb.debugLocals[i].endPc)
        }

        // The outer function makes the cells. `emitNewClosure` puts them into the step function.
        func capture(_ reg: UInt8, isBoxed: Bool) {
            fb.upvalues.append(.init(
                name: "", fromParentLocalReg: reg, fromParentUpvalIdx: nil, isBoxed: isBoxed,
                withDepthAtDecl: 0, evalVarDepthAtDecl: 0, isConst: false, isSelfFnName: false
            ))
        }
        let stateCell = try outer.allocReg()
        outer.emit(Insn.asbx(CH_OP_LOAD_INT, a: stateCell, sbx: 0))
        outer.emit(Insn.abc(CH_OP_NEW_CELL, a: stateCell, b: stateCell))
        capture(stateCell, isBoxed: true)
        guard !savedRegs.isEmpty else { return }
        if usesArray {
            let array = try outer.allocReg()
            let undef = try outer.allocReg()
            outer.emit(Insn.abc(CH_OP_NEW_ARRAY, a: array, b: UInt8(min(savedRegs.count, 64)), c: UInt8(CH_ELEM_PACKED_SV)))
            outer.emit(Insn.abc(CH_OP_LOAD_IMM, a: undef, b: 0))
            for _ in savedRegs { outer.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: array, b: undef)) }
            capture(array, isBoxed: false)
        } else {
            let first = try outer.allocContiguous(savedRegs.count + 1)
            let undef = first &+ UInt8(savedRegs.count)
            outer.emit(Insn.abc(CH_OP_LOAD_IMM, a: undef, b: 0))
            for i in savedRegs.indices {
                let cell = first &+ UInt8(i)
                outer.emit(Insn.abc(CH_OP_NEW_CELL, a: cell, b: undef))
                capture(cell, isBoxed: true)
            }
        }
    }
}
