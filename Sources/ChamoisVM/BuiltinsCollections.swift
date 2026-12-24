import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - GC-Tracked Collection Backings (Map, Set, WeakMap, WeakSet)

struct JSMapEntry {
    var key: JSValue
    var value: JSValue
    var alive: Bool
    /// Index hash of `key` (see CollectionIndex.swift).
    var hash: UInt32 = 0
    /// True when `hash` is the key's address (objects, functions, symbols).
    var byAddress: Bool = false
}

/// The entries and index of a Map live in `table` (see CollectionIndex.swift).
final class JSMapBacking {
    var ownerPtr: HeapPtr32
    let table: UnsafeMutablePointer<ChCollTable>

    init(ownerPtr: HeapPtr32) {
        self.ownerPtr = ownerPtr
        self.table = JSCollTables.make(isSet: false)
    }

    init(ownerPtr: HeapPtr32, table: UnsafeMutablePointer<ChCollTable>) {
        self.ownerPtr = ownerPtr
        self.table = table
    }

    func clone() -> JSMapBacking {
        JSMapBacking(ownerPtr: ownerPtr, table: JSCollTables.clone(table))
    }

    deinit { JSCollTables.destroy(table) }

    @inline(__always) var entries: JSCollEntries<JSMapEntry> { JSCollEntries(table: table) }
}

struct JSSetEntry {
    var value: JSValue
    var alive: Bool
    /// Index hash of `value` (see CollectionIndex.swift).
    var hash: UInt32 = 0
    /// True when `hash` is the value's address (objects, functions, symbols).
    var byAddress: Bool = false
}

/// The entries and index of a Set live in `table` (see CollectionIndex.swift); the element is the
/// entry's key.
final class JSSetBacking {
    var ownerPtr: HeapPtr32
    let table: UnsafeMutablePointer<ChCollTable>

    init(ownerPtr: HeapPtr32) {
        self.ownerPtr = ownerPtr
        self.table = JSCollTables.make(isSet: true)
    }

    init(ownerPtr: HeapPtr32, table: UnsafeMutablePointer<ChCollTable>) {
        self.ownerPtr = ownerPtr
        self.table = table
    }

    func clone() -> JSSetBacking {
        JSSetBacking(ownerPtr: ownerPtr, table: JSCollTables.clone(table))
    }

    deinit { JSCollTables.destroy(table) }

    @inline(__always) var entries: JSCollEntries<JSSetEntry> { JSCollEntries(table: table) }
}

/// The entries and hash index of a WeakMap live in `table` (isSet == CH_COLL_KIND_WEAKMAP) so the
/// interpreter can run WeakMap.prototype.get/has/set/delete directly in C (ch_interp_coll_op).
final class JSWeakMapBacking {
    var ownerPtr: HeapPtr32
    let table: UnsafeMutablePointer<ChCollTable>

    init(ownerPtr: HeapPtr32) {
        self.ownerPtr = ownerPtr
        self.table = JSCollTables.make(kind: CH_COLL_KIND_WEAKMAP)
    }

    init(ownerPtr: HeapPtr32, table: UnsafeMutablePointer<ChCollTable>) {
        self.ownerPtr = ownerPtr
        self.table = table
    }

    func clone() -> JSWeakMapBacking {
        JSWeakMapBacking(ownerPtr: ownerPtr, table: JSCollTables.clone(table))
    }

    deinit { JSCollTables.destroy(table) }
}

/// The entries and hash index of a WeakSet live in `table` (isSet == CH_COLL_KIND_WEAKSET) so the
/// interpreter and AOT can run WeakSet.prototype.has/add/delete directly in C.
final class JSWeakSetBacking {
    var ownerPtr: HeapPtr32
    let table: UnsafeMutablePointer<ChCollTable>

    init(ownerPtr: HeapPtr32) {
        self.ownerPtr = ownerPtr
        self.table = JSCollTables.make(kind: CH_COLL_KIND_WEAKSET)
    }

    init(ownerPtr: HeapPtr32, table: UnsafeMutablePointer<ChCollTable>) {
        self.ownerPtr = ownerPtr
        self.table = table
    }

    func clone() -> JSWeakSetBacking {
        JSWeakSetBacking(ownerPtr: ownerPtr, table: JSCollTables.clone(table))
    }

    deinit { JSCollTables.destroy(table) }
}

struct JSWeakRefBacking {
    var ownerPtr: HeapPtr32
    var targetPtr: HeapPtr32
    var targetTag: UInt64
    var isCleared: Bool
}

struct JSFinalizationCell {
    var targetPtr: HeapPtr32
    var targetTag: UInt64
    var heldValue: JSValue
    var unregisterPtr: HeapPtr32?
    var unregisterTag: UInt64
}

struct JSFinalizationRegistryBacking {
    var ownerPtr: HeapPtr32
    var cleanupCallback: JSValue
    var cells: [JSFinalizationCell]
}

// MARK: - Ephemeron Tracing & Weak Compaction for Collections

extension JSVM {
    func visitCollectionEphemerons(
        resolveAlive: (UInt32) -> UInt32?,
        visitValue: (inout JSValue) -> Void
    ) -> Bool {
        if mapBackings.isEmpty && setBackings.isEmpty && weakMapBackings.isEmpty && arrayExpandos.isEmpty && finalizationRegistryBackings.isEmpty {
            return false
        }
        var visitedAny = false
        if !arrayExpandos.isEmpty {
            for arrOff in arrayExpandos.keys {
                guard var expVal = arrayExpandos[arrOff], resolveAlive(arrOff) != nil else { continue }
                visitValue(&expVal)
                arrayExpandos[arrOff] = expVal
                visitedAny = true
            }
        }
        if !mapBackings.isEmpty {
            for (_, backing) in mapBackings {
                guard resolveAlive(backing.ownerPtr.raw) != nil else { continue }
                let t = backing.table
                let n = Int(t.pointee.count)
                guard n > 0, let ents = t.pointee.entries else { continue }
                for i in 0..<n where ents[i].alive != 0 {
                    var k = JSValue(raw: ents[i].key)
                    visitValue(&k)
                    ents[i].key = k.raw
                    var v = JSValue(raw: ents[i].value)
                    visitValue(&v)
                    ents[i].value = v.raw
                    visitedAny = true
                }
            }
        }
        if !setBackings.isEmpty {
            for (_, backing) in setBackings {
                guard resolveAlive(backing.ownerPtr.raw) != nil else { continue }
                let t = backing.table
                let n = Int(t.pointee.count)
                guard n > 0, let ents = t.pointee.entries else { continue }
                for i in 0..<n where ents[i].alive != 0 {
                    var k = JSValue(raw: ents[i].key)
                    visitValue(&k)
                    ents[i].key = k.raw
                    visitedAny = true
                }
            }
        }
        if !weakMapBackings.isEmpty {
            for (_, backing) in weakMapBackings {
                guard resolveAlive(backing.ownerPtr.raw) != nil else { continue }
                let t = backing.table
                let n = Int(t.pointee.count)
                guard n > 0, let ents = t.pointee.entries else { continue }
                for i in 0..<n where ents[i].alive != 0 {
                    let keyOff = UInt32(truncatingIfNeeded: ents[i].key)
                    if resolveAlive(keyOff) != nil {
                        var v = JSValue(raw: ents[i].value)
                        visitValue(&v)
                        ents[i].value = v.raw
                        visitedAny = true
                    }
                }
            }
        }
        if !finalizationRegistryBackings.isEmpty {
            for id in finalizationRegistryBackings.keys {
                guard var backing = finalizationRegistryBackings[id], resolveAlive(backing.ownerPtr.raw) != nil else { continue }
                visitValue(&backing.cleanupCallback)
                for i in 0..<backing.cells.count {
                    visitValue(&backing.cells[i].heldValue)
                }
                finalizationRegistryBackings[id] = backing
                visitedAny = true
            }
        }
        return visitedAny
    }

    /// Starts a GC when the Map and Set tables got more C heap memory since the last GC than the
    /// nursery holds. Call it before a new Map or Set gets its object, where a GC is permitted.
    ///
    /// The table of a Map or Set is C heap memory that the GC does not count, and the GC frees the
    /// table of a dead owner only when it runs. A loop that makes many Maps fills the nursery
    /// slowly (one small object for each Map), so without this the dead tables stay.
    // @ref LLP 0002#collection-table-memory -- table bytes count as nursery bytes for the minor GC and as old bytes for the major GC
    func collectForCollectionTablePressure() throws {
        guard statePtr.pointee.collYoungBytes > UInt64(heap.nurseryCapacityBytes), !heap.isPoisoned else { return }
        syncFromC()
        defer { syncToC() }
        try heap.collectMinor(roots: self)
        // A minor GC keeps the table of each Map in the old generation, dead or not. When the
        // tables that stay are above the limit, a major GC frees the dead ones, and the limit
        // follows the live bytes.
        if collectionTableLiveBytes > max(heap.initialOldBytes, collectionTableSoftLimitBytes) {
            try heap.collectMajor(roots: self)
            collectionTableSoftLimitBytes = collectionTableLiveBytes * 2
        }
        statePtr.pointee.collYoungBytes = 0
    }

    func updateCollectionWeakRefs(resolveAlive: (UInt32) -> UInt32?) {
        // Each GC frees the tables of the dead Maps and Sets here, so the count starts again.
        var liveTableBytes = 0
        defer {
            collectionTableLiveBytes = liveTableBytes
            statePtr.pointee.collYoungBytes = 0
        }
        if !arrayExpandos.isEmpty {
            var next: [UInt32: JSValue] = [:]
            next.reserveCapacity(arrayExpandos.count)
            for (arrOff, expVal) in arrayExpandos {
                if let newArrOff = resolveAlive(arrOff) {
                    next[newArrOff] = expVal
                }
            }
            arrayExpandos = next
        }
        if !mapBackings.isEmpty {
            var next: [UInt32: JSMapBacking] = [:]
            next.reserveCapacity(mapBackings.count)
            for (id, b) in mapBackings {
                if let newOwner = resolveAlive(b.ownerPtr.raw) {
                    b.ownerPtr = HeapPtr32(unchecked: newOwner)
                    next[id] = b
                    liveTableBytes += Int(b.table.pointee.cap) * Int(CH_COLL_BYTES_PER_ENTRY)
                }
            }
            mapBackings = next
        }
        if !setBackings.isEmpty {
            var next: [UInt32: JSSetBacking] = [:]
            next.reserveCapacity(setBackings.count)
            for (id, b) in setBackings {
                if let newOwner = resolveAlive(b.ownerPtr.raw) {
                    b.ownerPtr = HeapPtr32(unchecked: newOwner)
                    next[id] = b
                    liveTableBytes += Int(b.table.pointee.cap) * Int(CH_COLL_BYTES_PER_ENTRY)
                }
            }
            setBackings = next
        }
        if !weakMapBackings.isEmpty {
            var next: [UInt32: JSWeakMapBacking] = [:]
            next.reserveCapacity(weakMapBackings.count)
            for (id, b) in weakMapBackings {
                if let newOwner = resolveAlive(b.ownerPtr.raw) {
                    b.ownerPtr = HeapPtr32(unchecked: newOwner)
                    let t = b.table
                    let n = Int(t.pointee.count)
                    if n > 0, let ents = t.pointee.entries {
                        var w = 0
                        var anyChanged = false
                        var anyYoung = false
                        for i in 0..<n {
                            if ents[i].alive == 0 {
                                anyChanged = true
                                continue
                            }
                            let oldRaw = ents[i].key
                            let oldOff = UInt32(truncatingIfNeeded: oldRaw)
                            if let newOff = resolveAlive(oldOff) {
                                var e = ents[i]
                                if newOff != oldOff {
                                    e.key = (oldRaw & CH_PTAG_MASK) | UInt64(newOff)
                                    anyChanged = true
                                }
                                if heap.isInNursery(newOff) { anyYoung = true }
                                if w != i {
                                    ents[w] = e
                                    anyChanged = true
                                } else if newOff != oldOff {
                                    ents[w] = e
                                }
                                w += 1
                            } else {
                                anyChanged = true
                            }
                        }
                        t.pointee.count = UInt32(w)
                        t.pointee.liveCount = UInt32(w)
                        t.pointee.addressKeys = UInt32(w)
                        t.pointee.youngAddressKeys = anyYoung ? 1 : 0
                        if w == 0 {
                            JSCollTables.resetSlots(t, count: 0)
                            t.pointee.minorGCs = 0
                            t.pointee.majorGCs = 0
                            t.pointee.validEpoch = 0
                        } else if anyChanged {
                            JSCollTables.resetSlots(t, count: 0)
                            t.pointee.minorGCs = UInt32.max
                            t.pointee.majorGCs = UInt32.max
                            t.pointee.validEpoch = 0
                        }
                    }
                    next[id] = b
                }
            }
            weakMapBackings = next
        }
        if !weakSetBackings.isEmpty {
            var next: [UInt32: JSWeakSetBacking] = [:]
            next.reserveCapacity(weakSetBackings.count)
            for (id, b) in weakSetBackings {
                if let newOwner = resolveAlive(b.ownerPtr.raw) {
                    b.ownerPtr = HeapPtr32(unchecked: newOwner)
                    let t = b.table
                    let n = Int(t.pointee.count)
                    if n > 0, let ents = t.pointee.entries {
                        var w = 0
                        var anyChanged = false
                        var anyYoung = false
                        for i in 0..<n {
                            if ents[i].alive == 0 {
                                anyChanged = true
                                continue
                            }
                            let oldRaw = ents[i].key
                            let oldOff = UInt32(truncatingIfNeeded: oldRaw)
                            if let newOff = resolveAlive(oldOff) {
                                var e = ents[i]
                                if newOff != oldOff {
                                    e.key = (oldRaw & CH_PTAG_MASK) | UInt64(newOff)
                                    anyChanged = true
                                }
                                if heap.isInNursery(newOff) { anyYoung = true }
                                if w != i {
                                    ents[w] = e
                                    anyChanged = true
                                } else if newOff != oldOff {
                                    ents[w] = e
                                }
                                w += 1
                            } else {
                                anyChanged = true
                            }
                        }
                        t.pointee.count = UInt32(w)
                        t.pointee.liveCount = UInt32(w)
                        t.pointee.addressKeys = UInt32(w)
                        t.pointee.youngAddressKeys = anyYoung ? 1 : 0
                        if w == 0 {
                            JSCollTables.resetSlots(t, count: 0)
                            t.pointee.minorGCs = 0
                            t.pointee.majorGCs = 0
                            t.pointee.validEpoch = 0
                        } else if anyChanged {
                            JSCollTables.resetSlots(t, count: 0)
                            t.pointee.minorGCs = UInt32.max
                            t.pointee.majorGCs = UInt32.max
                            t.pointee.validEpoch = 0
                        }
                    }
                    next[id] = b
                }
            }
            weakSetBackings = next
        }
        if !lazyErrorStacks.isEmpty {
            var next: [UInt32: LazyErrorStack] = [:]
            next.reserveCapacity(lazyErrorStacks.count)
            for (id, var entry) in lazyErrorStacks {
                if let newOwner = resolveAlive(entry.ownerPtr.raw) {
                    entry.ownerPtr = HeapPtr32(unchecked: newOwner)
                    next[id] = entry
                }
            }
            lazyErrorStacks = next
        }
        if !weakRefBackings.isEmpty {
            var next: [UInt32: JSWeakRefBacking] = [:]
            next.reserveCapacity(weakRefBackings.count)
            for (id, var b) in weakRefBackings {
                if let newOwner = resolveAlive(b.ownerPtr.raw) {
                    b.ownerPtr = HeapPtr32(unchecked: newOwner)
                    if !b.isCleared {
                        if let newTarget = resolveAlive(b.targetPtr.raw) {
                            b.targetPtr = HeapPtr32(unchecked: newTarget)
                        } else {
                            b.targetPtr = .null
                            b.isCleared = true
                        }
                    }
                    next[id] = b
                }
            }
            weakRefBackings = next
        }
        if !finalizationRegistryBackings.isEmpty {
            var next: [UInt32: JSFinalizationRegistryBacking] = [:]
            next.reserveCapacity(finalizationRegistryBackings.count)
            for (id, var b) in finalizationRegistryBackings {
                if let newOwner = resolveAlive(b.ownerPtr.raw) {
                    b.ownerPtr = HeapPtr32(unchecked: newOwner)
                    var liveCells: [JSFinalizationCell] = []
                    liveCells.reserveCapacity(b.cells.count)
                    for var c in b.cells {
                        if let newTarget = resolveAlive(c.targetPtr.raw) {
                            c.targetPtr = HeapPtr32(unchecked: newTarget)
                            if let uPtr = c.unregisterPtr {
                                if let newUnreg = resolveAlive(uPtr.raw) {
                                    c.unregisterPtr = HeapPtr32(unchecked: newUnreg)
                                } else {
                                    c.unregisterPtr = nil
                                }
                            }
                            liveCells.append(c)
                        } else {
                            pendingFinalizerJobs.append((callback: b.cleanupCallback, heldValue: c.heldValue))
                        }
                    }
                    b.cells = liveCells
                    next[id] = b
                }
            }
            finalizationRegistryBackings = next
        }
    }

    // MARK: - BigInt64 / BigUint64 TypedArray Element Access

    func readBigIntTypedArrayElement(_ taVal: JSValue, index: Int) throws -> JSValue {
        guard taVal.isObject, let ptr = taVal.asPtr, !ptr.isNull else { return .undefined }
        let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
        guard index >= 0 && index < liveLen else { return .undefined }
        let ta = heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
        guard ta.buffer != 0 else { return .undefined }
        let ab = heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
        guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else { return .undefined }
        let off = Int(ta.byteOffset) + index * 8
        guard off + 8 <= Int(ab.header.extra) else { return .undefined }
        if UInt32(ta.header.aux) == CH_TA_BIGINT64 {
            var v: Int64 = 0
            memcpy(&v, data.advanced(by: off), 8)
            return try allocBigInt(int64: v)
        } else {
            var v: UInt64 = 0
            memcpy(&v, data.advanced(by: off), 8)
            return try allocBigInt(uint64: v)
        }
    }

    func writeBigIntTypedArrayElement(_ taVal: JSValue, index: Int, value: JSValue) throws {
        let mark = pushTempRoot(taVal)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        let bi = try toBigIntThrowing(tempRoot(at: valIdx))
        let curTa = tempRoot(at: mark)
        guard curTa.isObject, let ptr = curTa.asPtr, !ptr.isNull else { return }
        let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
        guard index >= 0 && index < liveLen else { return }
        let ta = heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
        guard ta.buffer != 0 else { return }
        let ab = heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
        guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else { return }
        let off = Int(ta.byteOffset) + index * 8
        guard off + 8 <= Int(ab.header.extra) else { return }
        if UInt32(ta.header.aux) == CH_TA_BIGINT64 {
            var v = bigIntToInt64Truncating(bi)
            memcpy(data.advanced(by: off), &v, 8)
        } else {
            var v = bigIntToUInt64Truncating(bi)
            memcpy(data.advanced(by: off), &v, 8)
        }
    }

    static func typedArrayKindName(_ kind: UInt16) -> String {
        switch UInt32(kind) {
        case CH_TA_INT8: return "Int8Array"
        case CH_TA_UINT8: return "Uint8Array"
        case CH_TA_UINT8_CLAMPED: return "Uint8ClampedArray"
        case CH_TA_INT16: return "Int16Array"
        case CH_TA_UINT16: return "Uint16Array"
        case CH_TA_INT32: return "Int32Array"
        case CH_TA_UINT32: return "Uint32Array"
        case CH_TA_FLOAT32: return "Float32Array"
        case CH_TA_FLOAT64: return "Float64Array"
        case CH_TA_BIGINT64: return "BigInt64Array"
        case CH_TA_BIGUINT64: return "BigUint64Array"
        default: return "TypedArray"
        }
    }

    // MARK: - Install All TypedArrays, DataView, Collections, & Proxy

    func installCollectionsAndTypedArrays() throws {
        self.activeRealmTypedArraysGroup = try defineLazyGroup(
            on: .object(globalObject),
            keys: [
                ("ArrayBuffer", .builtinMethod),
                ("SharedArrayBuffer", .builtinMethod),
                ("DataView", .builtinMethod),
                ("Uint8Array", .builtinMethod),
                ("Int8Array", .builtinMethod),
                ("Uint8ClampedArray", .builtinMethod),
                ("Int16Array", .builtinMethod),
                ("Uint16Array", .builtinMethod),
                ("Int32Array", .builtinMethod),
                ("Uint32Array", .builtinMethod),
                ("Float32Array", .builtinMethod),
                ("Float64Array", .builtinMethod),
                ("BigInt64Array", .builtinMethod),
                ("BigUint64Array", .builtinMethod),
            ],
            keyPrefix: "chamois.lazy.typedarrays"
        ) { vm, _ in
            try vm.installAllTypedArraysAndDataView()
        }
        try installMapAndSetBuiltins()
        try installWeakCollectionsBuiltins()
        try installProxyBuiltin()
    }

    private func installAllTypedArraysAndDataView() throws {
        func toIndex64(_ vm: JSVM, _ arg: JSValue?, errorPrefix: String = "RangeError: Invalid index") throws -> Int64 {
            guard let arg, !arg.isUndefined else { return 0 }
            let n = try vm.toNumberThrowing(arg)
            if n.isNaN || n == 0.0 { return 0 }
            if !n.isFinite { throw VMError.jsException(errorPrefix) }
            let t = trunc(n)
            if t < 0.0 || t > 9_007_199_254_740_991.0 {
                throw VMError.jsException(errorPrefix)
            }
            return Int64(t)
        }

        func toIndex(_ vm: JSVM, _ arg: JSValue?, errorPrefix: String = "RangeError: Invalid index") throws -> Int {
            let idx = try toIndex64(vm, arg, errorPrefix: errorPrefix)
            if idx > Int64(1 << 27) {
                throw VMError.jsException("RangeError: Allocation size exceeds maximum supported buffer size")
            }
            return Int(idx)
        }

        func clampRelative(_ d: Double, len: Int) -> Int {
            if d.isNaN { return 0 }
            if !d.isFinite { return d < 0 ? 0 : len }
            let t = trunc(d)
            if t < 0 { return max(0, Int(Double(len) + t)) }
            return min(len, Int(t))
        }

        func requireArrayBuffer(_ vm: JSVM, _ thisVal: JSValue, method: String) throws -> (ptr: HeapPtr32, cell: ChArrayBufferCell) {
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method \(method) called on incompatible receiver")
            }
            let cell = vm.heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
            guard UInt32(cell.header.kind) == CH_CELL_ARRAY_BUFFER && (cell.header.aux & UInt16(CH_AB_AUX_SHARED)) == 0 else {
                throw VMError.jsException("TypeError: Method \(method) called on incompatible receiver")
            }
            return (ptr, cell)
        }

