import Foundation

/// Scalar replacement of object literals that never escape (the same transform as `hermesc -O`).
///
/// A `const` or `let` declaration of an object literal with only static `key: value` properties,
/// whose binding is used only as `o.key` reads and assignments later in the same statement list,
/// becomes one fresh `let` binding per property. Each `o.key` becomes a reference to that binding,
/// so the object is never created:
///
///     const o = { a: i & 1, b: 1 };      let __ch_sr0.a = i & 1; let __ch_sr0.b = 1;
///     s += o.a + o.b;               ->   s += __ch_sr0.a + __ch_sr0.b;
///
/// The program gives the same results because nothing can observe the object:
///   - the binding is declared once in the function, it is not a parameter, no nested function or
///     class mentions its name, and the function has no `with` (the caller also excludes direct
///     eval, and top-level code, where bindings are global);
///   - the initializer does not mention the name, and every use comes after the declaration in
///     the same statement list, so no use can reach the binding before it is initialized or see
///     another binding of the same name;
///   - every use reads or assigns an own data property that the literal created: there is no
///     method call (`o.key()` passes `o` as `this`), no `delete`, no optional chain on `o.key`,
///     and no other key;
///   - no property value is a function or class expression (their `name` comes from the key).
///
/// Fresh names start with `__ch_sr` and contain a `.`, so source code cannot refer to them. The
/// compiler declares `__ch_` lexical names where they are initialized, with no TDZ slot.
extension JSCompiler {
    static func scalarReplaceObjectLiterals(in body: [Stmt], params: [String], restParam: String?) -> [Stmt] {
        guard ScalarReplacementPass.hasObjectLiteralDeclaration(body) else { return body }
        var pass = ScalarReplacementPass()
        for p in params { pass.declCount[p, default: 0] += 1 }
        if let restParam { pass.declCount[restParam, default: 0] += 1 }
        for s in body { pass.collect(s) }
        if pass.hasWith { return body }
        let out = pass.processList(body)
        return pass.replaced ? out : body
    }
}

private struct ScalarReplacementPass {
    static let maxProps = 8
    static let maxBindings = 24

    /// Declarations of each name in the function (not counting nested functions and classes).
    var declCount: [String: Int] = [:]
    /// Every name that appears anywhere inside a nested function or class.
    var nestedNames: Set<String> = []
    /// Names with a use in the function that is not `name.key` (see `fieldAccessKeys`).
    var escapingNames: Set<String> = []
    var hasWith = false
    var budget = maxBindings
    var nextId = 0
    var replaced = false

    // MARK: - Function-wide facts

    static func hasObjectLiteralDeclaration(_ body: [Stmt]) -> Bool {
        var found = false
        for s in body where !found {
            srVisitStmt(s, intoFunctions: false, onExpr: { _ in false }, onStmt: { st in
                if case .varDecl(let kind, _, let initExpr?) = st, kind == .constKind || kind == .letKind {
                    switch initExpr {
                    case .object, .objectRich: found = true
                    default: break
                    }
                }
                return !found
            })
        }
        return found
    }

    mutating func collect(_ s: Stmt) {
        srVisitStmt(s, intoFunctions: false, onExpr: { e in
            switch e {
            case .functionExpr, .classExpr:
                srDeepNames(e, into: &nestedNames)
                return false
            case .member(.identifier, _):
                return false
            case .identifier(let name),
                 .call(.member(.identifier(let name), _), _),
                 .unary(.deleteOp, .member(.identifier(let name), _)),
                 .optionalChain(.member(.identifier(let name), _), _):
                escapingNames.insert(name)
                return true
            default:
                return true
            }
        }, onStmt: { st in
            switch st {
            case .varDecl(_, let name, _):
                declCount[name, default: 0] += 1
            case .funcDecl(let name, _, _, _, _, _, _, _, _, _):
                declCount[name, default: 0] += 1
                srDeepNamesStmt(st, into: &nestedNames)
                return false
            case .classDecl(let name, _, _, _, _, _, _):
                declCount[name, default: 0] += 1
                srDeepNamesStmt(st, into: &nestedNames)
                return false
            case .tryCatch(_, let catchVar, _, _, _):
                if let catchVar { declCount[catchVar, default: 0] += 1 }
            case .forInStmt(true, _, .identifier(let name), _, _),
                 .forOfStmt(true, _, .identifier(let name), _, _),
                 .forAwaitOfStmt(true, _, .identifier(let name), _, _):
                declCount[name, default: 0] += 1
            case .withStmt:
                hasWith = true
            default:
                break
            }
            return true
        })
    }

