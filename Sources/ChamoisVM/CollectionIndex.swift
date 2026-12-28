import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - SameValueZero hash index for Map and Set backings

/// The entries and open-addressing hash index of a Map or Set live in a C `ChCollTable`
/// (DispatchABI.h), so the interpreter can run Map.prototype.get/set/has and Set.prototype.has/add
/// without a Swift call. The index maps SameValueZero keys to entry positions.
///
/// A deleted entry stays in the entries as a dead entry until the index is made again
/// (`ch_coll_rebuild_index`): then the other entries move to lower positions. So a position is valid
/// only until the next operation on the collection, and a loop that runs script code is a
/// `JSCollectionWalk`. Numbers, strings, and BigInts hash by value. Objects, functions, and symbols hash
/// by their cage offset, which the moving GC changes, so `collectionIndexRefresh` makes the index again
/// after a GC that may have moved one of those keys.
///
/// The operations here are for the keys that C does not handle (BigInts), and for objects with own
/// properties. `Collections.c` and `ch_interp_coll_op` do the others.
enum JSCollTables {
    /// A new table that no VM owns (see `ch_coll_install`).
    static func make(kind: UInt32) -> UnsafeMutablePointer<ChCollTable> {
        guard let t = ch_coll_table_new(kind) else { fatalError("Map or Set allocation failed") }
        return t
    }

    static func clone(_ src: UnsafeMutablePointer<ChCollTable>) -> UnsafeMutablePointer<ChCollTable> {
        let dst = make(kind: src.pointee.isSet)
        let count = Int(src.pointee.count)
        if count > 0, let srcEntries = src.pointee.entries {
            reserve(dst, count)
            memcpy(dst.pointee.entries!, srcEntries, count * MemoryLayout<ChCollEntry>.stride)
        }
        let slotCount = Int(src.pointee.slotCount)
        if slotCount > 0, let srcSlots = src.pointee.slots {
            resetSlots(dst, count: slotCount)
            memcpy(dst.pointee.slots!, srcSlots, slotCount * MemoryLayout<UInt32>.stride)
        }
        dst.pointee.count = src.pointee.count
        dst.pointee.used = src.pointee.used
        dst.pointee.liveCount = src.pointee.liveCount
        dst.pointee.addressKeys = src.pointee.addressKeys
        dst.pointee.youngAddressKeys = 0
        // Mark address-key hashes as needing refresh against the restored VM's gcEpoch.
        dst.pointee.minorGCs = UInt32.max
        dst.pointee.majorGCs = UInt32.max
        dst.pointee.validEpoch = 0
        dst.pointee.isSet = src.pointee.isSet
        dst.pointee.id = src.pointee.id
        dst.pointee.owner = src.pointee.owner
        dst.pointee.firstLive = src.pointee.firstLive
        // The iterators of the copy have the order numbers of `src`.
        dst.pointee.openWalks = src.pointee.openWalks
        if let orders = src.pointee.orders {
            setOrders(dst, count: orders.pointee.packed, tail: orders.pointee.tail)
            if let numbers = orderNumbers(src), let copy = orderNumbers(dst) {
                copy.update(from: numbers, count: Int(orders.pointee.packed))
            }
        }
        return dst
    }

    /// Gives a table memory for the order numbers of the first `count` entries.
    static func setOrders(_ t: UnsafeMutablePointer<ChCollTable>, count: UInt32, tail: UInt64) {
        guard ch_coll_set_orders(t, count, tail) != 0 else { fatalError("Map or Set allocation failed") }
    }

    /// The order numbers of the first `orders.packed` entries.
    static func orderNumbers(_ t: UnsafeMutablePointer<ChCollTable>) -> UnsafeMutablePointer<UInt64>? {
        t.pointee.orders.map { UnsafeMutableRawPointer($0 + 1).assumingMemoryBound(to: UInt64.self) }
    }

    /// Grows the entries storage to hold at least `n` entries.
    static func reserve(_ t: UnsafeMutablePointer<ChCollTable>, _ n: Int) {
        let cap = Int(t.pointee.cap)
        if n <= cap { return }
        precondition(n < Int(UInt32.max) / 2, "Map or Set too large")
        let newCap = max(8, n, cap * 2)
        guard let p = realloc(t.pointee.entries, newCap * MemoryLayout<ChCollEntry>.stride) else {
            fatalError("Map or Set storage allocation failed")
        }
        t.pointee.entries = p.assumingMemoryBound(to: ChCollEntry.self)
        t.pointee.cap = UInt32(newCap)
    }

