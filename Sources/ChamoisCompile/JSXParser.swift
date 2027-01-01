@_spi(ChamoisInternal) import ChamoisCore

/// Controls how JSX/TSX syntax is lowered into JavaScript calls.
public struct JSXOptions: Equatable, Sendable {
    public enum Runtime: Equatable, Sendable {
        /// Classic transform: `factory(tag, props, ...children)` (for example `React.createElement` or `h`).
        case classic
        /// Automatic React 17+ JSX runtime transform: imports `jsx`, `jsxs`, `Fragment` from `<importSource>/jsx-runtime`.
        case automatic
    }

    public var runtime: Runtime
    /// Dot-separated classic JSX factory expression (e.g. `"React.createElement"` or `"h"`).
    public var factory: String
    /// Dot-separated classic JSX fragment expression (e.g. `"React.Fragment"` or `"Fragment"`).
    public var fragment: String
    /// Package specifier prefix for automatic runtime (`"\(importSource)/jsx-runtime"`).
    public var importSource: String

    public init(
        runtime: Runtime = .classic,
        factory: String = "React.createElement",
        fragment: String = "React.Fragment",
        importSource: String = "react"
    ) {
        self.runtime = runtime
        self.factory = factory
        self.fragment = fragment
        self.importSource = importSource
    }

    public static let classic = JSXOptions()

    public static func automatic(importSource: String = "react") -> JSXOptions {
        JSXOptions(runtime: .automatic, importSource: importSource)
    }

    /// Scan leading file comments for `@jsx`, `@jsxFrag`, `@jsxRuntime`, and `@jsxImportSource` pragmas.
    public static func resolvingPragmas(in source: String, defaults: JSXOptions = .classic) -> JSXOptions {
        var result = defaults
        let bytes = Array(source.utf8)
        var i = 0
        // Skip optional UTF-8 BOM
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            i = 3
        }
        // Skip optional hashbang `#!...`
        if i + 1 < bytes.count && bytes[i] == 35 && bytes[i + 1] == 33 {
            i += 2
            while i < bytes.count && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
        }

        func applyPragmaLine(_ rawLine: String) {
            var line = rawLine.trimmedSpaces()
            while line.hasPrefix("*") {
                line = String(line.dropFirst()).trimmedSpaces()
            }
            // Scan for every `@jsx*` directive on this line (supports `/* @jsx h */` or multi-pragma comments)
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            var k = 0
            while k < tokens.count {
                let tok = tokens[k]
                if tok == "@jsxImportSource", k + 1 < tokens.count {
                    result.runtime = .automatic
                    result.importSource = String(tokens[k + 1])
                    k += 2
                    continue
                }
                if tok == "@jsxRuntime", k + 1 < tokens.count {
                    let mode = String(tokens[k + 1])
                    if mode == "automatic" {
                        result.runtime = .automatic
                    } else if mode == "classic" {
                        result.runtime = .classic
                    }
                    k += 2
                    continue
                }
                if tok == "@jsxFrag", k + 1 < tokens.count {
                    result.fragment = String(tokens[k + 1])
                    k += 2
                    continue
                }
                if tok == "@jsx", k + 1 < tokens.count {
                    result.runtime = .classic
                    result.factory = String(tokens[k + 1])
                    k += 2
                    continue
                }
                k += 1
            }
        }

        while i < bytes.count {
            let b = bytes[i]
            if b == 32 || b == 9 || b == 10 || b == 13 || b == 11 || b == 12 {
                i += 1
                continue
            }
            if b == 47 && i + 1 < bytes.count && bytes[i + 1] == 47 { // //
                i += 2
                let start = i
                while i < bytes.count && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
                let comment = String(decoding: bytes[start..<i], as: UTF8.self)
                applyPragmaLine(comment)
                continue
            }
            if b == 47 && i + 1 < bytes.count && bytes[i + 1] == 42 { // /* ... */
                i += 2
                let start = i
                while i + 1 < bytes.count && !(bytes[i] == 42 && bytes[i + 1] == 47) { i += 1 }
                let end = i
                if i + 1 < bytes.count { i += 2 }
                let body = String(decoding: bytes[start..<end], as: UTF8.self)
                for sub in body.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
                    applyPragmaLine(String(sub))
                }
                continue
            }
            break
        }

        return result
    }

    /// True if leading comments declare `@jsxImportSource` or `@jsxRuntime automatic`.
    public static func hasAutomaticRuntimePragma(in source: String) -> Bool {
        resolvingPragmas(in: source, defaults: .classic).runtime == .automatic
    }
}

