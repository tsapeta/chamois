import Foundation

/// Pure-AST lowering pass for ES6 generator functions (`function*`, `*method`, `yield`, `yield*`)
/// and ES2018 async generator functions (`async function*`, `async *method`).
///
/// Lowers a generator body into a flat `switch ($ch_g_st)` state machine wrapped in
/// `__ch_make_generator($ch_g_step)` (or `__ch_make_async_generator($ch_g_step)`), preserving:
/// - Lazy execution (body does not start until the first `.next()` call; parameter preamble runs eagerly)
/// - Full bidirectional `.next(v)`, `.return(v)`, and `.throw(e)` completion handling
/// - `yield* iterable` delegation with `.next(v)` / `.throw(e)` / `.return(v)` forwarding
/// - Nested `try / catch / finally` unwinding across `yield` / `return` / `throw` / `break` / `continue`
/// - Block-scoped `let`/`const` alpha-renaming across states and lexical `this` / `arguments` capture
/// - Zero new bytecode opcodes: runs identically in both the C interpreter and C11 AOT with UBSan.
enum GeneratorLowering {
    static func lower(preamble: [Stmt], body: [Stmt], isAsync: Bool = false) -> [Stmt] {
        var builder = StateMachineBuilder(isAsync: isAsync)
        return builder.build(preamble: preamble, body: body)
    }

    // MARK: - Yield / Await Detection (does not cross nested functions/classes)

    private static func containsSuspend(stmts: [Stmt]) -> Bool {
        for s in stmts {
            if containsSuspend(stmt: s) { return true }
        }
        return false
    }

    private static func containsSuspend(stmt: Stmt) -> Bool {
        switch stmt {
        case .expr(let e):
            return containsSuspend(expr: e)
        case .varDecl(_, _, let initExpr):
            return initExpr.map { containsSuspend(expr: $0) } ?? false
        case .seq(let ss), .block(let ss):
            return containsSuspend(stmts: ss)
        case .labeled(_, let b):
            return containsSuspend(stmt: b)
        case .ifStmt(let c, let t, let e):
            return containsSuspend(expr: c) || containsSuspend(stmt: t) || (e.map { containsSuspend(stmt: $0) } ?? false)
        case .whileStmt(let c, let b):
            return containsSuspend(expr: c) || containsSuspend(stmt: b)
        case .doWhileStmt(let b, let c):
            return containsSuspend(stmt: b) || containsSuspend(expr: c)
        case .switchStmt(let d, let cases):
            if containsSuspend(expr: d) { return true }
            for c in cases {
                if let t = c.test, containsSuspend(expr: t) { return true }
                if containsSuspend(stmts: c.body) { return true }
            }
            return false
        case .forStmt(let initS, let c, let u, let b):
            return (initS.map { containsSuspend(stmt: $0) } ?? false)
                || (c.map { containsSuspend(expr: $0) } ?? false)
                || (u.map { containsSuspend(expr: $0) } ?? false)
                || containsSuspend(stmt: b)
        case .forInStmt(_, _, let t, let it, let b), .forOfStmt(_, _, let t, let it, let b):
            return containsSuspend(expr: t) || containsSuspend(expr: it) || containsSuspend(stmt: b)
        case .forAwaitOfStmt:
            return true
        case .returnStmt(let e):
            return e.map { containsSuspend(expr: $0) } ?? false
        case .throwStmt(let e):
            return containsSuspend(expr: e)
        case .tryCatch(let tb, _, let cb, let fb, _):
            return containsSuspend(stmts: tb)
                || (cb.map { containsSuspend(stmts: $0) } ?? false)
                || (fb.map { containsSuspend(stmts: $0) } ?? false)
        case .withStmt(let obj, let b):
            return containsSuspend(expr: obj) || containsSuspend(stmt: b)
        case .classDecl(_, let sc, _, let methods, let fields, _):
            if let sc, containsSuspend(expr: sc) { return true }
            if methods.contains(where: { $0.keyExpr.map { containsSuspend(expr: $0) } ?? false }) { return true }
            return fields.contains(where: { $0.keyExpr.map { containsSuspend(expr: $0) } ?? false })
        case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody, .funcDecl:
            return false
        }
    }

    private static func containsSuspend(expr: Expr) -> Bool {
        switch expr {
        case .yieldExpr, .awaitExpr:
            return true
        case .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta, .identifier, .superMember:
            return false
        case .functionExpr:
            return false
        case .classExpr(_, let sc, _, let methods, let fields, _):
            if let sc, containsSuspend(expr: sc) { return true }
            if methods.contains(where: { $0.keyExpr.map { containsSuspend(expr: $0) } ?? false }) { return true }
            return fields.contains(where: { $0.keyExpr.map { containsSuspend(expr: $0) } ?? false })
        case .array(let elems), .sequence(let elems), .superCall(let elems):
            return elems.contains { containsSuspend(expr: $0) }
        case .object(let pairs):
            return pairs.contains { containsSuspend(expr: $0.1) }
        case .objectRich(let items):
            for it in items {
                switch it {
                case .staticProp(_, let v), .setProto(let v): if containsSuspend(expr: v) { return true }
                case .computedProp(let k, let v): if containsSuspend(expr: k) || containsSuspend(expr: v) { return true }
                case .spread(let e): if containsSuspend(expr: e) { return true }
                case .getter(let k, _), .setter(let k, _): if containsSuspend(expr: k) { return true }
                }
            }
            return false
        case .spread(let e), .unary(_, let e), .update(_, _, let e), .member(let e, _), .privateMember(let e, _),
             .privateIn(_, let e), .superIndex(let e):
            return containsSuspend(expr: e)
        case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
            return containsSuspend(expr: l) || containsSuspend(expr: r)
        case .ternary(let c, let t, let f):
            return containsSuspend(expr: c) || containsSuspend(expr: t) || containsSuspend(expr: f)
        case .call(let c, let args), .newExpr(let c, let args):
            return containsSuspend(expr: c) || args.contains { containsSuspend(expr: $0) }
        case .dynamicImport(let spec, let opt, _):
            return containsSuspend(expr: spec) || (opt.map { containsSuspend(expr: $0) } ?? false)
        case .optionalChain(let base, let ops):
            if containsSuspend(expr: base) { return true }
            for op in ops {
                switch op {
                case .member, .privateMember: break
                case .index(let e, _): if containsSuspend(expr: e) { return true }
                case .call(let args, _): if args.contains(where: { containsSuspend(expr: $0) }) { return true }
                }
            }
            return false
        }
    }

    private static func usesIdentifier(_ name: String, in stmts: [Stmt]) -> Bool {
        for s in stmts { if usesIdentifier(name, in: s) { return true } }
        return false
    }

    private static func usesIdentifier(_ name: String, in stmt: Stmt) -> Bool {
        switch stmt {
        case .expr(let e): return usesIdentifier(name, in: e)
        case .varDecl(_, _, let e): return e.map { usesIdentifier(name, in: $0) } ?? false
        case .seq(let ss), .block(let ss): return usesIdentifier(name, in: ss)
        case .labeled(_, let b): return usesIdentifier(name, in: b)
        case .ifStmt(let c, let t, let e): return usesIdentifier(name, in: c) || usesIdentifier(name, in: t) || (e.map { usesIdentifier(name, in: $0) } ?? false)
        case .whileStmt(let c, let b): return usesIdentifier(name, in: c) || usesIdentifier(name, in: b)
        case .doWhileStmt(let b, let c): return usesIdentifier(name, in: b) || usesIdentifier(name, in: c)
        case .switchStmt(let d, let cs):
            if usesIdentifier(name, in: d) { return true }
            return cs.contains { ($0.test.map { usesIdentifier(name, in: $0) } ?? false) || usesIdentifier(name, in: $0.body) }
        case .forStmt(let i, let c, let u, let b):
            return (i.map { usesIdentifier(name, in: $0) } ?? false) || (c.map { usesIdentifier(name, in: $0) } ?? false) || (u.map { usesIdentifier(name, in: $0) } ?? false) || usesIdentifier(name, in: b)
        case .forInStmt(_, _, let t, let it, let b),
             .forOfStmt(_, _, let t, let it, let b),
             .forAwaitOfStmt(_, _, let t, let it, let b):
            return usesIdentifier(name, in: t) || usesIdentifier(name, in: it) || usesIdentifier(name, in: b)
        case .returnStmt(let e): return e.map { usesIdentifier(name, in: $0) } ?? false
        case .throwStmt(let e): return usesIdentifier(name, in: e)
        case .tryCatch(let tb, _, let cb, let fb, _):
            return usesIdentifier(name, in: tb) || (cb.map { usesIdentifier(name, in: $0) } ?? false) || (fb.map { usesIdentifier(name, in: $0) } ?? false)
        case .withStmt(let obj, let b):
            return usesIdentifier(name, in: obj) || usesIdentifier(name, in: b)
        case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody, .funcDecl, .classDecl: return false
        }
    }

    static func usesIdentifier(_ name: String, in expr: Expr) -> Bool {
        switch expr {
        case .identifier(let id): return id == name
        case .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta, .superMember, .functionExpr, .classExpr: return false
        case .yieldExpr(let e, _): return e.map { usesIdentifier(name, in: $0) } ?? false
        case .awaitExpr(let e), .spread(let e), .unary(_, let e), .update(_, _, let e), .member(let e, _), .privateMember(let e, _), .privateIn(_, let e), .superIndex(let e):
            return usesIdentifier(name, in: e)
        case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
            return usesIdentifier(name, in: l) || usesIdentifier(name, in: r)
        case .ternary(let c, let t, let f):
            return usesIdentifier(name, in: c) || usesIdentifier(name, in: t) || usesIdentifier(name, in: f)
        case .array(let es), .sequence(let es), .superCall(let es):
            return es.contains { usesIdentifier(name, in: $0) }
        case .object(let ps): return ps.contains { usesIdentifier(name, in: $0.1) }
        case .objectRich(let items):
            for it in items {
                switch it {
                case .staticProp(_, let v), .setProto(let v): if usesIdentifier(name, in: v) { return true }
                case .computedProp(let k, let v): if usesIdentifier(name, in: k) || usesIdentifier(name, in: v) { return true }
                case .spread(let e): if usesIdentifier(name, in: e) { return true }
                case .getter(let k, _), .setter(let k, _): if usesIdentifier(name, in: k) { return true }
                }
            }
            return false
        case .call(let c, let args), .newExpr(let c, let args):
            return usesIdentifier(name, in: c) || args.contains { usesIdentifier(name, in: $0) }
        case .dynamicImport(let spec, let opt, _):
            return usesIdentifier(name, in: spec) || (opt.map { usesIdentifier(name, in: $0) } ?? false)
        case .optionalChain(let b, let ops):
            if usesIdentifier(name, in: b) { return true }
            for op in ops {
                switch op {
                case .member, .privateMember: break
                case .index(let e, _): if usesIdentifier(name, in: e) { return true }
                case .call(let args, _): if args.contains(where: { usesIdentifier(name, in: $0) }) { return true }
                }
            }
            return false
        }
    }

