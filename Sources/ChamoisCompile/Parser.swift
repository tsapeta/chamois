import Foundation

public struct Parser {
    private let tokens: [Token]
    private var pos: Int = 0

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
        case .kwFor:
            return try parseForStmt()
        case .kwBreak:
            advance()
            consumeOptionalSemicolon()
            return .breakStmt
        case .kwContinue:
            advance()
            consumeOptionalSemicolon()
            return .continueStmt
        case .kwReturn:
            advance()
            if current.kind == .semicolon || current.kind == .rBrace || current.kind == .eof {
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
                initExpr = try parseExpression()
            }
            decls.append(.varDecl(name: name, initExpr: initExpr))
        } while match(.comma)
        if consumeSemi { consumeOptionalSemicolon() }
        return decls.count == 1 ? decls[0] : .block(decls)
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

    private mutating func parseForStmt() throws -> Stmt {
        advance() // for
        try expect(.lParen, "'('")
        var initStmt: Stmt? = nil
        if !match(.semicolon) {
            if current.kind == .kwLet || current.kind == .kwConst || current.kind == .kwVar {
                initStmt = try parseVarDecl(consumeSemi: false)
            } else {
                initStmt = .expr(try parseExpression())
            }
            try expect(.semicolon, "';'")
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
        try expect(.kwCatch, "'catch'")
        var catchVar: String? = nil
        if match(.lParen) {
            catchVar = try expectIdent("catch variable")
            try expect(.rParen, "')'")
        }
        let catchBody = try parseBlock()
        return .tryCatch(tryBody: tryBody, catchVar: catchVar, catchBody: catchBody)
    }

    // MARK: - Expressions

    private mutating func parseExpression() throws -> Expr {
        try parseAssignment()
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
            return .functionExpr(name: nil, params: params, body: body)
        } else {
            let expr = try parseAssignment()
            return .functionExpr(name: nil, params: params, body: [.returnStmt(expr)])
        }
    }

    private mutating func parseTernary() throws -> Expr {
        let cond = try parseNullish()
        if match(.question) {
            let t = try parseExpression()
            try expect(.colon, "':'")
            let f = try parseTernary()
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
        case .plus: advance(); return try parseUnary()
        case .bang: advance(); return .unary(.not, try parseUnary())
        case .kwTypeof: advance(); return .unary(.typeOf, try parseUnary())
        case .plusPlus: advance(); return .update(isPrefix: true, isIncrement: true, target: try parseUnary())
        case .minusMinus: advance(); return .update(isPrefix: true, isIncrement: false, target: try parseUnary())
        default: return try parsePostfix()
        }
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
                        args.append(try parseExpression())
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
        case .kwNew: advance(); return "new"
        case .kwReturn: advance(); return "return"
        case .kwClass: advance(); return "class"
        case .kwCatch: advance(); return "catch"
        case .kwNull: advance(); return "null"
        case .kwTrue: advance(); return "true"
        case .kwFalse: advance(); return "false"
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
                    args.append(try parseExpression())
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
                    elems.append(try parseExpression())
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
                    if match(.colon) {
                        let val = try parseExpression()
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
                        args.append(try parseExpression())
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
