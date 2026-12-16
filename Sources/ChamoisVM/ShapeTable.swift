import CChamoisABI
import Foundation

/// Compact flat UTF-8 atom table with zero-allocation byte-slice lookup and open-addressed FNV-1a hashing.
public final class AtomTable {
    fileprivate struct Meta {
        let off: UInt32
        /// Low 31 bits: UTF-8 byte length; bit 31: 1 when every byte is ASCII (< 0x80).
        let lenAndFlags: UInt32
        let hash: UInt32

        @inline(__always) var len: Int { Int(lenAndFlags & 0x7FFF_FFFF) }
        @inline(__always) var isAscii: Bool { (lenAndFlags & 0x8000_0000) != 0 }
    }

    private static let initialByteArenaSize = 2 * 1024 * 1024 // 2 MiB demand-paged virtual
    private static let initialMetaCap = 65_536                // 768 KiB demand-paged virtual

    private var byteBase: UnsafeMutablePointer<UInt8>
    private var byteCount: Int = 0
    private var byteCap: Int
    private var byteIsMmap: Bool

    private var metaBase: UnsafeMutablePointer<Meta>
    private var metaCount: Int = 0
    private var metaCap: Int
    private var metaMmapBytes: Int

    /// Open-addressed bucket table storing `atomId + 1` (0 = empty). Always a power of two.
    private var buckets: UnsafeMutablePointer<UInt32>
    private var bucketCap: Int

    public var count: Int { metaCount }

    private static func allocRawBytes(_ size: Int) -> (UnsafeMutablePointer<UInt8>, Bool) {
        let pageSize = 16_384
        let rounded = (size + pageSize - 1) & ~(pageSize - 1)
        if let raw = ch_vm_alloc(rounded) {
            return (raw.assumingMemoryBound(to: UInt8.self), true)
        }
        return (UnsafeMutablePointer<UInt8>.allocate(capacity: rounded), false)
    }

    private static func allocRawMetas(_ cap: Int) -> (UnsafeMutablePointer<Meta>, Int, Int) {
        let stride = MemoryLayout<Meta>.stride
        let pageSize = 16_384
        let rawBytes = ((cap * stride) + pageSize - 1) & ~(pageSize - 1)
        if let raw = ch_vm_alloc(rawBytes) {
            return (raw.assumingMemoryBound(to: Meta.self), rawBytes / stride, rawBytes)
        }
        return (UnsafeMutablePointer<Meta>.allocate(capacity: cap), cap, 0)
    }

    public init(initialBuckets: Int = 2048) {
        let (bPtr, bMmap) = Self.allocRawBytes(Self.initialByteArenaSize)
        self.byteBase = bPtr
        self.byteCap = Self.initialByteArenaSize
        self.byteIsMmap = bMmap

        let (mPtr, mCap, mBytes) = Self.allocRawMetas(Self.initialMetaCap)
        self.metaBase = mPtr
        self.metaCap = mCap
        self.metaMmapBytes = mBytes

        self.bucketCap = max(initialBuckets, 64)
        self.buckets = UnsafeMutablePointer<UInt32>.allocate(capacity: bucketCap)
        self.buckets.initialize(repeating: 0, count: bucketCap)
        // Atom 0 is reserved as ShapeTable's root sentinel so empty-string property key `""` gets a non-zero atomId.
        _ = intern("\u{E002}@@reserved_atom_0")
    }

    deinit {
        buckets.deallocate()
        if byteIsMmap {
            ch_vm_free(byteBase, byteCap)
        } else {
            byteBase.deallocate()
        }
        if metaMmapBytes > 0 {
            ch_vm_free(metaBase, metaMmapBytes)
        } else {
            metaBase.deallocate()
        }
    }

    private func growBytes(needed: Int) {
        var newCap = byteCap
        while newCap < needed { newCap <<= 1 }
        let (newPtr, newMmap) = Self.allocRawBytes(newCap)
        if byteCount > 0 {
            memcpy(newPtr, byteBase, byteCount)
        }
        if byteIsMmap {
            ch_vm_free(byteBase, byteCap)
        } else {
            byteBase.deallocate()
        }
        byteBase = newPtr
        byteCap = newCap
        byteIsMmap = newMmap
    }

    private func growMetas(needed: Int) {
        let newTarget = max(metaCap * 2, needed)
        let (newPtr, newCap, newBytes) = Self.allocRawMetas(newTarget)
        if metaCount > 0 {
            memcpy(newPtr, metaBase, metaCount * MemoryLayout<Meta>.stride)
        }
        if metaMmapBytes > 0 {
            ch_vm_free(metaBase, metaMmapBytes)
        } else {
            metaBase.deallocate()
        }
        metaBase = newPtr
        metaCap = newCap
        metaMmapBytes = newBytes
    }

    @inline(__always)
    private static func hashBytesAndAscii(_ ptr: UnsafePointer<UInt8>?, _ len: Int) -> (hash: UInt32, isAscii: Bool) {
        var h: UInt32 = 2166136261
        var orAll: UInt8 = 0
        guard let ptr else { return (h, true) }
        var i = 0
        while i < len {
            let b = ptr[i]
            orAll |= b
            h ^= UInt32(b)
            h &*= 16777619
            i += 1
        }
        return (h, (orAll & 0x80) == 0)
    }

    private func rehash(newCap: Int) {
        let newBuckets = UnsafeMutablePointer<UInt32>.allocate(capacity: newCap)
        newBuckets.initialize(repeating: 0, count: newCap)
        let mask = newCap - 1
        let mPtr = metaBase
        for id in 0..<metaCount {
            var h = Int(mPtr[id].hash) & mask
            while newBuckets[h] != 0 { h = (h + 1) & mask }
            newBuckets[h] = UInt32(id + 1)
        }
        buckets.deallocate()
        buckets = newBuckets
        bucketCap = newCap
    }

