// @ref LLP 0006#program-start -- Apple loads Foundation lazily via AppleIntl.m; Android uses android.icu.* via JNI without Foundation
import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
#if !canImport(Darwin) && !os(Android)
import Foundation
#endif

/// The data and the functions of the platform that `Intl` and the text methods for a locale use: Foundation in all cases,
/// but on Apple platforms the first call loads it.
enum IntlHost {
    enum NameKind {
        case locale, language, region, script, currency
        /// The code is the identifier of Unicode, for example `gregory`.
        case calendar
    }

    enum NormalizationForm { case nfc, nfd, nfkc, nfkd }

    enum DateStyle { case none, short, medium, long, full }

    enum RelativeUnit { case year, month, week, day, hour, minute, second }

    struct CompareOptions: OptionSet {
        let rawValue: Int32
        static let ignoresCase = CompareOptions(rawValue: 1)
        static let ignoresDiacritics = CompareOptions(rawValue: 2)
        static let numeric = CompareOptions(rawValue: 4)
    }

    struct NumberSymbols {
        let decimal: String
        let grouping: String
        let minus: String
        let plus: String
        let percent: String
        let nan: String
        let infinity: String

        init(decimal: String?, grouping: String?, minus: String?, plus: String?, percent: String?, nan: String?, infinity: String?) {
            self.decimal = decimal ?? "."
            self.grouping = grouping ?? ","
            self.minus = minus ?? "-"
            self.plus = plus ?? "+"
            self.percent = percent ?? "%"
            self.nan = nan ?? "NaN"
            // The symbol of the platform for a positive number can have a sign.
            let infinity = infinity ?? "∞"
            self.infinity = infinity.hasPrefix("+") ? String(infinity.dropFirst()) : infinity
        }
    }

    #if canImport(Darwin)
    /// The text that a function of AppleIntl.m returned. This function frees it.
    fileprivate static func text(_ value: ChText) -> String? {
        guard let bytes = value.bytes else { return nil }
        defer { free(bytes) }
        return String(decoding: UnsafeRawBufferPointer(start: bytes, count: value.length), as: UTF8.self)
    }

    /// An object of Foundation.
    fileprivate final class Object {
        let handle: UnsafeMutableRawPointer
        init(_ handle: UnsafeMutableRawPointer) { self.handle = handle }
        deinit { ch_apple_release(handle) }
    }

