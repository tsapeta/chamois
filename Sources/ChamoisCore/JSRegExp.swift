import CChamoisABI
import Foundation

public struct JSRegExpFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let hasIndices  = JSRegExpFlags(rawValue: 1 << 0) // d
    public static let global      = JSRegExpFlags(rawValue: 1 << 1) // g
    public static let ignoreCase  = JSRegExpFlags(rawValue: 1 << 2) // i
    public static let multiline   = JSRegExpFlags(rawValue: 1 << 3) // m
    public static let dotAll      = JSRegExpFlags(rawValue: 1 << 4) // s
    public static let unicode     = JSRegExpFlags(rawValue: 1 << 5) // u
    public static let unicodeSets = JSRegExpFlags(rawValue: 1 << 6) // v
    public static let sticky      = JSRegExpFlags(rawValue: 1 << 7) // y

    public var isUnicodeMode: Bool {
        contains(.unicode) || contains(.unicodeSets)
    }

    public static func parse(_ flags: String) throws -> JSRegExpFlags {
        var result: JSRegExpFlags = []
        for ch in flags {
            let bit: JSRegExpFlags
            switch ch {
            case "d": bit = .hasIndices
            case "g": bit = .global
            case "i": bit = .ignoreCase
            case "m": bit = .multiline
            case "s": bit = .dotAll
            case "u": bit = .unicode
            case "v": bit = .unicodeSets
            case "y": bit = .sticky
            default:
                throw JSRegExpError.invalidFlags(flags)
            }
            if result.contains(bit) {
                throw JSRegExpError.invalidFlags(flags)
            }
            result.insert(bit)
        }
        if result.contains(.unicode) && result.contains(.unicodeSets) {
            throw JSRegExpError.invalidFlags(flags)
        }
        return result
    }

    /// Canonical alphabetically sorted flag string ("dgimsuvy" order per ECMA-262).
    public var canonicalString: String {
        var out = ""
        out.reserveCapacity(8)
        if contains(.hasIndices)  { out.append("d") }
        if contains(.global)      { out.append("g") }
        if contains(.ignoreCase)  { out.append("i") }
        if contains(.multiline)   { out.append("m") }
        if contains(.dotAll)      { out.append("s") }
        if contains(.unicode)     { out.append("u") }
        if contains(.unicodeSets) { out.append("v") }
        if contains(.sticky)      { out.append("y") }
        return out
    }
}

public enum JSRegExpError: Error, CustomStringConvertible, Sendable {
    case invalidFlags(String)
    case invalidPattern(String)

    public var description: String {
        switch self {
        case .invalidFlags(let f):
            return "Invalid regular expression flags '\(f)'"
        case .invalidPattern(let msg):
            return "Invalid regular expression: \(msg)"
        }
    }
}

public struct JSRegExpNamedGroup: Sendable {
    public let name: String
    public let captureIndices: [Int]
}

public final class CompiledJSRegExp: @unchecked Sendable {
    public let pattern: String
    /// The pattern for `ch_re_compile` (`JSRegExpCompiler.nativePattern`).
    private let nativePattern: String
    public let flags: JSRegExpFlags
    /// The pattern for ICU, or nil until ICU must run a pattern that `ch_re_scan_simple` accepted.
    private var cachedICUPattern: String?
    private var cachedICURegex: NSRegularExpression?
    public let totalCaptures: Int
    public let namedGroups: [JSRegExpNamedGroup]
    private var cachedNativeRegex: OpaquePointer?
    private var nativeRegexChecked: Bool

    deinit {
        if let nr = cachedNativeRegex {
            ch_re_free(nr)
        }
    }

    public var peekNativeRegex: OpaquePointer? {
        cachedNativeRegex
    }

    public var isNativeRegexChecked: Bool {
        nativeRegexChecked
    }

    @inline(__always)
    public func resolvedNativeRegex() -> OpaquePointer? {
        if nativeRegexChecked {
            return cachedNativeRegex
        }
        return compileNativeRegexSlow()
    }

    @inline(never)
    private func compileNativeRegexSlow() -> OpaquePointer? {
        nativeRegexChecked = true
        let nr = JSRegExpCompiler.compileNative(nativePattern, flags: flags)
        cachedNativeRegex = nr
        return nr
    }

    public var icuPattern: String {
        if let cached = cachedICUPattern { return cached }
        // `ch_re_scan_simple` accepts only valid patterns, so the translation does not fail.
        let translated = (try? JSRegExpCompiler.icuPattern(units: Array(pattern.utf16), flags: flags)) ?? pattern
        cachedICUPattern = translated
        return translated
    }

    public func resolvedICURegex() throws -> NSRegularExpression {
        if let cached = cachedICURegex {
            return cached
        }
        do {
            let compiled = try NSRegularExpression(pattern: icuPattern, options: JSRegExpCompiler.icuOptions(flags))
            cachedICURegex = compiled
            return compiled
        } catch {
            throw JSRegExpError.invalidPattern("/\(pattern)/\(flags.canonicalString)")
        }
    }

    init(
        pattern: String,
        nativePattern: String,
        flags: JSRegExpFlags,
        icuPattern: String?,
        icuRegex: NSRegularExpression?,
        totalCaptures: Int,
        namedGroups: [JSRegExpNamedGroup],
        nativeRegex: OpaquePointer? = nil,
        nativeRegexChecked: Bool = false
    ) {
        self.pattern = pattern
        self.nativePattern = nativePattern
        self.flags = flags
        self.cachedICUPattern = icuPattern
        self.cachedICURegex = icuRegex
        self.totalCaptures = totalCaptures
        self.namedGroups = namedGroups
        self.cachedNativeRegex = nativeRegex
        self.nativeRegexChecked = nativeRegexChecked
    }
}

public enum JSRegExpCompiler {
    static func compileNative(_ nativePattern: String, flags: JSRegExpFlags) -> OpaquePointer? {
        var text = nativePattern
        return text.withUTF8 { ch_re_compile($0.baseAddress, $0.count, flags.rawValue) }
    }

