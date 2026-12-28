import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - SameValueZero hash index for Map and Set backings

/// The entries and open-addressing hash index of a Map or Set live in a C `ChCollTable`
/// (DispatchABI.h), so the interpreter can run Map.prototype.get/set/has and Set.prototype.has/add
/// without a Swift call. The index maps SameValueZero keys to entry positions.
///
/// Entry positions never change: a deleted entry stays in the entries as a dead entry, so live
/// iterators keep their positions. Numbers, strings, and BigInts hash by value. Objects, functions,
/// and symbols hash by their cage offset, which the moving GC changes, so `collectionIndexRefresh`
/// rebuilds the table after a GC that may have moved one of those keys.
enum JSCollTables {
    static func make(kind: UInt32) -> UnsafeMutablePointer<ChCollTable> {
        let t = UnsafeMutablePointer<ChCollTable>.allocate(capacity: 1)
        t.initialize(to: ChCollTable())
        t.pointee.isSet = kind
        return t
    }

    static func make(isSet: Bool) -> UnsafeMutablePointer<ChCollTable> {
        make(kind: isSet ? CH_COLL_KIND_SET : CH_COLL_KIND_MAP)
    }

    static func destroy(_ t: UnsafeMutablePointer<ChCollTable>) {
        free(t.pointee.entries)
        free(t.pointee.slots)
        t.deinitialize(count: 1)
        t.deallocate()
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
        return dst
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
    var cEntry: ChCollEntry { get }
}

extension JSMapEntry: JSCollEntryConvertible {
    @inline(__always) init(cEntry e: ChCollEntry) {
        self.init(key: JSValue(raw: e.key), value: JSValue(raw: e.value), alive: e.alive != 0, hash: e.hash, byAddress: e.byAddress != 0)
    }
    @inline(__always) var cEntry: ChCollEntry {
        ChCollEntry(key: key.raw, value: value.raw, hash: hash, alive: alive ? 1 : 0, byAddress: byAddress ? 1 : 0, pad: 0)
    }
}

extension JSSetEntry: JSCollEntryConvertible {
    @inline(__always) init(cEntry e: ChCollEntry) {
        self.init(value: JSValue(raw: e.key), alive: e.alive != 0, hash: e.hash, byAddress: e.byAddress != 0)
    }
    @inline(__always) var cEntry: ChCollEntry {
        ChCollEntry(key: value.raw, value: JSValue.undefined.raw, hash: hash, alive: alive ? 1 : 0, byAddress: byAddress ? 1 : 0, pad: 0)
    }
}

/// A live view of the entries of a `ChCollTable`. It has reference semantics: every read sees the
/// current entries, including changes that the interpreter makes.
struct JSCollEntries<Element: JSCollEntryConvertible>: RandomAccessCollection {
    let table: UnsafeMutablePointer<ChCollTable>

    @inline(__always) var startIndex: Int { 0 }
    @inline(__always) var endIndex: Int { Int(table.pointee.count) }

    subscript(position: Int) -> Element {
        @inline(__always) get {
            precondition(position >= 0 && position < Int(table.pointee.count), "Map or Set entry index out of range")
            return Element(cEntry: table.pointee.entries[position])
        }
        @inline(__always) nonmutating set {
            precondition(position >= 0 && position < Int(table.pointee.count), "Map or Set entry index out of range")
            table.pointee.entries[position] = newValue.cEntry
        }
    }

    func append(_ e: Element) {
        let n = Int(table.pointee.count)
        JSCollTables.reserve(table, n + 1)
        table.pointee.entries[n] = e.cEntry
        table.pointee.count = UInt32(n + 1)
    }

    func reserveCapacity(_ n: Int) {
        JSCollTables.reserve(table, n)
    }