    private static func list(_ list: Int) -> [String] {
        var items: [String] = []
        ch_intl_list(Int32(list)) { bytes, count in
            items.append(String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self))
        }
        return items
    }

    static var currentLocaleIdentifier: String { text(ch_intl_current_locale()) ?? "en_US" }
    static var currentTimeZone: String { text(ch_intl_current_time_zone()) ?? "UTC" }
    static var availableLocaleIdentifiers: [String] { list(CH_INTL_LIST_LOCALES) }
    static var timeZones: [String] { list(CH_INTL_LIST_TIME_ZONES) }
    static var currencies: [String] { list(CH_INTL_LIST_CURRENCIES) }

    static func normalized(_ string: String, _ form: NormalizationForm) -> String {
        let form = switch form {
        case .nfc: CH_NORMALIZE_NFC
        case .nfd: CH_NORMALIZE_NFD
        case .nfkc: CH_NORMALIZE_NFKC
        case .nfkd: CH_NORMALIZE_NFKD
        }
        var string = string
        return string.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { text(ch_apple_normalize($0.baseAddress, $0.count, Int32(form))) }
        } ?? string
    }
    #elseif os(Android)
    /// The text that a function of AndroidIntl.c returned. This function frees it.
    fileprivate static func text(_ value: ChAndroidText) -> String? {
        guard let bytes = value.bytes else { return nil }
        defer { free(bytes) }
        return String(decoding: UnsafeRawBufferPointer(start: bytes, count: value.length), as: UTF8.self)
    }

    /// An opaque handle owned by AndroidIntl.c.
    fileprivate final class Object {
        let handle: UnsafeMutableRawPointer
        init(_ handle: UnsafeMutableRawPointer) { self.handle = handle }
        deinit { ch_android_release(handle) }
    }

    private static func list(_ list: Int) -> [String] {
        var items: [String] = []
        withUnsafeMutablePointer(to: &items) { ctx in
            ch_android_intl_list(Int32(list), { bytes, count, raw in
                guard let bytes, let raw else { return }
                let list = raw.assumingMemoryBound(to: [String].self)
                list.pointee.append(String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self))
            }, ctx)
        }
        return items
    }

    static var currentLocaleIdentifier: String { text(ch_android_intl_current_locale()) ?? "en-US" }
    static var currentTimeZone: String { text(ch_android_intl_current_time_zone()) ?? "UTC" }
    static var availableLocaleIdentifiers: [String] { list(Int(CH_ANDROID_INTL_LIST_LOCALES)) }
    static var timeZones: [String] { list(Int(CH_ANDROID_INTL_LIST_TIME_ZONES)) }
    static var currencies: [String] { list(Int(CH_ANDROID_INTL_LIST_CURRENCIES)) }

    static func normalized(_ string: String, _ form: NormalizationForm) -> String {
        let form = switch form {
        case .nfc: CH_ANDROID_NORMALIZE_NFC
        case .nfd: CH_ANDROID_NORMALIZE_NFD
        case .nfkc: CH_ANDROID_NORMALIZE_NFKC
        case .nfkd: CH_ANDROID_NORMALIZE_NFKD
        }
        var string = string
        return string.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { text(ch_android_normalize($0.baseAddress, $0.count, Int32(form))) }
        } ?? string
    }
    #else
    static var currentLocaleIdentifier: String { Foundation.Locale.current.identifier }
    static var currentTimeZone: String { TimeZone.current.identifier }
    static var availableLocaleIdentifiers: [String] { Foundation.Locale.availableIdentifiers }
    static var timeZones: [String] { TimeZone.knownTimeZoneIdentifiers }
    static var currencies: [String] { Foundation.Locale.isoCurrencyCodes }

    static func normalized(_ string: String, _ form: NormalizationForm) -> String {
        switch form {
        case .nfc: string.precomposedStringWithCanonicalMapping
        case .nfd: string.decomposedStringWithCanonicalMapping
        case .nfkc: string.precomposedStringWithCompatibilityMapping
        case .nfkd: string.decomposedStringWithCompatibilityMapping
        }
    }
    #endif

    /// The seconds from UTC to the local time of the computer at a time.
    static func localTimeOffset(atSecondsSince1970 seconds: Double) -> Int {
        #if os(Windows)
        return TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: seconds))
        #else
        return Int(ch_local_time_offset(Int64(seconds.rounded(.down))))
        #endif
    }
}

// MARK: - Locale

/// A locale of the platform.
final class IntlLocale {
    #if canImport(Darwin)
    fileprivate let object: IntlHost.Object
    private var handle: UnsafeMutableRawPointer { object.handle }

    init(_ tag: String) { object = IntlHost.Object(ch_intl_locale_create(tag)) }

    func name(_ kind: IntlHost.NameKind, _ code: String) -> String? {
        let kind = switch kind {
        case .locale: CH_INTL_NAME_LOCALE
        case .language: CH_INTL_NAME_LANGUAGE
        case .region: CH_INTL_NAME_REGION
        case .script: CH_INTL_NAME_SCRIPT
        case .currency: CH_INTL_NAME_CURRENCY
        case .calendar: CH_INTL_NAME_CALENDAR
        }
        return IntlHost.text(ch_intl_display_name(handle, Int32(kind), code))
    }

