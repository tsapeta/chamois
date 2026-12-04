import Foundation

/// Pure-AST lowering pass for `async` functions and arrow functions.
///
/// - When an `async` body contains no `await` expressions, lowers directly to a zero-overhead
///   `try { ... return Promise.resolve(...); } catch (e) { return Promise.reject(e); }` wrapper.
/// - When `await` is present, lowers the function body into a flat `switch ($ch_a_st)` state
///   machine driven by `Promise.resolve(v).then($ch_a_onF, $ch_a_onR)` so `await` loops execute
///   with O(1) native stack depth.
enum AsyncLowering {
    static func lower(body: [Stmt], isArrow: Bool) -> [Stmt] {
        if !containsAwait(stmts: body) {
            let rewritten = rewriteReturnsNoAwait(stmts: body)
            let tryBody = rewritten + [.returnStmt(promiseResolve(.undefined))]
            return [
                .tryCatch(
                    tryBody: tryBody,
                    catchVar: "$ch_a_err",
                    catchBody: [.returnStmt(promiseReject(.identifier("$ch_a_err")))],
                    finallyBody: nil
                )
            ]
        }

        var builder = StateMachineBuilder()
        return builder.build(body: body, isArrow: isArrow)
    }

    // MARK: - Helpers

    private static func promiseResolve(_ expr: Expr) -> Expr {
        .call(.member(.identifier("Promise"), "resolve"), [expr])
    }

    private static func promiseReject(_ expr: Expr) -> Expr {
        .call(.member(.identifier("Promise"), "reject"), [expr])
    }

    // MARK: - Await Detection (does not enter nested functions/classes)

    private static func containsAwait(stmts: [Stmt]) -> Bool {
        for s in stmts {
            if containsAwait(stmt: s) { return true }
        }
        return false
    }

    private static func containsAwait(stmt: Stmt) -> Bool {
        switch stmt {
        case .expr(let e):
            return containsAwait(expr: e)
        case .varDecl(_, _, let initExpr):
            return initExpr.map { containsAwait(expr: $0) } ?? false
        case .seq(let ss), .block(let ss):
            return containsAwait(stmts: ss)
        case .labeled(_, let b):
            return containsAwait(stmt: b)
        case .ifStmt(let c, let t, let e):
            return containsAwait(expr: c) || containsAwait(stmt: t) || (e.map { containsAwait(stmt: $0) } ?? false)
        case .whileStmt(let c, let b):
            return containsAwait(expr: c) || containsAwait(stmt: b)
        case .doWhileStmt(let b, let c):
            return containsAwait(stmt: b) || containsAwait(expr: c)
        case .switchStmt(let d, let cases):
            if containsAwait(expr: d) { return true }
            for c in cases {
                if let t = c.test, containsAwait(expr: t) { return true }
                if containsAwait(stmts: c.body) { return true }
            }
            return false
        case .forStmt(let initS, let c, let u, let b):
            return (initS.map { containsAwait(stmt: $0) } ?? false)
                || (c.map { containsAwait(expr: $0) } ?? false)
                || (u.map { containsAwait(expr: $0) } ?? false)
                || containsAwait(stmt: b)
        case .forInStmt(_, _, let t, let it, let b), .forOfStmt(_, _, let t, let it, let b):
            return containsAwait(expr: t) || containsAwait(expr: it) || containsAwait(stmt: b)
        case .forAwaitOfStmt:
            return true
        case .returnStmt(let e):
            return e.map { containsAwait(expr: $0) } ?? false
        case .throwStmt(let e):
            return containsAwait(expr: e)
        case .tryCatch(let tb, _, let cb, let fb, _):
            return containsAwait(stmts: tb)
                || (cb.map { containsAwait(stmts: $0) } ?? false)
                || (fb.map { containsAwait(stmts: $0) } ?? false)
        case .breakStmt, .continueStmt, .debuggerStmt, .funcDecl, .classDecl:
            return false
        }
    }

