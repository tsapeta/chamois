import Foundation

public struct Parser {
    private let tokens: [Token]
    private var pos: Int = 0
    private var allowIn: Bool = true
    private var tmpSeq: Int = 0
    private var functionDepth: Int = 0
    private var asyncDepth: Int = 0
    private var generatorDepth: Int = 0
    private var inGeneratorParams: Bool = false
    private var classDepth: Int = 0

    private mutating func freshTemp(_ prefix: String = "__ch_d") -> String {
        tmpSeq += 1
        return "\(prefix)\(tmpSeq)"
    }

    private indirect enum BindingPattern {
        case ident(String)
        case array([(BindingPattern?, Expr?)], rest: BindingPattern?)
        case object([(keyExpr: Expr, staticKey: String?, target: BindingPattern, defaultExpr: Expr?)], rest: String?)
    }

    public init(_ tokens: [Token]) {
        self.tokens = tokens
    }

    private var current: Token { tokens[pos] }
    private var previous: Token { pos > 0 ? tokens[pos - 1] : tokens[0] }
    private func peek(_ offset: Int = 0) -> Token {
        let i = min(pos + offset, tokens.count - 1)
        return tokens[i]
    }

    @discardableResult
    private mutating func advance() -> Token {
        let t = tokens[pos]
        if pos + 1 < tokens.count { pos += 1 }
        return t
    }

    private mutating func match(_ kind: TokenKind) -> Bool {
        if current.kind == kind {
            advance()
            return true
        }
        return false
    }

    @discardableResult
    private mutating func expect(_ kind: TokenKind, _ msg: String) throws -> Token {
        if current.kind == kind {
            return advance()
        }
        throw CompileError.parseError("Expected \(msg), got \(current.kind)", current.line, current.col)
    }

    private static let reservedWords: Set<String> = [
        "break", "case", "catch", "class", "const", "continue", "debugger", "default",
        "delete", "do", "else", "enum", "export", "extends", "false", "finally",
        "for", "function", "if", "import", "in", "instanceof", "new", "null",
        "return", "super", "switch", "this", "throw", "true", "try", "typeof",
        "var", "void", "while", "with"
    ]

    private func isIllegalIdent(_ s: String, escaped: Bool) -> Bool {
        if s == "enum" || s == "export" || s == "import" { return true }
        if escaped && Self.reservedWords.contains(s) { return true }
        if (generatorDepth > 0 || inGeneratorParams) && s == "yield" { return true }
        if asyncDepth > 0 && s == "await" { return true }
        return false
    }

    private mutating func expectIdent(_ msg: String = "identifier") throws -> String {
        if case .identifier(let s) = current.kind {
            if isIllegalIdent(s, escaped: current.escaped) {
                throw CompileError.parseError("Unexpected reserved word '\(s)'", current.line, current.col)
            }
            advance()
            return s
        }
        if current.kind == .kwUndefined {
            advance()
            return "undefined"
        }
        throw CompileError.parseError("Expected \(msg), got \(current.kind)", current.line, current.col)
    }

    private mutating func consumeOptionalSemicolon() {
        _ = match(.semicolon)
    }

    /// Infer `.name` for anonymous function/arrow/class expressions when bound to a static name.
    private static func inferName(_ expr: Expr, name: String) -> Expr {
        switch expr {
        case .functionExpr(nil, let params, let fl, let rest, let body, let isArrow):
            return .functionExpr(name: name, params: params, formalLength: fl, restParam: rest, body: body, isArrow: isArrow)
        case .classExpr(nil, let sc, let ctor, let methods, let fields, let sbs):
            return .classExpr(name: name, superClass: sc, constructor: ctor, methods: methods, fields: fields, staticBlocks: sbs)
        default:
            return expr
        }
    }

    public mutating func parseProgram() throws -> [Stmt] {
        var stmts: [Stmt] = []
        while current.kind != .eof {
            stmts.append(try parseStatement())
        }
        return stmts
    }

    private mutating func parseStatement() throws -> Stmt {
        switch current.kind {
        case .lBrace:
            return .block(try parseBlock())
        case .kwLet, .kwConst, .kwVar:
            return try parseVarDecl(consumeSemi: true)
        case .kwFunction:
            return try parseFuncDecl(isAsync: false)
        case .identifier("async") where !current.escaped && peek(1).kind == .kwFunction && peek(1).line == current.line:
            advance() // async
            return try parseFuncDecl(isAsync: true)
        case .kwClass:
            return try parseClassDecl()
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
        case .kwBreak:
            let kwLine = current.line
            advance()
            var label: String? = nil
            if current.line == kwLine, case .identifier(let lbl) = current.kind, !isIllegalIdent(lbl, escaped: current.escaped) {
                advance()
                label = lbl
            }
            consumeOptionalSemicolon()
            return .breakStmt(label)
        case .kwContinue:
            let kwLine = current.line
            advance()
            var label: String? = nil
            if current.line == kwLine, case .identifier(let lbl) = current.kind, !isIllegalIdent(lbl, escaped: current.escaped) {
                advance()
                label = lbl
            }
            consumeOptionalSemicolon()
            return .continueStmt(label)
        case .kwReturn:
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
            consumeOptionalSemicolon()
            return .returnStmt(e)
        case .kwThrow:
            let throwLine = current.line
            advance()
            if current.kind == .semicolon || current.kind == .eof || current.line != throwLine {
                throw CompileError.parseError("Illegal newline after throw", current.line, current.col)
            }
            let e = try parseExpression()
            consumeOptionalSemicolon()
            return .throwStmt(e)
        case .kwTry:
            return try parseTryStmt()
        case .kwDebugger:
            advance()
            consumeOptionalSemicolon()
            return .debuggerStmt
        case .semicolon:
            advance()
            return .block([])
        case .identifier(let s) where peek(1).kind == .colon && !isIllegalIdent(s, escaped: current.escaped):
            advance() // label name
            advance() // ':'
            let body = try parseStatement()
            return .labeled(label: s, body: body)
        default:
            let e = try parseExpression()
            consumeOptionalSemicolon()
            return .expr(e)
        }
    }

    private mutating func parseBlock() throws -> [Stmt] {
        try expect(.lBrace, "'{'")
        var stmts: [Stmt] = []
        while current.kind != .rBrace && current.kind != .eof {
            stmts.append(try parseStatement())
        }
        try expect(.rBrace, "'}'")
        return stmts
    }