        func requireSharedArrayBuffer(_ vm: JSVM, _ thisVal: JSValue, method: String) throws -> (ptr: HeapPtr32, cell: ChArrayBufferCell) {
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method \(method) called on incompatible receiver")
            }
            let cell = vm.heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
            guard UInt32(cell.header.kind) == CH_CELL_ARRAY_BUFFER && (cell.header.aux & UInt16(CH_AB_AUX_SHARED)) != 0 else {
                throw VMError.jsException("TypeError: Method \(method) called on incompatible receiver")
            }
            return (ptr, cell)
        }

        // MARK: ArrayBuffer & ArrayBuffer.prototype
        let abCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor ArrayBuffer requires 'new'")
        }, name: "ArrayBuffer", length: 1, isConstructor: true, constructor: { vm, _, args in
            let mark = vm.tempRoots.count
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let byteLen64 = try toIndex64(vm, args.first, errorPrefix: "RangeError: Invalid array buffer length")
            var maxByteLen64: Int64? = nil
            if optIdx >= 0 {
                let opt = vm.tempRoot(at: optIdx)
                if opt.isObject || opt.isClosure {
                    let maxVal = try vm.getPropertyThrowing(opt, atomId: vm.internAtom("maxByteLength"))
                    if !maxVal.isUndefined {
                        let m = try toIndex64(vm, maxVal, errorPrefix: "RangeError: Invalid maxByteLength")
                        if byteLen64 > m {
                            throw VMError.jsException("RangeError: ArrayBuffer byteLength exceeds maxByteLength")
                        }
                        maxByteLen64 = m
                    }
                }
            }
            let customProto = try vm.resolveNewTargetPrototype(defaultProtoKind: .arrayBuffer)
            let protoIdx = customProto.map { vm.pushTempRoot(.object($0)) } ?? -1
            guard byteLen64 <= Int64(1 << 27), (maxByteLen64 ?? 0) <= Int64(1 << 27) else {
                throw VMError.jsException("RangeError: Allocation size exceeds maximum supported buffer size")
            }
            let ab = try vm.allocArrayBuffer(byteLength: Int(byteLen64), maxByteLength: maxByteLen64.map { Int($0) })
            if protoIdx >= 0 {
                let abIdx = vm.pushTempRoot(ab)
                _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: abIdx), vm.tempRoot(at: protoIdx))
                return vm.tempRoot(at: abIdx)
            }
            return ab
        }, prototype: arrayBufferProto)

        try defineBuiltin(abCtor, name: "isView", value: try registerNativeFunction({ vm, _, args in
            guard let first = args.first, first.isObject, let ptr = first.asPtr, !ptr.isNull else {
                return .bool(false)
            }
            let k = UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
            return .bool(k == CH_CELL_TYPED_ARRAY || k == CH_CELL_DATA_VIEW)
        }, name: "isView", length: 1), attrs: .builtinMethod)

        let abSpeciesGetter: NativeFunction = { _, thisVal, _ in thisVal }
        try defineAccessorValue(
            on: abCtor,
            name: "\(JSVM.symPrefix)species",
            getter: abSpeciesGetter,
            setter: nil,
            getterValue: try registerNativeFunction(abSpeciesGetter, name: "get [Symbol.species]", length: 0),
            attrs: [.configurable]
        )
        try defineBuiltin(.object(globalObject), name: "ArrayBuffer", value: abCtor, attrs: .builtinMethod)

        let abProtoVal = JSValue.object(arrayBufferProto)
        try defineBuiltin(abProtoVal, name: "constructor", value: abCtor, attrs: .builtinMethod)
        try defineBuiltin(abProtoVal, name: JSVM.symToStringTag, value: try allocString("ArrayBuffer", oldGen: true), attrs: .builtinMeta)

        let abByteLengthGetter: NativeFunction = { vm, thisVal, _ in
            let (_, cell) = try requireArrayBuffer(vm, thisVal, method: "get ArrayBuffer.prototype.byteLength")
            if (cell.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return .number(0) }
            return .number(Double(cell.header.extra))
        }
        try defineAccessor(on: arrayBufferProto, name: "byteLength", getter: abByteLengthGetter, setter: nil, getterValue: try registerNativeFunction(abByteLengthGetter, name: "get byteLength", length: 0), attrs: [.configurable])

        let abMaxByteLengthGetter: NativeFunction = { vm, thisVal, _ in
            let (_, cell) = try requireArrayBuffer(vm, thisVal, method: "get ArrayBuffer.prototype.maxByteLength")
            if (cell.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return .number(0) }
            if (cell.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0,
               let box = vm.heap.externalBufferBox(id: cell.externalId),
               let m = box.maxByteLength {
                return .number(Double(m))
            }
            return .number(Double(cell.header.extra))
        }
        try defineAccessor(on: arrayBufferProto, name: "maxByteLength", getter: abMaxByteLengthGetter, setter: nil, getterValue: try registerNativeFunction(abMaxByteLengthGetter, name: "get maxByteLength", length: 0), attrs: [.configurable])

        let abResizableGetter: NativeFunction = { vm, thisVal, _ in
            let (_, cell) = try requireArrayBuffer(vm, thisVal, method: "get ArrayBuffer.prototype.resizable")
            return .bool((cell.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0)
        }
        try defineAccessor(on: arrayBufferProto, name: "resizable", getter: abResizableGetter, setter: nil, getterValue: try registerNativeFunction(abResizableGetter, name: "get resizable", length: 0), attrs: [.configurable])

        let abDetachedGetter: NativeFunction = { vm, thisVal, _ in
            let (_, cell) = try requireArrayBuffer(vm, thisVal, method: "get ArrayBuffer.prototype.detached")
            return .bool((cell.header.flags & UInt8(CH_FLAG_DETACHED)) != 0)
        }
        try defineAccessor(on: arrayBufferProto, name: "detached", getter: abDetachedGetter, setter: nil, getterValue: try registerNativeFunction(abDetachedGetter, name: "get detached", length: 0), attrs: [.configurable])

        let abImmutableGetter: NativeFunction = { vm, thisVal, _ in
            let (_, cell) = try requireArrayBuffer(vm, thisVal, method: "get ArrayBuffer.prototype.immutable")
            return .bool((cell.header.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0)
        }
        try defineAccessor(on: arrayBufferProto, name: "immutable", getter: abImmutableGetter, setter: nil, getterValue: try registerNativeFunction(abImmutableGetter, name: "get immutable", length: 0), attrs: [.configurable])

        try defineBuiltin(abProtoVal, name: "resize", value: try registerNativeFunction({ vm, thisVal, args in
            let (_, cell0) = try requireArrayBuffer(vm, thisVal, method: "ArrayBuffer.prototype.resize")
            guard (cell0.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0 else {
                throw VMError.jsException("TypeError: ArrayBuffer is not resizable")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let newLen = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid ArrayBuffer resize length")
            try vm.resizeArrayBuffer(vm.tempRoot(at: mark), to: newLen)
            return .undefined
        }, name: "resize", length: 1), attrs: .builtinMethod)

        try defineBuiltin(abProtoVal, name: "slice", value: try registerNativeFunction({ vm, thisVal, args in
            let (_, cell0) = try requireArrayBuffer(vm, thisVal, method: "ArrayBuffer.prototype.slice")
            if (cell0.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot slice a detached ArrayBuffer")
            }
            let mark = vm.pushTempRoot(thisVal)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let eIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len = Int(cell0.header.extra)
            let first = (sIdx >= 0 && !vm.tempRoot(at: sIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: sIdx)), len: len) : 0
            let final = (eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: eIdx)), len: len) : len
            let newLen = max(final - first, 0)
            // SpeciesConstructor(O, %ArrayBuffer%)
            let ctorProp = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("constructor"))
            let newBufVal: JSValue
            if ctorProp.isUndefined {
                newBufVal = try vm.allocArrayBuffer(byteLength: newLen)
            } else {
                guard ctorProp.isObject || ctorProp.isClosure else {
                    throw VMError.jsException("TypeError: constructor is not an object")
                }
                let species = try vm.getPropertyThrowing(ctorProp, atomId: vm.internAtom("\(JSVM.symPrefix)species"))
                if species.isUndefined || species.isNull {
                    newBufVal = try vm.allocArrayBuffer(byteLength: newLen)
                } else {
                    var argLen = JSValue.number(Double(newLen))
                    newBufVal = try withUnsafePointer(to: &argLen) { p in
                        try vm.constructValue(species, args: UnsafeBufferPointer(start: p, count: 1))
                    }
                }
            }
            let newBufIdx = vm.pushTempRoot(newBufVal)
            let (newPtr, newCell) = try requireArrayBuffer(vm, vm.tempRoot(at: newBufIdx), method: "ArrayBuffer.prototype.slice")
            if (newCell.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: ArrayBuffer species returned a detached ArrayBuffer")
            }
            if (newCell.header.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                throw VMError.jsException("TypeError: ArrayBuffer species returned an immutable ArrayBuffer")
            }
            if newPtr == vm.tempRoot(at: mark).asPtr {
                throw VMError.jsException("TypeError: ArrayBuffer species returned same ArrayBuffer")
            }
            if Int(newCell.header.extra) < newLen {
                throw VMError.jsException("TypeError: ArrayBuffer species returned too small ArrayBuffer")
            }
            let srcCell = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            if (srcCell.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot slice a detached ArrayBuffer")
            }
            let copyCount = min(newLen, max(0, Int(srcCell.header.extra) - first))
            if copyCount > 0, let srcData = srcCell.data, let dstData = newCell.data {
                memcpy(dstData, srcData.advanced(by: first), copyCount)
            }
            return vm.tempRoot(at: newBufIdx)
        }, name: "slice", length: 2), attrs: .builtinMethod)

        enum ABTransferMode { case preserveResizability, fixedLength, immutable }

        func abTransferImpl(_ vm: JSVM, _ thisVal: JSValue, _ args: UnsafeBufferPointer<JSValue>, mode: ABTransferMode) throws -> JSValue {
            let method: String
            switch mode {
            case .preserveResizability: method = "ArrayBuffer.prototype.transfer"
            case .fixedLength: method = "ArrayBuffer.prototype.transferToFixedLength"
            case .immutable: method = "ArrayBuffer.prototype.transferToImmutable"
            }
            let (_, _) = try requireArrayBuffer(vm, thisVal, method: method)
            let mark = vm.pushTempRoot(thisVal)
            let lenArgIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let newByteLength: Int
            if lenArgIdx < 0 || vm.tempRoot(at: lenArgIdx).isUndefined {
                let c = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
                newByteLength = Int(c.header.extra)
            } else {
                newByteLength = try toIndex(vm, vm.tempRoot(at: lenArgIdx), errorPrefix: "RangeError: Invalid ArrayBuffer transfer length")
            }
            let srcCell0 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            if (srcCell0.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot transfer a detached ArrayBuffer")
            }
            if (srcCell0.header.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                throw VMError.jsException("TypeError: Cannot transfer an immutable ArrayBuffer")
            }
            var newMax: Int? = nil
            if mode == .preserveResizability && (srcCell0.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0 {
                if let box = vm.heap.externalBufferBox(id: srcCell0.externalId), let m = box.maxByteLength {
                    if newByteLength > m {
                        throw VMError.jsException("RangeError: New ArrayBuffer length exceeds maxByteLength")
                    }
                    newMax = m
                }
            }
            let newBuf = try vm.allocArrayBuffer(byteLength: newByteLength, maxByteLength: newMax, isImmutable: mode == .immutable)
            let newIdx = vm.pushTempRoot(newBuf)
            let srcCell = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            let dstCell = vm.heap.rawPtr(vm.tempRoot(at: newIdx).asPtr!).load(as: ChArrayBufferCell.self)
            let copyLen = min(newByteLength, Int(srcCell.header.extra))
            if copyLen > 0, let sp = srcCell.data, let dp = dstCell.data {
                memcpy(dp, sp, copyLen)
            }
            vm.detachArrayBuffer(vm.tempRoot(at: mark))
            return vm.tempRoot(at: newIdx)
        }

        try defineBuiltin(abProtoVal, name: "transfer", value: try registerNativeFunction({ vm, tv, args in
            try abTransferImpl(vm, tv, args, mode: .preserveResizability)
        }, name: "transfer", length: 0), attrs: .builtinMethod)

        try defineBuiltin(abProtoVal, name: "transferToFixedLength", value: try registerNativeFunction({ vm, tv, args in
            try abTransferImpl(vm, tv, args, mode: .fixedLength)
        }, name: "transferToFixedLength", length: 0), attrs: .builtinMethod)

        try defineBuiltin(abProtoVal, name: "transferToImmutable", value: try registerNativeFunction({ vm, tv, args in
            try abTransferImpl(vm, tv, args, mode: .immutable)
        }, name: "transferToImmutable", length: 0), attrs: .builtinMethod)

        try defineBuiltin(abProtoVal, name: "sliceToImmutable", value: try registerNativeFunction({ vm, thisVal, args in
            let (_, cell0) = try requireArrayBuffer(vm, thisVal, method: "ArrayBuffer.prototype.sliceToImmutable")
            if (cell0.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot slice a detached ArrayBuffer")
            }
            let mark = vm.pushTempRoot(thisVal)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let eIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len = Int(cell0.header.extra)
            let first = (sIdx >= 0 && !vm.tempRoot(at: sIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: sIdx)), len: len) : 0
            let final = (eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: eIdx)), len: len) : len
            let newLen = max(final - first, 0)
            let srcCell = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            if (srcCell.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot slice a detached ArrayBuffer")
            }
            if Int(srcCell.header.extra) < final {
                throw VMError.jsException("RangeError: ArrayBuffer shrunk below slice end bound")
            }
            let newBufVal = try vm.allocArrayBuffer(byteLength: newLen, isImmutable: true)
            let newBufIdx = vm.pushTempRoot(newBufVal)
            let srcCell2 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            let dstCell = vm.heap.rawPtr(vm.tempRoot(at: newBufIdx).asPtr!).load(as: ChArrayBufferCell.self)
            let copyCount = min(newLen, max(0, Int(srcCell2.header.extra) - first))
            if copyCount > 0, let srcData = srcCell2.data, let dstData = dstCell.data {
                memcpy(dstData, srcData.advanced(by: first), copyCount)
            }
            return vm.tempRoot(at: newBufIdx)
        }, name: "sliceToImmutable", length: 2), attrs: .builtinMethod)

        // MARK: SharedArrayBuffer & SharedArrayBuffer.prototype
        let sabCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor SharedArrayBuffer requires 'new'")
        }, name: "SharedArrayBuffer", length: 1, isConstructor: true, constructor: { vm, _, args in
            let mark = vm.tempRoots.count
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let byteLen64 = try toIndex64(vm, args.first, errorPrefix: "RangeError: Invalid SharedArrayBuffer length")
            var maxByteLen64: Int64? = nil
            if optIdx >= 0 {
                let opt = vm.tempRoot(at: optIdx)
                if opt.isObject || opt.isClosure {
                    let maxVal = try vm.getPropertyThrowing(opt, atomId: vm.internAtom("maxByteLength"))
                    if !maxVal.isUndefined {
                        let m = try toIndex64(vm, maxVal, errorPrefix: "RangeError: Invalid maxByteLength")
                        if byteLen64 > m {
                            throw VMError.jsException("RangeError: SharedArrayBuffer byteLength exceeds maxByteLength")
                        }
                        maxByteLen64 = m
                    }
                }
            }
            let customProto = try vm.resolveNewTargetPrototype(defaultProtoKind: .sharedArrayBuffer)
            let protoIdx = customProto.map { vm.pushTempRoot(.object($0)) } ?? -1
            guard byteLen64 <= Int64(1 << 27), (maxByteLen64 ?? 0) <= Int64(1 << 27) else {
                throw VMError.jsException("RangeError: Allocation size exceeds maximum supported buffer size")
            }
            let sab = try vm.allocArrayBuffer(byteLength: Int(byteLen64), maxByteLength: maxByteLen64.map { Int($0) }, isShared: true)
            if protoIdx >= 0 {
                let sabIdx = vm.pushTempRoot(sab)
                _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: sabIdx), vm.tempRoot(at: protoIdx))
                return vm.tempRoot(at: sabIdx)
            }
            return sab
        }, prototype: sharedArrayBufferProto)

        try defineAccessorValue(
            on: sabCtor,
            name: "\(JSVM.symPrefix)species",
            getter: abSpeciesGetter,
            setter: nil,
            getterValue: try registerNativeFunction(abSpeciesGetter, name: "get [Symbol.species]", length: 0),
            attrs: [.configurable]
        )
        try defineBuiltin(.object(globalObject), name: "SharedArrayBuffer", value: sabCtor, attrs: .builtinMethod)

        let sabProtoVal = JSValue.object(sharedArrayBufferProto)
        try defineBuiltin(sabProtoVal, name: "constructor", value: sabCtor, attrs: .builtinMethod)
        try defineBuiltin(sabProtoVal, name: JSVM.symToStringTag, value: try allocString("SharedArrayBuffer", oldGen: true), attrs: .builtinMeta)

        let sabByteLengthGetter: NativeFunction = { vm, thisVal, _ in
            let (_, cell) = try requireSharedArrayBuffer(vm, thisVal, method: "get SharedArrayBuffer.prototype.byteLength")
            if (cell.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0,
               let box = vm.heap.externalBufferBox(id: cell.externalId) {
                return .number(Double(box.byteLength))
            }
            return .number(Double(cell.header.extra))
        }
        try defineAccessor(on: sharedArrayBufferProto, name: "byteLength", getter: sabByteLengthGetter, setter: nil, getterValue: try registerNativeFunction(sabByteLengthGetter, name: "get byteLength", length: 0), attrs: [.configurable])

        let sabMaxByteLengthGetter: NativeFunction = { vm, thisVal, _ in
            let (_, cell) = try requireSharedArrayBuffer(vm, thisVal, method: "get SharedArrayBuffer.prototype.maxByteLength")
            if (cell.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0,
               let box = vm.heap.externalBufferBox(id: cell.externalId),
               let m = box.maxByteLength {
                return .number(Double(m))
            }
            return .number(Double(cell.header.extra))
        }
        try defineAccessor(on: sharedArrayBufferProto, name: "maxByteLength", getter: sabMaxByteLengthGetter, setter: nil, getterValue: try registerNativeFunction(sabMaxByteLengthGetter, name: "get maxByteLength", length: 0), attrs: [.configurable])

        let sabGrowableGetter: NativeFunction = { vm, thisVal, _ in
            let (_, cell) = try requireSharedArrayBuffer(vm, thisVal, method: "get SharedArrayBuffer.prototype.growable")
            return .bool((cell.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0)
        }
        try defineAccessor(on: sharedArrayBufferProto, name: "growable", getter: sabGrowableGetter, setter: nil, getterValue: try registerNativeFunction(sabGrowableGetter, name: "get growable", length: 0), attrs: [.configurable])

        try defineBuiltin(sabProtoVal, name: "grow", value: try registerNativeFunction({ vm, thisVal, args in
            let (_, cell0) = try requireSharedArrayBuffer(vm, thisVal, method: "SharedArrayBuffer.prototype.grow")
            guard (cell0.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0 else {
                throw VMError.jsException("TypeError: SharedArrayBuffer is not growable")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let newLen = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid SharedArrayBuffer grow length")
            let curCell = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            guard newLen >= Int(curCell.header.extra) else {
                throw VMError.jsException("RangeError: SharedArrayBuffer cannot shrink")
            }
            try vm.resizeArrayBuffer(vm.tempRoot(at: mark), to: newLen)
            return .undefined
        }, name: "grow", length: 1), attrs: .builtinMethod)

        try defineBuiltin(sabProtoVal, name: "slice", value: try registerNativeFunction({ vm, thisVal, args in
            let (_, cell0) = try requireSharedArrayBuffer(vm, thisVal, method: "SharedArrayBuffer.prototype.slice")
            let mark = vm.pushTempRoot(thisVal)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let eIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len = Int(cell0.header.extra)
            let first = (sIdx >= 0 && !vm.tempRoot(at: sIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: sIdx)), len: len) : 0
            let final = (eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: eIdx)), len: len) : len
            let newLen = max(final - first, 0)
            let ctorProp = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("constructor"))
            let newBufVal: JSValue
            if ctorProp.isUndefined {
                newBufVal = try vm.allocArrayBuffer(byteLength: newLen, isShared: true)
            } else {
                guard ctorProp.isObject || ctorProp.isClosure else {
                    throw VMError.jsException("TypeError: constructor is not an object")
                }
                let species = try vm.getPropertyThrowing(ctorProp, atomId: vm.internAtom("\(JSVM.symPrefix)species"))
                if species.isUndefined || species.isNull {
                    newBufVal = try vm.allocArrayBuffer(byteLength: newLen, isShared: true)
                } else {
                    var argLen = JSValue.number(Double(newLen))
                    newBufVal = try withUnsafePointer(to: &argLen) { p in
                        try vm.constructValue(species, args: UnsafeBufferPointer(start: p, count: 1))
                    }
                }
            }
            let newBufIdx = vm.pushTempRoot(newBufVal)
            let (newPtr, newCell) = try requireSharedArrayBuffer(vm, vm.tempRoot(at: newBufIdx), method: "SharedArrayBuffer.prototype.slice")
            if newPtr == vm.tempRoot(at: mark).asPtr {
                throw VMError.jsException("TypeError: SharedArrayBuffer species returned same SharedArrayBuffer")
            }
            if Int(newCell.header.extra) < newLen {
                throw VMError.jsException("TypeError: SharedArrayBuffer species returned too small SharedArrayBuffer")
            }
            let srcCell = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            let copyCount = min(newLen, max(0, Int(srcCell.header.extra) - first))
            if copyCount > 0, let srcData = srcCell.data, let dstData = newCell.data {
                memcpy(dstData, srcData.advanced(by: first), copyCount)
            }
            return vm.tempRoot(at: newBufIdx)
        }, name: "slice", length: 2), attrs: .builtinMethod)

        // MARK: TypedArray Helpers & %TypedArray% Super-Constructor

        func isBigIntTAKind(_ kind: UInt16) -> Bool {
            UInt32(kind) == CH_TA_BIGINT64 || UInt32(kind) == CH_TA_BIGUINT64
        }

        func readNumericElem(_ data: UnsafeMutablePointer<UInt8>, kind: UInt16, index: Int) -> Double {
            switch UInt32(kind) {
            case CH_TA_UINT8, CH_TA_UINT8_CLAMPED:
                return Double(data[index])
            case CH_TA_INT8:
                return Double(Int8(bitPattern: data[index]))
            case CH_TA_INT16:
                var v: Int16 = 0; memcpy(&v, data.advanced(by: index * 2), 2); return Double(v)
            case CH_TA_UINT16:
                var v: UInt16 = 0; memcpy(&v, data.advanced(by: index * 2), 2); return Double(v)
            case CH_TA_INT32:
                var v: Int32 = 0; memcpy(&v, data.advanced(by: index * 4), 4); return Double(v)
            case CH_TA_UINT32:
                var v: UInt32 = 0; memcpy(&v, data.advanced(by: index * 4), 4); return Double(v)
            case CH_TA_FLOAT32:
                var v: Float = 0; memcpy(&v, data.advanced(by: index * 4), 4); return Double(v)
            case CH_TA_FLOAT64:
                var v: Double = 0; memcpy(&v, data.advanced(by: index * 8), 8); return v
            default:
                return 0.0
            }
        }

        func writeNumericElem(_ data: UnsafeMutablePointer<UInt8>, kind: UInt16, index: Int, num: Double) {
            switch UInt32(kind) {
            case CH_TA_UINT8:
                let u = ch_f64_to_u32(num)
                data[index] = UInt8(truncatingIfNeeded: u)
            case CH_TA_INT8:
                let i = ch_f64_to_i32(num)
                data[index] = UInt8(bitPattern: Int8(truncatingIfNeeded: i))
            case CH_TA_UINT8_CLAMPED:
                let b: UInt8
                if num.isNaN || num <= 0.0 { b = 0 }
                else if num >= 255.0 { b = 255 }
                else {
                    let f = floor(num)
                    let diff = num - f
                    if diff < 0.5 { b = UInt8(f) }
                    else if diff > 0.5 { b = UInt8(f + 1.0) }
                    else { b = (UInt8(f) & 1) != 0 ? UInt8(f + 1.0) : UInt8(f) }
                }
                data[index] = b
            case CH_TA_INT16:
                var v = Int16(truncatingIfNeeded: ch_f64_to_i32(num))
                memcpy(data.advanced(by: index * 2), &v, 2)
            case CH_TA_UINT16:
                var v = UInt16(truncatingIfNeeded: ch_f64_to_u32(num))
                memcpy(data.advanced(by: index * 2), &v, 2)
            case CH_TA_INT32:
                var v = ch_f64_to_i32(num)
                memcpy(data.advanced(by: index * 4), &v, 4)
            case CH_TA_UINT32:
                var v = ch_f64_to_u32(num)
                memcpy(data.advanced(by: index * 4), &v, 4)
            case CH_TA_FLOAT32:
                var v = Float(num)
                memcpy(data.advanced(by: index * 4), &v, 4)
            case CH_TA_FLOAT64:
                var v = num
                memcpy(data.advanced(by: index * 8), &v, 8)
            default:
                break
            }
        }

        func isTypedArrayOutOfBounds(_ vm: JSVM, ptr: HeapPtr32) -> Bool {
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else { return true }
            let abHdr = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChCellHeader.self)
            if (abHdr.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return true }
            if (abHdr.flags & UInt8(CH_FLAG_AB_RESIZABLE)) == 0 { return false }
            let abLen = abHdr.extra
            if ta.byteOffset > abLen { return true }
            if (ta.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) != 0 { return false }
            let elemSize = ch_typed_array_elem_size(ta.header.aux)
            return UInt64(ta.byteOffset) + UInt64(ta.header.extra) * UInt64(elemSize) > UInt64(abLen)
        }

        func validateTypedArray(_ vm: JSVM, _ thisVal: JSValue, method: String, forWrite: Bool = false) throws -> (ptr: HeapPtr32, kind: UInt16, liveLen: Int) {
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method \(method) called on incompatible receiver")
            }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: Method \(method) called on incompatible receiver")
            }
            if isTypedArrayOutOfBounds(vm, ptr: ptr) {
                throw VMError.jsException("TypeError: Cannot perform \(method) on a detached or out-of-bounds TypedArray")
            }
            if forWrite && vm.isTypedArrayImmutable(thisVal) {
                throw VMError.jsException("TypeError: Cannot perform \(method) on a TypedArray backed by an immutable ArrayBuffer")
            }
            let liveLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            return (ptr, hdr.aux, liveLen)
        }

        func readTAElem(_ vm: JSVM, _ taVal: JSValue, kind: UInt16, index: Int) throws -> JSValue {
            guard let ptr = taVal.asPtr, !ptr.isNull else { return .undefined }
            let liveLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            guard index >= 0 && index < liveLen else { return .undefined }
            if isBigIntTAKind(kind) {
                return try vm.readBigIntTypedArrayElement(taVal, index: index)
            }
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else { return .undefined }
            return .number(readNumericElem(data.advanced(by: Int(ta.byteOffset)), kind: kind, index: index))
        }

        func writeTAElem(_ vm: JSVM, _ taIdx: Int, kind: UInt16, index: Int, value: JSValue) throws {
            if isBigIntTAKind(kind) {
                let bi = try vm.toBigIntThrowing(value)
                guard let ptr = vm.tempRoot(at: taIdx).asPtr,
                      index >= 0 && index < Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw)) else { return }
                try vm.writeBigIntTypedArrayElement(vm.tempRoot(at: taIdx), index: index, value: bi)
            } else {
                let num = try vm.toNumberThrowing(value)
                guard let ptr = vm.tempRoot(at: taIdx).asPtr,
                      index >= 0 && index < Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw)) else { return }
                let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
                let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else { return }
                writeNumericElem(data.advanced(by: Int(ta.byteOffset)), kind: kind, index: index, num: num)
            }
        }

        func typedArraySpeciesCreate(_ vm: JSVM, exemplarIdx: Int, kind: UInt16, length: Int) throws -> JSValue {
            let ctorProp = try vm.getPropertyThrowing(vm.tempRoot(at: exemplarIdx), atomId: vm.internAtom("constructor"))
            let newTA: JSValue
            if ctorProp.isUndefined {
                newTA = try vm.allocTypedArray(kind: kind, length: length).typedArray
            } else {
                guard ctorProp.isObject || ctorProp.isClosure else {
                    throw VMError.jsException("TypeError: constructor is not an object")
                }
                let species = try vm.getPropertyThrowing(ctorProp, atomId: vm.internAtom("\(JSVM.symPrefix)species"))
                if species.isUndefined || species.isNull {
                    newTA = try vm.allocTypedArray(kind: kind, length: length).typedArray
                } else {
                    var argLen = JSValue.number(Double(length))
                    newTA = try withUnsafePointer(to: &argLen) { p in
                        try vm.constructValue(species, args: UnsafeBufferPointer(start: p, count: 1))
                    }
                    let (_, newKind, newLen) = try validateTypedArray(vm, newTA, method: "TypedArray species", forWrite: true)
                    if isBigIntTAKind(newKind) != isBigIntTAKind(kind) {
                        throw VMError.jsException("TypeError: TypedArray species has mismatched element type")
                    }
                    if newLen < length {
                        throw VMError.jsException("TypeError: TypedArray species created a too-small TypedArray")
                    }
                }
            }
            return newTA
        }

        let taSuperCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Abstract class TypedArray not directly constructable")
        }, name: "TypedArray", length: 0, isConstructor: true, constructor: { _, _, _ in
            throw VMError.jsException("TypeError: Abstract class TypedArray not directly constructable")
        }, prototype: typedArrayProto)
        self.typedArraySuperCtor = taSuperCtor

        let taSpeciesGetter: NativeFunction = { _, thisVal, _ in thisVal }
        try defineAccessorValue(
            on: taSuperCtor,
            name: "\(JSVM.symPrefix)species",
            getter: taSpeciesGetter,
            setter: nil,
            getterValue: try registerNativeFunction(taSpeciesGetter, name: "get [Symbol.species]", length: 0),
            attrs: [.configurable]
        )

        try defineBuiltin(taSuperCtor, name: "of", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            var lenVal = JSValue.number(Double(argRoots.count))
            let newTA = try withUnsafePointer(to: &lenVal) { p in
                try vm.constructValue(vm.tempRoot(at: mark), args: UnsafeBufferPointer(start: p, count: 1))
            }
            let newIdx = vm.pushTempRoot(newTA)
            let (_, _, newLen) = try validateTypedArray(vm, vm.tempRoot(at: newIdx), method: "TypedArray.of", forWrite: true)
            if newLen < argRoots.count {
                throw VMError.jsException("TypeError: Derived TypedArray constructor created too small a TypedArray")
            }
            for (i, r) in argRoots.enumerated() {
                try vm.setProperty(vm.tempRoot(at: newIdx), atomId: vm.internAtom(String(i)), value: vm.tempRoot(at: r), strict: true)
            }
            return vm.tempRoot(at: newIdx)
        }, name: "of", length: 0), attrs: .builtinMethod)

        try defineBuiltin(taSuperCtor, name: "from", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let srcIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let mapIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let hasMap = mapIdx >= 0 && !vm.tempRoot(at: mapIdx).isUndefined
            if hasMap {
                let m = vm.tempRoot(at: mapIdx)
                guard m.isClosure || vm.isNativeFunction(m) else {
                    throw VMError.jsException("TypeError: TypedArray.from mapfn is not a function")
                }
            }
            guard srcIdx >= 0, !vm.tempRoot(at: srcIdx).isNull, !vm.tempRoot(at: srcIdx).isUndefined else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let iterSym = vm.internAtom("\(JSVM.symPrefix)iterator")
            let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: iterSym)
            if !iterMethod.isUndefined && !iterMethod.isNull {
                guard iterMethod.isClosure || vm.isNativeFunction(iterMethod) else {
                    throw VMError.jsException("TypeError: Source is not iterable")
                }
                // The method can be a closure in the nursery, and the array allocation can run a GC.
                let iterMethodIdx = vm.pushTempRoot(iterMethod)
                let collected = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let colIdx = vm.pushTempRoot(collected)
                let iter = try vm.call(vm.tempRoot(at: iterMethodIdx), thisVal: vm.tempRoot(at: srcIdx), args: [])
                let iterIdx = vm.pushTempRoot(iter)
                let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: iterIdx), atomId: vm.internAtom("next"))
                let nextIdx = vm.pushTempRoot(nextFn)
                while true {
                    let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: iterIdx), args: [])
                    let sIdx = vm.pushTempRoot(step)
                    let done = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("done"))
                    if vm.isTruthy(done) { vm.popTempRoots(to: sIdx); break }
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("value"))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: colIdx), element: v)
                    vm.popTempRoots(to: sIdx)
                }
                vm.popTempRoots(to: iterIdx)
                let count = vm.getArrayLikeLength(vm.tempRoot(at: colIdx))
                var lenVal = JSValue.number(Double(count))
                let newTA = try withUnsafePointer(to: &lenVal) { p in
                    try vm.constructValue(vm.tempRoot(at: mark), args: UnsafeBufferPointer(start: p, count: 1))
                }
                let newIdx = vm.pushTempRoot(newTA)
                let (_, _, newLen) = try validateTypedArray(vm, vm.tempRoot(at: newIdx), method: "TypedArray.from", forWrite: true)
                if newLen < count {
                    throw VMError.jsException("TypeError: Derived TypedArray constructor created too small a TypedArray")
                }
                for i in 0..<count {
                    var val = vm.getIndexedElement(vm.tempRoot(at: colIdx), index: i)
                    if hasMap {
                        val = try vm.call(vm.tempRoot(at: mapIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [val, .number(Double(i))])
                    }
                    try vm.setProperty(vm.tempRoot(at: newIdx), atomId: vm.internAtom(String(i)), value: val, strict: true)
                }
                return vm.tempRoot(at: newIdx)
            } else {
                let count = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: srcIdx))
                var lenVal = JSValue.number(Double(count))
                let newTA = try withUnsafePointer(to: &lenVal) { p in
                    try vm.constructValue(vm.tempRoot(at: mark), args: UnsafeBufferPointer(start: p, count: 1))
                }
                let newIdx = vm.pushTempRoot(newTA)
                let (_, _, newLen) = try validateTypedArray(vm, vm.tempRoot(at: newIdx), method: "TypedArray.from", forWrite: true)
                if newLen < count {
                    throw VMError.jsException("TypeError: Derived TypedArray constructor created too small a TypedArray")
                }
                for i in 0..<count {
                    var val = try vm.getIndexedElementThrowing(vm.tempRoot(at: srcIdx), index: Int64(i))
                    if hasMap {
                        val = try vm.call(vm.tempRoot(at: mapIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [val, .number(Double(i))])
                    }
                    try vm.setProperty(vm.tempRoot(at: newIdx), atomId: vm.internAtom(String(i)), value: val, strict: true)
                }
                return vm.tempRoot(at: newIdx)
            }
        }, name: "from", length: 1), attrs: .builtinMethod)

        func constructTypedArray(_ vm: JSVM, kind: UInt16, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
            let elemSize = Int(ch_typed_array_elem_size(kind))
            guard let first = args.first, !first.isUndefined else {
                return try vm.allocTypedArray(kind: kind, length: 0).typedArray
            }
            if first.isObject || first.isClosure {
                if first.isObject, let ptr = first.asPtr, !ptr.isNull {
                    let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                    if UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER {
                        let mark = vm.pushTempRoot(first)
                        let offIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
                        let lenIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
                        defer { vm.popTempRoots(to: mark) }
                        let byteOffset = (offIdx >= 0 && !vm.tempRoot(at: offIdx).isUndefined) ? try toIndex(vm, vm.tempRoot(at: offIdx), errorPrefix: "RangeError: Invalid typed array byteOffset") : 0
                        guard byteOffset % elemSize == 0 else {
                            throw VMError.jsException("RangeError: Start offset of TypedArray should be a multiple of \(elemSize)")
                        }
                        let hasExplicitLen = (lenIdx >= 0 && !vm.tempRoot(at: lenIdx).isUndefined)
                        let explicitCount = hasExplicitLen ? try toIndex(vm, vm.tempRoot(at: lenIdx), errorPrefix: "RangeError: Invalid typed array length") : 0
                        let ab0 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
                        if (ab0.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                            throw VMError.jsException("TypeError: Cannot construct TypedArray on a detached ArrayBuffer")
                        }
                        let totalBytes = Int(ab0.header.extra)
                        let isResizable = (ab0.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0
                        guard byteOffset <= totalBytes else {
                            throw VMError.jsException("RangeError: Start offset is outside the bounds of the buffer")
                        }
                        let count: Int
                        var autoLenFlag: UInt8 = 0
                        if hasExplicitLen {
                            guard byteOffset + explicitCount * elemSize <= totalBytes else {
                                throw VMError.jsException("RangeError: Invalid typed array length")
                            }
                            count = explicitCount
                        } else if isResizable {
                            autoLenFlag = UInt8(CH_FLAG_VIEW_AUTO_LEN)
                            count = 0
                        } else {
                            guard (totalBytes - byteOffset) % elemSize == 0 else {
                                throw VMError.jsException("RangeError: Byte length is not a multiple of element size")
                            }
                            count = (totalBytes - byteOffset) / elemSize
                        }
                        vm.syncFromC()
                        let taPtr = try vm.heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: vm)
                        vm.syncToC()
                        let movedAb = vm.tempRoot(at: mark).asPtr!
                        let isOld = !vm.heap.isInNursery(taPtr.raw)
                        let ta = vm.heap.rawPtr(taPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
                        ta.pointee.header = ChCellHeader(
                            kind: UInt8(CH_CELL_TYPED_ARRAY),
                            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | autoLenFlag,
                            aux: kind,
                            extra: UInt32(count)
                        )
                        ta.pointee.buffer = movedAb.raw
                        ta.pointee.byteOffset = UInt32(byteOffset)
                        vm.heap.writeBarrier(container: taPtr.raw, stored: .object(movedAb))
                        return .object(taPtr)
                    }
                    if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
                        let mark = vm.pushTempRoot(first)
                        defer { vm.popTempRoots(to: mark) }
                        let (_, srcKind, srcLen) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray constructor")
                        if isBigIntTAKind(srcKind) != isBigIntTAKind(kind) {
                            throw VMError.jsException("TypeError: Cannot mix BigInt and other types in TypedArray constructor")
                        }
                        let (taVal, abVal) = try vm.allocTypedArray(kind: kind, length: srcLen)
                        let taIdx = vm.pushTempRoot(taVal)
                        let abIdx = vm.pushTempRoot(abVal)
                        if srcLen > 0 {
                            if srcKind == kind {
                                let srcTa = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
                                let srcAb = vm.heap.rawPtr(HeapPtr32(unchecked: srcTa.buffer)).load(as: ChArrayBufferCell.self)
                                let dstAb = vm.heap.rawPtr(vm.tempRoot(at: abIdx).asPtr!).load(as: ChArrayBufferCell.self)
                                if let sp = srcAb.data, let dp = dstAb.data {
                                    memcpy(dp, sp.advanced(by: Int(srcTa.byteOffset)), srcLen * elemSize)
                                }
                            } else {
                                for i in 0..<srcLen {
                                    let el = try readTAElem(vm, vm.tempRoot(at: mark), kind: srcKind, index: i)
                                    try writeTAElem(vm, taIdx, kind: kind, index: i, value: el)
                                }
                            }
                        }
                        return vm.tempRoot(at: taIdx)
                    }
                }
                // Generic object: check Symbol.iterator first, then array-like
                let mark = vm.pushTempRoot(first)
                defer { vm.popTempRoots(to: mark) }
                let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("\(JSVM.symPrefix)iterator"))
                if !iterMethod.isUndefined && !iterMethod.isNull {
                    guard iterMethod.isClosure || vm.isNativeFunction(iterMethod) else {
                        throw VMError.jsException("TypeError: Object is not iterable")
                    }
                    // The method can be a closure in the nursery, and the array allocation can run a GC.
                    let iterMethodIdx = vm.pushTempRoot(iterMethod)
                    let items = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let itemsIdx = vm.pushTempRoot(items)
                    let iter = try vm.call(vm.tempRoot(at: iterMethodIdx), thisVal: vm.tempRoot(at: mark), args: [])
                    let iterIdx = vm.pushTempRoot(iter)
                    let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: iterIdx), atomId: vm.internAtom("next"))
                    let nextIdx = vm.pushTempRoot(nextFn)
                    while true {
                        let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: iterIdx), args: [])
                        let sIdx = vm.pushTempRoot(step)
                        let done = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("done"))
                        if vm.isTruthy(done) { vm.popTempRoots(to: sIdx); break }
                        let v = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("value"))
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: itemsIdx), element: v)
                        vm.popTempRoots(to: sIdx)
                    }
                    vm.popTempRoots(to: iterIdx)
                    let len = vm.getArrayLikeLength(vm.tempRoot(at: itemsIdx))
                    let (taVal, _) = try vm.allocTypedArray(kind: kind, length: len)
                    let taIdx = vm.pushTempRoot(taVal)
                    for i in 0..<len {
                        let el = vm.getIndexedElement(vm.tempRoot(at: itemsIdx), index: i)
                        try writeTAElem(vm, taIdx, kind: kind, index: i, value: el)
                    }
                    return vm.tempRoot(at: taIdx)
                }
                let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
                guard len64 >= 0 && len64 <= (1 << 26) else {
                    throw VMError.jsException("RangeError: Invalid typed array length")
                }
                let len = Int(len64)
                let (taVal, _) = try vm.allocTypedArray(kind: kind, length: len)
                let taIdx = vm.pushTempRoot(taVal)
                for i in 0..<len {
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                    try writeTAElem(vm, taIdx, kind: kind, index: i, value: elem)
                }
                return vm.tempRoot(at: taIdx)
            }
            let len = try toIndex(vm, first, errorPrefix: "RangeError: Invalid typed array length")
            return try vm.allocTypedArray(kind: kind, length: len).typedArray
        }

        // Install all 11 TypedArray constructors inheriting [[Prototype]] from %TypedArray%
        let taSpecs: [(name: String, kind: UInt16, proto: HeapPtr32)] = [
            ("Int8Array", UInt16(CH_TA_INT8), int8ArrayProto),
            ("Uint8Array", UInt16(CH_TA_UINT8), uint8ArrayProto),
            ("Uint8ClampedArray", UInt16(CH_TA_UINT8_CLAMPED), uint8ClampedArrayProto),
            ("Int16Array", UInt16(CH_TA_INT16), int16ArrayProto),
            ("Uint16Array", UInt16(CH_TA_UINT16), uint16ArrayProto),
            ("Int32Array", UInt16(CH_TA_INT32), int32ArrayProto),
            ("Uint32Array", UInt16(CH_TA_UINT32), uint32ArrayProto),
            ("Float32Array", UInt16(CH_TA_FLOAT32), float32ArrayProto),
            ("Float64Array", UInt16(CH_TA_FLOAT64), float64ArrayProto),
            ("BigInt64Array", UInt16(CH_TA_BIGINT64), bigInt64ArrayProto),
            ("BigUint64Array", UInt16(CH_TA_BIGUINT64), bigUint64ArrayProto),
        ]
        for spec in taSpecs {
            let elemSize = Double(ch_typed_array_elem_size(spec.kind))
            let ctor = try registerNativeFunction({ _, _, _ in
                throw VMError.jsException("TypeError: Constructor \(spec.name) requires 'new'")
            }, name: spec.name, length: 3, isConstructor: true, constructor: { vm, _, args in
                try constructTypedArray(vm, kind: spec.kind, args: args)
            }, prototype: spec.proto)
            if let ctorPtr = ctor.asPtr {
                let ctorId = heap.rawPtr(ctorPtr).load(as: ChCellHeader.self).extra
                setNativeFnCustomProto(ctorId, taSuperCtor)
            }
            try defineBuiltin(ctor, name: "BYTES_PER_ELEMENT", value: .number(elemSize), attrs: [])
            try defineBuiltin(.object(spec.proto), name: "constructor", value: ctor, attrs: .builtinMethod)
            try defineBuiltin(.object(spec.proto), name: "BYTES_PER_ELEMENT", value: .number(elemSize), attrs: [])
            if spec.kind == UInt16(CH_TA_UINT8) {
                try installUint8ArrayBase64Hex(uint8Ctor: ctor)
            }
            try defineBuiltin(.object(globalObject), name: spec.name, value: ctor, attrs: .builtinMethod)
        }

        // %TypedArray%.prototype getters (byteLength, byteOffset, length, buffer, [Symbol.toStringTag])
        let taProtoVal = JSValue.object(typedArrayProto)
        try defineBuiltin(taProtoVal, name: "constructor", value: taSuperCtor, attrs: .builtinMethod)

        let taByteLengthGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.byteLength called on incompatible receiver")
            }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.byteLength called on incompatible receiver")
            }
            let liveLen = ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw)
            return .number(Double(liveLen * ch_typed_array_elem_size(hdr.aux)))
        }
        try defineAccessor(on: typedArrayProto, name: "byteLength", getter: taByteLengthGetter, setter: nil, getterValue: try registerNativeFunction(taByteLengthGetter, name: "get byteLength", length: 0), attrs: [.configurable])

        let taByteOffsetGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.byteOffset called on incompatible receiver")
            }
            let raw = vm.heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.byteOffset called on incompatible receiver")
            }
            if isTypedArrayOutOfBounds(vm, ptr: ptr) { return .number(0) }
            let ta = raw.load(as: ChTypedArrayCell.self)
            return .number(Double(ta.byteOffset))
        }
        try defineAccessor(on: typedArrayProto, name: "byteOffset", getter: taByteOffsetGetter, setter: nil, getterValue: try registerNativeFunction(taByteOffsetGetter, name: "get byteOffset", length: 0), attrs: [.configurable])

        let taLengthGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.length called on incompatible receiver")
            }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.length called on incompatible receiver")
            }
            return .number(Double(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw)))
        }
        try defineAccessor(on: typedArrayProto, name: "length", getter: taLengthGetter, setter: nil, getterValue: try registerNativeFunction(taLengthGetter, name: "get length", length: 0), attrs: [.configurable])

        let taBufferGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.buffer called on incompatible receiver")
            }
            let raw = vm.heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.buffer called on incompatible receiver")
            }
            let ta = raw.load(as: ChTypedArrayCell.self)
            return ta.buffer != 0 ? .object(HeapPtr32(unchecked: ta.buffer)) : .undefined
        }
        try defineAccessor(on: typedArrayProto, name: "buffer", getter: taBufferGetter, setter: nil, getterValue: try registerNativeFunction(taBufferGetter, name: "get buffer", length: 0), attrs: [.configurable])

        // Critical for ExpoModulesJSI TypedArrayKind detection!
        let taTagGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else { return .undefined }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else { return .undefined }
            return try vm.allocString(Self.typedArrayKindName(hdr.aux))
        }
        try defineAccessor(
            on: typedArrayProto,
            name: JSVM.symToStringTag,
            getter: taTagGetter,
            setter: nil,
            getterValue: try registerNativeFunction(taTagGetter, name: "get [Symbol.toStringTag]", length: 0),
            attrs: [.configurable]
        )

        // %TypedArray%.prototype methods
        try defineBuiltin(taProtoVal, name: "at", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let iIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.at")
            let d = iIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: iIdx)) : 0.0
            let rel = d.isNaN ? 0 : (!d.isFinite ? (d < 0 ? -len - 1 : len) : Int(max(Double(-len - 1), min(Double(len), trunc(d)))))
            let k = rel >= 0 ? rel : len + rel
            guard k >= 0 && k < len else { return .undefined }
            return try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: k)
        }, name: "at", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "fill", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let vIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let sIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let eIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.fill", forWrite: true)
            let isBigInt = isBigIntTAKind(kind)
            let fillBigInt: JSValue = isBigInt ? try vm.toBigIntThrowing(vIdx >= 0 ? vm.tempRoot(at: vIdx) : .undefined) : .undefined
            let biIdx = isBigInt ? vm.pushTempRoot(fillBigInt) : -1
            let fillNum: Double = isBigInt ? 0.0 : (vIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: vIdx)) : Double.nan)
            let start = (sIdx >= 0 && !vm.tempRoot(at: sIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: sIdx)), len: len) : 0
            let end = (eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: eIdx)), len: len) : len
            let (_, _, curLen) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.fill")
            let actualEnd = min(end, curLen)
            if start >= actualEnd { return vm.tempRoot(at: mark) }
            if isBigInt {
                let bi = vm.tempRoot(at: biIdx)
                for i in start..<actualEnd {
                    try vm.writeBigIntTypedArrayElement(vm.tempRoot(at: mark), index: i, value: bi)
                }
                return vm.tempRoot(at: mark)
            }
            let ta = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else {
                throw VMError.jsException("TypeError: Cannot perform TypedArray.prototype.fill on a detached ArrayBuffer")
            }
            let base = data.advanced(by: Int(ta.byteOffset))
            if UInt32(kind) == CH_TA_UINT8 {
                memset(base.advanced(by: start), Int32(ch_f64_to_u32(fillNum) & 0xff), actualEnd - start)
            } else {
                for i in start..<actualEnd { writeNumericElem(base, kind: kind, index: i, num: fillNum) }
            }
            return vm.tempRoot(at: mark)
        }, name: "fill", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "copyWithin", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let tIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let sIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let eIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.copyWithin", forWrite: true)
            let to = tIdx >= 0 ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: tIdx)), len: len) : 0
            let from = sIdx >= 0 ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: sIdx)), len: len) : 0
            let final = (eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: eIdx)), len: len) : len
            let count = min(final - from, len - to)
            if count > 0 {
                let (_, _, curLen) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.copyWithin")
                let clamped = min(count, min(curLen - from, curLen - to))
                if clamped > 0 {
                    let ta = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
                    let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                    let elemSize = Int(ch_typed_array_elem_size(kind))
                    if let data = ab.data {
                        let base = data.advanced(by: Int(ta.byteOffset))
                        memmove(base.advanced(by: to * elemSize), base.advanced(by: from * elemSize), clamped * elemSize)
                    }
                }
            }
            return vm.tempRoot(at: mark)
        }, name: "copyWithin", length: 2), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "subarray", value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject, let ptr0 = thisVal.asPtr, !ptr0.isNull,
                  UInt32(vm.heap.rawPtr(ptr0).load(as: ChCellHeader.self).kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: TypedArray.prototype.subarray called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let bIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let eIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let ta0 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
            let kind = ta0.header.aux
            let elemSize = Int(ch_typed_array_elem_size(kind))
            let srcLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, vm.tempRoot(at: mark).asPtr!.raw))
            let begin = (bIdx >= 0 && !vm.tempRoot(at: bIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: bIdx)), len: srcLen) : 0
            let isEndUndef = (eIdx < 0 || vm.tempRoot(at: eIdx).isUndefined)
            let end = isEndUndef ? srcLen : clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: eIdx)), len: srcLen)
            let newLen = max(0, end - begin)
            let taCur = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
            let newByteOff = Int(taCur.byteOffset) + begin * elemSize
            let isAutoLen = isEndUndef && ((taCur.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) != 0)
            let bufIdx = vm.pushTempRoot(.object(HeapPtr32(unchecked: taCur.buffer)))
            // SpeciesConstructor check
            let ctorProp = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("constructor"))
            if !ctorProp.isUndefined {
                guard ctorProp.isObject || ctorProp.isClosure else {
                    throw VMError.jsException("TypeError: constructor is not an object")
                }
                let species = try vm.getPropertyThrowing(ctorProp, atomId: vm.internAtom("\(JSVM.symPrefix)species"))
                if !species.isUndefined && !species.isNull {
                    var callArgs: [JSValue] = [vm.tempRoot(at: bufIdx), .number(Double(newByteOff))]
                    if !isAutoLen { callArgs.append(.number(Double(newLen))) }
                    let created = try callArgs.withUnsafeBufferPointer { buf in
                        try vm.constructValue(species, args: buf)
                    }
                    let (_, newKind, _) = try validateTypedArray(vm, created, method: "TypedArray.prototype.subarray")
                    if isBigIntTAKind(newKind) != isBigIntTAKind(kind) {
                        throw VMError.jsException("TypeError: TypedArray species has mismatched element type")
                    }
                    return created
                }
            }
            vm.syncFromC()
            let newPtr = try vm.heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: vm)
            vm.syncToC()
            let movedBuf = vm.tempRoot(at: bufIdx).asPtr!
            let isOld = !vm.heap.isInNursery(newPtr.raw)
            let dst = vm.heap.rawPtr(newPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
            dst.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_TYPED_ARRAY),
                flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | (isAutoLen ? UInt8(CH_FLAG_VIEW_AUTO_LEN) : 0),
                aux: kind,
                extra: isAutoLen ? 0 : UInt32(newLen)
            )
            dst.pointee.buffer = movedBuf.raw
            dst.pointee.byteOffset = UInt32(newByteOff)
            vm.heap.writeBarrier(container: newPtr.raw, stored: .object(movedBuf))
            return .object(newPtr)
        }, name: "subarray", length: 2), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "set", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let srcIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let offIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            guard thisVal.isObject, let ptr0 = thisVal.asPtr, !ptr0.isNull,
                  UInt32(vm.heap.rawPtr(ptr0).load(as: ChCellHeader.self).kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: TypedArray.prototype.set called on incompatible receiver")
            }
            if vm.isTypedArrayImmutable(vm.tempRoot(at: mark)) {
                throw VMError.jsException("TypeError: Cannot modify a TypedArray backed by an immutable ArrayBuffer")
            }
            let targetOffsetD = (offIdx >= 0 && !vm.tempRoot(at: offIdx).isUndefined) ? try vm.toNumberThrowing(vm.tempRoot(at: offIdx)) : 0.0
            let targetOffsetT = targetOffsetD.isNaN ? 0.0 : trunc(targetOffsetD)
            if targetOffsetT < 0.0 {
                throw VMError.jsException("RangeError: offset is out of bounds")
            }
            let (_, kind, dstLen) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.set", forWrite: true)
            guard srcIdx >= 0, !vm.tempRoot(at: srcIdx).isNull, !vm.tempRoot(at: srcIdx).isUndefined else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let srcVal = vm.tempRoot(at: srcIdx)
            if srcVal.isObject, let sPtr = srcVal.asPtr, !sPtr.isNull,
               UInt32(vm.heap.rawPtr(sPtr).load(as: ChCellHeader.self).kind) == CH_CELL_TYPED_ARRAY {
                let (_, srcKind, srcLen) = try validateTypedArray(vm, srcVal, method: "TypedArray.prototype.set")
                if !targetOffsetT.isFinite || targetOffsetT + Double(srcLen) > Double(dstLen) {
                    throw VMError.jsException("RangeError: offset is out of bounds")
                }
                if isBigIntTAKind(srcKind) != isBigIntTAKind(kind) {
                    throw VMError.jsException("TypeError: Cannot mix BigInt and other types in TypedArray.prototype.set")
                }
                let offset = Int(targetOffsetT)
                if srcLen == 0 { return .undefined }
                let dstTa = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
                let srcTa = vm.heap.rawPtr(vm.tempRoot(at: srcIdx).asPtr!).load(as: ChTypedArrayCell.self)
                let elemSize = Int(ch_typed_array_elem_size(kind))
                if srcKind == kind {
                    let dstAb = vm.heap.rawPtr(HeapPtr32(unchecked: dstTa.buffer)).load(as: ChArrayBufferCell.self)
                    let srcAb = vm.heap.rawPtr(HeapPtr32(unchecked: srcTa.buffer)).load(as: ChArrayBufferCell.self)
                    if let dp = dstAb.data, let sp = srcAb.data {
                        memmove(dp.advanced(by: Int(dstTa.byteOffset) + offset * elemSize), sp.advanced(by: Int(srcTa.byteOffset)), srcLen * elemSize)
                    }
                    return .undefined
                }
                // Snapshot source elements first to handle overlapping buffers cleanly
                var vals: [JSValue] = []
                vals.reserveCapacity(srcLen)
                let snapMark = vm.tempRoots.count
                for i in 0..<srcLen {
                    let el = try readTAElem(vm, vm.tempRoot(at: srcIdx), kind: srcKind, index: i)
                    _ = vm.pushTempRoot(el)
                    vals.append(el)
                }
                for i in 0..<srcLen {
                    try writeTAElem(vm, mark, kind: kind, index: offset + i, value: vm.tempRoot(at: snapMark + i))
                }
                vm.popTempRoots(to: snapMark)
                return .undefined
            }
            let srcLen64 = try vm.getArrayLikeLength64Throwing(srcVal)
            if !targetOffsetT.isFinite || targetOffsetT + Double(srcLen64) > Double(dstLen) {
                throw VMError.jsException("RangeError: offset is out of bounds")
            }
            let offset = Int(targetOffsetT)
            let srcLen = Int(srcLen64)
            for i in 0..<srcLen {
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: srcIdx), index: Int64(i))
                try writeTAElem(vm, mark, kind: kind, index: offset + i, value: elem)
            }
            return .undefined
        }, name: "set", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "slice", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let eIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.slice")
            let begin = (sIdx >= 0 && !vm.tempRoot(at: sIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: sIdx)), len: len) : 0
            let end = (eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined) ? clampRelative(try vm.toNumberThrowing(vm.tempRoot(at: eIdx)), len: len) : len
            let count = max(0, end - begin)
            let newTA = try typedArraySpeciesCreate(vm, exemplarIdx: mark, kind: kind, length: count)
            let newIdx = vm.pushTempRoot(newTA)
            if count > 0 {
                let (_, _, curSrcLen) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.slice")
                let copyCount = min(count, max(0, curSrcLen - begin))
                let dstTa = vm.heap.rawPtr(vm.tempRoot(at: newIdx).asPtr!).load(as: ChTypedArrayCell.self)
                let srcTa = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
                let dstKind = dstTa.header.aux
                if dstKind == kind {
                    let elemSize = Int(ch_typed_array_elem_size(kind))
                    let srcAb = vm.heap.rawPtr(HeapPtr32(unchecked: srcTa.buffer)).load(as: ChArrayBufferCell.self)
                    let dstAb = vm.heap.rawPtr(HeapPtr32(unchecked: dstTa.buffer)).load(as: ChArrayBufferCell.self)
                    if copyCount > 0, let sp = srcAb.data, let dp = dstAb.data {
                        let dstOff = Int(dstTa.byteOffset)
                        let srcOff = Int(srcTa.byteOffset) + begin * elemSize
                        let byteCount = copyCount * elemSize
                        if dstTa.buffer == srcTa.buffer && dstOff > srcOff && dstOff < srcOff + byteCount {
                            // ECMA-262 23.2.3.26 step 17: forward byte-by-byte copy when species shares buffer
                            for b in 0..<byteCount {
                                dp[dstOff + b] = sp[srcOff + b]
                            }
                        } else {
                            memmove(dp.advanced(by: dstOff), sp.advanced(by: srcOff), byteCount)
                        }
                    }
                } else {
                    for i in 0..<copyCount {
                        let el = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: begin + i)
                        try writeTAElem(vm, newIdx, kind: dstKind, index: i, value: el)
                    }
                }
            }
            return vm.tempRoot(at: newIdx)
        }, name: "slice", length: 2), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "forEach", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.forEach")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.forEach callback is not a function")
            }
            for i in 0..<len {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                _ = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
            }
            return .undefined
        }, name: "forEach", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "map", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.map")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.map callback is not a function")
            }
            let outTA = try typedArraySpeciesCreate(vm, exemplarIdx: mark, kind: kind, length: len)
            let outIdx = vm.pushTempRoot(outTA)
            let outKind = vm.heap.rawPtr(vm.tempRoot(at: outIdx).asPtr!).load(as: ChCellHeader.self).aux
            for i in 0..<len {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let mapped = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                try writeTAElem(vm, outIdx, kind: outKind, index: i, value: mapped)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "map", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "filter", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.filter")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.filter callback is not a function")
            }
            let kept = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let keptIdx = vm.pushTempRoot(kept)
            for i in 0..<len {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let eIdx = vm.pushTempRoot(elem)
                let keep = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: eIdx), .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isTruthy(keep) {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: keptIdx), element: vm.tempRoot(at: eIdx))
                }
                vm.popTempRoots(to: eIdx)
            }
            let count = vm.getArrayLikeLength(vm.tempRoot(at: keptIdx))
            let outTA = try typedArraySpeciesCreate(vm, exemplarIdx: mark, kind: kind, length: count)
            let outIdx = vm.pushTempRoot(outTA)
            let outKind = vm.heap.rawPtr(vm.tempRoot(at: outIdx).asPtr!).load(as: ChCellHeader.self).aux
            for i in 0..<count {
                let el = vm.getIndexedElement(vm.tempRoot(at: keptIdx), index: i)
                try writeTAElem(vm, outIdx, kind: outKind, index: i, value: el)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "filter", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "every", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.every")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.every callback is not a function")
            }
            for i in 0..<len {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if !vm.isTruthy(res) { return .bool(false) }
            }
            return .bool(true)
        }, name: "every", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "some", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.some")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.some callback is not a function")
            }
            for i in 0..<len {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isTruthy(res) { return .bool(true) }
            }
            return .bool(false)
        }, name: "some", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "find", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.find")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.find predicate is not a function")
            }
            for i in 0..<len {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let eIdx = vm.pushTempRoot(elem)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: eIdx), .number(Double(i)), vm.tempRoot(at: mark)])
                let saved = vm.tempRoot(at: eIdx)
                vm.popTempRoots(to: eIdx)
                if vm.isTruthy(res) { return saved }
            }
            return .undefined
        }, name: "find", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "findIndex", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.findIndex")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.findIndex predicate is not a function")
            }
            for i in 0..<len {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isTruthy(res) { return .number(Double(i)) }
            }
            return .number(-1)
        }, name: "findIndex", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "findLast", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.findLast")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.findLast predicate is not a function")
            }
            for i in stride(from: len - 1, through: 0, by: -1) {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let eIdx = vm.pushTempRoot(elem)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: eIdx), .number(Double(i)), vm.tempRoot(at: mark)])
                let saved = vm.tempRoot(at: eIdx)
                vm.popTempRoots(to: eIdx)
                if vm.isTruthy(res) { return saved }
            }
            return .undefined
        }, name: "findLast", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "findLastIndex", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.findLastIndex")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.findLastIndex predicate is not a function")
            }
            for i in stride(from: len - 1, through: 0, by: -1) {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isTruthy(res) { return .number(Double(i)) }
            }
            return .number(-1)
        }, name: "findLastIndex", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "reduce", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let initIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.reduce")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.reduce callback is not a function")
            }
            if len == 0 && initIdx < 0 {
                throw VMError.jsException("TypeError: Reduce of empty array with no initial value")
            }
            var start = 0
            let accVal: JSValue
            if initIdx >= 0 {
                accVal = vm.tempRoot(at: initIdx)
            } else {
                accVal = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: 0)
                start = 1
            }
            let accIdx = vm.pushTempRoot(accVal)
            for i in start..<len {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let next = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: accIdx), elem, .number(Double(i)), vm.tempRoot(at: mark)])
                vm.tempRoots[accIdx] = next
            }
            return vm.tempRoot(at: accIdx)
        }, name: "reduce", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "reduceRight", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let initIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.reduceRight")
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: TypedArray.prototype.reduceRight callback is not a function")
            }
            if len == 0 && initIdx < 0 {
                throw VMError.jsException("TypeError: Reduce of empty array with no initial value")
            }
            var start = len - 1
            let accVal: JSValue
            if initIdx >= 0 {
                accVal = vm.tempRoot(at: initIdx)
            } else {
                accVal = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: len - 1)
                start = len - 2
            }
            let accIdx = vm.pushTempRoot(accVal)
            var i = start
            while i >= 0 {
                let elem = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                let next = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: accIdx), elem, .number(Double(i)), vm.tempRoot(at: mark)])
                vm.tempRoots[accIdx] = next
                i -= 1
            }
            return vm.tempRoot(at: accIdx)
        }, name: "reduceRight", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "indexOf", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let fIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.indexOf")
            if len == 0 { return .number(-1) }
            let fromD = (fIdx >= 0 && !vm.tempRoot(at: fIdx).isUndefined) ? try vm.toNumberThrowing(vm.tempRoot(at: fIdx)) : 0.0
            let from = clampRelative(fromD, len: len)
            if from >= len { return .number(-1) }
            let search = sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined
            for i in from..<len {
                let el = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                if !el.isUndefined && vm.strictEqual(el, sIdx >= 0 ? vm.tempRoot(at: sIdx) : search) {
                    return .number(Double(i))
                }
            }
            return .number(-1)
        }, name: "indexOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "lastIndexOf", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let fIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.lastIndexOf")
            if len == 0 { return .number(-1) }
            let from: Int
            if fIdx >= 0 {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: fIdx))
                if d.isNaN { from = 0 }
                else if !d.isFinite { from = d < 0 ? -1 : len - 1 }
                else {
                    let t = trunc(d)
                    from = t >= 0 ? min(Int(t), len - 1) : len + Int(t)
                }
            } else {
                from = len - 1
            }
            if from < 0 { return .number(-1) }
            let search = sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined
            for i in stride(from: from, through: 0, by: -1) {
                let el = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                if !el.isUndefined && vm.strictEqual(el, sIdx >= 0 ? vm.tempRoot(at: sIdx) : search) {
                    return .number(Double(i))
                }
            }
            return .number(-1)
        }, name: "lastIndexOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "includes", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let fIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.includes")
            if len == 0 { return .bool(false) }
            let fromD = (fIdx >= 0 && !vm.tempRoot(at: fIdx).isUndefined) ? try vm.toNumberThrowing(vm.tempRoot(at: fIdx)) : 0.0
            let from = clampRelative(fromD, len: len)
            if from >= len { return .bool(false) }
            let search = sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined
            for i in from..<len {
                let el = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                if vm.sameValueZero(el, sIdx >= 0 ? vm.tempRoot(at: sIdx) : search) {
                    return .bool(true)
                }
            }
            return .bool(false)
        }, name: "includes", length: 1), attrs: .builtinMethod)

        func reverseTypedArrayInPlace(_ vm: JSVM, ptr: HeapPtr32, kind: UInt16, len: Int) {
            guard len > 1 else { return }
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else { return }
            let elemSize = Int(ch_typed_array_elem_size(kind))
            let base = data.advanced(by: Int(ta.byteOffset))
            var tmp: UInt64 = 0
            var lo = 0, hi = len - 1
            while lo < hi {
                let pLo = base.advanced(by: lo * elemSize)
                let pHi = base.advanced(by: hi * elemSize)
                memcpy(&tmp, pLo, elemSize)
                memcpy(pLo, pHi, elemSize)
                memcpy(pHi, &tmp, elemSize)
                lo += 1; hi -= 1
            }
        }

        try defineBuiltin(taProtoVal, name: "reverse", value: try registerNativeFunction({ vm, thisVal, _ in
            let (ptr, kind, len) = try validateTypedArray(vm, thisVal, method: "TypedArray.prototype.reverse", forWrite: true)
            reverseTypedArrayInPlace(vm, ptr: ptr, kind: kind, len: len)
            return thisVal
        }, name: "reverse", length: 0), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "toReversed", value: try registerNativeFunction({ vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.toReversed")
            let (newTA, newAb) = try vm.allocTypedArray(kind: kind, length: len)
            if len > 0 {
                let elemSize = Int(ch_typed_array_elem_size(kind))
                let srcTa = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
                let srcAb = vm.heap.rawPtr(HeapPtr32(unchecked: srcTa.buffer)).load(as: ChArrayBufferCell.self)
                let dstAb = vm.heap.rawPtr(newAb.asPtr!).load(as: ChArrayBufferCell.self)
                if let sp = srcAb.data, let dp = dstAb.data {
                    for i in 0..<len {
                        memcpy(dp.advanced(by: i * elemSize), sp.advanced(by: Int(srcTa.byteOffset) + (len - 1 - i) * elemSize), elemSize)
                    }
                }
            }
            return newTA
        }, name: "toReversed", length: 0), attrs: .builtinMethod)

        /// True when `a` comes before `b` in the default order of a typed array sort: numbers in
        /// ascending order, -0 before +0, and NaN last.
        @inline(__always)
        func typedArrayDefaultLess(_ a: Double, _ b: Double) -> Bool {
            if a < b { return true }
            if a > b { return false }
            if a == b { return a == 0.0 && a.sign == .minus && b.sign == .plus }
            return !a.isNaN && b.isNaN
        }

        /// Reads the `len` elements of the typed array in temp root `taIdx`, sorts them (with the
        /// comparator in temp root `cmpIdx` when `cmpIdx >= 0` and that value is not `undefined`),
        /// and gives the sorted values to `body` in a buffer that the GC traces.
        func withSortedTypedArrayValues<R>(_ vm: JSVM, taIdx: Int, kind: UInt16, len: Int, cmpIdx: Int, _ body: (RootedValueBuffer) throws -> R) throws -> R {
            try vm.withRootedValueBuffer(capacity: len) { items in
                for i in 0..<len {
                    try items.append(try readTAElem(vm, vm.tempRoot(at: taIdx), kind: kind, index: i))
                }
                if len < 2 { return try body(items) }
                if cmpIdx >= 0 && !vm.tempRoot(at: cmpIdx).isUndefined {
                    try vm.sortValuesWithComparator(items, comparatorRoot: cmpIdx)
                } else if isBigIntTAKind(kind) {
                    // The comparison allocates nothing, so the merge area needs no GC root.
                    let tmp = UnsafeMutablePointer<UInt64>.allocate(capacity: len / 2 + 1)
                    defer { tmp.deallocate() }
                    if UInt32(kind) == CH_TA_BIGINT64 {
                        StableSort.sort(items.base, count: len, tmp: tmp, tmpLive: { _ in }) { x, y in
                            vm.bigIntToInt64Truncating(JSValue(raw: x.pointee)) > vm.bigIntToInt64Truncating(JSValue(raw: y.pointee))
                        }
                    } else {
                        StableSort.sort(items.base, count: len, tmp: tmp, tmpLive: { _ in }) { x, y in
                            vm.bigIntToUInt64Truncating(JSValue(raw: x.pointee)) > vm.bigIntToUInt64Truncating(JSValue(raw: y.pointee))
                        }
                    }
                } else {
                    // Numbers that compare equal are the same value, so the sort need not be stable.
                    var nums = [Double](unsafeUninitializedCapacity: len) { buf, count in
                        for i in 0..<len { buf[i] = items[i].asNumber ?? 0.0 }
                        count = len
                    }
                    nums.sort(by: typedArrayDefaultLess)
                    for i in 0..<len { items.base[i] = JSValue.number(nums[i]).raw }
                }
                return try body(items)
            }
        }

        try defineBuiltin(taProtoVal, name: "sort", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cmpIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            if cmpIdx >= 0 && !vm.tempRoot(at: cmpIdx).isUndefined {
                let c = vm.tempRoot(at: cmpIdx)
                guard c.isClosure || vm.isNativeFunction(c) else {
                    throw VMError.jsException("TypeError: TypedArray.prototype.sort comparefn must be undefined or a function")
                }
            }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.sort", forWrite: true)
            if len > 1 {
                try withSortedTypedArrayValues(vm, taIdx: mark, kind: kind, len: len, cmpIdx: cmpIdx) { sorted in
                    let curLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, vm.tempRoot(at: mark).asPtr!.raw))
                    let writeCount = min(len, curLen)
                    for i in 0..<writeCount {
                        try writeTAElem(vm, mark, kind: kind, index: i, value: sorted[i])
                    }
                }
            }
            return vm.tempRoot(at: mark)
        }, name: "sort", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "toSorted", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let cmpIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            if cmpIdx >= 0 && !vm.tempRoot(at: cmpIdx).isUndefined {
                let c = vm.tempRoot(at: cmpIdx)
                guard c.isClosure || vm.isNativeFunction(c) else {
                    throw VMError.jsException("TypeError: TypedArray.prototype.toSorted comparefn must be undefined or a function")
                }
            }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.toSorted")
            return try withSortedTypedArrayValues(vm, taIdx: mark, kind: kind, len: len, cmpIdx: cmpIdx) { sorted in
                let (newTA, _) = try vm.allocTypedArray(kind: kind, length: len)
                let newIdx = vm.pushTempRoot(newTA)
                for i in 0..<len {
                    try writeTAElem(vm, newIdx, kind: kind, index: i, value: sorted[i])
                }
                return vm.tempRoot(at: newIdx)
            }
        }, name: "toSorted", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "with", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let iIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.with")
            let d = iIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: iIdx)) : 0.0
            let relInt64: Int64
            let relOutOfRange: Bool
            if d.isNaN {
                relInt64 = 0
                relOutOfRange = false
            } else if !d.isFinite {
                relInt64 = d < 0 ? -1 : Int64.max
                relOutOfRange = true
            } else {
                let t = trunc(d)
                if t < -9_007_199_254_740_991.0 || t > 9_007_199_254_740_991.0 {
                    relInt64 = t < 0 ? -1 : Int64.max
                    relOutOfRange = true
                } else {
                    relInt64 = Int64(t)
                    relOutOfRange = false
                }
            }
            let actualIdx64: Int64 = relOutOfRange ? -1 : (relInt64 >= 0 ? relInt64 : Int64(len) + relInt64)
            let isBigInt = isBigIntTAKind(kind)
            let convertedVal: JSValue = isBigInt
                ? try vm.toBigIntThrowing(vIdx >= 0 ? vm.tempRoot(at: vIdx) : .undefined)
                : .number(vIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: vIdx)) : Double.nan)
            let convIdx = vm.pushTempRoot(convertedVal)
            // ES 23.2.3.34 step 9: IsValidIntegerIndex(O, actualIndex) checked against CURRENT live length AFTER coercions!
            let curLiveLen = Int64(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, vm.tempRoot(at: mark).asPtr!.raw))
            guard actualIdx64 >= 0 && actualIdx64 < curLiveLen else {
                throw VMError.jsException("RangeError: Invalid TypedArray index")
            }
            let actualIdx = Int(actualIdx64)
            let (newTA, _) = try vm.allocTypedArray(kind: kind, length: len)
            let newIdx = vm.pushTempRoot(newTA)
            let liveNow = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, vm.tempRoot(at: mark).asPtr!.raw))
            if liveNow >= len {
                let elemSize = Int(ch_typed_array_elem_size(kind))
                let srcTa = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
                let dstTa = vm.heap.rawPtr(vm.tempRoot(at: newIdx).asPtr!).load(as: ChTypedArrayCell.self)
                let srcAb = vm.heap.rawPtr(HeapPtr32(unchecked: srcTa.buffer)).load(as: ChArrayBufferCell.self)
                let dstAb = vm.heap.rawPtr(HeapPtr32(unchecked: dstTa.buffer)).load(as: ChArrayBufferCell.self)
                if len > 0, let sp = srcAb.data, let dp = dstAb.data {
                    memcpy(dp, sp.advanced(by: Int(srcTa.byteOffset)), len * elemSize)
                }
                if actualIdx < len {
                    try writeTAElem(vm, newIdx, kind: kind, index: actualIdx, value: vm.tempRoot(at: convIdx))
                }
            } else {
                // Buffer shrunk or detached during coercions: read live Get(O, k) for each k != actualIdx
                // (out-of-bounds reads yield `undefined` -> NaN for numeric TAs, TypeError for BigInt TAs).
                for k in 0..<len {
                    let fromVal: JSValue
                    if k == actualIdx {
                        fromVal = vm.tempRoot(at: convIdx)
                    } else {
                        fromVal = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: k)
                    }
                    try writeTAElem(vm, newIdx, kind: kind, index: k, value: fromVal)
                }
            }
            return vm.tempRoot(at: newIdx)
        }, name: "with", length: 2), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "join", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let sepIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.join")
            let sep = (sepIdx < 0 || vm.tempRoot(at: sepIdx).isUndefined) ? "," : try vm.toJSString(vm.tempRoot(at: sepIdx))
            var parts: [String] = []
            parts.reserveCapacity(len)
            for i in 0..<len {
                let el = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                parts.append(el.isUndefined ? "" : vm.toDisplayString(el))
            }
            return try vm.allocString(parts.joined(separator: sep))
        }, name: "join", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "toLocaleString", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let locIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (_, kind, len) = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.toLocaleString")
            var parts: [String] = []
            parts.reserveCapacity(len)
            for i in 0..<len {
                let el = try readTAElem(vm, vm.tempRoot(at: mark), kind: kind, index: i)
                if el.isUndefined || el.isNull {
                    parts.append("")
                } else {
                    let eIdx = vm.pushTempRoot(el)
                    let fn = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("toLocaleString"))
                    var callArgs: [JSValue] = []
                    if locIdx >= 0 { callArgs.append(vm.tempRoot(at: locIdx)) }
                    if optIdx >= 0 { callArgs.append(vm.tempRoot(at: optIdx)) }
                    let res = try vm.call(fn, thisVal: vm.tempRoot(at: eIdx), args: callArgs)
                    parts.append(try vm.toJSString(res))
                    vm.popTempRoots(to: eIdx)
                }
            }
            return try vm.allocString(parts.joined(separator: ","))
        }, name: "toLocaleString", length: 0), attrs: .builtinMethod)

        let taValuesFn = try registerNativeFunction({ vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            _ = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.values")
            return try vm.createArrayIterator(target: vm.tempRoot(at: mark), kind: 1)
        }, name: "values", length: 0)
        try defineBuiltin(taProtoVal, name: "values", value: taValuesFn, attrs: .builtinMethod)
        try defineBuiltin(taProtoVal, name: "\(JSVM.symPrefix)iterator", value: taValuesFn, attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "keys", value: try registerNativeFunction({ vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            _ = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.keys")
            return try vm.createArrayIterator(target: vm.tempRoot(at: mark), kind: 0)
        }, name: "keys", length: 0), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "entries", value: try registerNativeFunction({ vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            _ = try validateTypedArray(vm, vm.tempRoot(at: mark), method: "TypedArray.prototype.entries")
            return try vm.createArrayIterator(target: vm.tempRoot(at: mark), kind: 2)
        }, name: "entries", length: 0), attrs: .builtinMethod)

        // MARK: DataView & DataView.prototype
        func dvLiveBounds(_ vm: JSVM, _ thisVal: JSValue, method: String) throws -> (ab: ChArrayBufferCell, byteOffset: Int, byteLength: Int) {
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method \(method) called on incompatible receiver")
            }
            let dv = vm.heap.rawPtr(ptr).load(as: ChDataViewCell.self)
            guard UInt32(dv.header.kind) == CH_CELL_DATA_VIEW, dv.buffer != 0 else {
                throw VMError.jsException("TypeError: Method \(method) called on incompatible receiver")
            }
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: dv.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.jsException("TypeError: DataView has a detached ArrayBuffer")
            }
            let abLen = Int(ab.header.extra)
            let off = Int(dv.byteOffset)
            if off > abLen {
                throw VMError.jsException("TypeError: DataView is out of bounds of its resizable ArrayBuffer")
            }
            let len: Int
            if (dv.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) != 0 {
                len = abLen - off
            } else {
                len = Int(dv.header.extra)
                if off + len > abLen {
                    throw VMError.jsException("TypeError: DataView is out of bounds of its resizable ArrayBuffer")
                }
            }
            return (ab, off, len)
        }

        let dvCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor DataView requires 'new'")
        }, name: "DataView", length: 1, isConstructor: true, constructor: { vm, _, args in
            guard let bufVal = args.first, bufVal.isObject, let bufPtr = bufVal.asPtr, !bufPtr.isNull,
                  UInt32(vm.heap.rawPtr(bufPtr).load(as: ChCellHeader.self).kind) == CH_CELL_ARRAY_BUFFER else {
                throw VMError.jsException("TypeError: First argument to DataView constructor must be an ArrayBuffer")
            }
            let mark = vm.pushTempRoot(bufVal)
            let offIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let lenIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let byteOffset = (offIdx >= 0 && !vm.tempRoot(at: offIdx).isUndefined) ? try toIndex(vm, vm.tempRoot(at: offIdx), errorPrefix: "RangeError: Invalid DataView byteOffset") : 0
            let ab0 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            if (ab0.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot construct DataView on a detached ArrayBuffer")
            }
            let totalBytes0 = Int(ab0.header.extra)
            guard byteOffset <= totalBytes0 else {
                throw VMError.jsException("RangeError: Start offset is outside the bounds of the buffer")
            }
            let hasExplicitLen = (lenIdx >= 0 && !vm.tempRoot(at: lenIdx).isUndefined)
            let explicitLen = hasExplicitLen ? try toIndex(vm, vm.tempRoot(at: lenIdx), errorPrefix: "RangeError: Invalid DataView byteLength") : 0
            // ES 25.3.2.1 step 11: OrdinaryCreateFromConstructor BEFORE re-validating detached/OOB bounds
            let customProto = try vm.resolveNewTargetPrototype(defaultProtoKind: .dataView)
            let customProtoIdx = customProto.map { vm.pushTempRoot(.object($0)) } ?? -1
            let ab1 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            if (ab1.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot construct DataView on a detached ArrayBuffer")
            }
            let totalBytes = Int(ab1.header.extra)
            let isResizable = (ab1.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0
            guard byteOffset <= totalBytes else {
                throw VMError.jsException("RangeError: Start offset is outside the bounds of the buffer")
            }
            let byteLength: Int
            var autoFlag: UInt8 = 0
            if hasExplicitLen {
                guard byteOffset + explicitLen <= totalBytes else {
                    throw VMError.jsException("RangeError: Invalid DataView length")
                }
                byteLength = explicitLen
            } else if isResizable {
                autoFlag = UInt8(CH_FLAG_VIEW_AUTO_LEN)
                byteLength = 0
            } else {
                byteLength = totalBytes - byteOffset
            }
            vm.syncFromC()
            let dvPtr = try vm.heap.alloc(bytes: MemoryLayout<ChDataViewCell>.stride, roots: vm)
            vm.syncToC()
            let movedAb = vm.tempRoot(at: mark).asPtr!
            let isOld = !vm.heap.isInNursery(dvPtr.raw)
            let dv = vm.heap.rawPtr(dvPtr).assumingMemoryBound(to: ChDataViewCell.self)
            dv.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_DATA_VIEW),
                flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | autoFlag,
                aux: 0,
                extra: UInt32(byteLength)
            )
            dv.pointee.buffer = movedAb.raw
            dv.pointee.byteOffset = UInt32(byteOffset)
            vm.heap.writeBarrier(container: dvPtr.raw, stored: .object(movedAb))
            let dvVal = JSValue.object(dvPtr)
            if customProtoIdx >= 0 {
                let dvIdx = vm.pushTempRoot(dvVal)
                _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: dvIdx), vm.tempRoot(at: customProtoIdx))
                return vm.tempRoot(at: dvIdx)
            }
            return dvVal
        }, prototype: dataViewProto)

        let dvProtoVal = JSValue.object(dataViewProto)
        try defineBuiltin(dvProtoVal, name: "constructor", value: dvCtor, attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: JSVM.symToStringTag, value: try allocString("DataView", oldGen: true), attrs: .builtinMeta)

        let dvBufferGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get DataView.prototype.buffer called on incompatible receiver")
            }
            let dv = vm.heap.rawPtr(ptr).load(as: ChDataViewCell.self)
            guard UInt32(dv.header.kind) == CH_CELL_DATA_VIEW else {
                throw VMError.jsException("TypeError: Method get DataView.prototype.buffer called on incompatible receiver")
            }
            return dv.buffer != 0 ? .object(HeapPtr32(unchecked: dv.buffer)) : .undefined
        }
        try defineAccessor(on: dataViewProto, name: "buffer", getter: dvBufferGetter, setter: nil, getterValue: try registerNativeFunction(dvBufferGetter, name: "get buffer", length: 0), attrs: [.configurable])

        let dvByteLengthGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get DataView.prototype.byteLength called on incompatible receiver")
            }
            let dv = vm.heap.rawPtr(ptr).load(as: ChDataViewCell.self)
            guard UInt32(dv.header.kind) == CH_CELL_DATA_VIEW, dv.buffer != 0 else {
                throw VMError.jsException("TypeError: Method get DataView.prototype.byteLength called on incompatible receiver")
            }
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: dv.buffer)).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return .number(0) }
            let abLen = Int(ab.header.extra)
            let off = Int(dv.byteOffset)
            if off > abLen { return .number(0) }
            if (dv.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) != 0 {
                return .number(Double(abLen - off))
            }
            let len = Int(dv.header.extra)
            if off + len > abLen { return .number(0) }
            return .number(Double(len))
        }
        try defineAccessor(on: dataViewProto, name: "byteLength", getter: dvByteLengthGetter, setter: nil, getterValue: try registerNativeFunction(dvByteLengthGetter, name: "get byteLength", length: 0), attrs: [.configurable])
        if activeRealmId == 0 {
            let dvpHdr = heap.rawPtr(dataViewProto).load(as: ChCellHeader.self)
            if let s = shapes.lookupSlot(shapeId: dvpHdr.extra, atomId: dataViewByteLengthAtom), s < dvpHdr.aux {
                let sv = heap.rawPtr(dataViewProto).advanced(by: MemoryLayout<ChObjectCell>.stride + Int(s) * 4).load(as: UInt32.self)
                if let acc = asAccessorCell(heap.unpackSmallValue(SmallValue(raw: sv))) {
                    dvByteLengthAccId = acc.getterFnId
                }
            }
        }

        let dvByteOffsetGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get DataView.prototype.byteOffset called on incompatible receiver")
            }
            let dv = vm.heap.rawPtr(ptr).load(as: ChDataViewCell.self)
            guard UInt32(dv.header.kind) == CH_CELL_DATA_VIEW, dv.buffer != 0 else {
                throw VMError.jsException("TypeError: Method get DataView.prototype.byteOffset called on incompatible receiver")
            }
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: dv.buffer)).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return .number(0) }
            let abLen = Int(ab.header.extra)
            let off = Int(dv.byteOffset)
            if off > abLen { return .number(0) }
            if (dv.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) == 0 && off + Int(dv.header.extra) > abLen {
                return .number(0)
            }
            return .number(Double(off))
        }
        try defineAccessor(on: dataViewProto, name: "byteOffset", getter: dvByteOffsetGetter, setter: nil, getterValue: try registerNativeFunction(dvByteOffsetGetter, name: "get byteOffset", length: 0), attrs: [.configurable])
        if activeRealmId == 0 {
            let dvpHdr = heap.rawPtr(dataViewProto).load(as: ChCellHeader.self)
            if let s = shapes.lookupSlot(shapeId: dvpHdr.extra, atomId: dataViewByteOffsetAtom), s < dvpHdr.aux {
                let sv = heap.rawPtr(dataViewProto).advanced(by: MemoryLayout<ChObjectCell>.stride + Int(s) * 4).load(as: UInt32.self)
                if let acc = asAccessorCell(heap.unpackSmallValue(SmallValue(raw: sv))) {
                    dvByteOffsetAccId = acc.getterFnId
                }
            }
        }

        func dvResolve(_ vm: JSVM, _ thisVal: JSValue, byteOffset: Int, width: Int) throws -> UnsafeMutablePointer<UInt8> {
            let (ab, dvOff, dvLen) = try dvLiveBounds(vm, thisVal, method: "DataView.prototype")
            guard byteOffset >= 0 && byteOffset + width <= dvLen else {
                throw VMError.jsException("RangeError: Offset is outside the bounds of the DataView")
            }
            guard let data = ab.data else {
                throw VMError.jsException("TypeError: DataView has a detached ArrayBuffer")
            }
            return data.advanced(by: dvOff + byteOffset)
        }

        func requireDVReceiver(_ vm: JSVM, _ tv: JSValue) throws {
            guard tv.isObject, let ptr = tv.asPtr, !ptr.isNull,
                  UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_DATA_VIEW else {
                throw VMError.jsException("TypeError: DataView method called on incompatible receiver")
            }
        }

        func requireMutableDVReceiver(_ vm: JSVM, _ tv: JSValue) throws {
            guard tv.isObject, let ptr = tv.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: DataView method called on incompatible receiver")
            }
            let dv = vm.heap.rawPtr(ptr).load(as: ChDataViewCell.self)
            guard UInt32(dv.header.kind) == CH_CELL_DATA_VIEW else {
                throw VMError.jsException("TypeError: DataView method called on incompatible receiver")
            }
            if dv.buffer != 0 {
                let abHdr = vm.heap.rawPtr(HeapPtr32(unchecked: dv.buffer)).load(as: ChCellHeader.self)
                if (abHdr.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                    throw VMError.jsException("TypeError: Cannot write to a DataView backed by an immutable ArrayBuffer")
                }
            }
        }

        try defineBuiltin(dvProtoVal, name: "getUint8", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv); defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            return .number(Double(try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 1)[0]))
        }, name: "getUint8", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setUint8", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let v = vIdx >= 0 ? ch_f64_to_u32(try vm.toNumberThrowing(vm.tempRoot(at: vIdx))) : 0
            try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 1)[0] = UInt8(truncatingIfNeeded: v)
            return .undefined
        }, name: "setUint8", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getInt8", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv); defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            return .number(Double(Int8(bitPattern: try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 1)[0])))
        }, name: "getInt8", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setInt8", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let v = vIdx >= 0 ? ch_f64_to_i32(try vm.toNumberThrowing(vm.tempRoot(at: vIdx))) : 0
            try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 1)[0] = UInt8(bitPattern: Int8(truncatingIfNeeded: v))
            return .undefined
        }, name: "setInt8", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getInt16", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 2)
            var bits: UInt16 = 0; memcpy(&bits, p, 2)
            return .number(Double(Int16(bitPattern: le ? UInt16(littleEndian: bits) : UInt16(bigEndian: bits))))
        }, name: "getInt16", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setInt16", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let val = vIdx >= 0 ? Int16(truncatingIfNeeded: ch_f64_to_i32(try vm.toNumberThrowing(vm.tempRoot(at: vIdx)))) : 0
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 2)
            var bits = le ? UInt16(bitPattern: val).littleEndian : UInt16(bitPattern: val).bigEndian
            memcpy(p, &bits, 2)
            return .undefined
        }, name: "setInt16", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getUint16", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 2)
            var bits: UInt16 = 0; memcpy(&bits, p, 2)
            return .number(Double(le ? UInt16(littleEndian: bits) : UInt16(bigEndian: bits)))
        }, name: "getUint16", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setUint16", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let val = vIdx >= 0 ? UInt16(truncatingIfNeeded: ch_f64_to_u32(try vm.toNumberThrowing(vm.tempRoot(at: vIdx)))) : 0
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 2)
            var bits = le ? val.littleEndian : val.bigEndian
            memcpy(p, &bits, 2)
            return .undefined
        }, name: "setUint16", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getInt32", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 4)
            var bits: UInt32 = 0; memcpy(&bits, p, 4)
            return .number(Double(Int32(bitPattern: le ? UInt32(littleEndian: bits) : UInt32(bigEndian: bits))))
        }, name: "getInt32", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setInt32", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let val = vIdx >= 0 ? ch_f64_to_i32(try vm.toNumberThrowing(vm.tempRoot(at: vIdx))) : 0
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 4)
            var bits = le ? UInt32(bitPattern: val).littleEndian : UInt32(bitPattern: val).bigEndian
            memcpy(p, &bits, 4)
            return .undefined
        }, name: "setInt32", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getUint32", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 4)
            var bits: UInt32 = 0; memcpy(&bits, p, 4)
            return .number(Double(le ? UInt32(littleEndian: bits) : UInt32(bigEndian: bits)))
        }, name: "getUint32", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setUint32", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let val = vIdx >= 0 ? ch_f64_to_u32(try vm.toNumberThrowing(vm.tempRoot(at: vIdx))) : 0
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 4)
            var bits = le ? val.littleEndian : val.bigEndian
            memcpy(p, &bits, 4)
            return .undefined
        }, name: "setUint32", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getFloat16", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 2)
            var bits: UInt16 = 0; memcpy(&bits, p, 2)
            let f16 = Float16(bitPattern: le ? UInt16(littleEndian: bits) : UInt16(bigEndian: bits))
            return .number(Double(f16))
        }, name: "getFloat16", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setFloat16", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let num = vIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: vIdx)) : Double.nan
            let f16 = Float16(num)
            let rawBits: UInt16 = f16.isNaN ? 0x7E00 : f16.bitPattern
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 2)
            var bits = le ? rawBits.littleEndian : rawBits.bigEndian
            memcpy(p, &bits, 2)
            return .undefined
        }, name: "setFloat16", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getFloat32", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 4)
            var bits: UInt32 = 0; memcpy(&bits, p, 4)
            return .number(Double(Float(bitPattern: le ? UInt32(littleEndian: bits) : UInt32(bigEndian: bits))))
        }, name: "getFloat32", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setFloat32", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let val = vIdx >= 0 ? Float(try vm.toNumberThrowing(vm.tempRoot(at: vIdx))) : Float.nan
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 4)
            var bits = le ? val.bitPattern.littleEndian : val.bitPattern.bigEndian
            memcpy(p, &bits, 4)
            return .undefined
        }, name: "setFloat32", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getFloat64", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 8)
            var bits: UInt64 = 0; memcpy(&bits, p, 8)
            return .number(Double(bitPattern: le ? UInt64(littleEndian: bits) : UInt64(bigEndian: bits)))
        }, name: "getFloat64", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setFloat64", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let val = vIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: vIdx)) : Double.nan
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 8)
            var bits = le ? val.bitPattern.littleEndian : val.bitPattern.bigEndian
            memcpy(p, &bits, 8)
            return .undefined
        }, name: "setFloat64", length: 2), attrs: .builtinMethod)
        for (dvName, dvFastKind) in [
            ("getUint8", CH_NATIVE_FAST_DV_GET_U8),
            ("setUint8", CH_NATIVE_FAST_DV_SET_U8),
            ("getInt8", CH_NATIVE_FAST_DV_GET_I8),
            ("setInt8", CH_NATIVE_FAST_DV_SET_I8),
            ("getUint16", CH_NATIVE_FAST_DV_GET_U16),
            ("setUint16", CH_NATIVE_FAST_DV_SET_U16),
            ("getInt16", CH_NATIVE_FAST_DV_GET_I16),
            ("setInt16", CH_NATIVE_FAST_DV_SET_I16),
            ("getUint32", CH_NATIVE_FAST_DV_GET_U32),
            ("setUint32", CH_NATIVE_FAST_DV_SET_U32),
            ("getInt32", CH_NATIVE_FAST_DV_GET_I32),
            ("setInt32", CH_NATIVE_FAST_DV_SET_I32),
            ("getFloat32", CH_NATIVE_FAST_DV_GET_F32),
            ("setFloat32", CH_NATIVE_FAST_DV_SET_F32),
            ("getFloat64", CH_NATIVE_FAST_DV_GET_F64),
            ("setFloat64", CH_NATIVE_FAST_DV_SET_F64),
        ] {
            setNativeFastKind(getProperty(dvProtoVal, atomId: internAtom(dvName)), dvFastKind)
        }
        cStateDirty = true
        try defineBuiltin(dvProtoVal, name: "getBigInt64", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 8)
            var bits: UInt64 = 0; memcpy(&bits, p, 8)
            let v = Int64(bitPattern: le ? UInt64(littleEndian: bits) : UInt64(bigEndian: bits))
            return try vm.allocBigInt(int64: v)
        }, name: "getBigInt64", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setBigInt64", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let bi = try vm.toBigIntThrowing(vIdx >= 0 ? vm.tempRoot(at: vIdx) : .undefined)
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let v = UInt64(bitPattern: vm.bigIntToInt64Truncating(bi))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 8)
            var bits = le ? v.littleEndian : v.bigEndian
            memcpy(p, &bits, 8)
            return .undefined
        }, name: "setBigInt64", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getBigUint64", value: try registerNativeFunction({ vm, tv, args in
            try requireDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let leIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 8)
            var bits: UInt64 = 0; memcpy(&bits, p, 8)
            return try vm.allocBigInt(uint64: le ? UInt64(littleEndian: bits) : UInt64(bigEndian: bits))
        }, name: "getBigUint64", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setBigUint64", value: try registerNativeFunction({ vm, tv, args in
            try requireMutableDVReceiver(vm, tv)
            let mark = vm.pushTempRoot(tv)
            let vIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let leIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let off = try toIndex(vm, args.first, errorPrefix: "RangeError: Invalid DataView offset")
            let bi = try vm.toBigIntThrowing(vIdx >= 0 ? vm.tempRoot(at: vIdx) : .undefined)
            let le = leIdx >= 0 && vm.isTruthy(vm.tempRoot(at: leIdx))
            let v = vm.bigIntToUInt64Truncating(bi)
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 8)
            var bits = le ? v.littleEndian : v.bigEndian
            memcpy(p, &bits, 8)
            return .undefined
        }, name: "setBigUint64", length: 2), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "DataView", value: dvCtor, attrs: .builtinMethod)
    }

    // MARK: - Map & Set

    /// Stores collection id `id` in the new, property-less object at temp root `objIdx`: inline slot 0
    /// under `collectionShape` (as for Sets), which lets the interpreter find the Map's ChCollTable.
    func setCollectionId(objIdx: Int, id: UInt32, cidAtom: UInt32) throws {
        let shape = collectionShape
        if shape == 0 {
            try defineOwnProperty(tempRoot(at: objIdx), atomId: cidAtom, value: .number(Double(id)), attrs: [])
            return
        }
        syncFromC()
        let idSv = try heap.packSmallValue(.number(Double(id)), roots: self)
        let objPtr = tempRoot(at: objIdx).asPtr!
        let rawObj = heap.rawPtr(objPtr)
        precondition(rawObj.load(as: ChCellHeader.self).aux >= 1, "collection object without an inline slot")
        rawObj.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = shape
        rawObj.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[0] = idSv.raw
        heap.writeBarrier(container: objPtr.raw, stored: idSv)
        syncToC()
    }

    func collectionIdOf(_ val: JSValue) -> UInt32? {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return nil }
        let slot: UInt32
        if hdr.extra == collectionShape && collectionShape != 0 {
            slot = 0
        } else if hdr.extra == collectionSlotCache.shape {
            slot = collectionSlotCache.slot
        } else {
            if collectionIdAtomCached == .max { collectionIdAtomCached = internAtom(JSVM.collectionIdAtomName) }
            guard let s = shapes.lookupSlot(shapeId: hdr.extra, atomId: collectionIdAtomCached) else { return nil }
            collectionSlotCache = (hdr.extra, s)
            slot = s
        }
        let v: JSValue
        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            v = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
        } else {
            let oc = raw.load(as: ChObjectCell.self)
            guard oc.overflow != 0 else { return nil }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            v = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(hdr.aux))]))
        }
        guard let n = v.asNumber else { return nil }
        return UInt32(n)
    }

    // MARK: - Iterator Close Helpers (ES6 7.4.6)

    func iteratorCloseNormal(_ iterVal: JSValue) throws {
        let mark = pushTempRoot(iterVal)
        defer { popTempRoots(to: mark) }
        let retMethod = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom("return"))
        if retMethod.isUndefined || retMethod.isNull { return }
        guard isCallable(retMethod) else {
            throw VMError.jsException("TypeError: Iterator return is not a function")
        }
        let res = try call(retMethod, thisVal: tempRoot(at: mark), args: [])
        guard res.isObject || res.isClosure else {
            throw VMError.jsException("TypeError: Iterator result is not an object")
        }
    }

    func iteratorCloseAbrupt(_ iterVal: JSValue) {
        let mark = pushTempRoot(iterVal)
        let savedExcIdx = pushTempRoot(JSValue(raw: statePtr.pointee.exception))
        let savedPend = hasPendingJSException
        defer { popTempRoots(to: mark) }
        let (okGet, retMethod) = getPropertyPreservingException(tempRoot(at: mark), atomId: internAtom("return"))
        if okGet && !retMethod.isUndefined && !retMethod.isNull && isCallable(retMethod) {
            _ = callPreservingException(retMethod, thisVal: tempRoot(at: mark), args: [])
        }
        statePtr.pointee.exception = tempRoot(at: savedExcIdx).raw
        hasPendingJSException = savedPend
    }

    private func installMapAndSetBuiltins() throws {
        let cidAtom = internAtom(JSVM.collectionIdAtomName)

        // Shared live Map/Set iterator state slots (GC-safe: no HostRoot leaks)
        let iterTargetAtom = internAtom("\(JSVM.internalPrefix)collIterTgt")
        let iterIndexAtom = internAtom("\(JSVM.internalPrefix)collIterIdx")
        let mapIterKindAtom = internAtom("\(JSVM.internalPrefix)collMapIterKind") // 0=keys, 1=values, 2=entries
        let setIterKindAtom = internAtom("\(JSVM.internalPrefix)collSetIterKind") // 1=values, 2=entries
        let doneAtom = internAtom("done")
        let valueAtom = internAtom("value")

        // Pre-built unique shapes for Map and Set iterators (inline slots 0=target, 1=index, 2=kind).
        var mIterShape = shapes.rootShapeId
        mIterShape = shapes.transitionAdd(from: mIterShape, atomId: iterTargetAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        mIterShape = shapes.transitionAdd(from: mIterShape, atomId: iterIndexAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        mIterShape = shapes.transitionAdd(from: mIterShape, atomId: mapIterKindAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        let finalMapIterShape = mIterShape
        if activeRealmId == 0 { self.mapIterShapeId = finalMapIterShape }

        var sIterShape = shapes.rootShapeId
        sIterShape = shapes.transitionAdd(from: sIterShape, atomId: iterTargetAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        sIterShape = shapes.transitionAdd(from: sIterShape, atomId: iterIndexAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        sIterShape = shapes.transitionAdd(from: sIterShape, atomId: setIterKindAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        let finalSetIterShape = sIterShape
        if activeRealmId == 0 { self.setIterShapeId = finalSetIterShape }

        let mapIterProtoPtr = try allocObjectCell(inlineCap: 4, proto: iteratorProto, oldGen: true)
        self.mapIterProto = mapIterProtoPtr
        let mapIterProtoVal = JSValue.object(mapIterProtoPtr)
        try defineBuiltin(mapIterProtoVal, name: JSVM.symToStringTag, value: try allocString("Map Iterator", oldGen: true), attrs: .builtinMeta)
        let mapIterNextFn = try registerNativeFunction({ vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method %MapIteratorPrototype%.next called on incompatible receiver")
            }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT,
                  hdr.extra == finalMapIterShape || vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: mapIterKindAtom) != nil else {
                throw VMError.jsException("TypeError: Method %MapIteratorPrototype%.next called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let tgt = vm.getProperty(vm.tempRoot(at: mark), atomId: iterTargetAtom)
            var idx = Int(vm.getProperty(vm.tempRoot(at: mark), atomId: iterIndexAtom).asNumber ?? 0)
            let kind = Int(vm.getProperty(vm.tempRoot(at: mark), atomId: mapIterKindAtom).asNumber ?? 0)
            if !tgt.isUndefined, let id = vm.collectionIdOf(tgt), let b = vm.mapBacking(id) {
                while idx < b.entries.count {
                    let e = b.entries[idx]
                    idx += 1
                    if !e.alive { continue }
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: iterIndexAtom, value: .number(Double(idx)), attrs: [.writable])
                    let outVal: JSValue
                    if kind == 0 {
                        outVal = e.key
                    } else if kind == 1 {
                        outVal = e.value
                    } else {
                        let kIdx = vm.pushTempRoot(e.key)
                        let vIdx = vm.pushTempRoot(e.value)
                        let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let pIdx = vm.pushTempRoot(pair)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: kIdx))
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: vIdx))
                        outVal = vm.tempRoot(at: pIdx)
                        vm.popTempRoots(to: kIdx)
                    }
                    let vRoot = vm.pushTempRoot(outVal)
                    let resPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                    let rIdx = vm.pushTempRoot(.object(resPtr))
                    try vm.setProperty(vm.tempRoot(at: rIdx), atomId: valueAtom, value: vm.tempRoot(at: vRoot))
                    try vm.setProperty(vm.tempRoot(at: rIdx), atomId: doneAtom, value: .bool(false))
                    return vm.tempRoot(at: rIdx)
                }
                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: iterTargetAtom, value: .undefined, attrs: [.writable])
            }
            let resPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let rIdx = vm.pushTempRoot(.object(resPtr))
            try vm.setProperty(vm.tempRoot(at: rIdx), atomId: valueAtom, value: .undefined)
            try vm.setProperty(vm.tempRoot(at: rIdx), atomId: doneAtom, value: .bool(true))
            return vm.tempRoot(at: rIdx)
        }, name: "next", length: 0)
        try defineBuiltin(mapIterProtoVal, name: "next", value: mapIterNextFn, attrs: .builtinMethod)
        setNativeFastKind(mapIterNextFn, CH_NATIVE_FAST_MAP_ITER_NEXT)
        if activeRealmId == 0 {
            let mipShape = heap.rawPtr(self.mapIterProto).load(as: ChCellHeader.self).extra
            self.pristineMapIterProtoShape = mipShape
            self.pristineMapIterProtoNextSlot = shapes.lookupSlot(shapeId: mipShape, atomId: internAtom("next")) ?? .max
        }

        let setIterProtoPtr = try allocObjectCell(inlineCap: 4, proto: iteratorProto, oldGen: true)
        self.setIterProto = setIterProtoPtr
        let setIterProtoVal = JSValue.object(setIterProtoPtr)
        try defineBuiltin(setIterProtoVal, name: JSVM.symToStringTag, value: try allocString("Set Iterator", oldGen: true), attrs: .builtinMeta)
        let setIterNextFn = try registerNativeFunction({ vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method %SetIteratorPrototype%.next called on incompatible receiver")
            }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT,
                  hdr.extra == finalSetIterShape || vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: setIterKindAtom) != nil else {
                throw VMError.jsException("TypeError: Method %SetIteratorPrototype%.next called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let tgt = vm.getProperty(vm.tempRoot(at: mark), atomId: iterTargetAtom)
            var idx = Int(vm.getProperty(vm.tempRoot(at: mark), atomId: iterIndexAtom).asNumber ?? 0)
            let kind = Int(vm.getProperty(vm.tempRoot(at: mark), atomId: setIterKindAtom).asNumber ?? 1)
            if !tgt.isUndefined, let id = vm.collectionIdOf(tgt), let b = vm.setBacking(id) {
                while idx < b.entries.count {
                    let e = b.entries[idx]
                    idx += 1
                    if !e.alive { continue }
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: iterIndexAtom, value: .number(Double(idx)), attrs: [.writable])
                    let outVal: JSValue
                    if kind == 2 {
                        let vIdx = vm.pushTempRoot(e.value)
                        let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let pIdx = vm.pushTempRoot(pair)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: vIdx))
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: vIdx))
                        outVal = vm.tempRoot(at: pIdx)
                        vm.popTempRoots(to: vIdx)
                    } else {
                        outVal = e.value
                    }
                    let vRoot = vm.pushTempRoot(outVal)
                    let resPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                    let rIdx = vm.pushTempRoot(.object(resPtr))
                    try vm.setProperty(vm.tempRoot(at: rIdx), atomId: valueAtom, value: vm.tempRoot(at: vRoot))
                    try vm.setProperty(vm.tempRoot(at: rIdx), atomId: doneAtom, value: .bool(false))
                    return vm.tempRoot(at: rIdx)
                }
                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: iterTargetAtom, value: .undefined, attrs: [.writable])
            }
            let resPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let rIdx = vm.pushTempRoot(.object(resPtr))
            try vm.setProperty(vm.tempRoot(at: rIdx), atomId: valueAtom, value: .undefined)
            try vm.setProperty(vm.tempRoot(at: rIdx), atomId: doneAtom, value: .bool(true))
            return vm.tempRoot(at: rIdx)
        }, name: "next", length: 0)
        try defineBuiltin(setIterProtoVal, name: "next", value: setIterNextFn, attrs: .builtinMethod)
        setNativeFastKind(setIterNextFn, CH_NATIVE_FAST_SET_ITER_NEXT)
        self.defaultSetIterNextFn = setIterNextFn
        let sipShape = heap.rawPtr(self.setIterProto).load(as: ChCellHeader.self).extra
        self.defaultSetIterProtoShape = sipShape
        if activeRealmId == 0 {
            self.pristineSetIterProtoNextSlot = shapes.lookupSlot(shapeId: sipShape, atomId: internAtom("next")) ?? .max
        }

        func makeCollectionIterator(_ vm: JSVM, target: JSValue, proto: HeapPtr32, kind: Int) throws -> JSValue {
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let shapeId = (proto == vm.setIterProto) ? finalSetIterShape : finalMapIterShape
            let itPtr = try vm.allocObjectCell(inlineCap: 4, shapeId: shapeId, proto: proto)
            let itIdx = vm.pushTempRoot(.object(itPtr))
            let tgtSv = try vm.heap.packSmallValue(vm.tempRoot(at: mark), roots: vm)
            let curItPtr = vm.tempRoot(at: itIdx).asPtr!
            let slots = vm.heap.rawPtr(curItPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = tgtSv.raw
            slots[1] = CH_STAG_SMI
            slots[2] = (UInt32(kind) << 3) | CH_STAG_SMI
            vm.heap.writeBarrier(container: curItPtr.raw, stored: tgtSv)
            return vm.tempRoot(at: itIdx)
        }

        // Map
        let mapCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Map requires 'new'")
        }, name: "Map", length: 0, isConstructor: true, constructor: { vm, _, args in
            let mark = vm.tempRoots.count
            let iterIdx = (args.count > 0 && !args[0].isUndefined && !args[0].isNull) ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            try vm.collectForCollectionTablePressure()
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.mapProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
            try vm.setCollectionId(objIdx: objIdx, id: id, cidAtom: cidAtom)
            let backing = JSMapBacking(ownerPtr: vm.tempRoot(at: objIdx).asPtr!)
            vm.mapBackings[id] = backing
            vm.publishCollTable(id: id, owner: backing, table: backing.table)
            if iterIdx >= 0 {
                let setFn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: vm.internAtom("set"))
                guard vm.isCallable(setFn) else {
                    throw VMError.jsException("TypeError: Map.prototype.set is not a function")
                }
                let setIdx = vm.pushTempRoot(setFn)
                let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: iterIdx), atomId: vm.internAtom(JSVM.symIterator))
                guard vm.isCallable(iterMethod) else {
                    throw VMError.jsException("TypeError: Argument is not iterable")
                }
                let iter = try vm.call(iterMethod, thisVal: vm.tempRoot(at: iterIdx), args: [])
                guard iter.isObject || iter.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let itIdx = vm.pushTempRoot(iter)
                let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: vm.internAtom("next"))
                guard vm.isCallable(nextFn) else {
                    throw VMError.jsException("TypeError: Iterator next is not a function")
                }
                let nextIdx = vm.pushTempRoot(nextFn)
                let wmDoneAtom = vm.internAtom("done")
                let wmValueAtom = vm.internAtom("value")
                while true {
                    let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                    guard step.isObject || step.isClosure else {
                        throw VMError.jsException("TypeError: Iterator result is not an object")
                    }
                    let sIdx = vm.pushTempRoot(step)
                    let isDone = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: wmDoneAtom))
                    if isDone { vm.popTempRoots(to: sIdx); break }
                    let entry = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: wmValueAtom)
                    vm.popTempRoots(to: sIdx)
                    let eIdx = vm.pushTempRoot(entry)
                    do {
                        guard entry.isObject || entry.isClosure else {
                            throw VMError.jsException("TypeError: Iterator value is not an entry object")
                        }
                        let k = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("0"))
                        let kIdx = vm.pushTempRoot(k)
                        let v = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("1"))
                        _ = try vm.call(vm.tempRoot(at: setIdx), thisVal: vm.tempRoot(at: objIdx), args: [vm.tempRoot(at: kIdx), v])
                    } catch {
                        vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                        throw error
                    }
                    vm.popTempRoots(to: eIdx)
                }
            }
            return vm.tempRoot(at: objIdx)
        }, prototype: mapProto)

        let mapSpeciesGetter: NativeFunction = { _, thisVal, _ in thisVal }
        try defineAccessorValue(
            on: mapCtor,
            name: "\(JSVM.symPrefix)species",
            getter: mapSpeciesGetter,
            setter: nil,
            getterValue: try registerNativeFunction(mapSpeciesGetter, name: "get [Symbol.species]", length: 0),
            attrs: [.configurable]
        )

        try defineBuiltin(mapCtor, name: "groupBy", value: try registerNativeFunction({ vm, _, args in
            let itemsArg = args.count > 0 ? args[0] : .undefined
            let cbArg = args.count > 1 ? args[1] : .undefined
            if itemsArg.isNull || itemsArg.isUndefined {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            guard vm.isCallable(cbArg) else {
                throw VMError.jsException("TypeError: Map.groupBy callback is not a function")
            }
            let mark = vm.pushTempRoot(itemsArg)
            let cbIdx = vm.pushTempRoot(cbArg)
            defer { vm.popTempRoots(to: mark) }
            let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(JSVM.symIterator))
            guard vm.isCallable(iterMethod) else {
                throw VMError.jsException("TypeError: Argument is not iterable")
            }
            let iter = try vm.call(iterMethod, thisVal: vm.tempRoot(at: mark), args: [])
            guard iter.isObject || iter.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            let itIdx = vm.pushTempRoot(iter)
            let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: vm.internAtom("next"))
            guard vm.isCallable(nextFn) else {
                throw VMError.jsException("TypeError: Iterator next is not a function")
            }
            let nextIdx = vm.pushTempRoot(nextFn)
            let mapPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.mapProto)
            let mapIdx = vm.pushTempRoot(.object(mapPtr))
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
            try vm.setCollectionId(objIdx: mapIdx, id: id, cidAtom: cidAtom)
            let groupBacking = JSMapBacking(ownerPtr: vm.tempRoot(at: mapIdx).asPtr!)
            vm.mapBackings[id] = groupBacking
            vm.publishCollTable(id: id, owner: groupBacking, table: groupBacking.table)
            var k = 0
            while true {
                let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                guard step.isObject || step.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let sIdx = vm.pushTempRoot(step)
                let isDone = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: doneAtom))
                if isDone { vm.popTempRoots(to: sIdx); break }
                let el = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: valueAtom)
                vm.popTempRoots(to: sIdx)
                let elIdx = vm.pushTempRoot(el)
                do {
                    var key = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: elIdx), .number(Double(k))])
                    if let n = key.asNumber, n == 0.0 { key = .number(0.0) }
                    let keyIdx = vm.pushTempRoot(key)
                    if let b = vm.mapBacking(id) {
                        if let existingIdx = vm.mapFind(b, vm.tempRoot(at: keyIdx)) {
                            let bucket = b.entries[existingIdx].value
                            try vm.arrayPush(arrayVal: bucket, element: vm.tempRoot(at: elIdx))
                        } else {
                            let bucket = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                            let bIdx = vm.pushTempRoot(bucket)
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: bIdx), element: vm.tempRoot(at: elIdx))
                            if let bNow = vm.mapBacking(id) {
                                // The allocations above can run a GC: refresh the index, then append.
                                vm.collectionIndexRefresh(bNow)
                                vm.mapAppend(bNow, key: vm.collectionKey(vm.tempRoot(at: keyIdx)), value: vm.tempRoot(at: bIdx))
                            }
                        }
                    }
                } catch {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                    throw error
                }
                vm.popTempRoots(to: elIdx)
                k += 1
            }
            return vm.tempRoot(at: mapIdx)
        }, name: "groupBy", length: 2), attrs: .builtinMethod)

        let mapProtoVal = JSValue.object(mapProto)
        try defineBuiltin(mapProtoVal, name: "constructor", value: mapCtor, attrs: .builtinMethod)
        try defineBuiltin(mapProtoVal, name: JSVM.symToStringTag, value: try allocString("Map", oldGen: true), attrs: .builtinMeta)

        let mapSizeGetter: NativeFunction = { vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBacking(id) else {
                throw VMError.jsException("TypeError: Method get Map.prototype.size called on incompatible receiver")
            }
            return .number(Double(b.liveCount))
        }
        try defineAccessor(on: mapProto, name: "size", getter: mapSizeGetter, setter: nil, getterValue: try registerNativeFunction(mapSizeGetter, name: "get size", length: 0), attrs: [.configurable])

        try defineBuiltin(mapProtoVal, name: "get", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBacking(id) else {
                throw VMError.jsException("TypeError: Method Map.prototype.get called on incompatible receiver")
            }
            guard let pos = vm.mapFind(b, args.isEmpty ? .undefined : args[0]) else { return .undefined }
            return b.entries[pos].value
        }, name: "get", length: 1), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "has", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBacking(id) else {
                throw VMError.jsException("TypeError: Method Map.prototype.has called on incompatible receiver")
            }
            return .bool(vm.mapFind(b, args.isEmpty ? .undefined : args[0]) != nil)
        }, name: "has", length: 1), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "set", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBacking(id) else {
                throw VMError.jsException("TypeError: Method Map.prototype.set called on incompatible receiver")
            }
            vm.mapSet(b, key: args.count > 0 ? args[0] : .undefined, value: args.count > 1 ? args[1] : .undefined)
            return thisVal
        }, name: "set", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(mapProtoVal, atomId: internAtom("get")), CH_NATIVE_FAST_MAP_GET)
        setNativeFastKind(getProperty(mapProtoVal, atomId: internAtom("has")), CH_NATIVE_FAST_MAP_HAS)
        setNativeFastKind(getProperty(mapProtoVal, atomId: internAtom("set")), CH_NATIVE_FAST_MAP_SET)

        try defineBuiltin(mapProtoVal, name: "delete", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBacking(id) else {
                throw VMError.jsException("TypeError: Method Map.prototype.delete called on incompatible receiver")
            }
            return .bool(vm.mapDelete(b, key: args.isEmpty ? .undefined : args[0]))
        }, name: "delete", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(mapProtoVal, atomId: internAtom("delete")), CH_NATIVE_FAST_MAP_DELETE)

        try defineBuiltin(mapProtoVal, name: "clear", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBacking(id) else {
                throw VMError.jsException("TypeError: Method Map.prototype.clear called on incompatible receiver")
            }
            vm.mapClear(b)
            return .undefined
        }, name: "clear", length: 0), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "getOrInsert", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBacking(id) else {
                throw VMError.jsException("TypeError: Method Map.prototype.getOrInsert called on incompatible receiver")
            }
            let defaultVal = args.count > 1 ? args[1] : .undefined
            vm.collectionIndexRefresh(b)
            let key = vm.collectionKey(args.count > 0 ? args[0] : .undefined)
            if let pos = vm.collectionIndexFind(b, key) { return b.entries[pos].value }
            vm.mapAppend(b, key: key, value: defaultVal)
            return defaultVal
        }, name: "getOrInsert", length: 2), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "getOrInsertComputed", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.mapBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Map.prototype.getOrInsertComputed called on incompatible receiver")
            }
            var key = args.count > 0 ? args[0] : .undefined
            if let n = key.asNumber, n == 0.0 { key = .number(0.0) }
            let cb = args.count > 1 ? args[1] : .undefined
            guard vm.isCallable(cb) else {
                throw VMError.jsException("TypeError: Map.prototype.getOrInsertComputed callback is not a function")
            }
            if let b = vm.mapBacking(id), let pos = vm.mapFind(b, key) {
                return b.entries[pos].value
            }
            let mark = vm.pushTempRoot(thisVal)
            let kIdx = vm.pushTempRoot(key)
            let cbIdx = vm.pushTempRoot(cb)
            defer { vm.popTempRoots(to: mark) }
            let computed = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: kIdx)])
            let curKey = vm.tempRoot(at: kIdx)
            if let bNow = vm.mapBacking(id) {
                vm.mapSet(bNow, key: curKey, value: computed)
            }
            return computed
        }, name: "getOrInsertComputed", length: 2), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "forEach", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.mapBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Map.prototype.forEach called on incompatible receiver")
            }
            guard let cb = args.first, vm.isCallable(cb) else {
                throw VMError.jsException("TypeError: Map.prototype.forEach callback is not a function")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(cb)
            let tArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let b = vm.mapBacking(id), i < b.entries.count {
                let entry = b.entries[i]
                i += 1
                if !entry.alive { continue }
                let thisArg = tArgIdx >= 0 ? vm.tempRoot(at: tArgIdx) : .undefined
                _ = try vm.call(vm.tempRoot(at: cbIdx), thisVal: thisArg, args: [entry.value, entry.key, vm.tempRoot(at: mark)])
            }
            return .undefined
        }, name: "forEach", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(mapProtoVal, atomId: internAtom("forEach")), CH_NATIVE_FAST_MAP_FOR_EACH)

        let mapKeysFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), vm.mapBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Map.prototype.keys called on incompatible receiver")
            }
            return try makeCollectionIterator(vm, target: thisVal, proto: vm.mapIterProto, kind: 0)
        }, name: "keys", length: 0)
        setNativeFastKind(mapKeysFn, CH_NATIVE_FAST_MAP_KEYS)
        try defineBuiltin(mapProtoVal, name: "keys", value: mapKeysFn, attrs: .builtinMethod)

        let mapValuesFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), vm.mapBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Map.prototype.values called on incompatible receiver")
            }
            return try makeCollectionIterator(vm, target: thisVal, proto: vm.mapIterProto, kind: 1)
        }, name: "values", length: 0)
        setNativeFastKind(mapValuesFn, CH_NATIVE_FAST_MAP_VALUES)
        try defineBuiltin(mapProtoVal, name: "values", value: mapValuesFn, attrs: .builtinMethod)

        let mapEntriesFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), vm.mapBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Map.prototype.entries called on incompatible receiver")
            }
            return try makeCollectionIterator(vm, target: thisVal, proto: vm.mapIterProto, kind: 2)
        }, name: "entries", length: 0)
        setNativeFastKind(mapEntriesFn, CH_NATIVE_FAST_MAP_ENTRIES)
        try defineBuiltin(mapProtoVal, name: "entries", value: mapEntriesFn, attrs: .builtinMethod)
        try defineBuiltin(mapProtoVal, name: JSVM.symIterator, value: mapEntriesFn, attrs: .builtinMethod)
        if activeRealmId == 0 {
            self.defaultMapEntriesFn = mapEntriesFn
            let mpShape = heap.rawPtr(mapProto).load(as: ChCellHeader.self).extra
            self.pristineMapProtoShape = mpShape
            self.pristineMapProtoIterSlot = shapes.lookupSlot(shapeId: mpShape, atomId: internAtom(JSVM.symIterator)) ?? .max
        }
        try defineBuiltin(.object(globalObject), name: "Map", value: mapCtor, attrs: .builtinMethod)

        // Set helpers over the backing's ChCollTable index (CollectionIndex.swift)
        @inline(__always)
        func setHasFast(_ vm: JSVM, backing: JSSetBacking, rawVal: JSValue) -> Bool {
            vm.setHas(backing, rawVal)
        }

        @inline(__always)
        func setAddFast(_ vm: JSVM, backing: JSSetBacking, rawVal: JSValue) {
            vm.setAdd(backing, rawVal)
        }

        @inline(__always)
        func setDeleteFast(_ vm: JSVM, backing: JSSetBacking, rawVal: JSValue) -> Bool {
            vm.setDelete(backing, rawVal)
        }

        // Pre-built 1-slot shape for Set/Map instances (slot 0 = cidAtom, non-writable/non-enumerable/non-configurable)
        let collectionShapeId = shapes.transitionAdd(from: shapes.rootShapeId, atomId: cidAtom, inlineCap: ShapeTable.allInline, attrs: [], unique: true).nextShape
        self.collectionShape = collectionShapeId
        statePtr.pointee.collShape = collectionShapeId
        let addAtom = internAtom("add")
        let symIterAtom = internAtom(JSVM.symIterator)

        func allocFreshSet(_ vm: JSVM) throws -> (obj: JSValue, id: UInt32, backing: JSSetBacking) {
            try vm.collectForCollectionTablePressure()
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
            if id <= 0x0FFF_FFFF {
                let objPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.setProto)
                let rawObj = vm.heap.rawPtr(objPtr)
                rawObj.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = collectionShapeId
                rawObj.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[0] = (id << 3) | CH_STAG_SMI
                let backing = JSSetBacking(ownerPtr: objPtr)
                vm.setBackings[id] = backing
                vm.publishCollTable(id: id, owner: backing, table: backing.table)
                return (.object(objPtr), id, backing)
            }
            let objPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.setProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            defer { vm.popTempRoots(to: objIdx) }
            vm.syncFromC()
            let idSv = try vm.heap.packSmallValue(.number(Double(id)), roots: vm)
            let curObjPtr = vm.tempRoot(at: objIdx).asPtr!
            let rawObj = vm.heap.rawPtr(curObjPtr)
            rawObj.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = collectionShapeId
            rawObj.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[0] = idSv.raw
            vm.heap.writeBarrier(container: curObjPtr.raw, stored: idSv)
            vm.syncToC()
            let backing = JSSetBacking(ownerPtr: curObjPtr)
            vm.setBackings[id] = backing
            return (vm.tempRoot(at: objIdx), id, backing)
        }

        func cloneSetBacking(_ vm: JSVM, from srcId: UInt32) throws -> (obj: JSValue, id: UInt32, backing: JSSetBacking) {
            let (outObj, outId, outBacking) = try allocFreshSet(vm)
            if let src = vm.setBacking(srcId) {
                outBacking.entries.reserveCapacity(src.liveCount)
                vm.noteCollectionTableGrowth(outBacking.table, capBefore: 0)
                for e in src.entries where e.alive {
                    setAddFast(vm, backing: outBacking, rawVal: e.value)
                }
            }
            return (outObj, outId, outBacking)
        }

        // ES2025 GetSetRecord(obj): validates obj, coerces size, checks has & keys callables.
        // Pushes (setObj, hasFn, keysFn) onto vm.tempRoots and returns their root indices + size.
        func getSetRecord(_ vm: JSVM, _ obj: JSValue) throws -> (objIdx: Int, size: Double, hasIdx: Int, keysIdx: Int) {
            guard obj.isObject || obj.isClosure else {
                throw VMError.jsException("TypeError: Set operation argument must be an object")
            }
            let objIdx = vm.pushTempRoot(obj)
            let rawSize = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: vm.internAtom("size"))
            let numSize = try vm.toNumberThrowing(rawSize)
            if numSize.isNaN {
                throw VMError.jsException("TypeError: Set-like size cannot be NaN")
            }
            let intSize: Double
            if !numSize.isFinite {
                intSize = numSize
            } else {
                let t = trunc(numSize)
                intSize = (t == 0.0) ? 0.0 : t
            }
            if intSize < 0.0 {
                throw VMError.jsException("RangeError: Set-like size must be non-negative")
            }
            let hasFn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: vm.internAtom("has"))
            guard vm.isCallable(hasFn) else {
                throw VMError.jsException("TypeError: Set-like 'has' property is not a function")
            }
            let hasIdx = vm.pushTempRoot(hasFn)
            let keysFn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: vm.internAtom("keys"))
            guard vm.isCallable(keysFn) else {
                throw VMError.jsException("TypeError: Set-like 'keys' property is not a function")
            }
            let keysIdx = vm.pushTempRoot(keysFn)
            return (objIdx, intSize, hasIdx, keysIdx)
        }

        // ES2025 GetKeysIterator(setRecord): returns (iterIdx, nextIdx) rooted on vm.tempRoots.
        func getKeysIterator(_ vm: JSVM, objIdx: Int, keysIdx: Int) throws -> (iterIdx: Int, nextIdx: Int) {
            let iter = try vm.call(vm.tempRoot(at: keysIdx), thisVal: vm.tempRoot(at: objIdx), args: [])
            guard iter.isObject || iter.isClosure else {
                throw VMError.jsException("TypeError: Set-like keys() did not return an object")
            }
            let iterIdx = vm.pushTempRoot(iter)
            let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: iterIdx), atomId: vm.internAtom("next"))
            guard vm.isCallable(nextFn) else {
                throw VMError.jsException("TypeError: Iterator next is not a function")
            }
            let nextIdx = vm.pushTempRoot(nextFn)
            return (iterIdx, nextIdx)
        }

        func stepKeysIterator(_ vm: JSVM, iterIdx: Int, nextIdx: Int) throws -> JSValue? {
            let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: iterIdx), args: [])
            guard step.isObject || step.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            let sIdx = vm.pushTempRoot(step)
            defer { vm.popTempRoots(to: sIdx) }
            if vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: doneAtom)) {
                return nil
            }
            return try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: valueAtom)
        }

        // Set
        var defaultSetAddFnId: UInt32 = UInt32.max
        var pristineSetProtoShape: UInt32 = 0
        var pristineSetProtoAddSlot: UInt32 = UInt32.max
        let setCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Set requires 'new'")
        }, name: "Set", length: 0, isConstructor: true, constructor: { vm, _, args in
            let mark = vm.tempRoots.count
            let iterIdx = (args.count > 0 && !args[0].isUndefined && !args[0].isNull) ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let (setObj, _, backing) = try allocFreshSet(vm)
            let objIdx = vm.pushTempRoot(setObj)
            if iterIdx >= 0 {
                let iterVal = vm.tempRoot(at: iterIdx)
                // Fast path: plain JS array with unmodified Set.prototype.add & Array.prototype[Symbol.iterator]
                if vm.isArrayValue(iterVal), let arrPtr = iterVal.asPtr, !arrPtr.isNull {
                    let hdr = vm.heap.rawPtr(arrPtr).load(as: ChCellHeader.self)
                    if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0 {
                        var isDefaultAdd = false
                        let spRaw = vm.heap.rawPtr(vm.setProto)
                        let spHdr = spRaw.load(as: ChCellHeader.self)
                        if pristineSetProtoShape != 0 && spHdr.extra == pristineSetProtoShape && pristineSetProtoAddSlot < UInt32(spHdr.aux) {
                            let addSv = spRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[Int(pristineSetProtoAddSlot)]
                            if (addSv & CH_STAG_MASK) == CH_STAG_OBJECT {
                                let aOff = addSv & ~7
                                if aOff != 0 {
                                    let aHdr = vm.heap.rawPtr(HeapPtr32(unchecked: aOff)).load(as: ChCellHeader.self)
                                    isDefaultAdd = (UInt32(aHdr.kind) == CH_CELL_NATIVE_FN && aHdr.extra == defaultSetAddFnId)
                                }
                            }
                        } else {
                            let addFn = vm.getProperty(.object(vm.setProto), atomId: addAtom)
                            if addFn.isObject, let ap = addFn.asPtr, !ap.isNull {
                                let aHdr = vm.heap.rawPtr(ap).load(as: ChCellHeader.self)
                                isDefaultAdd = (UInt32(aHdr.kind) == CH_CELL_NATIVE_FN && aHdr.extra == defaultSetAddFnId)
                            }
                        }
                        if isDefaultAdd {
                            let ac = vm.heap.rawPtr(arrPtr).load(as: ChArrayCell.self)
                            var isDefaultArrIter = false
                            let pArrShape = vm.statePtr.pointee.pristineArrayProtoShape
                            let pIterSlot = vm.statePtr.pointee.pristineArrayProtoIterSlot
                            if ac.proto == vm.arrayProto.raw && pArrShape != 0 && pIterSlot != UInt32.max {
                                let apRaw = vm.heap.rawPtr(vm.arrayProto)
                                let apCell = apRaw.load(as: ChObjectCell.self)
                                if apCell.header.extra == pArrShape {
                                    var iterSv: UInt32 = CH_SV_EMPTY
                                    if pIterSlot < UInt32(apCell.header.aux) {
                                        iterSv = apRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[Int(pIterSlot)]
                                    } else if apCell.overflow != 0 {
                                        let ovIdx = Int(pIterSlot - UInt32(apCell.header.aux))
                                        let ovRaw = vm.heap.rawPtr(HeapPtr32(unchecked: apCell.overflow))
                                        let ovSa = ovRaw.load(as: ChSmallValueArrayCell.self)
                                        if ovIdx < Int(ovSa.len) {
                                            iterSv = ovRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)[ovIdx]
                                        }
                                    }
                                    if iterSv != CH_SV_EMPTY {
                                        isDefaultArrIter = vm.usesIntrinsicArrayIteration(vm.heap.unpackSmallValue(SmallValue(raw: iterSv)))
                                    }
                                } else {
                                    isDefaultArrIter = vm.usesIntrinsicArrayIteration(vm.getProperty(iterVal, atomId: symIterAtom))
                                }
                            } else {
                                isDefaultArrIter = vm.usesIntrinsicArrayIteration(vm.getProperty(iterVal, atomId: symIterAtom))
                            }
                            if isDefaultArrIter && ac.storage != 0 {
                                let len = Int(hdr.extra)
                                if len > 0 {
                                    let capBefore = backing.table.pointee.cap
                                    backing.entries.reserveCapacity(len)
                                    vm.noteCollectionTableGrowth(backing.table, capBefore: capBefore)
                                    var slotCap = 8
                                    while slotCap < (len + 1) * 2 { slotCap <<= 1 }
                                    JSCollTables.resetSlots(backing.table, count: slotCap)
                                }
                                let stRaw = vm.heap.rawPtr(HeapPtr32(unchecked: ac.storage))
                                if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                                    let da = stRaw.load(as: ChDoubleArrayCell.self)
                                    let n = min(len, Int(da.len))
                                    let elems = stRaw.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                                    for i in 0..<n {
                                        setAddFast(vm, backing: backing, rawVal: .number(elems[i]))
                                    }
                                    for _ in n..<len {
                                        setAddFast(vm, backing: backing, rawVal: .undefined)
                                    }
                                } else {
                                    let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                                    let n = min(len, Int(sa.len))
                                    let elems = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                    // Direct insert fast path for brand-new empty Set backing when all elements are SMIs.
                                    if n == len && n > 0, let slots = backing.table.pointee.slots, let ents = backing.table.pointee.entries {
                                        let mask = Int(backing.table.pointee.slotCount) - 1
                                        var writePos = 0
                                        var idx = 0
                                        while idx < n {
                                            let sv = elems[idx]
                                            if (sv & CH_STAG_MASK) != CH_STAG_SMI { break }
                                            let d = Double(Int32(bitPattern: sv) >> 3)
                                            let rawBits = JSValue.number(d).raw
                                            let h = JSVM.collectionMix(rawBits)
                                            var si = Int(h) & mask
                                            var found = false
                                            while true {
                                                let s = slots[si]
                                                if s == CH_COLL_EMPTY_SLOT { break }
                                                let p = Int(s - 1)
                                                if ents[p].key == rawBits {
                                                    found = true
                                                    break
                                                }
                                                si = (si + 1) & mask
                                            }
                                            if !found {
                                                ents[writePos] = ChCollEntry(key: rawBits, value: JSValue.undefined.raw, hash: h, alive: 1, byAddress: 0, pad: 0)
                                                slots[si] = UInt32(writePos + 1)
                                                writePos += 1
                                            }
                                            idx += 1
                                        }
                                        backing.table.pointee.count = UInt32(writePos)
                                        backing.table.pointee.liveCount = UInt32(writePos)
                                        backing.table.pointee.used = UInt32(writePos)
                                        while idx < n {
                                            let sv = elems[idx]
                                            let el: JSValue = (sv == CH_SV_EMPTY) ? .undefined : vm.heap.unpackSmallValue(SmallValue(raw: sv))
                                            setAddFast(vm, backing: backing, rawVal: el)
                                            idx += 1
                                        }
                                    } else {
                                        for i in 0..<n {
                                            let sv = elems[i]
                                            let el: JSValue = (sv == CH_SV_EMPTY) ? .undefined : vm.heap.unpackSmallValue(SmallValue(raw: sv))
                                            setAddFast(vm, backing: backing, rawVal: el)
                                        }
                                        for _ in n..<len {
                                            setAddFast(vm, backing: backing, rawVal: .undefined)
                                        }
                                    }
                                }
                                return vm.tempRoot(at: objIdx)
                            }
                        }
                    }
                }
                let addFn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: addAtom)
                guard vm.isCallable(addFn) else {
                    throw VMError.jsException("TypeError: Set.prototype.add is not a function")
                }
                let addIdx = vm.pushTempRoot(addFn)
                let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: iterIdx), atomId: symIterAtom)
                guard vm.isCallable(iterMethod) else {
                    throw VMError.jsException("TypeError: Argument is not iterable")
                }
                let iter = try vm.call(iterMethod, thisVal: vm.tempRoot(at: iterIdx), args: [])
                guard iter.isObject || iter.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let itIdx = vm.pushTempRoot(iter)
                let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: vm.internAtom("next"))
                guard vm.isCallable(nextFn) else {
                    throw VMError.jsException("TypeError: Iterator next is not a function")
                }
                let nextIdx = vm.pushTempRoot(nextFn)
                while true {
                    guard let el = try stepKeysIterator(vm, iterIdx: itIdx, nextIdx: nextIdx) else { break }
                    do {
                        _ = try vm.call(vm.tempRoot(at: addIdx), thisVal: vm.tempRoot(at: objIdx), args: [el])
                    } catch {
                        vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                        throw error
                    }
                }
            }
            return vm.tempRoot(at: objIdx)
        }, prototype: setProto)

        let setSpeciesGetter: NativeFunction = { _, thisVal, _ in thisVal }
        try defineAccessorValue(
            on: setCtor,
            name: "\(JSVM.symPrefix)species",
            getter: setSpeciesGetter,
            setter: nil,
            getterValue: try registerNativeFunction(setSpeciesGetter, name: "get [Symbol.species]", length: 0),
            attrs: [.configurable]
        )

        let setProtoVal = JSValue.object(setProto)
        try defineBuiltin(setProtoVal, name: "constructor", value: setCtor, attrs: .builtinMethod)
        try defineBuiltin(setProtoVal, name: JSVM.symToStringTag, value: try allocString("Set", oldGen: true), attrs: .builtinMeta)

        let setSizeGetter: NativeFunction = { vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBacking(id) else {
                throw VMError.jsException("TypeError: Method get Set.prototype.size called on incompatible receiver")
            }
            return .number(Double(b.liveCount))
        }
        try defineAccessor(on: setProto, name: "size", getter: setSizeGetter, setter: nil, getterValue: try registerNativeFunction(setSizeGetter, name: "get size", length: 0), attrs: [.configurable])

        try defineBuiltin(setProtoVal, name: "has", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBacking(id) else {
                throw VMError.jsException("TypeError: Method Set.prototype.has called on incompatible receiver")
            }
            let val = args.isEmpty ? .undefined : args[0]
            return .bool(setHasFast(vm, backing: b, rawVal: val))
        }, name: "has", length: 1), attrs: .builtinMethod)

        let setAddBuiltin = try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBacking(id) else {
                throw VMError.jsException("TypeError: Method Set.prototype.add called on incompatible receiver")
            }
            let val = args.isEmpty ? .undefined : args[0]
            setAddFast(vm, backing: b, rawVal: val)
            return thisVal
        }, name: "add", length: 1)
        if let ap = setAddBuiltin.asPtr, !ap.isNull {
            defaultSetAddFnId = heap.rawPtr(ap).load(as: ChCellHeader.self).extra
        }
        try defineBuiltin(setProtoVal, name: "add", value: setAddBuiltin, attrs: .builtinMethod)
        setNativeFastKind(getProperty(setProtoVal, atomId: internAtom("has")), CH_NATIVE_FAST_SET_HAS)
        setNativeFastKind(setAddBuiltin, CH_NATIVE_FAST_SET_ADD)

        try defineBuiltin(setProtoVal, name: "delete", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBacking(id) else {
                throw VMError.jsException("TypeError: Method Set.prototype.delete called on incompatible receiver")
            }
            let val = args.isEmpty ? .undefined : args[0]
            return .bool(setDeleteFast(vm, backing: b, rawVal: val))
        }, name: "delete", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(setProtoVal, atomId: internAtom("delete")), CH_NATIVE_FAST_SET_DELETE)

        try defineBuiltin(setProtoVal, name: "clear", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBacking(id) else {
                throw VMError.jsException("TypeError: Method Set.prototype.clear called on incompatible receiver")
            }
            vm.setClear(b)
            return .undefined
        }, name: "clear", length: 0), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "forEach", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.forEach called on incompatible receiver")
            }
            guard let cb = args.first, vm.isCallable(cb) else {
                throw VMError.jsException("TypeError: Set.prototype.forEach callback is not a function")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(cb)
            let tArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let b = vm.setBacking(id), i < b.entries.count {
                let e = b.entries[i]; i += 1
                if !e.alive { continue }
                let thisArg = tArgIdx >= 0 ? vm.tempRoot(at: tArgIdx) : .undefined
                _ = try vm.call(vm.tempRoot(at: cbIdx), thisVal: thisArg, args: [e.value, e.value, vm.tempRoot(at: mark)])
            }
            return .undefined
        }, name: "forEach", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(setProtoVal, atomId: internAtom("forEach")), CH_NATIVE_FAST_SET_FOR_EACH)

        let setValuesFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.values called on incompatible receiver")
            }
            return try makeCollectionIterator(vm, target: thisVal, proto: vm.setIterProto, kind: 1)
        }, name: "values", length: 0)
        setNativeFastKind(setValuesFn, CH_NATIVE_FAST_SET_VALUES)
        self.defaultSetValuesFn = setValuesFn
        try defineBuiltin(setProtoVal, name: "values", value: setValuesFn, attrs: .builtinMethod)
        try defineBuiltin(setProtoVal, name: "keys", value: setValuesFn, attrs: .builtinMethod)
        try defineBuiltin(setProtoVal, name: JSVM.symIterator, value: setValuesFn, attrs: .builtinMethod)
        let setEntriesFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.entries called on incompatible receiver")
            }
            return try makeCollectionIterator(vm, target: thisVal, proto: vm.setIterProto, kind: 2)
        }, name: "entries", length: 0)
        setNativeFastKind(setEntriesFn, CH_NATIVE_FAST_SET_ENTRIES)
        try defineBuiltin(setProtoVal, name: "entries", value: setEntriesFn, attrs: .builtinMethod)

        // ES2025 Set Methods: union, intersection, difference, symmetricDifference,
        // isSubsetOf, isSupersetOf, isDisjointFrom
        try defineBuiltin(setProtoVal, name: "union", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.union called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let other = args.isEmpty ? .undefined : args[0]
            let rec = try getSetRecord(vm, other)
            let (itIdx, nextIdx) = try getKeysIterator(vm, objIdx: rec.objIdx, keysIdx: rec.keysIdx)
            let (resObj, resId, _) = try cloneSetBacking(vm, from: id)
            let resIdx = vm.pushTempRoot(resObj)
            while let nextVal = try stepKeysIterator(vm, iterIdx: itIdx, nextIdx: nextIdx) {
                if let resB = vm.setBacking(resId) {
                    setAddFast(vm, backing: resB, rawVal: nextVal)
                }
            }
            return vm.tempRoot(at: resIdx)
        }, name: "union", length: 1), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "intersection", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.intersection called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let other = args.isEmpty ? .undefined : args[0]
            let rec = try getSetRecord(vm, other)
            let (resObj, resId, _) = try allocFreshSet(vm)
            let resIdx = vm.pushTempRoot(resObj)
            let thisCount = Double(vm.setBacking(id)?.liveCount ?? 0)
            if thisCount <= rec.size {
                var i = 0
                while let curB = vm.setBacking(id), i < curB.entries.count {
                    let e = curB.entries[i]; i += 1
                    if !e.alive { continue }
                    let eIdx = vm.pushTempRoot(e.value)
                    let inOther = vm.isTruthy(try vm.call(vm.tempRoot(at: rec.hasIdx), thisVal: vm.tempRoot(at: rec.objIdx), args: [vm.tempRoot(at: eIdx)]))
                    if inOther, let resB = vm.setBacking(resId) {
                        setAddFast(vm, backing: resB, rawVal: vm.tempRoot(at: eIdx))
                    }
                    vm.popTempRoots(to: eIdx)
                }
            } else {
                let (itIdx, nextIdx) = try getKeysIterator(vm, objIdx: rec.objIdx, keysIdx: rec.keysIdx)
                while let nextVal = try stepKeysIterator(vm, iterIdx: itIdx, nextIdx: nextIdx) {
                    if let curB = vm.setBacking(id), setHasFast(vm, backing: curB, rawVal: nextVal),
                       let resB = vm.setBacking(resId) {
                        setAddFast(vm, backing: resB, rawVal: nextVal)
                    }
                }
            }
            return vm.tempRoot(at: resIdx)
        }, name: "intersection", length: 1), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "difference", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.difference called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let other = args.isEmpty ? .undefined : args[0]
            let rec = try getSetRecord(vm, other)
            let (resObj, resId, _) = try cloneSetBacking(vm, from: id)
            let resIdx = vm.pushTempRoot(resObj)
            let thisCount = Double(vm.setBacking(id)?.liveCount ?? 0)
            if thisCount <= rec.size {
                var i = 0
                while let resB = vm.setBacking(resId), i < resB.entries.count {
                    let e = resB.entries[i]; i += 1
                    if !e.alive { continue }
                    let eIdx = vm.pushTempRoot(e.value)
                    let inOther = vm.isTruthy(try vm.call(vm.tempRoot(at: rec.hasIdx), thisVal: vm.tempRoot(at: rec.objIdx), args: [vm.tempRoot(at: eIdx)]))
                    if inOther, let curResB = vm.setBacking(resId) {
                        _ = setDeleteFast(vm, backing: curResB, rawVal: vm.tempRoot(at: eIdx))
                    }
                    vm.popTempRoots(to: eIdx)
                }
            } else {
                let (itIdx, nextIdx) = try getKeysIterator(vm, objIdx: rec.objIdx, keysIdx: rec.keysIdx)
                while let nextVal = try stepKeysIterator(vm, iterIdx: itIdx, nextIdx: nextIdx) {
                    if let curResB = vm.setBacking(resId) {
                        _ = setDeleteFast(vm, backing: curResB, rawVal: nextVal)
                    }
                }
            }
            return vm.tempRoot(at: resIdx)
        }, name: "difference", length: 1), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "symmetricDifference", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.symmetricDifference called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let other = args.isEmpty ? .undefined : args[0]
            let rec = try getSetRecord(vm, other)
            let (itIdx, nextIdx) = try getKeysIterator(vm, objIdx: rec.objIdx, keysIdx: rec.keysIdx)
            let (resObj, resId, _) = try cloneSetBacking(vm, from: id)
            let resIdx = vm.pushTempRoot(resObj)
            while let nextVal = try stepKeysIterator(vm, iterIdx: itIdx, nextIdx: nextIdx) {
                if let curResB = vm.setBacking(resId), let origB = vm.setBacking(id) {
                    let inResult = setHasFast(vm, backing: curResB, rawVal: nextVal)
                    if setHasFast(vm, backing: origB, rawVal: nextVal) {
                        if inResult { _ = setDeleteFast(vm, backing: curResB, rawVal: nextVal) }
                    } else {
                        if !inResult { setAddFast(vm, backing: curResB, rawVal: nextVal) }
                    }
                }
            }
            return vm.tempRoot(at: resIdx)
        }, name: "symmetricDifference", length: 1), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "isSubsetOf", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.isSubsetOf called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let other = args.isEmpty ? .undefined : args[0]
            let rec = try getSetRecord(vm, other)
            let thisCount = Double(vm.setBacking(id)?.liveCount ?? 0)
            if thisCount > rec.size { return .bool(false) }
            var i = 0
            while let curB = vm.setBacking(id), i < curB.entries.count {
                let e = curB.entries[i]; i += 1
                if !e.alive { continue }
                let inOther = vm.isTruthy(try vm.call(vm.tempRoot(at: rec.hasIdx), thisVal: vm.tempRoot(at: rec.objIdx), args: [e.value]))
                if !inOther { return .bool(false) }
            }
            return .bool(true)
        }, name: "isSubsetOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "isSupersetOf", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.isSupersetOf called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let other = args.isEmpty ? .undefined : args[0]
            let rec = try getSetRecord(vm, other)
            let thisCount = Double(vm.setBacking(id)?.liveCount ?? 0)
            if thisCount < rec.size { return .bool(false) }
            let (itIdx, nextIdx) = try getKeysIterator(vm, objIdx: rec.objIdx, keysIdx: rec.keysIdx)
            while let nextVal = try stepKeysIterator(vm, iterIdx: itIdx, nextIdx: nextIdx) {
                if let curB = vm.setBacking(id), !setHasFast(vm, backing: curB, rawVal: nextVal) {
                    try vm.iteratorCloseNormal(vm.tempRoot(at: itIdx))
                    return .bool(false)
                }
            }
            return .bool(true)
        }, name: "isSupersetOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "isDisjointFrom", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBacking(id) != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.isDisjointFrom called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let other = args.isEmpty ? .undefined : args[0]
            let rec = try getSetRecord(vm, other)
            let thisCount = Double(vm.setBacking(id)?.liveCount ?? 0)
            if thisCount <= rec.size {
                var i = 0
                while let curB = vm.setBacking(id), i < curB.entries.count {
                    let e = curB.entries[i]; i += 1
                    if !e.alive { continue }
                    let inOther = vm.isTruthy(try vm.call(vm.tempRoot(at: rec.hasIdx), thisVal: vm.tempRoot(at: rec.objIdx), args: [e.value]))
                    if inOther { return .bool(false) }
                }
            } else {
                let (itIdx, nextIdx) = try getKeysIterator(vm, objIdx: rec.objIdx, keysIdx: rec.keysIdx)
                while let nextVal = try stepKeysIterator(vm, iterIdx: itIdx, nextIdx: nextIdx) {
                    if let curB = vm.setBacking(id), setHasFast(vm, backing: curB, rawVal: nextVal) {
                        try vm.iteratorCloseNormal(vm.tempRoot(at: itIdx))
                        return .bool(false)
                    }
                }
            }
            return .bool(true)
        }, name: "isDisjointFrom", length: 1), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "Set", value: setCtor, attrs: .builtinMethod)
        let spHdrFinal = heap.rawPtr(setProto).load(as: ChCellHeader.self)
        pristineSetProtoShape = spHdrFinal.extra
        if let s = shapes.lookupSlot(shapeId: pristineSetProtoShape, atomId: addAtom) {
            pristineSetProtoAddSlot = UInt32(s)
        }
        if activeRealmId == 0 {
            self.pristineSetProtoShape = spHdrFinal.extra
            self.pristineSetProtoIterSlot = shapes.lookupSlot(shapeId: spHdrFinal.extra, atomId: symIterAtom) ?? .max
            syncToC()
        }
    }

    // MARK: - WeakMap & WeakSet (Ephemeron GC-Safe)

    private func installWeakCollectionsBuiltins() throws {
        let cidAtom = internAtom(JSVM.collectionIdAtomName)

        func weakKeyPtr(_ vm: JSVM, _ val: JSValue) -> (HeapPtr32, UInt64)? {
            if val.isObject, let p = val.asPtr, !p.isNull { return (p, CH_PTAG_OBJECT) }
            if val.isClosure, let p = val.asPtr, !p.isNull { return (p, CH_PTAG_CLOSURE) }
            if val.isCell, vm.isSymbolValue(val), vm.symbolKeyFor(val) == nil, let p = val.asPtr, !p.isNull {
                return (p, CH_PTAG_CELL)
            }
            return nil
        }

        // WeakMap
        let wmCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor WeakMap requires 'new'")
        }, name: "WeakMap", length: 0, isConstructor: true, constructor: { vm, _, args in
            let mark = vm.tempRoots.count
            let iterIdx = (args.count > 0 && !args[0].isUndefined && !args[0].isNull) ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.weakMapProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
            try vm.setCollectionId(objIdx: objIdx, id: id, cidAtom: cidAtom)
            let backing = JSWeakMapBacking(ownerPtr: vm.tempRoot(at: objIdx).asPtr!)
            vm.weakMapBackings[id] = backing
            vm.publishCollTable(id: id, owner: backing, table: backing.table)
            if iterIdx >= 0 {
                let setFn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: vm.internAtom("set"))
                guard vm.isCallable(setFn) else {
                    throw VMError.jsException("TypeError: WeakMap.prototype.set is not a function")
                }
                let setIdx = vm.pushTempRoot(setFn)
                let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: iterIdx), atomId: vm.internAtom(JSVM.symIterator))
                guard vm.isCallable(iterMethod) else {
                    throw VMError.jsException("TypeError: Argument is not iterable")
                }
                let iter = try vm.call(iterMethod, thisVal: vm.tempRoot(at: iterIdx), args: [])
                guard iter.isObject || iter.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let itIdx = vm.pushTempRoot(iter)
                let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: vm.internAtom("next"))
                guard vm.isCallable(nextFn) else {
                    throw VMError.jsException("TypeError: Iterator next is not a function")
                }
                let nextIdx = vm.pushTempRoot(nextFn)
                let wmDoneAtom = vm.internAtom("done")
                let wmValueAtom = vm.internAtom("value")
                while true {
                    let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                    guard step.isObject || step.isClosure else {
                        throw VMError.jsException("TypeError: Iterator result is not an object")
                    }
                    let sIdx = vm.pushTempRoot(step)
                    let isDone = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: wmDoneAtom))
                    if isDone { vm.popTempRoots(to: sIdx); break }
                    let entry = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: wmValueAtom)
                    vm.popTempRoots(to: sIdx)
                    let eIdx = vm.pushTempRoot(entry)
                    do {
                        guard entry.isObject || entry.isClosure else {
                            throw VMError.jsException("TypeError: Iterator value is not an entry object")
                        }
                        let k = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("0"))
                        let kIdx = vm.pushTempRoot(k)
                        let v = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("1"))
                        _ = try vm.call(vm.tempRoot(at: setIdx), thisVal: vm.tempRoot(at: objIdx), args: [vm.tempRoot(at: kIdx), v])
                    } catch {
                        vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                        throw error
                    }
                    vm.popTempRoots(to: eIdx)
                }
            }
            return vm.tempRoot(at: objIdx)
        }, prototype: weakMapProto)

        let wmProtoVal = JSValue.object(weakMapProto)
        try defineBuiltin(wmProtoVal, name: "constructor", value: wmCtor, attrs: .builtinMethod)
        try defineBuiltin(wmProtoVal, name: JSVM.symToStringTag, value: try allocString("WeakMap", oldGen: true), attrs: .builtinMeta)

        try defineBuiltin(wmProtoVal, name: "get", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakMapBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.get called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else { return .undefined }
            guard let pos = vm.weakMapFind(b, first) else { return .undefined }
            return JSValue(raw: b.table.pointee.entries[pos].value)
        }, name: "get", length: 1), attrs: .builtinMethod)

        try defineBuiltin(wmProtoVal, name: "has", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakMapBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.has called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else { return .bool(false) }
            return .bool(vm.weakMapFind(b, first) != nil)
        }, name: "has", length: 1), attrs: .builtinMethod)

        try defineBuiltin(wmProtoVal, name: "set", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakMapBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.set called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else {
                throw VMError.jsException("TypeError: Invalid value used as weak map key")
            }
            let val = args.count > 1 ? args[1] : .undefined
            vm.weakMapSet(b, key: first, value: val)
            return thisVal
        }, name: "set", length: 2), attrs: .builtinMethod)

        try defineBuiltin(wmProtoVal, name: "delete", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakMapBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.delete called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else { return .bool(false) }
            return .bool(vm.weakMapDelete(b, key: first))
        }, name: "delete", length: 1), attrs: .builtinMethod)

        setNativeFastKind(getProperty(wmProtoVal, atomId: internAtom("get")), CH_NATIVE_FAST_WEAKMAP_GET)
        setNativeFastKind(getProperty(wmProtoVal, atomId: internAtom("has")), CH_NATIVE_FAST_WEAKMAP_HAS)
        setNativeFastKind(getProperty(wmProtoVal, atomId: internAtom("set")), CH_NATIVE_FAST_WEAKMAP_SET)
        setNativeFastKind(getProperty(wmProtoVal, atomId: internAtom("delete")), CH_NATIVE_FAST_WEAKMAP_DELETE)

        // ES2026 WeakMap.prototype.getOrInsert(key, value)
        try defineBuiltin(wmProtoVal, name: "getOrInsert", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakMapBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.getOrInsert called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else {
                throw VMError.jsException("TypeError: Invalid value used as weak map key")
            }
            if let pos = vm.weakMapFind(b, first) {
                return JSValue(raw: b.table.pointee.entries[pos].value)
            }
            let val = args.count > 1 ? args[1] : .undefined
            vm.weakMapAppend(b, key: vm.weakMapKey(first), value: val)
            return val
        }, name: "getOrInsert", length: 2), attrs: .builtinMethod)

        // ES2026 WeakMap.prototype.getOrInsertComputed(key, callbackfn)
        try defineBuiltin(wmProtoVal, name: "getOrInsertComputed", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b0 = vm.weakMapBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.getOrInsertComputed called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else {
                throw VMError.jsException("TypeError: Invalid value used as weak map key")
            }
            let cb = args.count > 1 ? args[1] : .undefined
            guard vm.isCallable(cb) else {
                throw VMError.jsException("TypeError: WeakMap.prototype.getOrInsertComputed callback is not a function")
            }
            if let pos = vm.weakMapFind(b0, first) {
                return JSValue(raw: b0.table.pointee.entries[pos].value)
            }
            let mark = vm.pushTempRoot(thisVal)
            let keyIdx = vm.pushTempRoot(first)
            let cbIdx = vm.pushTempRoot(cb)
            defer { vm.popTempRoots(to: mark) }
            let computed = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: keyIdx)])
            let valIdx = vm.pushTempRoot(computed)
            let curKey = vm.tempRoot(at: keyIdx)
            let curVal = vm.tempRoot(at: valIdx)
            if let b = vm.weakMapBacking(id), weakKeyPtr(vm, curKey) != nil {
                vm.weakMapSet(b, key: curKey, value: curVal)
            }
            return curVal
        }, name: "getOrInsertComputed", length: 2), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "WeakMap", value: wmCtor, attrs: .builtinMethod)

        // WeakSet
        let wsCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor WeakSet requires 'new'")
        }, name: "WeakSet", length: 0, isConstructor: true, constructor: { vm, _, args in
            let mark = vm.tempRoots.count
            let iterIdx = (args.count > 0 && !args[0].isUndefined && !args[0].isNull) ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.weakSetProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
            try vm.setCollectionId(objIdx: objIdx, id: id, cidAtom: cidAtom)
            let backing = JSWeakSetBacking(ownerPtr: vm.tempRoot(at: objIdx).asPtr!)
            vm.weakSetBackings[id] = backing
            vm.publishCollTable(id: id, owner: backing, table: backing.table)
            if iterIdx >= 0 {
                let addFn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: vm.internAtom("add"))
                guard vm.isCallable(addFn) else {
                    throw VMError.jsException("TypeError: WeakSet.prototype.add is not a function")
                }
                let addIdx = vm.pushTempRoot(addFn)
                let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: iterIdx), atomId: vm.internAtom(JSVM.symIterator))
                guard vm.isCallable(iterMethod) else {
                    throw VMError.jsException("TypeError: Argument is not iterable")
                }
                let iter = try vm.call(iterMethod, thisVal: vm.tempRoot(at: iterIdx), args: [])
                guard iter.isObject || iter.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let itIdx = vm.pushTempRoot(iter)
                let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: vm.internAtom("next"))
                guard vm.isCallable(nextFn) else {
                    throw VMError.jsException("TypeError: Iterator next is not a function")
                }
                let nextIdx = vm.pushTempRoot(nextFn)
                let wsDoneAtom = vm.internAtom("done")
                let wsValueAtom = vm.internAtom("value")
                while true {
                    let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                    guard step.isObject || step.isClosure else {
                        throw VMError.jsException("TypeError: Iterator result is not an object")
                    }
                    let sIdx = vm.pushTempRoot(step)
                    let isDone = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: wsDoneAtom))
                    if isDone { vm.popTempRoots(to: sIdx); break }
                    let el = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: wsValueAtom)
                    vm.popTempRoots(to: sIdx)
                    let eIdx = vm.pushTempRoot(el)
                    do {
                        _ = try vm.call(vm.tempRoot(at: addIdx), thisVal: vm.tempRoot(at: objIdx), args: [vm.tempRoot(at: eIdx)])
                    } catch {
                        vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                        throw error
                    }
                    vm.popTempRoots(to: eIdx)
                }
            }
            return vm.tempRoot(at: objIdx)
        }, prototype: weakSetProto)

        let wsProtoVal = JSValue.object(weakSetProto)
        try defineBuiltin(wsProtoVal, name: "constructor", value: wsCtor, attrs: .builtinMethod)
        try defineBuiltin(wsProtoVal, name: JSVM.symToStringTag, value: try allocString("WeakSet", oldGen: true), attrs: .builtinMeta)

        try defineBuiltin(wsProtoVal, name: "has", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakSetBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakSet.prototype.has called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else { return .bool(false) }
            return .bool(vm.weakSetFind(b, first) != nil)
        }, name: "has", length: 1), attrs: .builtinMethod)

        try defineBuiltin(wsProtoVal, name: "add", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakSetBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakSet.prototype.add called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else {
                throw VMError.jsException("TypeError: Invalid value used in weak set")
            }
            vm.weakSetAdd(b, key: first)
            return thisVal
        }, name: "add", length: 1), attrs: .builtinMethod)

        try defineBuiltin(wsProtoVal, name: "delete", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakSetBacking(id) else {
                throw VMError.jsException("TypeError: Method WeakSet.prototype.delete called on incompatible receiver")
            }
            guard let first = args.first, weakKeyPtr(vm, first) != nil else { return .bool(false) }
            return .bool(vm.weakSetDelete(b, key: first))
        }, name: "delete", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(wsProtoVal, atomId: internAtom("has")), CH_NATIVE_FAST_WEAKSET_HAS)
        setNativeFastKind(getProperty(wsProtoVal, atomId: internAtom("add")), CH_NATIVE_FAST_WEAKSET_ADD)
        setNativeFastKind(getProperty(wsProtoVal, atomId: internAtom("delete")), CH_NATIVE_FAST_WEAKSET_DELETE)
        try defineBuiltin(.object(globalObject), name: "WeakSet", value: wsCtor, attrs: .builtinMethod)
    }

    // MARK: - ES6 Proxy (CH_CELL_PROXY)

    private func unpackProxy(_ proxy: JSValue, trapOp: String) throws -> (target: JSValue, handler: JSValue) {
        guard proxy.isObject, let ptr = proxy.asPtr, !ptr.isNull else {
            throw VMError.jsException("TypeError: Expected Proxy")
        }
        let pc = heap.rawPtr(ptr).load(as: ChProxyCell.self)
        guard pc.handler != 0 && pc.target != 0 else {
            throw VMError.jsException("TypeError: Cannot perform '\(trapOp)' on a proxy that has been revoked")
        }
        let tPtr = HeapPtr32(unchecked: pc.target)
        let tHdr = heap.rawPtr(tPtr).load(as: ChCellHeader.self)
        let targetVal: JSValue = UInt32(tHdr.kind) == CH_CELL_CLOSURE ? .closure(tPtr) : .object(tPtr)
        let hPtr = HeapPtr32(unchecked: pc.handler)
        let hHdr = heap.rawPtr(hPtr).load(as: ChCellHeader.self)
        let handlerVal: JSValue = UInt32(hHdr.kind) == CH_CELL_CLOSURE ? .closure(hPtr) : .object(hPtr)
        return (targetVal, handlerVal)
    }

    private func getProxyTrap(_ handler: JSValue, name: String) throws -> JSValue? {
        let trap = try getPropertyThrowing(handler, atomId: internAtom(name))
        if trap.isUndefined || trap.isNull { return nil }
        guard isCallable(trap) else {
            throw VMError.jsException("TypeError: '\(name)' on proxy handler is not a function")
        }
        return trap
    }

    func atomToJSPropertyKey(_ atomId: UInt32) throws -> JSValue {
        if let sym = lookupSymbolByAtomId(atomId) { return sym }
        return try allocString(atomName(atomId))
    }

    private func descriptorAttrs(_ info: OwnPropertyInfo) -> PropAttrs {
        switch info {
        case .data(_, let a), .accessor(_, _, let a): return a
        }
    }

    /// Validate ES6 `ValidateAndApplyPropertyDescriptor` compatibility check (without mutating).
    private func isCompatibleDescriptor(
        extensible: Bool,
        hasValue: Bool, newValue: JSValue,
        hasWritable: Bool, newWritable: Bool,
        hasGet: Bool, newGet: JSValue,
        hasSet: Bool, newSet: JSValue,
        hasEnum: Bool, newEnum: Bool,
        hasConfig: Bool, newConfig: Bool,
        current: OwnPropertyInfo?
    ) -> Bool {
        guard let cur = current else {
            return extensible
        }
        let curAttrs = descriptorAttrs(cur)
        let isDataDesc = hasValue || hasWritable
        let isAccDesc = hasGet || hasSet
        if !curAttrs.contains(.configurable) {
            if hasConfig && newConfig { return false }
            if hasEnum && newEnum != curAttrs.contains(.enumerable) { return false }
            switch cur {
            case .data(let curVal, _):
                if isAccDesc { return false }
                if !curAttrs.contains(.writable) {
                    if hasWritable && newWritable { return false }
                    if hasValue && !sameValue(newValue, curVal) { return false }
                }
            case .accessor(let curGet, let curSet, _):
                if isDataDesc { return false }
                if hasGet && !sameValue(newGet, curGet) { return false }
                if hasSet && !sameValue(newSet, curSet) { return false }
            }
        }
        return true
    }

    func proxyGet(proxy: JSValue, atomId: UInt32, receiver: JSValue) throws -> JSValue {
        let (target, handler) = try unpackProxy(proxy, trapOp: "get")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let recvIdx = pushTempRoot(receiver)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "get") else {
            let curT = tempRoot(at: mark)
            let curR = tempRoot(at: recvIdx)
            if curT == curR {
                return try getPropertyThrowing(curT, atomId: atomId)
            }
            return try lookupPropertyWithReceiver(on: curT, receiver: curR, atomId: atomId)
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(atomId)
        let trapResult = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal, tempRoot(at: recvIdx)])
        let resIdx = pushTempRoot(trapResult)
        let keyStr = atomName(atomId)
        if let targetDesc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: keyStr) {
            let curRes = tempRoot(at: resIdx)
            switch targetDesc {
            case .data(let tVal, let attrs):
                if !attrs.contains(.configurable) && !attrs.contains(.writable) && !sameValue(curRes, tVal) {
                    throw VMError.jsException("TypeError: 'get' on proxy: property '\(keyStr)' is a read-only and non-configurable data property on the proxy target but the proxy did not return its actual value")
                }
            case .accessor(let tGet, _, let attrs):
                if !attrs.contains(.configurable) && tGet.isUndefined && !curRes.isUndefined {
                    throw VMError.jsException("TypeError: 'get' on proxy: property '\(keyStr)' is a non-configurable accessor property without a getter on the proxy target and the proxy did not return undefined")
                }
            }
        }
        return tempRoot(at: resIdx)
    }

    @discardableResult
    func proxySet(proxy: JSValue, atomId: UInt32, value: JSValue, receiver: JSValue) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "set")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let valIdx = pushTempRoot(value)
        let recvIdx = pushTempRoot(receiver)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "set") else {
            return try setPropertyWithReceiver(
                target: tempRoot(at: mark),
                atomId: atomId,
                value: tempRoot(at: valIdx),
                receiver: tempRoot(at: recvIdx)
            )
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(atomId)
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal, tempRoot(at: valIdx), tempRoot(at: recvIdx)])
        if !isTruthy(res) { return false }
        let keyStr = atomName(atomId)
        if let targetDesc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: keyStr) {
            switch targetDesc {
            case .data(let tVal, let attrs):
                if !attrs.contains(.configurable) && !attrs.contains(.writable) && !sameValue(tempRoot(at: valIdx), tVal) {
                    throw VMError.jsException("TypeError: 'set' on proxy: trap returned truish for property '\(keyStr)' which exists in the proxy target as a non-configurable and non-writable data property with a different value")
                }
            case .accessor(_, let tSet, let attrs):
                if !attrs.contains(.configurable) && tSet.isUndefined {
                    throw VMError.jsException("TypeError: 'set' on proxy: trap returned truish for property '\(keyStr)' which exists in the proxy target as a non-configurable and non-writable accessor property without a setter")
                }
            }
        }
        return true
    }

    func proxyHas(proxy: JSValue, key: String) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "has")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "has") else {
            return try hasPropertyInThrowing(tempRoot(at: mark), key: key)
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(internAtom(key))
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal])
        let boolRes = isTruthy(res)
        if !boolRes {
            if let targetDesc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: key) {
                if !descriptorAttrs(targetDesc).contains(.configurable) {
                    throw VMError.jsException("TypeError: 'has' on proxy: trap returned falsish for property '\(key)' which exists in the proxy target as non-configurable")
                }
                if !(try isObjectExtensibleThrowing(tempRoot(at: mark))) {
                    throw VMError.jsException("TypeError: 'has' on proxy: trap returned falsish for property '\(key)' but the proxy target is not extensible")
                }
            }
        }
        return boolRes
    }

    func proxyDeleteProperty(proxy: JSValue, atomId: UInt32) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "deleteProperty")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "deleteProperty") else {
            return try deletePropertyThrowing(tempRoot(at: mark), atomId: atomId)
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(atomId)
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal])
        if !isTruthy(res) { return false }
        let keyStr = atomName(atomId)
        if let targetDesc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: keyStr) {
            if !descriptorAttrs(targetDesc).contains(.configurable) {
                throw VMError.jsException("TypeError: 'deleteProperty' on proxy: trap returned truish for property '\(keyStr)' which is non-configurable in the proxy target")
            }
            if !(try isObjectExtensibleThrowing(tempRoot(at: mark))) {
                throw VMError.jsException("TypeError: 'deleteProperty' on proxy: trap returned truish for property '\(keyStr)' but the proxy target is non-extensible")
            }
        }
        return true
    }

    func proxyGetPrototypeOf(proxy: JSValue) throws -> JSValue {
        let (target, handler) = try unpackProxy(proxy, trapOp: "getPrototypeOf")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "getPrototypeOf") else {
            return try getPrototypeOfThrowing(tempRoot(at: mark))
        }
        let trapIdx = pushTempRoot(trap)
        let handlerProto = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark)])
        guard handlerProto.isNull || handlerProto.isObject || handlerProto.isClosure else {
            throw VMError.jsException("TypeError: 'getPrototypeOf' on proxy: trap returned neither object nor null")
        }
        let pIdx = pushTempRoot(handlerProto)
        if !(try isObjectExtensibleThrowing(tempRoot(at: mark))) {
            let targetProto = try getPrototypeOfThrowing(tempRoot(at: mark))
            if !sameValue(tempRoot(at: pIdx), targetProto) {
                throw VMError.jsException("TypeError: 'getPrototypeOf' on proxy: proxy target is non-extensible but the trap did not return its actual prototype")
            }
        }
        return tempRoot(at: pIdx)
    }

    func proxySetPrototypeOf(proxy: JSValue, proto: JSValue) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "setPrototypeOf")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let pIdx = pushTempRoot(proto)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "setPrototypeOf") else {
            return try setPrototypeOfThrowing(tempRoot(at: mark), tempRoot(at: pIdx))
        }
        let trapIdx = pushTempRoot(trap)
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), tempRoot(at: pIdx)])
        if !isTruthy(res) { return false }
        if !(try isObjectExtensibleThrowing(tempRoot(at: mark))) {
            let targetProto = try getPrototypeOfThrowing(tempRoot(at: mark))
            if !sameValue(tempRoot(at: pIdx), targetProto) {
                throw VMError.jsException("TypeError: 'setPrototypeOf' on proxy: trap returned truish for setting a new prototype on the non-extensible proxy target")
            }
        }
        return true
    }

    func proxyIsExtensible(proxy: JSValue) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "isExtensible")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "isExtensible") else {
            return try isObjectExtensibleThrowing(tempRoot(at: mark))
        }
        let trapIdx = pushTempRoot(trap)
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark)])
        let boolRes = isTruthy(res)
        let targetRes = try isObjectExtensibleThrowing(tempRoot(at: mark))
        if boolRes != targetRes {
            throw VMError.jsException("TypeError: 'isExtensible' on proxy: trap result does not reflect extensibility of proxy target")
        }
        return boolRes
    }

    func proxyPreventExtensions(proxy: JSValue) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "preventExtensions")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "preventExtensions") else {
            return try preventObjectExtensionsThrowing(tempRoot(at: mark))
        }
        let trapIdx = pushTempRoot(trap)
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark)])
        let boolRes = isTruthy(res)
        if boolRes {
            if try isObjectExtensibleThrowing(tempRoot(at: mark)) {
                throw VMError.jsException("TypeError: 'preventExtensions' on proxy: trap returned truish but the proxy target is extensible")
            }
        }
        return boolRes
    }

    func proxyApply(proxy: JSValue, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        guard isCallable(proxy) else {
            throw VMError.jsException("TypeError: proxy is not a function")
        }
        let (target, handler) = try unpackProxy(proxy, trapOp: "apply")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let thisIdx = pushTempRoot(thisVal)
        var argRoots: [Int] = []
        for a in args { argRoots.append(pushTempRoot(a)) }
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "apply") else {
            let argVals = argRoots.map { tempRoot(at: $0) }
            return try call(tempRoot(at: mark), thisVal: tempRoot(at: thisIdx), args: argVals)
        }
        let trapIdx = pushTempRoot(trap)
        let argArr = try allocArray(capacity: argRoots.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let arrIdx = pushTempRoot(argArr)
        for r in argRoots {
            try arrayPush(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: r))
        }
        return try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), tempRoot(at: thisIdx), tempRoot(at: arrIdx)])
    }

    func proxyConstruct(proxy: JSValue, args: UnsafeBufferPointer<JSValue>, newTarget: JSValue? = nil) throws -> JSValue {
        guard isConstructorValue(proxy) else {
            throw VMError.jsException("TypeError: proxy is not a constructor")
        }
        let (target, handler) = try unpackProxy(proxy, trapOp: "construct")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let ntIdx = pushTempRoot(newTarget ?? proxy)
        var argRoots: [Int] = []
        for a in args { argRoots.append(pushTempRoot(a)) }
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "construct") else {
            let argVals = argRoots.map { tempRoot(at: $0) }
            return try argVals.withUnsafeBufferPointer { buf in
                try constructValue(tempRoot(at: mark), args: buf, newTarget: tempRoot(at: ntIdx))
            }
        }
        let trapIdx = pushTempRoot(trap)
        let argArr = try allocArray(capacity: argRoots.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let arrIdx = pushTempRoot(argArr)
        for r in argRoots {
            try arrayPush(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: r))
        }
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), tempRoot(at: arrIdx), tempRoot(at: ntIdx)])
        guard res.isObject || res.isClosure else {
            throw VMError.jsException("TypeError: 'construct' on proxy: trap returned non-object")
        }
        return res
    }

    func proxyOwnKeys(proxy: JSValue) throws -> JSValue {
        let (target, handler) = try unpackProxy(proxy, trapOp: "ownKeys")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "ownKeys") else {
            let curT = tempRoot(at: mark)
            if isProxyValue(curT) {
                return try proxyOwnKeys(proxy: curT)
            }
            let names = try ownPropertyNamesArray(curT, onlyEnumerable: false)
            let namesIdx = pushTempRoot(names)
            let syms = try ownPropertySymbolsArray(tempRoot(at: mark))
            let symsIdx = pushTempRoot(syms)
            let slen = getArrayLikeLength(syms)
            for i in 0..<slen {
                let s = getIndexedElement(tempRoot(at: symsIdx), index: i)
                try arrayPush(arrayVal: tempRoot(at: namesIdx), element: s)
            }
            return tempRoot(at: namesIdx)
        }
        let trapIdx = pushTempRoot(trap)
        let trapResObj = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark)])
        guard trapResObj.isObject || trapResObj.isClosure else {
            throw VMError.jsException("TypeError: 'ownKeys' on proxy: trap result is not an object")
        }
        let trIdx = pushTempRoot(trapResObj)
        let len = try getArrayLikeLengthThrowing(tempRoot(at: trIdx))
        let outArr = try allocArray(capacity: len, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let outIdx = pushTempRoot(outArr)
        var trapKeySet = Set<String>()
        trapKeySet.reserveCapacity(len)
        for i in 0..<len {
            let el = try getPropertyThrowing(tempRoot(at: trIdx), atomId: internAtom(String(i)))
            let isStr = el.isString && !isSymbolValue(el)
            let isSym = isSymbolValue(el)
            guard isStr || isSym else {
                throw VMError.jsException("TypeError: 'ownKeys' on proxy: trap returned non-string/non-symbol key")
            }
            let keyStr = try toPropertyKey(el)
            if !trapKeySet.insert(keyStr).inserted {
                throw VMError.jsException("TypeError: 'ownKeys' on proxy: trap returned duplicate entries")
            }
            try arrayPush(arrayVal: tempRoot(at: outIdx), element: el)
        }

        let extensibleTarget = try isObjectExtensibleThrowing(tempRoot(at: mark))
        // Collect target own keys (string + symbol)
        let tNames = try ownPropertyNamesArray(tempRoot(at: mark), onlyEnumerable: false)
        let tNamesIdx = pushTempRoot(tNames)
        let tSyms = try ownPropertySymbolsArray(tempRoot(at: mark))
        let tSymsIdx = pushTempRoot(tSyms)
        var targetKeys: [String] = []
        let tnLen = getArrayLikeLength(tempRoot(at: tNamesIdx))
        for i in 0..<tnLen {
            let k = getIndexedElement(tempRoot(at: tNamesIdx), index: i)
            if let ks = readString(k) { targetKeys.append(ks) }
        }
        let tsLen = getArrayLikeLength(tempRoot(at: tSymsIdx))
        for i in 0..<tsLen {
            let k = getIndexedElement(tempRoot(at: tSymsIdx), index: i)
            targetKeys.append(try toPropertyKey(k))
        }

        var targetNonConfig: [String] = []
        var targetConfig: [String] = []
        for tk in targetKeys {
            if let desc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: tk) {
                if descriptorAttrs(desc).contains(.configurable) {
                    targetConfig.append(tk)
                } else {
                    targetNonConfig.append(tk)
                }
            }
        }
        if extensibleTarget && targetNonConfig.isEmpty {
            return tempRoot(at: outIdx)
        }
        var unchecked = trapKeySet
        for nk in targetNonConfig {
            if unchecked.remove(nk) == nil {
                throw VMError.jsException("TypeError: 'ownKeys' on proxy: trap result did not include non-configurable key '\(nk)'")
            }
        }
        if extensibleTarget {
            return tempRoot(at: outIdx)
        }
        for ck in targetConfig {
            if unchecked.remove(ck) == nil {
                throw VMError.jsException("TypeError: 'ownKeys' on proxy: trap result did not include key '\(ck)' of non-extensible target")
            }
        }
        if !unchecked.isEmpty {
            throw VMError.jsException("TypeError: 'ownKeys' on proxy: trap returned extra keys but proxy target is non-extensible")
        }
        return tempRoot(at: outIdx)
    }

    func proxyGetOwnPropertyDescriptor(proxy: JSValue, key: String) throws -> OwnPropertyInfo? {
        let (target, handler) = try unpackProxy(proxy, trapOp: "getOwnPropertyDescriptor")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "getOwnPropertyDescriptor") else {
            return try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: key)
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(internAtom(key))
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal])
        guard res.isUndefined || res.isObject || res.isClosure else {
            throw VMError.jsException("TypeError: 'getOwnPropertyDescriptor' on proxy: trap returned neither object nor undefined")
        }
        let rIdx = pushTempRoot(res)
        let targetDesc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: key)
        if tempRoot(at: rIdx).isUndefined {
            if let td = targetDesc {
                if !descriptorAttrs(td).contains(.configurable) {
                    throw VMError.jsException("TypeError: 'getOwnPropertyDescriptor' on proxy: trap returned undefined for property '\(key)' which is non-configurable in the proxy target")
                }
                if !(try isObjectExtensibleThrowing(tempRoot(at: mark))) {
                    throw VMError.jsException("TypeError: 'getOwnPropertyDescriptor' on proxy: trap returned undefined for property '\(key)' which exists in the non-extensible proxy target")
                }
            }
            return nil
        }

        // Parse and validate ToPropertyDescriptor(trapResultObj)
        let extensibleTarget = try isObjectExtensibleThrowing(tempRoot(at: mark))
        let hasEnum = try hasPropertyInThrowing(tempRoot(at: rIdx), key: "enumerable")
        let reqEnum = hasEnum ? isTruthy(try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("enumerable"))) : false
        let hasConfig = try hasPropertyInThrowing(tempRoot(at: rIdx), key: "configurable")
        let reqConfig = hasConfig ? isTruthy(try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("configurable"))) : false
        let hasVal = try hasPropertyInThrowing(tempRoot(at: rIdx), key: "value")
        let valVal = hasVal ? try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("value")) : .undefined
        let valIdx = pushTempRoot(valVal)
        let hasW = try hasPropertyInThrowing(tempRoot(at: rIdx), key: "writable")
        let reqW = hasW ? isTruthy(try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("writable"))) : false
        let hasG = try hasPropertyInThrowing(tempRoot(at: rIdx), key: "get")
        let getVal = hasG ? try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("get")) : .undefined
        let getIdx = pushTempRoot(getVal)
        if hasG && !tempRoot(at: getIdx).isUndefined && !isCallable(tempRoot(at: getIdx)) {
            throw VMError.jsException("TypeError: Getter must be a function")
        }
        let hasS = try hasPropertyInThrowing(tempRoot(at: rIdx), key: "set")
        let setVal = hasS ? try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("set")) : .undefined
        let setIdx = pushTempRoot(setVal)
        if hasS && !tempRoot(at: setIdx).isUndefined && !isCallable(tempRoot(at: setIdx)) {
            throw VMError.jsException("TypeError: Setter must be a function")
        }
        if (hasG || hasS) && (hasVal || hasW) {
            throw VMError.jsException("TypeError: Invalid property descriptor. Cannot both specify accessors and a value or writable attribute")
        }

        let isAccessor = hasG || hasS
        var attrs: PropAttrs = []
        if reqEnum { attrs.insert(.enumerable) }
        if reqConfig { attrs.insert(.configurable) }
        if !isAccessor && reqW { attrs.insert(.writable) }

        // CompletePropertyDescriptor compatibility check
        let compat = isCompatibleDescriptor(
            extensible: extensibleTarget,
            hasValue: !isAccessor, newValue: tempRoot(at: valIdx),
            hasWritable: !isAccessor, newWritable: reqW,
            hasGet: isAccessor, newGet: tempRoot(at: getIdx),
            hasSet: isAccessor, newSet: tempRoot(at: setIdx),
            hasEnum: true, newEnum: reqEnum,
            hasConfig: true, newConfig: reqConfig,
            current: targetDesc
        )
        if !compat {
            throw VMError.jsException("TypeError: 'getOwnPropertyDescriptor' on proxy: trap reported incompatibility with target for property '\(key)'")
        }
        if !reqConfig {
            guard let td = targetDesc else {
                throw VMError.jsException("TypeError: 'getOwnPropertyDescriptor' on proxy: trap reported non-configurability for property '\(key)' which is either non-existent or configurable in the proxy target")
            }
            if descriptorAttrs(td).contains(.configurable) {
                throw VMError.jsException("TypeError: 'getOwnPropertyDescriptor' on proxy: trap reported non-configurability for property '\(key)' which is configurable in the proxy target")
            }
            if !isAccessor && !reqW {
                if case .data(_, let tdAttrs) = td, tdAttrs.contains(.writable) {
                    throw VMError.jsException("TypeError: 'getOwnPropertyDescriptor' on proxy: trap reported non-writability for property '\(key)' which is writable in the proxy target")
                }
            }
        }
        if isAccessor {
            return .accessor(get: tempRoot(at: getIdx), set: tempRoot(at: setIdx), attrs: attrs)
        }
        return .data(value: tempRoot(at: valIdx), attrs: attrs)
    }

    func proxyDefineProperty(proxy: JSValue, key: String, desc: JSValue, throwOnReject: Bool) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "defineProperty")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let dIdx = pushTempRoot(desc)
        defer { popTempRoots(to: mark) }
        guard let trap = try getProxyTrap(tempRoot(at: hIdx), name: "defineProperty") else {
            return try definePropertyWithDescriptor(target: tempRoot(at: mark), key: key, desc: tempRoot(at: dIdx), throwOnReject: throwOnReject)
        }
        let trapIdx = pushTempRoot(trap)

        // Parse ToPropertyDescriptor(desc) and build normalized FromPropertyDescriptor object
        let hasEnum = try hasPropertyInThrowing(tempRoot(at: dIdx), key: "enumerable")
        let reqEnum = hasEnum ? isTruthy(try getPropertyThrowing(tempRoot(at: dIdx), atomId: internAtom("enumerable"))) : false
        let hasConfig = try hasPropertyInThrowing(tempRoot(at: dIdx), key: "configurable")
        let reqConfig = hasConfig ? isTruthy(try getPropertyThrowing(tempRoot(at: dIdx), atomId: internAtom("configurable"))) : false
        let hasVal = try hasPropertyInThrowing(tempRoot(at: dIdx), key: "value")
        let valVal = hasVal ? try getPropertyThrowing(tempRoot(at: dIdx), atomId: internAtom("value")) : .undefined
        let valIdx = pushTempRoot(valVal)
        let hasW = try hasPropertyInThrowing(tempRoot(at: dIdx), key: "writable")
        let reqW = hasW ? isTruthy(try getPropertyThrowing(tempRoot(at: dIdx), atomId: internAtom("writable"))) : false
        let hasG = try hasPropertyInThrowing(tempRoot(at: dIdx), key: "get")
        let getVal = hasG ? try getPropertyThrowing(tempRoot(at: dIdx), atomId: internAtom("get")) : .undefined
        let getIdx = pushTempRoot(getVal)
        if hasG && !tempRoot(at: getIdx).isUndefined && !isCallable(tempRoot(at: getIdx)) {
            throw VMError.jsException("TypeError: Getter must be a function")
        }
        let hasS = try hasPropertyInThrowing(tempRoot(at: dIdx), key: "set")
        let setVal = hasS ? try getPropertyThrowing(tempRoot(at: dIdx), atomId: internAtom("set")) : .undefined
        let setIdx = pushTempRoot(setVal)
        if hasS && !tempRoot(at: setIdx).isUndefined && !isCallable(tempRoot(at: setIdx)) {
            throw VMError.jsException("TypeError: Setter must be a function")
        }
        if (hasG || hasS) && (hasVal || hasW) {
            throw VMError.jsException("TypeError: Invalid property descriptor. Cannot both specify accessors and a value or writable attribute")
        }

        let normDescPtr = try allocObjectCell(inlineCap: 4, proto: objectProto)
        let normIdx = pushTempRoot(.object(normDescPtr))
        if hasVal { try setProperty(tempRoot(at: normIdx), atomId: internAtom("value"), value: tempRoot(at: valIdx)) }
        if hasW { try setProperty(tempRoot(at: normIdx), atomId: internAtom("writable"), value: .bool(reqW)) }
        if hasG { try setProperty(tempRoot(at: normIdx), atomId: internAtom("get"), value: tempRoot(at: getIdx)) }
        if hasS { try setProperty(tempRoot(at: normIdx), atomId: internAtom("set"), value: tempRoot(at: setIdx)) }
        if hasEnum { try setProperty(tempRoot(at: normIdx), atomId: internAtom("enumerable"), value: .bool(reqEnum)) }
        if hasConfig { try setProperty(tempRoot(at: normIdx), atomId: internAtom("configurable"), value: .bool(reqConfig)) }

        let keyVal = try atomToJSPropertyKey(internAtom(key))
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal, tempRoot(at: normIdx)])
        if !isTruthy(res) {
            if throwOnReject {
                throw VMError.jsException("TypeError: 'defineProperty' on proxy: trap returned falsish for property '\(key)'")
            }
            return false
        }

        let targetDesc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: key)
        let extensibleTarget = try isObjectExtensibleThrowing(tempRoot(at: mark))
        let settingConfigFalse = hasConfig && !reqConfig
        if targetDesc == nil {
            if !extensibleTarget {
                throw VMError.jsException("TypeError: 'defineProperty' on proxy: trap returned truish for adding property '\(key)' to the non-extensible proxy target")
            }
            if settingConfigFalse {
                throw VMError.jsException("TypeError: 'defineProperty' on proxy: trap returned truish for defining non-configurable property '\(key)' which is non-existent in the proxy target")
            }
        } else if let td = targetDesc {
            let compat = isCompatibleDescriptor(
                extensible: extensibleTarget,
                hasValue: hasVal, newValue: tempRoot(at: valIdx),
                hasWritable: hasW, newWritable: reqW,
                hasGet: hasG, newGet: tempRoot(at: getIdx),
                hasSet: hasS, newSet: tempRoot(at: setIdx),
                hasEnum: hasEnum, newEnum: reqEnum,
                hasConfig: hasConfig, newConfig: reqConfig,
                current: td
            )
            if !compat {
                throw VMError.jsException("TypeError: 'defineProperty' on proxy: trap returned truish for defining property '\(key)' incompatible with proxy target")
            }
            if settingConfigFalse && descriptorAttrs(td).contains(.configurable) {
                throw VMError.jsException("TypeError: 'defineProperty' on proxy: trap returned truish for defining non-configurable property '\(key)' which is configurable in the proxy target")
            }
            if case .data(_, let tdAttrs) = td, !tdAttrs.contains(.configurable) && tdAttrs.contains(.writable) && hasW && !reqW {
                throw VMError.jsException("TypeError: 'defineProperty' on proxy: trap returned truish for defining non-writable property '\(key)' which is non-configurable and writable in the proxy target")
            }
        }
        return true
    }

    func allocProxy(target: JSValue, handler: JSValue) throws -> JSValue {
        guard (target.isObject || target.isClosure), (handler.isObject || handler.isClosure),
              target.asPtr != nil, handler.asPtr != nil else {
            throw VMError.jsException("TypeError: Cannot create proxy with a non-object as target or handler")
        }
        var aux: UInt16 = 0
        if isCallable(target) { aux |= UInt16(CH_PROXY_CALLABLE) }
        if isConstructorValue(target) { aux |= UInt16(CH_PROXY_CONSTRUCTABLE) }
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        syncFromC()
        let ptr = try heap.alloc(bytes: MemoryLayout<ChProxyCell>.stride, roots: self)
        syncToC()
        let movedT = tempRoot(at: mark).asPtr!
        let movedH = tempRoot(at: hIdx).asPtr!
        let isOld = !heap.isInNursery(ptr.raw)
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChProxyCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_PROXY),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: aux,
            extra: 0
        )
        cell.pointee.target = movedT.raw
        cell.pointee.handler = movedH.raw
        heap.writeBarrier(container: ptr.raw, stored: .object(movedT))
        heap.writeBarrier(container: ptr.raw, stored: .object(movedH))
        return .object(ptr)
    }

    private func installProxyBuiltin() throws {
        let proxyCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor Proxy requires 'new'")
        }, name: "Proxy", length: 2, isConstructor: true, constructor: { vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            let handler = args.count > 1 ? args[1] : .undefined
            return try vm.allocProxy(target: target, handler: handler)
        })
        try defineBuiltin(proxyCtor, name: "revocable", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            let handler = args.count > 1 ? args[1] : .undefined
            let proxy = try vm.allocProxy(target: target, handler: handler)
            let mark = vm.pushTempRoot(proxy)
            defer { vm.popTempRoots(to: mark) }
            var pRootOpt: HostRoot? = vm.pinRoot(vm.tempRoot(at: mark))
            let revokeFn = try vm.registerNativeFunction({ vm2, _, _ in
                if let pRoot = pRootOpt {
                    let p = vm2.getRoot(pRoot)
                    if let ptr = p.asPtr, !ptr.isNull {
                        let cell = vm2.heap.rawPtr(ptr).assumingMemoryBound(to: ChProxyCell.self)
                        cell.pointee.target = 0
                        cell.pointee.handler = 0
                    }
                    vm2.unpinRoot(pRoot)
                    pRootOpt = nil
                }
                return .undefined
            }, name: "", length: 0)
            let revIdx = vm.pushTempRoot(revokeFn)
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("proxy"), value: vm.tempRoot(at: mark))
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("revoke"), value: vm.tempRoot(at: revIdx))
            return vm.tempRoot(at: outIdx)
        }, name: "revocable", length: 2), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "Proxy", value: proxyCtor, attrs: .builtinMethod)
    }
}
