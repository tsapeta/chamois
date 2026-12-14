import CChamoisABI

/// 8-byte-aligned 32-bit compressed offset inside a VM's contiguous heap cage.
public struct HeapPtr32: Equatable, Hashable, Comparable, Sendable, BitwiseCopyable {
    public let raw: UInt32

    public static let null = HeapPtr32(unchecked: 0)

    @inline(__always)
    public init(_ offset: UInt32) {
        precondition((offset & 7) == 0, "HeapPtr32 offset must be 8-byte aligned")
        self.raw = offset
    }

    @inline(__always)
    public init(unchecked offset: UInt32) {
        assert((offset & 7) == 0, "HeapPtr32 offset must be 8-byte aligned")
        self.raw = offset
    }

    @inline(__always)
    public var isNull: Bool { raw == 0 }

    @inline(__always)
    public static func < (lhs: HeapPtr32, rhs: HeapPtr32) -> Bool {
        lhs.raw < rhs.raw
    }
}

/// Unforgeable 32-bit host capability / host object identifier owned by Swift.
public struct HostCap: Equatable, Hashable, Sendable, BitwiseCopyable {
    public let raw: UInt32

    @inline(__always)
    public init(_ raw: UInt32) {
        self.raw = raw
    }
}

/// 64-bit NaN-boxed JS register value (layout locked to `DispatchABI.h`).
public struct JSValue: Equatable, Hashable, Sendable, BitwiseCopyable {
    public var raw: UInt64

    public static let empty = JSValue(raw: CH_ETAG_EMPTY)
    public static let undefined = JSValue(raw: CH_ETAG_UNDEFINED)
    public static let null = JSValue(raw: CH_ETAG_NULL)
    public static let `false` = JSValue(raw: CH_ETAG_FALSE)
    public static let `true` = JSValue(raw: CH_ETAG_TRUE)
    public static let nan = JSValue(raw: CH_CANONICAL_NAN_BITS)

    @inline(__always)
    public init(raw: UInt64) {
        self.raw = raw
    }

    @inline(__always)
    public static func number(_ n: Double) -> JSValue {
        if n.isNaN {
            return .nan
        }
        return JSValue(raw: n.bitPattern)
    }

    @inline(__always)
    public static func int(_ n: Int32) -> JSValue {
        JSValue(raw: Double(n).bitPattern)
    }

    @inline(__always)
    public static func bool(_ b: Bool) -> JSValue {
        b ? .true : .false
    }

    @inline(__always)
    public static func hostCap(_ cap: HostCap) -> JSValue {
        JSValue(raw: CH_ETAG_HOST_CAP | UInt64(cap.raw))
    }

    @inline(__always)
    public static func string(_ ptr: HeapPtr32) -> JSValue {
        JSValue(raw: CH_PTAG_STRING | UInt64(ptr.raw))
    }

    @inline(__always)
    public static func closure(_ ptr: HeapPtr32) -> JSValue {
        JSValue(raw: CH_PTAG_CLOSURE | UInt64(ptr.raw))
    }

    @inline(__always)
    public static func object(_ ptr: HeapPtr32) -> JSValue {
        JSValue(raw: CH_PTAG_OBJECT | UInt64(ptr.raw))
    }

    @inline(__always)
    public static func cell(_ ptr: HeapPtr32) -> JSValue {
        JSValue(raw: CH_PTAG_CELL | UInt64(ptr.raw))
    }

    @inline(__always)
    public var isNumber: Bool { raw < CH_FIRST_TAG_BITS }

    @inline(__always)
    public var isUndefined: Bool { raw == CH_ETAG_UNDEFINED }

    @inline(__always)
    public var isNull: Bool { raw == CH_ETAG_NULL }

    @inline(__always)
    public var isEmpty: Bool { raw == CH_ETAG_EMPTY }

    @inline(__always)
    public var isBool: Bool { (raw & CH_ETAG_MASK) == CH_ETAG_BOOL }

    @inline(__always)
    public var isHostCap: Bool { (raw & CH_ETAG_MASK) == CH_ETAG_HOST_CAP }

    @inline(__always)
    public var isString: Bool { (raw & CH_PTAG_MASK) == CH_PTAG_STRING }

    @inline(__always)
    public var isClosure: Bool { (raw & CH_PTAG_MASK) == CH_PTAG_CLOSURE }

    @inline(__always)
    public var isObject: Bool { (raw & CH_PTAG_MASK) == CH_PTAG_OBJECT }

    @inline(__always)
    public var isCell: Bool { (raw & CH_PTAG_MASK) == CH_PTAG_CELL }

    @inline(__always)
    public var isHeapPtr: Bool { raw >= CH_FIRST_PTR_BITS }

    @inline(__always)
    public var asNumber: Double? {
        isNumber ? Double(bitPattern: raw) : nil
    }

    @inline(__always)
    public var asBool: Bool? {
        isBool ? ((raw & 1) != 0) : nil
    }

