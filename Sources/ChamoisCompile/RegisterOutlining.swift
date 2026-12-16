import Foundation

/// Fallback for functions that need more registers than the 8-bit register operands allow.
///
/// Each level of a nested call, array, or object literal keeps a few registers live (the callee,
/// the finished arguments, the array or object under construction). Deep JSX trees in React
/// components can nest 40 or more levels, so one function can run out of registers. When that
/// happens, `JSCompiler.compileFunction` compiles the function again after this pass. The pass
/// moves the sub-expressions at every `levels`-th nesting level into an immediately called arrow
/// function, `(() => e)()`. Each arrow has its own register window, so its levels start from 0.
///
/// An arrow shares `this`, `arguments`, `super`, and `new.target` with its enclosing function, and
/// it cannot contain `await` or `yield` for the enclosing function. The pass does not move an
/// expression that uses one of these, or a direct `eval`, so the result has the same semantics.
/// Functions that fit in the registers never go through this pass.
enum RegisterOutlining {
    /// Rewrites the statements of one function body. Nested functions are not changed: they
    /// compile with their own register windows. Returns nil when nothing was moved.
    static func outline(_ body: [Stmt], levels: Int, allowThis: Bool) -> [Stmt]? {
        var pass = Pass(levels: levels, allowThis: allowThis)
        let out = body.map { pass.stmt($0) }
        return pass.changed ? out : nil
    }

    private struct Pass {
        let levels: Int
        let allowThis: Bool
        var changed = false

        mutating func stmt(_ s: Stmt) -> Stmt {
            switch s {
            case .expr(let e): return .expr(expr(e, 0))
            case .varDecl(let kind, let name, let initExpr):
                return .varDecl(kind: kind, name: name, initExpr: initExpr.map { expr($0, 0) })
            case .seq(let ss): return .seq(ss.map { stmt($0) })
            case .block(let ss): return .block(ss.map { stmt($0) })
            case .labeled(let label, let body): return .labeled(label: label, body: stmt(body))
            case .ifStmt(let c, let t, let e):
                return .ifStmt(cond: expr(c, 0), thenBranch: stmt(t), elseBranch: e.map { stmt($0) })
            case .whileStmt(let c, let b): return .whileStmt(cond: expr(c, 0), body: stmt(b))
            case .doWhileStmt(let b, let c): return .doWhileStmt(body: stmt(b), cond: expr(c, 0))
            case .switchStmt(let d, let cases):
                return .switchStmt(discriminant: expr(d, 0), cases: cases.map {
                    SwitchCase(test: $0.test.map { expr($0, 0) }, body: $0.body.map { stmt($0) })
                })
            case .forStmt(let i, let c, let u, let b):
                return .forStmt(initStmt: i.map { stmt($0) }, cond: c.map { expr($0, 0) }, update: u.map { expr($0, 0) }, body: stmt(b))
            case .forInStmt(let d, let k, let t, let it, let b):
                return .forInStmt(isDecl: d, declKind: k, target: t, iterable: expr(it, 0), body: stmt(b))
            case .forOfStmt(let d, let k, let t, let it, let b):
                return .forOfStmt(isDecl: d, declKind: k, target: t, iterable: expr(it, 0), body: stmt(b))
            case .forAwaitOfStmt(let d, let k, let t, let it, let b):
                return .forAwaitOfStmt(isDecl: d, declKind: k, target: t, iterable: expr(it, 0), body: stmt(b))
            case .returnStmt(let e): return .returnStmt(e.map { expr($0, 0) })
            case .throwStmt(let e): return .throwStmt(expr(e, 0))
            case .tryCatch(let tb, let cv, let cb, let fb, let keep):
                return .tryCatch(tryBody: tb.map { stmt($0) }, catchVar: cv, catchBody: cb?.map { stmt($0) },
                                 finallyBody: fb?.map { stmt($0) }, keepOuterScope: keep)
            case .withStmt(let o, let b): return .withStmt(object: expr(o, 0), body: stmt(b))
            case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody, .funcDecl, .classDecl:
                return s
            }
        }

        /// `depth` counts the enclosing call, `new`, array, and object levels in this register window.
        mutating func expr(_ e: Expr, _ depth: Int) -> Expr {
            if depth >= levels, isNesting(e), canMove(e) {
                changed = true
                let moved = expr(e, 0)
                return .call(.functionExpr(name: nil, params: [], body: [.returnStmt(moved)], isArrow: true), [])
            }
            let d = depth + 1
            switch e {
            case .array(let xs): return .array(xs.map { expr($0, d) })
            case .object(let ps): return .object(ps.map { ($0.0, expr($0.1, d)) })
            case .objectRich(let items):
                return .objectRich(items.map { item in
                    switch item {
                    case .staticProp(let k, let v): return .staticProp(k, expr(v, d))
                    case .setProto(let v): return .setProto(expr(v, d))
                    case .computedProp(let k, let v): return .computedProp(expr(k, d), expr(v, d))
                    case .spread(let x): return .spread(expr(x, d))
                    case .getter, .setter: return item
                    }
                })
            case .call(let c, let args): return .call(expr(c, d), args.map { expr($0, d) })
            case .newExpr(let c, let args): return .newExpr(expr(c, d), args.map { expr($0, d) })
            case .spread(let x): return .spread(expr(x, depth))
            case .unary(let op, let x): return .unary(op, expr(x, depth))
            case .binary(let op, let l, let r): return .binary(op, expr(l, depth), expr(r, depth))
            case .ternary(let c, let t, let f): return .ternary(expr(c, depth), expr(t, depth), expr(f, depth))
            case .sequence(let xs): return .sequence(xs.map { expr($0, depth) })
            case .member(let o, let p): return .member(expr(o, depth), p)
            case .index(let o, let k): return .index(expr(o, depth), expr(k, depth))
            case .assign(let target, let op, let r):
                // The target can be a destructuring pattern written as an array or object literal.
                return .assign(target, op, expr(r, depth))
            case .optionalChain(let base, let ops):
                return .optionalChain(base: expr(base, depth), ops: ops.map { op in
                    switch op {
                    case .member, .privateMember: return op
                    case .index(let k, let o): return .index(expr(k, depth), isOptional: o)
                    case .call(let args, let o): return .call(args.map { expr($0, d) }, isOptional: o)
                    }
                })
            default:
                return e
            }
        }

