import CChamoisABI
import ChamoisCore

// MARK: - The storage of Maps, Sets, WeakMaps, and WeakSets

/// The Swift side of the collection directory (`Collections.c`, `ChVmState.collCache`). The
/// directory maps the id of a collection, which its object has in slot 0, to a `ChCollTable`, and it
/// owns the table. The GC frees the table of a dead collection, and the id is used again.
///
/// The views (`JSMapBacking`, ...) are pointers to a table. A table lives as long as its object, so
/// a caller keeps the object alive (a temp root, the receiver of a call) while it uses a view across
/// a call that can run a GC.
// @ref LLP 0002#collection-directory -- a view does not keep the table alive

/// A Map: the entries have keys and values.
struct JSMapBacking: JSIndexedCollection {
    let table: UnsafeMutablePointer<ChCollTable>
    @inline(__always) var entries: JSCollEntries<JSMapEntry> { JSCollEntries(table: table) }
}

/// A Set: the element is the key of the entry.
struct JSSetBacking: JSIndexedCollection {
    let table: UnsafeMutablePointer<ChCollTable>
    @inline(__always) var entries: JSCollEntries<JSSetEntry> { JSCollEntries(table: table) }
}

struct JSWeakMapBacking: JSIndexedCollection {
    let table: UnsafeMutablePointer<ChCollTable>
}

struct JSWeakSetBacking: JSIndexedCollection {
    let table: UnsafeMutablePointer<ChCollTable>
}

/// Copies of the tables of all collections of a VM, for a checkpoint.
final class JSCollectionTablesCopy {
    fileprivate let tables: [(id: UInt32, table: UnsafeMutablePointer<ChCollTable>)]

    init(of vm: JSVM) {
        var copies: [(id: UInt32, table: UnsafeMutablePointer<ChCollTable>)] = []
        copies.reserveCapacity(vm.collectionCount)
        vm.forEachCollectionTable { copies.append(($0.pointee.id, JSCollTables.clone($0))) }
        tables = copies
    }

    deinit {
        for t in tables { ch_coll_table_free(t.table) }
    }
}

extension JSVM {
    /// The table of collection `id` when it has the kind `kind` (CH_COLL_KIND_*).
    @inline(__always)
    func collectionTable(_ id: UInt32, kind: UInt32) -> UnsafeMutablePointer<ChCollTable>? {
        guard let directory = statePtr.pointee.collCache, id <= statePtr.pointee.collCacheMask else { return nil }
        guard let t = directory[Int(id)].table, t.pointee.isSet == kind else { return nil }
        return t
    }

    @inline(__always)
    func mapBacking(_ id: UInt32) -> JSMapBacking? {
        collectionTable(id, kind: CH_COLL_KIND_MAP).map(JSMapBacking.init(table:))
    }

    @inline(__always)
    func setBacking(_ id: UInt32) -> JSSetBacking? {
        collectionTable(id, kind: CH_COLL_KIND_SET).map(JSSetBacking.init(table:))
    }

    @_spi(ChamoisInternal)
    public func webCollectionId(of val: JSValue) -> UInt32? {
        collectionIdOf(val)
    }

    @_spi(ChamoisInternal)
    public func isMapCollection(_ id: UInt32) -> Bool {
        collectionTable(id, kind: CH_COLL_KIND_MAP) != nil
    }

    @_spi(ChamoisInternal)
    public func isSetCollection(_ id: UInt32) -> Bool {
        collectionTable(id, kind: CH_COLL_KIND_SET) != nil
    }

    @_spi(ChamoisInternal)
    public func pinMapEntryRoots(_ id: UInt32) -> [(HostRoot, HostRoot)] {
        guard let backing = mapBacking(id) else { return [] }
        let ents = backing.entries
        var roots: [(HostRoot, HostRoot)] = []
        roots.reserveCapacity(ents.count)
        for i in 0..<ents.count {
            let e = ents[i]
            if e.alive {
                roots.append((pinRoot(e.key), pinRoot(e.value)))
            }
        }
        return roots
    }

    @_spi(ChamoisInternal)
    public func pinSetItemRoots(_ id: UInt32) -> [HostRoot] {
        guard let backing = setBacking(id) else { return [] }
        let ents = backing.entries
        var roots: [HostRoot] = []
        roots.reserveCapacity(ents.count)
        for i in 0..<ents.count {
            let e = ents[i]
            if e.alive {
                roots.append(pinRoot(e.value))
            }
        }
        return roots
    }