    /// The pattern for `ch_re_compile`, which reads only ASCII patterns: each code unit that is not
    /// ASCII becomes a `\uXXXX` escape. Without the flags `u` and `v`, a pattern reads code units, so the
    /// two halves of a surrogate pair can have their own escapes. With these flags the pattern stays the
    /// same, and ICU runs it.
    static func nativePattern(units: [UInt16], pattern: String, flags: JSRegExpFlags) -> String {
        if flags.isUnicodeMode || !units.contains(where: { $0 >= 0x80 }) { return pattern }
        var out: [UInt8] = []
        out.reserveCapacity(units.count + 32)
        var afterBackslash = false
        for unit in units {
            if unit >= 0x80 {
                // An escaped character that is not ASCII is the character itself.
                if afterBackslash { out.removeLast() }
                out.append(contentsOf: "\\u".utf8)
                let hex = String(unit, radix: 16)
                out.append(contentsOf: String(repeating: "0", count: 4 - hex.utf8.count).utf8)
                out.append(contentsOf: hex.utf8)
                afterBackslash = false
            } else {
                out.append(UInt8(unit))
                afterBackslash = unit == 0x5C && !afterBackslash
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// ECMA-262 22.2.3.2.4 EscapeRegExpPattern(P, F) operating losslessly on UTF-16 code units.
    public static func escapePatternUTF16(_ units: [UInt16]) -> [UInt16] {
        if units.isEmpty { return [0x28, 0x3F, 0x3A, 0x29] } // "(?:)"
        var out: [UInt16] = []
        out.reserveCapacity(units.count + 8)
        var inClass = false
        var i = 0
        while i < units.count {
            let u = units[i]
            if u == 0x5C { // '\'
                out.append(u)
                i += 1
                if i < units.count {
                    let next = units[i]
                    switch next {
                    case 0x0A: // LF
                        out.append(0x6E) // 'n'
                    case 0x0D: // CR
                        out.append(0x72) // 'r'
                    case 0x2028:
                        out.append(contentsOf: [0x75, 0x32, 0x30, 0x32, 0x38]) // u2028
                    case 0x2029:
                        out.append(contentsOf: [0x75, 0x32, 0x30, 0x32, 0x39]) // u2029
                    default:
                        out.append(next)
                    }
                    i += 1
                }
                continue
            }
            if u == 0x5B { // '['
                inClass = true
                out.append(u)
            } else if u == 0x5D { // ']'
                inClass = false
                out.append(u)
            } else if u == 0x2F && !inClass { // unescaped '/'
                out.append(0x5C)
                out.append(0x2F)
            } else if u == 0x0A {
                out.append(0x5C); out.append(0x6E)
            } else if u == 0x0D {
                out.append(0x5C); out.append(0x72)
            } else if u == 0x2028 {
                out.append(contentsOf: [0x5C, 0x75, 0x32, 0x30, 0x32, 0x38])
            } else if u == 0x2029 {
                out.append(contentsOf: [0x5C, 0x75, 0x32, 0x30, 0x32, 0x39])
            } else {
                out.append(u)
            }
            i += 1
        }
        return out
    }

    /// ECMA-262 22.2.3.2.4 EscapeRegExpPattern(P, F)
    public static func escapePattern(_ pattern: String) -> String {
        if pattern.isEmpty { return "(?:)" }
        return String(decoding: escapePatternUTF16(Array(pattern.utf16)), as: UTF16.self)
    }

    public static func compile(pattern: String, flags flagsStr: String) throws -> CompiledJSRegExp {
        return try compile(pattern: pattern, flags: JSRegExpFlags.parse(flagsStr))
    }

    public static func compile(units: [UInt16], flags flagsStr: String) throws -> CompiledJSRegExp {
        let flags = try JSRegExpFlags.parse(flagsStr)
        return try compile(units: units, pattern: String(decoding: units, as: UTF16.self), flags: flags)
    }

    public static func compile(pattern: String, flags: JSRegExpFlags) throws -> CompiledJSRegExp {
        if let simple = compileSimple(pattern: pattern, flags: flags) { return simple }
        return try compile(units: Array(pattern.utf16), pattern: pattern, flags: flags)
    }

    static func icuOptions(_ flags: JSRegExpFlags) -> NSRegularExpression.Options {
        var options: NSRegularExpression.Options = []
        if flags.contains(.ignoreCase) { options.insert(.caseInsensitive) }
        if flags.contains(.multiline) { options.insert(.anchorsMatchLines) }
        return options
    }

    static func icuPattern(units: [UInt16], flags: JSRegExpFlags) throws -> String {
        var translator = Translator(units: units, flags: flags)
        let translated = try translator.translate().0
        return translated.isEmpty ? "(?:)" : translated
    }

    /// Checks the syntax of a frequent, simple pattern and counts its captures, without the translation for
    /// ICU. Returns nil when the pattern needs `Translator`.
    static func compileSimple(pattern: String, flags: JSRegExpFlags) -> CompiledJSRegExp? {
        var text = pattern
        let captures = text.withUTF8 { ch_re_scan_simple($0.baseAddress, $0.count, flags.rawValue) }
        guard captures >= 0 else { return nil }
        return CompiledJSRegExp(
            pattern: pattern,
            nativePattern: pattern,
            flags: flags,
            icuPattern: nil,
            icuRegex: nil,
            totalCaptures: Int(captures),
            namedGroups: []
        )
    }

    public static func compile(units: [UInt16], pattern: String, flags: JSRegExpFlags) throws -> CompiledJSRegExp {
        var translator = Translator(units: units, flags: flags)
        let (icuPattern, totalCaptures, namedGroups) = try translator.translate()
        let effective = icuPattern.isEmpty ? "(?:)" : icuPattern
        let nativePattern = Self.nativePattern(units: units, pattern: pattern, flags: flags)
        // Eagerly invoke native C compiler or ICU when the translated pattern is large
        // (can hit ICU nesting limits) or uses lookbehind assertions (which ICU rejects if unbounded).
        // If our native C engine compiles the pattern (supporting deep parens and full backward
        // variable-length lookbehind), skip eager ICU validation.
        let needsEagerICU = effective.utf8.count > 256 || effective.contains("(?<=") || effective.contains("(?<!")
        if needsEagerICU {
            if let nativeRe = compileNative(nativePattern, flags: flags) {
                return CompiledJSRegExp(
                    pattern: pattern,
                    nativePattern: nativePattern,
                    flags: flags,
                    icuPattern: effective,
                    icuRegex: nil,
                    totalCaptures: totalCaptures,
                    namedGroups: namedGroups,
                    nativeRegex: nativeRe,
                    nativeRegexChecked: true
                )
            }
            do {
                let regex = try NSRegularExpression(pattern: effective, options: icuOptions(flags))
                return CompiledJSRegExp(
                    pattern: pattern,
                    nativePattern: nativePattern,
                    flags: flags,
                    icuPattern: effective,
                    icuRegex: regex,
                    totalCaptures: totalCaptures,
                    namedGroups: namedGroups,
                    nativeRegex: nil,
                    nativeRegexChecked: true
                )
            } catch {
                throw JSRegExpError.invalidPattern("/\(pattern)/\(flags.canonicalString)")
            }
        }
        return CompiledJSRegExp(
            pattern: pattern,
            nativePattern: nativePattern,
            flags: flags,
            icuPattern: effective,
            icuRegex: nil,
            totalCaptures: totalCaptures,
            namedGroups: namedGroups
        )
    }

    // MARK: - ECMAScript Unicode Property Tables

    private static let ecMAScriptWhitespaceClassBody =
        "\\t\\n\\x0B\\f\\r \\xA0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000\\uFEFF"

    private static let binaryProperties: Set<String> = [
        "ASCII", "ASCII_Hex_Digit", "AHex",
        "Alphabetic", "Alpha",
        "Any", "Assigned",
        "Bidi_Control", "Bidi_C",
        "Bidi_Mirrored", "Bidi_M",
        "Case_Ignorable", "CI",
        "Cased",
        "Changes_When_Casefolded", "CWCF",
        "Changes_When_Casemapped", "CWCM",
        "Changes_When_Lowercased", "CWL",
        "Changes_When_NFKC_Casefolded", "CWKCF",
        "Changes_When_Titlecased", "CWT",
        "Changes_When_Uppercased", "CWU",
        "Dash",
        "Default_Ignorable_Code_Point", "DI",
        "Deprecated", "Dep",
        "Diacritic", "Dia",
        "Emoji", "Emoji_Component", "EComp",
        "Emoji_Modifier", "EMod",
        "Emoji_Modifier_Base", "EBase",
        "Emoji_Presentation", "EPres",
        "Extended_Pictographic", "ExtPict",
        "Extender", "Ext",
        "Grapheme_Base", "Gr_Base",
        "Grapheme_Extend", "Gr_Ext",
        "Hex_Digit", "Hex",
        "IDS_Binary_Operator", "IDSB",
        "IDS_Trinary_Operator", "IDST",
        "ID_Continue", "IDC",
        "ID_Start", "IDS",
        "Ideographic", "Ideo",
        "Join_Control", "Join_C",
        "Logical_Order_Exception", "LOE",
        "Lowercase", "Lower",
        "Math",
        "Noncharacter_Code_Point", "NChar",
        "Pattern_Syntax", "Pat_Syn",
        "Pattern_White_Space", "Pat_WS",
        "Quotation_Mark", "QMark",
        "Radical",
        "Regional_Indicator", "RI",
        "Sentence_Terminal", "STerm",
        "Soft_Dotted", "SD",
        "Terminal_Punctuation", "Term",
        "Unified_Ideograph", "UIdeo",
        "Uppercase", "Upper",
        "Variation_Selector", "VS",
        "White_Space", "space",
        "XID_Continue", "XIDC",
        "XID_Start", "XIDS",
    ]

    private static let propertiesOfStrings: Set<String> = [
        "Basic_Emoji",
        "Emoji_Keycap_Sequence",
        "RGI_Emoji_Modifier_Sequence",
        "RGI_Emoji_Flag_Sequence",
        "RGI_Emoji_Tag_Sequence",
        "RGI_Emoji_ZWJ_Sequence",
        "RGI_Emoji",
    ]

    private static let generalCategoryValues: Set<String> = [
        "Cased_Letter", "LC",
        "Close_Punctuation", "Pe",
        "Connector_Punctuation", "Pc",
        "Control", "Cc", "cntrl",
        "Currency_Symbol", "Sc",
        "Dash_Punctuation", "Pd",
        "Decimal_Number", "Nd", "digit",
        "Enclosing_Mark", "Me",
        "Final_Punctuation", "Pf",
        "Format", "Cf",
        "Initial_Punctuation", "Pi",
        "Letter", "L",
        "Letter_Number", "Nl",
        "Line_Separator", "Zl",
        "Lowercase_Letter", "Ll",
        "Mark", "M", "Combining_Mark",
        "Math_Symbol", "Sm",
        "Modifier_Letter", "Lm",
        "Modifier_Symbol", "Sk",
        "Nonspacing_Mark", "Mn",
        "Number", "N",
        "Open_Punctuation", "Ps",
        "Other", "C",
        "Other_Letter", "Lo",
        "Other_Number", "No",
        "Other_Punctuation", "Po",
        "Other_Symbol", "So",
        "Paragraph_Separator", "Zp",
        "Private_Use", "Co",
        "Punctuation", "P", "punct",
        "Separator", "Z",
        "Space_Separator", "Zs",
        "Spacing_Mark", "Mc",
        "Surrogate", "Cs",
        "Symbol", "S",
        "Titlecase_Letter", "Lt",
        "Unassigned", "Cn",
        "Uppercase_Letter", "Lu",
    ]

    // MARK: - Single-Pass Validator & Translator

    private struct Translator {
        let units: [UInt16]
        let flags: JSRegExpFlags
        var pos: Int = 0
        var totalCaptures: Int = 0
        var namedGroupsOrder: [String] = []
        var namedGroupIndices: [String: [Int]] = [:]

        init(units: [UInt16], flags: JSRegExpFlags) {
            self.units = units
            self.flags = flags
        }

        var isUnicode: Bool { flags.contains(.unicode) || flags.contains(.unicodeSets) }
        var isVMode: Bool { flags.contains(.unicodeSets) }

        mutating func translate() throws -> (String, Int, [JSRegExpNamedGroup]) {
            try prescanCaptures()
            pos = 0
            var closed: Set<Int> = []
            let out = try translateSequence(
                isTopLevel: true,
                dotAll: flags.contains(.dotAll),
                ignoreCase: flags.contains(.ignoreCase),
                multiline: flags.contains(.multiline),
                closedCaptures: &closed
            )
            var namedList: [JSRegExpNamedGroup] = []
            namedList.reserveCapacity(namedGroupsOrder.count)
            for name in namedGroupsOrder {
                namedList.append(JSRegExpNamedGroup(name: name, captureIndices: namedGroupIndices[name] ?? []))
            }
            return (out, totalCaptures, namedList)
        }

        private var currentCaptureCounter: Int = 0

        // Pre-scan to count captures, collect named groups, and reject duplicate names in same alternative.
        private mutating func prescanCaptures() throws {
            var i = 0
            let n = units.count
            var inClassDepth = 0
            var parenCount = 0

            // Track duplicate group names per active alternative chain.
            // Each entry on `scopeStack` corresponds to a paren (or top-level) with:
            //   - `branchNames`: names declared in the current `|` alternative
            //   - `mergedNames`: union of names declared across all `|` alternatives in this paren
            struct NameScope {
                var branchNames: Set<String> = []
                var mergedNames: Set<String> = []
            }
            var scopeStack: [NameScope] = [NameScope()]

            while i < n {
                let u = units[i]
                if u == 0x5C { // '\'
                    i += 1
                    if i >= n { throw JSRegExpError.invalidPattern("Trailing backslash") }
                    // Skip surrogate pair if needed
                    if isUnicode && units[i] >= 0xD800 && units[i] <= 0xDBFF && i + 1 < n && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF {
                        i += 2
                    } else {
                        i += 1
                    }
                    continue
                }
                if inClassDepth > 0 {
                    if u == 0x5B && isVMode {
                        inClassDepth += 1
                    } else if u == 0x5D {
                        inClassDepth -= 1
                    }
                    i += 1
                    continue
                }
                if u == 0x5B { // '['
                    inClassDepth = 1
                    i += 1
                    continue
                }
                if u == 0x7C { // '|'
                    let last = scopeStack.count - 1
                    scopeStack[last].mergedNames.formUnion(scopeStack[last].branchNames)
                    scopeStack[last].branchNames.removeAll(keepingCapacity: true)
                    i += 1
                    continue
                }
                if u == 0x29 { // ')'
                    if parenCount == 0 {
                        throw JSRegExpError.invalidPattern("Unmatched ')'")
                    }
                    parenCount -= 1
                    var finished = scopeStack.removeLast()
                    finished.mergedNames.formUnion(finished.branchNames)
                    let parentIdx = scopeStack.count - 1
                    for name in finished.mergedNames {
                        if !scopeStack[parentIdx].branchNames.insert(name).inserted {
                            throw JSRegExpError.invalidPattern("Duplicate capture group name '\(name)'")
                        }
                    }
                    i += 1
                    continue
                }
                if u == 0x28 { // '('
                    parenCount += 1
                    scopeStack.append(NameScope())
                    i += 1
                    if i < n && units[i] == 0x3F { // '(?'
                        if i + 1 < n && units[i + 1] == 0x3C { // '(?<'
                            if i + 2 < n && (units[i + 2] == 0x3D || units[i + 2] == 0x21) {
                                // Lookbehind (?<= or (?<!
                                i += 3
                                continue
                            }
                            // Named capturing group (?<name>...)
                            totalCaptures += 1
                            let capIdx = totalCaptures
                            var namePos = i + 2
                            let name = try parseGroupName(from: &namePos)
                            i = namePos
                            let topIdx = scopeStack.count - 1
                            if !scopeStack[topIdx].branchNames.insert(name).inserted {
                                throw JSRegExpError.invalidPattern("Duplicate capture group name '\(name)'")
                            }
                            if namedGroupIndices[name] == nil {
                                namedGroupsOrder.append(name)
                                namedGroupIndices[name] = [capIdx]
                            } else {
                                namedGroupIndices[name]!.append(capIdx)
                            }
                            continue
                        }
                        // Non-capturing / lookahead / modifier group
                        i += 1
                        continue
                    }
                    totalCaptures += 1
                    continue
                }
                i += 1
            }
            if inClassDepth > 0 {
                throw JSRegExpError.invalidPattern("Unterminated character class")
            }
            if parenCount > 0 {
                throw JSRegExpError.invalidPattern("Unterminated group")
            }
        }

        private func parseGroupName(from idx: inout Int) throws -> String {
            var scalars: [UInt32] = []
            var closed = false
            while idx < units.count {
                let u = units[idx]
                if u == 0x3E { // '>'
                    idx += 1
                    closed = true
                    break
                }
                let cp: UInt32
                if u == 0x5C { // '\uXXXX' or '\u{H+}'
                    idx += 1
                    guard idx < units.count && units[idx] == 0x75 else {
                        throw JSRegExpError.invalidPattern("Invalid escape in capture group name")
                    }
                    idx += 1
                    cp = try parseUnicodeEscapeScalar(from: &idx, allowBraced: true, combineSurrogate: true)
                } else if u >= 0xD800 && u <= 0xDBFF && idx + 1 < units.count && units[idx + 1] >= 0xDC00 && units[idx + 1] <= 0xDFFF {
                    let hi = UInt32(u)
                    let lo = UInt32(units[idx + 1])
                    cp = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
                    idx += 2
                } else {
                    cp = UInt32(u)
                    idx += 1
                }
                if scalars.isEmpty {
                    guard Self.isRegExpIdentStart(cp) else {
                        throw JSRegExpError.invalidPattern("Invalid capture group name start")
                    }
                } else {
                    guard Self.isRegExpIdentPart(cp) else {
                        throw JSRegExpError.invalidPattern("Invalid capture group name character")
                    }
                }
                scalars.append(cp)
            }
            guard closed && !scalars.isEmpty else {
                throw JSRegExpError.invalidPattern("Invalid or unterminated capture group name")
            }
            var out = ""
            out.reserveCapacity(scalars.count)
            for cp in scalars {
                guard let sc = Unicode.Scalar(cp) else {
                    throw JSRegExpError.invalidPattern("Invalid surrogate in capture group name")
                }
                out.unicodeScalars.append(sc)
            }
            return out
        }

        private func parseUnicodeEscapeScalar(from idx: inout Int, allowBraced: Bool, combineSurrogate: Bool) throws -> UInt32 {
            guard idx < units.count else { throw JSRegExpError.invalidPattern("Incomplete unicode escape") }
            if allowBraced && units[idx] == 0x7B { // '{'
                idx += 1
                var cp: UInt32 = 0
                var digits = 0
                while idx < units.count && units[idx] != 0x7D {
                    guard let d = Self.hexDigit(units[idx]) else {
                        throw JSRegExpError.invalidPattern("Invalid hex digit in \\u{...}")
                    }
                    cp = (cp << 4) | d
                    digits += 1
                    if cp > 0x10FFFF {
                        throw JSRegExpError.invalidPattern("Unicode escape out of range")
                    }
                    idx += 1
                }
                guard digits > 0 && idx < units.count && units[idx] == 0x7D else {
                    throw JSRegExpError.invalidPattern("Unterminated \\u{...}")
                }
                idx += 1
                return cp
            }
            guard idx + 4 <= units.count else {
                throw JSRegExpError.invalidPattern("Invalid \\uXXXX escape")
            }
            var cp: UInt32 = 0
            for k in 0..<4 {
                guard let d = Self.hexDigit(units[idx + k]) else {
                    throw JSRegExpError.invalidPattern("Invalid hex digit in \\uXXXX")
                }
                cp = (cp << 4) | d
            }
            idx += 4
            if combineSurrogate && cp >= 0xD800 && cp <= 0xDBFF {
                if idx + 6 <= units.count && units[idx] == 0x5C && units[idx + 1] == 0x75 {
                    if let d0 = Self.hexDigit(units[idx + 2]),
                       let d1 = Self.hexDigit(units[idx + 3]),
                       let d2 = Self.hexDigit(units[idx + 4]),
                       let d3 = Self.hexDigit(units[idx + 5]) {
                        let lo = (d0 << 12) | (d1 << 8) | (d2 << 4) | d3
                        if lo >= 0xDC00 && lo <= 0xDFFF {
                            idx += 6
                            return 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                        }
                    }
                }
            }
            return cp
        }

        private struct GroupFrame {
            var out: String
            let prefix: String
            let capIdx: Int?
            let dotAll: Bool
            let ignoreCase: Bool
            let multiline: Bool
            let isAssertion: Bool
            let quantifiableLookahead: Bool
            var canQuantify: Bool = false
            var lastWasAssertion: Bool = false
            var lastWasQuantifiableLookahead: Bool = false
            /// The UTF-8 offset in `out` of the last group.
            var lastGroupStart: Int = 0

            /// Applies a quantifier to the last lookahead, which ICU does not permit. An optional iteration that
            /// matches no characters fails, so only the required iterations count, and all give the same result.
            mutating func quantifyLookahead(isOptional: Bool) {
                guard isOptional else { return }
                out.insert(contentsOf: "(?:(?!)", at: out.utf8.index(out.startIndex, offsetBy: lastGroupStart))
                out.append(")?")
            }
        }

        private mutating func translateSequence(
            isTopLevel: Bool,
            dotAll initDotAll: Bool,
            ignoreCase initIgnoreCase: Bool,
            multiline initMultiline: Bool,
            closedCaptures: inout Set<Int>
        ) throws -> String {
            var rootOut = ""
            rootOut.reserveCapacity(units.count - pos + 16)
            var stack: [GroupFrame] = [
                GroupFrame(
                    out: rootOut,
                    prefix: "",
                    capIdx: nil,
                    dotAll: initDotAll,
                    ignoreCase: initIgnoreCase,
                    multiline: initMultiline,
                    isAssertion: false,
                    quantifiableLookahead: false
                )
            ]

            while pos < units.count {
                let top = stack.count - 1
                let dotAll = stack[top].dotAll
                let ignoreCase = stack[top].ignoreCase
                let multiline = stack[top].multiline
                let u = units[pos]

                if u == 0x29 { // ')'
                    if stack.count == 1 {
                        if isTopLevel {
                            throw JSRegExpError.invalidPattern("Unmatched ')'")
                        }
                        pos += 1
                        return stack[0].out
                    }
                    pos += 1
                    let finished = stack.removeLast()
                    if let cid = finished.capIdx {
                        closedCaptures.insert(cid)
                    }
                    let parent = stack.count - 1
                    stack[parent].lastGroupStart = stack[parent].out.utf8.count
                    stack[parent].out.append(finished.prefix)
                    stack[parent].out.append(finished.out)
                    stack[parent].out.append(")")
                    stack[parent].canQuantify = true
                    stack[parent].lastWasAssertion = finished.isAssertion
                    stack[parent].lastWasQuantifiableLookahead = finished.quantifiableLookahead
                    continue
                }

                if u == 0x7C { // '|'
                    stack[top].out.append("|")
                    pos += 1
                    stack[top].canQuantify = false
                    stack[top].lastWasAssertion = false
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                if u == 0x5E { // '^'
                    stack[top].out.append(multiline ? "(?:\\A|(?<=[\\n\\r\\u2028\\u2029]))" : "\\A")
                    pos += 1
                    stack[top].canQuantify = true
                    stack[top].lastWasAssertion = true
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                if u == 0x24 { // '$'
                    stack[top].out.append(multiline ? "(?:\\z|(?=[\\n\\r\\u2028\\u2029]))" : "\\z")
                    pos += 1
                    stack[top].canQuantify = true
                    stack[top].lastWasAssertion = true
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                if u == 0x2E { // '.'
                    if dotAll {
                        stack[top].out.append("[\\s\\S]")
                    } else {
                        stack[top].out.append("[^\\n\\r\\u2028\\u2029]")
                    }
                    pos += 1
                    stack[top].canQuantify = true
                    stack[top].lastWasAssertion = false
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                // Quantifiers *, +, ?
                if u == 0x2A || u == 0x2B || u == 0x3F {
                    if !stack[top].canQuantify {
                        throw JSRegExpError.invalidPattern("Nothing to repeat")
                    }
                    if stack[top].lastWasAssertion && (isUnicode || !stack[top].lastWasQuantifiableLookahead) {
                        throw JSRegExpError.invalidPattern("Cannot quantify assertion")
                    }
                    let onLookahead = stack[top].lastWasQuantifiableLookahead
                    if onLookahead {
                        stack[top].quantifyLookahead(isOptional: u != 0x2B)
                    } else {
                        stack[top].out.append(Character(UnicodeScalar(u)!))
                    }
                    pos += 1
                    if pos < units.count && units[pos] == 0x3F { // lazy '?'
                        if !onLookahead { stack[top].out.append("?") }
                        pos += 1
                    }
                    stack[top].canQuantify = false
                    stack[top].lastWasAssertion = false
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                // Quantifier {n}, {n,}, {n,m}
                if u == 0x7B { // '{'
                    if let (qStr, nextPos) = try parseBracedQuantifier(from: pos) {
                        if !stack[top].canQuantify {
                            throw JSRegExpError.invalidPattern("Nothing to repeat")
                        }
                        if stack[top].lastWasAssertion && (isUnicode || !stack[top].lastWasQuantifiableLookahead) {
                            throw JSRegExpError.invalidPattern("Cannot quantify assertion")
                        }
                        let onLookahead = stack[top].lastWasQuantifiableLookahead
                        if onLookahead {
                            // The minimum is 0 when it has only the digit 0.
                            let minimum = qStr.dropFirst().prefix { $0 != "," && $0 != "}" }
                            stack[top].quantifyLookahead(isOptional: minimum.allSatisfy { $0 == "0" })
                        } else {
                            stack[top].out.append(qStr)
                        }
                        pos = nextPos
                        if pos < units.count && units[pos] == 0x3F {
                            if !onLookahead { stack[top].out.append("?") }
                            pos += 1
                        }
                        stack[top].canQuantify = false
                        stack[top].lastWasAssertion = false
                        stack[top].lastWasQuantifiableLookahead = false
                        continue
                    } else {
                        if isUnicode {
                            throw JSRegExpError.invalidPattern("Lone '{' in Unicode RegExp")
                        }
                        stack[top].out.append("\\{")
                        pos += 1
                        stack[top].canQuantify = true
                        stack[top].lastWasAssertion = false
                        stack[top].lastWasQuantifiableLookahead = false
                        continue
                    }
                }

                if u == 0x7D { // '}'
                    if isUnicode {
                        throw JSRegExpError.invalidPattern("Lone '}' in Unicode RegExp")
                    }
                    stack[top].out.append("\\}")
                    pos += 1
                    stack[top].canQuantify = true
                    stack[top].lastWasAssertion = false
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                if u == 0x5D { // ']'
                    if isUnicode {
                        throw JSRegExpError.invalidPattern("Lone ']' in Unicode RegExp")
                    }
                    stack[top].out.append("\\]")
                    pos += 1
                    stack[top].canQuantify = true
                    stack[top].lastWasAssertion = false
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                // Character class [...]
                if u == 0x5B {
                    let cls = try translateCharClass(ignoreCase: ignoreCase)
                    stack[top].out.append(cls)
                    stack[top].canQuantify = true
                    stack[top].lastWasAssertion = false
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                // Group (...)
                if u == 0x28 {
                    pos += 1
                    if pos < units.count && units[pos] == 0x3F { // '(?'
                        pos += 1
                        guard pos < units.count else {
                            throw JSRegExpError.invalidPattern("Incomplete group")
                        }
                        let ch = units[pos]
                        if ch == 0x3A { // '(?:' non-capturing
                            pos += 1
                            stack.append(GroupFrame(
                                out: "", prefix: "(?:", capIdx: nil,
                                dotAll: dotAll, ignoreCase: ignoreCase, multiline: multiline,
                                isAssertion: false, quantifiableLookahead: false
                            ))
                        } else if ch == 0x3D || ch == 0x21 { // '(?=' or '(?!' lookahead
                            pos += 1
                            stack.append(GroupFrame(
                                out: "", prefix: ch == 0x3D ? "(?=" : "(?!", capIdx: nil,
                                dotAll: dotAll, ignoreCase: ignoreCase, multiline: multiline,
                                isAssertion: true, quantifiableLookahead: true
                            ))
                        } else if ch == 0x3C { // '(?<'
                            pos += 1
                            guard pos < units.count else {
                                throw JSRegExpError.invalidPattern("Incomplete group")
                            }
                            if units[pos] == 0x3D || units[pos] == 0x21 { // lookbehind (?<= or (?<!
                                let lbCh = units[pos]
                                pos += 1
                                stack.append(GroupFrame(
                                    out: "", prefix: lbCh == 0x3D ? "(?<=" : "(?<!", capIdx: nil,
                                    dotAll: dotAll, ignoreCase: ignoreCase, multiline: multiline,
                                    isAssertion: true, quantifiableLookahead: false
                                ))
                            } else {
                                // Named capture group (?<name>...) -> emit plain '(' for ICU
                                _ = try parseGroupName(from: &pos)
                                currentCaptureCounter += 1
                                let capIdx = currentCaptureCounter
                                stack.append(GroupFrame(
                                    out: "", prefix: "(", capIdx: capIdx,
                                    dotAll: dotAll, ignoreCase: ignoreCase, multiline: multiline,
                                    isAssertion: false, quantifiableLookahead: false
                                ))
                            }
                        } else if ch == 0x69 || ch == 0x6D || ch == 0x73 || ch == 0x2D {
                            // ES2025 RegExp Modifiers (?ims-ims:...)
                            var enableSet: UInt8 = 0
                            var disableSet: UInt8 = 0
                            var seenDash = false
                            var foundColon = false
                            while pos < units.count {
                                let mc = units[pos]
                                if mc == 0x3A { // ':'
                                    pos += 1
                                    foundColon = true
                                    break
                                }
                                if mc == 0x2D { // '-'
                                    if seenDash {
                                        throw JSRegExpError.invalidPattern("Duplicate '-' in modifier group")
                                    }
                                    seenDash = true
                                    pos += 1
                                    continue
                                }
                                let bit: UInt8
                                switch mc {
                                case 0x69: bit = 1 // i
                                case 0x6D: bit = 2 // m
                                case 0x73: bit = 4 // s
                                default:
                                    throw JSRegExpError.invalidPattern("Invalid modifier flag")
                                }
                                if ((enableSet | disableSet) & bit) != 0 {
                                    throw JSRegExpError.invalidPattern("Duplicate flag in modifier group")
                                }
                                if seenDash {
                                    disableSet |= bit
                                } else {
                                    enableSet |= bit
                                }
                                pos += 1
                            }
                            guard foundColon && (enableSet | disableSet) != 0 else {
                                throw JSRegExpError.invalidPattern("Invalid modifier group")
                            }
                            let childDotAll = (enableSet & 4) != 0 ? true : ((disableSet & 4) != 0 ? false : dotAll)
                            let childIgnoreCase = (enableSet & 1) != 0 ? true : ((disableSet & 1) != 0 ? false : ignoreCase)
                            let childMultiline = (enableSet & 2) != 0 ? true : ((disableSet & 2) != 0 ? false : multiline)
                            var icuEn = ""
                            var icuDis = ""
                            if (enableSet & 1) != 0 { icuEn.append("i") }
                            if (disableSet & 1) != 0 { icuDis.append("i") }
                            let prefix: String
                            if icuEn.isEmpty && icuDis.isEmpty {
                                prefix = "(?:"
                            } else if icuDis.isEmpty {
                                prefix = "(?\(icuEn):"
                            } else {
                                prefix = "(?\(icuEn)-\(icuDis):"
                            }
                            stack.append(GroupFrame(
                                out: "", prefix: prefix, capIdx: nil,
                                dotAll: childDotAll, ignoreCase: childIgnoreCase, multiline: childMultiline,
                                isAssertion: false, quantifiableLookahead: false
                            ))
                        } else {
                            throw JSRegExpError.invalidPattern("Invalid group")
                        }
                    } else {
                        // Capturing group (...)
                        currentCaptureCounter += 1
                        let capIdx = currentCaptureCounter
                        stack.append(GroupFrame(
                            out: "", prefix: "(", capIdx: capIdx,
                            dotAll: dotAll, ignoreCase: ignoreCase, multiline: multiline,
                            isAssertion: false, quantifiableLookahead: false
                        ))
                    }
                    continue
                }

                // Backslash escape
                if u == 0x5C {
                    let (escStr, isAssertion) = try translateAtomEscape(ignoreCase: ignoreCase, closedCaptures: closedCaptures)
                    stack[top].out.append(escStr)
                    stack[top].canQuantify = true
                    stack[top].lastWasAssertion = isAssertion
                    stack[top].lastWasQuantifiableLookahead = false
                    continue
                }

                // Ordinary character (combine surrogate pair if valid)
                if u >= 0xD800 && u <= 0xDBFF && pos + 1 < units.count && units[pos + 1] >= 0xDC00 && units[pos + 1] <= 0xDFFF {
                    let cp = 0x10000 + ((UInt32(u) - 0xD800) << 10) + (UInt32(units[pos + 1]) - 0xDC00)
                    stack[top].out.append(Self.icuEscapeScalar(cp))
                    pos += 2
                } else {
                    if !isUnicode && ignoreCase {
                        switch u {
                        case 0x212A: stack[top].out.append("(?-i:\\u212A)")
                        case 0x017F: stack[top].out.append("(?-i:\\u017F)")
                        case 0x4B, 0x6B: stack[top].out.append("(?-i:[Kk])")
                        case 0x53, 0x73: stack[top].out.append("(?-i:[Ss])")
                        default: stack[top].out.append(Self.icuEmitUnit(u))
                        }
                    } else {
                        stack[top].out.append(Self.icuEmitUnit(u))
                    }
                    pos += 1
                }
                stack[top].canQuantify = true
                stack[top].lastWasAssertion = false
                stack[top].lastWasQuantifiableLookahead = false
            }

            if !isTopLevel || stack.count != 1 {
                throw JSRegExpError.invalidPattern("Unterminated group")
            }
            return stack[0].out
        }

        private func parseBracedQuantifier(from start: Int) throws -> (String, Int)? {
            var i = start + 1
            guard i < units.count && units[i] >= 0x30 && units[i] <= 0x39 else { return nil }
            var minVal: UInt64 = 0
            let minStart = i
            while i < units.count && units[i] >= 0x30 && units[i] <= 0x39 {
                if minVal < 1_000_000_000 {
                    minVal = minVal * 10 + UInt64(units[i] - 0x30)
                }
                i += 1
            }
            let minStr = String(decoding: units[minStart..<i], as: UTF16.self)
            guard i < units.count else { return nil }
            if units[i] == 0x7D { // '{n}'
                return ("{\(minStr)}", i + 1)
            }
            guard units[i] == 0x2C else { return nil } // ','
            i += 1
            guard i < units.count else { return nil }
            if units[i] == 0x7D { // '{n,}'
                return ("{\(minStr),}", i + 1)
            }
            guard units[i] >= 0x30 && units[i] <= 0x39 else { return nil }
            var maxVal: UInt64 = 0
            let maxStart = i
            while i < units.count && units[i] >= 0x30 && units[i] <= 0x39 {
                if maxVal < 1_000_000_000 {
                    maxVal = maxVal * 10 + UInt64(units[i] - 0x30)
                }
                i += 1
            }
            guard i < units.count && units[i] == 0x7D else { return nil }
            if minVal > maxVal {
                throw JSRegExpError.invalidPattern("Numbers out of order in {} quantifier")
            }
            let maxStr = String(decoding: units[maxStart..<i], as: UTF16.self)
            return ("{\(minStr),\(maxStr)}", i + 1)
        }

        private mutating func translateAtomEscape(ignoreCase: Bool, closedCaptures: Set<Int>) throws -> (String, Bool) {
            pos += 1 // consume '\'
            guard pos < units.count else {
                throw JSRegExpError.invalidPattern("Trailing backslash")
            }
            let u = units[pos]
            switch u {
            case 0x62: // \b
                pos += 1
                let w = (ignoreCase && isUnicode) ? "[A-Za-z0-9_\\u017F\\u212A]" : "[A-Za-z0-9_]"
                return ("(?-i:(?:(?<=\(w))(?!\(w))|(?<!\(w))(?=\(w))))", true)
            case 0x42: // \B
                pos += 1
                let w = (ignoreCase && isUnicode) ? "[A-Za-z0-9_\\u017F\\u212A]" : "[A-Za-z0-9_]"
                return ("(?-i:(?:(?<=\(w))(?=\(w))|(?<!\(w))(?!\(w))))", true)
            case 0x64: // \d
                pos += 1
                return ("[0-9]", false)
            case 0x44: // \D
                pos += 1
                return ("[^0-9]", false)
            case 0x73: // \s
                pos += 1
                return ("[\(JSRegExpCompiler.ecMAScriptWhitespaceClassBody)]", false)
            case 0x53: // \S
                pos += 1
                return ("[^\(JSRegExpCompiler.ecMAScriptWhitespaceClassBody)]", false)
            case 0x77: // \w
                pos += 1
                if ignoreCase && isUnicode {
                    return ("[A-Za-z0-9_\\u017F\\u212A]", false)
                }
                return ("[A-Za-z0-9_]", false)
            case 0x57: // \W
                pos += 1
                if ignoreCase && isUnicode {
                    return ("[^A-Za-z0-9_\\u017F\\u212A]", false)
                }
                return ("[^A-Za-z0-9_]", false)
            case 0x66: pos += 1; return ("\\f", false)
            case 0x6E: pos += 1; return ("\\n", false)
            case 0x72: pos += 1; return ("\\r", false)
            case 0x74: pos += 1; return ("\\t", false)
            case 0x76: pos += 1; return ("\\x0B", false)
            case 0x30: // \0
                pos += 1
                if pos < units.count && units[pos] >= 0x30 && units[pos] <= 0x39 {
                    if isUnicode {
                        throw JSRegExpError.invalidPattern("Invalid decimal escape \\0<digit> in Unicode RegExp")
                    }
                    // Annex B legacy octal \0N or \0NN
                    var oct = 0
                    for _ in 0..<2 {
                        if pos < units.count && units[pos] >= 0x30 && units[pos] <= 0x37 {
                            let next = oct * 8 + Int(units[pos] - 0x30)
                            if next > 255 { break }
                            oct = next
                            pos += 1
                        } else {
                            break
                        }
                    }
                    return (String(format: "\\x%02X", oct), false)
                }
                return ("\\x00", false)
            case 0x31...0x39: // \1..\9 backreference or legacy octal
                let startDigits = pos
                var dec = 0
                while pos < units.count && units[pos] >= 0x30 && units[pos] <= 0x39 {
                    if dec < 1_000_000 {
                        dec = dec * 10 + Int(units[pos] - 0x30)
                    }
                    pos += 1
                }
                if dec <= totalCaptures {
                    if !closedCaptures.contains(dec) {
                        // Backreference before/inside its capture group always matches empty string in JS.
                        return ("(?:)", false)
                    }
                    return ("\\\(dec)", false)
                }
                if isUnicode {
                    throw JSRegExpError.invalidPattern("Invalid backreference \\\(dec)")
                }
                // Annex B legacy octal (e.g. \12 -> 0o12 = 10)
                pos = startDigits
                if units[pos] <= 0x37 {
                    var oct = Int(units[pos] - 0x30)
                    pos += 1
                    for _ in 0..<2 {
                        if pos < units.count && units[pos] >= 0x30 && units[pos] <= 0x37 {
                            let next = oct * 8 + Int(units[pos] - 0x30)
                            if next > 255 { break }
                            oct = next
                            pos += 1
                        } else {
                            break
                        }
                    }
                    return (String(format: "\\x%02X", oct), false)
                }
                // \8 or \9 in non-u mode -> literal '8' or '9'
                let digitCh = Character(UnicodeScalar(units[pos])!)
                pos += 1
                return (String(digitCh), false)
            case 0x63: // \cX
                pos += 1
                if pos < units.count {
                    let c = units[pos]
                    if (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) {
                        pos += 1
                        return (String(format: "\\x%02X", c & 0x1F), false)
                    }
                }
                if isUnicode {
                    throw JSRegExpError.invalidPattern("Invalid control escape \\c")
                }
                return ("\\\\c", false) // Annex B: literal '\' + 'c'
            case 0x78: // \xHH
                pos += 1
                if pos + 2 <= units.count,
                   let d0 = Self.hexDigit(units[pos]),
                   let d1 = Self.hexDigit(units[pos + 1]) {
                    pos += 2
                    return (String(format: "\\x%02X", (d0 << 4) | d1), false)
                }
                if isUnicode {
                    throw JSRegExpError.invalidPattern("Invalid hex escape \\x")
                }
                return ("x", false)
            case 0x75: // \uXXXX or \u{H+}
                pos += 1
                if isUnicode {
                    let cp = try parseUnicodeEscapeScalar(from: &pos, allowBraced: true, combineSurrogate: true)
                    return (Self.icuEscapeScalar(cp), false)
                }
                if pos + 4 <= units.count,
                   let d0 = Self.hexDigit(units[pos]),
                   let d1 = Self.hexDigit(units[pos + 1]),
                   let d2 = Self.hexDigit(units[pos + 2]),
                   let d3 = Self.hexDigit(units[pos + 3]) {
                    pos += 4
                    let cp = (d0 << 12) | (d1 << 8) | (d2 << 4) | d3
                    if ignoreCase {
                        switch cp {
                        case 0x212A: return ("(?-i:\\u212A)", false)
                        case 0x017F: return ("(?-i:\\u017F)", false)
                        case 0x4B, 0x6B: return ("(?-i:[Kk])", false)
                        case 0x53, 0x73: return ("(?-i:[Ss])", false)
                        default: break
                        }
                    }
                    return (Self.icuEscapeScalar(cp), false)
                }
                return ("u", false)
            case 0x6B: // \k<name>
                pos += 1
                if isUnicode || !namedGroupIndices.isEmpty {
                    guard pos < units.count && units[pos] == 0x3C else {
                        throw JSRegExpError.invalidPattern("Invalid named backreference \\k")
                    }
                    pos += 1
                    let name = try parseGroupName(from: &pos)
                    guard let indices = namedGroupIndices[name], !indices.isEmpty else {
                        throw JSRegExpError.invalidPattern("Unknown capture group name '\(name)'")
                    }
                    let active = indices.filter { closedCaptures.contains($0) }
                    if active.isEmpty {
                        return ("(?:)", false)
                    }
                    if active.count == 1 {
                        return ("\\\(active[0])", false)
                    }
                    let alts = active.map { "\\\($0)" }.joined(separator: "|")
                    return ("(?:\(alts))", false)
                }
                return ("k", false)
            case 0x70, 0x50: // \p{...} / \P{...}
                let negated = (u == 0x50)
                pos += 1
                if !isUnicode {
                    return (negated ? "P" : "p", false)
                }
                let propExpr = try parseUnicodePropertyEscape(negated: negated, ignoreCase: ignoreCase)
                if propExpr == "__CH_EMOJI_KEYCAP__" {
                    return ("(?:\(Self.emojiKeycapMulti.joined(separator: "|")))", false)
                }
                if propExpr.hasPrefix("__CH_EMOJI_PROP__:") {
                    let name = String(propExpr.dropFirst("__CH_EMOJI_PROP__:".count))
                    if let pat = JSRegExpEmojiData.icuPattern(for: name) {
                        return (pat, false)
                    }
                }
                return (propExpr, false)
            default:
                if isUnicode {
                    guard Self.isUnicodeIdentityEscape(u) else {
                        throw JSRegExpError.invalidPattern("Invalid escape in Unicode RegExp")
                    }
                    pos += 1
                    return (Self.icuEscapeLiteralUnit(u), false)
                }
                // Non-unicode identity escape: emit literal safely so ICU never treats \A, \Z, \z, \a, \e, \Q, \E, \G, \R, \N, \X, \h, \H specially
                pos += 1
                return (Self.icuEscapeLiteralUnit(u), false)
            }
        }

        private static let emojiKeycapMulti: [String] = ([
            0x23, 0x2A, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39
        ] as [UInt32]).map { "\(icuEscapeScalar($0))\(icuEscapeScalar(0xFE0F))\(icuEscapeScalar(0x20E3))" }

        private mutating func parseUnicodePropertyEscape(negated: Bool, ignoreCase: Bool = false, inNegatedVClass: Bool = false) throws -> String {
            guard pos < units.count && units[pos] == 0x7B else {
                throw JSRegExpError.invalidPattern("Missing '{' after \\p or \\P")
            }
            pos += 1
            let start = pos
            while pos < units.count && units[pos] != 0x7D {
                let c = units[pos]
                let ok = (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x5F || c == 0x3D
                if !ok {
                    throw JSRegExpError.invalidPattern("Invalid character in Unicode property escape")
                }
                pos += 1
            }
            guard pos < units.count && units[pos] == 0x7D else {
                throw JSRegExpError.invalidPattern("Unterminated Unicode property escape")
            }
            let raw = String(decoding: units[start..<pos], as: UTF16.self)
            pos += 1 // consume '}'
            if raw.isEmpty {
                throw JSRegExpError.invalidPattern("Empty Unicode property escape")
            }

            // In /u (not /v) mode with ignoreCase, \P{X} applies complement BEFORE case folding.
            // ICU folds before negating \P{X}, so add case-partner classes whose members are outside X.
            let extraNegatedICase: String = {
                guard negated && isUnicode && !isVMode && ignoreCase else { return "" }
                let val: String
                if let eq = raw.firstIndex(of: "=") {
                    let pname = String(raw[..<eq])
                    if pname == "General_Category" || pname == "gc" {
                        val = String(raw[raw.index(after: eq)...])
                    } else {
                        return ""
                    }
                } else {
                    val = raw
                }
                switch val {
                case "Lu", "Uppercase_Letter", "Uppercase", "Upper":
                    return "\\p{gc=Ll}\\p{gc=Lt}"
                case "Ll", "Lowercase_Letter", "Lowercase", "Lower":
                    return "\\p{gc=Lu}\\p{gc=Lt}"
                case "Lt", "Titlecase_Letter":
                    return "\\p{gc=Lu}\\p{gc=Ll}"
                case "Changes_When_Lowercased", "CWL":
                    return "\\p{gc=Ll}"
                case "Changes_When_Uppercased", "CWU":
                    return "\\p{gc=Lu}"
                case "Changes_When_Titlecased", "CWT":
                    return "\\p{gc=Lt}"
                default:
                    return ""
                }
            }()

            @inline(__always)
            func adjustApplePUA(_ icuProp: String, shouldIncludePUA: Bool, isAnyOrAssigned: Bool = false) -> String {
                if isAnyOrAssigned { return icuProp }
                if shouldIncludePUA {
                    return negated ? "[\(icuProp)\(extraNegatedICase)--[\\uE000-\\uF8FF]]" : "[\(icuProp)\\uE000-\\uF8FF]"
                } else {
                    return negated ? "[\(icuProp)\(extraNegatedICase)\\uE000-\\uF8FF]" : "[\(icuProp)--[\\uE000-\\uF8FF]]"
                }
            }

            let prefix = negated ? "\\P{" : "\\p{"
            if let eqIdx = raw.firstIndex(of: "=") {
                let propName = String(raw[..<eqIdx])
                let propVal = String(raw[raw.index(after: eqIdx)...])
                if propVal.isEmpty || propVal.contains("=") {
                    throw JSRegExpError.invalidPattern("Invalid Unicode property expression '\(raw)'")
                }
                switch propName {
                case "General_Category", "gc":
                    guard JSRegExpCompiler.generalCategoryValues.contains(propVal) else {
                        throw JSRegExpError.invalidPattern("Invalid General_Category value '\(propVal)'")
                    }
                    let incPUA = (propVal == "Private_Use" || propVal == "Co" || propVal == "Other" || propVal == "C")
                    return adjustApplePUA("\(prefix)gc=\(propVal)}", shouldIncludePUA: incPUA)
                case "Script", "sc":
                    guard Self.isValidScriptName(propVal) else {
                        throw JSRegExpError.invalidPattern("Invalid Script value '\(propVal)'")
                    }
                    let incPUA = (propVal == "Unknown" || propVal == "Zzzz")
                    return adjustApplePUA("\(prefix)sc=\(propVal)}", shouldIncludePUA: incPUA)
                case "Script_Extensions", "scx":
                    guard Self.isValidScriptName(propVal) else {
                        throw JSRegExpError.invalidPattern("Invalid Script_Extensions value '\(propVal)'")
                    }
                    let incPUA = (propVal == "Unknown" || propVal == "Zzzz")
                    return adjustApplePUA("\(prefix)scx=\(propVal)}", shouldIncludePUA: incPUA)
                default:
                    throw JSRegExpError.invalidPattern("Unsupported Unicode property name '\(propName)'")
                }
            } else {
                if JSRegExpCompiler.propertiesOfStrings.contains(raw) {
                    if !isVMode || negated || inNegatedVClass {
                        throw JSRegExpError.invalidPattern("Property of strings '\(raw)' not allowed here")
                    }
                    if raw == "Emoji_Keycap_Sequence" {
                        return "__CH_EMOJI_KEYCAP__"
                    }
                    return "__CH_EMOJI_PROP__:\(raw)"
                }
                if JSRegExpCompiler.binaryProperties.contains(raw) {
                    let isAnyOrAssigned = (raw == "Any" || raw == "Assigned")
                    return adjustApplePUA("\(prefix)\(raw)}", shouldIncludePUA: false, isAnyOrAssigned: isAnyOrAssigned)
                }
                if JSRegExpCompiler.generalCategoryValues.contains(raw) {
                    let incPUA = (raw == "Private_Use" || raw == "Co" || raw == "Other" || raw == "C")
                    return adjustApplePUA("\(prefix)gc=\(raw)}", shouldIncludePUA: incPUA)
                }
                throw JSRegExpError.invalidPattern("Invalid Unicode property '\(raw)'")
            }
        }

        private enum ClassItem {
            case single(UInt32, String)
            case set(String)
            case stringSet(singles: [String], multi: [String])
        }

        private mutating func translateCharClass(ignoreCase: Bool) throws -> String {
            pos += 1 // consume '['
            var negated = false
            if pos < units.count && units[pos] == 0x5E { // '^'
                negated = true
                pos += 1
            }
            if pos < units.count && units[pos] == 0x5D { // empty [] or [^]
                pos += 1
                return negated ? "[\\s\\S]" : "(?!)"
            }
            if isVMode {
                return try translateVCharClassBody(negated: negated, ignoreCase: ignoreCase)
            }

            var out = negated ? "[^" : "["
            var prev: ClassItem? = nil

            while pos < units.count {
                let u = units[pos]
                if u == 0x5D { // ']'
                    pos += 1
                    out.append("]")
                    return out
                }
                // Check for range '-' when we have a preceding item and next isn't ']'
                if u == 0x2D, let prevItem = prev, pos + 1 < units.count, units[pos + 1] != 0x5D {
                    pos += 1 // consume '-'
                    let nextItem = try parseClassItem(ignoreCase: ignoreCase)
                    switch (prevItem, nextItem) {
                    case (.single(let lo, _), .single(let hi, let hiStr)):
                        if lo > hi {
                            throw JSRegExpError.invalidPattern("Range out of order in character class")
                        }
                        out.append("-")
                        out.append(hiStr)
                        prev = nil
                    default:
                        if isUnicode {
                            throw JSRegExpError.invalidPattern("Invalid character class range")
                        }
                        // Annex B: '-' is literal
                        out.append("\\-")
                        switch nextItem {
                        case .single(_, let s): out.append(s)
                        case .set(let s): out.append(s)
                        case .stringSet(let singles, _): out.append(singles.joined())
                        }
                        prev = nil
                    }
                    continue
                }

                let item = try parseClassItem(ignoreCase: ignoreCase)
                switch item {
                case .single(_, let s): out.append(s)
                case .set(let s): out.append(s)
                case .stringSet(let singles, _): out.append(singles.joined())
                }
                prev = item
            }
            throw JSRegExpError.invalidPattern("Unterminated character class")
        }

        private mutating func translateVCharClassBody(negated: Bool, ignoreCase: Bool) throws -> String {
            var operands: [(singleExpr: String, multi: [String])] = []
            var prev: ClassItem? = nil
            var opMode: UInt16 = 0 // 0=union, 0x26='&&', 0x2D='--'

            func appendOperand(_ singleExpr: String, multi: [String] = []) {
                if opMode == 0 && !operands.isEmpty {
                    let idx = operands.count - 1
                    operands[idx].singleExpr.append(singleExpr)
                    operands[idx].multi.append(contentsOf: multi)
                } else {
                    operands.append((singleExpr, multi))
                }
            }

            while pos < units.count {
                let u = units[pos]
                if u == 0x5D {
                    pos += 1
                    if operands.isEmpty {
                        return negated ? "[\\s\\S]" : "(?!)"
                    }
                    if opMode == 0x2D {
                        // Difference A -- B -- C:
                        // Multi-codepoint strings in B/C do NOT remove single codepoints from A.
                        var singleResult = operands[0].singleExpr
                        var multiResult = operands[0].multi
                        for i in 1..<operands.count {
                            let rhsSingle = operands[i].singleExpr
                            if !singleResult.isEmpty && !rhsSingle.isEmpty {
                                let lhsWrapped = singleResult.hasPrefix("[") ? singleResult : "[\(singleResult)]"
                                let rhsWrapped = rhsSingle.hasPrefix("[") ? rhsSingle : "[\(rhsSingle)]"
                                singleResult = "[\(lhsWrapped)--\(rhsWrapped)]"
                            }
                            if !operands[i].multi.isEmpty && !multiResult.isEmpty {
                                let rhsSet = Set(operands[i].multi)
                                multiResult.removeAll { rhsSet.contains($0) }
                            }
                        }
                        let singleClass: String
                        if singleResult.isEmpty {
                            singleClass = ""
                        } else if singleResult.hasPrefix("[") {
                            singleClass = negated ? "[^\(singleResult)]" : singleResult
                        } else {
                            singleClass = negated ? "[^\(singleResult)]" : "[\(singleResult)]"
                        }
                        if multiResult.isEmpty {
                            return singleClass.isEmpty ? "(?:(?!))" : singleClass
                        }
                        let sortedMulti = multiResult.sorted { $0.count > $1.count }
                        var alts = sortedMulti
                        if !singleClass.isEmpty { alts.append(singleClass) }
                        return "(?:\(alts.joined(separator: "|")))"
                    }
                    if opMode == 0x26 {
                        // Intersection A && B && C
                        var parts: [String] = []
                        var hasEmptySingle = false
                        var multiResult: [String]? = operands[0].multi
                        for i in 0..<operands.count {
                            let s = operands[i].singleExpr
                            if s.isEmpty {
                                hasEmptySingle = true
                            } else {
                                parts.append(s.hasPrefix("[") ? s : "[\(s)]")
                            }
                            if i > 0 {
                                let rhsSet = Set(operands[i].multi)
                                multiResult = multiResult?.filter { rhsSet.contains($0) }
                            }
                        }
                        let singleClass: String
                        if hasEmptySingle {
                            singleClass = negated ? "[\\s\\S]" : ""
                        } else {
                            singleClass = (negated ? "[^" : "[") + parts.joined(separator: "&&") + "]"
                        }
                        if let m = multiResult, !m.isEmpty {
                            var alts = m.sorted { $0.count > $1.count }
                            if !singleClass.isEmpty { alts.append(singleClass) }
                            return "(?:\(alts.joined(separator: "|")))"
                        }
                        return singleClass.isEmpty ? "(?:(?!))" : singleClass
                    }
                    // Union (opMode == 0)
                    let singleExpr = operands[0].singleExpr
                    let multi = operands[0].multi
                    if multi.isEmpty {
                        return (negated ? "[^" : "[") + singleExpr + "]"
                    }
                    var alts = multi.sorted { $0.count > $1.count }
                    if !singleExpr.isEmpty {
                        alts.append("[\(singleExpr)]")
                    }
                    return "(?:\(alts.joined(separator: "|")))"
                }
                // Nested [...] in v-mode
                if u == 0x5B {
                    let nested = try translateCharClass(ignoreCase: ignoreCase)
                    appendOperand(nested)
                    prev = .set(nested)
                    continue
                }
                // v-mode set operators -- and &&
                if (u == 0x2D || u == 0x26) && pos + 1 < units.count && units[pos + 1] == u {
                    if prev == nil {
                        throw JSRegExpError.invalidPattern("Missing operand before set operator")
                    }
                    if opMode != 0 && opMode != u {
                        throw JSRegExpError.invalidPattern("Cannot mix && and -- in character class")
                    }
                    opMode = u
                    pos += 2
                    prev = nil
                    if pos < units.count && units[pos] == 0x5D {
                        throw JSRegExpError.invalidPattern("Missing operand after set operator")
                    }
                    continue
                }
                // Single range '-'
                if u == 0x2D {
                    guard let prevItem = prev, case .single(let lo, _) = prevItem, pos + 1 < units.count, units[pos + 1] != 0x5D else {
                        throw JSRegExpError.invalidPattern("Invalid '-' in v-mode character class")
                    }
                    pos += 1
                    let nextItem = try parseVClassItem(ignoreCase: ignoreCase, inNegatedVClass: negated)
                    guard case .single(let hi, let hiStr) = nextItem else {
                        throw JSRegExpError.invalidPattern("Invalid character class range in v-mode")
                    }
                    if lo > hi {
                        throw JSRegExpError.invalidPattern("Range out of order in character class")
                    }
                    if !operands.isEmpty {
                        operands[operands.count - 1].singleExpr.append("-\(hiStr)")
                    }
                    prev = nil
                    continue
                }
                // Reserved double punctuators in v-mode
                if pos + 1 < units.count && units[pos + 1] == u && Self.isVReservedDoublePunctuator(u) {
                    throw JSRegExpError.invalidPattern("Reserved double punctuator in v-mode character class")
                }
                // Unescaped ClassSetSyntaxCharacter in v-mode
                if Self.isVClassSyntaxChar(u) {
                    throw JSRegExpError.invalidPattern("Unescaped syntax character in v-mode character class")
                }
                let item = try parseVClassItem(ignoreCase: ignoreCase, inNegatedVClass: negated)
                switch item {
                case .single(_, let s):
                    appendOperand(s)
                case .set(let s):
                    appendOperand(s)
                case .stringSet(let singles, let multi):
                    appendOperand(singles.joined(), multi: multi)
                }
                prev = item
            }
            throw JSRegExpError.invalidPattern("Unterminated character class")
        }

        private mutating func parseVClassItem(ignoreCase: Bool, inNegatedVClass: Bool) throws -> ClassItem {
            if units[pos] == 0x5C {
                return try parseClassEscape(ignoreCase: ignoreCase, inNegatedVClass: inNegatedVClass)
            }
            return parseClassLiteralChar()
        }

        private mutating func parseClassItem(ignoreCase: Bool) throws -> ClassItem {
            if units[pos] == 0x5C {
                return try parseClassEscape(ignoreCase: ignoreCase, inNegatedVClass: false)
            }
            return parseClassLiteralChar()
        }

        private mutating func parseClassLiteralChar() -> ClassItem {
            let u = units[pos]
            if u >= 0xD800 && u <= 0xDBFF && pos + 1 < units.count && units[pos + 1] >= 0xDC00 && units[pos + 1] <= 0xDFFF {
                // Without the flags `u` and `v`, each half of a surrogate pair is an atom, so only one half is
                // the start or the end of a range.
                let isInRange = !isUnicode
                    && (units[pos - 1] == 0x2D || (pos + 2 < units.count && units[pos + 2] == 0x2D))
                if !isInRange {
                    let cp = 0x10000 + ((UInt32(u) - 0xD800) << 10) + (UInt32(units[pos + 1]) - 0xDC00)
                    pos += 2
                    return .single(cp, Self.icuEscapeScalar(cp))
                }
            }
            pos += 1
            return .single(UInt32(u), Self.icuEscapeClassUnit(u))
        }

        private mutating func parseClassEscape(ignoreCase: Bool, inNegatedVClass: Bool) throws -> ClassItem {
            pos += 1 // consume '\'
            guard pos < units.count else {
                throw JSRegExpError.invalidPattern("Trailing backslash in character class")
            }
            let u = units[pos]
            switch u {
            case 0x62: pos += 1; return .single(0x08, "\\x08") // \b = backspace inside [...]
            case 0x66: pos += 1; return .single(0x0C, "\\f")
            case 0x6E: pos += 1; return .single(0x0A, "\\n")
            case 0x72: pos += 1; return .single(0x0D, "\\r")
            case 0x74: pos += 1; return .single(0x09, "\\t")
            case 0x76: pos += 1; return .single(0x0B, "\\x0B")
            case 0x2D: pos += 1; return .single(0x2D, "\\-")
            case 0x64: pos += 1; return .set("0-9")
            case 0x44: pos += 1; return .set("[^0-9]")
            case 0x73: pos += 1; return .set(JSRegExpCompiler.ecMAScriptWhitespaceClassBody)
            case 0x53: pos += 1; return .set("[^\(JSRegExpCompiler.ecMAScriptWhitespaceClassBody)]")
            case 0x77:
                pos += 1
                return .set(ignoreCase && isUnicode ? "A-Za-z0-9_\\u017F\\u212A" : "A-Za-z0-9_")
            case 0x57:
                pos += 1
                return .set(ignoreCase && isUnicode ? "[^A-Za-z0-9_\\u017F\\u212A]" : "[^A-Za-z0-9_]")
            case 0x30: // \0
                pos += 1
                if pos < units.count && units[pos] >= 0x30 && units[pos] <= 0x39 {
                    if isUnicode {
                        throw JSRegExpError.invalidPattern("Invalid decimal escape in character class")
                    }
                    var oct = 0
                    for _ in 0..<2 {
                        if pos < units.count && units[pos] >= 0x30 && units[pos] <= 0x37 {
                            let next = oct * 8 + Int(units[pos] - 0x30)
                            if next > 255 { break }
                            oct = next
                            pos += 1
                        } else {
                            break
                        }
                    }
                    return .single(UInt32(oct), String(format: "\\x%02X", oct))
                }
                return .single(0, "\\x00")
            case 0x31...0x37:
                if isUnicode {
                    throw JSRegExpError.invalidPattern("Invalid decimal escape in Unicode character class")
                }
                var oct = Int(u - 0x30)
                pos += 1
                for _ in 0..<2 {
                    if pos < units.count && units[pos] >= 0x30 && units[pos] <= 0x37 {
                        let next = oct * 8 + Int(units[pos] - 0x30)
                        if next > 255 { break }
                        oct = next
                        pos += 1
                    } else {
                        break
                    }
                }
                return .single(UInt32(oct), String(format: "\\x%02X", oct))
            case 0x38, 0x39:
                if isUnicode {
                    throw JSRegExpError.invalidPattern("Invalid decimal escape in Unicode character class")
                }
                pos += 1
                return .single(UInt32(u), String(UnicodeScalar(u)!))
            case 0x63: // \cX
                pos += 1
                if pos < units.count {
                    let c = units[pos]
                    if (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (!isUnicode && ((c >= 0x30 && c <= 0x39) || c == 0x5F)) {
                        pos += 1
                        let v = UInt32(c & 0x1F)
                        return .single(v, String(format: "\\x%02X", v))
                    }
                }
                if isUnicode {
                    throw JSRegExpError.invalidPattern("Invalid \\c escape in Unicode character class")
                }
                pos -= 1 // rewind so 'c' is parsed as literal on next iteration; emit '\'
                return .single(0x5C, "\\\\")
            case 0x78: // \xHH
                pos += 1
                if pos + 2 <= units.count,
                   let d0 = Self.hexDigit(units[pos]),
                   let d1 = Self.hexDigit(units[pos + 1]) {
                    pos += 2
                    let v = (d0 << 4) | d1
                    return .single(v, String(format: "\\x%02X", v))
                }
                if isUnicode {
                    throw JSRegExpError.invalidPattern("Invalid \\x escape in Unicode character class")
                }
                return .single(0x78, "x")
            case 0x75: // \uXXXX or \u{H+}
                pos += 1
                if isUnicode {
                    let cp = try parseUnicodeEscapeScalar(from: &pos, allowBraced: true, combineSurrogate: true)
                    return .single(cp, Self.icuEscapeScalar(cp))
                }
                if pos + 4 <= units.count,
                   let d0 = Self.hexDigit(units[pos]),
                   let d1 = Self.hexDigit(units[pos + 1]),
                   let d2 = Self.hexDigit(units[pos + 2]),
                   let d3 = Self.hexDigit(units[pos + 3]) {
                    pos += 4
                    let cp = (d0 << 12) | (d1 << 8) | (d2 << 4) | d3
                    return .single(cp, Self.icuEscapeScalar(cp))
                }
                return .single(0x75, "u")
            case 0x70, 0x50: // \p{...} / \P{...}
                let negated = (u == 0x50)
                pos += 1
                if !isUnicode {
                    return .single(UInt32(u), negated ? "P" : "p")
                }
                let propExpr = try parseUnicodePropertyEscape(negated: negated, ignoreCase: ignoreCase, inNegatedVClass: inNegatedVClass)
                if propExpr == "__CH_EMOJI_KEYCAP__" {
                    return .stringSet(singles: [], multi: Self.emojiKeycapMulti)
                }
                if propExpr.hasPrefix("__CH_EMOJI_PROP__:") {
                    let name = String(propExpr.dropFirst("__CH_EMOJI_PROP__:".count))
                    if let pat = JSRegExpEmojiData.icuPattern(for: name) {
                        return .stringSet(singles: [], multi: [pat])
                    }
                }
                return .set(propExpr)
            case 0x71: // \q{...} in v-mode
                if isVMode {
                    pos += 1
                    guard pos < units.count && units[pos] == 0x7B else {
                        throw JSRegExpError.invalidPattern("Missing '{' after \\q")
                    }
                    if inNegatedVClass {
                        throw JSRegExpError.invalidPattern("\\q{...} cannot be used inside negated character class")
                    }
                    pos += 1
                    var singles: [String] = []
                    var multi: [String] = []
                    var curUnits: [String] = []
                    var curRawScalars: [UInt32] = []
                    func flushQItem() {
                        if curRawScalars.count == 1 {
                            singles.append(curUnits[0])
                        } else {
                            // Escape outside-class syntax for alternation
                            let alt = curRawScalars.map { Self.icuEscapeScalar($0) }.joined()
                            multi.append(alt)
                        }
                        curUnits.removeAll(keepingCapacity: true)
                        curRawScalars.removeAll(keepingCapacity: true)
                    }
                    while pos < units.count && units[pos] != 0x7D {
                        if units[pos] == 0x7C {
                            flushQItem()
                            pos += 1
                        } else if units[pos] == 0x5C {
                            let item = try parseClassEscape(ignoreCase: ignoreCase, inNegatedVClass: false)
                            if case .single(let cp, let s) = item {
                                curUnits.append(s)
                                curRawScalars.append(cp)
                            } else {
                                throw JSRegExpError.invalidPattern("Invalid escape inside \\q{...}")
                            }
                        } else {
                            let item = parseClassLiteralChar()
                            if case .single(let cp, let s) = item {
                                curUnits.append(s)
                                curRawScalars.append(cp)
                            }
                        }
                    }
                    guard pos < units.count && units[pos] == 0x7D else {
                        throw JSRegExpError.invalidPattern("Unterminated \\q{...}")
                    }
                    pos += 1
                    flushQItem()
                    return .stringSet(singles: singles, multi: multi)
                }
                if isUnicode {
                    throw JSRegExpError.invalidPattern("Invalid escape \\q in Unicode RegExp")
                }
                pos += 1
                return .single(0x71, "q")
            default:
                if isVMode {
                    guard Self.isVClassIdentityEscape(u) else {
                        throw JSRegExpError.invalidPattern("Invalid escape in v-mode character class")
                    }
                    pos += 1
                    return .single(UInt32(u), Self.icuEscapeClassUnit(u))
                }
                if isUnicode {
                    guard Self.isUnicodeIdentityEscape(u) || u == 0x2D else {
                        throw JSRegExpError.invalidPattern("Invalid escape in Unicode character class")
                    }
                    pos += 1
                    return .single(UInt32(u), Self.icuEscapeClassUnit(u))
                }
                pos += 1
                return .single(UInt32(u), Self.icuEscapeClassUnit(u))
            }
        }

        // MARK: - Character Classification & ICU Escaping Helpers

        private static func hexDigit(_ u: UInt16) -> UInt32? {
            if u >= 0x30 && u <= 0x39 { return UInt32(u - 0x30) }
            if u >= 0x41 && u <= 0x46 { return UInt32(u - 0x41 + 10) }
            if u >= 0x61 && u <= 0x66 { return UInt32(u - 0x61 + 10) }
            return nil
        }

        private static func isUnicodeIdentityEscape(_ u: UInt16) -> Bool {
            switch u {
            case 0x5E, 0x24, 0x5C, 0x2E, 0x2A, 0x2B, 0x3F, 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D, 0x7C, 0x2F:
                return true // ^ $ \ . * + ? ( ) [ ] { } | /
            default:
                return false
            }
        }

        private static func isVClassIdentityEscape(_ u: UInt16) -> Bool {
            if isUnicodeIdentityEscape(u) { return true }
            switch u {
            case 0x26, 0x2D, 0x21, 0x23, 0x25, 0x2C, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x40, 0x60, 0x7E:
                return true // & - ! # % , : ; < = > @ ` ~
            default:
                return false
            }
        }

        private static func isVClassSyntaxChar(_ u: UInt16) -> Bool {
            switch u {
            case 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x2D, 0x7C:
                return true // ( ) [ ] { } / - |
            default:
                return false
            }
        }

        private static func isVReservedDoublePunctuator(_ u: UInt16) -> Bool {
            switch u {
            case 0x26, 0x21, 0x23, 0x24, 0x25, 0x2A, 0x2B, 0x2C, 0x2E, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x5E, 0x60, 0x7E:
                return true
            default:
                return false
            }
        }

        private static func isRegExpIdentStart(_ cp: UInt32) -> Bool {
            if cp == 0x24 || cp == 0x5F { return true } // $ _
            if (cp >= 0x41 && cp <= 0x5A) || (cp >= 0x61 && cp <= 0x7A) { return true }
            guard cp >= 0x80, let sc = Unicode.Scalar(cp) else { return false }
            return sc.properties.isXIDStart
        }

        private static func isRegExpIdentPart(_ cp: UInt32) -> Bool {
            if isRegExpIdentStart(cp) || cp == 0x200C || cp == 0x200D { return true }
            if cp >= 0x30 && cp <= 0x39 { return true }
            guard cp >= 0x80, let sc = Unicode.Scalar(cp) else { return false }
            return sc.properties.isXIDContinue
        }

        private static func icuEscapeScalar(_ cp: UInt32) -> String {
            if cp <= 0xFF {
                return String(format: "\\x%02X", cp)
            }
            if cp <= 0xFFFF {
                return String(format: "\\u%04X", cp)
            }
            return String(format: "\\U%08X", cp)
        }

        private static func icuEmitUnit(_ u: UInt16) -> String {
            if u < 0x20 || u == 0x7F || (u >= 0xD800 && u <= 0xDFFF) {
                return icuEscapeScalar(UInt32(u))
            }
            if let sc = Unicode.Scalar(u) {
                return String(sc)
            }
            return icuEscapeScalar(UInt32(u))
        }

        private static func icuEscapeLiteralUnit(_ u: UInt16) -> String {
            switch u {
            case 0x5E, 0x24, 0x5C, 0x2E, 0x2A, 0x2B, 0x3F, 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D, 0x7C:
                return "\\" + String(UnicodeScalar(u)!)
            default:
                return icuEmitUnit(u)
            }
        }

        private static func icuEscapeClassUnit(_ u: UInt16) -> String {
            switch u {
            case 0x5B, 0x5D, 0x5C, 0x2D, 0x5E, 0x26:
                // Escape [ ] \ - ^ & so ICU never sees nested set / -- / && / negation
                return "\\" + String(UnicodeScalar(u)!)
            default:
                return icuEmitUnit(u)
            }
        }

        private static func isValidScriptName(_ s: String) -> Bool {
            // ECMAScript allows canonical and 4-letter ISO 15924 script names (no arbitrary aliases)
            if s.isEmpty { return false }
            // Fast check: reject obvious non-script values (lowercase-only names, numbers, etc.)
            guard let first = s.first, first.isUppercase else { return false }
            return JSRegExpCompiler.validScriptNames.contains(s)
        }
    }

    private static let validScriptNames: Set<String> = [
        "Adlam", "Adlm", "Ahom", "Anatolian_Hieroglyphs", "Hluw", "Arabic", "Arab", "Armenian", "Armn",
        "Avestan", "Avst", "Balinese", "Bali", "Bamum", "Bamu", "Bassa_Vah", "Bass", "Batak", "Batk",
        "Bengali", "Beng", "Bhaiksuki", "Bhks", "Bopomofo", "Bopo", "Brahmi", "Brah", "Braille", "Brai",
        "Buginese", "Bugi", "Buhid", "Buhd", "Canadian_Aboriginal", "Cans", "Carian", "Cari",
        "Caucasian_Albanian", "Aghb", "Chakma", "Cakm", "Cham", "Cherokee", "Cher", "Chorasmian", "Chrs",
        "Common", "Zyyy", "Coptic", "Copt", "Qaac", "Cuneiform", "Xsux", "Cypriot", "Cprt",
        "Cypro_Minoan", "Cpmn", "Cyrillic", "Cyrl", "Deseret", "Dsrt", "Devanagari", "Deva",
        "Dives_Akuru", "Diak", "Dogra", "Dogr", "Duployan", "Dupl", "Egyptian_Hieroglyphs", "Egyp",
        "Elbasan", "Elba", "Elymaic", "Elym", "Ethiopic", "Ethi", "Garay", "Gara", "Georgian", "Geor",
        "Glagolitic", "Glag", "Gothic", "Goth", "Grantha", "Gran", "Greek", "Grek", "Gujarati", "Gujr",
        "Gunjala_Gondi", "Gong", "Gurmukhi", "Guru", "Gurung_Khema", "Gukh", "Han", "Hani",
        "Hangul", "Hang", "Hanifi_Rohingya", "Rohg", "Hanunoo", "Hano", "Hatran", "Hatr", "Hebrew", "Hebr",
        "Hiragana", "Hira", "Imperial_Aramaic", "Armi", "Inherited", "Zinh", "Qaai",
        "Inscriptional_Pahlavi", "Phli", "Inscriptional_Parthian", "Prti", "Javanese", "Java",
        "Kaithi", "Kthi", "Kannada", "Knda", "Katakana", "Kana", "Kawi", "Kayah_Li", "Kali",
        "Kharoshthi", "Khar", "Khitan_Small_Script", "Kits", "Khmer", "Khmr", "Khojki", "Khoj",
        "Khudawadi", "Sind", "Kirat_Rai", "Krai", "Lao", "Laoo", "Latin", "Latn", "Lepcha", "Lepc",
        "Limbu", "Limb", "Linear_A", "Lina", "Linear_B", "Linb", "Lisu", "Lycian", "Lyci", "Lydian", "Lydi",
        "Mahajani", "Mahj", "Makasar", "Maka", "Malayalam", "Mlym", "Mandaic", "Mand", "Manichaean", "Mani",
        "Marchen", "Marc", "Masaram_Gondi", "Gonm", "Medefaidrin", "Medf", "Meetei_Mayek", "Mtei",
        "Mende_Kikakui", "Mend", "Meroitic_Cursive", "Merc", "Meroitic_Hieroglyphs", "Mero", "Miao", "Plrd",
        "Modi", "Mongolian", "Mong", "Mro", "Mroo", "Multani", "Mult", "Myanmar", "Mymr",
        "Nabataean", "Nbat", "Nag_Mundari", "Nagm", "Nandinagari", "Nand", "New_Tai_Lue", "Talu",
        "Newa", "Nko", "Nkoo", "Nushu", "Nshu", "Nyiakeng_Puachue_Hmong", "Hmnp", "Ogham", "Ogam",
        "Ol_Chiki", "Olck", "Ol_Onal", "Onao", "Old_Hungarian", "Hung", "Old_Italic", "Ital",
        "Old_North_Arabian", "Narb", "Old_Permic", "Perm", "Old_Persian", "Xpeo", "Old_Sogdian", "Sogo",
        "Old_South_Arabian", "Sarb", "Old_Turkic", "Orkh", "Old_Uyghur", "Ougr", "Oriya", "Orya",
        "Osage", "Osge", "Osmanya", "Osma", "Pahawh_Hmong", "Hmng", "Palmyrene", "Palm",
        "Pau_Cin_Hau", "Pauc", "Phags_Pa", "Phag", "Phoenician", "Phnx", "Psalter_Pahlavi", "Phlp",
        "Rejang", "Rjng", "Runic", "Runr", "Samaritan", "Samr", "Saurashtra", "Saur", "Sharada", "Shrd",
        "Shavian", "Shaw", "Siddham", "Sidd", "SignWriting", "Sgnw", "Sinhala", "Sinh", "Sogdian", "Sogd",
        "Sora_Sompeng", "Sora", "Soyombo", "Soyo", "Sundanese", "Sund", "Sunuwar", "Sunu",
        "Syloti_Nagri", "Sylo", "Syriac", "Syrc", "Tagalog", "Tglg", "Tagbanwa", "Tagb",
        "Tai_Le", "Tale", "Tai_Tham", "Lana", "Tai_Viet", "Tavt", "Takri", "Takr", "Tamil", "Taml",
        "Tangsa", "Tnsa", "Tangut", "Tang", "Telugu", "Telu", "Thaana", "Thaa", "Thai", "Tibetan", "Tibt",
        "Tifinagh", "Tfng", "Tirhuta", "Tirh", "Todhri", "Todr", "Toto", "Tulu_Tigalari", "Tutg",
        "Ugaritic", "Ugar", "Unknown", "Zzzz", "Vai", "Vaii", "Vithkuqi", "Vith", "Wancho", "Wcho", "Warang_Citi", "Wara",
        "Yezidi", "Yezi", "Yi", "Yiii", "Zanabazar_Square", "Zanb",
        "Tai_Yo", "Tayo", "Beria_Erfe", "Berf", "Sidetic", "Sidt", "Tolong_Siki", "Tols",
    ]
}
