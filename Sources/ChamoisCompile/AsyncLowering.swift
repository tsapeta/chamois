import Foundation

/// Pure-AST lowering pass for `async` functions and arrow functions.
///
/// - When an `async` body contains no `await` expressions, lowers directly to a zero-overhead
///   `try { ... return __ch_promise_resolve(...); } catch (e) { return __ch_promise_reject(e); }` wrapper.
/// - When `await` is present, lowers the function body into a flat `switch ($ch_a_st)` state
///   machine driven by `__ch_await_then(v, $ch_a_step)` so `await` loops execute with O(1)
///   native stack depth and zero per-call wrapper closures.
enum AsyncLowering {
    static func lower(preamble: [Stmt] = [], body: [Stmt], isArrow: Bool) -> [Stmt] {
        if !containsAwait(stmts: body) {
            let rewritten = rewriteReturnsNoAwait(stmts: body)
            if !preamble.isEmpty {
                let innerFn = Expr.functionExpr(
                    name: nil,
                    params: [],
                    formalLength: 0,
                    restParam: nil,
                    body: rewritten + [.returnStmt(promiseResolve(.undefined))],
                    isArrow: true
                )
                return [
                    .tryCatch(
                        tryBody: [.varDecl(kind: .varKind, name: "__ch_param_scope_start", initExpr: nil)]
                            + preamble
                            + [.varDecl(kind: .varKind, name: "__ch_param_scope_end", initExpr: nil),
                               .returnStmt(.call(innerFn, []))],
                        catchVar: "$ch_a_err",
                        catchBody: [.returnStmt(promiseReject(.identifier("$ch_a_err")))],
                        finallyBody: nil,
                        keepOuterScope: true
                    )
                ]
            }
            let tryBody = rewritten + [.returnStmt(promiseResolve(.undefined))]
            return [
                .tryCatch(
                    tryBody: tryBody,
                    catchVar: "$ch_a_err",
                    catchBody: [.returnStmt(promiseReject(.identifier("$ch_a_err")))],
                    finallyBody: nil,
                    keepOuterScope: true
                )
            ]
        }

        let lexPrepared = prepareLexicalScopes(body)
        var builder = StateMachineBuilder()
        let lowered = builder.build(body: lexPrepared, isArrow: isArrow)
        if !preamble.isEmpty {
            return [
                .tryCatch(
                    tryBody: [.varDecl(kind: .varKind, name: "__ch_param_scope_start", initExpr: nil)]
                        + preamble
                        + [.varDecl(kind: .varKind, name: "__ch_param_scope_end", initExpr: nil)],
                    catchVar: "$ch_a_pe",
                    catchBody: [.returnStmt(promiseReject(.identifier("$ch_a_pe")))],
                    finallyBody: nil
                ),
                .varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil),
            ] + lowered
        }
        return lowered
    }

    /// Pre-pass for async state-machine lowering: preserves block-scoped lexical shadowing (via alpha-renaming),
    /// `const` / `using` / `await using` immutability (`__ch_const_err`), and TDZ (`__ch_tdz_sentinel` / `__ch_tdz_get`)
    /// when `let`/`const`/`class` declarations are hoisted into `var` slots across `await` states.
    private static func prepareLexicalScopes(_ body: [Stmt]) -> [Stmt] {
        struct LexBinding {
            let mangled: String
            let origName: String
            let isConst: Bool
            let isBoxed: Bool
        }
        var nextId = 0
        var usedNames: Set<String> = []
        var uninit: Set<String> = []
        var loopDepth = 0

        func containsNestedFn(stmts: [Stmt]) -> Bool {
            for s in stmts { if containsNestedFn(stmt: s) { return true } }
            return false
        }
        func containsNestedFn(stmt: Stmt) -> Bool {
            switch stmt {
            case .funcDecl, .classDecl: return true
            case .expr(let e): return containsNestedFn(expr: e)
            case .varDecl(_, _, let ie): return ie.map { containsNestedFn(expr: $0) } ?? false
            case .returnStmt(let e): return e.map { containsNestedFn(expr: $0) } ?? false
            case .throwStmt(let e): return containsNestedFn(expr: e)
            case .seq(let list), .block(let list): return containsNestedFn(stmts: list)
            case .labeled(_, let b): return containsNestedFn(stmt: b)
            case .ifStmt(let c, let t, let e):
                return containsNestedFn(expr: c) || containsNestedFn(stmt: t) || (e.map { containsNestedFn(stmt: $0) } ?? false)
            case .whileStmt(let c, let b), .doWhileStmt(let b, let c):
                return containsNestedFn(expr: c) || containsNestedFn(stmt: b)
            case .forStmt(let i, let c, let u, let b):
                return (i.map { containsNestedFn(stmt: $0) } ?? false)
                    || (c.map { containsNestedFn(expr: $0) } ?? false)
                    || (u.map { containsNestedFn(expr: $0) } ?? false)
                    || containsNestedFn(stmt: b)
            case .forInStmt(_, _, let t, let it, let b), .forOfStmt(_, _, let t, let it, let b), .forAwaitOfStmt(_, _, let t, let it, let b):
                return containsNestedFn(expr: t) || containsNestedFn(expr: it) || containsNestedFn(stmt: b)
            case .tryCatch(let tb, _, let cb, let fb, _):
                return containsNestedFn(stmts: tb) || (cb.map { containsNestedFn(stmts: $0) } ?? false) || (fb.map { containsNestedFn(stmts: $0) } ?? false)
            case .switchStmt(let d, let cs):
                return containsNestedFn(expr: d) || cs.contains { ($0.test.map { containsNestedFn(expr: $0) } ?? false) || containsNestedFn(stmts: $0.body) }
            case .withStmt(let o, let b):
                return containsNestedFn(expr: o) || containsNestedFn(stmt: b)
            default: return false
            }
        }
        func containsNestedFn(expr: Expr) -> Bool {
            switch expr {
            case .functionExpr, .classExpr: return true
            case .unary(_, let x), .spread(let x), .awaitExpr(let x), .member(let x, _), .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
                return containsNestedFn(expr: x)
            case .yieldExpr(let x, _): return x.map { containsNestedFn(expr: $0) } ?? false
            case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
                return containsNestedFn(expr: l) || containsNestedFn(expr: r)
            case .update(_, _, let t): return containsNestedFn(expr: t)
            case .ternary(let c, let t, let f):
                return containsNestedFn(expr: c) || containsNestedFn(expr: t) || containsNestedFn(expr: f)
            case .call(let c, let args), .newExpr(let c, let args):
                return containsNestedFn(expr: c) || args.contains { containsNestedFn(expr: $0) }
            case .superCall(let args), .array(let args), .sequence(let args):
                return args.contains { containsNestedFn(expr: $0) }
            case .object(let ps): return ps.contains { containsNestedFn(expr: $0.1) }
            case .objectRich(let items):
                return items.contains { item in
                    switch item {
                    case .getter, .setter: return true
                    case .staticProp(_, let v), .setProto(let v), .spread(let v): return containsNestedFn(expr: v)
                    case .computedProp(let k, let v): return containsNestedFn(expr: k) || containsNestedFn(expr: v)
                    }
                }
            default: return false
            }
        }
        func bindingAccess(_ b: LexBinding) -> Expr {
            b.isBoxed ? .index(.identifier(b.mangled), .number(0)) : .identifier(b.mangled)
        }
        func wrapWithBoxedCapture(_ expr: Expr, env: [String: LexBinding], inNested: Bool) -> Expr {
            guard !inNested else { return expr }
            var boxed: [String] = []
            var seen: Set<String> = []
            for b in env.values where b.isBoxed {
                if seen.insert(b.mangled).inserted { boxed.append(b.mangled) }
            }
            guard !boxed.isEmpty else { return expr }
            boxed.sort()
            return .call(
                .functionExpr(
                    name: nil, params: boxed, formalLength: boxed.count,
                    restParam: nil, body: [.returnStmt(expr)], isArrow: true
                ),
                boxed.map { .identifier($0) }
            )
        }

        func collectScopeLexDecls(_ stmts: [Stmt]) -> [(name: String, isConst: Bool)] {
            var out: [(name: String, isConst: Bool)] = []
            var seen: Set<String> = []
            func visit(_ s: Stmt) {
                switch s {
                case .varDecl(let k, let n, _):
                    if k.isLexical && (!n.hasPrefix("__ch_") || n.hasPrefix("__ch_def")) && !n.hasPrefix("$ch_") {
                        if seen.insert(n).inserted { out.append((n, k.isConstLike)) }
                    }
                case .classDecl(let n, _, _, _, _, _):
                    if (!n.hasPrefix("__ch_") || n.hasPrefix("__ch_def")) && !n.hasPrefix("$ch_") {
                        if seen.insert(n).inserted { out.append((n, false)) }
                    }
                case .seq(let list):
                    for sub in list { visit(sub) }
                case .tryCatch(let tb, _, _, _, let keepOuter) where keepOuter:
                    for sub in tb { visit(sub) }
                default:
                    break
                }
            }
            for s in stmts { visit(s) }
            return out
        }

        func collectInnerBlockNames(_ stmts: [Stmt], into shadowed: inout Set<String>) {
            for s in stmts {
                switch s {
                case .varDecl(_, let n, _): shadowed.insert(n)
                case .funcDecl(let n, _, _, _, _, _, _, _, _): shadowed.insert(n)
                case .classDecl(let n, _, _, _, _, _): shadowed.insert(n)
                case .seq(let list): collectInnerBlockNames(list, into: &shadowed)
                case .tryCatch(let tb, _, _, _, let keepOuter) where keepOuter:
                    collectInnerBlockNames(tb, into: &shadowed)
                default: break
                }
            }
        }

        func rwExpr(_ e: Expr, env: [String: LexBinding], inNested: Bool) -> Expr {
            switch e {
            case .identifier(let n):
                if let b = env[n] {
                    let access = bindingAccess(b)
                    if uninit.contains(b.mangled) || inNested {
                        return .call(.identifier("__ch_tdz_get"), [access, .string(b.origName)])
                    }
                    return access
                }
                return e
            case .assign(let lhs, let op, let rhs):
                if case .identifier(let n) = lhs, let b = env[n] {
                    let access = bindingAccess(b)
                    let needsTdz = uninit.contains(b.mangled) || inNested
                    let tdzCheck = Expr.call(.identifier("__ch_tdz_get"), [access, .string(b.origName)])
                    if op == .assign {
                        let rVal = rwExpr(rhs, env: env, inNested: inNested)
                        if b.isConst {
                            var seq: [Expr] = [rVal]
                            if needsTdz { seq.append(tdzCheck) }
                            seq.append(.call(.identifier("__ch_const_err"), [.string(b.origName)]))
                            return .sequence(seq)
                        }
                        if needsTdz {
                            // Evaluate RHS first, check TDZ, then assign
                            return .assign(access, .assign, .sequence([tdzCheck, rVal]))
                        }
                        return .assign(access, .assign, rVal)
                    } else {
                        let rVal = rwExpr(rhs, env: env, inNested: inNested)
                        if b.isConst {
                            var seq: [Expr] = []
                            if needsTdz { seq.append(tdzCheck) }
                            seq.append(rVal)
                            seq.append(.call(.identifier("__ch_const_err"), [.string(b.origName)]))
                            return .sequence(seq)
                        }
                        let assignExpr = Expr.assign(access, op, rVal)
                        return needsTdz ? .sequence([tdzCheck, assignExpr]) : assignExpr
                    }
                }
                return .assign(rwExpr(lhs, env: env, inNested: inNested), op, rwExpr(rhs, env: env, inNested: inNested))
            case .update(let isPrefix, let isIncrement, let target):
                if case .identifier(let n) = target, let b = env[n] {
                    let access = bindingAccess(b)
                    let needsTdz = uninit.contains(b.mangled) || inNested
                    let tdzCheck = Expr.call(.identifier("__ch_tdz_get"), [access, .string(b.origName)])
                    if b.isConst {
                        var seq: [Expr] = []
                        if needsTdz { seq.append(tdzCheck) }
                        seq.append(.call(.identifier("__ch_const_err"), [.string(b.origName)]))
                        return .sequence(seq)
                    }
                    let upd = Expr.update(isPrefix: isPrefix, isIncrement: isIncrement, target: access)
                    return needsTdz ? .sequence([tdzCheck, upd]) : upd
                }
                return .update(isPrefix: isPrefix, isIncrement: isIncrement, target: rwExpr(target, env: env, inNested: inNested))
            case .unary(let op, let x):
                return .unary(op, rwExpr(x, env: env, inNested: inNested))
            case .binary(let op, let l, let r):
                return .binary(op, rwExpr(l, env: env, inNested: inNested), rwExpr(r, env: env, inNested: inNested))
            case .ternary(let c, let t, let f):
                return .ternary(rwExpr(c, env: env, inNested: inNested), rwExpr(t, env: env, inNested: inNested), rwExpr(f, env: env, inNested: inNested))
            case .call(let c, let args):
                return .call(rwExpr(c, env: env, inNested: inNested), args.map { rwExpr($0, env: env, inNested: inNested) })
            case .newExpr(let c, let args):
                return .newExpr(rwExpr(c, env: env, inNested: inNested), args.map { rwExpr($0, env: env, inNested: inNested) })
            case .member(let o, let p):
                return .member(rwExpr(o, env: env, inNested: inNested), p)
            case .index(let o, let i):
                return .index(rwExpr(o, env: env, inNested: inNested), rwExpr(i, env: env, inNested: inNested))
            case .array(let es):
                return .array(es.map { rwExpr($0, env: env, inNested: inNested) })
            case .object(let ps):
                return .object(ps.map { ($0.0, rwExpr($0.1, env: env, inNested: inNested)) })
            case .objectRich(let items):
                return .objectRich(items.map { item in
                    switch item {
                    case .staticProp(let k, let v): return .staticProp(k, rwExpr(v, env: env, inNested: inNested))
                    case .setProto(let v): return .setProto(rwExpr(v, env: env, inNested: inNested))
                    case .computedProp(let k, let v): return .computedProp(rwExpr(k, env: env, inNested: inNested), rwExpr(v, env: env, inNested: inNested))
                    case .spread(let x): return .spread(rwExpr(x, env: env, inNested: inNested))
                    case .getter(let k, let fn): return .getter(rwExpr(k, env: env, inNested: inNested), rwExpr(fn, env: env, inNested: inNested))
                    case .setter(let k, let fn): return .setter(rwExpr(k, env: env, inNested: inNested), rwExpr(fn, env: env, inNested: inNested))
                    }
                })
            case .spread(let x):
                return .spread(rwExpr(x, env: env, inNested: inNested))
            case .sequence(let es):
                return .sequence(es.map { rwExpr($0, env: env, inNested: inNested) })
            case .awaitExpr(let x):
                return .awaitExpr(rwExpr(x, env: env, inNested: inNested))
            case .yieldExpr(let x, let del):
                return .yieldExpr(x.map { rwExpr($0, env: env, inNested: inNested) }, delegate: del)
            case .dynamicImport(let s, let o, let ph):
                return .dynamicImport(specifier: rwExpr(s, env: env, inNested: inNested), options: o.map { rwExpr($0, env: env, inNested: inNested) }, phase: ph)
            case .privateMember(let o, let n):
                return .privateMember(rwExpr(o, env: env, inNested: inNested), n)
            case .privateIn(let n, let o):
                return .privateIn(n, rwExpr(o, env: env, inNested: inNested))
            case .superCall(let args):
                return .superCall(args.map { rwExpr($0, env: env, inNested: inNested) })
            case .superIndex(let i):
                return .superIndex(rwExpr(i, env: env, inNested: inNested))
            case .functionExpr(let name, let params, let fl, let rp, let body, let isA, let isNC, let isM, let hasExp, let nonS, let genK, let srcText, let hints):
                var nextEnv = env
                if let name { nextEnv.removeValue(forKey: name) }
                for p in params { nextEnv.removeValue(forKey: p) }
                if let rp { nextEnv.removeValue(forKey: rp) }
                var sh: Set<String> = []
                collectInnerBlockNames(body, into: &sh)
                for s in sh { nextEnv.removeValue(forKey: s) }
                let fnExpr = Expr.functionExpr(
                    name: name, params: params, formalLength: fl, restParam: rp,
                    body: body.map { rwNestedStmt($0, env: nextEnv) },
                    isArrow: isA, isNonConstructor: isNC, isMethod: isM, hasExplicitName: hasExp, hasNonSimpleParams: nonS, generatorKind: genK, sourceText: srcText, typeHints: hints
                )
                return wrapWithBoxedCapture(fnExpr, env: nextEnv, inNested: inNested)
            case .classExpr(let name, let sc, let ctor, let methods, let fields, let sbs):
                var nextEnv = env
                if let name { nextEnv.removeValue(forKey: name) }
                let rwSc = sc.map { rwExpr($0, env: env, inNested: inNested) }
                let rwCtor = ctor.map { rwMethod($0, env: nextEnv, keyEnv: env, inNested: inNested) }
                let rwMethods = methods.map { rwMethod($0, env: nextEnv, keyEnv: env, inNested: inNested) }
                let rwFields = fields.map { f in
                    ClassField(
                        name: f.name,
                        keyExpr: f.keyExpr.map { rwExpr($0, env: env, inNested: inNested) },
                        isPrivate: f.isPrivate, isStatic: f.isStatic,
                        initExpr: f.initExpr.map { rwExpr($0, env: nextEnv, inNested: true) },
                        staticBlockIndex: f.staticBlockIndex
                    )
                }
                let rwSbs = sbs.map { b -> [Stmt] in
                    var sbEnv = nextEnv
                    var sh: Set<String> = []; collectInnerBlockNames(b, into: &sh)
                    for s in sh { sbEnv.removeValue(forKey: s) }
                    return b.map { rwNestedStmt($0, env: sbEnv) }
                }
                return .classExpr(name: name, superClass: rwSc, constructor: rwCtor, methods: rwMethods, fields: rwFields, staticBlocks: rwSbs)
            default:
                return e
            }
        }

        func rwMethod(_ m: ClassMethod, env: [String: LexBinding], keyEnv: [String: LexBinding], inNested: Bool) -> ClassMethod {
            var mEnv = env
            for p in m.params { mEnv.removeValue(forKey: p) }
            if let rp = m.restParam { mEnv.removeValue(forKey: rp) }
            var sh: Set<String> = []; collectInnerBlockNames(m.body, into: &sh)
            for s in sh { mEnv.removeValue(forKey: s) }
            return ClassMethod(
                name: m.name,
                keyExpr: m.keyExpr.map { rwExpr($0, env: keyEnv, inNested: inNested) },
                isPrivate: m.isPrivate, kind: m.kind,
                params: m.params, formalLength: m.formalLength, restParam: m.restParam,
                body: m.body.map { rwNestedStmt($0, env: mEnv) },
                isStatic: m.isStatic, hasNonSimpleParams: m.hasNonSimpleParams, generatorKind: m.generatorKind
            )
        }

        func rwNestedStmt(_ s: Stmt, env: [String: LexBinding]) -> Stmt {
            if env.isEmpty { return s }
            switch s {
            case .expr(let e): return .expr(rwExpr(e, env: env, inNested: true))
            case .varDecl(let k, let n, let ie): return .varDecl(kind: k, name: n, initExpr: ie.map { rwExpr($0, env: env, inNested: true) })
            case .seq(let list): return .seq(list.map { rwNestedStmt($0, env: env) })
            case .block(let list):
                var bEnv = env
                var sh: Set<String> = []; collectInnerBlockNames(list, into: &sh)
                for n in sh { bEnv.removeValue(forKey: n) }
                return .block(list.map { rwNestedStmt($0, env: bEnv) })
            case .labeled(let l, let b): return .labeled(label: l, body: rwNestedStmt(b, env: env))
            case .ifStmt(let c, let t, let e):
                return .ifStmt(cond: rwExpr(c, env: env, inNested: true), thenBranch: rwNestedStmt(t, env: env), elseBranch: e.map { rwNestedStmt($0, env: env) })
            case .whileStmt(let c, let b):
                return .whileStmt(cond: rwExpr(c, env: env, inNested: true), body: rwNestedStmt(b, env: env))
            case .doWhileStmt(let b, let c):
                return .doWhileStmt(body: rwNestedStmt(b, env: env), cond: rwExpr(c, env: env, inNested: true))
            case .switchStmt(let d, let cs):
                var swEnv = env
                var sh: Set<String> = []
                for c in cs { collectInnerBlockNames(c.body, into: &sh) }
                for n in sh { swEnv.removeValue(forKey: n) }
                return .switchStmt(discriminant: rwExpr(d, env: env, inNested: true), cases: cs.map { SwitchCase(test: $0.test.map { rwExpr($0, env: swEnv, inNested: true) }, body: $0.body.map { rwNestedStmt($0, env: swEnv) }) })
            case .forStmt(let i, let c, let u, let b):
                var fEnv = env
                if let i { var sh: Set<String> = []; collectInnerBlockNames([i], into: &sh); for n in sh { fEnv.removeValue(forKey: n) } }
                return .forStmt(initStmt: i.map { rwNestedStmt($0, env: fEnv) }, cond: c.map { rwExpr($0, env: fEnv, inNested: true) }, update: u.map { rwExpr($0, env: fEnv, inNested: true) }, body: rwNestedStmt(b, env: fEnv))
            case .forInStmt(let isD, let dk, let t, let it, let b):
                var fEnv = env
                if isD, case .identifier(let n) = t { fEnv.removeValue(forKey: n) }
                return .forInStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, env: fEnv, inNested: true), iterable: rwExpr(it, env: env, inNested: true), body: rwNestedStmt(b, env: fEnv))
            case .forOfStmt(let isD, let dk, let t, let it, let b):
                var fEnv = env
                if isD, case .identifier(let n) = t { fEnv.removeValue(forKey: n) }
                return .forOfStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, env: fEnv, inNested: true), iterable: rwExpr(it, env: env, inNested: true), body: rwNestedStmt(b, env: fEnv))
            case .forAwaitOfStmt(let isD, let dk, let t, let it, let b):
                var fEnv = env
                if isD, case .identifier(let n) = t { fEnv.removeValue(forKey: n) }
                return .forAwaitOfStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, env: fEnv, inNested: true), iterable: rwExpr(it, env: env, inNested: true), body: rwNestedStmt(b, env: fEnv))
            case .returnStmt(let e): return .returnStmt(e.map { rwExpr($0, env: env, inNested: true) })
            case .throwStmt(let e): return .throwStmt(rwExpr(e, env: env, inNested: true))
            case .tryCatch(let tb, let cv, let cb, let fb, let keep):
                var tEnv = env; var sh1: Set<String> = []; collectInnerBlockNames(tb, into: &sh1); for n in sh1 { tEnv.removeValue(forKey: n) }
                var cEnv = env; if let cv { cEnv.removeValue(forKey: cv) }; if let cb { var sh2: Set<String> = []; collectInnerBlockNames(cb, into: &sh2); for n in sh2 { cEnv.removeValue(forKey: n) } }
                var fEnv = env; if let fb { var sh3: Set<String> = []; collectInnerBlockNames(fb, into: &sh3); for n in sh3 { fEnv.removeValue(forKey: n) } }
                return .tryCatch(tryBody: tb.map { rwNestedStmt($0, env: tEnv) }, catchVar: cv, catchBody: cb?.map { rwNestedStmt($0, env: cEnv) }, finallyBody: fb?.map { rwNestedStmt($0, env: fEnv) }, keepOuterScope: keep)
            case .withStmt(let o, let b): return .withStmt(object: rwExpr(o, env: env, inNested: true), body: rwNestedStmt(b, env: env))
            case .funcDecl(let n, let ps, let fl, let rp, let body, let isNC, let nonS, let genK, let hints):
                var fEnv = env
                for p in ps { fEnv.removeValue(forKey: p) }
                if let rp { fEnv.removeValue(forKey: rp) }
                var sh: Set<String> = []; collectInnerBlockNames(body, into: &sh)
                for s in sh { fEnv.removeValue(forKey: s) }
                return .funcDecl(name: n, params: ps, formalLength: fl, restParam: rp, body: body.map { rwNestedStmt($0, env: fEnv) }, isNonConstructor: isNC, hasNonSimpleParams: nonS, generatorKind: genK, typeHints: hints)
            case .classDecl(let n, let sc, let ctor, let methods, let fields, let sbs):
                var cEnv = env; cEnv.removeValue(forKey: n)
                return .classDecl(name: n, superClass: sc.map { rwExpr($0, env: env, inNested: true) }, constructor: ctor.map { rwMethod($0, env: cEnv, keyEnv: env, inNested: true) }, methods: methods.map { rwMethod($0, env: cEnv, keyEnv: env, inNested: true) }, fields: fields.map { ClassField(name: $0.name, keyExpr: $0.keyExpr.map { rwExpr($0, env: env, inNested: true) }, isPrivate: $0.isPrivate, isStatic: $0.isStatic, initExpr: $0.initExpr.map { rwExpr($0, env: cEnv, inNested: true) }, staticBlockIndex: $0.staticBlockIndex) }, staticBlocks: sbs.map { b in var sbEnv = cEnv; var sh: Set<String> = []; collectInnerBlockNames(b, into: &sh); for s in sh { sbEnv.removeValue(forKey: s) }; return b.map { rwNestedStmt($0, env: sbEnv) } })
            default: return s
            }
        }

        func rwScope(_ stmts: [Stmt], outerEnv: [String: LexBinding]) -> [Stmt] {
            let decls = collectScopeLexDecls(stmts)
            let boxDecls = loopDepth > 0 && !decls.isEmpty && containsNestedFn(stmts: stmts)
            var env = outerEnv
            var preamble: [Stmt] = []
            var addedUninit: [String] = []
            for d in decls {
                let mangled: String
                if usedNames.insert(d.name).inserted {
                    mangled = d.name
                } else {
                    nextId += 1
                    mangled = "$ch_lx\(nextId)_\(d.name)"
                }
                env[d.name] = LexBinding(mangled: mangled, origName: d.name, isConst: d.isConst, isBoxed: boxDecls)
                uninit.insert(mangled)
                addedUninit.append(mangled)
                let initVal: Expr = boxDecls ? .array([.identifier("__ch_tdz_sentinel")]) : .identifier("__ch_tdz_sentinel")
                preamble.append(.varDecl(kind: .varKind, name: mangled, initExpr: initVal))
            }
            let bodyOut = stmts.map { rwStmt($0, env: env) }
            for m in addedUninit { uninit.remove(m) }
            return preamble + bodyOut
        }

        func rwStmt(_ s: Stmt, env: [String: LexBinding]) -> Stmt {
            switch s {
            case .expr(let e):
                return .expr(rwExpr(e, env: env, inNested: false))
            case .varDecl(let k, let n, let ie):
                if k.isLexical, let b = env[n] {
                    let rwInit = ie.map { rwExpr($0, env: env, inNested: false) } ?? .undefined
                    uninit.remove(b.mangled)
                    if b.isBoxed {
                        return .expr(.assign(.index(.identifier(b.mangled), .number(0)), .assign, rwInit))
                    }
                    return .varDecl(kind: .varKind, name: b.mangled, initExpr: rwInit)
                }
                return .varDecl(kind: k, name: n, initExpr: ie.map { rwExpr($0, env: env, inNested: false) })
            case .seq(let list):
                return .seq(list.map { rwStmt($0, env: env) })
            case .block(let list):
                return .block(rwScope(list, outerEnv: env))
            case .labeled(let lbl, let b):
                return .labeled(label: lbl, body: rwStmt(b, env: env))
            case .ifStmt(let c, let t, let e):
                return .ifStmt(cond: rwExpr(c, env: env, inNested: false), thenBranch: rwStmt(t, env: env), elseBranch: e.map { rwStmt($0, env: env) })
            case .whileStmt(let c, let b):
                let rwC = rwExpr(c, env: env, inNested: false)
                loopDepth += 1
                let rwB = rwStmt(b, env: env)
                loopDepth -= 1
                return .whileStmt(cond: rwC, body: rwB)
            case .doWhileStmt(let b, let c):
                loopDepth += 1
                let rwB = rwStmt(b, env: env)
                loopDepth -= 1
                return .doWhileStmt(body: rwB, cond: rwExpr(c, env: env, inNested: false))
            case .switchStmt(let d, let cs):
                let rwD = rwExpr(d, env: env, inNested: false)
                let allCaseStmts = cs.flatMap { $0.body }
                let decls = collectScopeLexDecls(allCaseStmts)
                var swEnv = env
                var preamble: [Stmt] = []
                var addedUninit: [String] = []
                for decl in decls {
                    let mangled = usedNames.insert(decl.name).inserted ? decl.name : { nextId += 1; return "$ch_lx\(nextId)_\(decl.name)" }()
                    swEnv[decl.name] = LexBinding(mangled: mangled, origName: decl.name, isConst: decl.isConst, isBoxed: false)
                    uninit.insert(mangled)
                    addedUninit.append(mangled)
                    preamble.append(.varDecl(kind: .varKind, name: mangled, initExpr: .identifier("__ch_tdz_sentinel")))
                }
                let rwCases = cs.map { SwitchCase(test: $0.test.map { rwExpr($0, env: swEnv, inNested: false) }, body: $0.body.map { rwStmt($0, env: swEnv) }) }
                for m in addedUninit { uninit.remove(m) }
                if preamble.isEmpty {
                    return .switchStmt(discriminant: rwD, cases: rwCases)
                }
                return .seq(preamble + [.switchStmt(discriminant: rwD, cases: rwCases)])
            case .forStmt(let initS, let cond, let upd, let body):
                let decls = initS.map { collectScopeLexDecls([$0]) } ?? []
                if decls.isEmpty {
                    let rwI = initS.map { rwStmt($0, env: env) }
                    let rwC = cond.map { rwExpr($0, env: env, inNested: false) }
                    let rwU = upd.map { rwExpr($0, env: env, inNested: false) }
                    loopDepth += 1
                    let rwB = rwStmt(body, env: env)
                    loopDepth -= 1
                    return .forStmt(initStmt: rwI, cond: rwC, update: rwU, body: rwB)
                }
                var fEnv = env
                var preamble: [Stmt] = []
                var addedUninit: [String] = []
                for d in decls {
                    let mangled = usedNames.insert(d.name).inserted ? d.name : { nextId += 1; return "$ch_lx\(nextId)_\(d.name)" }()
                    fEnv[d.name] = LexBinding(mangled: mangled, origName: d.name, isConst: d.isConst, isBoxed: false)
                    uninit.insert(mangled)
                    addedUninit.append(mangled)
                    preamble.append(.varDecl(kind: .varKind, name: mangled, initExpr: .identifier("__ch_tdz_sentinel")))
                }
                let rwInit = initS.map { rwStmt($0, env: fEnv) }
                let rwCond = cond.map { rwExpr($0, env: fEnv, inNested: false) }
                let rwUpd = upd.map { rwExpr($0, env: fEnv, inNested: false) }
                loopDepth += 1
                let rwBody = rwStmt(body, env: fEnv)
                loopDepth -= 1
                for m in addedUninit { uninit.remove(m) }
                return .seq(preamble + [.forStmt(initStmt: rwInit, cond: rwCond, update: rwUpd, body: rwBody)])
            case .forInStmt(let isD, let dk, let t, let it, let b):
                let rwIt = rwExpr(it, env: env, inNested: false)
                if isD && dk.isLexical, case .identifier(let n) = t, !n.hasPrefix("__ch_") && !n.hasPrefix("$ch_") {
                    var fEnv = env
                    let mangled = usedNames.insert(n).inserted ? n : { nextId += 1; return "$ch_lx\(nextId)_\(n)" }()
                    let boxed = containsNestedFn(stmt: b)
                    fEnv[n] = LexBinding(mangled: mangled, origName: n, isConst: dk.isConstLike, isBoxed: boxed)
                    loopDepth += 1
                    let rwB = rwStmt(b, env: fEnv)
                    loopDepth -= 1
                    if boxed {
                        nextId += 1
                        let tmp = "$ch_lx\(nextId)_it"
                        let wrapped = Stmt.block([.varDecl(kind: .varKind, name: mangled, initExpr: .array([.identifier(tmp)])), rwB])
                        return .forInStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: rwIt, body: wrapped)
                    }
                    return .forInStmt(isDecl: true, declKind: .varKind, target: .identifier(mangled), iterable: rwIt, body: rwB)
                }
                loopDepth += 1
                let rwB = rwStmt(b, env: env)
                loopDepth -= 1
                return .forInStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, env: env, inNested: false), iterable: rwIt, body: rwB)
            case .forOfStmt(let isD, let dk, let t, let it, let b):
                let rwIt = rwExpr(it, env: env, inNested: false)
                if isD && dk.isLexical, case .identifier(let n) = t, !n.hasPrefix("__ch_") && !n.hasPrefix("$ch_") {
                    var fEnv = env
                    let mangled = usedNames.insert(n).inserted ? n : { nextId += 1; return "$ch_lx\(nextId)_\(n)" }()
                    let boxed = containsNestedFn(stmt: b)
                    fEnv[n] = LexBinding(mangled: mangled, origName: n, isConst: dk.isConstLike, isBoxed: boxed)
                    loopDepth += 1
                    let rwB = rwStmt(b, env: fEnv)
                    loopDepth -= 1
                    if boxed {
                        nextId += 1
                        let tmp = "$ch_lx\(nextId)_it"
                        let wrapped = Stmt.block([.varDecl(kind: .varKind, name: mangled, initExpr: .array([.identifier(tmp)])), rwB])
                        return .forOfStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: rwIt, body: wrapped)
                    }
                    return .forOfStmt(isDecl: true, declKind: .varKind, target: .identifier(mangled), iterable: rwIt, body: rwB)
                }
                loopDepth += 1
                let rwB = rwStmt(b, env: env)
                loopDepth -= 1
                return .forOfStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, env: env, inNested: false), iterable: rwIt, body: rwB)
            case .forAwaitOfStmt(let isD, let dk, let t, let it, let b):
                let rwIt = rwExpr(it, env: env, inNested: false)
                if isD && dk.isLexical, case .identifier(let n) = t, !n.hasPrefix("__ch_") && !n.hasPrefix("$ch_") {
                    var fEnv = env
                    let mangled = usedNames.insert(n).inserted ? n : { nextId += 1; return "$ch_lx\(nextId)_\(n)" }()
                    let boxed = containsNestedFn(stmt: b)
                    fEnv[n] = LexBinding(mangled: mangled, origName: n, isConst: dk.isConstLike, isBoxed: boxed)
                    loopDepth += 1
                    let rwB = rwStmt(b, env: fEnv)
                    loopDepth -= 1
                    if boxed {
                        nextId += 1
                        let tmp = "$ch_lx\(nextId)_it"
                        let wrapped = Stmt.block([.varDecl(kind: .varKind, name: mangled, initExpr: .array([.identifier(tmp)])), rwB])
                        return .forAwaitOfStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: rwIt, body: wrapped)
                    }
                    return .forAwaitOfStmt(isDecl: true, declKind: .varKind, target: .identifier(mangled), iterable: rwIt, body: rwB)
                }
                loopDepth += 1
                let rwB = rwStmt(b, env: env)
                loopDepth -= 1
                return .forAwaitOfStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, env: env, inNested: false), iterable: rwIt, body: rwB)
            case .returnStmt(let e):
                return .returnStmt(e.map { rwExpr($0, env: env, inNested: false) })
            case .throwStmt(let e):
                return .throwStmt(rwExpr(e, env: env, inNested: false))
            case .tryCatch(let tb, let cv, let cb, let fb, let keep):
                let rwTry = keep ? tb.map { rwStmt($0, env: env) } : rwScope(tb, outerEnv: env)
                var cEnv = env
                if let cv { cEnv.removeValue(forKey: cv) }
                let rwCatch = cb.map { rwScope($0, outerEnv: cEnv) }
                let rwFinally = fb.map { rwScope($0, outerEnv: env) }
                return .tryCatch(tryBody: rwTry, catchVar: cv, catchBody: rwCatch, finallyBody: rwFinally, keepOuterScope: keep)
            case .withStmt(let o, let b):
                return .withStmt(object: rwExpr(o, env: env, inNested: false), body: rwStmt(b, env: env))
            case .funcDecl(let n, let ps, let fl, let rp, let body, let isNC, let nonS, let genK, let hints):
                var fEnv = env
                for p in ps { fEnv.removeValue(forKey: p) }
                if let rp { fEnv.removeValue(forKey: rp) }
                var sh: Set<String> = []; collectInnerBlockNames(body, into: &sh)
                for s in sh { fEnv.removeValue(forKey: s) }
                return .funcDecl(name: n, params: ps, formalLength: fl, restParam: rp, body: body.map { rwNestedStmt($0, env: fEnv) }, isNonConstructor: isNC, hasNonSimpleParams: nonS, generatorKind: genK, typeHints: hints)
            case .classDecl(let n, let sc, let ctor, let methods, let fields, let sbs):
                let rwSc = sc.map { rwExpr($0, env: env, inNested: false) }
                var innerEnv = env
                innerEnv.removeValue(forKey: n)
                let rwCtor = ctor.map { rwMethod($0, env: innerEnv, keyEnv: env, inNested: false) }
                let rwMethods = methods.map { rwMethod($0, env: innerEnv, keyEnv: env, inNested: false) }
                let rwFields = fields.map { f in
                    ClassField(name: f.name, keyExpr: f.keyExpr.map { rwExpr($0, env: env, inNested: false) }, isPrivate: f.isPrivate, isStatic: f.isStatic, initExpr: f.initExpr.map { rwExpr($0, env: innerEnv, inNested: true) }, staticBlockIndex: f.staticBlockIndex)
                }
                let rwSbs = sbs.map { b -> [Stmt] in
                    var sbEnv = innerEnv
                    var sh: Set<String> = []; collectInnerBlockNames(b, into: &sh)
                    for s in sh { sbEnv.removeValue(forKey: s) }
                    return b.map { rwNestedStmt($0, env: sbEnv) }
                }
                let targetName: String
                if let b = env[n] {
                    uninit.remove(b.mangled)
                    targetName = b.mangled
                } else {
                    targetName = n
                }
                return .classDecl(name: targetName, superClass: rwSc, constructor: rwCtor, methods: rwMethods, fields: rwFields, staticBlocks: rwSbs)
            default:
                return s
            }
        }

        return rwScope(body, outerEnv: [:])
    }

    // MARK: - Helpers

    /// A new promise that is resolved with `expr`. (`Promise.resolve` returns a promise argument itself.)
    private static func promiseResolve(_ expr: Expr) -> Expr {
        .call(.identifier("__ch_promise_resolve"), [expr])
    }

    private static func promiseReject(_ expr: Expr) -> Expr {
        .call(.identifier("__ch_promise_reject"), [expr])
    }

    // MARK: - Await Detection (does not enter nested functions/classes)

    static func containsAwait(stmts: [Stmt]) -> Bool {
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
        case .withStmt(let obj, let b):
            return containsAwait(expr: obj) || containsAwait(stmt: b)
        case .classDecl(_, let sc, _, let methods, let fields, _):
            if let sc, containsAwait(expr: sc) { return true }
            if methods.contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false }) { return true }
            if fields.contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false }) { return true }
            return false
        case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody, .funcDecl:
            return false
        }
    }

    private static func containsAwait(expr: Expr) -> Bool {
        switch expr {
        case .awaitExpr:
            return true
        case .yieldExpr(let e, _):
            return e.map { containsAwait(expr: $0) } ?? false
        case .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta, .identifier, .superMember:
            return false
        case .functionExpr:
            return false
        case .classExpr(_, let sc, _, let methods, let fields, _):
            if let sc, containsAwait(expr: sc) { return true }
            if methods.contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false }) { return true }
            if fields.contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false }) { return true }
            return false
        case .array(let elems), .sequence(let elems), .superCall(let elems):
            return elems.contains { containsAwait(expr: $0) }
        case .object(let pairs):
            return pairs.contains { containsAwait(expr: $0.1) }
        case .objectRich(let items):
            for it in items {
                switch it {
                case .staticProp(_, let v), .setProto(let v): if containsAwait(expr: v) { return true }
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
        case .dynamicImport(let spec, let opt, _):
            return containsAwait(expr: spec) || (opt.map { containsAwait(expr: $0) } ?? false)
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
        case .withStmt(let obj, let b):
            return .withStmt(object: obj, body: rewriteReturnsNoAwait(stmt: b))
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

        private struct FinallyTarget {
            let finallyState: Int
            let modeVar: String    // 0 = normal, 1 = return, 2 = throw, 3 = break/continue jump
            let valVar: String     // return value, thrown error, or target loop index (mode 3)
            let targetVar: String  // target state id (mode 3)
            let tryCatchDepth: Int // tryCatchDepth inside the guarded try(+catch) region
            let loopDepth: Int     // loopTargets.count when entering the try/finally
        }

        private var states: [[Stmt]] = [[]]
        private var currentState: Int = 0
        private var hoistedVars: [String] = []
        private var hoistedVarSet: Set<String> = []
        private var tempSeq: Int = 0
        private var loopTargets: [LoopTarget] = []
        private var finallyStack: [FinallyTarget] = []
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
            emit(.expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(target)))))
            emit(.breakStmt(nil))
        }

        private mutating func emitReturnValue(_ val: Expr) {
            if let fin = finallyStack.last {
                let retTmp = freshTemp()
                emit(.expr(.assign(.identifier(retTmp), .assign, val)))
                emitPopCatchHandlers(tryCatchDepth - (fin.tryCatchDepth - 1))
                emit(.expr(.assign(.identifier(fin.modeVar), .assign, .number(1))))
                emit(.expr(.assign(.identifier(fin.valVar), .assign, .identifier(retTmp))))
                jumpTo(fin.finallyState)
                return
            }
            let hasAsyncIters = loopTargets.contains { $0.asyncIterVar != nil }
            if hasAsyncIters {
                let retTmp = freshTemp()
                emit(.expr(.assign(.identifier(retTmp), .assign, val)))
                if let firstTarget = loopTargets.first {
                    emitPopCatchHandlers(tryCatchDepth - firstTarget.tryCatchDepth)
                }
                closeAsyncIterators(from: 0)
                emit(.expr(.call(.identifier("__ch_async_resolve"), [.identifier("__ch_a_p"), .identifier(retTmp)])))
                emit(.returnStmt(nil))
            } else {
                emit(.expr(.call(.identifier("__ch_async_resolve"), [.identifier("__ch_a_p"), val])))
                emit(.returnStmt(nil))
            }
        }

        mutating func build(body: [Stmt], isArrow: Bool) -> [Stmt] {
            currentState = 0
            for s in body {
                if case .funcDecl = s {
                    lowerStmt(s)
                }
            }
            for s in body {
                if case .funcDecl = s { continue }
                lowerStmt(s)
            }
            // Implicit return undefined at end of body
            emit(.expr(.call(.identifier("__ch_async_resolve"), [.identifier("__ch_a_p"), .undefined])))
            emit(.returnStmt(nil))

            // Partition hoisted vars: any `$ch_*` binding (alpha-renamed lexical var or temp)
            // referenced in a single state and unconditionally assigned before read in that state
            // (with no nested closure capture, `with`, or direct `eval`) stays a plain local inside
            // `$ch_a_step` instead of allocating a boxed `ChUpvalCell` on every async call.
            let (outerHoistedVars, stepLocalVars, usesAsyncThis) = partitionHoistedVars()

            var execBody: [Stmt] = []
            execBody.append(.varDecl(kind: .varKind, name: "$ch_a_st", initExpr: .number(0)))
            if usesCatchStack {
                execBody.append(.varDecl(kind: .constKind, name: "__ch_a_cs", initExpr: .array([])))
                execBody.append(.varDecl(kind: .varKind, name: "$ch_a_ev", initExpr: .undefined))
            }
            for v in outerHoistedVars {
                // Keep initExpr nil for user vars so a hoisted `var p;` never clobbers a parameter `p`.
                let initE: Expr? = v.hasPrefix("$ch_") ? .undefined : nil
                execBody.append(.varDecl(kind: .varKind, name: v, initExpr: initE))
            }

            let switchCases = states.enumerated().map { (idx, stmts) in
                SwitchCase(test: .number(Double(idx)), body: stmts)
            }
            let catchBody: [Stmt]
            if usesCatchStack {
                catchBody = [
                    .ifStmt(
                        cond: .binary(.gt, .member(.identifier("__ch_a_cs"), "length"), .number(0)),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_a_ev"), .assign, .identifier("$ch_a_err"))),
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .call(.member(.identifier("__ch_a_cs"), "pop"), []))),
                            .continueStmt(nil),
                        ]),
                        elseBranch: nil
                    ),
                    .expr(.call(.identifier("__ch_async_reject"), [.identifier("__ch_a_p"), .identifier("$ch_a_err")])),
                    .returnStmt(nil),
                ]
            } else {
                catchBody = [
                    .expr(.call(.identifier("__ch_async_reject"), [.identifier("__ch_a_p"), .identifier("$ch_a_err")])),
                    .returnStmt(nil),
                ]
            }

            var stepBody: [Stmt] = []
            stepBody.reserveCapacity(stepLocalVars.count + 1)
            for v in stepLocalVars {
                stepBody.append(.varDecl(kind: .varKind, name: v, initExpr: nil))
            }
            stepBody.append(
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
            )

            // Bind `__ch_a_step` as a named function expression AFTER `__ch_a_p`, `__ch_a_this`,
            // and `__ch_a_cs` so those `const` bindings stay unboxed direct upvalues (no ChUpvalCell)
            // and self-references to `$ch_a_step` load `fp->closure` directly without an upval slot.
            execBody.append(.varDecl(
                kind: .constKind,
                name: "__ch_a_step",
                initExpr: .functionExpr(
                    name: "$ch_a_step",
                    params: ["$ch_a_v", "$ch_a_throw"],
                    formalLength: 2,
                    restParam: nil,
                    body: stepBody,
                    isArrow: false,
                    isNonConstructor: true,
                    hasExplicitName: true
                )
            ))
            execBody.append(.expr(.call(.identifier("__ch_a_step"), [])))

            var outer: [Stmt] = []
            if usesAsyncThis {
                outer.append(.varDecl(kind: .constKind, name: "__ch_a_this", initExpr: .this))
            }
            outer.append(.varDecl(kind: .constKind, name: "__ch_a_p", initExpr: .call(.identifier("__ch_async_promise"), [])))
            outer.append(contentsOf: execBody)
            outer.append(.returnStmt(.identifier("__ch_a_p")))
            return outer
        }

        private func partitionHoistedVars() -> (outer: [String], stepLocal: [String], usesAsyncThis: Bool) {
            var usedStates: [String: Set<Int>] = [:]
            var escaped: Set<String> = []
            var hasDirectEvalOrWith = false
            var usesAsyncThis = false

            func noteIdent(_ name: String, stateIdx: Int, inNested: Bool) {
                if name == "__ch_a_this" { usesAsyncThis = true }
                if inNested {
                    escaped.insert(name)
                }
                usedStates[name, default: []].insert(stateIdx)
            }
            func scanExpr(_ e: Expr, stateIdx: Int, inNested: Bool) {
                switch e {
                case .identifier(let n):
                    noteIdent(n, stateIdx: stateIdx, inNested: inNested)
                case .this, .superMember:
                    usesAsyncThis = true
                case .superIndex(let x):
                    usesAsyncThis = true
                    scanExpr(x, stateIdx: stateIdx, inNested: inNested)
                case .unary(_, let x), .spread(let x), .awaitExpr(let x), .member(let x, _),
                     .privateMember(let x, _), .privateIn(_, let x):
                    scanExpr(x, stateIdx: stateIdx, inNested: inNested)
                case .yieldExpr(let x, _):
                    if let x { scanExpr(x, stateIdx: stateIdx, inNested: inNested) }
                case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
                    scanExpr(l, stateIdx: stateIdx, inNested: inNested)
                    scanExpr(r, stateIdx: stateIdx, inNested: inNested)
                case .update(_, _, let t):
                    scanExpr(t, stateIdx: stateIdx, inNested: inNested)
                case .ternary(let c, let t, let f):
                    scanExpr(c, stateIdx: stateIdx, inNested: inNested)
                    scanExpr(t, stateIdx: stateIdx, inNested: inNested)
                    scanExpr(f, stateIdx: stateIdx, inNested: inNested)
                case .call(let c, let args):
                    if case .identifier("eval") = c { hasDirectEvalOrWith = true }
                    scanExpr(c, stateIdx: stateIdx, inNested: inNested)
                    for a in args { scanExpr(a, stateIdx: stateIdx, inNested: inNested) }
                case .newExpr(let c, let args):
                    scanExpr(c, stateIdx: stateIdx, inNested: inNested)
                    for a in args { scanExpr(a, stateIdx: stateIdx, inNested: inNested) }
                case .superCall(let args):
                    usesAsyncThis = true
                    for a in args { scanExpr(a, stateIdx: stateIdx, inNested: inNested) }
                case .array(let args), .sequence(let args):
                    for a in args { scanExpr(a, stateIdx: stateIdx, inNested: inNested) }
                case .object(let ps):
                    for p in ps { scanExpr(p.1, stateIdx: stateIdx, inNested: inNested) }
                case .objectRich(let items):
                    for item in items {
                        switch item {
                        case .staticProp(_, let v), .setProto(let v), .spread(let v):
                            scanExpr(v, stateIdx: stateIdx, inNested: inNested)
                        case .computedProp(let k, let v):
                            scanExpr(k, stateIdx: stateIdx, inNested: inNested)
                            scanExpr(v, stateIdx: stateIdx, inNested: inNested)
                        case .getter(let k, let fn), .setter(let k, let fn):
                            scanExpr(k, stateIdx: stateIdx, inNested: inNested)
                            scanExpr(fn, stateIdx: stateIdx, inNested: true)
                        }
                    }
                case .optionalChain(let base, let ops):
                    scanExpr(base, stateIdx: stateIdx, inNested: inNested)
                    for op in ops {
                        switch op {
                        case .index(let k, _): scanExpr(k, stateIdx: stateIdx, inNested: inNested)
                        case .call(let args, _): for a in args { scanExpr(a, stateIdx: stateIdx, inNested: inNested) }
                        case .member, .privateMember: break
                        }
                    }
                case .dynamicImport(let spec, let opts, _):
                    scanExpr(spec, stateIdx: stateIdx, inNested: inNested)
                    if let opts { scanExpr(opts, stateIdx: stateIdx, inNested: inNested) }
                case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
                    for s in body { scanStmt(s, stateIdx: stateIdx, inNested: true) }
                case .classExpr(_, let sc, let ctor, let methods, let fields, let sb):
                    if let sc { scanExpr(sc, stateIdx: stateIdx, inNested: inNested) }
                    if let ctor { for s in ctor.body { scanStmt(s, stateIdx: stateIdx, inNested: true) } }
                    for m in methods {
                        if let ke = m.keyExpr { scanExpr(ke, stateIdx: stateIdx, inNested: inNested) }
                        for s in m.body { scanStmt(s, stateIdx: stateIdx, inNested: true) }
                    }
                    for f in fields {
                        if let ke = f.keyExpr { scanExpr(ke, stateIdx: stateIdx, inNested: inNested) }
                        if let ie = f.initExpr { scanExpr(ie, stateIdx: stateIdx, inNested: true) }
                    }
                    for block in sb { for s in block { scanStmt(s, stateIdx: stateIdx, inNested: true) } }
                default:
                    break
                }
            }
            func scanStmt(_ s: Stmt, stateIdx: Int, inNested: Bool) {
                switch s {
                case .expr(let e): scanExpr(e, stateIdx: stateIdx, inNested: inNested)
                case .varDecl(_, _, let ie): if let ie { scanExpr(ie, stateIdx: stateIdx, inNested: inNested) }
                case .returnStmt(let e): if let e { scanExpr(e, stateIdx: stateIdx, inNested: inNested) }
                case .throwStmt(let e): scanExpr(e, stateIdx: stateIdx, inNested: inNested)
                case .seq(let list), .block(let list):
                    for sub in list { scanStmt(sub, stateIdx: stateIdx, inNested: inNested) }
                case .labeled(_, let b): scanStmt(b, stateIdx: stateIdx, inNested: inNested)
                case .ifStmt(let c, let t, let e):
                    scanExpr(c, stateIdx: stateIdx, inNested: inNested)
                    scanStmt(t, stateIdx: stateIdx, inNested: inNested)
                    if let e { scanStmt(e, stateIdx: stateIdx, inNested: inNested) }
                case .whileStmt(let c, let b), .doWhileStmt(let b, let c):
                    scanExpr(c, stateIdx: stateIdx, inNested: inNested)
                    scanStmt(b, stateIdx: stateIdx, inNested: inNested)
                case .forStmt(let i, let c, let u, let b):
                    if let i { scanStmt(i, stateIdx: stateIdx, inNested: inNested) }
                    if let c { scanExpr(c, stateIdx: stateIdx, inNested: inNested) }
                    if let u { scanExpr(u, stateIdx: stateIdx, inNested: inNested) }
                    scanStmt(b, stateIdx: stateIdx, inNested: inNested)
                case .forInStmt(_, _, let t, let it, let b),
                     .forOfStmt(_, _, let t, let it, let b),
                     .forAwaitOfStmt(_, _, let t, let it, let b):
                    scanExpr(t, stateIdx: stateIdx, inNested: inNested)
                    scanExpr(it, stateIdx: stateIdx, inNested: inNested)
                    scanStmt(b, stateIdx: stateIdx, inNested: inNested)
                case .tryCatch(let tb, _, let cb, let fb, _):
                    for sub in tb { scanStmt(sub, stateIdx: stateIdx, inNested: inNested) }
                    if let cb { for sub in cb { scanStmt(sub, stateIdx: stateIdx, inNested: inNested) } }
                    if let fb { for sub in fb { scanStmt(sub, stateIdx: stateIdx, inNested: inNested) } }
                case .switchStmt(let d, let cs):
                    scanExpr(d, stateIdx: stateIdx, inNested: inNested)
                    for c in cs {
                        if let t = c.test { scanExpr(t, stateIdx: stateIdx, inNested: inNested) }
                        for sub in c.body { scanStmt(sub, stateIdx: stateIdx, inNested: inNested) }
                    }
                case .withStmt(let o, let b):
                    hasDirectEvalOrWith = true
                    scanExpr(o, stateIdx: stateIdx, inNested: inNested)
                    scanStmt(b, stateIdx: stateIdx, inNested: inNested)
                case .funcDecl(_, _, _, _, let body, _, _, _, _):
                    for sub in body { scanStmt(sub, stateIdx: stateIdx, inNested: true) }
                case .classDecl(_, let sc, let ctor, let methods, let fields, let sb):
                    if let sc { scanExpr(sc, stateIdx: stateIdx, inNested: inNested) }
                    if let ctor { for sub in ctor.body { scanStmt(sub, stateIdx: stateIdx, inNested: true) } }
                    for m in methods {
                        if let ke = m.keyExpr { scanExpr(ke, stateIdx: stateIdx, inNested: inNested) }
                        for sub in m.body { scanStmt(sub, stateIdx: stateIdx, inNested: true) }
                    }
                    for f in fields {
                        if let ke = f.keyExpr { scanExpr(ke, stateIdx: stateIdx, inNested: inNested) }
                        if let ie = f.initExpr { scanExpr(ie, stateIdx: stateIdx, inNested: true) }
                    }
                    for block in sb { for sub in block { scanStmt(sub, stateIdx: stateIdx, inNested: true) } }
                default:
                    break
                }
            }
            for (idx, stmts) in states.enumerated() {
                for s in stmts { scanStmt(s, stateIdx: idx, inNested: false) }
            }
            if hasDirectEvalOrWith {
                return (hoistedVars, [], true)
            }

            func exprMentions(_ e: Expr, _ target: String) -> Bool {
                switch e {
                case .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta, .superMember:
                    return false
                case .identifier(let n): return n == target
                case .unary(_, let x), .spread(let x), .awaitExpr(let x), .member(let x, _),
                     .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
                    return exprMentions(x, target)
                case .yieldExpr(let x, _): return x.map { exprMentions($0, target) } ?? false
                case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
                    return exprMentions(l, target) || exprMentions(r, target)
                case .update(_, _, let t): return exprMentions(t, target)
                case .ternary(let c, let t, let f):
                    return exprMentions(c, target) || exprMentions(t, target) || exprMentions(f, target)
                case .call(let c, let args), .newExpr(let c, let args):
                    return exprMentions(c, target) || args.contains { exprMentions($0, target) }
                case .superCall(let args), .array(let args), .sequence(let args):
                    return args.contains { exprMentions($0, target) }
                case .object(let ps): return ps.contains { exprMentions($0.1, target) }
                default: return true
                }
            }
            func stmtMentions(_ s: Stmt, _ target: String) -> Bool {
                switch s {
                case .expr(let e): return exprMentions(e, target)
                case .returnStmt(let e): return e.map { exprMentions($0, target) } ?? false
                case .throwStmt(let e): return exprMentions(e, target)
                case .sourcePos, .breakStmt, .continueStmt, .debuggerStmt: return false
                case .block(let list), .seq(let list): return list.contains { stmtMentions($0, target) }
                case .ifStmt(let c, let t, let e):
                    return exprMentions(c, target) || stmtMentions(t, target) || (e.map { stmtMentions($0, target) } ?? false)
                default: return true
                }
            }
            func isDefBeforeUse(_ target: String, in stmts: [Stmt]) -> Bool {
                for s in stmts {
                    if case .expr(.assign(.identifier(let n), .assign, let rhs)) = s, n == target {
                        return !exprMentions(rhs, target)
                    }
                    if case .sourcePos = s { continue }
                    if stmtMentions(s, target) { return false }
                }
                return false
            }

            var outerVars: [String] = []
            var stepVars: [String] = []
            outerVars.reserveCapacity(hoistedVars.count)
            for v in hoistedVars {
                if v.hasPrefix("$ch_"),
                   !escaped.contains(v),
                   let stSet = usedStates[v],
                   stSet.count == 1,
                   let onlyState = stSet.first,
                   isDefBeforeUse(v, in: states[onlyState]) {
                    stepVars.append(v)
                } else {
                    outerVars.append(v)
                }
            }
            return (outerVars, stepVars, usesAsyncThis)
        }

        // MARK: - Statement Lowering

        private mutating func lowerStmt(_ stmt: Stmt) {
            switch stmt {
            case .expr(let e):
                if case .awaitExpr(let inner) = e {
                    let awaited = lowerExpr(inner)
                    _ = emitAwaitDirect(awaited)
                    return
                }
                if case .assign(.identifier(let name), .assign, .awaitExpr(let inner)) = e,
                   activeWithObjs.isEmpty && hoistedVarSet.contains(name) {
                    let awaited = lowerExpr(inner)
                    let v = emitAwaitDirect(awaited)
                    emit(.expr(.assign(.identifier(name), .assign, v)))
                    return
                }
                let lowered = lowerExpr(e)
                emit(.expr(lowered))

            case .varDecl(_, let name, let initExpr):
                addHoistedVar(name)
                if let initExpr {
                    if case .awaitExpr(let inner) = initExpr {
                        let awaited = lowerExpr(inner)
                        let v = emitAwaitDirect(awaited)
                        emit(.expr(.assign(.identifier(name), .assign, v)))
                    } else {
                        let val = lowerExpr(initExpr)
                        emit(.expr(.assign(.identifier(name), .assign, val)))
                    }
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
                let anyAwait = cases.contains { c in
                    (c.test.map { containsAwait(expr: $0) } ?? false) || containsAwait(stmts: c.body)
                }
                if !anyAwait {
                    emit(.switchStmt(
                        discriminant: dExpr,
                        cases: cases.map { SwitchCase(test: $0.test.map { rewriteThis($0) }, body: $0.body.map { rewritePureStmt($0) }) }
                    ))
                    return
                }
                // Each case body becomes a state. The tests run in order and jump to the first
                // match, then the bodies fall through to the next case state.
                let discTmp = freshTemp()
                emit(.expr(.assign(.identifier(discTmp), .assign, dExpr)))
                let exitState = newState()
                var caseStates: [Int] = []
                for _ in cases { caseStates.append(newState()) }
                for (i, c) in cases.enumerated() {
                    guard let test = c.test else { continue }
                    let tVal = lowerExpr(test)
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier(discTmp), tVal),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(caseStates[i])))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                }
                jumpTo(cases.firstIndex { $0.test == nil }.map { caseStates[$0] } ?? exitState)
                loopTargets.append(.init(label: nil, breakState: exitState, continueState: nil, asyncIterVar: nil, tryCatchDepth: tryCatchDepth))
                for (i, c) in cases.enumerated() {
                    currentState = caseStates[i]
                    for s in c.body { lowerStmt(s) }
                    jumpTo(i + 1 < caseStates.count ? caseStates[i + 1] : exitState)
                }
                loopTargets.removeLast()
                currentState = exitState

            case .breakStmt(let lbl):
                if let targetIdx = lbl != nil
                    ? loopTargets.lastIndex(where: { $0.label == lbl })
                    : (loopTargets.isEmpty ? nil : loopTargets.count - 1) {
                    let target = loopTargets[targetIdx]
                    if let fin = finallyStack.last, fin.loopDepth > targetIdx {
                        emitPopCatchHandlers(tryCatchDepth - (fin.tryCatchDepth - 1))
                        closeAsyncIterators(from: max(targetIdx, fin.loopDepth))
                        emit(.expr(.assign(.identifier(fin.modeVar), .assign, .number(3))))
                        emit(.expr(.assign(.identifier(fin.valVar), .assign, .number(Double(targetIdx)))))
                        emit(.expr(.assign(.identifier(fin.targetVar), .assign, .number(Double(target.breakState)))))
                        jumpTo(fin.finallyState)
                    } else {
                        emitPopCatchHandlers(tryCatchDepth - target.tryCatchDepth)
                        closeAsyncIterators(from: targetIdx)
                        jumpTo(target.breakState)
                    }
                }

            case .continueStmt(let lbl):
                if let targetIdx = lbl != nil
                    ? loopTargets.lastIndex(where: { $0.label == lbl && $0.continueState != nil })
                    : loopTargets.lastIndex(where: { $0.continueState != nil }),
                   let cont = loopTargets[targetIdx].continueState {
                    let target = loopTargets[targetIdx]
                    if let fin = finallyStack.last, fin.loopDepth > targetIdx {
                        emitPopCatchHandlers(tryCatchDepth - (fin.tryCatchDepth - 1))
                        closeAsyncIterators(from: max(targetIdx + 1, fin.loopDepth))
                        emit(.expr(.assign(.identifier(fin.modeVar), .assign, .number(3))))
                        emit(.expr(.assign(.identifier(fin.valVar), .assign, .number(Double(targetIdx)))))
                        emit(.expr(.assign(.identifier(fin.targetVar), .assign, .number(Double(cont)))))
                        jumpTo(fin.finallyState)
                    } else {
                        emitPopCatchHandlers(tryCatchDepth - target.tryCatchDepth)
                        closeAsyncIterators(from: targetIdx + 1)
                        jumpTo(cont)
                    }
                }

            case .returnStmt(let expr):
                if case .awaitExpr(let inner)? = expr {
                    let awaited = lowerExpr(inner)
                    let v = emitAwaitDirect(awaited)
                    emitReturnValue(v)
                } else {
                    let val = expr.map { lowerExpr($0) } ?? .undefined
                    emitReturnValue(val)
                }

            case .throwStmt(let expr):
                let val = lowerExpr(expr)
                emit(.throwStmt(val))

            case .tryCatch(let tryBody, let catchVar, let catchBody, let finallyBody, let keepOuterScope):
                let tryHasAwait = containsAwait(stmts: tryBody)
                let catchHasAwait = catchBody.map { containsAwait(stmts: $0) } ?? false
                let finHasAwait = finallyBody.map { containsAwait(stmts: $0) } ?? false
                let tryHasJump = tryBody.contains { hasNonLocalJump($0) }
                let catchHasJump = catchBody?.contains { hasNonLocalJump($0) } ?? false
                let finHasJump = finallyBody?.contains { hasNonLocalJump($0) } ?? false
                if !tryHasAwait && !catchHasAwait && !finHasAwait && !tryHasJump && !catchHasJump && !finHasJump {
                    emit(.tryCatch(
                        tryBody: tryBody.map { rewritePureStmt($0) },
                        catchVar: catchVar,
                        catchBody: catchBody?.map { rewritePureStmt($0) },
                        finallyBody: finallyBody?.map { rewritePureStmt($0) },
                        keepOuterScope: keepOuterScope
                    ))
                    return
                }
                if let finallyBody {
                    usesCatchStack = true
                    let modeVar = freshTemp()
                    let valVar = freshTemp()
                    let targetVar = freshTemp()
                    let finThrowState = newState()
                    let finState = newState()
                    let afterState = newState()

                    emit(.expr(.call(.member(.identifier("__ch_a_cs"), "push"), [.number(Double(finThrowState))])))
                    tryCatchDepth += 1
                    let finInfo = FinallyTarget(
                        finallyState: finState,
                        modeVar: modeVar,
                        valVar: valVar,
                        targetVar: targetVar,
                        tryCatchDepth: tryCatchDepth,
                        loopDepth: loopTargets.count
                    )
                    finallyStack.append(finInfo)

                    if let catchBody {
                        let catchState = newState()
                        emit(.expr(.call(.member(.identifier("__ch_a_cs"), "push"), [.number(Double(catchState))])))
                        tryCatchDepth += 1
                        for s in tryBody { lowerStmt(s) }
                        tryCatchDepth -= 1
                        emit(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
                        emit(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
                        emit(.expr(.assign(.identifier(modeVar), .assign, .number(0))))
                        jumpTo(finState)

                        currentState = catchState
                        if let catchVar {
                            addHoistedVar(catchVar)
                            emit(.expr(.assign(.identifier(catchVar), .assign, .identifier("$ch_a_ev"))))
                        }
                        for s in catchBody { lowerStmt(s) }
                        emit(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
                        emit(.expr(.assign(.identifier(modeVar), .assign, .number(0))))
                        jumpTo(finState)
                    } else {
                        for s in tryBody { lowerStmt(s) }
                        emit(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
                        emit(.expr(.assign(.identifier(modeVar), .assign, .number(0))))
                        jumpTo(finState)
                    }

                    finallyStack.removeLast()
                    tryCatchDepth -= 1

                    currentState = finThrowState
                    emit(.expr(.assign(.identifier(modeVar), .assign, .number(2))))
                    emit(.expr(.assign(.identifier(valVar), .assign, .identifier("$ch_a_ev"))))
                    jumpTo(finState)

                    currentState = finState
                    for s in finallyBody { lowerStmt(s) }
                    // Re-dispatch pending completion if finally completed normally
                    let retState = newState()
                    let jmpState = newState()
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier(modeVar), .number(2)),
                        thenBranch: .throwStmt(.identifier(valVar)),
                        elseBranch: nil
                    ))
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier(modeVar), .number(1)),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(retState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                    emit(.ifStmt(
                        cond: .binary(.strictEq, .identifier(modeVar), .number(3)),
                        thenBranch: .block([
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(jmpState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                    jumpTo(afterState)

                    currentState = retState
                    emitReturnValue(.identifier(valVar))

                    currentState = jmpState
                    if let outerFin = finallyStack.last {
                        var propStmts: [Stmt] = []
                        let popCount = tryCatchDepth - (outerFin.tryCatchDepth - 1)
                        if popCount > 0 {
                            for _ in 0..<popCount {
                                propStmts.append(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
                            }
                        }
                        propStmts.append(.expr(.assign(.identifier(outerFin.modeVar), .assign, .number(3))))
                        propStmts.append(.expr(.assign(.identifier(outerFin.valVar), .assign, .identifier(valVar))))
                        propStmts.append(.expr(.assign(.identifier(outerFin.targetVar), .assign, .identifier(targetVar))))
                        propStmts.append(.expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(outerFin.finallyState)))))
                        propStmts.append(.breakStmt(nil))
                        emit(.ifStmt(
                            cond: .binary(.lt, .identifier(valVar), .number(Double(outerFin.loopDepth))),
                            thenBranch: .block(propStmts),
                            elseBranch: nil
                        ))
                    }
                    emit(.expr(.assign(.identifier("$ch_a_st"), .assign, .identifier(targetVar))))
                    emit(.breakStmt(nil))

                    currentState = afterState
                } else if let catchBody {
                    usesCatchStack = true
                    let catchState = newState()
                    let afterState = newState()
                    emit(.expr(.call(.member(.identifier("__ch_a_cs"), "push"), [.number(Double(catchState))])))
                    tryCatchDepth += 1
                    for s in tryBody { lowerStmt(s) }
                    tryCatchDepth -= 1
                    emit(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
                    jumpTo(afterState)

                    currentState = catchState
                    if let catchVar {
                        addHoistedVar(catchVar)
                        emit(.expr(.assign(.identifier(catchVar), .assign, .identifier("$ch_a_ev"))))
                    }
                    for s in catchBody { lowerStmt(s) }
                    jumpTo(afterState)

                    currentState = afterState
                } else {
                    for s in tryBody { lowerStmt(s) }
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

            case .funcDecl(let name, let params, let fl, let rp, let body, let isNonCtor, let hasNonSimple, let genKind, let hints):
                let fnDisplayName = name.hasPrefix("__ch_def") ? "default" : name
                addHoistedVar(name)
                emit(.expr(.assign(
                    .identifier(name),
                    .assign,
                    .functionExpr(name: fnDisplayName, params: params, formalLength: fl, restParam: rp, body: body, isArrow: false, isNonConstructor: isNonCtor, hasNonSimpleParams: hasNonSimple, generatorKind: genKind, typeHints: hints)
                )))

            case .classDecl(let name, let sc, let ctor, let methods, let fields, let sb):
                addHoistedVar(name)
                let loweredCls = lowerClassExpr(name: name, superClass: sc, constructor: ctor, methods: methods, fields: fields, staticBlocks: sb)
                emit(.expr(.assign(.identifier(name), .assign, loweredCls)))
            }
        }

        private mutating func lowerClassExpr(
            name: String?,
            superClass: Expr?,
            constructor: ClassMethod?,
            methods: [ClassMethod],
            fields: [ClassField],
            staticBlocks: [[Stmt]]
        ) -> Expr {
            let laterKeysHaveAwait = methods.contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false })
                || fields.contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false })
            let loweredSc: Expr?
            if let sc = superClass {
                let scVal = lowerExpr(sc)
                if laterKeysHaveAwait {
                    let t = freshTemp()
                    emit(.expr(.assign(.identifier(t), .assign, scVal)))
                    loweredSc = .identifier(t)
                } else {
                    loweredSc = scVal
                }
            } else {
                loweredSc = nil
            }
            var loweredMethods: [ClassMethod] = []
            loweredMethods.reserveCapacity(methods.count)
            for (idx, m) in methods.enumerated() {
                if let ke = m.keyExpr {
                    let kVal = lowerExpr(ke)
                    let remHasAwait = methods[(idx + 1)...].contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false })
                        || fields.contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false })
                    let savedKey: Expr
                    if remHasAwait {
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, kVal)))
                        savedKey = .identifier(t)
                    } else {
                        savedKey = kVal
                    }
                    loweredMethods.append(ClassMethod(
                        name: m.name, keyExpr: savedKey, isPrivate: m.isPrivate, kind: m.kind,
                        params: m.params, formalLength: m.formalLength, restParam: m.restParam,
                        body: m.body, isStatic: m.isStatic, hasNonSimpleParams: m.hasNonSimpleParams, generatorKind: m.generatorKind
                    ))
                } else {
                    loweredMethods.append(m)
                }
            }
            var loweredFields: [ClassField] = []
            loweredFields.reserveCapacity(fields.count)
            for (idx, f) in fields.enumerated() {
                if let ke = f.keyExpr {
                    let kVal = lowerExpr(ke)
                    let remHasAwait = fields[(idx + 1)...].contains(where: { $0.keyExpr.map { containsAwait(expr: $0) } ?? false })
                    let savedKey: Expr
                    if remHasAwait {
                        let t = freshTemp()
                        emit(.expr(.assign(.identifier(t), .assign, kVal)))
                        savedKey = .identifier(t)
                    } else {
                        savedKey = kVal
                    }
                    loweredFields.append(ClassField(name: f.name, keyExpr: savedKey, isPrivate: f.isPrivate, isStatic: f.isStatic, initExpr: f.initExpr, staticBlockIndex: f.staticBlockIndex))
                } else {
                    loweredFields.append(f)
                }
            }
            return .classExpr(name: name, superClass: loweredSc, constructor: constructor, methods: loweredMethods, fields: loweredFields, staticBlocks: staticBlocks)
        }

        private mutating func emitPopCatchHandlers(_ count: Int) {
            guard count > 0 else { return }
            usesCatchStack = true
            for _ in 0..<count {
                emit(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
            }
        }

        private mutating func emitAwaitDirect(_ awaited: Expr) -> Expr {
            let resumeState = newState()
            emit(.expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(resumeState)))))
            emit(.expr(.call(
                .identifier("__ch_await_then"),
                [awaited, .identifier("$ch_a_step")]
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
            return .identifier("$ch_a_v")
        }

        private mutating func emitAwaitValue(_ awaited: Expr) -> Expr {
            let v = emitAwaitDirect(awaited)
            let tmp = freshTemp()
            emit(.expr(.assign(.identifier(tmp), .assign, v)))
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
            emit(.expr(.call(.member(.identifier("__ch_a_cs"), "push"), [.number(Double(swallowState))])))
            emit(.expr(.assign(.identifier(retFn), .assign, .call(.identifier("__ch_async_get_method"), [.identifier(iterVar), .string("return")]))))
            emit(.ifStmt(
                cond: .binary(.strictEq, .identifier(retFn), .undefined),
                thenBranch: .block([
                    .expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])),
                    .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(afterCloseState)))),
                    .breakStmt(nil),
                ]),
                elseBranch: nil
            ))
            emit(.expr(.assign(.identifier(retRaw), .assign, .call(.identifier("__ch_async_call_method"), [.identifier(iterVar), .identifier(retFn)]))))
            _ = emitAwaitValue(.identifier(retRaw))
            emit(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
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
                emit(.expr(.call(.member(.identifier("__ch_a_cs"), "push"), [.number(Double(bodyCatchState))])))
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
                emit(.expr(.call(.member(.identifier("__ch_a_cs"), "pop"), [])))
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
                let anyArgHasAwait = args.contains(where: { containsAwait(expr: $0) })
                if anyArgHasAwait {
                    if case .member(let obj, let prop) = callee {
                        let oVal = lowerExpr(obj)
                        let oTmp = freshTemp()
                        emit(.expr(.assign(.identifier(oTmp), .assign, oVal)))
                        let fTmp = freshTemp()
                        emit(.expr(.assign(.identifier(fTmp), .assign, .member(.identifier(oTmp), prop))))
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
                        return .call(.identifier("__ch_async_call_method"), [.identifier(oTmp), .identifier(fTmp)] + loweredArgs)
                    } else if case .index(let obj, let idxExpr) = callee {
                        let oVal = lowerExpr(obj)
                        let oTmp = freshTemp()
                        emit(.expr(.assign(.identifier(oTmp), .assign, oVal)))
                        let kVal = lowerExpr(idxExpr)
                        let fTmp = freshTemp()
                        emit(.expr(.assign(.identifier(fTmp), .assign, .index(.identifier(oTmp), kVal))))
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
                        return .call(.identifier("__ch_async_call_method"), [.identifier(oTmp), .identifier(fTmp)] + loweredArgs)
                    }
                }
                let cVal = lowerExpr(callee)
                let cSaved: Expr
                if anyArgHasAwait {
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

            case .dynamicImport(let spec, let opt, let phase):
                let sVal = lowerExpr(spec)
                if let opt {
                    let sSaved: Expr
                    if containsAwait(expr: opt) {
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
                    case .setProto(let v): return .setProto(lowerExpr(v))
                    case .computedProp(let k, let v): return .computedProp(lowerExpr(k), lowerExpr(v))
                    case .spread(let e): return .spread(lowerExpr(e))
                    case .getter(let k, let fn): return .getter(lowerExpr(k), fn)
                    case .setter(let k, let fn): return .setter(lowerExpr(k), fn)
                    }
                })

            case .member(let obj, let prop):
                return .member(lowerExpr(obj), prop)

            case .privateMember(let obj, let prop):
                return .privateMember(lowerExpr(obj), prop)

            case .privateIn(let pName, let rhs):
                return .privateIn(pName, lowerExpr(rhs))

            case .index(let obj, let idx):
                let oVal = lowerExpr(obj)
                let iVal = lowerExpr(idx)
                return .index(oVal, iVal)

            case .spread(let e):
                return .spread(lowerExpr(e))

            case .sequence(let exprs):
                return .sequence(exprs.map { lowerExpr($0) })

            case .classExpr(let name, let sc, let ctor, let methods, let fields, let sb):
                return lowerClassExpr(name: name, superClass: sc, constructor: ctor, methods: methods, fields: fields, staticBlocks: sb)

            case .optionalChain(let base, let ops):
                return lowerOptionalChain(base: base, ops: ops)

            default:
                return rewriteThis(expr)
            }
        }

        /// Lowers `base?.op...` when the base or an op contains `await`. When only the base
        /// awaits, the chain stays one expression over the awaited value. Otherwise each link
        /// gets its own temp, and a nullish `?.` link jumps to the join state with `undefined`.
        private mutating func lowerOptionalChain(base: Expr, ops: [OptionalOp]) -> Expr {
            let opsAwait = ops.contains { op in
                switch op {
                case .member, .privateMember: return false
                case .index(let e, _): return containsAwait(expr: e)
                case .call(let args, _): return args.contains { containsAwait(expr: $0) }
                }
            }
            if !opsAwait {
                return rewriteThis(.optionalChain(base: lowerExpr(base), ops: ops))
            }
            let resTmp = freshTemp()
            let joinState = newState()
            var cur = freshTemp()
            // A member base keeps its object as the receiver, so `o.f?.(await x)` calls f with this = o.
            var receiver: String? = nil
            switch base {
            case .member(let o, let name):
                let oTmp = freshTemp()
                emit(.expr(.assign(.identifier(oTmp), .assign, lowerExpr(o))))
                emit(.expr(.assign(.identifier(cur), .assign, .member(.identifier(oTmp), name))))
                receiver = oTmp
            case .privateMember(let o, let name):
                let oTmp = freshTemp()
                emit(.expr(.assign(.identifier(oTmp), .assign, lowerExpr(o))))
                emit(.expr(.assign(.identifier(cur), .assign, .privateMember(.identifier(oTmp), name))))
                receiver = oTmp
            case .index(let o, let k):
                let oTmp = freshTemp()
                emit(.expr(.assign(.identifier(oTmp), .assign, lowerExpr(o))))
                let key = lowerExpr(k)
                emit(.expr(.assign(.identifier(cur), .assign, .index(.identifier(oTmp), key))))
                receiver = oTmp
            default:
                emit(.expr(.assign(.identifier(cur), .assign, lowerExpr(base))))
            }
            for op in ops {
                let isOptional: Bool
                switch op {
                case .member(_, let o), .privateMember(_, let o), .index(_, let o), .call(_, let o): isOptional = o
                }
                if isOptional {
                    let contState = newState()
                    emit(.ifStmt(
                        cond: .binary(.eq, .identifier(cur), .null),
                        thenBranch: .block([
                            .expr(.assign(.identifier(resTmp), .assign, .undefined)),
                            .expr(.assign(.identifier("$ch_a_st"), .assign, .number(Double(joinState)))),
                            .breakStmt(nil),
                        ]),
                        elseBranch: nil
                    ))
                    jumpTo(contState)
                    currentState = contState
                }
                let next = freshTemp()
                switch op {
                case .member(let name, _):
                    emit(.expr(.assign(.identifier(next), .assign, .member(.identifier(cur), name))))
                    receiver = cur
                case .privateMember(let name, _):
                    emit(.expr(.assign(.identifier(next), .assign, .privateMember(.identifier(cur), name))))
                    receiver = cur
                case .index(let e, _):
                    let key = lowerExpr(e)
                    emit(.expr(.assign(.identifier(next), .assign, .index(.identifier(cur), key))))
                    receiver = cur
                case .call(let args, _):
                    var loweredArgs: [Expr] = []
                    for (idx, arg) in args.enumerated() {
                        let aVal = lowerExpr(arg)
                        if args[(idx + 1)...].contains(where: { containsAwait(expr: $0) }) {
                            let t = freshTemp()
                            emit(.expr(.assign(.identifier(t), .assign, aVal)))
                            loweredArgs.append(.identifier(t))
                        } else {
                            loweredArgs.append(aVal)
                        }
                    }
                    let callExpr: Expr = receiver.map {
                        .call(.identifier("__ch_async_call_method"), [.identifier($0), .identifier(cur)] + loweredArgs)
                    } ?? .call(.identifier(cur), loweredArgs)
                    emit(.expr(.assign(.identifier(next), .assign, callExpr)))
                    receiver = nil
                }
                cur = next
            }
            emit(.expr(.assign(.identifier(resTmp), .assign, .identifier(cur))))
            jumpTo(joinState)
            currentState = joinState
            return .identifier(resTmp)
        }

        // MARK: - Pure statement/this rewriters

        private func hasNonLocalJump(_ stmt: Stmt) -> Bool {
            switch stmt {
            case .returnStmt, .breakStmt, .continueStmt:
                return true
            case .seq(let ss), .block(let ss):
                return ss.contains { hasNonLocalJump($0) }
            case .labeled(_, let b), .whileStmt(_, let b), .doWhileStmt(let b, _),
                 .forStmt(_, _, _, let b), .forInStmt(_, _, _, _, let b),
                 .forOfStmt(_, _, _, _, let b), .forAwaitOfStmt(_, _, _, _, let b),
                 .withStmt(_, let b):
                return hasNonLocalJump(b)
            case .ifStmt(_, let t, let e):
                return hasNonLocalJump(t) || (e.map { hasNonLocalJump($0) } ?? false)
            case .switchStmt(_, let cases):
                return cases.contains { c in c.body.contains { hasNonLocalJump($0) } }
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
            case .labeled(let lbl, let b):
                return .labeled(label: lbl, body: rewritePureStmt(b))
            case .ifStmt(let c, let t, let e):
                return .ifStmt(cond: rewriteThis(c), thenBranch: rewritePureStmt(t), elseBranch: e.map { rewritePureStmt($0) })
            case .whileStmt(let c, let b):
                return .whileStmt(cond: rewriteThis(c), body: rewritePureStmt(b))
            case .doWhileStmt(let b, let c):
                return .doWhileStmt(body: rewritePureStmt(b), cond: rewriteThis(c))
            case .forStmt(let i, let c, let u, let b):
                return .forStmt(initStmt: i.map { rewritePureStmt($0) }, cond: c.map { rewriteThis($0) }, update: u.map { rewriteThis($0) }, body: rewritePureStmt(b))
            case .forInStmt(let isD, let dk, let t, let it, let b):
                if isD, case .identifier(let n) = t { addHoistedVar(n) }
                return .forInStmt(isDecl: isD, declKind: dk, target: rewriteThis(t), iterable: rewriteThis(it), body: rewritePureStmt(b))
            case .forOfStmt(let isD, let dk, let t, let it, let b):
                if isD, case .identifier(let n) = t { addHoistedVar(n) }
                return .forOfStmt(isDecl: isD, declKind: dk, target: rewriteThis(t), iterable: rewriteThis(it), body: rewritePureStmt(b))
            case .switchStmt(let d, let cases):
                return .switchStmt(
                    discriminant: rewriteThis(d),
                    cases: cases.map { SwitchCase(test: $0.test.map { rewriteThis($0) }, body: $0.body.map { rewritePureStmt($0) }) }
                )
            case .withStmt(let obj, let b):
                return .withStmt(object: rewriteThis(obj), body: rewritePureStmt(b))
            case .funcDecl(let name, let params, let fl, let rp, let body, let isNC, let nonS, let genK, let hints):
                let fnDisplayName = name.hasPrefix("__ch_def") ? "default" : name
                addHoistedVar(name)
                return .expr(.assign(
                    .identifier(name),
                    .assign,
                    .functionExpr(name: fnDisplayName, params: params, formalLength: fl, restParam: rp, body: body, isArrow: false, isNonConstructor: isNC, hasNonSimpleParams: nonS, generatorKind: genK, typeHints: hints)
                ))
            case .classDecl(let name, let sc, let ctor, let methods, let fields, let sb):
                addHoistedVar(name)
                return .expr(.assign(
                    .identifier(name),
                    .assign,
                    rewriteThis(.classExpr(name: name, superClass: sc, constructor: ctor, methods: methods, fields: fields, staticBlocks: sb))
                ))
            case .returnStmt(let e):
                return .block([
                    .expr(.call(.identifier("__ch_async_resolve"), [.identifier("__ch_a_p"), e.map { rewriteThis($0) } ?? .undefined])),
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
            case .this: return .identifier("__ch_a_this")
            case .functionExpr, .classExpr: return expr
            case .array(let es): return .array(es.map { rewriteThis($0) })
            case .object(let ps): return .object(ps.map { ($0.0, rewriteThis($0.1)) })
            case .objectRich(let items):
                return .objectRich(items.map { item in
                    switch item {
                    case .staticProp(let k, let v): return .staticProp(k, rewriteThis(v))
                    case .setProto(let v): return .setProto(rewriteThis(v))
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
            case .dynamicImport(let spec, let opt, let phase):
                return .dynamicImport(specifier: rewriteThis(spec), options: opt.map { rewriteThis($0) }, phase: phase)
            case .newExpr(let c, let args): return .newExpr(rewriteThis(c), args.map { rewriteThis($0) })
            case .superCall(let args): return .superCall(args.map { rewriteThis($0) })
            case .superIndex(let e): return .superIndex(rewriteThis(e))
            default: return expr
            }
        }
    }
}