// @ref LLP 0007#jsx-and-tsx-lazy-pull-lexing -- Lazy pull-lexing, deferred lookahead lex errors, braceFrames nesting, and 1-byte >> split spans
/// Lazy on-demand token stream used exclusively when `isJSX == true` so JS/TS parsing can
/// switch seamlessly into JSX tag/attribute/text scanning at exact byte positions and rewind
/// speculative lookahead without choking on JSX text (apostrophes, slashes, entities).
final class JSXTokenStream {
    struct Span {
        var start: Lexer.Position
        var end: Lexer.Position
    }

    var lexer: Lexer
    var tokens: [Token] = []
    var spans: [Span] = []
    var errors: [Int: CompileError] = [:]

    init(_ source: String, isTypeScript: Bool) {
        self.lexer = Lexer(source, isTypeScript: isTypeScript)
        self.lexer.skipHashbangIfNeeded()
    }

    /// A second stream over the source of `other`, without a copy of the source.
    init(rescanning other: JSXTokenStream, isTypeScript: Bool) {
        self.lexer = Lexer(utf8Bytes: other.lexer.bytes, isTypeScript: isTypeScript)
    }

    func token(at index: Int) -> Token {
        ensure(through: index)
        if index < tokens.count {
            return tokens[index]
        }
        return tokens.last ?? Token(kind: .eof, line: 1, col: 1)
    }

    /// The tag of the token at `index`, without a copy of the token.
    func tag(at index: Int) -> TokenTag {
        ensure(through: index)
        if index < tokens.count {
            return tokens[index].tag
        }
        return tokens.last?.tag ?? .eof
    }

    func ensure(through index: Int) {
        while tokens.count <= index {
            if let last = tokens.last, last.is(.eof) {
                break
            }
            let prePos = lexer.position
            do {
                var (tok, tokStart) = try lexer.nextTokenWithStart(prevTokens: tokens)
                tok.offset = Int32(truncatingIfNeeded: tokStart.idx)
                let postPos = lexer.position
                tok.end = Int32(truncatingIfNeeded: postPos.idx)
                tokens.append(tok)
                spans.append(Span(start: tokStart, end: postPos))
            } catch let err as CompileError {
                let errIdx = tokens.count
                errors[errIdx] = err
                let errPos = lexer.position
                tokens.append(Token(kind: .eof, line: errPos.line, col: errPos.col))
                spans.append(Span(start: prePos, end: errPos))
                break
            } catch {
                let errIdx = tokens.count
                errors[errIdx] = CompileError.lexError("\(error)", prePos.line, prePos.col)
                tokens.append(Token(kind: .eof, line: prePos.line, col: prePos.col))
                spans.append(Span(start: prePos, end: prePos))
                break
            }
        }
    }

    func checkError(at index: Int) throws {
        ensure(through: index)
        if let err = errors[index] {
            throw err
        }
    }

    /// Truncate all lookahead tokens strictly after `index` and reposition the lexer right after `index`.
    func rewindAfter(_ index: Int) {
        ensure(through: index)
        let targetEnd = spans[index].end
        let keepCount = index + 1
        if tokens.count > keepCount {
            tokens.removeSubrange(keepCount..<tokens.count)
            spans.removeSubrange(keepCount..<spans.count)
            errors = errors.filter { $0.key < keepCount }
        }
        lexer.restore(targetEnd)
    }

    /// Truncate all buffered tokens from `index` onward and reposition the lexer to `spans[index].start`.
    func rewindToStart(of index: Int) {
        ensure(through: index)
        let targetStart = spans[index].start
        if tokens.count > index {
            tokens.removeSubrange(index..<tokens.count)
            spans.removeSubrange(index..<spans.count)
            errors = errors.filter { $0.key < index }
        }
        lexer.restore(targetStart)
    }

