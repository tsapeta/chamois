import CChamoisABI

private extension ChAtomMeta {
    @inline(__always) var len: Int { Int(lenAndFlags & 0x7FFF_FFFF) }
    @inline(__always) var isAscii: Bool { (lenAndFlags & 0x8000_0000) != 0 }
}

/// The atoms: one number for each property name. The names are in `ChAtomStore`, and `AtomStore.c`
/// has the hash table. C code reads the same store, and can add atoms to it.
public final class AtomTable {
    fileprivate typealias Meta = ChAtomMeta

    let store: UnsafeMutablePointer<ChAtomStore>

    @inline(__always)
    private var metaBase: UnsafeMutablePointer<Meta> { store.pointee.metas }
    @inline(__always)
    private var byteBase: UnsafeMutablePointer<UInt8> { store.pointee.bytes }
    @inline(__always)
    private var metaCount: Int { Int(store.pointee.count) }

    public var count: Int { metaCount }

    public init(initialBuckets: Int = 2048) {
        store = ch_atom_store_new(UInt32(initialBuckets))
    }

    deinit {
        ch_atom_store_free(store)
    }

    /// The hash of the `.chsnap` format (FNV-1a).
    private static func fileHash(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        bytes.reduce(2_166_136_261) { ($0 ^ UInt32($1)) &* 16_777_619 }
    }

    /// The atom of a valid UTF-8 byte slice, or nil when no such atom exists. It makes no atom.
    func existingAtom(_ buf: UnsafeBufferPointer<UInt8>) -> UInt32? {
        let atom = ch_atom_find(store, buf.baseAddress, buf.count)
        return atom == 0 ? nil : atom
    }

    /// The atom of the canonical array index `index`, or nil when no such atom exists.
    func existingAtom(index: UInt32) -> UInt32? {
        var digits = String(index)
        return digits.withUTF8 { existingAtom($0) }
    }

