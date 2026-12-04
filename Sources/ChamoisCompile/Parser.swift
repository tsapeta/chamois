import Foundation

public struct Parser {
    private let tokens: [Token]
    private var pos: Int = 0
    private var allowIn: Bool = true
    private var tmpSeq: Int = 0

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

    private mutating func expectIdent(_ msg: String = "identifier") throws -> String {
        if case .identifier(let s) = current.kind {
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
            return try parseFuncDecl()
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
            advance()
            consumeOptionalSemicolon()
            return .breakStmt
        case .kwContinue:
            advance()
            consumeOptionalSemicolon()
            return .continueStmt
        case .kwReturn:
            let retLine = current.line
            advance()
            if current.kind == .semicolon || current.kind == .rBrace || current.kind == .eof || current.line != retLine {
                consumeOptionalSemicolon()
                return .returnStmt(nil)
            }
            let e = try parseExpression()
            consumeOptionalSemicolon()
            return .returnStmt(e)
        case .kwThrow:
            advance()
            let e = try parseExpression()
            consumeOptionalSemicolon()
            return .throwStmt(e)
        case .kwTry:
            return try parseTryStmt()
        case .semicolon:
            advance()
            return .block([])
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

    private mutating func parseBindingPattern() throws -> BindingPattern {
        if match(.lBracket) {
            var elems: [(BindingPattern?, Expr?)] = []
            var rest: BindingPattern? = nil
            while current.kind != .rBracket && current.kind != .eof {
                if match(.comma) {
                    elems.append((nil, nil))
                    continue
                }
                if match(.ellipsis) {
                    rest = try parseBindingPattern()
                    _ = match(.comma)
                    break
                }
                let pat = try parseBindingPattern()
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
                    rest = try expectIdent("rest property name")
                    _ = match(.comma)
                    break
                }
                if match(.lBracket) {
                    let keyExpr = try parseExpression()
                    try expect(.rBracket, "']'")
                    try expect(.colon, "':'")
                    let target = try parseBindingPattern()
                    var def: Expr? = nil
                    if match(.assign) { def = try parseAssignment() }
                    props.append((keyExpr, nil, target, def))
                } else {
                    let keyName = try parsePropertyName()
                    let target: BindingPattern
                    var def: Expr? = nil
                    if match(.colon) {
                        target = try parseBindingPattern()
                        if match(.assign) { def = try parseAssignment() }
                    } else {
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
        return .ident(try expectIdent("variable name"))
    }

    private mutating func desugarBinding(_ pat: BindingPattern, from srcExpr: Expr, isDecl: Bool) -> [Stmt] {
        switch pat {
        case .ident(let name):
            if isDecl {
                return [.varDecl(name: name, initExpr: srcExpr)]
            } else {
                return [.expr(.assign(.identifier(name), .assign, srcExpr))]
            }
        case .array(let elems, let rest):
            let tmp = freshTemp("__ch_arr")
            var stmts: [Stmt] = [.varDecl(name: tmp, initExpr: srcExpr)]
            let srcId = Expr.identifier(tmp)
            for (i, (subPat, defExpr)) in elems.enumerated() {
                guard let subPat else { continue }
                let elemExpr = Expr.index(srcId, .number(Double(i)))
                if let defExpr {
                    let itemTmp = freshTemp("__ch_el")
                    stmts.append(.varDecl(name: itemTmp, initExpr: elemExpr))
                    let cond = Expr.binary(.strictEq, .identifier(itemTmp), .undefined)
                    stmts.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(itemTmp), .assign, defExpr)), elseBranch: nil))
                    stmts.append(contentsOf: desugarBinding(subPat, from: .identifier(itemTmp), isDecl: isDecl))
                } else {
                    stmts.append(contentsOf: desugarBinding(subPat, from: elemExpr, isDecl: isDecl))
                }
            }
            if let rest {
                let sliceCall = Expr.call(.identifier("__ch_slice"), [srcId, .number(Double(elems.count))])
                stmts.append(contentsOf: desugarBinding(rest, from: sliceCall, isDecl: isDecl))
            }
            return stmts
        case .object(let props, let rest):
            let tmp = freshTemp("__ch_obj")
            var stmts: [Stmt] = [.varDecl(name: tmp, initExpr: srcExpr)]
            let srcId = Expr.identifier(tmp)
            var excluded: [Expr] = []
            for (keyExpr, staticKey, target, defExpr) in props {
                let propExpr: Expr
                if let sk = staticKey {
                    propExpr = .member(srcId, sk)
                    excluded.append(.string(sk))
                } else {
                    let kTmp = freshTemp("__ch_k")
                    stmts.append(.varDecl(name: kTmp, initExpr: keyExpr))
                    propExpr = .index(srcId, .identifier(kTmp))
                    excluded.append(.identifier(kTmp))
                }
                if let defExpr {
                    let valTmp = freshTemp("__ch_v")
                    stmts.append(.varDecl(name: valTmp, initExpr: propExpr))
                    let cond = Expr.binary(.strictEq, .identifier(valTmp), .undefined)
                    stmts.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(valTmp), .assign, defExpr)), elseBranch: nil))
                    stmts.append(contentsOf: desugarBinding(target, from: .identifier(valTmp), isDecl: isDecl))
                } else {
                    stmts.append(contentsOf: desugarBinding(target, from: propExpr, isDecl: isDecl))
                }
            }
            if let rest {
                let restCall = Expr.call(.identifier("__ch_obj_rest"), [srcId, .array(excluded)])
                if isDecl {
                    stmts.append(.varDecl(name: rest, initExpr: restCall))
                } else {
                    stmts.append(.expr(.assign(.identifier(rest), .assign, restCall)))
                }
            }
            return stmts
        }
    }

    private mutating func parseVarDecl(consumeSemi: Bool) throws -> Stmt {
        advance() // let / const / var
        var decls: [Stmt] = []
        repeat {
            if current.kind == .lBracket || current.kind == .lBrace {
                let pat = try parseBindingPattern()
                try expect(.assign, "'=' after destructuring pattern")
                let initExpr = try parseAssignment()
                decls.append(contentsOf: desugarBinding(pat, from: initExpr, isDecl: true))
            } else {
                let name = try expectIdent("variable name")
                var initExpr: Expr? = nil
                if match(.assign) {
                    initExpr = try parseAssignment()
                }
                decls.append(.varDecl(name: name, initExpr: initExpr))
            }
        } while match(.comma)
        if consumeSemi { consumeOptionalSemicolon() }
        return decls.count == 1 ? decls[0] : .seq(decls)
    }

    private mutating func parseParamList() throws -> (params: [String], restParam: String?, preamble: [Stmt]) {
        try expect(.lParen, "'('")
        var params: [String] = []
        var restParam: String? = nil
        var preamble: [Stmt] = []
        if current.kind != .rParen {
            repeat {
                if current.kind == .rParen { break } // trailing comma
                if match(.ellipsis) {
                    if current.kind == .lBracket || current.kind == .lBrace {
                        let pat = try parseBindingPattern()
                        let rName = freshTemp("__ch_rest")
                        restParam = rName
                        preamble.append(contentsOf: desugarBinding(pat, from: .identifier(rName), isDecl: true))
                    } else {
                        restParam = try expectIdent("rest parameter name")
                    }
                    _ = match(.comma)
                    break
                }
                if current.kind == .lBracket || current.kind == .lBrace {
                    let pat = try parseBindingPattern()
                    let pName = freshTemp("__ch_p")
                    params.append(pName)
                    if match(.assign) {
                        let def = try parseAssignment()
                        let cond = Expr.binary(.strictEq, .identifier(pName), .undefined)
                        preamble.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(pName), .assign, def)), elseBranch: nil))
                    }
                    preamble.append(contentsOf: desugarBinding(pat, from: .identifier(pName), isDecl: true))
                } else {
                    let pName = try expectIdent("parameter name")
                    params.append(pName)
                    if match(.assign) {
                        let def = try parseAssignment()
                        let cond = Expr.binary(.strictEq, .identifier(pName), .undefined)
                        preamble.append(.ifStmt(cond: cond, thenBranch: .expr(.assign(.identifier(pName), .assign, def)), elseBranch: nil))
                    }
                }
            } while match(.comma)
        }
        try expect(.rParen, "')'")
        return (params, restParam, preamble)
    }

    private mutating func parseFuncDecl() throws -> Stmt {
        advance() // function
        let name = try expectIdent("function name")
        let (params, restParam, preamble) = try parseParamList()
        let body = preamble + (try parseBlock())
        return .funcDecl(name: name, params: params, restParam: restParam, body: body)
    }

    private mutating func parseClassTail(requireName: Bool) throws -> (name: String?, superClass: Expr?, constructor: ClassMethod?, methods: [ClassMethod]) {
        var name: String? = nil
        if requireName {
            name = try expectIdent("class name")
        } else if case .identifier(let s) = current.kind {
            name = s
            advance()
        }
        var superClass: Expr? = nil
        if match(.kwExtends) {
            superClass = try parseCallOrMember(allowCall: false)
        }
        try expect(.lBrace, "'{'")
        var ctor: ClassMethod? = nil
        var methods: [ClassMethod] = []
        while current.kind != .rBrace && current.kind != .eof {
            if match(.semicolon) { continue }
            var isStatic = false
            if case .identifier("static") = current.kind, peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon {
                isStatic = true
                advance()
            }
            // Skip `get` / `set` modifier before method name if followed by another property name
            if case .identifier(let mod) = current.kind, (mod == "get" || mod == "set"),
               peek(1).kind != .lParen && peek(1).kind != .assign && peek(1).kind != .semicolon {
                advance()
            }
            let mName: String
            if match(.lBracket) {
                _ = try parseExpression()
                try expect(.rBracket, "']'")
                mName = freshTemp("__ch_cm")
            } else {
                mName = try parsePropertyName()
            }
            if current.kind == .lParen {
                let (params, restParam, preamble) = try parseParamList()
                let body = preamble + (try parseBlock())
                let m = ClassMethod(name: mName, params: params, restParam: restParam, body: body, isStatic: isStatic)
                if !isStatic && mName == "constructor" {
                    ctor = m
                } else {
                    methods.append(m)
                }
            } else {
                // Class field declaration: `x = expr;` or `x;`
                if match(.assign) {
                    _ = try parseAssignment()
                }
                consumeOptionalSemicolon()
            }
        }
        try expect(.rBrace, "'}'")
        return (name, superClass, ctor, methods)
    }

    private mutating func parseClassDecl() throws -> Stmt {
        advance() // class
        let (name, superClass, ctor, methods) = try parseClassTail(requireName: true)
        return .classDecl(name: name!, superClass: superClass, constructor: ctor, methods: methods)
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
        while current.kind != .rBrace && current.kind != .eof {
            let test: Expr?
            if match(.kwCase) {
                test = try parseExpression()
                try expect(.colon, "':'")
            } else if match(.kwDefault) {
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
                let next1 = peek(1).kind
                let next2 = peek(2).kind
                let isSimpleIdent: Bool = {
                    if case .identifier = next1 { return true }
                    return next1 == .kwUndefined
                }()
                if isSimpleIdent && (next2 == .kwIn || next2 == .identifier("of")) {
                    advance() // let/const/var
                    let name = try expectIdent("loop variable")
                    let isIn = match(.kwIn)
                    if !isIn { advance() } // 'of'
                    let iterable = try parseExpression()
                    try expect(.rParen, "')'")
                    let body = try parseStatement()
                    return isIn
                        ? .forInStmt(isDecl: true, target: .identifier(name), iterable: iterable, body: body)
                        : .forOfStmt(isDecl: true, target: .identifier(name), iterable: iterable, body: body)
                }
                if next1 == .lBracket || next1 == .lBrace {
                    let saved = pos
                    advance() // let/const/var
                    if let pat = try? parseBindingPattern(),
                       (current.kind == .kwIn || current.kind == .identifier("of")) {
                        let isIn = match(.kwIn)
                        if !isIn { advance() } // 'of'
                        let iterable = try parseExpression()
                        try expect(.rParen, "')'")
                        let body = try parseStatement()
                        let tmp = freshTemp("__ch_for")
                        let desugared = desugarBinding(pat, from: .identifier(tmp), isDecl: true)
                        let wrappedBody = Stmt.block(desugared + [body])
                        return isIn
                            ? .forInStmt(isDecl: true, target: .identifier(tmp), iterable: iterable, body: wrappedBody)
                            : .forOfStmt(isDecl: true, target: .identifier(tmp), iterable: iterable, body: wrappedBody)
                    }
                    pos = saved
                }
                let prevAllowIn = allowIn
                allowIn = false
                initStmt = try parseVarDecl(consumeSemi: false)
                allowIn = prevAllowIn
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
                    let pat = try parseBindingPattern()
                    let tmp = freshTemp("__ch_exc")
                    catchVar = tmp
                    catchPreamble = desugarBinding(pat, from: .identifier(tmp), isDecl: true)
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
        default: op = nil
        }
        if let op {
            advance()
            let rhs = try parseAssignment()
            return .assign(lhs, op, rhs)
        }
        return lhs
    }

    private mutating func tryParseArrowFunction() throws -> Expr? {
        let saved = pos
        if case .identifier(let p) = current.kind, peek(1).kind == .arrow {
            advance(); advance()
            return try parseArrowBody(params: [p], restParam: nil, preamble: [])
        }
        if current.kind == .lParen {
            // Scan ahead cheaply to find matching ')' followed by '=>' before committing to rich param parsing
            var depth = 0
            var scan = pos
            var isArrowHeader = false
            while scan < tokens.count {
                let k = tokens[scan].kind
                if k == .lParen { depth += 1 }
                else if k == .rParen {
                    depth -= 1
                    if depth == 0 {
                        if scan + 1 < tokens.count && tokens[scan + 1].kind == .arrow {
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
                let (params, restParam, preamble) = try parseParamList()
                try expect(.arrow, "'=>'")
                return try parseArrowBody(params: params, restParam: restParam, preamble: preamble)
            }
            pos = saved
        }
        return nil
    }

    private mutating func parseArrowBody(params: [String], restParam: String?, preamble: [Stmt]) throws -> Expr {
        if current.kind == .lBrace {
            let body = preamble + (try parseBlock())
            return .functionExpr(name: nil, params: params, restParam: restParam, body: body, isArrow: true)
        } else {
            let expr = try parseAssignment()
            return .functionExpr(name: nil, params: params, restParam: restParam, body: preamble + [.returnStmt(expr)], isArrow: true)
        }
    }

    private mutating func parseTernary() throws -> Expr {
        let cond = try parseNullish()
        if match(.question) {
            let t = try parseAssignment()
            try expect(.colon, "':'")
            let f = try parseAssignment()
            return .ternary(cond, t, f)
        }
        return cond
    }

    private mutating func parseNullish() throws -> Expr {
        var expr = try parseLogicalOr()
        while match(.nullish) {
            expr = .binary(.nullish, expr, try parseLogicalOr())
        }
        return expr
    }

    private mutating func parseLogicalOr() throws -> Expr {
        var expr = try parseLogicalAnd()
        while match(.orOr) {
            expr = .binary(.logicalOr, expr, try parseLogicalAnd())
        }
        return expr
    }

    private mutating func parseLogicalAnd() throws -> Expr {
        var expr = try parseBitOr()
        while match(.andAnd) {
            expr = .binary(.logicalAnd, expr, try parseBitOr())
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

    private mutating func parseUnary() throws -> Expr {
        switch current.kind {
        case .minus: advance(); return .unary(.neg, try parseUnary())
        case .plus: advance(); return .unary(.pos, try parseUnary())
        case .bang: advance(); return .unary(.not, try parseUnary())
        case .bitNot: advance(); return .unary(.bitNot, try parseUnary())
        case .kwTypeof: advance(); return .unary(.typeOf, try parseUnary())
        case .kwVoid: advance(); return .unary(.voidOp, try parseUnary())
        case .kwDelete: advance(); return .unary(.deleteOp, try parseUnary())
        case .plusPlus: advance(); return .update(isPrefix: true, isIncrement: true, target: try parseUnary())
        case .minusMinus: advance(); return .update(isPrefix: true, isIncrement: false, target: try parseUnary())
        default: return try parseExponent()
        }
    }

    private mutating func parseExponent() throws -> Expr {
        let lhs = try parsePostfix()
        if match(.starStar) {
            let rhs = try parseUnary()
            return .call(.member(.identifier("Math"), "pow"), [lhs, rhs])
        }
        return lhs
    }

    private mutating func parsePostfix() throws -> Expr {
        var expr = try parseCallOrMember(allowCall: true)
        if current.kind == .plusPlus {
            advance()
            expr = .update(isPrefix: false, isIncrement: true, target: expr)
        } else if current.kind == .minusMinus {
            advance()
            expr = .update(isPrefix: false, isIncrement: false, target: expr)
        }
        return expr
    }

    private mutating func parseCallOrMember(allowCall: Bool) throws -> Expr {
        var expr = try parsePrimary()
        while true {
            if match(.dot) {
                let prop = try parsePropertyName()
                expr = .member(expr, prop)
            } else if match(.lBracket) {
                let idx = try parseExpression()
                try expect(.rBracket, "']'")
                expr = .index(expr, idx)
            } else if allowCall && match(.lParen) {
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
                expr = .call(expr, args)
            } else {
                break
            }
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
        default:
            throw CompileError.parseError("Expected property name, got \(current.kind)", current.line, current.col)
        }
    }

    private mutating func parsePrimary() throws -> Expr {
        switch current.kind {
        case .number(let n):
            advance()
            return .number(n)
        case .string(let s):
            advance()
            return .string(s)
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
            try expect(.lParen, "'(' after super")
            var args: [Expr] = []
            if current.kind != .rParen {
                repeat {
                    if current.kind == .rParen { break }
                    if match(.ellipsis) {
                        args.append(.spread(try parseAssignment()))
                    } else {
                        args.append(try parseAssignment())
                    }
                } while match(.comma)
            }
            try expect(.rParen, "')'")
            return .superCall(args)
        case .identifier(let s):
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
                    if case .identifier(let accKind) = current.kind,
                       (accKind == "get" || accKind == "set"),
                       peek(1).kind != .colon && peek(1).kind != .lParen && peek(1).kind != .comma && peek(1).kind != .rBrace {
                        advance()
                        promoteToRich()
                        let keyExpr: Expr
                        let fnName: String
                        if match(.lBracket) {
                            keyExpr = try parseExpression()
                            try expect(.rBracket, "']'")
                            fnName = accKind
                        } else {
                            let k = try parsePropertyName()
                            keyExpr = .string(k)
                            fnName = "\(accKind) \(k)"
                        }
                        let (params, restParam, preamble) = try parseParamList()
                        let body = preamble + (try parseBlock())
                        let fnExpr = Expr.functionExpr(name: fnName, params: params, restParam: restParam, body: body)
                        if accKind == "get" {
                            richItems.append(.getter(keyExpr, fnExpr))
                        } else {
                            richItems.append(.setter(keyExpr, fnExpr))
                        }
                        continue
                    }
                    if match(.lBracket) {
                        promoteToRich()
                        let keyExpr = try parseExpression()
                        try expect(.rBracket, "']'")
                        if current.kind == .lParen {
                            let (params, restParam, preamble) = try parseParamList()
                            let body = preamble + (try parseBlock())
                            richItems.append(.computedProp(keyExpr, .functionExpr(name: nil, params: params, restParam: restParam, body: body)))
                        } else {
                            try expect(.colon, "':'")
                            let val = try parseAssignment()
                            richItems.append(.computedProp(keyExpr, val))
                        }
                        continue
                    }
                    let key = try parsePropertyName()
                    let valExpr: Expr
                    if current.kind == .lParen {
                        // Object method shorthand: `{ m(a, b) { ... } }`
                        let (params, restParam, preamble) = try parseParamList()
                        let body = preamble + (try parseBlock())
                        valExpr = .functionExpr(name: key, params: params, restParam: restParam, body: body)
                    } else if match(.colon) {
                        valExpr = try parseAssignment()
                    } else {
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
            advance()
            var name: String? = nil
            if case .identifier(let s) = current.kind {
                name = s
                advance()
            }
            let (params, restParam, preamble) = try parseParamList()
            let body = preamble + (try parseBlock())
            return .functionExpr(name: name, params: params, restParam: restParam, body: body)
        case .kwClass:
            advance()
            let (name, superClass, ctor, methods) = try parseClassTail(requireName: false)
            return .classExpr(name: name, superClass: superClass, constructor: ctor, methods: methods)
        case .kwNew:
            advance()
            let callee = try parseCallOrMember(allowCall: false)
            var args: [Expr] = []
            if match(.lParen) {
                if current.kind != .rParen {
                    repeat {
                        if current.kind == .rParen { break }
                        if match(.ellipsis) {
                            args.append(.spread(try parseAssignment()))
                        } else {
                            args.append(try parseAssignment())
                        }
                    } while match(.comma)
                }
                try expect(.rParen, "')'")
            }
            return .newExpr(callee, args)
        default:
            throw CompileError.parseError("Unexpected token \(current.kind)", current.line, current.col)
        }
    }
}
