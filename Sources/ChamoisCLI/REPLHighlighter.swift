import Foundation

/// Resilient, zero-dependency JS/TS syntax highlighter, bracket matcher, and indentation helper
/// designed for live interactive editing of partial/unterminated REPL input.
enum REPLHighlighter {
    private static let jsKeywords: Set<String> = [
        "async", "await", "break", "case", "catch", "class", "const", "continue",
        "debugger", "default", "delete", "do", "else", "export", "extends",
        "finally", "for", "from", "function", "if", "import", "in", "instanceof",
        "let", "new", "of", "return", "static", "super", "switch", "this",
        "throw", "try", "typeof", "var", "void", "while", "with", "yield",
    ]

    private static let tsKeywords: Set<String> = [
        "abstract", "as", "asserts", "declare", "enum", "implements", "infer",
        "interface", "is", "keyof", "namespace", "override", "private",
        "protected", "public", "readonly", "satisfies", "type",
        "any", "bigint", "boolean", "never", "number", "object", "string",
        "symbol", "unknown",
    ]

    private static let literalKeywords: Set<String> = [
        "true", "false", "null", "undefined", "NaN", "Infinity",
    ]

    static let knownCommandNames: Set<String> = [
        "aot", "bc", "bench", "c", "clear", "exit", "fuel", "gc",
        "heap-limit", "help", "jit", "load", "preview", "quit", "reset",
        "restore", "save", "snap", "snaps", "stats", "time", "ts", "undo",
    ]

    private static let reset = "\u{1B}[0m"
    private static let cKeyword = "\u{1B}[35m"       // magenta
    private static let cTSKeyword = "\u{1B}[36m"     // cyan
    private static let cLiteral = "\u{1B}[33m"       // yellow/amber
    private static let cString = "\u{1B}[32m"        // green
    private static let cTemplateDelim = "\u{1B}[93m" // bright yellow
    private static let cRegex = "\u{1B}[91m"         // bright red
    private static let cComment = "\u{1B}[90m"       // dim gray
    private static let cCall = "\u{1B}[94m"          // bright blue
    private static let cProp = "\u{1B}[36m"          // cyan
    private static let cDotCmd = "\u{1B}[1;91m"      // bold bright red
    private static let cBracketMatch = "\u{1B}[1;4;33m" // bold underline yellow
    private static let cBracketBad = "\u{1B}[1;31m"     // bold red

    private enum TokenSpanKind {
        case plain
        case keyword
        case tsKeyword
        case literal
        case string
        case templateDelim
        case regex
        case comment
        case call
        case prop
        case dotCommand
        case bracket
    }

    private struct Span {
        let start: Int
        let end: Int
        let kind: TokenSpanKind
    }

    /// Highlights a (potentially multi-line) JS/TS input string and splits the output into one
    /// ANSI-styled string per line. When `useColor` is `false`, returns plain lines untouched.
    static func highlight(
        _ text: String,
        cursor: Int? = nil,
        tsMode: Bool = false,
        useColor: Bool = true
    ) -> [String] {
        let chars = Array(text)
        guard useColor else {
            return splitPlainLines(chars)
        }
        guard !chars.isEmpty else {
            return [""]
        }

        let (spans, bracketPairs, unmatchedBrackets) = scan(chars: chars, tsMode: tsMode)

        // Determine matching (or unmatched) bracket highlight indices around cursor.
        var matchHighlights: Set<Int> = []
        var badHighlights: Set<Int> = []
        if let cursor {
            let probeIndices = [cursor, cursor - 1].filter { $0 >= 0 && $0 < chars.count }
            for idx in probeIndices {
                if let partner = bracketPairs[idx] {
                    matchHighlights.insert(idx)
                    matchHighlights.insert(partner)
                    break
                } else if unmatchedBrackets.contains(idx) {
                    badHighlights.insert(idx)
                    break
                }
            }
        }

        // Paint each character index with its ANSI prefix, splitting on '\n' so every line is
        // self-contained and resets cleanly at EOL.
        var perCharStyle = Array<String>(repeating: "", count: chars.count)
        for span in spans {
            let code: String
            switch span.kind {
            case .plain, .bracket: code = ""
            case .keyword: code = cKeyword
            case .tsKeyword: code = cTSKeyword
            case .literal: code = cLiteral
            case .string: code = cString
            case .templateDelim: code = cTemplateDelim
            case .regex: code = cRegex
            case .comment: code = cComment
            case .call: code = cCall
            case .prop: code = cProp
            case .dotCommand: code = cDotCmd
            }
            if !code.isEmpty {
                for i in span.start..<span.end {
                    perCharStyle[i] = code
                }
            }
        }
        for idx in matchHighlights {
            perCharStyle[idx] = cBracketMatch
        }
        for idx in badHighlights {
            perCharStyle[idx] = cBracketBad
        }

        var lines: [String] = []
        var current = ""
        var activeStyle = ""
        for i in 0..<chars.count {
            let ch = chars[i]
            if ch == "\n" {
                if !activeStyle.isEmpty {
                    current += reset
                    activeStyle = ""
                }
                lines.append(current)
                current = ""
                continue
            }
            let style = perCharStyle[i]
            if style != activeStyle {
                if !activeStyle.isEmpty {
                    current += reset
                }
                if !style.isEmpty {
                    current += style
                }
                activeStyle = style
            }
            current.append(ch)
        }
        if !activeStyle.isEmpty {
            current += reset
        }
        lines.append(current)
        return lines
    }

