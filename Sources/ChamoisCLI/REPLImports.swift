import Foundation

/// Rewrites top-level ES module `import` declarations in REPL input into `await import(...)`
/// statements that bind imported values onto `globalThis`, so static `import` works smoothly
/// across interactive REPL lines (including TypeScript `import type` erasure and trailing code).
enum REPLImports {
    struct RewriteResult {
        /// Rewritten `await import(...)` + `globalThis.<name> = ...` statements.
        let importStatements: [String]
        /// Any remaining JS/TS code following the leading `import` declarations.
        let trailingCode: String
        /// True when at least one `import` declaration (including `import type`) was rewritten.
        let hadImports: Bool
    }

    /// Attempts to rewrite one or more leading top-level `import` declarations in `source`.
    /// Returns `nil` if `source` does not begin with a valid static `import` declaration (for
    /// example dynamic `import(...)`, `import.meta`, or malformed syntax left to the compiler).
    static func rewrite(_ source: String) -> RewriteResult? {
        var scanner = Scanner(source)
        var statements: [String] = []
        var importIndex = 0
        var hadImports = false

        while true {
            scanner.skipWhitespaceAndComments()
            let saved = scanner.index
            guard scanner.consumeKeyword("import") else {
                break
            }
            scanner.skipHorizontalSpaceAndComments()
            // Do not intercept dynamic `import(...)` or `import.meta`
            if let next = scanner.peek(), next == "(" || next == "." {
                scanner.index = saved
                break
            }

            guard let parsed = parseImportDeclaration(&scanner, tempName: "__ch_imp_\(importIndex)") else {
                // Malformed import declaration: bail out if we haven't matched anything yet so the
                // real compiler produces a normal syntax error with source caret.
                if !hadImports {
                    return nil
                }
                scanner.index = saved
                break
            }

            hadImports = true
            if !parsed.isEmpty {
                statements.append(parsed)
                importIndex += 1
            }

            // Consume optional trailing semicolons between consecutive imports
            scanner.skipWhitespaceAndComments()
            while scanner.peek() == ";" {
                scanner.advance()
                scanner.skipWhitespaceAndComments()
            }
        }

        guard hadImports else { return nil }
        let trailing = scanner.remaining().trimmingCharacters(in: .whitespacesAndNewlines)
        return RewriteResult(importStatements: statements, trailingCode: trailing, hadImports: true)
    }

    private struct NamedSpec {
        let imported: String
        let local: String
        let isTypeOnly: Bool
    }

