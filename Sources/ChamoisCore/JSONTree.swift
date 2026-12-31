// @ref LLP 0006#program-start -- The runtime does not use Foundation, because Foundation takes a third of the start time
import CChamoisABI

/// JSON text as a tree of Swift values, for the messages of the inspector, CPU profiles, and the manifest of `chamois
/// build`. JavaScript code uses `JSON.c`, not this type.
///
/// An object is a `[String: Any]`, an array is an `[Any]`, and null is `JSONTree.Null`. A number without a fraction that an
/// `Int` can hold is an `Int`, and a different number is a `Double`.
@_spi(ChamoisInternal)
public enum JSONTree {
    public struct Null: Sendable, Equatable {
        public init() {}
    }

    public struct SyntaxError: Error, CustomStringConvertible {
        public let position: Int
        public var description: String { "invalid JSON at position \(position)" }
    }

    // MARK: Write

    /// The JSON text of a tree. A value of a different type is null.
    public static func bytes(_ value: Any, isPretty: Bool = false, sortsKeys: Bool = true) -> [UInt8] {
        var writer = Writer(isPretty: isPretty, sortsKeys: sortsKeys)
        writer.write(value, depth: 0)
        return writer.out
    }

    public static func text(_ value: Any, isPretty: Bool = false, sortsKeys: Bool = true) -> String {
        String(decoding: bytes(value, isPretty: isPretty, sortsKeys: sortsKeys), as: UTF8.self)
    }

    private struct Writer {
        let isPretty: Bool
        let sortsKeys: Bool
        var out: [UInt8] = []

        init(isPretty: Bool, sortsKeys: Bool) {
            self.isPretty = isPretty
            self.sortsKeys = sortsKeys
        }

        mutating func write(_ value: Any, depth: Int) {
            switch value {
            case let value as String: write(string: value)
            case let value as Bool: out.append(contentsOf: (value ? "true" : "false").utf8)
            case let value as Double: out.append(contentsOf: (value.isFinite ? number(value) : "null").utf8)
            case let value as any BinaryInteger: out.append(contentsOf: String(value).utf8)
            case let value as [String: Any]:
                let entries = sortsKeys ? value.sorted { $0.key < $1.key } : Array(value)
                write(list: entries, open: "{", close: "}", depth: depth) { writer, entry in
                    writer.write(string: entry.key)
                    writer.out.append(contentsOf: (writer.isPretty ? " : " : ":").utf8)
                    writer.write(entry.value, depth: depth + 1)
                }
            case let value as [Any]:
                write(list: value, open: "[", close: "]", depth: depth) { $0.write($1, depth: depth + 1) }
            case let value as Any?:
                if let value, !(value is Null) { write(value, depth: depth) } else { out.append(contentsOf: "null".utf8) }
            }
        }

        private func number(_ value: Double) -> String {
            value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : "\(value)"
        }

        private mutating func write<Item>(list: [Item], open: String, close: String, depth: Int, _ writeItem: (inout Writer, Item) -> Void) {
            out.append(contentsOf: open.utf8)
            for (index, item) in list.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                newLine(depth: depth + 1)
                writeItem(&self, item)
            }
            if !list.isEmpty { newLine(depth: depth) }
            out.append(contentsOf: close.utf8)
        }

        private mutating func newLine(depth: Int) {
            guard isPretty else { return }
            out.append(UInt8(ascii: "\n"))
            out.append(contentsOf: repeatElement(UInt8(ascii: " "), count: 2 * depth))
        }