    func changingCase(_ string: String, upper: Bool) -> String {
        var string = string
        return string.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) {
                IntlHost.text(ch_intl_change_case(handle, $0.baseAddress, $0.count, upper ? 1 : 0))
            }
        } ?? string
    }

    /// The first day of a week (Sunday is 1), and the days that the first week of a year must have.
    var week: (firstWeekday: Int, minimumDays: Int) {
        var first: Int32 = 1, minimum: Int32 = 1
        ch_intl_week(handle, &first, &minimum)
        return (Int(first), Int(minimum))
    }

    var numberSymbols: IntlHost.NumberSymbols {
        let symbols = ch_intl_number_symbols(handle)
        return IntlHost.NumberSymbols(
            decimal: IntlHost.text(symbols.decimal), grouping: IntlHost.text(symbols.grouping),
            minus: IntlHost.text(symbols.minus), plus: IntlHost.text(symbols.plus), percent: IntlHost.text(symbols.percent),
            nan: IntlHost.text(symbols.nan), infinity: IntlHost.text(symbols.infinity)
        )
    }

    /// The text for one unit of a currency, and the symbol of the currency.
    func currencySample(_ code: String) -> (text: String?, symbol: String?) {
        var symbol = ChText()
        let sample = ch_intl_currency_sample(handle, code, &symbol)
        return (IntlHost.text(sample), IntlHost.text(symbol))
    }

    /// The date pattern of the locale for a template, for example `j`.
    func datePattern(template: String) -> String? { IntlHost.text(ch_intl_date_pattern_from_template(handle, template)) }

    /// -1, 0, or 1.
    func compare(_ a: String, _ b: String, _ options: IntlHost.CompareOptions) -> Int {
        var a = a, b = b
        return a.withUTF8 { a in
            b.withUTF8 { b in
                a.withMemoryRebound(to: CChar.self) { a in
                    b.withMemoryRebound(to: CChar.self) { b in
                        Int(ch_intl_compare(handle, a.baseAddress, a.count, b.baseAddress, b.count, options.rawValue))
                    }
                }
            }
        }
    }
    #elseif os(Android)
    fileprivate let object: IntlHost.Object
    private var handle: UnsafeMutableRawPointer { object.handle }

    init(_ tag: String) { object = IntlHost.Object(ch_android_intl_locale_create(tag)) }

    func name(_ kind: IntlHost.NameKind, _ code: String) -> String? {
        let kind = switch kind {
        case .locale: CH_ANDROID_INTL_NAME_LOCALE
        case .language: CH_ANDROID_INTL_NAME_LANGUAGE
        case .region: CH_ANDROID_INTL_NAME_REGION
        case .script: CH_ANDROID_INTL_NAME_SCRIPT
        case .currency: CH_ANDROID_INTL_NAME_CURRENCY
        case .calendar: CH_ANDROID_INTL_NAME_CALENDAR
        }
        return IntlHost.text(ch_android_intl_display_name(handle, Int32(kind), code))
    }

    func changingCase(_ string: String, upper: Bool) -> String {
        var string = string
        return string.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) {
                IntlHost.text(ch_android_intl_change_case(handle, $0.baseAddress, $0.count, upper ? 1 : 0))
            }
        } ?? string
    }

    /// The first day of a week (Sunday is 1), and the days that the first week of a year must have.
    var week: (firstWeekday: Int, minimumDays: Int) {
        var first: Int32 = 1, minimum: Int32 = 1
        ch_android_intl_week(handle, &first, &minimum)
        return (Int(first), Int(minimum))
    }

    var numberSymbols: IntlHost.NumberSymbols {
        let symbols = ch_android_intl_number_symbols(handle)
        return IntlHost.NumberSymbols(
            decimal: IntlHost.text(symbols.decimal), grouping: IntlHost.text(symbols.grouping),
            minus: IntlHost.text(symbols.minus), plus: IntlHost.text(symbols.plus), percent: IntlHost.text(symbols.percent),
            nan: IntlHost.text(symbols.nan), infinity: IntlHost.text(symbols.infinity)
        )
    }

    /// The text for one unit of a currency, and the symbol of the currency.
    func currencySample(_ code: String) -> (text: String?, symbol: String?) {
        var symbol = ChAndroidText()
        let sample = ch_android_intl_currency_sample(handle, code, &symbol)
        return (IntlHost.text(sample), IntlHost.text(symbol))
    }

    /// The date pattern of the locale for a template, for example `j`.
    func datePattern(template: String) -> String? { IntlHost.text(ch_android_intl_date_pattern_from_template(handle, template)) }

    /// -1, 0, or 1.
    func compare(_ a: String, _ b: String, _ options: IntlHost.CompareOptions) -> Int {
        var a = a, b = b
        return a.withUTF8 { a in
            b.withUTF8 { b in
                a.withMemoryRebound(to: CChar.self) { a in
                    b.withMemoryRebound(to: CChar.self) { b in
                        Int(ch_android_intl_compare(handle, a.baseAddress, a.count, b.baseAddress, b.count, options.rawValue))
                    }
                }
            }
        }
    }
    #else
    fileprivate let locale: Foundation.Locale
    #if os(Windows) || os(Linux)
    private let tag: String
    private var icuCollators: [UnsafeMutableRawPointer?] = Array(repeating: nil, count: 8)
    private var icuCollatorTried: UInt8 = 0

    deinit {
        for collator in icuCollators {
            if let collator { ch_icu_collator_close(collator) }
        }
    }
    #endif

    init(_ tag: String) {
        locale = Foundation.Locale(identifier: tag)
        #if os(Windows) || os(Linux)
        self.tag = tag
        #endif
    }

    func name(_ kind: IntlHost.NameKind, _ code: String) -> String? {
        switch kind {
        case .locale: locale.localizedString(forIdentifier: code)
        case .language: locale.localizedString(forLanguageCode: code)
        case .region: locale.localizedString(forRegionCode: code)
        case .script: locale.localizedString(forScriptCode: code)
        case .currency: locale.localizedString(forCurrencyCode: code)
        case .calendar: Self.calendar(code).flatMap { locale.localizedString(for: $0) }
        }
    }

    fileprivate static func calendar(_ name: String) -> Calendar.Identifier? {
        switch name {
        case "gregory", "gregorian": .gregorian
        case "buddhist": .buddhist
        case "chinese": .chinese
        case "coptic": .coptic
        case "ethiopic": .ethiopicAmeteMihret
        case "ethioaa": .ethiopicAmeteAlem
        case "hebrew": .hebrew
        case "indian": .indian
        case "islamic": .islamic
        case "islamic-civil": .islamicCivil
        case "islamic-tbla": .islamicTabular
        case "islamic-umalqura": .islamicUmmAlQura
        case "iso8601": .iso8601
        case "japanese": .japanese
        case "persian": .persian
        case "roc": .republicOfChina
        default: nil
        }
    }

    func changingCase(_ string: String, upper: Bool) -> String {
        upper ? string.uppercased(with: locale) : string.lowercased(with: locale)
    }

    /// The first day of a week (Sunday is 1), and the days that the first week of a year must have.
    var week: (firstWeekday: Int, minimumDays: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return (calendar.firstWeekday, calendar.minimumDaysInFirstWeek)
    }

    var numberSymbols: IntlHost.NumberSymbols {
        let formatter = NumberFormatter()
        formatter.locale = locale
        return IntlHost.NumberSymbols(
            decimal: formatter.decimalSeparator, grouping: formatter.groupingSeparator,
            minus: formatter.minusSign, plus: formatter.plusSign, percent: formatter.percentSymbol,
            nan: formatter.notANumberSymbol, infinity: formatter.positiveInfinitySymbol
        )
    }

    /// The text for one unit of a currency, and the symbol of the currency.
    func currencySample(_ code: String) -> (text: String?, symbol: String?) {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        return (formatter.string(from: NSNumber(value: 1)), formatter.currencySymbol)
    }

    /// The date pattern of the locale for a template, for example `j`.
    func datePattern(template: String) -> String? { DateFormatter.dateFormat(fromTemplate: template, options: 0, locale: locale) }

    /// -1, 0, or 1.
    func compare(_ a: String, _ b: String, _ options: IntlHost.CompareOptions) -> Int {
        #if os(Windows) || os(Linux)
        let slot = Int(options.rawValue & 7)
        let bit = UInt8(1 << slot)
        if (icuCollatorTried & bit) == 0 {
            icuCollatorTried |= bit
            icuCollators[slot] = tag.withCString { ch_icu_collator_open($0, options.rawValue & 7) }
        }
        if let collator = icuCollators[slot] {
            var a = a, b = b
            var order: Int32 = 0
            let ok: Int32 = a.withUTF8 { aBuf in
                b.withUTF8 { bBuf in
                    aBuf.withMemoryRebound(to: CChar.self) { aPtr in
                        bBuf.withMemoryRebound(to: CChar.self) { bPtr in
                            ch_icu_collator_compare(
                                collator, aPtr.baseAddress, aPtr.count, bPtr.baseAddress, bPtr.count, &order)
                        }
                    }
                }
            }
            if ok != 0 { return Int(order) }
        }
        #endif
        var flags: String.CompareOptions = []
        if options.contains(.ignoresCase) { flags.insert(.caseInsensitive) }
        if options.contains(.ignoresDiacritics) { flags.insert(.diacriticInsensitive) }
        if options.contains(.numeric) { flags.insert(.numeric) }
        return a.compare(b, options: flags, range: nil, locale: locale).rawValue
    }
    #endif
}

