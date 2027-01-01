import ChamoisCore
@testable import ChamoisVM
import Chamois
import Foundation
import Testing

/// SplitMix64: the same numbers in each run.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// `IntlCache` keeps formatters and resolved locales, `compareASCII` compares ASCII text without
// Foundation, and `fixedDigits` and the `Date` methods write digits without `String(format:)`. Each
// test compares the fast result with the result of the general path.
@Suite("Intl Cache and Fast Paths")
struct IntlCacheTests {
    private static let calls = [
        "(1234567.891).toLocaleString()", "(1234567.891).toLocaleString('de-DE')", "(0.256).toLocaleString('en-US', { style: 'percent' })",
        "(-1234.5).toLocaleString('en-US', { style: 'currency', currency: 'USD' })", "(-1234.5).toLocaleString('en-US', { style: 'currency', currency: 'EUR' })",
        "(-1234.5).toLocaleString('en-US', { style: 'currency', currency: 'USD', currencyDisplay: 'code' })", "(1234.5).toLocaleString('pl-PL', { style: 'currency', currency: 'PLN' })",
        "(1234.5).toLocaleString('hi-IN', { numberingSystem: 'deva' })", "(5).toLocaleString('en-US', { minimumFractionDigits: 2 })",
        "day.toLocaleDateString()", "day.toLocaleTimeString()", "day.toLocaleString()", "day.toLocaleDateString('en-US')", "day.toLocaleDateString('de-DE')",
        "day.toLocaleDateString('en-US', { timeZone: 'UTC' })", "day.toLocaleString('en-US', { timeZone: 'Asia/Tokyo' })", "day.toLocaleString('en-US', { timeZone: 'America/New_York' })",
        "day.toLocaleDateString('en-US', { month: 'short', day: 'numeric', timeZone: 'UTC' })", "day.toLocaleDateString('en-US', { month: 'long', day: 'numeric', timeZone: 'UTC' })",
        "day.toLocaleTimeString('en-US', { hour: '2-digit', minute: '2-digit', hour12: false, timeZone: 'UTC' })", "day.toLocaleTimeString('en-US', { hour: '2-digit', minute: '2-digit', hour12: true, timeZone: 'UTC' })",
        "JSON.stringify(new Intl.DateTimeFormat('en-US', { dateStyle: 'medium', timeZone: 'UTC' }).formatToParts(day))", "JSON.stringify(new Intl.DateTimeFormat('de', { dateStyle: 'full', timeZone: 'UTC' }).formatToParts(day))",
        "new Intl.RelativeTimeFormat('en').format(-1, 'day')", "new Intl.RelativeTimeFormat('en', { numeric: 'auto' }).format(-1, 'day')", "new Intl.RelativeTimeFormat('en', { style: 'short' }).format(3, 'month')",
        "['b', 'a', 'C', 'ż', 'z'].sort(new Intl.Collator('pl').compare).join()", "['b10', 'b9', 'B9'].sort(new Intl.Collator('en', { numeric: true }).compare).join()", "String('a'.localeCompare('A', undefined, { sensitivity: 'base' }))",
        "String('a'.localeCompare('A'))", "'I'.toLocaleLowerCase('tr') + 'I'.toLocaleLowerCase('en')", "JSON.stringify(new Intl.NumberFormat('EN-us').resolvedOptions())",
        "(function () { try { return (1).toLocaleString('not_a_tag'); } catch (e) { return e.name; } })()", "(function () { try { return 'a'.localeCompare('b', ''); } catch (e) { return e.name; } })()",
    ]

    @Test("Results do not depend on the calls before them (interpreter, GC stress)")
    func resultsDoNotDependOnEarlierCalls() throws {
        // Each call in its own VM, which has an empty cache.
        let expected = try Self.calls.map { call -> String in
            let vm = JSVM()
            return vm.readString(try vm.evaluate("var day = new Date(1766800000123); \(call);")) ?? "?"
        }
        for gcStress in [false, true] {
            let vm = JSVM(nurseryBytes: 256 * 1024)
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate("var day = new Date(1766800000123);")
            var generator = SeededGenerator(state: 7)
            // More different calls than the entries of the cache, in a different order in each round.
            for _ in 0..<(gcStress ? 2 : 6) {
                for index in Self.calls.indices.shuffled(using: &generator) {
                    #expect(vm.readString(try vm.evaluate("\(Self.calls[index]);")) == expected[index], "\(Self.calls[index]), GC stress: \(gcStress)")
                }
            }
        }
    }

