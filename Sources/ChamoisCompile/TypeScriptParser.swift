import ChamoisCore
import Foundation

/// Source language mode accepted by `JSCompiler` and `JSVM`.
public enum SourceLanguage: Equatable, Sendable {
    case javaScript
    case typeScript
    case jsx
    case tsx

    /// True for `.typeScript` and `.tsx`.
    public var isTypeScript: Bool {
        self == .typeScript || self == .tsx
    }

    /// True for `.jsx` and `.tsx`.
    public var isJSX: Bool {
        self == .jsx || self == .tsx
    }

    /// Infer source language from a file path extension
    /// (`.tsx` -> `.tsx`, `.jsx` -> `.jsx`, `.ts`/`.mts`/`.cts` -> `.typeScript`, else `.javaScript`).
    public static func infer(fromPath path: String) -> SourceLanguage {
        let lower = path.lowercased()
        if lower.hasSuffix(".tsx") { return .tsx }
        if lower.hasSuffix(".jsx") { return .jsx }
        if lower.hasSuffix(".ts") || lower.hasSuffix(".mts") || lower.hasSuffix(".cts") {
            return .typeScript
        }
        return .javaScript
    }
}

extension Parser {
    struct TSBacktrackState {
        let pos: Int
        let editMark: Int
    }

    @inline(__always)
    mutating func tsSave() -> TSBacktrackState {
        tsBacktrackDepth += 1
        return TSBacktrackState(pos: pos, editMark: tsTokenEdits.count)
    }

    mutating func tsRestore(_ state: TSBacktrackState) {
        pos = state.pos
        while tsTokenEdits.count > state.editMark {
            let edit = tsTokenEdits.removeLast()
            setToken(at: edit.index, edit.original, startPos: edit.originalStart)
        }
        tsBacktrackDepth -= 1
        if tsBacktrackDepth == 0 {
            tsTokenEdits.removeAll(keepingCapacity: true)
        }
    }

    @inline(__always)
    mutating func tsCommit(_ state: TSBacktrackState) {
        tsBacktrackDepth -= 1
        if tsBacktrackDepth == 0 {
            tsTokenEdits.removeAll(keepingCapacity: true)
        }
    }

    @inline(__always)
    private mutating func tsReplaceCurrentToken(_ newKind: TokenKind) {
        let old = tokenAt(pos)
        let oldStart: Lexer.Position? = jsxStream.map { s in
            s.ensure(through: pos)
            return s.spans[pos].start
        }
        if tsBacktrackDepth > 0 {
            tsTokenEdits.append((pos, old, oldStart))
        }
        var nextStart = oldStart
        if nextStart != nil {
            nextStart!.idx += 1
            nextStart!.col += 1
        }
        setToken(
            at: pos,
            Token(
                kind: newKind,
                line: old.line,
                col: old.col + 1,
                escaped: false,
                legacyStrictError: false
            ),
            startPos: nextStart
        )
    }

    @inline(__always)
    func tsIsClosingAngle() -> Bool {
        switch current.kind {
        case .gt, .shr, .ushr, .ge, .shrAssign, .ushrAssign:
            return true
        default:
            return false
        }
    }

    /// Consume a single `>` closing a generic type parameter or argument list,
    /// splitting compound shift/comparison tokens (`>>`, `>>>`, `>=`, `>>=`, `>>>=`).
    mutating func tsMatchClosingAngle() -> Bool {
        switch current.kind {
        case .gt:
            advance()
            return true
        case .shr:
            tsReplaceCurrentToken(.gt)
            return true
        case .ushr:
            tsReplaceCurrentToken(.shr)
            return true
        case .ge:
            tsReplaceCurrentToken(.assign)
            return true
        case .shrAssign:
            tsReplaceCurrentToken(.ge)
            return true
        case .ushrAssign:
            tsReplaceCurrentToken(.shrAssign)
            return true
        default:
            return false
        }
    }

    mutating func tsExpectClosingAngle() throws {
        if !tsMatchClosingAngle() {
            throw CompileError.parseError("Expected '>' to close TypeScript type list, got \(current.kind)", current.line, current.col)
        }
    }

    // MARK: - TypeScript Type Skipping & Hint Capture

    private static func mapSimpleTSTypeToken(_ tok: Token) -> TypeHint {
        guard !tok.escaped, case .identifier(let name) = tok.kind else { return .any }
        switch name {
        case "number": return .number
        case "boolean": return .boolean
        case "string": return .string
        case "Uint8Array": return .uint8Array
        case "Int8Array": return .int8Array
        case "Uint8ClampedArray": return .uint8ClampedArray
        case "Int16Array": return .int16Array
        case "Uint16Array": return .uint16Array
        case "Int32Array": return .int32Array
        case "Uint32Array": return .uint32Array
        case "Float32Array": return .float32Array
        case "Float64Array": return .float64Array
        default: return .any
        }
    }

    /// Skip an optional `: Type` annotation and return its simple `TypeHint` (or `.any` for compound/other types).
    mutating func parseOptionalTSTypeAnnotationHint() throws -> TypeHint {
        guard isTypeScript, match(.colon) else { return .any }
        let startPos = pos
        let firstTok = current
        try skipTSType(allowFunctionType: true, allowConditional: true)
        return (pos == startPos + 1) ? Self.mapSimpleTSTypeToken(firstTok) : .any
    }

    /// Skip a return type annotation after `:` and return its simple `TypeHint` (or `.any` for compound/predicate/other types).
    mutating func parseTSReturnTypeHint(allowFunctionType: Bool = true) throws -> TypeHint {
        let startPos = pos
        let firstTok = current
        try skipTSReturnType(allowFunctionType: allowFunctionType)
        return (pos == startPos + 1) ? Self.mapSimpleTSTypeToken(firstTok) : .any
    }

    /// Skip an optional `: Type` annotation.
    mutating func skipOptionalTSTypeAnnotation() throws {
        guard isTypeScript, match(.colon) else { return }
        try skipTSType(allowFunctionType: true, allowConditional: true)
    }

