@_spi(ChamoisInternal) import ChamoisCore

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
    /// Deferred top-level function body skipped during `lazy: true` lexing.
    case lazyBody(fnStart: Int, fnEnd: Int, fnLine: Int, fnCol: Int, fnEndLine: Int, hasUseStrict: Bool)

    // Keywords
    case kwLet, kwConst, kwVar, kwFunction, kwReturn
    case kwIf, kwElse, kwWhile, kwDo, kwFor, kwSwitch, kwCase, kwDefault, kwBreak, kwContinue
    case kwTrue, kwFalse, kwNull, kwUndefined
    case kwNew, kwThis, kwTypeof, kwVoid, kwDelete, kwIn, kwThrow, kwTry, kwCatch, kwFinally
    case kwClass, kwExtends, kwSuper, kwInstanceof
    case kwDebugger, kwWith

    // Punctuation
    case lParen, rParen, lBrace, rBrace, lBracket, rBracket
    case comma, dot, ellipsis, semicolon, colon, question, questionDot, arrow, at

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

    /// The kind without its value.
    @inline(__always)
    var tag: TokenTag {
        switch self {
        case .number: return .number
        case .bigInt: return .bigInt
        case .string: return .string
        case .regex: return .regex
        case .identifier: return .identifier
        case .privateIdent: return .privateIdent
        case .kwLet: return .kwLet
        case .kwConst: return .kwConst
        case .kwVar: return .kwVar
        case .kwFunction: return .kwFunction
        case .kwReturn: return .kwReturn
        case .kwIf: return .kwIf
        case .kwElse: return .kwElse
        case .kwWhile: return .kwWhile
        case .kwDo: return .kwDo
        case .kwFor: return .kwFor
        case .kwSwitch: return .kwSwitch
        case .kwCase: return .kwCase
        case .kwDefault: return .kwDefault
        case .kwBreak: return .kwBreak
        case .kwContinue: return .kwContinue
        case .kwTrue: return .kwTrue
        case .kwFalse: return .kwFalse
        case .kwNull: return .kwNull
        case .kwUndefined: return .kwUndefined
        case .kwNew: return .kwNew
        case .kwThis: return .kwThis
        case .kwTypeof: return .kwTypeof
        case .kwVoid: return .kwVoid
        case .kwDelete: return .kwDelete
        case .kwIn: return .kwIn
        case .kwThrow: return .kwThrow
        case .kwTry: return .kwTry
        case .kwCatch: return .kwCatch
        case .kwFinally: return .kwFinally
        case .kwClass: return .kwClass
        case .kwExtends: return .kwExtends
        case .kwSuper: return .kwSuper
        case .kwInstanceof: return .kwInstanceof
        case .kwDebugger: return .kwDebugger
        case .kwWith: return .kwWith
        case .lParen: return .lParen
        case .rParen: return .rParen
        case .lBrace: return .lBrace
        case .rBrace: return .rBrace
        case .lBracket: return .lBracket
        case .rBracket: return .rBracket
        case .comma: return .comma
        case .dot: return .dot
        case .ellipsis: return .ellipsis
        case .semicolon: return .semicolon
        case .colon: return .colon
        case .question: return .question
        case .questionDot: return .questionDot
        case .arrow: return .arrow
        case .at: return .at
        case .plus: return .plus
        case .minus: return .minus
        case .star: return .star
        case .starStar: return .starStar
        case .slash: return .slash
        case .percent: return .percent
        case .plusPlus: return .plusPlus
        case .minusMinus: return .minusMinus
        case .assign: return .assign
        case .plusAssign: return .plusAssign
        case .minusAssign: return .minusAssign
        case .starAssign: return .starAssign
        case .starStarAssign: return .starStarAssign
        case .slashAssign: return .slashAssign
        case .percentAssign: return .percentAssign
        case .bitAndAssign: return .bitAndAssign
        case .bitOrAssign: return .bitOrAssign
        case .bitXorAssign: return .bitXorAssign
        case .shlAssign: return .shlAssign
        case .shrAssign: return .shrAssign
        case .ushrAssign: return .ushrAssign
        case .andAndAssign: return .andAndAssign
        case .orOrAssign: return .orOrAssign
        case .nullishAssign: return .nullishAssign
        case .eq: return .eq
        case .neq: return .neq
        case .strictEq: return .strictEq
        case .strictNeq: return .strictNeq
        case .lt: return .lt
        case .le: return .le
        case .gt: return .gt
        case .ge: return .ge
        case .andAnd: return .andAnd
        case .orOr: return .orOr
        case .nullish: return .nullish
        case .bang: return .bang
        case .bitNot: return .bitNot
        case .bitAnd: return .bitAnd
        case .bitOr: return .bitOr
        case .bitXor: return .bitXor
        case .shl: return .shl
        case .shr: return .shr
        case .ushr: return .ushr
        case .eof: return .eof
        case .templateNoSub: return .templateNoSub
        case .templateHead: return .templateHead
        case .templateMiddle: return .templateMiddle
        case .templateTail: return .templateTail
        case .lazyBody: return .lazyBody
        }
    }

    public static func == (lhs: TokenKind, rhs: TokenKind) -> Bool {
        let lt = lhs.tag.rawValue
        if lt != rhs.tag.rawValue { return false }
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
        case (.lazyBody(let s1, let e1, let l1, let c1, let el1, let u1), .lazyBody(let s2, let e2, let l2, let c2, let el2, let u2)):
            return s1 == s2 && e1 == e2 && l1 == l2 && c1 == c2 && el1 == el2 && u1 == u2
        default: return false
        }
    }
}

