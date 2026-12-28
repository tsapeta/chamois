import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - ECMA-402 Intl Built-in (backed by Apple Foundation / System ICU)

enum JSIntlBacking {
    case locale(IntlLocaleData)
    case numberFormat(IntlNumberFormatData)
    case dateTimeFormat(IntlDateTimeFormatData)
    case collator(IntlCollatorData)
    case pluralRules(IntlPluralRulesData)
    case segmenter(IntlSegmenterData)
    case segments(IntlSegmentsData)
    case segmentIterator(IntlSegmentIteratorData)
    case listFormat(IntlListFormatData)
    case relativeTimeFormat(IntlRelativeTimeFormatData)
    case displayNames(IntlDisplayNamesData)
}

// MARK: - Backing Data Structs

struct IntlParsedTag: Sendable {
    var language: String
    var script: String?
    var region: String?
    var variants: [String]
    var uAttributes: [String]
    var uKeywords: [String: String] // key -> type ("" means boolean true)
    var otherExtensions: [(key: String, value: String)]
    var privateUse: String?

    var baseName: String {
        var parts = [language]
        if let s = script { parts.append(s) }
        if let r = region { parts.append(r) }
        parts.append(contentsOf: variants.sorted())
        return parts.joined(separator: "-")
    }

    func canonicalString() -> String {
        var parts = [baseName]
        var exts: [(String, String)] = otherExtensions
        if !uAttributes.isEmpty || !uKeywords.isEmpty {
            var uParts: [String] = []
            var seenAttr: Set<String> = []
            for a in uAttributes.sorted() {
                if seenAttr.insert(a).inserted { uParts.append(a) }
            }
            for k in uKeywords.keys.sorted() {
                uParts.append(k)
                if let v = uKeywords[k], !v.isEmpty, v != "true" {
                    uParts.append(v)
                }
            }
            exts.append(("u", uParts.joined(separator: "-")))
        }
        exts.sort { $0.0 < $1.0 }
        for (k, v) in exts {
            parts.append("\(k)-\(v)")
        }
        if let p = privateUse, !p.isEmpty {
            parts.append("x-\(p)")
        }
        return parts.joined(separator: "-")
    }
}

struct IntlLocaleData {
    let tag: String
    let parsed: IntlParsedTag
}

struct IntlNumberFormatData {
    let locale: String
    let numberingSystem: String
    let style: String // decimal | percent | currency | unit
    let currency: String?
    let currencyDisplay: String?
    let currencySign: String?
    let unit: String?
    let unitDisplay: String?
    let minimumIntegerDigits: Int
    let minimumFractionDigits: Int?
    let maximumFractionDigits: Int?
    let minimumSignificantDigits: Int?
    let maximumSignificantDigits: Int?
    let useGrouping: String // "auto" | "always" | "min2" | "false"
    let notation: String // standard | scientific | engineering | compact
    let compactDisplay: String?
    let signDisplay: String // auto | never | always | exceptZero | negative
    let roundingMode: String
    let roundingIncrement: Int
    let roundingPriority: String
    let trailingZeroDisplay: String
}

struct IntlDateTimeFormatData: Equatable {
    let locale: String
    let calendar: String
    let numberingSystem: String
    let timeZone: String
    let hourCycle: String?
    let hour12: Bool?
    let dateStyle: String?
    let timeStyle: String?
    let weekday: String?
    let era: String?
    let year: String?
    let month: String?
    let day: String?
    let dayPeriod: String?
    let hour: String?
    let minute: String?
    let second: String?
    let fractionalSecondDigits: Int?
    let timeZoneName: String?
}

struct IntlCollatorData {
    let locale: String
    let usage: String // sort | search
    let sensitivity: String // base | accent | case | variant
    let ignorePunctuation: Bool
    let numeric: Bool
    let caseFirst: String // upper | lower | false
    let collation: String
    /// Whether `compareASCII` gives the order of this collator.
    let hasASCIIOrder: Bool

    init(locale: String, usage: String, sensitivity: String, ignorePunctuation: Bool, numeric: Bool, caseFirst: String, collation: String) {
        self.locale = locale
        self.usage = usage
        self.sensitivity = sensitivity
        self.ignorePunctuation = ignorePunctuation
        self.numeric = numeric
        self.caseFirst = caseFirst
        self.collation = collation
        self.hasASCIIOrder = !ignorePunctuation && IntlFormatterEngine.hasRootASCIIOrder(locale)
    }
}

struct IntlPluralRulesData {
    let locale: String
    let type: String // cardinal | ordinal
    let minimumIntegerDigits: Int
    let minimumFractionDigits: Int?
    let maximumFractionDigits: Int?
    let minimumSignificantDigits: Int?
    let maximumSignificantDigits: Int?
    let roundingMode: String
    let roundingIncrement: Int
    let roundingPriority: String
    let trailingZeroDisplay: String
}

struct IntlSegmenterData {
    let locale: String
    let granularity: String // grapheme | word | sentence
}

struct IntlSegmentEntry {
    let segment: String
    let index: Int // UTF-16 code unit offset
    let utf16Length: Int
    let isWordLike: Bool?
}

struct IntlSegmentsData {
    let locale: String
    let granularity: String
    let input: String
    let entries: [IntlSegmentEntry]
}

final class IntlSegmentIteratorData {
    let input: String
    let entries: [IntlSegmentEntry]
    let granularity: String
    var cursor: Int = 0

    init(input: String, entries: [IntlSegmentEntry], granularity: String) {
        self.input = input
        self.entries = entries
        self.granularity = granularity
    }
}

struct IntlListFormatData {
    let locale: String
    let type: String // conjunction | disjunction | unit
    let style: String // long | short | narrow
}

struct IntlRelativeTimeFormatData {
    let locale: String
    let numberingSystem: String
    let style: String // long | short | narrow
    let numeric: String // always | auto
}

struct IntlDisplayNamesData {
    let locale: String
    let style: String // long | short | narrow
    let type: String // language | region | script | currency | calendar | dateTimeField
    let fallback: String // code | none
    let languageDisplay: String? // dialect | standard
}

// MARK: - BCP-47 / UTS #35 Engine & System ICU Metadata Cache

enum IntlTagEngine {
    static let systemDefaultLocale: String = {
        var raw = Locale.current.identifier
        if let at = raw.firstIndex(of: "@") {
            raw = String(raw[..<at])
        }
        raw = raw.replacingOccurrences(of: "_", with: "-")
        if let parsed = try? parseAndCanonicalize(raw) {
            return parsed.canonicalString()
        }
        return "en-US"
    }()

    static let availableLocales: Set<String> = {
        var set: Set<String> = []
        set.reserveCapacity(Locale.availableIdentifiers.count + 16)
        for rawId in Locale.availableIdentifiers {
            let clean = rawId.replacingOccurrences(of: "_", with: "-")
            if let parsed = try? parseAndCanonicalize(clean) {
                set.insert(parsed.baseName)
                set.insert(parsed.language)
            }
        }
        set.insert(systemDefaultLocale)
        return set
    }()

    static let canonicalTimeZoneMap: [String: String] = {
        var map: [String: String] = [:]
        map.reserveCapacity(TimeZone.knownTimeZoneIdentifiers.count + 64)
        for tz in TimeZone.knownTimeZoneIdentifiers {
            map[tz.lowercased()] = tz
        }
        for off in 1...12 {
            let id = "Etc/GMT+\(off)"
            map[id.lowercased()] = id
        }
        for off in 1...14 {
            let id = "Etc/GMT-\(off)"
            map[id.lowercased()] = id
        }
        map["utc"] = "UTC"
        map["etc/utc"] = "UTC"
        map["etc/uct"] = "UTC"
        map["etc/gmt"] = "UTC"
        map["gmt"] = "UTC"
        map["z"] = "UTC"
        return map
    }()

    static let supportedTimeZonesSorted: [String] = {
        var set = Set(TimeZone.knownTimeZoneIdentifiers)
        set.insert("UTC")
        for off in 1...12 { set.insert("Etc/GMT+\(off)") }
        for off in 1...14 { set.insert("Etc/GMT-\(off)") }
        return set.sorted()
    }()

    static let supportedCurrenciesSorted: [String] = {
        #if canImport(Darwin)
        Locale.Currency.isoCurrencies.map { $0.identifier.uppercased() }.sorted()
        #else
        Locale.isoCurrencyCodes.map { $0.uppercased() }.sorted()
        #endif
    }()

    static let supportedCalendarsSorted: [String] = [
        "buddhist", "chinese", "coptic", "dangi", "ethioaa", "ethiopic",
        "gregory", "hebrew", "indian", "islamic-civil",
        "islamic-tbla", "islamic-umalqura", "iso8601",
        "japanese", "persian", "roc",
    ]

    static let supportedCollationsSorted: [String] = [
        "big5han", "compat", "dict", "direct", "ducet", "emoji", "eor",
        "gb2312", "phonebk", "phonetic", "pinyin", "reformed", "searchjl",
        "stroke", "trad", "unihan", "zhuyin",
    ]

    static let supportedNumberingSystemsSorted: [String] = [
        "adlm", "ahom", "arab", "arabext", "bali", "beng", "bhks", "brah",
        "cakm", "cham", "deva", "diak", "fullwide", "gara", "gong", "gonm", "gujr",
        "guru", "gukh", "hanidec", "hmng", "hmnp", "java", "kali", "kawi", "khmr", "knda",
        "krai", "lana", "lanatham", "laoo", "latn", "lepc", "limb", "mathbold",
        "mathdbl", "mathmono", "mathsanb", "mathsans", "mlym", "modi",
        "mong", "mroo", "mtei", "mymr", "mymrepka", "mymrpao", "mymrshan", "mymrtlng", "nagm", "newa",
        "nkoo", "olck", "onao", "orya", "osma", "rohg", "saur", "segment", "shrd",
        "sind", "sinh", "sora", "sund", "sunu", "takr", "talu", "tamldec", "telu",
        "thai", "tibt", "tirh", "tnsa", "vaii", "wara", "wcho",
    ]

    static let sanctionedUnitsSorted: [String] = [
        "acre", "bit", "byte", "celsius", "centimeter", "day", "degree",
        "fahrenheit", "fluid-ounce", "foot", "gallon", "gigabit", "gigabyte",
        "gram", "hectare", "hour", "inch", "kilobit", "kilobyte", "kilogram",
        "kilometer", "liter", "megabit", "megabyte", "meter", "microsecond",
        "mile", "mile-scandinavian", "milliliter", "millimeter", "millisecond",
        "minute", "month", "nanosecond", "ounce", "percent", "petabyte",
        "pound", "second", "stone", "terabit", "terabyte", "week", "yard", "year",
    ]

    static let sanctionedUnitSet: Set<String> = Set(sanctionedUnitsSorted)

    static let grandfatheredMap: [String: String] = [
        "art-lojban": "jbo",
        "cel-gaulish": "xtg",
        "en-gb-oed": "en-GB-oxendict",
        "i-ami": "ami",
        "i-bnn": "bnn",
        "i-hak": "hak",
        "i-klingon": "tlh",
        "i-lux": "lb",
        "i-navajo": "nv",
        "i-pwn": "pwn",
        "i-tao": "tao",
        "i-tay": "tay",
        "i-tsu": "tsu",
        "no-bok": "nb",
        "no-nyn": "nn",
        "sgn-be-fr": "sfb",
        "sgn-be-nl": "vgt",
        "sgn-ch-de": "sgg",
        "zh-guoyu": "zh",
        "zh-hakka": "hak",
        "zh-min-nan": "nan",
        "zh-xiang": "hsn",
    ]

    static let deprecatedLanguageMap: [String: String] = [
        "in": "id", "iw": "he", "ji": "yi", "jw": "jv", "mo": "ro",
        "tl": "fil", "sh": "sr-Latn", "cmn": "zh", "scc": "sr", "scr": "hr",
    ]

    static let deprecatedRegionMap: [String: String] = [
        "BU": "MM", "CS": "RS", "DD": "DE", "FX": "FR", "NH": "VU",
        "RH": "ZW", "SU": "RU", "TP": "TL", "UK": "GB", "YD": "YE",
        "YU": "RS", "ZR": "CD",
    ]