    private static func containsAwait(expr: Expr) -> Bool {
        switch expr {
        case .awaitExpr:
            return true
        case .yieldExpr(let e, _):
            return e.map { containsAwait(expr: $0) } ?? false
        case .number, .bigInt, .string, .bool, .null, .undefined, .this, .newTarget, .identifier, .superMember:
            return false
        case .functionExpr, .classExpr:
            return false
        case .array(let elems), .sequence(let elems), .superCall(let elems):
            return elems.contains { containsAwait(expr: $0) }
        case .object(let pairs):
            return pairs.contains { containsAwait(expr: $0.1) }
        case .objectRich(let items):
            for it in items {
                switch it {
                case .staticProp(_, let v): if containsAwait(expr: v) { return true }
                case .computedProp(let k, let v): if containsAwait(expr: k) || containsAwait(expr: v) { return true }
                case .spread(let e): if containsAwait(expr: e) { return true }
                case .getter(let k, _), .setter(let k, _): if containsAwait(expr: k) { return true }
                }
            }
            return false
        case .spread(let e), .unary(_, let e), .update(_, _, let e), .member(let e, _), .privateMember(let e, _),
             .privateIn(_, let e), .superIndex(let e):
            return containsAwait(expr: e)
        case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
            return containsAwait(expr: l) || containsAwait(expr: r)
        case .ternary(let c, let t, let f):
            return containsAwait(expr: c) || containsAwait(expr: t) || containsAwait(expr: f)
        case .call(let c, let args), .newExpr(let c, let args):
            return containsAwait(expr: c) || args.contains { containsAwait(expr: $0) }
        case .optionalChain(let base, let ops):
            if containsAwait(expr: base) { return true }
            for op in ops {
                switch op {
                case .member, .privateMember: break
                case .index(let e, _): if containsAwait(expr: e) { return true }
                case .call(let args, _): if args.contains(where: { containsAwait(expr: $0) }) { return true }
                }
            }
            return false
        }
    }

    // MARK: - Fast Path Return Rewriter (no await)

    private static func rewriteReturnsNoAwait(stmts: [Stmt]) -> [Stmt] {
        stmts.map { rewriteReturnsNoAwait(stmt: $0) }
    }

    private static func rewriteReturnsNoAwait(stmt: Stmt) -> Stmt {
        switch stmt {
        case .returnStmt(let e):
            return .returnStmt(promiseResolve(e ?? .undefined))
        case .seq(let ss):
            return .seq(rewriteReturnsNoAwait(stmts: ss))
        case .block(let ss):
            return .block(rewriteReturnsNoAwait(stmts: ss))
        case .labeled(let lbl, let b):
            return .labeled(label: lbl, body: rewriteReturnsNoAwait(stmt: b))
        case .ifStmt(let c, let t, let e):
            return .ifStmt(
                cond: c,
                thenBranch: rewriteReturnsNoAwait(stmt: t),
                elseBranch: e.map { rewriteReturnsNoAwait(stmt: $0) }
            )
        case .whileStmt(let c, let b):
            return .whileStmt(cond: c, body: rewriteReturnsNoAwait(stmt: b))
        case .doWhileStmt(let b, let c):
            return .doWhileStmt(body: rewriteReturnsNoAwait(stmt: b), cond: c)
        case .switchStmt(let d, let cases):
            return .switchStmt(
                discriminant: d,
                cases: cases.map { SwitchCase(test: $0.test, body: rewriteReturnsNoAwait(stmts: $0.body)) }
            )
        case .forStmt(let i, let c, let u, let b):
            return .forStmt(initStmt: i, cond: c, update: u, body: rewriteReturnsNoAwait(stmt: b))
        case .forInStmt(let isD, let dk, let t, let it, let b):
            return .forInStmt(isDecl: isD, declKind: dk, target: t, iterable: it, body: rewriteReturnsNoAwait(stmt: b))
        case .forOfStmt(let isD, let dk, let t, let it, let b):
            return .forOfStmt(isDecl: isD, declKind: dk, target: t, iterable: it, body: rewriteReturnsNoAwait(stmt: b))
        case .forAwaitOfStmt(let isD, let dk, let t, let it, let b):
            return .forAwaitOfStmt(isDecl: isD, declKind: dk, target: t, iterable: it, body: rewriteReturnsNoAwait(stmt: b))
        case .tryCatch(let tb, let cv, let cb, let fb, let keep):
            return .tryCatch(
                tryBody: rewriteReturnsNoAwait(stmts: tb),
                catchVar: cv,
                catchBody: cb.map { rewriteReturnsNoAwait(stmts: $0) },
                finallyBody: fb.map { rewriteReturnsNoAwait(stmts: $0) },
                keepOuterScope: keep
            )
        default:
            return stmt
        }
    }

    // MARK: - State Machine Builder (when await is present)

    private struct StateMachineBuilder {
        private struct LoopTarget {
            let label: String?
            let breakState: Int
            let continueState: Int?
            let asyncIterVar: String?
            let tryCatchDepth: Int
        }

        private var states: [[Stmt]] = [[]]
        private var currentState: Int = 0
        private var hoistedVars: [String] = []
        private var hoistedVarSet: Set<String> = []
        private var tempSeq: Int = 0
        private var loopTargets: [LoopTarget] = []
        private var usesCatchStack: Bool = false
        private var tryCatchDepth: Int = 0

        private mutating func addHoistedVar(_ name: String) {
            if hoistedVarSet.insert(name).inserted {
                hoistedVars.append(name)
            }
        }

        private mutating func freshTemp() -> String {
            tempSeq += 1
            let name = "$ch_a_t\(tempSeq)"
            addHoistedVar(name)
            return name
        }