    private static func parseImportDeclaration(_ sc: inout Scanner, tempName: String) -> String? {
        sc.skipWhitespaceAndComments()

        // 1. Side-effect import: `import "spec"` / `import 'spec'`
        if let q = sc.peek(), q == "\"" || q == "'" {
            guard let spec = sc.readStringLiteral() else { return nil }
            skipImportAttributes(&sc)
            sc.consumeOptionalSemicolon()
            return "await import(\(spec.raw));"
        }

        // 2. TypeScript type-only import: `import type ... from "spec"`
        var isWholeTypeOnly = false
        let beforeType = sc.index
        if sc.consumeKeyword("type") {
            sc.skipWhitespaceAndComments()
            if let ch = sc.peek(), ch == "{" || ch == "*" || isIdentStart(ch) {
                // Distinguish `import type from "x"` / `import type, { a } from "x"` (default binding named `type`)
                // from `import type Foo from "x"` / `import type { Foo } from "x"` / `import type * as T from "x"`.
                let afterType = sc.index
                if sc.consumeKeyword("from") {
                    sc.index = beforeType
                } else {
                    sc.index = afterType
                    isWholeTypeOnly = true
                }
            } else {
                sc.index = beforeType
            }
        }

        var defaultLocal: String? = nil
        var namespaceLocal: String? = nil
        var namedSpecs: [NamedSpec] = []

        sc.skipWhitespaceAndComments()
        guard let first = sc.peek() else { return nil }

        if first == "*" {
            sc.advance()
            sc.skipWhitespaceAndComments()
            guard sc.consumeKeyword("as") else { return nil }
            sc.skipWhitespaceAndComments()
            guard let local = sc.readIdentifier() else { return nil }
            namespaceLocal = local
        } else if first == "{" {
            guard let specs = parseNamedList(&sc) else { return nil }
            namedSpecs = specs
        } else if isIdentStart(first) {
            guard let defName = sc.readIdentifier() else { return nil }
            defaultLocal = defName
            sc.skipWhitespaceAndComments()
            if sc.peek() == "," {
                sc.advance()
                sc.skipWhitespaceAndComments()
                guard let afterComma = sc.peek() else { return nil }
                if afterComma == "*" {
                    sc.advance()
                    sc.skipWhitespaceAndComments()
                    guard sc.consumeKeyword("as") else { return nil }
                    sc.skipWhitespaceAndComments()
                    guard let local = sc.readIdentifier() else { return nil }
                    namespaceLocal = local
                } else if afterComma == "{" {
                    guard let specs = parseNamedList(&sc) else { return nil }
                    namedSpecs = specs
                } else {
                    return nil
                }
            }
        } else {
            return nil
        }

        sc.skipWhitespaceAndComments()
        guard sc.consumeKeyword("from") else { return nil }
        sc.skipWhitespaceAndComments()
        guard let spec = sc.readStringLiteral() else { return nil }
        skipImportAttributes(&sc)
        sc.consumeOptionalSemicolon()

        if isWholeTypeOnly {
            return ""
        }

        let runtimeNamed = namedSpecs.filter { !$0.isTypeOnly }
        if defaultLocal == nil && namespaceLocal == nil && runtimeNamed.isEmpty {
            // e.g. `import { type Foo, type Bar } from './types.ts'`
            return ""
        }

        var parts: [String] = ["const \(tempName) = await import(\(spec.raw));"]
        if let defName = defaultLocal {
            parts.append("globalThis.\(defName) = \(tempName).default;")
        }
        if let nsName = namespaceLocal {
            parts.append("globalThis.\(nsName) = \(tempName);")
        }
        for item in runtimeNamed {
            let escapedKey = jsQuote(item.imported)
            let escapedSpec = jsQuote(spec.decoded)
            parts.append(
                "if (!(\(escapedKey) in \(tempName))) { throw new SyntaxError(\"The requested module \" + \(escapedSpec) + \" does not provide an export named \" + \(escapedKey)); }"
            )
            parts.append("globalThis.\(item.local) = \(tempName)[\(escapedKey)];")
        }
        return parts.joined(separator: " ")
    }

    private static func parseNamedList(_ sc: inout Scanner) -> [NamedSpec]? {
        guard sc.peek() == "{" else { return nil }
        sc.advance()
        var out: [NamedSpec] = []

        while true {
            sc.skipWhitespaceAndComments()
            guard let ch = sc.peek() else { return nil }
            if ch == "}" {
                sc.advance()
                return out
            }

            // Optional TS `type` modifier on an individual specifier: `{ type Foo, type Bar as Baz }`
            var itemTypeOnly = false
            let beforeItem = sc.index
            if sc.consumeKeyword("type") {
                sc.skipWhitespaceAndComments()
                if let nextCh = sc.peek(), nextCh != "," && nextCh != "}" {
                    let afterType = sc.index
                    if sc.consumeKeyword("as") {
                        // `{ type as t }` -> real import named `type`!
                        sc.index = beforeItem
                    } else {
                        sc.index = afterType
                        itemTypeOnly = true
                    }
                } else {
                    // `{ type }` or `{ type, ... }` -> real import named `type`!
                    sc.index = beforeItem
                }
            }

            sc.skipWhitespaceAndComments()
            let importedName: String
            var mustHaveAlias = false
            if let q = sc.peek(), q == "\"" || q == "'" {
                guard let lit = sc.readStringLiteral() else { return nil }
                importedName = lit.decoded
                mustHaveAlias = true
            } else if let ident = sc.readIdentifier() {
                importedName = ident
            } else {
                return nil
            }

            sc.skipWhitespaceAndComments()
            let localName: String
            if sc.consumeKeyword("as") {
                sc.skipWhitespaceAndComments()
                guard let alias = sc.readIdentifier() else { return nil }
                localName = alias
            } else {
                if mustHaveAlias { return nil }
                localName = importedName
            }

            out.append(NamedSpec(imported: importedName, local: localName, isTypeOnly: itemTypeOnly))
            sc.skipWhitespaceAndComments()
            if sc.peek() == "," {
                sc.advance()
                continue
            }
            if sc.peek() == "}" {
                sc.advance()
                return out
            }
            return nil
        }
    }

