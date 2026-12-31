import CChamoisABI
import ChamoisCore

/// Whether a fast getter or setter accepts a Swift object.
@_spi(ChamoisInternal)
public typealias FastReceiverCheck = (AnyObject) -> Bool

// Objects that are not plain objects keep their own properties in a plain object, the property holder. It has the
// properties that script code adds, and not the ones that come from the cell (`length` and the elements of an array,
// `prototype` of a function). Each kind of object has its own place for the offset of the holder.
//
// The holder is not the object of the script. So a getter or a setter in the holder must get the real object as `this`,
// and the holder has the flags for frozen and not extensible objects only as a copy of the flags of the object.
// @ref LLP 0003#property-holders -- which operations must look at the holder
extension JSVM {
    /// The object with the own properties of the object at `ptr`: the object itself when it is a plain object, nil when
    /// it has no such properties yet.
    @inline(__always)
    func propertyHolder(of ptr: HeapPtr32) -> HeapPtr32? {
        let raw = heap.rawPtr(ptr)
        let holder: UInt32
        switch UInt32(raw.load(as: ChCellHeader.self).kind) {
        case CH_CELL_OBJECT: return ptr
        case CH_CELL_HOST_OBJECT: holder = raw.load(as: ChHostObjectCell.self).expando
        case CH_CELL_CLOSURE: holder = raw.load(as: ChClosureCell.self).pad
        case CH_CELL_NATIVE_FN: holder = raw.load(as: ChNativeFnCell.self).hostId
        case CH_CELL_ARRAY: return readArrayExpando(ptr)?.asPtr
        case CH_CELL_TYPED_ARRAY, CH_CELL_ARRAY_BUFFER, CH_CELL_DATA_VIEW:
            return arrayExpandos.isEmpty ? nil : arrayExpandos[ptr.raw]?.asPtr
        default: return nil
        }
        return holder == 0 ? nil : HeapPtr32(unchecked: holder)
    }

    /// The property holder of `object`, which gets one when it has none.
    func ensurePropertyHolder(_ object: JSValue) throws -> HeapPtr32 {
        if object.isClosure { return try ensureClosureProps(object) }
        switch UInt32(heap.rawPtr(object.asPtr!).load(as: ChCellHeader.self).kind) {
        case CH_CELL_OBJECT: return object.asPtr!
        case CH_CELL_HOST_OBJECT: return try ensureHostObjectHolder(object)
        case CH_CELL_NATIVE_FN: return try ensureNativeFnProps(object)
        case CH_CELL_ARRAY: return try ensureArrayExpando(object)
        default: return try ensureGenericExpando(object)
        }
    }

    func ensureHostObjectHolder(_ object: JSValue) throws -> HeapPtr32 {
        if let holder = propertyHolder(of: object.asPtr!) { return holder }
        let root = pushTempRoot(object)
        defer { popTempRoots(to: root) }
        let holder = try allocObjectCell(inlineCap: 4, proto: .null)
        let ptr = tempRoot(at: root).asPtr!
        copyIntegrityFlags(from: ptr, to: holder)
        heap.rawPtr(ptr).assumingMemoryBound(to: ChHostObjectCell.self).pointee.expando = holder.raw
        heap.writeBarrier(container: ptr.raw, stored: .object(holder))
        return holder
    }