    static let numberingSystemDigits: [String: [Character]] = [
        "latn": Array("0123456789"),
        "arab": Array("٠١٢٣٤٥٦٧٨٩"),
        "arabext": Array("۰۱۲۳۴۵۶۷۸۹"),
        "beng": Array("০১২৩৪৫৬৭৮৯"),
        "deva": Array("०१२३४५६७८९"),
        "fullwide": Array("０１２３４５６７８９"),
        "gujr": Array("૦૧૨૩૪૫૬૭૮૯"),
        "guru": Array("੦੧੨੩੪੫੬੭੮੯"),
        "hanidec": Array("〇一二三四五六七八九"),
        "khmr": Array("០១២៣៤៥៦៧៨៩"),
        "knda": Array("೦೧೨೩೪೫೬೭೮೯"),
        "laoo": Array("໐໑໒໓໔໕໖໗໘໙"),
        "mlym": Array("൦൧൨൩൪൫൬൭൮൯"),
        "mymr": Array("၀၁၂၃၄၅၆၇၈၉"),
        "orya": Array("୦୧୨୩୪୫୬୭୮୯"),
        "tamldec": Array("௦௧௨௩௪௫௬௭௮௯"),
        "telu": Array("౦౧౨౩౪౫౬౭౮౯"),
        "thai": Array("๐๑๒๓๔๕๖๗๘๙"),
        "tibt": Array("༠༡༢༣༤༥༦༧༨༩"),
    ]

    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
    }

    private static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 48 && b <= 57
    }

    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || isASCIIDigit(b)
    }

    static func isAllAlpha(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy(isASCIIAlpha)
    }

    static func isAllDigit(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy(isASCIIDigit)
    }

    static func isAllAlnum(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy(isASCIIAlnum)
    }

    static func isValidVariant(_ s: String) -> Bool {
        let len = s.utf8.count
        if len >= 5 && len <= 8 { return isAllAlnum(s) }
        if len == 4, let first = s.utf8.first, isASCIIDigit(first) { return isAllAlnum(s) }
        return false
    }

    static func isValidLanguageSubtag(_ s: String) -> Bool {
        let len = s.utf8.count
        return ((len >= 2 && len <= 3) || (len >= 5 && len <= 8)) && isAllAlpha(s)
    }

    static func isValidScriptSubtag(_ s: String) -> Bool {
        s.utf8.count == 4 && isAllAlpha(s)
    }

    static func isValidRegionSubtag(_ s: String) -> Bool {
        (s.utf8.count == 2 && isAllAlpha(s)) || (s.utf8.count == 3 && isAllDigit(s))
    }

    static func isValidUKey(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        return bytes.count == 2 && isASCIIAlnum(bytes[0]) && isASCIIAlpha(bytes[1])
    }

    static func isValidUTypeSubtag(_ s: String) -> Bool {
        let len = s.utf8.count
        return len >= 3 && len <= 8 && isAllAlnum(s)
    }

    static func isValidTKey(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        return bytes.count == 2 && isASCIIAlpha(bytes[0]) && isASCIIDigit(bytes[1])
    }

    static func titleCase(_ s: String) -> String {
        let low = s.lowercased()
        guard let first = low.first else { return low }
        return first.uppercased() + low.dropFirst()
    }

    static func parseAndCanonicalize(_ rawTag: String) throws -> IntlParsedTag {
        guard !rawTag.isEmpty else {
            throw VMError.jsException("RangeError: Invalid language tag: empty string")
        }
        // Must be pure ASCII with no underscores or empty subtags
        for b in rawTag.utf8 {
            if !(isASCIIAlnum(b) || b == 45) { // '-'
                throw VMError.jsException("RangeError: Invalid language tag: \(rawTag)")
            }
        }
        if rawTag.hasPrefix("-") || rawTag.hasSuffix("-") || rawTag.contains("--") {
            throw VMError.jsException("RangeError: Invalid language tag: \(rawTag)")
        }

        let lower = rawTag.lowercased()
        if let mapped = grandfatheredMap[lower] {
            return try parseAndCanonicalize(mapped)
        }

        let subtags = lower.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard !subtags.isEmpty else {
            throw VMError.jsException("RangeError: Invalid language tag: \(rawTag)")
        }

        var idx = 0
        // Private-use only tags ("x-...") are not valid Unicode locale identifiers in ECMA-402.
        guard isValidLanguageSubtag(subtags[idx]) else {
            throw VMError.jsException("RangeError: Invalid language tag: \(rawTag)")
        }
        var language = subtags[idx]
        idx += 1

        // Optional extlang (BCP-47): up to 3 three-letter alpha subtags if language is 2-3 letters.
        var extlangs: [String] = []
        if language.count <= 3 {
            while idx < subtags.count && extlangs.count < 3 && subtags[idx].count == 3 && isAllAlpha(subtags[idx]) {
                // Only treat as extlang if we haven't seen script/region yet (3-alpha cannot be script/region/variant/singleton)
                extlangs.append(subtags[idx])
                idx += 1
            }
            if extlangs.count > 1 {
                throw VMError.jsException("RangeError: Invalid language tag (multiple extlangs): \(rawTag)")
            }
            if let ext = extlangs.first {
                // Known BCP-47 extlang replacements (e.g. zh-cmn -> zh, zh-yue -> yue)
                if language == "zh" && ext == "cmn" {
                    language = "zh"
                } else {
                    language = ext
                }
            }
        }

        var script: String? = nil
        if idx < subtags.count && isValidScriptSubtag(subtags[idx]) {
            script = titleCase(subtags[idx])
            idx += 1
        }

        var region: String? = nil
        if idx < subtags.count && isValidRegionSubtag(subtags[idx]) {
            let r = subtags[idx].uppercased()
            region = deprecatedRegionMap[r] ?? r
            idx += 1
        }

        // Apply deprecated language mapping (e.g. "sh" -> "sr-Latn")
        if let mappedLang = deprecatedLanguageMap[language] {
            if mappedLang.contains("-") {
                let parts = mappedLang.split(separator: "-").map(String.init)
                language = parts[0]
                if script == nil && parts.count > 1 {
                    script = parts[1]
                }
            } else {
                language = mappedLang
            }
        }

        var variants: [String] = []
        var seenVariants: Set<String> = []
        while idx < subtags.count && isValidVariant(subtags[idx]) {
            let v = subtags[idx]
            if !seenVariants.insert(v).inserted {
                throw VMError.jsException("RangeError: Duplicate variant subtag '\(v)' in \(rawTag)")
            }
            variants.append(v)
            idx += 1
        }

        var uAttributes: [String] = []
        var uKeywords: [String: String] = [:]
        var otherExtensions: [(key: String, value: String)] = []
        var seenSingletons: Set<String> = []
        var privateUse: String? = nil

        while idx < subtags.count {
            let tok = subtags[idx]
            guard tok.utf8.count == 1, isASCIIAlnum(tok.utf8.first!) else {
                throw VMError.jsException("RangeError: Invalid subtag '\(tok)' in \(rawTag)")
            }
            idx += 1
            if tok == "x" {
                var pParts: [String] = []
                while idx < subtags.count {
                    let p = subtags[idx]
                    guard p.utf8.count >= 1 && p.utf8.count <= 8 && isAllAlnum(p) else {
                        throw VMError.jsException("RangeError: Invalid private-use subtag '\(p)' in \(rawTag)")
                    }
                    pParts.append(p)
                    idx += 1
                }
                guard !pParts.isEmpty else {
                    throw VMError.jsException("RangeError: Empty private-use extension in \(rawTag)")
                }
                privateUse = pParts.joined(separator: "-")
                break
            }

            if !seenSingletons.insert(tok).inserted {
                throw VMError.jsException("RangeError: Duplicate singleton '\(tok)' in \(rawTag)")
            }

            if tok == "u" {
                var hadContent = false
                // Optional attributes (3..8 alnum) before any 2-char ukey
                while idx < subtags.count && subtags[idx].utf8.count != 1 && !isValidUKey(subtags[idx]) {
                    guard isValidUTypeSubtag(subtags[idx]) else {
                        throw VMError.jsException("RangeError: Invalid Unicode extension attribute '\(subtags[idx])' in \(rawTag)")
                    }
                    uAttributes.append(subtags[idx])
                    hadContent = true
                    idx += 1
                }
                while idx < subtags.count && subtags[idx].utf8.count != 1 {
                    guard isValidUKey(subtags[idx]) else {
                        throw VMError.jsException("RangeError: Invalid Unicode extension key '\(subtags[idx])' in \(rawTag)")
                    }
                    let key = subtags[idx]
                    hadContent = true
                    idx += 1
                    var typeParts: [String] = []
                    while idx < subtags.count && subtags[idx].utf8.count != 1 && !isValidUKey(subtags[idx]) {
                        guard isValidUTypeSubtag(subtags[idx]) else {
                            throw VMError.jsException("RangeError: Invalid Unicode extension type '\(subtags[idx])' in \(rawTag)")
                        }
                        typeParts.append(subtags[idx])
                        idx += 1
                    }
                    let joined = typeParts.joined(separator: "-")
                    // Per UTS #35, first occurrence wins for duplicate keys.
                    if uKeywords[key] == nil {
                        uKeywords[key] = canonicalizeUValue(key: key, value: joined)
                    }
                }
                guard hadContent else {
                    throw VMError.jsException("RangeError: Empty Unicode extension in \(rawTag)")
                }
            } else if tok == "t" {
                var tParts: [String] = []
                while idx < subtags.count && subtags[idx].utf8.count != 1 {
                    let sub = subtags[idx]
                    guard sub.utf8.count >= 2 && sub.utf8.count <= 8 && isAllAlnum(sub) else {
                        throw VMError.jsException("RangeError: Invalid transformed extension subtag '\(sub)' in \(rawTag)")
                    }
                    tParts.append(sub)
                    idx += 1
                }
                guard !tParts.isEmpty else {
                    throw VMError.jsException("RangeError: Empty transformed extension in \(rawTag)")
                }
                // Basic structural validation: either starts with tlang (2-3/5-8 alpha) or tkey ([a-z][0-9])
                if !isValidLanguageSubtag(tParts[0]) && !isValidTKey(tParts[0]) {
                    throw VMError.jsException("RangeError: Invalid transformed extension in \(rawTag)")
                }
                otherExtensions.append(("t", tParts.joined(separator: "-")))
            } else {
                var eParts: [String] = []
                while idx < subtags.count && subtags[idx].utf8.count != 1 {
                    let sub = subtags[idx]
                    guard sub.utf8.count >= 2 && sub.utf8.count <= 8 && isAllAlnum(sub) else {
                        throw VMError.jsException("RangeError: Invalid extension subtag '\(sub)' in \(rawTag)")
                    }
                    eParts.append(sub)
                    idx += 1
                }
                guard !eParts.isEmpty else {
                    throw VMError.jsException("RangeError: Empty extension '-\(tok)-' in \(rawTag)")
                }
                otherExtensions.append((tok, eParts.joined(separator: "-")))
            }
        }

        return IntlParsedTag(
            language: language,
            script: script,
            region: region,
            variants: variants.sorted(),
            uAttributes: uAttributes.sorted(),
            uKeywords: uKeywords,
            otherExtensions: otherExtensions,
            privateUse: privateUse
        )
    }

    static func canonicalizeUValue(key: String, value: String) -> String {
        if value == "true" || value == "yes" {
            if ["kb", "kc", "kh", "kk", "kn"].contains(key) { return "" }
            if value == "true" { return "" }
        }
        if key == "ca" {
            switch value {
            case "gregorian": return "gregory"
            case "ethioaa", "ethiopic-amete-alem": return "ethioaa"
            case "islamicc": return "islamic-civil"
            default: return value
            }
        }
        if key == "co" {
            switch value {
            case "dictionary": return "dict"
            case "phonebook": return "phonebk"
            case "traditional": return "trad"
            default: return value
            }
        }
        if key == "ks" {
            switch value {
            case "primary": return "level1"
            case "secondary": return "level2"
            case "tertiary": return "level3"
            case "quaternary": return "level4"
            default: return value
            }
        }
        if key == "ms" && value == "imperial" {
            return "uksystem"
        }
        return value
    }

    static func bestAvailableLocale(_ candidate: String) -> String? {
        // Strip extensions first
        var cur = candidate
        if let parsed = try? parseAndCanonicalize(candidate) {
            cur = parsed.baseName
        }
        // `availableLocales` contains the system default locale. This check gives the same result
        // for it without the one-time parse of all available identifiers.
        if cur == systemDefaultLocale { return cur }
        while true {
            if availableLocales.contains(cur) { return cur }
            guard let dash = cur.lastIndex(of: "-") else { return nil }
            var next = String(cur[..<dash])
            // If truncated right after a singleton (length 1), drop singleton too
            if let prevDash = next.lastIndex(of: "-") {
                let tail = next[next.index(after: prevDash)...]
                if tail.count == 1 {
                    next = String(next[..<prevDash])
                }
            }
            if next.isEmpty { return nil }
            cur = next
        }
    }

    static func resolveLocale(
        requested: [String],
        relevantKeys: [String],
        optOverrides: [String: String?]
    ) -> (locale: String, dataLocale: String, extensions: [String: String]) {
        var matchedTag: String? = nil
        var matchedDataLocale: String? = nil
        for req in requested {
            if let avail = bestAvailableLocale(req) {
                matchedTag = req
                matchedDataLocale = avail
                break
            }
        }
        let chosenRaw = matchedTag ?? systemDefaultLocale
        let dataLocale = matchedDataLocale ?? (bestAvailableLocale(systemDefaultLocale) ?? "en-US")
        let parsed = (try? parseAndCanonicalize(chosenRaw)) ?? IntlParsedTag(
            language: "en", script: nil, region: "US", variants: [], uAttributes: [], uKeywords: [:], otherExtensions: [], privateUse: nil
        )

        var resolvedExt: [String: String] = [:]
        var outUKeywords: [String: String] = [:]

        for key in relevantKeys {
            let tagVal = parsed.uKeywords[key]
            let optVal = optOverrides[key] ?? nil
            if let ov = optVal {
                resolvedExt[key] = ov
                // Only preserve in resolved locale string if the requested tag also had the same value
                if let tv = tagVal, tv == ov {
                    outUKeywords[key] = tv
                }
            } else if let tv = tagVal, isSupportedExtensionValue(key: key, value: tv) {
                resolvedExt[key] = tv
                outUKeywords[key] = tv
            }
        }

        var resultTag = parsed.baseName
        if !outUKeywords.isEmpty {
            var uParts: [String] = []
            for k in outUKeywords.keys.sorted() {
                uParts.append(k)
                if let v = outUKeywords[k], !v.isEmpty, v != "true" {
                    uParts.append(v)
                }
            }
            resultTag += "-u-" + uParts.joined(separator: "-")
        }
        return (resultTag, dataLocale, resolvedExt)
    }

    static func isSupportedExtensionValue(key: String, value: String) -> Bool {
        switch key {
        case "ca": return supportedCalendarsSorted.contains(value)
        case "nu": return supportedNumberingSystemsSorted.contains(value)
        case "co": return supportedCollationsSorted.contains(value)
        case "hc": return ["h11", "h12", "h23", "h24"].contains(value)
        case "kf": return ["upper", "lower", "false"].contains(value)
        case "kn": return value.isEmpty || value == "true" || value == "false"
        default: return !value.isEmpty
        }
    }

    static func canonicalizeTimeZone(_ raw: String) throws -> String {
        if let mapped = canonicalTimeZoneMap[raw.lowercased()] {
            return mapped
        }
        // Accept ISO-8601 offset time zones like "+02:00", "-05:30", "+00:00", "+0530"
        if parseOffsetTimeZoneSeconds(raw) != nil {
            return normalizeOffsetTimeZone(raw)
        }
        throw VMError.jsException("RangeError: Invalid time zone specified: \(raw)")
    }

    static func parseOffsetTimeZoneSeconds(_ raw: String) -> Int? {
        let bytes = Array(raw.utf8)
        guard bytes.count == 5 || bytes.count == 6 else { return nil }
        guard bytes[0] == 43 || bytes[0] == 45 else { return nil } // '+' or '-'
        let sign = bytes[0] == 45 ? -1 : 1
        let h1 = bytes[1], h2 = bytes[2]
        guard isASCIIDigit(h1), isASCIIDigit(h2) else { return nil }
        let mIdx: Int
        if bytes.count == 6 {
            guard bytes[3] == 58 else { return nil } // ':'
            mIdx = 4
        } else {
            mIdx = 3
        }
        let m1 = bytes[mIdx], m2 = bytes[mIdx + 1]
        guard isASCIIDigit(m1), isASCIIDigit(m2) else { return nil }
        let hours = Int(h1 - 48) * 10 + Int(h2 - 48)
        let mins = Int(m1 - 48) * 10 + Int(m2 - 48)
        guard hours <= 23 && mins <= 59 else { return nil }
        return sign * (hours * 3600 + mins * 60)
    }

    private static func normalizeOffsetTimeZone(_ raw: String) -> String {
        guard let secs = parseOffsetTimeZoneSeconds(raw) else { return raw }
        let sign = secs < 0 ? "-" : "+"
        let absSecs = abs(secs)
        let h = absSecs / 3600
        let m = (absSecs % 3600) / 60
        return "\(sign)\(String(format: "%02d:%02d", h, m))"
    }

    static func foundationTimeZone(for identifier: String) -> TimeZone {
        if identifier == "UTC" {
            return TimeZone(secondsFromGMT: 0) ?? TimeZone.current
        }
        if let secs = parseOffsetTimeZoneSeconds(identifier) {
            return TimeZone(secondsFromGMT: secs) ?? TimeZone.current
        }
        return TimeZone(identifier: identifier) ?? TimeZone.current
    }

    static func foundationLocale(for tag: String) -> Locale {
        Locale(identifier: tag)
    }

    static func foundationCalendar(for id: String, locale: Locale, timeZone: TimeZone) -> Calendar {
        let calId: Calendar.Identifier
        switch id {
        case "buddhist": calId = .buddhist
        case "chinese": calId = .chinese
        case "coptic": calId = .coptic
        case "ethiopic": calId = .ethiopicAmeteMihret
        case "ethioaa": calId = .ethiopicAmeteAlem
        case "hebrew": calId = .hebrew
        case "indian": calId = .indian
        case "islamic": calId = .islamic
        case "islamic-civil": calId = .islamicCivil
        case "islamic-tbla": calId = .islamicTabular
        case "islamic-umalqura": calId = .islamicUmmAlQura
        case "iso8601": calId = .iso8601
        case "japanese": calId = .japanese
        case "persian": calId = .persian
        case "roc": calId = .republicOfChina
        default: calId = .gregorian
        }
        var cal = Calendar(identifier: calId)
        cal.locale = locale
        cal.timeZone = timeZone
        return cal
    }

    static func isWellFormedCurrencyCode(_ code: String) -> Bool {
        code.utf8.count == 3 && isAllAlpha(code)
    }

    static func isWellFormedUnitIdentifier(_ unit: String) -> Bool {
        if sanctionedUnitSet.contains(unit) { return true }
        let parts = unit.components(separatedBy: "-per-")
        if parts.count == 2 {
            return sanctionedUnitSet.contains(parts[0]) && sanctionedUnitSet.contains(parts[1])
        }
        return false
    }

    static func transliterateDigits(_ text: String, numberingSystem: String) -> String {
        guard numberingSystem != "latn", let digits = numberingSystemDigits[numberingSystem] else {
            return text
        }
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            if let ascii = ch.asciiValue, ascii >= 48 && ascii <= 57 {
                out.append(digits[Int(ascii - 48)])
            } else {
                out.append(ch)
            }
        }
        return out
    }

    // Likely subtags for Intl.Locale.prototype.maximize() / minimize()
    private static let likelySubtags: [String: (script: String, region: String)] = [
        "en": ("Latn", "US"), "pl": ("Latn", "PL"), "de": ("Latn", "DE"),
        "fr": ("Latn", "FR"), "es": ("Latn", "ES"), "it": ("Latn", "IT"),
        "pt": ("Latn", "BR"), "nl": ("Latn", "NL"), "sv": ("Latn", "SE"),
        "da": ("Latn", "DK"), "nb": ("Latn", "NO"), "fi": ("Latn", "FI"),
        "cs": ("Latn", "CZ"), "sk": ("Latn", "SK"), "hu": ("Latn", "HU"),
        "ro": ("Latn", "RO"), "tr": ("Latn", "TR"), "vi": ("Latn", "VN"),
        "id": ("Latn", "ID"), "ms": ("Latn", "MY"), "ca": ("Latn", "ES"),
        "ru": ("Cyrl", "RU"), "uk": ("Cyrl", "UA"), "bg": ("Cyrl", "BG"),
        "sr": ("Cyrl", "RS"), "be": ("Cyrl", "BY"), "mk": ("Cyrl", "MK"),
        "el": ("Grek", "GR"), "he": ("Hebr", "IL"), "ar": ("Arab", "EG"),
        "fa": ("Arab", "IR"), "ur": ("Arab", "PK"), "hi": ("Deva", "IN"),
        "bn": ("Beng", "BD"), "ta": ("Taml", "IN"), "te": ("Telu", "IN"),
        "th": ("Thai", "TH"), "ja": ("Jpan", "JP"), "ko": ("Kore", "KR"),
        "zh": ("Hans", "CN"), "yue": ("Hant", "HK"), "und": ("Latn", "US"),
    ]

    static func maximize(_ parsed: IntlParsedTag) -> IntlParsedTag {
        var res = parsed
        if res.language == "zh" && res.script == nil {
            if res.region == "TW" || res.region == "HK" || res.region == "MO" {
                res.script = "Hant"
            } else {
                res.script = "Hans"
            }
        }
        if res.language == "sr" && res.script == "Latn" && res.region == nil {
            res.region = "RS"
        }
        if let likely = likelySubtags[res.language] {
            if res.script == nil { res.script = likely.script }
            if res.region == nil { res.region = likely.region }
        } else {
            if res.script == nil { res.script = "Latn" }
            if res.region == nil { res.region = "US" }
        }
        return res
    }

    static func minimize(_ parsed: IntlParsedTag) -> IntlParsedTag {
        let maxTag = maximize(parsed)
        // Try language only
        let langOnly = IntlParsedTag(
            language: maxTag.language, script: nil, region: nil,
            variants: maxTag.variants, uAttributes: maxTag.uAttributes,
            uKeywords: maxTag.uKeywords, otherExtensions: maxTag.otherExtensions,
            privateUse: maxTag.privateUse
        )
        let reMaxLang = maximize(langOnly)
        if reMaxLang.script == maxTag.script && reMaxLang.region == maxTag.region {
            return langOnly
        }
        // Try language + region
        let langRegion = IntlParsedTag(
            language: maxTag.language, script: nil, region: maxTag.region,
            variants: maxTag.variants, uAttributes: maxTag.uAttributes,
            uKeywords: maxTag.uKeywords, otherExtensions: maxTag.otherExtensions,
            privateUse: maxTag.privateUse
        )
        let reMaxLR = maximize(langRegion)
        if reMaxLR.script == maxTag.script && reMaxLR.region == maxTag.region {
            return langRegion
        }
        // Try language + script
        let langScript = IntlParsedTag(
            language: maxTag.language, script: maxTag.script, region: nil,
            variants: maxTag.variants, uAttributes: maxTag.uAttributes,
            uKeywords: maxTag.uKeywords, otherExtensions: maxTag.otherExtensions,
            privateUse: maxTag.privateUse
        )
        let reMaxLS = maximize(langScript)
        if reMaxLS.script == maxTag.script && reMaxLS.region == maxTag.region {
            return langScript
        }
        return maxTag
    }
}

// MARK: - Formatting Implementations

enum IntlFormatterEngine {
    // MARK: NumberFormat

    /// `scaled` as an integer, with the rounding mode of a number format.
    private static func roundInteger(_ scaled: Double, mode: String) -> Double {
        switch mode {
        case "ceil": return ceil(scaled)
        case "floor": return floor(scaled)
        case "trunc": return trunc(scaled)
        case "expand": return scaled >= 0 ? ceil(scaled) : floor(scaled)
        case "halfCeil": return floor(scaled + 0.5)
        case "halfFloor": return ceil(scaled - 0.5)
        case "halfTrunc": return scaled >= 0 ? ceil(scaled - 0.5) : floor(scaled + 0.5)
        case "halfEven": return rint(scaled)
        default: return scaled.rounded(.toNearestOrAwayFromZero) // halfExpand
        }
    }

    static func roundValue(_ value: Double, digits: Int, mode: String) -> Double {
        guard value.isFinite else { return value }
        let factor = pow(10.0, Double(digits))
        let result = roundInteger(value * factor, mode: mode) / factor
        return result == 0 ? (value.sign == .minus ? -0.0 : 0.0) : result
    }

    /// The digits of `value` (0 or more) before and after the decimal point, with `maxDigits` digits
    /// after the point and then without the zeros at the end that `minDigits` does not need.
    static func fixedDigits(
        _ value: Double, minDigits: Int, maxDigits: Int, mode: String, increment: Int
    ) -> (integer: String, fraction: String) {
        let factor = pow(10.0, Double(maxDigits))
        var units = roundInteger(value * factor, mode: mode)
        if units == 0 { units = 0 } // not -0
        var integer: String
        var fraction: String
        if increment <= 1 && maxDigits <= 15 && units < 0x1p52 {
            // `units / factor` has the digits of the integer `units`: the error of the division is
            // smaller than half of the last digit.
            let (whole, rest) = UInt64(units).quotientAndRemainder(dividingBy: UInt64(factor))
            integer = String(whole)
            fraction = maxDigits > 0 ? String(rest) : ""
            let zeros = maxDigits - fraction.utf8.count
            if zeros > 0 { fraction = String(repeating: "0", count: zeros) + fraction }
        } else {
            var rounded = units / factor
            if increment > 1 {
                let step = Double(increment) / factor
                rounded = (rounded / step).rounded(.toNearestOrAwayFromZero) * step
            }
            let pieces = String(format: "%.\(maxDigits)f", rounded).split(separator: ".", omittingEmptySubsequences: false)
            integer = String(pieces[0])
            fraction = pieces.count > 1 ? String(pieces[1]) : ""
        }
        let digits = fraction.utf8
        var count = digits.count
        var end = digits.endIndex
        while count > minDigits, digits[digits.index(before: end)] == 0x30 {
            end = digits.index(before: end)
            count -= 1
        }
        if end != digits.endIndex { fraction = String(fraction[..<end]) }
        return (integer, fraction)
    }

    private static func isAllZeros(_ digits: String) -> Bool { digits.utf8.allSatisfy { $0 == 0x30 } }

    /// The decimal digits of an integral `value` of 2^53 or more: the digits of Number::toString,
    /// rounded to `maxSig` digits, and then zeros. `%.0f` gives the exact binary value instead, so
    /// it prints digits that the number does not have (903890466432176768 for 903890466432176800).
    private static func largeIntegerDigits(_ value: Double, maxSig: Int = 21, mode: String = "halfExpand") -> String {
        let text = JSVM.ecmaDoubleToString(value)
        var digits = text.prefix { $0 != "e" }.filter { $0 != "." }
        let length = text.firstIndex(of: "e").flatMap { Int(text[text.index(after: $0)...]) }.map { $0 + 1 } ?? digits.count
        while digits.last == "0" { digits.removeLast() }
        if digits.count > maxSig, let all = UInt64(digits) {
            // At most 17 digits, so the integer arithmetic is exact.
            var unit: UInt64 = 1
            for _ in maxSig..<digits.count { unit *= 10 }
            let (kept, rest) = all.quotientAndRemainder(dividingBy: unit)
            let up: Bool
            switch mode {
            case "ceil": up = rest > 0
            case "floor", "trunc": up = false
            case "halfEven": up = rest * 2 > unit || (rest * 2 == unit && kept % 2 == 1)
            default: up = rest * 2 >= unit
            }
            let zeros = length - maxSig
            return String(up ? kept + 1 : kept) + String(repeating: "0", count: zeros)
        }
        return digits + String(repeating: "0", count: length - digits.count)
    }

    static func formatNumberParts(
        _ data: IntlNumberFormatData, rawValue: Double, bigIntText: String? = nil, cache: IntlCache
    ) -> [(type: String, value: String)] {
        let symbols = cache.numberSymbols(data.locale)
        if bigIntText == nil && rawValue.isNaN {
            return [("nan", symbols.nan)]
        }

        let isNegative: Bool
        var absValue = rawValue
        if let bi = bigIntText {
            isNegative = bi.hasPrefix("-")
        } else {
            isNegative = rawValue.sign == .minus
            absValue = abs(rawValue)
        }

        if bigIntText == nil && absValue.isInfinite {
            var parts: [(String, String)] = []
            if isNegative && data.signDisplay != "never" {
                parts.append(("minusSign", symbols.minus))
            } else if !isNegative && (data.signDisplay == "always" || data.signDisplay == "exceptZero") {
                parts.append(("plusSign", symbols.plus))
            }
            parts.append(("infinity", symbols.infinity))
            return wrapCurrencyOrUnit(parts, data: data, cache: cache)
        }

        // Scale for percent
        var workingVal = absValue
        if data.style == "percent" && bigIntText == nil {
            workingVal *= 100.0
        }

        // Handle compact / scientific / engineering notation
        var compactSuffix: String? = nil
        var exponentVal: Int? = nil
        if bigIntText == nil {
            if data.notation == "scientific" || data.notation == "engineering" {
                if workingVal == 0 {
                    exponentVal = 0
                } else {
                    let rawExp = Int(floor(log10(workingVal)))
                    let exp = data.notation == "engineering" ? (rawExp >= 0 ? (rawExp / 3) * 3 : ((rawExp - 2) / 3) * 3) : rawExp
                    exponentVal = exp
                    workingVal = workingVal / pow(10.0, Double(exp))
                }
            } else if data.notation == "compact" && workingVal >= 1000.0 {
                let isLong = data.compactDisplay == "long"
                if workingVal >= 1e12 {
                    workingVal /= 1e12
                    compactSuffix = isLong ? " trillion" : "T"
                } else if workingVal >= 1e9 {
                    workingVal /= 1e9
                    compactSuffix = isLong ? " billion" : "B"
                } else if workingVal >= 1e6 {
                    workingVal /= 1e6
                    compactSuffix = isLong ? " million" : "M"
                } else if workingVal >= 1e3 {
                    workingVal /= 1e3
                    compactSuffix = isLong ? " thousand" : "K"
                }
            }
        }

        // Format numeric digits (integer + fraction)
        var intStr: String
        var fracStr: String
        if let bi = bigIntText {
            intStr = isNegative ? String(bi.dropFirst()) : bi
            if data.style == "percent" {
                intStr += "00"
            }
            fracStr = String(repeating: "0", count: data.minimumFractionDigits ?? 0)
        } else if let minSig = data.minimumSignificantDigits, let maxSig = data.maximumSignificantDigits {
            let formatted = formatSignificantDigits(workingVal, minSig: minSig, maxSig: maxSig, mode: data.roundingMode)
            intStr = formatted.intPart
            fracStr = formatted.fracPart
        } else if workingVal >= 9_007_199_254_740_992 && data.roundingIncrement <= 1 {
            // The product with 100 is not exact, so the percent style adds the zeros to the digits.
            intStr = data.style == "percent" && absValue.rounded() == absValue
                ? largeIntegerDigits(absValue) + "00" : largeIntegerDigits(workingVal)
            fracStr = data.trailingZeroDisplay == "stripIfInteger" ? "" : String(repeating: "0", count: data.minimumFractionDigits ?? 0)
        } else {
            let minFrac = data.minimumFractionDigits ?? (data.notation == "compact" ? 0 : 0)
            let maxFrac = data.maximumFractionDigits ?? (data.notation == "compact" ? (workingVal < 10 ? 1 : 0) : 3)
            (intStr, fracStr) = fixedDigits(
                workingVal, minDigits: minFrac, maxDigits: maxFrac, mode: data.roundingMode, increment: data.roundingIncrement
            )
            if data.trailingZeroDisplay == "stripIfInteger" && isAllZeros(fracStr) {
                fracStr = ""
            }
        }

        if intStr.utf8.count < data.minimumIntegerDigits {
            intStr = String(repeating: "0", count: data.minimumIntegerDigits - intStr.utf8.count) + intStr
        }

        let isZeroResult = isAllZeros(intStr) && isAllZeros(fracStr)

        var parts: [(String, String)] = []
        // Sign
        let showMinus: Bool
        let showPlus: Bool
        switch data.signDisplay {
        case "never":
            showMinus = false; showPlus = false
        case "always":
            showMinus = isNegative; showPlus = !isNegative
        case "exceptZero":
            showMinus = isNegative && !isZeroResult
            showPlus = !isNegative && !isZeroResult
        case "negative":
            showMinus = isNegative && !isZeroResult
            showPlus = false
        default: // auto
            showMinus = isNegative
            showPlus = false
        }

        let accounting = (data.style == "currency" && data.currencySign == "accounting" && showMinus)
        if accounting {
            parts.append(("literal", "("))
        } else if showMinus {
            parts.append(("minusSign", symbols.minus))
        } else if showPlus {
            parts.append(("plusSign", symbols.plus))
        }

        // Prefix currency symbol if currency comes before digits in this locale
        let currencyInfo = data.style == "currency" ? cache.currencyDisplay(data) : nil
        if let ci = currencyInfo, ci.isPrefix {
            parts.append(("currency", ci.symbol))
            if ci.needsSpace { parts.append(("literal", "\u{00A0}")) }
        }

        // Grouping
        let shouldGroup: Bool
        let intCount = intStr.utf8.count
        switch data.useGrouping {
        case "false": shouldGroup = false
        case "always": shouldGroup = intCount > 3
        case "min2": shouldGroup = intCount >= 5
        default: // auto
            shouldGroup = data.notation == "compact" ? (intCount >= 5) : (intCount > 3)
        }

        var rest = Substring(intStr)
        while shouldGroup && rest.utf8.count > 3 {
            let group = rest.prefix((rest.utf8.count - 1) % 3 + 1)
            parts.append(("integer", IntlTagEngine.transliterateDigits(String(group), numberingSystem: data.numberingSystem)))
            parts.append(("group", symbols.grouping))
            rest = rest[group.endIndex...]
        }
        parts.append(("integer", IntlTagEngine.transliterateDigits(String(rest), numberingSystem: data.numberingSystem)))

        if !fracStr.isEmpty {
            parts.append(("decimal", symbols.decimal))
            parts.append(("fraction", IntlTagEngine.transliterateDigits(fracStr, numberingSystem: data.numberingSystem)))
        }

        if let suffix = compactSuffix {
            if suffix.hasPrefix(" ") {
                parts.append(("literal", " "))
                parts.append(("compact", String(suffix.dropFirst())))
            } else {
                parts.append(("compact", suffix))
            }
        }

        if let exp = exponentVal {
            parts.append(("exponentSeparator", "E"))
            if exp < 0 { parts.append(("exponentMinusSign", symbols.minus)) }
            parts.append(("exponentInteger", IntlTagEngine.transliterateDigits(String(abs(exp)), numberingSystem: data.numberingSystem)))
        }

        if data.style == "percent" {
            parts.append(("percentSign", symbols.percent))
        }

        if let ci = currencyInfo, !ci.isPrefix {
            if ci.needsSpace { parts.append(("literal", "\u{00A0}")) }
            parts.append(("currency", ci.symbol))
        }

        if data.style == "unit", let unit = data.unit {
            let unitText = formatUnitLabel(unit: unit, display: data.unitDisplay ?? "short", pluralValue: absValue)
            if data.unitDisplay != "narrow" {
                parts.append(("literal", " "))
            }
            parts.append(("unit", unitText))
        }

        if accounting {
            parts.append(("literal", ")"))
        }

        return parts
    }

