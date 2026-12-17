import CChamoisABI
import ChamoisCore
import Foundation

/// A single property descriptor for batched installation via `JSVM.createObject(prototype:properties:)`
/// or `JSVM.defineProperties(on:properties:)`.
public struct BatchPropertyDescriptor {
    public enum Kind {
        /// An eager data property holding `value`.
        case value(JSValue)
        /// A native function method with formal `.length` equal to `length`.
        case method(length: Int = 0, NativeFunction)
        /// A native getter/setter accessor property.
        case accessor(getter: NativeFunction?, setter: NativeFunction?)
        /// A direct C-ABI fast accessor (`CH_PIC_FAST_ACCESSOR`, for `CH_CELL_HOST_OBJECT` receivers).
        case fastAccessor(getter: ChFastGetterFn?, setter: ChFastSetterFn?)
        /// A deferred lazy property resolved on first access by the batch's `lazyResolver`.
        case lazy
    }

    public let name: String
    public let kind: Kind
    public let attrs: PropAttrs

    public init(name: String, kind: Kind, attrs: PropAttrs = .defaultData) {
        self.name = name
        self.kind = kind
        self.attrs = attrs
    }

    public static func data(_ name: String, value: JSValue, attrs: PropAttrs = .defaultData) -> BatchPropertyDescriptor {
        BatchPropertyDescriptor(name: name, kind: .value(value), attrs: attrs)
    }

    public static func method(
        _ name: String,
        length: Int = 0,
        attrs: PropAttrs = .defaultData,
        _ body: @escaping NativeFunction
    ) -> BatchPropertyDescriptor {
        BatchPropertyDescriptor(name: name, kind: .method(length: length, body), attrs: attrs)
    }

    public static func accessor(
        _ name: String,
        get: NativeFunction?,
        set: NativeFunction? = nil,
        attrs: PropAttrs = [.enumerable, .configurable]
    ) -> BatchPropertyDescriptor {
        BatchPropertyDescriptor(name: name, kind: .accessor(getter: get, setter: set), attrs: attrs)
    }

    public static func fastAccessor(
        _ name: String,
        get: ChFastGetterFn?,
        set: ChFastSetterFn? = nil,
        attrs: PropAttrs = [.enumerable, .configurable]
    ) -> BatchPropertyDescriptor {
        BatchPropertyDescriptor(name: name, kind: .fastAccessor(getter: get, setter: set), attrs: attrs)
    }

    public static func lazy(_ name: String, attrs: PropAttrs = .defaultData) -> BatchPropertyDescriptor {
        BatchPropertyDescriptor(name: name, kind: .lazy, attrs: attrs)
    }
}

extension JSVM {
    /// Maximum inline slot count chosen automatically for fresh batched objects so typical module
    /// objects and class prototypes stay completely inline with zero overflow allocations.
    private static let maxBatchInlineCap: Int = 64

    /// Creates a plain JS object with `prototype` and installs `properties` in a single batched pass
    /// (right-sized inline capacity, single overflow allocation if >64 eager properties, and one
    /// shared lazy table for any `.lazy` entries).
    public func createObject(
        prototype: JSValue? = nil,
        properties: [BatchPropertyDescriptor],
        onLazyRelease: (() -> Void)? = nil,
        lazyResolver: LazyPropertyResolver? = nil
    ) throws -> JSValue {
        try withBoundary {
            var releaseOwned = onLazyRelease
            defer { releaseOwned?() }

            let protoVal = prototype ?? .undefined
            if validateForeignValues && !protoVal.isUndefined && !protoVal.isNull {
                try validateValue(protoVal)
            }
            for prop in properties {
                if case .value(let v) = prop.kind, validateForeignValues {
                    try validateValue(v)
                }
            }

            let rootMark = tempRoots.count
            let protoIdx = pushTempRoot(protoVal)
            defer { popTempRoots(to: rootMark) }

            let resolvedProto: HeapPtr32
            let curProto = tempRoot(at: protoIdx)
            if curProto.isUndefined {
                resolvedProto = objectProto
            } else if curProto.isNull {
                resolvedProto = .null
            } else if (curProto.isObject || curProto.isClosure), let pp = curProto.asPtr, !pp.isNull {
                resolvedProto = pp
            } else {
                throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
            }

            var eagerCount = 0
            var hasLazy = false
            for prop in properties {
                if case .lazy = prop.kind {
                    hasLazy = true
                } else {
                    eagerCount += 1
                }
            }
            if hasLazy && lazyResolver == nil {
                throw VMError.runtimeError("Lazy property descriptors require a lazyResolver")
            }

            // Root all input JSValues BEFORE allocating the target object or any cells.
            var valueRootIndices = [Int](repeating: -1, count: properties.count)
            for i in 0..<properties.count {
                if case .value(let v) = properties[i].kind {
                    valueRootIndices[i] = pushTempRoot(v)
                }
            }

            let isClosureProto = curProto.isClosure
            let totalInlineWant = eagerCount + (hasLazy ? 1 : 0)
            let inlineCap = UInt16(min(Self.maxBatchInlineCap, max(4, totalInlineWant)))
            let objPtr = try allocObjectCell(inlineCap: inlineCap, proto: isClosureProto ? .null : resolvedProto)
            if isClosureProto, let finalProto = tempRoot(at: protoIdx).asPtr, !finalProto.isNull {
                heap.rawPtr(objPtr).assumingMemoryBound(to: ChObjectCell.self).pointee.proto = finalProto.raw
                heap.writeBarrier(container: objPtr.raw, stored: .closure(finalProto))
            }
            let objIdx = pushTempRoot(.object(objPtr))

            let claimedLazy = try applySwiftBatchLocked(
                objIdx: objIdx,
                properties: properties,
                valueRootIndices: valueRootIndices,
                onLazyRelease: releaseOwned,
                lazyResolver: lazyResolver
            )
            if claimedLazy {
                releaseOwned = nil
            }
            return tempRoot(at: objIdx)
        }
    }