    /// Interns a valid UTF-8 byte slice with zero Swift `String` allocations.
    @discardableResult
    public func internUTF8(_ buf: UnsafeBufferPointer<UInt8>) -> UInt32 {
        let len = buf.count
        let ptr = buf.baseAddress
        let (hash, isAscii) = Self.hashBytesAndAscii(ptr, len)
        let mask = bucketCap - 1
        var h = Int(hash) & mask
        let bPtr = buckets
        let mPtr = metaBase
        let arenaBase = byteBase
        while true {
            let entry = bPtr[h]
            if entry == 0 { break }
            let id = Int(entry - 1)
            let m = mPtr[id]
            if m.hash == hash && m.len == len {
                if len == 0 || (ptr != nil && memcmp(arenaBase.advanced(by: Int(m.off)), ptr!, len) == 0) {
                    return UInt32(id)
                }
            }
            h = (h + 1) & mask
        }
        let id = UInt32(metaCount)
        let off = UInt32(byteCount)
        if len > 0, let ptr {
            if byteCount + len > byteCap {
                growBytes(needed: byteCount + len)
            }
            memcpy(byteBase.advanced(by: byteCount), ptr, len)
            byteCount += len
        }
        if metaCount >= metaCap {
            growMetas(needed: metaCount + 1)
        }
        let lenAndFlags = UInt32(len & 0x7FFF_FFFF) | (isAscii ? 0x8000_0000 : 0)
        metaBase[metaCount] = Meta(off: off, lenAndFlags: lenAndFlags, hash: hash)
        metaCount += 1
        if metaCount * 10 >= bucketCap * 7 {
            rehash(newCap: bucketCap << 1)
        } else {
            buckets[h] = id + 1
        }
        return id
    }

    @discardableResult
    @inline(__always)
    public func intern(_ name: String) -> UInt32 {
        var copy = name
        return copy.withUTF8 { buf in
            internUTF8(buf)
        }
    }

    /// Interns external UTF-8 bytes (such as from JSI). Fast-paths pure ASCII directly without
    /// allocating a `String`; falls back to `String(decoding:as:)` for non-ASCII so invalid UTF-8
    /// normalizes identically to Swift `String`.
    @discardableResult
    public func internUntrustedUTF8(_ buf: UnsafeBufferPointer<UInt8>) -> UInt32 {
        if let base = buf.baseAddress {
            var ascii = true
            var i = 0
            let n = buf.count
            while i < n {
                if base[i] >= 0x80 { ascii = false; break }
                i += 1
            }
            if ascii {
                return internUTF8(buf)
            }
        }
        return intern(buf.isEmpty ? "" : String(decoding: buf, as: UTF8.self))
    }

    public func name(for id: UInt32) -> String {
        let i = Int(id)
        guard i < metaCount else { return "" }
        let m = metaBase[i]
        let len = m.len
        if len == 0 { return "" }
        return String(decoding: UnsafeBufferPointer(start: byteBase.advanced(by: Int(m.off)), count: len), as: UTF8.self)
    }

    /// True when atom `id` is a plain string property name that cannot be a canonical array index,
    /// symbol (`\u{E000}`), private field (`\u{E001}`), or internal slot (`\u{E002}`).
    @inline(__always)
    public func isPlainNonIndexStringAtom(_ id: UInt32) -> Bool {
        let i = Int(id)
        guard i < metaCount else { return false }
        let m = metaBase[i]
        if m.len == 0 { return true }
        let b0 = byteBase[Int(m.off)]
        if b0 == 0xEE { return false }
        if b0 >= 0x30 && b0 <= 0x39 { return false }
        return true
    }

    /// True when atom `id` starts with `\u{E000}` (symbol), `\u{E001}` (private field), or `\u{E002}` (internal slot).
    @inline(__always)
    public func isSpecialPrefixAtom(_ id: UInt32) -> Bool {
        let i = Int(id)
        guard i < metaCount else { return false }
        let m = metaBase[i]
        if m.len < 3 { return false }
        let off = Int(m.off)
        return byteBase[off] == 0xEE && byteBase[off + 1] == 0x80 && byteBase[off + 2] <= 0x82
    }

    /// True when atom `id` starts with `\u{E000}` (JS Symbol key).
    @inline(__always)
    public func isSymbolAtom(_ id: UInt32) -> Bool {
        let i = Int(id)
        guard i < metaCount else { return false }
        let m = metaBase[i]
        if m.len < 3 { return false }
        let off = Int(m.off)
        return byteBase[off] == 0xEE && byteBase[off + 1] == 0x80 && byteBase[off + 2] == 0x80
    }

    /// True when atom `id` starts with `"__ch_"` (compiler runtime helper).
    @inline(__always)
    public func isCompilerHelperAtom(_ id: UInt32) -> Bool {
        let i = Int(id)
        guard i < metaCount else { return false }
        let m = metaBase[i]
        if m.len < 5 { return false }
        let off = Int(m.off)
        return byteBase[off] == 0x5F && byteBase[off + 1] == 0x5F &&
               byteBase[off + 2] == 0x63 && byteBase[off + 3] == 0x68 && byteBase[off + 4] == 0x5F
    }

    /// Parses atom `id` as a canonical array index (`0 <= idx < 2^32 - 1`) without allocating a Swift `String`.
    @inline(__always)
    public func parseCanonicalArrayIndex(_ id: UInt32) -> UInt32? {
        let i = Int(id)
        guard i < metaCount else { return nil }
        let m = metaBase[i]
        let len = m.len
        guard len > 0 && len <= 10 else { return nil }
        let p = byteBase.advanced(by: Int(m.off))
        let first = p[0]
        if first == 0x30 { return len == 1 ? 0 : nil }
        if first < 0x31 || first > 0x39 { return nil }
        var val: UInt64 = UInt64(first - 0x30)
        var k = 1
        while k < len {
            let b = p[k]
            if b < 0x30 || b > 0x39 { return nil }
            val = val * 10 + UInt64(b - 0x30)
            k += 1
        }
        return val < UInt64(UInt32.max) ? UInt32(val) : nil
    }

    /// Returns the raw UTF-8 pointer, byte count, and cached ASCII flag for `id`.
    @inline(__always)
    public func utf8Info(for id: UInt32) -> (ptr: UnsafePointer<UInt8>, len: Int, isAscii: Bool)? {
        let i = Int(id)
        guard i < metaCount else { return nil }
        let m = metaBase[i]
        return (UnsafePointer(byteBase.advanced(by: Int(m.off))), m.len, m.isAscii)
    }

    @inline(__always)
    public func withUTF8<R>(for id: UInt32, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        let i = Int(id)
        guard i < metaCount else {
            return try body(UnsafeBufferPointer(start: nil, count: 0))
        }
        let m = metaBase[i]
        let len = m.len
        if len == 0 {
            return try body(UnsafeBufferPointer(start: nil, count: 0))
        }
        return try body(UnsafeBufferPointer(start: byteBase.advanced(by: Int(m.off)), count: len))
    }
    struct Snapshot {
        fileprivate let bytes: Data
        fileprivate let byteCount: Int
        fileprivate let metas: [Meta]
        fileprivate let buckets: [UInt32]

