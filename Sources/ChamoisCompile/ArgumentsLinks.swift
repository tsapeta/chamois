/// Decides if a sloppy function needs the links between its parameters and the elements of its
/// `arguments` object. The links cost a cell for each parameter and an allocation for each call.
///
/// A link has an effect only when code can write one side and then read the other side. The analysis
/// visits the function in the order in which the code runs, and it looks for these cases:
/// - Code writes a parameter, and the function reads an element or lets the object escape.
/// - The object escapes (each use that is not a read of an element or of `length`, for example
///   `f.apply(this, arguments)`), and a parameter is read after it. The other code can have written
///   an element.
/// - The function writes or deletes a property of `arguments`, or an arrow function or a class uses it.
///
/// Each doubt counts as an effect. Direct `eval`, async functions, and generators do not come here.
/// @ref LLP 0007#links-of-arguments -- a missing case gives wrong values without an error
struct ArgumentsLinkAnalysis {
    static func needsLinks(params: [String], body: [Stmt]) -> Bool {
        var a = ArgumentsLinkAnalysis(params: Set(params), paramCount: params.count)
        a.visit(body)
        return a.linked || (a.writesParam && (a.readsElements || a.everEscapes)) || (a.everEscapes && a.innerReads)
    }

    private let params: Set<String>
    private let paramCount: Int
    /// An effect of a link is possible.
    private var linked = false
    private var writesParam = false
    private var readsElements = false
    private var everEscapes = false
    /// A function or class in this function reads a parameter, at a time that is not known.
    private var innerReads = false

    // The state at the current place in the code.
    private var escaped = false
    /// The end of the current statement list can be reached. The code after a `return` does not run.
    private var live = true
    /// The object can be out at the target of some `break` or `continue`.
    private var escapedAtJump = false

    private init(params: Set<String>, paramCount: Int) {
        self.params = params
        self.paramCount = paramCount
    }

    private static func isArguments(_ e: Expr) -> Bool {
        if case .identifier("arguments") = e { return true }
        return false
    }

    private mutating func escape() {
        everEscapes = true
        if live { escaped = true }
    }

    private mutating func readParam() {
        if escaped && live { linked = true }
    }

    // MARK: - Statements

    private mutating func visit(_ list: [Stmt]) {
        for s in list {
            if linked { return }
            visit(s)
        }
    }

    private mutating func visit(_ s: Stmt) {
        switch s {
        case .expr(let e):
            visit(e)
        case .varDecl(_, let name, let value):
            if let value {
                visit(value)
                declare(name)
            } else if name == "arguments" {
                linked = true
            }
        case .seq(let list), .block(let list):
            visit(list)
        case .labeled(_, let body):
            visit(body)
            joinJumps()
        case .ifStmt(let cond, let thenBranch, let elseBranch):
            visit(cond)
            let before = (escaped, live)
            visit(thenBranch)
            let afterThen = (escaped, live)
            (escaped, live) = before
            if let elseBranch { visit(elseBranch) }
            join(afterThen)
        case .whileStmt(let cond, let body):
            visitLoop { $0.visit(cond); $0.visit(body) }
        case .doWhileStmt(let body, let cond):
            visitLoop { $0.visit(body); $0.joinJumps(); $0.visit(cond) }
        case .forStmt(let initStmt, let cond, let update, let body):
            if let initStmt { visit(initStmt) }
            visitLoop {
                if let cond { $0.visit(cond) }
                $0.visit(body)
                $0.joinJumps()
                if let update { $0.visit(update) }
            }
        case .forInStmt(_, _, let target, let iterable, let body), .forOfStmt(_, _, let target, let iterable, let body),
             .forAwaitOfStmt(_, _, let target, let iterable, let body):
            if case .forOfStmt = s, Self.isArguments(iterable) { readsElements = true } else { visit(iterable) }
            visitLoop { $0.write(target); $0.visit(body) }
        case .switchStmt(let discriminant, let cases):
            visit(discriminant)
            // Each test can run after the tests before it, and each body after the body before it.
            for c in cases { if let test = c.test { visit(test) } }
            let atCases = (escaped, live)
            for c in cases {
                join(atCases)
                visit(c.body)
            }
            join(atCases)
            joinJumps()
        case .breakStmt, .continueStmt:
            if live && escaped { escapedAtJump = true }
            live = false
        case .returnStmt(let value):
            if let value { visit(value) }
            live = false
        case .throwStmt(let value):
            visit(value)
            live = false
        case .tryCatch(let tryBody, let catchVar, let catchBody, let finallyBody, _):
            // The code can leave the bodies at each place, so `catch` and `finally` start with every
            // escape in the bodies before them.
            let before = (escaped, live)
            let outer = everEscapes
            everEscapes = false
            visit(tryBody)
            var after = (escaped, live)
            if let catchBody {
                (escaped, live) = (before.0 || (everEscapes && before.1), before.1)
                if let catchVar { declareScoped(catchVar) }
                visit(catchBody)
                after = (escaped || (after.0 && after.1), live || after.1)
            }
            if let finallyBody {
                (escaped, live) = (before.0 || (everEscapes && before.1), before.1)
                visit(finallyBody)
                after = (escaped || after.0, live && after.1)
                // A `break` in the bodies goes through `finally`.
                if everEscapes { escapedAtJump = true }
            }
            (escaped, live) = after
            everEscapes = everEscapes || outer
        case .funcDecl(let name, let fnParams, _, let restParam, let body, _, _, _, _, _):
            declare(name)
            visitFunction(params: fnParams + (restParam.map { [$0] } ?? []), body: body, isArrow: false)
        case .classDecl(let name, _, _, _, _, _, _):
            declareScoped(name)
            visitClass { srVisitStmt(s, intoFunctions: true, onExpr: $0, onStmt: $1) }
        case .withStmt, .lazyBody:
            linked = true
        case .debuggerStmt, .sourcePos:
            break
        }
    }