    @Test("Options with getters are read again for each call, and the locale can be an object")
    func optionsAreNotCached() throws {
        let vm = JSVM()
        let result = try vm.evaluate("""
            (function () {
              var reads = 0, out = [];
              var options = { get minimumFractionDigits() { reads++; return reads > 2 ? 3 : 1; }, get style() { return "decimal"; } };
              for (var i = 0; i < 3; i++) out.push((2).toLocaleString("en-US", options));
              var tag = "en-US", locale = { toString: function () { return tag; } };
              out.push((1234.5).toLocaleString([locale]));
              tag = "de-DE";
              out.push((1234.5).toLocaleString([locale]), (1234.5).toLocaleString("de-DE"), (1234.5).toLocaleString("en-US"));
              Object.prototype.minimumFractionDigits = 2;
              out.push((7).toLocaleString("en-US"), (7).toLocaleString("en-US", {}));
              delete Object.prototype.minimumFractionDigits;
              return out.join(" ") + " " + (reads > 3);
            })();
            """)
        #expect(vm.readString(result) == "2.0 2.000 2.000 1,234.5 1.234,5 1.234,5 1,234.5 7 7.00 true")
    }

    @Test("The order of ASCII strings is the same as in Foundation")
    func asciiOrderMatchesFoundation() {
        var generator = SeededGenerator(state: 42)
        let cache = IntlCache()
        let alphabets = ["abcABCxyzXYZ019", "abAB 12", (0x20..<0x7F).map { String(UnicodeScalar(UInt8($0))) }.joined(), "aAeE\u{301}éńŁ z\t-1"].map { Array($0.unicodeScalars) }
        var decided = 0
        for locale in ["en-US", "en", "de-DE", "fr-FR", "es-419", "pl-PL", "pt-BR", "ja-JP", "zh-CN", "ru"] {
            #expect(IntlFormatterEngine.hasRootASCIIOrder(locale))
            for (sensitivity, numeric) in [("variant", false), ("variant", true), ("base", false), ("base", true), ("accent", false), ("case", false)] {
                let data = IntlCollatorData(
                    locale: locale, usage: "sort", sensitivity: sensitivity, ignorePunctuation: false, numeric: numeric, caseFirst: "false", collation: "default"
                )
                for round in 0..<600 {
                    let alphabet = alphabets[round % alphabets.count]
                    // Two strings with a common start, so that the difference is at many positions.
                    var texts = ["", ""]
                    let start = (0..<Int.random(in: 0...5, using: &generator)).map { _ in alphabet.randomElement(using: &generator)! }
                    for i in 0..<2 {
                        var scalars = start
                        for k in scalars.indices where Int.random(in: 0..<6, using: &generator) == 0 { scalars[k] = alphabet.randomElement(using: &generator)! }
                        for _ in 0..<Int.random(in: 0...2, using: &generator) { scalars.append(alphabet.randomElement(using: &generator)!) }
                        texts[i] = String(String.UnicodeScalarView(scalars))
                    }
                    let a = Array(texts[0].utf8), b = Array(texts[1].utf8)
                    let fast = a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in IntlFormatterEngine.compareASCII(data, a, b) } }
                    guard let fast else { continue }
                    decided += 1
                    let general = IntlFormatterEngine.compareStrings(data, texts[0], texts[1], cache: cache)
                    #expect(fast == general, "\(texts[0].debugDescription) \(texts[1].debugDescription) \(locale) \(sensitivity) numeric: \(numeric)")
                }
            }
        }
        #expect(decided > 20_000)
        for locale in ["cs", "da-DK", "tr", "en-US-POSIX", "en-US-u-kn", "de-u-co-phonebk", "sr-Latn", "en-Latn-US", ""] {
            #expect(!IntlFormatterEngine.hasRootASCIIOrder(locale), "\(locale)")
        }
        // `caseFirst: "upper"` and non-default collations must bypass the lowercase-first ASCII fast path.
        let upperFirst = IntlCollatorData(
            locale: "en-US", usage: "sort", sensitivity: "variant", ignorePunctuation: false, numeric: false, caseFirst: "upper", collation: "default"
        )
        #expect(!upperFirst.hasASCIIOrder)
        let phonebk = IntlCollatorData(
            locale: "de-DE", usage: "sort", sensitivity: "variant", ignorePunctuation: false, numeric: false, caseFirst: "false", collation: "phonebk"
        )
        #expect(!phonebk.hasASCIIOrder)
    }

    @Test("All root-ASCII languages match platform collation on ASCII pairs")
    func allRootASCIILanguagesMatchPlatform() {
        let cache = IntlCache()
        let sample = ["a", "A", "b", "B", "c", "ch", "d", "h", "i", "I", "l", "ll", "n", "o", "s", "v", "w", "x", "y", "z", "0", "9", "_", "-", " "]
        let locales = [
            "af", "am", "ar", "as", "be", "bg", "bn", "ca", "de", "el", "en", "eo", "es", "eu", "fa", "fi",
            "fr", "ga", "gd", "gl", "gu", "he", "hi", "hy", "ia", "id", "is", "it", "ja", "ka", "kk", "km",
            "kn", "ko", "ku", "ky", "lb", "lo", "mk", "ml", "mn", "mr", "ms", "my", "ne", "nl", "or",
            "pa", "pl", "ps", "pt", "rm", "ro", "ru", "si", "sl", "so", "sv", "sw", "ta", "te", "tk", "ug",
            "uk", "ur", "vi", "wo", "xh", "zh", "zu",
        ]
        for locale in locales {
            #expect(IntlFormatterEngine.hasRootASCIIOrder(locale), "\(locale)")
            let data = IntlCollatorData(
                locale: locale, usage: "sort", sensitivity: "variant", ignorePunctuation: false, numeric: false, caseFirst: "false", collation: "default"
            )
            for i in 0..<sample.count {
                for j in (i + 1)..<sample.count {
                    let a = Array(sample[i].utf8), b = Array(sample[j].utf8)
                    let fast = a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in IntlFormatterEngine.compareASCII(data, a, b) } }
                    let general = IntlFormatterEngine.compareStrings(data, sample[i], sample[j], cache: cache)
                    #expect(fast == general, "locale=\(locale) \(sample[i]) vs \(sample[j]): fast=\(String(describing: fast)) general=\(general)")
                }
            }
        }
    }

    @Test("Long combining mark runs insert U+034F guards and stay fast")
    func splitCombiningMarksGuardsLongRuns() {
        #expect(IntlFormatterEngine.splitCombiningMarks("hello world") == "hello world")
        let shortMarks = "a" + String(repeating: "\u{0301}", count: 256)
        #expect(IntlFormatterEngine.splitCombiningMarks(shortMarks) == shortMarks)
        let longMarks = "a" + String(repeating: "\u{0301}", count: 600)
        let guarded = IntlFormatterEngine.splitCombiningMarks(longMarks)
        let cgjCount = guarded.unicodeScalars.filter { $0.value == 0x034F }.count
        #expect(cgjCount == 2)
        // Comparing two strings with 2,000 alternating combining marks must finish cleanly without quadratic blowup.
        let cache = IntlCache()
        let data = IntlCollatorData(
            locale: "en-US", usage: "sort", sensitivity: "variant", ignorePunctuation: false, numeric: false, caseFirst: "false", collation: "default"
        )
        let a = "a" + String(repeating: "\u{0301}\u{0302}", count: 1000) + "x"
        let b = "a" + String(repeating: "\u{0301}\u{0302}", count: 1000) + "y"
        #expect(IntlFormatterEngine.compareStrings(data, a, b, cache: cache) < 0)
    }

    @Test("The digits of a number are the same as from String(format:)")
    func fixedDigitsMatchFormat() {
        var generator = SeededGenerator(state: 3)
        let modes = ["ceil", "floor", "trunc", "expand", "halfCeil", "halfFloor", "halfTrunc", "halfEven", "halfExpand"]
        for round in 0..<20_000 {
            let magnitude = pow(10.0, Double.random(in: -8...17, using: &generator))
            var value = Double.random(in: 0...1, using: &generator) * magnitude
            if round % 3 == 0 { value = (value * 1000).rounded() / 1000 }
            if round % 50 == 0 { value = [0, 0.5, 1.5, 2.675, 0.005, 999.9995, 1e15, 9_007_199_254_740_991][round / 50 % 8] }
            let maxDigits = Int.random(in: 0...20, using: &generator), minDigits = Int.random(in: 0...maxDigits, using: &generator)
            let mode = modes[round % modes.count]
            let result = IntlFormatterEngine.fixedDigits(value, minDigits: minDigits, maxDigits: maxDigits, mode: mode, increment: 1)
            let text = String(format: "%.\(maxDigits)f", IntlFormatterEngine.roundValue(value, digits: maxDigits, mode: mode))
            var pieces = text.split(separator: ".").map(String.init)
            if pieces.count == 1 { pieces.append("") }
            while pieces[1].count > minDigits && pieces[1].hasSuffix("0") { pieces[1].removeLast() }
            #expect(result.integer == pieces[0] && result.fraction == pieces[1], "\(value) \(minDigits)...\(maxDigits) \(mode)")
        }
    }

    @Test("Date strings of years with a sign, and of all fields with one digit, match Node.js")
    func dateStringsMatchNode() throws {
        let vm = JSVM()
        let result = try vm.evaluate("""
            [0, -1, 1766800000123, 981173106007, -62167219200000, 253402300799999, 253402300800000, 8.64e15, -8.64e15, -2208988800000]
              .map(function (ms) { var d = new Date(ms); return d.toISOString() + " " + JSON.stringify(d); }).join("\\n") + "\\n" +
            [0, 1766800000123, 981173106007, 253402300799999, 253402300800000, 8.64e15, NaN].map(function (ms) { return new Date(ms).toUTCString(); }).join("\\n");
            """)
        #expect(vm.readString(result) == Self.dateStrings)
        // The local strings depend on the time zone of the computer, so compare them with the getters.
        let local = try vm.evaluate("""
            (function () {
              function two(n) { return (n < 10 ? "0" : "") + n; }
              var days = "Sun Mon Tue Wed Thu Fri Sat".split(" "), months = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split(" "), wrong = [];
              for (var i = 0; i < 300; i++) {
                var d = new Date(1e12 + i * 7654321987), offset = Math.abs(d.getTimezoneOffset());
                var date = [days[d.getDay()], months[d.getMonth()], two(d.getDate()), d.getFullYear()].join(" ");
                var time = [two(d.getHours()), two(d.getMinutes()), two(d.getSeconds())].join(":") + " GMT" + (d.getTimezoneOffset() > 0 ? "-" : "+") + two(Math.floor(offset / 60)) + two(offset % 60);
                if (d.toDateString() !== date || d.toTimeString().indexOf(time) !== 0 || String(d).indexOf(date + " " + time) !== 0) wrong.push(String(d));
              }
              return wrong.join("|") + String(new Date(NaN));
            })();
            """)
        #expect(vm.readString(local) == "Invalid Date")
    }

    private static let dateStrings = """
        1970-01-01T00:00:00.000Z "1970-01-01T00:00:00.000Z"
        1969-12-31T23:59:59.999Z "1969-12-31T23:59:59.999Z"
        2025-12-27T01:46:40.123Z "2025-12-27T01:46:40.123Z"
        2001-02-03T04:05:06.007Z "2001-02-03T04:05:06.007Z"
        0000-01-01T00:00:00.000Z "0000-01-01T00:00:00.000Z"
        9999-12-31T23:59:59.999Z "9999-12-31T23:59:59.999Z"
        +010000-01-01T00:00:00.000Z "+010000-01-01T00:00:00.000Z"
        +275760-09-13T00:00:00.000Z "+275760-09-13T00:00:00.000Z"
        -271821-04-20T00:00:00.000Z "-271821-04-20T00:00:00.000Z"
        1900-01-01T00:00:00.000Z "1900-01-01T00:00:00.000Z"
        Thu, 01 Jan 1970 00:00:00 GMT
        Sat, 27 Dec 2025 01:46:40 GMT
        Sat, 03 Feb 2001 04:05:06 GMT
        Fri, 31 Dec 9999 23:59:59 GMT
        Sat, 01 Jan 10000 00:00:00 GMT
        Sat, 13 Sep 275760 00:00:00 GMT
        Invalid Date
        """
}