// MARK: - Dates

/// A formatter for dates, with one formatter more for each field of a pattern that a script reads (`formatToParts`).
final class IntlDateFormatter {
    private var fields: [String: IntlDateFormatter] = [:]

    func field(_ pattern: String) -> IntlDateFormatter {
        if let field = fields[pattern] { return field }
        let field = IntlDateFormatter(self, pattern: pattern)
        fields[pattern] = field
        return field
    }

    #if canImport(Darwin)
    private let object: IntlHost.Object

    /// The time zone is an offset when `offset` is not nil. The formatter uses the two styles when `template` is nil.
    init(
        locale: IntlLocale, calendar: String, timeZone: String, offset: Int?,
        template: String?, dateStyle: IntlHost.DateStyle, timeStyle: IntlHost.DateStyle
    ) {
        func style(_ style: IntlHost.DateStyle) -> Int32 {
            let value = switch style {
            case .none: CH_INTL_STYLE_NONE
            case .short: CH_INTL_STYLE_SHORT
            case .medium: CH_INTL_STYLE_MEDIUM
            case .long: CH_INTL_STYLE_LONG
            case .full: CH_INTL_STYLE_FULL
            }
            return Int32(value)
        }
        object = IntlHost.Object(ch_intl_date_formatter_create(
            locale.object.handle, calendar, offset == nil ? timeZone : nil, Int32(offset ?? 0), template, style(dateStyle), style(timeStyle)
        ))
    }