    /// Append a token representing consumed JSX structure (e.g. `{` entering an expression container,
    /// or a closing marker for ASI line tracking and regex/division disambiguation).
    @discardableResult
    func appendSyntheticToken(_ tok: Token, start: Lexer.Position, end: Lexer.Position) -> Int {
        let idx = tokens.count
        var tok = tok
        tok.offset = Int32(truncatingIfNeeded: start.idx)
        tok.end = Int32(truncatingIfNeeded: end.idx)
        tokens.append(tok)
        spans.append(Span(start: start, end: end))
        return idx
    }
}

private enum JSXTagName {
    case ident(String)
    case namespaced(String, String)
    case member([String])

    var displayName: String {
        switch self {
        case .ident(let n): return n
        case .namespaced(let ns, let n): return "\(ns):\(n)"
        case .member(let parts): return parts.joined(separator: ".")
        }
    }

    func toExpr() -> Expr {
        switch self {
        case .namespaced(let ns, let n):
            return .string("\(ns):\(n)")
        case .member(let parts):
            var e: Expr = parts[0] == "this" ? .this : .identifier(parts[0])
            for p in parts.dropFirst() {
                e = .member(e, p)
            }
            return e
        case .ident(let name):
            if let first = name.utf8.first, (first >= 97 && first <= 122) || name.contains("-") {
                return .string(name)
            }
            return .identifier(name)
        }
    }
}

private enum JSXAttr {
    case named(String, Expr)
    case spread(Expr)
}

extension Parser {
    static func parseJSXFactoryExpr(_ path: String) -> Expr {
        let parts = path.split(separator: ".").map(String.init)
        guard let first = parts.first, !first.isEmpty else {
            return .member(.identifier("React"), "createElement")
        }
        var expr: Expr = first == "this" ? .this : .identifier(first)
        for p in parts.dropFirst() {
            expr = .member(expr, p)
        }
        return expr
    }

    /// Entry point from `parsePrimary()` when `isJSX == true && at(.lt)`.
    mutating func parseJSXElementOrFragment() throws -> Expr {
        guard let stream = jsxStream else {
            throw CompileError.parseError("JSX parsing requires JSX mode", current.line, current.col)
        }
        let prevAllowIn = allowIn
        allowIn = true
        defer { allowIn = prevAllowIn }
        let ltPos = pos
        stream.rewindAfter(ltPos)
        let expr = try parseJSXElementOrFragmentBody()
        let closePos = stream.lexer.position
        let markerIdx = stream.appendSyntheticToken(
            Token(kind: .kwNull, line: closePos.line, col: closePos.col),
            start: closePos,
            end: closePos
        )
        pos = markerIdx + 1
        return expr
    }

