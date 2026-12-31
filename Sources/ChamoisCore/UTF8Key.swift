import CChamoisABI

/// A key for sets and dictionaries that compares the UTF-8 bytes of strings. `String` is not a correct
/// key for JavaScript strings: Swift says that "\u{e9}" and "e\u{301}" are equal (canonical equivalence).
/// @ref LLP 0001#string-keys -- never use String as a key for JavaScript strings
public struct UTF8Key: Hashable, Sendable {
    public let value: String

    @inlinable
    public init(_ value: String) { self.value = value }

    @inlinable
    public static func == (lhs: UTF8Key, rhs: UTF8Key) -> Bool {
        var a = lhs.value, b = rhs.value
        return a.withUTF8 { x in
            b.withUTF8 { y in x.count == y.count && (x.isEmpty || memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0) }
        }
    }

    @inlinable
    public func hash(into hasher: inout Hasher) {
        var copy = value
        copy.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}