        func encodeToData() -> Data {
            var out = Data()
            out.reserveCapacity(16 + byteCount + metas.count * 12 + buckets.count * 4)
            func putU32(_ v: UInt32) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            }
            putU32(UInt32(byteCount))
            putU32(UInt32(metas.count))
            putU32(UInt32(buckets.count))
            if byteCount > 0 {
                out.append(bytes.prefix(byteCount))
            }
            for m in metas {
                putU32(m.off)
                putU32(m.lenAndFlags)
                putU32(m.hash)
            }
            for b in buckets {
                putU32(b)
            }
            return out
        }

        static func decode(from data: UnsafeRawBufferPointer) -> Snapshot? {
            guard data.count >= 12 else { return nil }
            var off = 0
            func readU32() -> UInt32? {
                guard off + 4 <= data.count else { return nil }
                let v = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: off, as: UInt32.self))
                off += 4
                return v
            }
            guard let bCountU32 = readU32(),
                  let mCountU32 = readU32(),
                  let bkCountU32 = readU32() else { return nil }
            let bCount = Int(bCountU32)
            let mCount = Int(mCountU32)
            let bkCount = Int(bkCountU32)
            guard bkCount > 0 && (bkCount & (bkCount - 1)) == 0 else { return nil }
            let needed = bCount + mCount * 12 + bkCount * 4
            guard off + needed <= data.count else { return nil }
            let rawBytes = bCount > 0
                ? Data(bytes: data.baseAddress!.advanced(by: off), count: bCount)
                : Data()
            off += bCount
            var metas: [Meta] = []
            metas.reserveCapacity(mCount)
            for _ in 0..<mCount {
                guard let mo = readU32(), let ml = readU32(), let mh = readU32() else { return nil }
                metas.append(Meta(off: mo, lenAndFlags: ml, hash: mh))
            }
            var buckets: [UInt32] = []
            buckets.reserveCapacity(bkCount)
            for _ in 0..<bkCount {
                guard let b = readU32() else { return nil }
                buckets.append(b)
            }
            return Snapshot(bytes: rawBytes, byteCount: bCount, metas: metas, buckets: buckets)
        }
    }

    func captureSnapshot() -> Snapshot {
        let bytesData = byteCount > 0 ? Data(bytes: byteBase, count: byteCount) : Data()
        var metasCopy: [Meta] = []
        if metaCount > 0 {
            metasCopy = Array(UnsafeBufferPointer(start: metaBase, count: metaCount))
        }
        let bucketsCopy = Array(UnsafeBufferPointer(start: buckets, count: bucketCap))
        return Snapshot(bytes: bytesData, byteCount: byteCount, metas: metasCopy, buckets: bucketsCopy)
    }

    func restore(from snapshot: Snapshot) {
        if snapshot.byteCount > byteCap {
            growBytes(needed: snapshot.byteCount)
        }
        if snapshot.byteCount > 0 {
            snapshot.bytes.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(byteBase, src, snapshot.byteCount)
                }
            }
        }
        byteCount = snapshot.byteCount

        let mCount = snapshot.metas.count
        if mCount > metaCap {
            growMetas(needed: mCount)
        }
        if mCount > 0 {
            snapshot.metas.withUnsafeBufferPointer { buf in
                if let src = buf.baseAddress {
                    memcpy(metaBase, src, mCount * MemoryLayout<Meta>.stride)
                }
            }
        }
        metaCount = mCount

        let bCap = snapshot.buckets.count
        if bCap != bucketCap {
            buckets.deallocate()
            buckets = UnsafeMutablePointer<UInt32>.allocate(capacity: bCap)
            bucketCap = bCap
        }
        snapshot.buckets.withUnsafeBufferPointer { buf in
            if let src = buf.baseAddress {
                memcpy(buckets, src, bCap * MemoryLayout<UInt32>.stride)
            }
        }
    }
}

/// ECMAScript property descriptor attribute flags (default data property = writable | enumerable | configurable).
public struct PropAttrs: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let writable     = PropAttrs(rawValue: 1 << 0)
    public static let enumerable   = PropAttrs(rawValue: 1 << 1)
    public static let configurable = PropAttrs(rawValue: 1 << 2)

    public static let defaultData: PropAttrs   = [.writable, .enumerable, .configurable]
    public static let builtinMethod: PropAttrs = [.writable, .configurable]
    public static let builtinConst: PropAttrs  = []
    public static let builtinMeta: PropAttrs   = [.configurable]
}

/// Hidden-class shape descriptor for O(1) inline slot indexing and 4-entry PIC caching.
public final class ShapeTable {
    /// 32-byte trivial value type with zero heap references.
    /// Stores the first outgoing transition inline (covering ~90% of shapes with zero extra
    /// allocation or hashing); only branching shapes spill additional edges to `extraTransitions`.
    public struct Shape {
        public let parent: UInt32
        public let atomId: UInt32
        public let slot: UInt16
        public let propCount: UInt16
        /// The shape's properties are the first `tableCount` entries of `tables[table]`.
        let table: UInt32
        let tableCount: UInt32
        /// First outgoing transition atom (`UInt32.max` when the shape has no outgoing edges yet).
        var firstEdgeAtom: UInt32
        var firstEdgeTarget: UInt32
        /// Low 7 bits: packed transition tag (`kind | attrs | accessor | overflow`).
        /// Bit 7 (0x80): set when additional outgoing transitions live in `extraTransitions`.
        var firstEdgeMeta: UInt8
        /// No property of the shape has non-default attributes.
        let defaultAttrsOnly: Bool
        /// True when the shape contains the internal boxed-primitive slot (`symPrimAtom`).
        let hasSymPrim: Bool
    }

    /// Fixed-slab chunked storage for trivial `Shape` values (2,048 shapes = 64 KB per slab),
    /// eliminating Swift `Array` capacity-doubling slack (~1.4 MB saved on large RN bundles)
    /// and avoiding ever copying existing shapes on growth.
    public struct ShapeList {
        private static let slabShift = 11
        private static let slabSize = 1 << slabShift // 2048 shapes = 64 KB
        private static let slabMask = slabSize - 1
        private var slabs: [UnsafeMutablePointer<Shape>] = []
        public private(set) var count: Int = 0

        @inline(__always)
        public subscript(index: Int) -> Shape {
            get { slabs[index >> Self.slabShift][index & Self.slabMask] }
            set { slabs[index >> Self.slabShift][index & Self.slabMask] = newValue }
        }

        @inline(__always)
        mutating func append(_ shape: Shape) {
            let idx = count
            let slabIdx = idx >> Self.slabShift
            if slabIdx == slabs.count {
                slabs.append(UnsafeMutablePointer<Shape>.allocate(capacity: Self.slabSize))
            }
            slabs[slabIdx].advanced(by: idx & Self.slabMask).initialize(to: shape)
            count = idx + 1
        }

