import CChamoisABI
import ChamoisCore

// Builtins that make a string from the WTF-8 bytes of other strings. A Swift `String` cannot hold a
// lone surrogate, so a builtin that converts to `String` changes one half of a surrogate pair to
// U+FFFD (`"😀".split("").join("")`).

/// The bytes of a string that a builtin makes from parts.
struct WTF8Builder {
    private(set) var bytes: [UInt8] = []

    mutating func reserveCapacity(_ count: Int) { bytes.reserveCapacity(count) }

    /// Adds the bytes of a part. A high surrogate at the end and a low surrogate at the start of the
    /// part become one code point, so that equal strings have equal bytes.
    mutating func append(_ part: UnsafeBufferPointer<UInt8>) {
        guard part.count >= 3, part[0] == 0xED, part[1] >= 0xB0, bytes.count >= 3 else {
            bytes.append(contentsOf: part)
            return
        }
        let end = bytes.count
        guard bytes[end - 3] == 0xED, bytes[end - 2] >= 0xA0, bytes[end - 2] <= 0xAF else {
            bytes.append(contentsOf: part)
            return
        }
        // The payload of a half is the low 10 bits of its code unit.
        let high = (UInt32(bytes[end - 2] & 0x0F) << 6) | UInt32(bytes[end - 1] & 0x3F)
        let low = (UInt32(part[1] & 0x0F) << 6) | UInt32(part[2] & 0x3F)
        let codePoint = 0x10000 + (high << 10) + low
        bytes.removeLast(3)
        bytes.append(UInt8(0xF0 | (codePoint >> 18)))
        bytes.append(UInt8(0x80 | ((codePoint >> 12) & 0x3F)))
        bytes.append(UInt8(0x80 | ((codePoint >> 6) & 0x3F)))
        bytes.append(UInt8(0x80 | (codePoint & 0x3F)))
        bytes.append(contentsOf: part[3...])
    }

    mutating func append(_ text: String) {
        var text = text
        text.withUTF8 { append($0) }
    }

    /// Adds the digits of `value` (0 or more), with zeros before them up to `width` digits.
    mutating func append(_ value: Int64, width: Int) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 20) { buffer in
            var start = 20
            var rest = value
            repeat {
                start -= 1
                buffer[start] = UInt8(0x30 + rest % 10)
                rest /= 10
            } while rest > 0
            while 20 - start < width {
                start -= 1
                buffer[start] = 0x30
            }
            bytes.append(contentsOf: buffer[start...])
        }
    }
}