    private mutating func join(_ other: (escaped: Bool, live: Bool)) {
        escaped = (escaped && live) || (other.escaped && other.live)
        live = live || other.live
    }

    /// The place after a loop, `switch`, or label, which `break` and `continue` can reach.
    private mutating func joinJumps() {
        escaped = (escaped && live) || escapedAtJump
        live = true
    }

    private mutating func visitLoop(_ body: (inout ArgumentsLinkAnalysis) -> Void) {
        let atStart = escaped && live
        body(&self)
        joinJumps()
        if escaped && !atStart && !linked { body(&self) } // the next run of the loop
        joinJumps()
    }

    // MARK: - Expressions

    private mutating func visit(_ e: Expr) {
        switch e {
        case .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta, .superMember:
            break
        case .identifier(let name):
            if name == "arguments" { escape() } else if params.contains(name) { readParam() }
        case .member(let object, let name):
            if !(name == "length" && Self.isArguments(object)) { visit(object) }
        case .index(let object, let key):
            if Self.isArguments(object) { readElement(key) } else { visit(object) }
            visit(key)
        case .array(let list), .sequence(let list):
            for x in list { visit(x) }
        case .object(let entries):
            for x in entries { visit(x.1) }
        case .objectRich(let items):
            for item in items {
                switch item {
                case .staticProp(_, let x), .setProto(let x), .spread(let x): visit(x)
                case .computedProp(let k, let x), .getter(let k, let x), .setter(let k, let x): visit(k); visit(x)
                }
            }
        case .spread(let x):
            if Self.isArguments(x) { readsElements = true } else { visit(x) }
        case .unary(let op, let x):
            if op == .deleteOp, mentionsArguments(x) { linked = true }
            if !(op == .typeOf && Self.isArguments(x)) { visit(x) }
        case .awaitExpr(let x), .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
            visit(x)
        case .yieldExpr(let x, _):
            if let x { visit(x) }
        case .binary(_, let l, let r):
            visit(l)
            visit(r)
        case .ternary(let cond, let a, let b):
            visit(cond)
            let before = escaped
            visit(a)
            let afterA = escaped
            escaped = before
            visit(b)
            escaped = escaped || afterA
        case .assign(let target, let op, let value):
            if op != .assign, case .identifier(let name) = target, params.contains(name) { readParam() }
            write(target)
            visit(value)
        case .update(_, _, let target):
            if case .identifier(let name) = target, params.contains(name) { readParam() }
            write(target)
        case .call(let callee, let args):
            visitCall(callee: callee, args)
        case .newExpr(let callee, let args):
            visitCall(callee: callee, args)
        case .superCall(let args):
            visitCall(callee: nil, args)
        case .optionalChain(let base, let ops):
            visit(base)
            for (i, op) in ops.enumerated() {
                switch op {
                case .member, .privateMember: break
                case .index(let key, _): visit(key)
                case .call(let args, _):
                    visitCall(callee: nil, args)
                    if i == 0, case .index(let object, _) = base, Self.isArguments(object) { escape() }
                }
            }
        case .dynamicImport(let specifier, let options, _):
            visit(specifier)
            if let options { visit(options) }
        case .functionExpr(let name, let fnParams, _, let restParam, let body, let isArrow, _, _, _, _, _, _, _):
            visitFunction(params: fnParams + [restParam, name].compactMap { $0 }, body: body, isArrow: isArrow)
        case .classExpr:
            visitClass { srVisitExpr(e, intoFunctions: true, onExpr: $0, onStmt: $1) }
        }
    }

    /// The code of the callee runs after all arguments have their values.
    private mutating func visitCall(callee: Expr?, _ args: [Expr]) {
        var escapes = false
        switch callee {
        case .member(let object, _)?:
            // The callee gets the object as `this`.
            if Self.isArguments(object) { escapes = true } else { visit(object) }
        case .index(let object, let key)?:
            if Self.isArguments(object) { escapes = true } else { visit(object) }
            visit(key)
        case let callee?:
            visit(callee)
        case nil:
            break
        }
        for x in args {
            if Self.isArguments(x) { escapes = true } else { visit(x) }
        }
        if escapes { escape() }
    }

