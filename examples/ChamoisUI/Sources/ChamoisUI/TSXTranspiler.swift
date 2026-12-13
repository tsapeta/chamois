import Foundation

enum TSXError: Error, CustomStringConvertible {
    case syntaxError(String, line: Int)

    var description: String {
        switch self {
        case .syntaxError(let msg, let line):
            return "TSX syntax error at line \(line): \(msg)"
        }
    }
}

/// Lightweight recursive-descent TSX -> TypeScript (`__h(...)`) transpiler.
/// Transforms JSX elements (`<VStack spacing={12}>...</VStack>`), self-closing tags,
/// fragments (`<>...</>`), and nested JSX expressions while leaving all TypeScript syntax intact.
struct TSXTranspiler {
    private let chars: [Character]
    private var pos: Int = 0
    private var line: Int = 1

    static func transpile(_ source: String) throws -> String {
        var parser = TSXTranspiler(source)
        return try parser.transformJS(stopAtBraceDepth: nil)
    }

    private init(_ source: String) {
        self.chars = Array(source)
    }

    private var isEOF: Bool { pos >= chars.count }

    private func peek(_ offset: Int = 0) -> Character? {
        let i = pos + offset
        return i < chars.count ? chars[i] : nil
    }

    @discardableResult
    private mutating func advance() -> Character {
        let c = chars[pos]
        pos += 1
        if c == "\n" { line += 1 }
        return c
    }

    private mutating func skipWhitespaceAndComments() {
        while !isEOF {
            let c = chars[pos]
            if c.isWhitespace {
                advance()
            } else if c == "/" && peek(1) == "/" {
                while !isEOF && chars[pos] != "\n" { advance() }
            } else if c == "/" && peek(1) == "*" {
                advance(); advance()
                while !isEOF && !(chars[pos] == "*" && peek(1) == "/") { advance() }
                if !isEOF { advance(); advance() }
            } else {
                break
            }
        }
    }

    private func isIdentStart(_ c: Character) -> Bool {
        c.isLetter || c == "_" || c == "$"
    }

    private func isIdentPart(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "$" || c == "-" || c == "."
    }

    private func canStartJSX(after lastSignificant: String) -> Bool {
        if lastSignificant.isEmpty { return true }
        switch lastSignificant {
        case "=", "(", "[", "{", ",", ":", "?", ";", "!", "&&", "||", "??", "=>",
             "return", "case", "throw", "yield", "await":
            return true
        default:
            return false
        }
    }

    private mutating func transformJS(stopAtBraceDepth: Int?) throws -> String {
        var out = ""
        var braceDepth = 0
        var lastToken = ""

        while !isEOF {
            let c = chars[pos]

            if let targetDepth = stopAtBraceDepth, c == "}" && braceDepth == targetDepth {
                return out
            }

            // Line comments
            if c == "/" && peek(1) == "/" {
                while !isEOF && chars[pos] != "\n" { out.append(advance()) }
                continue
            }
            // Block comments
            if c == "/" && peek(1) == "*" {
                out.append(advance()); out.append(advance())
                while !isEOF && !(chars[pos] == "*" && peek(1) == "/") { out.append(advance()) }
                if !isEOF { out.append(advance()); out.append(advance()) }
                continue
            }
            // String literals
            if c == "\"" || c == "'" {
                let quote = c
                out.append(advance())
                while !isEOF {
                    let ch = advance()
                    out.append(ch)
                    if ch == "\\" && !isEOF {
                        out.append(advance())
                    } else if ch == quote {
                        break
                    }
                }
                lastToken = "str"
                continue
            }
            // Template literals (supports `${ ... }` with nested JSX!)
            if c == "`" {
                out.append(advance())
                while !isEOF {
                    let ch = advance()
                    out.append(ch)
                    if ch == "\\" && !isEOF {
                        out.append(advance())
                    } else if ch == "$" && peek() == "{" {
                        out.append(advance())
                        let inner = try transformJS(stopAtBraceDepth: 0)
                        out.append(inner)
                        if !isEOF && chars[pos] == "}" {
                            out.append(advance())
                        }
                    } else if ch == "`" {
                        break
                    }
                }
                lastToken = "str"
                continue
            }

            // Potential JSX start: `<Tag` or `<>`
            if c == "<" && canStartJSX(after: lastToken) {
                if let next = peek(1), (isIdentStart(next) || next == ">") {
                    let jsxCode = try parseJSXElement()
                    out.append(jsxCode)
                    lastToken = ")"
                    continue
                }
            }

            if c == "{" {
                braceDepth += 1
                out.append(advance())
                lastToken = "{"
                continue
            }
            if c == "}" {
                braceDepth -= 1
                out.append(advance())
                lastToken = "}"
                continue
            }

            // Two-char expression-prefix operators
            if (c == "=" && peek(1) == ">") ||
               (c == "&" && peek(1) == "&") ||
               (c == "|" && peek(1) == "|") ||
               (c == "?" && peek(1) == "?") {
                let a = advance(); let b = advance()
                out.append(a); out.append(b)
                lastToken = "\(a)\(b)"
                continue
            }

            // Identifiers / keywords
            if isIdentStart(c) {
                var ident = ""
                while !isEOF && (chars[pos].isLetter || chars[pos].isNumber || chars[pos] == "_" || chars[pos] == "$") {
                    let ch = advance()
                    ident.append(ch)
                    out.append(ch)
                }
                lastToken = ident
                continue
            }

            // Numbers
            if c.isNumber {
                while !isEOF && (chars[pos].isNumber || chars[pos] == "." || chars[pos] == "_") {
                    out.append(advance())
                }
                lastToken = "num"
                continue
            }

            if c.isWhitespace {
                out.append(advance())
                continue
            }

            // Single punctuation char
            let ch = advance()
            out.append(ch)
            lastToken = String(ch)
        }
        return out
    }

