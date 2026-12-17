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
    // @ref LLP 0008#native-classes-and-batched-property-extensions -- Batched object/property install, zero-ARC JsiHostFunctionEntry, and JS-callable accessor descriptors
    /// Maximum inline slot count chosen automatically for fresh batched objects so typical module
    /// objects and class prototypes stay completely inline with zero overflow allocations.
    private static let maxBatchInlineCap: Int = 64

    /// Creates a plain JS object with `prototype` and installs `properties` in a single batched pass
    /// (right-sized inline capacity, single overflow allocation if >64 eager properties, single-shot
    /// batch shape resolution, and one shared lazy table for any `.lazy` entries).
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

            if !protoVal.isUndefined && !protoVal.isNull {
                guard (protoVal.isObject || protoVal.isClosure), let pp = protoVal.asPtr, !pp.isNull else {
                    throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
                }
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

            syncFromC()
            defer { syncToC() }

            let rootMark = tempRoots.count
            let protoIdx = pushTempRoot(protoVal)
            defer { popTempRoots(to: rootMark) }

            // Root all heap-pointer input JSValues BEFORE allocating the target object or any cells.
            var valueRootIndices = [Int](repeating: -1, count: properties.count)
            for i in 0..<properties.count {
                if case .value(let v) = properties[i].kind, v.isHeapPtr {
                    valueRootIndices[i] = pushTempRoot(v)
                }
            }

            let totalInlineWant = eagerCount + (hasLazy ? 1 : 0)
            let inlineCap = UInt16(min(Self.maxBatchInlineCap, max(4, totalInlineWant)))
            let objPtr = try allocFreshBatchObjectNoSyncLocked(inlineCap: inlineCap, protoIdx: protoIdx)
            let objIdx = pushTempRoot(.object(objPtr))

            let claimedLazy = try applySwiftBatchLocked(
                objIdx: objIdx,
                isFreshObject: true,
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
    /// single batched pass (pre-sized overflow storage, single-shot batch shape when adding new keys,
    /// single PIC invalidation if needed, and one shared lazy table for any `.lazy` entries).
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

            syncFromC()
            defer { syncToC() }

            let rootMark = tempRoots.count
            let objIdx = pushTempRoot(object)
            var valueRootIndices = [Int](repeating: -1, count: properties.count)
            for i in 0..<properties.count {
                if case .value(let v) = properties[i].kind, v.isHeapPtr {
                    valueRootIndices[i] = pushTempRoot(v)
                }
            }
            defer { popTempRoots(to: rootMark) }

            let claimedLazy = try applySwiftBatchLocked(
                objIdx: objIdx,
                isFreshObject: false,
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

    // MARK: - Internal Low-Level Helpers (Caller Owns syncFromC / syncToC)

    /// Fast inline SmallValue packer avoiding cross-module calls for SMI, bool, null, undefined,
    /// and heap pointers. Only non-SMI doubles and hostCaps call into `heap.packSmallValue`.
    @inline(__always)
    private func packSmallValueNoAllocOrBox(_ val: JSValue) throws -> (sv: SmallValue, mayHaveGC: Bool) {
        if let d = val.asNumber {
            if d >= -268_435_456.0 && d <= 268_435_455.0 {
                let i = Int32(d)
                if Double(i) == d && !(i == 0 && d.sign == .minus) {
                    if let smi = SmallValue.smi(i) {
                        return (smi, false)
                    }
                }
            }
            return (try heap.packSmallValue(val, roots: self), true)
        }
        if val.isUndefined { return (.undefined, false) }
        if val.isNull { return (.null, false) }
        if val == .true { return (.true, false) }
        if val == .false { return (.false, false) }
        if val.isObject, let p = val.asPtr { return (.object(p), false) }
        if val.isString, let p = val.asPtr { return (.string(p), false) }
        if val.isClosure, let p = val.asPtr { return (.closure(p), false) }
        if val.isCell, let p = val.asPtr { return (.cell(p), false) }
        return (try heap.packSmallValue(val, roots: self), true)
    }

    /// Allocates a fresh `CH_CELL_OBJECT` with `inlineCap` inline slots and prototype rooted at
    /// `protoIdx` (handling `undefined` -> `objectProto`, `null` -> `.null`, objects, and closures).
    private func allocFreshBatchObjectNoSyncLocked(inlineCap: UInt16, protoIdx: Int) throws -> HeapPtr32 {
        let cap: UInt16 = max(inlineCap, 4)
        let bytes = MemoryLayout<ChObjectCell>.stride + Int(cap) * 4
        let ptr = try heap.alloc(bytes: bytes, roots: self)

        let curProto = tempRoot(at: protoIdx)
        let resolvedProto: HeapPtr32
        if curProto.isUndefined {
            resolvedProto = objectProto
        } else if curProto.isNull {
            resolvedProto = .null
        } else {
            resolvedProto = curProto.asPtr ?? .null
        }

        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let obj = raw.assumingMemoryBound(to: ChObjectCell.self)
        obj.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_OBJECT),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: cap,
            extra: 0
        )
        obj.pointee.overflow = 0
        obj.pointee.proto = resolvedProto.raw
        if isOld && !resolvedProto.isNull {
            heap.writeBarrier(
                container: ptr.raw,
                stored: curProto.isClosure ? .closure(resolvedProto) : .object(resolvedProto)
            )
        }
        let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        for i in 0..<Int(cap) { slots[i] = CH_SV_UNDEFINED }
        return ptr
    }

    /// Pre-allocates the overflow array once so adding `neededTotalSlots` properties performs zero
    /// intermediate overflow resizes.
    private func preallocateOverflowIfNeededNoSyncLocked(objIdx: Int, neededTotalSlots: Int) throws {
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
        let newOvf = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)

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

    /// Writes `sv` into a slot whose inline or overflow storage is guaranteed to exist.
    @inline(__always)
    private func writePreallocatedSlot(objPtr: HeapPtr32, inlineCap: UInt16, slot: UInt32, sv: SmallValue) {
        let raw = heap.rawPtr(objPtr)
        if slot < inlineCap {
            raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).storeBytes(of: sv.raw, as: UInt32.self)
            if sv.isHeapPtr {
                heap.writeBarrier(container: objPtr.raw, stored: sv)
            }
        } else {
            let ovfOff = raw.load(as: ChObjectCell.self).overflow
            let ovfPtr = HeapPtr32(unchecked: ovfOff)
            let ovfRaw = heap.rawPtr(ovfPtr)
            let ovfIdx = Int(slot) - Int(inlineCap)
            let sa = ovfRaw.assumingMemoryBound(to: ChSmallValueArrayCell.self)
            if UInt32(ovfIdx + 1) > sa.pointee.len { sa.pointee.len = UInt32(ovfIdx + 1) }
            ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).storeBytes(of: sv.raw, as: UInt32.self)
            if sv.isHeapPtr {
                heap.writeBarrier(container: ovfPtr.raw, stored: sv)
            }
        }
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

    /// General per-property fallback writer used when a batch overwrites existing slots, targets a
    /// dictionary shape, or targets an object with deleted slot holes.
    private func writeBatchedPropertyNoSyncLocked(
        objIdx: Int,
        atomId: UInt32,
        val: JSValue,
        valRootIdx: Int,
        attrs: PropAttrs,
        isAccessor: Bool
    ) throws -> (mutated: Bool, mustInvalidateAll: Bool) {
        var ptr = tempRoot(at: objIdx).asPtr!
        var raw = heap.rawPtr(ptr)
        var hdr = raw.load(as: ChCellHeader.self)
        let oldShape = hdr.extra

        if shapes.hasLazyProps(oldShape) {
            removePendingLazyEntryLocked(objPtr: ptr, shapeId: oldShape, atomId: atomId)
        }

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

        let curVal = valRootIdx >= 0 ? tempRoot(at: valRootIdx) : val
        let (sv, mayHaveGC) = try packSmallValueNoAllocOrBox(curVal)
        if mayHaveGC {
            ptr = tempRoot(at: objIdx).asPtr!
            raw = heap.rawPtr(ptr)
            hdr = raw.load(as: ChCellHeader.self)
        }

        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[Int(slot)] = sv.raw
            if sv.isHeapPtr {
                heap.writeBarrier(container: ptr.raw, stored: sv)
            }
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
                let (refreshedSv, _) = try packSmallValueNoAllocOrBox(tempRoot(at: svRoot))
                popTempRoots(to: svRoot)
                ptr = tempRoot(at: objIdx).asPtr!
                raw = heap.rawPtr(ptr)
                ovfPtr = HeapPtr32(unchecked: raw.load(as: ChObjectCell.self).overflow)
                let finalSlots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                finalSlots[ovfIdx] = refreshedSv.raw
                if refreshedSv.isHeapPtr {
                    heap.writeBarrier(container: ovfPtr.raw, stored: refreshedSv)
                }
            } else {
                let sa = heap.rawPtr(ovfPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                if UInt32(ovfIdx + 1) > sa.pointee.len { sa.pointee.len = UInt32(ovfIdx + 1) }
                let slots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[ovfIdx] = sv.raw
                if sv.isHeapPtr {
                    heap.writeBarrier(container: ovfPtr.raw, stored: sv)
                }
            }
        }

        if targetShape != oldShape {
            ptr = tempRoot(at: objIdx).asPtr!
            heap.rawPtr(ptr).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = targetShape
            return (mutated: true, mustInvalidateAll: false)
        }
        return (mutated: true, mustInvalidateAll: existed && (isAccessor || !attrs.contains(.writable)))
    }

    private func allocNativeAccessorCellNoSyncLocked(
        propName: String,
        getter: NativeFunction?,
        setter: NativeFunction?,
        fastGetter: ChFastGetterFn?,
        fastSetter: ChFastSetterFn?
    ) throws -> HeapPtr32 {
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }

        var getIdx: Int? = nil
        if let getter {
            syncToC()
            let fnVal = try registerNativeFunction(getter, name: "get \(propName)", length: 0)
            syncFromC()
            getIdx = pushTempRoot(fnVal)
        }
        var setIdx: Int? = nil
        if let setter {
            syncToC()
            let fnVal = try registerNativeFunction(setter, name: "set \(propName)", length: 1)
            syncFromC()
            setIdx = pushTempRoot(fnVal)
        }
        let fastGId = fastGetter.map { registerFastGetter($0) } ?? CH_NO_ACCESSOR_FN
        let fastSId = fastSetter.map { registerFastSetter($0) } ?? CH_NO_ACCESSOR_FN

        let accPtr = try heap.alloc(bytes: MemoryLayout<ChAccessorCell>.stride, roots: self)
        let isOld = !heap.isInNursery(accPtr.raw)
        var accAux: UInt16 = 0
        var getterField: UInt32 = CH_NO_ACCESSOR_FN
        var setterField: UInt32 = CH_NO_ACCESSOR_FN
        if let gIdx = getIdx, let gp = tempRoot(at: gIdx).asPtr {
            let sv = SmallValue.object(gp)
            accAux |= UInt16(CH_ACC_AUX_JS_GETTER)
            getterField = sv.raw
            if isOld { heap.writeBarrier(container: accPtr.raw, stored: sv) }
        }
        if let sIdx = setIdx, let sp = tempRoot(at: sIdx).asPtr {
            let sv = SmallValue.object(sp)
            accAux |= UInt16(CH_ACC_AUX_JS_SETTER)
            setterField = sv.raw
            if isOld { heap.writeBarrier(container: accPtr.raw, stored: sv) }
        }
        let cell = heap.rawPtr(accPtr).assumingMemoryBound(to: ChAccessorCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ACCESSOR),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: accAux,
            extra: 0
        )
        cell.pointee.getterFnId = getterField
        cell.pointee.setterFnId = setterField
        cell.pointee.fastGetterId = fastGId
        cell.pointee.fastSetterId = fastSId
        return accPtr
    }

    private func applySwiftBatchLocked(
        objIdx: Int,
        isFreshObject: Bool,
        properties: [BatchPropertyDescriptor],
        valueRootIndices: [Int],
        onLazyRelease: (() -> Void)?,
        lazyResolver: LazyPropertyResolver?
    ) throws -> Bool {
        let count = properties.count
        guard count > 0 else { return false }

        // Intern all atoms once and deduplicate preserving first-occurrence key order while
        // applying the last descriptor for each atom.
        var atoms: [UInt32] = []
        atoms.reserveCapacity(count)
        for i in 0..<count {
            atoms.append(internAtom(properties[i].name))
        }

        var orderedIndices: [Int] = []
        orderedIndices.reserveCapacity(count)
        if count <= 24 {
            for i in 0..<count {
                let a = atoms[i]
                var existingPos = -1
                for p in 0..<orderedIndices.count {
                    if atoms[orderedIndices[p]] == a {
                        existingPos = p
                        break
                    }
                }
                if existingPos >= 0 {
                    orderedIndices[existingPos] = i
                } else {
                    orderedIndices.append(i)
                }
            }
        } else {
            var posForAtom: [UInt32: Int] = [:]
            posForAtom.reserveCapacity(count)
            for i in 0..<count {
                let a = atoms[i]
                if let pos = posForAtom[a] {
                    orderedIndices[pos] = i
                } else {
                    posForAtom[a] = orderedIndices.count
                    orderedIndices.append(i)
                }
            }
        }

        let startPtr = tempRoot(at: objIdx).asPtr!
        let startHdr = heap.rawPtr(startPtr).load(as: ChCellHeader.self)
        let startShape = startHdr.extra
        let inlineCap = startHdr.aux
        let existingCount = Int(shapes.propCount(of: startShape))
        let hadLazyBefore = shapes.hasLazyProps(startShape)

        var eagerCount = 0
        var lazyAtoms: [UInt32] = []
        var lazyAttrs: [UInt8] = []
        for i in orderedIndices {
            if case .lazy = properties[i].kind {
                lazyAtoms.append(atoms[i])
                lazyAttrs.append(properties[i].attrs.rawValue)
            } else {
                eagerCount += 1
            }
        }
        if !isFreshObject && !lazyAtoms.isEmpty {
            let conflict = lazyAtoms.withUnsafeBufferPointer { buf in
                firstNonConfigurableConflictForLazy(objPtr: startPtr, atoms: buf)
            }
            if let conflict {
                throw VMError.jsException("TypeError: Cannot redefine property: \(atomName(conflict))")
            }
        }
        let needsLazySlot = !lazyAtoms.isEmpty && !hadLazyBefore

        var mutatedObject = false
        var mustInvalidateAllPICs = false

        // Fast path: single-shot batch shape creation/cache hit when all eager entries are new.
        var batchShapeResult: (nextShape: UInt32, firstSlot: UInt32)? = nil
        if eagerCount > 0 {
            batchShapeResult = withUnsafeTemporaryAllocation(of: ShapeTable.BatchEntry.self, capacity: eagerCount) { buf in
                var k = 0
                for i in orderedIndices {
                    let prop = properties[i]
                    switch prop.kind {
                    case .lazy:
                        continue
                    case .accessor, .fastAccessor:
                        buf[k] = ShapeTable.BatchEntry(
                            atom: atoms[i],
                            attrs: prop.attrs.subtracting(.writable).rawValue,
                            isAccessor: true
                        )
                        k += 1
                    case .value, .method:
                        buf[k] = ShapeTable.BatchEntry(
                            atom: atoms[i],
                            attrs: prop.attrs.rawValue,
                            isAccessor: false
                        )
                        k += 1
                    }
                }
                return shapes.transitionAddBatch(
                    from: startShape,
                    inlineCap: inlineCap,
                    entries: UnsafeBufferPointer(buf)
                )
            }
        }

        if let (targetShape, firstSlot) = batchShapeResult {
            try preallocateOverflowIfNeededNoSyncLocked(
                objIdx: objIdx,
                neededTotalSlots: existingCount + eagerCount + (needsLazySlot ? 1 : 0)
            )
            var curObjPtr = tempRoot(at: objIdx).asPtr!
            if hadLazyBefore {
                for i in orderedIndices {
                    if case .lazy = properties[i].kind { continue }
                    removePendingLazyEntryLocked(objPtr: curObjPtr, shapeId: startShape, atomId: atoms[i])
                }
            }
            var slot = firstSlot
            for i in orderedIndices {
                let prop = properties[i]
                switch prop.kind {
                case .value(let origVal):
                    let curVal = valueRootIndices[i] >= 0 ? tempRoot(at: valueRootIndices[i]) : origVal
                    let (sv, mayHaveGC) = try packSmallValueNoAllocOrBox(curVal)
                    if mayHaveGC { curObjPtr = tempRoot(at: objIdx).asPtr! }
                    writePreallocatedSlot(objPtr: curObjPtr, inlineCap: inlineCap, slot: slot, sv: sv)
                    slot &+= 1

                case .method(let length, let fn):
                    syncToC()
                    let fnVal = try registerNativeFunction(fn, name: prop.name, length: length)
                    syncFromC()
                    curObjPtr = tempRoot(at: objIdx).asPtr!
                    let sv = SmallValue.object(fnVal.asPtr!)
                    writePreallocatedSlot(objPtr: curObjPtr, inlineCap: inlineCap, slot: slot, sv: sv)
                    slot &+= 1

                case .accessor(let getter, let setter):
                    let accPtr = try allocNativeAccessorCellNoSyncLocked(
                        propName: prop.name,
                        getter: getter,
                        setter: setter,
                        fastGetter: nil,
                        fastSetter: nil
                    )
                    curObjPtr = tempRoot(at: objIdx).asPtr!
                    writePreallocatedSlot(objPtr: curObjPtr, inlineCap: inlineCap, slot: slot, sv: .object(accPtr))
                    slot &+= 1

                case .fastAccessor(let fastGetter, let fastSetter):
                    let accPtr = try allocNativeAccessorCellNoSyncLocked(
                        propName: prop.name,
                        getter: nil,
                        setter: nil,
                        fastGetter: fastGetter,
                        fastSetter: fastSetter
                    )
                    curObjPtr = tempRoot(at: objIdx).asPtr!
                    writePreallocatedSlot(objPtr: curObjPtr, inlineCap: inlineCap, slot: slot, sv: .object(accPtr))
                    slot &+= 1

                case .lazy:
                    continue
                }
            }
            curObjPtr = tempRoot(at: objIdx).asPtr!
            heap.rawPtr(curObjPtr).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = targetShape
            mutatedObject = true
        } else if eagerCount > 0 {
            // General fallback when overwriting existing slots or targeting dictionary/holey shapes.
            var newEagerCount = 0
            for i in orderedIndices {
                if case .lazy = properties[i].kind { continue }
                if shapes.lookupSlot(shapeId: startShape, atomId: atoms[i]) == nil {
                    newEagerCount += 1
                }
            }
            try preallocateOverflowIfNeededNoSyncLocked(
                objIdx: objIdx,
                neededTotalSlots: existingCount + newEagerCount + (needsLazySlot ? 1 : 0)
            )
            for i in orderedIndices {
                let a = atoms[i]
                let prop = properties[i]
                let entryMark = tempRoots.count
                defer { popTempRoots(to: entryMark) }

                switch prop.kind {
                case .value(let origVal):
                    let res = try writeBatchedPropertyNoSyncLocked(
                        objIdx: objIdx,
                        atomId: a,
                        val: origVal,
                        valRootIdx: valueRootIndices[i],
                        attrs: prop.attrs,
                        isAccessor: false
                    )
                    if res.mutated { mutatedObject = true }
                    if res.mustInvalidateAll { mustInvalidateAllPICs = true }

                case .method(let length, let fn):
                    syncToC()
                    let fnVal = try registerNativeFunction(fn, name: prop.name, length: length)
                    syncFromC()
                    let fnIdx = pushTempRoot(fnVal)
                    let res = try writeBatchedPropertyNoSyncLocked(
                        objIdx: objIdx,
                        atomId: a,
                        val: fnVal,
                        valRootIdx: fnIdx,
                        attrs: prop.attrs,
                        isAccessor: false
                    )
                    if res.mutated { mutatedObject = true }
                    if res.mustInvalidateAll { mustInvalidateAllPICs = true }

                case .accessor(let getter, let setter):
                    let accPtr = try allocNativeAccessorCellNoSyncLocked(
                        propName: prop.name,
                        getter: getter,
                        setter: setter,
                        fastGetter: nil,
                        fastSetter: nil
                    )
                    let accIdx = pushTempRoot(.object(accPtr))
                    let res = try writeBatchedPropertyNoSyncLocked(
                        objIdx: objIdx,
                        atomId: a,
                        val: .object(accPtr),
                        valRootIdx: accIdx,
                        attrs: prop.attrs.subtracting(.writable),
                        isAccessor: true
                    )
                    if res.mutated { mutatedObject = true }
                    if res.mustInvalidateAll { mustInvalidateAllPICs = true }

                case .fastAccessor(let fastGetter, let fastSetter):
                    let accPtr = try allocNativeAccessorCellNoSyncLocked(
                        propName: prop.name,
                        getter: nil,
                        setter: nil,
                        fastGetter: fastGetter,
                        fastSetter: fastSetter
                    )
                    let accIdx = pushTempRoot(.object(accPtr))
                    let res = try writeBatchedPropertyNoSyncLocked(
                        objIdx: objIdx,
                        atomId: a,
                        val: .object(accPtr),
                        valRootIdx: accIdx,
                        attrs: prop.attrs.subtracting(.writable),
                        isAccessor: true
                    )
                    if res.mutated { mutatedObject = true }
                    if res.mustInvalidateAll { mustInvalidateAllPICs = true }

                case .lazy:
                    continue
                }
            }
        }

        var claimedLazy = false
        if !lazyAtoms.isEmpty, let resolver = lazyResolver {
            claimedLazy = true
            syncToC()
            _ = try lazyAtoms.withUnsafeBufferPointer { aBuf in
                try lazyAttrs.withUnsafeBufferPointer { attrBuf in
                    try defineLazyPropertiesByAtoms(
                        on: tempRoot(at: objIdx),
                        atoms: aBuf,
                        attrs: attrBuf,
                        skipPicInvalidate: isFreshObject,
                        onRelease: onLazyRelease,
                        resolve: resolver
                    )
                }
            }
            syncFromC()
        }

        if !isFreshObject, let curPtr = tempRoot(at: objIdx).asPtr {
            if pristineRegExpProtoShape != 0 && curPtr == regexpProto {
                regExpProtoAccessorsMutated = true
                statePtr.pointee.regExpProtoMutated = 1
            }
            if mustInvalidateAllPICs || (mutatedObject && !picPrototypeHolders.isEmpty && picPrototypeHolders.contains(curPtr.raw)) {
                invalidatePICs()
            }
        }
        return claimedLazy
    }

    // MARK: - JSI Batched Property Installation

    /// Allocates a GC-collectible JSI `CH_CELL_NATIVE_FN` (`CH_FLAG_JSI_HOST_FN`) without per-call
    /// `syncFromC`/`syncToC` or Swift `String` allocation. Caller owns `syncFromC` / `syncToC`.
    @inline(__always)
    private func allocJsiHostFnCellNoSyncLocked(
        nameAtomId: UInt32,
        namePrefix: UInt8,
        paramCount: Int,
        context: UnsafeMutableRawPointer,
        call: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn
    ) throws -> HeapPtr32 {
        let ptr = try heap.alloc(bytes: MemoryLayout<ChNativeFnCell>.stride, roots: self)

        let entry = JsiHostFunctionEntry(
            nameAtomId: nameAtomId,
            namePrefix: namePrefix,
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
        return ptr
    }

    private func allocJsiAccessorCellNoSyncLocked(
        atomId: UInt32,
        getterCtx: UnsafeMutableRawPointer?,
        setterCtx: UnsafeMutableRawPointer?,
        call: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn,
        onGetterClaimed: () -> Void,
        onSetterClaimed: () -> Void
    ) throws -> HeapPtr32 {
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }

        var getIdx: Int = -1
        if let getterCtx {
            let fnPtr = try allocJsiHostFnCellNoSyncLocked(
                nameAtomId: atomId,
                namePrefix: 1,
                paramCount: 0,
                context: getterCtx,
                call: call,
                release: release
            )
            onGetterClaimed()
            getIdx = pushTempRoot(.object(fnPtr))
        }
        var setIdx: Int = -1
        if let setterCtx {
            let fnPtr = try allocJsiHostFnCellNoSyncLocked(
                nameAtomId: atomId,
                namePrefix: 2,
                paramCount: 1,
                context: setterCtx,
                call: call,
                release: release
            )
            onSetterClaimed()
            setIdx = pushTempRoot(.object(fnPtr))
        }

        let accPtr = try heap.alloc(bytes: MemoryLayout<ChAccessorCell>.stride, roots: self)
        let isOld = !heap.isInNursery(accPtr.raw)
        var accAux: UInt16 = 0
        var getterField: UInt32 = CH_NO_ACCESSOR_FN
        var setterField: UInt32 = CH_NO_ACCESSOR_FN
        if getIdx >= 0, let gp = tempRoot(at: getIdx).asPtr {
            let sv = SmallValue.object(gp)
            accAux |= UInt16(CH_ACC_AUX_JS_GETTER)
            getterField = sv.raw
            if isOld { heap.writeBarrier(container: accPtr.raw, stored: sv) }
        }
        if setIdx >= 0, let sp = tempRoot(at: setIdx).asPtr {
            let sv = SmallValue.object(sp)
            accAux |= UInt16(CH_ACC_AUX_JS_SETTER)
            setterField = sv.raw
            if isOld { heap.writeBarrier(container: accPtr.raw, stored: sv) }
        }
        let cell = heap.rawPtr(accPtr).assumingMemoryBound(to: ChAccessorCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ACCESSOR),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: accAux,
            extra: 0
        )
        cell.pointee.getterFnId = getterField
        cell.pointee.setterFnId = setterField
        cell.pointee.fastGetterId = CH_NO_ACCESSOR_FN
        cell.pointee.fastSetterId = CH_NO_ACCESSOR_FN
        return accPtr
    }

    /// Shared JSI batch core. `specs` must have deduplicated `atomId`s (guaranteed by
    /// `ChamoisJSIRuntime::prepareBatchSpecs`). Claims `specs[i].fnCtx` / `setterCtx` in-place by
    /// zeroing them once transferred to GC finalizers; caller frees any remaining non-nil pointers.
    /// For `CH_JSI_PROP_VALUE`, `specs[i].paramCount` holds either `UInt32(rootIdx)` (when the
    /// value is a heap pointer) or `UInt32.max` (when it is a non-pointer primitive).
    @discardableResult
    private func applyJsiBatchLocked(
        objIdx: Int,
        isFreshObject: Bool,
        specs: UnsafeMutableBufferPointer<ChJsiPropSpec>,
        eagerCount: Int,
        hasLazy: Bool,
        hostFnCall: JsiHostFunctionCallFn?,
        hostFnRelease: JsiHostFunctionReleaseFn?,
        lazyCtx: UnsafeMutableRawPointer?,
        lazyResolve: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UnsafeMutableRawPointer?, UInt64, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)?,
        lazyRelease: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?,
        lazyClaimed: inout Bool
    ) throws -> Bool {
        let count = specs.count
        guard count > 0 else { return true }

        let startPtr = tempRoot(at: objIdx).asPtr!
        let startHdr = heap.rawPtr(startPtr).load(as: ChCellHeader.self)
        let startShape = startHdr.extra
        let inlineCap = startHdr.aux
        let existingCount = Int(shapes.propCount(of: startShape))
        let hadLazyBefore = shapes.hasLazyProps(startShape)

        var lazyAtoms: [UInt32] = []
        var lazyAttrs: [UInt8] = []
        if hasLazy {
            for i in 0..<count {
                let s = specs[i]
                if UInt32(s.kind) == UInt32(CH_JSI_PROP_LAZY.rawValue) {
                    lazyAtoms.append(s.atomId)
                    lazyAttrs.append(s.attrs & 0x07)
                }
            }
            if !isFreshObject && !lazyAtoms.isEmpty {
                let conflict = lazyAtoms.withUnsafeBufferPointer { buf in
                    firstNonConfigurableConflictForLazy(objPtr: startPtr, atoms: buf)
                }
                if conflict != nil {
                    return false
                }
            }
        }
        let needsLazySlot = !lazyAtoms.isEmpty && !hadLazyBefore

        var mutatedObject = false
        var mustInvalidateAllPICs = false

        // Fast path: single-shot batch shape creation / cache hit (zero intermediate shapes or edges).
        var batchShapeResult: (nextShape: UInt32, firstSlot: UInt32)? = nil
        if eagerCount > 0 {
            batchShapeResult = withUnsafeTemporaryAllocation(of: ShapeTable.BatchEntry.self, capacity: eagerCount) { buf in
                var k = 0
                for i in 0..<count {
                    let s = specs[i]
                    let kind = UInt32(s.kind)
                    if kind == UInt32(CH_JSI_PROP_LAZY.rawValue) { continue }
                    let isAcc = (kind == UInt32(CH_JSI_PROP_ACCESSOR.rawValue))
                    let attrBits = isAcc ? (s.attrs & 0x06) : (s.attrs & 0x07)
                    buf[k] = ShapeTable.BatchEntry(atom: s.atomId, attrs: attrBits, isAccessor: isAcc)
                    k += 1
                }
                return shapes.transitionAddBatch(
                    from: startShape,
                    inlineCap: inlineCap,
                    entries: UnsafeBufferPointer(buf)
                )
            }
        }

        if let (targetShape, firstSlot) = batchShapeResult {
            try preallocateOverflowIfNeededNoSyncLocked(
                objIdx: objIdx,
                neededTotalSlots: existingCount + eagerCount + (needsLazySlot ? 1 : 0)
            )
            var curObjPtr = tempRoot(at: objIdx).asPtr!
            if hadLazyBefore {
                for i in 0..<count {
                    if UInt32(specs[i].kind) == UInt32(CH_JSI_PROP_LAZY.rawValue) { continue }
                    removePendingLazyEntryLocked(objPtr: curObjPtr, shapeId: startShape, atomId: specs[i].atomId)
                }
            }
            var slot = firstSlot
            for i in 0..<count {
                let s = specs[i]
                switch UInt32(s.kind) {
                case UInt32(CH_JSI_PROP_VALUE.rawValue):
                    let curVal = (s.paramCount == UInt32.max) ? JSValue(raw: s.valueRaw) : tempRoot(at: Int(s.paramCount))
                    let (sv, mayHaveGC) = try packSmallValueNoAllocOrBox(curVal)
                    if mayHaveGC { curObjPtr = tempRoot(at: objIdx).asPtr! }
                    writePreallocatedSlot(objPtr: curObjPtr, inlineCap: inlineCap, slot: slot, sv: sv)
                    slot &+= 1

                case UInt32(CH_JSI_PROP_HOST_FN.rawValue):
                    guard let ctx = s.fnCtx, let call = hostFnCall, let release = hostFnRelease else {
                        throw VMError.runtimeError("Missing HostFunction callback in defineProperties")
                    }
                    let fnPtr = try allocJsiHostFnCellNoSyncLocked(
                        nameAtomId: s.atomId,
                        namePrefix: 0,
                        paramCount: Int(s.paramCount),
                        context: ctx,
                        call: call,
                        release: release
                    )
                    specs[i].fnCtx = nil
                    curObjPtr = tempRoot(at: objIdx).asPtr!
                    writePreallocatedSlot(objPtr: curObjPtr, inlineCap: inlineCap, slot: slot, sv: .object(fnPtr))
                    slot &+= 1

                case UInt32(CH_JSI_PROP_ACCESSOR.rawValue):
                    guard let call = hostFnCall, let release = hostFnRelease else {
                        throw VMError.runtimeError("Missing Accessor callback in defineProperties")
                    }
                    let accPtr = try allocJsiAccessorCellNoSyncLocked(
                        atomId: s.atomId,
                        getterCtx: s.fnCtx,
                        setterCtx: s.setterCtx,
                        call: call,
                        release: release,
                        onGetterClaimed: { specs[i].fnCtx = nil },
                        onSetterClaimed: { specs[i].setterCtx = nil }
                    )
                    curObjPtr = tempRoot(at: objIdx).asPtr!
                    writePreallocatedSlot(objPtr: curObjPtr, inlineCap: inlineCap, slot: slot, sv: .object(accPtr))
                    slot &+= 1

                case UInt32(CH_JSI_PROP_LAZY.rawValue):
                    continue

                default:
                    throw VMError.runtimeError("Unknown ChJsiPropKind \(s.kind)")
                }
            }
            curObjPtr = tempRoot(at: objIdx).asPtr!
            heap.rawPtr(curObjPtr).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = targetShape
            mutatedObject = true
        } else if eagerCount > 0 {
            var newEagerCount = 0
            for i in 0..<count {
                let s = specs[i]
                if UInt32(s.kind) == UInt32(CH_JSI_PROP_LAZY.rawValue) { continue }
                if shapes.lookupSlot(shapeId: startShape, atomId: s.atomId) == nil {
                    newEagerCount += 1
                }
            }
            try preallocateOverflowIfNeededNoSyncLocked(
                objIdx: objIdx,
                neededTotalSlots: existingCount + newEagerCount + (needsLazySlot ? 1 : 0)
            )

            for i in 0..<count {
                let s = specs[i]
                let attrs = PropAttrs(rawValue: s.attrs & 0x07)
                let entryMark = tempRoots.count
                defer { popTempRoots(to: entryMark) }

                switch UInt32(s.kind) {
                case UInt32(CH_JSI_PROP_VALUE.rawValue):
                    let rootIdx = (s.paramCount == UInt32.max) ? -1 : Int(s.paramCount)
                    let res = try writeBatchedPropertyNoSyncLocked(
                        objIdx: objIdx,
                        atomId: s.atomId,
                        val: JSValue(raw: s.valueRaw),
                        valRootIdx: rootIdx,
                        attrs: attrs,
                        isAccessor: false
                    )
                    if res.mutated { mutatedObject = true }
                    if res.mustInvalidateAll { mustInvalidateAllPICs = true }

                case UInt32(CH_JSI_PROP_HOST_FN.rawValue):
                    guard let ctx = s.fnCtx, let call = hostFnCall, let release = hostFnRelease else {
                        throw VMError.runtimeError("Missing HostFunction callback in defineProperties")
                    }
                    let fnPtr = try allocJsiHostFnCellNoSyncLocked(
                        nameAtomId: s.atomId,
                        namePrefix: 0,
                        paramCount: Int(s.paramCount),
                        context: ctx,
                        call: call,
                        release: release
                    )
                    specs[i].fnCtx = nil
                    let fnIdx = pushTempRoot(.object(fnPtr))
                    let res = try writeBatchedPropertyNoSyncLocked(
                        objIdx: objIdx,
                        atomId: s.atomId,
                        val: .object(fnPtr),
                        valRootIdx: fnIdx,
                        attrs: attrs,
                        isAccessor: false
                    )
                    if res.mutated { mutatedObject = true }
                    if res.mustInvalidateAll { mustInvalidateAllPICs = true }

                case UInt32(CH_JSI_PROP_ACCESSOR.rawValue):
                    guard let call = hostFnCall, let release = hostFnRelease else {
                        throw VMError.runtimeError("Missing Accessor callback in defineProperties")
                    }
                    let accPtr = try allocJsiAccessorCellNoSyncLocked(
                        atomId: s.atomId,
                        getterCtx: s.fnCtx,
                        setterCtx: s.setterCtx,
                        call: call,
                        release: release,
                        onGetterClaimed: { specs[i].fnCtx = nil },
                        onSetterClaimed: { specs[i].setterCtx = nil }
                    )
                    let accIdx = pushTempRoot(.object(accPtr))
                    let res = try writeBatchedPropertyNoSyncLocked(
                        objIdx: objIdx,
                        atomId: s.atomId,
                        val: .object(accPtr),
                        valRootIdx: accIdx,
                        attrs: attrs.subtracting(.writable),
                        isAccessor: true
                    )
                    if res.mutated { mutatedObject = true }
                    if res.mustInvalidateAll { mustInvalidateAllPICs = true }

                case UInt32(CH_JSI_PROP_LAZY.rawValue):
                    continue

                default:
                    throw VMError.runtimeError("Unknown ChJsiPropKind \(s.kind)")
                }
            }
        }

        if !lazyAtoms.isEmpty {
            guard let lCtx = lazyCtx, let lResolve = lazyResolve, let lRelease = lazyRelease else {
                throw VMError.runtimeError("Lazy property descriptors require a LazyPropertyResolver")
            }
            lazyClaimed = true
            syncToC()
            _ = try lazyAtoms.withUnsafeBufferPointer { aBuf in
                try lazyAttrs.withUnsafeBufferPointer { attrBuf in
                    try defineLazyPropertiesByAtoms(
                        on: tempRoot(at: objIdx),
                        atoms: aBuf,
                        attrs: attrBuf,
                        skipPicInvalidate: isFreshObject,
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
            syncFromC()
        }

        if !isFreshObject, let curPtr = tempRoot(at: objIdx).asPtr {
            if pristineRegExpProtoShape != 0 && curPtr == regexpProto {
                regExpProtoAccessorsMutated = true
                statePtr.pointee.regExpProtoMutated = 1
            }
            if mustInvalidateAllPICs || (mutatedObject && !picPrototypeHolders.isEmpty && picPrototypeHolders.contains(curPtr.raw)) {
                invalidatePICs()
            }
        }
        return true
    }

    /// JSI bridge entry point for batched `defineProperties`. `specs` must have deduplicated
    /// `atomId`s (guaranteed by `ChamoisJSIRuntime::prepareBatchSpecs`).
    public func jsiDefineProperties(
        _ objVal: JSValue,
        specs: UnsafeMutableBufferPointer<ChJsiPropSpec>,
        hostFnCall: JsiHostFunctionCallFn?,
        hostFnRelease: JsiHostFunctionReleaseFn?,
        lazyCtx: UnsafeMutableRawPointer?,
        lazyResolve: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UnsafeMutableRawPointer?, UInt64, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)?,
        lazyRelease: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    ) -> (status: Int32, ok: Bool) {
        var lazyClaimed = false
        defer {
            if let release = hostFnRelease {
                for i in 0..<specs.count {
                    if let ctx = specs[i].fnCtx { release(ctx) }
                    if let sCtx = specs[i].setterCtx { release(sCtx) }
                }
            }
            if !lazyClaimed, let lCtx = lazyCtx, let lRelease = lazyRelease {
                lRelease(lCtx)
            }
        }

        let (st, ok) = jsiCapture {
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
            var eagerCount = 0
            var hasLazy = false
            for i in 0..<specs.count {
                let k = UInt32(specs[i].kind)
                if k == UInt32(CH_JSI_PROP_VALUE.rawValue) {
                    let v = JSValue(raw: specs[i].valueRaw)
                    specs[i].paramCount = v.isHeapPtr ? UInt32(pushTempRoot(v)) : UInt32.max
                    eagerCount += 1
                } else if k == UInt32(CH_JSI_PROP_LAZY.rawValue) {
                    hasLazy = true
                } else {
                    eagerCount += 1
                }
            }
            defer { popTempRoots(to: rootMark) }

            return try applyJsiBatchLocked(
                objIdx: objIdx,
                isFreshObject: false,
                specs: specs,
                eagerCount: eagerCount,
                hasLazy: hasLazy,
                hostFnCall: hostFnCall,
                hostFnRelease: hostFnRelease,
                lazyCtx: lazyCtx,
                lazyResolve: lazyResolve,
                lazyRelease: lazyRelease,
                lazyClaimed: &lazyClaimed
            )
        }
        return (st, ok ?? false)
    }

    /// JSI bridge entry point for batched `createObjectWithProperties`. `specs` must have
    /// deduplicated `atomId`s (guaranteed by `ChamoisJSIRuntime::prepareBatchSpecs`).
    public func jsiCreateObjectWithProperties(
        prototype protoVal: JSValue,
        specs: UnsafeMutableBufferPointer<ChJsiPropSpec>,
        hostFnCall: JsiHostFunctionCallFn?,
        hostFnRelease: JsiHostFunctionReleaseFn?,
        lazyCtx: UnsafeMutableRawPointer?,
        lazyResolve: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UnsafeMutableRawPointer?, UInt64, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)?,
        lazyRelease: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    ) -> (status: Int32, result: JSValue) {
        var lazyClaimed = false
        defer {
            if let release = hostFnRelease {
                for i in 0..<specs.count {
                    if let ctx = specs[i].fnCtx { release(ctx) }
                    if let sCtx = specs[i].setterCtx { release(sCtx) }
                }
            }
            if !lazyClaimed, let lCtx = lazyCtx, let lRelease = lazyRelease {
                lRelease(lCtx)
            }
        }

        let (st, val) = jsiCapture {
            if !protoVal.isUndefined && !protoVal.isNull {
                guard (protoVal.isObject || protoVal.isClosure), let pp = protoVal.asPtr, !pp.isNull else {
                    throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
                }
            }

            let rootMark = tempRoots.count
            let protoIdx = pushTempRoot(protoVal)
            var eagerCount = 0
            var hasLazy = false
            for i in 0..<specs.count {
                let k = UInt32(specs[i].kind)
                if k == UInt32(CH_JSI_PROP_VALUE.rawValue) {
                    let v = JSValue(raw: specs[i].valueRaw)
                    specs[i].paramCount = v.isHeapPtr ? UInt32(pushTempRoot(v)) : UInt32.max
                    eagerCount += 1
                } else if k == UInt32(CH_JSI_PROP_LAZY.rawValue) {
                    hasLazy = true
                } else {
                    eagerCount += 1
                }
            }
            defer { popTempRoots(to: rootMark) }

            let totalInlineWant = eagerCount + (hasLazy ? 1 : 0)
            let inlineCap = UInt16(min(Self.maxBatchInlineCap, max(4, totalInlineWant)))
            let objPtr = try allocFreshBatchObjectNoSyncLocked(inlineCap: inlineCap, protoIdx: protoIdx)
            let objIdx = pushTempRoot(.object(objPtr))

            try applyJsiBatchLocked(
                objIdx: objIdx,
                isFreshObject: true,
                specs: specs,
                eagerCount: eagerCount,
                hasLazy: hasLazy,
                hostFnCall: hostFnCall,
                hostFnRelease: hostFnRelease,
                lazyCtx: lazyCtx,
                lazyResolve: lazyResolve,
                lazyRelease: lazyRelease,
                lazyClaimed: &lazyClaimed
            )
            return tempRoot(at: objIdx)
        }
        return (st, val ?? .undefined)
    }
}