    // MARK: - Statement lists

    /// Replaces candidates declared directly in `list`, then processes nested blocks.
    mutating func processList(_ list: [Stmt]) -> [Stmt] {
        var stmts: [Stmt] = []
        stmts.reserveCapacity(list.count)
        for s in list {
            // `let a = ..., b = ...` is a .seq of declarations in the same scope. A .seq with a
            // synthetic name (such as the __ch_param_body_split marker) stays as it is.
            if case .seq(let sub) = s, sub.allSatisfy({
                if case .varDecl(_, let n, _) = $0 { return !n.hasPrefix("__ch_") && !n.hasPrefix("$ch_") }
                return false
            }) {
                stmts.append(contentsOf: sub)
            } else {
                stmts.append(s)
            }
        }
        var i = 0
        // The names in `stmts[..<earlierCount]`.
        var earlierNames: Set<String> = []
        var earlierCount = 0
        func isMentionedEarlier(_ name: String) -> Bool {
            while earlierCount < i {
                srDeepNamesStmt(stmts[earlierCount], into: &earlierNames)
                earlierCount += 1
            }
            return earlierNames.contains(name)
        }
        while i < stmts.count {
            if case .varDecl(let kind, let name, let initExpr?) = stmts[i],
               kind == .constKind || kind == .letKind,
               let entries = Self.staticEntries(initExpr),
               entries.count <= budget,
               isCandidateName(name),
               !isMentionedEarlier(name),
               !entries.contains(where: { srMentions(name, inExpr: $0.1) }),
               let usedKeys = Self.fieldAccessKeys(name, keys: Set(entries.map { $0.0 }), in: stmts[(i + 1)...]) {
                let id = nextId
                nextId += 1
                budget -= entries.count
                var fresh: [String: String] = [:]
                var decls: [Stmt] = []
                for (k, v) in entries {
                    // A property that is never used needs no binding when its value is a literal
                    // (evaluating it has no effect); any other value is still evaluated, in order.
                    if !usedKeys.contains(k) && Self.isLiteral(v) { continue }
                    let freshName = "__ch_sr\(id).\(k)"
                    fresh[k] = freshName
                    decls.append(.varDecl(kind: .letKind, name: freshName, initExpr: v))
                }
                let tail = stmts[(i + 1)...].map { st in
                    srMapStmt(st) { e in
                        if case .member(.identifier(let n), let k) = e, n == name, let f = fresh[k] {
                            return .identifier(f)
                        }
                        return nil
                    }
                }
                stmts = Array(stmts[..<i]) + decls + tail
                i += decls.count
                replaced = true
                continue
            }
            i += 1
        }
        return stmts.map { processNested($0) }
    }