        private mutating func write(string: String) {
            out.append(UInt8(ascii: "\""))
            for byte in string.utf8 {
                switch byte {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"): out.append(contentsOf: [UInt8(ascii: "\\"), byte])
                case UInt8(ascii: "\n"): out.append(contentsOf: "\\n".utf8)
                case UInt8(ascii: "\r"): out.append(contentsOf: "\\r".utf8)
                case UInt8(ascii: "\t"): out.append(contentsOf: "\\t".utf8)
                case 0..<0x20: out.append(contentsOf: ("\\u" + hexText(byte, digits: 4)).utf8)
                default: out.append(byte)
                }
            }
            out.append(UInt8(ascii: "\""))
        }
    }

    // MARK: Read

    public static func parse(_ text: String) throws -> Any { try parse(Array(text.utf8)) }

    public static func parse(_ bytes: [UInt8]) throws -> Any {
        var reader = Reader(bytes: bytes)
        reader.skipSpaces()
        let value = try reader.value(depth: 0)
        reader.skipSpaces()
        guard reader.position == bytes.count else { throw reader.error }
        return value
    }

    private struct Reader {
        let bytes: [UInt8]
        var position = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var error: SyntaxError { SyntaxError(position: position) }
        var next: UInt8? { position < bytes.count ? bytes[position] : nil }

        mutating func skipSpaces() {
            while let byte = next, byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 { position += 1 }
        }

        mutating func take(_ text: StaticString) -> Bool {
            let end = position + text.utf8CodeUnitCount
            guard end <= bytes.count, bytes[position..<end].elementsEqual(UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount)) else {
                return false
            }
            position = end
            return true
        }

        mutating func value(depth: Int) throws -> Any {
            guard depth < 512 else { throw error }
            switch next {
            case UInt8(ascii: "{"):
                position += 1
                var object: [String: Any] = [:]
                try list(until: "}") { reader in
                    let key = try reader.string()
                    reader.skipSpaces()
                    guard reader.take(":") else { throw reader.error }
                    reader.skipSpaces()
                    object[key] = try reader.value(depth: depth + 1)
                }
                return object
            case UInt8(ascii: "["):
                position += 1
                var array: [Any] = []
                try list(until: "]") { array.append(try $0.value(depth: depth + 1)) }
                return array
            case UInt8(ascii: "\""): return try string()
            case UInt8(ascii: "t") where take("true"): return true
            case UInt8(ascii: "f") where take("false"): return false
            case UInt8(ascii: "n") where take("null"): return Null()
            default: return try number()
            }
        }

        private mutating func list(until end: StaticString, _ item: (inout Reader) throws -> Void) throws {
            skipSpaces()
            if take(end) { return }
            while true {
                skipSpaces()
                try item(&self)
                skipSpaces()
                if take(end) { return }
                guard take(",") else { throw error }
            }
        }

        private mutating func number() throws -> Any {
            let start = position
            var isInteger = true
            _ = take("-")
            let digits = position
            while let byte = next {
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): break
                case UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"), UInt8(ascii: "+"), UInt8(ascii: "-"): isInteger = false
                default:
                    return try number(from: start, digits: digits, isInteger: isInteger)
                }
                position += 1
            }
            return try number(from: start, digits: digits, isInteger: isInteger)
        }

        private func number(from start: Int, digits: Int, isInteger: Bool) throws -> Any {
            let text = String(decoding: bytes[start..<position], as: UTF8.self)
            let hasZeroFirst = position - digits > 1 && bytes[digits] == UInt8(ascii: "0") && (48...57).contains(bytes[digits + 1])
            guard digits < position, (48...57).contains(bytes[digits]), !hasZeroFirst, bytes[position - 1] != UInt8(ascii: ".") else { throw error }
            if isInteger, let value = Int(text) { return value }
            guard let value = Double(text) else { throw error }
            return value
        }

        private mutating func string() throws -> String {
            guard take("\"") else { throw error }
            var out: [UInt8] = []
            var start = position
            while let byte = next {
                switch byte {
                case UInt8(ascii: "\""):
                    out.append(contentsOf: bytes[start..<position])
                    position += 1
                    return String(decoding: out, as: UTF8.self)
                case UInt8(ascii: "\\"):
                    out.append(contentsOf: bytes[start..<position])
                    position += 1
                    try escape(&out)
                    start = position
                case 0..<0x20: throw error
                default: position += 1
                }
            }
            throw error
        }

        private mutating func escape(_ out: inout [UInt8]) throws {
            guard let byte = next else { throw error }
            position += 1
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(byte)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "u"):
                var unit = try hexUnit()
                if (0xD800..<0xDC00).contains(unit), take("\\u") {
                    let low = try hexUnit()
                    if (0xDC00..<0xE000).contains(low) {
                        unit = 0x10000 + (unit - 0xD800) << 10 + (low - 0xDC00)
                    } else {
                        out.append(contentsOf: "\u{FFFD}".utf8)
                        unit = low
                    }
                }
                out.append(contentsOf: String(Unicode.Scalar(unit) ?? "\u{FFFD}").utf8)
            default: throw error
            }
        }

        private mutating func hexUnit() throws -> UInt32 {
            guard position + 4 <= bytes.count, let value = UInt32(String(decoding: bytes[position..<position + 4], as: UTF8.self), radix: 16),
                  bytes[position] != UInt8(ascii: "+"), bytes[position] != UInt8(ascii: "-") else { throw error }
            position += 4
            return value
        }
    }
}