    /// Replaces the index slots with `count` empty slots (`count` is 0 or a power of two).
    static func resetSlots(_ t: UnsafeMutablePointer<ChCollTable>, count: Int) {
        free(t.pointee.slots)
        t.pointee.slots = nil
        t.pointee.slotCount = 0
        if count > 0 {
            guard let p = calloc(count, MemoryLayout<UInt32>.stride) else {
                fatalError("Map or Set index allocation failed")
            }
            t.pointee.slots = p.assumingMemoryBound(to: UInt32.self)
            t.pointee.slotCount = UInt32(count)
        }
        t.pointee.used = 0
    }
}

/// A Map or Set entry as Swift sees it; `ChCollEntry` is the stored form.
protocol JSCollEntryConvertible {
    init(cEntry: ChCollEntry)
}

extension JSMapEntry: JSCollEntryConvertible {
    @inline(__always) init(cEntry e: ChCollEntry) {
        self.init(key: JSValue(raw: e.key), value: JSValue(raw: e.value), alive: e.alive != 0, hash: e.hash, byAddress: e.byAddress != 0)
    }
}

extension JSSetEntry: JSCollEntryConvertible {
    @inline(__always) init(cEntry e: ChCollEntry) {
        self.init(value: JSValue(raw: e.key), alive: e.alive != 0, hash: e.hash, byAddress: e.byAddress != 0)
    }
}

/// A live view of the entries of a `ChCollTable`, alive or dead: every read sees the current entries.
/// Script code can move and remove them, so a loop over this view must not run script code
/// (see `JSCollectionWalk`).
struct JSCollEntries<Element: JSCollEntryConvertible>: RandomAccessCollection {
    let table: UnsafeMutablePointer<ChCollTable>

    @inline(__always) var startIndex: Int { 0 }
    @inline(__always) var endIndex: Int { Int(table.pointee.count) }

    @inline(__always) subscript(position: Int) -> Element {
        precondition(position >= 0 && position < Int(table.pointee.count), "Map or Set entry index out of range")
        return Element(cEntry: table.pointee.entries[position])
    }
}

/// A loop over the live entries of the Map or Set `id` while script code can change it, as
/// `Map.prototype.forEach` needs it: it also gives the entries that the script adds. The caller roots
/// the collection object, and calls `end()` after the loop.
// @ref LLP 0002#deleted-entries-of-maps-and-sets -- the walk keeps an order number, because entries move
struct JSCollectionWalk {
    private let vm: JSVM
    private let id: UInt32
    private let kind: UInt32
    private var order: UInt64 = 0

    init(_ vm: JSVM, id: UInt32, kind: UInt32) {
        self.vm = vm
        self.id = id
        self.kind = kind
        if let t = vm.collectionTable(id, kind: kind) { ch_coll_open_walk(t) }
    }

    mutating func next() -> ChCollEntry? {
        guard let t = vm.collectionTable(id, kind: kind) else { return nil }
        let pos = ch_coll_seek(t, order)
        guard pos < t.pointee.count else { return nil }
        order = ch_coll_order(t, pos + 1)
        return t.pointee.entries[Int(pos)]
    }

    func end() {
        if let t = vm.collectionTable(id, kind: kind) { ch_coll_close_walk(t) }
    }
}

/// A view of a collection with a `ChCollTable`.
protocol JSIndexedCollection {
    var table: UnsafeMutablePointer<ChCollTable> { get }
}

extension JSIndexedCollection {
    /// The collection object in the cage. The GC changes it when the object moves.
    @inline(__always) var ownerPtr: HeapPtr32 { HeapPtr32(unchecked: table.pointee.owner) }
    @inline(__always) var liveCount: Int { Int(table.pointee.liveCount) }
}

/// A key prepared for an index operation: normalized (-0 becomes +0) and hashed.
struct JSCollectionKey {
    var value: JSValue
    var hash: UInt32
    var byAddress: Bool
}

extension JSVM {
    @inline(__always)
    static func collectionMix(_ x: UInt64) -> UInt32 {
        var z = x &* 0x9E37_79B9_7F4A_7C15
        z ^= z >> 32
        z = z &* 0xD6E8_FEB8_6659_FD93
        z ^= z >> 29
        return UInt32(truncatingIfNeeded: z)
    }