    private mutating func parseBindingPattern(declKind: VarDeclKind?) throws -> BindingPattern {
        if match(.lBracket) {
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
            var props: [(keyExpr: Expr, staticKey: String?, target: BindingPattern, defaultExpr: Expr?)] = []
            var rest: String? = nil
            while current.kind != .rBrace && current.kind != .eof {
                if match(.ellipsis) {
                    let rName = try expectIdent("rest property name")
                    if (declKind == .letKind || declKind == .constKind) && rName == "let" {
                        throw CompileError.parseError("let is disallowed as a lexically bound name", current.line, current.col)
                    }
                    rest = rName
                    if current.kind == .comma {
                        throw CompileError.parseError("Rest element may not have a trailing comma", current.line, current.col)
                    }
                    break
                }
                if match(.lBracket) {
                    let keyExpr = try parseExpression()
                    try expect(.rBracket, "']'")
                    try expect(.colon, "':'")
                    let target = try parseBindingPattern(declKind: declKind)
                    var def: Expr? = nil
                    if match(.assign) { def = try parseAssignment() }
                    props.append((keyExpr, nil, target, def))
                } else {
                    let keyTok = current
                    let keyName = try parsePropertyName()
                    let target: BindingPattern
                    var def: Expr? = nil
                    if match(.colon) {
                        target = try parseBindingPattern(declKind: declKind)
                        if match(.assign) { def = try parseAssignment() }
                    } else {
                        if case .identifier(let s) = keyTok.kind, isIllegalIdent(s, escaped: keyTok.escaped) {
                            throw CompileError.parseError("Unexpected reserved word '\(s)'", keyTok.line, keyTok.col)
                        }
                        if (declKind == .letKind || declKind == .constKind) && keyName == "let" {
                            throw CompileError.parseError("let is disallowed as a lexically bound name", keyTok.line, keyTok.col)
                        }
                        target = .ident(keyName)
                        if match(.assign) { def = try parseAssignment() }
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
            let iterTmp = freshTemp("__ch_it")
            let nextTmp = freshTemp("__ch_nx")
            let doneTmp = freshTemp("__ch_dn")
            let errTmp = freshTemp("__ch_ie")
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
                let itemTmp = freshTemp("__ch_el")
                let stepTmp = freshTemp("__ch_st")
                tryStmts.append(.varDecl(kind: .varKind, name: itemTmp, initExpr: .undefined))
                // Set done = true before step() so if next() or step.done throws, IteratorClose is NOT invoked per ES6
                tryStmts.append(.ifStmt(
                    cond: .unary(.not, doneId),
                    thenBranch: .block([
                        .expr(.assign(doneId, .assign, .bool(true))),
                        .varDecl(kind: .varKind, name: stepTmp, initExpr: .call(.identifier("__ch_iter_step"), [iterId, nextId])),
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
                let restTmp = freshTemp("__ch_rs")
                let stepTmp = freshTemp("__ch_st")
                tryStmts.append(.varDecl(kind: .varKind, name: restTmp, initExpr: .array([])))
                tryStmts.append(.whileStmt(
                    cond: .unary(.not, doneId),
                    body: .block([
                        .expr(.assign(doneId, .assign, .bool(true))),
                        .varDecl(kind: .varKind, name: stepTmp, initExpr: .call(.identifier("__ch_iter_step"), [iterId, nextId])),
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
                tryStmts.append(contentsOf: desugarBinding(rest, from: .identifier(restTmp), isDecl: isDecl, declKind: declKind))
            }

            stmts.append(.tryCatch(
                tryBody: tryStmts,
                catchVar: errTmp,
                catchBody: [
                    .ifStmt(
                        cond: .unary(.not, doneId),
                        thenBranch: .expr(.call(.identifier("__ch_iter_close_quiet"), [iterId])),
                        elseBranch: nil
                    ),
                    .throwStmt(.identifier(errTmp)),
                ],
                finallyBody: nil,
                keepOuterScope: true
            ))
            stmts.append(.ifStmt(
                cond: .unary(.not, doneId),
                thenBranch: .expr(.call(.identifier("__ch_iter_close"), [iterId])),
                elseBranch: nil
            ))
            return stmts
        case .object(let props, let rest):
            let tmp = freshTemp("__ch_obj")
            var stmts: [Stmt] = [.varDecl(kind: .varKind, name: tmp, initExpr: srcExpr)]
            let srcId = Expr.identifier(tmp)
            var excluded: [Expr] = []
            for (keyExpr, staticKey, target, defExpr) in props {
                let propExpr: Expr
                if let sk = staticKey {
                    propExpr = .member(srcId, sk)
                    excluded.append(.string(sk))
                } else {
                    let kTmp = freshTemp("__ch_k")
                    stmts.append(.varDecl(kind: .varKind, name: kTmp, initExpr: keyExpr))
                    propExpr = .index(srcId, .identifier(kTmp))
                    excluded.append(.identifier(kTmp))
                }
                if let defExpr {
                    let valTmp = freshTemp("__ch_v")
                    stmts.append(.varDecl(kind: .varKind, name: valTmp, initExpr: propExpr))
                    let cond = Expr.binary(.strictEq, .identifier(valTmp), .undefined)
                    let namedDef: Expr = {
                        if case .ident(let n) = target { return Self.inferName(defExpr, name: n) }
                        return defExpr
                    }()
                    stmts.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(valTmp), .assign, namedDef)), elseBranch: nil))
                    stmts.append(contentsOf: desugarBinding(target, from: .identifier(valTmp), isDecl: isDecl, declKind: declKind))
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

    private mutating func parseVarDecl(consumeSemi: Bool) throws -> Stmt {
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
                try expect(.assign, "'=' after destructuring pattern")
                let initExpr = try parseAssignment()
                decls.append(contentsOf: desugarBinding(pat, from: initExpr, isDecl: true, declKind: declKind))
            } else {
                let nameTok = current
                let name = try expectIdent("variable name")
                if (declKind == .letKind || declKind == .constKind) && name == "let" {
                    throw CompileError.parseError("let is disallowed as a lexically bound name", nameTok.line, nameTok.col)
                }
                var initExpr: Expr? = nil
                if match(.assign) {
                    initExpr = Self.inferName(try parseAssignment(), name: name)
                } else if declKind == .constKind {
                    throw CompileError.parseError("Missing initializer in const declaration", nameTok.line, nameTok.col)
                }
                decls.append(.varDecl(kind: declKind, name: name, initExpr: initExpr))
            }
        } while match(.comma)
        if consumeSemi { consumeOptionalSemicolon() }
        return decls.count == 1 ? decls[0] : .seq(decls)
    }

    private mutating func parseParamList(disallowDuplicates: Bool = false) throws -> (params: [String], formalLength: Int, restParam: String?, preamble: [Stmt]) {
        try expect(.lParen, "'('")
        var params: [String] = []
        var formalLength: Int? = nil
        var restParam: String? = nil
        var preamble: [Stmt] = []
        var seenNames: Set<String> = []
        var hasComplexParam = false

        if current.kind != .rParen {
            repeat {
                if current.kind == .rParen { break } // trailing comma
                if match(.ellipsis) {
                    hasComplexParam = true
                    if formalLength == nil { formalLength = params.count }
                    if current.kind == .lBracket || current.kind == .lBrace {
                        let pat = try parseBindingPattern(declKind: .varKind)
                        let rName = freshTemp("__ch_rest")
                        restParam = rName
                        preamble.append(contentsOf: desugarBinding(pat, from: .identifier(rName), isDecl: true))
                    } else {
                        let rTok = current
                        let rName = try expectIdent("rest parameter name")
                        if (disallowDuplicates || hasComplexParam) && !seenNames.insert(rName).inserted {
                            throw CompileError.parseError("Duplicate parameter name '\(rName)'", rTok.line, rTok.col)
                        }
                        restParam = rName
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
                    let pat = try parseBindingPattern(declKind: .varKind)
                    let pName = freshTemp("__ch_p")
                    params.append(pName)
                    if match(.assign) {
                        if formalLength == nil { formalLength = params.count - 1 }
                        let def = try parseAssignment()
                        let cond = Expr.binary(.strictEq, .identifier(pName), .undefined)
                        preamble.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(pName), .assign, def)), elseBranch: nil))
                    }
                    preamble.append(contentsOf: desugarBinding(pat, from: .identifier(pName), isDecl: true))
                } else {
                    let pTok = current
                    let pName = try expectIdent("parameter name")
                    if !seenNames.insert(pName).inserted && (disallowDuplicates || hasComplexParam) {
                        throw CompileError.parseError("Duplicate parameter name '\(pName)'", pTok.line, pTok.col)
                    }
                    params.append(pName)
                    if match(.assign) {
                        hasComplexParam = true
                        if formalLength == nil { formalLength = params.count - 1 }
                        let def = Self.inferName(try parseAssignment(), name: pName)
                        let cond = Expr.binary(.strictEq, .identifier(pName), .undefined)
                        preamble.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(pName), .assign, def)), elseBranch: nil))
                    }
                }
            } while match(.comma)
        }
        try expect(.rParen, "')'")
        return (params, formalLength ?? params.count, restParam, preamble)
    }

    private mutating func parseFuncDecl(isAsync: Bool = false) throws -> Stmt {
        advance() // function
        let isGen = match(.star)
        let name = try expectIdent("function name")
        let prevAsync = asyncDepth
        let prevGen = generatorDepth
        let prevInGenParams = inGeneratorParams
        asyncDepth = isAsync ? 1 : 0
        generatorDepth = 0
        inGeneratorParams = isGen
        let (params, formalLength, restParam, preamble) = try parseParamList()
        inGeneratorParams = false
        generatorDepth = isGen ? 1 : 0
        functionDepth += 1
        defer {
            functionDepth -= 1
            asyncDepth = prevAsync
            generatorDepth = prevGen
            inGeneratorParams = prevInGenParams
        }
        let blockBody = try parseBlock()
        let body: [Stmt]
        if isGen {
            body = GeneratorLowering.lower(preamble: preamble, body: blockBody, isAsync: isAsync)
        } else if isAsync {
            body = AsyncLowering.lower(body: preamble + blockBody, isArrow: false)
        } else {
            body = preamble + blockBody
        }
        return .funcDecl(name: name, params: params, formalLength: formalLength, restParam: restParam, body: body)
    }

    private mutating func parseClassTail(requireName: Bool) throws -> (
        name: String?,
        superClass: Expr?,
        constructor: ClassMethod?,
        methods: [ClassMethod],
        fields: [ClassField],
        staticBlocks: [[Stmt]]
    ) {
        var name: String? = nil
        if requireName {
            name = try expectIdent("class name")
        } else if case .identifier(let s) = current.kind, !isIllegalIdent(s, escaped: current.escaped) {
            name = s
            advance()
        }
        var superClass: Expr? = nil
        if match(.kwExtends) {
            superClass = try parseCallOrMember(allowCall: true)
        }
        try expect(.lBrace, "'{'")
        classDepth += 1
        defer { classDepth -= 1 }

        var ctor: ClassMethod? = nil
        var methods: [ClassMethod] = []
        var fields: [ClassField] = []
        var staticBlocks: [[Stmt]] = []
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
            var isStatic = false
            let elemTok = current
            if case .identifier("static") = current.kind, !current.escaped,
               peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon && peek(1).kind != .rBrace {
                isStatic = true
                advance()
                // Static initialization block: `static { ... }`
                if current.kind == .lBrace {
                    functionDepth += 1
                    let blockBody = try parseBlock()
                    functionDepth -= 1
                    staticBlocks.append(blockBody)
                    continue
                }
            }

            var memberKind: ClassMemberKind = .method
            var isMethodAsync = false
            var isMethodGen = false
            if case .identifier(let mod) = current.kind, !current.escaped, (mod == "get" || mod == "set"),
               peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon && peek(1).kind != .rBrace {
                memberKind = (mod == "get") ? .getter : .setter
                advance()
            } else {
                if case .identifier("async") = current.kind, !current.escaped,
                   peek(1).line == current.line,
                   peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon && peek(1).kind != .rBrace {
                    isMethodAsync = true
                    advance()
                }
                if match(.star) {
                    isMethodGen = true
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
                try expect(.rBracket, "']'")
            } else {
                staticName = try parsePropertyName()
            }

            if current.kind == .lParen {
                let prevAsync = asyncDepth
                let prevGen = generatorDepth
                let prevInGenParams = inGeneratorParams
                asyncDepth = isMethodAsync ? 1 : 0
                generatorDepth = 0
                inGeneratorParams = isMethodGen
                let (params, formalLength, restParam, preamble) = try parseParamList(disallowDuplicates: true)
                inGeneratorParams = false
                generatorDepth = isMethodGen ? 1 : 0
                if memberKind == .getter && (!params.isEmpty || restParam != nil) {
                    asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                    throw CompileError.parseError("Getter must not have any formal parameters", keyTok.line, keyTok.col)
                }
                if memberKind == .setter && (params.count != 1 || restParam != nil) {
                    asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                    throw CompileError.parseError("Setter must have exactly one formal parameter", keyTok.line, keyTok.col)
                }
                functionDepth += 1
                let blockBody: [Stmt]
                do {
                    blockBody = try parseBlock()
                } catch {
                    functionDepth -= 1; asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                    throw error
                }
                functionDepth -= 1
                asyncDepth = prevAsync
                generatorDepth = prevGen
                inGeneratorParams = prevInGenParams

                let body: [Stmt]
                if isMethodGen {
                    body = GeneratorLowering.lower(preamble: preamble, body: blockBody, isAsync: isMethodAsync)
                } else if isMethodAsync {
                    body = AsyncLowering.lower(body: preamble + blockBody, isArrow: false)
                } else {
                    body = preamble + blockBody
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
                        params: params,
                        formalLength: formalLength,
                        restParam: restParam,
                        body: body,
                        isStatic: false
                    )
                } else {
                    let m = ClassMethod(
                        name: staticName,
                        keyExpr: keyExpr,
                        isPrivate: isPrivate,
                        kind: memberKind,
                        params: params,
                        formalLength: formalLength,
                        restParam: restParam,
                        body: body,
                        isStatic: isStatic
                    )
                    methods.append(m)
                }
            } else {
                // Class field declaration: `x = expr;`, `#x = expr;`, `[k] = expr;`, or `x;`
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
                if match(.assign) {
                    let rhs = try parseAssignment()
                    initExpr = staticName.map { Self.inferName(rhs, name: $0) } ?? rhs
                }
                consumeOptionalSemicolon()
                fields.append(ClassField(name: staticName, keyExpr: keyExpr, isPrivate: isPrivate, isStatic: isStatic, initExpr: initExpr))
            }
        }
        try expect(.rBrace, "'}'")
        return (name, superClass, ctor, methods, fields, staticBlocks)
    }