    @inline(__always)
    func weakMapBacking(_ id: UInt32) -> JSWeakMapBacking? {
        collectionTable(id, kind: CH_COLL_KIND_WEAKMAP).map(JSWeakMapBacking.init(table:))
    }

    @inline(__always)
    func weakSetBacking(_ id: UInt32) -> JSWeakSetBacking? {
        collectionTable(id, kind: CH_COLL_KIND_WEAKSET).map(JSWeakSetBacking.init(table:))
    }

    /// The number of live Maps, Sets, WeakMaps, and WeakSets (the dead ones count until a GC).
    var collectionCount: Int {
        let n = statePtr.pointee.collLive
        return Int(n.0) + Int(n.1) + Int(n.2) + Int(n.3)
    }

    /// Whether there are collections that keep values alive (all kinds without WeakSets).
    @inline(__always)
    var hasEphemeronCollections: Bool {
        let n = statePtr.pointee.collLive
        return (n.0 | n.1 | n.2) != 0
    }

    @inline(__always)
    var hasWeakSets: Bool { statePtr.pointee.collLive.3 != 0 }

    /// Calls `body` with each table, in the order of the ids. `body` can release that table.
    @inline(__always)
    func forEachCollectionTable(_ body: (UnsafeMutablePointer<ChCollTable>) -> Void) {
        guard let directory = statePtr.pointee.collCache else { return }
        for id in 1..<max(Int(statePtr.pointee.collNextId), 1) {
            if let t = directory[id].table { body(t) }
        }
    }

    /// Makes a new empty collection of the kind `kind`: its object (with the id in slot 0) and its
    /// table. The prototype is at the temp root `protoIdx`, or it is the default one when `protoIdx`
    /// is negative. The caller must root the object.
    func allocCollection(kind: UInt32, protoIdx: Int = -1) throws -> (object: JSValue, table: UnsafeMutablePointer<ChCollTable>) {
        try collectForCollectionTablePressure()
        precondition(collectionShape != 0, "collection before the builtins")
        // The GC above can move the prototypes, so read the prototype after it.
        let (defaultProto, inlineCap) = switch kind {
        case CH_COLL_KIND_MAP: (mapProto, CH_COLL_MAP_INLINE_CAP)
        case CH_COLL_KIND_SET: (setProto, CH_COLL_SET_INLINE_CAP)
        case CH_COLL_KIND_WEAKMAP: (weakMapProto, UInt32(4))
        default: (weakSetProto, UInt32(4))
        }
        let proto = protoIdx >= 0 ? tempRoot(at: protoIdx).asPtr! : defaultProto
        let ptr = try allocObjectCell(inlineCap: UInt16(inlineCap), proto: proto)
        guard let t = ch_coll_create(statePtr, kind, ptr.raw) else {
            fatalError("Map or Set allocation failed")
        }
        let raw = heap.rawPtr(ptr)
        raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = collectionShape
        raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[0] = (t.pointee.id << 3) | CH_STAG_SMI
        heap.hasActiveEphemerons = true
        heap.hasActiveWeakRefs = true
        updateCollectionConstructorState()
        return (.object(ptr), t)
    }

    /// Tells the C constructors whether they can make collections (`ch_coll_construct`): the
    /// next GC must look at the list of the new tables.
    func updateCollectionConstructorState() {
        statePtr.pointee.collYoungLimit = UInt64(heap.nurseryCapacityBytes)
        statePtr.pointee.collCtorReady = heap.hasActiveEphemerons && heap.hasActiveWeakRefs ? 1 : 0
    }

    /// Replaces all collections with copies of the tables of a checkpoint.
    func restoreCollections(from copy: JSCollectionTablesCopy) {
        ch_coll_destroy_all(statePtr)
        for (id, table) in copy.tables {
            precondition(ch_coll_install(statePtr, id, JSCollTables.clone(table)) != 0, "invalid collection id")
        }
        finishCollectionRestore()
    }

    /// Makes the list of free ids after all tables of a checkpoint or a snapshot are in place.
    func finishCollectionRestore() {
        collectionTableLiveBytes = 0
        ch_coll_rebuild_free_ids(statePtr)
    }
}