    /// Skip a return type annotation after `:` (supports type predicates `x is T` and `asserts x is T`).
    mutating func skipTSReturnType(allowFunctionType: Bool = true) throws {
        try checkStack()
        // `asserts this [is Type]` or `asserts ident [is Type]`
        if case .identifier("asserts") = current.kind, !current.escaped {
            let nxt = peek(1)
            let isPredTarget: Bool = {
                if nxt.kind == .kwThis { return true }
                if case .identifier = nxt.kind { return true }
                return false
            }()
            if nxt.line == current.line && isPredTarget {
                advance() // asserts
                advance() // target
                if case .identifier("is") = current.kind, !current.escaped, current.line == previous.line {
                    advance() // is
                    try skipTSType(allowFunctionType: allowFunctionType, allowConditional: true)
                }
                return
            }
        }
        // `this is Type` or `ident is Type`
        let canBePredTarget: Bool = {
            if current.kind == .kwThis { return true }
            if case .identifier = current.kind { return true }
            return false
        }()
        if canBePredTarget,
           case .identifier("is") = peek(1).kind, !peek(1).escaped,
           peek(1).line == current.line {
            advance() // target
            advance() // is
            try skipTSType(allowFunctionType: allowFunctionType, allowConditional: true)
            return
        }
        try skipTSType(allowFunctionType: allowFunctionType, allowConditional: true)
    }

    /// Skip a TypeScript type expression.
    mutating func skipTSType(allowFunctionType: Bool = true, allowConditional: Bool = true) throws {
        try checkStack()
        if allowFunctionType && tsIsFunctionOrConstructorTypeStart() {
            try skipTSFunctionOrConstructorType(allowConditional: allowConditional)
            return
        }
        try skipTSUnionOrIntersectionType(allowFunctionType: allowFunctionType)
        if allowConditional && current.kind == .kwExtends && current.line == previous.line {
            advance() // extends
            try skipTSType(allowFunctionType: allowFunctionType, allowConditional: false)
            try expect(.question, "'?' in conditional type")
            try skipTSType(allowFunctionType: allowFunctionType, allowConditional: true)
            try expect(.colon, "':' in conditional type")
            try skipTSType(allowFunctionType: allowFunctionType, allowConditional: true)
        }
    }

    private func tsIsFunctionOrConstructorTypeStart() -> Bool {
        if current.kind == .kwNew {
            let nxt = peek(1).kind
            return nxt == .lParen || nxt == .lt
        }
        if case .identifier("abstract") = current.kind, !current.escaped,
           peek(1).kind == .kwNew && peek(1).line == current.line {
            let nxt = peek(2).kind
            return nxt == .lParen || nxt == .lt
        }
        if current.kind == .lt {
            return true
        }
        if current.kind == .lParen {
            // Check if matching ')' is immediately followed by '=>'
            var depth = 0
            var scan = pos
            while true {
                let k = tokenAt(scan).kind
                if k == .lParen { depth += 1 }
                else if k == .rParen {
                    depth -= 1
                    if depth == 0 {
                        return tokenAt(scan + 1).kind == .arrow
                    }
                } else if k == .eof {
                    return false
                }
                scan += 1
            }
        }
        return false
    }

    private mutating func skipTSFunctionOrConstructorType(allowConditional: Bool) throws {
        if case .identifier("abstract") = current.kind, !current.escaped, peek(1).kind == .kwNew {
            advance() // abstract
            advance() // new
        } else if match(.kwNew) {
            // constructor type
        }
        if current.kind == .lt {
            try skipTSTypeParameters()
        }
        try skipTSBalancedParens()
        try expect(.arrow, "'=>' in function type")
        try skipTSReturnType(allowFunctionType: true)
        _ = allowConditional
    }

    private mutating func skipTSUnionOrIntersectionType(allowFunctionType: Bool) throws {
        // Leading `|` or `&` is valid in TypeScript union/intersection types
        while current.kind == .bitOr || current.kind == .bitAnd {
            advance()
        }
        try skipTSTypeOperatorOrPostfix(allowFunctionType: allowFunctionType)
        while current.kind == .bitOr || current.kind == .bitAnd {
            advance()
            if allowFunctionType && tsIsFunctionOrConstructorTypeStart() {
                try skipTSFunctionOrConstructorType(allowConditional: false)
            } else {
                try skipTSTypeOperatorOrPostfix(allowFunctionType: allowFunctionType)
            }
        }
    }

    private mutating func skipTSTypeOperatorOrPostfix(allowFunctionType: Bool) throws {
        try checkStack()
        // Prefix type operators: `keyof T`, `readonly T`, `unique symbol`, `infer U [extends V]`
        if case .identifier(let kw) = current.kind, !current.escaped {
            if kw == "keyof" || kw == "readonly" || kw == "unique" {
                let nxt = peek(1).kind
                if nxt != .dot && nxt != .lt && nxt != .bitOr && nxt != .bitAnd &&
                   nxt != .comma && nxt != .semicolon && nxt != .rParen && nxt != .rBrace && nxt != .rBracket &&
                   nxt != .assign && nxt != .arrow && nxt != .question && nxt != .colon && !tsIsClosingAngle() {
                    advance()
                    try skipTSTypeOperatorOrPostfix(allowFunctionType: allowFunctionType)
                    return
                }
            } else if kw == "infer" {
                advance()
                _ = try parseTSIdentOrKeywordName()
                if match(.kwExtends) {
                    try skipTSType(allowFunctionType: allowFunctionType, allowConditional: false)
                }
                return
            }
        }
        try skipTSPrimaryType()
        // Postfix array `T[]` and indexed access `T[K]`
        while current.kind == .lBracket {
            advance()
            if !match(.rBracket) {
                try skipTSType(allowFunctionType: true, allowConditional: true)
                try expect(.rBracket, "']' in indexed access type")
            }
        }
    }