    private mutating func parseJSXElement() throws -> String {
        let startLine = line
        guard !isEOF && chars[pos] == "<" else {
            throw TSXError.syntaxError("Expected '<'", line: startLine)
        }
        advance() // consume '<'

        // Fragment: `<>...</>`
        if peek() == ">" {
            advance()
            let children = try parseJSXChildren(closingTag: "")
            if children.isEmpty {
                return "__h(__Fragment, null)"
            }
            return "__h(__Fragment, null, \(children.joined(separator: ", ")))"
        }

        // Tag name
        var tagName = ""
        while !isEOF && isIdentPart(chars[pos]) {
            tagName.append(advance())
        }
        guard !tagName.isEmpty else {
            throw TSXError.syntaxError("Expected JSX tag name", line: startLine)
        }

        // Parse attributes
        var propsEntries: [String] = []
        while !isEOF {
            skipWhitespaceAndComments()
            if isEOF {
                throw TSXError.syntaxError("Unterminated opening tag <\(tagName)>", line: startLine)
            }
            if chars[pos] == "/" && peek(1) == ">" {
                advance(); advance()
                return emitCreateElement(tag: tagName, props: propsEntries, children: [])
            }
            if chars[pos] == ">" {
                advance()
                let children = try parseJSXChildren(closingTag: tagName)
                return emitCreateElement(tag: tagName, props: propsEntries, children: children)
            }
            // Spread attribute `{...expr}`
            if chars[pos] == "{" && peek(1) == "." && peek(2) == "." && peek(3) == "." {
                advance(); advance(); advance(); advance()
                let expr = try transformJS(stopAtBraceDepth: 0)
                guard !isEOF && chars[pos] == "}" else {
                    throw TSXError.syntaxError("Expected '}' closing spread attribute", line: line)
                }
                advance()
                propsEntries.append("...\(expr.trimmingCharacters(in: .whitespacesAndNewlines))")
                continue
            }
            // Attribute name
            var attrName = ""
            while !isEOF && (chars[pos].isLetter || chars[pos].isNumber || chars[pos] == "_" || chars[pos] == "$" || chars[pos] == "-") {
                attrName.append(advance())
            }
            guard !attrName.isEmpty else {
                throw TSXError.syntaxError("Unexpected character '\(chars[pos])' in <\(tagName)>", line: line)
            }
            skipWhitespaceAndComments()
            let propKey = attrName.contains("-") ? "\"\(attrName)\"" : attrName
            if !isEOF && chars[pos] == "=" {
                advance()
                skipWhitespaceAndComments()
                guard !isEOF else {
                    throw TSXError.syntaxError("Expected attribute value for \(attrName)", line: line)
                }
                if chars[pos] == "\"" || chars[pos] == "'" {
                    let quote = advance()
                    var strVal = ""
                    while !isEOF {
                        let ch = advance()
                        if ch == quote { break }
                        if ch == "\\" && !isEOF {
                            strVal.append(ch)
                            strVal.append(advance())
                        } else {
                            strVal.append(ch)
                        }
                    }
                    propsEntries.append("\(propKey): \(jsStringLiteral(strVal))")
                } else if chars[pos] == "{" {
                    advance()
                    let expr = try transformJS(stopAtBraceDepth: 0)
                    guard !isEOF && chars[pos] == "}" else {
                        throw TSXError.syntaxError("Expected '}' after attribute expression for \(attrName)", line: line)
                    }
                    advance()
                    propsEntries.append("\(propKey): (\(expr.trimmingCharacters(in: .whitespacesAndNewlines)))")
                } else {
                    throw TSXError.syntaxError("Attribute value for \(attrName) must be string or {expr}", line: line)
                }
            } else {
                // Boolean shorthand attribute (`<Toggle isOn />`)
                propsEntries.append("\(propKey): true")
            }
        }
        throw TSXError.syntaxError("Unterminated JSX tag <\(tagName)>", line: startLine)
    }