    /// Processes the statement lists nested in `s` that are blocks of their own. Lists that share
    /// a scope with other code (switch cases, try / catch / finally bodies) are only searched for
    /// nested blocks. Functions and classes get their own pass when they are compiled.
    mutating func processNested(_ s: Stmt) -> Stmt {
        switch s {
        case .block(let list):
            return .block(processList(list))
        case .seq(let list):
            return .seq(list.map { processNested($0) })
        case .labeled(let label, let body):
            return .labeled(label: label, body: processNested(body))
        case .ifStmt(let c, let t, let e):
            return .ifStmt(cond: c, thenBranch: processNested(t), elseBranch: e.map { processNested($0) })
        case .whileStmt(let c, let b):
            return .whileStmt(cond: c, body: processNested(b))
        case .doWhileStmt(let b, let c):
            return .doWhileStmt(body: processNested(b), cond: c)
        case .forStmt(let i, let c, let u, let b):
            return .forStmt(initStmt: i, cond: c, update: u, body: processNested(b))
        case .forInStmt(let d, let k, let t, let it, let b):
            return .forInStmt(isDecl: d, declKind: k, target: t, iterable: it, body: processNested(b))
        case .forOfStmt(let d, let k, let t, let it, let b):
            return .forOfStmt(isDecl: d, declKind: k, target: t, iterable: it, body: processNested(b))
        case .forAwaitOfStmt(let d, let k, let t, let it, let b):
            return .forAwaitOfStmt(isDecl: d, declKind: k, target: t, iterable: it, body: processNested(b))
        case .switchStmt(let d, let cases):
            return .switchStmt(discriminant: d, cases: cases.map { SwitchCase(test: $0.test, body: $0.body.map { processNested($0) }) })
        case .tryCatch(let tb, let cv, let cb, let fb, let keep):
            return .tryCatch(tryBody: tb.map { processNested($0) }, catchVar: cv, catchBody: cb.map { $0.map { processNested($0) } },
                             finallyBody: fb.map { $0.map { processNested($0) } }, keepOuterScope: keep)
        default:
            return s
        }
    }

    // MARK: - Checks

    func isCandidateName(_ name: String) -> Bool {
        return declCount[name] == 1 && !nestedNames.contains(name) && !escapingNames.contains(name) && !name.hasPrefix("__ch_") &&
            !name.hasPrefix("$ch_") && name != "arguments" && name != "eval"
    }

    /// The literal's properties, when every one is a plain `key: value` with a unique key and a
    /// value that is not a function or class expression.
    static func staticEntries(_ e: Expr) -> [(String, Expr)]? {
        var entries: [(String, Expr)] = []
        switch e {
        case .object(let kvs):
            entries = kvs
        case .objectRich(let items):
            for item in items {
                guard case .staticProp(let k, let v) = item else { return nil }
                entries.append((k, v))
            }
        default:
            return nil
        }
        guard entries.count <= maxProps else { return nil }
        var keys: Set<String> = []
        for (k, v) in entries {
            guard k != "__proto__", keys.insert(k).inserted else { return nil }
            switch v {
            case .functionExpr, .classExpr: return nil
            default: break
            }
        }
        return entries
    }

    static func isLiteral(_ e: Expr) -> Bool {
        switch e {
        case .number, .string, .bool, .null, .undefined: return true
        default: return false
        }
    }

    /// The keys used, when every use of `name` in `stmts` is a read or an assignment of `name.key`
    /// with a key in `keys`, and none of them passes the object on (method call, delete, optional
    /// chain). Otherwise nil.
    static func fieldAccessKeys(_ name: String, keys: Set<String>, in stmts: ArraySlice<Stmt>) -> Set<String>? {
        var ok = true
        var used: Set<String> = []
        for s in stmts {
            srVisitStmt(s, intoFunctions: false, onExpr: { e in
                guard ok else { return false }
                switch e {
                case .identifier(let n) where n == name:
                    ok = false
                    return false
                case .member(.identifier(let n), let k) where n == name:
                    if keys.contains(k) { used.insert(k) } else { ok = false }
                    return false
                case .call(.member(.identifier(let n), _), _) where n == name,
                     .unary(.deleteOp, .member(.identifier(let n), _)) where n == name,
                     .optionalChain(.member(.identifier(let n), _), _) where n == name:
                    ok = false
                    return false
                case .functionExpr, .classExpr:
                    return false // nestedNames already excludes any mention
                default:
                    return true
                }
            }, onStmt: { st in
                guard ok else { return false }
                switch st {
                case .funcDecl, .classDecl:
                    return false // nestedNames already excludes any mention
                default:
                    return true
                }
            })
            if !ok { return nil }
        }
        return ok ? used : nil
    }
}

// MARK: - Generic AST helpers

/// True when `name` appears as an identifier in `e` (nested functions and classes included).
private func srMentions(_ name: String, inExpr e: Expr) -> Bool {
    var names: Set<String> = []
    srDeepNames(e, into: &names)
    return names.contains(name)
}