    private mutating func skipTSPrimaryType() throws {
        try checkStack()
        switch current.kind {
        case .lParen:
            advance()
            try skipTSType(allowFunctionType: true, allowConditional: true)
            try expect(.rParen, "')' in parenthesized type")
        case .lBrace:
            try skipTSBalancedBraces()
        case .lBracket:
            // Tuple type: `[number, string?, ...boolean[], label?: number]`
            advance()
            while current.kind != .rBracket && current.kind != .eof {
                _ = match(.ellipsis)
                // Optional named tuple element `label?: Type` or `label: Type`
                if tsIsNamedTupleLabel() {
                    advance() // label
                    _ = match(.question)
                    try expect(.colon, "':'")
                }
                try skipTSType(allowFunctionType: true, allowConditional: true)
                _ = match(.question)
                if !match(.comma) { break }
            }
            try expect(.rBracket, "']' in tuple type")
        case .kwTypeof:
            advance()
            if case .identifier("import") = current.kind, !current.escaped, peek(1).kind == .lParen {
                try skipTSImportType()
            } else {
                try skipTSQualifiedEntityName()
                if current.kind == .lt {
                    try skipTSTypeArguments()
                }
            }
        case .identifier("import") where !current.escaped && peek(1).kind == .lParen:
            try skipTSImportType()
        case .string, .number, .bigInt, .kwTrue, .kwFalse, .kwNull, .kwUndefined, .kwVoid, .kwThis, .templateNoSub:
            advance()
        case .templateHead:
            advance()
            while true {
                try skipTSType(allowFunctionType: true, allowConditional: true)
                if case .templateMiddle = current.kind {
                    advance()
                    continue
                }
                if case .templateTail = current.kind {
                    advance()
                    break
                }
                throw CompileError.parseError("Unterminated template literal type", current.line, current.col)
            }
        case .minus, .plus:
            advance()
            if case .number = current.kind { advance() }
            else if case .bigInt = current.kind { advance() }
            else {
                throw CompileError.parseError("Expected numeric literal in TypeScript literal type", current.line, current.col)
            }
        default:
            try skipTSQualifiedEntityName()
            if current.kind == .lt {
                try skipTSTypeArguments()
            }
        }
    }

    private func tsIsNamedTupleLabel() -> Bool {
        let k0 = current.kind
        let isName: Bool = {
            if case .identifier = k0 { return true }
            return k0 == .kwUndefined || k0 == .kwNull || k0 == .kwVoid || k0 == .kwThis ||
                   k0 == .kwDefault || k0 == .kwIn || k0 == .kwNew || k0 == .kwDelete ||
                   k0 == .kwClass || k0 == .kwFunction || k0 == .kwReturn || k0 == .kwLet ||
                   k0 == .kwConst || k0 == .kwVar || k0 == .kwFor || k0 == .kwIf ||
                   k0 == .kwElse || k0 == .kwWhile || k0 == .kwDo || k0 == .kwSwitch ||
                   k0 == .kwCase || k0 == .kwBreak || k0 == .kwContinue || k0 == .kwTry ||
                   k0 == .kwCatch || k0 == .kwFinally || k0 == .kwThrow || k0 == .kwWith ||
                   k0 == .kwTypeof || k0 == .kwSuper || k0 == .kwExtends || k0 == .kwInstanceof ||
                   k0 == .kwTrue || k0 == .kwFalse || k0 == .kwDebugger
        }()
        guard isName else { return false }
        if peek(1).kind == .colon { return true }
        if peek(1).kind == .question && peek(2).kind == .colon { return true }
        return false
    }

    private mutating func skipTSImportType() throws {
        advance() // import
        try skipTSBalancedParens()
        while match(.dot) {
            _ = try parseTSIdentOrKeywordName()
        }
        if current.kind == .lt {
            try skipTSTypeArguments()
        }
    }

    private mutating func parseTSIdentOrKeywordName() throws -> String {
        switch current.kind {
        case .identifier(let s): advance(); return s
        case .kwUndefined: advance(); return "undefined"
        case .kwNull: advance(); return "null"
        case .kwVoid: advance(); return "void"
        case .kwThis: advance(); return "this"
        case .kwTrue: advance(); return "true"
        case .kwFalse: advance(); return "false"
        case .kwDefault: advance(); return "default"
        case .kwNew: advance(); return "new"
        case .kwIn: advance(); return "in"
        case .kwLet: advance(); return "let"
        case .kwConst: advance(); return "const"
        case .kwVar: advance(); return "var"
        case .kwFunction: advance(); return "function"
        case .kwClass: advance(); return "class"
        case .kwReturn: advance(); return "return"
        case .kwTypeof: advance(); return "typeof"
        case .kwDelete: advance(); return "delete"
        case .kwExtends: advance(); return "extends"
        case .kwInstanceof: advance(); return "instanceof"
        case .kwSuper: advance(); return "super"
        case .kwIf: advance(); return "if"
        case .kwElse: advance(); return "else"
        case .kwFor: advance(); return "for"
        case .kwWhile: advance(); return "while"
        case .kwDo: advance(); return "do"
        case .kwSwitch: advance(); return "switch"
        case .kwCase: advance(); return "case"
        case .kwBreak: advance(); return "break"
        case .kwContinue: advance(); return "continue"
        case .kwThrow: advance(); return "throw"
        case .kwTry: advance(); return "try"
        case .kwCatch: advance(); return "catch"
        case .kwFinally: advance(); return "finally"
        case .kwWith: advance(); return "with"
        case .kwDebugger: advance(); return "debugger"
        default:
            throw CompileError.parseError("Expected TypeScript type name, got \(current.kind)", current.line, current.col)
        }
    }

    private mutating func skipTSQualifiedEntityName() throws {
        _ = try parseTSIdentOrKeywordName()
        while match(.dot) {
            _ = try parseTSIdentOrKeywordName()
        }
    }

    /// Skip `<T, const U extends Foo = Bar>` type parameter list if present.
    @discardableResult
    mutating func skipTSTypeParameters() throws -> Bool {
        guard isTypeScript, current.kind == .lt else { return false }
        advance() // '<'
        var unambiguousInTSX = false
        while !tsIsClosingAngle() && current.kind != .eof {
            // Optional variance / const modifiers: `const`, `in`, `out`, `in out`
            while true {
                if current.kind == .kwConst {
                    let nxt = peek(1).kind
                    if nxt != .comma && nxt != .assign && nxt != .kwExtends && !tsIsClosingAngle() {
                        unambiguousInTSX = true
                        advance()
                        continue
                    }
                } else if current.kind == .kwIn {
                    let nxt = peek(1).kind
                    if nxt != .comma && nxt != .assign && nxt != .kwExtends && !tsIsClosingAngle() {
                        unambiguousInTSX = true
                        advance()
                        continue
                    }
                } else if case .identifier("out") = current.kind, !current.escaped {
                    let nxt = peek(1).kind
                    if nxt != .comma && nxt != .assign && nxt != .kwExtends && !tsIsClosingAngle() {
                        unambiguousInTSX = true
                        advance()
                        continue
                    }
                }
                break
            }
            _ = try parseTSIdentOrKeywordName()
            if match(.kwExtends) {
                unambiguousInTSX = true
                try skipTSType(allowFunctionType: true, allowConditional: true)
            }
            if match(.assign) {
                unambiguousInTSX = true
                try skipTSType(allowFunctionType: true, allowConditional: true)
            }
            if match(.comma) {
                unambiguousInTSX = true
            } else {
                break
            }
        }
        try tsExpectClosingAngle()
        return unambiguousInTSX
    }