    /// Parses a JSX element or fragment assuming `stream.lexer` is positioned immediately after `<`.
    private mutating func parseJSXElementOrFragmentBody() throws -> Expr {
        try checkStack()
        guard let stream = jsxStream else {
            throw CompileError.parseError("JSX parsing requires JSX mode", current.line, current.col)
        }
        let openLine = stream.lexer.currentLine
        let openCol = stream.lexer.currentCol

        try stream.lexer.skipJSXWhitespaceAndComments()

        // Fragment opening: `<>`
        if stream.lexer.peekByte() == 62 /* '>' */ {
            stream.lexer.consumeByte() // '>'
            let children = try parseJSXChildren(openingTag: nil, openLine: openLine, openCol: openCol)
            return try lowerJSXElement(tag: nil, attrs: [], children: children, line: openLine, col: openCol)
        }

        // Reject stray closing tag in expression position (`</div>` or `</>`)
        if stream.lexer.peekByte() == 47 /* '/' */ {
            throw CompileError.parseError("Unexpected closing JSX tag", stream.lexer.currentLine, stream.lexer.currentCol)
        }

        // Opening tag name
        let tagName = try parseJSXTagName()

        // Optional TypeScript type arguments on JSX opening tag: `<List<Item> items={xs} />`
        if isTypeScript {
            let savedPos = stream.lexer.position
            try stream.lexer.skipJSXWhitespaceAndComments()
            if stream.lexer.peekByte() == 60 /* '<' */ && stream.lexer.peekByte(1) != 61 /* '=' */ && stream.lexer.peekByte(1) != 60 /* '<' */ {
                // Switch back to JS/TS token stream starting at `<`, skip type arguments, then resync lexer.
                pos = stream.tokens.count
                try skipTSTypeArguments()
                if pos < stream.tokens.count {
                    // A compound closing token like `>>` was split into `>`, leaving the JSX tag's `>` at `pos`.
                    stream.rewindToStart(of: pos)
                } else {
                    stream.rewindAfter(pos - 1)
                }
            } else {
                stream.lexer.restore(savedPos)
            }
        }

        // Opening tag attributes
        var attrs: [JSXAttr] = []
        var selfClosing = false
        while true {
            try stream.lexer.skipJSXWhitespaceAndComments()
            guard let b = stream.lexer.peekByte() else {
                throw CompileError.parseError("Unterminated JSX opening tag '<\(tagName.displayName)>'", openLine, openCol)
            }
            if b == 47 /* '/' */ && stream.lexer.peekByte(1) == 62 /* '>' */ {
                stream.lexer.consumeByte() // '/'
                stream.lexer.consumeByte() // '>'
                selfClosing = true
                break
            }
            if b == 62 /* '>' */ {
                stream.lexer.consumeByte() // '>'
                break
            }
            if b == 123 /* '{' */ {
                // Spread attribute `{...expr}`
                let braceStart = stream.lexer.position
                stream.lexer.consumeByte() // '{'
                let braceEnd = stream.lexer.position
                stream.appendSyntheticToken(
                    Token(kind: .lBrace, line: braceStart.line, col: braceStart.col),
                    start: braceStart,
                    end: braceEnd
                )
                stream.lexer.pushJSXExprFrame()
                pos = stream.tokens.count
                try expect(.ellipsis, "'...' in JSX spread attribute")
                let spreadExpr = try parseAssignment()
                let rBraceIdx = pos
                try expect(.rBrace, "'}' after JSX spread attribute")
                stream.rewindAfter(rBraceIdx)
                stream.lexer.popJSXExprFrame()
                attrs.append(.spread(spreadExpr))
                continue
            }
            // Named attribute (identifier or namespaced `ns:name`)
            let attrStart = try stream.lexer.readJSXIdentifier()
            let attrName: String
            if stream.lexer.peekByte() == 58 /* ':' */ {
                stream.lexer.consumeByte() // ':'
                let local = try stream.lexer.readJSXIdentifier()
                attrName = "\(attrStart):\(local)"
            } else {
                attrName = attrStart
            }

            try stream.lexer.skipJSXWhitespaceAndComments()
            if stream.lexer.peekByte() == 61 /* '=' */ {
                stream.lexer.consumeByte() // '='
                try stream.lexer.skipJSXWhitespaceAndComments()
                guard let valByte = stream.lexer.peekByte() else {
                    throw CompileError.parseError("Expected JSX attribute value for '\(attrName)'", stream.lexer.currentLine, stream.lexer.currentCol)
                }
                if valByte == 34 /* '"' */ || valByte == 39 /* '\'' */ {
                    let str = try stream.lexer.readJSXString(quote: valByte)
                    attrs.append(.named(attrName, .string(str)))
                } else if valByte == 123 /* '{' */ {
                    let braceStart = stream.lexer.position
                    stream.lexer.consumeByte() // '{'
                    let braceEnd = stream.lexer.position
                    stream.appendSyntheticToken(
                        Token(kind: .lBrace, line: braceStart.line, col: braceStart.col),
                        start: braceStart,
                        end: braceEnd
                    )
                    stream.lexer.pushJSXExprFrame()
                    pos = stream.tokens.count
                    if at(.rBrace) {
                        throw CompileError.parseError("JSX attributes must only be assigned a non-empty expression", current.line, current.col)
                    }
                    let valExpr = try parseAssignment()
                    let rBraceIdx = pos
                    try expect(.rBrace, "'}' after JSX attribute expression")
                    stream.rewindAfter(rBraceIdx)
                    stream.lexer.popJSXExprFrame()
                    attrs.append(.named(attrName, valExpr))
                } else if valByte == 60 /* '<' */ {
                    stream.lexer.consumeByte() // '<'
                    let nested = try parseJSXElementOrFragmentBody()
                    attrs.append(.named(attrName, nested))
                } else {
                    throw CompileError.parseError("Expected string literal or '{expression}' for JSX attribute '\(attrName)'", stream.lexer.currentLine, stream.lexer.currentCol)
                }
            } else {
                // Boolean shorthand attribute
                attrs.append(.named(attrName, .bool(true)))
            }
        }

        let children: [Expr]
        if selfClosing {
            children = []
        } else {
            children = try parseJSXChildren(openingTag: tagName, openLine: openLine, openCol: openCol)
        }
        return try lowerJSXElement(tag: tagName, attrs: attrs, children: children, line: openLine, col: openCol)
    }