    private init(_ source: IntlDateFormatter, pattern: String) {
        object = IntlHost.Object(ch_intl_date_formatter_for_pattern(source.object.handle, pattern))
    }

    var pattern: String? { IntlHost.text(ch_intl_date_formatter_pattern(object.handle)) }

    func string(secondsSince1970 seconds: Double) -> String { IntlHost.text(ch_intl_date_format(object.handle, seconds)) ?? "" }
    #elseif os(Android)
    private let object: IntlHost.Object

    /// The time zone is an offset when `offset` is not nil. The formatter uses the two styles when `template` is nil.
    init(
        locale: IntlLocale, calendar: String, timeZone: String, offset: Int?,
        template: String?, dateStyle: IntlHost.DateStyle, timeStyle: IntlHost.DateStyle
    ) {
        func style(_ style: IntlHost.DateStyle) -> Int32 {
            let value = switch style {
            case .none: CH_ANDROID_INTL_STYLE_NONE
            case .short: CH_ANDROID_INTL_STYLE_SHORT
            case .medium: CH_ANDROID_INTL_STYLE_MEDIUM
            case .long: CH_ANDROID_INTL_STYLE_LONG
            case .full: CH_ANDROID_INTL_STYLE_FULL
            }
            return Int32(value)
        }
        object = IntlHost.Object(ch_android_intl_date_formatter_create(
            locale.object.handle, calendar, offset == nil ? timeZone : nil, Int32(offset ?? 0), template, style(dateStyle), style(timeStyle)
        ))
    }

    private init(_ source: IntlDateFormatter, pattern: String) {
        object = IntlHost.Object(ch_android_intl_date_formatter_for_pattern(source.object.handle, pattern))
    }

    var pattern: String? { IntlHost.text(ch_android_intl_date_formatter_pattern(object.handle)) }

    func string(secondsSince1970 seconds: Double) -> String { IntlHost.text(ch_android_intl_date_format(object.handle, seconds)) ?? "" }
    #else
    private let formatter = DateFormatter()

    /// The time zone is an offset when `offset` is not nil. The formatter uses the two styles when `template` is nil.
    init(
        locale: IntlLocale, calendar: String, timeZone: String, offset: Int?,
        template: String?, dateStyle: IntlHost.DateStyle, timeStyle: IntlHost.DateStyle
    ) {
        func style(_ style: IntlHost.DateStyle) -> DateFormatter.Style {
            switch style {
            case .none: .none
            case .short: .short
            case .medium: .medium
            case .long: .long
            case .full: .full
            }
        }
        let zone = offset.map { TimeZone(secondsFromGMT: $0) } ?? TimeZone(identifier: timeZone)
        var days = Calendar(identifier: IntlLocale.calendar(calendar) ?? .gregorian)
        days.locale = locale.locale
        days.timeZone = zone ?? TimeZone.current
        formatter.locale = locale.locale
        formatter.timeZone = days.timeZone
        formatter.calendar = days
        if let template {
            formatter.setLocalizedDateFormatFromTemplate(template)
        } else {
            formatter.dateStyle = style(dateStyle)
            formatter.timeStyle = style(timeStyle)
        }
    }

    private init(_ source: IntlDateFormatter, pattern: String) {
        formatter.locale = source.formatter.locale
        formatter.timeZone = source.formatter.timeZone
        formatter.calendar = source.formatter.calendar
        formatter.dateFormat = pattern
    }

    var pattern: String? { formatter.dateFormat }

    func string(secondsSince1970 seconds: Double) -> String { formatter.string(from: Date(timeIntervalSince1970: seconds)) }
    #endif
}

#if canImport(Darwin) || os(Android)
/// A formatter for texts such as "in 2 days".
final class IntlRelativeFormatter {
    private let object: IntlHost.Object