    /// Installs `properties` onto an existing extensible plain JS object (`CH_CELL_OBJECT`) in a
    /// single batched pass (pre-sized overflow storage, single PIC invalidation if the target is a
    /// prototype holder, and one shared lazy table for any `.lazy` entries).
    public func defineProperties(
        on object: JSValue,
        properties: [BatchPropertyDescriptor],
        onLazyRelease: (() -> Void)? = nil,
        lazyResolver: LazyPropertyResolver? = nil
    ) throws {
        try withBoundary {
            var releaseOwned = onLazyRelease
            defer { releaseOwned?() }

            if validateForeignValues {
                try validateValue(object)
                for prop in properties {
                    if case .value(let v) = prop.kind {
                        try validateValue(v)
                    }
                }
            }
            guard object.isObject, let ptr0 = object.asPtr, !ptr0.isNull else {
                throw VMError.runtimeError("defineProperties requires a plain JS object (CH_CELL_OBJECT)")
            }
            let hdr0 = heap.rawPtr(ptr0).load(as: ChCellHeader.self)
            guard UInt32(hdr0.kind) == CH_CELL_OBJECT else {
                throw VMError.runtimeError("defineProperties requires a plain JS object (CH_CELL_OBJECT)")
            }
            guard (hdr0.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0 else {
                throw VMError.jsException("TypeError: Cannot define properties on a non-extensible object")
            }

            var hasLazy = false
            for prop in properties {
                if case .lazy = prop.kind {
                    hasLazy = true
                    break
                }
            }
            if hasLazy && lazyResolver == nil {
                throw VMError.runtimeError("Lazy property descriptors require a lazyResolver")
            }

            let rootMark = tempRoots.count
            let objIdx = pushTempRoot(object)
            var valueRootIndices = [Int](repeating: -1, count: properties.count)
            for i in 0..<properties.count {
                if case .value(let v) = properties[i].kind {
                    valueRootIndices[i] = pushTempRoot(v)
                }
            }
            defer { popTempRoots(to: rootMark) }

            let claimedLazy = try applySwiftBatchLocked(
                objIdx: objIdx,
                properties: properties,
                valueRootIndices: valueRootIndices,
                onLazyRelease: releaseOwned,
                lazyResolver: lazyResolver
            )
            if claimedLazy {
                releaseOwned = nil
            }
        }
    }

    // MARK: - Internal Batch Engine

    /// Pre-allocates the overflow array once so adding `neededTotalSlots` properties performs zero
    /// intermediate overflow resizes.
    private func preallocateOverflowIfNeededLocked(objIdx: Int, neededTotalSlots: Int) throws {
        let ptr = tempRoot(at: objIdx).asPtr!
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        let inlineCap = Int(hdr.aux)
        guard neededTotalSlots > inlineCap else { return }

        let neededOvf = neededTotalSlots - inlineCap
        let objCell = raw.load(as: ChObjectCell.self)
        let ovfPtr = HeapPtr32(unchecked: objCell.overflow)
        let oldCap = ovfPtr.isNull ? 0 : Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra)
        guard neededOvf > oldCap else { return }

        let newCap = max(oldCap * 2, max(neededOvf, 8))
        syncFromC()
        let newOvf = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
        syncToC()

        let movedPtr = tempRoot(at: objIdx).asPtr!
        let movedObj = heap.rawPtr(movedPtr).assumingMemoryBound(to: ChObjectCell.self)
        let prevOvf = HeapPtr32(unchecked: movedObj.pointee.overflow)
        let prevLen = prevOvf.isNull ? 0 : Int(heap.rawPtr(prevOvf).load(as: ChSmallValueArrayCell.self).len)

        let newSa = heap.rawPtr(newOvf).assumingMemoryBound(to: ChSmallValueArrayCell.self)
        newSa.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_SV_ARRAY),
            flags: !heap.isInNursery(newOvf.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: UInt32(newCap)
        )
        newSa.pointee.len = UInt32(prevLen)
        newSa.pointee.pad = 0
        let dstSlots = heap.rawPtr(newOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
        for i in 0..<newCap { dstSlots[i] = CH_SV_UNDEFINED }
        if prevLen > 0 {
            memcpy(dstSlots, heap.rawPtr(prevOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride), prevLen * 4)
            if !heap.isInNursery(newOvf.raw) {
                for i in 0..<prevLen {
                    heap.writeBarrier(container: newOvf.raw, stored: SmallValue(raw: dstSlots[i]))
                }
            }
        }
        movedObj.pointee.overflow = newOvf.raw
        heap.writeBarrier(container: movedPtr.raw, stored: .object(newOvf))
    }