    private mutating func parseJSXTagName() throws -> JSXTagName {
        guard let stream = jsxStream else {
            throw CompileError.parseError("JSX parsing requires JSX mode", current.line, current.col)
        }
        let first = try stream.lexer.readJSXIdentifier()
        if stream.lexer.peekByte() == 58 /* ':' */ {
            stream.lexer.consumeByte()
            let second = try stream.lexer.readJSXIdentifier()
            return .namespaced(first, second)
        }
        if stream.lexer.peekByte() == 46 /* '.' */ {
            var parts = [first]
            while stream.lexer.peekByte() == 46 {
                stream.lexer.consumeByte()
                try stream.lexer.skipJSXWhitespaceAndComments()
                parts.append(try stream.lexer.readJSXIdentifier())
            }
            return .member(parts)
        }
        return .ident(first)
    }

    private mutating func parseJSXChildren(openingTag: JSXTagName?, openLine: Int, openCol: Int) throws -> [Expr] {
        guard let stream = jsxStream else {
            throw CompileError.parseError("JSX parsing requires JSX mode", current.line, current.col)
        }
        var children: [Expr] = []
        while true {
            guard let b = stream.lexer.peekByte() else {
                let tagDesc = openingTag.map { "<\($0.displayName)>" } ?? "<>"
                throw CompileError.parseError("Unterminated JSX element '\(tagDesc)'", openLine, openCol)
            }
            if b == 60 /* '<' */ {
                if stream.lexer.peekByte(1) == 47 /* '/' */ {
                    // Closing tag `</Tag>` or `</>`
                    let closeLine = stream.lexer.currentLine
                    let closeCol = stream.lexer.currentCol
                    stream.lexer.consumeByte() // '<'
                    stream.lexer.consumeByte() // '/'
                    try stream.lexer.skipJSXWhitespaceAndComments()
                    if let expectedTag = openingTag {
                        if stream.lexer.peekByte() == 62 /* '>' */ {
                            throw CompileError.parseError("Expected closing tag '</\(expectedTag.displayName)>', got '</>'", closeLine, closeCol)
                        }
                        let closingTag = try parseJSXTagName()
                        try stream.lexer.skipJSXWhitespaceAndComments()
                        guard stream.lexer.peekByte() == 62 /* '>' */ else {
                            throw CompileError.parseError("Expected '>' to close '</\(closingTag.displayName)>'", stream.lexer.currentLine, stream.lexer.currentCol)
                        }
                        stream.lexer.consumeByte() // '>'
                        if closingTag.displayName != expectedTag.displayName {
                            throw CompileError.parseError(
                                "Expected corresponding JSX closing tag for '<\(expectedTag.displayName)>', got '</\(closingTag.displayName)>'",
                                closeLine,
                                closeCol
                            )
                        }
                    } else {
                        guard stream.lexer.peekByte() == 62 /* '>' */ else {
                            throw CompileError.parseError("Expected '>' to close JSX fragment '</>'", stream.lexer.currentLine, stream.lexer.currentCol)
                        }
                        stream.lexer.consumeByte() // '>'
                    }
                    return children
                }
                // Nested JSX child element or fragment
                stream.lexer.consumeByte() // '<'
                let child = try parseJSXElementOrFragmentBody()
                children.append(child)
                continue
            }
            if b == 123 /* '{' */ {
                let braceStart = stream.lexer.position
                stream.lexer.consumeByte() // '{'
                let braceEnd = stream.lexer.position
                stream.appendSyntheticToken(
                    Token(kind: .lBrace, line: braceStart.line, col: braceStart.col),
                    start: braceStart,
                    end: braceEnd
                )
                stream.lexer.pushJSXExprFrame()
                pos = stream.tokens.count
                if at(.rBrace) {
                    // Empty JSX expression `{}` or comment `{/* ... */}`: emits no child
                    let rBraceIdx = pos
                    advance()
                    stream.rewindAfter(rBraceIdx)
                    stream.lexer.popJSXExprFrame()
                    continue
                }
                let childExpr: Expr
                if match(.ellipsis) {
                    childExpr = .spread(try parseAssignment())
                } else {
                    childExpr = try parseExpression()
                }
                let rBraceIdx = pos
                try expect(.rBrace, "'}' after JSX child expression")
                stream.rewindAfter(rBraceIdx)
                stream.lexer.popJSXExprFrame()
                children.append(childExpr)
                continue
            }
            // JSX text
            let rawText = try stream.lexer.readJSXTextRaw()
            if let cleaned = Lexer.cleanJSXText(rawText) {
                children.append(.string(cleaned))
            }
        }
    }