    private static func containsFinally(stmts: [Stmt]) -> Bool {
        for s in stmts { if containsFinally(stmt: s) { return true } }
        return false
    }

    private static func containsFinally(stmt: Stmt) -> Bool {
        switch stmt {
        case .tryCatch(let tb, _, let cb, let fb, _):
            if fb != nil { return true }
            return containsFinally(stmts: tb) || (cb.map { containsFinally(stmts: $0) } ?? false)
        case .expr(let e): return containsFinally(expr: e)
        case .varDecl(_, _, let ie): return ie.map { containsFinally(expr: $0) } ?? false
        case .returnStmt(let e): return e.map { containsFinally(expr: $0) } ?? false
        case .throwStmt(let e): return containsFinally(expr: e)
        case .seq(let ss), .block(let ss): return containsFinally(stmts: ss)
        case .labeled(_, let b): return containsFinally(stmt: b)
        case .ifStmt(let c, let t, let e):
            return containsFinally(expr: c) || containsFinally(stmt: t) || (e.map { containsFinally(stmt: $0) } ?? false)
        case .whileStmt(let c, let b), .doWhileStmt(let b, let c):
            return containsFinally(expr: c) || containsFinally(stmt: b)
        case .forStmt(let i, let c, let u, let b):
            return (i.map { containsFinally(stmt: $0) } ?? false)
                || (c.map { containsFinally(expr: $0) } ?? false)
                || (u.map { containsFinally(expr: $0) } ?? false)
                || containsFinally(stmt: b)
        case .forInStmt(_, _, let t, let it, let b), .forOfStmt(_, _, let t, let it, let b), .forAwaitOfStmt(_, _, let t, let it, let b):
            if case .array = t, containsSuspend(expr: t) { return true }
            return containsFinally(expr: t) || containsFinally(expr: it) || containsFinally(stmt: b)
        case .withStmt(let o, let b): return containsFinally(expr: o) || containsFinally(stmt: b)
        case .switchStmt(let d, let cs):
            return containsFinally(expr: d) || cs.contains { ($0.test.map { containsFinally(expr: $0) } ?? false) || containsFinally(stmts: $0.body) }
        default: return false
        }
    }

    private static func containsFinally(expr: Expr) -> Bool {
        switch expr {
        case .assign(let l, let op, let r):
            if op == .assign, case .array = l, containsSuspend(expr: l) { return true }
            return containsFinally(expr: l) || containsFinally(expr: r)
        case .unary(_, let x), .spread(let x), .awaitExpr(let x), .member(let x, _), .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
            return containsFinally(expr: x)
        case .yieldExpr(let x, _): return x.map { containsFinally(expr: $0) } ?? false
        case .binary(_, let l, let r), .index(let l, let r): return containsFinally(expr: l) || containsFinally(expr: r)
        case .ternary(let c, let t, let f): return containsFinally(expr: c) || containsFinally(expr: t) || containsFinally(expr: f)
        case .call(let c, let args), .newExpr(let c, let args):
            return containsFinally(expr: c) || args.contains { containsFinally(expr: $0) }
        case .superCall(let args), .array(let args), .sequence(let args):
            return args.contains { containsFinally(expr: $0) }
        case .object(let ps): return ps.contains { containsFinally(expr: $0.1) }
        case .objectRich(let items):
            return items.contains { item in
                switch item {
                case .staticProp(_, let v), .setProto(let v), .spread(let v): return containsFinally(expr: v)
                case .computedProp(let k, let v): return containsFinally(expr: k) || containsFinally(expr: v)
                case .getter(let k, _), .setter(let k, _): return containsFinally(expr: k)
                }
            }
        default: return false
        }
    }

    // MARK: - State Machine Builder

    private struct StateMachineBuilder {
        private struct LoopTarget {
            let label: String?
            let breakState: Int
            let continueState: Int?
            let iterVar: String?
            let isAsyncIter: Bool
            let finallyDepth: Int
            let handlerDepth: Int
        }

        private let isAsync: Bool
        private var states: [[Stmt]] = [[]]
        private var currentState: Int = 0
        private var hoistedVars: [String] = []
        private var hoistedVarSet: Set<String> = []
        private var hoistedLexVars: Set<String> = []
        private var tempSeq: Int = 0
        private var renameSeq: Int = 0
        private var loopTargets: [LoopTarget] = []
        private var usesHandlers: Bool = false
        private var usesFinally: Bool = false
        private var activeFinallyStates: [Int] = []
        private var handlerDepth: Int = 0
        private var captureArguments: Bool = false
        private var scopeStack: [[String: String]] = [[:]]

        init(isAsync: Bool) {
            self.isAsync = isAsync
        }

        private mutating func addHoistedVar(_ name: String) {
            if hoistedVarSet.insert(name).inserted {
                hoistedVars.append(name)
            }
        }

        private mutating func freshTemp() -> String {
            tempSeq += 1
            let name = "$ch_g_t\(tempSeq)"
            addHoistedVar(name)
            return name
        }

        private mutating func declareLocal(kind: VarDeclKind, name: String) -> String {
            if kind == .varKind {
                addHoistedVar(name)
                return name
            }
            if scopeStack.count <= 1 && !hoistedVarSet.contains(name) {
                addHoistedVar(name)
                if kind.isLexical { hoistedLexVars.insert(name) }
                scopeStack[0][name] = name
                return name
            }
            if let existing = scopeStack[scopeStack.count - 1][name] {
                return existing
            }
            renameSeq += 1
            let renamed = "$ch_g_l_\(name)_\(renameSeq)"
            addHoistedVar(renamed)
            scopeStack[scopeStack.count - 1][name] = renamed
            return renamed
        }

        private func resolveIdent(_ name: String) -> String {
            if captureArguments && name == "arguments" {
                return "$ch_g_args"
            }
            var i = scopeStack.count - 1
            while i >= 0 {
                if let mapped = scopeStack[i][name] { return mapped }
                i -= 1
            }
            return name
        }

        private mutating func newState() -> Int {
            let id = states.count
            states.append([])
            return id
        }

        private var activeWithObjs: [String] = []

        private mutating func emit(_ stmt: Stmt) {
            if activeWithObjs.isEmpty {
                states[currentState].append(stmt)
                return
            }
            if case .breakStmt(nil) = stmt {
                states[currentState].append(stmt)
                return
            }
            var wrapped = stmt
            for w in activeWithObjs.reversed() {
                wrapped = .withStmt(object: .identifier(w), body: wrapped)
            }
            states[currentState].append(wrapped)
        }