    func removeAll(keepingCapacity: Bool) {
        table.pointee.count = 0
        if !keepingCapacity {
            free(table.pointee.entries)
            table.pointee.entries = nil
            table.pointee.cap = 0
        }
    }
}

/// A Map or Set backing with a `ChCollTable`.
protocol JSIndexedCollection: AnyObject {
    var table: UnsafeMutablePointer<ChCollTable> { get }
}

extension JSIndexedCollection {
    /// The collection object in the cage. The GC changes it when the object moves.
    @inline(__always) var ownerPtr: HeapPtr32 { HeapPtr32(unchecked: table.pointee.owner) }
    @inline(__always) var liveCount: Int {
        get { Int(table.pointee.liveCount) }
        set { table.pointee.liveCount = UInt32(newValue) }
    }
    @inline(__always) func entryKey(at i: Int) -> JSValue { JSValue(raw: table.pointee.entries[i].key) }
    @inline(__always) func entryHash(at i: Int) -> UInt32 { table.pointee.entries[i].hash }
    @inline(__always) func entryHashedByAddress(at i: Int) -> Bool { table.pointee.entries[i].byAddress != 0 }
}

extension JSMapBacking: JSIndexedCollection {}
extension JSSetBacking: JSIndexedCollection {}
extension JSWeakMapBacking: JSIndexedCollection {}
extension JSWeakSetBacking: JSIndexedCollection {}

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

    /// Rebuilds the table from the live entries, with fresh address hashes.
    func collectionIndexRebuild<B: JSIndexedCollection>(_ b: B) {
        let t = b.table
        var cap = 8
        while cap < (Int(t.pointee.liveCount) + 1) * 2 { cap <<= 1 }
        JSCollTables.resetSlots(t, count: cap)
        let slots = t.pointee.slots!
        let mask = cap - 1
        var addressKeys: UInt32 = 0
        var young = false
        var n = Int(t.pointee.count)
        if n > 0, let ents = t.pointee.entries {
            if (t.pointee.isSet == CH_COLL_KIND_WEAKMAP || t.pointee.isSet == CH_COLL_KIND_WEAKSET) && Int(t.pointee.liveCount) < n {
                var w = 0
                for pos in 0..<n where ents[pos].alive != 0 {
                    if w != pos { ents[w] = ents[pos] }
                    w += 1
                }
                t.pointee.count = UInt32(w)
                t.pointee.liveCount = UInt32(w)
                n = w
                if t.pointee.youngFrom != 0 { t.pointee.youngFrom = 1 } // the entries moved to lower positions
            }
            for pos in 0..<n where ents[pos].alive != 0 {
                var h = ents[pos].hash
                if ents[pos].byAddress != 0 {
                    let k = JSValue(raw: ents[pos].key)
                    h = Self.collectionMix(k.raw)
                    ents[pos].hash = h
                    addressKeys += 1
                    if let p = k.asPtr, heap.isInNursery(p.raw) { young = true }
                }
                var i = Int(h) & mask
                while slots[i] != CH_COLL_EMPTY_SLOT { i = (i + 1) & mask }
                slots[i] = UInt32(pos + 1)
            }
        }
        t.pointee.used = t.pointee.liveCount
        t.pointee.addressKeys = addressKeys
        t.pointee.youngAddressKeys = young ? 1 : 0
        t.pointee.minorGCs = UInt32(truncatingIfNeeded: heap.minorGCs)
        t.pointee.majorGCs = UInt32(truncatingIfNeeded: heap.majorGCs)
        t.pointee.validEpoch = collectionGCEpoch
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

    /// Adds the entry at `pos` (already appended and alive, and not in the index) under `key`.
    func collectionIndexInsert<B: JSIndexedCollection>(_ b: B, position pos: Int, key: JSCollectionKey) {
        let t = b.table
        if key.byAddress {
            if t.pointee.addressKeys == 0 {
                t.pointee.minorGCs = UInt32(truncatingIfNeeded: heap.minorGCs)
                t.pointee.majorGCs = UInt32(truncatingIfNeeded: heap.majorGCs)
                t.pointee.youngAddressKeys = 0
                t.pointee.validEpoch = collectionGCEpoch
            }
            t.pointee.addressKeys += 1
            if let p = key.value.asPtr, heap.isInNursery(p.raw) { t.pointee.youngAddressKeys = 1 }
        }
        let count = Int(t.pointee.slotCount)
        if (Int(t.pointee.used) + 1) * 2 > count {
            collectionIndexRebuild(b)
            return
        }
        let slots = t.pointee.slots!
        let mask = count - 1
        var i = Int(key.hash) & mask
        while true {
            let s = slots[i]
            if s == CH_COLL_EMPTY_SLOT {
                t.pointee.used += 1
                break
            }
            if s == CH_COLL_DELETED_SLOT { break }
            i = (i + 1) & mask
        }
        slots[i] = UInt32(pos + 1)
    }

    /// Removes the live entry at `pos` from the index (the caller marks the entry dead).
    func collectionIndexRemove<B: JSIndexedCollection>(_ b: B, position pos: Int) {
        let t = b.table
        let count = Int(t.pointee.slotCount)
        if count == 0 { return }
        let slots = t.pointee.slots!
        let mask = count - 1
        let target = UInt32(pos + 1)
        var i = Int(b.entryHash(at: pos)) & mask
        while true {
            let s = slots[i]
            if s == CH_COLL_EMPTY_SLOT { return }
            if s == target {
                slots[i] = CH_COLL_DELETED_SLOT
                if b.entryHashedByAddress(at: pos) { t.pointee.addressKeys -= 1 }
                return
            }
            i = (i + 1) & mask
        }
    }

    func collectionIndexClear<B: JSIndexedCollection>(_ b: B) {
        let t = b.table
        JSCollTables.resetSlots(t, count: 0)
        t.pointee.addressKeys = 0
        t.pointee.youngAddressKeys = 0
        t.pointee.minorGCs = 0
        t.pointee.majorGCs = 0
        t.pointee.validEpoch = 0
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
            b.entries[pos].value = value
            ch_coll_note_store(statePtr, b.table, UInt32(pos), 0, value.raw)
            return
        }
        mapAppend(b, key: key, value: value)
    }

