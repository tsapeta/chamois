@_spi(ChamoisInternal) import ChamoisCore

public struct EvalParseContext: Sendable {
    public var isStrict: Bool
    public var allowSuperProp: Bool
    public var allowSuperCall: Bool
    public var allowNewTarget: Bool
    public var inClassField: Bool

    public init(
        isStrict: Bool = false,
        allowSuperProp: Bool = false,
        allowSuperCall: Bool = false,
        allowNewTarget: Bool = false,
        inClassField: Bool = false
    ) {
        self.isStrict = isStrict
        self.allowSuperProp = allowSuperProp
        self.allowSuperCall = allowSuperCall
        self.allowNewTarget = allowNewTarget
        self.inClassField = inClassField
    }
}

public struct Parser {
    /// The ids that this parse gave to its tagged templates.
    private var templateSiteIds: Set<UInt64> = []

    /// The id of a tagged template, unique in one parse. It comes from the text of the template, so
    /// the bytecode of a function does not depend on the other templates of the program, and one
    /// source gives the same bytecode in each process. The compiler can emit one template more than
    /// one time (the copies of a `finally` block): the copies have the same id and get one object.
    // @ref LLP 0007#tagged-templates -- the VM adds the module and the realm to the id
    private mutating func templateSiteId(raw: [String]) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for part in raw {
            for byte in part.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
            hash = (hash ^ 0xff) &* 0x100_0000_01b3
        }
        // The id is a number constant in the bytecode, so it must be an exact integer.
        let mask: UInt64 = (1 << 53) - 1
        var id = (hash ^ (hash >> 53)) & mask
        while !templateSiteIds.insert(id).inserted { id = (id + 1) & mask }
        return id
    }
    var tokens: [Token]
    let sourceText: String
    var pos: Int = 0
    var allowIn: Bool = true
    var tmpSeq: Int = 0
    var functionDepth: Int = 0
    var nonArrowFunctionDepth: Int = 0
    var asyncDepth: Int = 0
    var inAsyncParams: Bool = false
    var generatorDepth: Int = 0
    var inGeneratorParams: Bool = false
    var classDepth: Int = 0
    var inStaticBlock: Bool = false
    var allowSuperCall: Bool = false
    var allowSuperProp: Bool = false
    var inStrictMode: Bool = false
    var isModule: Bool = false
    var isTypeScript: Bool = false
    var isJSX: Bool = false
    var jsxOptions: JSXOptions = .classic
    var jsxStream: JSXTokenStream? = nil
    var jsxUsedJSX: Bool = false
    var jsxUsedJSXS: Bool = false
    var jsxUsedFragment: Bool = false
    var tsBacktrackDepth: Int = 0
    var tsTokenEdits: [(index: Int, original: Token, originalStart: Lexer.Position?)] = []
    var loopDepth: Int = 0
    var switchDepth: Int = 0
    var activeLabels: [(name: String, isLoop: Bool)] = []
    var invalidDestructSpreadPositions: [Int] = []
    var parenPatternPositions: [Int] = []
    /// When true (the default), every statement list gets a `Stmt.sourcePos` marker before each
    /// statement, from which the compiler builds the source position tables.
    public var recordSourcePositions: Bool = true
    /// Set when the parser sees a `debugger;` statement so the compiler emits local debug info.
    public var sawDebuggerStmt: Bool = false

    /// The marker for a statement that starts at the current token.
    @inline(__always)
    var sourcePosMarker: Stmt {
        .sourcePos(line: UInt32(clamping: current.line), col: UInt32(clamping: current.col))
    }
    var coverInitPositions: [(pos: Int, line: Int, col: Int)] = []
    var dupProtoPositions: [(pos: Int, line: Int, col: Int)] = []

    mutating func freshTemp(_ prefix: String = "__ch_d") -> String {
        tmpSeq += 1
        return "\(prefix)\(tmpSeq)"
    }

    /// The nesting depth of the binding pattern that `desugarBinding` is expanding. Its temporaries
    /// are named by this depth instead of by `tmpSeq`, so all destructuring declarations of a
    /// function share one set of `var` temporaries per depth. A declaration finishes with its
    /// temporaries before the next one starts, and a nested pattern uses the next depth. Without
    /// this, every `var [x, setX] = useState()` would keep 8 registers for the whole function.
    var bindingDepth: Int = 0
    /// Created on the thread that runs the parse. Copies of the parser share it.
    let stackGuard: StackGuard

    func checkStack() throws {
        if stackGuard.isExhaustedForParser { throw CompileError.parseError(StackGuard.message, current.line, current.col) }
    }

    /// For loops that nest the syntax tree one level deeper in each round.
    func checkStack(operators: Int) throws {
        if !stackGuard.hasRoom(operators: operators) {
            throw CompileError.parseError(StackGuard.message, current.line, current.col)
        }
    }

    func checkStack(links: Int) throws {
        if !stackGuard.hasRoom(links: links) {
            throw CompileError.parseError(StackGuard.message, current.line, current.col)
        }
    }

    private indirect enum BindingPattern {
        case ident(String)
        case array([(BindingPattern?, Expr?)], rest: BindingPattern?)
        case object([(keyExpr: Expr, staticKey: String?, target: BindingPattern, defaultExpr: Expr?)], rest: String?)
    }

    public init(_ tokens: [Token], isModule: Bool = false, isTypeScript: Bool = false, source: String = "") {
        self.init(tokens, isModule: isModule, isTypeScript: isTypeScript, source: source, stackGuard: StackGuard())
    }

    init(_ tokens: [Token], isModule: Bool = false, isTypeScript: Bool = false, source: String = "", stackGuard: StackGuard) {
        self.stackGuard = stackGuard
        self.tokens = tokens
        self.isModule = isModule
        self.isTypeScript = isTypeScript
        self.sourceText = Self.contiguous(source)
    }

    init(
        jsxStream: JSXTokenStream,
        isModule: Bool = false,
        isTypeScript: Bool = false,
        jsxOptions: JSXOptions = .classic,
        source: String,
        stackGuard: StackGuard
    ) {
        self.stackGuard = stackGuard
        self.tokens = []
        self.isModule = isModule
        self.isTypeScript = isTypeScript
        self.isJSX = true
        self.jsxOptions = jsxOptions
        self.jsxStream = jsxStream
        self.sourceText = Self.contiguous(source)
    }

    /// `SourceSlice` needs constant time access to the bytes, which a string from `NSString` does not have.
    private static func contiguous(_ source: String) -> String {
        var source = source
        source.makeContiguousUTF8()
        return source
    }

    /// The place of a function or class in the source: from the token `first` to the last token that the parser read.
    func sourceSpan(from first: Token) -> SourceSpan? {
        let end = previous.end
        guard first.offset >= 0, first.offset < end else { return nil }
        return SourceSpan(
            start: UInt32(first.offset), end: UInt32(end),
            line: recordSourcePositions ? UInt32(clamping: first.line) : 0,
            column: recordSourcePositions ? UInt32(clamping: first.col) : 0
        )
    }

    @inline(__always)
    func tokenAt(_ index: Int) -> Token {
        if let stream = jsxStream {
            return stream.token(at: index)
        }
        let i = min(index, tokens.count - 1)
        return tokens[i]
    }

    @inline(__always)
    mutating func setToken(at index: Int, _ tok: Token, startPos: Lexer.Position? = nil) {
        if let stream = jsxStream {
            stream.ensure(through: index)
            stream.tokens[index] = tok
            if let startPos {
                stream.spans[index].start = startPos
            }
        } else {
            tokens[index] = tok
        }
    }

    @inline(__always)
    func checkCurrentLexError() throws {
        if let stream = jsxStream {
            try stream.checkError(at: pos)
        }
    }

    var current: Token { tokenAt(pos) }
    var previous: Token { pos > 0 ? tokenAt(pos - 1) : tokenAt(0) }
    func peek(_ offset: Int = 0) -> Token {
        tokenAt(pos + offset)
    }

    @discardableResult
    mutating func advance() -> Token {
        let t = tokenAt(pos)
        if let stream = jsxStream {
            if t.kind != .eof || pos + 1 < stream.tokens.count {
                pos += 1
            }
        } else {
            if pos + 1 < tokens.count { pos += 1 }
        }
        return t
    }

    mutating func match(_ kind: TokenKind) -> Bool {
        if current.kind == kind {
            advance()
            return true
        }
        return false
    }

    @discardableResult
    mutating func expect(_ kind: TokenKind, _ msg: String) throws -> Token {
        if current.kind == kind {
            return advance()
        }
        try checkCurrentLexError()
        throw CompileError.parseError("Expected \(msg), got \(current.kind)", current.line, current.col)
    }

    private static let reservedWords: Set<String> = [
        "break", "case", "catch", "class", "const", "continue", "debugger", "default",
        "delete", "do", "else", "enum", "export", "extends", "false", "finally",
        "for", "function", "if", "import", "in", "instanceof", "new", "null",
        "return", "super", "switch", "this", "throw", "true", "try", "typeof",
        "var", "void", "while", "with"
    ]

    private static let strictReservedWords: Set<String> = [
        "implements", "interface", "let", "package", "private", "protected", "public", "static", "yield"
    ]

    func isIllegalIdent(_ s: String, escaped: Bool) -> Bool {
        if s == "enum" || s == "export" || s == "import" { return true }
        if escaped && Self.reservedWords.contains(s) { return true }
        if inStrictMode && Self.strictReservedWords.contains(s) { return true }
        if (generatorDepth > 0 || inGeneratorParams) && s == "yield" { return true }
        if (asyncDepth > 0 || inAsyncParams || inStaticBlock) && s == "await" { return true }
        return false
    }

    /// Check if a directive prologue starting at token index `startIdx` contains an unescaped `"use strict"` directive.
    private func peekBodyHasUseStrict(at startIdx: Int) -> Bool {
        var k = startIdx
        while true {
            let tok = tokenAt(k)
            guard case .string(let s) = tok.kind else { break }
            let nextIdx = k + 1
            let nxt = tokenAt(nextIdx)
            let isTerminated = nxt.kind == .semicolon || nxt.kind == .rBrace || nxt.kind == .eof || nxt.line != tok.line
            if !isTerminated { break }
            if s == "use strict" && !tok.escaped { return true }
            if nxt.kind == .eof { break }
            k = nxt.kind == .semicolon ? nextIdx + 1 : nextIdx
        }
        return false
    }

    func validateStrictIdentifier(_ name: String, isBinding: Bool, line: Int, col: Int) throws {
        if Self.strictReservedWords.contains(name) {
            throw CompileError.parseError("Unexpected strict mode reserved word '\(name)'", line, col)
        }
        if isBinding && (name == "eval" || name == "arguments") {
            throw CompileError.parseError("Unexpected '\(name)' in strict mode", line, col)
        }
    }

    private func isLoopAhead(at startIdx: Int) -> Bool {
        var k = startIdx
        while true {
            switch tokenAt(k).kind {
            case .kwFor, .kwWhile, .kwDo:
                return true
            case .identifier:
                if tokenAt(k + 1).kind == .colon {
                    k += 2
                    continue
                }
                return false
            default:
                return false
            }
        }
    }

    /// Collect all bound names from a BindingPattern.
    private func collectBindingNames(_ pat: BindingPattern, into out: inout [String]) {
        switch pat {
        case .ident(let n):
            out.append(n)
        case .array(let elems, let rest):
            for (sub, _) in elems {
                if let sub { collectBindingNames(sub, into: &out) }
            }
            if let rest { collectBindingNames(rest, into: &out) }
        case .object(let props, let rest):
            for p in props { collectBindingNames(p.target, into: &out) }
            if let rest { out.append(rest) }
        }
    }

    /// Validate block/switch/script/function lexical & var redeclaration early SyntaxErrors.
    func validateScopeDeclarations(
        _ stmts: [Stmt],
        isFunctionOrScript: Bool,
        extraLexNames: Set<String> = [],
        checkExtraAgainstVar: Bool = true,
        line: Int,
        col: Int
    ) throws {
        var lexNames: Set<String> = []
        var blockFuncNames: Set<String> = []
        var varNames: Set<String> = []

        func isSynthetic(_ n: String) -> Bool {
            n.hasPrefix("__ch_") || n.hasPrefix("$ch_")
        }

        func collectTopLex(_ s: Stmt) throws {
            switch s {
            case .varDecl(let kind, let name, _):
                if isSynthetic(name) { return }
                if kind.isLexical {
                    if !lexNames.insert(name).inserted || blockFuncNames.contains(name) {
                        throw CompileError.parseError("Identifier '\(name)' has already been declared", line, col)
                    }
                }
            case .classDecl(let name, _, _, _, _, _, _):
                if !isSynthetic(name) {
                    if !lexNames.insert(name).inserted || blockFuncNames.contains(name) {
                        throw CompileError.parseError("Identifier '\(name)' has already been declared", line, col)
                    }
                }
            case .funcDecl(let name, _, _, _, _, _, _, let genKind, _, _):
                if !isFunctionOrScript && !isSynthetic(name) {
                    if genKind != 0 {
                        if !lexNames.insert(name).inserted || blockFuncNames.contains(name) {
                            throw CompileError.parseError("Identifier '\(name)' has already been declared", line, col)
                        }
                    } else {
                        if lexNames.contains(name) {
                            throw CompileError.parseError("Identifier '\(name)' has already been declared", line, col)
                        }
                        if !blockFuncNames.insert(name).inserted && inStrictMode {
                            throw CompileError.parseError("Identifier '\(name)' has already been declared", line, col)
                        }
                    }
                }
            case .seq(let list):
                for sub in list { try collectTopLex(sub) }
            case .tryCatch(let tb, _, _, _, let keepOuter) where keepOuter:
                for sub in tb { try collectTopLex(sub) }
            default:
                break
            }
        }

        func collectNestedVars(_ s: Stmt) {
            switch s {
            case .varDecl(let kind, let name, _):
                if kind == .varKind && !isSynthetic(name) {
                    varNames.insert(name)
                }
            case .seq(let list), .block(let list):
                for sub in list { collectNestedVars(sub) }
            case .labeled(_, let body):
                collectNestedVars(body)
            case .ifStmt(_, let t, let e):
                collectNestedVars(t)
                if let e { collectNestedVars(e) }
            case .whileStmt(_, let b), .doWhileStmt(let b, _):
                collectNestedVars(b)
            case .switchStmt(_, let cases):
                for c in cases { for sub in c.body { collectNestedVars(sub) } }
            case .forStmt(let initS, _, _, let b):
                if let initS { collectNestedVars(initS) }
                collectNestedVars(b)
            case .forInStmt(let isDecl, let dk, let target, _, let b),
                 .forOfStmt(let isDecl, let dk, let target, _, let b),
                 .forAwaitOfStmt(let isDecl, let dk, let target, _, let b):
                if isDecl && dk == .varKind, case .identifier(let n) = target, !isSynthetic(n) {
                    varNames.insert(n)
                }
                collectNestedVars(b)
            case .tryCatch(let tb, _, let cb, let fb, _):
                for sub in tb { collectNestedVars(sub) }
                if let cb { for sub in cb { collectNestedVars(sub) } }
                if let fb { for sub in fb { collectNestedVars(sub) } }
            case .withStmt(_, let b):
                collectNestedVars(b)
            default:
                break
            }
        }

        /// Functions at the top level of a function or script are like `var` declarations. A function in
        /// a block belongs to the block. @ref LLP 0007#functions-in-blocks
        func collectTopFunction(_ s: Stmt) {
            switch s {
            case .funcDecl(let name, _, _, _, _, _, _, _, _, _):
                if !isSynthetic(name) { varNames.insert(name) }
            case .labeled(_, let body): collectTopFunction(body)
            case .seq(let list): list.forEach(collectTopFunction)
            default: break
            }
        }

        for s in stmts {
            try collectTopLex(s)
            collectNestedVars(s)
            if isFunctionOrScript { collectTopFunction(s) }
        }
        for name in lexNames {
            if varNames.contains(name) || extraLexNames.contains(name) {
                throw CompileError.parseError("Identifier '\(name)' has already been declared", line, col)
            }
        }
        for name in blockFuncNames {
            if varNames.contains(name) || extraLexNames.contains(name) {
                throw CompileError.parseError("Identifier '\(name)' has already been declared", line, col)
            }
        }
        if checkExtraAgainstVar {
            for name in extraLexNames where varNames.contains(name) {
                throw CompileError.parseError("Identifier '\(name)' has already been declared", line, col)
            }
        }
    }

    /// Rewrite direct (non-nested-function) references to uninitialized parameters inside a default initializer into TDZ throws.
    private static func rewriteParamTDZ(_ expr: Expr, uninitialized: Set<String>) -> Expr {
        if uninitialized.isEmpty { return expr }
        func rw(_ e: Expr) -> Expr {
            switch e {
            case .identifier(let n):
                if uninitialized.contains(n) {
                    return .call(.identifier("__ch_tdz_err"), [.string(n)])
                }
                return e
            case .array(let xs): return .array(xs.map(rw))
            case .object(let kvs): return .object(kvs.map { ($0.0, rw($0.1)) })
            case .objectRich(let items):
                return .objectRich(items.map { item in
                    switch item {
                    case .staticProp(let k, let v): return .staticProp(k, rw(v))
                    case .setProto(let v): return .setProto(rw(v))
                    case .computedProp(let ke, let v): return .computedProp(rw(ke), rw(v))
                    case .spread(let s): return .spread(rw(s))
                    case .getter(let ke, let f): return .getter(rw(ke), f)
                    case .setter(let ke, let f): return .setter(rw(ke), f)
                    }
                })
            case .spread(let inner): return .spread(rw(inner))
            case .unary(let op, let inner):
                if op == .deleteOp, case .identifier = inner { return e }
                return .unary(op, rw(inner))
            case .awaitExpr(let inner): return .awaitExpr(rw(inner))
            case .yieldExpr(let inner, let del): return .yieldExpr(inner.map(rw), delegate: del)
            case .binary(let op, let l, let r): return .binary(op, rw(l), rw(r))
            case .ternary(let c, let t, let f): return .ternary(rw(c), rw(t), rw(f))
            case .assign(let t, let op, let r):
                if case .identifier(let n) = t, uninitialized.contains(n) {
                    return .call(.identifier("__ch_tdz_err"), [.string(n)])
                }
                return .assign(rw(t), op, rw(r))
            case .update(let pre, let inc, let t):
                if case .identifier(let n) = t, uninitialized.contains(n) {
                    return .call(.identifier("__ch_tdz_err"), [.string(n)])
                }
                return .update(isPrefix: pre, isIncrement: inc, target: rw(t))
            case .member(let o, let p): return .member(rw(o), p)
            case .privateMember(let o, let p): return .privateMember(rw(o), p)
            case .privateIn(let p, let r): return .privateIn(p, rw(r))
            case .index(let o, let i): return .index(rw(o), rw(i))
            case .optionalChain(let base, let ops):
                return .optionalChain(base: rw(base), ops: ops.map { op in
                    switch op {
                    case .member, .privateMember: return op
                    case .index(let i, let isOpt): return .index(rw(i), isOptional: isOpt)
                    case .call(let args, let isOpt): return .call(args.map(rw), isOptional: isOpt)
                    }
                })
            case .sequence(let xs): return .sequence(xs.map(rw))
            case .call(let c, let args): return .call(rw(c), args.map(rw))
            case .dynamicImport(let spec, let opt, let phase): return .dynamicImport(specifier: rw(spec), options: opt.map(rw), phase: phase)
            case .newExpr(let c, let args): return .newExpr(rw(c), args.map(rw))
            case .superCall(let args): return .superCall(args.map(rw))
            case .superIndex(let i): return .superIndex(rw(i))
            case .functionExpr, .classExpr, .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta, .superMember:
                return e
            }
        }
        return rw(expr)
    }

    /// Rewrite direct references to uninitialized parameters inside a BindingPattern's defaults and computed keys.
    private static func rewriteBindingTDZ(_ pat: BindingPattern, uninit: inout Set<String>) -> BindingPattern {
        switch pat {
        case .ident(let n):
            uninit.remove(n)
            return .ident(n)
        case .array(let elems, let rest):
            var newElems: [(BindingPattern?, Expr?)] = []
            newElems.reserveCapacity(elems.count)
            for (sub, def) in elems {
                let newDef = def.map { rewriteParamTDZ($0, uninitialized: uninit) }
                let newSub = sub.map { rewriteBindingTDZ($0, uninit: &uninit) }
                newElems.append((newSub, newDef))
            }
            let newRest = rest.map { rewriteBindingTDZ($0, uninit: &uninit) }
            return .array(newElems, rest: newRest)
        case .object(let props, let rest):
            var newProps: [(keyExpr: Expr, staticKey: String?, target: BindingPattern, defaultExpr: Expr?)] = []
            newProps.reserveCapacity(props.count)
            for p in props {
                let newKey = p.staticKey == nil ? rewriteParamTDZ(p.keyExpr, uninitialized: uninit) : p.keyExpr
                let newDef = p.defaultExpr.map { rewriteParamTDZ($0, uninitialized: uninit) }
                let newTarget = rewriteBindingTDZ(p.target, uninit: &uninit)
                newProps.append((newKey, p.staticKey, newTarget, newDef))
            }
            if let rest { uninit.remove(rest) }
            return .object(newProps, rest: rest)
        }
    }

    private static func exprContainsDirectArguments(_ expr: Expr) -> Bool {
        switch expr {
        case .identifier("arguments"):
            return true
        case .array(let xs), .sequence(let xs):
            return xs.contains(where: exprContainsDirectArguments)
        case .object(let kvs):
            return kvs.contains(where: { exprContainsDirectArguments($0.1) })
        case .objectRich(let items):
            return items.contains { item in
                switch item {
                case .staticProp(_, let v), .setProto(let v): return exprContainsDirectArguments(v)
                case .computedProp(let k, let v): return exprContainsDirectArguments(k) || exprContainsDirectArguments(v)
                case .spread(let s): return exprContainsDirectArguments(s)
                case .getter(let k, _), .setter(let k, _): return exprContainsDirectArguments(k)
                }
            }
        case .spread(let e), .unary(_, let e), .awaitExpr(let e), .superIndex(let e):
            return exprContainsDirectArguments(e)
        case .yieldExpr(let e, _):
            return e.map(exprContainsDirectArguments) ?? false
        case .binary(_, let l, let r), .index(let l, let r), .assign(let l, _, let r):
            return exprContainsDirectArguments(l) || exprContainsDirectArguments(r)
        case .ternary(let c, let t, let f):
            return exprContainsDirectArguments(c) || exprContainsDirectArguments(t) || exprContainsDirectArguments(f)
        case .update(_, _, let t), .member(let t, _), .privateMember(let t, _), .privateIn(_, let t):
            return exprContainsDirectArguments(t)
        case .call(let c, let args), .newExpr(let c, let args):
            return exprContainsDirectArguments(c) || args.contains(where: exprContainsDirectArguments)
        case .dynamicImport(let spec, let opt, _):
            return exprContainsDirectArguments(spec) || (opt.map(exprContainsDirectArguments) ?? false)
        case .superCall(let args):
            return args.contains(where: exprContainsDirectArguments)
        case .optionalChain(let base, let ops):
            if exprContainsDirectArguments(base) { return true }
            return ops.contains { op in
                switch op {
                case .member, .privateMember: return false
                case .index(let i, _): return exprContainsDirectArguments(i)
                case .call(let args, _): return args.contains(where: exprContainsDirectArguments)
                }
            }
        case .functionExpr(_, _, _, _, let body, let isArrow, _, _, _, _, _, _, _):
            // Arrow functions inherit `arguments` from enclosing scope!
            if isArrow {
                return stmtsContainDirectArguments(body)
            }
            return false
        case .classExpr(_, let sc, _, let methods, let fields, _, _):
            if let sc, exprContainsDirectArguments(sc) { return true }
            for m in methods { if let ke = m.keyExpr, exprContainsDirectArguments(ke) { return true } }
            for f in fields { if let ke = f.keyExpr, exprContainsDirectArguments(ke) { return true } }
            return false
        default:
            return false
        }
    }

    private static func stmtsContainDirectArguments(_ stmts: [Stmt]) -> Bool {
        for s in stmts {
            switch s {
            case .expr(let e), .throwStmt(let e):
                if exprContainsDirectArguments(e) { return true }
            case .returnStmt(let e):
                if let e, exprContainsDirectArguments(e) { return true }
            case .varDecl(_, _, let initE):
                if let initE, exprContainsDirectArguments(initE) { return true }
            case .block(let sub), .seq(let sub):
                if stmtsContainDirectArguments(sub) { return true }
            case .labeled(_, let body):
                if stmtsContainDirectArguments([body]) { return true }
            case .ifStmt(let c, let t, let e):
                if exprContainsDirectArguments(c) || stmtsContainDirectArguments([t]) { return true }
                if let e, stmtsContainDirectArguments([e]) { return true }
            case .whileStmt(let c, let b), .doWhileStmt(let b, let c):
                if exprContainsDirectArguments(c) || stmtsContainDirectArguments([b]) { return true }
            case .switchStmt(let d, let cases):
                if exprContainsDirectArguments(d) { return true }
                for c in cases {
                    if let t = c.test, exprContainsDirectArguments(t) { return true }
                    if stmtsContainDirectArguments(c.body) { return true }
                }
            case .forStmt(let initS, let c, let u, let b):
                if let initS, stmtsContainDirectArguments([initS]) { return true }
                if let c, exprContainsDirectArguments(c) { return true }
                if let u, exprContainsDirectArguments(u) { return true }
                if stmtsContainDirectArguments([b]) { return true }
            case .forInStmt(_, _, let t, let it, let b),
                 .forOfStmt(_, _, let t, let it, let b),
                 .forAwaitOfStmt(_, _, let t, let it, let b):
                if exprContainsDirectArguments(t) || exprContainsDirectArguments(it) || stmtsContainDirectArguments([b]) { return true }
            case .tryCatch(let tb, _, let cb, let fb, _):
                if stmtsContainDirectArguments(tb) { return true }
                if let cb, stmtsContainDirectArguments(cb) { return true }
                if let fb, stmtsContainDirectArguments(fb) { return true }
            case .withStmt(let obj, let b):
                if exprContainsDirectArguments(obj) || stmtsContainDirectArguments([b]) { return true }
            case .classDecl(_, let sc, _, let methods, let fields, _, _):
                if let sc, exprContainsDirectArguments(sc) { return true }
                for m in methods { if let ke = m.keyExpr, exprContainsDirectArguments(ke) { return true } }
                for f in fields { if let ke = f.keyExpr, exprContainsDirectArguments(ke) { return true } }
            default:
                break
            }
        }
        return false
    }

    private func validateAssignmentTarget(_ target: Expr, isCompound: Bool, lhsStartPos: Int, lhsEndPos: Int, line: Int, col: Int) throws {
        if isCompound {
            switch target {
            case .identifier(let n):
                if inStrictMode && (n == "eval" || n == "arguments") {
                    throw CompileError.parseError("Assignment to '\(n)' is not allowed in strict mode", line, col)
                }
                return
            case .member, .index, .privateMember, .superMember, .superIndex:
                return
            default:
                throw CompileError.parseError("Invalid left-hand side in assignment", line, col)
            }
        }
        let isDestructPattern: Bool
        switch target {
        case .array, .object, .objectRich: isDestructPattern = true
        default: isDestructPattern = false
        }
        if isDestructPattern {
            // Check for trailing comma or elements after rest inside any array/object destructuring in this LHS span
            for p in invalidDestructSpreadPositions where p >= lhsStartPos && p < lhsEndPos {
                throw CompileError.parseError("Rest element must be last element", line, col)
            }
            // Check for parenthesized array/object destructuring patterns like `([a]) = [1]` or `({a}) = {}`
            for p in parenPatternPositions where p >= lhsStartPos && p < lhsEndPos {
                throw CompileError.parseError("Invalid left-hand side in assignment", line, col)
            }
        }
        func checkTarget(_ e: Expr, allowDefault: Bool) throws {
            switch e {
            case .identifier(let n):
                if inStrictMode && (n == "eval" || n == "arguments") {
                    throw CompileError.parseError("Assignment to '\(n)' is not allowed in strict mode", line, col)
                }
            case .member, .index, .privateMember, .superMember, .superIndex:
                break
            case .array(let elems):
                for (idx, el) in elems.enumerated() {
                    if case .hole = el { continue } // elision
                    if case .spread(let inner) = el {
                        if idx != elems.count - 1 {
                            throw CompileError.parseError("Rest element must be last element", line, col)
                        }
                        if case .assign = inner {
                            throw CompileError.parseError("Rest element may not have a default initializer", line, col)
                        }
                        try checkTarget(inner, allowDefault: false)
                    } else if case .assign(let subT, .assign, _) = el {
                        try checkTarget(subT, allowDefault: false)
                    } else {
                        try checkTarget(el, allowDefault: false)
                    }
                }
            case .object(let entries):
                for (_, v) in entries {
                    if case .assign(let subT, .assign, _) = v {
                        try checkTarget(subT, allowDefault: false)
                    } else {
                        try checkTarget(v, allowDefault: false)
                    }
                }
            case .objectRich(let items):
                for (idx, item) in items.enumerated() {
                    switch item {
                    case .staticProp(_, let v), .setProto(let v), .computedProp(_, let v):
                        if case .assign(let subT, .assign, _) = v {
                            try checkTarget(subT, allowDefault: false)
                        } else {
                            try checkTarget(v, allowDefault: false)
                        }
                    case .spread(let inner):
                        if idx != items.count - 1 {
                            throw CompileError.parseError("Rest element must be last element", line, col)
                        }
                        switch inner {
                        case .identifier(let n):
                            if inStrictMode && (n == "eval" || n == "arguments") {
                                throw CompileError.parseError("Assignment to '\(n)' is not allowed in strict mode", line, col)
                            }
                        case .member, .index, .privateMember, .superMember, .superIndex:
                            break
                        default:
                            throw CompileError.parseError("Invalid rest assignment target", line, col)
                        }
                    case .getter, .setter:
                        throw CompileError.parseError("Invalid destructuring assignment target", line, col)
                    }
                }
            case .assign(let subT, .assign, _) where allowDefault:
                try checkTarget(subT, allowDefault: false)
            default:
                throw CompileError.parseError("Invalid left-hand side in assignment", line, col)
            }
        }
        try checkTarget(target, allowDefault: false)
    }

    private mutating func consumeCoverInits(in range: Range<Int>, target: Expr) {
        switch target {
        case .array, .object, .objectRich:
            if !coverInitPositions.isEmpty {
                coverInitPositions.removeAll { range.contains($0.pos) }
            }
            if !dupProtoPositions.isEmpty {
                dupProtoPositions.removeAll { range.contains($0.pos) }
            }
        default:
            break
        }
    }

    func ensureNoUncoveredInits() throws {
        if let first = coverInitPositions.first {
            throw CompileError.parseError("Shorthand property initializer is only allowed in destructuring assignment", first.line, first.col)
        }
        if let first = dupProtoPositions.first {
            throw CompileError.parseError("Duplicate __proto__ fields are not allowed in object literals", first.line, first.col)
        }
    }

    private func expectShorthandIdent(tok: Token, keyName: String, declKind: VarDeclKind?) throws {
        switch tok.kind {
        case .identifier(let s):
            if isIllegalIdent(s, escaped: tok.escaped) {
                throw CompileError.parseError("Unexpected reserved word '\(s)'", tok.line, tok.col)
            }
            if declKind != nil && inStrictMode && (s == "eval" || s == "arguments") {
                throw CompileError.parseError("Unexpected '\(s)' in strict mode", tok.line, tok.col)
            }
            if (declKind == .letKind || declKind == .constKind) && s == "let" {
                throw CompileError.parseError("let is disallowed as a lexically bound name", tok.line, tok.col)
            }
        case .kwLet where !inStrictMode:
            if declKind == .letKind || declKind == .constKind {
                throw CompileError.parseError("let is disallowed as a lexically bound name", tok.line, tok.col)
            }
        case .kwUndefined:
            break
        default:
            throw CompileError.parseError("Unexpected token '\(keyName)' in shorthand property", tok.line, tok.col)
        }
    }

    mutating func expectIdent(_ msg: String = "identifier") throws -> String {
        if case .identifier(let s) = current.kind {
            if isIllegalIdent(s, escaped: current.escaped) {
                throw CompileError.parseError("Unexpected reserved word '\(s)'", current.line, current.col)
            }
            advance()
            return s
        }
        if !inStrictMode && current.kind == .kwLet {
            advance()
            return "let"
        }
        if current.kind == .kwUndefined {
            advance()
            return "undefined"
        }
        throw CompileError.parseError("Expected \(msg), got \(current.kind)", current.line, current.col)
    }

    private func isLetDeclStart() -> Bool {
        let nxt = peek(1)
        switch nxt.kind {
        case .lBracket, .lBrace, .kwUndefined, .kwLet, .identifier:
            return true
        default:
            return false
        }
    }

    private mutating func consumeOptionalSemicolon() {
        _ = match(.semicolon)
    }

    mutating func expectSemicolonOrASI() throws {
        if match(.semicolon) { return }
        if current.kind == .rBrace || current.kind == .eof || current.line != previous.line {
            return
        }
        throw CompileError.parseError("Expected ';' or newline, got \(current.kind)", current.line, current.col)
    }

    /// Infer `.name` for anonymous function/arrow/class expressions when bound to a static name.
    static func inferName(_ expr: Expr, name: String) -> Expr {
        switch expr {
        case .functionExpr(nil, let params, let fl, let rest, let body, let isArrow, let isNonCtor, let isMethod, _, let hasNonSimple, let genKind, let source, let typeHints):
            return .functionExpr(name: name, params: params, formalLength: fl, restParam: rest, body: body, isArrow: isArrow, isNonConstructor: isNonCtor, isMethod: isMethod, hasExplicitName: false, hasNonSimpleParams: hasNonSimple, generatorKind: genKind, source: source, typeHints: typeHints)
        case .classExpr(nil, let sc, let ctor, let methods, let fields, let sbs, let source):
            return .classExpr(name: name, superClass: sc, constructor: ctor, methods: methods, fields: fields, staticBlocks: sbs, source: source)
        default:
            return expr
        }
    }

    public mutating func parseProgram(evalContext: EvalParseContext? = nil) throws -> [Stmt] {
        if let ec = evalContext {
            inStrictMode = ec.isStrict || isModule || peekBodyHasUseStrict(at: pos)
            allowSuperProp = ec.allowSuperProp
            allowSuperCall = ec.allowSuperCall
            if ec.allowNewTarget { nonArrowFunctionDepth = 1 }
        } else {
            inStrictMode = isModule || peekBodyHasUseStrict(at: pos)
        }
        var stmts: [Stmt] = []
        while current.kind != .eof {
            if recordSourcePositions { stmts.append(sourcePosMarker) }
            stmts.append(try parseStatement(allowLexDecl: true, allowFuncDecl: true, allowUsingDecl: isModule))
        }
        try checkCurrentLexError()
        try validateScopeDeclarations(stmts, isFunctionOrScript: true, line: 1, col: 1)
        try ensureNoUncoveredInits()
        if let ec = evalContext, ec.inClassField, Self.stmtsContainDirectArguments(stmts) {
            throw CompileError.parseError("'arguments' is not allowed in class field initializer", 1, 1)
        }
        return lowerUsingBlock(stmts)
    }

    private func isUsingBindingStart(_ tok: Token) -> Bool {
        switch tok.kind {
        case .identifier(let s):
            return !isIllegalIdent(s, escaped: tok.escaped)
        case .kwUndefined, .kwLet:
            return true
        default:
            return false
        }
    }

    func isUsingDeclAhead(inForHeader: Bool = false) -> Bool {
        guard case .identifier("using") = current.kind, !current.escaped else { return false }
        let nxt = peek(1)
        guard nxt.line == current.line else { return false }
        if inForHeader, case .identifier("of") = nxt.kind, !nxt.escaped {
            // `for (using of = ...;;)` is a C-style for loop with `using` binding named `of`;
            // `for (using of iterable)` is a for-of loop assigning to identifier `using`.
            return peek(2).kind == .assign
        }
        return isUsingBindingStart(nxt)
    }

    func isAwaitUsingDeclAhead() -> Bool {
        guard case .identifier("await") = current.kind, !current.escaped else { return false }
        let u = peek(1)
        guard case .identifier("using") = u.kind, !u.escaped, u.line == current.line else { return false }
        let nxt = peek(2)
        guard nxt.line == u.line else { return false }
        return isUsingBindingStart(nxt)
    }

    mutating func parseStatement(allowLexDecl: Bool = true, allowFuncDecl: Bool = true, allowUsingDecl: Bool = false, allowLabelledFunc: Bool = true) throws -> Stmt {
        try checkStack()
        if isTypeScript, let tsStmt = try tryParseTSStatement(allowLexDecl: allowLexDecl) {
            return tsStmt
        }
        switch current.kind {
        case .lBrace:
            return .block(try parseBlock())
        case .kwLet:
            return try parseLetStmt(allowLexDecl: allowLexDecl, allowFuncDecl: allowFuncDecl, allowLabelledFunc: allowLabelledFunc)
        case .kwConst:
            if !allowLexDecl {
                throw CompileError.parseError("Lexical declaration cannot appear in a single-statement context", current.line, current.col)
            }
            return try parseVarDecl(consumeSemi: true)
        case .kwVar:
            return try parseVarDecl(consumeSemi: true)
        case .identifier("using") where isUsingDeclAhead():
            if !allowLexDecl || !allowUsingDecl {
                throw CompileError.parseError("'using' declaration is not allowed in this context", current.line, current.col)
            }
            return try parseUsingDecl(isAwait: false, consumeSemi: true)
        case .identifier("await") where isAwaitUsingDeclAhead():
            if (asyncDepth == 0 && !isModule) || !allowLexDecl || !allowUsingDecl {
                throw CompileError.parseError("'await using' declaration is not allowed in this context", current.line, current.col)
            }
            return try parseUsingDecl(isAwait: true, consumeSemi: true)
        case .kwFunction:
            if peek(1).kind == .star {
                if !allowLexDecl {
                    throw CompileError.parseError("Generator declaration cannot appear in a single-statement context", current.line, current.col)
                }
            } else if !allowFuncDecl {
                throw CompileError.parseError("Function declaration cannot appear in this single-statement context", current.line, current.col)
            }
            return try parseFuncDecl(isAsync: false)
        case .identifier("async") where !current.escaped && peek(1).kind == .kwFunction && peek(1).line == current.line:
            if !allowLexDecl {
                throw CompileError.parseError("Async function declaration cannot appear in a single-statement context", current.line, current.col)
            }
            advance() // async
            return try parseFuncDecl(isAsync: true)
        case .kwClass:
            if !allowLexDecl {
                throw CompileError.parseError("Class declaration cannot appear in a single-statement context", current.line, current.col)
            }
            return try parseClassDecl()
        case .at:
            if !allowLexDecl {
                throw CompileError.parseError("Decorated class declaration cannot appear in a single-statement context", current.line, current.col)
            }
            let decs = try parseDecoratorList()
            if isTypeScript && isTSAbstractClassStart() {
                advance()
            }
            guard current.kind == .kwClass else {
                throw CompileError.parseError("Decorators are only valid on classes and class elements", current.line, current.col)
            }
            return try parseClassDecl(decorators: decs)
        case .kwIf:
            return try parseIfStmt()
        case .kwWhile:
            return try parseWhileStmt()
        case .kwDo:
            return try parseDoWhileStmt()
        case .kwFor:
            return try parseForStmt()
        case .kwSwitch:
            return try parseSwitchStmt()
        case .kwWith:
            return try parseWithStmt()
        case .kwBreak:
            return try parseBreakContinueStmt(isContinue: false)
        case .kwContinue:
            return try parseBreakContinueStmt(isContinue: true)
        case .kwReturn:
            return try parseReturnStmt()
        case .kwThrow:
            return try parseThrowStmt()
        case .kwTry:
            return try parseTryStmt()
        case .kwDebugger:
            sawDebuggerStmt = true
            advance()
            try expectSemicolonOrASI()
            return .debuggerStmt
        case .semicolon:
            advance()
            return .block([])
        case .identifier(let s) where peek(1).kind == .colon && !isIllegalIdent(s, escaped: current.escaped):
            return try parseLabeledStmt(label: s, allowFuncDecl: allowFuncDecl, allowLabelledFunc: allowLabelledFunc)
        case .kwUndefined where peek(1).kind == .colon:
            return try parseLabeledStmt(label: "undefined", allowFuncDecl: allowFuncDecl, allowLabelledFunc: allowLabelledFunc)
        default:
            let e = try parseExpression()
            try ensureNoUncoveredInits()
            try expectSemicolonOrASI()
            return .expr(e)
        }
    }

    @inline(never)
    private mutating func parseWithStmt() throws -> Stmt {
        let wTok = advance() // with
        if inStrictMode {
            throw CompileError.parseError("Strict mode code may not include a with statement", wTok.line, wTok.col)
        }
        try expect(.lParen, "'('")
        let obj = try parseExpression()
        try ensureNoUncoveredInits()
        try expect(.rParen, "')'")
        let body = try parseStatement(allowLexDecl: false, allowFuncDecl: false, allowUsingDecl: false, allowLabelledFunc: false)
        return .withStmt(object: obj, body: body)
    }

    @inline(never)
    mutating func parseUsingDecl(isAwait: Bool, consumeSemi: Bool) throws -> Stmt {
        if isAwait { advance() } // await
        advance() // using
        let declKind: VarDeclKind = isAwait ? .awaitUsingKind : .usingKind
        var decls: [Stmt] = []
        repeat {
            if current.kind == .lBracket || current.kind == .lBrace {
                throw CompileError.parseError("Destructuring is not allowed in using declaration", current.line, current.col)
            }
            let nameTok = current
            if nameTok.kind == .kwLet {
                throw CompileError.parseError("let is disallowed as a lexically bound name", nameTok.line, nameTok.col)
            }
            let name = try expectIdent("variable name")
            if inStrictMode && (name == "eval" || name == "arguments") {
                throw CompileError.parseError("Unexpected '\(name)' in strict mode", nameTok.line, nameTok.col)
            }
            if name == "let" {
                throw CompileError.parseError("let is disallowed as a lexically bound name", nameTok.line, nameTok.col)
            }
            if isTypeScript {
                try skipOptionalTSTypeAnnotation()
            }
            if !match(.assign) {
                throw CompileError.parseError("Missing initializer in using declaration", current.line, current.col)
            }
            let initExpr = Self.inferName(try parseAssignment(), name: name)
            try ensureNoUncoveredInits()
            decls.append(.varDecl(kind: declKind, name: name, initExpr: initExpr))
        } while match(.comma)
        if consumeSemi { try expectSemicolonOrASI() }
        return decls.count == 1 ? decls[0] : .seq(decls)
    }

    /// Lower any direct `using` / `await using` declarations in a statement list into a LIFO disposal `try / catch / finally` block.
    mutating func lowerUsingBlock(_ stmts: [Stmt]) -> [Stmt] {
        var hasUsing = false
        var hasAwaitUsing = false
        func scan(_ s: Stmt) {
            switch s {
            case .varDecl(let k, _, _):
                if k == .usingKind { hasUsing = true }
                else if k == .awaitUsingKind { hasUsing = true; hasAwaitUsing = true }
            case .seq(let list):
                for sub in list { scan(sub) }
            default:
                break
            }
        }
        for s in stmts { scan(s) }
        guard hasUsing else { return stmts }

        let dispName = freshTemp("__ch_disp")
        let hasErrName = freshTemp("__ch_dherr")
        let errName = freshTemp("__ch_derr")
        let catchVar = freshTemp("__ch_de")

        func rewrite(_ s: Stmt) -> Stmt {
            switch s {
            case .varDecl(let k, let name, let initExpr) where k.isUsing:
                let isAsync = (k == .awaitUsingKind)
                let wrapped = Expr.call(.identifier("__ch_add_disposable"), [
                    .identifier(dispName),
                    initExpr ?? .undefined,
                    .bool(isAsync)
                ])
                return .varDecl(kind: .constKind, name: name, initExpr: wrapped)
            case .seq(let list):
                return .seq(list.map(rewrite))
            default:
                return s
            }
        }

        let tryBody = stmts.map(rewrite)
        let catchBody: [Stmt] = [
            .expr(.assign(.identifier(hasErrName), .assign, .bool(true))),
            .expr(.assign(.identifier(errName), .assign, .identifier(catchVar)))
        ]
        let finallyBody: [Stmt]
        if !hasAwaitUsing {
            finallyBody = [
                .expr(.call(.identifier("__ch_dispose_sync"), [
                    .identifier(dispName),
                    .identifier(hasErrName),
                    .identifier(errName)
                ]))
            ]
        } else {
            let entryVar = freshTemp("__ch_dent")
            let resVar = freshTemp("__ch_dres")
            let dErrVar = freshTemp("__ch_derr2")
            let modeExpr = Expr.index(.identifier(entryVar), .number(2))
            let valExpr = Expr.index(.identifier(entryVar), .number(0))
            let methodExpr = Expr.index(.identifier(entryVar), .number(1))
            let callDispose = Expr.call(.member(methodExpr, "call"), [valExpr])
            let invokeBody: [Stmt] = [
                .ifStmt(
                    cond: .binary(.strictEq, modeExpr, .number(0)),
                    thenBranch: .expr(callDispose),
                    elseBranch: .ifStmt(
                        cond: .binary(.strictEq, modeExpr, .number(1)),
                        thenBranch: .block([
                            .varDecl(kind: .letKind, name: resVar, initExpr: callDispose),
                            .expr(.awaitExpr(.identifier(resVar)))
                        ]),
                        elseBranch: .block([
                            .ifStmt(
                                cond: .binary(.strictNeq, methodExpr, .undefined),
                                thenBranch: .expr(callDispose),
                                elseBranch: nil
                            ),
                            .expr(.awaitExpr(.undefined))
                        ])
                    )
                )
            ]
            let combineCatch: [Stmt] = [
                .ifStmt(
                    cond: .identifier(hasErrName),
                    thenBranch: .expr(.assign(.identifier(errName), .assign, .newExpr(.identifier("SuppressedError"), [
                        .identifier(dErrVar),
                        .identifier(errName),
                        .string("An error was suppressed during disposal.")
                    ]))),
                    elseBranch: .block([
                        .expr(.assign(.identifier(hasErrName), .assign, .bool(true))),
                        .expr(.assign(.identifier(errName), .assign, .identifier(dErrVar)))
                    ])
                )
            ]
            finallyBody = [
                .whileStmt(
                    cond: .binary(.gt, .member(.identifier(dispName), "length"), .number(0)),
                    body: .block([
                        .varDecl(kind: .letKind, name: entryVar, initExpr: .call(.member(.identifier(dispName), "pop"), [])),
                        .tryCatch(tryBody: invokeBody, catchVar: dErrVar, catchBody: combineCatch, finallyBody: nil)
                    ])
                ),
                .ifStmt(
                    cond: .identifier(hasErrName),
                    thenBranch: .throwStmt(.identifier(errName)),
                    elseBranch: nil
                )
            ]
        }

        return [
            .varDecl(kind: .letKind, name: dispName, initExpr: .array([])),
            .varDecl(kind: .letKind, name: hasErrName, initExpr: .bool(false)),
            .varDecl(kind: .letKind, name: errName, initExpr: .undefined),
            .tryCatch(tryBody: tryBody, catchVar: catchVar, catchBody: catchBody, finallyBody: finallyBody, keepOuterScope: true)
        ]
    }

    @inline(never)
    private mutating func parseLabeledStmt(label: String, allowFuncDecl: Bool, allowLabelledFunc: Bool = true) throws -> Stmt {
        let lblTok = advance()
        advance() // ':'
        if activeLabels.contains(where: { $0.name == label }) {
            throw CompileError.parseError("Label '\(label)' has already been declared", lblTok.line, lblTok.col)
        }
        activeLabels.append((label, isLoopAhead(at: pos)))
        defer { activeLabels.removeLast() }
        let body = try parseStatement(allowLexDecl: false, allowFuncDecl: allowFuncDecl && allowLabelledFunc && !inStrictMode, allowLabelledFunc: allowLabelledFunc)
        if case .block(var stmts) = body, stmts.count == 3,
           case .varDecl(kind: .letKind, name: let itName, initExpr: nil) = stmts[0],
           itName.hasPrefix("__ch_it") {
            stmts[2] = .labeled(label: label, body: stmts[2])
            return .block(stmts)
        }
        return .labeled(label: label, body: body)
    }

    @inline(never)
    private mutating func parseLetStmt(allowLexDecl: Bool, allowFuncDecl: Bool, allowLabelledFunc: Bool = true) throws -> Stmt {
        if !allowLexDecl {
            if !inStrictMode && peek(1).kind != .lBracket {
                if peek(1).kind == .colon {
                    return try parseLabeledStmt(label: "let", allowFuncDecl: allowFuncDecl, allowLabelledFunc: allowLabelledFunc)
                }
                let e = try parseExpression()
                try ensureNoUncoveredInits()
                try expectSemicolonOrASI()
                return .expr(e)
            }
            throw CompileError.parseError("Lexical declaration cannot appear in a single-statement context", current.line, current.col)
        }
        if !inStrictMode && !isLetDeclStart() {
            if peek(1).kind == .colon {
                return try parseLabeledStmt(label: "let", allowFuncDecl: allowFuncDecl, allowLabelledFunc: allowLabelledFunc)
            }
            let e = try parseExpression()
            try ensureNoUncoveredInits()
            try expectSemicolonOrASI()
            return .expr(e)
        }
        return try parseVarDecl(consumeSemi: true)
    }

    @inline(never)
    private mutating func parseBreakContinueStmt(isContinue: Bool) throws -> Stmt {
        let kwTok = advance()
        var label: String? = nil
        if current.line == kwTok.line {
            if case .identifier(let lbl) = current.kind, !isIllegalIdent(lbl, escaped: current.escaped) {
                advance()
                label = lbl
            } else if !inStrictMode && current.kind == .kwLet {
                advance()
                label = "let"
            } else if current.kind == .kwUndefined {
                advance()
                label = "undefined"
            }
        }
        if isContinue {
            if let lbl = label {
                guard let entry = activeLabels.last(where: { $0.name == lbl }) else {
                    throw CompileError.parseError("Undefined label '\(lbl)'", kwTok.line, kwTok.col)
                }
                if !entry.isLoop {
                    throw CompileError.parseError("Illegal continue statement: '\(lbl)' does not denote an iteration statement", kwTok.line, kwTok.col)
                }
            } else if loopDepth == 0 {
                throw CompileError.parseError("Illegal continue statement", kwTok.line, kwTok.col)
            }
            try expectSemicolonOrASI()
            return .continueStmt(label)
        } else {
            if let lbl = label {
                if !activeLabels.contains(where: { $0.name == lbl }) {
                    throw CompileError.parseError("Undefined label '\(lbl)'", kwTok.line, kwTok.col)
                }
            } else if loopDepth == 0 && switchDepth == 0 {
                throw CompileError.parseError("Illegal break statement", kwTok.line, kwTok.col)
            }
            try expectSemicolonOrASI()
            return .breakStmt(label)
        }
    }

    @inline(never)
    private mutating func parseReturnStmt() throws -> Stmt {
        let retLine = current.line
        let retCol = current.col
        guard functionDepth > 0 else {
            throw CompileError.parseError("Illegal return statement", retLine, retCol)
        }
        advance()
        if current.kind == .semicolon || current.kind == .rBrace || current.kind == .eof || current.line != retLine {
            consumeOptionalSemicolon()
            return .returnStmt(nil)
        }
        let e = try parseExpression()
        try ensureNoUncoveredInits()
        try expectSemicolonOrASI()
        return .returnStmt(e)
    }

    @inline(never)
    private mutating func parseThrowStmt() throws -> Stmt {
        let throwLine = current.line
        advance()
        if current.kind == .semicolon || current.kind == .eof || current.line != throwLine {
            throw CompileError.parseError("Illegal newline after throw", current.line, current.col)
        }
        let e = try parseExpression()
        try ensureNoUncoveredInits()
        try expectSemicolonOrASI()
        return .throwStmt(e)
    }

    private mutating func parseBlock(
        extraLexNames: Set<String> = [],
        checkExtraAgainstVar: Bool = true,
        isFunctionBody: Bool = false
    ) throws -> [Stmt] {
        let prevAllowIn = allowIn
        allowIn = true
        defer { allowIn = prevAllowIn }
        let openTok = try expect(.lBrace, "'{'")
        var stmts: [Stmt] = []
        while current.kind != .rBrace && current.kind != .eof {
            if recordSourcePositions { stmts.append(sourcePosMarker) }
            stmts.append(try parseStatement(allowLexDecl: true, allowFuncDecl: true, allowUsingDecl: true))
        }
        try expect(.rBrace, "'}'")
        try validateScopeDeclarations(
            stmts,
            isFunctionOrScript: isFunctionBody,
            extraLexNames: extraLexNames,
            checkExtraAgainstVar: checkExtraAgainstVar,
            line: openTok.line,
            col: openTok.col
        )
        return lowerUsingBlock(stmts)
    }

    private mutating func parseBindingPattern(declKind: VarDeclKind?) throws -> BindingPattern {
        try checkStack()
        if match(.lBracket) {
            let prevAllowIn = allowIn
            allowIn = true
            defer { allowIn = prevAllowIn }
            var elems: [(BindingPattern?, Expr?)] = []
            var rest: BindingPattern? = nil
            while current.kind != .rBracket && current.kind != .eof {
                if match(.comma) {
                    elems.append((nil, nil))
                    continue
                }
                if match(.ellipsis) {
                    rest = try parseBindingPattern(declKind: declKind)
                    if current.kind == .comma {
                        throw CompileError.parseError("Rest element may not have a trailing comma", current.line, current.col)
                    }
                    break
                }
                let pat = try parseBindingPattern(declKind: declKind)
                var def: Expr? = nil
                if match(.assign) {
                    def = try parseAssignment()
                }
                elems.append((pat, def))
                if !match(.comma) { break }
            }
            try expect(.rBracket, "']'")
            return .array(elems, rest: rest)
        }
        if match(.lBrace) {
            let prevAllowIn = allowIn
            allowIn = true
            defer { allowIn = prevAllowIn }
            var props: [(keyExpr: Expr, staticKey: String?, target: BindingPattern, defaultExpr: Expr?)] = []
            var rest: String? = nil
            while current.kind != .rBrace && current.kind != .eof {
                if match(.ellipsis) {
                    let rTok = current
                    let rName = try expectIdent("rest property name")
                    if declKind != nil && inStrictMode && (rName == "eval" || rName == "arguments") {
                        throw CompileError.parseError("Unexpected '\(rName)' in strict mode", rTok.line, rTok.col)
                    }
                    if (declKind == .letKind || declKind == .constKind) && rName == "let" {
                        throw CompileError.parseError("let is disallowed as a lexically bound name", rTok.line, rTok.col)
                    }
                    rest = rName
                    if current.kind == .comma {
                        throw CompileError.parseError("Rest element may not have a trailing comma", current.line, current.col)
                    }
                    break
                }
                if match(.lBracket) {
                    let keyExpr = try parseAssignment()
                    try ensureNoUncoveredInits()
                    try expect(.rBracket, "']'")
                    try expect(.colon, "':'")
                    let target = try parseBindingPattern(declKind: declKind)
                    var def: Expr? = nil
                    if match(.assign) {
                        def = try parseAssignment()
                        try ensureNoUncoveredInits()
                    }
                    props.append((keyExpr, nil, target, def))
                } else {
                    let keyTok = current
                    let keyName = try parsePropertyName()
                    let target: BindingPattern
                    var def: Expr? = nil
                    if match(.colon) {
                        target = try parseBindingPattern(declKind: declKind)
                        if match(.assign) {
                            def = try parseAssignment()
                            try ensureNoUncoveredInits()
                        }
                    } else {
                        try expectShorthandIdent(tok: keyTok, keyName: keyName, declKind: declKind)
                        target = .ident(keyName)
                        if match(.assign) {
                            def = try parseAssignment()
                            try ensureNoUncoveredInits()
                        }
                    }
                    props.append((.string(keyName), keyName, target, def))
                }
                if !match(.comma) { break }
            }
            try expect(.rBrace, "'}'")
            return .object(props, rest: rest)
        }
        let tok = current
        let name = try expectIdent("variable name")
        if declKind != nil && inStrictMode && (name == "eval" || name == "arguments") {
            throw CompileError.parseError("Unexpected '\(name)' in strict mode", tok.line, tok.col)
        }
        if (declKind == .letKind || declKind == .constKind) && name == "let" {
            throw CompileError.parseError("let is disallowed as a lexically bound name", tok.line, tok.col)
        }
        return .ident(name)
    }

    private mutating func desugarBinding(_ pat: BindingPattern, from srcExpr: Expr, isDecl: Bool, declKind: VarDeclKind = .varKind) -> [Stmt] {
        switch pat {
        case .ident(let name):
            if isDecl {
                return [.varDecl(kind: declKind, name: name, initExpr: Self.inferName(srcExpr, name: name))]
            } else {
                return [.expr(.assign(.identifier(name), .assign, Self.inferName(srcExpr, name: name)))]
            }
        case .array(let elems, let rest):
            // ES6 IteratorDestructuringAssignmentEvaluation: GetIterator -> cached next -> IteratorClose on abrupt/normal exit
            let depth = bindingDepth
            bindingDepth += 1
            defer { bindingDepth -= 1 }
            let iterTmp = "__ch_bit\(depth)"
            let nextTmp = "__ch_bnx\(depth)"
            let doneTmp = "__ch_bdn\(depth)"
            let errTmp = "__ch_bie\(depth)"
            let iterId = Expr.identifier(iterTmp)
            let nextId = Expr.identifier(nextTmp)
            let doneId = Expr.identifier(doneTmp)

            var stmts: [Stmt] = [
                .varDecl(kind: .varKind, name: iterTmp, initExpr: .call(.identifier("__ch_get_iter"), [srcExpr])),
                .varDecl(kind: .varKind, name: nextTmp, initExpr: .member(iterId, "next")),
                .varDecl(kind: .varKind, name: doneTmp, initExpr: .bool(false)),
            ]

            var tryStmts: [Stmt] = []
            for (subPat, defExpr) in elems {
                let itemTmp = "__ch_bel\(depth)"
                let stepTmp = "__ch_bst\(depth)"
                tryStmts.append(.varDecl(kind: .varKind, name: itemTmp, initExpr: .undefined))
                // A hole does not read `value`.
                let readValue: [Stmt] = subPat == nil ? [] : [.expr(.assign(.identifier(itemTmp), .assign, .member(.identifier(stepTmp), "value")))]
                // done = true during the step: when next(), step.done, or step.value throws, the iterator does not close.
                tryStmts.append(.ifStmt(
                    cond: .unary(.not, doneId),
                    thenBranch: .block([
                        .expr(.assign(doneId, .assign, .bool(true))),
                        .varDecl(kind: .varKind, name: stepTmp, initExpr: .call(.identifier("__ch_iter_step"), [iterId, nextId])),
                        .ifStmt(
                            cond: .unary(.not, .member(.identifier(stepTmp), "done")),
                            thenBranch: .block(readValue + [.expr(.assign(doneId, .assign, .bool(false)))]),
                            elseBranch: nil
                        ),
                    ]),
                    elseBranch: nil
                ))
                guard let subPat else { continue } // elision advances iterator without binding
                if let defExpr {
                    let cond = Expr.binary(.strictEq, .identifier(itemTmp), .undefined)
                    let namedDef: Expr = {
                        if case .ident(let n) = subPat { return Self.inferName(defExpr, name: n) }
                        return defExpr
                    }()
                    tryStmts.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(itemTmp), .assign, namedDef)), elseBranch: nil))
                }
                tryStmts.append(contentsOf: desugarBinding(subPat, from: .identifier(itemTmp), isDecl: isDecl, declKind: declKind))
            }

            if let rest {
                let restTmp = "__ch_brs\(depth)"
                let stepTmp = "__ch_bst\(depth)"
                let itemTmp = "__ch_bel\(depth)"
                tryStmts.append(.varDecl(kind: .varKind, name: restTmp, initExpr: .array([])))
                tryStmts.append(.whileStmt(
                    cond: .unary(.not, doneId),
                    body: .block([
                        .expr(.assign(doneId, .assign, .bool(true))),
                        .varDecl(kind: .varKind, name: stepTmp, initExpr: .call(.identifier("__ch_iter_step"), [iterId, nextId])),
                        .ifStmt(
                            cond: .unary(.not, .member(.identifier(stepTmp), "done")),
                            thenBranch: .block([
                                .varDecl(kind: .varKind, name: itemTmp, initExpr: .member(.identifier(stepTmp), "value")),
                                .expr(.assign(doneId, .assign, .bool(false))),
                                .expr(.call(.identifier("__ch_array_push"), [.identifier(restTmp), .identifier(itemTmp)])),
                            ]),
                            elseBranch: nil
                        ),
                    ])
                ))
                tryStmts.append(contentsOf: desugarBinding(rest, from: .identifier(restTmp), isDecl: isDecl, declKind: declKind))
            }

            stmts.append(.tryCatch(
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
                ],
                keepOuterScope: true
            ))
            // One statement for the compiler, which can add direct reads for arrays (ArrayPatternDeclaration).
            return isDecl ? [.seq(stmts)] : stmts
        case .object(let props, let rest):
            let depth = bindingDepth
            bindingDepth += 1
            defer { bindingDepth -= 1 }
            let tmp = "__ch_bobj\(depth)"
            var stmts: [Stmt] = [.varDecl(kind: .varKind, name: tmp, initExpr: .call(.identifier("__ch_require_obj"), [srcExpr]))]
            let srcId = Expr.identifier(tmp)
            var excluded: [Expr] = []
            for (propIdx, (keyExpr, staticKey, target, defExpr)) in props.enumerated() {
                let propExpr: Expr
                if let sk = staticKey {
                    propExpr = .member(srcId, sk)
                    excluded.append(.string(sk))
                } else {
                    // One temporary per computed key: a rest element reads all of them at the end.
                    let kTmp = "__ch_bk\(depth)_\(propIdx)"
                    stmts.append(.varDecl(kind: .varKind, name: kTmp, initExpr: .call(.identifier("__ch_to_prop_key"), [keyExpr])))
                    propExpr = .index(srcId, .identifier(kTmp))
                    excluded.append(.identifier(kTmp))
                }
                if let defExpr {
                    let valTmp = "__ch_bv\(depth)"
                    let namedDef: Expr = {
                        if case .ident(let n) = target { return Self.inferName(defExpr, name: n) }
                        return defExpr
                    }()
                    if isDecl && declKind == .varKind, case .ident(let n) = target {
                        stmts.append(.varDecl(kind: .varKind, name: valTmp, initExpr: nil))
                        let rhsExpr = Expr.sequence([
                            .assign(.identifier(valTmp), .assign, propExpr),
                            .ternary(
                                .binary(.strictEq, .identifier(valTmp), .undefined),
                                namedDef,
                                .identifier(valTmp)
                            ),
                        ])
                        stmts.append(.varDecl(kind: .varKind, name: n, initExpr: rhsExpr))
                    } else {
                        stmts.append(.varDecl(kind: .varKind, name: valTmp, initExpr: propExpr))
                        let cond = Expr.binary(.strictEq, .identifier(valTmp), .undefined)
                        stmts.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(valTmp), .assign, namedDef)), elseBranch: nil))
                        stmts.append(contentsOf: desugarBinding(target, from: .identifier(valTmp), isDecl: isDecl, declKind: declKind))
                    }
                } else {
                    stmts.append(contentsOf: desugarBinding(target, from: propExpr, isDecl: isDecl, declKind: declKind))
                }
            }
            if let rest {
                let restCall = Expr.call(.identifier("__ch_obj_rest"), [srcId, .array(excluded)])
                if isDecl {
                    stmts.append(.varDecl(kind: declKind, name: rest, initExpr: restCall))
                } else {
                    stmts.append(.expr(.assign(.identifier(rest), .assign, restCall)))
                }
            }
            return stmts
        }
    }

    mutating func parseVarDecl(consumeSemi: Bool) throws -> Stmt {
        let declTok = advance() // let / const / var
        let declKind: VarDeclKind = {
            switch declTok.kind {
            case .kwLet: return .letKind
            case .kwConst: return .constKind
            default: return .varKind
            }
        }()
        var decls: [Stmt] = []
        repeat {
            if current.kind == .lBracket || current.kind == .lBrace {
                let pat = try parseBindingPattern(declKind: declKind)
                if isTypeScript {
                    _ = match(.bang)
                    try skipOptionalTSTypeAnnotation()
                }
                try expect(.assign, "'=' after destructuring pattern")
                let initExpr = try parseAssignment()
                try ensureNoUncoveredInits()
                decls.append(contentsOf: desugarBinding(pat, from: initExpr, isDecl: true, declKind: declKind))
            } else {
                let nameTok = current
                let name = try expectIdent("variable name")
                if inStrictMode && (name == "eval" || name == "arguments") {
                    throw CompileError.parseError("Unexpected '\(name)' in strict mode", nameTok.line, nameTok.col)
                }
                if (declKind == .letKind || declKind == .constKind) && name == "let" {
                    throw CompileError.parseError("let is disallowed as a lexically bound name", nameTok.line, nameTok.col)
                }
                if isTypeScript {
                    _ = match(.bang)
                    try skipOptionalTSTypeAnnotation()
                }
                var initExpr: Expr? = nil
                if match(.assign) {
                    initExpr = Self.inferName(try parseAssignment(), name: name)
                    try ensureNoUncoveredInits()
                } else if declKind == .constKind {
                    throw CompileError.parseError("Missing initializer in const declaration", nameTok.line, nameTok.col)
                }
                decls.append(.varDecl(kind: declKind, name: name, initExpr: initExpr))
            }
        } while match(.comma)
        if consumeSemi { try expectSemicolonOrASI() }
        return decls.count == 1 ? decls[0] : .seq(decls)
    }

    private struct ParamListResult {
        let params: [String]
        let paramHints: [TypeHint]
        let formalLength: Int
        let restParam: String?
        let preamble: [Stmt]
        let boundNames: [String]
        let isSimple: Bool
        let hasDuplicates: Bool
        let paramProps: [String]

        func makeTypeHints(returnType: TypeHint) -> FunctionTypeHints? {
            let h = FunctionTypeHints(params: paramHints, returnType: returnType)
            return h.isEmpty ? nil : h
        }
    }

    private enum ParamItem {
        case simple(name: String, defaultExpr: Expr?, typeHint: TypeHint)
        case pattern(paramName: String, pat: BindingPattern, defaultExpr: Expr?)
        case restIdent(name: String)
        case restPattern(paramName: String, pat: BindingPattern)
    }

    private mutating func parseParamList(disallowDuplicates: Bool = false, allowParamProps: Bool = false) throws -> ParamListResult {
        let prevAllowIn = allowIn
        allowIn = true
        defer { allowIn = prevAllowIn }
        let openTok = try expect(.lParen, "'('")
        // Each item with the position of its default value or pattern.
        var items: [(item: ParamItem, position: Stmt)] = []
        var formalLength: Int? = nil
        var paramCount = 0
        var allBoundNames: [String] = []
        var seenNames: Set<String> = []
        var hasComplexParam = false
        var hasDuplicates = false
        var paramProps: [String] = []

        if current.kind != .rParen {
            repeat {
                if current.kind == .rParen { break } // trailing comma
                // TypeScript fake `this: Type` parameter (stripped completely)
                if isTypeScript && paramCount == 0 && items.isEmpty && current.kind == .kwThis {
                    advance() // this
                    try skipOptionalTSTypeAnnotation()
                    continue
                }
                if match(.ellipsis) {
                    hasComplexParam = true
                    if formalLength == nil { formalLength = paramCount }
                    if current.kind == .lBracket || current.kind == .lBrace {
                        let position = sourcePosMarker
                        let pat = try parseBindingPattern(declKind: .varKind)
                        var names: [String] = []
                        collectBindingNames(pat, into: &names)
                        for n in names {
                            allBoundNames.append(n)
                            if !seenNames.insert(n).inserted { hasDuplicates = true }
                        }
                        if isTypeScript {
                            try skipOptionalTSTypeAnnotation()
                        }
                        let rName = freshTemp("__ch_rest")
                        items.append((.restPattern(paramName: rName, pat: pat), position))
                    } else {
                        let rTok = current
                        let rName = try expectIdent("rest parameter name")
                        if inStrictMode && (rName == "eval" || rName == "arguments") {
                            throw CompileError.parseError("Unexpected '\(rName)' in strict mode", rTok.line, rTok.col)
                        }
                        if isTypeScript {
                            try skipOptionalTSTypeAnnotation()
                        }
                        allBoundNames.append(rName)
                        if !seenNames.insert(rName).inserted { hasDuplicates = true }
                        items.append((.restIdent(name: rName), sourcePosMarker))
                    }
                    if current.kind == .assign {
                        throw CompileError.parseError("Rest parameter may not have a default initializer", current.line, current.col)
                    }
                    if current.kind == .comma {
                        throw CompileError.parseError("Rest parameter must be last formal parameter", current.line, current.col)
                    }
                    break
                }
                if current.kind == .lBracket || current.kind == .lBrace {
                    hasComplexParam = true
                    let position = sourcePosMarker
                    let pat = try parseBindingPattern(declKind: .varKind)
                    var names: [String] = []
                    collectBindingNames(pat, into: &names)
                    for n in names {
                        allBoundNames.append(n)
                        if !seenNames.insert(n).inserted { hasDuplicates = true }
                    }
                    if isTypeScript {
                        _ = match(.question)
                        try skipOptionalTSTypeAnnotation()
                    }
                    let pName = freshTemp("__ch_p")
                    var def: Expr? = nil
                    if match(.assign) {
                        if formalLength == nil { formalLength = paramCount }
                        def = try parseAssignment()
                        try ensureNoUncoveredInits()
                    }
                    paramCount += 1
                    items.append((.pattern(paramName: pName, pat: pat, defaultExpr: def), position))
                } else {
                    var isParamProp = false
                    if isTypeScript && allowParamProps {
                        while isTSParamPropertyModifier() {
                            isParamProp = true
                            advance()
                        }
                    }
                    let pTok = current
                    let pName = try expectIdent("parameter name")
                    if inStrictMode && (pName == "eval" || pName == "arguments") {
                        throw CompileError.parseError("Unexpected '\(pName)' in strict mode", pTok.line, pTok.col)
                    }
                    var paramHint: TypeHint = .any
                    if isTypeScript {
                        let isOptional = match(.question)
                        let parsedHint = try parseOptionalTSTypeAnnotationHint()
                        if !isOptional {
                            paramHint = parsedHint
                        }
                    }
                    if isParamProp {
                        paramProps.append(pName)
                    }
                    allBoundNames.append(pName)
                    if !seenNames.insert(pName).inserted { hasDuplicates = true }
                    var def: Expr? = nil
                    var position = sourcePosMarker
                    if match(.assign) {
                        position = sourcePosMarker
                        hasComplexParam = true
                        paramHint = .any
                        if formalLength == nil { formalLength = paramCount }
                        def = Self.inferName(try parseAssignment(), name: pName)
                        try ensureNoUncoveredInits()
                    }
                    paramCount += 1
                    items.append((.simple(name: pName, defaultExpr: def, typeHint: paramHint), position))
                }
            } while match(.comma)
        }
        try expect(.rParen, "')'")
        if hasDuplicates && (disallowDuplicates || hasComplexParam || inStrictMode) {
            throw CompileError.parseError("Duplicate parameter name not allowed in this context", openTok.line, openTok.col)
        }

        var params: [String] = []
        var paramHints: [TypeHint] = []
        var restParam: String? = nil
        var preamble: [Stmt] = []
        var uninit = Set(allBoundNames)
        for (item, position) in items {
            let firstStmt = preamble.count
            // An error in a default value or a pattern is an error of the parameter, not of the first
            // statement of the body.
            // @ref LLP 0001#source-positions-and-debugger-markers -- code without an entry gets the position of the next statement
            defer { if recordSourcePositions && preamble.count > firstStmt { preamble.insert(position, at: firstStmt) } }
            switch item {
            case .simple(let name, let def, let typeHint):
                params.append(name)
                paramHints.append(typeHint)
                if let def {
                    let rwDef = Self.rewriteParamTDZ(def, uninitialized: uninit)
                    let cond = Expr.binary(.strictEq, .identifier(name), .undefined)
                    preamble.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(name), .assign, rwDef)), elseBranch: nil))
                }
                uninit.remove(name)
            case .pattern(let pName, let pat, let def):
                params.append(pName)
                paramHints.append(.any)
                if let def {
                    let rwDef = Self.rewriteParamTDZ(def, uninitialized: uninit)
                    let cond = Expr.binary(.strictEq, .identifier(pName), .undefined)
                    preamble.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(pName), .assign, rwDef)), elseBranch: nil))
                }
                let rwPat = Self.rewriteBindingTDZ(pat, uninit: &uninit)
                preamble.append(contentsOf: desugarBinding(rwPat, from: .identifier(pName), isDecl: true))
            case .restIdent(let name):
                restParam = name
                uninit.remove(name)
            case .restPattern(let rName, let pat):
                restParam = rName
                let rwPat = Self.rewriteBindingTDZ(pat, uninit: &uninit)
                preamble.append(contentsOf: desugarBinding(rwPat, from: .identifier(rName), isDecl: true))
            }
        }
        return ParamListResult(
            params: params,
            paramHints: paramHints,
            formalLength: formalLength ?? params.count,
            restParam: restParam,
            preamble: preamble,
            boundNames: allBoundNames,
            isSimple: !hasComplexParam,
            hasDuplicates: hasDuplicates,
            paramProps: paramProps
        )
    }

    mutating func parseFuncDecl(isAsync: Bool = false) throws -> Stmt {
        try checkStack()
        let startTok = isAsync ? previous : current
        let fnTok = advance() // function
        let isGen = match(.star)
        let nameTok = current
        let name = try expectIdent("function name")
        if inStrictMode && (name == "eval" || name == "arguments") {
            throw CompileError.parseError("Unexpected '\(name)' in strict mode", nameTok.line, nameTok.col)
        }
        if isTypeScript {
            try skipTSTypeParameters()
        }
        let prevAsync = asyncDepth
        let prevInAsyncParams = inAsyncParams
        let prevGen = generatorDepth
        let prevInGenParams = inGeneratorParams
        let prevStrict = inStrictMode
        let prevLoop = loopDepth
        let prevSwitch = switchDepth
        let prevLabels = activeLabels
        let prevSuperCall = allowSuperCall
        let prevSuperProp = allowSuperProp
        let prevStatic = inStaticBlock
        asyncDepth = 0
        inAsyncParams = isAsync
        generatorDepth = 0
        inGeneratorParams = isGen
        inStaticBlock = false
        allowSuperCall = false
        allowSuperProp = false
        defer {
            asyncDepth = prevAsync
            inAsyncParams = prevInAsyncParams
            generatorDepth = prevGen
            inGeneratorParams = prevInGenParams
            inStrictMode = prevStrict
            loopDepth = prevLoop
            switchDepth = prevSwitch
            activeLabels = prevLabels
            allowSuperCall = prevSuperCall
            allowSuperProp = prevSuperProp
            inStaticBlock = prevStatic
        }
        nonArrowFunctionDepth += 1
        defer { nonArrowFunctionDepth -= 1 }
        let paramRes = try parseParamList()
        var returnHint: TypeHint = .any
        if isTypeScript && match(.colon) {
            returnHint = try parseTSReturnTypeHint(allowFunctionType: true)
        }
        if isTypeScript && current.kind != .lBrace {
            // Bodyless TypeScript function overload signature
            try expectSemicolonOrASI()
            return .block([])
        }
        if !isAsync && !isGen, case .lazyBody(let fnStart, let fnEnd, let fnLine, let fnCol, let fnEndLine, let hasUSD) = current.kind {
            if hasUSD && !paramRes.isSimple {
                throw CompileError.parseError("Illegal 'use strict' directive in function with non-simple parameter list", fnTok.line, fnTok.col)
            }
            let bodyStrict = inStrictMode || hasUSD
            if bodyStrict {
                if paramRes.hasDuplicates {
                    throw CompileError.parseError("Duplicate parameter name not allowed in this context", fnTok.line, fnTok.col)
                }
                try validateStrictIdentifier(name, isBinding: true, line: nameTok.line, col: nameTok.col)
                for p in paramRes.boundNames {
                    try validateStrictIdentifier(p, isBinding: true, line: fnTok.line, col: fnTok.col)
                }
            }
            advance()
            let desc = LazyFunctionDesc(
                fnByteStart: UInt32(fnStart),
                fnByteEnd: UInt32(fnEnd),
                startLine: UInt32(fnLine),
                startCol: UInt32(fnCol),
                endLine: UInt32(fnEndLine),
                isStrictEnclosing: inStrictMode,
                bodyHasUseStrict: hasUSD,
                isFuncDecl: true,
                isTypeScript: isTypeScript
            )
            return .funcDecl(
                name: name,
                params: paramRes.params,
                formalLength: paramRes.formalLength,
                restParam: paramRes.restParam,
                body: [.lazyBody(desc)],
                isNonConstructor: false,
                hasNonSimpleParams: !paramRes.isSimple,
                generatorKind: 0,
                typeHints: paramRes.makeTypeHints(returnType: returnHint),
                source: sourceSpan(from: startTok)
            )
        }
        let bodyHasUSD = current.kind == .lBrace && peekBodyHasUseStrict(at: pos + 1)
        if bodyHasUSD && !paramRes.isSimple {
            throw CompileError.parseError("Illegal 'use strict' directive in function with non-simple parameter list", fnTok.line, fnTok.col)
        }
        let bodyStrict = inStrictMode || bodyHasUSD
        if bodyStrict {
            if paramRes.hasDuplicates {
                throw CompileError.parseError("Duplicate parameter name not allowed in this context", fnTok.line, fnTok.col)
            }
            try validateStrictIdentifier(name, isBinding: true, line: nameTok.line, col: nameTok.col)
            for p in paramRes.boundNames {
                try validateStrictIdentifier(p, isBinding: true, line: fnTok.line, col: fnTok.col)
            }
        }
        inAsyncParams = false
        inGeneratorParams = false
        asyncDepth = isAsync ? 1 : 0
        generatorDepth = isGen ? 1 : 0
        inStrictMode = bodyStrict
        loopDepth = 0
        switchDepth = 0
        activeLabels = []
        functionDepth += 1
        defer { functionDepth -= 1 }
        let blockBody = try parseBlock(
            extraLexNames: Set(paramRes.boundNames),
            checkExtraAgainstVar: false,
            isFunctionBody: true
        )
        let body: [Stmt]
        if isGen {
            body = ResumableFunctions.lowerGenerator(preamble: paramRes.preamble, body: blockBody, isAsync: isAsync)
        } else if isAsync {
            body = ResumableFunctions.lowerAsync(preamble: paramRes.preamble, body: blockBody)
        } else if !paramRes.preamble.isEmpty {
            body = paramRes.preamble + [.varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil)] + blockBody
        } else {
            body = blockBody
        }
        return .funcDecl(
            name: name,
            params: paramRes.params,
            formalLength: paramRes.formalLength,
            restParam: paramRes.restParam,
            body: body,
            isNonConstructor: isAsync || isGen,
            hasNonSimpleParams: !paramRes.isSimple,
            generatorKind: isGen ? (isAsync ? 2 : 1) : (isAsync ? 3 : 0),
            typeHints: paramRes.makeTypeHints(returnType: returnHint),
            source: sourceSpan(from: startTok)
        )
    }

    enum ParsedDecorator {
        case value(Expr)
        case member(base: Expr, prop: String)
        case privateMember(base: Expr, priv: String)

        func toPairExpr() -> Expr {
            switch self {
            case .value(let e):
                return .array([.undefined, e])
            case .member(let base, let prop):
                return .call(.identifier("__ch_dec_member"), [base, .string(prop)])
            case .privateMember(let base, let priv):
                if case .identifier(let id) = base {
                    return .array([.identifier(id), .privateMember(.identifier(id), priv)])
                }
                let helper = Expr.functionExpr(
                    name: nil,
                    params: ["$t"],
                    body: [.returnStmt(.array([.identifier("$t"), .privateMember(.identifier("$t"), priv)]))],
                    isArrow: true,
                    isNonConstructor: true
                )
                return .call(helper, [base])
            }
        }
    }

    private struct DecoratedElementSpec {
        let kind: String
        let keyExpr: Expr
        let isStatic: Bool
        let isPrivate: Bool
        let fieldIdx: Int?
        let decorators: [ParsedDecorator]
    }

    mutating func parseDecoratorList() throws -> [ParsedDecorator] {
        try checkStack()
        var decs: [ParsedDecorator] = []
        while match(.at) {
            if match(.lParen) {
                let prevAllowIn = allowIn
                allowIn = true
                let expr: Expr
                do {
                    expr = try parseExpression()
                    try ensureNoUncoveredInits()
                    try expect(.rParen, "')'")
                } catch {
                    allowIn = prevAllowIn
                    throw error
                }
                allowIn = prevAllowIn
                decs.append(.value(expr))
                continue
            }
            let headTok = current
            let headName: String
            switch current.kind {
            case .kwUndefined:
                advance(); headName = "undefined"
            case .kwLet where !inStrictMode:
                advance(); headName = "let"
            case .identifier(let s):
                if isIllegalIdent(s, escaped: current.escaped) {
                    throw CompileError.parseError("Unexpected reserved word '\(s)' in decorator", headTok.line, headTok.col)
                }
                advance(); headName = s
            default:
                throw CompileError.parseError("Expected decorator expression after '@'", headTok.line, headTok.col)
            }
            var curExpr: Expr = .identifier(headName)
            var lastBase: Expr? = nil
            var lastProp: String? = nil
            var lastPriv: String? = nil
            while match(.dot) {
                if case .privateIdent(let pName) = current.kind {
                    advance()
                    lastBase = curExpr
                    lastProp = nil
                    lastPriv = pName
                    curExpr = .privateMember(curExpr, pName)
                } else {
                    let prop = try parseIdentifierName()
                    lastBase = curExpr
                    lastProp = prop
                    lastPriv = nil
                    curExpr = .member(curExpr, prop)
                }
            }
            if match(.lParen) {
                let args = try parseCallArgs()
                decs.append(.value(.call(curExpr, args)))
            } else if let base = lastBase, let prop = lastProp {
                decs.append(.member(base: base, prop: prop))
            } else if let base = lastBase, let priv = lastPriv {
                decs.append(.privateMember(base: base, priv: priv))
            } else {
                decs.append(.value(curExpr))
            }
        }
        return decs
    }

    private mutating func parseClassTail(requireName: Bool, stateVar: String? = nil) throws -> (
        name: String?,
        superClass: Expr?,
        constructor: ClassMethod?,
        methods: [ClassMethod],
        fields: [ClassField],
        staticBlocks: [[Stmt]],
        elemDecorators: [DecoratedElementSpec],
        computedKeyDecls: [(name: String, expr: Expr)]
    ) {
        try checkStack()
        let prevStrict = inStrictMode
        inStrictMode = true
        defer { inStrictMode = prevStrict }

        var name: String? = nil
        if requireName {
            let nTok = current
            let n = try expectIdent("class name")
            try validateStrictIdentifier(n, isBinding: true, line: nTok.line, col: nTok.col)
            name = n
        } else if case .identifier(let s) = current.kind, !isIllegalIdent(s, escaped: current.escaped) {
            try validateStrictIdentifier(s, isBinding: true, line: current.line, col: current.col)
            name = s
            advance()
        }
        if isTypeScript {
            try skipTSTypeParameters()
        }
        var superClass: Expr? = nil
        if match(.kwExtends) {
            superClass = try parseCallOrMember(allowCall: true)
            if isTypeScript && current.kind == .lt {
                try skipTSTypeArguments()
            }
            try ensureNoUncoveredInits()
        }
        if isTypeScript {
            try skipTSImplementsClause()
        }
        try expect(.lBrace, "'{'")
        let prevAllowIn = allowIn
        allowIn = true
        classDepth += 1
        defer {
            allowIn = prevAllowIn
            classDepth -= 1
        }

        var ctor: ClassMethod? = nil
        var methods: [ClassMethod] = []
        var fields: [ClassField] = []
        var staticBlocks: [[Stmt]] = []
        var elemDecorators: [DecoratedElementSpec] = []
        var computedKeyDecls: [(name: String, expr: Expr)] = []
        var nextDecFieldIdx = 0
        let decStateName = stateVar ?? freshTemp("$ch_ds")
        // Track declared private names in this class: name -> (isStatic, kindMask: 1=field/method, 2=getter, 4=setter)
        var declaredPrivates: [String: (isStatic: Bool, mask: UInt8)] = [:]

        func registerPrivate(_ pName: String, isStatic: Bool, mask: UInt8, line: Int, col: Int) throws {
            if pName == "#constructor" {
                throw CompileError.parseError("Classes may not have a private element named '#constructor'", line, col)
            }
            if let existing = declaredPrivates[pName] {
                // Only valid duplicate is a getter + setter pair with matching `isStatic`
                if existing.isStatic == isStatic && ((existing.mask == 2 && mask == 4) || (existing.mask == 4 && mask == 2)) {
                    declaredPrivates[pName] = (isStatic, existing.mask | mask)
                    return
                }
                throw CompileError.parseError("Identifier '\(pName)' has already been declared", line, col)
            }
            declaredPrivates[pName] = (isStatic, mask)
        }

        while current.kind != .rBrace && current.kind != .eof {
            if match(.semicolon) { continue }
            let elemTok = current
            let elemDecs = current.kind == .at ? try parseDecoratorList() : []
            var isStatic = false
            var isTSAbstractMember = false
            var isTSDeclareMember = false
            if isTypeScript {
                while isTSClassMemberModifier() {
                    if case .identifier(let mod) = current.kind {
                        if mod == "static" { isStatic = true }
                        else if mod == "abstract" { isTSAbstractMember = true }
                        else if mod == "declare" { isTSDeclareMember = true }
                    }
                    advance()
                }
            }
            if !isStatic, case .identifier("static") = current.kind, !current.escaped,
               peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon && peek(1).kind != .rBrace &&
               (!isTypeScript || (peek(1).kind != .colon && peek(1).kind != .question && peek(1).kind != .bang && peek(1).kind != .lt)) {
                isStatic = true
                advance()
                // Static initialization block: `static { ... }`
                if current.kind == .lBrace {
                    if !elemDecs.isEmpty {
                        throw CompileError.parseError("Decorators are not valid on class static initialization blocks", elemTok.line, elemTok.col)
                    }
                    let prevFn = functionDepth
                    let prevAsync = asyncDepth
                    let prevInAsyncParams = inAsyncParams
                    let prevGen = generatorDepth
                    let prevInGenParams = inGeneratorParams
                    let prevStatic = inStaticBlock
                    let prevSuperCall = allowSuperCall
                    let prevSuperProp = allowSuperProp
                    let prevLoop = loopDepth
                    let prevSwitch = switchDepth
                    let prevLabels = activeLabels
                    functionDepth = 0
                    asyncDepth = 0
                    inAsyncParams = false
                    generatorDepth = 0
                    inGeneratorParams = false
                    inStaticBlock = true
                    allowSuperCall = false
                    allowSuperProp = true
                    loopDepth = 0
                    switchDepth = 0
                    activeLabels = []
                    let blockBody: [Stmt]
                    do {
                        blockBody = try parseBlock(isFunctionBody: true)
                    } catch {
                        functionDepth = prevFn; asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
                        generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                        inStaticBlock = prevStatic; allowSuperCall = prevSuperCall; allowSuperProp = prevSuperProp
                        loopDepth = prevLoop; switchDepth = prevSwitch; activeLabels = prevLabels
                        throw error
                    }
                    functionDepth = prevFn; asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
                    generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                    inStaticBlock = prevStatic; allowSuperCall = prevSuperCall; allowSuperProp = prevSuperProp
                    loopDepth = prevLoop; switchDepth = prevSwitch; activeLabels = prevLabels
                    if Self.stmtsContainDirectArguments(blockBody) {
                        throw CompileError.parseError("'arguments' is not allowed in class static initialization blocks", elemTok.line, elemTok.col)
                    }
                    let sbIdx = staticBlocks.count
                    staticBlocks.append(blockBody)
                    fields.append(ClassField(name: nil, keyExpr: nil, isPrivate: false, isStatic: true, initExpr: nil, staticBlockIndex: sbIdx))
                    continue
                }
            }

            // TypeScript class index signature: `[key: string]: Type;`
            if isTypeScript && isTSClassIndexSignatureStart() {
                advance() // '['
                while current.kind != .rBracket && current.kind != .eof { advance() }
                try expect(.rBracket, "']'")
                try skipOptionalTSTypeAnnotation()
                _ = match(.semicolon)
                continue
            }

            // Stage 3 `accessor [no LineTerminator here] ClassElementName Initializer_opt`
            var isAutoAccessor = false
            if case .identifier("accessor") = current.kind, !current.escaped,
               peek(1).line == current.line,
               peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon && peek(1).kind != .rBrace &&
               (!isTypeScript || (peek(1).kind != .colon && peek(1).kind != .question && peek(1).kind != .bang && peek(1).kind != .lt)) {
                isAutoAccessor = true
                advance()
            }

            let methodStartTok = current
            var memberKind: ClassMemberKind = .method
            var isMethodAsync = false
            var isMethodGen = false
            if !isAutoAccessor {
                if case .identifier(let mod) = current.kind, !current.escaped, (mod == "get" || mod == "set"),
                   peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon && peek(1).kind != .rBrace && peek(1).kind != .star &&
                   (!isTypeScript || (peek(1).kind != .colon && peek(1).kind != .question && peek(1).kind != .bang && peek(1).kind != .lt)) {
                    memberKind = (mod == "get") ? .getter : .setter
                    advance()
                } else {
                    if case .identifier("async") = current.kind, !current.escaped,
                       peek(1).line == current.line,
                       peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon && peek(1).kind != .rBrace &&
                       (!isTypeScript || (peek(1).kind != .colon && peek(1).kind != .question && peek(1).kind != .bang && peek(1).kind != .lt)) {
                        isMethodAsync = true
                        advance()
                    }
                    if match(.star) {
                        isMethodGen = true
                    }
                }
            }

            let keyTok = current
            var staticName: String? = nil
            var keyExpr: Expr? = nil
            var isPrivate = false

            if case .privateIdent(let pName) = current.kind {
                isPrivate = true
                staticName = pName
                advance()
            } else if match(.lBracket) {
                keyExpr = try parseAssignment()
                try ensureNoUncoveredInits()
                try expect(.rBracket, "']'")
            } else {
                staticName = try parsePropertyName()
            }

            if isTypeScript {
                _ = match(.question) || match(.bang)
                if current.kind == .lt {
                    try skipTSTypeParameters()
                }
            }

            if current.kind == .lParen {
                if isAutoAccessor {
                    throw CompileError.parseError("Unexpected '(' after accessor field", current.line, current.col)
                }
                let isCtor = !isStatic && !isPrivate && staticName == "constructor" && memberKind == .method && !isMethodAsync && !isMethodGen
                if isCtor && !elemDecs.isEmpty {
                    throw CompileError.parseError("Decorators are not valid on class constructors", elemTok.line, elemTok.col)
                }
                let prevAsync = asyncDepth
                let prevInAsyncParams = inAsyncParams
                let prevGen = generatorDepth
                let prevInGenParams = inGeneratorParams
                let prevStatic = inStaticBlock
                let prevSuperCall = allowSuperCall
                let prevSuperProp = allowSuperProp
                let prevLoop = loopDepth
                let prevSwitch = switchDepth
                let prevLabels = activeLabels
                asyncDepth = 0
                inAsyncParams = isMethodAsync
                generatorDepth = 0
                inGeneratorParams = isMethodGen
                inStaticBlock = false
                allowSuperCall = isCtor && (superClass != nil)
                allowSuperProp = true
                loopDepth = 0
                switchDepth = 0
                activeLabels = []
                let paramRes: ParamListResult
                var returnHint: TypeHint = .any
                var blockBody: [Stmt] = []
                var isOverloadOrAbstractSig = false
                do {
                    paramRes = try parseParamList(disallowDuplicates: true, allowParamProps: isCtor)
                    if isTypeScript && match(.colon) {
                        returnHint = try parseTSReturnTypeHint(allowFunctionType: true)
                    }
                    if isTypeScript && current.kind != .lBrace {
                        // Bodyless method/constructor overload or abstract signature
                        isOverloadOrAbstractSig = true
                        try expectSemicolonOrASI()
                    } else {
                        if memberKind == .getter && (!paramRes.params.isEmpty || paramRes.restParam != nil) {
                            throw CompileError.parseError("Getter must not have any formal parameters", keyTok.line, keyTok.col)
                        }
                        if memberKind == .setter && (paramRes.params.count != 1 || paramRes.restParam != nil) {
                            throw CompileError.parseError("Setter must have exactly one formal parameter", keyTok.line, keyTok.col)
                        }
                        let bodyHasUSD = current.kind == .lBrace && peekBodyHasUseStrict(at: pos + 1)
                        if bodyHasUSD && !paramRes.isSimple {
                            throw CompileError.parseError("Illegal 'use strict' directive in function with non-simple parameter list", keyTok.line, keyTok.col)
                        }
                        inAsyncParams = false
                        inGeneratorParams = false
                        asyncDepth = isMethodAsync ? 1 : 0
                        generatorDepth = isMethodGen ? 1 : 0
                        functionDepth += 1
                        defer { functionDepth -= 1 }
                        blockBody = try parseBlock(
                            extraLexNames: Set(paramRes.boundNames),
                            checkExtraAgainstVar: false,
                            isFunctionBody: true
                        )
                    }
                } catch {
                    asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
                    generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                    inStaticBlock = prevStatic; allowSuperCall = prevSuperCall; allowSuperProp = prevSuperProp
                    loopDepth = prevLoop; switchDepth = prevSwitch; activeLabels = prevLabels
                    throw error
                }
                asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
                generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                inStaticBlock = prevStatic; allowSuperCall = prevSuperCall; allowSuperProp = prevSuperProp
                loopDepth = prevLoop; switchDepth = prevSwitch; activeLabels = prevLabels

                if isOverloadOrAbstractSig {
                    continue
                }
                if isCtor && !paramRes.paramProps.isEmpty {
                    blockBody = Self.injectConstructorParamProps(blockBody, paramProps: paramRes.paramProps, hasSuperClass: superClass != nil)
                }

                let body: [Stmt]
                if isMethodGen {
                    body = ResumableFunctions.lowerGenerator(preamble: paramRes.preamble, body: blockBody, isAsync: isMethodAsync)
                } else if isMethodAsync {
                    body = ResumableFunctions.lowerAsync(preamble: paramRes.preamble, body: blockBody)
                } else if !paramRes.preamble.isEmpty {
                    body = paramRes.preamble + [.varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil)] + blockBody
                } else {
                    body = blockBody
                }

                if isPrivate, let pName = staticName {
                    let mask: UInt8 = memberKind == .getter ? 2 : (memberKind == .setter ? 4 : 1)
                    try registerPrivate(pName, isStatic: isStatic, mask: mask, line: keyTok.line, col: keyTok.col)
                }
                if isStatic && staticName == "prototype" {
                    throw CompileError.parseError("Classes may not have a static property named 'prototype'", keyTok.line, keyTok.col)
                }
                if !isStatic && !isPrivate && staticName == "constructor" {
                    if memberKind != .method || isMethodAsync || isMethodGen {
                        throw CompileError.parseError("Class constructor may not be an accessor, async, or generator", keyTok.line, keyTok.col)
                    }
                    if ctor != nil {
                        throw CompileError.parseError("A class may only have one constructor", keyTok.line, keyTok.col)
                    }
                    ctor = ClassMethod(
                        name: "constructor",
                        keyExpr: nil,
                        isPrivate: false,
                        kind: .method,
                        params: paramRes.params,
                        formalLength: paramRes.formalLength,
                        restParam: paramRes.restParam,
                        body: body,
                        isStatic: false,
                        hasNonSimpleParams: !paramRes.isSimple,
                        typeHints: paramRes.makeTypeHints(returnType: returnHint)
                    )
                } else {
                    var effKeyExpr = keyExpr
                    if !elemDecs.isEmpty {
                        let decKeyExpr: Expr
                        if let ke = keyExpr {
                            let tmpKey = freshTemp("$ch_ak")
                            computedKeyDecls.append((name: tmpKey, expr: .call(.identifier("__ch_to_prop_key"), [ke])))
                            effKeyExpr = .identifier(tmpKey)
                            decKeyExpr = .identifier(tmpKey)
                        } else {
                            decKeyExpr = .string(staticName ?? "")
                        }
                        let kindName: String = memberKind == .getter ? "getter" : (memberKind == .setter ? "setter" : "method")
                        elemDecorators.append(DecoratedElementSpec(
                            kind: kindName,
                            keyExpr: decKeyExpr,
                            isStatic: isStatic,
                            isPrivate: isPrivate,
                            fieldIdx: nil,
                            decorators: elemDecs
                        ))
                    }
                    let m = ClassMethod(
                        name: staticName,
                        keyExpr: effKeyExpr,
                        isPrivate: isPrivate,
                        kind: memberKind,
                        params: paramRes.params,
                        formalLength: paramRes.formalLength,
                        restParam: paramRes.restParam,
                        body: body,
                        isStatic: isStatic,
                        hasNonSimpleParams: !paramRes.isSimple,
                        generatorKind: isMethodGen ? (isMethodAsync ? 2 : 1) : (isMethodAsync ? 3 : 0),
                        typeHints: paramRes.makeTypeHints(returnType: returnHint),
                        source: sourceSpan(from: methodStartTok)
                    )
                    methods.append(m)
                }
            } else {
                // Class field or `accessor` declaration: `x = expr;`, `#x = expr;`, `[k] = expr;`, or `accessor x = expr;`
                if isTypeScript {
                    try skipOptionalTSTypeAnnotation()
                }
                if isTypeScript && (isTSDeclareMember || isTSAbstractMember) && current.kind != .assign {
                    let sawSemi = match(.semicolon)
                    if !sawSemi && current.kind != .rBrace && current.kind != .eof && current.line == previous.line {
                        throw CompileError.parseError("Unexpected token '\(current.kind)' after class field", current.line, current.col)
                    }
                    continue
                }
                if memberKind != .method || isMethodAsync || isMethodGen {
                    throw CompileError.parseError("Unexpected class field modifier", elemTok.line, elemTok.col)
                }
                if staticName == "constructor" || (isStatic && staticName == "prototype") {
                    throw CompileError.parseError("Classes may not have a field named '\(staticName!)'", keyTok.line, keyTok.col)
                }
                if isPrivate, let pName = staticName {
                    try registerPrivate(pName, isStatic: isStatic, mask: 1, line: keyTok.line, col: keyTok.col)
                }
                var initExpr: Expr? = nil
                var position = Stmt.sourcePos(line: UInt32(clamping: keyTok.line), col: UInt32(clamping: keyTok.col))
                if match(.assign) {
                    position = sourcePosMarker
                    let prevAsync = asyncDepth
                    let prevInAsyncParams = inAsyncParams
                    let prevGen = generatorDepth
                    let prevInGenParams = inGeneratorParams
                    let prevStatic = inStaticBlock
                    let prevSuperCall = allowSuperCall
                    let prevSuperProp = allowSuperProp
                    asyncDepth = 0; inAsyncParams = false; generatorDepth = 0; inGeneratorParams = false
                    inStaticBlock = false; allowSuperCall = false; allowSuperProp = true
                    let rhs: Expr
                    do {
                        rhs = try parseAssignment()
                        try ensureNoUncoveredInits()
                    } catch {
                        asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
                        generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                        inStaticBlock = prevStatic; allowSuperCall = prevSuperCall; allowSuperProp = prevSuperProp
                        throw error
                    }
                    asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
                    generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                    inStaticBlock = prevStatic; allowSuperCall = prevSuperCall; allowSuperProp = prevSuperProp
                    if Self.exprContainsDirectArguments(rhs) {
                        throw CompileError.parseError("'arguments' is not allowed in class field initializer", keyTok.line, keyTok.col)
                    }
                    initExpr = staticName.map { Self.inferName(rhs, name: $0) } ?? rhs
                }
                let sawSemi = match(.semicolon)
                if !sawSemi && current.kind != .rBrace && current.kind != .eof && current.line == previous.line {
                    throw CompileError.parseError("Unexpected token '\(current.kind)' after class field", current.line, current.col)
                }
                var effInitExpr = initExpr
                var effKeyExpr = keyExpr
                if !elemDecs.isEmpty {
                    let fIdx = nextDecFieldIdx
                    nextDecFieldIdx += 1
                    let decKeyExpr: Expr
                    if let ke = keyExpr {
                        let tmpKey = freshTemp("$ch_ak")
                        computedKeyDecls.append((name: tmpKey, expr: .call(.identifier("__ch_to_prop_key"), [ke])))
                        effKeyExpr = .identifier(tmpKey)
                        decKeyExpr = .identifier(tmpKey)
                    } else {
                        decKeyExpr = .string(staticName ?? "")
                    }
                    effInitExpr = .call(.identifier("__ch_dec_field"), [
                        .identifier(decStateName),
                        .number(Double(fIdx)),
                        .this,
                        initExpr ?? .undefined
                    ])
                    elemDecorators.append(DecoratedElementSpec(
                        kind: isAutoAccessor ? "accessor" : "field",
                        keyExpr: decKeyExpr,
                        isStatic: isStatic,
                        isPrivate: isPrivate,
                        fieldIdx: fIdx,
                        decorators: elemDecs
                    ))
                }
                if isAutoAccessor {
                    // Lower `accessor x = init` into private backing field + getter + setter
                    if elemDecs.isEmpty, let ke = keyExpr {
                        let tmpKey = freshTemp("$ch_ak")
                        computedKeyDecls.append((name: tmpKey, expr: .call(.identifier("__ch_to_prop_key"), [ke])))
                        effKeyExpr = .identifier(tmpKey)
                    }
                    let backingPriv = freshTemp("#__ch_acc")
                    fields.append(ClassField(name: backingPriv, keyExpr: nil, isPrivate: true, isStatic: isStatic, initExpr: effInitExpr, position: recordSourcePositions ? position : nil))
                    methods.append(ClassMethod(
                        name: staticName,
                        keyExpr: effKeyExpr,
                        isPrivate: isPrivate,
                        kind: .getter,
                        params: [],
                        formalLength: 0,
                        restParam: nil,
                        body: (recordSourcePositions ? [position] : []) + [.returnStmt(.privateMember(.this, backingPriv))],
                        isStatic: isStatic
                    ))
                    methods.append(ClassMethod(
                        name: staticName,
                        keyExpr: effKeyExpr,
                        isPrivate: isPrivate,
                        kind: .setter,
                        params: ["$v"],
                        formalLength: 1,
                        restParam: nil,
                        body: (recordSourcePositions ? [position] : []) + [.expr(.assign(.privateMember(.this, backingPriv), .assign, .identifier("$v")))],
                        isStatic: isStatic
                    ))
                } else {
                    fields.append(ClassField(name: staticName, keyExpr: effKeyExpr, isPrivate: isPrivate, isStatic: isStatic, initExpr: effInitExpr, methodsBefore: methods.count, position: recordSourcePositions ? position : nil))
                }
            }
        }
        try expect(.rBrace, "'}'")
        return (name, superClass, ctor, methods, fields, staticBlocks, elemDecorators, computedKeyDecls)
    }

    private mutating func buildDecoratedClassExpr(
        name: String?,
        superClass: Expr?,
        constructor: ClassMethod?,
        methods: [ClassMethod],
        fields: [ClassField],
        staticBlocks: [[Stmt]],
        classDecorators: [ParsedDecorator],
        elemDecorators: [DecoratedElementSpec],
        computedKeyDecls: [(name: String, expr: Expr)],
        stateVar: String,
        source: SourceSpan?
    ) -> Expr {
        if classDecorators.isEmpty && elemDecorators.isEmpty && computedKeyDecls.isEmpty {
            return .classExpr(name: name, superClass: superClass, constructor: constructor, methods: methods, fields: fields, staticBlocks: staticBlocks, source: source)
        }
        // Fast path: class decorators only, no element decorators or hoisted computed keys
        if elemDecorators.isEmpty && computedKeyDecls.isEmpty {
            let clsExpr = Expr.classExpr(name: name, superClass: superClass, constructor: constructor, methods: methods, fields: fields, staticBlocks: staticBlocks, source: source)
            let decArr = Expr.array(classDecorators.map { $0.toPairExpr() })
            return .call(.identifier("__ch_dec_class"), [.string(name ?? ""), decArr, clsExpr])
        }
        // Undecorated class with computed `accessor [key]` only
        if classDecorators.isEmpty && elemDecorators.isEmpty {
            let params = computedKeyDecls.map(\.name)
            let args = computedKeyDecls.map(\.expr)
            let clsExpr = Expr.classExpr(name: name, superClass: superClass, constructor: constructor, methods: methods, fields: fields, staticBlocks: staticBlocks, source: source)
            let arrow = Expr.functionExpr(name: nil, params: params, body: [.returnStmt(clsExpr)], isArrow: true, isNonConstructor: true)
            return .call(arrow, args)
        }

        // Full Stage 3 decorator lowering: evaluate class decorators -> superClass -> computed keys & element specs
        var arrowParams: [String] = []
        var arrowArgs: [Expr] = []

        let cdParam = freshTemp("$ch_cd")
        arrowParams.append(cdParam)
        arrowArgs.append(.array(classDecorators.map { $0.toPairExpr() }))

        var innerSuper = superClass
        if let sc = superClass {
            let supParam = freshTemp("$ch_sup")
            arrowParams.append(supParam)
            arrowArgs.append(sc)
            innerSuper = .identifier(supParam)
        }

        for ck in computedKeyDecls {
            arrowParams.append(ck.name)
            arrowArgs.append(ck.expr)
        }

        var elemSpecExprs: [Expr] = []
        elemSpecExprs.reserveCapacity(elemDecorators.count)
        var hasInstElemDecs = false
        for spec in elemDecorators {
            if !spec.isStatic { hasInstElemDecs = true }
            let fIdxExpr: Expr = spec.fieldIdx.map { .number(Double($0)) } ?? .undefined
            let decPairs = Expr.array(spec.decorators.map { $0.toPairExpr() })
            elemSpecExprs.append(.array([
                .string(spec.kind),
                spec.keyExpr,
                .bool(spec.isStatic),
                .bool(spec.isPrivate),
                fIdxExpr,
                decPairs
            ]))
        }
        let esParam = freshTemp("$ch_es")
        arrowParams.append(esParam)
        arrowArgs.append(.array(elemSpecExprs))

        var modFields = fields
        var modStaticBlocks = staticBlocks
        if !elemDecorators.isEmpty {
            let applyBlockIdx = modStaticBlocks.count
            modStaticBlocks.append([
                .expr(.call(.identifier("__ch_dec_apply"), [.identifier(stateVar), .this]))
            ])
            modFields.insert(
                ClassField(name: nil, keyExpr: nil, isPrivate: false, isStatic: true, initExpr: nil, staticBlockIndex: applyBlockIdx),
                at: 0
            )
            if hasInstElemDecs {
                modFields.append(ClassField(
                    name: freshTemp("#__ch_dec_ii"),
                    keyExpr: nil,
                    isPrivate: true,
                    isStatic: false,
                    initExpr: .call(.identifier("__ch_dec_inst_inits"), [.identifier(stateVar), .this])
                ))
            }
        }

        let clsExpr = Expr.classExpr(
            name: name,
            superClass: innerSuper,
            constructor: constructor,
            methods: methods,
            fields: modFields,
            staticBlocks: modStaticBlocks,
            source: source
        )
        let arrowBody: [Stmt] = [
            .varDecl(
                kind: .constKind,
                name: stateVar,
                initExpr: .call(.identifier("__ch_dec_init"), [.string(name ?? ""), .identifier(cdParam), .identifier(esParam)])
            ),
            .returnStmt(.call(.identifier("__ch_dec_finish"), [.identifier(stateVar), clsExpr]))
        ]
        let arrow = Expr.functionExpr(name: nil, params: arrowParams, body: arrowBody, isArrow: true, isNonConstructor: true)
        return .call(arrow, arrowArgs)
    }

    mutating func parseClassDecl(decorators: [ParsedDecorator] = []) throws -> Stmt {
        let classTok = advance() // class
        let stateVar = freshTemp("$ch_ds")
        let (name, superClass, ctor, methods, fields, staticBlocks, elemDecs, computedKeys) =
            try parseClassTail(requireName: true, stateVar: stateVar)
        if decorators.isEmpty && elemDecs.isEmpty && computedKeys.isEmpty {
            return .classDecl(name: name!, superClass: superClass, constructor: ctor, methods: methods, fields: fields, staticBlocks: staticBlocks, source: sourceSpan(from: classTok))
        }
        let expr = buildDecoratedClassExpr(
            name: name,
            superClass: superClass,
            constructor: ctor,
            methods: methods,
            fields: fields,
            staticBlocks: staticBlocks,
            classDecorators: decorators,
            elemDecorators: elemDecs,
            computedKeyDecls: computedKeys,
            stateVar: stateVar,
            source: sourceSpan(from: classTok)
        )
        return .varDecl(kind: .letKind, name: name!, initExpr: expr)
    }

    private mutating func parseIfStmt() throws -> Stmt {
        advance() // if
        try expect(.lParen, "'('")
        let cond = try parseExpression()
        try ensureNoUncoveredInits()
        try expect(.rParen, "')'")
        /// `if (x) function f() {}` is the same as `if (x) { function f() {} }`.
        func parseBranch() throws -> Stmt {
            let branch = try parseStatement(allowLexDecl: false, allowFuncDecl: !inStrictMode, allowLabelledFunc: false)
            if case .funcDecl = branch { return .block([branch]) }
            return branch
        }
        let thenBranch = try parseBranch()
        var elseBranch: Stmt? = nil
        if match(.kwElse) {
            elseBranch = try parseBranch()
        }
        return .ifStmt(cond: cond, thenBranch: thenBranch, elseBranch: elseBranch)
    }

    private mutating func parseWhileStmt() throws -> Stmt {
        advance() // while
        try expect(.lParen, "'('")
        let cond = try parseExpression()
        try ensureNoUncoveredInits()
        try expect(.rParen, "')'")
        loopDepth += 1
        defer { loopDepth -= 1 }
        let body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
        return .whileStmt(cond: cond, body: body)
    }

    private mutating func parseDoWhileStmt() throws -> Stmt {
        advance() // do
        loopDepth += 1
        let body: Stmt
        do {
            body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
        } catch {
            loopDepth -= 1
            throw error
        }
        loopDepth -= 1
        try expect(.kwWhile, "'while'")
        try expect(.lParen, "'('")
        let cond = try parseExpression()
        try ensureNoUncoveredInits()
        try expect(.rParen, "')'")
        consumeOptionalSemicolon()
        return .doWhileStmt(body: body, cond: cond)
    }

    private mutating func parseSwitchStmt() throws -> Stmt {
        let swTok = advance() // switch
        try expect(.lParen, "'('")
        let disc = try parseExpression()
        try ensureNoUncoveredInits()
        try expect(.rParen, "')'")
        try expect(.lBrace, "'{'")
        switchDepth += 1
        defer { switchDepth -= 1 }
        var cases: [SwitchCase] = []
        var allCaseStmts: [Stmt] = []
        var sawDefault = false
        while current.kind != .rBrace && current.kind != .eof {
            let test: Expr?
            if match(.kwCase) {
                test = try parseExpression()
                try ensureNoUncoveredInits()
                try expect(.colon, "':'")
            } else if match(.kwDefault) {
                if sawDefault {
                    throw CompileError.parseError("More than one default clause in switch statement", current.line, current.col)
                }
                sawDefault = true
                test = nil
                try expect(.colon, "':'")
            } else {
                throw CompileError.parseError("Expected 'case' or 'default' in switch, got \(current.kind)", current.line, current.col)
            }
            var body: [Stmt] = []
            while current.kind != .kwCase && current.kind != .kwDefault && current.kind != .rBrace && current.kind != .eof {
                if recordSourcePositions { body.append(sourcePosMarker) }
                let s = try parseStatement(allowLexDecl: true, allowFuncDecl: true)
                body.append(s)
                allCaseStmts.append(s)
            }
            cases.append(SwitchCase(test: test, body: body))
        }
        try expect(.rBrace, "'}'")
        try validateScopeDeclarations(allCaseStmts, isFunctionOrScript: false, line: swTok.line, col: swTok.col)
        return .switchStmt(discriminant: disc, cases: cases)
    }

    private mutating func parseForStmt() throws -> Stmt {
        try checkStack()
        let forTok = advance() // for
        var isForAwait = false
        if case .identifier("await") = current.kind, !current.escaped {
            if asyncDepth == 0 {
                throw CompileError.parseError("for await is only valid in async functions", current.line, current.col)
            }
            advance()
            isForAwait = true
        }
        try expect(.lParen, "'('")
        var initStmt: Stmt? = nil
        var headerLexNames: Set<String> = []
        if isForAwait && current.kind == .semicolon {
            throw CompileError.parseError("Invalid for-await-of loop", current.line, current.col)
        }
        if !match(.semicolon) {
            let isUsingFor = isUsingDeclAhead(inForHeader: true)
            let isAwaitUsingFor = isAwaitUsingDeclAhead()
            if isUsingFor || isAwaitUsingFor {
                if isAwaitUsingFor && asyncDepth == 0 && !isModule {
                    throw CompileError.parseError("'await using' is only allowed in async functions or modules", current.line, current.col)
                }
                let declKind: VarDeclKind = isAwaitUsingFor ? .awaitUsingKind : .usingKind
                let nameOffset = isAwaitUsingFor ? 2 : 1
                let nextAfterName = peek(nameOffset + 1)
                if nextAfterName.kind == .kwIn {
                    throw CompileError.parseError("for-in loop head may not contain a using declaration", nextAfterName.line, nextAfterName.col)
                }
                if case .identifier("of") = nextAfterName.kind, !nextAfterName.escaped {
                    if isAwaitUsingFor { advance() } // await
                    advance() // using
                    let nameTok = current
                    if nameTok.kind == .kwLet {
                        throw CompileError.parseError("let is disallowed as a lexically bound name", nameTok.line, nameTok.col)
                    }
                    let name = try expectIdent("loop variable")
                    if inStrictMode && (name == "eval" || name == "arguments") {
                        throw CompileError.parseError("Unexpected '\(name)' in strict mode", nameTok.line, nameTok.col)
                    }
                    if name == "let" {
                        throw CompileError.parseError("let is disallowed as a lexically bound name", nameTok.line, nameTok.col)
                    }
                    advance() // 'of'
                    let iterable = try parseAssignment()
                    try ensureNoUncoveredInits()
                    try expect(.rParen, "')'")
                    loopDepth += 1
                    let body: Stmt
                    do {
                        body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
                    } catch {
                        loopDepth -= 1; throw error
                    }
                    loopDepth -= 1
                    try validateScopeDeclarations([body], isFunctionOrScript: false, extraLexNames: [name], checkExtraAgainstVar: true, line: forTok.line, col: forTok.col)
                    let tmp = freshTemp("__ch_foru")
                    let iterBlock = Stmt.block(lowerUsingBlock([
                        .varDecl(kind: declKind, name: name, initExpr: .identifier(tmp)),
                        body
                    ]))
                    return wrapForHeadTDZ(names: [name], iterable: iterable) { iterSrc in
                        isForAwait
                            ? .forAwaitOfStmt(isDecl: true, declKind: .constKind, target: .identifier(tmp), iterable: iterSrc, body: iterBlock)
                            : .forOfStmt(isDecl: true, declKind: .constKind, target: .identifier(tmp), iterable: iterSrc, body: iterBlock)
                    }
                }
                let prevAllowIn = allowIn
                allowIn = false
                let declStmt: Stmt
                do {
                    declStmt = try parseUsingDecl(isAwait: isAwaitUsingFor, consumeSemi: false)
                } catch {
                    allowIn = prevAllowIn
                    throw error
                }
                allowIn = prevAllowIn
                if current.kind == .kwIn || (current.kind == .identifier("of") && !current.escaped) {
                    throw CompileError.parseError("Invalid initializer in for-in/of loop", current.line, current.col)
                }
                if isForAwait {
                    throw CompileError.parseError("Expected 'of' in for-await-of loop", current.line, current.col)
                }
                try validateScopeDeclarations([declStmt], isFunctionOrScript: false, line: forTok.line, col: forTok.col)
                func collectUsingHeaderLex(_ s: Stmt) {
                    switch s {
                    case .varDecl(let k, let n, _) where k.isLexical && !n.hasPrefix("__ch_"):
                        headerLexNames.insert(n)
                    case .seq(let list):
                        for sub in list { collectUsingHeaderLex(sub) }
                    default: break
                    }
                }
                collectUsingHeaderLex(declStmt)
                try expect(.semicolon, "';'")
                var cond: Expr? = nil
                if current.kind != .semicolon {
                    cond = try parseExpression()
                    try ensureNoUncoveredInits()
                }
                try expect(.semicolon, "';'")
                var update: Expr? = nil
                if current.kind != .rParen {
                    update = try parseExpression()
                    try ensureNoUncoveredInits()
                }
                try expect(.rParen, "')'")
                loopDepth += 1
                let body: Stmt
                do {
                    body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
                } catch {
                    loopDepth -= 1; throw error
                }
                loopDepth -= 1
                if !headerLexNames.isEmpty {
                    try validateScopeDeclarations([body], isFunctionOrScript: false, extraLexNames: headerLexNames, checkExtraAgainstVar: true, line: forTok.line, col: forTok.col)
                }
                return .block(lowerUsingBlock([
                    declStmt,
                    .forStmt(initStmt: nil, cond: cond, update: update, body: body)
                ]))
            }
            let isLetDecl = current.kind == .kwLet && (inStrictMode || isLetDeclStart())
            if isLetDecl || current.kind == .kwConst || current.kind == .kwVar {
                let declKind: VarDeclKind = current.kind == .kwLet ? .letKind : (current.kind == .kwConst ? .constKind : .varKind)
                let next1 = peek(1).kind
                let next2 = peek(2).kind
                let isSimpleIdent: Bool = {
                    if case .identifier = next1 { return true }
                    return next1 == .kwUndefined || (!inStrictMode && next1 == .kwLet)
                }()
                if isSimpleIdent && (next2 == .kwIn || (next2 == .identifier("of") && !peek(2).escaped)) {
                    advance() // let/const/var
                    let nameTok = current
                    let name = try expectIdent("loop variable")
                    if inStrictMode && (name == "eval" || name == "arguments") {
                        throw CompileError.parseError("Unexpected '\(name)' in strict mode", nameTok.line, nameTok.col)
                    }
                    if (declKind == .letKind || declKind == .constKind) && name == "let" {
                        throw CompileError.parseError("let is disallowed as a lexically bound name", nameTok.line, nameTok.col)
                    }
                    let isIn = match(.kwIn)
                    if isIn {
                        if isForAwait {
                            throw CompileError.parseError("Invalid for-await-in loop", current.line, current.col)
                        }
                    } else {
                        advance() // 'of'
                    }
                    let iterable = isIn ? (try parseExpression()) : (try parseAssignment())
                    try ensureNoUncoveredInits()
                    try expect(.rParen, "')'")
                    loopDepth += 1
                    let body: Stmt
                    do {
                        body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
                    } catch {
                        loopDepth -= 1; throw error
                    }
                    loopDepth -= 1
                    if declKind == .letKind || declKind == .constKind {
                        try validateScopeDeclarations([body], isFunctionOrScript: false, extraLexNames: [name], checkExtraAgainstVar: true, line: forTok.line, col: forTok.col)
                        return wrapForHeadTDZ(names: [name], iterable: iterable) { iterSrc in
                            if isIn {
                                return .forInStmt(isDecl: true, declKind: declKind, target: .identifier(name), iterable: iterSrc, body: body)
                            }
                            return isForAwait
                                ? .forAwaitOfStmt(isDecl: true, declKind: declKind, target: .identifier(name), iterable: iterSrc, body: body)
                                : .forOfStmt(isDecl: true, declKind: declKind, target: .identifier(name), iterable: iterSrc, body: body)
                        }
                    }
                    if isIn {
                        return .forInStmt(isDecl: true, declKind: declKind, target: .identifier(name), iterable: iterable, body: body)
                    }
                    return isForAwait
                        ? .forAwaitOfStmt(isDecl: true, declKind: declKind, target: .identifier(name), iterable: iterable, body: body)
                        : .forOfStmt(isDecl: true, declKind: declKind, target: .identifier(name), iterable: iterable, body: body)
                }
                if next1 == .lBracket || next1 == .lBrace {
                    let saved = pos
                    let savedCovers = coverInitPositions
                    let savedDupProtos = dupProtoPositions
                    let savedSpreads = invalidDestructSpreadPositions
                    let savedParens = parenPatternPositions
                    advance() // let/const/var
                    if let pat = try? parseBindingPattern(declKind: declKind),
                       (current.kind == .kwIn || (current.kind == .identifier("of") && !current.escaped)) {
                        var patNames: [String] = []
                        collectBindingNames(pat, into: &patNames)
                        if declKind == .letKind || declKind == .constKind {
                            var seen: Set<String> = []
                            for n in patNames {
                                if !seen.insert(n).inserted {
                                    throw CompileError.parseError("Identifier '\(n)' has already been declared", forTok.line, forTok.col)
                                }
                            }
                        }
                        let isIn = match(.kwIn)
                        if isIn {
                            if isForAwait {
                                throw CompileError.parseError("Invalid for-await-in loop", current.line, current.col)
                            }
                        } else {
                            advance() // 'of'
                        }
                        let iterable = isIn ? (try parseExpression()) : (try parseAssignment())
                        try ensureNoUncoveredInits()
                        try expect(.rParen, "')'")
                        loopDepth += 1
                        let body: Stmt
                        do {
                            body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
                        } catch {
                            loopDepth -= 1; throw error
                        }
                        loopDepth -= 1
                        if declKind == .letKind || declKind == .constKind {
                            try validateScopeDeclarations([body], isFunctionOrScript: false, extraLexNames: Set(patNames), checkExtraAgainstVar: true, line: forTok.line, col: forTok.col)
                        }
                        let tmp = freshTemp("__ch_for")
                        let desugared = desugarBinding(pat, from: .identifier(tmp), isDecl: true, declKind: declKind)
                        let wrappedBody = Stmt.block(desugared + [body])
                        if declKind == .letKind || declKind == .constKind {
                            return wrapForHeadTDZ(names: patNames, iterable: iterable) { iterSrc in
                                if isIn {
                                    return .forInStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: iterSrc, body: wrappedBody)
                                }
                                return isForAwait
                                    ? .forAwaitOfStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: iterSrc, body: wrappedBody)
                                    : .forOfStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: iterSrc, body: wrappedBody)
                            }
                        }
                        if isIn {
                            return .forInStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: iterable, body: wrappedBody)
                        }
                        return isForAwait
                            ? .forAwaitOfStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: iterable, body: wrappedBody)
                            : .forOfStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: iterable, body: wrappedBody)
                    }
                    pos = saved
                    coverInitPositions = savedCovers
                    dupProtoPositions = savedDupProtos
                    invalidDestructSpreadPositions = savedSpreads
                    parenPatternPositions = savedParens
                }
                let prevAllowIn = allowIn
                allowIn = false
                let declStmt: Stmt
                do {
                    declStmt = try parseVarDecl(consumeSemi: false)
                } catch {
                    allowIn = prevAllowIn
                    throw error
                }
                allowIn = prevAllowIn
                if current.kind == .kwIn || (current.kind == .identifier("of") && !current.escaped) {
                    throw CompileError.parseError("Invalid initializer in for-in/of loop", current.line, current.col)
                }
                if isForAwait {
                    throw CompileError.parseError("Expected 'of' in for-await-of loop", current.line, current.col)
                }
                if declKind == .letKind || declKind == .constKind {
                    try validateScopeDeclarations([declStmt], isFunctionOrScript: false, line: forTok.line, col: forTok.col)
                    func collectHeaderLex(_ s: Stmt) {
                        switch s {
                        case .varDecl(let k, let n, _) where (k == .letKind || k == .constKind) && !n.hasPrefix("__ch_"):
                            headerLexNames.insert(n)
                        case .seq(let list):
                            for sub in list { collectHeaderLex(sub) }
                        case .tryCatch(let tb, _, _, _, let keepOuter) where keepOuter:
                            for sub in tb { collectHeaderLex(sub) }
                        default: break
                        }
                    }
                    collectHeaderLex(declStmt)
                }
                initStmt = declStmt
                try expect(.semicolon, "';'")
            } else {
                let lhsStart = pos
                let lhsTok = current
                let prevAllowIn = allowIn
                allowIn = false
                let initExpr: Expr
                do {
                    initExpr = try parseExpression()
                } catch {
                    allowIn = prevAllowIn
                    throw error
                }
                allowIn = prevAllowIn
                let lhsEnd = pos
                if match(.kwIn) {
                    if isForAwait {
                        throw CompileError.parseError("Invalid for-await-in loop", current.line, current.col)
                    }
                    try validateAssignmentTarget(initExpr, isCompound: false, lhsStartPos: lhsStart, lhsEndPos: lhsEnd, line: lhsTok.line, col: lhsTok.col)
                    consumeCoverInits(in: lhsStart..<lhsEnd, target: initExpr)
                    let iterable = try parseExpression()
                    try ensureNoUncoveredInits()
                    try expect(.rParen, "')'")
                    loopDepth += 1
                    let body: Stmt
                    do {
                        body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
                    } catch {
                        loopDepth -= 1; throw error
                    }
                    loopDepth -= 1
                    return .forInStmt(isDecl: false, target: initExpr, iterable: iterable, body: body)
                }
                if case .identifier("of") = current.kind, !current.escaped {
                    if !isForAwait, case .identifier("async") = initExpr, lhsEnd - lhsStart == 1, !tokenAt(lhsStart).escaped {
                        throw CompileError.parseError("The left-hand side of a for-of loop may not be 'async'", lhsTok.line, lhsTok.col)
                    }
                    advance()
                    try validateAssignmentTarget(initExpr, isCompound: false, lhsStartPos: lhsStart, lhsEndPos: lhsEnd, line: lhsTok.line, col: lhsTok.col)
                    consumeCoverInits(in: lhsStart..<lhsEnd, target: initExpr)
                    let iterable = try parseAssignment()
                    try ensureNoUncoveredInits()
                    try expect(.rParen, "')'")
                    loopDepth += 1
                    let body: Stmt
                    do {
                        body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
                    } catch {
                        loopDepth -= 1; throw error
                    }
                    loopDepth -= 1
                    return isForAwait
                        ? .forAwaitOfStmt(isDecl: false, target: initExpr, iterable: iterable, body: body)
                        : .forOfStmt(isDecl: false, target: initExpr, iterable: iterable, body: body)
                }
                if isForAwait {
                    throw CompileError.parseError("Expected 'of' in for-await-of loop", current.line, current.col)
                }
                try ensureNoUncoveredInits()
                initStmt = .expr(initExpr)
                try expect(.semicolon, "';'")
            }
        }
        var cond: Expr? = nil
        if current.kind != .semicolon {
            cond = try parseExpression()
            try ensureNoUncoveredInits()
        }
        try expect(.semicolon, "';'")
        var update: Expr? = nil
        if current.kind != .rParen {
            update = try parseExpression()
            try ensureNoUncoveredInits()
        }
        try expect(.rParen, "')'")
        loopDepth += 1
        let body: Stmt
        do {
            body = try parseStatement(allowLexDecl: false, allowFuncDecl: false)
        } catch {
            loopDepth -= 1; throw error
        }
        loopDepth -= 1
        if !headerLexNames.isEmpty {
            try validateScopeDeclarations([body], isFunctionOrScript: false, extraLexNames: headerLexNames, checkExtraAgainstVar: true, line: forTok.line, col: forTok.col)
        }
        return .forStmt(initStmt: initStmt, cond: cond, update: update, body: body)
    }

    private mutating func parseTryStmt() throws -> Stmt {
        advance() // try
        let tryBody = try parseBlock()
        var catchVar: String? = nil
        var catchBody: [Stmt]? = nil
        var finallyBody: [Stmt]? = nil
        if match(.kwCatch) {
            var catchPreamble: [Stmt] = []
            var catchExtraLex: Set<String> = []
            var catchCheckVar = false
            if match(.lParen) {
                if current.kind == .lBracket || current.kind == .lBrace {
                    let pat = try parseBindingPattern(declKind: .letKind)
                    var patNames: [String] = []
                    collectBindingNames(pat, into: &patNames)
                    var seen: Set<String> = []
                    for n in patNames {
                        if !seen.insert(n).inserted {
                            throw CompileError.parseError("Identifier '\(n)' has already been declared", current.line, current.col)
                        }
                    }
                    catchExtraLex = seen
                    catchCheckVar = true
                    let tmp = freshTemp("__ch_exc")
                    catchVar = tmp
                    catchPreamble = desugarBinding(pat, from: .identifier(tmp), isDecl: true, declKind: .letKind)
                } else {
                    let cTok = current
                    let cName = try expectIdent("catch variable")
                    if inStrictMode && (cName == "eval" || cName == "arguments") {
                        throw CompileError.parseError("Unexpected '\(cName)' in strict mode", cTok.line, cTok.col)
                    }
                    catchVar = cName
                    catchExtraLex = [cName]
                    catchCheckVar = false
                }
                if isTypeScript {
                    try skipOptionalTSTypeAnnotation()
                }
                try expect(.rParen, "')'")
            }
            let rawCatchBody = try parseBlock(extraLexNames: catchExtraLex, checkExtraAgainstVar: catchCheckVar)
            if catchPreamble.isEmpty {
                catchBody = rawCatchBody
            } else {
                catchBody = catchPreamble + [.block(rawCatchBody)]
            }
        }
        if match(.kwFinally) {
            finallyBody = try parseBlock()
        }
        if catchBody == nil && finallyBody == nil {
            throw CompileError.parseError("Expected 'catch' or 'finally' after try block", current.line, current.col)
        }
        return .tryCatch(tryBody: tryBody, catchVar: catchVar, catchBody: catchBody, finallyBody: finallyBody)
    }

    private mutating func wrapForHeadTDZ(names: [String], iterable: Expr, makeLoop: (Expr) -> Stmt) -> Stmt {
        guard !names.isEmpty else { return makeLoop(iterable) }
        var nameSet = Set(names)
        nameSet.insert("eval")
        guard Self.exprReferencesAny(iterable, names: nameSet) else { return makeLoop(iterable) }
        let iterTmp = freshTemp("__ch_it")
        let tdzLabel = freshTemp("__ch_tdz")
        var tdzStmts: [Stmt] = [
            .expr(.assign(.identifier(iterTmp), .assign, iterable)),
            .breakStmt(tdzLabel),
        ]
        for n in names {
            tdzStmts.append(.varDecl(kind: .letKind, name: n, initExpr: nil))
        }
        return .block([
            .varDecl(kind: .letKind, name: iterTmp, initExpr: nil),
            .labeled(label: tdzLabel, body: .block(tdzStmts)),
            makeLoop(.identifier(iterTmp)),
        ])
    }

    private static func exprReferencesAny(_ expr: Expr, names: Set<String>) -> Bool {
        switch expr {
        case .identifier(let n): return names.contains(n)
        case .unary(_, let x), .spread(let x), .awaitExpr(let x), .member(let x, _), .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
            return exprReferencesAny(x, names: names)
        case .yieldExpr(let x, _): return x.map { exprReferencesAny($0, names: names) } ?? false
        case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
            return exprReferencesAny(l, names: names) || exprReferencesAny(r, names: names)
        case .update(_, _, let t): return exprReferencesAny(t, names: names)
        case .ternary(let c, let t, let f):
            return exprReferencesAny(c, names: names) || exprReferencesAny(t, names: names) || exprReferencesAny(f, names: names)
        case .call(let c, let args), .newExpr(let c, let args):
            return exprReferencesAny(c, names: names) || args.contains { exprReferencesAny($0, names: names) }
        case .superCall(let args), .array(let args), .sequence(let args):
            return args.contains { exprReferencesAny($0, names: names) }
        case .object(let ps): return ps.contains { exprReferencesAny($0.1, names: names) }
        case .objectRich(let items):
            return items.contains { item in
                switch item {
                case .staticProp(_, let v), .setProto(let v), .spread(let v): return exprReferencesAny(v, names: names)
                case .computedProp(let k, let v), .getter(let k, let v), .setter(let k, let v):
                    return exprReferencesAny(k, names: names) || exprReferencesAny(v, names: names)
                }
            }
        case .optionalChain(let base, let ops):
            if exprReferencesAny(base, names: names) { return true }
            return ops.contains { op in
                switch op {
                case .index(let idx, _): return exprReferencesAny(idx, names: names)
                case .call(let args, _): return args.contains { exprReferencesAny($0, names: names) }
                case .member, .privateMember: return false
                }
            }
        case .dynamicImport(let s, let o, _):
            return exprReferencesAny(s, names: names) || (o.map { exprReferencesAny($0, names: names) } ?? false)
        case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
            return body.contains { stmtReferencesAny($0, names: names) }
        case .classExpr(_, let sc, let ctor, let methods, let fields, let sbs, _):
            if let sc, exprReferencesAny(sc, names: names) { return true }
            if let ctor, ctor.body.contains(where: { stmtReferencesAny($0, names: names) }) { return true }
            for m in methods {
                if let ke = m.keyExpr, exprReferencesAny(ke, names: names) { return true }
                if m.body.contains(where: { stmtReferencesAny($0, names: names) }) { return true }
            }
            for f in fields {
                if let ke = f.keyExpr, exprReferencesAny(ke, names: names) { return true }
                if let ie = f.initExpr, exprReferencesAny(ie, names: names) { return true }
            }
            return sbs.contains { $0.contains { stmtReferencesAny($0, names: names) } }
        default:
            return false
        }
    }

    private static func stmtReferencesAny(_ stmt: Stmt, names: Set<String>) -> Bool {
        switch stmt {
        case .expr(let e), .throwStmt(let e): return exprReferencesAny(e, names: names)
        case .varDecl(_, _, let ie), .returnStmt(let ie): return ie.map { exprReferencesAny($0, names: names) } ?? false
        case .seq(let list), .block(let list): return list.contains { stmtReferencesAny($0, names: names) }
        case .labeled(_, let b): return stmtReferencesAny(b, names: names)
        case .ifStmt(let c, let t, let e):
            return exprReferencesAny(c, names: names) || stmtReferencesAny(t, names: names) || (e.map { stmtReferencesAny($0, names: names) } ?? false)
        case .whileStmt(let c, let b), .doWhileStmt(let b, let c):
            return exprReferencesAny(c, names: names) || stmtReferencesAny(b, names: names)
        case .forStmt(let i, let c, let u, let b):
            return (i.map { stmtReferencesAny($0, names: names) } ?? false)
                || (c.map { exprReferencesAny($0, names: names) } ?? false)
                || (u.map { exprReferencesAny($0, names: names) } ?? false)
                || stmtReferencesAny(b, names: names)
        case .forInStmt(_, _, let t, let it, let b), .forOfStmt(_, _, let t, let it, let b), .forAwaitOfStmt(_, _, let t, let it, let b):
            return exprReferencesAny(t, names: names) || exprReferencesAny(it, names: names) || stmtReferencesAny(b, names: names)
        case .switchStmt(let d, let cs):
            return exprReferencesAny(d, names: names) || cs.contains { ($0.test.map { exprReferencesAny($0, names: names) } ?? false) || $0.body.contains { stmtReferencesAny($0, names: names) } }
        case .tryCatch(let tb, _, let cb, let fb, _):
            return tb.contains { stmtReferencesAny($0, names: names) }
                || (cb?.contains { stmtReferencesAny($0, names: names) } ?? false)
                || (fb?.contains { stmtReferencesAny($0, names: names) } ?? false)
        case .withStmt(let o, let b): return exprReferencesAny(o, names: names) || stmtReferencesAny(b, names: names)
        case .funcDecl(_, _, _, _, let body, _, _, _, _, _): return body.contains { stmtReferencesAny($0, names: names) }
        case .classDecl(_, let sc, let ctor, let methods, let fields, let sbs, _):
            return exprReferencesAny(.classExpr(name: nil, superClass: sc, constructor: ctor, methods: methods, fields: fields, staticBlocks: sbs), names: names)
        default: return false
        }
    }

    // MARK: - Expressions

    mutating func parseExpression() throws -> Expr {
        let first = try parseAssignment()
        if current.kind != .comma {
            return first
        }
        var items: [Expr] = [first]
        while match(.comma) {
            items.append(try parseAssignment())
        }
        return .sequence(items)
    }

    mutating func parseAssignment() throws -> Expr {
        try checkStack()
        // ES6 YieldExpression inside generator functions (`yield`, `yield expr`, `yield* expr`)
        if generatorDepth > 0, case .identifier("yield") = current.kind, !current.escaped {
            let yieldTok = advance()
            if current.kind == .star && current.line == yieldTok.line {
                advance()
                let rhs = try parseAssignment()
                return .yieldExpr(rhs, delegate: true)
            }
            if current.line == yieldTok.line && !Self.isYieldTerminator(current.kind) {
                let rhs = try parseAssignment()
                return .yieldExpr(rhs, delegate: false)
            }
            return .yieldExpr(nil, delegate: false)
        }
        // Check arrow function: `ident => ...` or `(a, b) => ...`
        if let arrow = try tryParseArrowFunction() {
            return arrow
        }

        let lhsStart = pos
        let lhsTok = current
        let lhs = try parseTernary()
        let lhsEnd = pos
        let op: AssignOp?
        switch current.kind {
        case .assign: op = .assign
        case .plusAssign: op = .addAssign
        case .minusAssign: op = .subAssign
        case .starAssign: op = .mulAssign
        case .starStarAssign: op = .expAssign
        case .slashAssign: op = .divAssign
        case .percentAssign: op = .modAssign
        case .bitAndAssign: op = .bitAndAssign
        case .bitOrAssign: op = .bitOrAssign
        case .bitXorAssign: op = .bitXorAssign
        case .shlAssign: op = .shlAssign
        case .shrAssign: op = .shrAssign
        case .ushrAssign: op = .ushrAssign
        case .andAndAssign: op = .andAssign
        case .orOrAssign: op = .orAssign
        case .nullishAssign: op = .nullishAssign
        default: op = nil
        }
        if let op {
            try validateAssignmentTarget(lhs, isCompound: op != .assign, lhsStartPos: lhsStart, lhsEndPos: lhsEnd, line: lhsTok.line, col: lhsTok.col)
            if op == .assign {
                consumeCoverInits(in: lhsStart..<lhsEnd, target: lhs)
            }
            advance()
            let savedCovers = coverInitPositions
            let savedDupProtos = dupProtoPositions
            let savedSpreads = invalidDestructSpreadPositions
            let savedParens = parenPatternPositions
            coverInitPositions = []
            dupProtoPositions = []
            invalidDestructSpreadPositions = []
            parenPatternPositions = []
            var rhs: Expr
            do {
                rhs = try parseAssignment()
                try ensureNoUncoveredInits()
            } catch {
                coverInitPositions = savedCovers
                dupProtoPositions = savedDupProtos
                invalidDestructSpreadPositions = savedSpreads
                parenPatternPositions = savedParens
                throw error
            }
            coverInitPositions = savedCovers
            dupProtoPositions = savedDupProtos
            invalidDestructSpreadPositions = savedSpreads
            parenPatternPositions = savedParens
            if case .identifier(let n) = lhs, tokenAt(lhsStart).kind != .lParen {
                rhs = Self.inferName(rhs, name: n)
            }
            return .assign(lhs, op, rhs)
        }
        return lhs
    }

    private mutating func tryParseArrowFunction() throws -> Expr? {
        let saved = pos
        let savedTS: TSBacktrackState? = isTypeScript ? tsSave() : nil
        let startTok = current
        var isAsync = false
        if case .identifier("async") = current.kind, !current.escaped {
            let nextTok = peek(1)
            let isAsyncArrowNext: Bool = {
                if nextTok.kind == .lParen || nextTok.kind == .kwUndefined || (!inStrictMode && nextTok.kind == .kwLet) {
                    return true
                }
                if isTypeScript && nextTok.kind == .lt { return true }
                if case .identifier = nextTok.kind { return true }
                return false
            }()
            if nextTok.line == current.line && isAsyncArrowNext {
                isAsync = true
                advance()
            }
        }
        var hadGenericArrowParams = false
        if isTypeScript && current.kind == .lt {
            if trySkipTSGenericArrowParams() {
                hadGenericArrowParams = true
            } else {
                if let s = savedTS { tsRestore(s) } else { pos = saved }
                return nil
            }
        }
        if !hadGenericArrowParams {
            let singleParamName: String? = {
                if case .identifier(let p) = current.kind, !isIllegalIdent(p, escaped: current.escaped) {
                    return p
                }
                if current.kind == .kwUndefined { return "undefined" }
                if !inStrictMode && current.kind == .kwLet { return "let" }
                return nil
            }()
            if let p = singleParamName, peek(1).kind == .arrow, peek(1).line == current.line {
                let pTok = current
                if isAsync && p == "await" {
                    throw CompileError.parseError("Unexpected 'await' in async arrow parameter", pTok.line, pTok.col)
                }
                if inStrictMode && (p == "eval" || p == "arguments") {
                    throw CompileError.parseError("Unexpected '\(p)' in strict mode", pTok.line, pTok.col)
                }
                advance(); advance()
                if let s = savedTS { tsCommit(s) }
                let paramRes = ParamListResult(
                    params: [p],
                    paramHints: [.any],
                    formalLength: 1,
                    restParam: nil,
                    preamble: [],
                    boundNames: [p],
                    isSimple: true,
                    hasDuplicates: false,
                    paramProps: []
                )
                return try parseArrowBody(paramRes: paramRes, returnHint: .any, isAsync: isAsync, startTok: startTok)
            }
        }
        if current.kind == .lParen {
            let isArrowHeader: Bool
            if isTypeScript {
                isArrowHeader = tsIsArrowHeaderFromLParen()
            } else if isJSX {
                if let info = jsxScanMatchingRParenInfo(from: pos) {
                    let tailStream = JSXTokenStream(rescanning: jsxStream!, isTypeScript: false)
                    tailStream.lexer.restore(info.afterClosePos)
                    let afterTok = tailStream.token(at: 0)
                    isArrowHeader = afterTok.kind == .arrow && afterTok.line == info.closeLine
                } else {
                    isArrowHeader = false
                }
            } else {
                // Scan ahead cheaply to find matching ')' followed by '=>' on the same line
                var depth = 0
                var scan = pos
                var found = false
                while scan < tokens.count {
                    let k = tokens[scan].kind
                    if k == .lParen { depth += 1 }
                    else if k == .rParen {
                        depth -= 1
                        if depth == 0 {
                            if scan + 1 < tokens.count && tokens[scan + 1].kind == .arrow && tokens[scan + 1].line == tokens[scan].line {
                                found = true
                            }
                            break
                        }
                    } else if k == .eof {
                        break
                    }
                    scan += 1
                }
                isArrowHeader = found
            }
            if isArrowHeader {
                if let s = savedTS { tsCommit(s) }
                let prevAsync = asyncDepth
                let prevInAsyncParams = inAsyncParams
                let prevGen = generatorDepth
                let prevInGenParams = inGeneratorParams
                if isAsync {
                    asyncDepth = 0
                    inAsyncParams = true
                }
                generatorDepth = 0
                inGeneratorParams = prevGen > 0
                let paramRes: ParamListResult
                var returnHint: TypeHint = .any
                do {
                    paramRes = try parseParamList(disallowDuplicates: true)
                    if isTypeScript && match(.colon) {
                        returnHint = try parseTSReturnTypeHint(allowFunctionType: false)
                    }
                } catch {
                    asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
                    generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                    throw error
                }
                asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
                generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                try expect(.arrow, "'=>'")
                return try parseArrowBody(paramRes: paramRes, returnHint: returnHint, isAsync: isAsync, startTok: startTok)
            }
        }
        if let s = savedTS { tsRestore(s) } else { pos = saved }
        return nil
    }

    private static func isYieldTerminator(_ kind: TokenKind) -> Bool {
        switch kind {
        case .semicolon, .rParen, .rBracket, .rBrace, .comma, .colon, .eof, .question,
             .templateMiddle, .templateTail:
            return true
        default:
            return false
        }
    }

    private mutating func parseArrowBody(paramRes: ParamListResult, returnHint: TypeHint = .any, isAsync: Bool = false, startTok: Token) throws -> Expr {
        let bodyHasUSD = current.kind == .lBrace && peekBodyHasUseStrict(at: pos + 1)
        if bodyHasUSD && !paramRes.isSimple {
            throw CompileError.parseError("Illegal 'use strict' directive in function with non-simple parameter list", startTok.line, startTok.col)
        }
        let bodyStrict = inStrictMode || bodyHasUSD
        if bodyStrict {
            for p in paramRes.boundNames {
                try validateStrictIdentifier(p, isBinding: true, line: startTok.line, col: startTok.col)
            }
        }
        let prevAsync = asyncDepth
        let prevInAsyncParams = inAsyncParams
        let prevGen = generatorDepth
        let prevInGenParams = inGeneratorParams
        let prevStrict = inStrictMode
        let prevLoop = loopDepth
        let prevSwitch = switchDepth
        let prevLabels = activeLabels
        let prevStatic = inStaticBlock
        asyncDepth = isAsync ? 1 : 0
        inAsyncParams = false
        generatorDepth = 0
        inGeneratorParams = false
        inStrictMode = bodyStrict
        loopDepth = 0
        switchDepth = 0
        activeLabels = []
        inStaticBlock = false
        functionDepth += 1
        defer {
            functionDepth -= 1
            asyncDepth = prevAsync
            inAsyncParams = prevInAsyncParams
            generatorDepth = prevGen
            inGeneratorParams = prevInGenParams
            inStrictMode = prevStrict
            loopDepth = prevLoop
            switchDepth = prevSwitch
            activeLabels = prevLabels
            inStaticBlock = prevStatic
        }
        let bodyStmts: [Stmt]
        if current.kind == .lBrace {
            bodyStmts = try parseBlock(
                extraLexNames: Set(paramRes.boundNames),
                checkExtraAgainstVar: false,
                isFunctionBody: true
            )
        } else {
            let marker = sourcePosMarker
            let expr = try parseAssignment()
            try ensureNoUncoveredInits()
            bodyStmts = recordSourcePositions ? [marker, .returnStmt(expr)] : [.returnStmt(expr)]
        }
        let body: [Stmt]
        if isAsync {
            body = ResumableFunctions.lowerAsync(preamble: paramRes.preamble, body: bodyStmts)
        } else if !paramRes.preamble.isEmpty {
            body = paramRes.preamble + [.varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil)] + bodyStmts
        } else {
            body = bodyStmts
        }
        return .functionExpr(
            name: nil,
            params: paramRes.params,
            formalLength: paramRes.formalLength,
            restParam: paramRes.restParam,
            body: body,
            isArrow: true,
            isNonConstructor: true,
            isMethod: false,
            hasNonSimpleParams: !paramRes.isSimple,
            generatorKind: isAsync ? 3 : 0,
            source: sourceSpan(from: startTok),
            typeHints: paramRes.makeTypeHints(returnType: returnHint)
        )
    }

    private mutating func parseTernary() throws -> Expr {
        var expr = try parseBinaryExpr(minPrec: 1)
        var operators = 0
        if current.kind == .nullish {
            while match(.nullish) {
                operators += 1
                try checkStack(operators: operators)
                let rhs = try parseBinaryExpr(minPrec: 1)
                if current.kind == .orOr || current.kind == .andAnd {
                    throw CompileError.parseError("Cannot mix '??' with '||' or '&&' without parentheses", current.line, current.col)
                }
                expr = .binary(.nullish, expr, rhs)
            }
        } else if current.kind == .andAnd || current.kind == .orOr {
            while match(.andAnd) {
                operators += 1
                try checkStack(operators: operators)
                expr = .binary(.logicalAnd, expr, try parseBinaryExpr(minPrec: 1))
            }
            while match(.orOr) {
                operators += 1
                try checkStack(operators: operators)
                var rhs = try parseBinaryExpr(minPrec: 1)
                while match(.andAnd) {
                    operators += 1
                    try checkStack(operators: operators)
                    rhs = .binary(.logicalAnd, rhs, try parseBinaryExpr(minPrec: 1))
                }
                expr = .binary(.logicalOr, expr, rhs)
            }
            if current.kind == .nullish {
                throw CompileError.parseError("Cannot mix '??' with '||' or '&&' without parentheses", current.line, current.col)
            }
        }
        if match(.question) {
            let prevAllowIn = allowIn
            allowIn = true
            let t: Expr
            do {
                t = try parseAssignment()
            } catch {
                allowIn = prevAllowIn
                throw error
            }
            allowIn = prevAllowIn
            try expect(.colon, "':'")
            let f = try parseAssignment()
            return .ternary(expr, t, f)
        }
        return expr
    }

    private func binaryOpInfo(_ kind: TokenKind) -> (prec: Int, op: BinaryOp)? {
        switch kind {
        case .bitOr: return (1, .bitOr)
        case .bitXor: return (2, .bitXor)
        case .bitAnd: return (3, .bitAnd)
        case .eq: return (4, .eq)
        case .neq: return (4, .neq)
        case .strictEq: return (4, .strictEq)
        case .strictNeq: return (4, .strictNeq)
        case .lt: return (5, .lt)
        case .le: return (5, .le)
        case .gt: return (5, .gt)
        case .ge: return (5, .ge)
        case .kwInstanceof: return (5, .instanceOf)
        case .kwIn where allowIn: return (5, .inOp)
        case .shl: return (6, .shl)
        case .shr: return (6, .shr)
        case .ushr: return (6, .ushr)
        case .plus: return (7, .add)
        case .minus: return (7, .sub)
        case .star: return (8, .mul)
        case .slash: return (8, .div)
        case .percent: return (8, .mod)
        default: return nil
        }
    }

    private enum ExpMode {
        case allow
        case forbid
        case stop
    }

    private func isUnaryStart(_ tok: Token) -> Bool {
        switch tok.kind {
        case .minus, .plus, .bang, .bitNot, .kwTypeof, .kwVoid, .kwDelete:
            return true
        case .lt where isTypeScript && !isJSX:
            return true
        case .identifier("await") where asyncDepth > 0 && !tok.escaped:
            return true
        default:
            return false
        }
    }

    private mutating func parseBinaryExpr(minPrec: Int) throws -> Expr {
        var expr: Expr
        if minPrec <= 5, case .privateIdent(let pName) = current.kind, allowIn && peek(1).kind == .kwIn {
            advance() // #x
            advance() // in
            let rhs = try parseBinaryExpr(minPrec: 6)
            expr = .privateIn(pName, rhs)
        } else if isUnaryStart(current) {
            expr = try parseUnary(expMode: .allow)
        } else {
            expr = try parsePostfixAndExp(expMode: .allow)
        }
        var operators = 0
        while true {
            if isTypeScript && minPrec <= 5 && current.line == previous.line && !current.escaped {
                if case .identifier("as") = current.kind {
                    advance() // as
                    if !match(.kwConst) {
                        try skipTSType(allowFunctionType: true, allowConditional: true)
                    }
                    continue
                }
                if case .identifier("satisfies") = current.kind {
                    advance() // satisfies
                    try skipTSType(allowFunctionType: true, allowConditional: true)
                    continue
                }
            }
            guard let info = binaryOpInfo(current.kind), info.prec >= minPrec else {
                break
            }
            advance()
            let rhs = try parseBinaryExpr(minPrec: info.prec + 1)
            expr = .binary(info.op, expr, rhs)
            operators += 1
            try checkStack(operators: operators)
        }
        return expr
    }

    @inline(never)
    private mutating func parseUnary(expMode: ExpMode = .allow) throws -> Expr {
        try checkStack()
        let tok = current
        switch tok.kind {
        case .lt where isTypeScript && !isJSX:
            // TypeScript angle-bracket type assertion: `<Type>expr` (disabled in TSX)
            advance() // '<'
            try skipTSType(allowFunctionType: true, allowConditional: true)
            try tsExpectClosingAngle()
            return try parseUnary(expMode: expMode)
        case .minus: advance(); return .unary(.neg, try parseUnary(expMode: .forbid))
        case .plus: advance(); return .unary(.pos, try parseUnary(expMode: .forbid))
        case .bang: advance(); return .unary(.not, try parseUnary(expMode: .forbid))
        case .bitNot: advance(); return .unary(.bitNot, try parseUnary(expMode: .forbid))
        case .kwTypeof: advance(); return .unary(.typeOf, try parseUnary(expMode: .forbid))
        case .kwVoid: advance(); return .unary(.voidOp, try parseUnary(expMode: .forbid))
        case .identifier("await") where asyncDepth > 0 && !tok.escaped:
            advance()
            return .awaitExpr(try parseUnary(expMode: .forbid))
        case .kwDelete:
            advance()
            let inner = try parseUnary(expMode: .forbid)
            if case .privateMember = inner {
                throw CompileError.parseError("Private fields can not be deleted", tok.line, tok.col)
            }
            if case .optionalChain(_, let ops) = inner, case .privateMember? = ops.last {
                throw CompileError.parseError("Private fields can not be deleted", tok.line, tok.col)
            }
            if inStrictMode {
                if case .identifier = inner {
                    throw CompileError.parseError("Delete of an unqualified identifier in strict mode", tok.line, tok.col)
                }
                if case .undefined = inner {
                    throw CompileError.parseError("Delete of an unqualified identifier in strict mode", tok.line, tok.col)
                }
            }
            return .unary(.deleteOp, inner)
        default:
            return try parsePostfixAndExp(expMode: expMode)
        }
    }

    private mutating func parsePostfixAndExp(expMode: ExpMode) throws -> Expr {
        var expr: Expr
        if current.kind == .plusPlus || current.kind == .minusMinus {
            let isInc = current.kind == .plusPlus
            let opTok = advance()
            let targetStart = pos
            let target = try parseUnary(expMode: .stop)
            try validateAssignmentTarget(target, isCompound: true, lhsStartPos: targetStart, lhsEndPos: pos, line: opTok.line, col: opTok.col)
            expr = .update(isPrefix: true, isIncrement: isInc, target: target)
        } else {
            let targetStart = pos
            expr = try parseCallOrMember(allowCall: true)
            let targetEnd = pos
            // [no LineTerminator here] before postfix ++ / --
            if current.line == previous.line {
                if current.kind == .plusPlus {
                    let opTok = advance()
                    try validateAssignmentTarget(expr, isCompound: true, lhsStartPos: targetStart, lhsEndPos: targetEnd, line: opTok.line, col: opTok.col)
                    expr = .update(isPrefix: false, isIncrement: true, target: expr)
                } else if current.kind == .minusMinus {
                    let opTok = advance()
                    try validateAssignmentTarget(expr, isCompound: true, lhsStartPos: targetStart, lhsEndPos: targetEnd, line: opTok.line, col: opTok.col)
                    expr = .update(isPrefix: false, isIncrement: false, target: expr)
                }
            }
        }
        if current.kind == .starStar {
            switch expMode {
            case .forbid:
                throw CompileError.parseError("Unary operator used immediately before exponentiation expression", current.line, current.col)
            case .stop:
                return expr
            case .allow:
                advance()
                try checkStack()
                let rhs = isUnaryStart(current) ? (try parseUnary(expMode: .allow)) : (try parsePostfixAndExp(expMode: .allow))
                return .call(.identifier("__ch_pow"), [expr, rhs])
            }
        }
        return expr
    }

    private mutating func parseCallArgs() throws -> [Expr] {
        let prevAllowIn = allowIn
        allowIn = true
        let savedCovers = coverInitPositions
        let savedDupProtos = dupProtoPositions
        let savedSpreads = invalidDestructSpreadPositions
        let savedParens = parenPatternPositions
        coverInitPositions = []
        dupProtoPositions = []
        invalidDestructSpreadPositions = []
        parenPatternPositions = []
        defer {
            allowIn = prevAllowIn
            coverInitPositions = savedCovers
            dupProtoPositions = savedDupProtos
            invalidDestructSpreadPositions = savedSpreads
            parenPatternPositions = savedParens
        }
        var args: [Expr] = []
        if current.kind != .rParen {
            repeat {
                if current.kind == .rParen { break } // trailing comma
                if match(.ellipsis) {
                    args.append(.spread(try parseAssignment()))
                } else {
                    args.append(try parseAssignment())
                }
                try ensureNoUncoveredInits()
            } while match(.comma)
        }
        try expect(.rParen, "')'")
        return args
    }

    private mutating func parseDynamicImportArgs(phase: String, startTok: Token) throws -> Expr {
        let prevAllowIn = allowIn
        allowIn = true
        let savedCovers = coverInitPositions
        let savedDupProtos = dupProtoPositions
        let savedSpreads = invalidDestructSpreadPositions
        let savedParens = parenPatternPositions
        coverInitPositions = []
        dupProtoPositions = []
        invalidDestructSpreadPositions = []
        parenPatternPositions = []
        defer {
            allowIn = prevAllowIn
            coverInitPositions = savedCovers
            dupProtoPositions = savedDupProtos
            invalidDestructSpreadPositions = savedSpreads
            parenPatternPositions = savedParens
        }
        try expect(.lParen, "'('")
        if current.kind == .rParen {
            throw CompileError.parseError("import() requires a specifier argument", startTok.line, startTok.col)
        }
        if current.kind == .ellipsis {
            throw CompileError.parseError("Spread syntax is not allowed in import()", current.line, current.col)
        }
        let spec = try parseAssignment()
        try ensureNoUncoveredInits()
        var options: Expr? = nil
        if match(.comma) {
            if current.kind != .rParen {
                if current.kind == .ellipsis {
                    throw CompileError.parseError("Spread syntax is not allowed in import()", current.line, current.col)
                }
                options = try parseAssignment()
                try ensureNoUncoveredInits()
                _ = match(.comma) // optional trailing comma after options
            }
        }
        try expect(.rParen, "')'")
        return .dynamicImport(specifier: spec, options: options, phase: phase)
    }

    private mutating func parseCallOrMember(allowCall: Bool) throws -> Expr {
        try checkStack()
        var expr: Expr
        if case .identifier("import") = current.kind, !current.escaped {
            let impTok = current
            if peek(1).kind == .lParen {
                if !allowCall {
                    throw CompileError.parseError("Cannot use new with import()", impTok.line, impTok.col)
                }
                advance() // import
                expr = try parseDynamicImportArgs(phase: "eval", startTok: impTok)
            } else if peek(1).kind == .dot {
                let propTok = peek(2)
                if case .identifier("meta") = propTok.kind, !propTok.escaped {
                    if !isModule {
                        throw CompileError.parseError("Cannot use 'import.meta' outside a module", impTok.line, impTok.col)
                    }
                    advance(); advance(); advance() // import . meta
                    expr = .importMeta
                } else if case .identifier(let phase) = propTok.kind, !propTok.escaped, (phase == "defer" || phase == "source") {
                    if !allowCall {
                        throw CompileError.parseError("Cannot use new with import.\(phase)()", impTok.line, impTok.col)
                    }
                    advance(); advance(); advance() // import . defer/source
                    expr = try parseDynamicImportArgs(phase: phase, startTok: impTok)
                } else {
                    throw CompileError.parseError("Unexpected token after 'import.'", propTok.line, propTok.col)
                }
            } else {
                expr = try parsePrimary()
            }
        } else {
            expr = try parsePrimary()
        }
        var optOps: [OptionalOp]? = nil
        var links = 0

        while true {
            links += 1
            try checkStack(links: links)
            if match(.questionDot) {
                if optOps == nil { optOps = [] }
                if match(.lBracket) {
                    let prevAllowIn = allowIn
                    allowIn = true
                    let savedCovers = coverInitPositions; let savedDupProtos = dupProtoPositions; let savedSpreads = invalidDestructSpreadPositions; let savedParens = parenPatternPositions
                    coverInitPositions = []; dupProtoPositions = []; invalidDestructSpreadPositions = []; parenPatternPositions = []
                    let idx: Expr
                    do {
                        idx = try parseExpression()
                        try ensureNoUncoveredInits()
                    } catch {
                        allowIn = prevAllowIn
                        coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                        throw error
                    }
                    allowIn = prevAllowIn
                    coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                    try expect(.rBracket, "']'")
                    optOps!.append(.index(idx, isOptional: true))
                } else if isTypeScript && allowCall && current.kind == .lt && trySkipTSTypeArguments(isValidFollower: { next, _ in next == .lParen }) {
                    try expect(.lParen, "'('")
                    let args = try parseCallArgs()
                    optOps!.append(.call(args, isOptional: true))
                } else if allowCall && match(.lParen) {
                    let args = try parseCallArgs()
                    optOps!.append(.call(args, isOptional: true))
                } else if case .privateIdent(let pName) = current.kind {
                    advance()
                    optOps!.append(.privateMember(pName, isOptional: true))
                } else {
                    let prop = try parseIdentifierName()
                    optOps!.append(.member(prop, isOptional: true))
                }
            } else if match(.dot) {
                if case .privateIdent(let pName) = current.kind {
                    advance()
                    if optOps != nil {
                        optOps!.append(.privateMember(pName, isOptional: false))
                    } else {
                        expr = .privateMember(expr, pName)
                    }
                } else {
                    let prop = try parseIdentifierName()
                    if optOps != nil {
                        optOps!.append(.member(prop, isOptional: false))
                    } else {
                        expr = .member(expr, prop)
                    }
                }
            } else if match(.lBracket) {
                let prevAllowIn = allowIn
                allowIn = true
                let savedCovers = coverInitPositions; let savedDupProtos = dupProtoPositions; let savedSpreads = invalidDestructSpreadPositions; let savedParens = parenPatternPositions
                coverInitPositions = []; dupProtoPositions = []; invalidDestructSpreadPositions = []; parenPatternPositions = []
                let idx: Expr
                do {
                    idx = try parseExpression()
                    try ensureNoUncoveredInits()
                } catch {
                    allowIn = prevAllowIn
                    coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                    throw error
                }
                allowIn = prevAllowIn
                coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                try expect(.rBracket, "']'")
                if optOps != nil {
                    optOps!.append(.index(idx, isOptional: false))
                } else {
                    expr = .index(expr, idx)
                }
            } else if isTypeScript && current.kind == .bang && current.line == previous.line {
                // TypeScript postfix non-null assertion `expr!`
                advance()
            } else if isTypeScript && current.kind == .lt && trySkipTSTypeArguments(isValidFollower: { next, _ in
                if allowCall {
                    if next == .lParen { return true }
                    if case .templateNoSub = next { return true }
                    if case .templateHead = next { return true }
                    return false
                }
                return next == .lParen
            }) {
                // Generic call/new/tagged-template type arguments consumed; continue postfix loop
                continue
            } else if allowCall && match(.lParen) {
                let args = try parseCallArgs()
                if optOps != nil {
                    optOps!.append(.call(args, isOptional: false))
                } else {
                    expr = .call(expr, args)
                }
            } else if case .templateNoSub = current.kind {
                if optOps != nil {
                    throw CompileError.parseError("Tagged template cannot be used in an optional chain", current.line, current.col)
                }
                expr = try parseTaggedTemplate(tag: expr)
            } else if case .templateHead = current.kind {
                if optOps != nil {
                    throw CompileError.parseError("Tagged template cannot be used in an optional chain", current.line, current.col)
                }
                expr = try parseTaggedTemplate(tag: expr)
            } else {
                break
            }
        }
        if let ops = optOps {
            return .optionalChain(base: expr, ops: ops)
        }
        return expr
    }

    private mutating func parseTemplateParts(isTagged: Bool) throws -> (cooked: [String?], raw: [String], exprs: [Expr]) {
        switch current.kind {
        case .templateNoSub(let c, let r):
            let tok = advance()
            if !isTagged && c == nil {
                throw CompileError.parseError("Invalid escape sequence in template literal", tok.line, tok.col)
            }
            return ([c], [r], [])
        case .templateHead(let c0, let r0):
            let tok0 = advance()
            if !isTagged && c0 == nil {
                throw CompileError.parseError("Invalid escape sequence in template literal", tok0.line, tok0.col)
            }
            var cooked: [String?] = [c0]
            var raw: [String] = [r0]
            var exprs: [Expr] = []
            while true {
                let prevAllowIn = allowIn
                allowIn = true
                let savedCovers = coverInitPositions
                let savedDupProtos = dupProtoPositions
                let savedSpreads = invalidDestructSpreadPositions
                let savedParens = parenPatternPositions
                coverInitPositions = []; dupProtoPositions = []; invalidDestructSpreadPositions = []; parenPatternPositions = []
                let subExpr: Expr
                do {
                    subExpr = try parseExpression()
                    try ensureNoUncoveredInits()
                } catch {
                    allowIn = prevAllowIn
                    coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                    throw error
                }
                allowIn = prevAllowIn
                coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                exprs.append(subExpr)
                switch current.kind {
                case .templateMiddle(let cm, let rm):
                    let tm = advance()
                    if !isTagged && cm == nil {
                        throw CompileError.parseError("Invalid escape sequence in template literal", tm.line, tm.col)
                    }
                    cooked.append(cm)
                    raw.append(rm)
                case .templateTail(let ct, let rt):
                    let tt = advance()
                    if !isTagged && ct == nil {
                        throw CompileError.parseError("Invalid escape sequence in template literal", tt.line, tt.col)
                    }
                    cooked.append(ct)
                    raw.append(rt)
                    return (cooked, raw, exprs)
                default:
                    throw CompileError.parseError("Expected '}' in template literal", current.line, current.col)
                }
            }
        default:
            throw CompileError.parseError("Expected template literal", current.line, current.col)
        }
    }

    private mutating func parseTaggedTemplate(tag: Expr) throws -> Expr {
        let parts = try parseTemplateParts(isTagged: true)
        let siteId = templateSiteId(raw: parts.raw)
        let cookedExprs: [Expr] = parts.cooked.map { c in
            if let s = c { return .string(s) }
            return .undefined
        }
        let rawExprs: [Expr] = parts.raw.map { .string($0) }
        let siteExpr: Expr = .call(.identifier("__ch_template_site"), [
            .number(Double(siteId)),
            .array(cookedExprs),
            .array(rawExprs)
        ])
        return .call(tag, [siteExpr] + parts.exprs)
    }

    private mutating func parseUntaggedTemplate() throws -> Expr {
        let parts = try parseTemplateParts(isTagged: false)
        let head = parts.cooked[0] ?? ""
        if parts.exprs.isEmpty {
            return .string(head)
        }
        if parts.exprs.count == 1 && head.isEmpty && (parts.cooked[1] ?? "").isEmpty {
            return .call(.identifier("__ch_to_str"), [parts.exprs[0]])
        }
        var tplArgs: [Expr] = []
        tplArgs.reserveCapacity(parts.exprs.count * 2 + 1)
        if !head.isEmpty {
            tplArgs.append(.string(head))
        }
        for i in 0..<parts.exprs.count {
            let expr = parts.exprs[i]
            // Preserve strict ES6 left-to-right ToString ordering before later expressions run
            // without allocating an intermediate string for primitives (`__ch_tpl_prim` is a
            // zero-alloc pass-through for numbers/strings/booleans/null/undefined and is elided
            // by the compiler for provably primitive expressions).
            if i + 1 < parts.exprs.count {
                tplArgs.append(.call(.identifier("__ch_tpl_prim"), [expr]))
            } else {
                tplArgs.append(expr)
            }
            let chunk = parts.cooked[i + 1] ?? ""
            if !chunk.isEmpty {
                tplArgs.append(.string(chunk))
            }
        }
        if tplArgs.count <= 32 {
            return .call(.identifier("__ch_tpl_concat"), tplArgs)
        }
        // Fallback for very large templates (> 32 non-empty segments).
        var acc: Expr? = head.isEmpty ? nil : .string(head)
        for i in 0..<parts.exprs.count {
            let subStr: Expr = .call(.identifier("__ch_to_str"), [parts.exprs[i]])
            if let cur = acc {
                acc = .binary(.add, cur, subStr)
            } else {
                acc = subStr
            }
            let chunk = parts.cooked[i + 1] ?? ""
            if !chunk.isEmpty {
                acc = .binary(.add, acc!, .string(chunk))
            }
        }
        return acc ?? .string("")
    }

    static func formatJSNumericKey(_ n: Double) -> String {
        if n == 0.0 { return "0" }
        if !n.isFinite {
            if n.isNaN { return "NaN" }
            return n < 0 ? "-Infinity" : "Infinity"
        }
        let absN = abs(n)
        if absN <= 9_007_199_254_740_991.0 && n.rounded() == n {
            return String(Int64(n))
        }
        // ECMAScript Number::toString(n, 10)
        // Use Swift's shortest round-trip representation and normalize exponent formatting (1e-07 -> 1e-7, 1e+21 -> 1e+21)
        let s = String(n)
        if absN >= 1e-6 && absN < 1e21 {
            // If Swift emitted scientific notation for 1e-6..1e-5 or 1e16..1e20, expand to decimal if needed
            if let eIdx = s.firstIndex(where: { $0 == "e" || $0 == "E" }) {
                let neg = s.hasPrefix("-")
                let mantStart = neg ? s.index(after: s.startIndex) : s.startIndex
                let mant = String(s[mantStart..<eIdx])
                let expStr = String(s[s.index(after: eIdx)...])
                if let exp = Int(expStr) {
                    var digits = mant.replacingText(".", with: "")
                    while digits.count > 1 && digits.last == "0" { digits.removeLast() }
                    let sign = neg ? "-" : ""
                    let dotPos = 1 + exp
                    if dotPos <= 0 {
                        return "\(sign)0.\(String(repeating: "0", count: -dotPos))\(digits)"
                    } else if dotPos >= digits.count {
                        return "\(sign)\(digits)\(String(repeating: "0", count: dotPos - digits.count))"
                    } else {
                        let splitIdx = digits.index(digits.startIndex, offsetBy: dotPos)
                        return "\(sign)\(digits[..<splitIdx]).\(digits[splitIdx...])"
                    }
                }
            }
            if s.hasSuffix(".0") {
                return String(s.dropLast(2))
            }
            return s
        }
        // Scientific notation: strip leading zeros in exponent (`e-07` -> `e-7`, `e+05` -> `e+5`)
        if let eIdx = s.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            let mant = String(s[..<eIdx])
            let expStr = String(s[s.index(after: eIdx)...])
            if let exp = Int(expStr) {
                let expSign = exp >= 0 ? "+" : "-"
                return "\(mant)e\(expSign)\(abs(exp))"
            }
        }
        return s
    }

    mutating func parseIdentifierName() throws -> String {
        switch current.kind {
        case .string, .number, .bigInt:
            throw CompileError.parseError("Expected identifier name, got \(current.kind)", current.line, current.col)
        default:
            return try parsePropertyName()
        }
    }

    mutating func parsePropertyName() throws -> String {
        switch current.kind {
        case .identifier(let s): advance(); return s
        case .string(let s):
            if inStrictMode && current.legacyStrictError {
                throw CompileError.parseError("Octal or non-octal escape sequences are not allowed in strict mode", current.line, current.col)
            }
            advance()
            return s
        case .number(let n):
            if inStrictMode && current.legacyStrictError {
                throw CompileError.parseError("Octal or leading-zero numeric literals are not allowed in strict mode", current.line, current.col)
            }
            advance()
            return Self.formatJSNumericKey(n)
        case .bigInt(let s):
            advance()
            return s
        case .kwLet: advance(); return "let"
        case .kwConst: advance(); return "const"
        case .kwVar: advance(); return "var"
        case .kwFunction: advance(); return "function"
        case .kwReturn: advance(); return "return"
        case .kwIf: advance(); return "if"
        case .kwElse: advance(); return "else"
        case .kwWhile: advance(); return "while"
        case .kwDo: advance(); return "do"
        case .kwFor: advance(); return "for"
        case .kwSwitch: advance(); return "switch"
        case .kwCase: advance(); return "case"
        case .kwDefault: advance(); return "default"
        case .kwBreak: advance(); return "break"
        case .kwContinue: advance(); return "continue"
        case .kwTrue: advance(); return "true"
        case .kwFalse: advance(); return "false"
        case .kwNull: advance(); return "null"
        case .kwUndefined: advance(); return "undefined"
        case .kwNew: advance(); return "new"
        case .kwThis: advance(); return "this"
        case .kwTypeof: advance(); return "typeof"
        case .kwVoid: advance(); return "void"
        case .kwDelete: advance(); return "delete"
        case .kwIn: advance(); return "in"
        case .kwThrow: advance(); return "throw"
        case .kwTry: advance(); return "try"
        case .kwCatch: advance(); return "catch"
        case .kwFinally: advance(); return "finally"
        case .kwClass: advance(); return "class"
        case .kwExtends: advance(); return "extends"
        case .kwSuper: advance(); return "super"
        case .kwInstanceof: advance(); return "instanceof"
        case .kwDebugger: advance(); return "debugger"
        case .kwWith: advance(); return "with"
        default:
            throw CompileError.parseError("Expected property name, got \(current.kind)", current.line, current.col)
        }
    }

    private mutating func parsePrimary() throws -> Expr {
        try checkStack()
        switch current.kind {
        case .number(let n):
            if inStrictMode && current.legacyStrictError {
                throw CompileError.parseError("Octal or leading-zero numeric literals are not allowed in strict mode", current.line, current.col)
            }
            advance()
            return .number(n)
        case .bigInt(let s):
            advance()
            return .bigInt(s)
        case .string(let s):
            let tok = advance()
            if inStrictMode && tok.legacyStrictError {
                throw CompileError.parseError("Octal or non-octal escape sequences are not allowed in strict mode", tok.line, tok.col)
            }
            if tok.escaped && s == "use strict" {
                return .sequence([.string(s)])
            }
            return .string(s)
        case .templateNoSub, .templateHead:
            return try parseUntaggedTemplate()
        case .regex(let pat, let flags):
            advance()
            return .call(.identifier("__ch_regexp"), [.string(pat), .string(flags)])
        case .kwTrue:
            advance()
            return .bool(true)
        case .kwFalse:
            advance()
            return .bool(false)
        case .kwNull:
            advance()
            return .null
        case .kwUndefined:
            advance()
            return .identifier("undefined")
        case .kwThis:
            advance()
            return .this
        case .kwSuper:
            return try parseSuperExpr()
        case .identifier("async") where !current.escaped && peek(1).kind == .kwFunction && peek(1).line == current.line:
            advance() // async
            return try parseFuncExpr(isAsync: true)
        case .kwLet where !inStrictMode:
            advance()
            return .identifier("let")
        case .identifier(let s):
            if isIllegalIdent(s, escaped: current.escaped) {
                throw CompileError.parseError("Unexpected reserved word '\(s)'", current.line, current.col)
            }
            advance()
            return .identifier(s)
        case .lParen:
            let lParenPos = pos
            advance()
            let prevAllowIn = allowIn
            allowIn = true
            defer { allowIn = prevAllowIn }
            let e = try parseExpression()
            try expect(.rParen, "')'")
            switch e {
            case .array, .object, .objectRich:
                parenPatternPositions.append(lParenPos)
            case .string("use strict"):
                return .sequence([e])
            default:
                break
            }
            return e
        case .lBracket:
            return try parseArrayLiteral()
        case .lBrace:
            return try parseObjectLiteral()
        case .kwFunction:
            return try parseFuncExpr(isAsync: false)
        case .kwClass:
            return try parseClassExpr()
        case .at:
            let decs = try parseDecoratorList()
            guard current.kind == .kwClass else {
                throw CompileError.parseError("Decorators are only valid on classes and class elements", current.line, current.col)
            }
            return try parseClassExpr(decorators: decs)
        case .kwNew:
            return try parseNewExpr()
        case .lt where isJSX:
            return try parseJSXElementOrFragment()
        default:
            try checkCurrentLexError()
            throw CompileError.parseError("Unexpected token \(current.kind)", current.line, current.col)
        }
    }

    @inline(never)
    private mutating func parseSuperExpr() throws -> Expr {
        let superTok = advance()
        if match(.dot) {
            guard allowSuperProp else {
                throw CompileError.parseError("'super' property access is not allowed here", superTok.line, superTok.col)
            }
            let prop = try parseIdentifierName()
            return .superMember(prop)
        }
        if match(.lBracket) {
            guard allowSuperProp else {
                throw CompileError.parseError("'super' property access is not allowed here", superTok.line, superTok.col)
            }
            let prevAllowIn = allowIn
            allowIn = true
            defer { allowIn = prevAllowIn }
            let idx = try parseExpression()
            try expect(.rBracket, "']'")
            return .superIndex(idx)
        }
        guard allowSuperCall else {
            throw CompileError.parseError("'super()' call is only valid in derived class constructors", superTok.line, superTok.col)
        }
        try expect(.lParen, "'(' after super")
        let args = try parseCallArgs()
        return .superCall(args)
    }

    @inline(never)
    mutating func parseClassExpr(decorators: [ParsedDecorator] = []) throws -> Expr {
        let classTok = advance() // class
        let stateVar = freshTemp("$ch_ds")
        let (name, superClass, ctor, methods, fields, staticBlocks, elemDecs, computedKeys) =
            try parseClassTail(requireName: false, stateVar: stateVar)
        return buildDecoratedClassExpr(
            name: name,
            superClass: superClass,
            constructor: ctor,
            methods: methods,
            fields: fields,
            staticBlocks: staticBlocks,
            classDecorators: decorators,
            elemDecorators: elemDecs,
            computedKeyDecls: computedKeys,
            stateVar: stateVar,
            source: sourceSpan(from: classTok)
        )
    }

    @inline(never)
    private mutating func parseNewExpr() throws -> Expr {
        let newTok = advance()
        if match(.dot) {
            if case .identifier("target") = current.kind, !current.escaped {
                advance()
                guard nonArrowFunctionDepth > 0 || classDepth > 0 else {
                    throw CompileError.parseError("new.target expression is not allowed here", current.line, current.col)
                }
                return .newTarget
            }
            throw CompileError.parseError("Expected 'target' after 'new.'", current.line, current.col)
        }
        let callee = try parseCallOrMember(allowCall: false)
        if case .optionalChain = callee {
            throw CompileError.parseError("Invalid optional chain inside new expression", newTok.line, newTok.col)
        }
        if case .superCall = callee {
            throw CompileError.parseError("'new super()' is not valid", newTok.line, newTok.col)
        }
        if isTypeScript && current.kind == .lt {
            _ = trySkipTSTypeArguments { next, sameLine in
                next == .lParen || next == .semicolon || next == .comma || next == .rParen ||
                next == .rBracket || next == .rBrace || next == .eof || !sameLine
            }
        }
        var args: [Expr] = []
        if match(.lParen) {
            args = try parseCallArgs()
        }
        return .newExpr(callee, args)
    }

    @inline(never)
    private mutating func parseArrayLiteral() throws -> Expr {
        try checkStack()
        let lBracketPos = pos
        advance()
        let prevAllowIn = allowIn
        allowIn = true
        defer { allowIn = prevAllowIn }
        var elems: [Expr] = []
        var sawSpread = false
        if current.kind != .rBracket {
            repeat {
                if current.kind == .rBracket { break } // trailing comma
                if current.kind == .comma {
                    elems.append(.hole) // elision [,]
                    continue
                }
                if match(.ellipsis) {
                    sawSpread = true
                    elems.append(.spread(try parseAssignment()))
                    if current.kind == .comma {
                        invalidDestructSpreadPositions.append(lBracketPos)
                    }
                } else {
                    if sawSpread {
                        invalidDestructSpreadPositions.append(lBracketPos)
                    }
                    elems.append(try parseAssignment())
                }
            } while match(.comma)
        }
        try expect(.rBracket, "']'")
        return .array(elems)
    }

    @inline(never)
    private mutating func parseObjectMethodExpr(
        name: String?,
        isAsync: Bool,
        isGen: Bool,
        accessorKind: String? = nil,
        tok: Token
    ) throws -> Expr {
        let prevAsync = asyncDepth
        let prevInAsyncParams = inAsyncParams
        let prevGen = generatorDepth
        let prevInGenParams = inGeneratorParams
        let prevStrict = inStrictMode
        let prevLoop = loopDepth
        let prevSwitch = switchDepth
        let prevLabels = activeLabels
        let prevStatic = inStaticBlock
        let prevSuperCall = allowSuperCall
        let prevSuperProp = allowSuperProp
        asyncDepth = 0; inAsyncParams = isAsync
        generatorDepth = 0; inGeneratorParams = isGen
        inStaticBlock = false; allowSuperCall = false; allowSuperProp = true
        loopDepth = 0; switchDepth = 0; activeLabels = []
        defer {
            asyncDepth = prevAsync; inAsyncParams = prevInAsyncParams
            generatorDepth = prevGen; inGeneratorParams = prevInGenParams
            inStrictMode = prevStrict; loopDepth = prevLoop; switchDepth = prevSwitch; activeLabels = prevLabels
            inStaticBlock = prevStatic; allowSuperCall = prevSuperCall; allowSuperProp = prevSuperProp
        }
        if isTypeScript {
            try skipTSTypeParameters()
        }
        let paramRes = try parseParamList(disallowDuplicates: true)
        var returnHint: TypeHint = .any
        if isTypeScript && match(.colon) {
            returnHint = try parseTSReturnTypeHint(allowFunctionType: true)
        }
        if accessorKind == "get" && (!paramRes.params.isEmpty || paramRes.restParam != nil) {
            throw CompileError.parseError("Getter must not have any formal parameters", tok.line, tok.col)
        }
        if accessorKind == "set" && (paramRes.params.count != 1 || paramRes.restParam != nil) {
            throw CompileError.parseError("Setter must have exactly one formal parameter", tok.line, tok.col)
        }
        let bodyHasUSD = current.kind == .lBrace && peekBodyHasUseStrict(at: pos + 1)
        if bodyHasUSD && !paramRes.isSimple {
            throw CompileError.parseError("Illegal 'use strict' directive in function with non-simple parameter list", tok.line, tok.col)
        }
        let bodyStrict = inStrictMode || bodyHasUSD
        if bodyStrict {
            for p in paramRes.boundNames {
                try validateStrictIdentifier(p, isBinding: true, line: tok.line, col: tok.col)
            }
        }
        inAsyncParams = false; inGeneratorParams = false
        asyncDepth = isAsync ? 1 : 0
        generatorDepth = isGen ? 1 : 0
        inStrictMode = bodyStrict
        functionDepth += 1
        nonArrowFunctionDepth += 1
        defer { functionDepth -= 1; nonArrowFunctionDepth -= 1 }
        let blockBody = try parseBlock(
            extraLexNames: Set(paramRes.boundNames),
            checkExtraAgainstVar: false,
            isFunctionBody: true
        )
        let body: [Stmt]
        if isGen {
            body = ResumableFunctions.lowerGenerator(preamble: paramRes.preamble, body: blockBody, isAsync: isAsync)
        } else if isAsync {
            body = ResumableFunctions.lowerAsync(preamble: paramRes.preamble, body: blockBody)
        } else if !paramRes.preamble.isEmpty {
            body = paramRes.preamble + [.varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil)] + blockBody
        } else {
            body = blockBody
        }
        return .functionExpr(
            name: name,
            params: paramRes.params,
            formalLength: paramRes.formalLength,
            restParam: paramRes.restParam,
            body: body,
            isArrow: false,
            isNonConstructor: true,
            isMethod: true,
            hasNonSimpleParams: !paramRes.isSimple,
            generatorKind: isGen ? (isAsync ? 2 : 1) : (isAsync ? 3 : 0),
            source: sourceSpan(from: tok),
            typeHints: paramRes.makeTypeHints(returnType: returnHint)
        )
    }

    @inline(never)
    private mutating func parseObjectLiteral() throws -> Expr {
        try checkStack()
        let lBracePos = pos
        advance()
        let prevAllowIn = allowIn
        allowIn = true
        defer { allowIn = prevAllowIn }
        var staticEntries: [(String, Expr)] = []
        var richItems: [ObjectPropItem] = []
        var isRich = false
        var sawSpread = false
        var sawProtoProp = false
        func promoteToRich() {
            if !isRich {
                isRich = true
                for (k, v) in staticEntries {
                    richItems.append(.staticProp(k, v))
                }
            }
        }
        if current.kind != .rBrace {
            repeat {
                if current.kind == .rBrace { break } // trailing comma
                if match(.ellipsis) {
                    sawSpread = true
                    promoteToRich()
                    richItems.append(.spread(try parseAssignment()))
                    if current.kind == .comma {
                        invalidDestructSpreadPositions.append(lBracePos)
                    }
                    continue
                }
                if sawSpread {
                    invalidDestructSpreadPositions.append(lBracePos)
                }
                // Getter / Setter shorthand: `{ get foo() { ... }, set foo(v) { ... } }`
                if case .identifier(let accKind) = current.kind, !current.escaped,
                   (accKind == "get" || accKind == "set"),
                   peek(1).kind != .colon && peek(1).kind != .lParen && peek(1).kind != .comma && peek(1).kind != .rBrace && peek(1).kind != .assign {
                    let accTok = advance()
                    promoteToRich()
                    let keyExpr: Expr
                    let fnName: String
                    if match(.lBracket) {
                        let savedCovers = coverInitPositions; let savedDupProtos = dupProtoPositions; let savedSpreads = invalidDestructSpreadPositions; let savedParens = parenPatternPositions
                        coverInitPositions = []; dupProtoPositions = []; invalidDestructSpreadPositions = []; parenPatternPositions = []
                        do {
                            keyExpr = try parseAssignment()
                            try ensureNoUncoveredInits()
                        } catch {
                            coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                            throw error
                        }
                        coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                        try expect(.rBracket, "']'")
                        fnName = accKind
                    } else {
                        let k = try parsePropertyName()
                        keyExpr = .string(k)
                        fnName = "\(accKind) \(k)"
                    }
                    let fnExpr = try parseObjectMethodExpr(name: fnName, isAsync: false, isGen: false, accessorKind: accKind, tok: accTok)
                    if accKind == "get" {
                        richItems.append(.getter(keyExpr, fnExpr))
                    } else {
                        richItems.append(.setter(keyExpr, fnExpr))
                    }
                    continue
                }
                // Async / Generator object methods: `{ *m() {}, async m() {}, async *m() {}, *[k]() {} }`
                var isObjMethodAsync = false
                var isObjMethodGen = false
                var methodStartTok: Token? = nil
                if case .identifier("async") = current.kind, !current.escaped,
                   peek(1).line == current.line,
                   peek(1).kind != .colon && peek(1).kind != .lParen && peek(1).kind != .comma && peek(1).kind != .rBrace && peek(1).kind != .assign {
                    isObjMethodAsync = true
                    methodStartTok = advance()
                }
                if match(.star) {
                    isObjMethodGen = true
                    if methodStartTok == nil { methodStartTok = previous }
                }
                if match(.lBracket) {
                    let keyTok = methodStartTok ?? previous
                    promoteToRich()
                    let savedCovers = coverInitPositions; let savedDupProtos = dupProtoPositions; let savedSpreads = invalidDestructSpreadPositions; let savedParens = parenPatternPositions
                    coverInitPositions = []; dupProtoPositions = []; invalidDestructSpreadPositions = []; parenPatternPositions = []
                    let keyExpr: Expr
                    do {
                        keyExpr = try parseAssignment()
                        try ensureNoUncoveredInits()
                    } catch {
                        coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                        throw error
                    }
                    coverInitPositions = savedCovers; dupProtoPositions = savedDupProtos; invalidDestructSpreadPositions = savedSpreads; parenPatternPositions = savedParens
                    try expect(.rBracket, "']'")
                    if current.kind == .lParen || isObjMethodAsync || isObjMethodGen || (isTypeScript && current.kind == .lt) {
                        let fnExpr = try parseObjectMethodExpr(name: nil, isAsync: isObjMethodAsync, isGen: isObjMethodGen, tok: keyTok)
                        richItems.append(.computedProp(keyExpr, fnExpr))
                    } else {
                        try expect(.colon, "':'")
                        let val = try parseAssignment()
                        richItems.append(.computedProp(keyExpr, val))
                    }
                    continue
                }
                let keyTokPos = pos
                let keyTok = current
                let key = try parsePropertyName()
                let valExpr: Expr
                if current.kind == .lParen || isObjMethodAsync || isObjMethodGen || (isTypeScript && current.kind == .lt) {
                    valExpr = try parseObjectMethodExpr(name: key, isAsync: isObjMethodAsync, isGen: isObjMethodGen, tok: methodStartTok ?? keyTok)
                } else if match(.colon) {
                    let rhs = try parseAssignment()
                    if key == "__proto__" {
                        if sawProtoProp {
                            dupProtoPositions.append((keyTokPos, keyTok.line, keyTok.col))
                        }
                        sawProtoProp = true
                        promoteToRich()
                        richItems.append(.setProto(rhs))
                        continue
                    }
                    valExpr = Self.inferName(rhs, name: key)
                } else if match(.assign) {
                    // CoverInitializedName `{ a = defaultVal }` for destructuring assignment
                    try expectShorthandIdent(tok: keyTok, keyName: key, declKind: nil)
                    let eqTok = previous
                    let eqPos = pos - 1
                    let savedCovers = coverInitPositions
                    let savedDupProtos = dupProtoPositions
                    coverInitPositions = []
                    dupProtoPositions = []
                    let defExpr: Expr
                    do {
                        defExpr = try parseAssignment()
                        try ensureNoUncoveredInits()
                    } catch {
                        coverInitPositions = savedCovers
                        dupProtoPositions = savedDupProtos
                        throw error
                    }
                    coverInitPositions = savedCovers
                    dupProtoPositions = savedDupProtos
                    coverInitPositions.append((eqPos, eqTok.line, eqTok.col))
                    valExpr = .assign(.identifier(key), .assign, Self.inferName(defExpr, name: key))
                } else {
                    try expectShorthandIdent(tok: keyTok, keyName: key, declKind: nil)
                    valExpr = .identifier(key)
                }
                if isRich {
                    richItems.append(.staticProp(key, valExpr))
                } else {
                    staticEntries.append((key, valExpr))
                }
            } while match(.comma)
        }
        try expect(.rBrace, "'}'")
        return isRich ? .objectRich(richItems) : .object(staticEntries)
    }

    mutating func parseFuncExpr(isAsync: Bool) throws -> Expr {
        try checkStack()
        let startTok = isAsync ? previous : current
        let fnTok = advance() // function
        let isGen = match(.star)
        var name: String? = nil
        var nameTok: Token? = nil
        if case .identifier(let s) = current.kind {
            let isIllegalFuncExprName: Bool = {
                if Self.reservedWords.contains(s) { return true }
                if inStrictMode && Self.strictReservedWords.contains(s) { return true }
                if isGen && s == "yield" { return true }
                if (isAsync || isModule) && s == "await" { return true }
                if current.escaped && (s == "yield" && isGen || s == "await" && (isAsync || isModule)) { return true }
                return false
            }()
            if !isIllegalFuncExprName {
                if inStrictMode && (s == "eval" || s == "arguments") {
                    throw CompileError.parseError("Unexpected '\(s)' in strict mode", current.line, current.col)
                }
                nameTok = current
                name = s
                advance()
            }
        } else if !inStrictMode && current.kind == .kwLet {
            nameTok = current
            name = "let"
            advance()
        } else if current.kind == .kwUndefined {
            nameTok = current
            name = "undefined"
            advance()
        }
        if isTypeScript {
            try skipTSTypeParameters()
        }
        let prevAsync = asyncDepth
        let prevInAsyncParams = inAsyncParams
        let prevGen = generatorDepth
        let prevInGenParams = inGeneratorParams
        let prevStrict = inStrictMode
        let prevLoop = loopDepth
        let prevSwitch = switchDepth
        let prevLabels = activeLabels
        let prevSuperCall = allowSuperCall
        let prevSuperProp = allowSuperProp
        let prevStatic = inStaticBlock
        asyncDepth = 0
        inAsyncParams = isAsync
        generatorDepth = 0
        inGeneratorParams = isGen
        inStaticBlock = false
        allowSuperCall = false
        allowSuperProp = false
        defer {
            asyncDepth = prevAsync
            inAsyncParams = prevInAsyncParams
            generatorDepth = prevGen
            inGeneratorParams = prevInGenParams
            inStrictMode = prevStrict
            loopDepth = prevLoop
            switchDepth = prevSwitch
            activeLabels = prevLabels
            allowSuperCall = prevSuperCall
            allowSuperProp = prevSuperProp
            inStaticBlock = prevStatic
        }
        nonArrowFunctionDepth += 1
        defer { nonArrowFunctionDepth -= 1 }
        let paramRes = try parseParamList()
        var returnHint: TypeHint = .any
        if isTypeScript && match(.colon) {
            returnHint = try parseTSReturnTypeHint(allowFunctionType: true)
        }
        if !isAsync && !isGen, case .lazyBody(let fnStart, let fnEnd, let fnLine, let fnCol, let fnEndLine, let hasUSD) = current.kind {
            if hasUSD && !paramRes.isSimple {
                throw CompileError.parseError("Illegal 'use strict' directive in function with non-simple parameter list", fnTok.line, fnTok.col)
            }
            let bodyStrict = inStrictMode || hasUSD
            if bodyStrict {
                if paramRes.hasDuplicates {
                    throw CompileError.parseError("Duplicate parameter name not allowed in this context", fnTok.line, fnTok.col)
                }
                if let name {
                    try validateStrictIdentifier(name, isBinding: true, line: nameTok?.line ?? fnTok.line, col: nameTok?.col ?? fnTok.col)
                }
                for p in paramRes.boundNames {
                    try validateStrictIdentifier(p, isBinding: true, line: fnTok.line, col: fnTok.col)
                }
            }
            advance()
            let desc = LazyFunctionDesc(
                fnByteStart: UInt32(fnStart),
                fnByteEnd: UInt32(fnEnd),
                startLine: UInt32(fnLine),
                startCol: UInt32(fnCol),
                endLine: UInt32(fnEndLine),
                isStrictEnclosing: inStrictMode,
                bodyHasUseStrict: hasUSD,
                isFuncDecl: false,
                isTypeScript: isTypeScript
            )
            return .functionExpr(
                name: name,
                params: paramRes.params,
                formalLength: paramRes.formalLength,
                restParam: paramRes.restParam,
                body: [.lazyBody(desc)],
                isArrow: false,
                isNonConstructor: false,
                isMethod: false,
                hasExplicitName: name != nil,
                hasNonSimpleParams: !paramRes.isSimple,
                generatorKind: 0,
                source: sourceSpan(from: startTok),
                typeHints: paramRes.makeTypeHints(returnType: returnHint)
            )
        }
        let bodyHasUSD = current.kind == .lBrace && peekBodyHasUseStrict(at: pos + 1)
        if bodyHasUSD && !paramRes.isSimple {
            throw CompileError.parseError("Illegal 'use strict' directive in function with non-simple parameter list", fnTok.line, fnTok.col)
        }
        let bodyStrict = inStrictMode || bodyHasUSD
        if bodyStrict {
            if paramRes.hasDuplicates {
                throw CompileError.parseError("Duplicate parameter name not allowed in this context", fnTok.line, fnTok.col)
            }
            if let name {
                try validateStrictIdentifier(name, isBinding: true, line: nameTok?.line ?? fnTok.line, col: nameTok?.col ?? fnTok.col)
            }
            for p in paramRes.boundNames {
                try validateStrictIdentifier(p, isBinding: true, line: fnTok.line, col: fnTok.col)
            }
        }
        inAsyncParams = false
        inGeneratorParams = false
        asyncDepth = isAsync ? 1 : 0
        generatorDepth = isGen ? 1 : 0
        inStrictMode = bodyStrict
        loopDepth = 0
        switchDepth = 0
        activeLabels = []
        functionDepth += 1
        nonArrowFunctionDepth += 1
        defer { functionDepth -= 1; nonArrowFunctionDepth -= 1 }
        let blockBody = try parseBlock(
            extraLexNames: Set(paramRes.boundNames),
            checkExtraAgainstVar: false,
            isFunctionBody: true
        )
        let body: [Stmt]
        if isGen {
            body = ResumableFunctions.lowerGenerator(preamble: paramRes.preamble, body: blockBody, isAsync: isAsync)
        } else if isAsync {
            body = ResumableFunctions.lowerAsync(preamble: paramRes.preamble, body: blockBody)
        } else if !paramRes.preamble.isEmpty {
            body = paramRes.preamble + [.varDecl(kind: .varKind, name: "__ch_param_body_split", initExpr: nil)] + blockBody
        } else {
            body = blockBody
        }
        return .functionExpr(
            name: name,
            params: paramRes.params,
            formalLength: paramRes.formalLength,
            restParam: paramRes.restParam,
            body: body,
            isArrow: false,
            isNonConstructor: isAsync || isGen,
            isMethod: false,
            hasExplicitName: name != nil,
            hasNonSimpleParams: !paramRes.isSimple,
            generatorKind: isGen ? (isAsync ? 2 : 1) : (isAsync ? 3 : 0),
            source: sourceSpan(from: startTok),
            typeHints: paramRes.makeTypeHints(returnType: returnHint)
        )
    }
}