// The engine library for React Native has no reflection metadata (`-disable-reflection-metadata`), so Swift cannot make
// the text of a value from its type. Messages of the parser contain token kinds: this is the same text.
extension TokenKind: CustomStringConvertible {
    public var description: String {
        switch self {
        case .number(let value): return "number(\(value.debugDescription))"
        case .bigInt(let digits): return "bigInt(\(digits.debugDescription))"
        case .string(let value): return "string(\(value.debugDescription))"
        case .regex(let pattern, let flags): return "regex(\(pattern.debugDescription), \(flags.debugDescription))"
        case .identifier(let name): return "identifier(\(name.debugDescription))"
        case .privateIdent(let name): return "privateIdent(\(name.debugDescription))"
        case .templateNoSub(let cooked, let raw): return Self.templateText("templateNoSub", cooked, raw)
        case .templateHead(let cooked, let raw): return Self.templateText("templateHead", cooked, raw)
        case .templateMiddle(let cooked, let raw): return Self.templateText("templateMiddle", cooked, raw)
        case .templateTail(let cooked, let raw): return Self.templateText("templateTail", cooked, raw)
        case .lazyBody(let fnStart, let fnEnd, let fnLine, let fnCol, let fnEndLine, let hasUseStrict):
            return "lazyBody(fnStart: \(fnStart), fnEnd: \(fnEnd), fnLine: \(fnLine), fnCol: \(fnCol), "
                + "fnEndLine: \(fnEndLine), hasUseStrict: \(hasUseStrict))"
        case .kwLet: return "kwLet"
        case .kwConst: return "kwConst"
        case .kwVar: return "kwVar"
        case .kwFunction: return "kwFunction"
        case .kwReturn: return "kwReturn"
        case .kwIf: return "kwIf"
        case .kwElse: return "kwElse"
        case .kwWhile: return "kwWhile"
        case .kwDo: return "kwDo"
        case .kwFor: return "kwFor"
        case .kwSwitch: return "kwSwitch"
        case .kwCase: return "kwCase"
        case .kwDefault: return "kwDefault"
        case .kwBreak: return "kwBreak"
        case .kwContinue: return "kwContinue"
        case .kwTrue: return "kwTrue"
        case .kwFalse: return "kwFalse"
        case .kwNull: return "kwNull"
        case .kwUndefined: return "kwUndefined"
        case .kwNew: return "kwNew"
        case .kwThis: return "kwThis"
        case .kwTypeof: return "kwTypeof"
        case .kwVoid: return "kwVoid"
        case .kwDelete: return "kwDelete"
        case .kwIn: return "kwIn"
        case .kwThrow: return "kwThrow"
        case .kwTry: return "kwTry"
        case .kwCatch: return "kwCatch"
        case .kwFinally: return "kwFinally"
        case .kwClass: return "kwClass"
        case .kwExtends: return "kwExtends"
        case .kwSuper: return "kwSuper"
        case .kwInstanceof: return "kwInstanceof"
        case .kwDebugger: return "kwDebugger"
        case .kwWith: return "kwWith"
        case .lParen: return "lParen"
        case .rParen: return "rParen"
        case .lBrace: return "lBrace"
        case .rBrace: return "rBrace"
        case .lBracket: return "lBracket"
        case .rBracket: return "rBracket"
        case .comma: return "comma"
        case .dot: return "dot"
        case .ellipsis: return "ellipsis"
        case .semicolon: return "semicolon"
        case .colon: return "colon"
        case .question: return "question"
        case .questionDot: return "questionDot"
        case .arrow: return "arrow"
        case .at: return "at"
        case .plus: return "plus"
        case .minus: return "minus"
        case .star: return "star"
        case .starStar: return "starStar"
        case .slash: return "slash"
        case .percent: return "percent"
        case .plusPlus: return "plusPlus"
        case .minusMinus: return "minusMinus"
        case .assign: return "assign"
        case .plusAssign: return "plusAssign"
        case .minusAssign: return "minusAssign"
        case .starAssign: return "starAssign"
        case .starStarAssign: return "starStarAssign"
        case .slashAssign: return "slashAssign"
        case .percentAssign: return "percentAssign"
        case .bitAndAssign: return "bitAndAssign"
        case .bitOrAssign: return "bitOrAssign"
        case .bitXorAssign: return "bitXorAssign"
        case .shlAssign: return "shlAssign"
        case .shrAssign: return "shrAssign"
        case .ushrAssign: return "ushrAssign"
        case .andAndAssign: return "andAndAssign"
        case .orOrAssign: return "orOrAssign"
        case .nullishAssign: return "nullishAssign"
        case .eq: return "eq"
        case .neq: return "neq"
        case .strictEq: return "strictEq"
        case .strictNeq: return "strictNeq"
        case .lt: return "lt"
        case .le: return "le"
        case .gt: return "gt"
        case .ge: return "ge"
        case .andAnd: return "andAnd"
        case .orOr: return "orOr"
        case .nullish: return "nullish"
        case .bang: return "bang"
        case .bitNot: return "bitNot"
        case .bitAnd: return "bitAnd"
        case .bitOr: return "bitOr"
        case .bitXor: return "bitXor"
        case .shl: return "shl"
        case .shr: return "shr"
        case .ushr: return "ushr"
        case .eof: return "eof"
        }
    }

    private static func templateText(_ name: String, _ cooked: String?, _ raw: String) -> String {
        let cookedText = cooked.map { "Optional(\($0.debugDescription))" } ?? "nil"
        return "\(name)(cooked: \(cookedText), raw: \(raw.debugDescription))"
    }
}

/// The kind of a token as one byte. Each token keeps it next to its `TokenKind`, which has values of up to 41 bytes.
/// A comparison of a `TokenKind` with a constant is a search through all cases of the enum (about 1 KB of code for each
/// comparison in the parser), and it copies the token with its strings. A comparison of two tags is one instruction.
enum TokenTag: UInt8, Sendable {
    case number = 1
    case bigInt = 2
    case string = 3
    case regex = 4
    case identifier = 5
    case privateIdent = 6
    case kwLet = 10
    case kwConst = 11
    case kwVar = 12
    case kwFunction = 13
    case kwReturn = 14
    case kwIf = 15
    case kwElse = 16
    case kwWhile = 17
    case kwDo = 18
    case kwFor = 19
    case kwSwitch = 20
    case kwCase = 21
    case kwDefault = 22
    case kwBreak = 23
    case kwContinue = 24
    case kwTrue = 25
    case kwFalse = 26
    case kwNull = 27
    case kwUndefined = 28
    case kwNew = 29
    case kwThis = 30
    case kwTypeof = 31
    case kwVoid = 32
    case kwDelete = 33
    case kwIn = 34
    case kwThrow = 35
    case kwTry = 36
    case kwCatch = 37
    case kwFinally = 38
    case kwClass = 39
    case kwExtends = 40
    case kwSuper = 41
    case kwInstanceof = 42
    case kwDebugger = 43
    case kwWith = 44
    case lParen = 50
    case rParen = 51
    case lBrace = 52
    case rBrace = 53
    case lBracket = 54
    case rBracket = 55
    case comma = 56
    case dot = 57
    case ellipsis = 58
    case semicolon = 59
    case colon = 60
    case question = 61
    case questionDot = 62
    case arrow = 63
    case at = 64
    case plus = 70
    case minus = 71
    case star = 72
    case starStar = 73
    case slash = 74
    case percent = 75
    case plusPlus = 76
    case minusMinus = 77
    case assign = 78
    case plusAssign = 79
    case minusAssign = 80
    case starAssign = 81
    case starStarAssign = 82
    case slashAssign = 83
    case percentAssign = 84
    case bitAndAssign = 85
    case bitOrAssign = 86
    case bitXorAssign = 87
    case shlAssign = 88
    case shrAssign = 89
    case ushrAssign = 90
    case andAndAssign = 91
    case orOrAssign = 92
    case nullishAssign = 93
    case eq = 94
    case neq = 95
    case strictEq = 96
    case strictNeq = 97
    case lt = 98
    case le = 99
    case gt = 100
    case ge = 101
    case andAnd = 102
    case orOr = 103
    case nullish = 104
    case bang = 105
    case bitNot = 106
    case bitAnd = 107
    case bitOr = 108
    case bitXor = 109
    case shl = 110
    case shr = 111
    case ushr = 112
    case eof = 120
    case templateNoSub = 121
    case templateHead = 122
    case templateMiddle = 123
    case templateTail = 124
    case lazyBody = 125
}

public struct Token: Equatable, Sendable {
    public let kind: TokenKind
    /// `kind.tag`, for comparisons with constant kinds.
    let tag: TokenTag
    private let line32: Int32
    private let col32: Int32
    public let escaped: Bool
    public let legacyStrictError: Bool
    /// The position of the first byte in the source. The lexer sets it for all tokens except the
    /// parts of a template literal after the first one.
    var offset: Int32 = 0
    /// The position after the last byte. The lexer sets it for all tokens that can be the last token of a function.
    var end: Int32 = 0

    public var line: Int { Int(line32) }
    public var col: Int { Int(col32) }

    @inline(__always)
    public init(kind: TokenKind, line: Int, col: Int, escaped: Bool = false, legacyStrictError: Bool = false) {
        self.kind = kind
        self.tag = kind.tag
        self.line32 = Int32(truncatingIfNeeded: line)
        self.col32 = Int32(truncatingIfNeeded: col)
        self.escaped = escaped
        self.legacyStrictError = legacyStrictError
    }

    /// True when the token has the kind `tag`. For kinds with a value, it does not compare the value.
    @inline(__always)
    func `is`(_ tag: TokenTag) -> Bool { self.tag == tag }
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
    struct BraceFrame: Sendable {
        var isTemplate: Bool
        var depth: Int
    }

    struct Position: Sendable {
        var idx: Int
        var line: Int
        var col: Int
        var braceFrames: [BraceFrame]
    }

    let bytes: [UInt8]
    private let isTypeScript: Bool
    private let lazySkipFunctions: Bool
    /// The byte offsets of functions that `lazySkipFunctions` does not skip.
    private let eagerFunctions: Set<Int>
    private let stackGuard: StackGuard?
    private var idx: Int = 0
    private var line: Int = 1
    private var col: Int = 1
    private var braceFrames: [BraceFrame] = []

    var position: Position {
        Position(idx: idx, line: line, col: col, braceFrames: braceFrames)
    }

    var currentLine: Int { line }
    var currentCol: Int { col }
    var isAtEOF: Bool { idx >= bytes.count }

