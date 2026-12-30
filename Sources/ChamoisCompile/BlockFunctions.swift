import Foundation

/// Functions in blocks of sloppy code (ECMAScript Annex B, `Block-Level Function Declarations Web
/// Legacy Compatibility Semantics`).
///
/// A function in a block is a variable of the block. In sloppy code the function also becomes a `var`
/// of the enclosing function, script, or eval code, and the declaration copies the block variable to
/// that `var` when the execution reaches it:
///
///     if (x) { function f() {} }      var f; if (x) { function f() {} f = <f of the block>; }
///
/// This pass adds the `var` and the copies to the syntax tree before the compiler looks at the body, so
/// all its analyses see them. `JSCompiler.emitBlockFunctionCopy` emits a copy.
/// @ref LLP 0007#functions-in-blocks -- when a function does not get a `var`
enum BlockFunctions {
    /// The call that marks a copy: `f = __ch_block_fn(f)`. It is never a real call.
    static let marker = "__ch_block_fn"

    /// Returns nil when the body has no such function. `params` are the names of the parameters, and
    /// `conflicts` are names that cannot be a `var` for a reason outside of the body.
    static func expose(in body: [Stmt], params: Set<String>, conflicts: Set<String> = []) -> [Stmt]? {
        // In a body with separate scopes for parameters and variables, the variables start after the marker.
        let split = body.firstIndex {
            if case .varDecl(.varKind, "__ch_param_body_split", nil) = $0 { return true }
            return false
        }
        var pass = Pass(excluded: params.union(conflicts))
        if let split { pass.excluded.formUnion(JSCompiler.collectHoistedVars(in: Array(body[..<split]))) }
        let start = split.map { $0 + 1 } ?? 0
        let statements = Array(body[start...])
        pass.scopes.append(lexicalNames(statements, functions: false))
        guard let out = pass.list(statements, isBlock: false) else { return nil }
        return body[..<start] + pass.names.map { .varDecl(kind: .varKind, name: $0, initExpr: nil) } + out
    }

    /// The name of the function that this statement copies.
    static func copiedName(_ e: Expr) -> String? {
        if case .assign(.identifier(let name), .assign, .call(.identifier(marker), _)) = e { return name }
        return nil
    }

    /// The names that the statements of one block declare in the scope of the block.
    private static func lexicalNames(_ list: [Stmt], functions: Bool) -> Set<String> {
        var names: Set<String> = []
        func visit(_ s: Stmt) {
            switch s {
            case .varDecl(let kind, let name, _) where kind.isLexical: names.insert(name)
            case .classDecl(let name, _, _, _, _, _, _): names.insert(name)
            case .funcDecl(let name, _, _, _, _, _, _, _, _, _) where functions: names.insert(name)
            case .labeled(_, let body) where functions: visit(body)
            case .seq(let ss): ss.forEach(visit)
            case .tryCatch(let tryBody, _, _, _, true): tryBody.forEach(visit)
            default: break
            }
        }
        list.forEach(visit)
        return names
    }

    private struct Pass {
        var excluded: Set<String>
        /// The names of the scopes around the current statement. A `var` with one of these names would
        /// be an error, so a function with such a name stays in its block.
        var scopes: [Set<String>] = []
        var names: [String] = []
        private var seen: Set<String> = []

        init(excluded: Set<String>) { self.excluded = excluded }

        /// The statements of a scope that is already in `scopes`. All functions here return nil when
        /// they change nothing.
        mutating func list(_ ss: [Stmt], isBlock: Bool) -> [Stmt]? {
            var out: [Stmt]?
            for (i, s) in ss.enumerated() {
                if isBlock, case .funcDecl(let name, _, _, _, _, _, _, 0, _, _) = s, canExpose(name),
                   !(i + 1 < ss.count && isCopy(ss[i + 1])) {
                    if seen.insert(name).inserted { names.append(name) }
                    let copy = Expr.assign(.identifier(name), .assign, .call(.identifier(marker), [.identifier(name)]))
                    if out == nil { out = Array(ss[..<i]) }
                    out!.append(s)
                    out!.append(.expr(copy))
                } else if let changed = stmt(s, isBlock: isBlock) {
                    if out == nil { out = Array(ss[..<i]) }
                    out!.append(changed)
                } else {
                    out?.append(s)
                }
            }
            return out
        }

