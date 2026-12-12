import ChamoisCore
import Foundation

public enum TokenKind: Equatable, Sendable {
    case number(Double)
    case bigInt(String)
    case string(String)
    case regex(String, String)
    case identifier(String)
    case privateIdent(String)
    case templateNoSub(cooked: String?, raw: String)
    case templateHead(cooked: String?, raw: String)
    case templateMiddle(cooked: String?, raw: String)
    case templateTail(cooked: String?, raw: String)

    // Keywords
    case kwLet, kwConst, kwVar, kwFunction, kwReturn
    case kwIf, kwElse, kwWhile, kwDo, kwFor, kwSwitch, kwCase, kwDefault, kwBreak, kwContinue
    case kwTrue, kwFalse, kwNull, kwUndefined
    case kwNew, kwThis, kwTypeof, kwVoid, kwDelete, kwIn, kwThrow, kwTry, kwCatch, kwFinally
    case kwClass, kwExtends, kwSuper, kwInstanceof
    case kwDebugger, kwWith

    // Punctuation
    case lParen, rParen, lBrace, rBrace, lBracket, rBracket
    case comma, dot, ellipsis, semicolon, colon, question, questionDot, arrow

    // Operators
    case plus, minus, star, starStar, slash, percent
    case plusPlus, minusMinus
    case assign, plusAssign, minusAssign, starAssign, starStarAssign, slashAssign, percentAssign
    case bitAndAssign, bitOrAssign, bitXorAssign, shlAssign, shrAssign, ushrAssign
    case andAndAssign, orOrAssign, nullishAssign
    case eq, neq, strictEq, strictNeq
    case lt, le, gt, ge
    case andAnd, orOr, nullish, bang, bitNot
    case bitAnd, bitOr, bitXor, shl, shr, ushr

    case eof

    @inline(__always)
    private var tag: UInt8 {
        switch self {
        case .number: return 1
        case .bigInt: return 2
        case .string: return 3
        case .regex: return 4
        case .identifier: return 5
        case .privateIdent: return 6
        case .kwLet: return 10
        case .kwConst: return 11
        case .kwVar: return 12
        case .kwFunction: return 13
        case .kwReturn: return 14
        case .kwIf: return 15
        case .kwElse: return 16
        case .kwWhile: return 17
        case .kwDo: return 18
        case .kwFor: return 19
        case .kwSwitch: return 20
        case .kwCase: return 21
        case .kwDefault: return 22
        case .kwBreak: return 23
        case .kwContinue: return 24
        case .kwTrue: return 25
        case .kwFalse: return 26
        case .kwNull: return 27
        case .kwUndefined: return 28
        case .kwNew: return 29
        case .kwThis: return 30
        case .kwTypeof: return 31
        case .kwVoid: return 32
        case .kwDelete: return 33
        case .kwIn: return 34
        case .kwThrow: return 35
        case .kwTry: return 36
        case .kwCatch: return 37
        case .kwFinally: return 38
        case .kwClass: return 39
        case .kwExtends: return 40
        case .kwSuper: return 41
        case .kwInstanceof: return 42
        case .kwDebugger: return 43
        case .kwWith: return 44
        case .lParen: return 50
        case .rParen: return 51
        case .lBrace: return 52
        case .rBrace: return 53
        case .lBracket: return 54
        case .rBracket: return 55
        case .comma: return 56
        case .dot: return 57
        case .ellipsis: return 58
        case .semicolon: return 59
        case .colon: return 60
        case .question: return 61
        case .questionDot: return 62
        case .arrow: return 63
        case .plus: return 70
        case .minus: return 71
        case .star: return 72
        case .starStar: return 73
        case .slash: return 74
        case .percent: return 75
        case .plusPlus: return 76
        case .minusMinus: return 77
        case .assign: return 78
        case .plusAssign: return 79
        case .minusAssign: return 80
        case .starAssign: return 81
        case .starStarAssign: return 82
        case .slashAssign: return 83
        case .percentAssign: return 84
        case .bitAndAssign: return 85
        case .bitOrAssign: return 86
        case .bitXorAssign: return 87
        case .shlAssign: return 88
        case .shrAssign: return 89
        case .ushrAssign: return 90
        case .andAndAssign: return 91
        case .orOrAssign: return 92
        case .nullishAssign: return 93
        case .eq: return 94
        case .neq: return 95
        case .strictEq: return 96
        case .strictNeq: return 97
        case .lt: return 98
        case .le: return 99
        case .gt: return 100
        case .ge: return 101
        case .andAnd: return 102
        case .orOr: return 103
        case .nullish: return 104
        case .bang: return 105
        case .bitNot: return 106
        case .bitAnd: return 107
        case .bitOr: return 108
        case .bitXor: return 109
        case .shl: return 110
        case .shr: return 111
        case .ushr: return 112
        case .eof: return 120
        case .templateNoSub: return 121
        case .templateHead: return 122
        case .templateMiddle: return 123
        case .templateTail: return 124
        }
    }