    private mutating func lowerJSXElement(
        tag: JSXTagName?,
        attrs: [JSXAttr],
        children: [Expr],
        line: Int,
        col: Int
    ) throws -> Expr {
        switch jsxOptions.runtime {
        case .classic:
            let factoryExpr = Self.parseJSXFactoryExpr(jsxOptions.factory)
            let tagExpr: Expr = tag?.toExpr() ?? Self.parseJSXFactoryExpr(jsxOptions.fragment)
            let propsExpr: Expr
            if attrs.isEmpty {
                propsExpr = .null
            } else {
                let hasSpreadOrProto = attrs.contains { attr in
                    switch attr {
                    case .spread: return true
                    case .named(let k, _): return k == "__proto__"
                    }
                }
                if !hasSpreadOrProto {
                    var pairs: [(String, Expr)] = []
                    pairs.reserveCapacity(attrs.count)
                    for attr in attrs {
                        if case .named(let k, let v) = attr {
                            pairs.append((k, v))
                        }
                    }
                    propsExpr = .object(pairs)
                } else {
                    var items: [ObjectPropItem] = []
                    items.reserveCapacity(attrs.count)
                    for attr in attrs {
                        switch attr {
                        case .named(let k, let v):
                            items.append(.staticProp(k, v))
                        case .spread(let e):
                            items.append(.spread(e))
                        }
                    }
                    propsExpr = .objectRich(items)
                }
            }
            var callArgs: [Expr] = [tagExpr, propsExpr]
            callArgs.append(contentsOf: children)
            return .call(factoryExpr, callArgs)

        case .automatic:
            guard isModule else {
                throw CompileError.parseError(
                    "Automatic JSX runtime requires ES module mode (use --module or an import/export statement)",
                    line,
                    col
                )
            }
            let tagExpr: Expr
            if let tag {
                tagExpr = tag.toExpr()
            } else {
                jsxUsedFragment = true
                tagExpr = .identifier("__ch_jsx_Fragment")
            }

            // Per React 17+ automatic JSX runtime spec:
            // Extract `key` as the 3rd argument unless a `{...spread}` follows it (which could override `key`).
            var lastKeyIdx: Int? = nil
            var lastSpreadIdx: Int? = nil
            for (idx, attr) in attrs.enumerated() {
                switch attr {
                case .named(let k, _) where k == "key": lastKeyIdx = idx
                case .spread: lastSpreadIdx = idx
                default: break
                }
            }
            let extractKey: Bool = {
                guard let ki = lastKeyIdx else { return false }
                if let si = lastSpreadIdx, si > ki { return false }
                return true
            }()

            var keyExpr: Expr? = nil
            var hasSpreadOrProto = false
            var propItems: [ObjectPropItem] = []
            propItems.reserveCapacity(attrs.count + (children.isEmpty ? 0 : 1))
            for attr in attrs {
                switch attr {
                case .named(let k, let v):
                    if extractKey && k == "key" {
                        keyExpr = v
                    } else {
                        if k == "__proto__" { hasSpreadOrProto = true }
                        propItems.append(.staticProp(k, v))
                    }
                case .spread(let e):
                    hasSpreadOrProto = true
                    propItems.append(.spread(e))
                }
            }

            let hasSpreadChild = children.contains { if case .spread = $0 { return true }; return false }
            let useJSXS: Bool
            if children.isEmpty {
                useJSXS = false
            } else if children.count == 1 && !hasSpreadChild {
                useJSXS = false
                propItems.append(.staticProp("children", children[0]))
            } else {
                useJSXS = true
                propItems.append(.staticProp("children", .array(children)))
            }

            let propsExpr: Expr
            if propItems.isEmpty {
                propsExpr = .object([])
            } else if !hasSpreadOrProto {
                var pairs: [(String, Expr)] = []
                pairs.reserveCapacity(propItems.count)
                for item in propItems {
                    if case .staticProp(let k, let v) = item {
                        pairs.append((k, v))
                    }
                }
                propsExpr = .object(pairs)
            } else {
                propsExpr = .objectRich(propItems)
            }

            let helperName: String
            if useJSXS {
                jsxUsedJSXS = true
                helperName = "__ch_jsxs"
            } else {
                jsxUsedJSX = true
                helperName = "__ch_jsx"
            }

            var callArgs: [Expr] = [tagExpr, propsExpr]
            if let keyExpr {
                callArgs.append(keyExpr)
            }
            return .call(.identifier(helperName), callArgs)
        }
    }