    @inline(__always)
    public var asHostCap: HostCap? {
        isHostCap ? HostCap(UInt32(truncatingIfNeeded: raw)) : nil
    }

    @inline(__always)
    public var asPtr: HeapPtr32? {
        isHeapPtr ? HeapPtr32(unchecked: UInt32(truncatingIfNeeded: raw)) : nil
    }

    @inline(__always)
    public func withReplacedPtr(_ newPtr: HeapPtr32) -> JSValue {
        JSValue(raw: (raw & CH_PTAG_MASK) | UInt64(newPtr.raw))
    }
}

extension JSValue: CustomStringConvertible {
    public var description: String {
        if let d = asNumber {
            if d.isNaN { return "NaN" }
            if d.isInfinite { return d.sign == .minus ? "-Infinity" : "Infinity" }
            if d == 0 { return d.sign == .minus ? "-0" : "0" }
            if d.rounded(.towardZero) == d && d >= -9_007_199_254_740_991 && d <= 9_007_199_254_740_991 {
                return String(Int64(d))
            }
            return String(d)
        }
        if isUndefined { return "undefined" }
        if isNull { return "null" }
        if let b = asBool { return b ? "true" : "false" }
        if isEmpty { return "<empty>" }
        if let cap = asHostCap { return "<hostCap:\(cap.raw)>" }
        if isString, let p = asPtr { return "<string@\(p.raw)>" }
        if isClosure, let p = asPtr { return "<function@\(p.raw)>" }
        if isObject, let p = asPtr { return "<object@\(p.raw)>" }
        if isCell, let p = asPtr { return "<cell@\(p.raw)>" }
        return "JSValue(raw: \(raw))"
    }
}

/// 32-bit compressed heap slot value (layout locked to `DispatchABI.h`).
public struct SmallValue: Equatable, Hashable, Sendable, BitwiseCopyable {
    public var raw: UInt32

    public static let empty = SmallValue(raw: CH_SV_EMPTY)
    public static let undefined = SmallValue(raw: CH_SV_UNDEFINED)
    public static let null = SmallValue(raw: CH_SV_NULL)
    public static let `false` = SmallValue(raw: CH_SV_FALSE)
    public static let `true` = SmallValue(raw: CH_SV_TRUE)

    @inline(__always)
    public init(raw: UInt32) {
        self.raw = raw
    }

    @inline(__always)
    public static func smi(_ n: Int32) -> SmallValue? {
        if n >= -268_435_456 && n <= 268_435_455 {
            return SmallValue(raw: (UInt32(bitPattern: n) << 3) | CH_STAG_SMI)
        }
        return nil
    }

    @inline(__always)
    public static func object(_ ptr: HeapPtr32) -> SmallValue {
        SmallValue(raw: ptr.raw | CH_STAG_OBJECT)
    }

    @inline(__always)
    public static func string(_ ptr: HeapPtr32) -> SmallValue {
        SmallValue(raw: ptr.raw | CH_STAG_STRING)
    }

    @inline(__always)
    public static func boxedDouble(_ ptr: HeapPtr32) -> SmallValue {
        SmallValue(raw: ptr.raw | CH_STAG_BOXED_DOUBLE)
    }

    @inline(__always)
    public static func closure(_ ptr: HeapPtr32) -> SmallValue {
        SmallValue(raw: ptr.raw | CH_STAG_CLOSURE)
    }

    @inline(__always)
    public static func cell(_ ptr: HeapPtr32) -> SmallValue {
        SmallValue(raw: ptr.raw | CH_STAG_CELL)
    }

    @inline(__always)
    public static func hostCap(_ cap: HostCap) -> SmallValue {
        SmallValue(raw: (cap.raw << 3) | CH_STAG_HOST_CAP)
    }

    @inline(__always)
    public var tag: UInt32 { raw & CH_STAG_MASK }

    @inline(__always)
    public var isHeapPtr: Bool {
        let t = tag
        return t == CH_STAG_OBJECT || t == CH_STAG_STRING ||
               t == CH_STAG_BOXED_DOUBLE || t == CH_STAG_CLOSURE ||
               t == CH_STAG_CELL
    }

    @inline(__always)
    public var asPtr: HeapPtr32? {
        isHeapPtr ? HeapPtr32(unchecked: raw & ~7) : nil
    }

    @inline(__always)
    public func withReplacedPtr(_ newPtr: HeapPtr32) -> SmallValue {
        SmallValue(raw: newPtr.raw | tag)
    }
}

@inline(__always)
public func align8(_ n: Int) -> Int {
    (n + 7) & ~7
}

@inline(__always)
public func fnv1a32(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
    var h: UInt32 = 2_166_136_261
    for b in bytes {
        h ^= UInt32(b)
        h = h &* 16_777_619
    }
    return h
}

@inline(__always)
public func fnv1a64(_ bytes: [UInt8]) -> UInt64 {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in bytes {
        h ^= UInt64(b)
        h = h &* 0x0000_0100_0000_01b3
    }
    return h
}