    private mutating func parseClassDecl() throws -> Stmt {
        advance() // class
        let (name, superClass, ctor, methods, fields, staticBlocks) = try parseClassTail(requireName: true)
        return .classDecl(name: name!, superClass: superClass, constructor: ctor, methods: methods, fields: fields, staticBlocks: staticBlocks)
    }

    private mutating func parseIfStmt() throws -> Stmt {
        advance() // if
        try expect(.lParen, "'('")
        let cond = try parseExpression()
        try expect(.rParen, "')'")
        let thenBranch = try parseStatement()
        var elseBranch: Stmt? = nil
        if match(.kwElse) {
            elseBranch = try parseStatement()
        }
        return .ifStmt(cond: cond, thenBranch: thenBranch, elseBranch: elseBranch)
    }

    private mutating func parseWhileStmt() throws -> Stmt {
        advance() // while
        try expect(.lParen, "'('")
        let cond = try parseExpression()
        try expect(.rParen, "')'")
        let body = try parseStatement()
        return .whileStmt(cond: cond, body: body)
    }

    private mutating func parseDoWhileStmt() throws -> Stmt {
        advance() // do
        let body = try parseStatement()
        try expect(.kwWhile, "'while'")
        try expect(.lParen, "'('")
        let cond = try parseExpression()
        try expect(.rParen, "')'")
        consumeOptionalSemicolon()
        return .doWhileStmt(body: body, cond: cond)
    }