    /// Counts the growth of the entries capacity of `t` since `capBefore` in
    /// `ChVmState.collYoungBytes`. Call it after each Swift operation that can grow the entries.
    // @ref LLP 0002#collection-table-memory -- count each growth, or dead Maps keep their tables until an unrelated GC
    @inline(__always)
    func noteCollectionTableGrowth(_ t: UnsafeMutablePointer<ChCollTable>, capBefore: UInt32) {
        let cap = t.pointee.cap
        if cap > capBefore {
            statePtr.pointee.collYoungBytes &+= UInt64(cap - capBefore) * UInt64(CH_COLL_BYTES_PER_ENTRY)
        }
    }

    /// Appends an entry for `key`, which must not be in the map (after `collectionIndexRefresh`).
    func mapAppend(_ b: JSMapBacking, key: JSCollectionKey, value: JSValue) {
        let capBefore = b.table.pointee.cap
        b.entries.append(JSMapEntry(key: key.value, value: value, alive: true, hash: key.hash, byAddress: key.byAddress))
        noteCollectionTableGrowth(b.table, capBefore: capBefore)
        ch_coll_note_store(statePtr, b.table, UInt32(b.entries.count - 1), key.value.raw, value.raw)
        b.liveCount += 1
        collectionIndexInsert(b, position: b.entries.count - 1, key: key)
    }

    /// Map.prototype.delete. Returns true when an entry was removed.
    func mapDelete(_ b: JSMapBacking, key rawKey: JSValue) -> Bool {
        guard let pos = mapFind(b, rawKey) else { return false }
        collectionIndexRemove(b, position: pos)
        b.entries[pos].alive = false
        b.entries[pos].key = .undefined
        b.entries[pos].value = .undefined
        b.liveCount -= 1
        return true
    }

    func mapClear(_ b: JSMapBacking) {
        b.entries.removeAll(keepingCapacity: true)
        b.liveCount = 0
        collectionIndexClear(b)
    }

    func setHas(_ b: JSSetBacking, _ rawValue: JSValue) -> Bool {
        collectionIndexRefresh(b)
        return collectionIndexFind(b, collectionKey(rawValue)) != nil
    }

    /// Set.prototype.add: appends `rawValue` unless the set has it.
    func setAdd(_ b: JSSetBacking, _ rawValue: JSValue) {
        collectionIndexRefresh(b)
        let key = collectionKey(rawValue)
        if collectionIndexFind(b, key) != nil { return }
        let capBefore = b.table.pointee.cap
        b.entries.append(JSSetEntry(value: key.value, alive: true, hash: key.hash, byAddress: key.byAddress))
        noteCollectionTableGrowth(b.table, capBefore: capBefore)
        ch_coll_note_store(statePtr, b.table, UInt32(b.entries.count - 1), key.value.raw, 0)
        b.liveCount += 1
        collectionIndexInsert(b, position: b.entries.count - 1, key: key)
    }