/// Adds every identifier and declared name in `e`, including those of nested functions and classes.
func srDeepNames(_ e: Expr, into names: inout Set<String>) {
    srVisitExpr(e, intoFunctions: true, onExpr: { srAddNames($0, into: &names); return true },
                onStmt: { srAddDeclaredNames($0, into: &names); return true })
}

func srDeepNamesStmt(_ s: Stmt, into names: inout Set<String>) {
    srVisitStmt(s, intoFunctions: true, onExpr: { srAddNames($0, into: &names); return true },
                onStmt: { srAddDeclaredNames($0, into: &names); return true })
}

private func srAddNames(_ e: Expr, into names: inout Set<String>) {
    switch e {
    case .identifier(let n):
        names.insert(n)
    case .functionExpr(let name, let params, _, let rest, _, _, _, _, _, _, _, _, _):
        if let name { names.insert(name) }
        for p in params { names.insert(p) }
        if let rest { names.insert(rest) }
    case .classExpr(let name, _, let ctor, let methods, _, _, _):
        if let name { names.insert(name) }
        for m in (ctor.map { [$0] } ?? []) + methods {
            for p in m.params { names.insert(p) }
            if let r = m.restParam { names.insert(r) }
        }
    default:
        break
    }
}

private func srAddDeclaredNames(_ st: Stmt, into acc: inout Set<String>) {
    switch st {
    case .varDecl(_, let name, _):
        acc.insert(name)
    case .funcDecl(let name, let params, _, let rest, _, _, _, _, _, _):
        acc.insert(name)
        for p in params { acc.insert(p) }
        if let rest { acc.insert(rest) }
    case .classDecl(let name, _, let ctor, let methods, _, _, _):
        acc.insert(name)
        for m in (ctor.map { [$0] } ?? []) + methods {
            for p in m.params { acc.insert(p) }
            if let r = m.restParam { acc.insert(r) }
        }
    case .tryCatch(_, let catchVar?, _, _, _):
        acc.insert(catchVar)
    default:
        break
    }
}

/// Visits `e` and its subexpressions and statements in source order. A callback returns false to
/// skip the children of that node. Function and class bodies (and class heritage, keys, and
/// fields) are visited only when `intoFunctions` is true.
func srVisitExpr(_ e: Expr, intoFunctions: Bool, onExpr: (Expr) -> Bool, onStmt: (Stmt) -> Bool) {
    guard onExpr(e) else { return }
    func v(_ x: Expr) { srVisitExpr(x, intoFunctions: intoFunctions, onExpr: onExpr, onStmt: onStmt) }
    func vs(_ s: Stmt) { srVisitStmt(s, intoFunctions: intoFunctions, onExpr: onExpr, onStmt: onStmt) }
    switch e {
    case .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta,
         .identifier, .superMember:
        break
    case .array(let xs), .sequence(let xs), .superCall(let xs):
        xs.forEach(v)
    case .object(let kvs):
        kvs.forEach { v($0.1) }
    case .objectRich(let items):
        for item in items {
            switch item {
            case .staticProp(_, let x), .setProto(let x), .spread(let x): v(x)
            case .computedProp(let k, let x), .getter(let k, let x), .setter(let k, let x): v(k); v(x)
            }
        }
    case .spread(let x), .unary(_, let x), .awaitExpr(let x), .superIndex(let x), .member(let x, _),
         .privateMember(let x, _), .privateIn(_, let x), .update(_, _, let x):
        v(x)
    case .yieldExpr(let x, _):
        if let x { v(x) }
    case .binary(_, let l, let r), .index(let l, let r), .assign(let l, _, let r):
        v(l); v(r)
    case .ternary(let c, let t, let f):
        v(c); v(t); v(f)
    case .optionalChain(let base, let ops):
        v(base)
        for op in ops {
            switch op {
            case .member, .privateMember: break
            case .index(let x, _): v(x)
            case .call(let args, _): args.forEach(v)
            }
        }
    case .call(let c, let args), .newExpr(let c, let args):
        v(c); args.forEach(v)
    case .dynamicImport(let spec, let opts, _):
        v(spec); if let opts { v(opts) }
    case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
        if intoFunctions { body.forEach(vs) }
    case .classExpr(_, let sup, let ctor, let methods, let fields, let blocks, _):
        if intoFunctions { srVisitClass(sup, ctor, methods, fields, blocks, v, vs) }
    }
}