    /// Scans forward from an opening `(` at `openParenPos` to its matching `)` in JSX mode,
    /// skipping balanced JSX elements inside default parameter initializers like `(x = <div>a)b</div>) => x`
    /// and rejecting parenthesized JSX expressions like `(<div />)` in O(1).
    /// Returns the position of the matching `)` (in a fresh temporary scan without mutating `jsxStream`),
    /// or `nil` if no balanced `)` is found.
    func jsxScanMatchingRParenInfo(from openParenPos: Int) -> (closeLine: Int, afterClosePos: Lexer.Position)? {
        guard let stream = jsxStream else { return nil }
        // Fast O(1) rejection for `(<div />)` / `(<>...</>)`: an arrow param list cannot start with `<`.
        if stream.tag(at: openParenPos + 1) == .lt {
            return nil
        }
        stream.ensure(through: openParenPos)
        var scanLexer = stream.lexer
        scanLexer.restore(stream.spans[openParenPos].end)

        var depth = 1
        var prevTokens: [Token] = [stream.tokens[openParenPos]]
        while true {
            guard let (tok, _) = try? scanLexer.nextTokenWithStart(prevTokens: prevTokens) else {
                return nil
            }
            if tok.is(.eof) { return nil }
            if tok.is(.lParen) {
                depth += 1
                prevTokens.append(tok)
                continue
            }
            if tok.is(.rParen) {
                depth -= 1
                if depth == 0 {
                    return (tok.line, scanLexer.position)
                }
                prevTokens.append(tok)
                continue
            }
            if tok.is(.lt) && Self.canStartJSXAfter(prevTokens.last?.kind) {
                if Self.skipBalancedJSXElement(&scanLexer) {
                    prevTokens.append(Token(kind: .kwNull, line: scanLexer.currentLine, col: scanLexer.currentCol))
                    continue
                }
                return nil
            }
            prevTokens.append(tok)
        }
    }

    private static func canStartJSXAfter(_ prev: TokenKind?) -> Bool {
        guard let prev else { return true }
        switch prev {
        case .lParen, .lBracket, .lBrace, .comma, .colon, .question, .arrow,
             .assign, .andAnd, .orOr, .nullish, .bang, .semicolon,
             .kwReturn, .kwCase, .kwThrow:
            return true
        default:
            return false
        }
    }