    /// Normalizes `raw` for SameValueZero (-0 becomes +0) and computes its hash.
    func collectionKey(_ raw: JSValue) -> JSCollectionKey {
        if let n = raw.asNumber {
            if n.isNaN { return JSCollectionKey(value: raw, hash: Self.collectionMix(JSValue.nan.raw), byAddress: false) }
            let v: JSValue = n == 0.0 ? .number(0.0) : raw
            return JSCollectionKey(value: v, hash: Self.collectionMix(v.raw), byAddress: false)
        }
        if raw.isString {
            let h = readStringBytes(raw).map { fnv1a32($0) } ?? 0
            return JSCollectionKey(value: raw, hash: h, byAddress: false)
        }
        if raw.isCell && isBigIntValue(raw) {
            var h: UInt64 = 0x42
            if let parts = readBigIntParts(raw) {
                h = parts.isNegative ? 0x43 : 0x42
                for limb in parts.limbs { h = (h &* 0x0000_0100_0000_01B3) ^ limb }
            }
            return JSCollectionKey(value: raw, hash: Self.collectionMix(h), byAddress: false)
        }
        if let p = raw.asPtr, !p.isNull {
            return JSCollectionKey(value: raw, hash: Self.collectionMix(raw.raw), byAddress: true)
        }
        return JSCollectionKey(value: raw, hash: Self.collectionMix(raw.raw), byAddress: false)
    }

    /// The ChVmState.gcEpoch value for the current GC counts (see JSVM.syncToC).
    @inline(__always)
    var collectionGCEpoch: UInt32 {
        UInt32(truncatingIfNeeded: heap.minorGCs &+ heap.majorGCs) &+ 1
    }

    /// Rebuilds the index of `b` when a GC since the last rebuild may have moved an address-hashed key.
    /// Call it before any other index operation, and again after anything that can allocate.
    @inline(__always)
    func collectionIndexRefresh<B: JSIndexedCollection>(_ b: B) {
        let t = b.table
        if t.pointee.addressKeys > 0 {
            if t.pointee.majorGCs != UInt32(truncatingIfNeeded: heap.majorGCs) ||
                (t.pointee.youngAddressKeys != 0 && t.pointee.minorGCs != UInt32(truncatingIfNeeded: heap.minorGCs)) {
                collectionIndexRebuild(b)
            } else {
                t.pointee.validEpoch = collectionGCEpoch
            }
        }
    }

    /// Makes the index again from the live entries, with fresh address hashes. The entries can move.
    func collectionIndexRebuild<B: JSIndexedCollection>(_ b: B) {
        syncToC()
        guard ch_coll_rebuild_index(statePtr, b.table) != 0 else { fatalError("Map or Set index allocation failed") }
    }

    @inline(__always)
    func collectionKeysEqual(_ a: JSValue, _ b: JSValue) -> Bool {
        if a.raw == b.raw { return true }
        if a.isString && b.isString {
            guard let ba = readStringBytes(a), let bb = readStringBytes(b), ba.count == bb.count else { return false }
            return ba.count == 0 || memcmp(ba.baseAddress!, bb.baseAddress!, ba.count) == 0
        }
        return sameValueZero(a, b)
    }

    /// The position of the live entry whose key is SameValueZero-equal to `key`, or nil.
    @inline(__always)
    func collectionIndexFind<B: JSIndexedCollection>(_ b: B, _ key: JSCollectionKey) -> Int? {
        let t = b.table
        let count = Int(t.pointee.slotCount)
        if count == 0 { return nil }
        let slots = t.pointee.slots!
        let ents = t.pointee.entries!
        let mask = count - 1
        var i = Int(key.hash) & mask
        while true {
            let s = slots[i]
            if s == CH_COLL_EMPTY_SLOT { return nil }
            if s != CH_COLL_DELETED_SLOT {
                let pos = Int(s - 1)
                if ents[pos].hash == key.hash && collectionKeysEqual(JSValue(raw: ents[pos].key), key.value) {
                    return pos
                }
            }
            i = (i + 1) & mask
        }
    }

    /// Appends an entry for `key`, which must not be in the collection (after `collectionIndexRefresh`).
    func collectionAppend<B: JSIndexedCollection>(_ b: B, key: JSCollectionKey, value: JSValue) {
        syncToC()
        guard ch_coll_append(statePtr, b.table, key.value.raw, key.hash, key.byAddress ? 1 : 0, value.raw) != 0 else {
            fatalError("Map or Set storage allocation failed")
        }
    }

