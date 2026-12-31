// @ref LLP 0006#program-start -- The runtime does not use Foundation, because Foundation takes a third of the start time
import CChamoisABI

/// The hexadecimal digits of a number, with zeros before it up to `digits` digits.
@_spi(ChamoisInternal)
public func hexText<T: BinaryInteger>(_ value: T, digits: Int, uppercase: Bool = false) -> String {
    let text = String(value, radix: 16, uppercase: uppercase)
    return text.utf8.count >= digits ? text : String(repeating: "0", count: digits - text.utf8.count) + text
}

/// A number with a fixed count of decimals, as `printf("%.*f")` writes it.
@_spi(ChamoisInternal)
public func fixedText(_ value: Double, decimals: Int) -> String {
    // 309 digits before the point, the sign, the point, and the zero at the end.
    let capacity = 320 + max(0, decimals)
    return String(unsafeUninitializedCapacity: capacity) { buffer in
        buffer.withMemoryRebound(to: CChar.self) { Int(ch_format_fixed(value, Int32(decimals), $0.baseAddress, capacity)) }
    }
}

@_spi(ChamoisInternal)
public extension Unicode.Scalar {
    /// A space or a tab: the characters of the general category Zs, and U+0009.
    var isSpaceOrTab: Bool {
        value < 0x80 ? value == 0x20 || value == 0x09 : properties.generalCategory == .spaceSeparator
    }

    /// A character that ends a line: U+000A to U+000D, U+0085, U+2028, and U+2029.
    var endsLine: Bool {
        (0x0A...0x0D).contains(value) || value == 0x85 || value == 0x2028 || value == 0x2029
    }
}

@_spi(ChamoisInternal)
public extension StringProtocol {
    /// The text without the characters at both ends for which `isRemoved` is true.
    func trimmed(where isRemoved: (Unicode.Scalar) -> Bool) -> String {
        let scalars = unicodeScalars
        guard let first = scalars.firstIndex(where: { !isRemoved($0) }) else { return "" }
        var end = scalars.endIndex
        while end > first {
            let previous = scalars.index(before: end)
            guard isRemoved(scalars[previous]) else { break }
            end = previous
        }
        return String(self[first..<end])
    }

    /// The text without spaces and tabs at both ends.
    func trimmedSpaces() -> String { trimmed { $0.isSpaceOrTab } }

    /// The text without spaces, tabs, and ends of lines at both ends.
    func trimmedSpacesAndLines() -> String { trimmed { $0.isSpaceOrTab || $0.endsLine } }

    /// The text with `new` in place of each `old`, which must not be empty. It compares the characters exactly:
    /// `e` with a combining accent is not equal to `é`.
    func replacingText(_ old: StaticString, with new: String) -> String {
        old.withUTF8Buffer { replacingBytes($0, with: new) }
    }

    func replacingText(_ old: String, with new: String) -> String {
        var old = old
        return old.withUTF8 { replacingBytes($0, with: new) }
    }

    private func replacingBytes(_ old: UnsafeBufferPointer<UInt8>, with new: String) -> String {
        var text = String(self)
        return text.withUTF8 { bytes -> String? in
            guard let base = bytes.baseAddress, let pattern = old.baseAddress, !old.isEmpty else { return nil }
            var result: [UInt8] = []
            var position = 0
            while let match = ch_memmem(base + position, bytes.count - position, pattern, old.count) {
                let found = match.assumingMemoryBound(to: UInt8.self) - base
                if result.isEmpty { result.reserveCapacity(bytes.count + new.utf8.count) }
                result.append(contentsOf: bytes[position..<found])
                result.append(contentsOf: new.utf8)
                position = found + old.count
            }
            if position == 0 { return nil }
            result.append(contentsOf: bytes[position...])
            return String(decoding: result, as: UTF8.self)
        } ?? text
    }

    /// The parts of the text between the separators, which must not be empty.
    func splitText(_ separator: String) -> [String] {
        var text = String(self), separator = separator
        return text.withUTF8 { bytes in
            separator.withUTF8 { pattern in
                guard let base = bytes.baseAddress, let patternBase = pattern.baseAddress, !pattern.isEmpty else {
                    return [String(decoding: bytes, as: UTF8.self)]
                }
                var parts: [String] = []
                var position = 0
                while let match = ch_memmem(base + position, bytes.count - position, patternBase, pattern.count) {
                    let found = match.assumingMemoryBound(to: UInt8.self) - base
                    parts.append(String(decoding: bytes[position..<found], as: UTF8.self))
                    position = found + pattern.count
                }
                parts.append(String(decoding: bytes[position...], as: UTF8.self))
                return parts
            }
        }
    }

    /// True when the text contains `part`. It compares the characters exactly.
    func containsText(_ part: String) -> Bool {
        var text = String(self), part = part
        return text.withUTF8 { bytes in
            part.withUTF8 { ch_memmem(bytes.baseAddress, bytes.count, $0.baseAddress, $0.count) != nil }
        }
    }
}

/// Base64 with the alphabet `+/` and with `=` at the end.
@_spi(ChamoisInternal)
public enum Base64 {
    public static func encode<Bytes: Collection>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var text: [UInt8] = []
        text.reserveCapacity((bytes.count + 2) / 3 * 4)
        var bits: UInt32 = 0
        var count = 0
        for byte in bytes {
            bits = bits << 8 | UInt32(byte)
            count += 1
            if count == 3 {
                for shift in [18, 12, 6, 0] as [UInt32] { text.append(alphabet[Int(bits >> shift & 63)]) }
                bits = 0
                count = 0
            }
        }
        if count > 0 {
            bits <<= UInt32(8 * (3 - count))
            for shift in ([18, 12, 6] as [UInt32]).prefix(count + 1) { text.append(alphabet[Int(bits >> shift & 63)]) }
            text.append(contentsOf: repeatElement(UInt8(ascii: "="), count: 3 - count))
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// Returns nil for text that is not Base64 with a complete last group.
    public static func decode<Text: Collection>(_ text: Text) -> [UInt8]? where Text.Element == UInt8 {
        guard text.count % 4 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.count / 4 * 3)
        var bits: UInt32 = 0
        var count = 0
        var padding = 0
        for character in text {
            let value: UInt32
            switch character {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): value = UInt32(character) - 65
            case UInt8(ascii: "a")...UInt8(ascii: "z"): value = UInt32(character) - 71
            case UInt8(ascii: "0")...UInt8(ascii: "9"): value = UInt32(character) + 4
            case UInt8(ascii: "+"): value = 62
            case UInt8(ascii: "/"): value = 63
            case UInt8(ascii: "="):
                padding += 1
                count += 1
                bits <<= 6
                guard padding <= 2, count > 2 else { return nil }
                if count == 4 {
                    bytes.append(UInt8(truncatingIfNeeded: bits >> 16))
                    if padding == 1 { bytes.append(UInt8(truncatingIfNeeded: bits >> 8)) }
                }
                continue
            default: return nil
            }
            guard padding == 0 else { return nil }
            bits = bits << 6 | value
            count += 1
            if count == 4 {
                bytes.append(UInt8(truncatingIfNeeded: bits >> 16))
                bytes.append(UInt8(truncatingIfNeeded: bits >> 8))
                bytes.append(UInt8(truncatingIfNeeded: bits))
                bits = 0
                count = 0
            }
        }
        return bytes
    }
}