    private mutating func readElement(_ key: Expr) {
        // An index past the parameters has no link.
        if case .number(let n) = key, n >= Double(paramCount), n < 4294967295, n == n.rounded(.down) { return }
        readsElements = true
    }

    // MARK: - Writes

    private mutating func write(_ target: Expr) {
        switch target {
        case .identifier(let name):
            declare(name)
        case .member(let object, _), .privateMember(let object, _):
            if Self.isArguments(object) { linked = true } else { visit(object) }
        case .index(let object, let key):
            if Self.isArguments(object) { linked = true } else { visit(object) }
            visit(key)
        case .superMember:
            break
        case .superIndex(let key):
            visit(key)
        default: // a pattern
            var names: Set<String> = []
            srDeepNames(target, into: &names)
            if names.contains("arguments") { linked = true }
            if !names.isDisjoint(with: params) {
                writesParam = true
                readParam()
            }
        }
    }

    private mutating func declare(_ name: String) {
        if name == "arguments" { linked = true }
        if params.contains(name) { writesParam = true }
    }

    /// A variable of a block with the name of a parameter hides the parameter. The analysis has no
    /// scopes: each use of the name counts as a use of the parameter.
    private mutating func declareScoped(_ name: String) {
        if name == "arguments" { linked = true }
    }

    private func mentionsArguments(_ e: Expr) -> Bool {
        var names: Set<String> = []
        srDeepNames(e, into: &names)
        return names.contains("arguments")
    }

    // MARK: - Functions and classes in the function

    private mutating func visitFunction(params fnParams: [String], body: [Stmt], isArrow: Bool) {
        var hidden = Set(fnParams)
        for name in JSCompiler.collectHoistedVars(in: body) { hidden.insert(name) }
        if isArrow && !hidden.contains("arguments") && JSCompiler.usesArguments(in: body) { linked = true }
        let visible = params.subtracting(hidden)
        if visible.isEmpty { return }
        var inner = ArgumentsLinkAnalysis(params: visible, paramCount: 0)
        inner.visitInner { visitExpr, visitStmt in
            for s in body { srVisitStmt(s, intoFunctions: true, onExpr: visitExpr, onStmt: visitStmt) }
        }
        merge(inner)
    }

    private mutating func visitClass(_ walk: ((Expr) -> Bool, (Stmt) -> Bool) -> Void) {
        var inner = ArgumentsLinkAnalysis(params: params, paramCount: 0)
        inner.visitInner(walk)
        merge(inner)
        // Computed names run in this function, where `arguments` is the object of this function.
        var mentions = false
        walk({ if Self.isArguments($0) { mentions = true }; return true }, { _ in true })
        if mentions { linked = true }
    }

    private mutating func merge(_ inner: ArgumentsLinkAnalysis) {
        writesParam = writesParam || inner.writesParam
        innerReads = innerReads || inner.innerReads
    }

    /// Finds the reads and writes of parameters in code that can run at each time.
    private mutating func visitInner(_ walk: ((Expr) -> Bool, (Stmt) -> Bool) -> Void) {
        let params = params
        var reads = false, writes = false
        var functions: [([String], [Stmt])] = []
        func names(_ e: Expr) -> Bool {
            var found: Set<String> = []
            srDeepNames(e, into: &found)
            return !found.isDisjoint(with: params)
        }
        func isTarget(_ e: Expr) -> Bool {
            switch e {
            case .member, .index, .privateMember, .superMember, .superIndex: false
            default: names(e)
            }
        }
        walk({ e in
            switch e {
            case .identifier(let name):
                if params.contains(name) { reads = true }
            case .assign(let target, _, _), .update(_, _, let target):
                if isTarget(target) { writes = true }
            case .functionExpr(let name, let fnParams, _, let restParam, let body, _, _, _, _, _, _, _, _):
                functions.append((fnParams + [restParam, name].compactMap { $0 }, body))
                return false
            default:
                break
            }
            return true
        }, { s in
            switch s {
            case .varDecl(_, let name, .some):
                if params.contains(name) { writes = true }
            case .forInStmt(_, _, let target, _, _), .forOfStmt(_, _, let target, _, _), .forAwaitOfStmt(_, _, let target, _, _):
                if isTarget(target) { writes = true }
            case .funcDecl(let name, let fnParams, _, let restParam, let body, _, _, _, _, _):
                if params.contains(name) { writes = true }
                functions.append((fnParams + (restParam.map { [$0] } ?? []), body))
                return false
            default:
                break
            }
            return true
        })
        innerReads = innerReads || reads
        writesParam = writesParam || writes
        for (fnParams, body) in functions { visitFunction(params: fnParams, body: body, isArrow: false) }
    }
}
