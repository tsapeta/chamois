import Foundation

public enum TokenKind: Equatable, Sendable {
    case number(Double)
    case string(String)
    case identifier(String)

    // Keywords
    case kwLet, kwConst, kwVar, kwFunction, kwReturn
    case kwIf, kwElse, kwWhile, kwFor, kwBreak, kwContinue
    case kwTrue, kwFalse, kwNull, kwUndefined
    case kwNew, kwThis, kwTypeof, kwThrow, kwTry, kwCatch
    case kwClass, kwExtends, kwSuper, kwInstanceof

    // Punctuation
    case lParen, rParen, lBrace, rBrace, lBracket, rBracket
    case comma, dot, semicolon, colon, question, arrow

    // Operators
    case plus, minus, star, slash, percent
    case plusPlus, minusMinus
    case assign, plusAssign, minusAssign, starAssign, slashAssign
    case eq, neq, strictEq, strictNeq
    case lt, le, gt, ge
    case andAnd, orOr, nullish, bang
    case bitAnd, bitOr, bitXor, shl, shr, ushr

    case eof
}

public struct Token: Equatable, Sendable {
    public let kind: TokenKind
    public let line: Int
    public let col: Int
}

public enum CompileError: Error, CustomStringConvertible, Equatable {
    case lexError(String, Int, Int)
    case parseError(String, Int, Int)
    case codegenError(String)

    public var description: String {
        switch self {
        case .lexError(let msg, let line, let col): return "LexError(\(line):\(col)): \(msg)"
        case .parseError(let msg, let line, let col): return "ParseError(\(line):\(col)): \(msg)"
        case .codegenError(let msg): return "CodegenError: \(msg)"
        }
    }
}

public struct Lexer {
    private let bytes: [UInt8]
    private var idx: Int = 0
    private var line: Int = 1
    private var col: Int = 1

    public init(_ source: String) {
        self.bytes = Array(source.utf8)
    }

    private var isEOF: Bool { idx >= bytes.count }

    private func peek(_ offset: Int = 0) -> UInt8? {
        let i = idx + offset
        return i < bytes.count ? bytes[i] : nil
    }

    @discardableResult
    private mutating func advance() -> UInt8 {
        let b = bytes[idx]
        idx += 1
        if b == 10 { // '\n'
            line += 1
            col = 1
        } else {
            col += 1
        }
        return b
    }

