import CChamoisABI
import ChamoisCore

// Where the elements of a `CH_CELL_ARRAY` go: the dense storage (`ChSmallValueArrayCell` or
// `ChDoubleArrayCell`, indices below its `len`, with `CH_SV_EMPTY` holes) or the expando object
// (a property for each index). The rules in this file decide that for each store, so that an
// array filled from index 0 stays dense at all sizes, and a store far past the dense elements
// does not allocate storage for the gap.
//
// A slot of the dense storage that is not `CH_SV_EMPTY` always has the current value of the
// element. So C code reads it without a look at the expando object, also when the array has one
// (named properties, a frozen template object, the result of a RegExp match).
// @ref LLP 0001#array-element-storage -- a slot with a value is always the current element
extension JSVM {
    /// The largest number of elements in dense storage (`CH_ARRAY_DENSE_LIMIT`).
    static let denseArrayLimit = Int(CH_ARRAY_DENSE_LIMIT)

    /// `new Array(n)` gets dense storage full of holes up to this length. A longer array starts
    /// with no storage, and gets dense storage when script code fills it from index 0.
    static let denseArrayPreallocLimit = 1 << 20

    /// A store can add at most this many holes after the dense elements.
    static let denseArrayMaxGap = 4096

    /// Below this index, a store at or below `length + denseArrayMaxGap` goes to dense storage
    /// when the array has storage, also when it makes more holes than `denseArrayMaxGap`.
    static let denseArraySmallLimit = 65_536

    /// Above this count, a builtin visits a sparse receiver by its index keys.
    static let sparseIterationThreshold: Int64 = 65_536

    /// The number of elements (holes included) in the dense storage of the array.
    @inline(__always)
    func denseElementCount(_ ac: ChArrayCell) -> Int {
        if ac.storage == 0 { return 0 }
        // `len` has the same offset in ChSmallValueArrayCell and ChDoubleArrayCell.
        let len = heap.rawPtr(HeapPtr32(unchecked: ac.storage)).load(as: ChSmallValueArrayCell.self).len
        return Int(min(len, ac.header.extra))
    }

    /// True when a store of element `index` goes to the dense storage of the array, and not to
    /// its expando object. `arraySetDenseElement` is safe exactly when this is true: it then adds
    /// a bounded number of holes, and the element is not a property of the expando object.
    func arrayStoresDensely(_ arrPtr: HeapPtr32, index: Int) -> Bool {
        if index < 0 || index >= JSVM.denseArrayLimit { return false }
        let ac = heap.rawPtr(arrPtr).load(as: ChArrayCell.self)
        if (ac.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0 &&
            arrayExpandoHasElement(arrPtr, index: UInt32(index)) {
            return false
        }
        if index < JSVM.denseArraySmallLimit && ac.storage != 0 &&
            index - Int(ac.header.extra) <= JSVM.denseArrayMaxGap {
            return true
        }
        return index - denseElementCount(ac) <= JSVM.denseArrayMaxGap
    }

    /// True when element `index` is a property of the expando object of the array.
    func arrayExpandoHasElement(_ arrPtr: HeapPtr32, index: UInt32) -> Bool {
        guard let expPtr = readArrayExpando(arrPtr)?.asPtr,
              let atomId = atomTable.existingAtom(index: index) else { return false }
        return shapes.lookupSlot(shapeId: heap.rawPtr(expPtr).load(as: ChCellHeader.self).extra, atomId: atomId) != nil
    }

    /// Makes element `index` of the dense storage a hole, after a delete, or because the element is
    /// now a property of the expando object. `arrIdx` is the temp root of the array. An index past
    /// the end of the dense storage needs no work.
    func clearDenseElement(arrIdx: Int, index: Int) throws {
        let arr0 = heap.rawPtr(tempRoot(at: arrIdx).asPtr!).load(as: ChArrayCell.self)
        guard index < denseElementCount(arr0) else { return }
        if arr0.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
            try convertDoubleStorage(arrIdx: arrIdx)
        }
        let storage = heap.rawPtr(tempRoot(at: arrIdx).asPtr!).load(as: ChArrayCell.self).storage
        heap.rawPtr(HeapPtr32(unchecked: storage))
            .storeBytes(of: CH_SV_EMPTY, toByteOffset: MemoryLayout<ChSmallValueArrayCell>.stride + index * 4, as: UInt32.self)
    }