    /// Skip `<Type1, Type2>` type arguments (assumes current token is `<`).
    mutating func skipTSTypeArguments() throws {
        try expect(.lt, "'<'")
        while !tsIsClosingAngle() && current.kind != .eof {
            try skipTSType(allowFunctionType: true, allowConditional: true)
            if !match(.comma) { break }
        }
        try tsExpectClosingAngle()
    }

    /// Speculatively skip `<Type1, Type2>` in expression position (`foo<T>(x)`, `new Map<K, V>()`).
    /// Commits only when the token immediately after `>` matches `isValidFollower`.
    mutating func trySkipTSTypeArguments(isValidFollower: (TokenKind, Bool) -> Bool) -> Bool {
        guard isTypeScript, current.kind == .lt else { return false }
        let saved = tsSave()
        do {
            advance() // '<'
            if tsIsClosingAngle() {
                tsRestore(saved)
                return false
            }
            while !tsIsClosingAngle() && current.kind != .eof {
                try skipTSType(allowFunctionType: true, allowConditional: true)
                if !match(.comma) { break }
            }
            guard tsMatchClosingAngle() else {
                tsRestore(saved)
                return false
            }
            let sameLine = current.line == previous.line
            if isValidFollower(current.kind, sameLine) {
                tsCommit(saved)
                return true
            }
            tsRestore(saved)
            return false
        } catch {
            tsRestore(saved)
            return false
        }
    }

    /// Speculatively skip `<T, U extends V>` right before `(...) =>` in `tryParseArrowFunction`.
    mutating func trySkipTSGenericArrowParams() -> Bool {
        guard isTypeScript, current.kind == .lt else { return false }
        let saved = tsSave()
        do {
            let unambiguousInTSX = try skipTSTypeParameters()
            // In `.tsx`, bare `<T>` without `,`, `extends`, `=`, or a modifier is a JSX opening tag, not a generic arrow.
            if isJSX && !unambiguousInTSX {
                tsRestore(saved)
                return false
            }
            if current.kind == .lParen {
                tsCommit(saved)
                return true
            }
            tsRestore(saved)
            return false
        } catch {
            tsRestore(saved)
            return false
        }
    }

    /// Check if `(` starts a TS arrow function header `(...) [: ReturnType] =>` on the same line.
    /// Returns true if a valid arrow header follows; always leaves `pos` unchanged.
    mutating func tsIsArrowHeaderFromLParen() -> Bool {
        guard current.kind == .lParen else { return false }
        if isJSX {
            guard let info = jsxScanMatchingRParenInfo(from: pos) else { return false }
            let tailStream = JSXTokenStream(rescanning: jsxStream!, isTypeScript: true)
            tailStream.lexer.restore(info.afterClosePos)
            let firstAfter = tailStream.token(at: 0)
            if firstAfter.kind == .arrow && firstAfter.line == info.closeLine {
                return true
            }
            if firstAfter.kind == .colon {
                var tailParser = Parser(
                    jsxStream: tailStream,
                    isModule: isModule,
                    isTypeScript: true,
                    jsxOptions: jsxOptions,
                    source: sourceText,
                    stackGuard: stackGuard
                )
                tailParser.advance() // ':'
                do {
                    try tailParser.skipTSReturnType(allowFunctionType: false)
                    return tailParser.current.kind == .arrow && tailParser.current.line == tailParser.previous.line
                } catch {
                    return false
                }
            }
            return false
        }
        let saved = tsSave()
        defer { tsRestore(saved) }
        var depth = 0
        while current.kind != .eof {
            let k = current.kind
            if k == .lParen { depth += 1 }
            else if k == .rParen {
                depth -= 1
                if depth == 0 {
                    let closeLine = current.line
                    advance() // ')'
                    if current.kind == .arrow && current.line == closeLine {
                        return true
                    }
                    if isTypeScript && match(.colon) {
                        do {
                            try skipTSReturnType(allowFunctionType: false)
                            return current.kind == .arrow && current.line == previous.line
                        } catch {
                            return false
                        }
                    }
                    return false
                }
            }
            advance()
        }
        return false
    }

    mutating func skipTSBalancedBraces() throws {
        try expect(.lBrace, "'{'")
        var depth = 1
        while depth > 0 && current.kind != .eof {
            if current.kind == .lBrace { depth += 1 }
            else if current.kind == .rBrace { depth -= 1 }
            advance()
        }
        if depth != 0 {
            throw CompileError.parseError("Unterminated '{' in TypeScript declaration", current.line, current.col)
        }
    }

    mutating func skipTSBalancedParens() throws {
        try expect(.lParen, "'('")
        var depth = 1
        while depth > 0 && current.kind != .eof {
            if current.kind == .lParen { depth += 1 }
            else if current.kind == .rParen { depth -= 1 }
            advance()
        }
        if depth != 0 {
            throw CompileError.parseError("Unterminated '(' in TypeScript declaration", current.line, current.col)
        }
    }

    // MARK: - TypeScript Statements & Declarations

    private func isTSContextualIdent(_ name: String, at offset: Int = 0) -> Bool {
        let tok = peek(offset)
        if case .identifier(let s) = tok.kind, !tok.escaped, s == name {
            return true
        }
        return false
    }

    private func isTSIdentLikeToken(_ tok: Token) -> Bool {
        if case .identifier = tok.kind { return true }
        return tok.kind == .kwUndefined || (!inStrictMode && tok.kind == .kwLet)
    }