    /// Set.prototype.delete. Returns true when an entry was removed.
    func setDelete(_ b: JSSetBacking, _ rawValue: JSValue) -> Bool {
        collectionIndexRefresh(b)
        guard let pos = collectionIndexFind(b, collectionKey(rawValue)) else { return false }
        collectionIndexRemove(b, position: pos)
        b.entries[pos].alive = false
        b.entries[pos].value = .undefined
        b.liveCount -= 1
        return true
    }

    func setClear(_ b: JSSetBacking) {
        b.entries.removeAll(keepingCapacity: true)
        b.liveCount = 0
        collectionIndexClear(b)
    }

    /// The position of the live WeakMap entry for `rawKey` (already validated as a weak key), or nil.
    @inline(__always)
    func weakMapKey(_ rawKey: JSValue) -> JSCollectionKey {
        JSCollectionKey(value: rawKey, hash: Self.collectionMix(rawKey.raw), byAddress: true)
    }

    func weakMapFind(_ b: JSWeakMapBacking, _ rawKey: JSValue) -> Int? {
        collectionIndexRefresh(b)
        return collectionIndexFind(b, weakMapKey(rawKey))
    }

    func weakMapSet(_ b: JSWeakMapBacking, key rawKey: JSValue, value: JSValue) {
        collectionIndexRefresh(b)
        let key = weakMapKey(rawKey)
        if let pos = collectionIndexFind(b, key) {
            b.table.pointee.entries[pos].value = value.raw
            ch_coll_note_store(statePtr, b.table, UInt32(pos), 0, value.raw)
            return
        }
        weakMapAppend(b, key: key, value: value)
    }

    func weakMapAppend(_ b: JSWeakMapBacking, key: JSCollectionKey, value: JSValue) {
        let t = b.table
        let pos = Int(t.pointee.count)
        JSCollTables.reserve(t, pos + 1)
        t.pointee.entries[pos] = ChCollEntry(key: key.value.raw, value: value.raw, hash: key.hash, alive: 1, byAddress: 1, pad: 0)
        ch_coll_note_store(statePtr, t, UInt32(pos), key.value.raw, value.raw)
        t.pointee.count = UInt32(pos + 1)
        t.pointee.liveCount += 1
        collectionIndexInsert(b, position: pos, key: key)
    }

    func weakMapDelete(_ b: JSWeakMapBacking, key rawKey: JSValue) -> Bool {
        guard let pos = weakMapFind(b, rawKey) else { return false }
        collectionIndexRemove(b, position: pos)
        let ents = b.table.pointee.entries!
        ents[pos].alive = 0
        ents[pos].key = JSValue.undefined.raw
        ents[pos].value = JSValue.undefined.raw
        b.liveCount -= 1
        return true
    }

    func weakSetFind(_ b: JSWeakSetBacking, _ rawKey: JSValue) -> Int? {
        collectionIndexRefresh(b)
        return collectionIndexFind(b, weakMapKey(rawKey))
    }

    func weakSetAdd(_ b: JSWeakSetBacking, key rawKey: JSValue) {
        collectionIndexRefresh(b)
        let key = weakMapKey(rawKey)
        if collectionIndexFind(b, key) != nil { return }
        let t = b.table
        let pos = Int(t.pointee.count)
        JSCollTables.reserve(t, pos + 1)
        t.pointee.entries[pos] = ChCollEntry(key: key.value.raw, value: JSValue.undefined.raw, hash: key.hash, alive: 1, byAddress: 1, pad: 0)
        ch_coll_note_store(statePtr, t, UInt32(pos), key.value.raw, 0)
        t.pointee.count = UInt32(pos + 1)
        t.pointee.liveCount += 1
        collectionIndexInsert(b, position: pos, key: key)
    }

    func weakSetDelete(_ b: JSWeakSetBacking, key rawKey: JSValue) -> Bool {
        guard let pos = weakSetFind(b, rawKey) else { return false }
        collectionIndexRemove(b, position: pos)
        let ents = b.table.pointee.entries!
        ents[pos].alive = 0
        ents[pos].key = JSValue.undefined.raw
        ents[pos].value = JSValue.undefined.raw
        b.liveCount -= 1
        return true
    }
}