    mutating func restore(_ pos: Position) {
        idx = pos.idx
        line = pos.line
        col = pos.col
        braceFrames = pos.braceFrames
    }

    mutating func pushJSXExprFrame() {
        braceFrames.append(BraceFrame(isTemplate: false, depth: 0))
    }

    mutating func popJSXExprFrame() {
        if let last = braceFrames.last, !last.isTemplate {
            braceFrames.removeLast()
        }
    }

    @inline(__always)
    func peekByte(_ offset: Int = 0) -> UInt8? {
        peek(offset)
    }

    @inline(__always)
    @discardableResult
    mutating func consumeByte() -> UInt8 {
        advance()
    }

    mutating func skipHashbangIfNeeded() {
        if idx == 0 && peek(0) == 35 && peek(1) == 33 {
            advance(); advance()
            while !isEOF && !isLineTerminatorAt(idx) { advance() }
        }
    }

    mutating func skipJSXWhitespaceAndComments() throws {
        try skipWhitespaceAndComments()
    }

    public init(
        _ source: String,
        isTypeScript: Bool = false,
        lazySkipFunctions: Bool = false,
        initialLine: Int = 1,
        initialCol: Int = 1
    ) {
        self.init(
            source,
            isTypeScript: isTypeScript,
            lazySkipFunctions: lazySkipFunctions,
            initialLine: initialLine,
            initialCol: initialCol,
            stackGuard: nil
        )
    }

    init(
        _ source: String,
        isTypeScript: Bool = false,
        lazySkipFunctions: Bool = false,
        eagerFunctions: Set<Int> = [],
        initialLine: Int = 1,
        initialCol: Int = 1,
        stackGuard: StackGuard?
    ) {
        self.bytes = Array(source.utf8)
        self.isTypeScript = isTypeScript
        self.lazySkipFunctions = lazySkipFunctions
        self.eagerFunctions = eagerFunctions
        self.stackGuard = stackGuard
        self.line = initialLine
        self.col = initialCol
    }