        func isNesting(_ e: Expr) -> Bool {
            switch e {
            case .call, .newExpr, .array, .object, .objectRich: return true
            default: return false
            }
        }

        /// True when the expression can run inside a new arrow function with the same result.
        func canMove(_ e: Expr) -> Bool {
            var ok = true
            // Inside an async arrow, `await` belongs to that arrow, so it does not block the move.
            var asyncArrowDepth = 0
            func visit(_ e: Expr) {
                guard ok else { return }
                switch e {
                case .awaitExpr(let x):
                    if asyncArrowDepth == 0 { ok = false } else { visit(x) }
                case .yieldExpr, .superCall, .superMember, .superIndex, .newTarget, .importMeta:
                    ok = false
                case .this:
                    if !allowThis { ok = false }
                case .identifier(let n):
                    if n == "arguments" || n == "eval" { ok = false }
                case .functionExpr(_, _, _, _, let body, let isArrow, _, _, _, _, let genKind, _, _):
                    // An arrow shares `this`, `arguments`, and `super` with the code around it.
                    if isArrow {
                        let isAsync = genKind == 3
                        if isAsync { asyncArrowDepth += 1 }
                        body.forEach { visitStmt($0) }
                        if isAsync { asyncArrowDepth -= 1 }
                    }
                case .classExpr:
                    // Class bodies bind private names and `super` from their lexical position.
                    ok = false
                case .array(let xs), .sequence(let xs): xs.forEach(visit)
                case .object(let ps): ps.forEach { visit($0.1) }
                case .objectRich(let items):
                    for item in items {
                        switch item {
                        case .staticProp(_, let v), .setProto(let v), .spread(let v): visit(v)
                        case .computedProp(let k, let v): visit(k); visit(v)
                        case .getter(let k, let f), .setter(let k, let f): visit(k); visit(f)
                        }
                    }
                case .spread(let x), .unary(_, let x), .member(let x, _), .privateMember(let x, _), .privateIn(_, let x):
                    visit(x)
                case .update(_, _, let t): visit(t)
                case .binary(_, let l, let r), .index(let l, let r), .assign(let l, _, let r): visit(l); visit(r)
                case .ternary(let c, let t, let f): visit(c); visit(t); visit(f)
                case .call(let c, let args), .newExpr(let c, let args): visit(c); args.forEach(visit)
                case .dynamicImport(let s, let o, _): visit(s); if let o { visit(o) }
                case .optionalChain(let base, let ops):
                    visit(base)
                    for op in ops {
                        switch op {
                        case .member, .privateMember: break
                        case .index(let k, _): visit(k)
                        case .call(let args, _): args.forEach(visit)
                        }
                    }
                case .number, .bigInt, .string, .bool, .null, .undefined, .hole:
                    break
                }
            }
            func visitStmt(_ s: Stmt) {
                guard ok else { return }
                switch s {
                case .expr(let e), .throwStmt(let e): visit(e)
                case .varDecl(_, _, let e): if let e { visit(e) }
                case .returnStmt(let e): if let e { visit(e) }
                case .seq(let ss), .block(let ss): ss.forEach(visitStmt)
                case .labeled(_, let b): visitStmt(b)
                case .ifStmt(let c, let t, let f): visit(c); visitStmt(t); if let f { visitStmt(f) }
                case .whileStmt(let c, let b), .doWhileStmt(let b, let c): visit(c); visitStmt(b)
                case .switchStmt(let d, let cases):
                    visit(d)
                    for c in cases { if let t = c.test { visit(t) }; c.body.forEach(visitStmt) }
                case .forStmt(let i, let c, let u, let b):
                    if let i { visitStmt(i) }; if let c { visit(c) }; if let u { visit(u) }; visitStmt(b)
                case .forInStmt(_, _, let t, let it, let b), .forOfStmt(_, _, let t, let it, let b),
                     .forAwaitOfStmt(_, _, let t, let it, let b):
                    visit(t); visit(it); visitStmt(b)
                case .tryCatch(let tb, _, let cb, let fb, _):
                    tb.forEach(visitStmt); cb?.forEach(visitStmt); fb?.forEach(visitStmt)
                case .withStmt(let o, let b): visit(o); visitStmt(b)
                case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody, .funcDecl:
                    break
                case .classDecl:
                    ok = false
                }
            }
            visit(e)
            return ok
        }
    }
}