    /// True if current position starts `type Foo<...> = ...;` (not `type = 1` or `type()`).
    func isTSTypeAliasStart() -> Bool {
        guard isTypeScript, isTSContextualIdent("type") else { return false }
        let nameTok = peek(1)
        guard nameTok.line == current.line, isTSIdentLikeToken(nameTok) else { return false }
        let afterName = peek(2).kind
        return afterName == .assign || afterName == .lt
    }

    /// True if current position starts `interface Foo ... { ... }`.
    func isTSInterfaceStart() -> Bool {
        guard isTypeScript, isTSContextualIdent("interface") else { return false }
        let nameTok = peek(1)
        guard nameTok.line == current.line, isTSIdentLikeToken(nameTok) else { return false }
        let afterName = peek(2)
        if afterName.kind == .lBrace || afterName.kind == .lt || afterName.kind == .kwExtends {
            return true
        }
        return false
    }

    /// True if current position starts `declare ...`.
    func isTSDeclareStart() -> Bool {
        guard isTypeScript, isTSContextualIdent("declare") else { return false }
        let nxt = peek(1)
        guard nxt.line == current.line else { return false }
        switch nxt.kind {
        case .kwVar, .kwLet, .kwConst, .kwFunction, .kwClass:
            return true
        case .identifier(let kw) where !nxt.escaped:
            return kw == "type" || kw == "interface" || kw == "enum" || kw == "abstract" ||
                   kw == "async" || kw == "namespace" || kw == "module" || kw == "global"
        default:
            return false
        }
    }

    /// True if current position starts `abstract class ...`.
    func isTSAbstractClassStart() -> Bool {
        guard isTypeScript, isTSContextualIdent("abstract") else { return false }
        return peek(1).kind == .kwClass && peek(1).line == current.line
    }

    /// True if current position starts `enum Name { ... }` or `const enum Name { ... }`.
    func isTSEnumStart() -> Bool {
        guard isTypeScript else { return false }
        if isTSContextualIdent("enum") {
            return peek(1).line == current.line && isTSIdentLikeToken(peek(1))
        }
        if current.kind == .kwConst && isTSContextualIdent("enum", at: 1) && peek(1).line == current.line {
            return peek(2).line == peek(1).line && isTSIdentLikeToken(peek(2))
        }
        return false
    }

    /// True if current position starts `namespace A.B { ... }` or `module A.B { ... }`.
    func isTSNamespaceStart() -> Bool {
        guard isTypeScript else { return false }
        if isTSContextualIdent("namespace") || isTSContextualIdent("module") {
            let nxt = peek(1)
            guard nxt.line == current.line else { return false }
            if case .string = nxt.kind { return true }
            if isTSIdentLikeToken(nxt) {
                let after = peek(2).kind
                return after == .lBrace || after == .dot
            }
        }
        return false
    }

    /// True if current position starts `import Alias = Qualified.Name;`.
    func isTSImportEqualsStart() -> Bool {
        guard isTypeScript, isTSContextualIdent("import") else { return false }
        let nxt = peek(1)
        return nxt.line == current.line && isTSIdentLikeToken(nxt) && peek(2).kind == .assign
    }

    /// Try to parse a TypeScript-only statement/declaration. Returns `nil` if current token is regular JS.
    mutating func tryParseTSStatement(allowLexDecl: Bool) throws -> Stmt? {
        guard isTypeScript else { return nil }
        if isTSTypeAliasStart() {
            try skipTSTypeAliasDecl()
            return .block([])
        }
        if isTSInterfaceStart() {
            try skipTSInterfaceDecl()
            return .block([])
        }
        if isTSDeclareStart() {
            try skipTSDeclareDecl()
            return .block([])
        }
        if isTSAbstractClassStart() {
            if !allowLexDecl {
                throw CompileError.parseError("Class declaration cannot appear in a single-statement context", current.line, current.col)
            }
            advance() // abstract
            return try parseClassDecl()
        }
        if isTSEnumStart() {
            let isConst = match(.kwConst)
            return try parseTSEnumDecl(isConst: isConst)
        }
        if isTSNamespaceStart() {
            return try parseTSNamespaceDecl()
        }
        if isTSImportEqualsStart() {
            return try parseTSImportEqualsDecl()
        }
        return nil
    }

    mutating func skipTSTypeAliasDecl() throws {
        advance() // 'type'
        _ = try parseTSIdentOrKeywordName()
        if current.kind == .lt {
            try skipTSTypeParameters()
        }
        try expect(.assign, "'=' in type alias")
        try skipTSType(allowFunctionType: true, allowConditional: true)
        try expectSemicolonOrASI()
    }

    mutating func skipTSInterfaceDecl() throws {
        advance() // 'interface'
        _ = try parseTSIdentOrKeywordName()
        if current.kind == .lt {
            try skipTSTypeParameters()
        }
        if match(.kwExtends) {
            repeat {
                try skipTSQualifiedEntityName()
                if current.kind == .lt {
                    try skipTSTypeArguments()
                }
            } while match(.comma)
        }
        try skipTSBalancedBraces()
    }

    mutating func skipTSImplementsClause() throws {
        guard isTypeScript, isTSContextualIdent("implements") else { return }
        advance() // implements
        repeat {
            try skipTSQualifiedEntityName()
            if current.kind == .lt {
                try skipTSTypeArguments()
            }
        } while match(.comma)
    }

