import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - SameValueZero hash index for Map and Set backings

/// Open-addressing hash index from SameValueZero keys to entry positions of a Map or Set backing.
///
/// Entry positions never change: a deleted entry stays in `entries` as a dead entry, so live
/// iterators keep their positions. Numbers, strings, and BigInts hash by value. Objects, functions,
/// and symbols hash by their cage offset, which the moving GC changes, so `refresh` rebuilds the
/// table after a GC that may have moved one of those keys.
struct JSCollectionIndex {
    /// Entry position + 1 per slot; `emptySlot` or `deletedSlot` otherwise. The count is 0 or a
    /// power of two, and at most half of the slots are in use.
    var slots: [UInt32] = []
    /// Slots that are not empty (deleted slots included).
    var used = 0
    /// Live entries whose hash is their address.
    var addressKeys = 0
    /// True when an address-hashed key was in the nursery when it was hashed, so a minor GC can move it.
    var youngAddressKeys = false
    /// HeapCage GC counts when the address hashes were computed.
    var minorGCs = 0
    var majorGCs = 0

    static let emptySlot: UInt32 = 0
    static let deletedSlot: UInt32 = .max
}

/// A Map or Set backing with a `JSCollectionIndex` over its entries.
protocol JSIndexedCollection: AnyObject {
    var index: JSCollectionIndex { get set }
    var liveCount: Int { get set }
    var entryCount: Int { get }
    func entryKey(at i: Int) -> JSValue
    func entryIsAlive(at i: Int) -> Bool
    func entryHash(at i: Int) -> UInt32
    func entryHashedByAddress(at i: Int) -> Bool
    func setEntryHash(at i: Int, _ hash: UInt32)
}

extension JSMapBacking: JSIndexedCollection {
    var entryCount: Int { entries.count }
    @inline(__always) func entryKey(at i: Int) -> JSValue { entries[i].key }
    @inline(__always) func entryIsAlive(at i: Int) -> Bool { entries[i].alive }
    @inline(__always) func entryHash(at i: Int) -> UInt32 { entries[i].hash }
    @inline(__always) func entryHashedByAddress(at i: Int) -> Bool { entries[i].byAddress }
    @inline(__always) func setEntryHash(at i: Int, _ hash: UInt32) { entries[i].hash = hash }
}

extension JSSetBacking: JSIndexedCollection {
    var entryCount: Int { entries.count }
    @inline(__always) func entryKey(at i: Int) -> JSValue { entries[i].value }
    @inline(__always) func entryIsAlive(at i: Int) -> Bool { entries[i].alive }
    @inline(__always) func entryHash(at i: Int) -> UInt32 { entries[i].hash }
    @inline(__always) func entryHashedByAddress(at i: Int) -> Bool { entries[i].byAddress }
    @inline(__always) func setEntryHash(at i: Int, _ hash: UInt32) { entries[i].hash = hash }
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

    /// Rebuilds `b.index` when a GC since the last rebuild may have moved an address-hashed key.
    /// Call it before any other index operation, and again after anything that can allocate.
    @inline(__always)
    func collectionIndexRefresh<B: JSIndexedCollection>(_ b: B) {
        let ix = b.index
        if ix.addressKeys > 0 && (ix.majorGCs != heap.majorGCs || (ix.youngAddressKeys && ix.minorGCs != heap.minorGCs)) {
            collectionIndexRebuild(b)
        }
    }

    /// Rebuilds the table from the live entries, with fresh address hashes.
    func collectionIndexRebuild<B: JSIndexedCollection>(_ b: B) {
        var cap = 8
        while cap < (b.liveCount + 1) * 2 { cap <<= 1 }
        var slots = [UInt32](repeating: JSCollectionIndex.emptySlot, count: cap)
        let mask = cap - 1
        var addressKeys = 0
        var young = false
        for pos in 0..<b.entryCount where b.entryIsAlive(at: pos) {
            var h = b.entryHash(at: pos)
            if b.entryHashedByAddress(at: pos) {
                let k = b.entryKey(at: pos)
                h = Self.collectionMix(k.raw)
                b.setEntryHash(at: pos, h)
                addressKeys += 1
                if let p = k.asPtr, heap.isInNursery(p.raw) { young = true }
            }
            var i = Int(h) & mask
            while slots[i] != JSCollectionIndex.emptySlot { i = (i + 1) & mask }
            slots[i] = UInt32(pos + 1)
        }
        b.index.slots = slots
        b.index.used = b.liveCount
        b.index.addressKeys = addressKeys
        b.index.youngAddressKeys = young
        b.index.minorGCs = heap.minorGCs
        b.index.majorGCs = heap.majorGCs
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
        let count = b.index.slots.count
        if count == 0 { return nil }
        let mask = count - 1
        var i = Int(key.hash) & mask
        while true {
            let s = b.index.slots[i]
            if s == JSCollectionIndex.emptySlot { return nil }
            if s != JSCollectionIndex.deletedSlot {
                let pos = Int(s - 1)
                if b.entryHash(at: pos) == key.hash && collectionKeysEqual(b.entryKey(at: pos), key.value) {
                    return pos
                }
            }
            i = (i + 1) & mask
        }
    }

    /// Adds the entry at `pos` (already appended and alive, and not in the index) under `key`.
    func collectionIndexInsert<B: JSIndexedCollection>(_ b: B, position pos: Int, key: JSCollectionKey) {
        if key.byAddress {
            if b.index.addressKeys == 0 {
                b.index.minorGCs = heap.minorGCs
                b.index.majorGCs = heap.majorGCs
                b.index.youngAddressKeys = false
            }
            b.index.addressKeys += 1
            if let p = key.value.asPtr, heap.isInNursery(p.raw) { b.index.youngAddressKeys = true }
        }
        let count = b.index.slots.count
        if (b.index.used + 1) * 2 > count {
            collectionIndexRebuild(b)
            return
        }
        let mask = count - 1
        var i = Int(key.hash) & mask
        while true {
            let s = b.index.slots[i]
            if s == JSCollectionIndex.emptySlot {
                b.index.used += 1
                break
            }
            if s == JSCollectionIndex.deletedSlot { break }
            i = (i + 1) & mask
        }
        b.index.slots[i] = UInt32(pos + 1)
    }

    /// Removes the live entry at `pos` from the index (the caller marks the entry dead).
    func collectionIndexRemove<B: JSIndexedCollection>(_ b: B, position pos: Int) {
        let count = b.index.slots.count
        if count == 0 { return }
        let mask = count - 1
        let target = UInt32(pos + 1)
        var i = Int(b.entryHash(at: pos)) & mask
        while true {
            let s = b.index.slots[i]
            if s == JSCollectionIndex.emptySlot { return }
            if s == target {
                b.index.slots[i] = JSCollectionIndex.deletedSlot
                if b.entryHashedByAddress(at: pos) { b.index.addressKeys -= 1 }
                return
            }
            i = (i + 1) & mask
        }
    }

    func collectionIndexClear<B: JSIndexedCollection>(_ b: B) {
        b.index = JSCollectionIndex()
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
            return
        }
        mapAppend(b, key: key, value: value)
    }

    /// Appends an entry for `key`, which must not be in the map (after `collectionIndexRefresh`).
    func mapAppend(_ b: JSMapBacking, key: JSCollectionKey, value: JSValue) {
        b.entries.append(JSMapEntry(key: key.value, value: value, alive: true, hash: key.hash, byAddress: key.byAddress))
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
        b.entries.append(JSSetEntry(value: key.value, alive: true, hash: key.hash, byAddress: key.byAddress))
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
}