    private static func wrapCurrencyOrUnit(
        _ parts: [(String, String)],
        data: IntlNumberFormatData,
        cache: IntlCache
    ) -> [(String, String)] {
        var out = parts
        if data.style == "currency" {
            let ci = cache.currencyDisplay(data)
            if ci.isPrefix {
                let insertIdx = (out.first?.0 == "minusSign" || out.first?.0 == "plusSign") ? 1 : 0
                if ci.needsSpace { out.insert(("literal", "\u{00A0}"), at: insertIdx) }
                out.insert(("currency", ci.symbol), at: insertIdx)
            } else {
                if ci.needsSpace { out.append(("literal", "\u{00A0}")) }
                out.append(("currency", ci.symbol))
            }
        } else if data.style == "percent" {
            out.append(("percentSign", "%"))
        } else if data.style == "unit", let unit = data.unit {
            let unitText = formatUnitLabel(unit: unit, display: data.unitDisplay ?? "short", pluralValue: 2)
            if data.unitDisplay != "narrow" { out.append(("literal", " ")) }
            out.append(("unit", unitText))
        }
        return out
    }

    private static func formatSignificantDigits(_ value: Double, minSig: Int, maxSig: Int, mode: String) -> (intPart: String, fracPart: String) {
        if value == 0 {
            let fracCount = max(0, minSig - 1)
            return ("0", String(repeating: "0", count: fracCount))
        }
        if value >= 9_007_199_254_740_992 {
            let intPart = largeIntegerDigits(value, maxSig: maxSig, mode: mode)
            return (intPart, String(repeating: "0", count: max(0, minSig - intPart.count)))
        }
        let mag = Int(floor(log10(value)))
        let fracDigits = max(0, maxSig - 1 - mag)
        let scale = pow(10.0, Double(maxSig - 1 - mag))
        let scaled = value * scale
        let rounded: Double
        switch mode {
        case "ceil": rounded = ceil(scaled)
        case "floor": rounded = floor(scaled)
        case "trunc": rounded = trunc(scaled)
        case "halfEven": rounded = rint(scaled)
        default: rounded = scaled.rounded(.toNearestOrAwayFromZero)
        }
        let result = rounded / scale
        let fixed = String(format: "%.\(fracDigits)f", result)
        let pieces = fixed.split(separator: ".", omittingEmptySubsequences: false)
        let intPart = String(pieces[0])
        var fracPart = pieces.count > 1 ? String(pieces[1]) : ""
        let sigInInt = intPart == "0" ? 0 : intPart.count
        let minFracForMinSig = max(0, minSig - sigInInt)
        while fracPart.count > minFracForMinSig && fracPart.hasSuffix("0") {
            fracPart.removeLast()
        }
        if fracPart.count < minFracForMinSig {
            fracPart += String(repeating: "0", count: minFracForMinSig - fracPart.count)
        }
        return (intPart, fracPart)
    }

    /// `IntlCache.currencyDisplay` keeps the result.
    static func resolveCurrencyDisplay(data: IntlNumberFormatData, loc: Locale) -> IntlCache.CurrencyDisplay {
        let code = (data.currency ?? "USD").uppercased()
        let display = data.currencyDisplay ?? "symbol"
        let nf = NumberFormatter()
        nf.locale = loc
        nf.numberStyle = .currency
        nf.currencyCode = code
        let sample = nf.string(from: NSNumber(value: 1)) ?? "\(code) 1"
        let isPrefix = !(sample.first?.isNumber ?? false)

        switch display {
        case "code":
            return (code, isPrefix, true)
        case "name":
            let localized = loc.localizedString(forCurrencyCode: code) ?? code
            return (localized, false, true)
        case "narrowSymbol":
            let narrow: [String: String] = [
                "USD": "$", "CAD": "$", "AUD": "$", "NZD": "$", "MXN": "$",
                "EUR": "€", "GBP": "£", "JPY": "¥", "CNY": "¥", "INR": "₹",
                "KRW": "₩", "PLN": "zł", "CHF": "CHF", "SEK": "kr", "NOK": "kr",
                "BRL": "R$", "TRY": "₺", "RUB": "₽", "UAH": "₴", "ILS": "₪",
            ]
            let sym = narrow[code] ?? nf.currencySymbol ?? code
            let needsSpace = sym.allSatisfy { $0.isLetter } || !isPrefix
            return (sym, isPrefix, needsSpace)
        default: // symbol
            let sym = nf.currencySymbol ?? code
            let needsSpace = (sym.count > 1 && sym.last?.isLetter == true) || !isPrefix
            return (sym, isPrefix, needsSpace)
        }
    }

    private static func formatUnitLabel(unit: String, display: String, pluralValue: Double) -> String {
        let isSingular = abs(pluralValue) == 1.0
        let shortMap: [String: String] = [
            "kilometer": "km", "meter": "m", "centimeter": "cm", "millimeter": "mm",
            "mile": "mi", "foot": "ft", "inch": "in", "yard": "yd",
            "kilogram": "kg", "gram": "g", "pound": "lb", "ounce": "oz",
            "liter": "L", "milliliter": "mL", "gallon": "gal",
            "celsius": "°C", "fahrenheit": "°F", "degree": "°",
            "second": "sec", "millisecond": "ms", "microsecond": "μs", "nanosecond": "ns",
            "minute": "min", "hour": "hr", "day": isSingular ? "day" : "days",
            "week": isSingular ? "wk" : "wks", "month": isSingular ? "mth" : "mths", "year": isSingular ? "yr" : "yrs",
            "byte": isSingular ? "byte" : "bytes", "kilobyte": "kB", "megabyte": "MB",
            "gigabyte": "GB", "terabyte": "TB", "petabyte": "PB",
            "bit": isSingular ? "bit" : "bits", "kilobit": "kb", "megabit": "Mb", "gigabit": "Gb", "terabit": "Tb",
            "percent": "%", "hectare": "ha", "acre": "ac", "stone": "st", "fluid-ounce": "fl oz",
        ]
        if unit.contains("-per-") {
            let parts = unit.components(separatedBy: "-per-")
            if parts.count == 2 {
                let num = formatUnitLabel(unit: parts[0], display: display, pluralValue: pluralValue)
                let rawDen = parts[1]
                let den: String
                if display != "long" && rawDen == "hour" {
                    den = "h"
                } else if display != "long" && rawDen == "second" {
                    den = "s"
                } else {
                    den = formatUnitLabel(unit: rawDen, display: display, pluralValue: 1)
                }
                return display == "long" ? "\(num) per \(den)" : "\(num)/\(den)"
            }
        }
        if display == "long" {
            let clean = unit.replacingOccurrences(of: "-", with: " ")
            return isSingular ? clean : (clean.hasSuffix("s") ? clean : clean + "s")
        }
        return shortMap[unit] ?? unit
    }

    // MARK: DateTimeFormat

    static func formatDateTime(_ data: IntlDateTimeFormatData, ms: Double, cache: IntlCache) throws -> String {
        guard ms.isFinite, abs(ms) <= 8.64e15 else {
            throw VMError.jsException("RangeError: Invalid time value")
        }
        let date = Date(timeIntervalSince1970: ms / 1000.0)
        let raw = cache.dateFormatters(data).formatter.string(from: date)
        return IntlTagEngine.transliterateDigits(raw, numberingSystem: data.numberingSystem)
    }

    /// `IntlCache.dateFormatters` keeps the result.
    static func buildDateFormatter(_ data: IntlDateTimeFormatData) -> DateFormatter {
        let loc = IntlTagEngine.foundationLocale(for: data.locale)
        let tz = IntlTagEngine.foundationTimeZone(for: data.timeZone)
        let cal = IntlTagEngine.foundationCalendar(for: data.calendar, locale: loc, timeZone: tz)
        let df = DateFormatter()
        df.locale = loc
        df.timeZone = tz
        df.calendar = cal

        if data.dateStyle != nil || data.timeStyle != nil {
            df.dateStyle = mapFoundationStyle(data.dateStyle)
            df.timeStyle = mapFoundationStyle(data.timeStyle)
            return df
        }

        // Build ICU template from requested components
        var template = ""
        if let era = data.era {
            template += era == "long" ? "GGGG" : (era == "narrow" ? "GGGGG" : "G")
        }
        if let year = data.year {
            template += year == "2-digit" ? "yy" : "y"
        }
        if let month = data.month {
            switch month {
            case "2-digit": template += "MM"
            case "numeric": template += "M"
            case "narrow": template += "MMMMM"
            case "short": template += "MMM"
            case "long": template += "MMMM"
            default: template += "M"
            }
        }
        if let day = data.day {
            template += day == "2-digit" ? "dd" : "d"
        }
        if let wd = data.weekday {
            switch wd {
            case "narrow": template += "EEEEE"
            case "short": template += "EEE"
            case "long": template += "EEEE"
            default: template += "EEE"
            }
        }
        if let dp = data.dayPeriod {
            template += dp == "long" ? "BBBB" : "B"
        }
        if let hour = data.hour {
            let hc = data.hourCycle ?? (data.hour12 == true ? "h12" : (data.hour12 == false ? "h23" : "j"))
            let sym: String
            switch hc {
            case "h11": sym = "K"
            case "h12": sym = "h"
            case "h23": sym = "H"
            case "h24": sym = "k"
            default: sym = "j"
            }
            template += hour == "2-digit" ? (sym + sym) : sym
        }
        if let minute = data.minute {
            template += minute == "2-digit" ? "mm" : "m"
        }
        if let second = data.second {
            template += second == "2-digit" ? "ss" : "s"
        }
        if let fsd = data.fractionalSecondDigits, fsd >= 1 && fsd <= 3 {
            template += String(repeating: "S", count: fsd)
        }
        if let tzn = data.timeZoneName {
            switch tzn {
            case "long": template += "zzzz"
            case "shortOffset": template += "O"
            case "longOffset": template += "OOOO"
            case "shortGeneric": template += "v"
            case "longGeneric": template += "vvvv"
            default: template += "z"
            }
        }
        if template.isEmpty {
            template = "yMd"
        }
        df.setLocalizedDateFormatFromTemplate(template)
        return df
    }

    private static func mapFoundationStyle(_ style: String?) -> DateFormatter.Style {
        switch style {
        case "full": return .full
        case "long": return .long
        case "medium": return .medium
        case "short": return .short
        default: return .none
        }
    }

    static func formatDateTimeParts(_ data: IntlDateTimeFormatData, ms: Double, cache: IntlCache) throws -> [(type: String, value: String)] {
        guard ms.isFinite, abs(ms) <= 8.64e15 else {
            throw VMError.jsException("RangeError: Invalid time value")
        }
        let date = Date(timeIntervalSince1970: ms / 1000.0)
        let formatters = cache.dateFormatters(data)
        let pattern = formatters.formatter.dateFormat ?? "y-MM-dd"

        // Parse ICU dateFormat pattern into literal + field runs and format each field individually
        var parts: [(String, String)] = []
        let chars = Array(pattern)
        var i = 0
        var literalBuf = ""

        func flushLiteral() {
            if !literalBuf.isEmpty {
                parts.append(("literal", literalBuf))
                literalBuf = ""
            }
        }

        while i < chars.count {
            let ch = chars[i]
            if ch == "'" {
                if i + 1 < chars.count && chars[i + 1] == "'" {
                    literalBuf.append("'")
                    i += 2
                } else {
                    i += 1
                    while i < chars.count {
                        if chars[i] == "'" {
                            if i + 1 < chars.count && chars[i + 1] == "'" {
                                literalBuf.append("'")
                                i += 2
                            } else {
                                i += 1
                                break
                            }
                        } else {
                            literalBuf.append(chars[i])
                            i += 1
                        }
                    }
                }
                continue
            }
            if let fieldType = icuPatternFieldType(ch) {
                flushLiteral()
                var j = i + 1
                while j < chars.count && chars[j] == ch { j += 1 }
                let run = String(chars[i..<j])
                let val = IntlTagEngine.transliterateDigits(formatters.field(run).string(from: date), numberingSystem: data.numberingSystem)
                parts.append((fieldType, val))
                i = j
            } else {
                literalBuf.append(ch)
                i += 1
            }
        }
        flushLiteral()
        return parts
    }

    private static func icuPatternFieldType(_ ch: Character) -> String? {
        switch ch {
        case "G": return "era"
        case "y", "Y", "u", "U", "r": return "year"
        case "M", "L": return "month"
        case "d", "D", "F", "g": return "day"
        case "E", "e", "c": return "weekday"
        case "a", "b", "B": return "dayPeriod"
        case "h", "H", "k", "K": return "hour"
        case "m": return "minute"
        case "s": return "second"
        case "S": return "fractionalSecond"
        case "z", "Z", "O", "v", "V", "X", "x": return "timeZoneName"
        default: return nil
        }
    }

    // MARK: Collator

    /// The primary weight of each printable ASCII character in the root collation order of CLDR, and 0
    /// for the control characters. The two cases of a letter have the same weight.
    /// `ch_ascii_collation_weights` in `RegExpSplitMatch.h` must be equal to this table.
    private static let asciiWeights: [UInt8] = {
        var weights = [UInt8](repeating: 0, count: 128)
        for (index, byte) in " _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$0123456789".utf8.enumerated() {
            weights[Int(byte)] = UInt8(index + 1)
        }
        for letter in 0..<26 {
            weights[0x41 + letter] = UInt8(100 + letter)
            weights[0x61 + letter] = UInt8(100 + letter)
        }
        return weights
    }()

    /// Whether the collation of a locale has the root order for ASCII text. Other languages have
    /// letter pairs (`ch` in Czech, `aa` in Danish) or a different order of the letters. The tag must
    /// have only a language and a region: a variant (`POSIX`) or an extension can change the order.
    static func hasRootASCIIOrder(_ tag: String) -> Bool {
        let parts = tag.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.count == 1 || parts[1].count == 2 || parts[1].count == 3 else { return false }
        return ["en", "de", "fr", "it", "pt", "es", "nl", "pl", "ru", "uk", "ja", "ko", "zh"].contains(parts[0])
    }