    private static func skipImportAttributes(_ sc: inout Scanner) {
        let saved = sc.index
        sc.skipWhitespaceAndComments()
        if sc.consumeKeyword("with") || sc.consumeKeyword("assert") {
            sc.skipWhitespaceAndComments()
            if sc.peek() == "{" {
                var depth = 0
                while let ch = sc.peek() {
                    if ch == "\"" || ch == "'" {
                        _ = sc.readStringLiteral()
                        continue
                    }
                    sc.advance()
                    if ch == "{" { depth += 1 }
                    else if ch == "}" {
                        depth -= 1
                        if depth == 0 { return }
                    }
                }
            }
        }
        sc.index = saved
    }

    private static func isIdentStart(_ ch: Character) -> Bool {
        ch.isLetter || ch == "_" || ch == "$"
    }

    private static func isIdentPart(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "$"
    }

    private static func jsQuote(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        out += "\""
        return out
    }

    private struct Scanner {
        let chars: [Character]
        var index: Int = 0

        init(_ s: String) {
            self.chars = Array(s)
        }

        func peek() -> Character? {
            index < chars.count ? chars[index] : nil
        }

        mutating func advance() {
            if index < chars.count { index += 1 }
        }

        func remaining() -> String {
            index < chars.count ? String(chars[index...]) : ""
        }

        mutating func skipHorizontalSpaceAndComments() {
            while index < chars.count {
                let c = chars[index]
                if c == " " || c == "\t" {
                    index += 1
                    continue
                }
                if c == "/" && index + 1 < chars.count && chars[index + 1] == "*" {
                    index += 2
                    while index + 1 < chars.count && !(chars[index] == "*" && chars[index + 1] == "/") {
                        index += 1
                    }
                    index = min(chars.count, index + 2)
                    continue
                }
                break
            }
        }

        mutating func skipWhitespaceAndComments() {
            while index < chars.count {
                let c = chars[index]
                if c == " " || c == "\t" || c == "\n" || c == "\r" {
                    index += 1
                    continue
                }
                if c == "/" && index + 1 < chars.count && chars[index + 1] == "/" {
                    index += 2
                    while index < chars.count && chars[index] != "\n" { index += 1 }
                    continue
                }
                if c == "/" && index + 1 < chars.count && chars[index + 1] == "*" {
                    index += 2
                    while index + 1 < chars.count && !(chars[index] == "*" && chars[index + 1] == "/") {
                        index += 1
                    }
                    index = min(chars.count, index + 2)
                    continue
                }
                break
            }
        }

        mutating func consumeKeyword(_ kw: String) -> Bool {
            let kwChars = Array(kw)
            guard index + kwChars.count <= chars.count else { return false }
            for k in 0..<kwChars.count {
                if chars[index + k] != kwChars[k] { return false }
            }
            let after = index + kwChars.count
            if after < chars.count && REPLImports.isIdentPart(chars[after]) {
                return false
            }
            index = after
            return true
        }

        mutating func readIdentifier() -> String? {
            guard index < chars.count, REPLImports.isIdentStart(chars[index]) else { return nil }
            let start = index
            index += 1
            while index < chars.count && REPLImports.isIdentPart(chars[index]) {
                index += 1
            }
            return String(chars[start..<index])
        }

        mutating func readStringLiteral() -> (raw: String, decoded: String)? {
            guard index < chars.count else { return nil }
            let quote = chars[index]
            guard quote == "\"" || quote == "'" else { return nil }
            let start = index
            index += 1
            var decoded = ""
            while index < chars.count {
                let c = chars[index]
                if c == "\n" || c == "\r" { return nil }
                if c == "\\" {
                    index += 1
                    guard index < chars.count else { return nil }
                    let esc = chars[index]
                    index += 1
                    switch esc {
                    case "n": decoded.append("\n")
                    case "r": decoded.append("\r")
                    case "t": decoded.append("\t")
                    case "\\": decoded.append("\\")
                    case "'": decoded.append("'")
                    case "\"": decoded.append("\"")
                    default: decoded.append(esc)
                    }
                    continue
                }
                if c == quote {
                    index += 1
                    let raw = String(chars[start..<index])
                    return (raw, decoded)
                }
                decoded.append(c)
                index += 1
            }
            return nil
        }

        mutating func consumeOptionalSemicolon() {
            skipHorizontalSpaceAndComments()
            if peek() == ";" {
                advance()
            }
        }
    }
}