    /// Removes a pending lazy property entry without triggering its resolver (used when an eager
    /// batch entry overwrites a previously registered lazy key).
    private func removePendingLazyEntryLocked(objPtr: HeapPtr32, shapeId: UInt32, atomId: UInt32) {
        guard shapes.hasLazyProps(shapeId), let table = lazyPropertyTable(for: objPtr, shapeId: shapeId) else {
            return
        }
        if table.entries.removeValue(forKey: atomId) != nil {
            if let idx = table.orderedAtoms.firstIndex(of: atomId) {
                table.orderedAtoms.remove(at: idx)
            }
        }
    }

    /// Writes one materialized value/accessor into `objIdx` without invalidating PICs per entry
    /// (caller invalidates PICs once at the end of the batch when needed).
    /// Returns `(mutated, mustInvalidateAll)` where `mustInvalidateAll` is true if an existing
    /// accessor or non-writable property was replaced without a shape change.
    private func writeBatchedPropertyLocked(
        objIdx: Int,
        atomId: UInt32,
        valIdx: Int,
        attrs: PropAttrs,
        isAccessor: Bool
    ) throws -> (mutated: Bool, mustInvalidateAll: Bool) {
        syncFromC()
        var ptr = tempRoot(at: objIdx).asPtr!
        var raw = heap.rawPtr(ptr)
        var hdr = raw.load(as: ChCellHeader.self)
        let oldShape = hdr.extra

        removePendingLazyEntryLocked(objPtr: ptr, shapeId: oldShape, atomId: atomId)

        let targetShape: UInt32
        let slot: UInt32
        let existed: Bool
        if let existingSlot = shapes.lookupSlot(shapeId: oldShape, atomId: atomId) {
            existed = true
            slot = existingSlot
            let oldIsAcc = lookupOwnAccessor(ptr, atomId: atomId) != nil
            targetShape = shapes.transitionSetAttrs(
                from: oldShape,
                atomId: atomId,
                attrs: attrs,
                accessor: isAccessor,
                kindChanged: isAccessor != oldIsAcc
            )
        } else {
            existed = false
            let res = shapes.transitionAdd(
                from: oldShape,
                atomId: atomId,
                inlineCap: hdr.aux,
                attrs: attrs,
                accessor: isAccessor
            )
            targetShape = res.nextShape
            slot = res.slot
        }

        let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
        ptr = tempRoot(at: objIdx).asPtr!
        raw = heap.rawPtr(ptr)
        hdr = raw.load(as: ChCellHeader.self)

        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[Int(slot)] = sv.raw
            heap.writeBarrier(container: ptr.raw, stored: sv)
        } else {
            let ovfIdx = Int(slot) - Int(hdr.aux)
            let objCell = raw.assumingMemoryBound(to: ChObjectCell.self)
            var ovfPtr = HeapPtr32(unchecked: objCell.pointee.overflow)
            if ovfPtr.isNull || ovfIdx >= Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra) {
                let oldCap = ovfPtr.isNull ? 0 : Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra)
                let newCap = max(oldCap * 2, max(ovfIdx + 1, 8))
                let svRoot = pushTempRoot(heap.unpackSmallValue(sv))
                let newOvf = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
                ptr = tempRoot(at: objIdx).asPtr!
                raw = heap.rawPtr(ptr)
                let movedObj = raw.assumingMemoryBound(to: ChObjectCell.self)
                let prevOvf = HeapPtr32(unchecked: movedObj.pointee.overflow)
                let newSa = heap.rawPtr(newOvf).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                newSa.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_SV_ARRAY),
                    flags: !heap.isInNursery(newOvf.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                    aux: 0,
                    extra: UInt32(newCap)
                )
                newSa.pointee.len = UInt32(ovfIdx + 1)
                newSa.pointee.pad = 0
                let dstSlots = heap.rawPtr(newOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in 0..<newCap { dstSlots[i] = CH_SV_UNDEFINED }
                if !prevOvf.isNull {
                    let prevLen = Int(heap.rawPtr(prevOvf).load(as: ChSmallValueArrayCell.self).len)
                    memcpy(dstSlots, heap.rawPtr(prevOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride), prevLen * 4)
                    if !heap.isInNursery(newOvf.raw) {
                        for i in 0..<prevLen {
                            heap.writeBarrier(container: newOvf.raw, stored: SmallValue(raw: dstSlots[i]))
                        }
                    }
                }
                movedObj.pointee.overflow = newOvf.raw
                heap.writeBarrier(container: ptr.raw, stored: .object(newOvf))
                let refreshedSv = try heap.packSmallValue(tempRoot(at: svRoot), roots: self)
                popTempRoots(to: svRoot)
                ptr = tempRoot(at: objIdx).asPtr!
                raw = heap.rawPtr(ptr)
                ovfPtr = HeapPtr32(unchecked: raw.load(as: ChObjectCell.self).overflow)
                let finalSlots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                finalSlots[ovfIdx] = refreshedSv.raw
                heap.writeBarrier(container: ovfPtr.raw, stored: refreshedSv)
            } else {
                let sa = heap.rawPtr(ovfPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                if UInt32(ovfIdx + 1) > sa.pointee.len { sa.pointee.len = UInt32(ovfIdx + 1) }
                let slots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[ovfIdx] = sv.raw
                heap.writeBarrier(container: ovfPtr.raw, stored: sv)
            }
        }

        if targetShape != oldShape {
            ptr = tempRoot(at: objIdx).asPtr!
            heap.rawPtr(ptr).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = targetShape
            return (mutated: true, mustInvalidateAll: false)
        }
        return (mutated: true, mustInvalidateAll: existed && (isAccessor || !attrs.contains(.writable)))
    }

    private func allocNativeAccessorCellLocked(
        propName: String,
        getter: NativeFunction?,
        setter: NativeFunction?,
        fastGetter: ChFastGetterFn?,
        fastSetter: ChFastSetterFn?
    ) throws -> JSValue {
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }

        var getIdx: Int? = nil
        if let getter {
            let fnVal = try registerNativeFunction(getter, name: "get \(propName)", length: 0)
            getIdx = pushTempRoot(fnVal)
        }
        var setIdx: Int? = nil
        if let setter {
            let fnVal = try registerNativeFunction(setter, name: "set \(propName)", length: 1)
            setIdx = pushTempRoot(fnVal)
        }
        let fastGId = fastGetter.map { registerFastGetter($0) } ?? CH_NO_ACCESSOR_FN
        let fastSId = fastSetter.map { registerFastSetter($0) } ?? CH_NO_ACCESSOR_FN

        syncFromC()
        let accPtr = try heap.alloc(bytes: MemoryLayout<ChAccessorCell>.stride, roots: self)
        let accIdx = pushTempRoot(.object(accPtr))
        do {
            let cell = heap.rawPtr(accPtr).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_ACCESSOR),
                flags: !heap.isInNursery(accPtr.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: 0
            )
            cell.pointee.getterFnId = CH_NO_ACCESSOR_FN
            cell.pointee.setterFnId = CH_NO_ACCESSOR_FN
            cell.pointee.fastGetterId = fastGId
            cell.pointee.fastSetterId = fastSId
        }
        var accAux: UInt16 = 0
        if let gIdx = getIdx {
            let sv = try heap.packSmallValue(tempRoot(at: gIdx), roots: self)
            accAux |= UInt16(CH_ACC_AUX_JS_GETTER)
            let curAcc = tempRoot(at: accIdx).asPtr!
            let cell = heap.rawPtr(curAcc).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.getterFnId = sv.raw
            cell.pointee.header.aux = accAux
            heap.writeBarrier(container: curAcc.raw, stored: sv)
        }
        if let sIdx = setIdx {
            let sv = try heap.packSmallValue(tempRoot(at: sIdx), roots: self)
            accAux |= UInt16(CH_ACC_AUX_JS_SETTER)
            let curAcc = tempRoot(at: accIdx).asPtr!
            let cell = heap.rawPtr(curAcc).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.setterFnId = sv.raw
            cell.pointee.header.aux = accAux
            heap.writeBarrier(container: curAcc.raw, stored: sv)
        }
        syncToC()
        return tempRoot(at: accIdx)
    }

    private func applySwiftBatchLocked(
        objIdx: Int,
        properties: [BatchPropertyDescriptor],
        valueRootIndices: [Int],
        onLazyRelease: (() -> Void)?,
        lazyResolver: LazyPropertyResolver?
    ) throws -> Bool {
        guard !properties.isEmpty else { return false }

        // Intern all atoms once and deduplicate by last occurrence per atom.
        var atoms = [UInt32]()
        atoms.reserveCapacity(properties.count)
        var lastIndexForAtom: [UInt32: Int] = [:]
        lastIndexForAtom.reserveCapacity(properties.count)
        for i in 0..<properties.count {
            let a = internAtom(properties[i].name)
            atoms.append(a)
            lastIndexForAtom[a] = i
        }

        let startShape = heap.rawPtr(tempRoot(at: objIdx).asPtr!).load(as: ChCellHeader.self).extra
        let existingCount = Int(shapes.propCount(of: startShape))
        var newEagerCount = 0
        var lazyAtoms: [UInt32] = []
        var lazyAttrs: [UInt8] = []
        for i in 0..<properties.count {
            let a = atoms[i]
            guard lastIndexForAtom[a] == i else { continue }
            if case .lazy = properties[i].kind {
                if shapes.lookupSlot(shapeId: startShape, atomId: a) == nil {
                    lazyAtoms.append(a)
                    lazyAttrs.append(properties[i].attrs.rawValue)
                }
            } else if shapes.lookupSlot(shapeId: startShape, atomId: a) == nil {
                newEagerCount += 1
            }
        }
        let needsLazySlot = !lazyAtoms.isEmpty && !shapes.hasLazyProps(startShape)
        try preallocateOverflowIfNeededLocked(
            objIdx: objIdx,
            neededTotalSlots: existingCount + newEagerCount + (needsLazySlot ? 1 : 0)
        )

        var mutatedObject = false
        var mustInvalidateAllPICs = false
        for i in 0..<properties.count {
            let a = atoms[i]
            guard lastIndexForAtom[a] == i else { continue }
            let prop = properties[i]
            let entryMark = tempRoots.count
            defer { popTempRoots(to: entryMark) }

            switch prop.kind {
            case .value:
                let res = try writeBatchedPropertyLocked(
                    objIdx: objIdx,
                    atomId: a,
                    valIdx: valueRootIndices[i],
                    attrs: prop.attrs,
                    isAccessor: false
                )
                if res.mutated { mutatedObject = true }
                if res.mustInvalidateAll { mustInvalidateAllPICs = true }

            case .method(let length, let fn):
                let fnVal = try registerNativeFunction(fn, name: prop.name, length: length)
                let fnIdx = pushTempRoot(fnVal)
                let res = try writeBatchedPropertyLocked(
                    objIdx: objIdx,
                    atomId: a,
                    valIdx: fnIdx,
                    attrs: prop.attrs,
                    isAccessor: false
                )
                if res.mutated { mutatedObject = true }
                if res.mustInvalidateAll { mustInvalidateAllPICs = true }

            case .accessor(let getter, let setter):
                let accVal = try allocNativeAccessorCellLocked(
                    propName: prop.name,
                    getter: getter,
                    setter: setter,
                    fastGetter: nil,
                    fastSetter: nil
                )
                let accIdx = pushTempRoot(accVal)
                let accAttrs = prop.attrs.subtracting(.writable)
                let res = try writeBatchedPropertyLocked(
                    objIdx: objIdx,
                    atomId: a,
                    valIdx: accIdx,
                    attrs: accAttrs,
                    isAccessor: true
                )
                if res.mutated { mutatedObject = true }
                if res.mustInvalidateAll { mustInvalidateAllPICs = true }

            case .fastAccessor(let fastGetter, let fastSetter):
                let accVal = try allocNativeAccessorCellLocked(
                    propName: prop.name,
                    getter: nil,
                    setter: nil,
                    fastGetter: fastGetter,
                    fastSetter: fastSetter
                )
                let accIdx = pushTempRoot(accVal)
                let accAttrs = prop.attrs.subtracting(.writable)
                let res = try writeBatchedPropertyLocked(
                    objIdx: objIdx,
                    atomId: a,
                    valIdx: accIdx,
                    attrs: accAttrs,
                    isAccessor: true
                )
                if res.mutated { mutatedObject = true }
                if res.mustInvalidateAll { mustInvalidateAllPICs = true }

            case .lazy:
                continue
            }
        }

        var claimedLazy = false
        if !lazyAtoms.isEmpty, let resolver = lazyResolver {
            claimedLazy = true
            _ = try lazyAtoms.withUnsafeBufferPointer { aBuf in
                try lazyAttrs.withUnsafeBufferPointer { attrBuf in
                    try defineLazyPropertiesByAtoms(
                        on: tempRoot(at: objIdx),
                        atoms: aBuf,
                        attrs: attrBuf,
                        onRelease: onLazyRelease,
                        resolve: resolver
                    )
                }
            }
        }

        if let curPtr = tempRoot(at: objIdx).asPtr {
            if pristineRegExpProtoShape != 0 && curPtr == regexpProto {
                regExpProtoAccessorsMutated = true
                statePtr.pointee.regExpProtoMutated = 1
            }
            if mustInvalidateAllPICs || (mutatedObject && !picPrototypeHolders.isEmpty && picPrototypeHolders.contains(curPtr.raw)) {
                invalidatePICs()
            }
        }
        syncToC()
        return claimedLazy
    }

    // MARK: - JSI Batched Property Installation

    /// Allocates a GC-collectible JSI `CH_CELL_NATIVE_FN` (`CH_FLAG_JSI_HOST_FN`), transferring
    /// ownership of `context` to the GC finalizer once allocated.
    private func allocJsiHostFnCellLocked(
        name: String,
        paramCount: Int,
        context: UnsafeMutableRawPointer,
        call: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn
    ) throws -> JSValue {
        syncFromC()
        let ptr = try heap.alloc(bytes: MemoryLayout<ChNativeFnCell>.stride, roots: self)
        syncToC()

        let entry = JsiHostFunctionEntry(
            name: name,
            paramCount: paramCount,
            context: context,
            call: call,
            release: release
        )
        let id: UInt32
        if let recycled = freeJsiHostFunctionIds.popLast() {
            id = recycled
            jsiHostFunctions[Int(id)] = entry
        } else {
            id = UInt32(jsiHostFunctions.count)
            jsiHostFunctions.append(entry)
        }
        setJsiHostFnCtx(id: id, ctx: context)

        let isOld = !heap.isInNursery(ptr.raw)
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChNativeFnCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_NATIVE_FN),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_JSI_HOST_FN),
            aux: UInt16(CH_JSI_FN_AUX_HOST_FN),
            extra: id
        )
        cell.pointee.hostId = 0
        cell.pointee.proto = 0
        heap.registerFinalizer(ptr)
        return .object(ptr)
    }

    private func allocJsiAccessorCellLocked(
        propName: String,
        getterCtx: UnsafeMutableRawPointer?,
        setterCtx: UnsafeMutableRawPointer?,
        call: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn,
        onGetterClaimed: () -> Void,
        onSetterClaimed: () -> Void
    ) throws -> JSValue {
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }

        var getIdx: Int? = nil
        if let getterCtx {
            let fnVal = try allocJsiHostFnCellLocked(
                name: "get \(propName)",
                paramCount: 0,
                context: getterCtx,
                call: call,
                release: release
            )
            onGetterClaimed()
            getIdx = pushTempRoot(fnVal)
        }
        var setIdx: Int? = nil
        if let setterCtx {
            let fnVal = try allocJsiHostFnCellLocked(
                name: "set \(propName)",
                paramCount: 1,
                context: setterCtx,
                call: call,
                release: release
            )
            onSetterClaimed()
            setIdx = pushTempRoot(fnVal)
        }

        syncFromC()
        let accPtr = try heap.alloc(bytes: MemoryLayout<ChAccessorCell>.stride, roots: self)
        let accIdx = pushTempRoot(.object(accPtr))
        do {
            let initCell = heap.rawPtr(accPtr).assumingMemoryBound(to: ChAccessorCell.self)
            initCell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_ACCESSOR),
                flags: !heap.isInNursery(accPtr.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: 0
            )
            initCell.pointee.getterFnId = CH_NO_ACCESSOR_FN
            initCell.pointee.setterFnId = CH_NO_ACCESSOR_FN
            initCell.pointee.fastGetterId = CH_NO_ACCESSOR_FN
            initCell.pointee.fastSetterId = CH_NO_ACCESSOR_FN
        }
        var accAux: UInt16 = 0
        if let gIdx = getIdx {
            let sv = try heap.packSmallValue(tempRoot(at: gIdx), roots: self)
            accAux |= UInt16(CH_ACC_AUX_JS_GETTER)
            let curAcc = tempRoot(at: accIdx).asPtr!
            let cell = heap.rawPtr(curAcc).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.getterFnId = sv.raw
            cell.pointee.header.aux = accAux
            heap.writeBarrier(container: curAcc.raw, stored: sv)
        }
        if let sIdx = setIdx {
            let sv = try heap.packSmallValue(tempRoot(at: sIdx), roots: self)
            accAux |= UInt16(CH_ACC_AUX_JS_SETTER)
            let curAcc = tempRoot(at: accIdx).asPtr!
            let cell = heap.rawPtr(curAcc).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.setterFnId = sv.raw
            cell.pointee.header.aux = accAux
            heap.writeBarrier(container: curAcc.raw, stored: sv)
        }
        syncToC()
        return tempRoot(at: accIdx)
    }

    /// Shared JSI batch core. Takes full ownership of every non-null `fnCtx`, `setterCtx`, and
    /// `lazyCtx`, releasing any box that was not handed off to a GC finalizer or lazy table.
    private func applyJsiBatchLocked(
        objIdx: Int,
        specs: UnsafeBufferPointer<ChJsiPropSpec>,
        valueRootIndices: [Int],
        hostFnCall: JsiHostFunctionCallFn?,
        hostFnRelease: JsiHostFunctionReleaseFn?,
        lazyCtx: UnsafeMutableRawPointer?,
        lazyResolve: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UnsafeMutableRawPointer?, UInt64, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)?,
        lazyRelease: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?,
        fnClaimed: inout [Bool],
        setterClaimed: inout [Bool],
        lazyClaimed: inout Bool
    ) throws {
        guard !specs.isEmpty else { return }

        var lastIndexForAtom: [UInt32: Int] = [:]
        lastIndexForAtom.reserveCapacity(specs.count)
        for i in 0..<specs.count {
            lastIndexForAtom[specs[i].atomId] = i
        }

        let startShape = heap.rawPtr(tempRoot(at: objIdx).asPtr!).load(as: ChCellHeader.self).extra
        let existingCount = Int(shapes.propCount(of: startShape))
        var newEagerCount = 0
        var lazyAtoms: [UInt32] = []
        var lazyAttrs: [UInt8] = []
        for i in 0..<specs.count {
            let s = specs[i]
            guard lastIndexForAtom[s.atomId] == i else { continue }
            if UInt32(s.kind) == CH_JSI_PROP_LAZY.rawValue {
                if shapes.lookupSlot(shapeId: startShape, atomId: s.atomId) == nil {
                    lazyAtoms.append(s.atomId)
                    lazyAttrs.append(s.attrs & 0x07)
                }
            } else if shapes.lookupSlot(shapeId: startShape, atomId: s.atomId) == nil {
                newEagerCount += 1
            }
        }
        let needsLazySlot = !lazyAtoms.isEmpty && !shapes.hasLazyProps(startShape)
        try preallocateOverflowIfNeededLocked(
            objIdx: objIdx,
            neededTotalSlots: existingCount + newEagerCount + (needsLazySlot ? 1 : 0)
        )

        var mutatedObject = false
        var mustInvalidateAllPICs = false
        for i in 0..<specs.count {
            let s = specs[i]
            guard lastIndexForAtom[s.atomId] == i else { continue }
            let attrs = PropAttrs(rawValue: s.attrs & 0x07)
            let entryMark = tempRoots.count
            defer { popTempRoots(to: entryMark) }

            switch UInt32(s.kind) {
            case CH_JSI_PROP_VALUE.rawValue:
                let res = try writeBatchedPropertyLocked(
                    objIdx: objIdx,
                    atomId: s.atomId,
                    valIdx: valueRootIndices[i],
                    attrs: attrs,
                    isAccessor: false
                )
                if res.mutated { mutatedObject = true }
                if res.mustInvalidateAll { mustInvalidateAllPICs = true }

            case CH_JSI_PROP_HOST_FN.rawValue:
                guard let ctx = s.fnCtx, let call = hostFnCall, let release = hostFnRelease else {
                    throw VMError.runtimeError("Missing HostFunction callback in defineProperties")
                }
                let fnVal = try allocJsiHostFnCellLocked(
                    name: atomName(s.atomId),
                    paramCount: Int(s.paramCount),
                    context: ctx,
                    call: call,
                    release: release
                )
                fnClaimed[i] = true
                let fnIdx = pushTempRoot(fnVal)
                let res = try writeBatchedPropertyLocked(
                    objIdx: objIdx,
                    atomId: s.atomId,
                    valIdx: fnIdx,
                    attrs: attrs,
                    isAccessor: false
                )
                if res.mutated { mutatedObject = true }
                if res.mustInvalidateAll { mustInvalidateAllPICs = true }

            case CH_JSI_PROP_ACCESSOR.rawValue:
                guard let call = hostFnCall, let release = hostFnRelease else {
                    throw VMError.runtimeError("Missing Accessor callback in defineProperties")
                }
                let accVal = try allocJsiAccessorCellLocked(
                    propName: atomName(s.atomId),
                    getterCtx: s.fnCtx,
                    setterCtx: s.setterCtx,
                    call: call,
                    release: release,
                    onGetterClaimed: { fnClaimed[i] = true },
                    onSetterClaimed: { setterClaimed[i] = true }
                )
                let accIdx = pushTempRoot(accVal)
                let res = try writeBatchedPropertyLocked(
                    objIdx: objIdx,
                    atomId: s.atomId,
                    valIdx: accIdx,
                    attrs: attrs.subtracting(.writable),
                    isAccessor: true
                )
                if res.mutated { mutatedObject = true }
                if res.mustInvalidateAll { mustInvalidateAllPICs = true }

            case CH_JSI_PROP_LAZY.rawValue:
                continue

            default:
                throw VMError.runtimeError("Unknown ChJsiPropKind \(s.kind)")
            }
        }

        if !lazyAtoms.isEmpty {
            guard let lCtx = lazyCtx, let lResolve = lazyResolve, let lRelease = lazyRelease else {
                throw VMError.runtimeError("Lazy property descriptors require a LazyPropertyResolver")
            }
            lazyClaimed = true
            _ = try lazyAtoms.withUnsafeBufferPointer { aBuf in
                try lazyAttrs.withUnsafeBufferPointer { attrBuf in
                    try defineLazyPropertiesByAtoms(
                        on: tempRoot(at: objIdx),
                        atoms: aBuf,
                        attrs: attrBuf,
                        onRelease: { lRelease(lCtx) }
                    ) { vm, obj, atomId in
                        var outRaw: UInt64 = CH_ETAG_UNDEFINED
                        vm.syncToC()
                        let status = lResolve(vm.statePtr, lCtx, obj.raw, atomId, &outRaw)
                        vm.syncFromC()
                        if status != CH_DISPATCH_OK {
                            if status == CH_DISPATCH_OOM { throw VMError.outOfMemory }
                            vm.hasPendingJSException = true
                            throw VMError.jsException(vm.safeExceptionSummary(JSValue(raw: vm.statePtr.pointee.exception)))
                        }
                        return JSValue(raw: outRaw)
                    }
                }
            }
        }

        if let curPtr = tempRoot(at: objIdx).asPtr {
            if pristineRegExpProtoShape != 0 && curPtr == regexpProto {
                regExpProtoAccessorsMutated = true
                statePtr.pointee.regExpProtoMutated = 1
            }
            if mustInvalidateAllPICs || (mutatedObject && !picPrototypeHolders.isEmpty && picPrototypeHolders.contains(curPtr.raw)) {
                invalidatePICs()
            }
        }
        syncToC()
    }

    public func jsiDefineProperties(
        _ objVal: JSValue,
        specs: UnsafeBufferPointer<ChJsiPropSpec>,
        hostFnCall: JsiHostFunctionCallFn?,
        hostFnRelease: JsiHostFunctionReleaseFn?,
        lazyCtx: UnsafeMutableRawPointer?,
        lazyResolve: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UnsafeMutableRawPointer?, UInt64, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)?,
        lazyRelease: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    ) -> (status: Int32, ok: Bool) {
        var fnClaimed = [Bool](repeating: false, count: specs.count)
        var setterClaimed = [Bool](repeating: false, count: specs.count)
        var lazyClaimed = false
        defer {
            if let release = hostFnRelease {
                for i in 0..<specs.count {
                    if !fnClaimed[i], let ctx = specs[i].fnCtx { release(ctx) }
                    if !setterClaimed[i], let sCtx = specs[i].setterCtx { release(sCtx) }
                }
            }
            if !lazyClaimed, let lCtx = lazyCtx, let lRelease = lazyRelease {
                lRelease(lCtx)
            }
        }

        let (st, ok) = jsiCapture {
            try withBoundary {
                guard objVal.isObject, let ptr0 = objVal.asPtr, !ptr0.isNull else {
                    return false
                }
                let hdr0 = heap.rawPtr(ptr0).load(as: ChCellHeader.self)
                guard UInt32(hdr0.kind) == CH_CELL_OBJECT,
                      (hdr0.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0 else {
                    return false
                }
                let rootMark = tempRoots.count
                let objIdx = pushTempRoot(objVal)
                var valueRootIndices = [Int](repeating: -1, count: specs.count)
                for i in 0..<specs.count {
                    if UInt32(specs[i].kind) == CH_JSI_PROP_VALUE.rawValue {
                        valueRootIndices[i] = pushTempRoot(JSValue(raw: specs[i].valueRaw))
                    }
                }
                defer { popTempRoots(to: rootMark) }

                try applyJsiBatchLocked(
                    objIdx: objIdx,
                    specs: specs,
                    valueRootIndices: valueRootIndices,
                    hostFnCall: hostFnCall,
                    hostFnRelease: hostFnRelease,
                    lazyCtx: lazyCtx,
                    lazyResolve: lazyResolve,
                    lazyRelease: lazyRelease,
                    fnClaimed: &fnClaimed,
                    setterClaimed: &setterClaimed,
                    lazyClaimed: &lazyClaimed
                )
                return true
            }
        }
        return (st, ok ?? false)
    }

    public func jsiCreateObjectWithProperties(
        prototype protoVal: JSValue,
        specs: UnsafeBufferPointer<ChJsiPropSpec>,
        hostFnCall: JsiHostFunctionCallFn?,
        hostFnRelease: JsiHostFunctionReleaseFn?,
        lazyCtx: UnsafeMutableRawPointer?,
        lazyResolve: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UnsafeMutableRawPointer?, UInt64, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)?,
        lazyRelease: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    ) -> (status: Int32, result: JSValue) {
        var fnClaimed = [Bool](repeating: false, count: specs.count)
        var setterClaimed = [Bool](repeating: false, count: specs.count)
        var lazyClaimed = false
        defer {
            if let release = hostFnRelease {
                for i in 0..<specs.count {
                    if !fnClaimed[i], let ctx = specs[i].fnCtx { release(ctx) }
                    if !setterClaimed[i], let sCtx = specs[i].setterCtx { release(sCtx) }
                }
            }
            if !lazyClaimed, let lCtx = lazyCtx, let lRelease = lazyRelease {
                lRelease(lCtx)
            }
        }

        let (st, val) = jsiCapture {
            try withBoundary {
                let rootMark = tempRoots.count
                let protoIdx = pushTempRoot(protoVal)
                var valueRootIndices = [Int](repeating: -1, count: specs.count)
                var eagerCount = 0
                var hasLazy = false
                for i in 0..<specs.count {
                    let k = UInt32(specs[i].kind)
                    if k == CH_JSI_PROP_VALUE.rawValue {
                        valueRootIndices[i] = pushTempRoot(JSValue(raw: specs[i].valueRaw))
                        eagerCount += 1
                    } else if k == CH_JSI_PROP_LAZY.rawValue {
                        hasLazy = true
                    } else {
                        eagerCount += 1
                    }
                }
                defer { popTempRoots(to: rootMark) }

                let curProto = tempRoot(at: protoIdx)
                let resolvedProto: HeapPtr32
                if curProto.isUndefined {
                    resolvedProto = objectProto
                } else if curProto.isNull {
                    resolvedProto = .null
                } else if (curProto.isObject || curProto.isClosure), let pp = curProto.asPtr, !pp.isNull {
                    resolvedProto = pp
                } else {
                    throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
                }

                let isClosureProto = curProto.isClosure
                let totalInlineWant = eagerCount + (hasLazy ? 1 : 0)
                let inlineCap = UInt16(min(Self.maxBatchInlineCap, max(4, totalInlineWant)))
                let objPtr = try allocObjectCell(inlineCap: inlineCap, proto: isClosureProto ? .null : resolvedProto)
                if isClosureProto, let finalProto = tempRoot(at: protoIdx).asPtr, !finalProto.isNull {
                    heap.rawPtr(objPtr).assumingMemoryBound(to: ChObjectCell.self).pointee.proto = finalProto.raw
                    heap.writeBarrier(container: objPtr.raw, stored: .closure(finalProto))
                }
                let objIdx = pushTempRoot(.object(objPtr))

                try applyJsiBatchLocked(
                    objIdx: objIdx,
                    specs: specs,
                    valueRootIndices: valueRootIndices,
                    hostFnCall: hostFnCall,
                    hostFnRelease: hostFnRelease,
                    lazyCtx: lazyCtx,
                    lazyResolve: lazyResolve,
                    lazyRelease: lazyRelease,
                    fnClaimed: &fnClaimed,
                    setterClaimed: &setterClaimed,
                    lazyClaimed: &lazyClaimed
                )
                return tempRoot(at: objIdx)
            }
        }
        return (st, val ?? .undefined)
    }
}