    private mutating func parseSwitchStmt() throws -> Stmt {
        advance() // switch
        try expect(.lParen, "'('")
        let disc = try parseExpression()
        try expect(.rParen, "')'")
        try expect(.lBrace, "'{'")
        var cases: [SwitchCase] = []
        var sawDefault = false
        while current.kind != .rBrace && current.kind != .eof {
            let test: Expr?
            if match(.kwCase) {
                test = try parseExpression()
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
                body.append(try parseStatement())
            }
            cases.append(SwitchCase(test: test, body: body))
        }
        try expect(.rBrace, "'}'")
        return .switchStmt(discriminant: disc, cases: cases)
    }

    private mutating func parseForStmt() throws -> Stmt {
        advance() // for
        try expect(.lParen, "'('")
        var initStmt: Stmt? = nil
        if !match(.semicolon) {
            if current.kind == .kwLet || current.kind == .kwConst || current.kind == .kwVar {
                let declKind: VarDeclKind = current.kind == .kwLet ? .letKind : (current.kind == .kwConst ? .constKind : .varKind)
                let next1 = peek(1).kind
                let next2 = peek(2).kind
                let isSimpleIdent: Bool = {
                    if case .identifier = next1 { return true }
                    return next1 == .kwUndefined
                }()
                if isSimpleIdent && (next2 == .kwIn || next2 == .identifier("of")) {
                    advance() // let/const/var
                    let nameTok = current
                    let name = try expectIdent("loop variable")
                    if (declKind == .letKind || declKind == .constKind) && name == "let" {
                        throw CompileError.parseError("let is disallowed as a lexically bound name", nameTok.line, nameTok.col)
                    }
                    let isIn = match(.kwIn)
                    if !isIn { advance() } // 'of'
                    let iterable = try parseExpression()
                    try expect(.rParen, "')'")
                    let body = try parseStatement()
                    return isIn
                        ? .forInStmt(isDecl: true, declKind: declKind, target: .identifier(name), iterable: iterable, body: body)
                        : .forOfStmt(isDecl: true, declKind: declKind, target: .identifier(name), iterable: iterable, body: body)
                }
                if next1 == .lBracket || next1 == .lBrace {
                    let saved = pos
                    advance() // let/const/var
                    if let pat = try? parseBindingPattern(declKind: declKind),
                       (current.kind == .kwIn || current.kind == .identifier("of")) {
                        let isIn = match(.kwIn)
                        if !isIn { advance() } // 'of'
                        let iterable = try parseExpression()
                        try expect(.rParen, "')'")
                        let body = try parseStatement()
                        let tmp = freshTemp("__ch_for")
                        let desugared = desugarBinding(pat, from: .identifier(tmp), isDecl: true, declKind: declKind)
                        let wrappedBody = Stmt.block(desugared + [body])
                        return isIn
                            ? .forInStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: iterable, body: wrappedBody)
                            : .forOfStmt(isDecl: true, declKind: .varKind, target: .identifier(tmp), iterable: iterable, body: wrappedBody)
                    }
                    pos = saved
                }
                let prevAllowIn = allowIn
                allowIn = false
                initStmt = try parseVarDecl(consumeSemi: false)
                allowIn = prevAllowIn
                if current.kind == .kwIn || current.kind == .identifier("of") {
                    throw CompileError.parseError("Invalid initializer in for-in/of loop", current.line, current.col)
                }
                try expect(.semicolon, "';'")
            } else {
                let prevAllowIn = allowIn
                allowIn = false
                let initExpr = try parseExpression()
                allowIn = prevAllowIn
                if match(.kwIn) {
                    let iterable = try parseExpression()
                    try expect(.rParen, "')'")
                    let body = try parseStatement()
                    return .forInStmt(isDecl: false, target: initExpr, iterable: iterable, body: body)
                }
                if case .identifier("of") = current.kind {
                    advance()
                    let iterable = try parseExpression()
                    try expect(.rParen, "')'")
                    let body = try parseStatement()
                    return .forOfStmt(isDecl: false, target: initExpr, iterable: iterable, body: body)
                }
                initStmt = .expr(initExpr)
                try expect(.semicolon, "';'")
            }
        }
        var cond: Expr? = nil
        if current.kind != .semicolon {
            cond = try parseExpression()
        }
        try expect(.semicolon, "';'")
        var update: Expr? = nil
        if current.kind != .rParen {
            update = try parseExpression()
        }
        try expect(.rParen, "')'")
        let body = try parseStatement()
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
            if match(.lParen) {
                if current.kind == .lBracket || current.kind == .lBrace {
                    let pat = try parseBindingPattern(declKind: .letKind)
                    let tmp = freshTemp("__ch_exc")
                    catchVar = tmp
                    catchPreamble = desugarBinding(pat, from: .identifier(tmp), isDecl: true, declKind: .letKind)
                } else {
                    catchVar = try expectIdent("catch variable")
                }
                try expect(.rParen, "')'")
            }
            catchBody = catchPreamble + (try parseBlock())
        }
        if match(.kwFinally) {
            finallyBody = try parseBlock()
        }
        if catchBody == nil && finallyBody == nil {
            throw CompileError.parseError("Expected 'catch' or 'finally' after try block", current.line, current.col)
        }
        return .tryCatch(tryBody: tryBody, catchVar: catchVar, catchBody: catchBody, finallyBody: finallyBody)
    }

    // MARK: - Expressions

    private mutating func parseExpression() throws -> Expr {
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

    private mutating func parseAssignment() throws -> Expr {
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

        let lhs = try parseTernary()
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
            advance()
            var rhs = try parseAssignment()
            if case .identifier(let n) = lhs {
                rhs = Self.inferName(rhs, name: n)
            }
            return .assign(lhs, op, rhs)
        }
        return lhs
    }

    private mutating func tryParseArrowFunction() throws -> Expr? {
        let saved = pos
        var isAsync = false
        if case .identifier("async") = current.kind, !current.escaped {
            let nextTok = peek(1)
            if nextTok.line == current.line && (nextTok.kind == .lParen || {
                if case .identifier = nextTok.kind { return true }
                return false
            }()) {
                isAsync = true
                advance()
            }
        }
        if case .identifier(let p) = current.kind, !isIllegalIdent(p, escaped: current.escaped),
           peek(1).kind == .arrow, peek(1).line == current.line {
            advance(); advance()
            return try parseArrowBody(params: [p], formalLength: 1, restParam: nil, preamble: [], isAsync: isAsync)
        }
        if current.kind == .lParen {
            // Scan ahead cheaply to find matching ')' followed by '=>' on the same line
            var depth = 0
            var scan = pos
            var isArrowHeader = false
            while scan < tokens.count {
                let k = tokens[scan].kind
                if k == .lParen { depth += 1 }
                else if k == .rParen {
                    depth -= 1
                    if depth == 0 {
                        if scan + 1 < tokens.count && tokens[scan + 1].kind == .arrow && tokens[scan + 1].line == tokens[scan].line {
                            isArrowHeader = true
                        }
                        break
                    }
                } else if k == .eof || k == .semicolon {
                    break
                }
                scan += 1
            }
            if isArrowHeader {
                let (params, formalLength, restParam, preamble) = try parseParamList(disallowDuplicates: true)
                try expect(.arrow, "'=>'")
                return try parseArrowBody(params: params, formalLength: formalLength, restParam: restParam, preamble: preamble, isAsync: isAsync)
            }
        }
        pos = saved
        return nil
    }

    private static func isYieldTerminator(_ kind: TokenKind) -> Bool {
        switch kind {
        case .semicolon, .rParen, .rBracket, .rBrace, .comma, .colon, .eof, .question:
            return true
        default:
            return false
        }
    }

    private mutating func parseArrowBody(params: [String], formalLength: Int, restParam: String?, preamble: [Stmt], isAsync: Bool = false) throws -> Expr {
        let prevAsync = asyncDepth
        let prevGen = generatorDepth
        let prevInGenParams = inGeneratorParams
        asyncDepth = isAsync ? 1 : 0
        generatorDepth = 0
        inGeneratorParams = false
        functionDepth += 1
        defer {
            functionDepth -= 1
            asyncDepth = prevAsync
            generatorDepth = prevGen
            inGeneratorParams = prevInGenParams
        }
        let rawBody: [Stmt]
        if current.kind == .lBrace {
            rawBody = preamble + (try parseBlock())
        } else {
            let expr = try parseAssignment()
            rawBody = preamble + [.returnStmt(expr)]
        }
        let body = isAsync ? AsyncLowering.lower(body: rawBody, isArrow: true) : rawBody
        return .functionExpr(name: nil, params: params, formalLength: formalLength, restParam: restParam, body: body, isArrow: true)
    }

    private mutating func parseTernary() throws -> Expr {
        let cond = try parseNullishOrLogical()
        if match(.question) {
            let prevAllowIn = allowIn
            allowIn = true
            let t = try parseAssignment()
            allowIn = prevAllowIn
            try expect(.colon, "':'")
            let f = try parseAssignment()
            return .ternary(cond, t, f)
        }
        return cond
    }

    private mutating func parseNullishOrLogical() throws -> Expr {
        var expr = try parseBitOr()
        if current.kind == .nullish {
            while match(.nullish) {
                let rhs = try parseBitOr()
                if current.kind == .orOr || current.kind == .andAnd {
                    throw CompileError.parseError("Cannot mix '??' with '||' or '&&' without parentheses", current.line, current.col)
                }
                expr = .binary(.nullish, expr, rhs)
            }
            return expr
        }
        // Parse `&&` then `||`, rejecting unparenthesized `??`
        while match(.andAnd) {
            expr = .binary(.logicalAnd, expr, try parseBitOr())
        }
        while match(.orOr) {
            var rhs = try parseBitOr()
            while match(.andAnd) {
                rhs = .binary(.logicalAnd, rhs, try parseBitOr())
            }
            expr = .binary(.logicalOr, expr, rhs)
        }
        if current.kind == .nullish {
            throw CompileError.parseError("Cannot mix '??' with '||' or '&&' without parentheses", current.line, current.col)
        }
        return expr
    }

    private mutating func parseBitOr() throws -> Expr {
        var expr = try parseBitXor()
        while match(.bitOr) {
            expr = .binary(.bitOr, expr, try parseBitXor())
        }
        return expr
    }

    private mutating func parseBitXor() throws -> Expr {
        var expr = try parseBitAnd()
        while match(.bitXor) {
            expr = .binary(.bitXor, expr, try parseBitAnd())
        }
        return expr
    }

    private mutating func parseBitAnd() throws -> Expr {
        var expr = try parseEquality()
        while match(.bitAnd) {
            expr = .binary(.bitAnd, expr, try parseEquality())
        }
        return expr
    }

    private mutating func parseEquality() throws -> Expr {
        var expr = try parseComparison()
        while true {
            switch current.kind {
            case .eq: advance(); expr = .binary(.eq, expr, try parseComparison())
            case .neq: advance(); expr = .binary(.neq, expr, try parseComparison())
            case .strictEq: advance(); expr = .binary(.strictEq, expr, try parseComparison())
            case .strictNeq: advance(); expr = .binary(.strictNeq, expr, try parseComparison())
            default: return expr
            }
        }
    }

    private mutating func parseComparison() throws -> Expr {
        // Brand check `#x in obj`
        if case .privateIdent(let pName) = current.kind, allowIn && peek(1).kind == .kwIn {
            advance() // #x
            advance() // in
            let rhs = try parseShift()
            return .privateIn(pName, rhs)
        }
        var expr = try parseShift()
        while true {
            switch current.kind {
            case .lt: advance(); expr = .binary(.lt, expr, try parseShift())
            case .le: advance(); expr = .binary(.le, expr, try parseShift())
            case .gt: advance(); expr = .binary(.gt, expr, try parseShift())
            case .ge: advance(); expr = .binary(.ge, expr, try parseShift())
            case .kwInstanceof: advance(); expr = .binary(.instanceOf, expr, try parseShift())
            case .kwIn where allowIn: advance(); expr = .binary(.inOp, expr, try parseShift())
            default: return expr
            }
        }
    }

    private mutating func parseShift() throws -> Expr {
        var expr = try parseAdditive()
        while true {
            switch current.kind {
            case .shl: advance(); expr = .binary(.shl, expr, try parseAdditive())
            case .shr: advance(); expr = .binary(.shr, expr, try parseAdditive())
            case .ushr: advance(); expr = .binary(.ushr, expr, try parseAdditive())
            default: return expr
            }
        }
    }

    private mutating func parseAdditive() throws -> Expr {
        var expr = try parseMultiplicative()
        while true {
            switch current.kind {
            case .plus: advance(); expr = .binary(.add, expr, try parseMultiplicative())
            case .minus: advance(); expr = .binary(.sub, expr, try parseMultiplicative())
            default: return expr
            }
        }
    }

    private mutating func parseMultiplicative() throws -> Expr {
        var expr = try parseUnary()
        while true {
            switch current.kind {
            case .star: advance(); expr = .binary(.mul, expr, try parseUnary())
            case .slash: advance(); expr = .binary(.div, expr, try parseUnary())
            case .percent: advance(); expr = .binary(.mod, expr, try parseUnary())
            default: return expr
            }
        }
    }

    private mutating func parseUnary(isUnaryOperand: Bool = false) throws -> Expr {
        let tok = current
        let res: Expr
        switch tok.kind {
        case .minus: advance(); res = .unary(.neg, try parseUnary(isUnaryOperand: true))
        case .plus: advance(); res = .unary(.pos, try parseUnary(isUnaryOperand: true))
        case .bang: advance(); res = .unary(.not, try parseUnary(isUnaryOperand: true))
        case .bitNot: advance(); res = .unary(.bitNot, try parseUnary(isUnaryOperand: true))
        case .kwTypeof: advance(); res = .unary(.typeOf, try parseUnary(isUnaryOperand: true))
        case .kwVoid: advance(); res = .unary(.voidOp, try parseUnary(isUnaryOperand: true))
        case .identifier("await") where asyncDepth > 0 && !tok.escaped:
            advance()
            res = .awaitExpr(try parseUnary(isUnaryOperand: true))
        case .kwDelete:
            advance()
            let inner = try parseUnary(isUnaryOperand: true)
            if case .privateMember = inner {
                throw CompileError.parseError("Private fields can not be deleted", tok.line, tok.col)
            }
            res = .unary(.deleteOp, inner)
        case .plusPlus:
            advance()
            res = .update(isPrefix: true, isIncrement: true, target: try parseUnary(isUnaryOperand: false))
        case .minusMinus:
            advance()
            res = .update(isPrefix: true, isIncrement: false, target: try parseUnary(isUnaryOperand: false))
        default:
            return try parseExponent(disallowExp: isUnaryOperand)
        }
        return res
    }

    private mutating func parseExponent(disallowExp: Bool = false) throws -> Expr {
        let lhs = try parsePostfix()
        if current.kind == .starStar {
            if disallowExp {
                throw CompileError.parseError("Unary operator used immediately before exponentiation expression", current.line, current.col)
            }
            advance()
            let rhs = try parseUnary()
            return .call(.identifier("__ch_pow"), [lhs, rhs])
        }
        return lhs
    }

    private mutating func parsePostfix() throws -> Expr {
        var expr = try parseCallOrMember(allowCall: true)
        // [no LineTerminator here] before postfix ++ / --
        if current.line == previous.line {
            if current.kind == .plusPlus {
                advance()
                expr = .update(isPrefix: false, isIncrement: true, target: expr)
            } else if current.kind == .minusMinus {
                advance()
                expr = .update(isPrefix: false, isIncrement: false, target: expr)
            }
        }
        return expr
    }

    private mutating func parseCallArgs() throws -> [Expr] {
        var args: [Expr] = []
        if current.kind != .rParen {
            repeat {
                if current.kind == .rParen { break } // trailing comma
                if match(.ellipsis) {
                    args.append(.spread(try parseAssignment()))
                } else {
                    args.append(try parseAssignment())
                }
            } while match(.comma)
        }
        try expect(.rParen, "')'")
        return args
    }

    private mutating func parseCallOrMember(allowCall: Bool) throws -> Expr {
        var expr = try parsePrimary()
        var optOps: [OptionalOp]? = nil

        while true {
            if match(.questionDot) {
                if optOps == nil { optOps = [] }
                if match(.lBracket) {
                    let idx = try parseExpression()
                    try expect(.rBracket, "']'")
                    optOps!.append(.index(idx, isOptional: true))
                } else if allowCall && match(.lParen) {
                    let args = try parseCallArgs()
                    optOps!.append(.call(args, isOptional: true))
                } else if case .privateIdent(let pName) = current.kind {
                    advance()
                    optOps!.append(.privateMember(pName, isOptional: true))
                } else {
                    let prop = try parsePropertyName()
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
                    let prop = try parsePropertyName()
                    if optOps != nil {
                        optOps!.append(.member(prop, isOptional: false))
                    } else {
                        expr = .member(expr, prop)
                    }
                }
            } else if match(.lBracket) {
                let idx = try parseExpression()
                try expect(.rBracket, "']'")
                if optOps != nil {
                    optOps!.append(.index(idx, isOptional: false))
                } else {
                    expr = .index(expr, idx)
                }
            } else if allowCall && match(.lParen) {
                let args = try parseCallArgs()
                if optOps != nil {
                    optOps!.append(.call(args, isOptional: false))
                } else {
                    expr = .call(expr, args)
                }
            } else {
                break
            }
        }
        if let ops = optOps {
            return .optionalChain(base: expr, ops: ops)
        }
        return expr
    }

    private mutating func parsePropertyName() throws -> String {
        switch current.kind {
        case .identifier(let s): advance(); return s
        case .string(let s): advance(); return s
        case .number(let n):
            advance()
            if n.isFinite && abs(n) < 1e15 && n.rounded() == n { return String(Int64(n)) }
            return String(n)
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
        switch current.kind {
        case .number(let n):
            advance()
            return .number(n)
        case .bigInt(let s):
            advance()
            return .bigInt(s)
        case .string(let s):
            advance()
            return .string(s)
        case .regex(let pat, let flags):
            advance()
            return .newExpr(.identifier("RegExp"), [.string(pat), .string(flags)])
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
            return .undefined
        case .kwThis:
            advance()
            return .this
        case .kwSuper:
            advance()
            if match(.dot) {
                let prop = try parsePropertyName()
                return .superMember(prop)
            }
            if match(.lBracket) {
                let idx = try parseExpression()
                try expect(.rBracket, "']'")
                return .superIndex(idx)
            }
            try expect(.lParen, "'(' after super")
            let args = try parseCallArgs()
            return .superCall(args)
        case .identifier("async") where !current.escaped && peek(1).kind == .kwFunction && peek(1).line == current.line:
            advance() // async
            return try parseFuncExpr(isAsync: true)
        case .identifier(let s):
            if isIllegalIdent(s, escaped: current.escaped) {
                throw CompileError.parseError("Unexpected reserved word '\(s)'", current.line, current.col)
            }
            advance()
            return .identifier(s)
        case .lParen:
            advance()
            let e = try parseExpression()
            try expect(.rParen, "')'")
            return e
        case .lBracket:
            advance()
            var elems: [Expr] = []
            if current.kind != .rBracket {
                repeat {
                    if current.kind == .rBracket { break } // trailing comma
                    if current.kind == .comma {
                        elems.append(.undefined) // elision [,]
                        continue
                    }
                    if match(.ellipsis) {
                        elems.append(.spread(try parseAssignment()))
                    } else {
                        elems.append(try parseAssignment())
                    }
                } while match(.comma)
            }
            try expect(.rBracket, "']'")
            return .array(elems)
        case .lBrace:
            advance()
            var staticEntries: [(String, Expr)] = []
            var richItems: [ObjectPropItem] = []
            var isRich = false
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
                        promoteToRich()
                        richItems.append(.spread(try parseAssignment()))
                        continue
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
                            keyExpr = try parseAssignment()
                            try expect(.rBracket, "']'")
                            fnName = accKind
                        } else {
                            let k = try parsePropertyName()
                            keyExpr = .string(k)
                            fnName = "\(accKind) \(k)"
                        }
                        let prevAsync = asyncDepth
                        let prevGen = generatorDepth
                        let prevInGenParams = inGeneratorParams
                        asyncDepth = 0; generatorDepth = 0; inGeneratorParams = false
                        let (params, formalLength, restParam, preamble) = try parseParamList(disallowDuplicates: true)
                        if accKind == "get" && (!params.isEmpty || restParam != nil) {
                            asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                            throw CompileError.parseError("Getter must not have any formal parameters", accTok.line, accTok.col)
                        }
                        if accKind == "set" && (params.count != 1 || restParam != nil) {
                            asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                            throw CompileError.parseError("Setter must have exactly one formal parameter", accTok.line, accTok.col)
                        }
                        functionDepth += 1
                        let body = preamble + (try parseBlock())
                        functionDepth -= 1
                        asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                        let fnExpr = Expr.functionExpr(name: fnName, params: params, formalLength: formalLength, restParam: restParam, body: body)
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
                    if case .identifier("async") = current.kind, !current.escaped,
                       peek(1).line == current.line,
                       peek(1).kind != .colon && peek(1).kind != .lParen && peek(1).kind != .comma && peek(1).kind != .rBrace && peek(1).kind != .assign {
                        isObjMethodAsync = true
                        advance()
                    }
                    if match(.star) {
                        isObjMethodGen = true
                    }
                    if match(.lBracket) {
                        promoteToRich()
                        let keyExpr = try parseAssignment()
                        try expect(.rBracket, "']'")
                        if current.kind == .lParen || isObjMethodAsync || isObjMethodGen {
                            let prevAsync = asyncDepth
                            let prevGen = generatorDepth
                            let prevInGenParams = inGeneratorParams
                            asyncDepth = isObjMethodAsync ? 1 : 0
                            generatorDepth = 0
                            inGeneratorParams = isObjMethodGen
                            let (params, formalLength, restParam, preamble) = try parseParamList(disallowDuplicates: true)
                            inGeneratorParams = false
                            generatorDepth = isObjMethodGen ? 1 : 0
                            functionDepth += 1
                            let blockBody: [Stmt]
                            do {
                                blockBody = try parseBlock()
                            } catch {
                                functionDepth -= 1; asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                                throw error
                            }
                            functionDepth -= 1
                            asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                            let body: [Stmt]
                            if isObjMethodGen {
                                body = GeneratorLowering.lower(preamble: preamble, body: blockBody, isAsync: isObjMethodAsync)
                            } else if isObjMethodAsync {
                                body = AsyncLowering.lower(body: preamble + blockBody, isArrow: false)
                            } else {
                                body = preamble + blockBody
                            }
                            richItems.append(.computedProp(keyExpr, .functionExpr(name: nil, params: params, formalLength: formalLength, restParam: restParam, body: body)))
                        } else {
                            try expect(.colon, "':'")
                            let val = try parseAssignment()
                            richItems.append(.computedProp(keyExpr, val))
                        }
                        continue
                    }
                    let keyTok = current
                    let key = try parsePropertyName()
                    let valExpr: Expr
                    if current.kind == .lParen || isObjMethodAsync || isObjMethodGen {
                        // Object method shorthand: `{ m(a, b) {}, *m() {}, async m() {}, async *m() {} }`
                        let prevAsync = asyncDepth
                        let prevGen = generatorDepth
                        let prevInGenParams = inGeneratorParams
                        asyncDepth = isObjMethodAsync ? 1 : 0
                        generatorDepth = 0
                        inGeneratorParams = isObjMethodGen
                        let (params, formalLength, restParam, preamble) = try parseParamList(disallowDuplicates: true)
                        inGeneratorParams = false
                        generatorDepth = isObjMethodGen ? 1 : 0
                        functionDepth += 1
                        let blockBody: [Stmt]
                        do {
                            blockBody = try parseBlock()
                        } catch {
                            functionDepth -= 1; asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                            throw error
                        }
                        functionDepth -= 1
                        asyncDepth = prevAsync; generatorDepth = prevGen; inGeneratorParams = prevInGenParams
                        let body: [Stmt]
                        if isObjMethodGen {
                            body = GeneratorLowering.lower(preamble: preamble, body: blockBody, isAsync: isObjMethodAsync)
                        } else if isObjMethodAsync {
                            body = AsyncLowering.lower(body: preamble + blockBody, isArrow: false)
                        } else {
                            body = preamble + blockBody
                        }
                        valExpr = .functionExpr(name: key, params: params, formalLength: formalLength, restParam: restParam, body: body)
                    } else if match(.colon) {
                        let rhs = try parseAssignment()
                        valExpr = key == "__proto__" ? rhs : Self.inferName(rhs, name: key)
                    } else if match(.assign) {
                        // CoverInitializedName `{ a = defaultVal }` for destructuring assignment
                        let defExpr = try parseAssignment()
                        valExpr = .assign(.identifier(key), .assign, Self.inferName(defExpr, name: key))
                    } else {
                        if case .identifier(let s) = keyTok.kind, isIllegalIdent(s, escaped: keyTok.escaped) {
                            throw CompileError.parseError("Unexpected reserved word '\(s)'", keyTok.line, keyTok.col)
                        }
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
        case .kwFunction:
            return try parseFuncExpr(isAsync: false)
        case .kwClass:
            advance()
            let (name, superClass, ctor, methods, fields, staticBlocks) = try parseClassTail(requireName: false)
            return .classExpr(name: name, superClass: superClass, constructor: ctor, methods: methods, fields: fields, staticBlocks: staticBlocks)
        case .kwNew:
            advance()
            if match(.dot) {
                if case .identifier("target") = current.kind, !current.escaped {
                    advance()
                    guard functionDepth > 0 || classDepth > 0 else {
                        throw CompileError.parseError("new.target expression is not allowed here", current.line, current.col)
                    }
                    return .newTarget
                }
                throw CompileError.parseError("Expected 'target' after 'new.'", current.line, current.col)
            }
            let callee = try parseCallOrMember(allowCall: false)
            if case .optionalChain = callee {
                throw CompileError.parseError("Invalid optional chain inside new expression", current.line, current.col)
            }
            var args: [Expr] = []
            if match(.lParen) {
                args = try parseCallArgs()
            }
            return .newExpr(callee, args)
        default:
            throw CompileError.parseError("Unexpected token \(current.kind)", current.line, current.col)
        }
    }

    private mutating func parseFuncExpr(isAsync: Bool) throws -> Expr {
        advance() // function
        let isGen = match(.star)
        var name: String? = nil
        if case .identifier(let s) = current.kind, !isIllegalIdent(s, escaped: current.escaped) {
            if !(isGen && s == "yield") && !(isAsync && s == "await") {
                name = s
                advance()
            }
        }
        let prevAsync = asyncDepth
        let prevGen = generatorDepth
        let prevInGenParams = inGeneratorParams
        asyncDepth = isAsync ? 1 : 0
        generatorDepth = 0
        inGeneratorParams = isGen
        let (params, formalLength, restParam, preamble) = try parseParamList()
        inGeneratorParams = false
        generatorDepth = isGen ? 1 : 0
        functionDepth += 1
        defer {
            functionDepth -= 1
            asyncDepth = prevAsync
            generatorDepth = prevGen
            inGeneratorParams = prevInGenParams
        }
        let blockBody = try parseBlock()
        let body: [Stmt]
        if isGen {
            body = GeneratorLowering.lower(preamble: preamble, body: blockBody, isAsync: isAsync)
        } else if isAsync {
            body = AsyncLowering.lower(body: preamble + blockBody, isArrow: false)
        } else {
            body = preamble + blockBody
        }
        return .functionExpr(name: name, params: params, formalLength: formalLength, restParam: restParam, body: body)
    }
}