        mutating func deallocateAll() {
            for slab in slabs { slab.deallocate() }
            slabs.removeAll()
            count = 0
        }

        func copyAll() -> [Shape] {
            var out: [Shape] = []
            out.reserveCapacity(count)
            var rem = count
            var slabIdx = 0
            while rem > 0 {
                let take = min(rem, Self.slabSize)
                let buf = UnsafeBufferPointer(start: slabs[slabIdx], count: take)
                out.append(contentsOf: buf)
                rem -= take
                slabIdx += 1
            }
            return out
        }

        mutating func replaceAll(with source: [Shape]) {
            let neededSlabs = (source.count + Self.slabSize - 1) >> Self.slabShift
            while slabs.count < neededSlabs {
                slabs.append(UnsafeMutablePointer<Shape>.allocate(capacity: Self.slabSize))
            }
            source.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                var copied = 0
                var slabIdx = 0
                while copied < source.count {
                    let take = min(source.count - copied, Self.slabSize)
                    memcpy(slabs[slabIdx], base.advanced(by: copied), take * MemoryLayout<Shape>.stride)
                    copied += take
                    slabIdx += 1
                }
            }
            count = source.count
        }
    }

    public private(set) var shapes = ShapeList()
    public let rootShapeId: UInt32 = 0

    fileprivate struct Entry {
        let atom: UInt32
        let slot: UInt16
        let attrs: UInt8
    }

    /// The live properties of shapes, in insertion order. A shape sees a prefix of one table, and
    /// shapes on one chain of adds share the table: an add from the shape that sees the whole table
    /// appends to it. Only an add from another shape of the chain, a delete, or an attribute change
    /// copies the entries. Uses a compact flat open-addressed `UInt32` hash index (4 bytes/bucket)
    /// once a table grows past `linearLimit` entries.
    private final class PropertyTable {
        var entries: [Entry] = []
        /// Open-addressed hash table storing `entryIdx + 1` (0 = empty). Always power-of-two when non-empty.
        var buckets: [UInt32] = []
        static let linearLimit = 12

        init() {}

        init(_ entries: [Entry], buckets: [UInt32]) {
            self.entries = entries
            self.buckets = buckets
        }

        init(_ entries: [Entry]) {
            self.entries = entries
            if entries.count > Self.linearLimit {
                buildIndex(minBuckets: entries.count * 2)
            }
        }

        @inline(__always)
        private static func hashAtom(_ atom: UInt32) -> Int {
            Int(atom &* 2654435761)
        }

        private func buildIndex(minBuckets: Int) {
            var cap = 16
            while cap < minBuckets { cap <<= 1 }
            buckets = [UInt32](repeating: 0, count: cap)
            let mask = cap - 1
            for i in 0..<entries.count {
                var h = Self.hashAtom(entries[i].atom) & mask
                while buckets[h] != 0 { h = (h + 1) & mask }
                buckets[h] = UInt32(i + 1)
            }
        }

        func append(_ e: Entry) {
            let newIdx = entries.count
            entries.append(e)
            if entries.count > Self.linearLimit {
                if buckets.isEmpty {
                    buildIndex(minBuckets: entries.count * 2)
                } else if entries.count * 10 >= buckets.count * 7 {
                    buildIndex(minBuckets: buckets.count * 2)
                } else {
                    let mask = buckets.count - 1
                    var h = Self.hashAtom(e.atom) & mask
                    while buckets[h] != 0 { h = (h + 1) & mask }
                    buckets[h] = UInt32(newIdx + 1)
                }
            }
        }

        /// The index of `atom` among the first `count` entries.
        @inline(__always)
        func find(_ atom: UInt32, count: Int) -> Int? {
            if buckets.isEmpty {
                var i = 0
                while i < count {
                    if entries[i].atom == atom { return i }
                    i += 1
                }
                return nil
            }
            let mask = buckets.count - 1
            var h = Self.hashAtom(atom) & mask
            while true {
                let b = buckets[h]
                if b == 0 { return nil }
                let idx = Int(b - 1)
                if entries[idx].atom == atom {
                    return idx < count ? idx : nil
                }
                h = (h + 1) & mask
            }
        }
    }

    private var tables: [PropertyTable] = [PropertyTable()]

    @inline(__always)
    private func entry(of shapeId: UInt32, atomId: UInt32) -> Entry? {
        let s = shapes[Int(shapeId)]
        let t = tables[Int(s.table)]
        guard let i = t.find(atomId, count: Int(s.tableCount)) else { return nil }
        return t.entries[i]
    }

    /// Adds `e` after the properties of `s`. Returns the table and the entry count of the new shape.
    private func appendEntry(after s: Shape, _ e: Entry) -> (table: UInt32, count: UInt32) {
        let t = tables[Int(s.table)]
        if Int(s.tableCount) == t.entries.count {
            t.append(e)
            return (s.table, s.tableCount + 1)
        }
        var copy = Array(t.entries[0..<Int(s.tableCount)])
        copy.append(e)
        return (addTable(copy), s.tableCount + 1)
    }

    private func addTable(_ entries: [Entry]) -> UInt32 {
        tables.append(PropertyTable(entries))
        return UInt32(tables.count - 1)
    }

    /// The number of property entries that all tables hold together (for tests: it grows linearly
    /// when an object gets properties one by one).
    public var storedEntryCount: Int {
        tables.reduce(0) { $0 + $1.entries.count }
    }

    /// The number of live properties of the shape.
    public func liveCount(of shapeId: UInt32) -> Int {
        Int(shapes[Int(shapeId)].tableCount)
    }

    /// No property of the shape has non-default attributes.
    public func hasDefaultAttrsOnly(_ shapeId: UInt32) -> Bool {
        shapes[Int(shapeId)].defaultAttrsOnly
    }

    private enum TransitionKind: UInt8 {
        case add = 0
        case setAttrs = 1
        case delete = 2
    }

    @inline(__always)
    private static func packEdgeTag(kind: TransitionKind, attrs: UInt8, accessor: Bool, overflow: Bool) -> UInt8 {
        (kind.rawValue & 0x03)
            | ((attrs & 0x07) << 2)
            | (accessor ? 0x20 : 0)
            | (overflow ? 0x40 : 0)
    }

    private static let plainAddTag: UInt8 = packEdgeTag(
        kind: .add, attrs: PropAttrs.defaultData.rawValue, accessor: false, overflow: false
    )

    fileprivate struct ExtraEdgeEntry {
        var shape: UInt32
        var atom: UInt32
        var target: UInt32
        var tag: UInt8
        var pad0: UInt8
        var pad1: UInt16
    }

    /// Flat open-addressed spill table for shapes that branch (2nd and subsequent outgoing
    /// transitions of any kind). Avoids Swift Dictionary SipHash and CoW overhead on high-fanout
    /// shapes like shape 0 and Babel's `{ __esModule: true }` shape. Linear chains store their
    /// single edge inline in `Shape.firstEdge*` without touching this table.
    private var extraEdges: UnsafeMutablePointer<ExtraEdgeEntry>? = nil
    private var extraEdgeCap: Int = 0
    private var extraEdgeCount: Int = 0

    @inline(__always)
    private static func extraEdgeHash(shape: UInt32, atom: UInt32, tag: UInt8) -> Int {
        let k = (UInt64(shape) &* 0x9E37_79B9_7F4A_7C15)
            ^ (UInt64(atom) &* 0xBF58_476D_1CE4_E5B9)
            ^ (UInt64(tag) &* 0x94D0_49BB_1331_11EB)
        return Int(truncatingIfNeeded: k ^ (k >> 32))
    }

    @inline(never)
    private func growExtraEdges() {
        let newCap = extraEdgeCap == 0 ? 256 : extraEdgeCap * 2
        let newBuf = UnsafeMutablePointer<ExtraEdgeEntry>.allocate(capacity: newCap)
        newBuf.initialize(repeating: ExtraEdgeEntry(shape: UInt32.max, atom: 0, target: 0, tag: 0, pad0: 0, pad1: 0), count: newCap)
        let mask = newCap - 1
        if let oldBuf = extraEdges {
            for i in 0..<extraEdgeCap {
                let e = oldBuf[i]
                if e.shape != UInt32.max {
                    var h = Self.extraEdgeHash(shape: e.shape, atom: e.atom, tag: e.tag) & mask
                    while newBuf[h].shape != UInt32.max { h = (h + 1) & mask }
                    newBuf[h] = e
                }
            }
            oldBuf.deallocate()
        }
        extraEdges = newBuf
        extraEdgeCap = newCap
    }

    @inline(__always)
    private func lookupEdge(from shapeId: UInt32, atomId: UInt32, tag: UInt8) -> UInt32? {
        let s = shapes[Int(shapeId)]
        if s.firstEdgeAtom == atomId && (s.firstEdgeMeta & 0x7F) == tag {
            return s.firstEdgeTarget
        }
        if (s.firstEdgeMeta & 0x80) != 0, let buf = extraEdges {
            let mask = extraEdgeCap - 1
            var h = Self.extraEdgeHash(shape: shapeId, atom: atomId, tag: tag) & mask
            while true {
                let e = buf[h]
                if e.shape == UInt32.max { return nil }
                if e.shape == shapeId && e.atom == atomId && e.tag == tag {
                    return e.target
                }
                h = (h + 1) & mask
            }
        }
        return nil
    }

    @inline(__always)
    private func recordEdge(from shapeId: UInt32, atomId: UInt32, tag: UInt8, target: UInt32) {
        let idx = Int(shapeId)
        if shapes[idx].firstEdgeAtom == UInt32.max {
            shapes[idx].firstEdgeAtom = atomId
            shapes[idx].firstEdgeTarget = target
            shapes[idx].firstEdgeMeta = tag
        } else {
            shapes[idx].firstEdgeMeta |= 0x80
            if (extraEdgeCount + 1) * 10 >= extraEdgeCap * 7 {
                growExtraEdges()
            }
            let buf = extraEdges!
            let mask = extraEdgeCap - 1
            var h = Self.extraEdgeHash(shape: shapeId, atom: atomId, tag: tag) & mask
            while true {
                let cur = buf[h].shape
                if cur == UInt32.max {
                    buf[h] = ExtraEdgeEntry(shape: shapeId, atom: atomId, target: target, tag: tag, pad0: 0, pad1: 0)
                    extraEdgeCount += 1
                    return
                }
                if cur == shapeId && buf[h].atom == atomId && buf[h].tag == tag {
                    buf[h].target = target
                    return
                }
                h = (h + 1) & mask
            }
        }
    }

    /// `inlineCap` for objects that keep every slot of the shape inline.
    public static let allInline: UInt16 = .max

    /// Direct-mapped caches in front of the per-shape tables. A shape's slot map never changes and
    /// its transition edges are never removed, so an entry never goes stale. Keys are
    /// `(shape << 32) | atom`; `UInt64.max` marks an empty entry.
    private static let cacheBits: UInt64 = 13
    private static let cacheSize = 1 << Int(cacheBits)
    /// `lookupSlot` results: the slot, or `UInt32.max` when the shape has no such property.
    private let slotKeys: UnsafeMutablePointer<UInt64>
    private let slotVals: UnsafeMutablePointer<UInt32>
    /// Default-attribute inline add edges: `nextShape | (slot << 32)`.
    private let addKeys: UnsafeMutablePointer<UInt64>
    private let addVals: UnsafeMutablePointer<UInt64>

    @inline(__always)
    private static func cacheIndex(_ key: UInt64) -> Int {
        Int(truncatingIfNeeded: (key &* 0x9E37_79B9_7F4A_7C15) >> (64 - cacheBits))
    }

    /// An atom to watch: the first shape that adds it (transitionAdd) sets `watchedAtomFlag.pointee`
    /// to 1. JSVM watches @@hasInstance this way (ChVmState.hasInstanceDefined).
    public var watchedAtom: UInt32 = UInt32.max
    public var watchedAtomFlag: UnsafeMutablePointer<UInt32>?
    /// Internal boxed-primitive atom tracked in O(1) via `Shape.hasSymPrim`.
    public var symPrimAtom: UInt32 = UInt32.max

    public init() {
        slotKeys = .allocate(capacity: Self.cacheSize)
        slotKeys.initialize(repeating: .max, count: Self.cacheSize)
        slotVals = .allocate(capacity: Self.cacheSize)
        slotVals.initialize(repeating: 0, count: Self.cacheSize)
        addKeys = .allocate(capacity: Self.cacheSize)
        addKeys.initialize(repeating: .max, count: Self.cacheSize)
        addVals = .allocate(capacity: Self.cacheSize)
        addVals.initialize(repeating: 0, count: Self.cacheSize)
        shapes.append(Shape(
            parent: 0,
            atomId: 0,
            slot: 0,
            propCount: 0,
            table: 0,
            tableCount: 0,
            firstEdgeAtom: UInt32.max,
            firstEdgeTarget: 0,
            firstEdgeMeta: 0,
            defaultAttrsOnly: true,
            hasSymPrim: false
        ))
    }

    @inline(__always)
    public func propCount(of shapeId: UInt32) -> UInt16 {
        shapes[Int(shapeId)].propCount
    }

    @inline(__always)
    public func hasSymPrim(_ shapeId: UInt32) -> Bool {
        shapes[Int(shapeId)].hasSymPrim
    }

    deinit {
        extraEdges?.deallocate()
        slotKeys.deallocate()
        slotVals.deallocate()
        addKeys.deallocate()
        addVals.deallocate()
        shapes.deallocateAll()
    }

    @inline(__always)
    public func lookupSlot(shapeId: UInt32, atomId: UInt32) -> UInt16? {
        let key = (UInt64(shapeId) << 32) | UInt64(atomId)
        let h = Self.cacheIndex(key)
        if slotKeys[h] == key {
            let v = slotVals[h]
            return v == UInt32.max ? nil : UInt16(truncatingIfNeeded: v)
        }
        return lookupSlotMiss(shapeId: shapeId, atomId: atomId, key: key, h: h)
    }

    @inline(never)
    private func lookupSlotMiss(shapeId: UInt32, atomId: UInt32, key: UInt64, h: Int) -> UInt16? {
        let slot = entry(of: shapeId, atomId: atomId)?.slot
        slotKeys[h] = key
        slotVals[h] = slot.map { UInt32($0) } ?? UInt32.max
        return slot
    }

    @inline(__always)
    public func attrs(of shapeId: UInt32, atomId: UInt32) -> PropAttrs {
        if shapes[Int(shapeId)].defaultAttrsOnly { return .defaultData }
        return PropAttrs(rawValue: entry(of: shapeId, atomId: atomId)?.attrs ?? PropAttrs.defaultData.rawValue)
    }

    @inline(__always)
    public func lookupSlotAndAttrs(shapeId: UInt32, atomId: UInt32) -> (slot: UInt16, attrs: PropAttrs)? {
        guard let e = entry(of: shapeId, atomId: atomId) else { return nil }
        return (e.slot, PropAttrs(rawValue: e.attrs))
    }

    /// Follow or create a transition edge adding `atomId` to `shapeId`.
    ///
    /// Objects keep slots below their inline capacity (`ChCellHeader.aux`) in the cell and the rest
    /// in the overflow array, and the own-slot PICs only compare shapes. So all objects with one
    /// shape must keep the same slots inline. The edge depends on whether the new slot is inline:
    /// after the first overflow slot, a shape fixes the inline capacity of its objects.
    ///
    /// - Parameters:
    ///   - inlineCap: The inline capacity of the object that gets the new shape, or `allInline`
    ///     when every object with the new shape keeps all its slots inline.
    ///   - accessor: The new slot holds an accessor cell.
    ///   - unique: Make a new shape that no other edge leads to. Internal objects whose shape
    ///     identifies their kind (Date, Promise, collections, iterators, `arguments`) use this, so
    ///     that a script can not make a plain object with the same shape.
    // @ref LLP 0003#inline-slot-invariance -- Pass object header.aux or ShapeTable.allInline so shapes never split inline/overflow slots
    // @ref LLP 0003#unique-internal-shapes -- Internal kinds use unique: true so script objects cannot alias them
    public func transitionAdd(
        from shapeId: UInt32,
        atomId: UInt32,
        inlineCap: UInt16,
        attrs: PropAttrs = .defaultData,
        accessor: Bool = false,
        unique: Bool = false
    ) -> (nextShape: UInt32, slot: UInt16) {
        let idx = Int(shapeId)
        if let existing = lookupSlot(shapeId: shapeId, atomId: atomId) {
            return (shapeId, existing)
        }
        let newSlot = shapes[idx].propCount
        let overflow = newSlot >= inlineCap
        let tag = Self.packEdgeTag(kind: .add, attrs: attrs.rawValue, accessor: accessor, overflow: overflow)
        let plain = tag == Self.plainAddTag && !unique
        let addKey = (UInt64(shapeId) << 32) | UInt64(atomId)
        let addIdx = Self.cacheIndex(addKey)
        if plain && addKeys[addIdx] == addKey {
            let v = addVals[addIdx]
            return (UInt32(truncatingIfNeeded: v), UInt16(truncatingIfNeeded: v >> 32))
        }
        if !unique, let next = lookupEdge(from: shapeId, atomId: atomId, tag: tag) {
            let slot = shapes[Int(next)].slot
            if plain {
                addKeys[addIdx] = addKey
                addVals[addIdx] = UInt64(next) | (UInt64(slot) << 32)
            }
            return (next, slot)
        }
        let newId = UInt32(shapes.count)
        let parent = shapes[idx]
        let added = appendEntry(after: parent, Entry(atom: atomId, slot: newSlot, attrs: attrs.rawValue))
        shapes.append(Shape(
            parent: shapeId,
            atomId: atomId,
            slot: newSlot,
            propCount: newSlot &+ 1,
            table: added.table,
            tableCount: added.count,
            firstEdgeAtom: UInt32.max,
            firstEdgeTarget: 0,
            firstEdgeMeta: 0,
            defaultAttrsOnly: parent.defaultAttrsOnly && attrs == .defaultData,
            hasSymPrim: parent.hasSymPrim || atomId == symPrimAtom
        ))
        if !unique {
            recordEdge(from: shapeId, atomId: atomId, tag: tag, target: newId)
            if plain {
                addKeys[addIdx] = addKey
                addVals[addIdx] = UInt64(newId) | (UInt64(newSlot) << 32)
            }
        }
        if atomId == watchedAtom {
            watchedAtomFlag?.pointee = 1
        }
        return (newId, newSlot)
    }

    /// The shape that `transitionAdd` gives when it adds `atomId` as a data property with `attrs` to
    /// an object of `shapeId` with `inlineCap` inline slots, or nil when that edge does not exist
    /// yet. It never makes a shape.
    public func existingAdd(from shapeId: UInt32, atomId: UInt32, inlineCap: UInt16, attrs: PropAttrs) -> UInt32? {
        guard lookupSlot(shapeId: shapeId, atomId: atomId) == nil else { return nil }
        let overflow = shapes[Int(shapeId)].propCount >= inlineCap
        let tag = Self.packEdgeTag(kind: .add, attrs: attrs.rawValue, accessor: false, overflow: overflow)
        return lookupEdge(from: shapeId, atomId: atomId, tag: tag)
    }

    /// Update the attribute flags of an existing property without changing its slot index.
    ///
    /// - Parameters:
    ///   - accessor: The slot holds an accessor cell after the change.
    ///   - kindChanged: The slot changes between a data value and an accessor cell. The object then
    ///     gets a new shape even if the attributes stay the same.
    public func transitionSetAttrs(
        from shapeId: UInt32,
        atomId: UInt32,
        attrs: PropAttrs,
        accessor: Bool = false,
        kindChanged: Bool = false
    ) -> UInt32 {
        let idx = Int(shapeId)
        let s = shapes[idx]
        let t = tables[Int(s.table)]
        guard let i = t.find(atomId, count: Int(s.tableCount)) else { return shapeId }
        if !kindChanged && self.attrs(of: shapeId, atomId: atomId) == attrs { return shapeId }
        let tag = Self.packEdgeTag(kind: .setAttrs, attrs: attrs.rawValue, accessor: accessor, overflow: false)
        if let next = lookupEdge(from: shapeId, atomId: atomId, tag: tag) { return next }
        var entries = Array(t.entries[0..<Int(s.tableCount)])
        entries[i] = Entry(atom: atomId, slot: entries[i].slot, attrs: attrs.rawValue)
        let newId = UInt32(shapes.count)
        shapes.append(Shape(
            parent: shapeId,
            atomId: 0,
            slot: 0,
            propCount: s.propCount,
            table: addTable(entries),
            tableCount: s.tableCount,
            firstEdgeAtom: UInt32.max,
            firstEdgeTarget: 0,
            firstEdgeMeta: 0,
            defaultAttrsOnly: entries.allSatisfy { $0.attrs == PropAttrs.defaultData.rawValue },
            hasSymPrim: s.hasSymPrim
        ))
        recordEdge(from: shapeId, atomId: atomId, tag: tag, target: newId)
        return newId
    }

    /// Create a shape with `atomId` removed (keeps existing slot indices valid).
    public func transitionDelete(from shapeId: UInt32, atomId: UInt32) -> UInt32 {
        let idx = Int(shapeId)
        let s = shapes[idx]
        let t = tables[Int(s.table)]
        guard let i = t.find(atomId, count: Int(s.tableCount)) else { return shapeId }
        let tag = Self.packEdgeTag(kind: .delete, attrs: 0, accessor: false, overflow: false)
        if let next = lookupEdge(from: shapeId, atomId: atomId, tag: tag) { return next }
        var entries = Array(t.entries[0..<Int(s.tableCount)])
        entries.remove(at: i)
        let newId = UInt32(shapes.count)
        shapes.append(Shape(
            parent: shapeId,
            atomId: 0,
            slot: 0,
            propCount: s.propCount,
            table: addTable(entries),
            tableCount: s.tableCount - 1,
            firstEdgeAtom: UInt32.max,
            firstEdgeTarget: 0,
            firstEdgeMeta: 0,
            defaultAttrsOnly: entries.allSatisfy { $0.attrs == PropAttrs.defaultData.rawValue },
            hasSymPrim: s.hasSymPrim && atomId != symPrimAtom
        ))
        recordEdge(from: shapeId, atomId: atomId, tag: tag, target: newId)
        return newId
    }

    /// Visits every property of `shapeId` in insertion order without allocating a temporary array.
    /// Safe across shape creation and re-entrant JS execution because the prefix `0..<tableCount`
    /// of a `PropertyTable` is immutable.
    @inline(__always)
    public func forEachEntry(
        of shapeId: UInt32,
        enumerableOnly: Bool = false,
        _ body: (UInt32, UInt16, PropAttrs) throws -> Void
    ) rethrows {
        let s = shapes[Int(shapeId)]
        let count = Int(s.tableCount)
        if count == 0 { return }
        let t = tables[Int(s.table)]
        for i in 0..<count {
            let e = t.entries[i]
            if !enumerableOnly || (e.attrs & PropAttrs.enumerable.rawValue) != 0 {
                try body(e.atom, e.slot, PropAttrs(rawValue: e.attrs))
            }
        }
    }

    /// Return ordered `(atomId, slot)` pairs for `Object.keys` / `Object.getOwnPropertyNames`.
    public func orderedEntries(of shapeId: UInt32, enumerableOnly: Bool = false) -> [(atomId: UInt32, slot: UInt16)] {
        let s = shapes[Int(shapeId)]
        let count = Int(s.tableCount)
        if count == 0 { return [] }
        let t = tables[Int(s.table)]
        var result: [(atomId: UInt32, slot: UInt16)] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let e = t.entries[i]
            if !enumerableOnly || (e.attrs & PropAttrs.enumerable.rawValue) != 0 {
                result.append((e.atom, e.slot))
            }
        }
        return result
    }

    struct Snapshot {
        fileprivate let shapes: [Shape]
        fileprivate let tables: [(entries: [Entry], buckets: [UInt32])]
        fileprivate let extraEdges: [ExtraEdgeEntry]
        fileprivate let extraEdgeCount: Int
        let watchedAtom: UInt32
        let symPrimAtom: UInt32

        func encodeToData() -> Data {
            var out = Data()
            func putU8(_ v: UInt8) { out.append(v) }
            func putU16(_ v: UInt16) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            }
            func putU32(_ v: UInt32) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            }
            putU32(watchedAtom)
            putU32(symPrimAtom)
            putU32(UInt32(shapes.count))
            for s in shapes {
                putU32(s.parent)
                putU32(s.atomId)
                putU16(s.slot)
                putU16(s.propCount)
                putU32(s.table)
                putU32(s.tableCount)
                putU32(s.firstEdgeAtom)
                putU32(s.firstEdgeTarget)
                putU8(s.firstEdgeMeta)
                putU8(s.defaultAttrsOnly ? 1 : 0)
                putU8(s.hasSymPrim ? 1 : 0)
                putU8(0)
            }
            putU32(UInt32(tables.count))
            for t in tables {
                putU32(UInt32(t.entries.count))
                putU32(UInt32(t.buckets.count))
                for e in t.entries {
                    putU32(e.atom)
                    putU16(e.slot)
                    putU8(e.attrs)
                    putU8(0)
                }
                for b in t.buckets {
                    putU32(b)
                }
            }
            putU32(UInt32(extraEdges.count))
            putU32(UInt32(extraEdgeCount))
            for e in extraEdges {
                putU32(e.shape)
                putU32(e.atom)
                putU32(e.target)
                putU8(e.tag)
                putU8(e.pad0)
                putU16(e.pad1)
            }
            return out
        }

        static func decode(from data: UnsafeRawBufferPointer) -> Snapshot? {
            var off = 0
            func readU8() -> UInt8? {
                guard off + 1 <= data.count else { return nil }
                let v = data[off]
                off += 1
                return v
            }
            func readU16() -> UInt16? {
                guard off + 2 <= data.count else { return nil }
                let v = UInt16(littleEndian: data.loadUnaligned(fromByteOffset: off, as: UInt16.self))
                off += 2
                return v
            }
            func readU32() -> UInt32? {
                guard off + 4 <= data.count else { return nil }
                let v = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: off, as: UInt32.self))
                off += 4
                return v
            }
            guard let watchedAtom = readU32(),
                  let symPrimAtom = readU32(),
                  let shapeCountU32 = readU32() else { return nil }
            let shapeCount = Int(shapeCountU32)
            guard shapeCount > 0 && off + shapeCount * 32 <= data.count else { return nil }
            var shapes: [Shape] = []
            shapes.reserveCapacity(shapeCount)
            for _ in 0..<shapeCount {
                guard let parent = readU32(),
                      let atomId = readU32(),
                      let slot = readU16(),
                      let propCount = readU16(),
                      let table = readU32(),
                      let tableCount = readU32(),
                      let firstEdgeAtom = readU32(),
                      let firstEdgeTarget = readU32(),
                      let firstEdgeMeta = readU8(),
                      let defaultAttrs = readU8(),
                      let hasSymPrim = readU8(),
                      readU8() != nil else { return nil }
                shapes.append(Shape(
                    parent: parent,
                    atomId: atomId,
                    slot: slot,
                    propCount: propCount,
                    table: table,
                    tableCount: tableCount,
                    firstEdgeAtom: firstEdgeAtom,
                    firstEdgeTarget: firstEdgeTarget,
                    firstEdgeMeta: firstEdgeMeta,
                    defaultAttrsOnly: defaultAttrs != 0,
                    hasSymPrim: hasSymPrim != 0
                ))
            }
            guard let tableCountU32 = readU32() else { return nil }
            let tableCount = Int(tableCountU32)
            guard tableCount > 0 else { return nil }
            var tables: [(entries: [Entry], buckets: [UInt32])] = []
            tables.reserveCapacity(tableCount)
            for _ in 0..<tableCount {
                guard let eCountU32 = readU32(), let bCountU32 = readU32() else { return nil }
                let eCount = Int(eCountU32)
                let bCount = Int(bCountU32)
                guard off + eCount * 8 + bCount * 4 <= data.count else { return nil }
                var entries: [Entry] = []
                entries.reserveCapacity(eCount)
                for _ in 0..<eCount {
                    guard let atom = readU32(), let slot = readU16(), let attrs = readU8(), readU8() != nil else { return nil }
                    entries.append(Entry(atom: atom, slot: slot, attrs: attrs))
                }
                var buckets: [UInt32] = []
                buckets.reserveCapacity(bCount)
                for _ in 0..<bCount {
                    guard let b = readU32() else { return nil }
                    buckets.append(b)
                }
                tables.append((entries: entries, buckets: buckets))
            }
            guard let extraCapU32 = readU32(), let extraCntU32 = readU32() else { return nil }
            let extraCap = Int(extraCapU32)
            let extraCnt = Int(extraCntU32)
            guard off + extraCap * 16 <= data.count else { return nil }
            var extraEdges: [ExtraEdgeEntry] = []
            extraEdges.reserveCapacity(extraCap)
            for _ in 0..<extraCap {
                guard let s = readU32(), let a = readU32(), let t = readU32(),
                      let tag = readU8(), let p0 = readU8(), let p1 = readU16() else { return nil }
                extraEdges.append(ExtraEdgeEntry(shape: s, atom: a, target: t, tag: tag, pad0: p0, pad1: p1))
            }
            return Snapshot(
                shapes: shapes,
                tables: tables,
                extraEdges: extraEdges,
                extraEdgeCount: extraCnt,
                watchedAtom: watchedAtom,
                symPrimAtom: symPrimAtom
            )
        }
    }

    func captureSnapshot() -> Snapshot {
        let shapesCopy = shapes.copyAll()
        var tablesCopy: [(entries: [Entry], buckets: [UInt32])] = []
        tablesCopy.reserveCapacity(tables.count)
        for t in tables {
            tablesCopy.append((entries: t.entries, buckets: t.buckets))
        }
        let edgesCopy: [ExtraEdgeEntry]
        if let buf = extraEdges, extraEdgeCap > 0 {
            edgesCopy = Array(UnsafeBufferPointer(start: buf, count: extraEdgeCap))
        } else {
            edgesCopy = []
        }
        return Snapshot(
            shapes: shapesCopy,
            tables: tablesCopy,
            extraEdges: edgesCopy,
            extraEdgeCount: extraEdgeCount,
            watchedAtom: watchedAtom,
            symPrimAtom: symPrimAtom
        )
    }

    func restore(from snapshot: Snapshot) {
        shapes.replaceAll(with: snapshot.shapes)
        tables.removeAll(keepingCapacity: true)
        tables.reserveCapacity(snapshot.tables.count)
        for pair in snapshot.tables {
            tables.append(PropertyTable(pair.entries, buckets: pair.buckets))
        }
        if snapshot.extraEdges.isEmpty {
            extraEdges?.deallocate()
            extraEdges = nil
            extraEdgeCap = 0
            extraEdgeCount = 0
        } else {
            let cap = snapshot.extraEdges.count
            if extraEdgeCap != cap || extraEdges == nil {
                extraEdges?.deallocate()
                extraEdges = UnsafeMutablePointer<ExtraEdgeEntry>.allocate(capacity: cap)
                extraEdgeCap = cap
            }
            snapshot.extraEdges.withUnsafeBufferPointer { buf in
                if let src = buf.baseAddress, let dst = extraEdges {
                    memcpy(dst, src, cap * MemoryLayout<ExtraEdgeEntry>.stride)
                }
            }
            extraEdgeCount = snapshot.extraEdgeCount
        }
        watchedAtom = snapshot.watchedAtom
        symPrimAtom = snapshot.symPrimAtom
        // Invalidate direct-mapped lookup/add caches so no post-checkpoint shape edges leak across rollback.
        slotKeys.initialize(repeating: .max, count: Self.cacheSize)
        addKeys.initialize(repeating: .max, count: Self.cacheSize)
    }

    /// True if any own property on `shapeId` is a canonical array index (`0 <= idx < 2^32 - 1`).
    public func shapeHasArrayIndexKey(_ shapeId: UInt32, atoms: AtomTable) -> Bool {
        let s = shapes[Int(shapeId)]
        let count = Int(s.tableCount)
        if count == 0 { return false }
        let t = tables[Int(s.table)]
        for i in 0..<count {
            if atoms.parseCanonicalArrayIndex(t.entries[i].atom) != nil {
                return true
            }
        }
        return false
    }
}
