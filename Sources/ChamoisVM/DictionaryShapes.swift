import CChamoisABI
import ChamoisCore

// Dictionary shapes: the VM side of ShapeTable.makeDictionary.
// @ref LLP 0003#dictionary-shapes -- one object per dictionary shape, a new id for each change

extension JSVM {
    /// A delete gives a plain object a dictionary shape when the object then has this number of
    /// slots without a property. Below it, each delete makes a shared shape (a copy of the
    /// property table) and the slots are not used again.
    static let dictionaryDeadSlotThreshold = 16

    /// Connects the shape table and the GC: a major GC releases the dictionary shapes of dead
    /// objects, and the caches lose all dictionary shape ids before the table uses an id again.
    func installDictionaryShapeSupport() {
        shapes.onDictionaryIdWrap = { [unowned(unsafe) self] in
            self.dropDictionaryShapeIdsFromCaches()
        }
        shapes.onDictionarySweepWanted = { [unowned(unsafe) self] in
            self.heap.majorGCRequested = true
        }
        heap.dictionaryShapeSeenContext = Unmanaged.passUnretained(shapes).toOpaque()
        heap.dictionaryShapeSeen = { ctx, shapeId in
            guard let ctx else { return }
            Unmanaged<ShapeTable>.fromOpaque(ctx).takeUnretainedValue().markDictionaryLive(shapeId)
        }
        heap.onMajorGCWillScan = { [unowned(unsafe) self] in
            self.shapes.beginDictionarySweep()
        }
        heap.onMajorGCDidScan = { [unowned(unsafe) self] complete in
            if complete {
                self.shapes.sweepUnmarkedDictionaries()
            } else {
                self.shapes.cancelDictionarySweep()
            }
        }
    }

    func removeDictionaryShapeSupport() {
        shapes.onDictionaryIdWrap = nil
        shapes.onDictionarySweepWanted = nil
        heap.dictionaryShapeSeen = nil
        heap.dictionaryShapeSeenContext = nil
        heap.onMajorGCWillScan = nil
        heap.onMajorGCDidScan = nil
    }

    /// Removes every dictionary shape id from the caches that can hold one. The shape table
    /// calls it before it gives out an id for a second time.
    ///
    /// PICs, cached transitions, and the copy caches never hold a dictionary shape id (see
    /// DispatchABI.h, CH_SHAPE_IS_DICT). The caches here are the others: megaGetCache,
    /// megaSetCache, the by-value caches, absentCache, and globalCache check picEpoch;
    /// ownKeyCache, objectKeysCache, and forInCache do not.
    func dropDictionaryShapeIdsFromCaches() {
        invalidatePICs()
        if let buf = statePtr.pointee.ownKeyCache {
            memset(buf, 0, Int(CH_OWNKEY_CACHE_SIZE) * MemoryLayout<ChOwnKeyEntry>.stride)
        }
        clearObjectKeysCache()
        clearForInCache()
        for i in descShapeCache.indices { descShapeCache[i] = DescShapeLayout() }
        collectionSlotCache = (.max, 0)
        ch_json_drop_dict_descs(statePtr)
    }

    /// The shape for a delete of an existing property from the plain object at `ptr` with shape
    /// `shapeId`: a new dictionary shape when the deletes left many unused slots, else `shapeId`.
    /// Global objects keep shared shapes, because the global PICs do not hold dictionary shapes.
    @inline(__always)
    func shapeBeforeDelete(_ ptr: HeapPtr32, shapeId: UInt32) -> UInt32 {
        if ShapeTable.isDictionary(shapeId) { return shapeId }
        if shapes.deadSlotCount(of: shapeId) + 1 < JSVM.dictionaryDeadSlotThreshold { return shapeId }
        if isAnyRealmGlobalObject(ptr) || ptr == globalLexEnv { return shapeId }
        return shapes.makeDictionary(from: shapeId)
    }
}
