// @ref LLP 0001#regexp-tiers -- ICU runs only the patterns that ch_re_compile refuses, and matches that reach its limits
import CChamoisABI
#if !canImport(Darwin) && !os(Android)
import Foundation
#endif

/// The place of a match or of a capture in a string, in UTF-16 units.
@_spi(ChamoisInternal)
public struct RegExpSpan: Sendable {
    public let location: Int
    public let length: Int

    /// The place of a capture that did not take part in the match.
    static let missing = RegExpSpan(location: -1, length: 0)
    public var isMissing: Bool { location < 0 }
}

/// A match with the places of all captures. Group 0 is the complete match.
@_spi(ChamoisInternal)
public struct ICUMatch: Sendable {
    let spans: [RegExpSpan]

    public var range: RegExpSpan { spans[0] }
    public var numberOfRanges: Int { spans.count }
    public func range(at group: Int) -> RegExpSpan { spans[group] }
}

/// A string in the form that ICU reads.
@_spi(ChamoisInternal)
public struct ICUText {
    /// Take the text of a match from these units.
    public let units: [UInt16]
    #if !canImport(Darwin) && !os(Android)
    /// It has U+FFFD for each lone surrogate. The positions are the same as in `units`.
    let string: String
    #endif

    public init(_ units: [UInt16]) {
        self.units = units
        #if !canImport(Darwin) && !os(Android)
        string = units.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return "" }
            return NSString(characters: base, length: buffer.count) as String
        }
        #endif
    }

    public var count: Int { units.count }
}

/// A pattern that ICU runs. Apple platforms use system `libicucore`, Android uses ART's ICU-backed
/// `java.util.regex.Pattern` via JNI, and Linux/Windows use Foundation's ICU.
/// Only one thread at a time can use an object, as for the VM that owns it.
@_spi(ChamoisInternal)
public final class ICURegExp {
    #if canImport(Darwin) || os(Android)
    private let handle: OpaquePointer
    private let groups: Int

    /// Returns nil when ICU does not accept the pattern.
    init?(pattern: String, flags: JSRegExpFlags) {
        let units = Array(pattern.utf16)
        guard let handle = ch_icu_re_open(units, Int32(units.count), flags.contains(.ignoreCase) ? 1 : 0, flags.contains(.multiline) ? 1 : 0) else {
            return nil
        }
        self.handle = handle
        groups = Int(ch_icu_re_group_count(handle)) + 1
    }

    deinit { ch_icu_re_close(handle) }

    /// The first match at `start` or after it, or only at `start` when the pattern is sticky.
    public func firstMatch(in text: ICUText, from start: Int, sticky: Bool) -> ICUMatch? {
        let spans = [Int32](unsafeUninitializedCapacity: 2 * groups) { buffer, count in
            let found = ch_icu_re_match(
                handle, text.units, Int32(text.units.count), Int32(start), sticky ? 1 : 0, buffer.baseAddress, Int32(groups))
            count = found != 0 ? 2 * groups : 0
        }
        if spans.isEmpty { return nil }
        return ICUMatch(spans: (0..<groups).map { group in
            let first = Int(spans[2 * group]), end = Int(spans[2 * group + 1])
            return first < 0 ? .missing : RegExpSpan(location: first, length: end - first)
        })
    }
    #else
    private let expression: NSRegularExpression

    /// Returns nil when ICU does not accept the pattern.
    init?(pattern: String, flags: JSRegExpFlags) {
        var options: NSRegularExpression.Options = []
        if flags.contains(.ignoreCase) { options.insert(.caseInsensitive) }
        if flags.contains(.multiline) { options.insert(.anchorsMatchLines) }
        guard let expression = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        self.expression = expression
    }

    /// The first match at `start` or after it, or only at `start` when the pattern is sticky.
    public func firstMatch(in text: ICUText, from start: Int, sticky: Bool) -> ICUMatch? {
        var options: NSRegularExpression.MatchingOptions = [.withTransparentBounds, .withoutAnchoringBounds]
        if sticky { options.insert(.anchored) }
        let range = NSRange(location: start, length: text.count - start)
        guard let match = expression.firstMatch(in: text.string, options: options, range: range),
              !sticky || match.range.location == start else { return nil }
        return ICUMatch(spans: (0..<match.numberOfRanges).map { group in
            let span = match.range(at: group)
            return span.location == NSNotFound ? .missing : RegExpSpan(location: span.location, length: span.length)
        })
    }
    #endif
}