    /// Interns a valid UTF-8 byte slice with zero Swift `String` allocations.
    @discardableResult
    @inline(__always)
    public func internUTF8(_ buf: UnsafeBufferPointer<UInt8>) -> UInt32 {
        ch_atom_intern(store, buf.baseAddress, buf.count)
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

    /// The bytes of the name of an atom, or nil for an unknown id. They are valid until the next new atom.
    func bytes(of id: UInt32) -> UnsafeBufferPointer<UInt8>? {
        guard Int(id) < metaCount else { return nil }
        let m = metaBase[Int(id)]
        return UnsafeBufferPointer(start: byteBase.advanced(by: Int(m.off)), count: m.len)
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

    /// True when atom `id` is the name of a normal string property: not a symbol, a private field,
    /// an internal slot, a compiler helper, `__proto__`, or a canonical array index.
    public func isPlainPropertyName(_ id: UInt32) -> Bool {
        let i = Int(id)
        guard i < metaCount else { return false }
        let m = metaBase[i]
        if m.len == 0 { return true }
        let p = byteBase.advanced(by: Int(m.off))
        switch p[0] {
        case 0xEE: return !isSpecialPrefixAtom(id)
        case 0x5F: return !isCompilerHelperAtom(id) && !(m.len == 9 && memcmp(p, "__proto__", 9) == 0)
        case 0x30...0x39: return parseCanonicalArrayIndex(id) == nil
        default: return true
        }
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

    /// Whether the name starts with a digit or `-`, as the name of each finite number key does.
    @inline(__always)
    public func startsLikeNumber(_ id: UInt32) -> Bool {
        let i = Int(id)
        guard i < metaCount, metaBase[i].len > 0 else { return false }
        let first = byteBase[Int(metaBase[i].off)]
        return (first >= 0x30 && first <= 0x39) || first == 0x2D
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
        fileprivate let bytes: [UInt8]
        fileprivate let byteCount: Int
        fileprivate let metas: [Meta]
        fileprivate let buckets: [UInt32]

        func encodeToData() -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(16 + byteCount + metas.count * 12 + buckets.count * 4)
            func putU32(_ v: UInt32) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            }
            putU32(UInt32(byteCount))
            putU32(UInt32(metas.count))
            putU32(UInt32(buckets.count))
            if byteCount > 0 {
                out.append(contentsOf: bytes.prefix(byteCount))
            }
            // The file has its own hash (FNV-1a) and buckets for it. `decode` does not use them: it
            // makes the hashes and the buckets of the table.
            let hashes: [UInt32] = bytes.withUnsafeBytes { raw in
                let all = raw.bindMemory(to: UInt8.self)
                return metas.map { AtomTable.fileHash(UnsafeBufferPointer(rebasing: all[Int($0.off)..<Int($0.off) + $0.len])) }
            }
            for (m, hash) in zip(metas, hashes) {
                putU32(m.off)
                putU32(m.lenAndFlags)
                putU32(hash)
            }
            var fileBuckets = [UInt32](repeating: 0, count: buckets.count)
            for (atom, hash) in hashes.enumerated() {
                var h = Int(hash) & (fileBuckets.count - 1)
                while fileBuckets[h] != 0 { h = (h + 1) & (fileBuckets.count - 1) }
                fileBuckets[h] = UInt32(atom + 1)
            }
            for b in fileBuckets {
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
            guard bkCount > 0 && (bkCount & (bkCount - 1)) == 0 && mCount * 10 < bkCount * 7 else { return nil }
            let needed = bCount + mCount * 12 + bkCount * 4
            guard off + needed <= data.count else { return nil }
            let rawBytes = bCount > 0
                ? [UInt8](data[off..<(off + bCount)])
                : []
            off += bCount
            var metas: [Meta] = []
            metas.reserveCapacity(mCount)
            let valid = rawBytes.withUnsafeBytes { raw -> Bool in
                let all = raw.bindMemory(to: UInt8.self)
                for _ in 0..<mCount {
                    guard let mo = readU32(), let ml = readU32(), readU32() != nil else { return false }
                    let len = Int(ml & 0x7FFF_FFFF)
                    guard Int(mo) + len <= bCount else { return false }
                    let hash = ch_atom_hash(len == 0 ? nil : all.baseAddress!.advanced(by: Int(mo)), len)
                    metas.append(Meta(off: mo, lenAndFlags: ml, hash: hash))
                }
                return true
            }
            guard valid else { return nil }
            let buckets = [UInt32](unsafeUninitializedCapacity: bkCount) { buf, count in
                ch_atom_fill_buckets(buf.baseAddress, bkCountU32, metas, mCountU32)
                count = bkCount
            }
            return Snapshot(bytes: rawBytes, byteCount: bCount, metas: metas, buckets: buckets)
        }
    }

    func captureSnapshot() -> Snapshot {
        let s = store.pointee
        return Snapshot(
            bytes: Array(UnsafeBufferPointer(start: s.bytes, count: s.byteCount)),
            byteCount: s.byteCount,
            metas: Array(UnsafeBufferPointer(start: s.metas, count: Int(s.count))),
            buckets: Array(UnsafeBufferPointer(start: s.buckets, count: Int(s.bucketCap)))
        )
    }

    func restore(from snapshot: Snapshot) {
        snapshot.bytes.withUnsafeBytes { bytes in
            ch_atom_store_set(
                store, bytes.bindMemory(to: UInt8.self).baseAddress, snapshot.byteCount,
                snapshot.metas, UInt32(snapshot.metas.count), snapshot.buckets, UInt32(snapshot.buckets.count)
            )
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
    /// One shape: 32 bytes without references. The C struct has the comments of the fields.
    public typealias Shape = ChShapeDesc

    /// The shared shapes and their properties. C code reads the same store, and can add shapes to it.
    let store: UnsafeMutablePointer<ChShapeStore>

    /// The shared shapes. The ids of dictionary shapes are not below `count`.
    public struct ShapeList {
        fileprivate let store: UnsafeMutablePointer<ChShapeStore>

        @inline(__always)
        public var count: Int { Int(store.pointee.count) }

        @inline(__always)
        public subscript(index: Int) -> Shape {
            ch_shape_at(store, UInt32(truncatingIfNeeded: index)).pointee
        }

        fileprivate func copyAll() -> [Shape] {
            [Shape](unsafeUninitializedCapacity: count) { out, n in
                forEachSlab { i, slab, size in
                    memcpy(out.baseAddress! + i, slab, size * MemoryLayout<Shape>.stride)
                }
                n = count
            }
        }

        fileprivate func replaceAll(with source: [Shape]) {
            ch_shape_store_set_count(store, UInt32(source.count))
            source.withUnsafeBufferPointer { shapes in
                forEachSlab { i, slab, size in
                    memcpy(slab, shapes.baseAddress! + i, size * MemoryLayout<Shape>.stride)
                }
            }
        }

        /// Calls `body` with the index of the first shape, the slab, and the number of shapes in it.
        private func forEachSlab(_ body: (Int, UnsafeMutablePointer<Shape>, Int) -> Void) {
            let slabSize = 1 << Int(CH_SHAPE_SLAB_SHIFT)
            for i in stride(from: 0, to: count, by: slabSize) {
                body(i, ch_shape_at(store, UInt32(i)), min(slabSize, count - i))
            }
        }
    }

    @inline(__always)
    public var shapes: ShapeList { ShapeList(store: store) }
    public let rootShapeId: UInt32 = 0

    /// The live properties of all shared shapes. A shape sees a prefix of one table.
    @inline(__always)
    private var properties: PropertyStore { PropertyStore(store) }
    private typealias Entry = PropertyStore.Entry

    // MARK: Dictionary shapes

    /// The first dictionary shape id. Ids below it are shared shapes (indexes into `shapes`).
    /// The same value as `CH_SHAPE_DICT_BASE` in DispatchABI.h.
    public static let dictionaryBase: UInt32 = 0xC000_0000
    /// One past the last dictionary shape id. The ids above it are cache sentinels.
    public static let dictionaryEnd: UInt32 = 0xF000_0000
    /// A shared shape has at most this number of slots. An add to a shape that has them all gives
    /// a dictionary shape, so the slots of a shared shape always fit in 16 bits.
    public static let sharedSlotLimit = UInt16(CH_SHAPE_MAX_SLOTS)

    /// True when `shapeId` is a dictionary shape: the private shape of one object.
    // @ref LLP 0003#dictionary-shapes -- one object owns the shape; each change gives it a new id
    @inline(__always)
    public static func isDictionary(_ shapeId: UInt32) -> Bool {
        shapeId &- dictionaryBase < dictionaryEnd &- dictionaryBase
    }

    fileprivate struct DictEntry {
        var atom: UInt32
        var slot: UInt32
        var attrs: UInt8
    }

    /// The properties of one dictionary object. Entries stay in insertion order. A deleted entry
    /// stays in place with `atom == deadAtom` until the next compaction, and its slot goes to
    /// `freeSlots` for the next add.
    fileprivate final class DictionaryShape {
        static let deadAtom = UInt32.max
        var entries: [DictEntry] = []
        /// Open-addressed index: `entryIdx + 1`, 0 = empty. A power of two.
        var buckets: [UInt32] = [UInt32](repeating: 0, count: 16)
        var liveCount = 0
        /// The number of slots that the object has (used and free).
        var slotCount: UInt32 = 0
        var freeSlots: [UInt32] = []
        var nonDefaultAttrCount = 0
        var hasSymPrim = false
        var hasLazyProps = false
        /// The shape id now. 0 while the table gives it a new id.
        var id: UInt32 = 0
        /// The id before the last change, or 0. It stays valid until the next change, because
        /// the object header gets the new id some time after the change.
        var prevId: UInt32 = 0
        /// Set by `markDictionaryLive` during a sweep.
        var marked = false
        /// In `pinnedDictionaries`: a sweep keeps the shape.
        var pinned = false
        /// Cached compacted entry lists (invalidated on any add/delete/attr change).
        var cachedAllEntries: [(atomId: UInt32, slot: UInt32)]? = nil
        var cachedEnumEntries: [(atomId: UInt32, slot: UInt32)]? = nil
        var cachedEnumAttrs: [UInt8]? = nil

        init() {}

        @inline(__always)
        func invalidateEntryCache() {
            cachedAllEntries = nil
            cachedEnumEntries = nil
            cachedEnumAttrs = nil
        }

        func allEntries() -> [(atomId: UInt32, slot: UInt32)] {
            if let cached = cachedAllEntries { return cached }
            var out: [(atomId: UInt32, slot: UInt32)] = []
            out.reserveCapacity(liveCount)
            for e in entries where e.atom != Self.deadAtom {
                out.append((e.atom, e.slot))
            }
            cachedAllEntries = out
            return out
        }

        func enumerableEntries() -> [(atomId: UInt32, slot: UInt32)] {
            if let cached = cachedEnumEntries { return cached }
            var out: [(atomId: UInt32, slot: UInt32)] = []
            var attrs: [UInt8] = []
            out.reserveCapacity(liveCount)
            attrs.reserveCapacity(liveCount)
            for e in entries where e.atom != Self.deadAtom && (e.attrs & PropAttrs.enumerable.rawValue) != 0 {
                out.append((e.atom, e.slot))
                attrs.append(e.attrs)
            }
            cachedEnumEntries = out
            cachedEnumAttrs = attrs
            return out
        }

        func copy() -> DictionaryShape {
            let c = DictionaryShape()
            c.entries = entries
            c.buckets = buckets
            c.liveCount = liveCount
            c.slotCount = slotCount
            c.freeSlots = freeSlots
            c.nonDefaultAttrCount = nonDefaultAttrCount
            c.hasSymPrim = hasSymPrim
            c.hasLazyProps = hasLazyProps
            c.id = id
            c.prevId = prevId
            return c
        }

        @inline(__always)
        private static func hashAtom(_ atom: UInt32) -> Int {
            Int(atom &* 2654435761)
        }

        @inline(__always)
        func find(_ atom: UInt32) -> Int? {
            let mask = buckets.count - 1
            var h = Self.hashAtom(atom) & mask
            while true {
                let b = buckets[h]
                if b == 0 { return nil }
                if entries[Int(b - 1)].atom == atom { return Int(b - 1) }
                h = (h + 1) & mask
            }
        }

        func rebuildIndex(minBuckets: Int) {
            var cap = 16
            while cap < minBuckets { cap <<= 1 }
            buckets = [UInt32](repeating: 0, count: cap)
            let mask = cap - 1
            for i in 0..<entries.count where entries[i].atom != Self.deadAtom {
                var h = Self.hashAtom(entries[i].atom) & mask
                while buckets[h] != 0 { h = (h + 1) & mask }
                buckets[h] = UInt32(i + 1)
            }
        }

        /// Appends a live entry. A dead entry keeps its bucket until the index is built again,
        /// so the load counts the dead entries too.
        func append(_ e: DictEntry) {
            invalidateEntryCache()
            entries.append(e)
            liveCount += 1
            if e.attrs != PropAttrs.defaultData.rawValue { nonDefaultAttrCount += 1 }
            if entries.count * 10 >= buckets.count * 7 {
                let dead = entries.count - liveCount
                if dead * 2 > entries.count {
                    entries.removeAll { $0.atom == Self.deadAtom }
                }
                rebuildIndex(minBuckets: max(entries.count * 2, 16))
            } else {
                let mask = buckets.count - 1
                var h = Self.hashAtom(e.atom) & mask
                while buckets[h] != 0 { h = (h + 1) & mask }
                buckets[h] = UInt32(entries.count)
            }
        }

        func remove(at i: Int) {
            invalidateEntryCache()
            let e = entries[i]
            if e.attrs != PropAttrs.defaultData.rawValue { nonDefaultAttrCount -= 1 }
            entries[i].atom = Self.deadAtom
            liveCount -= 1
            freeSlots.append(e.slot)
            let dead = entries.count - liveCount
            if dead > 32 && dead > liveCount {
                entries.removeAll { $0.atom == Self.deadAtom }
                rebuildIndex(minBuckets: max(entries.count * 2, 16))
            }
        }

        /// Adds `atomId`, in a free slot when there is one. The caller makes sure that the shape
        /// does not have `atomId`.
        func insert(atom: UInt32, attrs: UInt8) -> UInt32 {
            let slot: UInt32
            if let free = freeSlots.popLast() {
                slot = free
            } else {
                slot = slotCount
                slotCount += 1
            }
            append(DictEntry(atom: atom, slot: slot, attrs: attrs))
            return slot
        }
    }

    /// Cached shape transitions for `Object.freeze` on plain accessor-free shared shapes.
    private var freezeTransitions: [UInt32: UInt32] = [:]

    /// The dictionary shapes, at index `id & (count - 1)`. The table gives out only ids whose
    /// index is free, so a lookup is one load. A shape is in the table one time for `id` and one
    /// time for `prevId`. The count is a power of two.
    private var dictSlots: [DictionaryShape?] = [DictionaryShape?](repeating: nil, count: 64)
    /// The number of ids in `dictSlots` (`id` and `prevId` of each shape).
    private var dictIdsInUse = 0
    private var nextDictId: UInt32 = ShapeTable.dictionaryBase

    /// The number of dictionary shapes that objects can have now.
    public private(set) var dictionaryCount = 0
    /// The value of `dictionaryCount` after the last sweep.
    public private(set) var dictionaryCountAfterSweep = 0
    /// One past the last id that the table gives out. Tests make the range small.
    public var dictionaryIdLimit: UInt32 = ShapeTable.dictionaryEnd
    /// The number of times that the ids started again at `dictionaryBase`.
    public private(set) var dictionaryIdWraps = 0
    /// Called before the table gives out an id for a second time. The receiver must remove all
    /// the dictionary shape ids from its caches: an old cache entry must not match the new owner
    /// of an id.
    // @ref LLP 0003#dictionary-shapes -- all caches drop dictionary ids before an id is used again
    public var onDictionaryIdWrap: (() -> Void)?
    /// The dictionary shape that the table made or changed last. Its object possibly does not
    /// have the id yet (the caller writes the header after it grows the slot storage, and that
    /// allocation can run a GC), so a sweep keeps the shape.
    private var lastTouchedDictionary: DictionaryShape?
    /// Dictionary shapes that a sweep keeps: the shapes of objects that JSON.parse has not
    /// completed yet. The parser keeps their ids in C locals.
    private var pinnedDictionaries: [DictionaryShape] = []
    /// True while a major or incremental GC sweep of dictionary shapes is in progress.
    /// Any dictionary shape created or mutated during the sweep is marked live immediately.
    private var dictionarySweepActive = false
    /// Called when the table has many more dictionary shapes than after the last sweep. The
    /// receiver starts a major GC soon: only a sweep releases the shapes of dead objects.
    public var onDictionarySweepWanted: (() -> Void)?
    private var dictionarySweepWanted = false
    /// The table asks for a sweep when it has more dictionary shapes than this, and more than
    /// two times the number after the last sweep.
    public var dictionarySweepMinimum = 4096

    @inline(__always)
    private func dictionaryOrNil(_ shapeId: UInt32) -> DictionaryShape? {
        guard let d = dictSlots[Int(shapeId) & (dictSlots.count - 1)], d.id == shapeId || d.prevId == shapeId else {
            return nil
        }
        return d
    }

    @inline(__always)
    private func dictionary(_ shapeId: UInt32) -> DictionaryShape {
        guard let d = dictionaryOrNil(shapeId) else {
            preconditionFailure("no object has the dictionary shape \(shapeId)")
        }
        return d
    }

    /// True when an object can have `shapeId` now.
    public func isValidShapeId(_ shapeId: UInt32) -> Bool {
        if Self.isDictionary(shapeId) { return dictionaryOrNil(shapeId) != nil }
        return Int(shapeId) < shapes.count
    }

    private func growDictSlots() {
        let old = dictSlots
        let oldMask = old.count - 1
        precondition(old.count < Int(dictionaryIdLimit &- Self.dictionaryBase), "too many dictionary objects")
        let newMask = old.count * 2 - 1
        dictSlots = [DictionaryShape?](repeating: nil, count: old.count * 2)
        for i in 0..<old.count {
            guard let d = old[i] else { continue }
            if d.id != 0 && Int(d.id) & oldMask == i { dictSlots[Int(d.id) & newMask] = d }
            if d.prevId != 0 && Int(d.prevId) & oldMask == i { dictSlots[Int(d.prevId) & newMask] = d }
        }
    }

    /// Gives `d` an id that no cache can have: the ids go up, and `onDictionaryIdWrap` clears
    /// the caches before the ids start again.
    private func assignDictionaryId(_ d: DictionaryShape) {
        if (dictIdsInUse + 1) * 2 > dictSlots.count { growDictSlots() }
        let mask = dictSlots.count - 1
        while true {
            if nextDictId >= dictionaryIdLimit {
                nextDictId = Self.dictionaryBase
                dictionaryIdWraps += 1
                memset(slotKeys, 0, Self.cacheSize * MemoryLayout<UInt64>.stride)
                onDictionaryIdWrap?()
            }
            let id = nextDictId
            nextDictId &+= 1
            if dictSlots[Int(id) & mask] == nil {
                dictSlots[Int(id) & mask] = d
                dictIdsInUse += 1
                d.id = id
                return
            }
        }
    }

    private func releaseDictionaryId(_ id: UInt32) {
        guard id != 0 else { return }
        dictSlots[Int(id) & (dictSlots.count - 1)] = nil
        dictIdsInUse -= 1
    }

    /// Gives a changed dictionary shape its new id. `shapeId` is the id that the object has
    /// now. It stays valid as `prevId`, because the caller writes the new id to the object
    /// header later, possibly after a GC.
    private func renewDictionaryId(_ d: DictionaryShape, from shapeId: UInt32) -> UInt32 {
        // Usually `shapeId` is `d.id`. It is `d.prevId` when the object did not get the id of
        // the change before (an allocation failed between the change and the header write).
        releaseDictionaryId(shapeId == d.id ? d.prevId : d.id)
        d.prevId = shapeId
        d.id = 0
        assignDictionaryId(d)
        if dictionarySweepActive { d.marked = true }
        lastTouchedDictionary = d
        return d.id
    }

    private func registerDictionary(_ d: DictionaryShape) -> UInt32 {
        d.prevId = 0
        assignDictionaryId(d)
        if dictionarySweepActive { d.marked = true }
        lastTouchedDictionary = d
        dictionaryCount += 1
        if !dictionarySweepWanted && dictionaryCount > max(dictionarySweepMinimum, 2 * dictionaryCountAfterSweep) {
            dictionarySweepWanted = true
            onDictionarySweepWanted?()
        }
        return d.id
    }

    private func dictionaryCopy(ofShared shapeId: UInt32) -> DictionaryShape {
        let s = shapes[Int(shapeId)]
        let d = DictionaryShape()
        let count = Int(s.tableCount)
        d.entries.reserveCapacity(count + 8)
        var bucketCap = 16
        while bucketCap < count * 2 { bucketCap <<= 1 }
        d.buckets = [UInt32](repeating: 0, count: bucketCap)
        d.slotCount = UInt32(s.propCount)
        d.hasSymPrim = s.special & UInt8(CH_SHAPE_HAS_SYM_PRIM) != 0
        d.hasLazyProps = s.special & UInt8(CH_SHAPE_HAS_LAZY_PROPS) != 0
        var used = [Bool](repeating: false, count: Int(s.propCount))
        for i in 0..<count {
            let e = properties.entry(s.table, i)
            d.append(DictEntry(atom: e.atom, slot: UInt32(e.slot), attrs: e.attrs))
            used[Int(e.slot)] = true
        }
        if count < Int(s.propCount) {
            var slot = Int(s.propCount) - 1
            while slot >= 0 {
                if !used[slot] { d.freeSlots.append(UInt32(slot)) }
                slot -= 1
            }
        }
        return d
    }

    /// Makes a dictionary shape with the properties of `shapeId` in the same slots, for one
    /// object. The caller gives the new shape to that object only. When `shapeId` is a shared
    /// shape, the slots that deletes left without a property become free slots. When `shapeId`
    /// is a dictionary shape, the result is a copy for a second object.
    ///
    /// A dictionary shape id identifies one layout, as a shared shape id does: each add, delete,
    /// and attribute change gives the shape a new id, so a cache entry for the old id matches
    /// no object.
    // @ref LLP 0003#dictionary-shapes -- give the result to exactly one object
    public func makeDictionary(from shapeId: UInt32) -> UInt32 {
        let d = Self.isDictionary(shapeId) ? dictionary(shapeId).copy() : dictionaryCopy(ofShared: shapeId)
        return registerDictionary(d)
    }

    /// The shape for a new object that gets the layout of `shapeId`: `shapeId` when it is a
    /// shared shape, or a new copy of a dictionary shape.
    @inline(__always)
    public func shapeForNewObject(_ shapeId: UInt32) -> UInt32 {
        Self.isDictionary(shapeId) ? makeDictionary(from: shapeId) : shapeId
    }

    /// The number of slots of the shape that have no property (deletes left them).
    public func deadSlotCount(of shapeId: UInt32) -> Int {
        if Self.isDictionary(shapeId) { return dictionary(shapeId).freeSlots.count }
        let s = shapes[Int(shapeId)]
        return Int(s.propCount) - Int(s.tableCount)
    }

    private func forEachDictionary(_ body: (DictionaryShape) -> Void) {
        let mask = dictSlots.count - 1
        for i in 0..<dictSlots.count {
            if let d = dictSlots[i], Int(d.id) & mask == i { body(d) }
        }
    }

    /// Starts a sweep of the dictionary shapes: after it, `markDictionaryLive` marks the shape
    /// of each object that is alive, and `sweepUnmarkedDictionaries` releases the others.
    public func beginDictionarySweep() {
        dictionarySweepActive = true
        forEachDictionary { $0.marked = false }
    }

    /// Cancels an active dictionary sweep without releasing any shapes (used if an incremental
    /// cycle is aborted before completion).
    public func cancelDictionarySweep() {
        dictionarySweepActive = false
    }

    @inline(__always)
    public func markDictionaryLive(_ shapeId: UInt32) {
        dictionaryOrNil(shapeId)?.marked = true
    }

    /// Keeps the dictionary shape `shapeId` through sweeps until `unpinDictionaries`. Use it
    /// for a shape whose id is only in a C local for more than one allocation.
    public func pinDictionary(_ shapeId: UInt32) {
        guard let d = dictionaryOrNil(shapeId), !d.pinned else { return }
        d.pinned = true
        pinnedDictionaries.append(d)
    }

    /// The number of pinned shapes: the argument for `unpinDictionaries(to:)` at the end of a scope.
    public var dictionaryPinCount: Int { pinnedDictionaries.count }

    /// Removes the pins that were added after the pin count was `count`.
    public func unpinDictionaries(to count: Int) {
        while pinnedDictionaries.count > count {
            pinnedDictionaries.removeLast().pinned = false
        }
    }

    /// Releases the dictionary shapes that no live object has. The shape that the table changed
    /// last and the pinned shapes stay, because their objects possibly do not have the ids yet.
    /// Returns the number of released shapes.
    @discardableResult
    public func sweepUnmarkedDictionaries() -> Int {
        var dead: [DictionaryShape] = []
        forEachDictionary { d in
            if !d.marked && !d.pinned && d !== lastTouchedDictionary { dead.append(d) }
        }
        for d in dead {
            releaseDictionaryId(d.id)
            releaseDictionaryId(d.prevId)
            d.id = 0
            d.prevId = 0
        }
        dictionarySweepActive = false
        dictionaryCount -= dead.count
        dictionaryCountAfterSweep = dictionaryCount
        dictionarySweepWanted = false
        return dead.count
    }

    @inline(__always)
    private func entry(of shapeId: UInt32, atomId: UInt32) -> Entry? {
        let s = shapes[Int(shapeId)]
        guard let i = properties.find(atomId, in: s.table, count: Int(s.tableCount)) else { return nil }
        return properties.entry(s.table, i)
    }

    /// The number of property entries that all tables hold together (for tests: it grows linearly
    /// when an object gets properties one by one).
    public var storedEntryCount: Int {
        properties.storedEntryCount
    }

    private func allDefaultAttrs(_ table: UInt32) -> Bool {
        (0..<properties.count(of: table)).allSatisfy { properties.entry(table, $0).attrs == PropAttrs.defaultData.rawValue }
    }

    /// The number of live properties of the shape.
    public func liveCount(of shapeId: UInt32) -> Int {
        if Self.isDictionary(shapeId) { return dictionary(shapeId).liveCount }
        return Int(shapes[Int(shapeId)].tableCount)
    }

    /// No property of the shape has non-default attributes.
    public func hasDefaultAttrsOnly(_ shapeId: UInt32) -> Bool {
        if Self.isDictionary(shapeId) { return dictionary(shapeId).nonDefaultAttrCount == 0 }
        return shapes[Int(shapeId)].defaultAttrsOnly != 0
    }

    /// The tag of the transition that adds a data property with default attributes in an inline slot.
    private static let plainAddTag = ch_shape_edge_tag(
        CH_SHAPE_ADD, UInt32(PropAttrs.defaultData.rawValue), 0, 0
    )

    @inline(__always)
    private func lookupEdge(from shapeId: UInt32, atomId: UInt32, tag: UInt8) -> UInt32? {
        let target = ch_shape_edge(store, shapeId, atomId, tag)
        return target == CH_SHAPE_NONE ? nil : target
    }

    /// Adds a shape with the first `tableCount` entries of `table` as its properties. The caller
    /// records the transition to it.
    private func appendShape(
        parent: UInt32,
        atomId: UInt32 = 0,
        slot: UInt16 = 0,
        propCount: UInt16,
        table: UInt32,
        tableCount: UInt32,
        defaultAttrsOnly: Bool,
        special: UInt8
    ) -> UInt32 {
        ch_shape_append(store, Shape(
            parent: parent,
            atomId: atomId,
            slot: slot,
            propCount: propCount,
            table: table,
            tableCount: tableCount,
            firstEdgeAtom: CH_SHAPE_NONE,
            firstEdgeTarget: 0,
            firstEdgeMeta: 0,
            defaultAttrsOnly: defaultAttrsOnly ? 1 : 0,
            special: special,
            simple: UInt8(CH_SHAPE_SIMPLE_UNKNOWN)
        ))
    }

    /// `inlineCap` for objects that keep every slot of the shape inline.
    public static let allInline: UInt16 = .max

    /// Direct-mapped caches in front of the per-shape tables. A shape's slot map never changes and
    /// its transition edges are never removed, so an entry never goes stale. Keys are
    /// Descriptor for one unique new property added via `transitionAddBatch`.
    public struct BatchEntry {
        public var atom: UInt32
        public var attrs: UInt8
        public var isAccessor: Bool

        @inline(__always)
        public init(atom: UInt32, attrs: UInt8, isAccessor: Bool) {
            self.atom = atom
            self.attrs = attrs
            self.isAccessor = isAccessor
        }
    }

    private struct BatchCacheSlot {
        var hash: UInt64 = 0
        var startShape: UInt32 = UInt32.max
        var targetShape: UInt32 = 0
        var inlineKey: UInt16 = 0
        var addedCount: UInt16 = 0
        var accMask: UInt64 = 0
    }

    private static let batchCacheSize = 512
    private static let batchCacheMask = batchCacheSize - 1
    private var batchCache: UnsafeMutablePointer<BatchCacheSlot>? = nil

    /// `(shape << 32) | atom`; `0` marks an empty entry (atom 0 is reserved, so every real key is non-zero).
    private static let cacheBits: UInt64 = 11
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
    public var watchedAtom: UInt32 {
        get { store.pointee.watchedAtom }
        set { store.pointee.watchedAtom = newValue }
    }
    public var watchedAtomFlag: UnsafeMutablePointer<UInt32>? {
        get { store.pointee.watchedAtomFlag }
        set { store.pointee.watchedAtomFlag = newValue }
    }
    /// Internal boxed-primitive atom tracked in O(1) via `Shape.hasSymPrim`.
    public var symPrimAtom: UInt32 {
        get { store.pointee.symPrimAtom }
        set { store.pointee.symPrimAtom = newValue }
    }
    /// Internal lazy-property table atom tracked in O(1) via `Shape.hasLazyProps`.
    public var lazyPropsAtom: UInt32 {
        get { store.pointee.lazyPropsAtom }
        set { store.pointee.lazyPropsAtom = newValue }
    }

    public init() {
        // Use calloc so zero-sentinel cache pages stay clean until actually written.
        slotKeys = calloc(Self.cacheSize, MemoryLayout<UInt64>.stride)!.assumingMemoryBound(to: UInt64.self)
        slotVals = calloc(Self.cacheSize, MemoryLayout<UInt32>.stride)!.assumingMemoryBound(to: UInt32.self)
        addKeys = calloc(Self.cacheSize, MemoryLayout<UInt64>.stride)!.assumingMemoryBound(to: UInt64.self)
        addVals = calloc(Self.cacheSize, MemoryLayout<UInt64>.stride)!.assumingMemoryBound(to: UInt64.self)
        store = ch_shape_store_new()
        // The root shape: no properties, and no property changed the default attributes.
        _ = properties.addTable(capacity: 0)
        _ = appendShape(
            parent: 0, propCount: 0, table: 0, tableCount: 0,
            defaultAttrsOnly: true, special: 0
        )
    }

    /// The number of slots that an object with the shape has: its live properties and the
    /// slots that deletes left.
    @inline(__always)
    public func propCount(of shapeId: UInt32) -> UInt32 {
        if Self.isDictionary(shapeId) { return dictionary(shapeId).slotCount }
        return UInt32(shapes[Int(shapeId)].propCount)
    }

    @inline(__always)
    public func hasSymPrim(_ shapeId: UInt32) -> Bool {
        if Self.isDictionary(shapeId) { return dictionary(shapeId).hasSymPrim }
        return shapes[Int(shapeId)].special & UInt8(CH_SHAPE_HAS_SYM_PRIM) != 0
    }

    @inline(__always)
    public func hasLazyProps(_ shapeId: UInt32) -> Bool {
        if Self.isDictionary(shapeId) { return dictionary(shapeId).hasLazyProps }
        return shapes[Int(shapeId)].special & UInt8(CH_SHAPE_HAS_LAZY_PROPS) != 0
    }

    deinit {
        free(slotKeys)
        free(slotVals)
        free(addKeys)
        free(addVals)
        batchCache?.deallocate()
        ch_shape_store_free(store)
    }

    /// The slot of the property. A slot of a shared shape is below `sharedSlotLimit`; only a
    /// dictionary shape has larger slots.
    @inline(__always)
    public func lookupSlot(shapeId: UInt32, atomId: UInt32) -> UInt32? {
        if atomId == 0 { return nil }
        let key = (UInt64(shapeId) << 32) | UInt64(atomId)
        let h = Self.cacheIndex(key)
        if slotKeys[h] == key {
            let v = slotVals[h]
            return v == UInt32.max ? nil : v
        }
        return lookupSlotMiss(shapeId: shapeId, atomId: atomId, key: key, h: h)
    }

    @inline(never)
    private func lookupSlotMiss(shapeId: UInt32, atomId: UInt32, key: UInt64, h: Int) -> UInt32? {
        if Self.isDictionary(shapeId) {
            // The lookup in a dictionary shape is one hash probe, so the cache does not hold it.
            let d = dictionary(shapeId)
            guard let i = d.find(atomId) else { return nil }
            return d.entries[i].slot
        }
        let slot = entry(of: shapeId, atomId: atomId)?.slot
        slotKeys[h] = key
        slotVals[h] = slot.map { UInt32($0) } ?? UInt32.max
        return slot.map { UInt32($0) }
    }

    @inline(__always)
    public func attrs(of shapeId: UInt32, atomId: UInt32) -> PropAttrs {
        if Self.isDictionary(shapeId) {
            let d = dictionary(shapeId)
            if d.nonDefaultAttrCount == 0 { return .defaultData }
            guard let i = d.find(atomId) else { return .defaultData }
            return PropAttrs(rawValue: d.entries[i].attrs)
        }
        if shapes[Int(shapeId)].defaultAttrsOnly != 0 { return .defaultData }
        return PropAttrs(rawValue: entry(of: shapeId, atomId: atomId)?.attrs ?? PropAttrs.defaultData.rawValue)
    }

    @inline(__always)
    public func lookupSlotAndAttrs(shapeId: UInt32, atomId: UInt32) -> (slot: UInt32, attrs: PropAttrs)? {
        if Self.isDictionary(shapeId) {
            let d = dictionary(shapeId)
            guard let i = d.find(atomId) else { return nil }
            return (d.entries[i].slot, PropAttrs(rawValue: d.entries[i].attrs))
        }
        guard let e = entry(of: shapeId, atomId: atomId) else { return nil }
        return (UInt32(e.slot), PropAttrs(rawValue: e.attrs))
    }

    /// The shape of a large object literal with the names `atoms`. `nil` when a name occurs two times.
    // @ref LLP 0003#shapes-of-large-literals -- C code and Swift must get the same shape
    func shapeOfLiteral(_ atoms: [UInt32], inlineCap: UInt16) -> UInt32? {
        let shape = ch_shape_of_literal(store, atoms, UInt32(atoms.count), UInt32(inlineCap))
        return shape == CH_SHAPE_NONE ? nil : shape
    }

    /// Resolve or create a single target shape adding `entries` (all unique atoms not yet in
    /// `startShape`) in one shot without allocating intermediate shapes or transition edges.
    /// Returns `nil` when `startShape` is a dictionary shape, contains deleted holes, exceeds the
    /// shared slot limit, or already contains any atom in `entries` (caller falls back to
    /// per-property transitions).
    // @ref LLP 0003#batch-shape-transitions -- Single-shot batch shape resolution with lazy 512-slot cache
    public func transitionAddBatch(
        from startShape: UInt32,
        inlineCap: UInt16,
        entries: UnsafeBufferPointer<BatchEntry>
    ) -> (nextShape: UInt32, firstSlot: UInt32)? {
        let addCount = entries.count
        if addCount == 0 {
            return (startShape, propCount(of: startShape))
        }
        if Self.isDictionary(startShape) { return nil }
        let parentIdx = Int(startShape)
        let parent = shapes[parentIdx]
        if parent.propCount != parent.tableCount { return nil }
        let existingCount = Int(parent.propCount)
        let totalCount = existingCount + addCount
        if totalCount > Int(Self.sharedSlotLimit) { return nil }

        // If the object already has properties, reject if any incoming atom overwrites an existing slot.
        if existingCount > 0 {
            for k in 0..<addCount {
                if properties.find(entries[k].atom, in: parent.table, count: existingCount) != nil { return nil }
            }
        }

        // @ref LLP 0003#inline-slot-invariance -- Preserve exact inline/overflow split across shared shapes
        let effectiveInlineKey: UInt16 = (totalCount <= Int(inlineCap)) ? Self.allInline : inlineCap

        var h: UInt64 = 14695981039346656037
        h ^= UInt64(startShape)
        h &*= 1099511628211
        h ^= UInt64(effectiveInlineKey) | (UInt64(addCount) << 16)
        h &*= 1099511628211

        var accMask: UInt64 = 0
        var hasHighAccessor = false
        var allDefaultAttrs = true
        var batchHasSymPrim = false
        var batchHasLazy = false
        let watch = watchedAtom
        let symAtom = symPrimAtom
        let lazyAtom = lazyPropsAtom
        let parentHasLazy = parent.special & UInt8(CH_SHAPE_HAS_LAZY_PROPS) != 0

        for k in 0..<addCount {
            let e = entries[k]
            let a = e.atom
            let at = e.attrs
            let isAcc = e.isAccessor
            if at != PropAttrs.defaultData.rawValue { allDefaultAttrs = false }
            if isAcc {
                if k < 64 { accMask |= (1 &<< k) } else { hasHighAccessor = true }
            }
            if a == watch { watchedAtomFlag?.pointee = 1 }
            if a == symAtom { batchHasSymPrim = true }
            if a == lazyAtom { batchHasLazy = true }
            let packed = UInt64(a) | (UInt64(at) << 32) | (isAcc ? (1 << 40) : 0)
            h ^= packed
            h &*= 1099511628211
        }

        let cacheable = !parentHasLazy && !batchHasLazy && !hasHighAccessor && addCount <= Int(UInt16.max)
        let cacheSlotIdx = Int(truncatingIfNeeded: (h ^ (h >> 32))) & Self.batchCacheMask
        if cacheable, let cache = batchCache {
            let c = cache[cacheSlotIdx]
            if c.hash == h &&
               c.startShape == startShape &&
               c.inlineKey == effectiveInlineKey &&
               Int(c.addedCount) == addCount &&
               c.accMask == accMask {
                let targetShape = shapes[Int(c.targetShape)]
                var matched = true
                for k in 0..<addCount {
                    let existingE = properties.entry(targetShape.table, existingCount + k)
                    let wantE = entries[k]
                    if existingE.atom != wantE.atom || existingE.attrs != wantE.attrs {
                        matched = false
                        break
                    }
                }
                if matched {
                    return (c.targetShape, UInt32(existingCount))
                }
            }
        }

        let tableId = properties.addTable(copying: parent.table, count: existingCount, extra: addCount)
        for k in 0..<addCount {
            let e = entries[k]
            properties.appendUnindexed(Entry(atom: e.atom, slot: UInt16(existingCount + k), attrs: e.attrs), to: tableId)
        }
        properties.buildIndexIfNeeded(tableId)
        let newId = appendShape(
            parent: startShape,
            atomId: entries[addCount - 1].atom,
            slot: UInt16(totalCount - 1),
            propCount: UInt16(totalCount),
            table: tableId,
            tableCount: UInt32(totalCount),
            defaultAttrsOnly: parent.defaultAttrsOnly != 0 && allDefaultAttrs,
            special: parent.special | (batchHasSymPrim ? UInt8(CH_SHAPE_HAS_SYM_PRIM) : 0) | (batchHasLazy ? UInt8(CH_SHAPE_HAS_LAZY_PROPS) : 0)
        )

        if cacheable {
            let cache: UnsafeMutablePointer<BatchCacheSlot>
            if let existing = batchCache {
                cache = existing
            } else {
                let allocated = UnsafeMutablePointer<BatchCacheSlot>.allocate(capacity: Self.batchCacheSize)
                allocated.initialize(repeating: BatchCacheSlot(), count: Self.batchCacheSize)
                batchCache = allocated
                cache = allocated
            }
            cache[cacheSlotIdx] = BatchCacheSlot(
                hash: h,
                startShape: startShape,
                targetShape: newId,
                inlineKey: effectiveInlineKey,
                addedCount: UInt16(addCount),
                accMask: accMask
            )
        }

        return (newId, UInt32(existingCount))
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
    ) -> (nextShape: UInt32, slot: UInt32) {
        if Self.isDictionary(shapeId) {
            let d = dictionary(shapeId)
            if let i = d.find(atomId) { return (shapeId, d.entries[i].slot) }
            let slot = dictionaryInsert(d, atomId: atomId, attrs: attrs)
            return (renewDictionaryId(d, from: shapeId), slot)
        }
        let idx = Int(shapeId)
        if let existing = lookupSlot(shapeId: shapeId, atomId: atomId) {
            return (shapeId, existing)
        }
        if shapes[idx].propCount >= Self.sharedSlotLimit {
            // All the slots of a shared shape are in use: the object gets a dictionary shape. No
            // edge leads to it, so each call gives a new one.
            let d = dictionaryCopy(ofShared: shapeId)
            let slot = dictionaryInsert(d, atomId: atomId, attrs: attrs)
            return (registerDictionary(d), slot)
        }
        let newSlot = shapes[idx].propCount
        let overflow = newSlot >= inlineCap
        let tag = ch_shape_edge_tag(CH_SHAPE_ADD, UInt32(attrs.rawValue), accessor ? 1 : 0, overflow ? 1 : 0)
        let plain = tag == Self.plainAddTag && !unique && atomId != 0
        let addKey = (UInt64(shapeId) << 32) | UInt64(atomId)
        let addIdx = Self.cacheIndex(addKey)
        if plain && addKeys[addIdx] == addKey {
            let v = addVals[addIdx]
            return (UInt32(truncatingIfNeeded: v), UInt32(truncatingIfNeeded: v >> 32))
        }
        if !unique, let next = lookupEdge(from: shapeId, atomId: atomId, tag: tag) {
            let slot = shapes[Int(next)].slot
            if plain {
                addKeys[addIdx] = addKey
                addVals[addIdx] = UInt64(next) | (UInt64(slot) << 32)
            }
            return (next, UInt32(slot))
        }
        let newId = ch_shape_add_property(store, shapeId, atomId, UInt32(attrs.rawValue), tag, unique ? 1 : 0)
        if plain {
            addKeys[addIdx] = addKey
            addVals[addIdx] = UInt64(newId) | (UInt64(newSlot) << 32)
        }
        return (newId, UInt32(newSlot))
    }

    /// Adds `atomId` to a dictionary shape that does not have it. Returns the slot.
    private func dictionaryInsert(_ d: DictionaryShape, atomId: UInt32, attrs: PropAttrs) -> UInt32 {
        let slot = d.insert(atom: atomId, attrs: attrs.rawValue)
        if atomId == symPrimAtom { d.hasSymPrim = true }
        if atomId == lazyPropsAtom { d.hasLazyProps = true }
        if atomId == watchedAtom {
            watchedAtomFlag?.pointee = 1
        }
        return slot
    }

    /// The shape that `transitionAdd` gives when it adds `atomId` as a data property with `attrs` to
    /// an object of `shapeId` with `inlineCap` inline slots, or nil when that edge does not exist
    /// yet. It never makes a shape.
    public func existingAdd(from shapeId: UInt32, atomId: UInt32, inlineCap: UInt16, attrs: PropAttrs) -> UInt32? {
        if Self.isDictionary(shapeId) { return nil }
        guard lookupSlot(shapeId: shapeId, atomId: atomId) == nil else { return nil }
        let overflow = shapes[Int(shapeId)].propCount >= inlineCap
        let tag = ch_shape_edge_tag(CH_SHAPE_ADD, UInt32(attrs.rawValue), 0, overflow ? 1 : 0)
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
        if Self.isDictionary(shapeId) {
            let d = dictionary(shapeId)
            guard let i = d.find(atomId) else { return shapeId }
            let old = d.entries[i].attrs
            if old == attrs.rawValue && !kindChanged { return shapeId }
            if old != attrs.rawValue {
                if old != PropAttrs.defaultData.rawValue { d.nonDefaultAttrCount -= 1 }
                if attrs != .defaultData { d.nonDefaultAttrCount += 1 }
                d.entries[i].attrs = attrs.rawValue
                d.invalidateEntryCache()
            }
            return renewDictionaryId(d, from: shapeId)
        }
        let idx = Int(shapeId)
        let s = shapes[idx]
        guard let i = properties.find(atomId, in: s.table, count: Int(s.tableCount)) else { return shapeId }
        if !kindChanged && self.attrs(of: shapeId, atomId: atomId) == attrs { return shapeId }
        let tag = ch_shape_edge_tag(CH_SHAPE_SET_ATTRS, UInt32(attrs.rawValue), accessor ? 1 : 0, 0)
        if let next = lookupEdge(from: shapeId, atomId: atomId, tag: tag) { return next }
        let table = properties.addTable(copying: s.table, count: Int(s.tableCount))
        properties.updateAttrs(table, i, attrs.rawValue)
        properties.buildIndexIfNeeded(table)
        let newId = appendShape(
            parent: shapeId, propCount: s.propCount, table: table, tableCount: s.tableCount,
            defaultAttrsOnly: allDefaultAttrs(table), special: s.special
        )
        ch_shape_record_edge(store, shapeId, atomId, tag, newId)
        return newId
    }

    /// Transitions a plain shared shape (no lazy properties, not a dictionary) to an identical-layout
    /// frozen shape where every slot is non-writable and non-configurable (preserving enumerability), except the
    /// slots of hidden properties (`JSVM.isHiddenAtom`).
    /// Cached per source shapeId so repeated `Object.freeze` calls share one shape transition.
    func transitionFreeze(from shapeId: UInt32, isHidden: (UInt32) -> Bool) -> UInt32? {
        if shapeId == 0 || Self.isDictionary(shapeId) { return nil }
        if let cached = freezeTransitions[shapeId] { return cached }
        let s = shapes[Int(shapeId)]
        if s.special & UInt8(CH_SHAPE_HAS_LAZY_PROPS) != 0 { return nil }
        let count = Int(s.tableCount)
        let thawed = PropAttrs.writable.rawValue | PropAttrs.configurable.rawValue
        let changes = (0..<count).filter {
            let entry = properties.entry(s.table, $0)
            return (entry.attrs & thawed) != 0 && !isHidden(entry.atom)
        }
        if changes.isEmpty {
            freezeTransitions[shapeId] = shapeId
            return shapeId
        }
        let table = properties.addTable(copying: s.table, count: count)
        for i in changes {
            properties.updateAttrs(table, i, properties.entry(table, i).attrs & ~thawed)
        }
        properties.buildIndexIfNeeded(table)
        let newId = appendShape(
            parent: shapeId, propCount: s.propCount, table: table, tableCount: s.tableCount,
            defaultAttrsOnly: false, special: s.special
        )
        freezeTransitions[shapeId] = newId
        return newId
    }

    /// Create a shape with `atomId` removed (keeps existing slot indices valid).
    public func transitionDelete(from shapeId: UInt32, atomId: UInt32) -> UInt32 {
        if Self.isDictionary(shapeId) {
            let d = dictionary(shapeId)
            guard let i = d.find(atomId) else { return shapeId }
            d.remove(at: i)
            if atomId == symPrimAtom { d.hasSymPrim = false }
            if atomId == lazyPropsAtom { d.hasLazyProps = false }
            return renewDictionaryId(d, from: shapeId)
        }
        let idx = Int(shapeId)
        let s = shapes[idx]
        guard let i = properties.find(atomId, in: s.table, count: Int(s.tableCount)) else { return shapeId }
        let tag = ch_shape_edge_tag(CH_SHAPE_DELETE, 0, 0, 0)
        if let next = lookupEdge(from: shapeId, atomId: atomId, tag: tag) { return next }
        let table = properties.addTable(copying: s.table, count: Int(s.tableCount))
        properties.removeEntry(table, i)
        properties.buildIndexIfNeeded(table)
        var special = s.special
        if atomId == symPrimAtom { special &= ~UInt8(CH_SHAPE_HAS_SYM_PRIM) }
        if atomId == lazyPropsAtom { special &= ~UInt8(CH_SHAPE_HAS_LAZY_PROPS) }
        let newId = appendShape(
            parent: shapeId, propCount: s.propCount, table: table, tableCount: s.tableCount - 1,
            defaultAttrsOnly: allDefaultAttrs(table), special: special
        )
        ch_shape_record_edge(store, shapeId, atomId, tag, newId)
        return newId
    }

    /// Visits every property of `shapeId` in insertion order without allocating a temporary array.
    /// Safe across shape creation and re-entrant JS execution because the prefix `0..<tableCount`
    /// of a table does not change. Each step reads the entry through `properties`, because `body`
    /// can add shapes, and then the entries can move.
    @inline(__always)
    public func forEachEntry(
        of shapeId: UInt32,
        enumerableOnly: Bool = false,
        _ body: (UInt32, UInt32, PropAttrs) throws -> Void
    ) rethrows {
        if Self.isDictionary(shapeId) {
            let d = dictionary(shapeId)
            // `body` can run JS that changes the dictionary: Swift Array COW keeps the snapshot safe.
            if enumerableOnly {
                let list = d.enumerableEntries()
                let attrsList = d.cachedEnumAttrs!
                for i in 0..<list.count {
                    try body(list[i].atomId, list[i].slot, PropAttrs(rawValue: attrsList[i]))
                }
            } else {
                let snapshot = d.entries
                for e in snapshot where e.atom != DictionaryShape.deadAtom {
                    try body(e.atom, e.slot, PropAttrs(rawValue: e.attrs))
                }
            }
            return
        }
        let s = shapes[Int(shapeId)]
        let count = Int(s.tableCount)
        if count == 0 { return }
        for i in 0..<count {
            let e = properties.entry(s.table, i)
            if !enumerableOnly || (e.attrs & PropAttrs.enumerable.rawValue) != 0 {
                try body(e.atom, UInt32(e.slot), PropAttrs(rawValue: e.attrs))
            }
        }
    }

    /// Return ordered `(atomId, slot)` pairs for `Object.keys` / `Object.getOwnPropertyNames`.
    public func orderedEntries(of shapeId: UInt32, enumerableOnly: Bool = false) -> [(atomId: UInt32, slot: UInt32)] {
        var result: [(atomId: UInt32, slot: UInt32)] = []
        if Self.isDictionary(shapeId) {
            let d = dictionary(shapeId)
            return enumerableOnly ? d.enumerableEntries() : d.allEntries()
        }
        let s = shapes[Int(shapeId)]
        let count = Int(s.tableCount)
        if count == 0 { return [] }
        result.reserveCapacity(count)
        for i in 0..<count {
            let e = properties.entry(s.table, i)
            if !enumerableOnly || (e.attrs & PropAttrs.enumerable.rawValue) != 0 {
                result.append((e.atom, UInt32(e.slot)))
            }
        }
        return result
    }

    struct Snapshot {
        fileprivate let shapes: [Shape]
        fileprivate let properties: PropertyStore.Snapshot
        fileprivate let extraEdges: [ChExtraEdgeEntry]
        fileprivate let extraEdgeCount: Int
        fileprivate let dictionaries: [DictionaryShape]
        /// The size of the id table. The ids of the dictionaries have different indexes in a
        /// table of this size (and in each larger table), but not always in a smaller one.
        let dictSlotCount: Int
        let nextDictId: UInt32
        let dictionaryCountAfterSweep: Int
        let dictionaryIdWraps: Int
        let watchedAtom: UInt32
        let symPrimAtom: UInt32

        func encodeToData() -> [UInt8] {
            var out: [UInt8] = []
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
                putU8(s.defaultAttrsOnly)
                putU8(s.special & UInt8(CH_SHAPE_HAS_SYM_PRIM) != 0 ? 1 : 0)
                putU8(s.special & UInt8(CH_SHAPE_HAS_LAZY_PROPS) != 0 ? 1 : 0)
            }
            putU32(UInt32(properties.tableCount))
            for i in 0..<properties.tableCount {
                properties.withTable(i) { entries, buckets in
                    putU32(UInt32(entries.count))
                    putU32(UInt32(buckets.count))
                    for e in entries {
                        putU32(e.atom)
                        putU16(e.slot)
                        putU8(e.attrs)
                        putU8(0)
                    }
                    for b in buckets {
                        putU32(b)
                    }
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
            // Dictionary shapes (LLP 0003#dictionary-shapes). The object cells of the heap image
            // hold these ids. The hash index of each shape is built again in `decode`.
            putU32(Self.dictionaryTailTag)
            putU32(UInt32(dictSlotCount))
            putU32(nextDictId)
            putU32(UInt32(clamping: dictionaryCountAfterSweep))
            putU32(UInt32(clamping: dictionaryIdWraps))
            putU32(UInt32(dictionaries.count))
            for d in dictionaries {
                putU32(d.id)
                putU32(d.prevId)
                putU32(d.slotCount)
                putU8(d.hasSymPrim ? 1 : 0)
                putU8(d.hasLazyProps ? 1 : 0)
                putU16(0)
                putU32(UInt32(d.entries.count))
                for e in d.entries {
                    putU32(e.atom)
                    putU32(e.slot)
                    putU8(e.attrs)
                    putU8(0)
                    putU16(0)
                }
                putU32(UInt32(d.freeSlots.count))
                for f in d.freeSlots {
                    putU32(f)
                }
            }
            return out
        }

        /// "DICT": starts the dictionary shape data, after the extra edges.
        private static let dictionaryTailTag: UInt32 = 0x5443_4944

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
                      let hasLazyProps = readU8() else { return nil }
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
                    defaultAttrsOnly: defaultAttrs != 0 ? 1 : 0,
                    special: (hasSymPrim != 0 ? UInt8(CH_SHAPE_HAS_SYM_PRIM) : 0) | (hasLazyProps != 0 ? UInt8(CH_SHAPE_HAS_LAZY_PROPS) : 0),
                    simple: UInt8(CH_SHAPE_SIMPLE_UNKNOWN)
                ))
            }
            guard let tableCountU32 = readU32() else { return nil }
            let tableCount = Int(tableCountU32)
            guard tableCount > 0 else { return nil }
            let properties = PropertyStore()
            defer { properties.deallocate() }
            for _ in 0..<tableCount {
                guard let eCountU32 = readU32(), let bCountU32 = readU32() else { return nil }
                let eCount = Int(eCountU32)
                let bCount = Int(bCountU32)
                guard off + eCount * 8 + bCount * 4 <= data.count else { return nil }
                let table = properties.addTable(capacity: eCount)
                for _ in 0..<eCount {
                    guard let atom = readU32(), let slot = readU16(), let attrs = readU8(), readU8() != nil else { return nil }
                    properties.appendUnindexed(PropertyStore.Entry(atom: atom, slot: slot, attrs: attrs), to: table)
                }
                // The hash index is built again, so that a damaged file can not give a wrong index.
                off += bCount * 4
                properties.buildIndexIfNeeded(table)
            }
            for s in shapes {
                guard Int(s.table) < tableCount, Int(s.tableCount) <= properties.count(of: s.table),
                      s.parent < shapeCountU32,
                      s.firstEdgeAtom == CH_SHAPE_NONE || s.firstEdgeTarget < shapeCountU32 else { return nil }
            }
            guard let extraCapU32 = readU32(), let extraCntU32 = readU32() else { return nil }
            let extraCap = Int(extraCapU32)
            let extraCnt = Int(extraCntU32)
            // A lookup ends at an empty entry, so the table must have one.
            guard off + extraCap * 16 <= data.count, extraCap & (extraCap - 1) == 0,
                  extraCnt < extraCap || extraCap == 0 && extraCnt == 0 else { return nil }
            var extraEdges: [ChExtraEdgeEntry] = []
            var usedEdges = 0
            extraEdges.reserveCapacity(extraCap)
            for _ in 0..<extraCap {
                guard let s = readU32(), let a = readU32(), let t = readU32(),
                      let tag = readU8(), let p0 = readU8(), let p1 = readU16() else { return nil }
                if s != CH_SHAPE_NONE {
                    guard s < shapeCountU32, t < shapeCountU32 else { return nil }
                    usedEdges += 1
                }
                extraEdges.append(ChExtraEdgeEntry(shape: s, atom: a, target: t, tag: tag, pad0: p0, pad1: p1))
            }
            guard usedEdges == extraCnt else { return nil }
            var dictionaries: [DictionaryShape] = []
            var dictSlotCount = 64
            var nextDictId = ShapeTable.dictionaryBase
            var countAfterSweep = 0
            var idWraps = 0
            // A snapshot from a version without dictionary shapes ends here.
            if off < data.count {
                guard readU32() == dictionaryTailTag,
                      let slotCountU32 = readU32(),
                      let nextId = readU32(),
                      let afterSweep = readU32(),
                      let wraps = readU32(),
                      let dictCountU32 = readU32() else { return nil }
                dictSlotCount = Int(slotCountU32)
                let dictCount = Int(dictCountU32)
                guard dictSlotCount >= 64, dictSlotCount & (dictSlotCount - 1) == 0,
                      dictCount * 2 <= dictSlotCount,
                      nextId >= ShapeTable.dictionaryBase else { return nil }
                nextDictId = nextId
                countAfterSweep = Int(afterSweep)
                idWraps = Int(wraps)
                var usedIndexes = Set<Int>()
                dictionaries.reserveCapacity(dictCount)
                for _ in 0..<dictCount {
                    guard let id = readU32(),
                          let prevId = readU32(),
                          let slotCount = readU32(),
                          let hasSymPrim = readU8(),
                          let hasLazyProps = readU8(), readU16() != nil,
                          let entryCountU32 = readU32() else { return nil }
                    guard ShapeTable.isDictionary(id), prevId == 0 || ShapeTable.isDictionary(prevId),
                          usedIndexes.insert(Int(id) & (dictSlotCount - 1)).inserted,
                          prevId == 0 || usedIndexes.insert(Int(prevId) & (dictSlotCount - 1)).inserted
                    else { return nil }
                    let entryCount = Int(entryCountU32)
                    guard off + entryCount * 12 <= data.count else { return nil }
                    let d = DictionaryShape()
                    d.id = id
                    d.prevId = prevId
                    d.slotCount = slotCount
                    d.hasSymPrim = hasSymPrim != 0
                    d.hasLazyProps = hasLazyProps != 0
                    d.entries.reserveCapacity(entryCount)
                    var usedSlots = Set<UInt32>()
                    var usedAtoms = Set<UInt32>()
                    for _ in 0..<entryCount {
                        guard let atom = readU32(), let slot = readU32(), let attrs = readU8(),
                              readU8() != nil, readU16() != nil else { return nil }
                        if atom != DictionaryShape.deadAtom {
                            // Each live property has its own slot below `slotCount`.
                            guard slot < slotCount, usedSlots.insert(slot).inserted,
                                  usedAtoms.insert(atom).inserted else { return nil }
                            d.liveCount += 1
                            if attrs != PropAttrs.defaultData.rawValue { d.nonDefaultAttrCount += 1 }
                        }
                        d.entries.append(DictEntry(atom: atom, slot: slot, attrs: attrs))
                    }
                    guard let freeCountU32 = readU32() else { return nil }
                    let freeCount = Int(freeCountU32)
                    guard off + freeCount * 4 <= data.count else { return nil }
                    d.freeSlots.reserveCapacity(freeCount)
                    for _ in 0..<freeCount {
                        guard let f = readU32(), f < slotCount, usedSlots.insert(f).inserted else { return nil }
                        d.freeSlots.append(f)
                    }
                    d.rebuildIndex(minBuckets: max(d.entries.count * 2, 16))
                    dictionaries.append(d)
                }
            }
            return Snapshot(
                shapes: shapes,
                properties: properties.captureSnapshot(),
                extraEdges: extraEdges,
                extraEdgeCount: extraCnt,
                dictionaries: dictionaries,
                dictSlotCount: dictSlotCount,
                nextDictId: nextDictId,
                dictionaryCountAfterSweep: countAfterSweep,
                dictionaryIdWraps: idWraps,
                watchedAtom: watchedAtom,
                symPrimAtom: symPrimAtom
            )
        }
    }

    func captureSnapshot() -> Snapshot {
        Snapshot(
            shapes: shapes.copyAll(),
            properties: properties.captureSnapshot(),
            extraEdges: Array(UnsafeBufferPointer(start: store.pointee.extraEdges, count: Int(store.pointee.extraEdgeCap))),
            extraEdgeCount: Int(store.pointee.extraEdgeCount),
            dictionaries: dictionaryCopies(),
            dictSlotCount: dictSlots.count,
            nextDictId: nextDictId,
            dictionaryCountAfterSweep: dictionaryCountAfterSweep,
            dictionaryIdWraps: dictionaryIdWraps,
            watchedAtom: watchedAtom,
            symPrimAtom: symPrimAtom
        )
    }

    private func dictionaryCopies() -> [DictionaryShape] {
        var out: [DictionaryShape] = []
        out.reserveCapacity(dictionaryCount)
        forEachDictionary { out.append($0.copy()) }
        return out
    }

    func restore(from snapshot: Snapshot) {
        shapes.replaceAll(with: snapshot.shapes)
        properties.restore(from: snapshot.properties)
        ch_shape_store_set_edges(
            store, snapshot.extraEdges, UInt32(snapshot.extraEdges.count), UInt32(snapshot.extraEdgeCount)
        )
        // A snapshot can be restored more than one time, so the dictionaries are copied again.
        // The restore makes all caches empty (JSVM.resetEphemeralCachesForSnapshot), so the ids
        // that the table gave out after the snapshot can be given out again.
        let cap = max(64, snapshot.dictSlotCount)
        dictSlots = [DictionaryShape?](repeating: nil, count: cap)
        dictIdsInUse = 0
        for original in snapshot.dictionaries {
            let d = original.copy()
            dictSlots[Int(d.id) & (cap - 1)] = d
            dictIdsInUse += 1
            if d.prevId != 0 {
                dictSlots[Int(d.prevId) & (cap - 1)] = d
                dictIdsInUse += 1
            }
        }
        dictionaryCount = snapshot.dictionaries.count
        dictionaryCountAfterSweep = snapshot.dictionaryCountAfterSweep
        nextDictId = snapshot.nextDictId
        dictionaryIdWraps = snapshot.dictionaryIdWraps
        dictionarySweepWanted = false
        lastTouchedDictionary = nil
        for d in pinnedDictionaries { d.pinned = false }
        pinnedDictionaries.removeAll()
        watchedAtom = snapshot.watchedAtom
        symPrimAtom = snapshot.symPrimAtom
        // Invalidate direct-mapped lookup/add caches so no post-checkpoint shape edges leak across rollback.
        memset(slotKeys, 0, Self.cacheSize * MemoryLayout<UInt64>.stride)
        memset(addKeys, 0, Self.cacheSize * MemoryLayout<UInt64>.stride)
        batchCache?.initialize(repeating: BatchCacheSlot(), count: Self.batchCacheSize)
    }

    /// True if a finite number key can name an own property of `shapeId`: the name starts with a
    /// digit or `-` (array indices, `-1`, `1.5`, and also some names that no number key has).
    public func shapeHasNumberLikeKey(_ shapeId: UInt32, atoms: AtomTable) -> Bool {
        if Self.isDictionary(shapeId) {
            for e in dictionary(shapeId).entries where e.atom != DictionaryShape.deadAtom {
                if atoms.startsLikeNumber(e.atom) { return true }
            }
            return false
        }
        let s = shapes[Int(shapeId)]
        for i in 0..<Int(s.tableCount) where atoms.startsLikeNumber(properties.entry(s.table, i).atom) {
            return true
        }
        return false
    }
}