    public static func == (lhs: TokenKind, rhs: TokenKind) -> Bool {
        let lt = lhs.tag
        if lt != rhs.tag { return false }
        if lt >= 10 && lt <= 120 { return true }
        switch (lhs, rhs) {
        case (.number(let a), .number(let b)): return a == b
        case (.bigInt(let a), .bigInt(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.regex(let a1, let a2), .regex(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.identifier(let a), .identifier(let b)): return a == b
        case (.privateIdent(let a), .privateIdent(let b)): return a == b
        case (.templateNoSub(let c1, let r1), .templateNoSub(let c2, let r2)): return c1 == c2 && r1 == r2
        case (.templateHead(let c1, let r1), .templateHead(let c2, let r2)): return c1 == c2 && r1 == r2
        case (.templateMiddle(let c1, let r1), .templateMiddle(let c2, let r2)): return c1 == c2 && r1 == r2
        case (.templateTail(let c1, let r1), .templateTail(let c2, let r2)): return c1 == c2 && r1 == r2
        default: return false
        }
    }
}

public struct Token: Equatable, Sendable {
    public let kind: TokenKind
    public let line: Int
    public let col: Int
    public let escaped: Bool
    public let legacyStrictError: Bool

    public init(kind: TokenKind, line: Int, col: Int, escaped: Bool = false, legacyStrictError: Bool = false) {
        self.kind = kind
        self.line = line
        self.col = col
        self.escaped = escaped
        self.legacyStrictError = legacyStrictError
    }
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
    private let isTypeScript: Bool
    private var idx: Int = 0
    private var line: Int = 1
    private var col: Int = 1

    public init(_ source: String, isTypeScript: Bool = false) {
        self.bytes = Array(source.utf8)
        self.isTypeScript = isTypeScript
    }

    private var isEOF: Bool { idx >= bytes.count }

    @inline(__always)
    private func peek(_ offset: Int = 0) -> UInt8? {
        let i = idx &+ offset
        return i < bytes.count ? bytes[i] : nil
    }

    @inline(__always)
    @discardableResult
    private mutating func advance() -> UInt8 {
        let b = bytes[idx]
        idx &+= 1
        if b == 10 { // '\n'
            line += 1
            col = 1
        } else if b == 13 { // '\r'
            if idx < bytes.count && bytes[idx] == 10 {
                // Count CRLF as a single line increment when '\n' is consumed
                col += 1
            } else {
                line += 1
                col = 1
            }
        } else {
            col += 1
        }
        return b
    }

    /// Check if `bytes[idx...]` starts with UTF-8 U+2028 (LS) or U+2029 (PS).
    @inline(__always)
    private func isLineSepAt(_ pos: Int) -> Bool {
        pos + 2 < bytes.count && bytes[pos] == 0xE2 && bytes[pos + 1] == 0x80 &&
            (bytes[pos + 2] == 0xA8 || bytes[pos + 2] == 0xA9)
    }

    @inline(__always)
    private func isLineTerminatorAt(_ pos: Int) -> Bool {
        guard pos < bytes.count else { return false }
        let b = bytes[pos]
        if b == 10 || b == 13 { return true }
        return b == 0xE2 && isLineSepAt(pos)
    }

    /// Decode one UTF-8 scalar at `pos`, returning `(scalar, byteLength)` or `nil` on invalid UTF-8.
    private func decodeUTF8(at pos: Int) -> (UnicodeScalar, Int)? {
        guard pos < bytes.count else { return nil }
        let b0 = bytes[pos]
        if b0 < 0x80 {
            return (UnicodeScalar(b0), 1)
        }
        if (b0 & 0xE0) == 0xC0 && pos + 1 < bytes.count {
            let b1 = bytes[pos + 1]
            guard (b1 & 0xC0) == 0x80 else { return nil }
            let cp = (UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)
            guard cp >= 0x80, let s = UnicodeScalar(cp) else { return nil }
            return (s, 2)
        }
        if (b0 & 0xF0) == 0xE0 && pos + 2 < bytes.count {
            let b1 = bytes[pos + 1], b2 = bytes[pos + 2]
            guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 else { return nil }
            let cp = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
            guard cp >= 0x800, let s = UnicodeScalar(cp) else { return nil }
            return (s, 3)
        }
        if (b0 & 0xF8) == 0xF0 && pos + 3 < bytes.count {
            let b1 = bytes[pos + 1], b2 = bytes[pos + 2], b3 = bytes[pos + 3]
            guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 else { return nil }
            let cp = (UInt32(b0 & 0x07) << 18) | (UInt32(b1 & 0x3F) << 12) | (UInt32(b2 & 0x3F) << 6) | UInt32(b3 & 0x3F)
            guard cp >= 0x10000 && cp <= 0x10FFFF, let s = UnicodeScalar(cp) else { return nil }
            return (s, 4)
        }
        return nil
    }

    private func isUnicodeWhitespace(_ cp: UInt32) -> Bool {
        switch cp {
        case 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    private func isUnicodeIdentStart(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v < 0x80 { return isAsciiIdentStart(UInt8(v)) }
        if isUnicodeWhitespace(v) || v == 0x2028 || v == 0x2029 { return false }
        return scalar.properties.isIDStart
    }

    private func isUnicodeIdentPart(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v < 0x80 { return isAsciiIdentPart(UInt8(v)) }
        if v == 0x200C || v == 0x200D { return true } // ZWNJ / ZWJ
        if isUnicodeWhitespace(v) || v == 0x2028 || v == 0x2029 { return false }
        return scalar.properties.isIDContinue
    }

    public mutating func tokenize() throws -> [Token] {
        // Hashbang comment `#!...` only permitted at start of file (offset 0)
        if idx == 0 && peek(0) == 35 && peek(1) == 33 {
            advance(); advance()
            while !isEOF && !isLineTerminatorAt(idx) { advance() }
        }
        return try tokenizeBody(stopAtRBrace: false, openLine: 1, openCol: 1)
    }

    private mutating func tokenizeBody(stopAtRBrace: Bool, openLine: Int, openCol: Int) throws -> [Token] {
        var tokens: [Token] = []
        var braceDepth = 0

        while true {
            try skipWhitespaceAndComments()
            let startLine = line
            let startCol = col
            guard let ch = peek() else {
                if stopAtRBrace {
                    throw CompileError.lexError("Unterminated template expression", openLine, openCol)
                }
                tokens.append(Token(kind: .eof, line: startLine, col: startCol))
                return tokens
            }

            // Numbers & BigInt literals
            if isDigit(ch) || (ch == 46 /* '.' */ && peek(1).map(isDigit) == true) {
                let (kind, legacyStrict) = try readNumberOrBigInt()
                tokens.append(Token(kind: kind, line: startLine, col: startCol, legacyStrictError: legacyStrict))
                continue
            }

            // Strings
            if ch == 34 /* '"' */ || ch == 39 /* '\'' */ {
                let (str, hadEscape, legacyStrict) = try readString(quote: ch)
                tokens.append(Token(kind: .string(str), line: startLine, col: startCol, escaped: hadEscape, legacyStrictError: legacyStrict))
                continue
            }

            // Template literals
            if ch == 96 /* '`' */ {
                try readTemplateLiteral(into: &tokens, startLine: startLine, startCol: startCol)
                continue
            }

            // Private identifier `#name`
            if ch == 35 /* '#' */ {
                advance()
                guard let next = peek() else {
                    throw CompileError.lexError("Unexpected character '#'", startLine, startCol)
                }
                if isAsciiIdentStart(next) || next == 92 || (next >= 0x80 && decodeUTF8(at: idx).map({ isUnicodeIdentStart($0.0) }) == true) {
                    let (ident, escaped) = try readIdentifier(startLine: startLine, startCol: startCol)
                    tokens.append(Token(kind: .privateIdent("#" + ident), line: startLine, col: startCol, escaped: escaped))
                    continue
                }
                throw CompileError.lexError("Unexpected character '#'", startLine, startCol)
            }

            // Identifiers & keywords (ASCII fast path + Unicode + `\u` escapes)
            if isAsciiIdentStart(ch) {
                let (ident, escaped) = try readIdentifier(startLine: startLine, startCol: startCol)
                if escaped {
                    tokens.append(Token(kind: .identifier(ident), line: startLine, col: startCol, escaped: true))
                } else {
                    tokens.append(Token(kind: keywordOrIdent(ident), line: startLine, col: startCol))
                }
                continue
            }
            if ch == 92 /* '\' */ || (ch >= 0x80 && decodeUTF8(at: idx).map({ isUnicodeIdentStart($0.0) }) == true) {
                let (ident, escaped) = try readIdentifier(startLine: startLine, startCol: startCol)
                if escaped {
                    tokens.append(Token(kind: .identifier(ident), line: startLine, col: startCol, escaped: true))
                } else {
                    tokens.append(Token(kind: keywordOrIdent(ident), line: startLine, col: startCol))
                }
                continue
            }

            // Operators & punctuation
            advance()
            switch ch {
            case 40: tokens.append(Token(kind: .lParen, line: startLine, col: startCol))
            case 41: tokens.append(Token(kind: .rParen, line: startLine, col: startCol))
            case 123:
                braceDepth += 1
                tokens.append(Token(kind: .lBrace, line: startLine, col: startCol))
            case 125:
                if stopAtRBrace && braceDepth == 0 {
                    return tokens
                }
                if braceDepth > 0 { braceDepth -= 1 }
                tokens.append(Token(kind: .rBrace, line: startLine, col: startCol))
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
            case 63: // '?', '??', '??=', '?.'
                if peek() == 63 {
                    advance()
                    if peek() == 61 {
                        advance()
                        tokens.append(Token(kind: .nullishAssign, line: startLine, col: startCol))
                    } else {
                        tokens.append(Token(kind: .nullish, line: startLine, col: startCol))
                    }
                } else if peek() == 46 && !(peek(1).map(isDigit) ?? false) {
                    advance()
                    tokens.append(Token(kind: .questionDot, line: startLine, col: startCol))
                } else {
                    tokens.append(Token(kind: .question, line: startLine, col: startCol))
                }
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
            case 47: // '/' or regex literal
                if !Self.canFollowWithDivision(tokens, upTo: tokens.count - 1, isTypeScript: isTypeScript) {
                    let (pat, flags) = try readRegexLiteral(startLine: startLine, startCol: startCol)
                    tokens.append(Token(kind: .regex(pat, flags), line: startLine, col: startCol))
                } else if peek() == 61 {
                    advance(); tokens.append(Token(kind: .slashAssign, line: startLine, col: startCol))
                } else {
                    tokens.append(Token(kind: .slash, line: startLine, col: startCol))
                }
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
                if peek() == 38 {
                    advance()
                    if peek() == 61 { advance(); tokens.append(Token(kind: .andAndAssign, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .andAnd, line: startLine, col: startCol)) }
                }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .bitAndAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .bitAnd, line: startLine, col: startCol)) }
            case 124: // '|'
                if peek() == 124 {
                    advance()
                    if peek() == 61 { advance(); tokens.append(Token(kind: .orOrAssign, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .orOr, line: startLine, col: startCol)) }
                }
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

    private mutating func skipWhitespaceAndComments() throws {
        while let ch = peek() {
            if ch == 32 || ch == 9 || ch == 10 || ch == 13 || ch == 11 || ch == 12 {
                advance()
            } else if ch >= 0xC2 {
                if isLineSepAt(idx) {
                    idx += 3
                    line += 1
                    col = 1
                } else if let (scalar, len) = decodeUTF8(at: idx), isUnicodeWhitespace(scalar.value) {
                    idx += len
                    col += 1
                } else {
                    break
                }
            } else if ch == 47 && peek(1) == 47 { // //
                advance(); advance()
                while !isEOF && !isLineTerminatorAt(idx) { advance() }
            } else if ch == 47 && peek(1) == 42 { // /*
                let startLine = line
                let startCol = col
                advance(); advance()
                var closed = false
                while !isEOF {
                    if peek() == 42 && peek(1) == 47 {
                        advance(); advance()
                        closed = true
                        break
                    }
                    if isLineSepAt(idx) {
                        idx += 3
                        line += 1
                        col = 1
                    } else {
                        advance()
                    }
                }
                if !closed {
                    throw CompileError.lexError("Unterminated block comment", startLine, startCol)
                }
            } else {
                break
            }
        }
    }

    private mutating func checkNoTrailingIdentAfterNumber(line: Int, col: Int) throws {
        guard let next = peek() else { return }
        if isAsciiIdentStart(next) || isDigit(next) || next == 92 ||
           (next >= 0x80 && decodeUTF8(at: idx).map({ isUnicodeIdentStart($0.0) }) == true) {
            throw CompileError.lexError("Identifier directly after number", line, col)
        }
    }

    private mutating func readNumberOrBigInt() throws -> (TokenKind, Bool) {
        let start = idx
        let startLine = line
        let startCol = col
        if peek() == 48, let next = peek(1) {
            if next == 120 || next == 88 { // 0x / 0X
                advance(); advance()
                var acc: Double = 0
                var count = 0
                var prevSep = true // disallow 0x_1
                while let c = peek() {
                    if c == 95 {
                        if prevSep { throw CompileError.lexError("Invalid numeric separator", startLine, startCol) }
                        prevSep = true
                        advance()
                        continue
                    }
                    guard let d = hexVal(c) else { break }
                    prevSep = false
                    advance()
                    acc = acc * 16.0 + Double(d)
                    count += 1
                }
                guard count > 0 && !prevSep else {
                    throw CompileError.lexError("Invalid hex literal", startLine, startCol)
                }
                if peek() == 110 /* 'n' */ {
                    let lit = String(decoding: bytes[start..<idx], as: UTF8.self).replacingOccurrences(of: "_", with: "")
                    advance()
                    try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
                    return (.bigInt(lit), false)
                }
                try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
                return (.number(acc), false)
            } else if next == 98 || next == 66 { // 0b / 0B
                advance(); advance()
                var acc: Double = 0
                var count = 0
                var prevSep = true
                while let c = peek() {
                    if c == 95 {
                        if prevSep { throw CompileError.lexError("Invalid numeric separator", startLine, startCol) }
                        prevSep = true
                        advance()
                        continue
                    }
                    guard c == 48 || c == 49 else { break }
                    prevSep = false
                    advance()
                    acc = acc * 2.0 + Double(c - 48)
                    count += 1
                }
                guard count > 0 && !prevSep else {
                    throw CompileError.lexError("Invalid binary literal", startLine, startCol)
                }
                if peek() == 110 /* 'n' */ {
                    let lit = String(decoding: bytes[start..<idx], as: UTF8.self).replacingOccurrences(of: "_", with: "")
                    advance()
                    try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
                    return (.bigInt(lit), false)
                }
                try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
                return (.number(acc), false)
            } else if next == 111 || next == 79 { // 0o / 0O
                advance(); advance()
                var acc: Double = 0
                var count = 0
                var prevSep = true
                while let c = peek() {
                    if c == 95 {
                        if prevSep { throw CompileError.lexError("Invalid numeric separator", startLine, startCol) }
                        prevSep = true
                        advance()
                        continue
                    }
                    guard c >= 48 && c <= 55 else { break }
                    prevSep = false
                    advance()
                    acc = acc * 8.0 + Double(c - 48)
                    count += 1
                }
                guard count > 0 && !prevSep else {
                    throw CompileError.lexError("Invalid octal literal", startLine, startCol)
                }
                if peek() == 110 /* 'n' */ {
                    let lit = String(decoding: bytes[start..<idx], as: UTF8.self).replacingOccurrences(of: "_", with: "")
                    advance()
                    try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
                    return (.bigInt(lit), false)
                }
                try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
                return (.number(acc), false)
            } else if next == 95 { // 0_1 is always invalid
                throw CompileError.lexError("Invalid numeric separator after leading zero", startLine, startCol)
            } else if isDigit(next) {
                // Legacy octal or non-octal decimal integer (00..07 vs 08/09)
                advance() // leading '0'
                var isOctal = true
                var octVal: Double = 0
                while let c = peek() {
                    if c == 95 {
                        throw CompileError.lexError("Numeric separator not allowed in legacy octal", startLine, startCol)
                    }
                    guard isDigit(c) else { break }
                    if c >= 56 { isOctal = false }
                    octVal = octVal * 8.0 + Double(c - 48)
                    advance()
                }
                if peek() == 46 || peek() == 101 || peek() == 69 {
                    isOctal = false
                }
                if isOctal {
                    if peek() == 110 {
                        throw CompileError.lexError("Invalid BigInt literal with leading zero", startLine, startCol)
                    }
                    try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
                    return (.number(octVal), true)
                }
                // Fall through to parse decimal/float from `start` (non-octal decimal integer `08`/`09` is also disallowed in strict mode)
                idx = start; line = startLine; col = startCol
            }
        }

        // Decimal integer part
        var intDigits = 0
        var prevSep = false
        let startsWithZero = peek() == 48
        while let c = peek() {
            if c == 95 {
                if intDigits == 0 || prevSep { throw CompileError.lexError("Invalid numeric separator", startLine, startCol) }
                prevSep = true
                advance()
            } else if isDigit(c) {
                prevSep = false
                intDigits += 1
                advance()
            } else {
                break
            }
        }
        if prevSep { throw CompileError.lexError("Trailing numeric separator", startLine, startCol) }

        if intDigits > 0 && peek() == 110 /* 'n' */ {
            if startsWithZero && intDigits > 1 {
                throw CompileError.lexError("Invalid BigInt literal with leading zero", startLine, startCol)
            }
            let lit = String(decoding: bytes[start..<idx], as: UTF8.self).replacingOccurrences(of: "_", with: "")
            advance()
            try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
            return (.bigInt(lit), false)
        }

        if peek() == 46 { // '.'
            advance()
            var fracDigits = 0
            prevSep = false
            while let c = peek() {
                if c == 95 {
                    if fracDigits == 0 || prevSep { throw CompileError.lexError("Invalid numeric separator", startLine, startCol) }
                    prevSep = true
                    advance()
                } else if isDigit(c) {
                    prevSep = false
                    fracDigits += 1
                    advance()
                } else {
                    break
                }
            }
            if prevSep { throw CompileError.lexError("Trailing numeric separator", startLine, startCol) }
            if intDigits == 0 && fracDigits == 0 {
                throw CompileError.lexError("Invalid number", startLine, startCol)
            }
        }

        if let e = peek(), e == 101 || e == 69 {
            advance()
            if let s = peek(), s == 43 || s == 45 { advance() }
            var expDigits = 0
            prevSep = false
            while let c = peek() {
                if c == 95 {
                    if expDigits == 0 || prevSep { throw CompileError.lexError("Invalid numeric separator", startLine, startCol) }
                    prevSep = true
                    advance()
                } else if isDigit(c) {
                    prevSep = false
                    expDigits += 1
                    advance()
                } else {
                    break
                }
            }
            if expDigits == 0 || prevSep {
                throw CompileError.lexError("Invalid exponent in numeric literal", startLine, startCol)
            }
        }

        try checkNoTrailingIdentAfterNumber(line: startLine, col: startCol)
        let s = String(decoding: bytes[start..<idx], as: UTF8.self).replacingOccurrences(of: "_", with: "")
        guard let val = Double(s) else {
            throw CompileError.lexError("Invalid number '\(s)'", startLine, startCol)
        }
        return (.number(val), startsWithZero && intDigits > 1)
    }

    private func hexVal(_ b: UInt8) -> Int? {
        if b >= 48 && b <= 57 { return Int(b - 48) }
        if b >= 65 && b <= 70 { return Int(b - 55) }
        if b >= 97 && b <= 102 { return Int(b - 87) }
        return nil
    }

    private func appendCodePoint(_ cp: UInt32, to out: inout [UInt8]) {
        if (cp >= 0xD800 && cp <= 0xDFFF) || cp == 0xE004 {
            // Lossless sentinel for lone UTF-16 surrogates (and escaped U+E004) across Swift String AST -> BytecodeModule
            let hex = String(format: "%04x", cp)
            out.append(contentsOf: "\u{E004}\(hex)".utf8)
        } else if let scalar = UnicodeScalar(cp) {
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

    /// Read `\uXXXX` or `\u{...}` after the leading `\` has been checked (NOT yet consumed).
    private mutating func readIdentUnicodeEscape(line: Int, col: Int) throws -> UnicodeScalar {
        guard peek() == 92 && peek(1) == 117 else {
            throw CompileError.lexError("Unexpected character '\\'", line, col)
        }
        advance(); advance() // \u
        let cp: UInt32
        if peek() == 123 { // {
            advance()
            var v: UInt32 = 0
            var cnt = 0
            while let b = peek(), b != 125 {
                guard let d = hexVal(b) else {
                    throw CompileError.lexError("Invalid unicode escape in identifier", line, col)
                }
                advance()
                v = (v << 4) | UInt32(d)
                cnt += 1
                if v > 0x10FFFF {
                    throw CompileError.lexError("Unicode code point out of range", line, col)
                }
            }
            guard cnt > 0 && peek() == 125 else {
                throw CompileError.lexError("Unterminated unicode escape in identifier", line, col)
            }
            advance()
            cp = v
        } else {
            cp = try readHexDigits(4, line: line, col: col)
        }
        guard let scalar = UnicodeScalar(cp) else {
            throw CompileError.lexError("Invalid surrogate code point in identifier", line, col)
        }
        return scalar
    }

    private static func canFollowWithDivision(_ tokens: [Token], upTo lastIdx: Int, isTypeScript: Bool) -> Bool {
        guard lastIdx >= 0 && lastIdx < tokens.count else { return false }
        let last = tokens[lastIdx]
        switch last.kind {
        case .identifier(let name):
            // `await /re/` and `yield /re/` start a regex literal when not a property name (after `.`)
            if !last.escaped && (name == "await" || name == "yield") {
                if lastIdx < 1 || tokens[lastIdx - 1].kind != .dot {
                    return false
                }
            }
            return true
        case .privateIdent, .number, .bigInt, .string, .regex,
             .templateNoSub, .templateTail,
             .kwTrue, .kwFalse, .kwNull, .kwUndefined, .kwThis,
             .rBracket, .plusPlus, .minusMinus:
            return true
        case .bang where isTypeScript:
            // Postfix non-null assertion `x! / 2` divides; prefix `!/re/` starts a regex literal.
            guard lastIdx > 0 && tokens[lastIdx - 1].line == last.line else { return false }
            return canFollowWithDivision(tokens, upTo: lastIdx - 1, isTypeScript: true)
        case .rBrace:
            // If matching '{' started an object literal / expression, '/' is division, not a regex
            var depth = 0
            var i = lastIdx
            while i >= 0 {
                if tokens[i].kind == .rBrace { depth += 1 }
                else if tokens[i].kind == .lBrace {
                    depth -= 1
                    if depth == 0 {
                        if i == 0 { return false }
                        switch tokens[i - 1].kind {
                        case .lParen, .lBracket, .comma, .colon, .question, .arrow,
                             .assign, .plusAssign, .minusAssign, .starAssign, .slashAssign,
                             .percentAssign, .starStarAssign, .bitAndAssign, .bitOrAssign, .bitXorAssign,
                             .shlAssign, .shrAssign, .ushrAssign, .andAndAssign, .orOrAssign, .nullishAssign,
                             .plus, .minus, .star, .slash, .percent, .starStar,
                             .eq, .neq, .strictEq, .strictNeq, .lt, .le, .gt, .ge,
                             .andAnd, .orOr, .nullish, .bitAnd, .bitOr, .bitXor, .shl, .shr, .ushr,
                             .bang, .bitNot, .ellipsis,
                             .kwReturn, .kwThrow, .kwCase, .kwTypeof, .kwVoid, .kwDelete, .kwIn, .kwInstanceof, .kwNew:
                            return true
                        case .identifier(let kw) where !tokens[i - 1].escaped && (kw == "yield" || kw == "await" || kw == "of"):
                            return true
                        default:
                            return false
                        }
                    }
                }
                i -= 1
            }
            return false
        case .rParen:
            // If matching '(' was preceded by `if`, `while`, `for`, or `with`, then `/` starts a regex
            var depth = 0
            var i = lastIdx
            while i >= 0 {
                if tokens[i].kind == .rParen { depth += 1 }
                else if tokens[i].kind == .lParen {
                    depth -= 1
                    if depth == 0 {
                        if i > 0 {
                            let before = tokens[i - 1].kind
                            if before == .kwIf || before == .kwWhile || before == .kwFor || before == .kwWith {
                                return false
                            }
                        }
                        return true
                    }
                }
                i -= 1
            }
            return true
        default:
            return false
        }
    }

    private mutating func readRegexLiteral(startLine: Int, startCol: Int) throws -> (String, String) {
        // Leading '/' already consumed
        var patBytes: [UInt8] = []
        var inCharClass = false
        var closed = false
        while let c = peek() {
            if c == 10 || c == 13 || isLineSepAt(idx) {
                throw CompileError.lexError("Unterminated regular expression literal", startLine, startCol)
            }
            if c == 92 { // '\'
                patBytes.append(advance())
                guard let esc = peek(), esc != 10 && esc != 13 && !isLineSepAt(idx) else {
                    throw CompileError.lexError("Unterminated regular expression escape", startLine, startCol)
                }
                patBytes.append(advance())
                continue
            }
            if c == 91 { // '['
                inCharClass = true
                patBytes.append(advance())
                continue
            }
            if c == 93 { // ']'
                inCharClass = false
                patBytes.append(advance())
                continue
            }
            if c == 47 && !inCharClass { // closing '/'
                advance()
                closed = true
                break
            }
            patBytes.append(advance())
        }
        guard closed else {
            throw CompileError.lexError("Unterminated regular expression literal", startLine, startCol)
        }
        var flagBytes: [UInt8] = []
        while let c = peek(), isAsciiIdentPart(c) || c == 92 {
            flagBytes.append(advance())
        }
        let pattern = String(decoding: patBytes, as: UTF8.self)
        let flags = String(decoding: flagBytes, as: UTF8.self)
        // Validate ECMAScript RegExp literal pattern and flags at parse/lex time (early SyntaxError)
        do {
            _ = try JSRegExpCompiler.compile(pattern: pattern, flags: flags)
        } catch {
            throw CompileError.lexError("\(error)", startLine, startCol)
        }
        return (pattern, flags)
    }

    private mutating func readEscapeSequence(into out: inout [UInt8], startLine: Int, startCol: Int, isTemplate: Bool, legacyStrictError: inout Bool) throws {
        // Leading '\' already consumed
        if isLineSepAt(idx) {
            idx += 3; line += 1; col = 1
            return
        }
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
        case 48: // \0
            if let next = peek(), isDigit(next) {
                if isTemplate {
                    throw CompileError.lexError("Octal escape sequences are not allowed in template strings", startLine, startCol)
                }
                legacyStrictError = true
                if next >= 48 && next <= 55 {
                    var oct = 0
                    advance()
                    oct = Int(next - 48)
                    if let d2 = peek(), d2 >= 48 && d2 <= 55 {
                        advance()
                        oct = oct * 8 + Int(d2 - 48)
                    }
                    appendCodePoint(UInt32(oct), to: &out)
                    return
                }
            }
            out.append(0)
        case 49...55: // \1..\7
            if isTemplate {
                throw CompileError.lexError("Octal escape sequences are not allowed in template strings", startLine, startCol)
            }
            legacyStrictError = true
            var oct = Int(esc - 48)
            if let d1 = peek(), d1 >= 48 && d1 <= 55 {
                advance()
                oct = oct * 8 + Int(d1 - 48)
                if oct <= 31, let d2 = peek(), d2 >= 48 && d2 <= 55 {
                    advance()
                    oct = oct * 8 + Int(d2 - 48)
                }
            }
            appendCodePoint(UInt32(oct), to: &out)
        case 56, 57: // \8, \9
            if isTemplate {
                throw CompileError.lexError("Invalid decimal escape sequence in template string", startLine, startCol)
            }
            legacyStrictError = true
            out.append(esc)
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
        default:
            out.append(esc)
        }
    }

    private mutating func readString(quote: UInt8) throws -> (String, Bool, Bool) {
        let startLine = line
        let startCol = col
        advance() // opening quote
        var out: [UInt8] = []
        var hadEscape = false
        var legacyStrict = false
        while let c = peek() {
            if c == quote {
                advance()
                return (String(decoding: out, as: UTF8.self), hadEscape, legacyStrict)
            }
            if c == 10 || c == 13 {
                throw CompileError.lexError("Unterminated string literal", startLine, startCol)
            }
            if c == 92 { // '\'
                hadEscape = true
                advance()
                try readEscapeSequence(into: &out, startLine: startLine, startCol: startCol, isTemplate: false, legacyStrictError: &legacyStrict)
            } else {
                out.append(advance())
            }
        }
        throw CompileError.lexError("Unterminated string literal", startLine, startCol)
    }

    private mutating func readTemplateLiteral(into tokens: inout [Token], startLine: Int, startCol: Int) throws {
        advance() // opening `
        var cookedBytes: [UInt8] = []
        var rawBytes: [UInt8] = []
        var cookedValid = true
        var isFirstChunk = true
        var chunkLine = startLine
        var chunkCol = startCol

        while let c = peek() {
            if c == 96 { // `
                advance()
                let cooked: String? = cookedValid ? String(decoding: cookedBytes, as: UTF8.self) : nil
                let raw = String(decoding: rawBytes, as: UTF8.self)
                let kind: TokenKind = isFirstChunk
                    ? .templateNoSub(cooked: cooked, raw: raw)
                    : .templateTail(cooked: cooked, raw: raw)
                tokens.append(Token(kind: kind, line: chunkLine, col: chunkCol))
                return
            }
            if c == 36 && peek(1) == 123 { // ${
                let cooked: String? = cookedValid ? String(decoding: cookedBytes, as: UTF8.self) : nil
                let raw = String(decoding: rawBytes, as: UTF8.self)
                let kind: TokenKind = isFirstChunk
                    ? .templateHead(cooked: cooked, raw: raw)
                    : .templateMiddle(cooked: cooked, raw: raw)
                tokens.append(Token(kind: kind, line: chunkLine, col: chunkCol))
                isFirstChunk = false
                cookedBytes.removeAll(keepingCapacity: true)
                rawBytes.removeAll(keepingCapacity: true)
                cookedValid = true

                let exprLine = line
                let exprCol = col
                advance(); advance() // ${
                let subTokens = try tokenizeBody(stopAtRBrace: true, openLine: exprLine, openCol: exprCol)
                for t in subTokens {
                    tokens.append(t)
                }
                chunkLine = line
                chunkCol = col
            } else if c == 92 { // '\'
                rawBytes.append(advance())
                guard let next = peek() else {
                    throw CompileError.lexError("Unterminated template literal", startLine, startCol)
                }
                if next == 13 { // \CR or \CRLF line continuation
                    advance()
                    if peek() == 10 { advance() }
                    rawBytes.append(10)
                } else if next == 10 { // \LF line continuation
                    advance()
                    rawBytes.append(10)
                } else if isLineSepAt(idx) {
                    rawBytes.append(bytes[idx])
                    rawBytes.append(bytes[idx + 1])
                    rawBytes.append(bytes[idx + 2])
                    idx += 3; line += 1; col = 1
                } else if cookedValid {
                    let escStartIdx = idx
                    let escStartLine = line
                    let escStartCol = col
                    do {
                        var dummyLegacy = false
                        try readEscapeSequence(into: &cookedBytes, startLine: startLine, startCol: startCol, isTemplate: true, legacyStrictError: &dummyLegacy)
                        var r = escStartIdx
                        while r < idx {
                            let rb = bytes[r]
                            if rb == 13 {
                                if r + 1 < idx && bytes[r + 1] == 10 { r += 1 }
                                rawBytes.append(10)
                            } else {
                                rawBytes.append(rb)
                            }
                            r += 1
                        }
                    } catch {
                        cookedValid = false
                        idx = escStartIdx
                        line = escStartLine
                        col = escStartCol
                        rawBytes.append(advance())
                    }
                } else {
                    rawBytes.append(advance())
                }
            } else if c == 13 { // CR or CRLF normalized to LF in templates
                advance()
                if peek() == 10 { advance() }
                if cookedValid { cookedBytes.append(10) }
                rawBytes.append(10)
            } else {
                let b = advance()
                if cookedValid { cookedBytes.append(b) }
                rawBytes.append(b)
            }
        }
        throw CompileError.lexError("Unterminated template literal", startLine, startCol)
    }

    private mutating func readIdentifier(startLine: Int, startCol: Int) throws -> (String, Bool) {
        // Fast path: pure ASCII identifier with no escapes or UTF-8 multibyte chars
        let start = idx
        if let first = peek(), isAsciiIdentStart(first) {
            advance()
            while let c = peek(), isAsciiIdentPart(c) { advance() }
            if let next = peek(), next == 92 || next >= 0x80 {
                // Continue via general path
                var out = Array(bytes[start..<idx])
                var escaped = false
                try readIdentifierTail(into: &out, escaped: &escaped, startLine: startLine, startCol: startCol)
                return (String(decoding: out, as: UTF8.self), escaped)
            }
            return (String(decoding: bytes[start..<idx], as: UTF8.self), false)
        }

        // General path: starts with `\u` escape or non-ASCII UTF-8 scalar
        var out: [UInt8] = []
        var escaped = false
        if peek() == 92 {
            let scalar = try readIdentUnicodeEscape(line: startLine, col: startCol)
            guard isUnicodeIdentStart(scalar) else {
                throw CompileError.lexError("Invalid identifier start escape", startLine, startCol)
            }
            escaped = true
            out.append(contentsOf: String(scalar).utf8)
        } else if let (scalar, len) = decodeUTF8(at: idx), isUnicodeIdentStart(scalar) {
            out.append(contentsOf: bytes[idx..<(idx + len)])
            idx += len
            col += 1
        } else {
            throw CompileError.lexError("Invalid identifier start", startLine, startCol)
        }
        try readIdentifierTail(into: &out, escaped: &escaped, startLine: startLine, startCol: startCol)
        return (String(decoding: out, as: UTF8.self), escaped)
    }

    private mutating func readIdentifierTail(into out: inout [UInt8], escaped: inout Bool, startLine: Int, startCol: Int) throws {
        while let c = peek() {
            if isAsciiIdentPart(c) {
                out.append(advance())
            } else if c == 92 {
                let scalar = try readIdentUnicodeEscape(line: startLine, col: startCol)
                guard isUnicodeIdentPart(scalar) else {
                    throw CompileError.lexError("Invalid identifier part escape", startLine, startCol)
                }
                escaped = true
                out.append(contentsOf: String(scalar).utf8)
            } else if c >= 0x80, let (scalar, len) = decodeUTF8(at: idx), isUnicodeIdentPart(scalar) {
                out.append(contentsOf: bytes[idx..<(idx + len)])
                idx += len
                col += 1
            } else {
                break
            }
        }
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
        case "debugger": return .kwDebugger
        case "with": return .kwWith
        default: return .identifier(s)
        }
    }

    @inline(__always) private func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
    @inline(__always) private func isAsciiIdentStart(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b == 36
    }
    @inline(__always) private func isAsciiIdentPart(_ b: UInt8) -> Bool {
        isAsciiIdentStart(b) || isDigit(b)
    }
}