        private mutating func jumpTo(_ target: Int) {
            emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(target)))))
            emit(.breakStmt(nil))
        }

        private func iterResult(value: Expr, done: Bool) -> Expr {
            .object([("value", value), ("done", .bool(done))])
        }

        private mutating func emitGenReturn(_ valExpr: Expr) {
            let vTmp = freshTemp()
            emit(.expr(.assign(.identifier(vTmp), .assign, valExpr)))
            if usesFinally {
                // Unwind handler stack looking for the nearest finally handler (kind == 2)
                let hkTmp = freshTemp()
                let htTmp = freshTemp()
                emit(.whileStmt(
                    cond: .binary(.gt, .member(.identifier("$ch_g_hk"), "length"), .number(0)),
                    body: .block([
                        .expr(.assign(.identifier(hkTmp), .assign, .call(.member(.identifier("$ch_g_hk"), "pop"), []))),
                        .expr(.assign(.identifier(htTmp), .assign, .call(.member(.identifier("$ch_g_ht"), "pop"), []))),
                        .ifStmt(
                            cond: .binary(.strictEq, .identifier(hkTmp), .number(2)),
                            thenBranch: .block([
                                .expr(.assign(.identifier("$ch_g_pk"), .assign, .number(1))),
                                .expr(.assign(.identifier("$ch_g_pv"), .assign, .identifier(vTmp))),
                                .expr(.assign(.identifier("$ch_g_st"), .assign, .identifier(htTmp))),
                                .breakStmt(nil),
                            ]),
                            elseBranch: nil
                        ),
                    ])
                ))
                emit(.ifStmt(
                    cond: .binary(.strictEq, .identifier("$ch_g_pk"), .number(1)),
                    thenBranch: .breakStmt(nil),
                    elseBranch: nil
                ))
            }
            emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(-1))))
            emit(.returnStmt(iterResult(value: .identifier(vTmp), done: true)))
        }

        private mutating func emitJumpThroughFinally(to targetState: Int, targetFinallyDepth: Int) {
            if usesFinally && activeFinallyStates.count > targetFinallyDepth {
                let hkTmp = freshTemp()
                let htTmp = freshTemp()
                emit(.whileStmt(
                    cond: .binary(.gt, .member(.identifier("$ch_g_hk"), "length"), .number(0)),
                    body: .block([
                        .expr(.assign(.identifier(hkTmp), .assign, .call(.member(.identifier("$ch_g_hk"), "pop"), []))),
                        .expr(.assign(.identifier(htTmp), .assign, .call(.member(.identifier("$ch_g_ht"), "pop"), []))),
                        .ifStmt(
                            cond: .binary(.strictEq, .identifier(hkTmp), .number(2)),
                            thenBranch: .block([
                                .expr(.assign(.identifier("$ch_g_pk"), .assign, .number(3))),
                                .expr(.assign(.identifier("$ch_g_pv"), .assign, .number(Double(targetState)))),
                                .expr(.assign(.identifier("$ch_g_pt"), .assign, .number(Double(targetFinallyDepth)))),
                                .expr(.assign(.identifier("$ch_g_st"), .assign, .identifier(htTmp))),
                                .breakStmt(nil),
                            ]),
                            elseBranch: nil
                        ),
                    ])
                ))
                emit(.breakStmt(nil))
                return
            }
            jumpTo(targetState)
        }

        mutating func build(preamble: [Stmt], body: [Stmt]) -> [Stmt] {
            // Preserve leading directive prologue (e.g. `'use strict';`) on the outer generator function
            var directivePrologue: [Stmt] = []
            var bodyStart = 0
            // A source position marker can stand before each directive. The markers of the
            // directives are not kept: a directive has no code.
            var scan = 0
            while scan < body.count {
                if case .sourcePos = body[scan] { scan += 1; continue }
                guard case .expr(.string(_)) = body[scan] else { break }
                directivePrologue.append(body[scan])
                scan += 1
                bodyStart = scan
            }
            let effectiveBody = bodyStart > 0 ? Array(body[bodyStart...]) : body

            captureArguments = GeneratorLowering.usesIdentifier("arguments", in: effectiveBody)
            usesFinally = GeneratorLowering.containsFinally(stmts: effectiveBody)
            if usesFinally { usesHandlers = true }

            // Hoist function declarations inside generator body (ES6 hoisting inside generator block)
            var hoistedFns: [Stmt] = []
            for s in effectiveBody {
                if case .funcDecl(let name, let params, let fl, let rp, let fbody, let isNonCtor, let hasNonSimple, let genKind, let hints) = s {
                    let fnDisplayName = name.hasPrefix("__ch_def") ? "default" : name
                    addHoistedVar(name)
                    hoistedFns.append(.expr(.assign(
                        .identifier(name),
                        .assign,
                        .functionExpr(name: fnDisplayName, params: params, formalLength: fl, restParam: rp, body: fbody, isArrow: false, isNonConstructor: isNonCtor, hasNonSimpleParams: hasNonSimple, generatorKind: genKind, typeHints: hints)
                    )))
                }
            }

            currentState = 0
            for hf in hoistedFns { emit(hf) }
            for s in effectiveBody {
                if case .funcDecl = s { continue }
                lowerStmt(s)
            }
            emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(-1))))
            emit(.returnStmt(iterResult(value: .undefined, done: true)))

            // Build switch cases for `$ch_g_step($ch_g_cmd, $ch_g_arg)`
            var switchCases = states.enumerated().map { (idx, stmts) in
                SwitchCase(test: .number(Double(idx)), body: stmts)
            }
            switchCases.append(SwitchCase(test: nil, body: [
                .returnStmt(iterResult(value: .undefined, done: true)),
            ]))

            let loopInner: Stmt
            if usesHandlers {
                let hkPop = freshTemp()
                let htPop = freshTemp()
                let catchStmts: [Stmt] = [
                    .ifStmt(
                        cond: .binary(.gt, .member(.identifier("$ch_g_hk"), "length"), .number(0)),
                        thenBranch: .block([
                            .expr(.assign(.identifier(hkPop), .assign, .call(.member(.identifier("$ch_g_hk"), "pop"), []))),
                            .expr(.assign(.identifier(htPop), .assign, .call(.member(.identifier("$ch_g_ht"), "pop"), []))),
                            .ifStmt(
                                cond: .binary(.strictEq, .identifier(hkPop), .number(1)),
                                thenBranch: .block([
                                    .expr(.assign(.identifier("$ch_g_ev"), .assign, .identifier("$ch_g_err"))),
                                    .expr(.assign(.identifier("$ch_g_st"), .assign, .identifier(htPop))),
                                    .continueStmt(nil),
                                ]),
                                elseBranch: .block([
                                    .expr(.assign(.identifier("$ch_g_pk"), .assign, .number(2))),
                                    .expr(.assign(.identifier("$ch_g_pv"), .assign, .identifier("$ch_g_err"))),
                                    .expr(.assign(.identifier("$ch_g_st"), .assign, .identifier(htPop))),
                                    .continueStmt(nil),
                                ])
                            ),
                        ]),
                        elseBranch: nil
                    ),
                    .expr(.assign(.identifier("$ch_g_st"), .assign, .number(-1))),
                    .throwStmt(.identifier("$ch_g_err")),
                ]
                loopInner = .tryCatch(
                    tryBody: [.switchStmt(discriminant: .identifier("$ch_g_st"), cases: switchCases)],
                    catchVar: "$ch_g_err",
                    catchBody: catchStmts,
                    finallyBody: nil
                )
            } else {
                loopInner = .switchStmt(discriminant: .identifier("$ch_g_st"), cases: switchCases)
            }

            let stepBody: [Stmt] = [
                .varDecl(kind: .varKind, name: "$ch_g_yv", initExpr: nil),
                .whileStmt(cond: .bool(true), body: .block([loopInner])),
            ]

            var outer: [Stmt] = directivePrologue + preamble
            if !preamble.isEmpty {
                outer.append(.varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil))
            }
            outer.append(.varDecl(kind: .varKind, name: "$ch_g_this", initExpr: .this))
            if captureArguments {
                outer.append(.varDecl(kind: .varKind, name: "$ch_g_args", initExpr: .identifier("arguments")))
            }
            outer.append(.varDecl(kind: .varKind, name: "$ch_g_st", initExpr: .number(0)))
            if usesHandlers {
                outer.append(.varDecl(kind: .varKind, name: "$ch_g_hk", initExpr: .array([])))
                outer.append(.varDecl(kind: .varKind, name: "$ch_g_ht", initExpr: .array([])))
                outer.append(.varDecl(kind: .varKind, name: "$ch_g_ev", initExpr: .undefined))
            }
            if usesFinally {
                outer.append(.varDecl(kind: .varKind, name: "$ch_g_pk", initExpr: .number(0)))
                outer.append(.varDecl(kind: .varKind, name: "$ch_g_pv", initExpr: .undefined))
                outer.append(.varDecl(kind: .varKind, name: "$ch_g_pt", initExpr: .number(0)))
            }
            for v in hoistedVars {
                let kind: VarDeclKind = hoistedLexVars.contains(v) ? .letKind : .varKind
                outer.append(.varDecl(kind: kind, name: v, initExpr: .undefined))
            }

            let stepFn = Expr.functionExpr(
                name: nil,
                params: ["$ch_g_cmd", "$ch_g_arg"],
                formalLength: 2,
                restParam: nil,
                body: stepBody,
                isArrow: false
            )
            let maker = isAsync ? "__ch_make_async_generator" : "__ch_make_generator"
            outer.append(.returnStmt(.call(.identifier(maker), [stepFn])))
            return outer
        }

        // MARK: - Statement Lowering

        private mutating func lowerStmt(_ stmt: Stmt) {
            switch stmt {
            case .expr(let e):
                let lowered = lowerExpr(e)
                emit(.expr(lowered))

            case .varDecl(let kind, let name, let initExpr):
                let targetName = declareLocal(kind: kind, name: name)
                if let initExpr {
                    let val = lowerExpr(initExpr)
                    emit(.expr(.assign(.identifier(targetName), .assign, val)))
                }

            case .seq(let ss):
                for s in ss { lowerStmt(s) }

            case .block(let ss):
                scopeStack.append([:])
                for s in ss { lowerStmt(s) }
                scopeStack.removeLast()

            case .labeled(let label, let body):
                switch body {
                case .whileStmt, .doWhileStmt, .forStmt, .forInStmt, .forOfStmt, .forAwaitOfStmt:
                    lowerLoop(body, label: label)
                default:
                    let exitState = newState()
                    loopTargets.append(.init(label: label, breakState: exitState, continueState: nil, iterVar: nil, isAsyncIter: false, finallyDepth: activeFinallyStates.count, handlerDepth: handlerDepth))
                    lowerStmt(body)
                    loopTargets.removeLast()
                    jumpTo(exitState)
                    currentState = exitState
                }

            case .ifStmt(let cond, let thenB, let elseB):
                let cExpr = lowerExpr(cond)
                if !containsSuspend(stmt: thenB) && !(elseB.map { containsSuspend(stmt: $0) } ?? false)
                    && !hasNonLocalControl(thenB) && !(elseB.map { hasNonLocalControl($0) } ?? false) {
                    emit(.ifStmt(
                        cond: cExpr,
                        thenBranch: rewritePureStmt(thenB),
                        elseBranch: elseB.map { rewritePureStmt($0) }
                    ))
                    return
                }
                let thenState = newState()
                let joinState = newState()
                if let elseB {
                    let elseState = newState()
                    emit(.ifStmt(
                        cond: cExpr,
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(thenState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(elseState)))),
                            .breakStmt(nil),
                        ])
                    ))
                    currentState = thenState
                    lowerStmt(thenB)
                    jumpTo(joinState)
                    currentState = elseState
                    lowerStmt(elseB)
                    jumpTo(joinState)
                } else {
                    emit(.ifStmt(
                        cond: cExpr,
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(thenState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(joinState)))),
                            .breakStmt(nil),
                        ])
                    ))
                    currentState = thenState
                    lowerStmt(thenB)
                    jumpTo(joinState)
                }
                currentState = joinState

            case .whileStmt, .doWhileStmt, .forStmt, .forInStmt, .forOfStmt, .forAwaitOfStmt:
                lowerLoop(stmt, label: nil)

            case .switchStmt(let disc, let cases):
                let dExpr = lowerExpr(disc)
                let anyComplex = cases.contains { c in
                    (c.test.map { containsSuspend(expr: $0) } ?? false)
                        || containsSuspend(stmts: c.body)
                        || c.body.contains { hasNonLocalControl($0) }
                }
                if !anyComplex {
                    emit(.switchStmt(
                        discriminant: dExpr,
                        cases: cases.map { SwitchCase(test: $0.test.map { rewriteExpr($0) }, body: $0.body.map { rewritePureStmt($0) }) }
                    ))
                    return
                }
                let discTmp = freshTemp()
                emit(.expr(.assign(.identifier(discTmp), .assign, dExpr)))
                let exitState = newState()
                var caseStates: [Int] = []
                var defaultIdx: Int? = nil
                for (i, c) in cases.enumerated() {
                    caseStates.append(newState())
                    if c.test == nil { defaultIdx = i }
                }
                for (i, c) in cases.enumerated() {
                    if let test = c.test {
                        let tVal = lowerExpr(test)
                        emit(.ifStmt(
                            cond: .binary(.strictEq, .identifier(discTmp), tVal),
                            thenBranch: .block([
                                .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(caseStates[i])))),
                                .breakStmt(nil),
                            ]),
                            elseBranch: nil
                        ))
                    }
                }
                jumpTo(defaultIdx.map { caseStates[$0] } ?? exitState)
                loopTargets.append(.init(label: nil, breakState: exitState, continueState: nil, iterVar: nil, isAsyncIter: false, finallyDepth: activeFinallyStates.count, handlerDepth: handlerDepth))
                for (i, c) in cases.enumerated() {
                    currentState = caseStates[i]
                    for s in c.body { lowerStmt(s) }
                    jumpTo(i + 1 < caseStates.count ? caseStates[i + 1] : exitState)
                }
                loopTargets.removeLast()
                currentState = exitState

            case .breakStmt(let lbl):
                if let targetIdx = lbl != nil ? loopTargets.lastIndex(where: { $0.label == lbl }) : (loopTargets.isEmpty ? nil : loopTargets.count - 1) {
                    let target = loopTargets[targetIdx]
                    if usesHandlers && activeFinallyStates.count == target.finallyDepth && handlerDepth > target.handlerDepth {
                        emitPopHandlersDownTo(target.handlerDepth)
                    }
                    closeIterators(from: targetIdx)
                    emitJumpThroughFinally(to: target.breakState, targetFinallyDepth: target.finallyDepth)
                }

            case .continueStmt(let lbl):
                if let targetIdx = lbl != nil
                    ? loopTargets.lastIndex(where: { $0.label == lbl && $0.continueState != nil })
                    : loopTargets.lastIndex(where: { $0.continueState != nil }),
                   let cont = loopTargets[targetIdx].continueState {
                    let target = loopTargets[targetIdx]
                    if usesHandlers && activeFinallyStates.count == target.finallyDepth && handlerDepth > target.handlerDepth {
                        emitPopHandlersDownTo(target.handlerDepth)
                    }
                    closeIterators(from: targetIdx + 1)
                    emitJumpThroughFinally(to: cont, targetFinallyDepth: target.finallyDepth)
                }

            // @ref LLP 0007#async-generators-and-async-iteration -- Bare `return;` must not emit an extra await tick; yield* must not unwrap inner Promises
            case .returnStmt(let expr):
                let val: Expr
                if let expr {
                    let rawVal = lowerExpr(expr)
                    val = isAsync ? emitAsyncAwait(rawVal) : rawVal
                } else {
                    val = .undefined
                }
                let retTmp = freshTemp()
                emit(.expr(.assign(.identifier(retTmp), .assign, val)))
                if usesHandlers, let firstTarget = loopTargets.first, activeFinallyStates.count == firstTarget.finallyDepth, handlerDepth > firstTarget.handlerDepth {
                    emitPopHandlersDownTo(firstTarget.handlerDepth)
                }
                closeIterators(from: 0)
                emitGenReturn(.identifier(retTmp))

            case .throwStmt(let expr):
                let val = lowerExpr(expr)
                emit(.throwStmt(val))

            case .tryCatch(let tryBody, let catchVar, let catchBody, let finallyBody, let keepOuterScope):
                usesHandlers = true
                if let finallyBody {
                    usesFinally = true
                    let finallyState = newState()
                    let afterFinallyState = newState()
                    let catchState = catchBody != nil ? newState() : -1

                    // Push finally handler (kind 2) first, then optional catch handler (kind 1) on top
                    emit(.expr(.call(.member(.identifier("$ch_g_hk"), "push"), [.number(2)])))
                    emit(.expr(.call(.member(.identifier("$ch_g_ht"), "push"), [.number(Double(finallyState))])))
                    activeFinallyStates.append(finallyState)
                    handlerDepth += 1

                    if catchBody != nil {
                        emit(.expr(.call(.member(.identifier("$ch_g_hk"), "push"), [.number(1)])))
                        emit(.expr(.call(.member(.identifier("$ch_g_ht"), "push"), [.number(Double(catchState))])))
                        handlerDepth += 1
                    }
                    if !keepOuterScope { scopeStack.append([:]) }
                    for s in tryBody { lowerStmt(s) }
                    if !keepOuterScope { scopeStack.removeLast() }
                    if catchBody != nil {
                        handlerDepth -= 1
                        emit(.expr(.call(.member(.identifier("$ch_g_hk"), "pop"), [])))
                        emit(.expr(.call(.member(.identifier("$ch_g_ht"), "pop"), [])))
                    }
                    emit(.expr(.call(.member(.identifier("$ch_g_hk"), "pop"), [])))
                    emit(.expr(.call(.member(.identifier("$ch_g_ht"), "pop"), [])))
                    emit(.expr(.assign(.identifier("$ch_g_pk"), .assign, .number(0))))
                    jumpTo(finallyState)

                    if let catchBody {
                        currentState = catchState
                        scopeStack.append([:])
                        if let catchVar {
                            let cvName = declareLocal(kind: .letKind, name: catchVar)
                            emit(.expr(.assign(.identifier(cvName), .assign, .identifier("$ch_g_ev"))))
                        }
                        for s in catchBody { lowerStmt(s) }
                        scopeStack.removeLast()
                        emit(.expr(.call(.member(.identifier("$ch_g_hk"), "pop"), [])))
                        emit(.expr(.call(.member(.identifier("$ch_g_ht"), "pop"), [])))
                        emit(.expr(.assign(.identifier("$ch_g_pk"), .assign, .number(0))))
                        jumpTo(finallyState)
                    }

                    handlerDepth -= 1
                    activeFinallyStates.removeLast()
                    currentState = finallyState
                    // Save pending completion across finally body (in case finally contains nested try-finally)
                    let savedPk = freshTemp()
                    let savedPv = freshTemp()
                    let savedPt = freshTemp()
                    emit(.expr(.assign(.identifier(savedPk), .assign, .identifier("$ch_g_pk"))))
                    emit(.expr(.assign(.identifier(savedPv), .assign, .identifier("$ch_g_pv"))))
                    emit(.expr(.assign(.identifier(savedPt), .assign, .identifier("$ch_g_pt"))))
                    emit(.expr(.assign(.identifier("$ch_g_pk"), .assign, .number(0))))
                    scopeStack.append([:])
                    for s in finallyBody { lowerStmt(s) }
                    scopeStack.removeLast()
                    // Resume pending completion (unless finally itself returned/threw/broke)
                    let resumeNormalState = afterFinallyState
                    let resumeRetState = newState()
                    let resumeThrowState = newState()
                    let resumeJumpState = newState()
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier(savedPk), .number(1)),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeRetState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .ifStmt(
                            cond: .binary(.strictEq, .identifier(savedPk), .number(2)),
                            thenBranch: .block([
                                .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeThrowState)))),
                                .breakStmt(nil),
                            ]),
                            elseBranch: .ifStmt(
                                cond: .binary(.strictEq, .identifier(savedPk), .number(3)),
                                thenBranch: .block([
                                    .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeJumpState)))),
                                    .breakStmt(nil),
                                ]),
                                elseBranch: .block([
                                    .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeNormalState)))),
                                    .breakStmt(nil),
                                ])
                            )
                        )
                    ))
                    currentState = resumeRetState
                    emitGenReturn(.identifier(savedPv))
                    currentState = resumeThrowState
                    emit(.throwStmt(.identifier(savedPv)))
                    currentState = resumeJumpState
                    if !activeFinallyStates.isEmpty {
                        // Continue unwinding outer finally blocks if target depth is shallower
                        let hkTmp = freshTemp()
                        let htTmp = freshTemp()
                        emit(.ifStmt(
                            cond: .binary(.gt, .number(Double(activeFinallyStates.count)), .identifier(savedPt)),
                            thenBranch: .block([
                                .whileStmt(
                                    cond: .binary(.gt, .member(.identifier("$ch_g_hk"), "length"), .number(0)),
                                    body: .block([
                                        .expr(.assign(.identifier(hkTmp), .assign, .call(.member(.identifier("$ch_g_hk"), "pop"), []))),
                                        .expr(.assign(.identifier(htTmp), .assign, .call(.member(.identifier("$ch_g_ht"), "pop"), []))),
                                        .ifStmt(
                                            cond: .binary(.strictEq, .identifier(hkTmp), .number(2)),
                                            thenBranch: .block([
                                                .expr(.assign(.identifier("$ch_g_pk"), .assign, .number(3))),
                                                .expr(.assign(.identifier("$ch_g_pv"), .assign, .identifier(savedPv))),
                                                .expr(.assign(.identifier("$ch_g_pt"), .assign, .identifier(savedPt))),
                                                .expr(.assign(.identifier("$ch_g_st"), .assign, .identifier(htTmp))),
                                                .breakStmt(nil),
                                            ]),
                                            elseBranch: nil
                                        ),
                                    ])
                                ),
                                .breakStmt(nil),
                            ]),
                            elseBranch: nil
                        ))
                    }
                    emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .identifier(savedPv))))
                    emit(.breakStmt(nil))
                    currentState = afterFinallyState
                } else if let catchBody {
                    let catchState = newState()
                    let afterState = newState()
                    emit(.expr(.call(.member(.identifier("$ch_g_hk"), "push"), [.number(1)])))
                    emit(.expr(.call(.member(.identifier("$ch_g_ht"), "push"), [.number(Double(catchState))])))
                    handlerDepth += 1
                    if !keepOuterScope { scopeStack.append([:]) }
                    for s in tryBody { lowerStmt(s) }
                    if !keepOuterScope { scopeStack.removeLast() }
                    handlerDepth -= 1
                    emit(.expr(.call(.member(.identifier("$ch_g_hk"), "pop"), [])))
                    emit(.expr(.call(.member(.identifier("$ch_g_ht"), "pop"), [])))
                    jumpTo(afterState)

                    currentState = catchState
                    scopeStack.append([:])
                    if let catchVar {
                        let cvName = declareLocal(kind: .letKind, name: catchVar)
                        emit(.expr(.assign(.identifier(cvName), .assign, .identifier("$ch_g_ev"))))
                    }
                    for s in catchBody { lowerStmt(s) }
                    scopeStack.removeLast()
                    jumpTo(afterState)
                    currentState = afterState
                }

            case .withStmt(let obj, let body):
                let objVal = lowerExpr(obj)
                let wTmp = freshTemp()
                emit(.expr(.assign(.identifier(wTmp), .assign, .call(.identifier("__ch_to_object"), [objVal]))))
                activeWithObjs.append(wTmp)
                lowerStmt(body)
                activeWithObjs.removeLast()

            case .debuggerStmt:
                break

            case .sourcePos, .lazyBody:
                // Keep the position with the code of the statement in its state.
                emit(stmt)

            case .funcDecl(let name, let params, let fl, let rp, let fbody, let isNonCtor, let hasNonSimple, let genKind, let hints):
                let fnDisplayName = name.hasPrefix("__ch_def") ? "default" : name
                let targetName = declareLocal(kind: .varKind, name: name)
                emit(.expr(.assign(
                    .identifier(targetName),
                    .assign,
                    .functionExpr(name: fnDisplayName, params: params, formalLength: fl, restParam: rp, body: fbody, isArrow: false, isNonConstructor: isNonCtor, hasNonSimpleParams: hasNonSimple, generatorKind: genKind, typeHints: hints)
                )))

            case .classDecl(let name, let sc, let ctor, let methods, let fields, let sb):
                let targetName = declareLocal(kind: .letKind, name: name)
                let loweredCls = lowerClassExpr(name: name, superClass: sc, ctor: ctor, methods: methods, fields: fields, sb: sb)
                emit(.expr(.assign(.identifier(targetName), .assign, loweredCls)))
            }
        }

        private mutating func lowerClassExpr(
            name: String?,
            superClass: Expr?,
            ctor: ClassMethod?,
            methods: [ClassMethod],
            fields: [ClassField],
            sb: [[Stmt]]
        ) -> Expr {
            var loweredSc: Expr? = nil
            if let sc = superClass {
                let v = lowerExpr(sc)
                let t = freshTemp()
                emit(.expr(.assign(.identifier(t), .assign, v)))
                loweredSc = .identifier(t)
            }
            let loweredMethods: [ClassMethod] = methods.map { m in
                guard let ke = m.keyExpr else { return m }
                let lv = lowerExpr(ke)
                let kt = freshTemp()
                emit(.expr(.assign(.identifier(kt), .assign, lv)))
                return ClassMethod(
                    name: m.name,
                    keyExpr: .identifier(kt),
                    isPrivate: m.isPrivate,
                    kind: m.kind,
                    params: m.params,
                    formalLength: m.formalLength,
                    restParam: m.restParam,
                    body: m.body,
                    isStatic: m.isStatic,
                    hasNonSimpleParams: m.hasNonSimpleParams,
                    generatorKind: m.generatorKind
                )
            }
            let loweredFields: [ClassField] = fields.map { f in
                guard let ke = f.keyExpr else { return f }
                let lv = lowerExpr(ke)
                let kt = freshTemp()
                emit(.expr(.assign(.identifier(kt), .assign, lv)))
                return ClassField(
                    name: f.name,
                    keyExpr: .identifier(kt),
                    isPrivate: f.isPrivate,
                    isStatic: f.isStatic,
                    initExpr: f.initExpr,
                    staticBlockIndex: f.staticBlockIndex
                )
            }
            return .classExpr(name: name, superClass: loweredSc, constructor: ctor, methods: loweredMethods, fields: loweredFields, staticBlocks: sb)
        }

        private mutating func emitPopHandlersDownTo(_ depth: Int) {
            emit(.whileStmt(
                cond: .binary(.gt, .member(.identifier("$ch_g_hk"), "length"), .number(Double(depth))),
                body: .block([
                    .expr(.call(.member(.identifier("$ch_g_hk"), "pop"), [])),
                    .expr(.call(.member(.identifier("$ch_g_ht"), "pop"), [])),
                ])
            ))
        }

        private mutating func emitAsyncAwait(_ valExpr: Expr) -> Expr {
            let resumeState = newState()
            let resTmp = freshTemp()
            emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeState)))))
            emit(.returnStmt(.object([("value", valExpr), ("__ch_await", .bool(true))])))
            currentState = resumeState
            emit(.ifStmt(
                cond: .binary(.strictEq, .identifier("$ch_g_cmd"), .number(4)),
                thenBranch: .block([
                    .expr(.assign(.identifier("$ch_g_cmd"), .assign, .number(0))),
                    .throwStmt(.identifier("$ch_g_arg")),
                ]),
                elseBranch: nil
            ))
            emit(.expr(.assign(.identifier(resTmp), .assign, .identifier("$ch_g_arg"))))
            return .identifier(resTmp)
        }

        private mutating func emitAsyncIterClose(_ iterVar: String) {
            let retFn = freshTemp()
            let retRaw = freshTemp()
            let closeDoneState = newState()
            emit(.expr(.assign(.identifier(retFn), .assign, .call(.identifier("__ch_async_get_method"), [.identifier(iterVar), .string("return")]))))
            emit(.ifStmt(
                cond: .binary(.strictEq, .identifier(retFn), .undefined),
                thenBranch: .block([
                    .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(closeDoneState)))),
                    .breakStmt(nil),
                ]),
                elseBranch: nil
            ))
            emit(.expr(.assign(.identifier(retRaw), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(retFn)]))))
            let retAwaited = emitAsyncAwait(.identifier(retRaw))
            emit(.expr(.call(.identifier("__ch_async_iter_step_check"), [retAwaited])))
            jumpTo(closeDoneState)
            currentState = closeDoneState
        }

        private mutating func emitAsyncIterCloseQuiet(_ iterVar: String) {
            usesHandlers = true
            let swallowState = newState()
            let afterCloseState = newState()
            let retFn = freshTemp()
            let retRaw = freshTemp()
            emit(.expr(.call(.member(.identifier("$ch_g_hk"), "push"), [.number(1)])))
            emit(.expr(.call(.member(.identifier("$ch_g_ht"), "push"), [.number(Double(swallowState))])))
            emit(.expr(.assign(.identifier(retFn), .assign, .call(.identifier("__ch_async_get_method"), [.identifier(iterVar), .string("return")]))))
            emit(.ifStmt(
                cond: .binary(.strictEq, .identifier(retFn), .undefined),
                thenBranch: .block([
                    .expr(.call(.member(.identifier("$ch_g_hk"), "pop"), [])),
                    .expr(.call(.member(.identifier("$ch_g_ht"), "pop"), [])),
                    .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(afterCloseState)))),
                    .breakStmt(nil),
                ]),
                elseBranch: nil
            ))
            emit(.expr(.assign(.identifier(retRaw), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(retFn)]))))
            _ = emitAsyncAwait(.identifier(retRaw))
            emit(.expr(.call(.member(.identifier("$ch_g_hk"), "pop"), [])))
            emit(.expr(.call(.member(.identifier("$ch_g_ht"), "pop"), [])))
            jumpTo(afterCloseState)
            currentState = swallowState
            jumpTo(afterCloseState)
            currentState = afterCloseState
        }

        private mutating func closeIterators(from minIdx: Int) {
            if minIdx >= loopTargets.count { return }
            var i = loopTargets.count - 1
            while i >= minIdx {
                if let iv = loopTargets[i].iterVar {
                    if loopTargets[i].isAsyncIter {
                        emitAsyncIterClose(iv)
                    } else {
                        emit(.expr(.call(.identifier("__ch_iter_close"), [.identifier(iv)])))
                    }
                }
                i -= 1
            }
        }

        private mutating func lowerLoop(_ stmt: Stmt, label: String?) {
            switch stmt {
            case .forStmt(let initStmt, let cond, let update, let body):
                scopeStack.append([:])
                if let initStmt { lowerStmt(initStmt) }
                let condState = newState()
                let updateState = newState()
                let exitState = newState()
                jumpTo(condState)

                currentState = condState
                if let cond {
                    let cExpr = lowerExpr(cond)
                    emit(.ifStmt(
                        cond: .unary(.not, cExpr),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(exitState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                }
                loopTargets.append(.init(label: label, breakState: exitState, continueState: updateState, iterVar: nil, isAsyncIter: false, finallyDepth: activeFinallyStates.count, handlerDepth: handlerDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                if let update {
                    if !containsSuspend(expr: update) {
                        emit(.expr(rewriteExpr(update)))
                        jumpTo(condState)
                    } else {
                        jumpTo(updateState)
                    }
                } else {
                    jumpTo(condState)
                }

                currentState = updateState
                if let update {
                    let uExpr = lowerExpr(update)
                    emit(.expr(uExpr))
                }
                jumpTo(condState)
                currentState = exitState
                scopeStack.removeLast()

            case .whileStmt(let cond, let body):
                let condState = newState()
                let exitState = newState()
                jumpTo(condState)

                currentState = condState
                let cExpr = lowerExpr(cond)
                emit(.ifStmt(
                    cond: .unary(.not, cExpr),
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(exitState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                loopTargets.append(.init(label: label, breakState: exitState, continueState: condState, iterVar: nil, isAsyncIter: false, finallyDepth: activeFinallyStates.count, handlerDepth: handlerDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                jumpTo(condState)
                currentState = exitState

            case .doWhileStmt(let body, let cond):
                let bodyState = newState()
                let condState = newState()
                let exitState = newState()
                jumpTo(bodyState)

                currentState = bodyState
                loopTargets.append(.init(label: label, breakState: exitState, continueState: condState, iterVar: nil, isAsyncIter: false, finallyDepth: activeFinallyStates.count, handlerDepth: handlerDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                jumpTo(condState)

                currentState = condState
                let cExpr = lowerExpr(cond)
                emit(.ifStmt(
                    cond: cExpr,
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(bodyState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: .block([
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(exitState)))),
                        .breakStmt(nil),
                    ])
                ))
                currentState = exitState

            case .forInStmt(let isDecl, let dk, let target, let iterable, let body):
                scopeStack.append([:])
                let itExpr = lowerExpr(iterable)
                let keysVar = freshTemp()
                let idxVar = freshTemp()
                emit(.expr(.assign(.identifier(keysVar), .assign, .call(.identifier("__ch_for_in_keys"), [itExpr]))))
                emit(.expr(.assign(.identifier(idxVar), .assign, .number(0))))
                let condState = newState()
                let updateState = newState()
                let exitState = newState()
                jumpTo(condState)

                currentState = condState
                emit(.ifStmt(
                    cond: .unary(.not, .binary(.lt, .identifier(idxVar), .member(.identifier(keysVar), "length"))),
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(exitState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                if case .identifier(let vn) = target {
                    let bound = isDecl ? declareLocal(kind: dk, name: vn) : resolveIdent(vn)
                    emit(.expr(.assign(.identifier(bound), .assign, .index(.identifier(keysVar), .identifier(idxVar)))))
                } else {
                    let assigned = lowerExpr(.assign(target, .assign, .index(.identifier(keysVar), .identifier(idxVar))))
                    if case .assign = assigned { emit(.expr(assigned)) }
                }
                loopTargets.append(.init(label: label, breakState: exitState, continueState: updateState, iterVar: nil, isAsyncIter: false, finallyDepth: activeFinallyStates.count, handlerDepth: handlerDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                jumpTo(updateState)

                currentState = updateState
                emit(.expr(.update(isPrefix: false, isIncrement: true, target: .identifier(idxVar))))
                jumpTo(condState)
                currentState = exitState
                scopeStack.removeLast()

            case .forOfStmt(let isDecl, let dk, let target, let iterable, let body):
                scopeStack.append([:])
                let itExpr = lowerExpr(iterable)
                let iterVar = freshTemp()
                let nextVar = freshTemp()
                let stepVar = freshTemp()
                emit(.expr(.assign(.identifier(iterVar), .assign, .call(.identifier("__ch_get_iter"), [itExpr]))))
                emit(.expr(.assign(.identifier(nextVar), .assign, .member(.identifier(iterVar), "next"))))
                let condState = newState()
                let exitState = newState()
                jumpTo(condState)

                currentState = condState
                emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_iter_step"), [.identifier(iterVar), .identifier(nextVar)]))))
                emit(.ifStmt(
                    cond: .member(.identifier(stepVar), "done"),
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(exitState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                if case .identifier(let vn) = target {
                    let bound = isDecl ? declareLocal(kind: dk, name: vn) : resolveIdent(vn)
                    emit(.expr(.assign(.identifier(bound), .assign, .member(.identifier(stepVar), "value"))))
                } else {
                    let assigned = lowerExpr(.assign(target, .assign, .member(.identifier(stepVar), "value")))
                    if case .assign = assigned { emit(.expr(assigned)) }
                }
                loopTargets.append(.init(label: label, breakState: exitState, continueState: condState, iterVar: iterVar, isAsyncIter: false, finallyDepth: activeFinallyStates.count, handlerDepth: handlerDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                jumpTo(condState)
                currentState = exitState
                scopeStack.removeLast()

            case .forAwaitOfStmt(let isDecl, let dk, let target, let iterable, let body):
                usesHandlers = true
                scopeStack.append([:])
                let itExpr = lowerExpr(iterable)
                let iterVar = freshTemp()
                let nextVar = freshTemp()
                let stepRawVar = freshTemp()
                let stepVar = freshTemp()
                let valVar = freshTemp()
                emit(.expr(.assign(.identifier(iterVar), .assign, .call(.identifier("__ch_get_async_iter"), [itExpr]))))
                emit(.expr(.assign(.identifier(nextVar), .assign, .member(.identifier(iterVar), "next"))))
                let condState = newState()
                let bodyCatchState = newState()
                let exitState = newState()
                let outerHandlerDepth = handlerDepth
                jumpTo(condState)

                currentState = condState
                emit(.expr(.assign(.identifier(stepRawVar), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(nextVar)]))))
                let stepAwaited = emitAsyncAwait(.identifier(stepRawVar))
                emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_async_iter_step_check"), [stepAwaited]))))
                emit(.ifStmt(
                    cond: .member(.identifier(stepVar), "done"),
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(exitState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                emit(.expr(.assign(.identifier(valVar), .assign, .member(.identifier(stepVar), "value"))))

                emit(.expr(.call(.member(.identifier("$ch_g_hk"), "push"), [.number(1)])))
                emit(.expr(.call(.member(.identifier("$ch_g_ht"), "push"), [.number(Double(bodyCatchState))])))
                handlerDepth += 1
                if case .identifier(let vn) = target {
                    let bound = isDecl ? declareLocal(kind: dk, name: vn) : resolveIdent(vn)
                    emit(.expr(.assign(.identifier(bound), .assign, .identifier(valVar))))
                } else {
                    let assigned = lowerExpr(.assign(target, .assign, .identifier(valVar)))
                    if case .assign = assigned { emit(.expr(assigned)) }
                }
                loopTargets.append(.init(label: label, breakState: exitState, continueState: condState, iterVar: iterVar, isAsyncIter: true, finallyDepth: activeFinallyStates.count, handlerDepth: outerHandlerDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                handlerDepth -= 1
                emit(.expr(.call(.member(.identifier("$ch_g_hk"), "pop"), [])))
                emit(.expr(.call(.member(.identifier("$ch_g_ht"), "pop"), [])))
                jumpTo(condState)

                currentState = bodyCatchState
                let savedErr = freshTemp()
                emit(.expr(.assign(.identifier(savedErr), .assign, .identifier("$ch_g_ev"))))
                emitAsyncIterCloseQuiet(iterVar)
                emit(.throwStmt(.identifier(savedErr)))

                currentState = exitState
                if usesFinally {
                    emitPopHandlersDownTo(outerHandlerDepth)
                }
                scopeStack.removeLast()

            default:
                break
            }
        }

        // MARK: - Expression Lowering

        private mutating func lowerExpr(_ expr: Expr) -> Expr {
            if !containsSuspend(expr: expr) {
                return rewriteExpr(expr)
            }
            switch expr {
            case .yieldExpr(let inner, let delegate):
                if !delegate {
                    let rawVal = inner.map { lowerExpr($0) } ?? .undefined
                    let yVal = isAsync ? emitAsyncAwait(rawVal) : rawVal
                    let resumeState = newState()
                    let resTmp = freshTemp()
                    emit(.expr(.assign(.identifier("$ch_g_yv"), .assign, yVal)))
                    emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeState)))))
                    emit(.returnStmt(iterResult(value: .identifier("$ch_g_yv"), done: false)))
                    currentState = resumeState
                    let retState = newState()
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier("$ch_g_cmd"), .number(0)),
                        thenBranch: .expr(.assign(.identifier(resTmp), .assign, .identifier("$ch_g_arg"))),
                        elseBranch: .block([
                            .ifStmt(
                                cond: .binary(.strictEq, .identifier("$ch_g_cmd"), .number(2)),
                                thenBranch: .block([
                                    .expr(.assign(.identifier("$ch_g_cmd"), .assign, .number(0))),
                                    .throwStmt(.identifier("$ch_g_arg")),
                                ]),
                                elseBranch: .block([
                                    .expr(.assign(.identifier("$ch_g_cmd"), .assign, .number(0))),
                                    .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retState)))),
                                    .breakStmt(nil),
                                ])
                            ),
                        ])
                    ))
                    currentState = retState
                    if isAsync {
                        let retArg = emitAsyncAwait(.identifier("$ch_g_arg"))
                        emitGenReturn(retArg)
                    } else {
                        emitGenReturn(.identifier("$ch_g_arg"))
                    }
                    currentState = resumeState
                    return .identifier(resTmp)
                }

                // `yield* iterable` delegation with .next(v) / .throw(e) / .return(v) forwarding
                if isAsync {
                    let itExpr = inner.map { lowerExpr($0) } ?? .undefined
                    let iterVar = freshTemp()
                    let nextVar = freshTemp()
                    let stepRawVar = freshTemp()
                    let stepVar = freshTemp()
                    let valVar = freshTemp()
                    let argSaveVar = freshTemp()
                    let methodVar = freshTemp()
                    let resTmp = freshTemp()

                    emit(.expr(.assign(.identifier(iterVar), .assign, .call(.identifier("__ch_get_async_iter"), [itExpr]))))
                    emit(.expr(.assign(.identifier(nextVar), .assign, .member(.identifier(iterVar), "next"))))
                    emit(.expr(.assign(.identifier(stepRawVar), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(nextVar), .undefined]))))
                    let firstAwaited = emitAsyncAwait(.identifier(stepRawVar))
                    emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_async_iter_step_check"), [firstAwaited]))))

                    let checkState = newState()
                    let resumeState = newState()
                    let throwBranchState = newState()
                    let throwCloseCallState = newState()
                    let throwTypeErrState = newState()
                    let retBranchState = newState()
                    let retFinishState = newState()
                    let doneState = newState()

                    jumpTo(checkState)

                    currentState = checkState
                    emit(.ifStmt(
                        cond: .member(.identifier(stepVar), "done"),
                        thenBranch: .block([
                            .expr(.assign(.identifier(resTmp), .assign, .member(.identifier(stepVar), "value"))),
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(doneState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                    emit(.expr(.assign(.identifier(valVar), .assign, .member(.identifier(stepVar), "value"))))
                    emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeState)))))
                    emit(.returnStmt(iterResult(value: .identifier(valVar), done: false)))

                    currentState = resumeState
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier("$ch_g_cmd"), .number(2)),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_cmd"), .assign, .number(0))),
                            .expr(.assign(.identifier(argSaveVar), .assign, .identifier("$ch_g_arg"))),
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(throwBranchState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier("$ch_g_cmd"), .number(1)),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_cmd"), .assign, .number(0))),
                            .expr(.assign(.identifier(argSaveVar), .assign, .identifier("$ch_g_arg"))),
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retBranchState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                    emit(.expr(.assign(.identifier(argSaveVar), .assign, .identifier("$ch_g_arg"))))
                    emit(.expr(.assign(.identifier(stepRawVar), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(nextVar), .identifier(argSaveVar)]))))
                    let nextAwaited = emitAsyncAwait(.identifier(stepRawVar))
                    emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_async_iter_step_check"), [nextAwaited]))))
                    jumpTo(checkState)

                    currentState = throwBranchState
                    emit(.expr(.assign(.identifier(methodVar), .assign, .call(.identifier("__ch_async_get_method"), [.identifier(iterVar), .string("throw")]))))
                    let throwCallState = newState()
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier(methodVar), .undefined),
                        thenBranch: .block([
                            .expr(.assign(.identifier(methodVar), .assign, .call(.identifier("__ch_async_get_method"), [.identifier(iterVar), .string("return")]))),
                            .ifStmt(
                                cond: .binary(.strictEq, .identifier(methodVar), .undefined),
                                thenBranch: .block([
                                    .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(throwTypeErrState)))),
                                    .breakStmt(nil),
                                ]),
                                elseBranch: .block([
                                    .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(throwCloseCallState)))),
                                    .breakStmt(nil),
                                ])
                            ),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(throwCallState)))),
                            .breakStmt(nil),
                        ])
                    ))

                    currentState = throwCloseCallState
                    emit(.expr(.assign(.identifier(stepRawVar), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(methodVar)]))))
                    let closeAwaited = emitAsyncAwait(.identifier(stepRawVar))
                    emit(.expr(.call(.identifier("__ch_async_iter_step_check"), [closeAwaited])))
                    jumpTo(throwTypeErrState)

                    currentState = throwTypeErrState
                    emit(.throwStmt(.newExpr(.identifier("TypeError"), [.string("The iterator does not provide a 'throw' method")])))

                    currentState = throwCallState
                    emit(.expr(.assign(.identifier(stepRawVar), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(methodVar), .identifier(argSaveVar)]))))
                    let throwAwaited = emitAsyncAwait(.identifier(stepRawVar))
                    emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_async_iter_step_check"), [throwAwaited]))))
                    jumpTo(checkState)

                    currentState = retBranchState
                    let awaitedRetArg = emitAsyncAwait(.identifier(argSaveVar))
                    emit(.expr(.assign(.identifier(argSaveVar), .assign, awaitedRetArg)))
                    emit(.expr(.assign(.identifier(methodVar), .assign, .call(.identifier("__ch_async_get_method"), [.identifier(iterVar), .string("return")]))))
                    let retNoMethodState = newState()
                    let retCallState = newState()
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier(methodVar), .undefined),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retNoMethodState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retCallState)))),
                            .breakStmt(nil),
                        ])
                    ))

                    currentState = retNoMethodState
                    let awaitedNoMethod = emitAsyncAwait(.identifier(argSaveVar))
                    emit(.expr(.assign(.identifier(resTmp), .assign, awaitedNoMethod)))
                    jumpTo(retFinishState)

                    currentState = retCallState
                    emit(.expr(.assign(.identifier(stepRawVar), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(methodVar), .identifier(argSaveVar)]))))
                    let retStepAwaited = emitAsyncAwait(.identifier(stepRawVar))
                    emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_async_iter_step_check"), [retStepAwaited]))))
                    let retDoneState = newState()
                    let retYieldState = newState()
                    emit(.ifStmt(
                        cond: .member(.identifier(stepVar), "done"),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retDoneState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retYieldState)))),
                            .breakStmt(nil),
                        ])
                    ))

                    currentState = retDoneState
                    emit(.expr(.assign(.identifier(valVar), .assign, .member(.identifier(stepVar), "value"))))
                    let awaitedRetDone = emitAsyncAwait(.identifier(valVar))
                    emit(.expr(.assign(.identifier(resTmp), .assign, awaitedRetDone)))
                    jumpTo(retFinishState)

                    currentState = retYieldState
                    emit(.expr(.assign(.identifier(valVar), .assign, .member(.identifier(stepVar), "value"))))
                    emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeState)))))
                    emit(.returnStmt(iterResult(value: .identifier(valVar), done: false)))

                    currentState = retFinishState
                    emitGenReturn(.identifier(resTmp))

                    currentState = doneState
                    return .identifier(resTmp)
                }

                let itExpr = inner.map { lowerExpr($0) } ?? .undefined
                let iterVar = freshTemp()
                let nextVar = freshTemp()
                let stepVar = freshTemp()
                let resTmp = freshTemp()
                emit(.expr(.assign(.identifier(iterVar), .assign, .call(.identifier("__ch_get_iter"), [itExpr]))))
                emit(.expr(.assign(.identifier(nextVar), .assign, .member(.identifier(iterVar), "next"))))
                emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_iter_step_arg"), [.identifier(iterVar), .identifier(nextVar), .undefined]))))

                let checkState = newState()
                let resumeState = newState()
                let retBranchState = newState()
                let retFinishState = newState()
                let doneState = newState()

                jumpTo(checkState)

                currentState = checkState
                emit(.ifStmt(
                    cond: .member(.identifier(stepVar), "done"),
                    thenBranch: .block([
                        .expr(.assign(.identifier(resTmp), .assign, .member(.identifier(stepVar), "value"))),
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(doneState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeState)))))
                emit(.returnStmt(.identifier(stepVar)))

                currentState = resumeState
                emit(.ifStmt(
                    cond: .binary(.strictEq, .identifier("$ch_g_cmd"), .number(2)),
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_g_cmd"), .assign, .number(0))),
                        .expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_iter_throw_or_close"), [.identifier(iterVar), .identifier("$ch_g_arg")]))),
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(checkState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                emit(.ifStmt(
                    cond: .binary(.strictEq, .identifier("$ch_g_cmd"), .number(1)),
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_g_cmd"), .assign, .number(0))),
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retBranchState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_iter_step_arg"), [.identifier(iterVar), .identifier(nextVar), .identifier("$ch_g_arg")]))))
                jumpTo(checkState)

                currentState = retBranchState
                emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_iter_return_or_done"), [.identifier(iterVar), .identifier("$ch_g_arg")]))))
                emit(.ifStmt(
                    cond: .binary(.strictEq, .identifier(stepVar), .undefined),
                    thenBranch: .block([
                        .expr(.assign(.identifier(resTmp), .assign, .identifier("$ch_g_arg"))),
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retFinishState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                emit(.ifStmt(
                    cond: .member(.identifier(stepVar), "done"),
                    thenBranch: .block([
                        .expr(.assign(.identifier(resTmp), .assign, .member(.identifier(stepVar), "value"))),
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(retFinishState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                emit(.expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(resumeState)))))
                emit(.returnStmt(.identifier(stepVar)))

                currentState = retFinishState
                emitGenReturn(.identifier(resTmp))

                currentState = doneState
                return .identifier(resTmp)

            case .awaitExpr(let inner):
                let awaited = lowerExpr(inner)
                if isAsync {
                    return emitAsyncAwait(awaited)
                }
                return awaited

            case .unary(let op, let e):
                return .unary(op, lowerExpr(e))

            case .binary(let op, let lhs, let rhs):
                if op == .logicalAnd || op == .logicalOr || op == .nullish {
                    let lVal = lowerExpr(lhs)
                    if !containsSuspend(expr: rhs) {
                        return .binary(op, lVal, rewriteExpr(rhs))
                    }
                    let resTmp = freshTemp()
                    emit(.expr(.assign(.identifier(resTmp), .assign, lVal)))
                    let evalRhsState = newState()
                    let joinState = newState()
                    let cond: Expr
                    switch op {
                    case .logicalAnd: cond = .identifier(resTmp)
                    case .logicalOr: cond = .unary(.not, .identifier(resTmp))
                    default: cond = .binary(.eq, .identifier(resTmp), .null)
                    }
                    emit(.ifStmt(
                        cond: cond,
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(evalRhsState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(joinState)))),
                            .breakStmt(nil),
                        ])
                    ))
                    currentState = evalRhsState
                    let rVal = lowerExpr(rhs)
                    emit(.expr(.assign(.identifier(resTmp), .assign, rVal)))
                    jumpTo(joinState)
                    currentState = joinState
                    return .identifier(resTmp)
                }
                let lVal = lowerExpr(lhs)
                let lSaved: Expr
                if containsSuspend(expr: rhs) {
                    let t = freshTemp()
                    emit(.expr(.assign(.identifier(t), .assign, lVal)))
                    lSaved = .identifier(t)
                } else {
                    lSaved = lVal
                }
                let rVal = lowerExpr(rhs)
                return .binary(op, lSaved, rVal)

            case .ternary(let c, let t, let f):
                let cVal = lowerExpr(c)
                if !containsSuspend(expr: t) && !containsSuspend(expr: f) {
                    return .ternary(cVal, rewriteExpr(t), rewriteExpr(f))
                }
                let resTmp = freshTemp()
                let tState = newState()
                let fState = newState()
                let joinState = newState()
                emit(.ifStmt(
                    cond: cVal,
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(tState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: .block([
                        .expr(.assign(.identifier("$ch_g_st"), .assign, .number(Double(fState)))),
                        .breakStmt(nil),
                    ])
                ))
                currentState = tState
                let tVal = lowerExpr(t)
                emit(.expr(.assign(.identifier(resTmp), .assign, tVal)))
                jumpTo(joinState)
                currentState = fState
                let fVal = lowerExpr(f)
                emit(.expr(.assign(.identifier(resTmp), .assign, fVal)))
                jumpTo(joinState)
                currentState = joinState
                return .identifier(resTmp)

            case .assign(let lhs, let op, let rhs):
                if op == .assign, case .array(let elems) = lhs, containsSuspend(expr: lhs) {
                    let rhsVal = lowerExpr(rhs)
                    let rhsTmp = freshTemp()
                    let iterTmp = freshTemp()
                    let nextTmp = freshTemp()
                    let doneTmp = freshTemp()
                    let errTmp = freshTemp()
                    let iterId = Expr.identifier(iterTmp)
                    let nextId = Expr.identifier(nextTmp)
                    let doneId = Expr.identifier(doneTmp)
                    emit(.expr(.assign(.identifier(rhsTmp), .assign, rhsVal)))
                    emit(.expr(.assign(iterId, .assign, .call(.identifier("__ch_get_iter"), [.identifier(rhsTmp)]))))
                    emit(.expr(.assign(nextId, .assign, .member(iterId, "next"))))
                    emit(.expr(.assign(doneId, .assign, .bool(false))))

                    var tryStmts: [Stmt] = []
                    func preEvalDestructTarget(_ tgt: Expr) -> Expr {
                        switch tgt {
                        case .member(let o, let p):
                            let oTmp = freshTemp()
                            tryStmts.append(.expr(.assign(.identifier(oTmp), .assign, o)))
                            return .member(.identifier(oTmp), p)
                        case .index(let o, let k):
                            let oTmp = freshTemp()
                            let kTmp = freshTemp()
                            tryStmts.append(.expr(.assign(.identifier(oTmp), .assign, o)))
                            tryStmts.append(.expr(.assign(.identifier(kTmp), .assign, k)))
                            return .index(.identifier(oTmp), .identifier(kTmp))
                        default:
                            return tgt
                        }
                    }
                    for el in elems {
                        if case .spread(let restTarget) = el {
                            let evalRestTarget = preEvalDestructTarget(restTarget)
                            let restTmp = freshTemp()
                            let stepTmp = freshTemp()
                            tryStmts.append(.expr(.assign(.identifier(restTmp), .assign, .array([]))))
                            tryStmts.append(.whileStmt(
                                cond: .unary(.not, doneId),
                                body: .block([
                                    .expr(.assign(doneId, .assign, .bool(true))),
                                    .expr(.assign(.identifier(stepTmp), .assign, .call(.identifier("__ch_iter_step"), [iterId, nextId]))),
                                    .ifStmt(
                                        cond: .unary(.not, .member(.identifier(stepTmp), "done")),
                                        thenBranch: .block([
                                            .expr(.assign(doneId, .assign, .bool(false))),
                                            .expr(.call(.member(.identifier(restTmp), "push"), [.member(.identifier(stepTmp), "value")])),
                                        ]),
                                        elseBranch: nil
                                    ),
                                ])
                            ))
                            tryStmts.append(.expr(.assign(evalRestTarget, .assign, .identifier(restTmp))))
                            continue
                        }
                        if case .hole = el {
                            let stepTmp = freshTemp()
                            tryStmts.append(.ifStmt(
                                cond: .unary(.not, doneId),
                                thenBranch: .block([
                                    .expr(.assign(doneId, .assign, .bool(true))),
                                    .expr(.assign(.identifier(stepTmp), .assign, .call(.identifier("__ch_iter_step"), [iterId, nextId]))),
                                    .ifStmt(
                                        cond: .unary(.not, .member(.identifier(stepTmp), "done")),
                                        thenBranch: .expr(.assign(doneId, .assign, .bool(false))),
                                        elseBranch: nil
                                    ),
                                ]),
                                elseBranch: nil
                            ))
                            continue
                        }
                        let subTarget: Expr
                        let defExpr: Expr?
                        if case .assign(let st, .assign, let df) = el {
                            subTarget = st
                            defExpr = df
                        } else {
                            subTarget = el
                            defExpr = nil
                        }
                        let evalSubTarget = preEvalDestructTarget(subTarget)
                        let itemTmp = freshTemp()
                        let stepTmp = freshTemp()
                        tryStmts.append(.expr(.assign(.identifier(itemTmp), .assign, .undefined)))
                        tryStmts.append(.ifStmt(
                            cond: .unary(.not, doneId),
                            thenBranch: .block([
                                .expr(.assign(doneId, .assign, .bool(true))),
                                .expr(.assign(.identifier(stepTmp), .assign, .call(.identifier("__ch_iter_step"), [iterId, nextId]))),
                                .ifStmt(
                                    cond: .unary(.not, .member(.identifier(stepTmp), "done")),
                                    thenBranch: .block([
                                        .expr(.assign(doneId, .assign, .bool(false))),
                                        .expr(.assign(.identifier(itemTmp), .assign, .member(.identifier(stepTmp), "value"))),
                                    ]),
                                    elseBranch: nil
                                ),
                            ]),
                            elseBranch: nil
                        ))
                        if let defExpr {
                            tryStmts.append(.ifStmt(
                                cond: .binary(.strictEq, .identifier(itemTmp), .undefined),
                                thenBranch: .expr(.assign(.identifier(itemTmp), .assign, defExpr)),
                                elseBranch: nil
                            ))
                        }
                        tryStmts.append(.expr(.assign(evalSubTarget, .assign, .identifier(itemTmp))))
                    }

                    lowerStmt(.tryCatch(
                        tryBody: tryStmts,
                        catchVar: errTmp,
                        catchBody: [
                            .ifStmt(
                                cond: .unary(.not, doneId),
                                thenBranch: .block([
                                    .expr(.assign(doneId, .assign, .bool(true))),
                                    .expr(.call(.identifier("__ch_iter_close_quiet"), [iterId])),
                                ]),
                                elseBranch: nil
                            ),
                            .throwStmt(.identifier(errTmp)),
                        ],
                        finallyBody: [
                            .ifStmt(
                                cond: .unary(.not, doneId),
                                thenBranch: .block([
                                    .expr(.assign(doneId, .assign, .bool(true))),
                                    .expr(.call(.identifier("__ch_iter_close"), [iterId])),
                                ]),
                                elseBranch: nil
                            ),
                        ]
                    ))
                    return .identifier(rhsTmp)
                }
                let lVal = lowerExpr(lhs)
                let rVal = lowerExpr(rhs)
                return .assign(lVal, op, rVal)

            case .call(let callee, let args):
                // Preserve method receiver `obj.m(yield x)` cleanly when args contain yield
                if case .member(let obj, let prop) = callee, args.contains(where: { containsSuspend(expr: $0) }) {
                    let oVal = lowerExpr(obj)
                    let oTmp = freshTemp()
                    let fTmp = freshTemp()
                    emit(.expr(.assign(.identifier(oTmp), .assign, oVal)))
                    emit(.expr(.assign(.identifier(fTmp), .assign, .member(.identifier(oTmp), prop))))
                    var loweredArgs: [Expr] = []
                    for (idx, arg) in args.enumerated() {
                        let aVal = lowerExpr(arg)
                        if args[(idx + 1)...].contains(where: { containsSuspend(expr: $0) }) {
                            let t = freshTemp()
                            emit(.expr(.assign(.identifier(t), .assign, aVal)))
                            loweredArgs.append(.identifier(t))
                        } else {
                            loweredArgs.append(aVal)
                        }
                    }
                    return .call(.member(.identifier(fTmp), "call"), [.identifier(oTmp)] + loweredArgs)
                }
                let cVal = lowerExpr(callee)
                let cSaved: Expr
                if args.contains(where: { containsSuspend(expr: $0) }) {
                    let t = freshTemp()
                    emit(.expr(.assign(.identifier(t), .assign, cVal)))
                    cSaved = .identifier(t)
                } else {
                    cSaved = cVal
                }
                var loweredArgs: [Expr] = []
                for (idx, arg) in args.enumerated() {
                    let aVal = lowerExpr(arg)
                    if args[(idx + 1)...].contains(where: { containsSuspend(expr: $0) }) {
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, aVal)))
                        loweredArgs.append(.identifier(t))
                    } else {
                        loweredArgs.append(aVal)
                    }
                }
                return .call(cSaved, loweredArgs)

            case .dynamicImport(let spec, let opt, let phase):
                let sVal = lowerExpr(spec)
                if let opt {
                    let sSaved: Expr
                    if containsSuspend(expr: opt) {
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, sVal)))
                        sSaved = .identifier(t)
                    } else {
                        sSaved = sVal
                    }
                    let oVal = lowerExpr(opt)
                    return .dynamicImport(specifier: sSaved, options: oVal, phase: phase)
                }
                return .dynamicImport(specifier: sVal, options: nil, phase: phase)

            case .newExpr(let callee, let args):
                let cVal = lowerExpr(callee)
                let cSaved: Expr
                if args.contains(where: { containsSuspend(expr: $0) }) {
                    let t = freshTemp()
                    emit(.expr(.assign(.identifier(t), .assign, cVal)))
                    cSaved = .identifier(t)
                } else {
                    cSaved = cVal
                }
                var loweredArgs: [Expr] = []
                for (idx, arg) in args.enumerated() {
                    let aVal = lowerExpr(arg)
                    if args[(idx + 1)...].contains(where: { containsSuspend(expr: $0) }) {
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, aVal)))
                        loweredArgs.append(.identifier(t))
                    } else {
                        loweredArgs.append(aVal)
                    }
                }
                return .newExpr(cSaved, loweredArgs)

            case .array(let elems):
                var out: [Expr] = []
                for (idx, el) in elems.enumerated() {
                    let v = lowerExpr(el)
                    if elems[(idx + 1)...].contains(where: { containsSuspend(expr: $0) }) {
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, v)))
                        out.append(.identifier(t))
                    } else {
                        out.append(v)
                    }
                }
                return .array(out)

            case .object(let pairs):
                var out: [(String, Expr)] = []
                for (idx, p) in pairs.enumerated() {
                    let v = lowerExpr(p.1)
                    if pairs[(idx + 1)...].contains(where: { containsSuspend(expr: $0.1) }) {
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, v)))
                        out.append((p.0, .identifier(t)))
                    } else {
                        out.append((p.0, v))
                    }
                }
                return .object(out)

            case .objectRich(let items):
                var out: [ObjectPropItem] = []
                for item in items {
                    switch item {
                    case .staticProp(let k, let v):
                        let lv = lowerExpr(v)
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, lv)))
                        out.append(.staticProp(k, .identifier(t)))
                    case .setProto(let v):
                        let lv = lowerExpr(v)
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, lv)))
                        out.append(.setProto(.identifier(t)))
                    case .computedProp(let k, let v):
                        let lk = lowerExpr(k)
                        let kt = freshTemp()
                        emit(.expr(.assign(.identifier(kt), .assign, lk)))
                        let lv = lowerExpr(v)
                        let vt = freshTemp()
                        emit(.expr(.assign(.identifier(vt), .assign, lv)))
                        out.append(.computedProp(.identifier(kt), .identifier(vt)))
                    case .spread(let e):
                        let le = lowerExpr(e)
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, le)))
                        out.append(.spread(.identifier(t)))
                    case .getter(let k, let fn):
                        let lk = lowerExpr(k)
                        let kt = freshTemp()
                        emit(.expr(.assign(.identifier(kt), .assign, lk)))
                        out.append(.getter(.identifier(kt), fn))
                    case .setter(let k, let fn):
                        let lk = lowerExpr(k)
                        let kt = freshTemp()
                        emit(.expr(.assign(.identifier(kt), .assign, lk)))
                        out.append(.setter(.identifier(kt), fn))
                    }
                }
                return .objectRich(out)

            case .member(let obj, let prop):
                return .member(lowerExpr(obj), prop)

            case .privateMember(let obj, let prop):
                return .privateMember(lowerExpr(obj), prop)

            case .privateIn(let pName, let rhs):
                return .privateIn(pName, lowerExpr(rhs))

            case .index(let obj, let idx):
                let oVal = lowerExpr(obj)
                let oSaved: Expr
                if containsSuspend(expr: idx) {
                    let t = freshTemp()
                    emit(.expr(.assign(.identifier(t), .assign, oVal)))
                    oSaved = .identifier(t)
                } else {
                    oSaved = oVal
                }
                return .index(oSaved, lowerExpr(idx))

            case .spread(let e):
                return .spread(lowerExpr(e))

            case .sequence(let exprs):
                var out: [Expr] = []
                for (i, e) in exprs.enumerated() {
                    let v = lowerExpr(e)
                    if i + 1 < exprs.count {
                        emit(.expr(v))
                    } else {
                        out.append(v)
                    }
                }
                return out.first ?? .undefined

            case .classExpr(let name, let sc, let ctor, let methods, let fields, let sb):
                return lowerClassExpr(name: name, superClass: sc, ctor: ctor, methods: methods, fields: fields, sb: sb)

            default:
                return rewriteExpr(expr)
            }
        }

        // MARK: - Pure statement & identifier/this rewriters

        private func hasNonLocalControl(_ stmt: Stmt) -> Bool {
            switch stmt {
            case .returnStmt, .breakStmt, .continueStmt, .tryCatch:
                return true
            case .seq(let ss), .block(let ss):
                return ss.contains { hasNonLocalControl($0) }
            case .labeled(_, let b):
                return hasNonLocalControl(b)
            case .ifStmt(_, let t, let e):
                return hasNonLocalControl(t) || (e.map { hasNonLocalControl($0) } ?? false)
            default:
                return false
            }
        }

        private mutating func rewritePureStmt(_ stmt: Stmt) -> Stmt {
            switch stmt {
            case .expr(let e): return .expr(rewriteExpr(e))
            case .varDecl(let kind, let name, let initExpr):
                let targetName = declareLocal(kind: kind, name: name)
                if let initExpr {
                    return .expr(.assign(.identifier(targetName), .assign, rewriteExpr(initExpr)))
                }
                return .seq([])
            case .seq(let ss): return .seq(ss.map { rewritePureStmt($0) })
            case .block(let ss):
                scopeStack.append([:])
                let out = ss.map { rewritePureStmt($0) }
                scopeStack.removeLast()
                return .block(out)
            case .ifStmt(let c, let t, let e):
                return .ifStmt(cond: rewriteExpr(c), thenBranch: rewritePureStmt(t), elseBranch: e.map { rewritePureStmt($0) })
            case .whileStmt(let c, let b):
                return .whileStmt(cond: rewriteExpr(c), body: rewritePureStmt(b))
            case .doWhileStmt(let b, let c):
                return .doWhileStmt(body: rewritePureStmt(b), cond: rewriteExpr(c))
            case .forStmt(let i, let c, let u, let b):
                scopeStack.append([:])
                let ri = i.map { rewritePureStmt($0) }
                let rc = c.map { rewriteExpr($0) }
                let ru = u.map { rewriteExpr($0) }
                let rb = rewritePureStmt(b)
                scopeStack.removeLast()
                return .forStmt(initStmt: ri, cond: rc, update: ru, body: rb)
            case .throwStmt(let e):
                return .throwStmt(rewriteExpr(e))
            default:
                return stmt
            }
        }

        private func rewriteExpr(_ expr: Expr) -> Expr {
            switch expr {
            case .this: return .identifier("$ch_g_this")
            case .identifier(let id): return .identifier(resolveIdent(id))
            case .functionExpr, .classExpr: return expr
            case .array(let es): return .array(es.map { rewriteExpr($0) })
            case .object(let ps): return .object(ps.map { ($0.0, rewriteExpr($0.1)) })
            case .objectRich(let items):
                return .objectRich(items.map { item in
                    switch item {
                    case .staticProp(let k, let v): return .staticProp(k, rewriteExpr(v))
                    case .setProto(let v): return .setProto(rewriteExpr(v))
                    case .computedProp(let k, let v): return .computedProp(rewriteExpr(k), rewriteExpr(v))
                    case .spread(let e): return .spread(rewriteExpr(e))
                    case .getter(let k, let fn): return .getter(rewriteExpr(k), fn)
                    case .setter(let k, let fn): return .setter(rewriteExpr(k), fn)
                    }
                })
            case .spread(let e): return .spread(rewriteExpr(e))
            case .unary(let op, let e): return .unary(op, rewriteExpr(e))
            case .awaitExpr(let e): return .awaitExpr(rewriteExpr(e))
            case .yieldExpr(let e, let del): return .yieldExpr(e.map { rewriteExpr($0) }, delegate: del)
            case .binary(let op, let l, let r): return .binary(op, rewriteExpr(l), rewriteExpr(r))
            case .ternary(let c, let t, let f): return .ternary(rewriteExpr(c), rewriteExpr(t), rewriteExpr(f))
            case .assign(let l, let op, let r): return .assign(rewriteExpr(l), op, rewriteExpr(r))
            case .update(let p, let inc, let t): return .update(isPrefix: p, isIncrement: inc, target: rewriteExpr(t))
            case .member(let o, let p): return .member(rewriteExpr(o), p)
            case .privateMember(let o, let p): return .privateMember(rewriteExpr(o), p)
            case .privateIn(let n, let o): return .privateIn(n, rewriteExpr(o))
            case .index(let o, let i): return .index(rewriteExpr(o), rewriteExpr(i))
            case .optionalChain(let base, let ops):
                return .optionalChain(base: rewriteExpr(base), ops: ops.map { op in
                    switch op {
                    case .member, .privateMember: return op
                    case .index(let e, let opt): return .index(rewriteExpr(e), isOptional: opt)
                    case .call(let args, let opt): return .call(args.map { rewriteExpr($0) }, isOptional: opt)
                    }
                })
            case .sequence(let es): return .sequence(es.map { rewriteExpr($0) })
            case .call(let c, let args): return .call(rewriteExpr(c), args.map { rewriteExpr($0) })
            case .dynamicImport(let spec, let opt, let phase):
                return .dynamicImport(specifier: rewriteExpr(spec), options: opt.map { rewriteExpr($0) }, phase: phase)
            case .newExpr(let c, let args): return .newExpr(rewriteExpr(c), args.map { rewriteExpr($0) })
            case .superCall(let args): return .superCall(args.map { rewriteExpr($0) })
            case .superIndex(let e): return .superIndex(rewriteExpr(e))
            default: return expr
            }
        }
    }
}