    /// `usesNames` allows texts without a number, such as "yesterday".
    init(locale: IntlLocale, usesNames: Bool, style: String) {
        #if canImport(Darwin)
        let units = switch style {
        case "short": CH_INTL_UNITS_SHORT
        case "narrow": CH_INTL_UNITS_ABBREVIATED
        default: CH_INTL_UNITS_FULL
        }
        object = IntlHost.Object(ch_intl_relative_formatter_create(locale.object.handle, usesNames ? 1 : 0, Int32(units)))
        #else
        let units = switch style {
        case "short": CH_ANDROID_INTL_UNITS_SHORT
        case "narrow": CH_ANDROID_INTL_UNITS_ABBREVIATED
        default: CH_ANDROID_INTL_UNITS_FULL
        }
        object = IntlHost.Object(ch_android_intl_relative_formatter_create(locale.object.handle, usesNames ? 1 : 0, Int32(units)))
        #endif
    }

    func string(_ value: Int, _ unit: IntlHost.RelativeUnit) -> String {
        #if canImport(Darwin)
        let unit = switch unit {
        case .year: CH_INTL_UNIT_YEAR
        case .month: CH_INTL_UNIT_MONTH
        case .week: CH_INTL_UNIT_WEEK
        case .day: CH_INTL_UNIT_DAY
        case .hour: CH_INTL_UNIT_HOUR
        case .minute: CH_INTL_UNIT_MINUTE
        case .second: CH_INTL_UNIT_SECOND
        }
        return IntlHost.text(ch_intl_relative_format(object.handle, Int32(unit), Int64(value))) ?? ""
        #else
        let unit = switch unit {
        case .year: CH_ANDROID_INTL_UNIT_YEAR
        case .month: CH_ANDROID_INTL_UNIT_MONTH
        case .week: CH_ANDROID_INTL_UNIT_WEEK
        case .day: CH_ANDROID_INTL_UNIT_DAY
        case .hour: CH_ANDROID_INTL_UNIT_HOUR
        case .minute: CH_ANDROID_INTL_UNIT_MINUTE
        case .second: CH_ANDROID_INTL_UNIT_SECOND
        }
        return IntlHost.text(ch_android_intl_relative_format(object.handle, Int32(unit), Int64(value))) ?? ""
        #endif
    }
}

/// The parts of a text that a reader sees as one character, one word, or one sentence.
struct IntlTextBreaks {
    private let object: IntlHost.Object
    /// The count of UTF-16 units.
    let count: Int

    init(_ string: String) {
        var string = string, count = 0
        #if canImport(Darwin)
        object = IntlHost.Object(string.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { ch_intl_string_create($0.baseAddress, $0.count, &count) }
        })
        #else
        object = IntlHost.Object(string.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { ch_android_intl_string_create($0.baseAddress, $0.count, &count) }
        })
        #endif
        self.count = count
    }

    private func ranges(in range: Range<Int>, _ kind: Int) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        #if canImport(Darwin)
        ch_intl_segments(object.handle, range.lowerBound, range.count, Int32(kind)) { start, count in ranges.append(start..<(start + count)) }
        #else
        withUnsafeMutablePointer(to: &ranges) { ctx in
            ch_android_intl_segments(object.handle, range.lowerBound, range.count, Int32(kind), { start, count, raw in
                guard let raw else { return }
                let list = raw.assumingMemoryBound(to: [Range<Int>].self)
                list.pointee.append(start..<(start + count))
            }, ctx)
        }
        #endif
        return ranges
    }

    /// The parts of a range of UTF-16 units.
    func characters(in range: Range<Int>) -> [Range<Int>] {
        #if canImport(Darwin)
        ranges(in: range, CH_INTL_GRAPHEMES)
        #else
        ranges(in: range, Int(CH_ANDROID_INTL_GRAPHEMES))
        #endif
    }
    /// These parts do not contain the characters between two words.
    var words: [Range<Int>] {
        #if canImport(Darwin)
        ranges(in: 0..<count, CH_INTL_WORDS)
        #else
        ranges(in: 0..<count, Int(CH_ANDROID_INTL_WORDS))
        #endif
    }
    var sentences: [Range<Int>] {
        #if canImport(Darwin)
        ranges(in: 0..<count, CH_INTL_SENTENCES)
        #else
        ranges(in: 0..<count, Int(CH_ANDROID_INTL_SENTENCES))
        #endif
    }
}
#endif