    mutating func skipTSDeclareDecl() throws {
        advance() // 'declare'
        if isTSContextualIdent("global") {
            advance()
            try skipTSBalancedBraces()
            return
        }
        if isTSContextualIdent("type") {
            try skipTSTypeAliasDecl()
            return
        }
        if isTSContextualIdent("interface") {
            try skipTSInterfaceDecl()
            return
        }
        if isTSContextualIdent("namespace") || isTSContextualIdent("module") {
            advance()
            if case .string = current.kind {
                advance()
            } else {
                try skipTSQualifiedEntityName()
            }
            if current.kind == .lBrace {
                try skipTSBalancedBraces()
            } else {
                try expectSemicolonOrASI()
            }
            return
        }
        if current.kind == .kwConst && isTSContextualIdent("enum", at: 1) {
            advance() // const
            advance() // enum
            _ = try parseTSIdentOrKeywordName()
            try skipTSBalancedBraces()
            return
        }
        if isTSContextualIdent("enum") {
            advance() // enum
            _ = try parseTSIdentOrKeywordName()
            try skipTSBalancedBraces()
            return
        }
        if isTSContextualIdent("abstract") {
            advance()
        }
        if current.kind == .kwClass {
            advance()
            if isTSIdentLikeToken(current) { advance() }
            if current.kind == .lt { try skipTSTypeParameters() }
            if match(.kwExtends) {
                try skipTSType(allowFunctionType: false, allowConditional: false)
            }
            try skipTSImplementsClause()
            try skipTSBalancedBraces()
            return
        }
        if isTSContextualIdent("async") && peek(1).kind == .kwFunction {
            advance()
        }
        if current.kind == .kwFunction {
            advance()
            _ = match(.star)
            if isTSIdentLikeToken(current) { advance() }
            if current.kind == .lt { try skipTSTypeParameters() }
            try skipTSBalancedParens()
            if match(.colon) {
                try skipTSReturnType(allowFunctionType: true)
            }
            if current.kind == .lBrace {
                try skipTSBalancedBraces()
            } else {
                try expectSemicolonOrASI()
            }
            return
        }
        if current.kind == .kwVar || current.kind == .kwLet || current.kind == .kwConst {
            advance()
            repeat {
                _ = try parseTSIdentOrKeywordName()
                _ = match(.bang)
                try skipOptionalTSTypeAnnotation()
                if match(.assign) {
                    _ = try parseAssignment()
                }
            } while match(.comma)
            try expectSemicolonOrASI()
            return
        }
        throw CompileError.parseError("Unexpected token after 'declare': \(current.kind)", current.line, current.col)
    }

    mutating func parseTSImportEqualsDecl() throws -> Stmt {
        advance() // import
        let alias = try expectIdent("import alias name")
        try expect(.assign, "'='")
        var expr: Expr = .identifier(try expectIdent("namespace name"))
        while match(.dot) {
            let prop = try parsePropertyName()
            expr = .member(expr, prop)
        }
        try expectSemicolonOrASI()
        return .varDecl(kind: .constKind, name: alias, initExpr: expr)
    }

    /// Lower TypeScript `enum E { A, B = 2, C, S = "str" }` (and `const enum`) into standard JS IIFE form:
    /// `var E; (function (E) { ... })(E || (E = {}));`
    /// Numeric members get reverse mappings (`E[E["A"] = 0] = "A"`); string members do not.
    mutating func parseTSEnumDecl(isConst: Bool) throws -> Stmt {
        _ = isConst
        advance() // 'enum'
        let nameTok = current
        let enumName = try expectIdent("enum name")
        if inStrictMode && (enumName == "eval" || enumName == "arguments") {
            throw CompileError.parseError("Unexpected '\(enumName)' in strict mode", nameTok.line, nameTok.col)
        }
        try expect(.lBrace, "'{'")

        let paramName = freshTemp("__ch_enum")
        var bodyStmts: [Stmt] = []
        var prevMemberVar: String? = nil
        var prevWasDefinitelyString = false
        var memberIdx = 0

        while current.kind != .rBrace && current.kind != .eof {
            let memberTok = current
            let memberName: String
            let isStringKey: Bool
            if case .string(let s) = current.kind {
                advance()
                memberName = s
                isStringKey = true
            } else {
                memberName = try parsePropertyName()
                isStringKey = false
            }

            let valExpr: Expr
            let isDefinitelyString: Bool
            let isDefinitelyNumeric: Bool
            if match(.assign) {
                let initExpr = try parseAssignment()
                try ensureNoUncoveredInits()
                valExpr = initExpr
                if case .string = initExpr {
                    isDefinitelyString = true
                    isDefinitelyNumeric = false
                } else if case .number = initExpr {
                    isDefinitelyString = false
                    isDefinitelyNumeric = true
                } else {
                    isDefinitelyString = false
                    isDefinitelyNumeric = false
                }
            } else {
                if let prevVar = prevMemberVar {
                    if prevWasDefinitelyString {
                        throw CompileError.parseError("Enum member '\(memberName)' must have initializer", memberTok.line, memberTok.col)
                    }
                    valExpr = .binary(.add, .identifier(prevVar), .number(1))
                } else {
                    valExpr = .number(0)
                }
                isDefinitelyString = false
                isDefinitelyNumeric = true
            }

            let tmpVar = "__ch_em\(memberIdx)"
            memberIdx += 1
            bodyStmts.append(.varDecl(kind: .varKind, name: tmpVar, initExpr: valExpr))
            // `E[memberName] = tmpVar;`
            let assignForward = Expr.assign(.index(.identifier(paramName), .string(memberName)), .assign, .identifier(tmpVar))
            bodyStmts.append(.expr(assignForward))
            if isDefinitelyNumeric {
                // `E[tmpVar] = memberName;`
                bodyStmts.append(.expr(.assign(.index(.identifier(paramName), .identifier(tmpVar)), .assign, .string(memberName))))
            } else if !isDefinitelyString {
                // Reverse mapping only when runtime value is not a string
                let cond = Expr.binary(.strictNeq, .unary(.typeOf, .identifier(tmpVar)), .string("string"))
                let rev = Stmt.expr(.assign(.index(.identifier(paramName), .identifier(tmpVar)), .assign, .string(memberName)))
                bodyStmts.append(.ifStmt(cond: cond, thenBranch: rev, elseBranch: nil))
            }

            // Bind valid identifier members locally inside the IIFE so later member initializers
            // like `ReadWrite = Read | Write` resolve directly without `EnumName.` prefix.
            if !isStringKey && tsCanBindLocalEnumMember(memberName) && memberName != paramName {
                bodyStmts.append(.varDecl(kind: .varKind, name: memberName, initExpr: .identifier(tmpVar)))
            }

            prevMemberVar = tmpVar
            prevWasDefinitelyString = isDefinitelyString
            if !match(.comma) { break }
        }
        try expect(.rBrace, "'}'")

        let iifeFn = Expr.functionExpr(
            name: nil,
            params: [paramName],
            body: bodyStmts,
            isArrow: false,
            isNonConstructor: false
        )
        let initArg = Expr.binary(.logicalOr, .identifier(enumName), .assign(.identifier(enumName), .assign, .object([])))
        let callStmt = Stmt.expr(.call(iifeFn, [initArg]))
        return .seq([
            .varDecl(kind: .varKind, name: enumName, initExpr: nil),
            callStmt
        ])
    }