    private mutating func parseJSXChildren(closingTag: String) throws -> [String] {
        var children: [String] = []
        var textBuf = ""

        func flushText() {
            guard !textBuf.isEmpty else { return }
            let cleaned = cleanJSXText(textBuf)
            textBuf = ""
            if !cleaned.isEmpty {
                children.append(jsStringLiteral(cleaned))
            }
        }

        while !isEOF {
            let c = chars[pos]
            if c == "<" && peek(1) == "/" {
                flushText()
                advance(); advance() // consume '</'
                var closeName = ""
                while !isEOF && chars[pos] != ">" && !chars[pos].isWhitespace {
                    closeName.append(advance())
                }
                skipWhitespaceAndComments()
                guard !isEOF && chars[pos] == ">" else {
                    throw TSXError.syntaxError("Expected '>' in closing tag </\(closeName)>", line: line)
                }
                advance()
                if closeName != closingTag {
                    let expected = closingTag.isEmpty ? "</>" : "</\(closingTag)>"
                    throw TSXError.syntaxError("Mismatched closing tag </\(closeName)>, expected \(expected)", line: line)
                }
                return children
            }
            if c == "<" {
                flushText()
                let child = try parseJSXElement()
                children.append(child)
                continue
            }
            if c == "{" {
                flushText()
                advance() // consume '{'
                let expr = try transformJS(stopAtBraceDepth: 0)
                guard !isEOF && chars[pos] == "}" else {
                    throw TSXError.syntaxError("Expected '}' closing JSX child expression", line: line)
                }
                advance()
                let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
                // Skip JSX comments (`{/* comment */}`) and empty expressions
                if !trimmed.isEmpty && !(trimmed.hasPrefix("/*") && trimmed.hasSuffix("*/")) {
                    children.append("(\(trimmed))")
                }
                continue
            }
            textBuf.append(advance())
        }
        let expected = closingTag.isEmpty ? "</>" : "</\(closingTag)>"
        throw TSXError.syntaxError("Missing closing tag \(expected)", line: line)
    }

    private func emitCreateElement(tag: String, props: [String], children: [String]) -> String {
        // Built-in SwiftUI primitives and custom function components:
        // If the tag starts with lowercase, pass as string; if Uppercase, check if it's a built-in
        // primitive (resolved via `__tag(Name)` or string) or a user JS function component.
        // We emit `__tag("Name", typeof Name === "function" ? Name : "Name")`? Even simpler:
        // Built-in SwiftUI components (`VStack`, `Text`, `Button`, ...) are defined as string constants
        // in the ChamoisUI runtime (`const VStack = "VStack";`), so ANY Uppercase tag works as a JS identifier!
        let tagExpr = tag.first?.isLowercase == true ? jsStringLiteral(tag) : tag
        let propsExpr = props.isEmpty ? "null" : "{ \(props.joined(separator: ", ")) }"
        if children.isEmpty {
            return "__h(\(tagExpr), \(propsExpr))"
        }
        return "__h(\(tagExpr), \(propsExpr), \(children.joined(separator: ", ")))"
    }

    private func cleanJSXText(_ raw: String) -> String {
        // Collapse newline + indentation whitespace the same way React/Babel JSX does.
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count == 1 {
            return raw.trimmingCharacters(in: .whitespaces).isEmpty ? "" : raw
        }
        var kept: [String] = []
        for (idx, line) in lines.enumerated() {
            var s = String(line)
            if idx > 0 { s = String(s.drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" })) }
            if idx < lines.count - 1 {
                while let last = s.last, last == " " || last == "\t" || last == "\r" { s.removeLast() }
            }
            if !s.isEmpty { kept.append(s) }
        }
        return kept.joined(separator: " ")
    }

    private func jsStringLiteral(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        out += "\""
        return out
    }
}