extension JSVM {
    /// Adds ToString(`val`) to `out`. This makes a cell only when `val` is an object (its
    /// `toString` can run JavaScript code).
    func appendString(of val: JSValue, to out: inout WTF8Builder) throws {
        if val.isString && !isSymbolValue(val) {
            if let bytes = readStringBytes(val) { out.append(bytes) }
        } else if let number = val.asNumber {
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 36) { buffer in
                let count = Int(chamois_ecma_number_to_ascii(number, buffer.baseAddress!))
                out.append(UnsafeBufferPointer(rebasing: buffer[..<count]))
            }
        } else if val.isObject || val.isClosure {
            try appendString(of: toPrimitiveThrowing(val, hint: .string), to: &out)
        } else {
            out.append(try toJSString(val))
        }
    }

    /// Is `key` the `length` or the index of a code unit of the primitive string `val`? No code can delete these.
    func isOwnStringProperty(_ val: JSValue, key: String) -> Bool {
        guard val.isString, !isSymbolValue(val), let ptr = val.asPtr else { return false }
        if key == "length" { return true }
        guard let index = UInt32(key), String(index) == key else { return false }
        syncFromC()
        return index < ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw)
    }

    func allocString(_ builder: WTF8Builder) throws -> JSValue {
        try builder.bytes.withUnsafeBufferPointer { try allocStringInline(bytes: $0) }
    }

    /// The bytes `range` of the string at `tempRoot(at: rootIdx)` as a string.
    func allocSubstring(rootIdx: Int, range: Range<Int>) throws -> JSValue {
        if isAsciiString(tempRoot(at: rootIdx)) {
            return try allocAsciiSubstring(rootIdx: rootIdx, start: range.lowerBound, len: range.count)
        }
        guard let bytes = readStringBytes(tempRoot(at: rootIdx)) else { return try allocString("") }
        // The allocation can run a GC, which can move the source bytes. So copy them first.
        return try Array(bytes[range]).withUnsafeBufferPointer { try allocStringInline(bytes: $0) }
    }

    /// `String.prototype.trim`, `trimStart`, and `trimEnd` for ToString(`val`).
    func trimmedString(_ val: JSValue, start: Bool, end: Bool) throws -> JSValue {
        let mark = pushTempRoot(try toJSStringValue(val))
        defer { popTempRoots(to: mark) }
        guard let bytes = readStringBytes(tempRoot(at: mark)) else { return try allocString("") }
        var low = 0, high = bytes.count
        while start, low < high {
            let size = Self.whitespaceSize(in: bytes, at: low)
            if size == 0 { break }
            low += size
        }
        while end, low < high {
            // No byte of a code point of two or three bytes is the first byte of a different one.
            if Self.whitespaceSize(in: bytes, at: high - 1) == 1 {
                high -= 1
            } else if high - low >= 2, Self.whitespaceSize(in: bytes, at: high - 2) == 2 {
                high -= 2
            } else if high - low >= 3, Self.whitespaceSize(in: bytes, at: high - 3) == 3 {
                high -= 3
            } else {
                break
            }
        }
        if low == 0 && high == bytes.count { return tempRoot(at: mark) }
        return try allocSubstring(rootIdx: mark, range: low..<high)
    }

    /// The number of bytes of the white space or line terminator (`isJSWhitespace`) that starts at
    /// `pos`, or 0 when a different code point starts there.
    private static func whitespaceSize(in bytes: UnsafeBufferPointer<UInt8>, at pos: Int) -> Int {
        let b0 = bytes[pos]
        if b0 < 0x80 { return b0 == 0x20 || (b0 >= 0x09 && b0 <= 0x0D) ? 1 : 0 }
        guard pos + 1 < bytes.count else { return 0 }
        let b1 = bytes[pos + 1]
        if b0 == 0xC2 { return b1 == 0xA0 ? 2 : 0 }
        guard b0 >= 0xE1, b0 <= 0xEF, pos + 2 < bytes.count else { return 0 }
        let codePoint = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(bytes[pos + 2] & 0x3F)
        guard let scalar = Unicode.Scalar(codePoint) else { return 0 }
        return isJSWhitespace(scalar) ? 3 : 0
    }

    /// ToString(`val`) with `transform` applied. When the string has lone surrogates, `transform`
    /// gets each part between them, and the surrogates stay as they are.
    func mapString(_ val: JSValue, _ transform: (String) -> String) throws -> JSValue {
        let string = try toJSStringValue(val)
        guard let bytes = readStringBytes(string) else { return try allocString("") }
        var surrogate = Self.nextSurrogate(in: bytes, from: 0)
        if surrogate == bytes.count { return try allocString(transform(String(decoding: bytes, as: UTF8.self))) }
        var out = WTF8Builder()
        var pos = 0
        while pos < bytes.count {
            if pos < surrogate {
                out.append(transform(String(decoding: bytes[pos..<surrogate], as: UTF8.self)))
                pos = surrogate
            } else {
                out.append(UnsafeBufferPointer(rebasing: bytes[pos..<(pos + 3)]))
                pos += 3
                surrogate = Self.nextSurrogate(in: bytes, from: pos)
            }
        }
        return try allocString(out)
    }

    /// The position of the first lone surrogate (three bytes) at or after `pos`, or the byte count.
    private static func nextSurrogate(in bytes: UnsafeBufferPointer<UInt8>, from pos: Int) -> Int {
        var i = pos
        while i + 2 < bytes.count {
            if bytes[i] == 0xED && bytes[i + 1] >= 0xA0 { return i }
            i += 1
        }
        return bytes.count
    }
}
