import Foundation

/// The results of a function for the arguments that were used last. An app uses few different
/// locales and options, so a search through some entries finds nearly all of them.
struct RecentResults<Key: Equatable, Value> {
    private var entries: [(key: Key, value: Value)] = []
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    mutating func find(_ key: Key) -> Value? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        if index > 0 { entries.swapAt(0, index) }
        return entries[0].value
    }

    mutating func add(_ value: Value, for key: Key) {
        if entries.count == limit { entries.removeLast() }
        entries.insert((key, value), at: 0)
    }
}

/// The Foundation objects and the resolved locales of the `Intl` functions of one VM.
///
/// Foundation needs 10,000 to 80,000 ns to set up a formatter, and a script calls
/// `toLocaleDateString()` or `format()` for each row of a list. Each key has all the values that the
/// result depends on (also the time zone), so no entry becomes invalid. The cache belongs to one VM,
/// because a formatter must not be in use on two threads. A checkpoint or a snapshot does not have it.
final class IntlCache {
    struct NumberSymbols {
        let decimal: String
        let grouping: String
        let minus: String
        let plus: String
        let percent: String
        let nan: String
        let infinity: String
    }

    struct CurrencyKey: Equatable {
        let locale: String
        let code: String
        let display: String
    }

    typealias CurrencyDisplay = (symbol: String, isPrefix: Bool, needsSpace: Bool)
    typealias ResolvedLocale = (locale: String, dataLocale: String, extensions: [String: String])

    struct ResolveKey: Equatable {
        let requested: [String]
        let relevantKeys: [String]
        let optOverrides: [String: String?]
    }

    /// The arguments of a constructor or a `toLocale...String` method without options.
    struct PlainKey: Equatable {
        /// `nil` for the default locale.
        let locale: String?
        var required = ""
        var defaults = ""
        var timeZone = ""
    }

    final class DateFormatters {
        let formatter: DateFormatter
        /// One formatter for each field of the pattern, for `formatToParts`.
        private var fields: [String: DateFormatter] = [:]

        init(_ formatter: DateFormatter) { self.formatter = formatter }

        func field(_ pattern: String) -> DateFormatter {
            if let field = fields[pattern] { return field }
            let field = DateFormatter()
            field.locale = formatter.locale
            field.timeZone = formatter.timeZone
            field.calendar = formatter.calendar
            field.dateFormat = pattern
            fields[pattern] = field
            return field
        }
    }

    private var canonicalTags = RecentResults<String, String>(limit: 8)
    private var resolvedLocales = RecentResults<ResolveKey, ResolvedLocale>(limit: 8)
    private var locales = RecentResults<String, Locale>(limit: 8)
    private var symbols = RecentResults<String, NumberSymbols>(limit: 8)
    private var currencies = RecentResults<CurrencyKey, CurrencyDisplay>(limit: 8)
    private var dateFormatters = RecentResults<IntlDateTimeFormatData, DateFormatters>(limit: 8)
    private var hourCycles = RecentResults<String, Bool>(limit: 8)

    #if canImport(Darwin)
    struct RelativeKey: Equatable {
        let locale: String
        let numeric: String
        let style: String
    }

    private var relativeFormatters = RecentResults<RelativeKey, RelativeDateTimeFormatter>(limit: 4)

    func relativeFormatter(_ data: IntlRelativeTimeFormatData) -> RelativeDateTimeFormatter {
        let key = RelativeKey(locale: data.locale, numeric: data.numeric, style: data.style)
        if let hit = relativeFormatters.find(key) { return hit }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale(data.locale)
        formatter.dateTimeStyle = data.numeric == "auto" ? .named : .numeric
        switch data.style {
        case "short": formatter.unitsStyle = .short
        case "narrow": formatter.unitsStyle = .abbreviated
        default: formatter.unitsStyle = .full
        }
        relativeFormatters.add(formatter, for: key)
        return formatter
    }
    #endif

    var plainNumberFormats = RecentResults<PlainKey, IntlNumberFormatData>(limit: 4)
    var plainDateTimeFormats = RecentResults<PlainKey, IntlDateTimeFormatData>(limit: 8)
    var plainCollators = RecentResults<PlainKey, IntlCollatorData>(limit: 4)

    func canonicalTag(_ tag: String) throws -> String {
        if let hit = canonicalTags.find(tag) { return hit }
        let canonical = try IntlTagEngine.parseAndCanonicalize(tag).canonicalString()
        canonicalTags.add(canonical, for: tag)
        return canonical
    }

    func resolveLocale(requested: [String], relevantKeys: [String], optOverrides: [String: String?]) -> ResolvedLocale {
        let key = ResolveKey(requested: requested, relevantKeys: relevantKeys, optOverrides: optOverrides)
        if let hit = resolvedLocales.find(key) { return hit }
        let resolved = IntlTagEngine.resolveLocale(requested: requested, relevantKeys: relevantKeys, optOverrides: optOverrides)
        resolvedLocales.add(resolved, for: key)
        return resolved
    }

    func locale(_ tag: String) -> Locale {
        if let hit = locales.find(tag) { return hit }
        let locale = IntlTagEngine.foundationLocale(for: tag)
        locales.add(locale, for: tag)
        return locale
    }

    func numberSymbols(_ tag: String) -> NumberSymbols {
        if let hit = symbols.find(tag) { return hit }
        let formatter = NumberFormatter()
        formatter.locale = locale(tag)
        let infinity = formatter.positiveInfinitySymbol
        let result = NumberSymbols(
            decimal: formatter.decimalSeparator ?? ".",
            grouping: formatter.groupingSeparator ?? ",",
            minus: formatter.minusSign ?? "-",
            plus: formatter.plusSign ?? "+",
            percent: formatter.percentSymbol ?? "%",
            nan: formatter.notANumberSymbol ?? "NaN",
            infinity: infinity.hasPrefix("+") ? String(infinity.dropFirst()) : infinity
        )
        symbols.add(result, for: tag)
        return result
    }

    func currencyDisplay(_ data: IntlNumberFormatData) -> CurrencyDisplay {
        let key = CurrencyKey(locale: data.locale, code: data.currency ?? "USD", display: data.currencyDisplay ?? "symbol")
        if let hit = currencies.find(key) { return hit }
        let result = IntlFormatterEngine.resolveCurrencyDisplay(data: data, loc: locale(data.locale))
        currencies.add(result, for: key)
        return result
    }

    func dateFormatters(_ data: IntlDateTimeFormatData) -> DateFormatters {
        if let hit = dateFormatters.find(data) { return hit }
        let result = DateFormatters(IntlFormatterEngine.buildDateFormatter(data))
        dateFormatters.add(result, for: data)
        return result
    }

    /// Whether the locale shows 12 hours and a day period (`j` in a date format template).
    func usesTwelveHours(_ tag: String) -> Bool {
        if let hit = hourCycles.find(tag) { return hit }
        let sample = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale(tag)) ?? "H"
        let result = sample.contains("h") || sample.contains("K")
        hourCycles.add(result, for: tag)
        return result
    }
}