    public mutating func tokenize() throws -> [Token] {
        var tokens: [Token] = []
        while true {
            skipWhitespaceAndComments()
            let startLine = line
            let startCol = col
            guard let ch = peek() else {
                tokens.append(Token(kind: .eof, line: startLine, col: startCol))
                return tokens
            }

            // Numbers
            if isDigit(ch) || (ch == 46 /* '.' */ && peek(1).map(isDigit) == true) {
                let num = try readNumber()
                tokens.append(Token(kind: .number(num), line: startLine, col: startCol))
                continue
            }

            // Strings
            if ch == 34 /* '"' */ || ch == 39 /* '\'' */ {
                let str = try readString(quote: ch)
                tokens.append(Token(kind: .string(str), line: startLine, col: startCol))
                continue
            }

            // Template literals (desugared into string + expression tokens)
            if ch == 96 /* '`' */ {
                try readTemplateLiteral(into: &tokens, startLine: startLine, startCol: startCol)
                continue
            }

            // Identifiers & keywords
            if isIdentStart(ch) {
                let ident = readIdentifier()
                tokens.append(Token(kind: keywordOrIdent(ident), line: startLine, col: startCol))
                continue
            }

            // Operators & punctuation
            advance()
            switch ch {
            case 40: tokens.append(Token(kind: .lParen, line: startLine, col: startCol))
            case 41: tokens.append(Token(kind: .rParen, line: startLine, col: startCol))
            case 123: tokens.append(Token(kind: .lBrace, line: startLine, col: startCol))
            case 125: tokens.append(Token(kind: .rBrace, line: startLine, col: startCol))
            case 91: tokens.append(Token(kind: .lBracket, line: startLine, col: startCol))
            case 93: tokens.append(Token(kind: .rBracket, line: startLine, col: startCol))
            case 44: tokens.append(Token(kind: .comma, line: startLine, col: startCol))
            case 46: tokens.append(Token(kind: .dot, line: startLine, col: startCol))
            case 59: tokens.append(Token(kind: .semicolon, line: startLine, col: startCol))
            case 58: tokens.append(Token(kind: .colon, line: startLine, col: startCol))
            case 63: // '?'
                if peek() == 63 { advance(); tokens.append(Token(kind: .nullish, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .question, line: startLine, col: startCol)) }
            case 43: // '+'
                if peek() == 43 { advance(); tokens.append(Token(kind: .plusPlus, line: startLine, col: startCol)) }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .plusAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .plus, line: startLine, col: startCol)) }
            case 45: // '-'
                if peek() == 45 { advance(); tokens.append(Token(kind: .minusMinus, line: startLine, col: startCol)) }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .minusAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .minus, line: startLine, col: startCol)) }
            case 42: // '*'
                if peek() == 61 { advance(); tokens.append(Token(kind: .starAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .star, line: startLine, col: startCol)) }
            case 47: // '/'
                if peek() == 61 { advance(); tokens.append(Token(kind: .slashAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .slash, line: startLine, col: startCol)) }
            case 37: tokens.append(Token(kind: .percent, line: startLine, col: startCol))
            case 61: // '='
                if peek() == 62 { advance(); tokens.append(Token(kind: .arrow, line: startLine, col: startCol)) }
                else if peek() == 61 {
                    advance()
                    if peek() == 61 { advance(); tokens.append(Token(kind: .strictEq, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .eq, line: startLine, col: startCol)) }
                } else {
                    tokens.append(Token(kind: .assign, line: startLine, col: startCol))
                }
            case 33: // '!'
                if peek() == 61 {
                    advance()
                    if peek() == 61 { advance(); tokens.append(Token(kind: .strictNeq, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .neq, line: startLine, col: startCol)) }
                } else {
                    tokens.append(Token(kind: .bang, line: startLine, col: startCol))
                }
            case 60: // '<'
                if peek() == 60 { advance(); tokens.append(Token(kind: .shl, line: startLine, col: startCol)) }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .le, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .lt, line: startLine, col: startCol)) }
            case 62: // '>'
                if peek() == 62 {
                    advance()
                    if peek() == 62 { advance(); tokens.append(Token(kind: .ushr, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .shr, line: startLine, col: startCol)) }
                } else if peek() == 61 {
                    advance(); tokens.append(Token(kind: .ge, line: startLine, col: startCol))
                } else {
                    tokens.append(Token(kind: .gt, line: startLine, col: startCol))
                }
            case 38: // '&'
                if peek() == 38 { advance(); tokens.append(Token(kind: .andAnd, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .bitAnd, line: startLine, col: startCol)) }
            case 124: // '|'
                if peek() == 124 { advance(); tokens.append(Token(kind: .orOr, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .bitOr, line: startLine, col: startCol)) }
            case 94: // '^'
                tokens.append(Token(kind: .bitXor, line: startLine, col: startCol))
            default:
                throw CompileError.lexError("Unexpected character '\(UnicodeScalar(ch))'", startLine, startCol)
            }
        }
    }

    private mutating func skipWhitespaceAndComments() {
        while let ch = peek() {
            if ch == 32 || ch == 9 || ch == 10 || ch == 13 {
                advance()
            } else if ch == 47 && peek(1) == 47 { // //
                advance(); advance()
                while let c = peek(), c != 10 { advance() }
            } else if ch == 47 && peek(1) == 42 { // /*
                advance(); advance()
                while !isEOF {
                    if peek() == 42 && peek(1) == 47 {
                        advance(); advance()
                        break
                    }
                    advance()
                }
            } else {
                break
            }
        }
    }

    private mutating func readNumber() throws -> Double {
        let start = idx
        let startLine = line
        let startCol = col
        if peek() == 48 && (peek(1) == 120 || peek(1) == 88) { // 0x / 0X
            advance(); advance()
            let hexStart = idx
            while let c = peek(), isHexDigit(c) { advance() }
            let hexStr = String(decoding: bytes[hexStart..<idx], as: UTF8.self)
            guard let v = UInt64(hexStr, radix: 16) else {
                throw CompileError.lexError("Invalid hex literal", startLine, startCol)
            }
            return Double(v)
        }
        while let c = peek(), isDigit(c) { advance() }
        if peek() == 46 && peek(1).map(isDigit) == true {
            advance()
            while let c = peek(), isDigit(c) { advance() }
        }
        if let e = peek(), e == 101 || e == 69 {
            advance()
            if let s = peek(), s == 43 || s == 45 { advance() }
            while let c = peek(), isDigit(c) { advance() }
        }
        let s = String(decoding: bytes[start..<idx], as: UTF8.self)
        guard let val = Double(s) else {
            throw CompileError.lexError("Invalid number '\(s)'", startLine, startCol)
        }
        return val
    }

    private mutating func readString(quote: UInt8) throws -> String {
        let startLine = line
        let startCol = col
        advance() // opening quote
        var out: [UInt8] = []
        while let c = peek() {
            if c == quote {
                advance()
                return String(decoding: out, as: UTF8.self)
            }
            if c == 92 { // '\'
                advance()
                guard let esc = peek() else {
                    throw CompileError.lexError("Unterminated escape sequence", startLine, startCol)
                }
                advance()
                switch esc {
                case 110: out.append(10) // \n
                case 114: out.append(13) // \r
                case 116: out.append(9)  // \t
                case 92: out.append(92)
                case 39: out.append(39)
                case 34: out.append(34)
                case 48: out.append(0)
                default: out.append(esc)
                }
            } else {
                out.append(advance())
            }
        }
        throw CompileError.lexError("Unterminated string literal", startLine, startCol)
    }

    private mutating func readTemplateLiteral(into tokens: inout [Token], startLine: Int, startCol: Int) throws {
        advance() // opening `
        tokens.append(Token(kind: .lParen, line: startLine, col: startCol))
        var chunk: [UInt8] = []
        var first = true

        func flushChunk() {
            if !first {
                tokens.append(Token(kind: .plus, line: line, col: col))
            }
            first = false
            tokens.append(Token(kind: .string(String(decoding: chunk, as: UTF8.self)), line: line, col: col))
            chunk.removeAll(keepingCapacity: true)
        }

        while let c = peek() {
            if c == 96 { // `
                advance()
                flushChunk()
                tokens.append(Token(kind: .rParen, line: line, col: col))
                return
            }
            if c == 36 && peek(1) == 123 { // ${
                flushChunk()
                advance(); advance()
                tokens.append(Token(kind: .plus, line: line, col: col))
                tokens.append(Token(kind: .lParen, line: line, col: col))
                // Collect expression bytes up to matching '}'
                var depth = 1
                var exprBytes: [UInt8] = []
                while let ec = peek() {
                    if ec == 123 { depth += 1 }
                    else if ec == 125 {
                        depth -= 1
                        if depth == 0 {
                            advance()
                            break
                        }
                    }
                    exprBytes.append(advance())
                }
                var subLexer = Lexer(String(decoding: exprBytes, as: UTF8.self))
                let subTokens = try subLexer.tokenize()
                for t in subTokens where t.kind != .eof {
                    tokens.append(t)
                }
                tokens.append(Token(kind: .rParen, line: line, col: col))
            } else if c == 92 {
                advance()
                if let esc = peek() {
                    advance()
                    switch esc {
                    case 110: chunk.append(10)
                    case 116: chunk.append(9)
                    default: chunk.append(esc)
                    }
                }
            } else {
                chunk.append(advance())
            }
        }
        throw CompileError.lexError("Unterminated template literal", startLine, startCol)
    }

    private mutating func readIdentifier() -> String {
        let start = idx
        while let c = peek(), isIdentPart(c) { advance() }
        return String(decoding: bytes[start..<idx], as: UTF8.self)
    }

    private func keywordOrIdent(_ s: String) -> TokenKind {
        switch s {
        case "let": return .kwLet
        case "const": return .kwConst
        case "var": return .kwVar
        case "function": return .kwFunction
        case "return": return .kwReturn
        case "if": return .kwIf
        case "else": return .kwElse
        case "while": return .kwWhile
        case "for": return .kwFor
        case "break": return .kwBreak
        case "continue": return .kwContinue
        case "true": return .kwTrue
        case "false": return .kwFalse
        case "null": return .kwNull
        case "undefined": return .kwUndefined
        case "new": return .kwNew
        case "this": return .kwThis
        case "typeof": return .kwTypeof
        case "throw": return .kwThrow
        case "try": return .kwTry
        case "catch": return .kwCatch
        case "class": return .kwClass
        case "extends": return .kwExtends
        case "super": return .kwSuper
        case "instanceof": return .kwInstanceof
        default: return .identifier(s)
        }
    }

    private func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
    private func isHexDigit(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
    }
    private func isIdentStart(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b == 36
    }
    private func isIdentPart(_ b: UInt8) -> Bool {
        isIdentStart(b) || isDigit(b)
    }
}