    private func tsCanBindLocalEnumMember(_ name: String) -> Bool {
        guard !name.isEmpty, name != "eval", name != "arguments" else { return false }
        let first = name.utf8.first!
        let validStart = (first >= 65 && first <= 90) || (first >= 97 && first <= 122) || first == 95 || first == 36
        guard validStart else { return false }
        for b in name.utf8 {
            let ok = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 95 || b == 36
            if !ok { return false }
        }
        return !isIllegalIdent(name, escaped: false)
    }

    /// Lower TypeScript `namespace A.B { ... }` (and `module A.B { ... }`) into IIFE form.
    mutating func parseTSNamespaceDecl() throws -> Stmt {
        advance() // 'namespace' or 'module'
        if case .string = current.kind {
            // Ambient module declaration `module "foo" { ... }`
            advance()
            if current.kind == .lBrace {
                try skipTSBalancedBraces()
            } else {
                try expectSemicolonOrASI()
            }
            return .block([])
        }
        var names: [String] = []
        names.append(try expectIdent("namespace name"))
        while match(.dot) {
            names.append(try expectIdent("namespace name"))
        }
        try expect(.lBrace, "'{'")

        let innerBody = try parseTSNamespaceBody(targetIdent: names.last!)
        try expect(.rBrace, "'}'")

        // Build nested IIFEs from innermost to outermost:
        // `namespace A.B { body }` -> `var A; (function(A) { var B; (function(B) { body })(B = A.B || (A.B = {})); })(A || (A = {}));`
        var currentStmts = innerBody
        for i in stride(from: names.count - 1, through: 0, by: -1) {
            let nsName = names[i]
            let iife = Expr.functionExpr(
                name: nil,
                params: [nsName],
                body: currentStmts,
                isArrow: false,
                isNonConstructor: false
            )
            if i == 0 {
                let arg = Expr.binary(.logicalOr, .identifier(nsName), .assign(.identifier(nsName), .assign, .object([])))
                currentStmts = [
                    .varDecl(kind: .varKind, name: nsName, initExpr: nil),
                    .expr(.call(iife, [arg]))
                ]
            } else {
                let parentName = names[i - 1]
                let propRef = Expr.member(.identifier(parentName), nsName)
                let propInit = Expr.binary(.logicalOr, propRef, .assign(propRef, .assign, .object([])))
                let arg = Expr.assign(.identifier(nsName), .assign, propInit)
                currentStmts = [
                    .varDecl(kind: .varKind, name: nsName, initExpr: nil),
                    .expr(.call(iife, [arg]))
                ]
            }
        }
        return currentStmts.count == 1 ? currentStmts[0] : .seq(currentStmts)
    }

    private mutating func parseTSNamespaceBody(targetIdent: String) throws -> [Stmt] {
        var stmts: [Stmt] = []
        while current.kind != .rBrace && current.kind != .eof {
            if isTSContextualIdent("export") {
                advance() // export
                if isTSTypeAliasStart() {
                    try skipTSTypeAliasDecl()
                    continue
                }
                if isTSInterfaceStart() {
                    try skipTSInterfaceDecl()
                    continue
                }
                if isTSDeclareStart() {
                    try skipTSDeclareDecl()
                    continue
                }
                let decl: Stmt
                if isTSAbstractClassStart() {
                    advance()
                    decl = try parseClassDecl()
                } else if isTSEnumStart() {
                    let isConst = match(.kwConst)
                    decl = try parseTSEnumDecl(isConst: isConst)
                } else if isTSNamespaceStart() {
                    decl = try parseTSNamespaceDecl()
                } else if isTSImportEqualsStart() {
                    decl = try parseTSImportEqualsDecl()
                } else {
                    switch current.kind {
                    case .kwVar, .kwLet, .kwConst:
                        decl = try parseVarDecl(consumeSemi: true)
                    case .kwFunction:
                        decl = try parseFuncDecl(isAsync: false)
                    case .identifier("async") where !current.escaped && peek(1).kind == .kwFunction && peek(1).line == current.line:
                        advance()
                        decl = try parseFuncDecl(isAsync: true)
                    case .kwClass:
                        decl = try parseClassDecl()
                    default:
                        throw CompileError.parseError("Unexpected token after 'export' in namespace: \(current.kind)", current.line, current.col)
                    }
                }
                stmts.append(decl)
                var bound: [String] = []
                Self.collectTSBoundNames(decl, into: &bound)
                for n in bound {
                    stmts.append(.expr(.assign(.member(.identifier(targetIdent), n), .assign, .identifier(n))))
                }
                continue
            }
            if recordSourcePositions { stmts.append(sourcePosMarker) }
            stmts.append(try parseStatement(allowLexDecl: true, allowFuncDecl: true, allowUsingDecl: true))
        }
        return stmts
    }

    static func collectTSBoundNames(_ stmt: Stmt, into out: inout [String]) {
        switch stmt {
        case .varDecl(_, let name, _):
            if !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") { out.append(name) }
        case .funcDecl(let name, _, _, _, _, _, _, _, _):
            if !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") { out.append(name) }
        case .classDecl(let name, _, _, _, _, _):
            if !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") { out.append(name) }
        // An array pattern declares its names in a `try` block without a scope.
        case .seq(let list), .tryCatch(let list, _, _, _, keepOuterScope: true):
            for s in list { collectTSBoundNames(s, into: &out) }
        default:
            break
        }
    }

    // MARK: - Class & Constructor Parameter Property Helpers

