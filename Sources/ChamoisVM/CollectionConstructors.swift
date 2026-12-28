import CChamoisABI
import ChamoisCore

// MARK: - new Map(items), new Set(items), new WeakMap(items), new WeakSet(items)

extension JSVM {
    /// The constructors of Map, Set, WeakMap, and WeakSet (`kind` is CH_COLL_KIND_*). Simple calls of
    /// `new Map` and `new Set` do not come here (`ch_coll_construct`).
    func constructCollection(kind: UInt32, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }
        let items = args.first ?? .undefined
        let itemsIdx = pushTempRoot(items)
        let protoIdx = try pushNewTargetPrototype(kind: kind)
        let (object, table) = try allocCollection(kind: kind, protoIdx: protoIdx)
        let objIdx = pushTempRoot(object)
        if items.isUndefined || items.isNull { return object }

        // The builtin `set` or `add` cannot run script code, so the entries go directly to the table.
        let hasValues = kind == CH_COLL_KIND_MAP || kind == CH_COLL_KIND_WEAKMAP
        let adder = try getPropertyThrowing(tempRoot(at: objIdx), atomId: internAtom(hasValues ? "set" : "add"))
        guard isCallable(adder) else {
            throw VMError.jsException("TypeError: \(Self.collectionName(kind)).prototype.\(hasValues ? "set" : "add") is not a function")
        }
        let adderIdx = pushTempRoot(adder)
        let builtinAdder = switch kind {
        case CH_COLL_KIND_MAP: CH_NATIVE_FAST_MAP_SET
        case CH_COLL_KIND_SET: CH_NATIVE_FAST_SET_ADD
        case CH_COLL_KIND_WEAKMAP: CH_NATIVE_FAST_WEAKMAP_SET
        default: CH_NATIVE_FAST_WEAKSET_ADD
        }
        let isBuiltinAdder = nativeFastKind(of: adder) == builtinAdder

        func add(_ item: JSValue) throws {
            let itemIdx = pushTempRoot(item)
            defer { popTempRoots(to: itemIdx) }
            var key = item, value = JSValue.undefined
            if hasValues {
                guard item.isObject || item.isClosure else {
                    throw VMError.jsException("TypeError: Iterator value is not an entry object")
                }
                let keyIdx = pushTempRoot(try getIndexedElementThrowing(item, index: 0))
                value = try getIndexedElementThrowing(tempRoot(at: itemIdx), index: 1)
                key = tempRoot(at: keyIdx)
            }
            if isBuiltinAdder {
                syncToC()
                if ch_coll_add(statePtr, table, key.raw, value.raw) != 0 { return }
            }
            _ = try call(tempRoot(at: adderIdx), thisVal: tempRoot(at: objIdx), args: hasValues ? [key, value] : [key])
        }

        // The elements of an array whose iteration is the builtin one. C stops at each element that can
        // run script code, and the array can be different after it.
        func addArray() throws {
            var i: UInt32 = 0
            while true {
                syncToC()
                let array = tempRoot(at: itemsIdx)
                i = ch_coll_add_array(statePtr, table, array.asPtr!.raw, i)
                if i >= heap.rawPtr(array.asPtr!).load(as: ChCellHeader.self).extra { return }
                let item = try getIndexedElementThrowing(array, index: Int64(i))
                do {
                    try add(item)
                } catch {
                    if let iter = try? createArrayIterator(target: tempRoot(at: itemsIdx), kind: 1) { iteratorCloseAbrupt(iter) }
                    throw error
                }
                i += 1
            }
        }

        syncToC()
        if isBuiltinAdder, let source = tempRoot(at: itemsIdx).asPtr, !source.isNull, tempRoot(at: itemsIdx).isObject {
            if kind <= CH_COLL_KIND_SET, ch_coll_iterates_intrinsically(statePtr, tempRoot(at: itemsIdx).raw, kind) != 0,
               let id = collectionIdOf(tempRoot(at: itemsIdx)), let from = collectionTable(id, kind: kind) {
                guard ch_coll_copy_entries(statePtr, table, from) != 0 else { fatalError("Map or Set allocation failed") }
                return tempRoot(at: objIdx)
            }
            if isArrayValue(tempRoot(at: itemsIdx)), ch_array_iterates_intrinsically(statePtr, source.raw) != 0 {
                try addArray()
                return tempRoot(at: objIdx)
            }
        }

        let method = try getPropertyThrowing(tempRoot(at: itemsIdx), atomId: internAtom(JSVM.symIterator))
        guard isCallable(method) else {
            throw VMError.jsException("TypeError: Argument is not iterable")
        }
        let iter = try call(method, thisVal: tempRoot(at: itemsIdx), args: [])
        guard iter.isObject || iter.isClosure else {
            throw VMError.jsException("TypeError: Iterator result is not an object")
        }
        let iterIdx = pushTempRoot(iter)
        let nextIdx = pushTempRoot(try getPropertyThrowing(iter, atomId: internAtom("next")))
        guard isCallable(tempRoot(at: nextIdx)) else {
            throw VMError.jsException("TypeError: Iterator next is not a function")
        }
        while let item = try iteratorStepValue(iterIdx: iterIdx, nextIdx: nextIdx) {
            do {
                try add(item)
            } catch {
                iteratorCloseAbrupt(tempRoot(at: iterIdx))
                throw error
            }
        }
        return tempRoot(at: objIdx)
    }

    /// The index of a new temp root with `newTarget.prototype`, or -1 when `new.target` is the
    /// constructor or has its prototype.
    private func pushNewTargetPrototype(kind: UInt32) throws -> Int {
        guard activeNewTargetRootIdx >= 0, activeConstructCalleeRootIdx >= 0,
              tempRoot(at: activeNewTargetRootIdx) != tempRoot(at: activeConstructCalleeRootIdx) else { return -1 }
        // A class: its prototype object is in the closure cell.
        let newTarget = tempRoot(at: activeNewTargetRootIdx)
        if newTarget.isClosure, let ptr = newTarget.asPtr, !ptr.isNull {
            let cell = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if cell.env != 0, closureHasPrototypeProperty(cell),
               UInt32(heap.rawPtr(HeapPtr32(unchecked: cell.env)).load(as: ChCellHeader.self).kind) == CH_CELL_OBJECT {
                ctorResolvedNewTargetProto = true
                return pushTempRoot(.object(HeapPtr32(unchecked: cell.env)))
            }
        }
        let protoKind: RealmProtoKind = switch kind {
        case CH_COLL_KIND_MAP: .map
        case CH_COLL_KIND_SET: .set
        case CH_COLL_KIND_WEAKMAP: .weakMap
        default: .weakSet
        }
        guard let proto = try resolveNewTargetPrototype(defaultProtoKind: protoKind) else { return -1 }
        return pushTempRoot(.object(proto))
    }

    private static func collectionName(_ kind: UInt32) -> String {
        switch kind {
        case CH_COLL_KIND_MAP: "Map"
        case CH_COLL_KIND_SET: "Set"
        case CH_COLL_KIND_WEAKMAP: "WeakMap"
        default: "WeakSet"
        }
    }
}