        private mutating func newState() -> Int {
            let id = states.count
            states.append([])
            return id
        }

        private mutating func emit(_ stmt: Stmt) {
            states[currentState].append(stmt)
        }

        private mutating func jumpTo(_ target: Int) {
            emit(.expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(target)))))
            emit(.breakStmt(nil))
        }

        mutating func build(body: [Stmt], isArrow: Bool) -> [Stmt] {
            currentState = 0
            for s in body {
                lowerStmt(s)
            }
            // Implicit return undefined at end of body
            emit(.expr(.call(.identifier("$ch_a_res"), [.undefined])))
            emit(.returnStmt(nil))

            var execBody: [Stmt] = []
            execBody.append(.varDecl(kind: .varKind, name: "$ch_a_st", initExpr: .number(0)))
            if usesCatchStack {
                execBody.append(.varDecl(kind: .varKind, name: "$ch_a_cs", initExpr: .array([])))
                execBody.append(.varDecl(kind: .varKind, name: "$ch_a_ev", initExpr: .undefined))
            }
            for v in hoistedVars {
                execBody.append(.varDecl(kind: .varKind, name: v, initExpr: .undefined))
            }

            let switchCases = states.enumerated().map { (idx, stmts) in
                SwitchCase(test: .number(Double(idx)), body: stmts)
            }
            let catchBody: [Stmt]
            if usesCatchStack {
                catchBody = [
                    .ifStmt(
                        cond: .binary(.gt, .member(.identifier("$ch_a_cs"), "length"), .number(0)),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_a_ev"), .assign, .identifier("$ch_a_err"))),
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .call(.member(.identifier("$ch_a_cs"), "pop"), []))),
                            .continueStmt(nil),
                        ]),
                        elseBranch: nil
                    ),
                    .expr(.call(.identifier("$ch_a_rej"), [.identifier("$ch_a_err")])),
                    .returnStmt(nil),
                ]
            } else {
                catchBody = [
                    .expr(.call(.identifier("$ch_a_rej"), [.identifier("$ch_a_err")])),
                    .returnStmt(nil),
                ]
            }

            let stepBody: [Stmt] = [
                .whileStmt(
                    cond: .bool(true),
                    body: .block([
                        .tryCatch(
                            tryBody: [.switchStmt(discriminant: .identifier("$ch_a_st"), cases: switchCases)],
                            catchVar: "$ch_a_err",
                            catchBody: catchBody,
                            finallyBody: nil
                        )
                    ])
                )
            ]

            // Declare $ch_a_onF / $ch_a_onR and assign via `.assign` so the compiler boxes them
            // as UpvalCells visible to the hoisted `$ch_a_step` function declaration.
            execBody.append(.varDecl(kind: .varKind, name: "$ch_a_onF", initExpr: .undefined))
            execBody.append(.varDecl(kind: .varKind, name: "$ch_a_onR", initExpr: .undefined))
            execBody.append(.funcDecl(name: "$ch_a_step", params: ["$ch_a_v", "$ch_a_throw"], formalLength: 2, restParam: nil, body: stepBody))
            execBody.append(.expr(.assign(
                .identifier("$ch_a_onF"),
                .assign,
                .functionExpr(
                    name: nil,
                    params: ["$ch_a_rv"],
                    formalLength: 1,
                    restParam: nil,
                    body: [.expr(.call(.identifier("$ch_a_step"), [.identifier("$ch_a_rv"), .bool(false)]))],
                    isArrow: false
                )
            )))
            execBody.append(.expr(.assign(
                .identifier("$ch_a_onR"),
                .assign,
                .functionExpr(
                    name: nil,
                    params: ["$ch_a_re"],
                    formalLength: 1,
                    restParam: nil,
                    body: [.expr(.call(.identifier("$ch_a_step"), [.identifier("$ch_a_re"), .bool(true)]))],
                    isArrow: false
                )
            )))
            execBody.append(.expr(.call(.identifier("$ch_a_step"), [.undefined, .bool(false)])))

            let executor = Expr.functionExpr(
                name: nil,
                params: ["$ch_a_res", "$ch_a_rej"],
                formalLength: 2,
                restParam: nil,
                body: execBody,
                isArrow: false
            )
            var outer: [Stmt] = []
            outer.append(.varDecl(kind: .varKind, name: "$ch_a_this", initExpr: .this))
            outer.append(.returnStmt(.newExpr(.identifier("Promise"), [executor])))
            return outer
        }

        // MARK: - Statement Lowering

        private mutating func lowerStmt(_ stmt: Stmt) {
            switch stmt {
            case .expr(let e):
                let lowered = lowerExpr(e)
                emit(.expr(lowered))

            case .varDecl(_, let name, let initExpr):
                addHoistedVar(name)
                if let initExpr {
                    let val = lowerExpr(initExpr)
                    emit(.expr(.assign(.identifier(name), .assign, val)))
                }

            case .seq(let ss), .block(let ss):
                for s in ss { lowerStmt(s) }

            case .labeled(let label, let body):
                switch body {
                case .whileStmt, .doWhileStmt, .forStmt, .forInStmt, .forOfStmt, .forAwaitOfStmt:
                    lowerLoop(body, label: label)
                default:
                    let exitState = newState()
                    loopTargets.append(.init(label: label, breakState: exitState, continueState: nil, asyncIterVar: nil, tryCatchDepth: tryCatchDepth))
                    lowerStmt(body)
                    loopTargets.removeLast()
                    jumpTo(exitState)
                    currentState = exitState
                }

            case .ifStmt(let cond, let thenB, let elseB):
                let cExpr = lowerExpr(cond)
                if !containsAwait(stmt: thenB) && !(elseB.map { containsAwait(stmt: $0) } ?? false) && !hasNonLocalJump(thenB) && !(elseB.map { hasNonLocalJump($0) } ?? false) {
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
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(thenState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(elseState)))),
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
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(thenState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(joinState)))),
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
                emit(.switchStmt(
                    discriminant: dExpr,
                    cases: cases.map { SwitchCase(test: $0.test.map { rewriteThis($0) }, body: $0.body.map { rewritePureStmt($0) }) }
                ))

            case .breakStmt(let lbl):
                if let targetIdx = lbl != nil
                    ? loopTargets.lastIndex(where: { $0.label == lbl })
                    : (loopTargets.isEmpty ? nil : loopTargets.count - 1) {
                    let target = loopTargets[targetIdx]
                    emitPopCatchHandlers(tryCatchDepth - target.tryCatchDepth)
                    closeAsyncIterators(from: targetIdx)
                    jumpTo(target.breakState)
                }

            case .continueStmt(let lbl):
                if let targetIdx = lbl != nil
                    ? loopTargets.lastIndex(where: { $0.label == lbl && $0.continueState != nil })
                    : loopTargets.lastIndex(where: { $0.continueState != nil }),
                   let cont = loopTargets[targetIdx].continueState {
                    let target = loopTargets[targetIdx]
                    emitPopCatchHandlers(tryCatchDepth - target.tryCatchDepth)
                    closeAsyncIterators(from: targetIdx + 1)
                    jumpTo(cont)
                }

            case .returnStmt(let expr):
                let val = expr.map { lowerExpr($0) } ?? .undefined
                let hasAsyncIters = loopTargets.contains { $0.asyncIterVar != nil }
                if hasAsyncIters {
                    let retTmp = freshTemp()
                    emit(.expr(.assign(.identifier(retTmp), .assign, val)))
                    if let firstTarget = loopTargets.first {
                        emitPopCatchHandlers(tryCatchDepth - firstTarget.tryCatchDepth)
                    }
                    closeAsyncIterators(from: 0)
                    emit(.expr(.call(.identifier("$ch_a_res"), [.identifier(retTmp)])))
                    emit(.returnStmt(nil))
                } else {
                    emit(.expr(.call(.identifier("$ch_a_res"), [val])))
                    emit(.returnStmt(nil))
                }

            case .throwStmt(let expr):
                let val = lowerExpr(expr)
                emit(.throwStmt(val))

            case .tryCatch(let tryBody, let catchVar, let catchBody, let finallyBody, _):
                if let catchBody {
                    usesCatchStack = true
                    let catchState = newState()
                    let afterState = newState()
                    emit(.expr(.call(.member(.identifier("$ch_a_cs"), "push"), [.number(Double(catchState))])))
                    tryCatchDepth += 1
                    for s in tryBody { lowerStmt(s) }
                    tryCatchDepth -= 1
                    emit(.expr(.call(.member(.identifier("$ch_a_cs"), "pop"), [])))
                    jumpTo(afterState)

                    currentState = catchState
                    if let catchVar {
                        addHoistedVar(catchVar)
                        emit(.expr(.assign(.identifier(catchVar), .assign, .identifier("$ch_a_ev"))))
                    }
                    for s in catchBody { lowerStmt(s) }
                    jumpTo(afterState)

                    currentState = afterState
                    if let finallyBody {
                        for s in finallyBody { lowerStmt(s) }
                    }
                } else if let finallyBody {
                    for s in tryBody { lowerStmt(s) }
                    for s in finallyBody { lowerStmt(s) }
                }

            case .debuggerStmt:
                break

            case .funcDecl(let name, let params, let fl, let rp, let body, let isNonCtor, let hasNonSimple, let genKind):
                addHoistedVar(name)
                emit(.expr(.assign(
                    .identifier(name),
                    .assign,
                    .functionExpr(name: name, params: params, formalLength: fl, restParam: rp, body: body, isArrow: false, isNonConstructor: isNonCtor, hasNonSimpleParams: hasNonSimple, generatorKind: genKind)
                )))

            case .classDecl(let name, let sc, let ctor, let methods, let fields, let sb):
                addHoistedVar(name)
                emit(.expr(.assign(
                    .identifier(name),
                    .assign,
                    .classExpr(name: name, superClass: sc.map { rewriteThis($0) }, constructor: ctor, methods: methods, fields: fields, staticBlocks: sb)
                )))
            }
        }

        private mutating func emitPopCatchHandlers(_ count: Int) {
            guard count > 0 else { return }
            usesCatchStack = true
            for _ in 0..<count {
                emit(.expr(.call(.member(.identifier("$ch_a_cs"), "pop"), [])))
            }
        }

        private mutating func emitAwaitValue(_ awaited: Expr) -> Expr {
            let resumeState = newState()
            let tmp = freshTemp()
            emit(.expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(resumeState)))))
            emit(.expr(.call(
                .member(promiseResolve(awaited), "then"),
                [.identifier("$ch_a_onF"), .identifier("$ch_a_onR")]
            )))
            emit(.returnStmt(nil))
            currentState = resumeState
            emit(.ifStmt(
                cond: .identifier("$ch_a_throw"),
                thenBranch: .block([
                    .expr(.assign(.identifier("$ch_a_throw"), .assign, .bool(false))),
                    .throwStmt(.identifier("$ch_a_v")),
                ]),
                elseBranch: nil
            ))
            emit(.expr(.assign(.identifier(tmp), .assign, .identifier("$ch_a_v"))))
            return .identifier(tmp)
        }

        private mutating func emitAsyncIterClose(_ iterVar: String) {
            let retFn = freshTemp()
            let retRaw = freshTemp()
            let closeDoneState = newState()
            emit(.expr(.assign(.identifier(retFn), .assign, .call(.identifier("__ch_async_get_method"), [.identifier(iterVar), .string("return")]))))
            emit(.ifStmt(
                cond: .binary(.strictEq, .identifier(retFn), .undefined),
                thenBranch: .block([
                    .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(closeDoneState)))),
                    .breakStmt(nil),
                ]),
                elseBranch: nil
            ))
            emit(.expr(.assign(.identifier(retRaw), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(retFn)]))))
            let retAwaited = emitAwaitValue(.identifier(retRaw))
            emit(.expr(.call(.identifier("__ch_async_iter_step_check"), [retAwaited])))
            jumpTo(closeDoneState)
            currentState = closeDoneState
        }

        private mutating func emitAsyncIterCloseQuiet(_ iterVar: String) {
            usesCatchStack = true
            let swallowState = newState()
            let afterCloseState = newState()
            let retFn = freshTemp()
            let retRaw = freshTemp()
            emit(.expr(.call(.member(.identifier("$ch_a_cs"), "push"), [.number(Double(swallowState))])))
            emit(.expr(.assign(.identifier(retFn), .assign, .call(.identifier("__ch_async_get_method"), [.identifier(iterVar), .string("return")]))))
            emit(.ifStmt(
                cond: .binary(.strictEq, .identifier(retFn), .undefined),
                thenBranch: .block([
                    .expr(.call(.member(.identifier("$ch_a_cs"), "pop"), [])),
                    .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(afterCloseState)))),
                    .breakStmt(nil),
                ]),
                elseBranch: nil
            ))
            emit(.expr(.assign(.identifier(retRaw), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(retFn)]))))
            _ = emitAwaitValue(.identifier(retRaw))
            emit(.expr(.call(.member(.identifier("$ch_a_cs"), "pop"), [])))
            jumpTo(afterCloseState)
            currentState = swallowState
            jumpTo(afterCloseState)
            currentState = afterCloseState
        }

        private mutating func closeAsyncIterators(from minIdx: Int) {
            if minIdx >= loopTargets.count { return }
            var i = loopTargets.count - 1
            while i >= minIdx {
                if let iv = loopTargets[i].asyncIterVar {
                    emitAsyncIterClose(iv)
                }
                i -= 1
            }
        }

        private mutating func lowerLoop(_ stmt: Stmt, label: String?) {
            switch stmt {
            case .forStmt(let initStmt, let cond, let update, let body):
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
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(exitState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                }
                loopTargets.append(.init(label: label, breakState: exitState, continueState: updateState, asyncIterVar: nil, tryCatchDepth: tryCatchDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                jumpTo(updateState)

                currentState = updateState
                if let update {
                    let uExpr = lowerExpr(update)
                    emit(.expr(uExpr))
                }
                jumpTo(condState)
                currentState = exitState

            case .whileStmt(let cond, let body):
                let condState = newState()
                let exitState = newState()
                jumpTo(condState)

                currentState = condState
                let cExpr = lowerExpr(cond)
                emit(.ifStmt(
                    cond: .unary(.not, cExpr),
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(exitState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                loopTargets.append(.init(label: label, breakState: exitState, continueState: condState, asyncIterVar: nil, tryCatchDepth: tryCatchDepth))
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
                loopTargets.append(.init(label: label, breakState: exitState, continueState: condState, asyncIterVar: nil, tryCatchDepth: tryCatchDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                jumpTo(condState)

                currentState = condState
                let cExpr = lowerExpr(cond)
                emit(.ifStmt(
                    cond: cExpr,
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(bodyState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: .block([
                        .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(exitState)))),
                        .breakStmt(nil),
                    ])
                ))
                currentState = exitState

            case .forInStmt(let isDecl, let dk, let target, let iterable, let body):
                let itExpr = lowerExpr(iterable)
                if label == nil && !containsAwait(expr: target) && !containsAwait(stmt: body) && !hasNonLocalJump(body) {
                    emit(.forInStmt(isDecl: isDecl, declKind: dk, target: rewriteThis(target), iterable: itExpr, body: rewritePureStmt(body)))
                } else {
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
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(exitState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                    if case .identifier(let vn) = target {
                        if isDecl { addHoistedVar(vn) }
                        emit(.expr(.assign(.identifier(vn), .assign, .index(.identifier(keysVar), .identifier(idxVar)))))
                    } else {
                        emit(.expr(.assign(lowerExpr(target), .assign, .index(.identifier(keysVar), .identifier(idxVar)))))
                    }
                    loopTargets.append(.init(label: label, breakState: exitState, continueState: updateState, asyncIterVar: nil, tryCatchDepth: tryCatchDepth))
                    lowerStmt(body)
                    loopTargets.removeLast()
                    jumpTo(updateState)
                    currentState = updateState
                    emit(.expr(.update(isPrefix: false, isIncrement: true, target: .identifier(idxVar))))
                    jumpTo(condState)
                    currentState = exitState
                }

            case .forOfStmt(let isDecl, let dk, let target, let iterable, let body):
                let itExpr = lowerExpr(iterable)
                if label == nil && !containsAwait(expr: target) && !containsAwait(stmt: body) && !hasNonLocalJump(body) {
                    emit(.forOfStmt(isDecl: isDecl, declKind: dk, target: rewriteThis(target), iterable: itExpr, body: rewritePureStmt(body)))
                } else {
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
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(exitState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                    if case .identifier(let vn) = target {
                        if isDecl { addHoistedVar(vn) }
                        emit(.expr(.assign(.identifier(vn), .assign, .member(.identifier(stepVar), "value"))))
                    } else {
                        emit(.expr(.assign(lowerExpr(target), .assign, .member(.identifier(stepVar), "value"))))
                    }
                    loopTargets.append(.init(label: label, breakState: exitState, continueState: condState, asyncIterVar: nil, tryCatchDepth: tryCatchDepth))
                    lowerStmt(body)
                    loopTargets.removeLast()
                    jumpTo(condState)
                    currentState = exitState
                }

            case .forAwaitOfStmt(let isDecl, _, let target, let iterable, let body):
                usesCatchStack = true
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
                jumpTo(condState)

                currentState = condState
                emit(.expr(.assign(.identifier(stepRawVar), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(nextVar)]))))
                let stepAwaited = emitAwaitValue(.identifier(stepRawVar))
                emit(.expr(.assign(.identifier(stepVar), .assign, .call(.identifier("__ch_async_iter_step_check"), [stepAwaited]))))
                emit(.ifStmt(
                    cond: .member(.identifier(stepVar), "done"),
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(exitState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: nil
                ))
                emit(.expr(.assign(.identifier(valVar), .assign, .member(.identifier(stepVar), "value"))))

                let outerTryDepth = tryCatchDepth
                emit(.expr(.call(.member(.identifier("$ch_a_cs"), "push"), [.number(Double(bodyCatchState))])))
                tryCatchDepth += 1
                if case .identifier(let vn) = target {
                    if isDecl { addHoistedVar(vn) }
                    emit(.expr(.assign(.identifier(vn), .assign, .identifier(valVar))))
                } else {
                    let lTarget = lowerExpr(target)
                    emit(.expr(.assign(lTarget, .assign, .identifier(valVar))))
                }
                loopTargets.append(.init(label: label, breakState: exitState, continueState: condState, asyncIterVar: iterVar, tryCatchDepth: outerTryDepth))
                lowerStmt(body)
                loopTargets.removeLast()
                tryCatchDepth -= 1
                emit(.expr(.call(.member(.identifier("$ch_a_cs"), "pop"), [])))
                jumpTo(condState)

                currentState = bodyCatchState
                let savedErr = freshTemp()
                emit(.expr(.assign(.identifier(savedErr), .assign, .identifier("$ch_a_ev"))))
                emitAsyncIterCloseQuiet(iterVar)
                emit(.throwStmt(.identifier(savedErr)))

                currentState = exitState

            default:
                break
            }
        }

        // MARK: - Expression Lowering

        private mutating func lowerExpr(_ expr: Expr) -> Expr {
            if !containsAwait(expr: expr) {
                return rewriteThis(expr)
            }
            switch expr {
            case .awaitExpr(let inner):
                let awaited = lowerExpr(inner)
                return emitAwaitValue(awaited)

            case .unary(let op, let e):
                return .unary(op, lowerExpr(e))

            case .binary(let op, let lhs, let rhs):
                if op == .logicalAnd || op == .logicalOr || op == .nullish {
                    let lVal = lowerExpr(lhs)
                    if !containsAwait(expr: rhs) {
                        return .binary(op, lVal, rewriteThis(rhs))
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
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(evalRhsState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: .block([
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(joinState)))),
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
                if containsAwait(expr: rhs) {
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
                if !containsAwait(expr: t) && !containsAwait(expr: f) {
                    return .ternary(cVal, rewriteThis(t), rewriteThis(f))
                }
                let resTmp = freshTemp()
                let tState = newState()
                let fState = newState()
                let joinState = newState()
                emit(.ifStmt(
                    cond: cVal,
                    thenBranch: .block([
                        .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(tState)))),
                        .breakStmt(nil),
                    ]),
                    elseBranch: .block([
                        .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(fState)))),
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
                let lVal = lowerExpr(lhs)
                let rVal = lowerExpr(rhs)
                return .assign(lVal, op, rVal)

            case .call(let callee, let args):
                let cVal = lowerExpr(callee)
                let cSaved: Expr
                if args.contains(where: { containsAwait(expr: $0) }) {
                    let t = freshTemp()
                    emit(.expr(.assign(.identifier(t), .assign, cVal)))
                    cSaved = .identifier(t)
                } else {
                    cSaved = cVal
                }
                var loweredArgs: [Expr] = []
                for (idx, arg) in args.enumerated() {
                    let aVal = lowerExpr(arg)
                    let laterHasAwait = args[(idx + 1)...].contains { containsAwait(expr: $0) }
                    if laterHasAwait {
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, aVal)))
                        loweredArgs.append(.identifier(t))
                    } else {
                        loweredArgs.append(aVal)
                    }
                }
                return .call(cSaved, loweredArgs)

            case .newExpr(let callee, let args):
                let cVal = lowerExpr(callee)
                let loweredArgs = args.map { lowerExpr($0) }
                return .newExpr(cVal, loweredArgs)

            case .array(let elems):
                return .array(elems.map { lowerExpr($0) })

            case .object(let pairs):
                return .object(pairs.map { ($0.0, lowerExpr($0.1)) })

            case .objectRich(let items):
                return .objectRich(items.map { item in
                    switch item {
                    case .staticProp(let k, let v): return .staticProp(k, lowerExpr(v))
                    case .computedProp(let k, let v): return .computedProp(lowerExpr(k), lowerExpr(v))
                    case .spread(let e): return .spread(lowerExpr(e))
                    case .getter(let k, let fn): return .getter(lowerExpr(k), fn)
                    case .setter(let k, let fn): return .setter(lowerExpr(k), fn)
                    }
                })

            case .member(let obj, let prop):
                return .member(lowerExpr(obj), prop)

            case .index(let obj, let idx):
                let oVal = lowerExpr(obj)
                let iVal = lowerExpr(idx)
                return .index(oVal, iVal)

            case .spread(let e):
                return .spread(lowerExpr(e))

            case .sequence(let exprs):
                return .sequence(exprs.map { lowerExpr($0) })

            default:
                return rewriteThis(expr)
            }
        }

        // MARK: - Pure statement/this rewriters

        private func hasNonLocalJump(_ stmt: Stmt) -> Bool {
            switch stmt {
            case .returnStmt, .breakStmt, .continueStmt:
                return true
            case .seq(let ss), .block(let ss):
                return ss.contains { hasNonLocalJump($0) }
            case .labeled(_, let b):
                return hasNonLocalJump(b)
            case .ifStmt(_, let t, let e):
                return hasNonLocalJump(t) || (e.map { hasNonLocalJump($0) } ?? false)
            case .tryCatch(let tb, _, let cb, let fb, _):
                return tb.contains { hasNonLocalJump($0) }
                    || (cb?.contains { hasNonLocalJump($0) } ?? false)
                    || (fb?.contains { hasNonLocalJump($0) } ?? false)
            default:
                return false
            }
        }

        private mutating func rewritePureStmt(_ stmt: Stmt) -> Stmt {
            switch stmt {
            case .expr(let e): return .expr(rewriteThis(e))
            case .varDecl(_, let name, let initExpr):
                addHoistedVar(name)
                if let initExpr {
                    return .expr(.assign(.identifier(name), .assign, rewriteThis(initExpr)))
                }
                return .seq([])
            case .seq(let ss): return .seq(ss.map { rewritePureStmt($0) })
            case .block(let ss): return .block(ss.map { rewritePureStmt($0) })
            case .ifStmt(let c, let t, let e):
                return .ifStmt(cond: rewriteThis(c), thenBranch: rewritePureStmt(t), elseBranch: e.map { rewritePureStmt($0) })
            case .whileStmt(let c, let b):
                return .whileStmt(cond: rewriteThis(c), body: rewritePureStmt(b))
            case .doWhileStmt(let b, let c):
                return .doWhileStmt(body: rewritePureStmt(b), cond: rewriteThis(c))
            case .forStmt(let i, let c, let u, let b):
                return .forStmt(initStmt: i.map { rewritePureStmt($0) }, cond: c.map { rewriteThis($0) }, update: u.map { rewriteThis($0) }, body: rewritePureStmt(b))
            case .returnStmt(let e):
                return .block([
                    .expr(.call(.identifier("$ch_a_res"), [e.map { rewriteThis($0) } ?? .undefined])),
                    .returnStmt(nil),
                ])
            case .throwStmt(let e):
                return .throwStmt(rewriteThis(e))
            case .tryCatch(let tb, let cv, let cb, let fb, let keep):
                return .tryCatch(
                    tryBody: tb.map { rewritePureStmt($0) },
                    catchVar: cv,
                    catchBody: cb?.map { rewritePureStmt($0) },
                    finallyBody: fb?.map { rewritePureStmt($0) },
                    keepOuterScope: keep
                )
            default:
                return stmt
            }
        }

        private func rewriteThis(_ expr: Expr) -> Expr {
            switch expr {
            case .this: return .identifier("$ch_a_this")
            case .functionExpr, .classExpr: return expr
            case .array(let es): return .array(es.map { rewriteThis($0) })
            case .object(let ps): return .object(ps.map { ($0.0, rewriteThis($0.1)) })
            case .objectRich(let items):
                return .objectRich(items.map { item in
                    switch item {
                    case .staticProp(let k, let v): return .staticProp(k, rewriteThis(v))
                    case .computedProp(let k, let v): return .computedProp(rewriteThis(k), rewriteThis(v))
                    case .spread(let e): return .spread(rewriteThis(e))
                    case .getter(let k, let fn): return .getter(rewriteThis(k), fn)
                    case .setter(let k, let fn): return .setter(rewriteThis(k), fn)
                    }
                })
            case .spread(let e): return .spread(rewriteThis(e))
            case .unary(let op, let e): return .unary(op, rewriteThis(e))
            case .awaitExpr(let e): return .awaitExpr(rewriteThis(e))
            case .yieldExpr(let e, let del): return .yieldExpr(e.map { rewriteThis($0) }, delegate: del)
            case .binary(let op, let l, let r): return .binary(op, rewriteThis(l), rewriteThis(r))
            case .ternary(let c, let t, let f): return .ternary(rewriteThis(c), rewriteThis(t), rewriteThis(f))
            case .assign(let l, let op, let r): return .assign(rewriteThis(l), op, rewriteThis(r))
            case .update(let p, let inc, let t): return .update(isPrefix: p, isIncrement: inc, target: rewriteThis(t))
            case .member(let o, let p): return .member(rewriteThis(o), p)
            case .privateMember(let o, let p): return .privateMember(rewriteThis(o), p)
            case .privateIn(let n, let o): return .privateIn(n, rewriteThis(o))
            case .index(let o, let i): return .index(rewriteThis(o), rewriteThis(i))
            case .optionalChain(let base, let ops):
                return .optionalChain(base: rewriteThis(base), ops: ops.map { op in
                    switch op {
                    case .member, .privateMember: return op
                    case .index(let e, let opt): return .index(rewriteThis(e), isOptional: opt)
                    case .call(let args, let opt): return .call(args.map { rewriteThis($0) }, isOptional: opt)
                    }
                })
            case .sequence(let es): return .sequence(es.map { rewriteThis($0) })
            case .call(let c, let args): return .call(rewriteThis(c), args.map { rewriteThis($0) })
            case .newExpr(let c, let args): return .newExpr(rewriteThis(c), args.map { rewriteThis($0) })
            case .superCall(let args): return .superCall(args.map { rewriteThis($0) })
            case .superIndex(let e): return .superIndex(rewriteThis(e))
            default: return expr
            }
        }
    }
}