    /// True if `current` is a TypeScript class member modifier (`public`, `private`, `protected`,
    /// `readonly`, `override`, `abstract`, `declare`, `static`, `accessor`) acting as a modifier
    /// rather than as the member's own identifier name.
    func isTSClassMemberModifier() -> Bool {
        guard isTypeScript, case .identifier(let mod) = current.kind, !current.escaped else { return false }
        let isMod = mod == "public" || mod == "private" || mod == "protected" ||
                    mod == "readonly" || mod == "override" || mod == "abstract" ||
                    mod == "declare" || mod == "static" || mod == "accessor"
        guard isMod else { return false }
        let nxt = peek(1)
        // `static { ... }` is a static block handled separately; otherwise modifier must stay on same line
        if mod == "static" && nxt.kind == .lBrace { return false }
        if nxt.line != current.line { return false }
        switch nxt.kind {
        case .lParen, .assign, .semicolon, .rBrace, .colon, .question, .bang, .lt:
            return false
        default:
            return true
        }
    }

    /// True if `current` inside a constructor parameter list is a TypeScript parameter property modifier.
    func isTSParamPropertyModifier() -> Bool {
        guard isTypeScript, case .identifier(let mod) = current.kind, !current.escaped else { return false }
        let isMod = mod == "public" || mod == "private" || mod == "protected" || mod == "readonly" || mod == "override"
        guard isMod else { return false }
        let nxt = peek(1)
        switch nxt.kind {
        case .colon, .assign, .comma, .rParen, .question:
            return false
        default:
            return true
        }
    }

    /// True if `[` inside a class body starts a TS index signature `[key: string]: Type;`.
    func isTSClassIndexSignatureStart() -> Bool {
        guard isTypeScript, current.kind == .lBracket else { return false }
        if case .identifier = peek(1).kind, peek(2).kind == .colon {
            return true
        }
        return false
    }

    /// Inject `this.<name> = <name>;` assignments for constructor parameter properties.
    /// For base classes, prepends to constructor body; for derived classes, inserts right after `super(...)`.
    static func injectConstructorParamProps(_ body: [Stmt], paramProps: [String], hasSuperClass: Bool) -> [Stmt] {
        guard !paramProps.isEmpty else { return body }
        let propAssignStmts: [Stmt] = paramProps.map { name in
            .expr(.assign(.member(.this, name), .assign, .identifier(name)))
        }
        if !hasSuperClass {
            return propAssignStmts + body
        }

        let propAssignExprs: [Expr] = paramProps.map { name in
            .assign(.member(.this, name), .assign, .identifier(name))
        }

        func rwExpr(_ e: Expr) -> Expr {
            switch e {
            case .superCall(let args):
                return .sequence([.superCall(args.map(rwExpr))] + propAssignExprs + [.this])
            case .unary(let op, let a): return .unary(op, rwExpr(a))
            case .awaitExpr(let a): return .awaitExpr(rwExpr(a))
            case .yieldExpr(let a, let d): return .yieldExpr(a.map(rwExpr), delegate: d)
            case .binary(let op, let l, let r): return .binary(op, rwExpr(l), rwExpr(r))
            case .ternary(let c, let t, let f): return .ternary(rwExpr(c), rwExpr(t), rwExpr(f))
            case .assign(let l, let op, let r): return .assign(rwExpr(l), op, rwExpr(r))
            case .member(let o, let p): return .member(rwExpr(o), p)
            case .index(let o, let i): return .index(rwExpr(o), rwExpr(i))
            case .sequence(let list): return .sequence(list.map(rwExpr))
            case .call(let c, let args): return .call(rwExpr(c), args.map(rwExpr))
            case .newExpr(let c, let args): return .newExpr(rwExpr(c), args.map(rwExpr))
            case .array(let list): return .array(list.map(rwExpr))
            case .spread(let a): return .spread(rwExpr(a))
            default: return e // do not recurse into nested functions/classes
            }
        }

        func rwStmt(_ s: Stmt) -> Stmt {
            switch s {
            case .expr(.superCall(let args)):
                return .seq([.expr(.superCall(args.map(rwExpr)))] + propAssignStmts)
            case .expr(let e):
                return .expr(rwExpr(e))
            case .varDecl(let k, let n, let initE):
                return .varDecl(kind: k, name: n, initExpr: initE.map(rwExpr))
            case .seq(let list):
                return .seq(list.map(rwStmt))
            case .block(let list):
                return .block(list.map(rwStmt))
            case .labeled(let l, let b):
                return .labeled(label: l, body: rwStmt(b))
            case .ifStmt(let c, let t, let e):
                return .ifStmt(cond: rwExpr(c), thenBranch: rwStmt(t), elseBranch: e.map(rwStmt))
            case .whileStmt(let c, let b):
                return .whileStmt(cond: rwExpr(c), body: rwStmt(b))
            case .doWhileStmt(let b, let c):
                return .doWhileStmt(body: rwStmt(b), cond: rwExpr(c))
            case .switchStmt(let d, let cs):
                return .switchStmt(discriminant: rwExpr(d), cases: cs.map { SwitchCase(test: $0.test.map(rwExpr), body: $0.body.map(rwStmt)) })
            case .forStmt(let i, let c, let u, let b):
                return .forStmt(initStmt: i.map(rwStmt), cond: c.map(rwExpr), update: u.map(rwExpr), body: rwStmt(b))
            case .forInStmt(let isD, let dk, let t, let it, let b):
                return .forInStmt(isDecl: isD, declKind: dk, target: t, iterable: rwExpr(it), body: rwStmt(b))
            case .forOfStmt(let isD, let dk, let t, let it, let b):
                return .forOfStmt(isDecl: isD, declKind: dk, target: t, iterable: rwExpr(it), body: rwStmt(b))
            case .forAwaitOfStmt(let isD, let dk, let t, let it, let b):
                return .forAwaitOfStmt(isDecl: isD, declKind: dk, target: t, iterable: rwExpr(it), body: rwStmt(b))
            case .returnStmt(let e):
                return .returnStmt(e.map(rwExpr))
            case .throwStmt(let e):
                return .throwStmt(rwExpr(e))
            case .tryCatch(let tb, let cv, let cb, let fb, let k):
                return .tryCatch(tryBody: tb.map(rwStmt), catchVar: cv, catchBody: cb?.map(rwStmt), finallyBody: fb?.map(rwStmt), keepOuterScope: k)
            case .withStmt(let o, let b):
                return .withStmt(object: rwExpr(o), body: rwStmt(b))
            default:
                return s
            }
        }

        return body.map(rwStmt)
    }
}