    /// Computes how many indentation levels (open `(`, `[`, `{`) are active up to `cursor`.
    static func indentDepth(in text: String, upTo cursor: Int) -> Int {
        let chars = Array(text)
        let limit = min(max(0, cursor), chars.count)
        guard limit > 0 else { return 0 }
        let prefix = Array(chars[0..<limit])
        var depth = 0
        var i = 0
        var inTemplate = false
        var templateDepthStack: [Int] = []

        while i < prefix.count {
            let c = prefix[i]
            if inTemplate {
                if c == "\\" {
                    i += 2
                    continue
                }
                if c == "`" {
                    inTemplate = false
                    i += 1
                    continue
                }
                if c == "$" && i + 1 < prefix.count && prefix[i + 1] == "{" {
                    templateDepthStack.append(depth)
                    depth += 1
                    inTemplate = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if c == "/" && i + 1 < prefix.count && prefix[i + 1] == "/" {
                i += 2
                while i < prefix.count && prefix[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < prefix.count && prefix[i + 1] == "*" {
                i += 2
                while i + 1 < prefix.count && !(prefix[i] == "*" && prefix[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            if c == "'" || c == "\"" {
                let q = c
                i += 1
                while i < prefix.count {
                    if prefix[i] == "\\" { i += 2; continue }
                    if prefix[i] == q || prefix[i] == "\n" { i += 1; break }
                    i += 1
                }
                continue
            }
            if c == "`" {
                inTemplate = true
                i += 1
                continue
            }
            switch c {
            case "(", "[", "{":
                depth += 1
            case ")", "]", "}":
                depth = max(0, depth - 1)
                if c == "}", let expected = templateDepthStack.last, depth == expected {
                    templateDepthStack.removeLast()
                    inTemplate = true
                }
            default:
                break
            }
            i += 1
        }
        return depth
    }

    // MARK: - Single-Pass Resilient Scanner

    private static func splitPlainLines(_ chars: [Character]) -> [String] {
        var lines: [String] = []
        var cur = ""
        for ch in chars {
            if ch == "\n" {
                lines.append(cur)
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        lines.append(cur)
        return lines
    }

    private static func scan(
        chars: [Character],
        tsMode: Bool
    ) -> (spans: [Span], pairs: [Int: Int], unmatched: Set<Int>) {
        let n = chars.count
        var spans: [Span] = []
        var pairs: [Int: Int] = [:]
        var unmatched: Set<Int> = []
        var openStack: [(ch: Character, idx: Int)] = []
        var templateBraceStack: [Int] = []
        var inTemplate = false

        // Track whether a '/' starts a regex literal vs division.
        var regexAllowed = true
        var prevWasDot = false

        var i = 0

        // Slash command (or legacy dot command) at start of input: `/cmd ...` or `.cmd ...`
        // Guarded so regex literals (`/foo/g`, `/^a/`) and comments (`//`, `/*`) keep normal highlighting.
        var firstNonSpace = 0
        while firstNonSpace < n && (chars[firstNonSpace] == " " || chars[firstNonSpace] == "\t") {
            firstNonSpace += 1
        }
        if firstNonSpace < n && (chars[firstNonSpace] == "/" || chars[firstNonSpace] == ".") {
            let prefixChar = chars[firstNonSpace]
            var j = firstNonSpace + 1
            if prefixChar == "/" && j == n {
                spans.append(Span(start: firstNonSpace, end: j, kind: .dotCommand))
                i = j
                regexAllowed = true
            } else if j < n && chars[j].isASCII && chars[j].isLetter {
                while j < n && chars[j].isASCII && (chars[j].isLetter || chars[j] == "-") { j += 1 }
                if j == n || chars[j] == " " || chars[j] == "\t" {
                    // For `/word ...`, avoid coloring as command if a later `/` closes a regex literal on a non-command word.
                    let word = String(chars[(firstNonSpace + 1)..<j])
                    let isKnown = REPLHighlighter.knownCommandNames.contains(word)
                    let hasLaterSlash = prefixChar == "/" && chars[j..<n].contains("/")
                    if isKnown || !hasLaterSlash {
                        spans.append(Span(start: firstNonSpace, end: j, kind: .dotCommand))
                        i = j
                        regexAllowed = true
                    }
                }
            }
        }

        while i < n {
            let c = chars[i]

            if inTemplate {
                let start = i
                while i < n {
                    let tc = chars[i]
                    if tc == "\\" {
                        i = min(n, i + 2)
                        continue
                    }
                    if tc == "`" {
                        i += 1
                        spans.append(Span(start: start, end: i, kind: .string))
                        inTemplate = false
                        regexAllowed = false
                        prevWasDot = false
                        break
                    }
                    if tc == "$" && i + 1 < n && chars[i + 1] == "{" {
                        if i > start {
                            spans.append(Span(start: start, end: i, kind: .string))
                        }
                        spans.append(Span(start: i, end: i + 2, kind: .templateDelim))
                        openStack.append(("{", i + 1))
                        templateBraceStack.append(openStack.count - 1)
                        inTemplate = false
                        regexAllowed = true
                        prevWasDot = false
                        i += 2
                        break
                    }
                    i += 1
                }
                if inTemplate && i == n && i > start {
                    spans.append(Span(start: start, end: n, kind: .string))
                }
                continue
            }

            // Whitespace
            if c == " " || c == "\t" || c == "\n" || c == "\r" {
                i += 1
                continue
            }

            // Line comment
            if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                let start = i
                i += 2
                while i < n && chars[i] != "\n" { i += 1 }
                spans.append(Span(start: start, end: i, kind: .comment))
                continue
            }

            // Block comment
            if c == "/" && i + 1 < n && chars[i + 1] == "*" {
                let start = i
                i += 2
                while i < n {
                    if chars[i] == "*" && i + 1 < n && chars[i + 1] == "/" {
                        i += 2
                        break
                    }
                    i += 1
                }
                spans.append(Span(start: start, end: i, kind: .comment))
                continue
            }

            // String literal
            if c == "'" || c == "\"" {
                let quote = c
                let start = i
                i += 1
                while i < n {
                    if chars[i] == "\\" {
                        i = min(n, i + 2)
                        continue
                    }
                    if chars[i] == quote {
                        i += 1
                        break
                    }
                    if chars[i] == "\n" {
                        break
                    }
                    i += 1
                }
                spans.append(Span(start: start, end: i, kind: .string))
                regexAllowed = false
                prevWasDot = false
                continue
            }

            // Template literal start
            if c == "`" {
                spans.append(Span(start: i, end: i + 1, kind: .string))
                inTemplate = true
                i += 1
                continue
            }

            // Regex literal
            if c == "/" && regexAllowed {
                let start = i
                i += 1
                var inCharClass = false
                var closed = false
                while i < n {
                    let rc = chars[i]
                    if rc == "\n" { break }
                    if rc == "\\" {
                        i = min(n, i + 2)
                        continue
                    }
                    if rc == "[" {
                        inCharClass = true
                    } else if rc == "]" {
                        inCharClass = false
                    } else if rc == "/" && !inCharClass {
                        i += 1
                        closed = true
                        break
                    }
                    i += 1
                }
                if closed {
                    while i < n && chars[i].isLetter { i += 1 }
                }
                spans.append(Span(start: start, end: i, kind: .regex))
                regexAllowed = false
                prevWasDot = false
                continue
            }

            // Number / BigInt literal
            if c.isASCII && c.isNumber || (c == "." && i + 1 < n && chars[i + 1].isASCII && chars[i + 1].isNumber) {
                let start = i
                if c == "0" && i + 1 < n && (chars[i + 1] == "x" || chars[i + 1] == "X" || chars[i + 1] == "b" || chars[i + 1] == "B" || chars[i + 1] == "o" || chars[i + 1] == "O") {
                    i += 2
                    while i < n && (chars[i].isHexDigit || chars[i] == "_") { i += 1 }
                } else {
                    while i < n && (chars[i].isNumber || chars[i] == "_") { i += 1 }
                    if i < n && chars[i] == "." {
                        i += 1
                        while i < n && (chars[i].isNumber || chars[i] == "_") { i += 1 }
                    }
                    if i < n && (chars[i] == "e" || chars[i] == "E") {
                        i += 1
                        if i < n && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                        while i < n && (chars[i].isNumber || chars[i] == "_") { i += 1 }
                    }
                }
                if i < n && chars[i] == "n" { i += 1 }
                spans.append(Span(start: start, end: i, kind: .literal))
                regexAllowed = false
                prevWasDot = false
                continue
            }

            // Identifier / keyword
            if isIdentStart(c) {
                let start = i
                i += 1
                while i < n && isIdentPart(chars[i]) { i += 1 }
                let word = String(chars[start..<i])

                var look = i
                while look < n && (chars[look] == " " || chars[look] == "\t") { look += 1 }
                let followedByParen = look < n && chars[look] == "("

                if prevWasDot {
                    spans.append(Span(start: start, end: i, kind: followedByParen ? .call : .prop))
                    regexAllowed = false
                } else if literalKeywords.contains(word) {
                    spans.append(Span(start: start, end: i, kind: .literal))
                    regexAllowed = false
                } else if jsKeywords.contains(word) {
                    spans.append(Span(start: start, end: i, kind: .keyword))
                    regexAllowed = word != "this" && word != "super"
                } else if tsMode && tsKeywords.contains(word) {
                    spans.append(Span(start: start, end: i, kind: .tsKeyword))
                    regexAllowed = false
                } else if followedByParen {
                    spans.append(Span(start: start, end: i, kind: .call))
                    regexAllowed = false
                } else {
                    regexAllowed = false
                }
                prevWasDot = false
                continue
            }

            // Brackets
            if c == "(" || c == "[" || c == "{" {
                openStack.append((c, i))
                regexAllowed = true
                prevWasDot = false
                i += 1
                continue
            }
            if c == ")" || c == "]" || c == "}" {
                let expectedOpen: Character = (c == ")") ? "(" : (c == "]" ? "[" : "{")
                if let top = openStack.last, top.ch == expectedOpen {
                    let topStackIndex = openStack.count - 1
                    openStack.removeLast()
                    pairs[top.idx] = i
                    pairs[i] = top.idx
                    if c == "}", let tmplIdx = templateBraceStack.last, tmplIdx == topStackIndex {
                        templateBraceStack.removeLast()
                        spans.append(Span(start: i, end: i + 1, kind: .templateDelim))
                        inTemplate = true
                    }
                } else {
                    unmatched.insert(i)
                }
                regexAllowed = (c == "}")
                prevWasDot = false
                i += 1
                continue
            }

            if c == "." {
                prevWasDot = true
                regexAllowed = false
                i += 1
                continue
            }

            // Operators / punctuation
            prevWasDot = false
            switch c {
            case "+", "-":
                if i + 1 < n && chars[i + 1] == c {
                    // ++ / -- keep regexAllowed as-is
                    i += 2
                } else {
                    regexAllowed = true
                    i += 1
                }
            default:
                regexAllowed = true
                i += 1
            }
        }

        for leftover in openStack {
            unmatched.insert(leftover.idx)
        }

        return (spans, pairs, unmatched)
    }

    private static func isIdentStart(_ ch: Character) -> Bool {
        ch.isLetter || ch == "_" || ch == "$" || ch == "#"
    }

    private static func isIdentPart(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "$"
    }
}