    /// Replaces the value of the live entry at `pos`.
    func collectionSetValue<B: JSIndexedCollection>(_ b: B, at pos: Int, _ value: JSValue) {
        b.table.pointee.entries[pos].value = value.raw
        syncToC()
        ch_coll_note_store(statePtr, b.table, UInt32(pos), 0, value.raw)
    }

    /// Deletes the entry for `key`. Returns false when there is none.
    func collectionDelete<B: JSIndexedCollection>(_ b: B, key: JSCollectionKey) -> Bool {
        guard let pos = collectionIndexFind(b, key) else { return false }
        syncToC()
        ch_coll_remove_at(statePtr, b.table, UInt32(pos))
        return true
    }
}

// MARK: - Map and Set entry operations

extension JSVM {
    /// The position of the live Map entry for `rawKey`, or nil.
    func mapFind(_ b: JSMapBacking, _ rawKey: JSValue) -> Int? {
        collectionIndexRefresh(b)
        return collectionIndexFind(b, collectionKey(rawKey))
    }

    /// Map.prototype.set: replaces the value of an existing entry, or appends a new entry.
    func mapSet(_ b: JSMapBacking, key rawKey: JSValue, value: JSValue) {
        collectionIndexRefresh(b)
        let key = collectionKey(rawKey)
        if let pos = collectionIndexFind(b, key) {
            collectionSetValue(b, at: pos, value)
        } else {
            collectionAppend(b, key: key, value: value)
        }
    }

    /// Map.prototype.delete. Returns true when an entry was removed.
    func mapDelete(_ b: JSMapBacking, key rawKey: JSValue) -> Bool {
        collectionIndexRefresh(b)
        return collectionDelete(b, key: collectionKey(rawKey))
    }

    func setHas(_ b: JSSetBacking, _ rawValue: JSValue) -> Bool {
        collectionIndexRefresh(b)
        return collectionIndexFind(b, collectionKey(rawValue)) != nil
    }

    /// Set.prototype.add: appends `rawValue` unless the set has it.
    func setAdd(_ b: JSSetBacking, _ rawValue: JSValue) {
        collectionIndexRefresh(b)
        let key = collectionKey(rawValue)
        if collectionIndexFind(b, key) == nil { collectionAppend(b, key: key, value: .undefined) }
    }

    /// Set.prototype.delete. Returns true when an entry was removed.
    func setDelete(_ b: JSSetBacking, _ rawValue: JSValue) -> Bool {
        collectionIndexRefresh(b)
        return collectionDelete(b, key: collectionKey(rawValue))
    }

    @inline(__always)
    func weakMapKey(_ rawKey: JSValue) -> JSCollectionKey {
        JSCollectionKey(value: rawKey, hash: Self.collectionMix(rawKey.raw), byAddress: true)
    }

    /// The position of the live WeakMap entry for `rawKey` (already validated as a weak key), or nil.
    func weakMapFind(_ b: JSWeakMapBacking, _ rawKey: JSValue) -> Int? {
        collectionIndexRefresh(b)
        return collectionIndexFind(b, weakMapKey(rawKey))
    }

    func weakMapSet(_ b: JSWeakMapBacking, key rawKey: JSValue, value: JSValue) {
        collectionIndexRefresh(b)
        let key = weakMapKey(rawKey)
        if let pos = collectionIndexFind(b, key) {
            collectionSetValue(b, at: pos, value)
        } else {
            collectionAppend(b, key: key, value: value)
        }
    }

    func weakMapDelete(_ b: JSWeakMapBacking, key rawKey: JSValue) -> Bool {
        collectionIndexRefresh(b)
        return collectionDelete(b, key: weakMapKey(rawKey))
    }

    func weakSetFind(_ b: JSWeakSetBacking, _ rawKey: JSValue) -> Int? {
        collectionIndexRefresh(b)
        return collectionIndexFind(b, weakMapKey(rawKey))
    }

    func weakSetAdd(_ b: JSWeakSetBacking, key rawKey: JSValue) {
        collectionIndexRefresh(b)
        let key = weakMapKey(rawKey)
        if collectionIndexFind(b, key) == nil { collectionAppend(b, key: key, value: .undefined) }
    }

    func weakSetDelete(_ b: JSWeakSetBacking, key rawKey: JSValue) -> Bool {
        collectionIndexRefresh(b)
        return collectionDelete(b, key: weakMapKey(rawKey))
    }
}