    /// The order that `compareStrings` gives, when ASCII characters decide it. Returns `nil` when the
    /// result can depend on a control character, on non-ASCII text, or on the value of a number.
    static func compareASCII(_ data: IntlCollatorData, _ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Int? {
        asciiWeights.withUnsafeBufferPointer { weights in
            func weight(_ bytes: UnsafeBufferPointer<UInt8>, _ index: Int) -> UInt8 {
                bytes[index] < 0x80 ? weights[Int(bytes[index])] : 0
            }
            // A combining mark or an ignorable character after the character at `index` can change its weight.
            func isLast(_ bytes: UnsafeBufferPointer<UInt8>, _ index: Int) -> Bool {
                index + 1 >= bytes.count || weight(bytes, index + 1) != 0
            }
            func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
            var caseOrder = 0
            let count = min(a.count, b.count)
            for i in 0..<count {
                let x = weight(a, i), y = weight(b, i)
                if x == 0 || y == 0 { return nil }
                if x != y {
                    if data.numeric && (isDigit(a[i]) || isDigit(b[i])) { return nil }
                    return isLast(a, i) && isLast(b, i) ? (x < y ? -1 : 1) : nil
                }
                // The first difference in case decides, and lower case comes first.
                if caseOrder == 0 && a[i] != b[i] { caseOrder = a[i] > b[i] ? -1 : 1 }
            }
            if a.count != b.count {
                let longer = a.count > count ? a : b
                if weight(longer, count) == 0 { return nil }
                // Two numbers with a different count of digits can be equal: "0" and "00".
                if data.numeric && count > 0 && isDigit(longer[count - 1]) && isDigit(longer[count]) { return nil }
                return a.count < b.count ? -1 : 1
            }
            return data.sensitivity == "variant" || data.sensitivity == "case" ? caseOrder : 0
        }
    }

    static func compareStrings(_ data: IntlCollatorData, _ x: String, _ y: String, cache: IntlCache) -> Int {
        var a = x
        var b = y
        if data.ignorePunctuation {
            let punct = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
            a = String(a.unicodeScalars.filter { !punct.contains($0) })
            b = String(b.unicodeScalars.filter { !punct.contains($0) })
        }

        let loc = cache.locale(data.locale)
        var opts: String.CompareOptions = []
        switch data.sensitivity {
        case "base":
            opts.insert([.caseInsensitive, .diacriticInsensitive])
        case "accent":
            opts.insert(.caseInsensitive)
        case "case":
            opts.insert(.diacriticInsensitive)
        default: // variant
            break
        }
        if data.numeric {
            opts.insert(.numeric)
        }

        let ord = a.compare(b, options: opts, range: nil, locale: loc)
        if ord == .orderedAscending { return -1 }
        if ord == .orderedDescending { return 1 }

        // Apply caseFirst tie-break when sensitivity distinguishes case
        if (data.sensitivity == "case" || data.sensitivity == "variant") && data.caseFirst != "false" {
            if a != b {
                for (ca, cb) in zip(a, b) where ca != cb {
                    let aUpper = ca.isUppercase
                    let bUpper = cb.isUppercase
                    if aUpper != bUpper {
                        if data.caseFirst == "upper" {
                            return aUpper ? -1 : 1
                        } else {
                            return aUpper ? 1 : -1
                        }
                    }
                }
            }
        }
        return 0
    }

    // MARK: PluralRules (CLDR cardinal & ordinal rules)

    static func pluralCategories(locale: String, type: String) -> [String] {
        let lang = (try? IntlTagEngine.parseAndCanonicalize(locale).language) ?? "en"
        if type == "ordinal" {
            switch lang {
            case "en": return ["one", "two", "few", "other"]
            case "fr", "ga", "hi", "it", "ms", "vi": return ["one", "other"]
            case "cy": return ["zero", "one", "two", "few", "many", "other"]
            default: return ["other"]
            }
        }
        switch lang {
        case "ja", "zh", "ko", "vi", "th", "id", "ms", "tr":
            return ["other"]
        case "pl":
            return ["one", "few", "many", "other"]
        case "ru", "uk", "be", "sr", "hr", "bs":
            return ["one", "few", "many", "other"]
        case "cs", "sk":
            return ["one", "few", "many", "other"]
        case "ar":
            return ["zero", "one", "two", "few", "many", "other"]
        case "fr", "pt":
            return ["one", "many", "other"]
        case "cy":
            return ["zero", "one", "two", "few", "many", "other"]
        default:
            return ["one", "other"]
        }
    }

    static func selectPlural(_ data: IntlPluralRulesData, value: Double) -> String {
        guard value.isFinite else { return "other" }
        let lang = (try? IntlTagEngine.parseAndCanonicalize(data.locale).language) ?? "en"
        let absVal = abs(value)
        let minFrac = data.minimumFractionDigits ?? 0
        let maxFrac = data.maximumFractionDigits ?? 3
        let rounded = roundValue(absVal, digits: maxFrac, mode: data.roundingMode)
        let fixed = String(format: "%.\(maxFrac)f", rounded)
        let pieces = fixed.split(separator: ".", omittingEmptySubsequences: false)
        let iVal = Int64(pieces[0]) ?? 0
        var fracStr = pieces.count > 1 ? String(pieces[1]) : ""
        while fracStr.count > minFrac && fracStr.hasSuffix("0") {
            fracStr.removeLast()
        }
        let v = fracStr.count // number of visible fraction digits
        let n = rounded

        if data.type == "ordinal" {
            if lang == "en" {
                let m10 = iVal % 10
                let m100 = iVal % 100
                if m10 == 1 && m100 != 11 { return "one" }
                if m10 == 2 && m100 != 12 { return "two" }
                if m10 == 3 && m100 != 13 { return "few" }
                return "other"
            }
            if lang == "fr" || lang == "it" || lang == "ms" || lang == "vi" {
                return n == 1 ? "one" : "other"
            }
            return "other"
        }

        // Cardinal rules
        switch lang {
        case "ja", "zh", "ko", "vi", "th", "id", "ms", "tr":
            return "other"
        case "pl":
            if iVal == 1 && v == 0 { return "one" }
            if v == 0 {
                let m10 = iVal % 10
                let m100 = iVal % 100
                if (m10 >= 2 && m10 <= 4) && !(m100 >= 12 && m100 <= 14) { return "few" }
                if (iVal != 1 && (m10 == 0 || m10 == 1)) || (m10 >= 5 && m10 <= 9) || (m100 >= 12 && m100 <= 14) { return "many" }
            }
            return "other"
        case "ru", "uk", "be", "sr", "hr", "bs":
            if v == 0 {
                let m10 = iVal % 10
                let m100 = iVal % 100
                if m10 == 1 && m100 != 11 { return "one" }
                if (m10 >= 2 && m10 <= 4) && !(m100 >= 12 && m100 <= 14) { return "few" }
                return "many"
            }
            return "other"
        case "cs", "sk":
            if iVal == 1 && v == 0 { return "one" }
            if (iVal >= 2 && iVal <= 4) && v == 0 { return "few" }
            if v != 0 { return "many" }
            return "other"
        case "ar":
            if n == 0 { return "zero" }
            if n == 1 { return "one" }
            if n == 2 { return "two" }
            let m100 = Int(n.truncatingRemainder(dividingBy: 100))
            if v == 0 && m100 >= 3 && m100 <= 10 { return "few" }
            if v == 0 && m100 >= 11 && m100 <= 99 { return "many" }
            return "other"
        case "fr", "pt":
            if iVal == 0 || iVal == 1 { return "one" }
            if iVal != 0 && iVal % 1_000_000 == 0 && v == 0 { return "many" }
            return "other"
        default: // en, de, es, it, nl, sv, da, nb, fi, etc.
            return (iVal == 1 && v == 0) ? "one" : "other"
        }
    }

    // MARK: Segmenter (UTF-16 accurate)

    static func computeSegments(_ data: IntlSegmenterData, input: String) -> [IntlSegmentEntry] {
        #if canImport(Darwin)
        let ns = input as NSString
        let totalLen = ns.length
        if totalLen == 0 { return [] }

        var entries: [IntlSegmentEntry] = []
        switch data.granularity {
        case "grapheme":
            ns.enumerateSubstrings(in: NSRange(location: 0, length: totalLen), options: .byComposedCharacterSequences) { sub, range, _, _ in
                if let sub {
                    entries.append(IntlSegmentEntry(segment: sub, index: range.location, utf16Length: range.length, isWordLike: nil))
                }
            }
        case "word":
            // Collect word ranges via .byWords, then fill gaps (spaces/punctuation) as non-word-like segments
            var wordRanges: [NSRange] = []
            ns.enumerateSubstrings(in: NSRange(location: 0, length: totalLen), options: .byWords) { _, range, _, _ in
                wordRanges.append(range)
            }
            var pos = 0
            for wr in wordRanges {
                if wr.location > pos {
                    // Split intervening whitespace/punctuation into grapheme clusters
                    let gapRange = NSRange(location: pos, length: wr.location - pos)
                    ns.enumerateSubstrings(in: gapRange, options: .byComposedCharacterSequences) { sub, r, _, _ in
                        if let sub {
                            entries.append(IntlSegmentEntry(segment: sub, index: r.location, utf16Length: r.length, isWordLike: false))
                        }
                    }
                }
                let word = ns.substring(with: wr)
                entries.append(IntlSegmentEntry(segment: word, index: wr.location, utf16Length: wr.length, isWordLike: true))
                pos = wr.location + wr.length
            }
            if pos < totalLen {
                let tailRange = NSRange(location: pos, length: totalLen - pos)
                ns.enumerateSubstrings(in: tailRange, options: .byComposedCharacterSequences) { sub, r, _, _ in
                    if let sub {
                        entries.append(IntlSegmentEntry(segment: sub, index: r.location, utf16Length: r.length, isWordLike: false))
                    }
                }
            }
        case "sentence":
            ns.enumerateSubstrings(in: NSRange(location: 0, length: totalLen), options: .bySentences) { sub, range, _, _ in
                if let sub {
                    entries.append(IntlSegmentEntry(segment: sub, index: range.location, utf16Length: range.length, isWordLike: nil))
                }
            }
        default:
            break
        }
        return entries
        #else
        if input.isEmpty { return [] }
        var entries: [IntlSegmentEntry] = []
        switch data.granularity {
        case "grapheme":
            var utf16Pos = 0
            for ch in input {
                let len = ch.utf16.count
                entries.append(IntlSegmentEntry(segment: String(ch), index: utf16Pos, utf16Length: len, isWordLike: nil))
                utf16Pos += len
            }
        case "word":
            let chars = Array(input)
            var utf16Pos = 0
            var i = 0
            func isWordChar(_ ch: Character) -> Bool {
                ch.isLetter || ch.isNumber || ch == "_"
            }
            while i < chars.count {
                if isWordChar(chars[i]) {
                    let startUtf16 = utf16Pos
                    var seg = ""
                    while i < chars.count && isWordChar(chars[i]) {
                        seg.append(chars[i])
                        utf16Pos += chars[i].utf16.count
                        i += 1
                    }
                    entries.append(IntlSegmentEntry(segment: seg, index: startUtf16, utf16Length: utf16Pos - startUtf16, isWordLike: true))
                } else {
                    let len = chars[i].utf16.count
                    entries.append(IntlSegmentEntry(segment: String(chars[i]), index: utf16Pos, utf16Length: len, isWordLike: false))
                    utf16Pos += len
                    i += 1
                }
            }
        case "sentence":
            let chars = Array(input)
            var utf16Pos = 0
            var segStart = 0
            var seg = ""
            var i = 0
            while i < chars.count {
                let ch = chars[i]
                seg.append(ch)
                utf16Pos += ch.utf16.count
                i += 1
                if ch == "." || ch == "!" || ch == "?" || ch == "\u{3002}" || ch == "\u{FF01}" || ch == "\u{FF1F}" || ch == "\n" {
                    while i < chars.count && chars[i].isWhitespace && chars[i] != "\n" {
                        seg.append(chars[i])
                        utf16Pos += chars[i].utf16.count
                        i += 1
                    }
                    entries.append(IntlSegmentEntry(segment: seg, index: segStart, utf16Length: utf16Pos - segStart, isWordLike: nil))
                    seg = ""
                    segStart = utf16Pos
                }
            }
            if !seg.isEmpty {
                entries.append(IntlSegmentEntry(segment: seg, index: segStart, utf16Length: utf16Pos - segStart, isWordLike: nil))
            }
        default:
            break
        }
        return entries
        #endif
    }

    // MARK: ListFormat

    static func formatListParts(_ data: IntlListFormatData, items: [String]) -> [(type: String, value: String)] {
        if items.isEmpty { return [] }
        if items.count == 1 { return [("element", items[0])] }

        let lang = (try? IntlTagEngine.parseAndCanonicalize(data.locale).language) ?? "en"
        let midSep: String
        let twoSep: String
        let endSep: String

        switch data.type {
        case "unit":
            switch data.style {
            case "narrow":
                midSep = " "; twoSep = " "; endSep = " "
            case "short":
                midSep = ", "; twoSep = ", "; endSep = ", "
            default:
                midSep = ", "; twoSep = ", "; endSep = ", "
            }
        case "disjunction":
            let orWord: String
            switch lang {
            case "pl": orWord = "lub"
            case "de": orWord = "oder"
            case "fr": orWord = "ou"
            case "es": orWord = "o"
            case "it": orWord = "o"
            case "pt": orWord = "ou"
            case "nl": orWord = "of"
            case "ru": orWord = "или"
            case "ja": orWord = "または"
            case "zh": orWord = "或"
            default: orWord = "or"
            }
            if lang == "ja" || lang == "zh" {
                midSep = "、"; twoSep = orWord; endSep = orWord
            } else {
                midSep = ", "
                twoSep = " \(orWord) "
                endSep = (lang == "en") ? ", \(orWord) " : " \(orWord) "
            }
        default: // conjunction
            if data.style == "narrow" {
                midSep = ", "; twoSep = ", "; endSep = ", "
            } else {
                // Use Foundation ListFormatter when conjunction/long on macOS/iOS for authentic locale connectors
                let andWord: String
                switch lang {
                case "pl": andWord = "i"
                case "de": andWord = "und"
                case "fr": andWord = "et"
                case "es": andWord = "y"
                case "it": andWord = "e"
                case "pt": andWord = "e"
                case "nl": andWord = "en"
                case "ru": andWord = "и"
                case "ja": andWord = "、"
                case "zh": andWord = "和"
                default: andWord = data.style == "short" ? "&" : "and"
                }
                if lang == "ja" {
                    midSep = "、"; twoSep = "、"; endSep = "、"
                } else if lang == "zh" {
                    midSep = "、"; twoSep = andWord; endSep = andWord
                } else {
                    midSep = ", "
                    twoSep = " \(andWord) "
                    endSep = (lang == "en") ? ", \(andWord) " : " \(andWord) "
                }
            }
        }

        if items.count == 2 {
            return [("element", items[0]), ("literal", twoSep), ("element", items[1])]
        }
        var parts: [(String, String)] = []
        for i in 0..<items.count {
            parts.append(("element", items[i]))
            if i + 2 == items.count {
                parts.append(("literal", endSep))
            } else if i + 1 < items.count {
                parts.append(("literal", midSep))
            }
        }
        return parts
    }

    // MARK: RelativeTimeFormat

    static func canonicalRelativeUnit(_ raw: String) throws -> String {
        switch raw {
        case "year", "years": return "year"
        case "quarter", "quarters": return "quarter"
        case "month", "months": return "month"
        case "week", "weeks": return "week"
        case "day", "days": return "day"
        case "hour", "hours": return "hour"
        case "minute", "minutes": return "minute"
        case "second", "seconds": return "second"
        default:
            throw VMError.jsException("RangeError: Invalid unit argument for RelativeTimeFormat: '\(raw)'")
        }
    }

    static func formatRelativeTime(_ data: IntlRelativeTimeFormatData, value: Double, unit: String, cache: IntlCache) throws -> String {
        guard value.isFinite else {
            throw VMError.jsException("RangeError: Value need to be finite number for Intl.RelativeTimeFormat.prototype.format()")
        }
        let canonUnit = try canonicalRelativeUnit(unit)
        let isPast = value < 0 || value.sign == .minus
        let whole = value.rounded(.towardZero)
        if abs(whole) < 0x1p63 {
            return relativeTimeText(data, Int(whole), isPast: isPast, canonUnit: canonUnit, cache: cache)
        }
        // The number does not fit in Int. Format a smaller number with
        // the same last six digits, which has the same plural form, and then replace its digits.
        let standIn = 1_000_000 + (Int(largeIntegerDigits(abs(whole)).suffix(6)) ?? 0)
        let text = relativeTimeText(data, isPast ? -standIn : standIn, isPast: isPast, canonUnit: canonUnit, cache: cache)
        guard let number = numberRange(in: text, numberingSystem: data.numberingSystem) else { return text }
        var digits = relativeTimeNumber(data, abs(whole), cache: cache)
        // The formatter can use the digits of the locale (ar-EG) when the numbering system is latn.
        if let first = text[number.lowerBound].unicodeScalars.first, !first.isASCII,
           first.properties.numericType == .decimal, let digit = first.properties.numericValue {
            let zero = first.value - UInt32(digit)
            digits = String(String.UnicodeScalarView(digits.unicodeScalars.map { ch in
                ("0"..."9").contains(ch) ? Unicode.Scalar(zero + ch.value - 48) ?? ch : ch
            }))
        }
        return text.replacingCharacters(in: number, with: digits)
    }

    /// The digits of an integral `value` with the groups of the locale.
    private static func relativeTimeNumber(_ data: IntlRelativeTimeFormatData, _ value: Double, cache: IntlCache) -> String {
        formatNumberParts(IntlNumberFormatData(
            locale: data.locale, numberingSystem: data.numberingSystem, style: "decimal",
            currency: nil, currencyDisplay: nil, currencySign: nil, unit: nil, unitDisplay: nil,
            minimumIntegerDigits: 1, minimumFractionDigits: 0, maximumFractionDigits: 0,
            minimumSignificantDigits: nil, maximumSignificantDigits: nil,
            useGrouping: "auto", notation: "standard", compactDisplay: nil, signDisplay: "never",
            roundingMode: "trunc", roundingIncrement: 1, roundingPriority: "auto", trailingZeroDisplay: "auto"
        ), rawValue: value, cache: cache).map(\.value).joined()
    }

    static func isDigit(_ ch: Character, numberingSystem: String) -> Bool {
        ch.unicodeScalars.first?.properties.numericType == .decimal
            || IntlTagEngine.numberingSystemDigits[numberingSystem]?.contains(ch) == true
    }

    /// The part of a relative time text from the first digit to the last digit.
    static func numberRange(in text: String, numberingSystem: String) -> Range<String.Index>? {
        guard let first = text.firstIndex(where: { isDigit($0, numberingSystem: numberingSystem) }),
              let last = text.lastIndex(where: { isDigit($0, numberingSystem: numberingSystem) }) else { return nil }
        return first..<text.index(after: last)
    }

    private static func relativeTimeText(_ data: IntlRelativeTimeFormatData, _ intVal: Int, isPast: Bool, canonUnit: String, cache: IntlCache) -> String {
        #if canImport(Darwin)
        // Map to DateComponents for Foundation's RelativeDateTimeFormatter
        var comps = DateComponents()
        switch canonUnit {
        case "year": comps.year = intVal
        case "quarter":
            // RelativeDateTimeFormatter doesn't have a quarter field; format cleanly in locale
            let absInt = abs(intVal)
            let qLabel = data.style == "long" ? (absInt == 1 ? "quarter" : "quarters") : "qtr."
            if data.numeric == "auto" {
                if intVal == 0 { return "this quarter" }
                if intVal == 1 { return "next quarter" }
                if intVal == -1 { return "last quarter" }
            }
            let numStr = relativeTimeNumber(data, Double(absInt), cache: cache)
            return isPast ? "\(numStr) \(qLabel) ago" : "in \(numStr) \(qLabel)"
        case "month": comps.month = intVal
        case "week": comps.weekOfMonth = intVal // The formatter ignores weekOfYear.
        case "day": comps.day = intVal
        case "hour": comps.hour = intVal
        case "minute": comps.minute = intVal
        case "second": comps.second = intVal
        default: break
        }
        let raw = cache.relativeFormatter(data).localizedString(from: comps)
        return IntlTagEngine.transliterateDigits(raw, numberingSystem: data.numberingSystem)
        #else
        let absInt = abs(intVal)
        if data.numeric == "auto" {
            switch (canonUnit, intVal) {
            case ("day", -1): return "yesterday"
            case ("day", 0): return "today"
            case ("day", 1): return "tomorrow"
            case ("second", 0): return "now"
            case ("hour", -1), ("hour", 1), ("minute", -1), ("minute", 1), ("second", -1), ("second", 1): break
            case (_, -1): return "last \(canonUnit)"
            case (_, 0): return "this \(canonUnit)"
            case (_, 1): return "next \(canonUnit)"
            default: break
            }
        }
        let label: String
        switch data.style {
        case "short", "narrow":
            switch canonUnit {
            case "year": label = "yr."
            case "quarter": label = "qtr."
            case "month": label = "mo."
            case "week": label = "wk."
            case "day": label = absInt == 1 ? "day" : "days"
            case "hour": label = "hr."
            case "minute": label = "min."
            case "second": label = "sec."
            default: label = canonUnit
            }
        default:
            label = absInt == 1 ? canonUnit : "\(canonUnit)s"
        }
        let numStr = relativeTimeNumber(data, Double(absInt), cache: cache)
        return isPast ? "\(numStr) \(label) ago" : "in \(numStr) \(label)"
        #endif
    }

    // MARK: DisplayNames

    static func displayNameOf(_ data: IntlDisplayNamesData, code: String) throws -> String? {
        let loc = IntlTagEngine.foundationLocale(for: data.locale)
        let resolved: String?
        switch data.type {
        case "language":
            _ = try IntlTagEngine.parseAndCanonicalize(code)
            let norm = code.replacingOccurrences(of: "-", with: "_")
            resolved = loc.localizedString(forIdentifier: norm) ?? loc.localizedString(forLanguageCode: code)
        case "region":
            guard IntlTagEngine.isValidRegionSubtag(code) else {
                throw VMError.jsException("RangeError: invalid region code '\(code)'")
            }
            let upper = code.uppercased()
            resolved = loc.localizedString(forRegionCode: upper)
        case "script":
            guard IntlTagEngine.isValidScriptSubtag(code) else {
                throw VMError.jsException("RangeError: invalid script code '\(code)'")
            }
            let title = IntlTagEngine.titleCase(code)
            resolved = loc.localizedString(forScriptCode: title)
        case "currency":
            guard IntlTagEngine.isWellFormedCurrencyCode(code) else {
                throw VMError.jsException("RangeError: invalid currency code '\(code)'")
            }
            let upper = code.uppercased()
            resolved = loc.localizedString(forCurrencyCode: upper)
        case "calendar":
            guard IntlTagEngine.isValidUTypeSubtag(code.lowercased()) || code.contains("-") else {
                throw VMError.jsException("RangeError: invalid calendar code '\(code)'")
            }
            let calId: Calendar.Identifier?
            switch code.lowercased() {
            case "gregory", "gregorian": calId = .gregorian
            case "buddhist": calId = .buddhist
            case "chinese": calId = .chinese
            case "coptic": calId = .coptic
            case "dangi": calId = nil
            case "ethiopic": calId = .ethiopicAmeteMihret
            case "ethioaa": calId = .ethiopicAmeteAlem
            case "hebrew": calId = .hebrew
            case "indian": calId = .indian
            case "islamic": calId = .islamic
            case "islamic-civil": calId = .islamicCivil
            case "islamic-tbla": calId = .islamicTabular
            case "islamic-umalqura": calId = .islamicUmmAlQura
            case "iso8601": calId = .iso8601
            case "japanese": calId = .japanese
            case "persian": calId = .persian
            case "roc": calId = .republicOfChina
            default: calId = nil
            }
            if code.lowercased() == "dangi" {
                resolved = "Dangi Calendar"
            } else {
                resolved = calId.flatMap { loc.localizedString(for: $0) }
            }
        case "dateTimeField":
            let validFields: [String: String] = [
                "era": "era", "year": "year", "quarter": "quarter", "month": "month",
                "weekOfYear": "week", "weekday": "day of the week", "day": "day",
                "dayPeriod": "AM/PM", "hour": "hour", "minute": "minute",
                "second": "second", "timeZoneName": "time zone",
            ]
            guard let label = validFields[code] else {
                throw VMError.jsException("RangeError: invalid dateTimeField '\(code)'")
            }
            resolved = label
        default:
            resolved = nil
        }

        if let r = resolved, !r.isEmpty {
            return r
        }
        return data.fallback == "none" ? nil : code
    }
}

// MARK: - JSVM Intl Integration & Builtin Installation

extension JSVM {
    static let intlIdAtomName = "\u{E002}@@intl_id"
    static let intlBoundAtomName = "\u{E002}@@intl_bound"

    // MARK: ECMA-402 Option & Locale Helpers

    func intlCanonicalizeLocaleList(_ localesVal: JSValue) throws -> [String] {
        if localesVal.isUndefined { return [] }
        if localesVal.isNull {
            throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
        }
        let mark = pushTempRoot(localesVal)
        defer { popTempRoots(to: mark) }

        let cur = tempRoot(at: mark)
        if cur.isString && !isSymbolValue(cur) {
            let tag = readString(cur) ?? ""
            return [try intlCache.canonicalTag(tag)]
        }
        if let locData = unwrapIntlLocale(cur) {
            return [locData.tag]
        }
        // Coerce to Object (Number/Boolean wrap, Symbol -> ok as empty object with length 0)
        let objVal: JSValue
        if cur.isObject || cur.isClosure {
            objVal = cur
        } else {
            objVal = try toObjectValue(cur)
        }
        let objIdx = pushTempRoot(objVal)

        let lenVal = try getPropertyThrowing(tempRoot(at: objIdx), atomId: internAtom("length"))
        let lenNum = try toNumberThrowing(lenVal)
        let len: Int
        if lenNum.isNaN || lenNum <= 0 {
            len = 0
        } else if !lenNum.isFinite {
            len = Int(min(lenNum, 9007199254740991.0))
        } else {
            len = Int(min(floor(lenNum), 9007199254740991.0))
        }

        var result: [String] = []
        var seen: Set<String> = []
        for k in 0..<len {
            let keyStr = String(k)
            if try !hasPropertyInThrowing(tempRoot(at: objIdx), key: keyStr) {
                continue
            }
            let keyAtom = internAtom(keyStr)
            let kVal = try getPropertyThrowing(tempRoot(at: objIdx), atomId: keyAtom)
            let kIdx = pushTempRoot(kVal)
            let kv = tempRoot(at: kIdx)
            if !((kv.isString && !isSymbolValue(kv)) || kv.isObject || kv.isClosure) {
                popTempRoots(to: kIdx)
                throw VMError.jsException("TypeError: Language ID should be string or object")
            }
            let tag: String
            if let locData = unwrapIntlLocale(kv) {
                tag = locData.tag
            } else {
                tag = try toJSString(kv)
            }
            popTempRoots(to: kIdx)
            let canonical = try intlCache.canonicalTag(tag)
            if seen.insert(canonical).inserted {
                result.append(canonical)
            }
        }
        return result
    }

    func intlGetOptionsObject(_ optionsVal: JSValue, required: Bool = false) throws -> JSValue {
        if optionsVal.isUndefined {
            if required {
                throw VMError.jsException("TypeError: Options argument is required")
            }
            return JSValue.object(try allocObjectCell(inlineCap: 0, proto: .null))
        }
        if optionsVal.isObject || optionsVal.isClosure {
            return optionsVal
        }
        if required {
            throw VMError.jsException("TypeError: Options argument must be an object")
        }
        if optionsVal.isNull {
            throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
        }
        return try toObjectValue(optionsVal)
    }

    func intlGetOptionString(
        _ optionsRootIdx: Int,
        property: String,
        values: [String]? = nil,
        fallback: String? = nil
    ) throws -> String? {
        let val = try getPropertyThrowing(tempRoot(at: optionsRootIdx), atomId: internAtom(property))
        if val.isUndefined { return fallback }
        let str = try toJSString(val)
        if let allowed = values, !allowed.contains(str) {
            throw VMError.jsException("RangeError: Value '\(str)' out of range for option '\(property)'")
        }
        return str
    }

    func intlGetOptionBool(
        _ optionsRootIdx: Int,
        property: String,
        fallback: Bool? = nil
    ) throws -> Bool? {
        let val = try getPropertyThrowing(tempRoot(at: optionsRootIdx), atomId: internAtom(property))
        if val.isUndefined { return fallback }
        return isTruthy(val)
    }

    func intlGetNumberOption(
        _ optionsRootIdx: Int,
        property: String,
        minimum: Int,
        maximum: Int,
        fallback: Int?
    ) throws -> Int? {
        let val = try getPropertyThrowing(tempRoot(at: optionsRootIdx), atomId: internAtom(property))
        if val.isUndefined { return fallback }
        let num = try toNumberThrowing(val)
        if num.isNaN || num < Double(minimum) || num > Double(maximum) {
            throw VMError.jsException("RangeError: Option '\(property)' value \(num) out of range [\(minimum), \(maximum)]")
        }
        return Int(floor(num))
    }

    func intlSupportedLocales(_ requested: [String], optionsVal: JSValue) throws -> JSValue {
        let optObj = try intlGetOptionsObject(optionsVal)
        let optIdx = pushTempRoot(optObj)
        defer { popTempRoots(to: optIdx) }
        _ = try intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")

        var subset: [String] = []
        for req in requested {
            if IntlTagEngine.bestAvailableLocale(req) != nil {
                subset.append(req)
            }
        }
        return try allocStringArray(subset)
    }