    /// Lightweight byte-level balanced JSX element/fragment skipper used only during `(...) =>` lookahead.
    private static func skipBalancedJSXElement(_ lexer: inout Lexer) -> Bool {
        guard (try? lexer.skipJSXWhitespaceAndComments()) != nil else { return false }
        var isFragment = false
        if lexer.peekByte() == 62 /* '>' */ {
            lexer.consumeByte()
            isFragment = true
        } else {
            guard lexer.canStartJSXIdentifier(), (try? lexer.readJSXIdentifier()) != nil else {
                return false
            }
            // Skip `.Member` / `:ns`
            while let b = lexer.peekByte(), b == 46 || b == 58 {
                lexer.consumeByte()
                _ = try? lexer.skipJSXWhitespaceAndComments()
                guard (try? lexer.readJSXIdentifier()) != nil else { return false }
            }
            // Skip opening tag attributes until `>` or `/>`
            var selfClosing = false
            while true {
                guard (try? lexer.skipJSXWhitespaceAndComments()) != nil else { return false }
                guard let b = lexer.peekByte() else { return false }
                if b == 47 && lexer.peekByte(1) == 62 {
                    lexer.consumeByte(); lexer.consumeByte()
                    selfClosing = true
                    break
                }
                if b == 62 {
                    lexer.consumeByte()
                    break
                }
                if b == 123 { // `{ ... }`
                    lexer.consumeByte()
                    guard skipBalancedBraces(&lexer) else { return false }
                } else if b == 34 || b == 39 {
                    guard (try? lexer.readJSXString(quote: b)) != nil else { return false }
                } else if b == 60 { // nested `<...>` or TS type args `<T>`
                    lexer.consumeByte()
                    if !skipBalancedAngleOrJSX(&lexer) { return false }
                } else {
                    lexer.consumeByte()
                }
            }
            if selfClosing { return true }
        }
        // Children until matching `</...>`
        _ = isFragment
        while let b = lexer.peekByte() {
            if b == 60 {
                if lexer.peekByte(1) == 47 { // `</`
                    lexer.consumeByte(); lexer.consumeByte()
                    while let cb = lexer.peekByte() {
                        lexer.consumeByte()
                        if cb == 62 { return true }
                    }
                    return false
                }
                lexer.consumeByte()
                guard skipBalancedJSXElement(&lexer) else { return false }
            } else if b == 123 {
                lexer.consumeByte()
                guard skipBalancedBraces(&lexer) else { return false }
            } else {
                lexer.consumeByte()
            }
        }
        return false
    }

    private static func skipBalancedBraces(_ lexer: inout Lexer) -> Bool {
        var depth = 1
        while depth > 0 {
            guard let b = lexer.peekByte() else { return false }
            if b == 123 {
                depth += 1
                lexer.consumeByte()
            } else if b == 125 {
                depth -= 1
                lexer.consumeByte()
            } else if b == 34 || b == 39 {
                let q = lexer.consumeByte()
                while let sc = lexer.peekByte() {
                    if sc == 92 { lexer.consumeByte(); if !lexer.isAtEOF { lexer.consumeByte() } }
                    else if sc == q { lexer.consumeByte(); break }
                    else { lexer.consumeByte() }
                }
            } else if b == 47 && lexer.peekByte(1) == 47 {
                while let c = lexer.peekByte(), c != 10 && c != 13 { lexer.consumeByte() }
            } else if b == 47 && lexer.peekByte(1) == 42 {
                lexer.consumeByte(); lexer.consumeByte()
                while !lexer.isAtEOF {
                    if lexer.peekByte() == 42 && lexer.peekByte(1) == 47 {
                        lexer.consumeByte(); lexer.consumeByte()
                        break
                    }
                    lexer.consumeByte()
                }
            } else {
                lexer.consumeByte()
            }
        }
        return true
    }

    private static func skipBalancedAngleOrJSX(_ lexer: inout Lexer) -> Bool {
        var depth = 1
        while depth > 0 {
            guard let b = lexer.peekByte() else { return false }
            if b == 60 { depth += 1 }
            else if b == 62 { depth -= 1 }
            lexer.consumeByte()
        }
        return true
    }
}
