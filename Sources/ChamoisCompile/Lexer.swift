import Foundation

public enum TokenKind: Equatable, Sendable {
    case number(Double)
    case string(String)
    case identifier(String)

    // Keywords
    case kwLet, kwConst, kwVar, kwFunction, kwReturn
    case kwIf, kwElse, kwWhile, kwDo, kwFor, kwSwitch, kwCase, kwDefault, kwBreak, kwContinue
    case kwTrue, kwFalse, kwNull, kwUndefined
    case kwNew, kwThis, kwTypeof, kwVoid, kwDelete, kwIn, kwThrow, kwTry, kwCatch, kwFinally
    case kwClass, kwExtends, kwSuper, kwInstanceof

    // Punctuation
    case lParen, rParen, lBrace, rBrace, lBracket, rBracket
    case comma, dot, ellipsis, semicolon, colon, question, arrow

    // Operators
    case plus, minus, star, starStar, slash, percent
    case plusPlus, minusMinus
    case assign, plusAssign, minusAssign, starAssign, starStarAssign, slashAssign, percentAssign
    case bitAndAssign, bitOrAssign, bitXorAssign, shlAssign, shrAssign, ushrAssign
    case eq, neq, strictEq, strictNeq
    case lt, le, gt, ge
    case andAnd, orOr, nullish, bang, bitNot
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
            case 46: // '.' or '...'
                if peek() == 46 && peek(1) == 46 {
                    advance(); advance()
                    tokens.append(Token(kind: .ellipsis, line: startLine, col: startCol))
                } else {
                    tokens.append(Token(kind: .dot, line: startLine, col: startCol))
                }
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
                if peek() == 42 {
                    advance()
                    if peek() == 61 { advance(); tokens.append(Token(kind: .starStarAssign, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .starStar, line: startLine, col: startCol)) }
                }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .starAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .star, line: startLine, col: startCol)) }
            case 47: // '/'
                if peek() == 61 { advance(); tokens.append(Token(kind: .slashAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .slash, line: startLine, col: startCol)) }
            case 37: // '%'
                if peek() == 61 { advance(); tokens.append(Token(kind: .percentAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .percent, line: startLine, col: startCol)) }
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
            case 126: // '~'
                tokens.append(Token(kind: .bitNot, line: startLine, col: startCol))
            case 60: // '<'
                if peek() == 60 {
                    advance()
                    if peek() == 61 { advance(); tokens.append(Token(kind: .shlAssign, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .shl, line: startLine, col: startCol)) }
                }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .le, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .lt, line: startLine, col: startCol)) }
            case 62: // '>'
                if peek() == 62 {
                    advance()
                    if peek() == 62 {
                        advance()
                        if peek() == 61 { advance(); tokens.append(Token(kind: .ushrAssign, line: startLine, col: startCol)) }
                        else { tokens.append(Token(kind: .ushr, line: startLine, col: startCol)) }
                    }
                    else if peek() == 61 { advance(); tokens.append(Token(kind: .shrAssign, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .shr, line: startLine, col: startCol)) }
                } else if peek() == 61 {
                    advance(); tokens.append(Token(kind: .ge, line: startLine, col: startCol))
                } else {
                    tokens.append(Token(kind: .gt, line: startLine, col: startCol))
                }
            case 38: // '&'
                if peek() == 38 { advance(); tokens.append(Token(kind: .andAnd, line: startLine, col: startCol)) }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .bitAndAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .bitAnd, line: startLine, col: startCol)) }
            case 124: // '|'
                if peek() == 124 { advance(); tokens.append(Token(kind: .orOr, line: startLine, col: startCol)) }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .bitOrAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .bitOr, line: startLine, col: startCol)) }
            case 94: // '^'
                if peek() == 61 { advance(); tokens.append(Token(kind: .bitXorAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .bitXor, line: startLine, col: startCol)) }
            default:
                throw CompileError.lexError("Unexpected character '\(UnicodeScalar(ch))'", startLine, startCol)
            }
        }
    }

    private mutating func skipWhitespaceAndComments() {
        while let ch = peek() {
            if ch == 32 || ch == 9 || ch == 10 || ch == 13 || ch == 11 || ch == 12 {
                advance()
            } else if ch == 0xC2 && peek(1) == 0xA0 { // NBSP \u00A0
                advance(); advance()
            } else if ch == 0xEF && peek(1) == 0xBB && peek(2) == 0xBF { // BOM \uFEFF
                advance(); advance(); advance()
            } else if ch == 0xE2 && peek(1) == 0x80 && (peek(2) == 0xA8 || peek(2) == 0xA9) { // LS/PS
                advance(); advance(); advance(); line += 1; col = 1
            } else if ch == 47 && peek(1) == 47 { // //
                advance(); advance()
                while let c = peek(), c != 10 && c != 13 { advance() }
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
        if peek() == 48, let next = peek(1) {
            if next == 120 || next == 88 { // 0x / 0X
                advance(); advance()
                var acc: Double = 0
                var count = 0
                while let c = peek() {
                    if c == 95 { advance(); continue }
                    guard let d = hexVal(c) else { break }
                    advance()
                    acc = acc * 16.0 + Double(d)
                    count += 1
                }
                guard count > 0 else {
                    throw CompileError.lexError("Invalid hex literal", startLine, startCol)
                }
                return acc
            } else if next == 98 || next == 66 { // 0b / 0B
                advance(); advance()
                var acc: Double = 0
                var count = 0
                while let c = peek() {
                    if c == 95 { advance(); continue }
                    guard c == 48 || c == 49 else { break }
                    advance()
                    acc = acc * 2.0 + Double(c - 48)
                    count += 1
                }
                guard count > 0 else {
                    throw CompileError.lexError("Invalid binary literal", startLine, startCol)
                }
                return acc
            } else if next == 111 || next == 79 { // 0o / 0O
                advance(); advance()
                var acc: Double = 0
                var count = 0
                while let c = peek() {
                    if c == 95 { advance(); continue }
                    guard c >= 48 && c <= 55 else { break }
                    advance()
                    acc = acc * 8.0 + Double(c - 48)
                    count += 1
                }
                guard count > 0 else {
                    throw CompileError.lexError("Invalid octal literal", startLine, startCol)
                }
                return acc
            }
        }
        while let c = peek(), isDigit(c) || c == 95 { advance() }
        if peek() == 46 {
            advance()
            while let c = peek(), isDigit(c) || c == 95 { advance() }
        }
        if let e = peek(), e == 101 || e == 69 {
            advance()
            if let s = peek(), s == 43 || s == 45 { advance() }
            while let c = peek(), isDigit(c) || c == 95 { advance() }
        }
        let s = String(decoding: bytes[start..<idx], as: UTF8.self).replacingOccurrences(of: "_", with: "")
        guard let val = Double(s) else {
            throw CompileError.lexError("Invalid number '\(s)'", startLine, startCol)
        }
        return val
    }

    private func hexVal(_ b: UInt8) -> Int? {
        if b >= 48 && b <= 57 { return Int(b - 48) }
        if b >= 65 && b <= 70 { return Int(b - 55) }
        if b >= 97 && b <= 102 { return Int(b - 87) }
        return nil
    }

    private func appendCodePoint(_ cp: UInt32, to out: inout [UInt8]) {
        if let scalar = UnicodeScalar(cp) {
            out.append(contentsOf: String(scalar).utf8)
        } else {
            out.append(contentsOf: [0xEF, 0xBF, 0xBD])
        }
    }

    private mutating func readHexDigits(_ count: Int, line: Int, col: Int) throws -> UInt32 {
        var val: UInt32 = 0
        for _ in 0..<count {
            guard let b = peek(), let d = hexVal(b) else {
                throw CompileError.lexError("Invalid hex escape", line, col)
            }
            advance()
            val = (val << 4) | UInt32(d)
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
                case 10: break // line continuation \LF
                case 13: if peek() == 10 { advance() } // line continuation \CRLF
                case 110: out.append(10) // \n
                case 114: out.append(13) // \r
                case 116: out.append(9)  // \t
                case 98: out.append(8)   // \b
                case 102: out.append(12) // \f
                case 118: out.append(11) // \v
                case 92: out.append(92)
                case 39: out.append(39)
                case 34: out.append(34)
                case 48: out.append(0)
                case 120: // \xHH
                    let cp = try readHexDigits(2, line: startLine, col: startCol)
                    appendCodePoint(cp, to: &out)
                case 117: // \uXXXX or \u{...}
                    if peek() == 123 { // {
                        advance()
                        var cp: UInt32 = 0
                        var cnt = 0
                        while let b = peek(), b != 125 {
                            guard let d = hexVal(b) else {
                                throw CompileError.lexError("Invalid unicode escape", startLine, startCol)
                            }
                            advance()
                            cp = (cp << 4) | UInt32(d)
                            cnt += 1
                            if cp > 0x10FFFF {
                                throw CompileError.lexError("Unicode code point out of range", startLine, startCol)
                            }
                        }
                        guard cnt > 0 && peek() == 125 else {
                            throw CompileError.lexError("Unterminated unicode escape", startLine, startCol)
                        }
                        advance()
                        appendCodePoint(cp, to: &out)
                    } else {
                        var cp = try readHexDigits(4, line: startLine, col: startCol)
                        if cp >= 0xD800 && cp <= 0xDBFF, peek() == 92 && peek(1) == 117 {
                            let savedIdx = idx, savedLine = line, savedCol = col
                            advance(); advance()
                            if let lo = try? readHexDigits(4, line: startLine, col: startCol), lo >= 0xDC00 && lo <= 0xDFFF {
                                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                            } else {
                                idx = savedIdx; line = savedLine; col = savedCol
                            }
                        }
                        appendCodePoint(cp, to: &out)
                    }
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
        case "do": return .kwDo
        case "for": return .kwFor
        case "switch": return .kwSwitch
        case "case": return .kwCase
        case "default": return .kwDefault
        case "break": return .kwBreak
        case "continue": return .kwContinue
        case "true": return .kwTrue
        case "false": return .kwFalse
        case "null": return .kwNull
        case "undefined": return .kwUndefined
        case "new": return .kwNew
        case "this": return .kwThis
        case "typeof": return .kwTypeof
        case "void": return .kwVoid
        case "delete": return .kwDelete
        case "in": return .kwIn
        case "throw": return .kwThrow
        case "try": return .kwTry
        case "catch": return .kwCatch
        case "finally": return .kwFinally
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