    init(
        utf8Bytes: [UInt8],
        isTypeScript: Bool = false,
        lazySkipFunctions: Bool = false,
        initialLine: Int = 1,
        initialCol: Int = 1,
        stackGuard: StackGuard? = nil
    ) {
        self.bytes = utf8Bytes
        self.isTypeScript = isTypeScript
        self.lazySkipFunctions = lazySkipFunctions
        self.eagerFunctions = []
        self.stackGuard = stackGuard
        self.line = initialLine
        self.col = initialCol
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

    /// Fast byte-level scanner that skips a top-level `{ ... }` function body without allocating
    /// tokens or AST nodes. Returns `hasUseStrict` on success, or `nil` if the body is malformed
    /// (caller restores saved lexer position and falls back to eager lexing).
    private mutating func skipLazyFunctionBody() -> Bool? {
        guard idx < bytes.count, bytes[idx] == 123 /* '{' */ else { return nil }
        advance() // consume '{'
        var depth = 1
        var prevAllowsRegex = true
        var prevWasDot = false
        var prevWasCondKeyword = false
        var inPrologue = true
        var hasUseStrict = false
        var templateBraceDepths: [Int] = []
        var condParenStack: [Bool] = []

        @inline(__always)
        func skipLineSepOrAdvance() {
            if isLineSepAt(idx) {
                idx &+= 3
                line += 1
                col = 1
            } else {
                advance()
            }
        }

        func skipTemplateLiteralPart() -> Bool {
            while idx < bytes.count {
                let b = bytes[idx]
                if b == 96 /* '`' */ {
                    advance()
                    prevAllowsRegex = false
                    prevWasDot = false
                    prevWasCondKeyword = false
                    return true
                }
                if b == 92 /* '\' */ {
                    advance()
                    if idx >= bytes.count { return false }
                    skipLineSepOrAdvance()
                    continue
                }
                if b == 36 /* '$' */ && idx + 1 < bytes.count && bytes[idx + 1] == 123 /* '{' */ {
                    advance(); advance()
                    templateBraceDepths.append(depth)
                    depth += 1
                    prevAllowsRegex = true
                    prevWasDot = false
                    prevWasCondKeyword = false
                    return true
                }
                skipLineSepOrAdvance()
            }
            return false
        }

        while idx < bytes.count {
            let b = bytes[idx]

            // Whitespace & line terminators
            if b == 32 || b == 9 || b == 11 || b == 12 || b == 10 || b == 13 {
                advance()
                continue
            }
            if b == 0xC2 && idx + 1 < bytes.count && bytes[idx + 1] == 0xA0 {
                advance(); advance()
                continue
            }
            if isLineSepAt(idx) {
                idx &+= 3; line += 1; col = 1
                continue
            }

            // Comments & slash / regex
            if b == 47 /* '/' */ {
                if idx + 1 < bytes.count && bytes[idx + 1] == 47 /* '//' */ {
                    advance(); advance()
                    while idx < bytes.count && !isLineTerminatorAt(idx) { advance() }
                    continue
                }
                if idx + 1 < bytes.count && bytes[idx + 1] == 42 /* block comment */ {
                    advance(); advance()
                    var closed = false
                    while idx + 1 < bytes.count {
                        if bytes[idx] == 42 && bytes[idx + 1] == 47 {
                            advance(); advance()
                            closed = true
                            break
                        }
                        skipLineSepOrAdvance()
                    }
                    if !closed { return nil }
                    continue
                }
                inPrologue = false
                advance() // consume '/'
                if prevAllowsRegex {
                    let afterSlash = position
                    var inClass = false
                    var closed = false
                    while idx < bytes.count {
                        let rb = bytes[idx]
                        if rb == 10 || rb == 13 || isLineSepAt(idx) { break }
                        if rb == 92 /* '\' */ {
                            advance()
                            if idx >= bytes.count || isLineTerminatorAt(idx) { break }
                            advance()
                            continue
                        }
                        if rb == 91 /* '[' */ {
                            inClass = true
                            advance()
                            continue
                        }
                        if rb == 93 /* ']' */ {
                            inClass = false
                            advance()
                            continue
                        }
                        if rb == 47 /* '/' */ && !inClass {
                            advance()
                            while idx < bytes.count && isAsciiIdentPart(bytes[idx]) { advance() }
                            closed = true
                            break
                        }
                        advance()
                    }
                    if closed {
                        prevAllowsRegex = false
                        prevWasDot = false
                        prevWasCondKeyword = false
                        continue
                    }
                    // Not a valid regex literal on this line: treat as division operator.
                    restore(afterSlash)
                }
                if idx < bytes.count && bytes[idx] == 61 /* '=' */ { advance() }
                prevAllowsRegex = true
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }

            // String literals (also inspect directive prologue for "use strict")
            if b == 34 /* '"' */ || b == 39 /* '\'' */ {
                let quote = b
                let strStart = idx + 1
                var hadEscape = false
                advance()
                var closed = false
                while idx < bytes.count {
                    let sb = bytes[idx]
                    if sb == quote {
                        let strEnd = idx
                        advance()
                        closed = true
                        if inPrologue && depth == 1 && !hadEscape && (strEnd - strStart) == 10 {
                            // Compare against "use strict" (10 ASCII bytes)
                            if bytes[strStart] == 117 && bytes[strStart + 1] == 115 && bytes[strStart + 2] == 101 &&
                               bytes[strStart + 3] == 32 && bytes[strStart + 4] == 115 && bytes[strStart + 5] == 116 &&
                               bytes[strStart + 6] == 114 && bytes[strStart + 7] == 105 && bytes[strStart + 8] == 99 &&
                               bytes[strStart + 9] == 116 {
                                // Verify followed by ';', newline, or '}' (ignoring horizontal ws/comments)
                                var k = idx
                                var sawNewline = false
                                while k < bytes.count {
                                    let nb = bytes[k]
                                    if nb == 32 || nb == 9 || nb == 11 || nb == 12 { k += 1; continue }
                                    if nb == 10 || nb == 13 || isLineSepAt(k) { sawNewline = true; break }
                                    if nb == 47 && k + 1 < bytes.count && bytes[k + 1] == 47 { sawNewline = true; break }
                                    if nb == 47 && k + 1 < bytes.count && bytes[k + 1] == 42 {
                                        k += 2
                                        while k + 1 < bytes.count && !(bytes[k] == 42 && bytes[k + 1] == 47) {
                                            if bytes[k] == 10 || bytes[k] == 13 || isLineSepAt(k) { sawNewline = true }
                                            k += 1
                                        }
                                        k += 2
                                        continue
                                    }
                                    break
                                }
                                if sawNewline || k >= bytes.count || bytes[k] == 59 /* ';' */ || bytes[k] == 125 /* '}' */ {
                                    hasUseStrict = true
                                }
                            }
                        }
                        break
                    }
                    if sb == 92 /* '\' */ {
                        hadEscape = true
                        advance()
                        if idx >= bytes.count { return nil }
                        skipLineSepOrAdvance()
                        continue
                    }
                    if sb == 10 || sb == 13 { return nil }
                    advance()
                }
                if !closed { return nil }
                if inPrologue {
                    // Directive continues only if followed by ';' or newline; anything else ends prologue
                    var k = idx
                    var okDir = false
                    while k < bytes.count {
                        let nb = bytes[k]
                        if nb == 32 || nb == 9 || nb == 11 || nb == 12 { k += 1; continue }
                        if nb == 59 || nb == 10 || nb == 13 || nb == 125 || isLineSepAt(k) { okDir = true }
                        break
                    }
                    if !okDir { inPrologue = false }
                }
                prevAllowsRegex = false
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }

            // Template literals
            if b == 96 /* '`' */ {
                inPrologue = false
                advance()
                if !skipTemplateLiteralPart() { return nil }
                continue
            }

            // Braces
            if b == 123 /* '{' */ {
                inPrologue = false
                advance()
                depth += 1
                prevAllowsRegex = true
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }
            if b == 125 /* '}' */ {
                advance()
                depth -= 1
                if depth == 0 {
                    return hasUseStrict
                }
                if let tDepth = templateBraceDepths.last, depth == tDepth {
                    templateBraceDepths.removeLast()
                    if !skipTemplateLiteralPart() { return nil }
                    continue
                }
                inPrologue = false
                prevAllowsRegex = true
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }

            // Semicolon inside prologue does not end directive prologue
            if b == 59 /* ';' */ {
                advance()
                prevAllowsRegex = true
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }

            inPrologue = false

            // Identifiers & keywords
            if isAsciiIdentStart(b) || b == 92 || b >= 0x80 {
                let idStart = idx
                var isPlainAscii = true
                while idx < bytes.count {
                    let cb = bytes[idx]
                    if isAsciiIdentPart(cb) {
                        advance()
                    } else if cb == 92 {
                        isPlainAscii = false
                        advance()
                        if idx < bytes.count { advance() }
                    } else if cb >= 0x80 {
                        if isLineSepAt(idx) { break }
                        isPlainAscii = false
                        advance()
                    } else {
                        break
                    }
                }
                let idLen = idx - idStart
                var kwAllowsRegex = false
                var kwIsCond = false
                if isPlainAscii && !prevWasDot && idLen >= 2 && idLen <= 10 {
                    let b0 = bytes[idStart]
                    switch (idLen, b0) {
                    case (2, 105): // "if" or "in"
                        if bytes[idStart + 1] == 102 { kwIsCond = true }
                        else if bytes[idStart + 1] == 110 { kwAllowsRegex = true }
                    case (2, 111): // "of"
                        if bytes[idStart + 1] == 102 { kwAllowsRegex = true }
                    case (2, 100): // "do"
                        if bytes[idStart + 1] == 111 { kwAllowsRegex = true }
                    case (3, 102): // "for"
                        if bytes[idStart + 1] == 111 && bytes[idStart + 2] == 114 { kwIsCond = true }
                    case (3, 110): // "new"
                        if bytes[idStart + 1] == 101 && bytes[idStart + 2] == 119 { kwAllowsRegex = true }
                    case (4, 119): // "with"
                        if bytes[idStart + 1] == 105 && bytes[idStart + 2] == 116 && bytes[idStart + 3] == 104 { kwIsCond = true }
                    case (4, 99): // "case"
                        if bytes[idStart + 1] == 97 && bytes[idStart + 2] == 115 && bytes[idStart + 3] == 101 { kwAllowsRegex = true }
                    case (4, 101): // "else"
                        if bytes[idStart + 1] == 108 && bytes[idStart + 2] == 115 && bytes[idStart + 3] == 101 { kwAllowsRegex = true }
                    case (4, 118): // "void"
                        if bytes[idStart + 1] == 111 && bytes[idStart + 2] == 105 && bytes[idStart + 3] == 100 { kwAllowsRegex = true }
                    case (5, 119): // "while"
                        if bytes[idStart + 1] == 104 && bytes[idStart + 2] == 105 && bytes[idStart + 3] == 108 && bytes[idStart + 4] == 101 { kwIsCond = true }
                    case (5, 116): // "throw"
                        if bytes[idStart + 1] == 104 && bytes[idStart + 2] == 114 && bytes[idStart + 3] == 111 && bytes[idStart + 4] == 119 { kwAllowsRegex = true }
                    case (5, 121): // "yield"
                        if bytes[idStart + 1] == 105 && bytes[idStart + 2] == 101 && bytes[idStart + 3] == 108 && bytes[idStart + 4] == 100 { kwAllowsRegex = true }
                    case (5, 97): // "await"
                        if bytes[idStart + 1] == 119 && bytes[idStart + 2] == 97 && bytes[idStart + 3] == 105 && bytes[idStart + 4] == 116 { kwAllowsRegex = true }
                    case (6, 114): // "return"
                        if bytes[idStart + 1] == 101 && bytes[idStart + 2] == 116 && bytes[idStart + 3] == 117 && bytes[idStart + 4] == 114 && bytes[idStart + 5] == 110 { kwAllowsRegex = true }
                    case (6, 100): // "delete"
                        if bytes[idStart + 1] == 101 && bytes[idStart + 2] == 108 && bytes[idStart + 3] == 101 && bytes[idStart + 4] == 116 && bytes[idStart + 5] == 101 { kwAllowsRegex = true }
                    case (6, 116): // "typeof"
                        if bytes[idStart + 1] == 121 && bytes[idStart + 2] == 112 && bytes[idStart + 3] == 101 && bytes[idStart + 4] == 111 && bytes[idStart + 5] == 102 { kwAllowsRegex = true }
                    case (10, 105): // "instanceof"
                        if bytes[idStart + 1] == 110 && bytes[idStart + 2] == 115 && bytes[idStart + 3] == 116 && bytes[idStart + 4] == 97 && bytes[idStart + 5] == 110 && bytes[idStart + 6] == 99 && bytes[idStart + 7] == 101 && bytes[idStart + 8] == 111 && bytes[idStart + 9] == 102 { kwAllowsRegex = true }
                    default:
                        break
                    }
                }
                prevAllowsRegex = kwAllowsRegex
                prevWasDot = false
                prevWasCondKeyword = kwIsCond
                continue
            }

            // Numbers
            if isDigit(b) {
                while idx < bytes.count {
                    let nb = bytes[idx]
                    if isAsciiIdentPart(nb) || nb == 46 /* '.' */ {
                        if (nb == 101 || nb == 69) && idx + 1 < bytes.count && (bytes[idx + 1] == 43 || bytes[idx + 1] == 45) {
                            advance(); advance()
                        } else {
                            advance()
                        }
                    } else {
                        break
                    }
                }
                prevAllowsRegex = false
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }

            // Parentheses & brackets
            if b == 40 /* '(' */ {
                advance()
                condParenStack.append(prevWasCondKeyword)
                prevAllowsRegex = true
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }
            if b == 41 /* ')' */ {
                advance()
                let wasCond = condParenStack.popLast() ?? false
                prevAllowsRegex = wasCond
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }
            if b == 93 /* ']' */ {
                advance()
                prevAllowsRegex = false
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }
            if b == 46 /* '.' */ {
                advance()
                prevAllowsRegex = false
                prevWasDot = true
                prevWasCondKeyword = false
                continue
            }
            if (b == 43 || b == 45) && idx + 1 < bytes.count && bytes[idx + 1] == b {
                advance(); advance()
                prevAllowsRegex = false
                prevWasDot = false
                prevWasCondKeyword = false
                continue
            }

            // All other operators / punctuation
            advance()
            prevAllowsRegex = true
            prevWasDot = false
            prevWasCondKeyword = false
        }
        return nil
    }

    private mutating func tokenizeBody(stopAtRBrace: Bool, openLine: Int, openCol: Int) throws -> [Token] {
        if let stackGuard, stackGuard.isExhausted {
            throw CompileError.lexError(StackGuard.message, openLine, openCol)
        }
        var tokens: [Token] = []
        var braceDepth = 0
        // Lazy top-level function body skip state machine (only active when lazySkipFunctions && !stopAtRBrace):
        // 0 = idle, 1 = saw `function` at braceDepth 0, 2 = saw name after `function`,
        // 3 = inside `(...)` parameter list, 4 = right after `)` waiting for `{`.
        var fnStage: UInt8 = 0
        var fnStartIdx = 0
        var fnStartLine = 1
        var fnStartCol = 1
        var fnParamParenDepth = 0
        let allowLazy = lazySkipFunctions && !stopAtRBrace && !isTypeScript
        // The first token of the last round, and where it starts.
        var lastToken = 0
        var lastStartIdx = 0

        while true {
            if lastToken < tokens.count {
                tokens[lastToken].offset = Int32(truncatingIfNeeded: lastStartIdx)
                tokens[tokens.count - 1].end = Int32(truncatingIfNeeded: idx)
            }
            try skipWhitespaceAndComments()
            let startIdx = idx
            lastToken = tokens.count
            lastStartIdx = idx
            let startLine = line
            let startCol = col
            guard let ch = peek() else {
                if stopAtRBrace {
                    throw CompileError.lexError("Unterminated template expression", openLine, openCol)
                }
                tokens.append(Token(kind: .eof, line: startLine, col: startCol))
                return tokens
            }

            // Fast byte-skip for top-level `function [name](...) { ... }` bodies.
            if allowLazy && fnStage == 4 {
                fnStage = 0
                if ch == 123 /* '{' */ && braceDepth == 0 {
                    let savedPos = position
                    if let hasUSD = skipLazyFunctionBody() {
                        tokens.append(Token(
                            kind: .lazyBody(fnStart: fnStartIdx, fnEnd: idx, fnLine: fnStartLine, fnCol: fnStartCol, fnEndLine: line, hasUseStrict: hasUSD),
                            line: startLine,
                            col: startCol
                        ))
                        continue
                    }
                    restore(savedPos)
                }
            }

            // Numbers & BigInt literals
            if isDigit(ch) || (ch == 46 /* '.' */ && peek(1).map(isDigit) == true) {
                let (kind, legacyStrict) = try readNumberOrBigInt()
                tokens.append(Token(kind: kind, line: startLine, col: startCol, legacyStrictError: legacyStrict))
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                continue
            }

            // Strings
            if ch == 34 /* '"' */ || ch == 39 /* '\'' */ {
                let (str, hadEscape, legacyStrict) = try readString(quote: ch)
                tokens.append(Token(kind: .string(str), line: startLine, col: startCol, escaped: hadEscape, legacyStrictError: legacyStrict))
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                continue
            }

            // Template literals
            if ch == 96 /* '`' */ {
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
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
                    if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                    continue
                }
                throw CompileError.lexError("Unexpected character '#'", startLine, startCol)
            }

            // Identifiers & keywords (ASCII fast path + Unicode + `\u` escapes)
            if isAsciiIdentStart(ch) {
                let (ident, escaped) = try readIdentifier(startLine: startLine, startCol: startCol)
                let tokKind: TokenKind = escaped ? .identifier(ident) : keywordOrIdent(ident)
                if allowLazy && braceDepth == 0 {
                    if tokKind == .kwFunction {
                        let prev = tokens.last
                        let isAsyncFn = prev.map {
                            if case .identifier("async") = $0.kind, !$0.escaped, $0.line == startLine { return true }
                            return false
                        } ?? false
                        let isPropName = prev.map { $0.is(.dot) || $0.is(.questionDot) } ?? false
                        if !isAsyncFn && !isPropName && !eagerFunctions.contains(startIdx) {
                            fnStage = 1
                            fnStartIdx = startIdx
                            fnStartLine = startLine
                            fnStartCol = startCol
                        } else {
                            fnStage = 0
                        }
                    } else if fnStage == 1 {
                        if case .identifier = tokKind { fnStage = 2 }
                        else if tokKind == .kwUndefined || tokKind == .kwLet { fnStage = 2 }
                        else { fnStage = 0 }
                    } else if fnStage == 2 {
                        fnStage = 0
                    }
                }
                tokens.append(Token(kind: tokKind, line: startLine, col: startCol, escaped: escaped))
                continue
            }
            if ch == 92 /* '\' */ || (ch >= 0x80 && decodeUTF8(at: idx).map({ isUnicodeIdentStart($0.0) }) == true) {
                let (ident, escaped) = try readIdentifier(startLine: startLine, startCol: startCol)
                let tokKind: TokenKind = escaped ? .identifier(ident) : keywordOrIdent(ident)
                if allowLazy && braceDepth == 0 {
                    if fnStage == 1 {
                        if case .identifier = tokKind { fnStage = 2 }
                        else { fnStage = 0 }
                    } else if fnStage == 2 {
                        fnStage = 0
                    }
                }
                tokens.append(Token(kind: tokKind, line: startLine, col: startCol, escaped: escaped))
                continue
            }

            // Operators & punctuation
            advance()
            switch ch {
            case 40:
                if allowLazy && braceDepth == 0 {
                    if fnStage == 1 || fnStage == 2 {
                        fnStage = 3
                        fnParamParenDepth = 1
                    } else if fnStage == 3 {
                        fnParamParenDepth += 1
                    }
                }
                tokens.append(Token(kind: .lParen, line: startLine, col: startCol))
            case 41:
                if allowLazy && fnStage == 3 {
                    fnParamParenDepth -= 1
                    if fnParamParenDepth == 0 { fnStage = 4 }
                }
                tokens.append(Token(kind: .rParen, line: startLine, col: startCol))
            case 123:
                if allowLazy { fnStage = 0 }
                braceDepth += 1
                tokens.append(Token(kind: .lBrace, line: startLine, col: startCol))
            case 125:
                if stopAtRBrace && braceDepth == 0 {
                    return tokens
                }
                if braceDepth > 0 { braceDepth -= 1 }
                if allowLazy { fnStage = 0 }
                tokens.append(Token(kind: .rBrace, line: startLine, col: startCol))
            case 91:
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                tokens.append(Token(kind: .lBracket, line: startLine, col: startCol))
            case 93:
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                tokens.append(Token(kind: .rBracket, line: startLine, col: startCol))
            case 44:
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                tokens.append(Token(kind: .comma, line: startLine, col: startCol))
            case 46: // '.' or '...'
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                if peek() == 46 && peek(1) == 46 {
                    advance(); advance()
                    tokens.append(Token(kind: .ellipsis, line: startLine, col: startCol))
                } else {
                    tokens.append(Token(kind: .dot, line: startLine, col: startCol))
                }
            case 59:
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                tokens.append(Token(kind: .semicolon, line: startLine, col: startCol))
            case 58:
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                tokens.append(Token(kind: .colon, line: startLine, col: startCol))
            case 63: // '?', '??', '??=', '?.'
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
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
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                if peek() == 43 { advance(); tokens.append(Token(kind: .plusPlus, line: startLine, col: startCol)) }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .plusAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .plus, line: startLine, col: startCol)) }
            case 45: // '-'
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                if peek() == 45 { advance(); tokens.append(Token(kind: .minusMinus, line: startLine, col: startCol)) }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .minusAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .minus, line: startLine, col: startCol)) }
            case 42: // '*'
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                if peek() == 42 {
                    advance()
                    if peek() == 61 { advance(); tokens.append(Token(kind: .starStarAssign, line: startLine, col: startCol)) }
                    else { tokens.append(Token(kind: .starStar, line: startLine, col: startCol)) }
                }
                else if peek() == 61 { advance(); tokens.append(Token(kind: .starAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .star, line: startLine, col: startCol)) }
            case 47: // '/' or regex literal
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                if !Self.canFollowWithDivision(tokens, upTo: tokens.count - 1, isTypeScript: isTypeScript) {
                    let (pat, flags) = try readRegexLiteral(startLine: startLine, startCol: startCol)
                    tokens.append(Token(kind: .regex(pat, flags), line: startLine, col: startCol))
                } else if peek() == 61 {
                    advance(); tokens.append(Token(kind: .slashAssign, line: startLine, col: startCol))
                } else {
                    tokens.append(Token(kind: .slash, line: startLine, col: startCol))
                }
            case 37: // '%'
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
                if peek() == 61 { advance(); tokens.append(Token(kind: .percentAssign, line: startLine, col: startCol)) }
                else { tokens.append(Token(kind: .percent, line: startLine, col: startCol)) }
            case 61: // '='
                if fnStage == 1 || fnStage == 2 { fnStage = 0 }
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
            case 64: // '@'
                tokens.append(Token(kind: .at, line: startLine, col: startCol))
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
                    let lit = String(decoding: bytes[start..<idx], as: UTF8.self).replacingText("_", with: "")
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
                    let lit = String(decoding: bytes[start..<idx], as: UTF8.self).replacingText("_", with: "")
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
                    let lit = String(decoding: bytes[start..<idx], as: UTF8.self).replacingText("_", with: "")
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
            let lit = String(decoding: bytes[start..<idx], as: UTF8.self).replacingText("_", with: "")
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
        let s = String(decoding: bytes[start..<idx], as: UTF8.self).replacingText("_", with: "")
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
            let hex = hexText(cp, digits: 4)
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
                if lastIdx < 1 || !tokens[lastIdx - 1].is(.dot) {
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
        case .rBrace, .lazyBody:
            // If matching '{' started an object literal / expression, '/' is division, not a regex
            var depth = 0
            var i = lastIdx
            if case .lazyBody = last.kind {
                depth = 1
            }
            while i >= 0 {
                if case .lazyBody = tokens[i].kind, i == lastIdx {
                    depth = 0
                } else if tokens[i].is(.rBrace) { depth += 1 }
                else if tokens[i].is(.lBrace) {
                    depth -= 1
                }
                if depth == 0 {
                        if i == 0 { return false }
                        let prevIdx: Int
                        if tokens[i - 1].is(.rParen) {
                            // `function [name](...) { ... } / expr` divides when `function` is an expression.
                            var pDepth = 0
                            var j = i - 1
                            var matchedLParen = -1
                            while j >= 0 {
                                if tokens[j].is(.rParen) { pDepth += 1 }
                                else if tokens[j].is(.lParen) {
                                    pDepth -= 1
                                    if pDepth == 0 { matchedLParen = j; break }
                                }
                                j -= 1
                            }
                            guard matchedLParen > 0 else { return false }
                            var fnIdx = matchedLParen - 1
                            if case .identifier = tokens[fnIdx].kind { fnIdx -= 1 }
                            if fnIdx >= 0 && tokens[fnIdx].is(.star) { fnIdx -= 1 }
                            guard fnIdx >= 0 && tokens[fnIdx].is(.kwFunction) else { return false }
                            if fnIdx > 0, case .identifier("async") = tokens[fnIdx - 1].kind, !tokens[fnIdx - 1].escaped,
                               tokens[fnIdx - 1].line == tokens[fnIdx].line {
                                fnIdx -= 1
                            }
                            if fnIdx == 0 { return false }
                            prevIdx = fnIdx - 1
                        } else {
                            prevIdx = i - 1
                        }
                        switch tokens[prevIdx].kind {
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
                        case .identifier(let kw) where !tokens[prevIdx].escaped && (kw == "yield" || kw == "await" || kw == "of"):
                            return true
                        default:
                            return false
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
                if tokens[i].is(.rParen) { depth += 1 }
                else if tokens[i].is(.lParen) {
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

    // MARK: - On-Demand Pull Lexing & JSX Scanning (used only when isJSX == true)

    mutating func nextTokenWithStart(prevTokens: [Token]) throws -> (Token, Position) {
        try skipWhitespaceAndComments()
        let startPos = position
        let startLine = line
        let startCol = col
        guard let ch = peek() else {
            return (Token(kind: .eof, line: startLine, col: startCol), startPos)
        }

        // Numbers & BigInt literals
        if isDigit(ch) || (ch == 46 /* '.' */ && peek(1).map(isDigit) == true) {
            let (kind, legacyStrict) = try readNumberOrBigInt()
            return (Token(kind: kind, line: startLine, col: startCol, legacyStrictError: legacyStrict), startPos)
        }

        // Strings
        if ch == 34 /* '"' */ || ch == 39 /* '\'' */ {
            let (str, hadEscape, legacyStrict) = try readString(quote: ch)
            return (Token(kind: .string(str), line: startLine, col: startCol, escaped: hadEscape, legacyStrictError: legacyStrict), startPos)
        }

        // Template literal head or no-sub chunk (lazy so nested `${<jsx/>}` works seamlessly)
        if ch == 96 /* '`' */ {
            advance() // opening `
            let tok = try readTemplateChunk(isFirst: true, startLine: startLine, startCol: startCol)
            return (tok, startPos)
        }

        // Private identifier `#name`
        if ch == 35 /* '#' */ {
            advance()
            guard let next = peek() else {
                throw CompileError.lexError("Unexpected character '#'", startLine, startCol)
            }
            if isAsciiIdentStart(next) || next == 92 || (next >= 0x80 && decodeUTF8(at: idx).map({ isUnicodeIdentStart($0.0) }) == true) {
                let (ident, escaped) = try readIdentifier(startLine: startLine, startCol: startCol)
                return (Token(kind: .privateIdent("#" + ident), line: startLine, col: startCol, escaped: escaped), startPos)
            }
            throw CompileError.lexError("Unexpected character '#'", startLine, startCol)
        }

        // Identifiers & keywords
        if isAsciiIdentStart(ch) || ch == 92 || (ch >= 0x80 && decodeUTF8(at: idx).map({ isUnicodeIdentStart($0.0) }) == true) {
            let (ident, escaped) = try readIdentifier(startLine: startLine, startCol: startCol)
            if escaped {
                return (Token(kind: .identifier(ident), line: startLine, col: startCol, escaped: true), startPos)
            }
            return (Token(kind: keywordOrIdent(ident), line: startLine, col: startCol), startPos)
        }

        // Operators & punctuation
        advance()
        switch ch {
        case 40: return (Token(kind: .lParen, line: startLine, col: startCol), startPos)
        case 41: return (Token(kind: .rParen, line: startLine, col: startCol), startPos)
        case 123:
            if !braceFrames.isEmpty {
                braceFrames[braceFrames.count - 1].depth += 1
            }
            return (Token(kind: .lBrace, line: startLine, col: startCol), startPos)
        case 125:
            if !braceFrames.isEmpty {
                let lastIdx = braceFrames.count - 1
                if braceFrames[lastIdx].depth > 0 {
                    braceFrames[lastIdx].depth -= 1
                    return (Token(kind: .rBrace, line: startLine, col: startCol), startPos)
                }
                if braceFrames[lastIdx].isTemplate {
                    braceFrames.removeLast()
                    let tok = try readTemplateChunk(isFirst: false, startLine: startLine, startCol: startCol)
                    return (tok, startPos)
                }
                // Closing brace of a JSX expression container `{ ... }`: JSXParser consumes and pops frame.
                return (Token(kind: .rBrace, line: startLine, col: startCol), startPos)
            }
            return (Token(kind: .rBrace, line: startLine, col: startCol), startPos)
        case 91: return (Token(kind: .lBracket, line: startLine, col: startCol), startPos)
        case 93: return (Token(kind: .rBracket, line: startLine, col: startCol), startPos)
        case 44: return (Token(kind: .comma, line: startLine, col: startCol), startPos)
        case 46:
            if peek() == 46 && peek(1) == 46 {
                advance(); advance()
                return (Token(kind: .ellipsis, line: startLine, col: startCol), startPos)
            }
            return (Token(kind: .dot, line: startLine, col: startCol), startPos)
        case 59: return (Token(kind: .semicolon, line: startLine, col: startCol), startPos)
        case 58: return (Token(kind: .colon, line: startLine, col: startCol), startPos)
        case 63:
            if peek() == 63 {
                advance()
                if peek() == 61 { advance(); return (Token(kind: .nullishAssign, line: startLine, col: startCol), startPos) }
                return (Token(kind: .nullish, line: startLine, col: startCol), startPos)
            } else if peek() == 46 && !(peek(1).map(isDigit) ?? false) {
                advance()
                return (Token(kind: .questionDot, line: startLine, col: startCol), startPos)
            }
            return (Token(kind: .question, line: startLine, col: startCol), startPos)
        case 43:
            if peek() == 43 { advance(); return (Token(kind: .plusPlus, line: startLine, col: startCol), startPos) }
            if peek() == 61 { advance(); return (Token(kind: .plusAssign, line: startLine, col: startCol), startPos) }
            return (Token(kind: .plus, line: startLine, col: startCol), startPos)
        case 45:
            if peek() == 45 { advance(); return (Token(kind: .minusMinus, line: startLine, col: startCol), startPos) }
            if peek() == 61 { advance(); return (Token(kind: .minusAssign, line: startLine, col: startCol), startPos) }
            return (Token(kind: .minus, line: startLine, col: startCol), startPos)
        case 42:
            if peek() == 42 {
                advance()
                if peek() == 61 { advance(); return (Token(kind: .starStarAssign, line: startLine, col: startCol), startPos) }
                return (Token(kind: .starStar, line: startLine, col: startCol), startPos)
            }
            if peek() == 61 { advance(); return (Token(kind: .starAssign, line: startLine, col: startCol), startPos) }
            return (Token(kind: .star, line: startLine, col: startCol), startPos)
        case 47:
            if !Self.canFollowWithDivision(prevTokens, upTo: prevTokens.count - 1, isTypeScript: isTypeScript) {
                let (pat, flags) = try readRegexLiteral(startLine: startLine, startCol: startCol)
                return (Token(kind: .regex(pat, flags), line: startLine, col: startCol), startPos)
            }
            if peek() == 61 { advance(); return (Token(kind: .slashAssign, line: startLine, col: startCol), startPos) }
            return (Token(kind: .slash, line: startLine, col: startCol), startPos)
        case 37:
            if peek() == 61 { advance(); return (Token(kind: .percentAssign, line: startLine, col: startCol), startPos) }
            return (Token(kind: .percent, line: startLine, col: startCol), startPos)
        case 61:
            if peek() == 62 { advance(); return (Token(kind: .arrow, line: startLine, col: startCol), startPos) }
            if peek() == 61 {
                advance()
                if peek() == 61 { advance(); return (Token(kind: .strictEq, line: startLine, col: startCol), startPos) }
                return (Token(kind: .eq, line: startLine, col: startCol), startPos)
            }
            return (Token(kind: .assign, line: startLine, col: startCol), startPos)
        case 33:
            if peek() == 61 {
                advance()
                if peek() == 61 { advance(); return (Token(kind: .strictNeq, line: startLine, col: startCol), startPos) }
                return (Token(kind: .neq, line: startLine, col: startCol), startPos)
            }
            return (Token(kind: .bang, line: startLine, col: startCol), startPos)
        case 126:
            return (Token(kind: .bitNot, line: startLine, col: startCol), startPos)
        case 60:
            if peek() == 60 {
                advance()
                if peek() == 61 { advance(); return (Token(kind: .shlAssign, line: startLine, col: startCol), startPos) }
                return (Token(kind: .shl, line: startLine, col: startCol), startPos)
            }
            if peek() == 61 { advance(); return (Token(kind: .le, line: startLine, col: startCol), startPos) }
            return (Token(kind: .lt, line: startLine, col: startCol), startPos)
        case 62:
            if peek() == 62 {
                advance()
                if peek() == 62 {
                    advance()
                    if peek() == 61 { advance(); return (Token(kind: .ushrAssign, line: startLine, col: startCol), startPos) }
                    return (Token(kind: .ushr, line: startLine, col: startCol), startPos)
                }
                if peek() == 61 { advance(); return (Token(kind: .shrAssign, line: startLine, col: startCol), startPos) }
                return (Token(kind: .shr, line: startLine, col: startCol), startPos)
            }
            if peek() == 61 { advance(); return (Token(kind: .ge, line: startLine, col: startCol), startPos) }
            return (Token(kind: .gt, line: startLine, col: startCol), startPos)
        case 38:
            if peek() == 38 {
                advance()
                if peek() == 61 { advance(); return (Token(kind: .andAndAssign, line: startLine, col: startCol), startPos) }
                return (Token(kind: .andAnd, line: startLine, col: startCol), startPos)
            }
            if peek() == 61 { advance(); return (Token(kind: .bitAndAssign, line: startLine, col: startCol), startPos) }
            return (Token(kind: .bitAnd, line: startLine, col: startCol), startPos)
        case 124:
            if peek() == 124 {
                advance()
                if peek() == 61 { advance(); return (Token(kind: .orOrAssign, line: startLine, col: startCol), startPos) }
                return (Token(kind: .orOr, line: startLine, col: startCol), startPos)
            }
            if peek() == 61 { advance(); return (Token(kind: .bitOrAssign, line: startLine, col: startCol), startPos) }
            return (Token(kind: .bitOr, line: startLine, col: startCol), startPos)
        case 94:
            if peek() == 61 { advance(); return (Token(kind: .bitXorAssign, line: startLine, col: startCol), startPos) }
            return (Token(kind: .bitXor, line: startLine, col: startCol), startPos)
        case 64: // '@'
            return (Token(kind: .at, line: startLine, col: startCol), startPos)
        default:
            throw CompileError.lexError("Unexpected character '\(UnicodeScalar(ch))'", startLine, startCol)
        }
    }

    private mutating func readTemplateChunk(isFirst: Bool, startLine: Int, startCol: Int) throws -> Token {
        var cookedBytes: [UInt8] = []
        var rawBytes: [UInt8] = []
        var cookedValid = true

        while let c = peek() {
            if c == 96 { // `
                advance()
                let cooked: String? = cookedValid ? String(decoding: cookedBytes, as: UTF8.self) : nil
                let raw = String(decoding: rawBytes, as: UTF8.self)
                let kind: TokenKind = isFirst
                    ? .templateNoSub(cooked: cooked, raw: raw)
                    : .templateTail(cooked: cooked, raw: raw)
                return Token(kind: kind, line: startLine, col: startCol)
            }
            if c == 36 && peek(1) == 123 { // ${
                let cooked: String? = cookedValid ? String(decoding: cookedBytes, as: UTF8.self) : nil
                let raw = String(decoding: rawBytes, as: UTF8.self)
                let kind: TokenKind = isFirst
                    ? .templateHead(cooked: cooked, raw: raw)
                    : .templateMiddle(cooked: cooked, raw: raw)
                advance(); advance() // ${
                braceFrames.append(BraceFrame(isTemplate: true, depth: 0))
                return Token(kind: kind, line: startLine, col: startCol)
            }
            if c == 92 { // '\'
                rawBytes.append(advance())
                guard let next = peek() else {
                    throw CompileError.lexError("Unterminated template literal", startLine, startCol)
                }
                if next == 13 {
                    advance()
                    if peek() == 10 { advance() }
                    rawBytes.append(10)
                } else if next == 10 {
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
            } else if c == 13 {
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

    func canStartJSXIdentifier() -> Bool {
        guard let b = peek() else { return false }
        if isAsciiIdentStart(b) { return true }
        if b >= 0x80, let (scalar, _) = decodeUTF8(at: idx) {
            return isUnicodeIdentStart(scalar)
        }
        return false
    }

    /// Read a JSXIdentifier (JS identifier start, then JS identifier part or `-`).
    mutating func readJSXIdentifier() throws -> String {
        let startLine = line
        let startCol = col
        guard let first = peek() else {
            throw CompileError.parseError("Expected JSX identifier, got EOF", startLine, startCol)
        }
        let start = idx
        if isAsciiIdentStart(first) {
            advance()
        } else if first >= 0x80, let (scalar, len) = decodeUTF8(at: idx), isUnicodeIdentStart(scalar) {
            idx += len
            col += 1
        } else {
            throw CompileError.parseError("Expected JSX identifier", startLine, startCol)
        }
        while let b = peek() {
            if isAsciiIdentPart(b) || b == 45 /* '-' */ {
                advance()
            } else if b >= 0x80, let (scalar, len) = decodeUTF8(at: idx), isUnicodeIdentPart(scalar) {
                idx += len
                col += 1
            } else {
                break
            }
        }
        return String(decoding: bytes[start..<idx], as: UTF8.self)
    }

    /// Read a JSX attribute string literal (`"..."` or `'...'`): no JS backslash escapes, allows newlines, decodes HTML entities.
    mutating func readJSXString(quote: UInt8) throws -> String {
        let startLine = line
        let startCol = col
        advance() // opening quote
        let start = idx
        while let c = peek() {
            if c == quote {
                let raw = String(decoding: bytes[start..<idx], as: UTF8.self)
                advance() // closing quote
                return Self.decodeJSXEntities(raw)
            }
            if isLineSepAt(idx) {
                idx += 3; line += 1; col = 1
            } else {
                advance()
            }
        }
        throw CompileError.lexError("Unterminated JSX string literal", startLine, startCol)
    }

    /// Read raw JSXText characters until `<`, `{`, `>`, `}`, or EOF, returning the raw uncleaned string.
    mutating func readJSXTextRaw() throws -> String {
        let start = idx
        while let c = peek() {
            if c == 60 /* '<' */ || c == 123 /* '{' */ {
                break
            }
            if c == 62 /* '>' */ {
                throw CompileError.parseError("Unexpected token '>'. Did you mean '&gt;' or `{'>'}`?", line, col)
            }
            if c == 125 /* '}' */ {
                throw CompileError.parseError("Unexpected token '}'. Did you mean '&#125;' or `{'}'}`?", line, col)
            }
            if isLineSepAt(idx) {
                idx += 3; line += 1; col = 1
            } else {
                advance()
            }
        }
        return String(decoding: bytes[start..<idx], as: UTF8.self)
    }

    /// Clean JSX text whitespace per the JSX / Babel / TypeScript specification, then decode HTML entities.
    static func cleanJSXText(_ raw: String) -> String? {
        if raw.isEmpty { return nil }
        let hasNewline = raw.unicodeScalars.contains {
            $0 == "\n" || $0 == "\r" || $0.value == 0x2028 || $0.value == 0x2029
        }
        if !hasNewline {
            return decodeJSXEntities(raw)
        }
        // Split on CRLF, LF, CR, U+2028, U+2029
        var lines: [String] = []
        var cur = ""
        let scalars = Array(raw.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\r" {
                lines.append(cur)
                cur = ""
                if i + 1 < scalars.count && scalars[i + 1] == "\n" { i += 1 }
            } else if s == "\n" || s.value == 0x2028 || s.value == 0x2029 {
                lines.append(cur)
                cur = ""
            } else {
                cur.unicodeScalars.append(s)
            }
            i += 1
        }
        lines.append(cur)

        var lastNonEmpty = -1
        for idx in 0..<lines.count {
            if lines[idx].unicodeScalars.contains(where: { $0 != " " && $0 != "\t" }) {
                lastNonEmpty = idx
            }
        }
        if lastNonEmpty < 0 { return nil }

        var out = ""
        for idx in 0..<lines.count {
            var line = lines[idx]
            let isFirst = idx == 0
            let isLast = idx == lines.count - 1
            let isLastNonEmpty = idx == lastNonEmpty

            // Replace tabs with spaces per JSX spec (Babel/TS normalize tabs on multiline JSX text)
            if line.contains("\t") {
                line = line.replacingText("\t", with: " ")
            }
            if !isFirst {
                while line.first == " " { line.removeFirst() }
            }
            if !isLast {
                while line.last == " " { line.removeLast() }
            }
            if !line.isEmpty {
                if !isLastNonEmpty {
                    line.append(" ")
                }
                out.append(line)
            }
        }
        if out.isEmpty { return nil }
        return decodeJSXEntities(out)
    }

    static func decodeJSXEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        out.reserveCapacity(s.count)
        let bytes = Array(s.utf8)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 38 /* '&' */ {
                var j = i + 1
                while j < bytes.count && j - i <= 32 && bytes[j] != 59 /* ';' */ && bytes[j] != 38 && bytes[j] != 32 && bytes[j] != 10 {
                    j += 1
                }
                if j < bytes.count && bytes[j] == 59 && j > i + 1 {
                    let entity = String(decoding: bytes[(i + 1)..<j], as: UTF8.self)
                    if let decoded = decodeSingleHTMLEntity(entity) {
                        out.append(decoded)
                        i = j + 1
                        continue
                    }
                }
            }
            // Copy one UTF-8 scalar cleanly
            let b0 = bytes[i]
            let charLen: Int
            if b0 < 0x80 { charLen = 1 }
            else if (b0 & 0xE0) == 0xC0 { charLen = 2 }
            else if (b0 & 0xF0) == 0xE0 { charLen = 3 }
            else if (b0 & 0xF8) == 0xF0 { charLen = 4 }
            else { charLen = 1 }
            let end = min(i + charLen, bytes.count)
            out.append(String(decoding: bytes[i..<end], as: UTF8.self))
            i = end
        }
        return out
    }

    private static func decodeSingleHTMLEntity(_ entity: String) -> String? {
        if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
            let hex = entity.dropFirst(2)
            if !hex.isEmpty, let cp = UInt32(hex, radix: 16), let scalar = UnicodeScalar(cp) {
                return String(scalar)
            }
            return nil
        }
        if entity.hasPrefix("#") {
            let dec = entity.dropFirst(1)
            if !dec.isEmpty, let cp = UInt32(dec, radix: 10), let scalar = UnicodeScalar(cp) {
                return String(scalar)
            }
            return nil
        }
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return "\u{00A0}"
        case "copy": return "\u{00A9}"
        case "reg": return "\u{00AE}"
        case "trade": return "\u{2122}"
        case "mdash": return "\u{2014}"
        case "ndash": return "\u{2013}"
        case "hellip": return "\u{2026}"
        case "lsquo": return "\u{2018}"
        case "rsquo": return "\u{2019}"
        case "ldquo": return "\u{201C}"
        case "rdquo": return "\u{201D}"
        case "bull": return "\u{2022}"
        case "middot": return "\u{00B7}"
        case "times": return "\u{00D7}"
        case "divide": return "\u{00F7}"
        case "plusmn": return "\u{00B1}"
        case "deg": return "\u{00B0}"
        case "laquo": return "\u{00AB}"
        case "raquo": return "\u{00BB}"
        case "larr": return "\u{2190}"
        case "uarr": return "\u{2191}"
        case "rarr": return "\u{2192}"
        case "darr": return "\u{2193}"
        case "harr": return "\u{2194}"
        case "euro": return "\u{20AC}"
        case "pound": return "\u{00A3}"
        case "yen": return "\u{00A5}"
        case "cent": return "\u{00A2}"
        case "sect": return "\u{00A7}"
        case "para": return "\u{00B6}"
        case "check": return "\u{2713}"
        case "cross": return "\u{2717}"
        case "hearts": return "\u{2665}"
        case "spades": return "\u{2660}"
        case "clubs": return "\u{2663}"
        case "diams": return "\u{2666}"
        case "zwj": return "\u{200D}"
        case "zwnj": return "\u{200C}"
        case "shy": return "\u{00AD}"
        case "ensp": return "\u{2002}"
        case "emsp": return "\u{2003}"
        case "thinsp": return "\u{2009}"
        default: return nil
        }
    }
}