        private func isCopy(_ s: Stmt) -> Bool {
            if case .expr(let e) = s { return copiedName(e) != nil }
            return false
        }

        private func canExpose(_ name: String) -> Bool {
            !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") && !excluded.contains(name)
                && !scopes.dropLast().contains { $0.contains(name) }
        }

        private mutating func block(_ ss: [Stmt]) -> [Stmt]? {
            scopes.append(lexicalNames(ss, functions: true))
            defer { scopes.removeLast() }
            return list(ss, isBlock: true)
        }

        private mutating func body(_ s: Stmt, declares: Set<String>) -> Stmt? {
            scopes.append(declares)
            defer { scopes.removeLast() }
            return stmt(s, isBlock: false)
        }

        private mutating func stmt(_ s: Stmt, isBlock: Bool) -> Stmt? {
            switch s {
            case .block(let ss):
                return block(ss).map { .block($0) }
            case .seq(let ss):
                return list(ss, isBlock: isBlock).map { .seq($0) }
            case .labeled(let label, let b):
                return stmt(b, isBlock: false).map { .labeled(label: label, body: $0) }
            case .ifStmt(let c, let t, let e):
                let thenBranch = stmt(t, isBlock: false)
                let elseBranch = e.flatMap { stmt($0, isBlock: false) }
                if thenBranch == nil && elseBranch == nil { return nil }
                return .ifStmt(cond: c, thenBranch: thenBranch ?? t, elseBranch: elseBranch ?? e)
            case .whileStmt(let c, let b):
                return stmt(b, isBlock: false).map { .whileStmt(cond: c, body: $0) }
            case .doWhileStmt(let b, let c):
                return stmt(b, isBlock: false).map { .doWhileStmt(body: $0, cond: c) }
            case .switchStmt(let d, let cases):
                scopes.append(lexicalNames(cases.flatMap(\.body), functions: true))
                defer { scopes.removeLast() }
                var changed = false
                let newCases = cases.map { c -> SwitchCase in
                    guard let b = list(c.body, isBlock: true) else { return c }
                    changed = true
                    return SwitchCase(test: c.test, body: b)
                }
                return changed ? .switchStmt(discriminant: d, cases: newCases) : nil
            case .forStmt(let i, let c, let u, let b):
                return body(b, declares: i.map { lexicalNames([$0], functions: false) } ?? []).map {
                    .forStmt(initStmt: i, cond: c, update: u, body: $0)
                }
            case .forInStmt(let d, let k, let t, let it, let b):
                return body(b, declares: header(d, k, t)).map { .forInStmt(isDecl: d, declKind: k, target: t, iterable: it, body: $0) }
            case .forOfStmt(let d, let k, let t, let it, let b):
                return body(b, declares: header(d, k, t)).map { .forOfStmt(isDecl: d, declKind: k, target: t, iterable: it, body: $0) }
            case .forAwaitOfStmt(let d, let k, let t, let it, let b):
                return body(b, declares: header(d, k, t)).map { .forAwaitOfStmt(isDecl: d, declKind: k, target: t, iterable: it, body: $0) }
            case .tryCatch(let tb, let cv, let cb, let fb, let keepOuterScope):
                let tryBody = keepOuterScope ? list(tb, isBlock: isBlock) : block(tb)
                // `catch (f)` does not prevent a `var f` in its block.
                let catchBody = cb.flatMap { block($0) }
                let finallyBody = fb.flatMap { block($0) }
                if tryBody == nil && catchBody == nil && finallyBody == nil { return nil }
                return .tryCatch(tryBody: tryBody ?? tb, catchVar: cv, catchBody: catchBody ?? cb,
                                 finallyBody: finallyBody ?? fb, keepOuterScope: keepOuterScope)
            case .withStmt(let o, let b):
                return stmt(b, isBlock: false).map { .withStmt(object: o, body: $0) }
            case .expr, .varDecl, .breakStmt, .continueStmt, .returnStmt, .throwStmt, .debuggerStmt, .sourcePos,
                 .lazyBody, .funcDecl, .classDecl:
                return nil
            }
        }

        private func header(_ isDecl: Bool, _ kind: VarDeclKind, _ target: Expr) -> Set<String> {
            if isDecl, kind.isLexical, case .identifier(let name) = target { return [name] }
            return []
        }
    }
}