    /// Changes `PACKED_DOUBLE` storage, which has no holes, to `PACKED_SV` storage with the same elements.
    private func convertDoubleStorage(arrIdx: Int) throws {
        syncFromC()
        let old = heap.rawPtr(HeapPtr32(unchecked: heap.rawPtr(tempRoot(at: arrIdx).asPtr!).load(as: ChArrayCell.self).storage))
        let count = Int(old.load(as: ChDoubleArrayCell.self).len)
        let doubles = Array(UnsafeBufferPointer(
            start: old.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self), count: count
        ))
        let cap = max(count, 8)
        let newSt = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + cap * 4, roots: self)
        let newIdx = pushTempRoot(.object(newSt))
        defer { popTempRoots(to: newIdx) }
        let cell = heap.rawPtr(newSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_SV_ARRAY),
            flags: !heap.isInNursery(newSt.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: UInt32(cap)
        )
        cell.pointee.len = 0
        cell.pointee.pad = 0
        for i in 0..<count {
            // A large number gets its own cell, so each step can move the new storage.
            let sv = try heap.packSmallValue(.number(doubles[i]), roots: self)
            let cur = tempRoot(at: newIdx).asPtr!
            heap.rawPtr(cur).storeBytes(of: sv.raw, toByteOffset: MemoryLayout<ChSmallValueArrayCell>.stride + i * 4, as: UInt32.self)
            heap.rawPtr(cur).assumingMemoryBound(to: ChSmallValueArrayCell.self).pointee.len = UInt32(i + 1)
            heap.writeBarrier(container: cur.raw, stored: sv)
        }
        let arrPtr = tempRoot(at: arrIdx).asPtr!
        let finalSt = tempRoot(at: newIdx).asPtr!
        let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        transferArrayStorageExpando(from: arrCell.pointee.storage, to: finalSt.raw)
        arrCell.pointee.header.aux = UInt16(CH_ELEM_PACKED_SV)
        arrCell.pointee.header.flags |= UInt8(CH_FLAG_ARRAY_NO_DOUBLE_PROMO)
        arrCell.pointee.storage = finalSt.raw
        heap.writeBarrier(container: arrPtr.raw, stored: .object(finalSt))
        syncToC()
    }

    /// `arrayStoresDensely` for an array value. False for all other values.
    func arrayStoresDensely(_ arr: JSValue, index: Int64) -> Bool {
        guard index >= 0, index < Int64(JSVM.denseArrayLimit),
              arr.isObject, let ptr = arr.asPtr, !ptr.isNull else { return false }
        return UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_ARRAY
            && arrayStoresDensely(ptr, index: Int(index))
    }

    /// Stores element `index` of a plain array that a builtin made (`arraySpeciesCreate` with
    /// `isPlain`, or `allocArray`): in dense storage when `arrayStoresDensely` permits, else as
    /// a property.
    func setPlainArrayElement(_ arr: JSValue, index: Int64, value: JSValue) throws {
        if arrayStoresDensely(arr, index: index) {
            try arraySetDenseElement(arrayVal: arr, index: Int(index), value: value)
        } else {
            try createDataPropertyOrThrow(arr, key: String(index), value: value)
        }
    }

    /// `Set(obj, index, value, true)`. A store to an element that is in dense storage (or in a
    /// typed array) uses the C fast path, and makes no atom for the index.
    func setIndexedElementStrict(_ obj: JSValue, index: Int64, value: JSValue) throws {
        if index >= 0 && index < Int64(Int32.max) {
            syncToC()
            let stored = ch_set_elem_fast(statePtr, obj.raw, JSValue.number(Double(index)).raw, value.raw) != 0
            syncFromC()
            if stored { return }
        }
        try setProperty(obj, atomId: internAtom(String(index)), value: value, strict: true)
    }

    /// True when a builtin visits `count` indices of `obj` by the index keys that the object has
    /// (`collectSparseIntegerKeys`), and not by a loop over each index. The key walk is for a
    /// long array or object with few elements. A proxy, a typed array, and an array that keeps
    /// most of the indices in dense storage use the index loop.
    func iteratesSparsely(_ obj: JSValue, count: Int64) -> Bool {
        if count <= JSVM.sparseIterationThreshold { return false }
        guard obj.isObject, let ptr = obj.asPtr, !ptr.isNull else { return true }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_PROXY, CH_CELL_TYPED_ARRAY:
            return false
        case CH_CELL_ARRAY:
            let ac = heap.rawPtr(ptr).load(as: ChArrayCell.self)
            return count / 2 > Int64(denseElementCount(ac))
        default:
            return true
        }
    }

    /// The number of indices that the index loop of a builtin visits. An array or a typed array
    /// has a real length. For all other receivers (a proxy with a very large `length`) the loop
    /// stops at 2^20 indices.
    func indexLoopCount(_ obj: JSValue, length: Int64) -> Int {
        if obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
            let kind = UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
            if kind == CH_CELL_ARRAY || kind == CH_CELL_TYPED_ARRAY {
                return Int(max(length, 0))
            }
        }
        return Int(min(max(length, 0), Int64(1 << 20)))
    }
}