private func srVisitClass(_ sup: Expr?, _ ctor: ClassMethod?, _ methods: [ClassMethod], _ fields: [ClassField],
                          _ blocks: [[Stmt]], _ v: (Expr) -> Void, _ vs: (Stmt) -> Void) {
    if let sup { v(sup) }
    for m in (ctor.map { [$0] } ?? []) + methods {
        if let k = m.keyExpr { v(k) }
        m.body.forEach(vs)
    }
    for f in fields {
        if let k = f.keyExpr { v(k) }
        if let i = f.initExpr { v(i) }
    }
    for b in blocks { b.forEach(vs) }
}

func srVisitStmt(_ s: Stmt, intoFunctions: Bool, onExpr: (Expr) -> Bool, onStmt: (Stmt) -> Bool) {
    guard onStmt(s) else { return }
    func v(_ x: Expr) { srVisitExpr(x, intoFunctions: intoFunctions, onExpr: onExpr, onStmt: onStmt) }
    func vs(_ x: Stmt) { srVisitStmt(x, intoFunctions: intoFunctions, onExpr: onExpr, onStmt: onStmt) }
    switch s {
    case .expr(let e), .throwStmt(let e):
        v(e)
    case .varDecl(_, _, let e), .returnStmt(let e):
        if let e { v(e) }
    case .seq(let list), .block(let list):
        list.forEach(vs)
    case .labeled(_, let body):
        vs(body)
    case .ifStmt(let c, let t, let e):
        v(c); vs(t); if let e { vs(e) }
    case .whileStmt(let c, let b):
        v(c); vs(b)
    case .doWhileStmt(let b, let c):
        vs(b); v(c)
    case .switchStmt(let d, let cases):
        v(d)
        for c in cases {
            if let t = c.test { v(t) }
            c.body.forEach(vs)
        }
    case .forStmt(let i, let c, let u, let b):
        if let i { vs(i) }
        if let c { v(c) }
        if let u { v(u) }
        vs(b)
    case .forInStmt(_, _, let t, let it, let b), .forOfStmt(_, _, let t, let it, let b),
         .forAwaitOfStmt(_, _, let t, let it, let b):
        v(t); v(it); vs(b)
    case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody:
        break
    case .tryCatch(let tb, _, let cb, let fb, _):
        tb.forEach(vs)
        cb?.forEach(vs)
        fb?.forEach(vs)
    case .withStmt(let o, let b):
        v(o); vs(b)
    case .funcDecl(_, _, _, _, let body, _, _, _, _, _):
        if intoFunctions { body.forEach(vs) }
    case .classDecl(_, let sup, let ctor, let methods, let fields, let blocks, _):
        if intoFunctions { srVisitClass(sup, ctor, methods, fields, blocks, v, vs) }
    }
}