    /// A new holder of an object that is frozen or not extensible gets the same flags.
    func copyIntegrityFlags(from object: HeapPtr32, to holder: HeapPtr32) {
        let flags = heap.rawPtr(object).load(as: ChCellHeader.self).flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)
        heap.rawPtr(holder).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= flags
    }

    /// The value in the slot of an own property of a plain object: the value of the property, or its accessor cell.
    @inline(__always)
    func ownSlotValue(_ object: HeapPtr32, atomId: UInt32) -> JSValue? {
        let raw = heap.rawPtr(object)
        let cell = raw.load(as: ChObjectCell.self)
        guard UInt32(cell.header.kind) == CH_CELL_OBJECT,
              let slot = shapes.lookupSlot(shapeId: cell.header.extra, atomId: atomId) else { return nil }
        if slot < cell.header.aux {
            return heap.unpackSmallValue(raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: SmallValue.self))
        }
        guard cell.overflow != 0 else { return nil }
        let index = Int(slot) - Int(cell.header.aux)
        return heap.unpackSmallValue(
            heap.rawPtr(HeapPtr32(unchecked: cell.overflow))
                .advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + index * 4).load(as: SmallValue.self)
        )
    }

    /// Whether all properties in the holder have the attributes of a sealed or of a frozen object.
    func holderIsSealed(_ holder: HeapPtr32, frozen: Bool) -> Bool {
        let shape = heap.rawPtr(holder).load(as: ChCellHeader.self).extra
        for (atom, _) in shapes.orderedEntries(of: shape, enumerableOnly: false) where !isHiddenAtom(atom) {
            let attrs = shapes.attrs(of: shape, atomId: atom)
            if attrs.contains(.configurable) { return false }
            if frozen, attrs.contains(.writable), lookupOwnAccessor(holder, atomId: atom) == nil { return false }
        }
        return true
    }

    // MARK: - Writes

    // `objectIdx` and `valueIdx` are temp roots in all functions below.

    /// `[[Set]]` for a name that the object has as an own property in its holder. False when the holder does not have it.
    func setOwnPropertyOfHolder(objectIdx: Int, atomId: UInt32, valueIdx: Int, strict: Bool) throws -> Bool {
        guard let holder = propertyHolder(of: tempRoot(at: objectIdx).asPtr!),
              let own = ownSlotValue(holder, atomId: atomId) else { return false }
        if let accessor = asAccessorCell(own) {
            try callSetter(accessor, atomId: atomId, receiverIdx: objectIdx, valueIdx: valueIdx, strict: strict)
        } else {
            try setProperty(.object(holder), atomId: atomId, value: tempRoot(at: valueIdx), strict: strict)
        }
        return true
    }

    /// The Swift object that a fast getter or setter gets as a raw pointer, or nil when the accessor is for a different
    /// class. Script code can give each object the prototype of a Swift class, and a fast accessor cannot check the type of
    /// its pointer. C code calls it only after this function accepted an object with the same shape, and one shape is for
    /// one Swift class.
    // @ref LLP 0005#receivers-of-fast-accessors -- without this check, script code reads the memory of another object
    func fastReceiver(_ receiver: JSValue, check: FastReceiverCheck?) -> UnsafeMutableRawPointer? {
        guard receiver.isObject, let ptr = receiver.asPtr, !ptr.isNull else { return nil }
        let cell = heap.rawPtr(ptr).load(as: ChHostObjectCell.self)
        guard UInt32(cell.header.kind) == CH_CELL_HOST_OBJECT, let object = hostObjects[Int(cell.hostId)],
              check?(object) ?? true else { return nil }
        return hostPtrBuf[Int(cell.hostId)]
    }

    /// An accessor with direct C functions for the property of a Swift class. `accepts` says whether a Swift object has this
    /// class. `getter` and `setter` are for property descriptors, proxies, and `this` values of a different class.
    @_spi(ChamoisInternal)
    public func defineFastAccessor(
        on proto: HeapPtr32, name: String, getter: @escaping NativeFunction, setter: NativeFunction?,
        fastGetter: @escaping ChFastGetterFn, fastSetter: ChFastSetterFn?, accepts: @escaping FastReceiverCheck
    ) throws {
        try withBoundary {
            try defineAccessorValue(
                on: .object(proto), name: name, getter: getter, setter: setter,
                fastGetter: fastGetter, fastSetter: fastSetter, fastReceiverCheck: accepts
            )
        }
    }

    /// Calls the setter of an accessor property for an assignment.
    func callSetter(_ accessor: ChAccessorCell, atomId: UInt32, receiverIdx: Int, valueIdx: Int, strict: Bool) throws {
        if accessorHasSetter(accessor) {
            try invokeAccessorSetter(accessor, receiver: tempRoot(at: receiverIdx), value: tempRoot(at: valueIdx))
        } else if strict {
            throw VMError.jsException("TypeError: Cannot set property \(atomName(atomId)) which has only a getter")
        }
    }

    /// `[[Set]]` of a buffer or of a typed array, for names that are not numbers.
    func setPropertyOfBuffer(objectIdx: Int, atomId: UInt32, valueIdx: Int, strict: Bool) throws {
        if try setOwnPropertyOfHolder(objectIdx: objectIdx, atomId: atomId, valueIdx: valueIdx, strict: strict) { return }
        if let proto = try getPrototypeOfThrowing(tempRoot(at: objectIdx)).asPtr, !proto.isNull,
           try setThroughPrototypes(from: proto, atomId: atomId, receiverIdx: objectIdx, valueIdx: valueIdx, strict: strict) { return }
        try addPropertyToHolder(objectIdx: objectIdx, atomId: atomId, valueIdx: valueIdx, strict: strict)
    }

    /// `[[Set]]` of a Swift object. The accessors of its class are on the prototype, and the property cache keeps them.
    func setPropertyOfHostObject(
        objectIdx: Int, atomId: UInt32, valueIdx: Int, ic: UnsafeMutablePointer<ChPic4>?, strict: Bool
    ) throws {
        if try setOwnPropertyOfHolder(objectIdx: objectIdx, atomId: atomId, valueIdx: valueIdx, strict: strict) { return }
        let host = heap.rawPtr(tempRoot(at: objectIdx).asPtr!).load(as: ChHostObjectCell.self)
        let proto = HeapPtr32(unchecked: host.proto)
        if let (accessor, isOldProto, _) = findProtoAccessor(proto: proto, atomId: atomId) {
            if accessor.fastSetterId != CH_NO_ACCESSOR_FN, let setter = fastSetterBuf[Int(accessor.fastSetterId)],
               let object = fastReceiver(tempRoot(at: objectIdx), check: fastSetterChecks[Int(accessor.fastSetterId)]) {
                if let ic, isOldProto {
                    markProtoChainInPIC(host.proto)
                    recordHostAccessorPIC(
                        ic: ic, shapeId: host.header.extra, kind: CH_PIC_FAST_ACCESSOR, function: accessor.fastSetterId, atomId: atomId
                    )
                }
                setter(object, tempRoot(at: valueIdx).raw)
                return
            }
            if let ic, isOldProto, accessorHasSetter(accessor), (accessor.header.aux & UInt16(CH_ACC_AUX_JS_SETTER)) == 0 {
                markProtoChainInPIC(host.proto)
                recordHostAccessorPIC(
                    ic: ic, shapeId: host.header.extra, kind: CH_PIC_PROTO_ACCESSOR, function: accessor.setterFnId, atomId: atomId
                )
            }
            try callSetter(accessor, atomId: atomId, receiverIdx: objectIdx, valueIdx: valueIdx, strict: strict)
            return
        }
        if !proto.isNull,
           try setThroughPrototypes(from: proto, atomId: atomId, receiverIdx: objectIdx, valueIdx: valueIdx, strict: strict) { return }
        try addPropertyToHolder(objectIdx: objectIdx, atomId: atomId, valueIdx: valueIdx, strict: strict)
    }

    private func addPropertyToHolder(objectIdx: Int, atomId: UInt32, valueIdx: Int, strict: Bool) throws {
        let flags = heap.rawPtr(tempRoot(at: objectIdx).asPtr!).load(as: ChCellHeader.self).flags
        guard (flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0 || isHiddenAtom(atomId) else {
            if strict {
                throw VMError.jsException("TypeError: Cannot add property \(atomName(atomId)), object is not extensible")
            }
            return
        }
        let holder = try ensurePropertyHolder(tempRoot(at: objectIdx))
        try defineOwnProperty(.object(holder), atomId: atomId, value: tempRoot(at: valueIdx), attrs: .defaultData)
    }

    /// The part of `[[Set]]` for the prototypes of an object that does not have the property itself. True when the
    /// assignment is complete: a setter or a proxy got the value, or a property is read-only. False when the object must
    /// get the property. `proto` is the first prototype.
    func setThroughPrototypes(from proto: HeapPtr32, atomId: UInt32, receiverIdx: Int, valueIdx: Int, strict: Bool) throws -> Bool {
        func rejectReadOnly() throws -> Bool {
            if strict { throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'") }
            return true
        }
        var current = proto
        var steps = 0
        while !current.isNull && steps < 64 {
            steps += 1
            let raw = heap.rawPtr(current)
            let header = raw.load(as: ChCellHeader.self)
            let kind = UInt32(header.kind)
            if kind == CH_CELL_OBJECT {
                if let own = ownSlotValue(current, atomId: atomId) {
                    if let accessor = asAccessorCell(own) {
                        try callSetter(accessor, atomId: atomId, receiverIdx: receiverIdx, valueIdx: valueIdx, strict: strict)
                        return true
                    }
                    return try !shapes.attrs(of: header.extra, atomId: atomId).contains(.writable) && rejectReadOnly()
                }
                if shapes.hasLazyProps(header.extra),
                   let lazy = pendingLazyPropertyInfo(objPtr: current, shapeId: header.extra, atomId: atomId) {
                    if lazy.attrs.contains(.writable) { return false }
                    // The members of a group have their attributes only after the first use.
                    if lazy.isGroup {
                        let root = pushTempRoot(.object(current))
                        defer { popTempRoots(to: root) }
                        if try resolveLazyPropertyIfPresent(tempRoot(at: root), atomId: atomId) {
                            return try setThroughPrototypes(
                                from: tempRoot(at: root).asPtr!, atomId: atomId, receiverIdx: receiverIdx, valueIdx: valueIdx, strict: strict
                            )
                        }
                    }
                    return try rejectReadOnly()
                }
                current = HeapPtr32(unchecked: raw.load(as: ChObjectCell.self).proto)
                continue
            }
            if kind == CH_CELL_PROXY {
                let ok = try proxySet(proxy: .object(current), atomId: atomId, value: tempRoot(at: valueIdx), receiver: tempRoot(at: receiverIdx))
                if !ok && strict {
                    throw VMError.jsException("TypeError: 'set' on proxy returned falsish for property '\(atomName(atomId))'")
                }
                return true
            }
            if kind == CH_CELL_JSI_HOST_OBJ { return false }
            if kind == CH_CELL_TYPED_ARRAY {
                let number = parseCanonicalNumericIndex(atomId)
                if number.isNumeric {
                    if isTypedArrayImmutable(.object(current)) {
                        if strict {
                            throw VMError.jsException("TypeError: Cannot assign to an element of a TypedArray backed by an immutable ArrayBuffer")
                        }
                        return true
                    }
                    guard let index = number.validIndex else { return true }
                    return index >= Int(ch_typed_array_live_len(statePtr.pointee.cageBase, current.raw))
                }
            }
            if let holder = propertyHolder(of: current), let accessor = lookupOwnAccessor(holder, atomId: atomId) {
                try callSetter(accessor, atomId: atomId, receiverIdx: receiverIdx, valueIdx: valueIdx, strict: strict)
                return true
            }
            let object: JSValue = kind == CH_CELL_CLOSURE ? .closure(current) : .object(current)
            if let attrs = getOwnPropertyAttrs(object, key: atomName(atomId)) {
                return try !attrs.contains(.writable) && rejectReadOnly()
            }
            current = try getPrototypeOfThrowing(object).asPtr ?? .null
        }
        return false
    }
}