    func allocStringArray(_ strings: [String]) throws -> JSValue {
        let arr = try allocSVArray(capacity: max(strings.count, 4))
        let arrIdx = pushTempRoot(arr)
        defer { popTempRoots(to: arrIdx) }
        for s in strings {
            let sVal = try allocString(s)
            let sIdx = pushTempRoot(sVal)
            try arrayPush(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: sIdx))
            popTempRoots(to: sIdx)
        }
        return tempRoot(at: arrIdx)
    }

    func allocPartsArray(_ parts: [(type: String, value: String)], source: String? = nil) throws -> JSValue {
        let arr = try allocSVArray(capacity: max(parts.count, 4))
        let arrIdx = pushTempRoot(arr)
        defer { popTempRoots(to: arrIdx) }
        let typeAtom = internAtom("type")
        let valueAtom = internAtom("value")
        let sourceAtom = internAtom("source")
        for p in parts {
            let obj = JSValue.object(try allocObjectCell(inlineCap: source != nil ? 4 : 2))
            let objIdx = pushTempRoot(obj)
            let tStr = try allocString(p.type)
            let tIdx = pushTempRoot(tStr)
            try defineOwnProperty(tempRoot(at: objIdx), atomId: typeAtom, value: tempRoot(at: tIdx), attrs: [.writable, .enumerable, .configurable])
            popTempRoots(to: tIdx)
            let vStr = try allocString(p.value)
            let vIdx = pushTempRoot(vStr)
            try defineOwnProperty(tempRoot(at: objIdx), atomId: valueAtom, value: tempRoot(at: vIdx), attrs: [.writable, .enumerable, .configurable])
            popTempRoots(to: vIdx)
            if let src = source {
                let sStr = try allocString(src)
                let sIdx = pushTempRoot(sStr)
                try defineOwnProperty(tempRoot(at: objIdx), atomId: sourceAtom, value: tempRoot(at: sIdx), attrs: [.writable, .enumerable, .configurable])
                popTempRoots(to: sIdx)
            }
            try arrayPush(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: objIdx))
            popTempRoots(to: objIdx)
        }
        return tempRoot(at: arrIdx)
    }

    func intlSetDataString(_ objRootIdx: Int, atomId: UInt32, _ str: String) throws {
        let sVal = try allocString(str)
        let sIdx = pushTempRoot(sVal)
        defer { popTempRoots(to: sIdx) }
        try defineOwnProperty(
            tempRoot(at: objRootIdx),
            atomId: atomId,
            value: tempRoot(at: sIdx),
            attrs: [.writable, .enumerable, .configurable]
        )
    }

    func intlSetDataString(_ objRootIdx: Int, _ key: String, _ str: String) throws {
        try intlSetDataString(objRootIdx, atomId: internAtom(key), str)
    }

    func intlSetDataValue(_ objRootIdx: Int, _ key: String, _ val: JSValue) throws {
        let vIdx = pushTempRoot(val)
        defer { popTempRoots(to: vIdx) }
        try defineOwnProperty(
            tempRoot(at: objRootIdx),
            atomId: internAtom(key),
            value: tempRoot(at: vIdx),
            attrs: [.writable, .enumerable, .configurable]
        )
    }

    func allocIntlObject(proto: HeapPtr32, backing: JSIntlBacking) throws -> JSValue {
        let id = nextIntlBackingId
        nextIntlBackingId &+= 1
        intlBackings[id] = backing
        let ptr = try allocObjectCell(inlineCap: 4, proto: proto)
        let idx = pushTempRoot(.object(ptr))
        defer { popTempRoots(to: idx) }
        try defineOwnProperty(tempRoot(at: idx), atomId: internAtom(JSVM.intlIdAtomName), value: .number(Double(id)), attrs: [])
        return tempRoot(at: idx)
    }

    func getIntlBacking(_ val: JSValue) -> JSIntlBacking? {
        guard val.isObject || val.isClosure else { return nil }
        let idVal = getProperty(val, atomId: internAtom(JSVM.intlIdAtomName))
        guard let idNum = idVal.asNumber, idNum > 0 else { return nil }
        return intlBackings[UInt32(idNum)]
    }

    func unwrapIntlLocale(_ val: JSValue) -> IntlLocaleData? {
        if case .locale(let d) = getIntlBacking(val) { return d }
        return nil
    }

    // MARK: Constructors Helpers (Shared by Intl + Prototype.toLocaleString)

    /// The key of a call without options, or `nil` when the arguments can run JavaScript code.
    private func plainIntlKey(_ localesVal: JSValue, _ optionsVal: JSValue) -> IntlCache.PlainKey? {
        guard optionsVal.isUndefined else { return nil }
        if localesVal.isUndefined { return IntlCache.PlainKey(locale: nil) }
        guard localesVal.isString, !isSymbolValue(localesVal) else { return nil }
        return IntlCache.PlainKey(locale: readString(localesVal))
    }

    func createNumberFormatData(localesVal: JSValue, optionsVal: JSValue) throws -> IntlNumberFormatData {
        guard let key = plainIntlKey(localesVal, optionsVal) else {
            return try makeNumberFormatData(localesVal: localesVal, optionsVal: optionsVal)
        }
        if let hit = intlCache.plainNumberFormats.find(key) { return hit }
        let data = try makeNumberFormatData(localesVal: localesVal, optionsVal: optionsVal)
        intlCache.plainNumberFormats.add(data, for: key)
        return data
    }

    private func makeNumberFormatData(localesVal: JSValue, optionsVal: JSValue) throws -> IntlNumberFormatData {
        let optArgIdx = pushTempRoot(optionsVal)
        defer { popTempRoots(to: optArgIdx) }
        let requested = try intlCanonicalizeLocaleList(localesVal)
        let optObj = try intlGetOptionsObject(tempRoot(at: optArgIdx))
        let optIdx = pushTempRoot(optObj)

        _ = try intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")
        let optNu = try intlGetOptionString(optIdx, property: "numberingSystem")
        if let nu = optNu {
            guard IntlTagEngine.isValidUTypeSubtag(nu) || (nu.count >= 3 && nu.count <= 8 && IntlTagEngine.isAllAlnum(nu)) else {
                throw VMError.jsException("RangeError: Invalid numberingSystem: \(nu)")
            }
        }
        let resolved = intlCache.resolveLocale(
            requested: requested,
            relevantKeys: ["nu"],
            optOverrides: ["nu": optNu.flatMap { IntlTagEngine.supportedNumberingSystemsSorted.contains($0) ? $0 : nil }]
        )
        let nu = resolved.extensions["nu"] ?? "latn"

        let style = try intlGetOptionString(optIdx, property: "style", values: ["decimal", "percent", "currency", "unit"], fallback: "decimal")!
        let rawCurrency = try intlGetOptionString(optIdx, property: "currency")
        var currency: String? = nil
        if let c = rawCurrency {
            guard IntlTagEngine.isWellFormedCurrencyCode(c) else {
                throw VMError.jsException("RangeError: Invalid currency code: \(c)")
            }
            currency = c.uppercased()
        }
        if style == "currency" && currency == nil {
            throw VMError.jsException("TypeError: Currency code is required with currency style.")
        }
        let currencyDisplayOpt = try intlGetOptionString(optIdx, property: "currencyDisplay", values: ["code", "symbol", "narrowSymbol", "name"], fallback: "symbol")
        let currencySignOpt = try intlGetOptionString(optIdx, property: "currencySign", values: ["standard", "accounting"], fallback: "standard")

        let rawUnit = try intlGetOptionString(optIdx, property: "unit")
        if let u = rawUnit {
            guard IntlTagEngine.isWellFormedUnitIdentifier(u) else {
                throw VMError.jsException("RangeError: Invalid unit argument: \(u)")
            }
        }
        if style == "unit" && rawUnit == nil {
            throw VMError.jsException("TypeError: Unit is required with unit style.")
        }
        let unitDisplayOpt = try intlGetOptionString(optIdx, property: "unitDisplay", values: ["short", "narrow", "long"], fallback: "short")

        let minInt = try intlGetNumberOption(optIdx, property: "minimumIntegerDigits", minimum: 1, maximum: 21, fallback: 1)!
        let rawMinFrac = try getPropertyThrowing(tempRoot(at: optIdx), atomId: internAtom("minimumFractionDigits"))
        let rawMaxFrac = try getPropertyThrowing(tempRoot(at: optIdx), atomId: internAtom("maximumFractionDigits"))
        let rawMinSig = try getPropertyThrowing(tempRoot(at: optIdx), atomId: internAtom("minimumSignificantDigits"))
        let rawMaxSig = try getPropertyThrowing(tempRoot(at: optIdx), atomId: internAtom("maximumSignificantDigits"))

        let hasFrac = !rawMinFrac.isUndefined || !rawMaxFrac.isUndefined
        let hasSig = !rawMinSig.isUndefined || !rawMaxSig.isUndefined

        let roundingIncrement = try intlGetNumberOption(optIdx, property: "roundingIncrement", minimum: 1, maximum: 5000, fallback: 1)!
        let validIncrements: Set<Int> = [1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 2500, 5000]
        if !validIncrements.contains(roundingIncrement) {
            throw VMError.jsException("RangeError: Invalid roundingIncrement: \(roundingIncrement)")
        }

        let roundingMode = try intlGetOptionString(
            optIdx, property: "roundingMode",
            values: ["ceil", "floor", "expand", "trunc", "halfCeil", "halfFloor", "halfExpand", "halfTrunc", "halfEven"],
            fallback: "halfExpand"
        )!
        let roundingPriority = try intlGetOptionString(
            optIdx, property: "roundingPriority",
            values: ["auto", "morePrecision", "lessPrecision"],
            fallback: "auto"
        )!
        let trailingZeroDisplay = try intlGetOptionString(
            optIdx, property: "trailingZeroDisplay",
            values: ["auto", "stripIfInteger"],
            fallback: "auto"
        )!

        let notation = try intlGetOptionString(
            optIdx, property: "notation",
            values: ["standard", "scientific", "engineering", "compact"],
            fallback: "standard"
        )!
        let compactDisplayOpt = try intlGetOptionString(optIdx, property: "compactDisplay", values: ["short", "long"], fallback: "short")

        // useGrouping accepts boolean or "always" | "auto" | "min2"
        let ugVal = try getPropertyThrowing(tempRoot(at: optIdx), atomId: internAtom("useGrouping"))
        let useGrouping: String
        if ugVal.isUndefined {
            useGrouping = notation == "compact" ? "min2" : "auto"
        } else if ugVal.isBool {
            useGrouping = (ugVal.asBool == true) ? "always" : "false"
        } else {
            let ugStr = try toJSString(ugVal)
            if ugStr == "false" {
                useGrouping = "false"
            } else if ["always", "auto", "min2"].contains(ugStr) {
                useGrouping = ugStr
            } else {
                throw VMError.jsException("RangeError: Invalid useGrouping option: \(ugStr)")
            }
        }

        let signDisplay = try intlGetOptionString(
            optIdx, property: "signDisplay",
            values: ["auto", "never", "always", "exceptZero", "negative"],
            fallback: "auto"
        )!

        var minSig: Int? = nil
        var maxSig: Int? = nil
        var minFrac: Int? = nil
        var maxFrac: Int? = nil

        if hasSig {
            let ms = try intlGetNumberOption(optIdx, property: "minimumSignificantDigits", minimum: 1, maximum: 21, fallback: 1)!
            let xs = try intlGetNumberOption(optIdx, property: "maximumSignificantDigits", minimum: ms, maximum: 21, fallback: 21)!
            minSig = ms
            maxSig = xs
        }
        if hasFrac || !hasSig {
            let defaultMinFrac = (style == "currency") ? currencyDefaultDigits(currency ?? "USD") : 0
            let defaultMaxFrac: Int
            if style == "currency" {
                defaultMaxFrac = currencyDefaultDigits(currency ?? "USD")
            } else if style == "percent" {
                defaultMaxFrac = 0
            } else {
                defaultMaxFrac = 3
            }
            if hasFrac {
                let mf = try intlGetNumberOption(optIdx, property: "minimumFractionDigits", minimum: 0, maximum: 100, fallback: nil)
                let xf = try intlGetNumberOption(optIdx, property: "maximumFractionDigits", minimum: 0, maximum: 100, fallback: nil)
                let resolvedMin = mf ?? min(defaultMinFrac, xf ?? defaultMaxFrac)
                let resolvedMax = xf ?? max(resolvedMin, defaultMaxFrac)
                if resolvedMin > resolvedMax {
                    throw VMError.jsException("RangeError: minimumFractionDigits (\(resolvedMin)) cannot exceed maximumFractionDigits (\(resolvedMax))")
                }
                minFrac = resolvedMin
                maxFrac = resolvedMax
            } else if notation != "compact" {
                minFrac = defaultMinFrac
                maxFrac = defaultMaxFrac
            }
        }

        return IntlNumberFormatData(
            locale: resolved.locale,
            numberingSystem: nu,
            style: style,
            currency: style == "currency" ? currency : nil,
            currencyDisplay: style == "currency" ? currencyDisplayOpt : nil,
            currencySign: style == "currency" ? currencySignOpt : nil,
            unit: style == "unit" ? rawUnit : nil,
            unitDisplay: style == "unit" ? unitDisplayOpt : nil,
            minimumIntegerDigits: minInt,
            minimumFractionDigits: minFrac,
            maximumFractionDigits: maxFrac,
            minimumSignificantDigits: minSig,
            maximumSignificantDigits: maxSig,
            useGrouping: useGrouping,
            notation: notation,
            compactDisplay: notation == "compact" ? compactDisplayOpt : nil,
            signDisplay: signDisplay,
            roundingMode: roundingMode,
            roundingIncrement: roundingIncrement,
            roundingPriority: roundingPriority,
            trailingZeroDisplay: trailingZeroDisplay
        )
    }

    private func currencyDefaultDigits(_ code: String) -> Int {
        switch code {
        case "JPY", "KRW", "VND", "CLP", "ISK", "UGX", "RWF", "PYG", "BIF", "DJF", "GNF", "KMF", "VUV", "XAF", "XOF", "XPF":
            return 0
        case "BHD", "IQD", "JOD", "KWD", "LYD", "OMR", "TND":
            return 3
        default:
            return 2
        }
    }

    func createDateTimeFormatData(
        localesVal: JSValue,
        optionsVal: JSValue,
        required: String = "any",
        defaults: String = "date"
    ) throws -> IntlDateTimeFormatData {
        guard var key = plainIntlKey(localesVal, optionsVal) else {
            return try makeDateTimeFormatData(localesVal: localesVal, optionsVal: optionsVal, required: required, defaults: defaults)
        }
        key.required = required
        key.defaults = defaults
        key.timeZone = TimeZone.current.identifier
        if let hit = intlCache.plainDateTimeFormats.find(key) { return hit }
        let data = try makeDateTimeFormatData(localesVal: localesVal, optionsVal: optionsVal, required: required, defaults: defaults)
        intlCache.plainDateTimeFormats.add(data, for: key)
        return data
    }

    private func makeDateTimeFormatData(
        localesVal: JSValue,
        optionsVal: JSValue,
        required: String,
        defaults: String
    ) throws -> IntlDateTimeFormatData {
        let optArgIdx = pushTempRoot(optionsVal)
        defer { popTempRoots(to: optArgIdx) }
        let requested = try intlCanonicalizeLocaleList(localesVal)
        let optObj = try intlGetOptionsObject(tempRoot(at: optArgIdx))
        let optIdx = pushTempRoot(optObj)

        _ = try intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")
        let optCa = try intlGetOptionString(optIdx, property: "calendar")
        let optNu = try intlGetOptionString(optIdx, property: "numberingSystem")
        let optHour12 = try intlGetOptionBool(optIdx, property: "hour12")
        let optHc = try intlGetOptionString(optIdx, property: "hourCycle", values: ["h11", "h12", "h23", "h24"])

        let resolved = intlCache.resolveLocale(
            requested: requested,
            relevantKeys: ["ca", "hc", "nu"],
            optOverrides: [
                "ca": optCa.flatMap { IntlTagEngine.supportedCalendarsSorted.contains($0) ? $0 : nil },
                "nu": optNu.flatMap { IntlTagEngine.supportedNumberingSystemsSorted.contains($0) ? $0 : nil },
                "hc": optHour12 == nil ? optHc : nil,
            ]
        )

        let rawTz = try intlGetOptionString(optIdx, property: "timeZone")
        let timeZone: String
        if let tz = rawTz {
            timeZone = try IntlTagEngine.canonicalizeTimeZone(tz)
        } else {
            timeZone = (try? IntlTagEngine.canonicalizeTimeZone(TimeZone.current.identifier)) ?? "UTC"
        }

        let weekday = try intlGetOptionString(optIdx, property: "weekday", values: ["narrow", "short", "long"])
        let era = try intlGetOptionString(optIdx, property: "era", values: ["narrow", "short", "long"])
        var year = try intlGetOptionString(optIdx, property: "year", values: ["2-digit", "numeric"])
        var month = try intlGetOptionString(optIdx, property: "month", values: ["2-digit", "numeric", "narrow", "short", "long"])
        var day = try intlGetOptionString(optIdx, property: "day", values: ["2-digit", "numeric"])
        let dayPeriod = try intlGetOptionString(optIdx, property: "dayPeriod", values: ["narrow", "short", "long"])
        var hour = try intlGetOptionString(optIdx, property: "hour", values: ["2-digit", "numeric"])
        var minute = try intlGetOptionString(optIdx, property: "minute", values: ["2-digit", "numeric"])
        var second = try intlGetOptionString(optIdx, property: "second", values: ["2-digit", "numeric"])
        let fractionalSecondDigits = try intlGetNumberOption(optIdx, property: "fractionalSecondDigits", minimum: 1, maximum: 3, fallback: nil)
        let timeZoneName = try intlGetOptionString(
            optIdx, property: "timeZoneName",
            values: ["short", "long", "shortOffset", "longOffset", "shortGeneric", "longGeneric"]
        )
        _ = try intlGetOptionString(optIdx, property: "formatMatcher", values: ["basic", "best fit"], fallback: "best fit")

        let dateStyle = try intlGetOptionString(optIdx, property: "dateStyle", values: ["full", "long", "medium", "short"])
        let timeStyle = try intlGetOptionString(optIdx, property: "timeStyle", values: ["full", "long", "medium", "short"])

        let hasExplicitComponents = weekday != nil || era != nil || year != nil || month != nil || day != nil
            || dayPeriod != nil || hour != nil || minute != nil || second != nil
            || fractionalSecondDigits != nil || timeZoneName != nil

        if (dateStyle != nil || timeStyle != nil) && hasExplicitComponents {
            throw VMError.jsException("TypeError: Cannot use dateStyle/timeStyle with individual date/time options")
        }

        if dateStyle == nil && timeStyle == nil {
            var needDefaults = true
            if required == "date" || required == "any" {
                if weekday != nil || year != nil || month != nil || day != nil { needDefaults = false }
            }
            if required == "time" || required == "any" {
                if dayPeriod != nil || hour != nil || minute != nil || second != nil || fractionalSecondDigits != nil { needDefaults = false }
            }
            if needDefaults {
                if defaults == "date" || defaults == "all" {
                    year = "numeric"; month = "numeric"; day = "numeric"
                }
                if defaults == "time" || defaults == "all" {
                    hour = "numeric"; minute = "numeric"; second = "numeric"
                }
            }
        }

        let hasHour = hour != nil || timeStyle != nil
        var finalHourCycle: String? = nil
        var finalHour12: Bool? = nil
        if hasHour {
            if let h12 = optHour12 {
                finalHour12 = h12
                finalHourCycle = h12 ? "h12" : "h23"
            } else if let hc = optHc ?? resolved.extensions["hc"] {
                finalHourCycle = hc
                finalHour12 = (hc == "h11" || hc == "h12")
            } else {
                // Infer locale default hourCycle
                let is12 = intlCache.usesTwelveHours(resolved.locale)
                finalHour12 = is12
                finalHourCycle = is12 ? "h12" : "h23"
            }
        }

        return IntlDateTimeFormatData(
            locale: resolved.locale,
            calendar: resolved.extensions["ca"] ?? "gregory",
            numberingSystem: resolved.extensions["nu"] ?? "latn",
            timeZone: timeZone,
            hourCycle: finalHourCycle,
            hour12: finalHour12,
            dateStyle: dateStyle,
            timeStyle: timeStyle,
            weekday: weekday,
            era: era,
            year: year,
            month: month,
            day: day,
            dayPeriod: dayPeriod,
            hour: hour,
            minute: minute,
            second: second,
            fractionalSecondDigits: fractionalSecondDigits,
            timeZoneName: timeZoneName
        )
    }

    func createCollatorData(localesVal: JSValue, optionsVal: JSValue) throws -> IntlCollatorData {
        guard let key = plainIntlKey(localesVal, optionsVal) else {
            return try makeCollatorData(localesVal: localesVal, optionsVal: optionsVal)
        }
        if let hit = intlCache.plainCollators.find(key) { return hit }
        let data = try makeCollatorData(localesVal: localesVal, optionsVal: optionsVal)
        intlCache.plainCollators.add(data, for: key)
        return data
    }

    private func makeCollatorData(localesVal: JSValue, optionsVal: JSValue) throws -> IntlCollatorData {
        let optArgIdx = pushTempRoot(optionsVal)
        defer { popTempRoots(to: optArgIdx) }
        let requested = try intlCanonicalizeLocaleList(localesVal)
        let optObj = try intlGetOptionsObject(tempRoot(at: optArgIdx))
        let optIdx = pushTempRoot(optObj)

        let usage = try intlGetOptionString(optIdx, property: "usage", values: ["sort", "search"], fallback: "sort")!
        _ = try intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")
        let optCollation = try intlGetOptionString(optIdx, property: "collation")
        let optNumeric = try intlGetOptionBool(optIdx, property: "numeric")
        let optCaseFirst = try intlGetOptionString(optIdx, property: "caseFirst", values: ["upper", "lower", "false"])

        let resolved = intlCache.resolveLocale(
            requested: requested,
            relevantKeys: ["co", "kf", "kn"],
            optOverrides: [
                "co": optCollation.flatMap { IntlTagEngine.supportedCollationsSorted.contains($0) ? $0 : nil },
                "kf": optCaseFirst,
                "kn": optNumeric.map { $0 ? "true" : "false" },
            ]
        )
        let defaultSens = usage == "sort" ? "variant" : "base"
        let sensitivity = try intlGetOptionString(optIdx, property: "sensitivity", values: ["base", "accent", "case", "variant"], fallback: defaultSens)!
        let ignorePunctuation = try intlGetOptionBool(optIdx, property: "ignorePunctuation", fallback: false)!

        let numeric: Bool
        if let n = optNumeric {
            numeric = n
        } else if let kn = resolved.extensions["kn"] {
            numeric = (kn != "false")
        } else {
            numeric = false
        }

        let caseFirst = optCaseFirst ?? resolved.extensions["kf"] ?? "false"
        let collation = resolved.extensions["co"] ?? "default"

        return IntlCollatorData(
            locale: resolved.locale,
            usage: usage,
            sensitivity: sensitivity,
            ignorePunctuation: ignorePunctuation,
            numeric: numeric,
            caseFirst: caseFirst,
            collation: collation
        )
    }

    // MARK: Prototype Bridge Helpers (`toLocaleString`, `localeCompare`, `toLocaleLower/UpperCase`)

    func intlFormatNumber(_ val: JSValue, localesVal: JSValue, optionsVal: JSValue) throws -> String {
        let valIdx = pushTempRoot(val)
        defer { popTempRoots(to: valIdx) }
        let data = try createNumberFormatData(localesVal: localesVal, optionsVal: optionsVal)
        return try formatJSNumberValue(data, tempRoot(at: valIdx))
    }

    func formatJSNumberValue(_ data: IntlNumberFormatData, _ val: JSValue) throws -> String {
        var text = ""
        for part in try formatJSNumberValueToParts(data, val) { text += part.value }
        return text
    }

    func formatJSNumberValueToParts(_ data: IntlNumberFormatData, _ val: JSValue) throws -> [(type: String, value: String)] {
        if isBigIntValue(val) {
            return IntlFormatterEngine.formatNumberParts(data, rawValue: 0, bigIntText: bigIntToString(val, radix: 10), cache: intlCache)
        }
        let num = try toNumberThrowing(val)
        return IntlFormatterEngine.formatNumberParts(data, rawValue: num, bigIntText: nil, cache: intlCache)
    }

    func intlFormatDate(ms: Double, localesVal: JSValue, optionsVal: JSValue, required: String, defaults: String) throws -> String {
        guard ms.isFinite else { return "Invalid Date" }
        let data = try createDateTimeFormatData(localesVal: localesVal, optionsVal: optionsVal, required: required, defaults: defaults)
        return try IntlFormatterEngine.formatDateTime(data, ms: ms, cache: intlCache)
    }

    /// The order (-1, 0, or 1) of the strings at two temp roots.
    func intlCompareStrings(_ data: IntlCollatorData, aIdx: Int, bIdx: Int) -> Double {
        let a = tempRoot(at: aIdx), b = tempRoot(at: bIdx)
        if data.hasASCIIOrder, let aBytes = readStringBytes(a), let bBytes = readStringBytes(b),
           let order = IntlFormatterEngine.compareASCII(data, aBytes, bBytes) {
            return Double(order)
        }
        return Double(IntlFormatterEngine.compareStrings(data, readString(a) ?? "", readString(b) ?? "", cache: intlCache))
    }

    func intlToLocaleCase(_ str: String, localesVal: JSValue, upper: Bool) throws -> String {
        let requested = try intlCanonicalizeLocaleList(localesVal)
        let resolved = intlCache.resolveLocale(requested: requested, relevantKeys: [], optOverrides: [:])
        let loc = intlCache.locale(resolved.locale)
        return upper ? str.uppercased(with: loc) : str.lowercased(with: loc)
    }

    // MARK: Install `globalThis.Intl`

    func installIntlBuiltins() throws {
        let symToStringTag = "\(JSVM.symPrefix)toStringTag"
        let symIterator = "\(JSVM.symPrefix)iterator"

        let intlPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let intlIdx = pushTempRoot(.object(intlPtr))
        defer { popTempRoots(to: intlIdx) }

        let intlTag = try allocString("Intl", oldGen: true)
        try defineBuiltin(tempRoot(at: intlIdx), name: symToStringTag, value: intlTag, attrs: [.configurable])

        // Intl.getCanonicalLocales(locales)
        try defineBuiltin(tempRoot(at: intlIdx), name: "getCanonicalLocales", value: try registerNativeFunction({ vm, _, args in
            let locales = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.allocStringArray(locales)
        }, name: "getCanonicalLocales", length: 1), attrs: .builtinMethod)

        // Intl.supportedValuesOf(key)
        try defineBuiltin(tempRoot(at: intlIdx), name: "supportedValuesOf", value: try registerNativeFunction({ vm, _, args in
            let key = try vm.toJSString(args.first ?? .undefined)
            let list: [String]
            switch key {
            case "calendar": list = IntlTagEngine.supportedCalendarsSorted
            case "collation": list = IntlTagEngine.supportedCollationsSorted
            case "currency": list = IntlTagEngine.supportedCurrenciesSorted
            case "numberingSystem": list = IntlTagEngine.supportedNumberingSystemsSorted
            case "timeZone": list = IntlTagEngine.supportedTimeZonesSorted
            case "unit": list = IntlTagEngine.sanctionedUnitsSorted
            default:
                throw VMError.jsException("RangeError: Invalid key '\(key)' for Intl.supportedValuesOf")
            }
            return try vm.allocStringArray(list)
        }, name: "supportedValuesOf", length: 1), attrs: .builtinMethod)

        // Lazily install each of the 9 ECMA-402 Intl constructors on demand so touching one
        // constructor (e.g. `Intl.DateTimeFormat`) does not materialize the other 8.
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("Locale", .builtinMethod)], keyPrefix: "chamois.lazy.intl.locale") { vm, idx in
            try vm.installIntlLocale(on: idx, symToStringTag: symToStringTag)
        }
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("NumberFormat", .builtinMethod)], keyPrefix: "chamois.lazy.intl.numberformat") { vm, idx in
            try vm.installIntlNumberFormat(on: idx, symToStringTag: symToStringTag)
        }
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("DateTimeFormat", .builtinMethod)], keyPrefix: "chamois.lazy.intl.datetimeformat") { vm, idx in
            try vm.installIntlDateTimeFormat(on: idx, symToStringTag: symToStringTag)
        }
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("Collator", .builtinMethod)], keyPrefix: "chamois.lazy.intl.collator") { vm, idx in
            try vm.installIntlCollator(on: idx, symToStringTag: symToStringTag)
        }
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("PluralRules", .builtinMethod)], keyPrefix: "chamois.lazy.intl.pluralrules") { vm, idx in
            try vm.installIntlPluralRules(on: idx, symToStringTag: symToStringTag)
        }
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("Segmenter", .builtinMethod)], keyPrefix: "chamois.lazy.intl.segmenter") { vm, idx in
            try vm.installIntlSegmenter(on: idx, symToStringTag: symToStringTag, symIterator: symIterator)
        }
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("ListFormat", .builtinMethod)], keyPrefix: "chamois.lazy.intl.listformat") { vm, idx in
            try vm.installIntlListFormat(on: idx, symToStringTag: symToStringTag)
        }
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("RelativeTimeFormat", .builtinMethod)], keyPrefix: "chamois.lazy.intl.relativetimeformat") { vm, idx in
            try vm.installIntlRelativeTimeFormat(on: idx, symToStringTag: symToStringTag)
        }
        try defineLazyGroup(on: tempRoot(at: intlIdx), keys: [("DisplayNames", .builtinMethod)], keyPrefix: "chamois.lazy.intl.displaynames") { vm, idx in
            try vm.installIntlDisplayNames(on: idx, symToStringTag: symToStringTag)
        }

        // Register globalThis.Intl
        try defineBuiltin(.object(globalObject), name: "Intl", value: tempRoot(at: intlIdx), attrs: [.writable, .configurable])
    }

    // MARK: 1. Intl.Locale

    private func installIntlLocale(on intlIdx: Int, symToStringTag: String) throws {
        let proto = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        self.intlLocaleProto = proto
        let protoIdx = pushTempRoot(.object(proto))
        defer { popTempRoots(to: protoIdx) }

        let tagStr = try allocString("Intl.Locale", oldGen: true)
        try defineBuiltin(tempRoot(at: protoIdx), name: symToStringTag, value: tagStr, attrs: [.configurable])

        let ctor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Intl.Locale requires 'new'")
        }, name: "Locale", length: 1, isConstructor: true, constructor: { vm, _, args in
            let tagArg = args.first ?? .undefined
            guard (tagArg.isString && !vm.isSymbolValue(tagArg)) || tagArg.isObject || tagArg.isClosure else {
                throw VMError.jsException("TypeError: First argument to Intl.Locale constructor can't be empty or missing")
            }
            let mark = vm.pushTempRoot(tagArg)
            let optArg = args.count > 1 ? args[1] : .undefined
            let optArgIdx = vm.pushTempRoot(optArg)
            defer { vm.popTempRoots(to: mark) }

            let rawTag: String
            if let existing = vm.unwrapIntlLocale(vm.tempRoot(at: mark)) {
                rawTag = existing.tag
            } else {
                rawTag = try vm.toJSString(vm.tempRoot(at: mark))
            }
            var parsed = try IntlTagEngine.parseAndCanonicalize(rawTag)

            let optObj = try vm.intlGetOptionsObject(vm.tempRoot(at: optArgIdx))
            let optIdx = vm.pushTempRoot(optObj)

            if let lang = try vm.intlGetOptionString(optIdx, property: "language") {
                guard IntlTagEngine.isValidLanguageSubtag(lang) else {
                    throw VMError.jsException("RangeError: Invalid language option: \(lang)")
                }
                parsed.language = lang.lowercased()
            }
            if let script = try vm.intlGetOptionString(optIdx, property: "script") {
                guard IntlTagEngine.isValidScriptSubtag(script) else {
                    throw VMError.jsException("RangeError: Invalid script option: \(script)")
                }
                parsed.script = IntlTagEngine.titleCase(script)
            }
            if let region = try vm.intlGetOptionString(optIdx, property: "region") {
                guard IntlTagEngine.isValidRegionSubtag(region) else {
                    throw VMError.jsException("RangeError: Invalid region option: \(region)")
                }
                parsed.region = region.uppercased()
            }
            if let variantsStr = try vm.intlGetOptionString(optIdx, property: "variants") {
                guard !variantsStr.isEmpty && !variantsStr.hasPrefix("-") && !variantsStr.hasSuffix("-") && !variantsStr.contains("--") else {
                    throw VMError.jsException("RangeError: Invalid variants option: \(variantsStr)")
                }
                let parts = variantsStr.lowercased().split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                var seen: Set<String> = []
                for v in parts {
                    guard IntlTagEngine.isValidVariant(v), seen.insert(v).inserted else {
                        throw VMError.jsException("RangeError: Invalid variant subtag '\(v)' in variants option")
                    }
                }
                parsed.variants = parts.sorted()
            }
            if let ca = try vm.intlGetOptionString(optIdx, property: "calendar") {
                guard !ca.isEmpty && ca.split(separator: "-").allSatisfy({ IntlTagEngine.isValidUTypeSubtag(String($0)) }) else {
                    throw VMError.jsException("RangeError: Invalid calendar option: \(ca)")
                }
                parsed.uKeywords["ca"] = ca.lowercased()
            }
            if let co = try vm.intlGetOptionString(optIdx, property: "collation") {
                guard !co.isEmpty && co.split(separator: "-").allSatisfy({ IntlTagEngine.isValidUTypeSubtag(String($0)) }) else {
                    throw VMError.jsException("RangeError: Invalid collation option: \(co)")
                }
                parsed.uKeywords["co"] = co.lowercased()
            }
            if let fw = try vm.intlGetOptionString(optIdx, property: "firstDayOfWeek") {
                let fwMap: [String: String] = [
                    "0": "sun", "1": "mon", "2": "tue", "3": "wed", "4": "thu", "5": "fri", "6": "sat", "7": "sun",
                    "mon": "mon", "tue": "tue", "wed": "wed", "thu": "thu", "fri": "fri", "sat": "sat", "sun": "sun",
                ]
                if let mapped = fwMap[fw] {
                    parsed.uKeywords["fw"] = mapped
                } else if IntlTagEngine.isValidUTypeSubtag(fw.lowercased()) {
                    parsed.uKeywords["fw"] = fw.lowercased()
                } else {
                    throw VMError.jsException("RangeError: Invalid firstDayOfWeek option: \(fw)")
                }
            }
            if let hc = try vm.intlGetOptionString(optIdx, property: "hourCycle", values: ["h11", "h12", "h23", "h24"]) {
                parsed.uKeywords["hc"] = hc
            }
            if let kf = try vm.intlGetOptionString(optIdx, property: "caseFirst", values: ["upper", "lower", "false"]) {
                parsed.uKeywords["kf"] = kf
            }
            if let kn = try vm.intlGetOptionBool(optIdx, property: "numeric") {
                parsed.uKeywords["kn"] = kn ? "" : "false"
            }
            if let nu = try vm.intlGetOptionString(optIdx, property: "numberingSystem") {
                guard IntlTagEngine.isValidUTypeSubtag(nu) else {
                    throw VMError.jsException("RangeError: Invalid numberingSystem option: \(nu)")
                }
                parsed.uKeywords["nu"] = nu.lowercased()
            }

            let canonical = try IntlTagEngine.parseAndCanonicalize(parsed.canonicalString())
            return try vm.allocIntlObject(proto: vm.intlLocaleProto, backing: .locale(IntlLocaleData(tag: canonical.canonicalString(), parsed: canonical)))
        }, prototype: proto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)

        func requireLocale(_ vm: JSVM, _ thisVal: JSValue) throws -> IntlLocaleData {
            guard let d = vm.unwrapIntlLocale(thisVal) else {
                throw VMError.jsException("TypeError: Intl.Locale method called on incompatible receiver")
            }
            return d
        }

        func addGetter(_ name: String, _ fn: @escaping (JSVM, IntlLocaleData) throws -> JSValue) throws {
            let impl: NativeFunction = { vm, thisVal, _ in
                let d = try requireLocale(vm, thisVal)
                return try fn(vm, d)
            }
            let fnVal = try registerNativeFunction(impl, name: "get \(name)", length: 0)
            try defineAccessorValue(on: tempRoot(at: protoIdx), name: name, getter: impl, setter: nil, getterValue: fnVal, attrs: [.configurable])
        }

        try addGetter("baseName") { vm, d in try vm.allocString(d.parsed.baseName) }
        try addGetter("language") { vm, d in try vm.allocString(d.parsed.language) }
        try addGetter("script") { vm, d in if let s = d.parsed.script { return try vm.allocString(s) }; return .undefined }
        try addGetter("region") { vm, d in if let r = d.parsed.region { return try vm.allocString(r) }; return .undefined }
        try addGetter("variants") { vm, d in
            if d.parsed.variants.isEmpty { return .undefined }
            return try vm.allocString(d.parsed.variants.joined(separator: "-"))
        }
        try addGetter("calendar") { vm, d in if let v = d.parsed.uKeywords["ca"] { return try vm.allocString(v) }; return .undefined }
        try addGetter("collation") { vm, d in if let v = d.parsed.uKeywords["co"] { return try vm.allocString(v) }; return .undefined }
        try addGetter("firstDayOfWeek") { vm, d in if let v = d.parsed.uKeywords["fw"] { return try vm.allocString(v) }; return .undefined }
        try addGetter("hourCycle") { vm, d in if let v = d.parsed.uKeywords["hc"] { return try vm.allocString(v) }; return .undefined }
        try addGetter("caseFirst") { vm, d in if let v = d.parsed.uKeywords["kf"] { return try vm.allocString(v) }; return .undefined }
        try addGetter("numberingSystem") { vm, d in if let v = d.parsed.uKeywords["nu"] { return try vm.allocString(v) }; return .undefined }
        try addGetter("numeric") { _, d in
            guard let v = d.parsed.uKeywords["kn"] else { return .bool(false) }
            return .bool(v != "false")
        }

        try defineBuiltin(tempRoot(at: protoIdx), name: "toString", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            return try vm.allocString(d.tag)
        }, name: "toString", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "maximize", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            let maxed = IntlTagEngine.maximize(d.parsed)
            return try vm.allocIntlObject(proto: vm.intlLocaleProto, backing: .locale(IntlLocaleData(tag: maxed.canonicalString(), parsed: maxed)))
        }, name: "maximize", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "minimize", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            let mined = IntlTagEngine.minimize(d.parsed)
            return try vm.allocIntlObject(proto: vm.intlLocaleProto, backing: .locale(IntlLocaleData(tag: mined.canonicalString(), parsed: mined)))
        }, name: "minimize", length: 0), attrs: .builtinMethod)

        // ES2025 Intl Locale Info methods
        try defineBuiltin(tempRoot(at: protoIdx), name: "getCalendars", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            if let ca = d.parsed.uKeywords["ca"], !ca.isEmpty {
                return try vm.allocStringArray([ca])
            }
            let reg = IntlTagEngine.maximize(d.parsed).region ?? "US"
            let cals: [String]
            switch reg {
            case "TH": cals = ["buddhist", "gregory"]
            case "JP": cals = ["gregory", "japanese"]
            case "TW": cals = ["gregory", "roc", "chinese"]
            case "CN", "HK", "MO": cals = ["gregory", "chinese"]
            case "SA": cals = ["islamic-umalqura", "gregory", "islamic-rgsa"]
            case "IR", "AF": cals = ["persian", "gregory"]
            case "IL": cals = ["gregory", "hebrew"]
            case "ET": cals = ["gregory", "ethiopic"]
            default: cals = ["gregory"]
            }
            return try vm.allocStringArray(cals)
        }, name: "getCalendars", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "getCollations", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            if let co = d.parsed.uKeywords["co"], !co.isEmpty {
                return try vm.allocStringArray([co])
            }
            let list: [String]
            switch d.parsed.language {
            case "zh": list = ["pinyin", "stroke", "zhuyin", "unihan"]
            case "de": list = ["phonebk", "eor"]
            case "es": list = ["trad", "eor"]
            default: list = ["eor"]
            }
            return try vm.allocStringArray(list)
        }, name: "getCollations", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "getHourCycles", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            if let hc = d.parsed.uKeywords["hc"], !hc.isEmpty {
                return try vm.allocStringArray([hc])
            }
            let sample = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: IntlTagEngine.foundationLocale(for: d.tag)) ?? "H"
            let hc = (sample.contains("h") || sample.contains("K")) ? "h12" : "h23"
            return try vm.allocStringArray([hc])
        }, name: "getHourCycles", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "getNumberingSystems", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            if let nu = d.parsed.uKeywords["nu"], !nu.isEmpty {
                return try vm.allocStringArray([nu])
            }
            let list: [String]
            switch d.parsed.language {
            case "ar": list = ["arab", "latn"]
            case "fa", "ur": list = ["arabext", "latn"]
            case "bn": list = ["beng", "latn"]
            case "hi", "mr", "ne": list = ["deva", "latn"]
            case "th": list = ["latn", "thai"]
            default: list = ["latn"]
            }
            return try vm.allocStringArray(list)
        }, name: "getNumberingSystems", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "getTimeZones", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            guard let region = d.parsed.region else { return .undefined }
            let regionMap: [String: [String]] = [
                "US": ["America/Adak", "America/Anchorage", "America/Chicago", "America/Denver", "America/Los_Angeles", "America/New_York", "America/Phoenix", "Pacific/Honolulu"],
                "GB": ["Europe/London"], "PL": ["Europe/Warsaw"], "DE": ["Europe/Berlin"],
                "FR": ["Europe/Paris"], "ES": ["Africa/Ceuta", "Atlantic/Canary", "Europe/Madrid"],
                "IT": ["Europe/Rome"], "NL": ["Europe/Amsterdam"], "JP": ["Asia/Tokyo"],
                "CN": ["Asia/Shanghai", "Asia/Urumqi"], "KR": ["Asia/Seoul"], "IN": ["Asia/Kolkata"],
                "AU": ["Australia/Adelaide", "Australia/Brisbane", "Australia/Darwin", "Australia/Hobart", "Australia/Melbourne", "Australia/Perth", "Australia/Sydney"],
                "CA": ["America/Edmonton", "America/Halifax", "America/St_Johns", "America/Toronto", "America/Vancouver", "America/Winnipeg"],
                "BR": ["America/Belem", "America/Manaus", "America/Sao_Paulo"],
                "RU": ["Asia/Kamchatka", "Asia/Novosibirsk", "Asia/Vladivostok", "Asia/Yekaterinburg", "Europe/Moscow"],
            ]
            if let zones = regionMap[region] {
                return try vm.allocStringArray(zones)
            }
            return try vm.allocStringArray(["UTC"])
        }, name: "getTimeZones", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "getTextInfo", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            let rtlLangs: Set<String> = ["ar", "arc", "dv", "fa", "ha", "he", "khw", "ks", "ku", "ps", "ur", "yi"]
            let rtlScripts: Set<String> = ["Arab", "Hebr", "Syrc", "Thaa", "Nkoo", "Adlm"]
            let isRTL = (d.parsed.script.map { rtlScripts.contains($0) }) ?? rtlLangs.contains(d.parsed.language)
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 2))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            try vm.intlSetDataString(oIdx, "direction", isRTL ? "rtl" : "ltr")
            return vm.tempRoot(at: oIdx)
        }, name: "getTextInfo", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "getWeekInfo", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireLocale(vm, thisVal)
            let loc = IntlTagEngine.foundationLocale(for: d.tag)
            var cal = Calendar(identifier: .gregorian)
            cal.locale = loc
            // Foundation: 1=Sun..7=Sat -> ECMA-402 ISO: 1=Mon..7=Sun
            var firstDay = cal.firstWeekday == 1 ? 7 : (cal.firstWeekday - 1)
            if let fw = d.parsed.uKeywords["fw"] {
                let fwNum: [String: Int] = ["mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6, "sun": 7]
                if let n = fwNum[fw] { firstDay = n }
            }
            let minDays = max(1, min(7, cal.minimumDaysInFirstWeek))
            let region = IntlTagEngine.maximize(d.parsed).region ?? "US"
            let weekendDays: [Int]
            switch region {
            case "IL", "AE", "SA", "EG", "IQ", "JO", "KW", "OM", "QA", "YE", "BH", "DZ", "LY", "SD", "SY":
                weekendDays = [5, 6]
            case "IR", "AF":
                weekendDays = [4, 5]
            default:
                weekendDays = [6, 7]
            }
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("firstDay"), value: .number(Double(firstDay)), attrs: [.writable, .enumerable, .configurable])
            let wArr = try vm.allocSVArray(capacity: weekendDays.count)
            let wIdx = vm.pushTempRoot(wArr)
            for wd in weekendDays {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: wIdx), element: .number(Double(wd)))
            }
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("weekend"), value: vm.tempRoot(at: wIdx), attrs: [.writable, .enumerable, .configurable])
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("minimalDays"), value: .number(Double(minDays)), attrs: [.writable, .enumerable, .configurable])
            return vm.tempRoot(at: oIdx)
        }, name: "getWeekInfo", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "Locale", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }

    // MARK: 2. Intl.NumberFormat

    private func installIntlNumberFormat(on intlIdx: Int, symToStringTag: String) throws {
        let proto = try allocObjectCell(inlineCap: 12, proto: objectProto, oldGen: true)
        self.intlNumberFormatProto = proto
        let protoIdx = pushTempRoot(.object(proto))
        defer { popTempRoots(to: protoIdx) }

        let tagStr = try allocString("Intl.NumberFormat", oldGen: true)
        try defineBuiltin(tempRoot(at: protoIdx), name: symToStringTag, value: tagStr, attrs: [.configurable])

        let makeNF: NativeFunction = { vm, _, args in
            let localesVal = args.count > 0 ? args[0] : .undefined
            let optionsVal = args.count > 1 ? args[1] : .undefined
            let data = try vm.createNumberFormatData(localesVal: localesVal, optionsVal: optionsVal)
            return try vm.allocIntlObject(proto: vm.intlNumberFormatProto, backing: .numberFormat(data))
        }
        let ctor = try registerNativeFunction(makeNF, name: "NumberFormat", length: 0, isConstructor: true, constructor: makeNF, prototype: proto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        try defineBuiltin(tempRoot(at: ctorIdx), name: "supportedLocalesOf", value: try registerNativeFunction({ vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let req = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.intlSupportedLocales(req, optionsVal: vm.tempRoot(at: optArgIdx))
        }, name: "supportedLocalesOf", length: 1), attrs: .builtinMethod)

        func requireNF(_ vm: JSVM, _ thisVal: JSValue) throws -> IntlNumberFormatData {
            if case .numberFormat(let d) = vm.getIntlBacking(thisVal) { return d }
            throw VMError.jsException("TypeError: Intl.NumberFormat method called on incompatible receiver")
        }

        let formatGetterImpl: NativeFunction = { vm, thisVal, _ in
            let data = try requireNF(vm, thisVal)
            let boundAtom = vm.internAtom(JSVM.intlBoundAtomName)
            let cached = vm.getProperty(thisVal, atomId: boundAtom)
            if !cached.isUndefined { return cached }
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: thisIdx) }
            let fn = try vm.registerNativeFunction({ vm, _, args in
                let str = try vm.formatJSNumberValue(data, args.first ?? .undefined)
                return try vm.allocString(str)
            }, name: "", length: 1)
            let fnIdx = vm.pushTempRoot(fn)
            try vm.defineOwnProperty(vm.tempRoot(at: thisIdx), atomId: boundAtom, value: vm.tempRoot(at: fnIdx), attrs: [])
            return vm.tempRoot(at: fnIdx)
        }
        let formatGetterFn = try registerNativeFunction(formatGetterImpl, name: "get format", length: 0)
        try defineAccessorValue(on: tempRoot(at: protoIdx), name: "format", getter: formatGetterImpl, setter: nil, getterValue: formatGetterFn, attrs: [.configurable])

        try defineBuiltin(tempRoot(at: protoIdx), name: "formatToParts", value: try registerNativeFunction({ vm, thisVal, args in
            let data = try requireNF(vm, thisVal)
            let parts = try vm.formatJSNumberValueToParts(data, args.first ?? .undefined)
            return try vm.allocPartsArray(parts)
        }, name: "formatToParts", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "formatRange", value: try registerNativeFunction({ vm, thisVal, args in
            let data = try requireNF(vm, thisVal)
            guard args.count >= 2 && !args[0].isUndefined && !args[1].isUndefined else {
                throw VMError.jsException("TypeError: start and end are required for formatRange")
            }
            let endIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: endIdx) }
            let a = try vm.formatJSNumberValue(data, args[0])
            let b = try vm.formatJSNumberValue(data, vm.tempRoot(at: endIdx))
            return try vm.allocString(a == b ? "~\(a)" : "\(a) \u{2013} \(b)")
        }, name: "formatRange", length: 2), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "formatRangeToParts", value: try registerNativeFunction({ vm, thisVal, args in
            let data = try requireNF(vm, thisVal)
            guard args.count >= 2 && !args[0].isUndefined && !args[1].isUndefined else {
                throw VMError.jsException("TypeError: start and end are required for formatRangeToParts")
            }
            let endIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: endIdx) }
            let p1 = try vm.formatJSNumberValueToParts(data, args[0])
            let p2 = try vm.formatJSNumberValueToParts(data, vm.tempRoot(at: endIdx))
            let arr = try vm.allocSVArray(capacity: p1.count + p2.count + 1)
            let arrIdx = vm.pushTempRoot(arr)
            let typeAtom = vm.internAtom("type")
            let valueAtom = vm.internAtom("value")
            let sourceAtom = vm.internAtom("source")
            func appendPart(_ t: String, _ v: String, _ src: String) throws {
                let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
                let oIdx = vm.pushTempRoot(obj)
                try vm.intlSetDataString(oIdx, atomId: typeAtom, t)
                try vm.intlSetDataString(oIdx, atomId: valueAtom, v)
                try vm.intlSetDataString(oIdx, atomId: sourceAtom, src)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: oIdx))
                vm.popTempRoots(to: oIdx)
            }
            for p in p1 { try appendPart(p.type, p.value, "startRange") }
            try appendPart("literal", " \u{2013} ", "shared")
            for p in p2 { try appendPart(p.type, p.value, "endRange") }
            return vm.tempRoot(at: arrIdx)
        }, name: "formatRangeToParts", length: 2), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "resolvedOptions", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireNF(vm, thisVal)
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            func setStr(_ k: String, _ v: String) throws {
                try vm.intlSetDataString(oIdx, k, v)
            }
            try setStr("locale", d.locale)
            try setStr("numberingSystem", d.numberingSystem)
            try setStr("style", d.style)
            if let c = d.currency { try setStr("currency", c) }
            if let cd = d.currencyDisplay { try setStr("currencyDisplay", cd) }
            if let cs = d.currencySign { try setStr("currencySign", cs) }
            if let u = d.unit { try setStr("unit", u) }
            if let ud = d.unitDisplay { try setStr("unitDisplay", ud) }
            try vm.intlSetDataValue(oIdx, "minimumIntegerDigits", .number(Double(d.minimumIntegerDigits)))
            if let mf = d.minimumFractionDigits {
                try vm.intlSetDataValue(oIdx, "minimumFractionDigits", .number(Double(mf)))
            }
            if let xf = d.maximumFractionDigits {
                try vm.intlSetDataValue(oIdx, "maximumFractionDigits", .number(Double(xf)))
            }
            if let ms = d.minimumSignificantDigits {
                try vm.intlSetDataValue(oIdx, "minimumSignificantDigits", .number(Double(ms)))
            }
            if let xs = d.maximumSignificantDigits {
                try vm.intlSetDataValue(oIdx, "maximumSignificantDigits", .number(Double(xs)))
            }
            if d.useGrouping == "false" {
                try vm.intlSetDataValue(oIdx, "useGrouping", .bool(false))
            } else {
                try setStr("useGrouping", d.useGrouping)
            }
            try setStr("notation", d.notation)
            if let cd = d.compactDisplay { try setStr("compactDisplay", cd) }
            try setStr("signDisplay", d.signDisplay)
            try setStr("roundingMode", d.roundingMode)
            try vm.intlSetDataValue(oIdx, "roundingIncrement", .number(Double(d.roundingIncrement)))
            try setStr("roundingPriority", d.roundingPriority)
            try setStr("trailingZeroDisplay", d.trailingZeroDisplay)
            return vm.tempRoot(at: oIdx)
        }, name: "resolvedOptions", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "NumberFormat", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }

    // MARK: 3. Intl.DateTimeFormat

    private func installIntlDateTimeFormat(on intlIdx: Int, symToStringTag: String) throws {
        let proto = try allocObjectCell(inlineCap: 12, proto: objectProto, oldGen: true)
        self.intlDateTimeFormatProto = proto
        let protoIdx = pushTempRoot(.object(proto))
        defer { popTempRoots(to: protoIdx) }

        let tagStr = try allocString("Intl.DateTimeFormat", oldGen: true)
        try defineBuiltin(tempRoot(at: protoIdx), name: symToStringTag, value: tagStr, attrs: [.configurable])

        let makeDTF: NativeFunction = { vm, _, args in
            let localesVal = args.count > 0 ? args[0] : .undefined
            let optionsVal = args.count > 1 ? args[1] : .undefined
            let data = try vm.createDateTimeFormatData(localesVal: localesVal, optionsVal: optionsVal)
            return try vm.allocIntlObject(proto: vm.intlDateTimeFormatProto, backing: .dateTimeFormat(data))
        }
        let ctor = try registerNativeFunction(makeDTF, name: "DateTimeFormat", length: 0, isConstructor: true, constructor: makeDTF, prototype: proto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        try defineBuiltin(tempRoot(at: ctorIdx), name: "supportedLocalesOf", value: try registerNativeFunction({ vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let req = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.intlSupportedLocales(req, optionsVal: vm.tempRoot(at: optArgIdx))
        }, name: "supportedLocalesOf", length: 1), attrs: .builtinMethod)

        func requireDTF(_ vm: JSVM, _ thisVal: JSValue) throws -> IntlDateTimeFormatData {
            if case .dateTimeFormat(let d) = vm.getIntlBacking(thisVal) { return d }
            throw VMError.jsException("TypeError: Intl.DateTimeFormat method called on incompatible receiver")
        }

        func extractDateMs(_ vm: JSVM, _ arg: JSValue) throws -> Double {
            if arg.isUndefined {
                return floor(Date().timeIntervalSince1970 * 1000.0)
            }
            return try vm.toNumberThrowing(arg)
        }

        let formatGetterImpl: NativeFunction = { vm, thisVal, _ in
            let data = try requireDTF(vm, thisVal)
            let boundAtom = vm.internAtom(JSVM.intlBoundAtomName)
            let cached = vm.getProperty(thisVal, atomId: boundAtom)
            if !cached.isUndefined { return cached }
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: thisIdx) }
            let fn = try vm.registerNativeFunction({ vm, _, args in
                let ms = try extractDateMs(vm, args.first ?? .undefined)
                let str = try IntlFormatterEngine.formatDateTime(data, ms: ms, cache: vm.intlCache)
                return try vm.allocString(str)
            }, name: "", length: 1)
            let fnIdx = vm.pushTempRoot(fn)
            try vm.defineOwnProperty(vm.tempRoot(at: thisIdx), atomId: boundAtom, value: vm.tempRoot(at: fnIdx), attrs: [])
            return vm.tempRoot(at: fnIdx)
        }
        let formatGetterFn = try registerNativeFunction(formatGetterImpl, name: "get format", length: 0)
        try defineAccessorValue(on: tempRoot(at: protoIdx), name: "format", getter: formatGetterImpl, setter: nil, getterValue: formatGetterFn, attrs: [.configurable])

        try defineBuiltin(tempRoot(at: protoIdx), name: "formatToParts", value: try registerNativeFunction({ vm, thisVal, args in
            let data = try requireDTF(vm, thisVal)
            let ms = try extractDateMs(vm, args.first ?? .undefined)
            let parts = try IntlFormatterEngine.formatDateTimeParts(data, ms: ms, cache: vm.intlCache)
            return try vm.allocPartsArray(parts)
        }, name: "formatToParts", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "formatRange", value: try registerNativeFunction({ vm, thisVal, args in
            let data = try requireDTF(vm, thisVal)
            guard args.count >= 2 && !args[0].isUndefined && !args[1].isUndefined else {
                throw VMError.jsException("TypeError: startDate and endDate are required for formatRange")
            }
            let endIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: endIdx) }
            let ms1 = try vm.toNumberThrowing(args[0])
            let ms2 = try vm.toNumberThrowing(vm.tempRoot(at: endIdx))
            let a = try IntlFormatterEngine.formatDateTime(data, ms: ms1, cache: vm.intlCache)
            let b = try IntlFormatterEngine.formatDateTime(data, ms: ms2, cache: vm.intlCache)
            return try vm.allocString(a == b ? a : "\(a) \u{2013} \(b)")
        }, name: "formatRange", length: 2), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "formatRangeToParts", value: try registerNativeFunction({ vm, thisVal, args in
            let data = try requireDTF(vm, thisVal)
            guard args.count >= 2 && !args[0].isUndefined && !args[1].isUndefined else {
                throw VMError.jsException("TypeError: startDate and endDate are required for formatRangeToParts")
            }
            let endIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: endIdx) }
            let ms1 = try vm.toNumberThrowing(args[0])
            let ms2 = try vm.toNumberThrowing(vm.tempRoot(at: endIdx))
            let p1 = try IntlFormatterEngine.formatDateTimeParts(data, ms: ms1, cache: vm.intlCache)
            let p2 = try IntlFormatterEngine.formatDateTimeParts(data, ms: ms2, cache: vm.intlCache)
            if p1.map(\.value) == p2.map(\.value) {
                return try vm.allocPartsArray(p1, source: "shared")
            }
            let arr = try vm.allocSVArray(capacity: p1.count + p2.count + 1)
            let arrIdx = vm.pushTempRoot(arr)
            let typeAtom = vm.internAtom("type")
            let valueAtom = vm.internAtom("value")
            let sourceAtom = vm.internAtom("source")
            func appendPart(_ t: String, _ v: String, _ src: String) throws {
                let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
                let oIdx = vm.pushTempRoot(obj)
                try vm.intlSetDataString(oIdx, atomId: typeAtom, t)
                try vm.intlSetDataString(oIdx, atomId: valueAtom, v)
                try vm.intlSetDataString(oIdx, atomId: sourceAtom, src)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: oIdx))
                vm.popTempRoots(to: oIdx)
            }
            for p in p1 { try appendPart(p.type, p.value, "startRange") }
            try appendPart("literal", " \u{2013} ", "shared")
            for p in p2 { try appendPart(p.type, p.value, "endRange") }
            return vm.tempRoot(at: arrIdx)
        }, name: "formatRangeToParts", length: 2), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "resolvedOptions", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireDTF(vm, thisVal)
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            func setStr(_ k: String, _ v: String) throws {
                try vm.intlSetDataString(oIdx, k, v)
            }
            try setStr("locale", d.locale)
            try setStr("calendar", d.calendar)
            try setStr("numberingSystem", d.numberingSystem)
            try setStr("timeZone", d.timeZone)
            if let hc = d.hourCycle { try setStr("hourCycle", hc) }
            if let h12 = d.hour12 {
                try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("hour12"), value: .bool(h12), attrs: [.writable, .enumerable, .configurable])
            }
            if let v = d.weekday { try setStr("weekday", v) }
            if let v = d.era { try setStr("era", v) }
            if let v = d.year { try setStr("year", v) }
            if let v = d.month { try setStr("month", v) }
            if let v = d.day { try setStr("day", v) }
            if let v = d.dayPeriod { try setStr("dayPeriod", v) }
            if let v = d.hour { try setStr("hour", v) }
            if let v = d.minute { try setStr("minute", v) }
            if let v = d.second { try setStr("second", v) }
            if let fsd = d.fractionalSecondDigits {
                try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("fractionalSecondDigits"), value: .number(Double(fsd)), attrs: [.writable, .enumerable, .configurable])
            }
            if let v = d.timeZoneName { try setStr("timeZoneName", v) }
            if let v = d.dateStyle { try setStr("dateStyle", v) }
            if let v = d.timeStyle { try setStr("timeStyle", v) }
            return vm.tempRoot(at: oIdx)
        }, name: "resolvedOptions", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "DateTimeFormat", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }

    // MARK: 4. Intl.Collator

    private func installIntlCollator(on intlIdx: Int, symToStringTag: String) throws {
        let proto = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        self.intlCollatorProto = proto
        let protoIdx = pushTempRoot(.object(proto))
        defer { popTempRoots(to: protoIdx) }

        let tagStr = try allocString("Intl.Collator", oldGen: true)
        try defineBuiltin(tempRoot(at: protoIdx), name: symToStringTag, value: tagStr, attrs: [.configurable])

        let makeCol: NativeFunction = { vm, _, args in
            let localesVal = args.count > 0 ? args[0] : .undefined
            let optionsVal = args.count > 1 ? args[1] : .undefined
            let data = try vm.createCollatorData(localesVal: localesVal, optionsVal: optionsVal)
            return try vm.allocIntlObject(proto: vm.intlCollatorProto, backing: .collator(data))
        }
        let ctor = try registerNativeFunction(makeCol, name: "Collator", length: 0, isConstructor: true, constructor: makeCol, prototype: proto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        try defineBuiltin(tempRoot(at: ctorIdx), name: "supportedLocalesOf", value: try registerNativeFunction({ vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let req = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.intlSupportedLocales(req, optionsVal: vm.tempRoot(at: optArgIdx))
        }, name: "supportedLocalesOf", length: 1), attrs: .builtinMethod)

        func requireCol(_ vm: JSVM, _ thisVal: JSValue) throws -> IntlCollatorData {
            if case .collator(let d) = vm.getIntlBacking(thisVal) { return d }
            throw VMError.jsException("TypeError: Intl.Collator method called on incompatible receiver")
        }

        let compareGetterImpl: NativeFunction = { vm, thisVal, _ in
            let data = try requireCol(vm, thisVal)
            let boundAtom = vm.internAtom(JSVM.intlBoundAtomName)
            let cached = vm.getProperty(thisVal, atomId: boundAtom)
            if !cached.isUndefined { return cached }
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: thisIdx) }
            let fn = try vm.registerNativeFunction({ vm, _, args in
                let mark = vm.tempRoots.count
                let aIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
                let bIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
                defer { vm.popTempRoots(to: mark) }
                let a = vm.pushTempRoot(try vm.toJSStringValue(aIdx >= 0 ? vm.tempRoot(at: aIdx) : .undefined))
                let b = vm.pushTempRoot(try vm.toJSStringValue(bIdx >= 0 ? vm.tempRoot(at: bIdx) : .undefined))
                return .number(vm.intlCompareStrings(data, aIdx: a, bIdx: b))
            }, name: "", length: 2)
            let fnIdx = vm.pushTempRoot(fn)
            try vm.defineOwnProperty(vm.tempRoot(at: thisIdx), atomId: boundAtom, value: vm.tempRoot(at: fnIdx), attrs: [])
            return vm.tempRoot(at: fnIdx)
        }
        let compareGetterFn = try registerNativeFunction(compareGetterImpl, name: "get compare", length: 0)
        try defineAccessorValue(on: tempRoot(at: protoIdx), name: "compare", getter: compareGetterImpl, setter: nil, getterValue: compareGetterFn, attrs: [.configurable])

        try defineBuiltin(tempRoot(at: protoIdx), name: "resolvedOptions", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requireCol(vm, thisVal)
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            func setStr(_ k: String, _ v: String) throws {
                try vm.intlSetDataString(oIdx, k, v)
            }
            try setStr("locale", d.locale)
            try setStr("usage", d.usage)
            try setStr("sensitivity", d.sensitivity)
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("ignorePunctuation"), value: .bool(d.ignorePunctuation), attrs: [.writable, .enumerable, .configurable])
            try setStr("collation", d.collation)
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("numeric"), value: .bool(d.numeric), attrs: [.writable, .enumerable, .configurable])
            try setStr("caseFirst", d.caseFirst)
            return vm.tempRoot(at: oIdx)
        }, name: "resolvedOptions", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "Collator", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }

    // MARK: 5. Intl.PluralRules

    private func installIntlPluralRules(on intlIdx: Int, symToStringTag: String) throws {
        let proto = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        self.intlPluralRulesProto = proto
        let protoIdx = pushTempRoot(.object(proto))
        defer { popTempRoots(to: protoIdx) }

        let tagStr = try allocString("Intl.PluralRules", oldGen: true)
        try defineBuiltin(tempRoot(at: protoIdx), name: symToStringTag, value: tagStr, attrs: [.configurable])

        let ctor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Intl.PluralRules requires 'new'")
        }, name: "PluralRules", length: 0, isConstructor: true, constructor: { vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let requested = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            let optObj = try vm.intlGetOptionsObject(vm.tempRoot(at: optArgIdx))
            let optIdx = vm.pushTempRoot(optObj)

            _ = try vm.intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")
            let type = try vm.intlGetOptionString(optIdx, property: "type", values: ["cardinal", "ordinal"], fallback: "cardinal")!
            let minInt = try vm.intlGetNumberOption(optIdx, property: "minimumIntegerDigits", minimum: 1, maximum: 21, fallback: 1)!
            let rawMinFrac = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("minimumFractionDigits"))
            let rawMaxFrac = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("maximumFractionDigits"))
            let rawMinSig = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("minimumSignificantDigits"))
            let rawMaxSig = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("maximumSignificantDigits"))

            let hasFrac = !rawMinFrac.isUndefined || !rawMaxFrac.isUndefined
            let hasSig = !rawMinSig.isUndefined || !rawMaxSig.isUndefined

            var minSig: Int? = nil
            var maxSig: Int? = nil
            var minFrac: Int? = nil
            var maxFrac: Int? = nil
            if hasSig {
                let ms = try vm.intlGetNumberOption(optIdx, property: "minimumSignificantDigits", minimum: 1, maximum: 21, fallback: 1)!
                let xs = try vm.intlGetNumberOption(optIdx, property: "maximumSignificantDigits", minimum: ms, maximum: 21, fallback: 21)!
                minSig = ms; maxSig = xs
            }
            if hasFrac || !hasSig {
                let mf = try vm.intlGetNumberOption(optIdx, property: "minimumFractionDigits", minimum: 0, maximum: 100, fallback: 0)!
                let xf = try vm.intlGetNumberOption(optIdx, property: "maximumFractionDigits", minimum: mf, maximum: 100, fallback: max(mf, 3))!
                minFrac = mf; maxFrac = xf
            }

            let roundingMode = try vm.intlGetOptionString(
                optIdx, property: "roundingMode",
                values: ["ceil", "floor", "expand", "trunc", "halfCeil", "halfFloor", "halfExpand", "halfTrunc", "halfEven"],
                fallback: "halfExpand"
            )!
            let roundingIncrement = try vm.intlGetNumberOption(optIdx, property: "roundingIncrement", minimum: 1, maximum: 5000, fallback: 1)!
            let roundingPriority = try vm.intlGetOptionString(optIdx, property: "roundingPriority", values: ["auto", "morePrecision", "lessPrecision"], fallback: "auto")!
            let trailingZeroDisplay = try vm.intlGetOptionString(optIdx, property: "trailingZeroDisplay", values: ["auto", "stripIfInteger"], fallback: "auto")!

            let resolved = vm.intlCache.resolveLocale(requested: requested, relevantKeys: [], optOverrides: [:])
            let data = IntlPluralRulesData(
                locale: resolved.locale,
                type: type,
                minimumIntegerDigits: minInt,
                minimumFractionDigits: minFrac,
                maximumFractionDigits: maxFrac,
                minimumSignificantDigits: minSig,
                maximumSignificantDigits: maxSig,
                roundingMode: roundingMode,
                roundingIncrement: roundingIncrement,
                roundingPriority: roundingPriority,
                trailingZeroDisplay: trailingZeroDisplay
            )
            return try vm.allocIntlObject(proto: vm.intlPluralRulesProto, backing: .pluralRules(data))
        }, prototype: proto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        try defineBuiltin(tempRoot(at: ctorIdx), name: "supportedLocalesOf", value: try registerNativeFunction({ vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let req = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.intlSupportedLocales(req, optionsVal: vm.tempRoot(at: optArgIdx))
        }, name: "supportedLocalesOf", length: 1), attrs: .builtinMethod)

        func requirePR(_ vm: JSVM, _ thisVal: JSValue) throws -> IntlPluralRulesData {
            if case .pluralRules(let d) = vm.getIntlBacking(thisVal) { return d }
            throw VMError.jsException("TypeError: Intl.PluralRules method called on incompatible receiver")
        }

        try defineBuiltin(tempRoot(at: protoIdx), name: "select", value: try registerNativeFunction({ vm, thisVal, args in
            let d = try requirePR(vm, thisVal)
            let n = try vm.toNumberThrowing(args.first ?? .undefined)
            return try vm.allocString(IntlFormatterEngine.selectPlural(d, value: n))
        }, name: "select", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "selectRange", value: try registerNativeFunction({ vm, thisVal, args in
            let d = try requirePR(vm, thisVal)
            guard args.count >= 2 && !args[0].isUndefined && !args[1].isUndefined else {
                throw VMError.jsException("TypeError: start and end are required for selectRange")
            }
            let x = try vm.toNumberThrowing(args[0])
            let y = try vm.toNumberThrowing(args[1])
            guard !x.isNaN && !y.isNaN else {
                throw VMError.jsException("RangeError: NaN is not valid for selectRange")
            }
            return try vm.allocString(IntlFormatterEngine.selectPlural(d, value: y))
        }, name: "selectRange", length: 2), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "resolvedOptions", value: try registerNativeFunction({ vm, thisVal, _ in
            let d = try requirePR(vm, thisVal)
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 12))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            try vm.intlSetDataString(oIdx, "locale", d.locale)
            try vm.intlSetDataString(oIdx, "type", d.type)
            try vm.intlSetDataValue(oIdx, "minimumIntegerDigits", .number(Double(d.minimumIntegerDigits)))
            if let mf = d.minimumFractionDigits {
                try vm.intlSetDataValue(oIdx, "minimumFractionDigits", .number(Double(mf)))
            }
            if let xf = d.maximumFractionDigits {
                try vm.intlSetDataValue(oIdx, "maximumFractionDigits", .number(Double(xf)))
            }
            if let ms = d.minimumSignificantDigits {
                try vm.intlSetDataValue(oIdx, "minimumSignificantDigits", .number(Double(ms)))
            }
            if let xs = d.maximumSignificantDigits {
                try vm.intlSetDataValue(oIdx, "maximumSignificantDigits", .number(Double(xs)))
            }
            let cats = try vm.allocStringArray(IntlFormatterEngine.pluralCategories(locale: d.locale, type: d.type))
            try vm.intlSetDataValue(oIdx, "pluralCategories", cats)
            try vm.intlSetDataValue(oIdx, "roundingIncrement", .number(Double(d.roundingIncrement)))
            try vm.intlSetDataString(oIdx, "roundingMode", d.roundingMode)
            try vm.intlSetDataString(oIdx, "roundingPriority", d.roundingPriority)
            try vm.intlSetDataString(oIdx, "trailingZeroDisplay", d.trailingZeroDisplay)
            return vm.tempRoot(at: oIdx)
        }, name: "resolvedOptions", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "PluralRules", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }

    // MARK: 6. Intl.Segmenter

    private func installIntlSegmenter(on intlIdx: Int, symToStringTag: String, symIterator: String) throws {
        let segProto = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        self.intlSegmenterProto = segProto
        let segProtoIdx = pushTempRoot(.object(segProto))

        let segmentsProto = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        self.intlSegmentsProto = segmentsProto
        let segmentsProtoIdx = pushTempRoot(.object(segmentsProto))

        let iterProto = try allocObjectCell(inlineCap: 4, proto: iteratorProto, oldGen: true)
        self.intlSegmentIterProto = iterProto
        let iterProtoIdx = pushTempRoot(.object(iterProto))
        defer { popTempRoots(to: segProtoIdx) }

        try defineBuiltin(tempRoot(at: segProtoIdx), name: symToStringTag, value: try allocString("Intl.Segmenter", oldGen: true), attrs: [.configurable])
        try defineBuiltin(tempRoot(at: iterProtoIdx), name: symToStringTag, value: try allocString("Segmenter String Iterator", oldGen: true), attrs: [.configurable])

        func buildSegmentDataObject(_ vm: JSVM, entry: IntlSegmentEntry, input: String) throws -> JSValue {
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            try vm.intlSetDataString(oIdx, "segment", entry.segment)
            try vm.intlSetDataValue(oIdx, "index", .number(Double(entry.index)))
            try vm.intlSetDataString(oIdx, "input", input)
            if let wl = entry.isWordLike {
                try vm.intlSetDataValue(oIdx, "isWordLike", .bool(wl))
            }
            return vm.tempRoot(at: oIdx)
        }

        // %SegmentIteratorPrototype%.next()
        try defineBuiltin(tempRoot(at: iterProtoIdx), name: "next", value: try registerNativeFunction({ vm, thisVal, _ in
            guard case .segmentIterator(let it) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: SegmentIterator.prototype.next called on incompatible receiver")
            }
            if it.cursor >= it.entries.count {
                return try vm.makeIterResult(value: .undefined, done: true)
            }
            let entry = it.entries[it.cursor]
            it.cursor += 1
            let segData = try buildSegmentDataObject(vm, entry: entry, input: it.input)
            let sIdx = vm.pushTempRoot(segData)
            defer { vm.popTempRoots(to: sIdx) }
            return try vm.makeIterResult(value: vm.tempRoot(at: sIdx), done: false)
        }, name: "next", length: 0), attrs: .builtinMethod)

        // %SegmentsPrototype%.containing(index)
        try defineBuiltin(tempRoot(at: segmentsProtoIdx), name: "containing", value: try registerNativeFunction({ vm, thisVal, args in
            guard case .segments(let segs) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Segments.prototype.containing called on incompatible receiver")
            }
            let rawNum = args.isEmpty ? 0.0 : try vm.toNumberThrowing(args[0])
            let index = rawNum.isNaN ? 0.0 : trunc(rawNum)
            // Compare as Double: a large number does not fit in Int.
            guard index >= 0 && index < Double(segs.input.utf16.count) else { return .undefined }
            let n = Int(index)
            for e in segs.entries {
                if n >= e.index && n < e.index + e.utf16Length {
                    return try buildSegmentDataObject(vm, entry: e, input: segs.input)
                }
            }
            return .undefined
        }, name: "containing", length: 1), attrs: .builtinMethod)

        // %SegmentsPrototype%[Symbol.iterator]()
        try defineBuiltin(tempRoot(at: segmentsProtoIdx), name: symIterator, value: try registerNativeFunction({ vm, thisVal, _ in
            guard case .segments(let segs) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Segments.prototype[Symbol.iterator] called on incompatible receiver")
            }
            let it = IntlSegmentIteratorData(input: segs.input, entries: segs.entries, granularity: segs.granularity)
            return try vm.allocIntlObject(proto: vm.intlSegmentIterProto, backing: .segmentIterator(it))
        }, name: "[Symbol.iterator]", length: 0), attrs: .builtinMethod)

        let ctor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Intl.Segmenter requires 'new'")
        }, name: "Segmenter", length: 0, isConstructor: true, constructor: { vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let requested = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            let optObj = try vm.intlGetOptionsObject(vm.tempRoot(at: optArgIdx))
            let optIdx = vm.pushTempRoot(optObj)
            _ = try vm.intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")
            let gran = try vm.intlGetOptionString(optIdx, property: "granularity", values: ["grapheme", "word", "sentence"], fallback: "grapheme")!
            let resolved = vm.intlCache.resolveLocale(requested: requested, relevantKeys: [], optOverrides: [:])
            return try vm.allocIntlObject(proto: vm.intlSegmenterProto, backing: .segmenter(IntlSegmenterData(locale: resolved.locale, granularity: gran)))
        }, prototype: segProto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: segProtoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        try defineBuiltin(tempRoot(at: ctorIdx), name: "supportedLocalesOf", value: try registerNativeFunction({ vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let req = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.intlSupportedLocales(req, optionsVal: vm.tempRoot(at: optArgIdx))
        }, name: "supportedLocalesOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: segProtoIdx), name: "segment", value: try registerNativeFunction({ vm, thisVal, args in
            guard case .segmenter(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.Segmenter.prototype.segment called on incompatible receiver")
            }
            let input = try vm.toJSString(args.first ?? .undefined)
            let entries = IntlFormatterEngine.computeSegments(d, input: input)
            let segs = IntlSegmentsData(locale: d.locale, granularity: d.granularity, input: input, entries: entries)
            return try vm.allocIntlObject(proto: vm.intlSegmentsProto, backing: .segments(segs))
        }, name: "segment", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: segProtoIdx), name: "resolvedOptions", value: try registerNativeFunction({ vm, thisVal, _ in
            guard case .segmenter(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.Segmenter.prototype.resolvedOptions called on incompatible receiver")
            }
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            try vm.intlSetDataString(oIdx, "locale", d.locale)
            try vm.intlSetDataString(oIdx, "granularity", d.granularity)
            return vm.tempRoot(at: oIdx)
        }, name: "resolvedOptions", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "Segmenter", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }

    // MARK: 7. Intl.ListFormat

    private func installIntlListFormat(on intlIdx: Int, symToStringTag: String) throws {
        let proto = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        self.intlListFormatProto = proto
        let protoIdx = pushTempRoot(.object(proto))
        defer { popTempRoots(to: protoIdx) }

        try defineBuiltin(tempRoot(at: protoIdx), name: symToStringTag, value: try allocString("Intl.ListFormat", oldGen: true), attrs: [.configurable])

        let ctor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Intl.ListFormat requires 'new'")
        }, name: "ListFormat", length: 0, isConstructor: true, constructor: { vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let requested = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            let optObj = try vm.intlGetOptionsObject(vm.tempRoot(at: optArgIdx))
            let optIdx = vm.pushTempRoot(optObj)
            _ = try vm.intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")
            let type = try vm.intlGetOptionString(optIdx, property: "type", values: ["conjunction", "disjunction", "unit"], fallback: "conjunction")!
            let style = try vm.intlGetOptionString(optIdx, property: "style", values: ["long", "short", "narrow"], fallback: "long")!
            let resolved = vm.intlCache.resolveLocale(requested: requested, relevantKeys: [], optOverrides: [:])
            return try vm.allocIntlObject(proto: vm.intlListFormatProto, backing: .listFormat(IntlListFormatData(locale: resolved.locale, type: type, style: style)))
        }, prototype: proto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        try defineBuiltin(tempRoot(at: ctorIdx), name: "supportedLocalesOf", value: try registerNativeFunction({ vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let req = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.intlSupportedLocales(req, optionsVal: vm.tempRoot(at: optArgIdx))
        }, name: "supportedLocalesOf", length: 1), attrs: .builtinMethod)

        func collectStringList(_ vm: JSVM, _ listVal: JSValue) throws -> [String] {
            if listVal.isUndefined { return [] }
            let iterSym = vm.internAtom("\(JSVM.symPrefix)iterator")
            let mark = vm.pushTempRoot(listVal)
            defer { vm.popTempRoots(to: mark) }
            let iterFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: iterSym)
            guard vm.isCallable(iterFn) else {
                throw VMError.jsException("TypeError: Iterable expected for Intl.ListFormat")
            }
            let iterObj = try vm.call(iterFn, thisVal: vm.tempRoot(at: mark), args: [])
            let iterIdx = vm.pushTempRoot(iterObj)
            let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: iterIdx), atomId: vm.internAtom("next"))
            let nextIdx = vm.pushTempRoot(nextFn)
            let doneAtom = vm.internAtom("done")
            let valueAtom = vm.internAtom("value")
            var items: [String] = []
            while true {
                let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: iterIdx), args: [])
                let stepIdx = vm.pushTempRoot(step)
                let done = try vm.getPropertyThrowing(vm.tempRoot(at: stepIdx), atomId: doneAtom)
                if vm.isTruthy(done) {
                    vm.popTempRoots(to: stepIdx)
                    break
                }
                let val = try vm.getPropertyThrowing(vm.tempRoot(at: stepIdx), atomId: valueAtom)
                vm.popTempRoots(to: stepIdx)
                guard val.isString && !vm.isSymbolValue(val) else {
                    throw VMError.jsException("TypeError: Iterable yielded non-string value in Intl.ListFormat")
                }
                items.append(vm.readString(val) ?? "")
            }
            return items
        }

        try defineBuiltin(tempRoot(at: protoIdx), name: "format", value: try registerNativeFunction({ vm, thisVal, args in
            guard case .listFormat(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.ListFormat.prototype.format called on incompatible receiver")
            }
            let items = try collectStringList(vm, args.first ?? .undefined)
            let parts = IntlFormatterEngine.formatListParts(d, items: items)
            return try vm.allocString(parts.map(\.value).joined())
        }, name: "format", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "formatToParts", value: try registerNativeFunction({ vm, thisVal, args in
            guard case .listFormat(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.ListFormat.prototype.formatToParts called on incompatible receiver")
            }
            let items = try collectStringList(vm, args.first ?? .undefined)
            let parts = IntlFormatterEngine.formatListParts(d, items: items)
            return try vm.allocPartsArray(parts)
        }, name: "formatToParts", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "resolvedOptions", value: try registerNativeFunction({ vm, thisVal, _ in
            guard case .listFormat(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.ListFormat.prototype.resolvedOptions called on incompatible receiver")
            }
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            try vm.intlSetDataString(oIdx, "locale", d.locale)
            try vm.intlSetDataString(oIdx, "type", d.type)
            try vm.intlSetDataString(oIdx, "style", d.style)
            return vm.tempRoot(at: oIdx)
        }, name: "resolvedOptions", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "ListFormat", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }

    // MARK: 8. Intl.RelativeTimeFormat

    private func installIntlRelativeTimeFormat(on intlIdx: Int, symToStringTag: String) throws {
        let proto = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        self.intlRelativeTimeFormatProto = proto
        let protoIdx = pushTempRoot(.object(proto))
        defer { popTempRoots(to: protoIdx) }

        try defineBuiltin(tempRoot(at: protoIdx), name: symToStringTag, value: try allocString("Intl.RelativeTimeFormat", oldGen: true), attrs: [.configurable])

        let ctor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Intl.RelativeTimeFormat requires 'new'")
        }, name: "RelativeTimeFormat", length: 0, isConstructor: true, constructor: { vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let requested = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            let optObj = try vm.intlGetOptionsObject(vm.tempRoot(at: optArgIdx))
            let optIdx = vm.pushTempRoot(optObj)
            _ = try vm.intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")
            let optNu = try vm.intlGetOptionString(optIdx, property: "numberingSystem")
            let style = try vm.intlGetOptionString(optIdx, property: "style", values: ["long", "short", "narrow"], fallback: "long")!
            let numeric = try vm.intlGetOptionString(optIdx, property: "numeric", values: ["always", "auto"], fallback: "always")!
            let resolved = vm.intlCache.resolveLocale(
                requested: requested,
                relevantKeys: ["nu"],
                optOverrides: ["nu": optNu.flatMap { IntlTagEngine.supportedNumberingSystemsSorted.contains($0) ? $0 : nil }]
            )
            let data = IntlRelativeTimeFormatData(
                locale: resolved.locale,
                numberingSystem: resolved.extensions["nu"] ?? "latn",
                style: style,
                numeric: numeric
            )
            return try vm.allocIntlObject(proto: vm.intlRelativeTimeFormatProto, backing: .relativeTimeFormat(data))
        }, prototype: proto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        try defineBuiltin(tempRoot(at: ctorIdx), name: "supportedLocalesOf", value: try registerNativeFunction({ vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let req = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.intlSupportedLocales(req, optionsVal: vm.tempRoot(at: optArgIdx))
        }, name: "supportedLocalesOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "format", value: try registerNativeFunction({ vm, thisVal, args in
            guard case .relativeTimeFormat(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.RelativeTimeFormat.prototype.format called on incompatible receiver")
            }
            let unitArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: unitArgIdx) }
            let val = try vm.toNumberThrowing(args.first ?? .undefined)
            let unit = try vm.toJSString(vm.tempRoot(at: unitArgIdx))
            let formatted = try IntlFormatterEngine.formatRelativeTime(d, value: val, unit: unit, cache: vm.intlCache)
            return try vm.allocString(formatted)
        }, name: "format", length: 2), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "formatToParts", value: try registerNativeFunction({ vm, thisVal, args in
            guard case .relativeTimeFormat(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.RelativeTimeFormat.prototype.formatToParts called on incompatible receiver")
            }
            let unitArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: unitArgIdx) }
            let val = try vm.toNumberThrowing(args.first ?? .undefined)
            let unit = try vm.toJSString(vm.tempRoot(at: unitArgIdx))
            let formatted = try IntlFormatterEngine.formatRelativeTime(d, value: val, unit: unit, cache: vm.intlCache)
            let canonUnit = try IntlFormatterEngine.canonicalRelativeUnit(unit)
            // Split the number and the literals around it. A number has digits and group separators.
            var parts: [(type: String, value: String, unit: String?)] = []
            if let range = IntlFormatterEngine.numberRange(in: formatted, numberingSystem: d.numberingSystem) {
                let prefix = String(formatted[..<range.lowerBound])
                let suffix = String(formatted[range.upperBound...])
                if !prefix.isEmpty { parts.append(("literal", prefix, nil)) }
                for ch in formatted[range] {
                    let type = IntlFormatterEngine.isDigit(ch, numberingSystem: d.numberingSystem) ? "integer" : "group"
                    if parts.last?.type == type {
                        parts[parts.count - 1].value.append(ch)
                    } else {
                        parts.append((type, String(ch), canonUnit))
                    }
                }
                if !suffix.isEmpty { parts.append(("literal", suffix, nil)) }
            } else {
                parts.append(("literal", formatted, nil))
            }
            let arr = try vm.allocSVArray(capacity: parts.count)
            let arrIdx = vm.pushTempRoot(arr)
            let typeAtom = vm.internAtom("type")
            let valueAtom = vm.internAtom("value")
            let unitAtom = vm.internAtom("unit")
            for p in parts {
                let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
                let oIdx = vm.pushTempRoot(obj)
                try vm.intlSetDataString(oIdx, atomId: typeAtom, p.type)
                try vm.intlSetDataString(oIdx, atomId: valueAtom, p.value)
                if let u = p.unit {
                    try vm.intlSetDataString(oIdx, atomId: unitAtom, u)
                }
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: oIdx))
                vm.popTempRoots(to: oIdx)
            }
            return vm.tempRoot(at: arrIdx)
        }, name: "formatToParts", length: 2), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "resolvedOptions", value: try registerNativeFunction({ vm, thisVal, _ in
            guard case .relativeTimeFormat(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.RelativeTimeFormat.prototype.resolvedOptions called on incompatible receiver")
            }
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            try vm.intlSetDataString(oIdx, "locale", d.locale)
            try vm.intlSetDataString(oIdx, "style", d.style)
            try vm.intlSetDataString(oIdx, "numeric", d.numeric)
            try vm.intlSetDataString(oIdx, "numberingSystem", d.numberingSystem)
            return vm.tempRoot(at: oIdx)
        }, name: "resolvedOptions", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "RelativeTimeFormat", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }

    // MARK: 9. Intl.DisplayNames

    private func installIntlDisplayNames(on intlIdx: Int, symToStringTag: String) throws {
        let proto = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        self.intlDisplayNamesProto = proto
        let protoIdx = pushTempRoot(.object(proto))
        defer { popTempRoots(to: protoIdx) }

        try defineBuiltin(tempRoot(at: protoIdx), name: symToStringTag, value: try allocString("Intl.DisplayNames", oldGen: true), attrs: [.configurable])

        let ctor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Intl.DisplayNames requires 'new'")
        }, name: "DisplayNames", length: 2, isConstructor: true, constructor: { vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let requested = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            let optObj = try vm.intlGetOptionsObject(vm.tempRoot(at: optArgIdx), required: true)
            let optIdx = vm.pushTempRoot(optObj)
            _ = try vm.intlGetOptionString(optIdx, property: "localeMatcher", values: ["lookup", "best fit"], fallback: "best fit")
            let style = try vm.intlGetOptionString(optIdx, property: "style", values: ["narrow", "short", "long"], fallback: "long")!
            guard let type = try vm.intlGetOptionString(
                optIdx, property: "type",
                values: ["language", "region", "script", "currency", "calendar", "dateTimeField"]
            ) else {
                throw VMError.jsException("TypeError: Intl.DisplayNames requires a 'type' option")
            }
            let fallback = try vm.intlGetOptionString(optIdx, property: "fallback", values: ["code", "none"], fallback: "code")!
            let langDisplayOpt = try vm.intlGetOptionString(optIdx, property: "languageDisplay", values: ["dialect", "standard"], fallback: "dialect")
            let resolved = vm.intlCache.resolveLocale(requested: requested, relevantKeys: [], optOverrides: [:])
            let data = IntlDisplayNamesData(
                locale: resolved.locale,
                style: style,
                type: type,
                fallback: fallback,
                languageDisplay: type == "language" ? langDisplayOpt : nil
            )
            return try vm.allocIntlObject(proto: vm.intlDisplayNamesProto, backing: .displayNames(data))
        }, prototype: proto)
        let ctorIdx = pushTempRoot(ctor)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        try defineBuiltin(tempRoot(at: ctorIdx), name: "supportedLocalesOf", value: try registerNativeFunction({ vm, _, args in
            let optArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: optArgIdx) }
            let req = try vm.intlCanonicalizeLocaleList(args.first ?? .undefined)
            return try vm.intlSupportedLocales(req, optionsVal: vm.tempRoot(at: optArgIdx))
        }, name: "supportedLocalesOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "of", value: try registerNativeFunction({ vm, thisVal, args in
            guard case .displayNames(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.DisplayNames.prototype.of called on incompatible receiver")
            }
            let code = try vm.toJSString(args.first ?? .undefined)
            if let out = try IntlFormatterEngine.displayNameOf(d, code: code) {
                return try vm.allocString(out)
            }
            return .undefined
        }, name: "of", length: 1), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: protoIdx), name: "resolvedOptions", value: try registerNativeFunction({ vm, thisVal, _ in
            guard case .displayNames(let d) = vm.getIntlBacking(thisVal) else {
                throw VMError.jsException("TypeError: Intl.DisplayNames.prototype.resolvedOptions called on incompatible receiver")
            }
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            try vm.intlSetDataString(oIdx, "locale", d.locale)
            try vm.intlSetDataString(oIdx, "style", d.style)
            try vm.intlSetDataString(oIdx, "type", d.type)
            try vm.intlSetDataString(oIdx, "fallback", d.fallback)
            if let ld = d.languageDisplay {
                try vm.intlSetDataString(oIdx, "languageDisplay", ld)
            }
            return vm.tempRoot(at: oIdx)
        }, name: "resolvedOptions", length: 0), attrs: .builtinMethod)

        try defineBuiltin(tempRoot(at: intlIdx), name: "DisplayNames", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }
}
