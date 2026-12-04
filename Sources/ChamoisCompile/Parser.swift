import Foundation

public struct Parser {
    private let tokens: [Token]
    private var pos: Int = 0
    private var allowIn: Bool = true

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

    private mutating func parseVarDecl(consumeSemi: Bool) throws -> Stmt {
        advance() // let / const / var
        var decls: [Stmt] = []
        repeat {
            let name = try expectIdent("variable name")
            var initExpr: Expr? = nil
            if match(.assign) {
                initExpr = try parseAssignment()
            }
            decls.append(.varDecl(name: name, initExpr: initExpr))
        } while match(.comma)
        if consumeSemi { consumeOptionalSemicolon() }
        return decls.count == 1 ? decls[0] : .seq(decls)
    }

    private mutating func parseParamList() throws -> [String] {
        try expect(.lParen, "'('")
        var params: [String] = []
        if current.kind != .rParen {
            repeat {
                params.append(try expectIdent("parameter name"))
            } while match(.comma)
        }
        try expect(.rParen, "')'")
        return params
    }

    private mutating func parseFuncDecl() throws -> Stmt {
        advance() // function
        let name = try expectIdent("function name")
        let params = try parseParamList()
        let body = try parseBlock()
        return .funcDecl(name: name, params: params, body: body)
    }

    private mutating func parseClassDecl() throws -> Stmt {
        advance() // class
        let name = try expectIdent("class name")
        var superClass: Expr? = nil
        if match(.kwExtends) {
            superClass = try parseCallOrMember(allowCall: false)
        }
        try expect(.lBrace, "'{'")
        var ctor: ClassMethod? = nil
        var methods: [ClassMethod] = []
        while current.kind != .rBrace && current.kind != .eof {
            if match(.semicolon) { continue }
            let mName = try expectIdent("method name")
            let params = try parseParamList()
            let body = try parseBlock()
            let m = ClassMethod(name: mName, params: params, body: body)
            if mName == "constructor" {
                ctor = m
            } else {
                methods.append(m)
            }
        }
        try expect(.rBrace, "'}'")
        return .classDecl(name: name, superClass: superClass, constructor: ctor, methods: methods)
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
            if match(.lParen) {
                catchVar = try expectIdent("catch variable")
                try expect(.rParen, "')'")
            }
            catchBody = try parseBlock()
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
            return try parseArrowBody(params: [p])
        }
        if current.kind == .lParen {
            advance()
            var params: [String] = []
            var valid = true
            if current.kind != .rParen {
                while true {
                    if case .identifier(let p) = current.kind {
                        params.append(p)
                        advance()
                        if !match(.comma) { break }
                    } else {
                        valid = false
                        break
                    }
                }
            }
            if valid && match(.rParen) && match(.arrow) {
                return try parseArrowBody(params: params)
            }
            pos = saved
        }
        return nil
    }

    private mutating func parseArrowBody(params: [String]) throws -> Expr {
        if current.kind == .lBrace {
            let body = try parseBlock()
            return .functionExpr(name: nil, params: params, body: body, isArrow: true)
        } else {
            let expr = try parseAssignment()
            return .functionExpr(name: nil, params: params, body: [.returnStmt(expr)], isArrow: true)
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
                        args.append(try parseAssignment())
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
                    args.append(try parseAssignment())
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
                    elems.append(try parseAssignment())
                } while match(.comma)
            }
            try expect(.rBracket, "']'")
            return .array(elems)
        case .lBrace:
            advance()
            var entries: [(String, Expr)] = []
            if current.kind != .rBrace {
                repeat {
                    if current.kind == .rBrace { break } // trailing comma
                    let key = try parsePropertyName()
                    if current.kind == .lParen {
                        // Object method shorthand: `{ m(a, b) { ... } }`
                        let params = try parseParamList()
                        let body = try parseBlock()
                        entries.append((key, .functionExpr(name: key, params: params, body: body)))
                    } else if match(.colon) {
                        let val = try parseAssignment()
                        entries.append((key, val))
                    } else {
                        entries.append((key, .identifier(key)))
                    }
                } while match(.comma)
            }
            try expect(.rBrace, "'}'")
            return .object(entries)
        case .kwFunction:
            advance()
            var name: String? = nil
            if case .identifier(let s) = current.kind {
                name = s
                advance()
            }
            let params = try parseParamList()
            let body = try parseBlock()
            return .functionExpr(name: name, params: params, body: body)
        case .kwNew:
            advance()
            let callee = try parseCallOrMember(allowCall: false)
            var args: [Expr] = []
            if match(.lParen) {
                if current.kind != .rParen {
                    repeat {
                        if current.kind == .rParen { break }
                        args.append(try parseAssignment())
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