/// Rebuilds `e` with `f` applied top-down: where `f` returns a replacement, that node is replaced
/// and not visited further. Function and class expressions are returned unchanged.
private func srMapExpr(_ e: Expr, _ f: (Expr) -> Expr?) -> Expr {
    if let r = f(e) { return r }
    func m(_ x: Expr) -> Expr { srMapExpr(x, f) }
    func ms(_ s: Stmt) -> Stmt { srMapStmt(s, f) }
    switch e {
    case .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta,
         .identifier, .superMember, .functionExpr, .classExpr:
        return e
    case .array(let xs): return .array(xs.map(m))
    case .sequence(let xs): return .sequence(xs.map(m))
    case .superCall(let xs): return .superCall(xs.map(m))
    case .object(let kvs): return .object(kvs.map { ($0.0, m($0.1)) })
    case .objectRich(let items):
        return .objectRich(items.map { item in
            switch item {
            case .staticProp(let k, let x): return .staticProp(k, m(x))
            case .setProto(let x): return .setProto(m(x))
            case .spread(let x): return .spread(m(x))
            case .computedProp(let k, let x): return .computedProp(m(k), m(x))
            case .getter(let k, let x): return .getter(m(k), x)
            case .setter(let k, let x): return .setter(m(k), x)
            }
        })
    case .spread(let x): return .spread(m(x))
    case .unary(let op, let x): return .unary(op, m(x))
    case .awaitExpr(let x): return .awaitExpr(m(x))
    case .yieldExpr(let x, let d): return .yieldExpr(x.map(m), delegate: d)
    case .binary(let op, let l, let r): return .binary(op, m(l), m(r))
    case .ternary(let c, let t, let fl): return .ternary(m(c), m(t), m(fl))
    case .assign(let t, let op, let r): return .assign(m(t), op, m(r))
    case .update(let pre, let inc, let t): return .update(isPrefix: pre, isIncrement: inc, target: m(t))
    case .member(let x, let p): return .member(m(x), p)
    case .privateMember(let x, let p): return .privateMember(m(x), p)
    case .privateIn(let p, let x): return .privateIn(p, m(x))
    case .index(let x, let i): return .index(m(x), m(i))
    case .superIndex(let x): return .superIndex(m(x))
    case .optionalChain(let base, let ops):
        return .optionalChain(base: m(base), ops: ops.map { op in
            switch op {
            case .member, .privateMember: return op
            case .index(let x, let o): return .index(m(x), isOptional: o)
            case .call(let args, let o): return .call(args.map(m), isOptional: o)
            }
        })
    case .call(let c, let args): return .call(m(c), args.map(m))
    case .newExpr(let c, let args): return .newExpr(m(c), args.map(m))
    case .dynamicImport(let spec, let opts, let phase): return .dynamicImport(specifier: m(spec), options: opts.map(m), phase: phase)
    }
}

/// Applies srMapExpr to every expression in `s`. Function and class declarations are unchanged.
private func srMapStmt(_ s: Stmt, _ f: (Expr) -> Expr?) -> Stmt {
    func m(_ x: Expr) -> Expr { srMapExpr(x, f) }
    func ms(_ x: Stmt) -> Stmt { srMapStmt(x, f) }
    switch s {
    case .expr(let e): return .expr(m(e))
    case .throwStmt(let e): return .throwStmt(m(e))
    case .varDecl(let k, let n, let e): return .varDecl(kind: k, name: n, initExpr: e.map(m))
    case .returnStmt(let e): return .returnStmt(e.map(m))
    case .seq(let list): return .seq(list.map(ms))
    case .block(let list): return .block(list.map(ms))
    case .labeled(let l, let b): return .labeled(label: l, body: ms(b))
    case .ifStmt(let c, let t, let e): return .ifStmt(cond: m(c), thenBranch: ms(t), elseBranch: e.map(ms))
    case .whileStmt(let c, let b): return .whileStmt(cond: m(c), body: ms(b))
    case .doWhileStmt(let b, let c): return .doWhileStmt(body: ms(b), cond: m(c))
    case .switchStmt(let d, let cases):
        return .switchStmt(discriminant: m(d), cases: cases.map { SwitchCase(test: $0.test.map(m), body: $0.body.map(ms)) })
    case .forStmt(let i, let c, let u, let b):
        return .forStmt(initStmt: i.map(ms), cond: c.map(m), update: u.map(m), body: ms(b))
    case .forInStmt(let d, let k, let t, let it, let b):
        return .forInStmt(isDecl: d, declKind: k, target: m(t), iterable: m(it), body: ms(b))
    case .forOfStmt(let d, let k, let t, let it, let b):
        return .forOfStmt(isDecl: d, declKind: k, target: m(t), iterable: m(it), body: ms(b))
    case .forAwaitOfStmt(let d, let k, let t, let it, let b):
        return .forAwaitOfStmt(isDecl: d, declKind: k, target: m(t), iterable: m(it), body: ms(b))
    case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody, .funcDecl, .classDecl:
        return s
    case .tryCatch(let tb, let cv, let cb, let fb, let keep):
        return .tryCatch(tryBody: tb.map(ms), catchVar: cv, catchBody: cb.map { $0.map(ms) }, finallyBody: fb.map { $0.map(ms) }, keepOuterScope: keep)
    case .withStmt(let o, let b):
        return .withStmt(object: m(o), body: ms(b))
    }
}
