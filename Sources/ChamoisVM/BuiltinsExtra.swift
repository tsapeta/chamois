import CChamoisABI
import ChamoisCore
import Foundation

extension JSVM {
    func getArrayLikeRawLength(_ obj: JSValue) throws -> Double {
        if obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_ARRAY {
                return Double(hdr.extra)
            }
            if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY && (hdr.flags & UInt8(CH_FLAG_TA_HAS_PROPS)) == 0 {
                return Double(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
            }
        }
        if obj.isString && !isSymbolValue(obj), let ptr = obj.asPtr, !ptr.isNull {
            return Double(ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw))
        }
        let lenVal = try getPropertyThrowing(obj, atomId: internAtom("length"))
        let n = try toNumberThrowing(lenVal)
        if n.isNaN || n <= 0.0 { return 0.0 }
        if !n.isFinite || n >= 9007199254740991.0 { return 9007199254740991.0 }
        return trunc(n)
    }

    func getArrayLikeLength64Throwing(_ obj: JSValue) throws -> Int64 {
        Int64(try getArrayLikeRawLength(obj))
    }

    func getArrayLikeLengthThrowing(_ obj: JSValue) throws -> Int {
        let raw = try getArrayLikeRawLength(obj)
        if raw >= Double(1 << 20) { return 1 << 20 }
        return Int(raw)
    }

    /// Returns true if `obj` is a sparse `CH_CELL_ARRAY` with `storage == 0`.
    func isSparseArray(_ obj: JSValue) -> Bool {
        guard obj.isObject, let ptr = obj.asPtr, !ptr.isNull else { return false }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_ARRAY else { return false }
        return raw.load(as: ChArrayCell.self).storage == 0
    }

    @inline(__always)
    func ensurePropDescShapes() -> (data: UInt32, accessor: UInt32) {
        if dataPropDescShape != 0 {
            return (dataPropDescShape, accessorPropDescShape)
        }
        let atoms = descriptorFieldAtoms
        var ds = shapes.rootShapeId
        ds = shapes.transitionAdd(from: ds, atomId: atoms.value, inlineCap: ShapeTable.allInline, attrs: .defaultData).nextShape
        ds = shapes.transitionAdd(from: ds, atomId: atoms.writable, inlineCap: ShapeTable.allInline, attrs: .defaultData).nextShape
        ds = shapes.transitionAdd(from: ds, atomId: atoms.enumerable, inlineCap: ShapeTable.allInline, attrs: .defaultData).nextShape
        ds = shapes.transitionAdd(from: ds, atomId: atoms.configurable, inlineCap: ShapeTable.allInline, attrs: .defaultData).nextShape
        var acs = shapes.rootShapeId
        acs = shapes.transitionAdd(from: acs, atomId: atoms.get, inlineCap: ShapeTable.allInline, attrs: .defaultData).nextShape
        acs = shapes.transitionAdd(from: acs, atomId: atoms.set, inlineCap: ShapeTable.allInline, attrs: .defaultData).nextShape
        acs = shapes.transitionAdd(from: acs, atomId: atoms.enumerable, inlineCap: ShapeTable.allInline, attrs: .defaultData).nextShape
        acs = shapes.transitionAdd(from: acs, atomId: atoms.configurable, inlineCap: ShapeTable.allInline, attrs: .defaultData).nextShape
        dataPropDescShape = ds
        accessorPropDescShape = acs
        return (ds, acs)
    }

    func allocDataPropertyDescriptor(value: JSValue, attrs: PropAttrs) throws -> JSValue {
        let shape = ensurePropDescShapes().data
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: valIdx) }
        let total = MemoryLayout<ChObjectCell>.stride + 16
        syncFromC()
        let descPtr = try heap.alloc(bytes: total, roots: self)
        let descIdx = pushTempRoot(.object(descPtr))
        do {
            let isOld = !heap.isInNursery(descPtr.raw)
            let raw = heap.rawPtr(descPtr)
            let cell = raw.assumingMemoryBound(to: ChObjectCell.self)
            cell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_OBJECT),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 4,
                extra: shape
            )
            cell.pointee.overflow = 0
            cell.pointee.proto = objectProto.raw
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = CH_SV_UNDEFINED
            slots[1] = attrs.contains(.writable) ? CH_SV_TRUE : CH_SV_FALSE
            slots[2] = attrs.contains(.enumerable) ? CH_SV_TRUE : CH_SV_FALSE
            slots[3] = attrs.contains(.configurable) ? CH_SV_TRUE : CH_SV_FALSE
            if isOld && !objectProto.isNull {
                heap.writeBarrier(container: descPtr.raw, stored: .object(objectProto))
            }
        }
        let valSv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
        syncToC()
        let curPtr = tempRoot(at: descIdx).asPtr!
        let slots = heap.rawPtr(curPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        slots[0] = valSv.raw
        heap.writeBarrier(container: curPtr.raw, stored: valSv)
        return tempRoot(at: descIdx)
    }

    func allocAccessorPropertyDescriptor(get gVal: JSValue, set sVal: JSValue, attrs: PropAttrs) throws -> JSValue {
        let shape = ensurePropDescShapes().accessor
        let gIdx = pushTempRoot(gVal)
        let sIdx = pushTempRoot(sVal)
        defer { popTempRoots(to: gIdx) }
        let total = MemoryLayout<ChObjectCell>.stride + 16
        syncFromC()
        let descPtr = try heap.alloc(bytes: total, roots: self)
        let descIdx = pushTempRoot(.object(descPtr))
        do {
            let isOld = !heap.isInNursery(descPtr.raw)
            let raw = heap.rawPtr(descPtr)
            let cell = raw.assumingMemoryBound(to: ChObjectCell.self)
            cell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_OBJECT),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 4,
                extra: shape
            )
            cell.pointee.overflow = 0
            cell.pointee.proto = objectProto.raw
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = CH_SV_UNDEFINED
            slots[1] = CH_SV_UNDEFINED
            slots[2] = attrs.contains(.enumerable) ? CH_SV_TRUE : CH_SV_FALSE
            slots[3] = attrs.contains(.configurable) ? CH_SV_TRUE : CH_SV_FALSE
            if isOld && !objectProto.isNull {
                heap.writeBarrier(container: descPtr.raw, stored: .object(objectProto))
            }
        }
        let gSv = try heap.packSmallValue(tempRoot(at: gIdx), roots: self)
        do {
            let curPtr = tempRoot(at: descIdx).asPtr!
            let slots = heap.rawPtr(curPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = gSv.raw
            heap.writeBarrier(container: curPtr.raw, stored: gSv)
        }
        let sSv = try heap.packSmallValue(tempRoot(at: sIdx), roots: self)
        syncToC()
        let curPtr = tempRoot(at: descIdx).asPtr!
        let slots = heap.rawPtr(curPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        slots[1] = sSv.raw
        heap.writeBarrier(container: curPtr.raw, stored: sSv)
        return tempRoot(at: descIdx)
    }

    func makePropertyDescriptorObject(for obj: JSValue, key: String) throws -> JSValue {
        guard let info = try getOwnPropertyDescriptorInfo(obj, key: key) else {
            return .undefined
        }
        switch info {
        case .data(let val, let attrs):
            return try allocDataPropertyDescriptor(value: val, attrs: attrs)
        case .accessor(let gVal, let sVal, let attrs):
            return try allocAccessorPropertyDescriptor(get: gVal, set: sVal, attrs: attrs)
        }
    }

    @discardableResult
    /// The fields of a property descriptor object (ToPropertyDescriptor) read without side effects:
    /// `desc` is a plain object whose prototype is Object.prototype with its start shape, which has
    /// none of the six field names, and every field it has is an own data property. Returns nil for
    /// any other descriptor (proxies, accessors, other prototypes), which takes the spec-order path.
    /// Allocates nothing, so the values stay valid until the caller allocates.
    func descriptorFieldsFast(_ desc: JSValue) -> (enumerable: JSValue?, configurable: JSValue?, value: JSValue?, writable: JSValue?, get: JSValue?, set: JSValue?)? {
        guard desc.isObject, let ptr = desc.asPtr, !ptr.isNull, !objectProto.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let oc = raw.load(as: ChObjectCell.self)
        guard UInt32(oc.header.kind) == CH_CELL_OBJECT, oc.proto == objectProto.raw,
              heap.rawPtr(objectProto).load(as: ChCellHeader.self).extra == statePtr.pointee.pristineObjectProtoShape else { return nil }
        let atoms = descriptorFieldAtoms
        guard atoms.protoClean else { return nil }
        let shapeId = oc.header.extra
        let cacheIdx = Int(shapeId & 15)
        var layout = descShapeCache[cacheIdx]
        if layout.shapeId != shapeId {
            layout = DescShapeLayout(
                shapeId: shapeId,
                enumerableSlot: shapes.lookupSlot(shapeId: shapeId, atomId: atoms.enumerable) ?? .max,
                configurableSlot: shapes.lookupSlot(shapeId: shapeId, atomId: atoms.configurable) ?? .max,
                valueSlot: shapes.lookupSlot(shapeId: shapeId, atomId: atoms.value) ?? .max,
                writableSlot: shapes.lookupSlot(shapeId: shapeId, atomId: atoms.writable) ?? .max,
                getSlot: shapes.lookupSlot(shapeId: shapeId, atomId: atoms.get) ?? .max,
                setSlot: shapes.lookupSlot(shapeId: shapeId, atomId: atoms.set) ?? .max
            )
            descShapeCache[cacheIdx] = layout
        }
        var bail = false
        @inline(__always)
        func fieldAt(_ slot: UInt32) -> JSValue? {
            if slot == .max || bail { return nil }
            let sv: UInt32
            if slot < oc.header.aux {
                sv = raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
            } else {
                let ovfIdx = (Int(slot) - Int(oc.header.aux))
                guard oc.overflow != 0 else { bail = true; return nil }
                let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                guard ovfIdx < Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len) else { bail = true; return nil }
                sv = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)
            }
            let v = heap.unpackSmallValue(SmallValue(raw: sv))
            if asAccessorCell(v) != nil { bail = true; return nil }
            return v
        }
        let e = fieldAt(layout.enumerableSlot)
        let c = fieldAt(layout.configurableSlot)
        let v = fieldAt(layout.valueSlot)
        let w = fieldAt(layout.writableSlot)
        let g = fieldAt(layout.getSlot)
        let st = fieldAt(layout.setSlot)
        return bail ? nil : (e, c, v, w, g, st)
    }

    /// The atoms of the descriptor field names, and whether Object.prototype's start shape has none
    /// of them.
    var descriptorFieldAtoms: DescriptorFieldAtoms {
        if let cached = descriptorFieldAtomsCache { return cached }
        var a = DescriptorFieldAtoms(
            enumerable: internAtom("enumerable"), configurable: internAtom("configurable"), value: internAtom("value"),
            writable: internAtom("writable"), get: internAtom("get"), set: internAtom("set"), protoClean: false
        )
        let protoShape = statePtr.pointee.pristineObjectProtoShape
        a.protoClean = !objectProto.isNull && protoShape != 0 &&
            [a.enumerable, a.configurable, a.value, a.writable, a.get, a.set].allSatisfy { shapes.lookupSlot(shapeId: protoShape, atomId: $0) == nil }
        descriptorFieldAtomsCache = a
        return a
    }

    func definePropertyWithDescriptor(target: JSValue, key keyStr: String, desc: JSValue, throwOnReject: Bool = true) throws -> Bool {
        guard desc.isObject || desc.isClosure else {
            throw VMError.jsException("TypeError: Property description must be an object")
        }
        let mark = pushTempRoot(target)
        let descIdx = pushTempRoot(desc)
        defer { popTempRoots(to: mark) }

        if isProxyValue(tempRoot(at: mark)) {
            return try proxyDefineProperty(
                proxy: tempRoot(at: mark),
                key: keyStr,
                desc: tempRoot(at: descIdx),
                throwOnReject: throwOnReject
            )
        }

        // ECMA-262 6.2.5.5 ToPropertyDescriptor: read fields in spec order
        let hasEnum: Bool, reqEnum: Bool?, hasConfig: Bool, reqConfig: Bool?
        let hasValue: Bool, valIdx: Int?, hasWritable: Bool, reqWritable: Bool?
        let hasGet: Bool, getIdx: Int?, hasSet: Bool, setIdx: Int?
        if let f = descriptorFieldsFast(tempRoot(at: descIdx)) {
            // Own data fields only, so reading them has no side effects (see descriptorFieldsFast).
            hasEnum = f.enumerable != nil
            reqEnum = f.enumerable.map { isTruthy($0) }
            hasConfig = f.configurable != nil
            reqConfig = f.configurable.map { isTruthy($0) }
            hasWritable = f.writable != nil
            reqWritable = f.writable.map { isTruthy($0) }
            hasValue = f.value != nil
            valIdx = f.value.map { pushTempRoot($0) }
            hasGet = f.get != nil
            getIdx = f.get.map { pushTempRoot($0) }
            hasSet = f.set != nil
            setIdx = f.set.map { pushTempRoot($0) }
            if let getIdx, !tempRoot(at: getIdx).isUndefined && !isCallable(tempRoot(at: getIdx)) {
                throw VMError.jsException("TypeError: Getter must be a function")
            }
            if let setIdx, !tempRoot(at: setIdx).isUndefined && !isCallable(tempRoot(at: setIdx)) {
                throw VMError.jsException("TypeError: Setter must be a function")
            }
        } else {
            hasEnum = try hasPropertyInThrowing(tempRoot(at: descIdx), key: "enumerable")
            reqEnum = hasEnum ? isTruthy(try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("enumerable"))) : nil
            hasConfig = try hasPropertyInThrowing(tempRoot(at: descIdx), key: "configurable")
            reqConfig = hasConfig ? isTruthy(try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("configurable"))) : nil
            hasValue = try hasPropertyInThrowing(tempRoot(at: descIdx), key: "value")
            valIdx = hasValue ? pushTempRoot(try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("value"))) : nil
            hasWritable = try hasPropertyInThrowing(tempRoot(at: descIdx), key: "writable")
            reqWritable = hasWritable ? isTruthy(try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("writable"))) : nil
            hasGet = try hasPropertyInThrowing(tempRoot(at: descIdx), key: "get")
            if hasGet {
                let g = try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("get"))
                let idx = pushTempRoot(g)
                let gNow = tempRoot(at: idx)
                if !gNow.isUndefined && !isCallable(gNow) {
                    throw VMError.jsException("TypeError: Getter must be a function")
                }
                getIdx = idx
            } else {
                getIdx = nil
            }
            hasSet = try hasPropertyInThrowing(tempRoot(at: descIdx), key: "set")
            if hasSet {
                let s = try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("set"))
                let idx = pushTempRoot(s)
                let sNow = tempRoot(at: idx)
                if !sNow.isUndefined && !isCallable(sNow) {
                    throw VMError.jsException("TypeError: Setter must be a function")
                }
                setIdx = idx
            } else {
                setIdx = nil
            }
        }

        if (hasGet || hasSet) && (hasValue || hasWritable) {
            throw VMError.jsException("TypeError: Invalid property descriptor. Cannot both specify accessors and a value or writable attribute")
        }

        func reject(_ msg: String = "TypeError: Cannot redefine property: \(keyStr)") throws -> Bool {
            if throwOnReject { throw VMError.jsException(msg) }
            return false
        }

        // ECMA-262 10.4.5.3 TypedArray.[[DefineOwnProperty]] exotic trap for canonical numeric indices
        if let tPtr0 = tempRoot(at: mark).asPtr, !tPtr0.isNull,
           tempRoot(at: mark).isObject,
           UInt32(heap.rawPtr(tPtr0).load(as: ChCellHeader.self).kind) == CH_CELL_TYPED_ARRAY {
            let numCheck = parseCanonicalNumericIndex(keyStr)
            if numCheck.isNumeric {
                func rejectTA() throws -> Bool {
                    try reject("TypeError: Cannot define property \(keyStr) on TypedArray")
                }
                guard let idx = numCheck.validIndex else { return try rejectTA() }
                let curTA = tempRoot(at: mark)
                let curPtr = curTA.asPtr!
                let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, curPtr.raw))
                guard idx < liveLen else { return try rejectTA() }
                if isTypedArrayImmutable(curTA) {
                    // Immutable TypedArray elements have { value: curElem, writable: false, enumerable: true, configurable: false }
                    if hasGet || hasSet || reqConfig == true || reqEnum == false || reqWritable == true {
                        return try rejectTA()
                    }
                    if let valIdx {
                        if let existing = try getOwnPropertyDescriptorInfo(curTA, key: keyStr),
                           case .data(let curElem, _) = existing {
                            if !sameValue(curElem, tempRoot(at: valIdx)) {
                                return try rejectTA()
                            }
                        } else {
                            return try rejectTA()
                        }
                    }
                    return true
                }
                if reqConfig == false || reqEnum == false || hasGet || hasSet || reqWritable == false {
                    return try rejectTA()
                }
                if let valIdx {
                    let hdrNow = heap.rawPtr(curPtr).load(as: ChCellHeader.self)
                    if hdrNow.aux == UInt16(CH_TA_BIGINT64) || hdrNow.aux == UInt16(CH_TA_BIGUINT64) {
                        let bi = try toBigIntThrowing(tempRoot(at: valIdx))
                        try writeBigIntTypedArrayElement(tempRoot(at: mark), index: idx, value: bi)
                    } else {
                        let num = try toNumberThrowing(tempRoot(at: valIdx))
                        syncToC()
                        _ = ch_set_elem_fast(statePtr, tempRoot(at: mark).raw, JSValue.number(Double(idx)).raw, JSValue.number(num).raw)
                    }
                }
                return true
            }
        }

        // ECMA-262 10.4.2.1 Array.[[DefineOwnProperty]] exotic trap
        if let tPtr0 = tempRoot(at: mark).asPtr, !tPtr0.isNull,
           tempRoot(at: mark).isObject,
           UInt32(heap.rawPtr(tPtr0).load(as: ChCellHeader.self).kind) == CH_CELL_ARRAY {
            if keyStr == "length" {
                if hasGet || hasSet {
                    return try reject("TypeError: Cannot redefine property: length")
                }
                return try arraySetLength(
                    tempRoot(at: mark),
                    newLenVal: valIdx.map { tempRoot(at: $0) },
                    reqWritable: reqWritable,
                    reqEnum: reqEnum,
                    reqConfig: reqConfig,
                    throwOnReject: throwOnReject
                )
            }
            if let idxU64 = UInt64(keyStr), idxU64 < UInt64(UInt32.max), String(idxU64) == keyStr {
                let idx = UInt32(idxU64)
                let curLen = heap.rawPtr(tPtr0).load(as: ChCellHeader.self).extra
                if idx >= curLen && !isArrayLengthWritable(tPtr0) {
                    return try reject("TypeError: Cannot define property \(keyStr), array length is non-writable")
                }
            }
        }

        // ECMA-262 10.1.6.3 ValidateAndApplyPropertyDescriptor
        let existingDesc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: keyStr)
        let curTarget = tempRoot(at: mark)

        guard let existingDesc else {
            if !isObjectExtensible(curTarget) {
                return try reject("TypeError: Cannot define property \(keyStr), object is not extensible")
            }
            var a: PropAttrs = []
            if reqEnum == true { a.insert(.enumerable) }
            if reqConfig == true { a.insert(.configurable) }
            if hasGet || hasSet {
                try defineJSAccessor(
                    on: curTarget,
                    name: keyStr,
                    getter: hasGet ? tempRoot(at: getIdx!) : .undefined,
                    setter: hasSet ? tempRoot(at: setIdx!) : .undefined,
                    mergeExisting: false,
                    attrs: a
                )
            } else {
                if reqWritable == true { a.insert(.writable) }
                let writeVal = valIdx.map { tempRoot(at: $0) } ?? .undefined
                try defineOwnProperty(curTarget, atomId: internAtom(keyStr), value: writeVal, attrs: a)
            }
            return true
        }

        switch existingDesc {
        case .accessor(let curGet, let curSet, let curAttrs):
            let curGetIdx = pushTempRoot(curGet)
            let curSetIdx = pushTempRoot(curSet)
            if !curAttrs.contains(.configurable) {
                if reqConfig == true { return try reject() }
                if let reqEnum, reqEnum != curAttrs.contains(.enumerable) { return try reject() }
                if hasValue || hasWritable { return try reject() }
                if let gIdx = getIdx, !sameValue(tempRoot(at: curGetIdx), tempRoot(at: gIdx)) {
                    return try reject()
                }
                if let sIdx = setIdx, !sameValue(tempRoot(at: curSetIdx), tempRoot(at: sIdx)) {
                    return try reject()
                }
                return true
            }
            if hasValue || hasWritable {
                // Convert configurable accessor -> data property
                var a: PropAttrs = []
                if reqWritable == true { a.insert(.writable) }
                if (reqEnum ?? curAttrs.contains(.enumerable)) { a.insert(.enumerable) }
                if (reqConfig ?? curAttrs.contains(.configurable)) { a.insert(.configurable) }
                let writeVal = valIdx.map { tempRoot(at: $0) } ?? .undefined
                try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(keyStr), value: writeVal, attrs: a)
                return true
            }
            // Update configurable accessor (or generic descriptor on accessor -> keep accessor!)
            var a = curAttrs
            if let reqEnum { if reqEnum { a.insert(.enumerable) } else { a.remove(.enumerable) } }
            if let reqConfig { if reqConfig { a.insert(.configurable) } else { a.remove(.configurable) } }
            try defineJSAccessor(
                on: tempRoot(at: mark),
                name: keyStr,
                getter: getIdx.map { tempRoot(at: $0) },
                setter: setIdx.map { tempRoot(at: $0) },
                mergeExisting: true,
                attrs: a
            )
            return true

        case .data(let curVal, let curAttrs):
            let curValIdx = pushTempRoot(curVal)
            let mappedCellVal: JSValue? = {
                let t = tempRoot(at: mark)
                guard t.isObject, let p = t.asPtr, !p.isNull else { return nil }
                return mappedArgCellValue(objPtr: p, key: keyStr)
            }()
            let mappedCellIdx = mappedCellVal.map { pushTempRoot($0) }
            if !curAttrs.contains(.configurable) {
                if reqConfig == true { return try reject() }
                if let reqEnum, reqEnum != curAttrs.contains(.enumerable) { return try reject() }
                if hasGet || hasSet { return try reject() }
                if !curAttrs.contains(.writable) {
                    if reqWritable == true { return try reject() }
                    if let vIdx = valIdx, !sameValue(tempRoot(at: curValIdx), tempRoot(at: vIdx)) {
                        return try reject()
                    }
                    return true
                }
                var a = curAttrs
                if reqWritable == false { a.remove(.writable) }
                if let cellIdx = mappedCellIdx {
                    if let vIdx = valIdx {
                        try writeUpvalCellValue(tempRoot(at: cellIdx), value: tempRoot(at: vIdx))
                    }
                    let liveVal = readUpvalCellValue(tempRoot(at: cellIdx))
                    try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(keyStr), value: liveVal, attrs: a)
                    if reqWritable == false, let p = tempRoot(at: mark).asPtr {
                        unmapArgumentIndex(objPtr: p, key: keyStr)
                    }
                } else {
                    let writeVal = valIdx.map { tempRoot(at: $0) }
                    try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(keyStr), value: writeVal, attrs: a)
                }
                return true
            }
            if hasGet || hasSet {
                // Convert configurable data -> accessor property (ES 10.4.4.3 unmaps mapped arguments)
                if mappedCellIdx != nil, let p = tempRoot(at: mark).asPtr {
                    unmapArgumentIndex(objPtr: p, key: keyStr)
                }
                var a: PropAttrs = []
                if (reqEnum ?? curAttrs.contains(.enumerable)) { a.insert(.enumerable) }
                if (reqConfig ?? curAttrs.contains(.configurable)) { a.insert(.configurable) }
                try defineJSAccessor(
                    on: tempRoot(at: mark),
                    name: keyStr,
                    getter: getIdx.map { tempRoot(at: $0) } ?? .undefined,
                    setter: setIdx.map { tempRoot(at: $0) } ?? .undefined,
                    mergeExisting: false,
                    attrs: a
                )
                return true
            }
            var a = curAttrs
            if let reqWritable { if reqWritable { a.insert(.writable) } else { a.remove(.writable) } }
            if let reqEnum { if reqEnum { a.insert(.enumerable) } else { a.remove(.enumerable) } }
            if let reqConfig { if reqConfig { a.insert(.configurable) } else { a.remove(.configurable) } }
            if let cellIdx = mappedCellIdx {
                if let vIdx = valIdx {
                    try writeUpvalCellValue(tempRoot(at: cellIdx), value: tempRoot(at: vIdx))
                }
                let liveVal = readUpvalCellValue(tempRoot(at: cellIdx))
                try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(keyStr), value: liveVal, attrs: a)
                if reqWritable == false, let p = tempRoot(at: mark).asPtr {
                    unmapArgumentIndex(objPtr: p, key: keyStr)
                }
            } else {
                let writeVal = valIdx.map { tempRoot(at: $0) }
                try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(keyStr), value: writeVal, attrs: a)
            }
            return true
        }
    }

    func createDataPropertyOrThrow(_ target: JSValue, key: String, value: JSValue) throws {
        let mark = pushTempRoot(target)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        let desc = try allocDataPropertyDescriptor(value: tempRoot(at: valIdx), attrs: .defaultData)
        let descIdx = pushTempRoot(desc)
        _ = try definePropertyWithDescriptor(target: tempRoot(at: mark), key: key, desc: tempRoot(at: descIdx), throwOnReject: true)
    }

    func definePropertiesOnObject(_ target: JSValue, properties: JSValue) throws {
        guard !properties.isUndefined && !properties.isNull else {
            throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
        }
        let mark = pushTempRoot(target)
        let propsIdx = pushTempRoot(properties)
        defer { popTempRoots(to: mark) }

        var allKeys: [String] = []
        if isProxyValue(tempRoot(at: propsIdx)) {
            let ownKeysArr = try proxyOwnKeys(proxy: tempRoot(at: propsIdx))
            let okIdx = pushTempRoot(ownKeysArr)
            let klen = getArrayLikeLength(ownKeysArr)
            for i in 0..<klen {
                let kVal = getIndexedElement(tempRoot(at: okIdx), index: i)
                let ks = try toPropertyKey(kVal)
                if let info = try getOwnPropertyDescriptorInfo(tempRoot(at: propsIdx), key: ks) {
                    let isEnum: Bool
                    switch info {
                    case .data(_, let a), .accessor(_, _, let a): isEnum = a.contains(.enumerable)
                    }
                    if isEnum { allKeys.append(ks) }
                }
            }
            popTempRoots(to: okIdx)
        } else {
            let keysArr = try ownPropertyNamesArray(tempRoot(at: propsIdx), onlyEnumerable: true)
            let keysIdx = pushTempRoot(keysArr)
            let symArr = try ownPropertySymbolsArray(tempRoot(at: propsIdx))
            let symsIdx = pushTempRoot(symArr)

            let klen = getArrayLikeLength(tempRoot(at: keysIdx))
            for i in 0..<klen {
                if let ks = readString(getIndexedElement(tempRoot(at: keysIdx), index: i)) {
                    allKeys.append(ks)
                }
            }
            let slen = getArrayLikeLength(tempRoot(at: symsIdx))
            for i in 0..<slen {
                let sym = getIndexedElement(tempRoot(at: symsIdx), index: i)
                let ks = try toPropertyKey(sym)
                if let attrs = getOwnPropertyAttrs(tempRoot(at: propsIdx), key: ks),
                   attrs.contains(.enumerable) {
                    allKeys.append(ks)
                }
            }
        }

        // ES spec: validate all descriptors first before mutating target
        var descRoots: [(key: String, idx: Int)] = []
        descRoots.reserveCapacity(allKeys.count)
        for k in allKeys {
            let dVal = try getPropertyThrowing(tempRoot(at: propsIdx), atomId: internAtom(k))
            guard dVal.isObject || dVal.isClosure else {
                throw VMError.jsException("TypeError: Property description must be an object")
            }
            descRoots.append((k, pushTempRoot(dVal)))
        }
        for (k, dIdx) in descRoots {
            _ = try definePropertyWithDescriptor(target: tempRoot(at: mark), key: k, desc: tempRoot(at: dIdx))
        }
    }

    /// Collect items from an iterable (Symbol.iterator) or array-like object into a fresh JS Array.
    func collectIterableToArray(_ src: JSValue) throws -> JSValue {
        if src.isNull || src.isUndefined {
            throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
        }
        let mark = pushTempRoot(src)
        defer { popTempRoots(to: mark) }

        if src.isString && !isSymbolValue(src) {
            let s = readString(src) ?? ""
            let scalars = Array(s.unicodeScalars)
            let out = try allocArray(capacity: scalars.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = pushTempRoot(out)
            for sc in scalars {
                let ch = try allocString(String(sc))
                try arrayPush(arrayVal: tempRoot(at: outIdx), element: ch)
            }
            return tempRoot(at: outIdx)
        }

        // Fast path for native ES6 Set with unmodified [Symbol.iterator] (used by Array.from(set))
        if let sid = collectionIdOf(tempRoot(at: mark)), let sb = setBacking(sid) {
            let iterFn = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom(JSVM.symIterator))
            let defaultIter = getProperty(.object(setProto), atomId: internAtom(JSVM.symIterator))
            if iterFn.isUndefined || iterFn == defaultIter {
                let count = sb.liveCount
                let out = try allocArray(capacity: count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let outIdx = pushTempRoot(out)
                if count > 0, let curSb = setBacking(sid) {
                    // Bulk-pack live entries directly into the pre-allocated ChSmallValueArrayCell
                    syncFromC()
                    var writeIdx = 0
                    for i in 0..<curSb.entries.count {
                        // Reload backing in case GC relocated entries
                        guard let liveSb = setBacking(sid), i < liveSb.entries.count else { break }
                        let e = liveSb.entries[i]
                        if !e.alive { continue }
                        let sv = try heap.packSmallValue(e.value, roots: self)
                        let arrPtr = tempRoot(at: outIdx).asPtr!
                        let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                        let stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
                        let slots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                        slots[writeIdx] = sv.raw
                        heap.writeBarrier(container: stPtr.raw, stored: sv)
                        writeIdx += 1
                    }
                    let arrPtr = tempRoot(at: outIdx).asPtr!
                    let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                    let stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
                    heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self).pointee.len = UInt32(writeIdx)
                    arrCell.pointee.header.extra = UInt32(writeIdx)
                    syncToC()
                }
                return tempRoot(at: outIdx)
            }
        }

        if isArrayValue(src) {
            // Check if custom [Symbol.iterator] was overridden
            let iterFn = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom(JSVM.symIterator))
            if usesIntrinsicArrayIteration(iterFn) {
                let len = getArrayLikeLength(tempRoot(at: mark))
                let out = try allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let outIdx = pushTempRoot(out)
                for i in 0..<len {
                    let el = getIndexedElement(tempRoot(at: mark), index: i)
                    try arrayPush(arrayVal: tempRoot(at: outIdx), element: el)
                }
                return tempRoot(at: outIdx)
            }
        }

        let iterMethod = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom(JSVM.symIterator))
        if !iterMethod.isUndefined && !iterMethod.isNull {
            guard iterMethod.isClosure || isNativeFunction(iterMethod) else {
                throw VMError.jsException("TypeError: Result of the Symbol.iterator method is not callable")
            }
            let iter = try call(iterMethod, thisVal: tempRoot(at: mark), args: [])
            guard iter.isObject || iter.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            let iterIdx = pushTempRoot(iter)
            let nextFn = try getPropertyThrowing(tempRoot(at: iterIdx), atomId: internAtom("next"))
            let nextIdx = pushTempRoot(nextFn)
            let out = try allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = pushTempRoot(out)
            var count = 0
            while count < (1 << 20) {
                let step = try call(tempRoot(at: nextIdx), thisVal: tempRoot(at: iterIdx), args: [])
                guard step.isObject || step.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let stepIdx = pushTempRoot(step)
                let done = try getPropertyThrowing(tempRoot(at: stepIdx), atomId: internAtom("done"))
                if isTruthy(done) {
                    popTempRoots(to: stepIdx)
                    break
                }
                let val = try getPropertyThrowing(tempRoot(at: stepIdx), atomId: internAtom("value"))
                try arrayPush(arrayVal: tempRoot(at: outIdx), element: val)
                popTempRoots(to: stepIdx)
                count += 1
            }
            return tempRoot(at: outIdx)
        }

        let len = try getArrayLikeLengthThrowing(tempRoot(at: mark))
        let out = try allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let outIdx = pushTempRoot(out)
        for i in 0..<len {
            let el = getIndexedElement(tempRoot(at: mark), index: i)
            try arrayPush(arrayVal: tempRoot(at: outIdx), element: el)
        }
        return tempRoot(at: outIdx)
    }

    func installExtraBuiltins() throws {
        try installExtraObjectBuiltins()
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [("Reflect", .builtinMethod)],
            keyPrefix: "chamois.lazy.reflect"
        ) { vm, _ in
            try vm.installReflectBuiltin()
        }
        try installExtraArrayBuiltins()
        try installExtraStringBuiltins()
        try installExtraNumberBuiltins()
        try installDateBuiltin()
    }

    // MARK: - Extended Object Methods

    private func installExtraObjectBuiltins() throws {
        let objCtor = getGlobal("Object")

        try defineBuiltin(objCtor, name: "defineProperties", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            let props = args.count > 1 ? args[1] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Object.defineProperties called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            try vm.definePropertiesOnObject(target, properties: props)
            return vm.tempRoot(at: mark)
        }, name: "defineProperties", length: 2), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "getOwnPropertyDescriptors", value: try registerNativeFunction({ vm, _, args in
            guard let obj = args.first, !obj.isUndefined && !obj.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(obj)
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            defer { vm.popTempRoots(to: mark) }
            if vm.isProxyValue(vm.tempRoot(at: mark)) {
                let allKeys = try vm.proxyOwnKeys(proxy: vm.tempRoot(at: mark))
                let akIdx = vm.pushTempRoot(allKeys)
                let alen = vm.getArrayLikeLength(allKeys)
                for i in 0..<alen {
                    let kVal = vm.getIndexedElement(vm.tempRoot(at: akIdx), index: i)
                    let k = try vm.toPropertyKey(kVal)
                    let desc = try vm.makePropertyDescriptorObject(for: vm.tempRoot(at: mark), key: k)
                    if !desc.isUndefined {
                        try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom(k), value: desc, attrs: .defaultData)
                    }
                }
                return vm.tempRoot(at: outIdx)
            }
            let names = try vm.ownPropertyNamesArray(vm.tempRoot(at: mark), onlyEnumerable: false)
            let namesIdx = vm.pushTempRoot(names)
            let nlen = vm.getArrayLikeLength(names)
            for i in 0..<nlen {
                if let k = vm.readString(vm.getIndexedElement(vm.tempRoot(at: namesIdx), index: i)) {
                    let desc = try vm.makePropertyDescriptorObject(for: vm.tempRoot(at: mark), key: k)
                    if !desc.isUndefined {
                        try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom(k), value: desc, attrs: .defaultData)
                    }
                }
            }
            let syms = try vm.ownPropertySymbolsArray(vm.tempRoot(at: mark))
            let symsIdx = vm.pushTempRoot(syms)
            let slen = vm.getArrayLikeLength(syms)
            for i in 0..<slen {
                let sym = vm.getIndexedElement(vm.tempRoot(at: symsIdx), index: i)
                let k = try vm.toPropertyKey(sym)
                let desc = try vm.makePropertyDescriptorObject(for: vm.tempRoot(at: mark), key: k)
                if !desc.isUndefined {
                    try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom(k), value: desc, attrs: .defaultData)
                }
            }
            return vm.tempRoot(at: outIdx)
        }, name: "getOwnPropertyDescriptors", length: 1), attrs: .builtinMethod)

        let fromEntriesFn = try registerNativeFunction({ vm, _, args in
            guard let iterable = args.first, !iterable.isUndefined && !iterable.isNull else {
                throw VMError.jsException("TypeError: Object.fromEntries requires an iterable")
            }
            let mark = vm.pushTempRoot(iterable)
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            defer { vm.popTempRoots(to: mark) }

            let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(JSVM.symIterator))
            guard vm.isCallable(iterMethod) else {
                throw VMError.jsException("TypeError: Object.fromEntries argument is not iterable")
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
            let doneAtom = vm.internAtom("done")
            let valAtom = vm.internAtom("value")
            let zeroAtom = vm.internAtom("0")
            let oneAtom = vm.internAtom("1")
            let returnAtom = vm.internAtom("return")

            func closeOnThrow() {
                let hadExc = vm.hasPendingJSException
                let savedExcIdx = hadExc ? vm.pushTempRoot(JSValue(raw: vm.statePtr.pointee.exception)) : -1
                if let retFn = try? vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: returnAtom),
                   !retFn.isUndefined && !retFn.isNull && vm.isCallable(retFn) {
                    _ = try? vm.call(retFn, thisVal: vm.tempRoot(at: itIdx), args: [])
                }
                if hadExc {
                    vm.statePtr.pointee.exception = vm.tempRoot(at: savedExcIdx).raw
                    vm.hasPendingJSException = true
                }
            }

            while true {
                let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                guard step.isObject || step.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let sIdx = vm.pushTempRoot(step)
                let doneVal = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: doneAtom)
                if vm.isTruthy(doneVal) {
                    vm.popTempRoots(to: sIdx)
                    break
                }
                let entry = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: valAtom)
                let eIdx = vm.pushTempRoot(entry)
                do {
                    guard entry.isObject || entry.isClosure else {
                        throw VMError.jsException("TypeError: Iterator value is not an entry object")
                    }
                    let kVal = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: zeroAtom)
                    let kIdx = vm.pushTempRoot(kVal)
                    let vVal = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: oneAtom)
                    let vIdx = vm.pushTempRoot(vVal)
                    let keyStr = try vm.toPropertyKey(vm.tempRoot(at: kIdx))
                    let atomId = vm.internAtom(keyStr)
                    let oldShape = vm.heap.rawPtr(vm.tempRoot(at: outIdx).asPtr!).load(as: ChCellHeader.self).extra
                    try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: atomId, value: vm.tempRoot(at: vIdx), attrs: .defaultData)
                    let kNow = vm.tempRoot(at: kIdx)
                    if kNow.isString && !vm.isSymbolValue(kNow) && keyStr != "__proto__" {
                        let newShape = vm.heap.rawPtr(vm.tempRoot(at: outIdx).asPtr!).load(as: ChCellHeader.self).extra
                        vm.recordByValSet(
                            oldShape: oldShape,
                            newShape: newShape,
                            obj: vm.tempRoot(at: outIdx),
                            key: kNow,
                            atomId: atomId
                        )
                    }
                } catch {
                    closeOnThrow()
                    throw error
                }
                vm.popTempRoots(to: sIdx)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "fromEntries", length: 1)
        try defineBuiltin(objCtor, name: "fromEntries", value: fromEntriesFn, attrs: .builtinMethod)
        setNativeFastKind(fromEntriesFn, CH_NATIVE_FAST_OBJECT_FROM_ENTRIES)

        try defineBuiltin(objCtor, name: "hasOwn", value: try registerNativeFunction({ vm, _, args in
            guard let obj = args.first, !obj.isUndefined && !obj.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let key = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            let cur = vm.tempRoot(at: mark)
            if vm.isProxyValue(cur) {
                return .bool(try vm.getOwnPropertyDescriptorInfo(cur, key: key) != nil)
            }
            return .bool(vm.hasOwnProperty(cur, key: key))
        }, name: "hasOwn", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("hasOwn")), CH_NATIVE_FAST_OBJECT_HAS_OWN)

        try defineBuiltin(objCtor, name: "groupBy", value: try registerNativeFunction({ vm, _, args in
            guard args.count >= 2, !args[0].isUndefined && !args[0].isNull else {
                throw VMError.jsException("TypeError: Object.groupBy requires an iterable and a callback")
            }
            let cb = args[1]
            guard vm.isCallable(cb) else {
                throw VMError.jsException("TypeError: Object.groupBy callback is not a function")
            }
            let mark = vm.pushTempRoot(args[0])
            let cbIdx = vm.pushTempRoot(cb)
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            defer { vm.popTempRoots(to: mark) }
            let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(JSVM.symIterator))
            guard vm.isCallable(iterMethod) else {
                throw VMError.jsException("TypeError: Object.groupBy argument is not iterable")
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
            let doneAtom = vm.internAtom("done")
            let valAtom = vm.internAtom("value")
            let returnAtom = vm.internAtom("return")
            var k = 0
            while true {
                let step = try vm.call(vm.tempRoot(at: nextIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                guard step.isObject || step.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let sIdx = vm.pushTempRoot(step)
                let doneVal = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: doneAtom)
                if vm.isTruthy(doneVal) {
                    vm.popTempRoots(to: sIdx)
                    break
                }
                let item = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: valAtom)
                let itemIdx = vm.pushTempRoot(item)
                do {
                    let kVal = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: itemIdx), .number(Double(k))])
                    let keyStr = try vm.toPropertyKey(kVal)
                    let atom = vm.internAtom(keyStr)
                    let curOut = vm.tempRoot(at: outIdx)
                    if vm.hasOwnProperty(curOut, key: keyStr) {
                        let bucket = vm.getProperty(curOut, atomId: atom)
                        try vm.arrayPush(arrayVal: bucket, element: vm.tempRoot(at: itemIdx))
                    } else {
                        let bucket = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let bIdx = vm.pushTempRoot(bucket)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: bIdx), element: vm.tempRoot(at: itemIdx))
                        try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: atom, value: vm.tempRoot(at: bIdx), attrs: .defaultData)
                    }
                } catch {
                    let hadExc = vm.hasPendingJSException
                    let savedExcIdx = hadExc ? vm.pushTempRoot(JSValue(raw: vm.statePtr.pointee.exception)) : -1
                    if let retFn = try? vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: returnAtom),
                       !retFn.isUndefined && !retFn.isNull && vm.isCallable(retFn) {
                        _ = try? vm.call(retFn, thisVal: vm.tempRoot(at: itIdx), args: [])
                    }
                    if hadExc {
                        vm.statePtr.pointee.exception = vm.tempRoot(at: savedExcIdx).raw
                        vm.hasPendingJSException = true
                    }
                    throw error
                }
                vm.popTempRoots(to: sIdx)
                k += 1
            }
            return vm.tempRoot(at: outIdx)
        }, name: "groupBy", length: 2), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "preventExtensions", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            if arg.isObject || arg.isClosure {
                let mark = vm.pushTempRoot(arg)
                defer { vm.popTempRoots(to: mark) }
                if !(try vm.preventObjectExtensionsThrowing(arg)) {
                    throw VMError.jsException("TypeError: Cannot prevent extensions")
                }
                return vm.tempRoot(at: mark)
            }
            return arg
        }, name: "preventExtensions", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "isExtensible", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            return .bool(try vm.isObjectExtensibleThrowing(arg))
        }, name: "isExtensible", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "seal", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            if arg.isObject || arg.isClosure {
                let mark = vm.pushTempRoot(arg)
                defer { vm.popTempRoots(to: mark) }
                try vm.sealObject(arg)
                return vm.tempRoot(at: mark)
            }
            return arg
        }, name: "seal", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "isSealed", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            return .bool(try vm.isObjectSealedThrowing(arg))
        }, name: "isSealed", length: 1), attrs: .builtinMethod)

        let freezeFn = try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            if arg.isObject || arg.isClosure {
                let mark = vm.pushTempRoot(arg)
                defer { vm.popTempRoots(to: mark) }
                try vm.freezeObject(arg)
                return vm.tempRoot(at: mark)
            }
            return arg
        }, name: "freeze", length: 1)
        try defineBuiltin(objCtor, name: "freeze", value: freezeFn, attrs: .builtinMethod)
        setNativeFastKind(freezeFn, CH_NATIVE_FAST_OBJECT_FREEZE)

        let isFrozenFn = try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            return .bool(try vm.isObjectFrozenThrowing(arg))
        }, name: "isFrozen", length: 1)
        try defineBuiltin(objCtor, name: "isFrozen", value: isFrozenFn, attrs: .builtinMethod)
        setNativeFastKind(isFrozenFn, CH_NATIVE_FAST_OBJECT_IS_FROZEN)
    }

    // MARK: - Reflect Namespace (Full ES6)

    private func installReflectBuiltin() throws {
        let reflectPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let reflectObj = JSValue.object(reflectPtr)
        try defineBuiltin(reflectObj, name: JSVM.symToStringTag, value: try allocString("Reflect", oldGen: true), attrs: .builtinMeta)

        try defineBuiltin(reflectObj, name: "apply", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            let thisArg = args.count > 1 ? args[1] : .undefined
            let argList = args.count > 2 ? args[2] : .undefined
            guard vm.isCallable(target) else {
                throw VMError.jsException("TypeError: Reflect.apply target is not a function")
            }
            guard argList.isObject || argList.isClosure else {
                throw VMError.jsException("TypeError: CreateListFromArrayLike called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            let thisIdx = vm.pushTempRoot(thisArg)
            let listIdx = vm.pushTempRoot(argList)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: listIdx))
            var argRoots: [Int] = []
            argRoots.reserveCapacity(min(len, 4096))
            for i in 0..<len {
                let v = try vm.getPropertyThrowing(vm.tempRoot(at: listIdx), atomId: vm.internAtom(String(i)))
                argRoots.append(vm.pushTempRoot(v))
            }
            let callArgs = argRoots.map { vm.tempRoot(at: $0) }
            return try vm.call(vm.tempRoot(at: mark), thisVal: vm.tempRoot(at: thisIdx), args: callArgs)
        }, name: "apply", length: 3), attrs: .builtinMethod)
        setNativeFastKind(getProperty(reflectObj, atomId: internAtom("apply")), CH_NATIVE_FAST_REFLECT_APPLY)

        try defineBuiltin(reflectObj, name: "construct", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            let argList = args.count > 1 ? args[1] : .undefined
            let newTarget = args.count > 2 ? args[2] : target
            guard vm.isConstructorValue(target) && vm.isConstructorValue(newTarget) else {
                throw VMError.jsException("TypeError: Target is not a constructor")
            }
            guard argList.isObject || argList.isClosure else {
                throw VMError.jsException("TypeError: CreateListFromArrayLike called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            let listIdx = vm.pushTempRoot(argList)
            let ntIdx = vm.pushTempRoot(newTarget)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: listIdx))
            var argRoots: [Int] = []
            for i in 0..<len {
                let v = try vm.getPropertyThrowing(vm.tempRoot(at: listIdx), atomId: vm.internAtom(String(i)))
                argRoots.append(vm.pushTempRoot(v))
            }
            let argVals: [JSValue] = argRoots.map { vm.tempRoot(at: $0) }
            let isProxyTarget = vm.isProxyValue(vm.tempRoot(at: mark))
            let inst = try argVals.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.tempRoot(at: mark), args: buf, newTarget: vm.tempRoot(at: ntIdx))
            }
            let nt = vm.tempRoot(at: ntIdx)
            // constructValue already sets newTarget.prototype on closures, native classes, and
            // constructors that resolved newTarget themselves; replacement objects keep their own prototype.
            if !isProxyTarget && !vm.lastConstructResolvedNewTargetProto && nt != vm.tempRoot(at: mark) && inst.isObject {
                let instIdx = vm.pushTempRoot(inst)
                let ntProto = try vm.getPropertyThrowing(nt, atomId: vm.internAtom("prototype"))
                if ntProto.isObject {
                    _ = vm.setProtoChecked(vm.tempRoot(at: instIdx), ntProto)
                }
                return vm.tempRoot(at: instIdx)
            }
            return inst
        }, name: "construct", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(reflectObj, atomId: internAtom("construct")), CH_NATIVE_FAST_REFLECT_CONSTRUCT)

        try defineBuiltin(reflectObj, name: "defineProperty", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.defineProperty called on non-object")
            }
            let keyArg = args.count > 1 ? args[1] : .undefined
            let descArg = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(target)
            let descIdx = vm.pushTempRoot(descArg)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = try vm.toPropertyKey(keyArg)
            let keyIdx = vm.pushTempRoot(keyArg)
            let t0 = vm.tempRoot(at: mark)
            let oldShape: UInt32? = t0.isObject ? t0.asPtr.map { vm.heap.rawPtr($0).load(as: ChCellHeader.self).extra } : nil
            let ok = try vm.definePropertyWithDescriptor(
                target: vm.tempRoot(at: mark),
                key: keyStr,
                desc: vm.tempRoot(at: descIdx),
                throwOnReject: false
            )
            if ok, let oldShape {
                vm.noteDefineProperty(
                    target: vm.tempRoot(at: mark),
                    key: vm.tempRoot(at: keyIdx),
                    keyName: keyStr,
                    oldShape: oldShape,
                    desc: vm.tempRoot(at: descIdx)
                )
            }
            return .bool(ok)
        }, name: "defineProperty", length: 3), attrs: .builtinMethod)
        setNativeFastKind(getProperty(reflectObj, atomId: internAtom("defineProperty")), CH_NATIVE_FAST_REFLECT_DEFINE_PROPERTY)

        try defineBuiltin(reflectObj, name: "deleteProperty", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.deleteProperty called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            return .bool(try vm.deletePropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr)))
        }, name: "deleteProperty", length: 2), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "get", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.get called on non-object")
            }
            let receiver = args.count > 3 ? args[2] : (args.count > 2 ? args[2] : target)
            let mark = vm.pushTempRoot(target)
            let recvIdx = vm.pushTempRoot(receiver)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            let curTarget = vm.tempRoot(at: mark)
            let curRecv = vm.tempRoot(at: recvIdx)
            if curRecv == curTarget {
                return try vm.getPropertyThrowing(curTarget, atomId: vm.internAtom(keyStr))
            }
            return try vm.lookupPropertyWithReceiver(on: curTarget, receiver: curRecv, atomId: vm.internAtom(keyStr))
        }, name: "get", length: 2), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "getOwnPropertyDescriptor", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.getOwnPropertyDescriptor called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            return try vm.makePropertyDescriptorObject(for: vm.tempRoot(at: mark), key: keyStr)
        }, name: "getOwnPropertyDescriptor", length: 2), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "getPrototypeOf", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.getPrototypeOf called on non-object")
            }
            return try vm.getPrototypeOfThrowing(target)
        }, name: "getPrototypeOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "has", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.has called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            return .bool(try vm.hasPropertyInThrowing(vm.tempRoot(at: mark), key: keyStr))
        }, name: "has", length: 2), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "isExtensible", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.isExtensible called on non-object")
            }
            return .bool(try vm.isObjectExtensibleThrowing(target))
        }, name: "isExtensible", length: 1), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "ownKeys", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.ownKeys called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            if vm.isProxyValue(vm.tempRoot(at: mark)) {
                return try vm.proxyOwnKeys(proxy: vm.tempRoot(at: mark))
            }
            let names = try vm.ownPropertyNamesArray(vm.tempRoot(at: mark), onlyEnumerable: false)
            let namesIdx = vm.pushTempRoot(names)
            let syms = try vm.ownPropertySymbolsArray(vm.tempRoot(at: mark))
            let symsIdx = vm.pushTempRoot(syms)
            let slen = vm.getArrayLikeLength(syms)
            for i in 0..<slen {
                let s = vm.getIndexedElement(vm.tempRoot(at: symsIdx), index: i)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: namesIdx), element: s)
            }
            return vm.tempRoot(at: namesIdx)
        }, name: "ownKeys", length: 1), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "preventExtensions", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.preventExtensions called on non-object")
            }
            return .bool(try vm.preventObjectExtensionsThrowing(target))
        }, name: "preventExtensions", length: 1), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "set", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.set called on non-object")
            }
            let val = args.count > 2 ? args[2] : .undefined
            let receiver = args.count > 3 ? args[3] : target
            let mark = vm.pushTempRoot(target)
            let valIdx = vm.pushTempRoot(val)
            let recvIdx = vm.pushTempRoot(receiver)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            let atom = vm.internAtom(keyStr)
            let ok = try vm.setPropertyWithReceiver(
                target: vm.tempRoot(at: mark),
                atomId: atom,
                value: vm.tempRoot(at: valIdx),
                receiver: vm.tempRoot(at: recvIdx)
            )
            return .bool(ok)
        }, name: "set", length: 3), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "setPrototypeOf", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            let proto = args.count > 1 ? args[1] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.setPrototypeOf called on non-object")
            }
            guard proto.isNull || proto.isObject || proto.isClosure else {
                throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
            }
            return .bool(try vm.setPrototypeOfThrowing(target, proto))
        }, name: "setPrototypeOf", length: 2), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "Reflect", value: reflectObj, attrs: .builtinMethod)
    }

    // MARK: - Extended Array Methods

    private func installExtraArrayBuiltins() throws {
        let arrCtor = getGlobal("Array")
        let arrProtoVal = JSValue.object(arrayProto)

        try defineBuiltin(arrCtor, name: "of", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            var roots: [Int] = []
            roots.reserveCapacity(args.count)
            for a in args { roots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let ctor = vm.tempRoot(at: mark)
            let isDefaultArr = ctor == vm.getGlobal("Array")
            let out: JSValue
            let isPlain: Bool
            if vm.isConstructorValue(ctor) && !isDefaultArr {
                var lenArg = JSValue.number(Double(roots.count))
                out = try withUnsafePointer(to: &lenArg) { p in
                    try vm.constructValue(ctor, args: UnsafeBufferPointer(start: p, count: 1))
                }
                isPlain = false
            } else {
                out = try vm.allocArray(capacity: max(roots.count, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                isPlain = true
            }
            let outIdx = vm.pushTempRoot(out)
            for (k, r) in roots.enumerated() {
                if isPlain {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: r))
                } else {
                    try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(k), value: vm.tempRoot(at: r))
                }
            }
            if !isPlain {
                try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("length"), value: .number(Double(roots.count)), strict: true)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "of", length: 0), attrs: .builtinMethod)

        try defineBuiltin(arrCtor, name: "from", value: try registerNativeFunction({ vm, thisVal, args in
            guard let itemsArg = args.first, !itemsArg.isUndefined && !itemsArg.isNull else {
                throw VMError.jsException("TypeError: Array.from requires an array-like or iterable object")
            }
            let mapFn = args.count > 1 ? args[1] : .undefined
            if !mapFn.isUndefined && !vm.isCallable(mapFn) {
                throw VMError.jsException("TypeError: Array.from mapFn is not a function")
            }
            let mark = vm.pushTempRoot(thisVal)
            let itemsIdx = vm.pushTempRoot(itemsArg)
            let mapIdx = vm.pushTempRoot(mapFn)
            let thisArgIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }

            let ctorVal = vm.tempRoot(at: mark)
            let ctorIsCtor = vm.isConstructorValue(ctorVal)
            let isDefaultArr = ctorVal == vm.getGlobal("Array")
            let hasMap = !vm.tempRoot(at: mapIdx).isUndefined
            let lengthAtom = vm.internAtom("length")

            let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: itemsIdx), atomId: vm.internAtom(JSVM.symIterator))
            if !iterMethod.isUndefined && !iterMethod.isNull {
                guard vm.isCallable(iterMethod) else {
                    throw VMError.jsException("TypeError: Symbol.iterator is not a function")
                }
                // Fast path: unmodified String with default Array constructor (with or without mapFn).
                // Skips StringIterator allocation, per-char {value, done} boxes, and ASCII 1-char allocs.
                let itemsNow = vm.tempRoot(at: itemsIdx)
                if (!ctorIsCtor || isDefaultArr) && itemsNow.isString && iterMethod == vm.defaultStringIterFn,
                   !vm.stringIterProto.isNull,
                   vm.heap.rawPtr(vm.stringIterProto).load(as: ChCellHeader.self).extra == vm.defaultStringIterProtoShape,
                   vm.getProperty(.object(vm.stringIterProto), atomId: vm.internAtom("next")) == vm.defaultStringIterNextFn,
                   let rawBytes = vm.readStringBytes(itemsNow) {
                    let isAscii = vm.isAsciiString(itemsNow)
                    let byteLen = rawBytes.count
                    let returnAtom = vm.internAtom("return")
                    func closePristineStringIterOnError(_ error: Error) throws -> Never {
                        let hadExc = vm.hasPendingJSException
                        let savedExcIdx = hadExc ? vm.pushTempRoot(JSValue(raw: vm.statePtr.pointee.exception)) : -1
                        if let retFn = try? vm.getPropertyThrowing(.object(vm.stringIterProto), atomId: returnAtom),
                           !retFn.isUndefined && !retFn.isNull && vm.isCallable(retFn) {
                            if let iterPtr = try? vm.allocObjectCell(inlineCap: 4, proto: vm.stringIterProto) {
                                let itIdx = vm.pushTempRoot(.object(iterPtr))
                                _ = try? vm.call(retFn, thisVal: vm.tempRoot(at: itIdx), args: [])
                                vm.popTempRoots(to: itIdx)
                            }
                        }
                        if hadExc {
                            vm.statePtr.pointee.exception = vm.tempRoot(at: savedExcIdx).raw
                            vm.hasPendingJSException = true
                        }
                        throw error
                    }
                    if isAscii {
                        if !hasMap {
                            let aVal = try vm.allocArray(capacity: max(byteLen, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                            let aIdx = vm.pushTempRoot(aVal)
                            if byteLen > 0, let curBytes = vm.readStringBytes(vm.tempRoot(at: itemsIdx)) {
                                let curArrPtr = vm.tempRoot(at: aIdx).asPtr!
                                let arrCell = vm.heap.rawPtr(curArrPtr).assumingMemoryBound(to: ChArrayCell.self)
                                let stOff = arrCell.pointee.storage
                                let stRaw = vm.heap.rawPtr(HeapPtr32(unchecked: stOff))
                                let sa = stRaw.assumingMemoryBound(to: ChSmallValueArrayCell.self)
                                if UInt32(byteLen) <= sa.pointee.header.extra {
                                    let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                    for i in 0..<byteLen {
                                        let chVal = vm.asciiCharString(curBytes[i])!
                                        slots[i] = SmallValue.string(chVal.asPtr!).raw
                                    }
                                    sa.pointee.len = UInt32(byteLen)
                                    arrCell.pointee.header.extra = UInt32(byteLen)
                                }
                            }
                            return vm.tempRoot(at: aIdx)
                        } else {
                            let bytesCopy = Array(rawBytes)
                            let aVal = try vm.allocArray(capacity: max(byteLen, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                            let aIdx = vm.pushTempRoot(aVal)
                            var callArgs: (JSValue, JSValue) = (.undefined, .undefined)
                            do {
                                for k in 0..<byteLen {
                                    let chVal = vm.asciiCharString(bytesCopy[k])!
                                    callArgs = (chVal, .number(Double(k)))
                                    let finalVal = try withUnsafeBytes(of: &callArgs) { raw in
                                        let buf = raw.bindMemory(to: JSValue.self)
                                        return try vm.call(vm.tempRoot(at: mapIdx), thisVal: vm.tempRoot(at: thisArgIdx), argsBuf: buf)
                                    }
                                    try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: finalVal)
                                }
                            } catch {
                                try closePristineStringIterOnError(error)
                            }
                            return vm.tempRoot(at: aIdx)
                        }
                    } else {
                        let bytesCopy = Array(rawBytes)
                        let aVal = try vm.allocArray(capacity: min(max(byteLen, 4), 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let aIdx = vm.pushTempRoot(aVal)
                        var callArgs: (JSValue, JSValue) = (.undefined, .undefined)
                        var pos = 0
                        var k = 0
                        while pos < byteLen {
                            let b0 = bytesCopy[pos]
                            let chVal: JSValue
                            if b0 < 0x80 {
                                pos += 1
                                chVal = vm.asciiCharString(b0)!
                            } else if (b0 & 0xE0) == 0xC0 && pos + 2 <= byteLen {
                                chVal = try bytesCopy[pos..<(pos + 2)].withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
                                pos += 2
                            } else if (b0 & 0xF0) == 0xE0 && pos + 3 <= byteLen {
                                if b0 == 0xED && bytesCopy[pos + 1] >= 0xA0 && bytesCopy[pos + 1] <= 0xAF &&
                                   pos + 6 <= byteLen && bytesCopy[pos + 3] == 0xED && bytesCopy[pos + 4] >= 0xB0 && bytesCopy[pos + 4] <= 0xBF {
                                    let hi = (UInt32(b0 & 0x0F) << 12) | (UInt32(bytesCopy[pos + 1] & 0x3F) << 6) | UInt32(bytesCopy[pos + 2] & 0x3F)
                                    let lo = (UInt32(bytesCopy[pos + 3] & 0x0F) << 12) | (UInt32(bytesCopy[pos + 4] & 0x3F) << 6) | UInt32(bytesCopy[pos + 5] & 0x3F)
                                    let cp = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
                                    let utf8Bytes: [UInt8] = [
                                        UInt8(0xF0 | (cp >> 18)),
                                        UInt8(0x80 | ((cp >> 12) & 0x3F)),
                                        UInt8(0x80 | ((cp >> 6) & 0x3F)),
                                        UInt8(0x80 | (cp & 0x3F)),
                                    ]
                                    chVal = try utf8Bytes.withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
                                    pos += 6
                                } else {
                                    chVal = try bytesCopy[pos..<(pos + 3)].withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
                                    pos += 3
                                }
                            } else if (b0 & 0xF8) == 0xF0 && pos + 4 <= byteLen {
                                chVal = try bytesCopy[pos..<(pos + 4)].withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
                                pos += 4
                            } else {
                                chVal = try bytesCopy[pos..<(pos + 1)].withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
                                pos += 1
                            }
                            if hasMap {
                                let chIdx = vm.pushTempRoot(chVal)
                                do {
                                    callArgs = (vm.tempRoot(at: chIdx), .number(Double(k)))
                                    let finalVal = try withUnsafeBytes(of: &callArgs) { raw in
                                        let buf = raw.bindMemory(to: JSValue.self)
                                        return try vm.call(vm.tempRoot(at: mapIdx), thisVal: vm.tempRoot(at: thisArgIdx), argsBuf: buf)
                                    }
                                    try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: finalVal)
                                } catch {
                                    vm.popTempRoots(to: chIdx)
                                    try closePristineStringIterOnError(error)
                                }
                                vm.popTempRoots(to: chIdx)
                            } else {
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: chVal)
                            }
                            k += 1
                        }
                        return vm.tempRoot(at: aIdx)
                    }
                }
                // Fast path: unmodified Set with default Array constructor and no mapFn
                if !hasMap && (!ctorIsCtor || isDefaultArr) && iterMethod == vm.defaultSetValuesFn,
                   !vm.setIterProto.isNull,
                   vm.heap.rawPtr(vm.setIterProto).load(as: ChCellHeader.self).extra == vm.defaultSetIterProtoShape,
                   vm.getProperty(.object(vm.setIterProto), atomId: vm.internAtom("next")) == vm.defaultSetIterNextFn,
                   let setId = vm.collectionIdOf(vm.tempRoot(at: itemsIdx)),
                   let initBacking = vm.setBacking(setId) {
                    let liveCount = initBacking.liveCount
                    let aVal = try vm.allocArray(capacity: max(liveCount, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let aIdx = vm.pushTempRoot(aVal)
                    if liveCount > 0 {
                        vm.syncFromC()
                        var idx = 0
                        var outIdx: UInt32 = 0
                        while let b = vm.setBacking(setId), idx < b.entries.count {
                            let e = b.entries[idx]
                            idx += 1
                            if !e.alive { continue }
                            let sv = try vm.heap.packSmallValue(e.value, roots: vm)
                            let curArrPtr = vm.tempRoot(at: aIdx).asPtr!
                            let arrCell = vm.heap.rawPtr(curArrPtr).assumingMemoryBound(to: ChArrayCell.self)
                            let stOff = arrCell.pointee.storage
                            let stRaw = vm.heap.rawPtr(HeapPtr32(unchecked: stOff))
                            let sa = stRaw.assumingMemoryBound(to: ChSmallValueArrayCell.self)
                            if outIdx < sa.pointee.header.extra {
                                let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                slots[Int(outIdx)] = sv.raw
                                outIdx &+= 1
                                sa.pointee.len = outIdx
                                arrCell.pointee.header.extra = outIdx
                                vm.heap.writeBarrier(container: stOff, stored: sv)
                            }
                        }
                        vm.syncToC()
                    }
                    return vm.tempRoot(at: aIdx)
                }
                let imIdx = vm.pushTempRoot(iterMethod)
                let aVal: JSValue
                let isPlain: Bool
                if ctorIsCtor && !isDefaultArr {
                    let emptyArgs: [JSValue] = []
                    aVal = try emptyArgs.withUnsafeBufferPointer { buf in
                        try vm.constructValue(vm.tempRoot(at: mark), args: buf)
                    }
                    isPlain = false
                } else {
                    aVal = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    isPlain = true
                }
                let aIdx = vm.pushTempRoot(aVal)
                let iter = try vm.call(vm.tempRoot(at: imIdx), thisVal: vm.tempRoot(at: itemsIdx), args: [])
                guard iter.isObject || iter.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let itIdx = vm.pushTempRoot(iter)
                let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: vm.internAtom("next"))
                let nfIdx = vm.pushTempRoot(nextFn)
                let doneAtom = vm.internAtom("done")
                let valueAtom = vm.internAtom("value")
                let returnAtom = vm.internAtom("return")
                var k = 0
                while true {
                    guard vm.isCallable(vm.tempRoot(at: nfIdx)) else {
                        throw VMError.jsException("TypeError: Iterator next is not a function")
                    }
                    let step = try vm.call(vm.tempRoot(at: nfIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                    guard step.isObject || step.isClosure else {
                        throw VMError.jsException("TypeError: Iterator result is not an object")
                    }
                    let sIdx = vm.pushTempRoot(step)
                    let doneVal = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: doneAtom)
                    if vm.isTruthy(doneVal) {
                        vm.popTempRoots(to: sIdx)
                        try vm.setProperty(vm.tempRoot(at: aIdx), atomId: lengthAtom, value: .number(Double(k)), strict: true)
                        return vm.tempRoot(at: aIdx)
                    }
                    let nextVal = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: valueAtom)
                    let nvIdx = vm.pushTempRoot(nextVal)
                    do {
                        let finalVal: JSValue
                        if hasMap {
                            finalVal = try vm.call(vm.tempRoot(at: mapIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: nvIdx), .number(Double(k))])
                        } else {
                            finalVal = vm.tempRoot(at: nvIdx)
                        }
                        if isPlain {
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: finalVal)
                        } else {
                            try vm.createDataPropertyOrThrow(vm.tempRoot(at: aIdx), key: String(k), value: finalVal)
                        }
                    } catch {
                        let hadExc = vm.hasPendingJSException
                        let savedExcIdx = hadExc ? vm.pushTempRoot(JSValue(raw: vm.statePtr.pointee.exception)) : -1
                        if let retFn = try? vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: returnAtom),
                           !retFn.isUndefined && !retFn.isNull && vm.isCallable(retFn) {
                            _ = try? vm.call(retFn, thisVal: vm.tempRoot(at: itIdx), args: [])
                        }
                        if hadExc {
                            vm.statePtr.pointee.exception = vm.tempRoot(at: savedExcIdx).raw
                            vm.hasPendingJSException = true
                        }
                        throw error
                    }
                    vm.popTempRoots(to: sIdx)
                    k += 1
                }
            }

            let arrayLike = try vm.toObjectThrowing(vm.tempRoot(at: itemsIdx))
            let alIdx = vm.pushTempRoot(arrayLike)
            let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: alIdx), atomId: lengthAtom)
            let len = Int(min(try vm.toLengthThrowing(lenVal), Double(Int.max)))
            let aVal: JSValue
            let isPlain: Bool
            if ctorIsCtor && !isDefaultArr {
                var lenArg = JSValue.number(Double(len))
                aVal = try withUnsafePointer(to: &lenArg) { p in
                    try vm.constructValue(vm.tempRoot(at: mark), args: UnsafeBufferPointer(start: p, count: 1))
                }
                isPlain = false
            } else {
                aVal = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                isPlain = true
            }
            let aIdx = vm.pushTempRoot(aVal)
            for k in 0..<len {
                let kVal = try vm.getPropertyThrowing(vm.tempRoot(at: alIdx), atomId: vm.internAtom(String(k)))
                let kvIdx = vm.pushTempRoot(kVal)
                let finalVal: JSValue
                if hasMap {
                    finalVal = try vm.call(vm.tempRoot(at: mapIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: kvIdx), .number(Double(k))])
                } else {
                    finalVal = vm.tempRoot(at: kvIdx)
                }
                if isPlain {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: finalVal)
                } else {
                    try vm.createDataPropertyOrThrow(vm.tempRoot(at: aIdx), key: String(k), value: finalVal)
                }
                vm.popTempRoots(to: kvIdx)
            }
            try vm.setProperty(vm.tempRoot(at: aIdx), atomId: lengthAtom, value: .number(Double(len)), strict: true)
            return vm.tempRoot(at: aIdx)
        }, name: "from", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrCtor, atomId: internAtom("from")), CH_NATIVE_FAST_ARRAY_FROM)

        // Array.prototype[Symbol.unscopables] (ES6-ES2023)
        let unscopablesPtr = try allocObjectCell(inlineCap: 16, proto: .null, oldGen: true)
        let unscopablesVal = JSValue.object(unscopablesPtr)
        let unscopablesIdx = pushTempRoot(unscopablesVal)
        for uName in [
            "at", "copyWithin", "entries", "fill", "find", "findIndex",
            "findLast", "findLastIndex", "flat", "flatMap", "includes",
            "keys", "toReversed", "toSorted", "toSpliced", "values"
        ] {
            try defineOwnProperty(tempRoot(at: unscopablesIdx), atomId: internAtom(uName), value: .bool(true), attrs: .defaultData)
        }
        try defineBuiltin(arrProtoVal, name: "\(JSVM.symPrefix)unscopables", value: tempRoot(at: unscopablesIdx), attrs: [.configurable])
        popTempRoots(to: unscopablesIdx)

        try defineBuiltin(arrProtoVal, name: "at", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let rel64: Int64
            if idxD.isNaN { rel64 = 0 }
            else if !idxD.isFinite { rel64 = idxD < 0 ? -len64 - 1 : len64 }
            else {
                let t = trunc(idxD)
                if t >= Double(len64) { rel64 = len64 }
                else if t <= Double(-len64 - 1) { rel64 = -len64 - 1 }
                else { rel64 = Int64(t) }
            }
            let k = rel64 >= 0 ? rel64 : len64 + rel64
            guard k >= 0 && k < len64 else { return .undefined }
            return try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
        }, name: "at", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("at")), CH_NATIVE_FAST_ARRAY_AT)

        try defineBuiltin(arrProtoVal, name: "find", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: predicate is not a function")
            }
            for i in 0..<len {
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                let eIdx = vm.pushTempRoot(elem)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: eIdx), .number(Double(i)), vm.tempRoot(at: mark)])
                let curElem = vm.tempRoot(at: eIdx)
                vm.popTempRoots(to: eIdx)
                if vm.isTruthy(res) { return curElem }
            }
            return .undefined
        }, name: "find", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "findIndex", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: predicate is not a function")
            }
            for i in 0..<len {
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isTruthy(res) { return .number(Double(i)) }
            }
            return .number(-1)
        }, name: "findIndex", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("find")), CH_NATIVE_FAST_ARRAY_FIND)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("findIndex")), CH_NATIVE_FAST_ARRAY_FIND_INDEX)

        try defineBuiltin(arrProtoVal, name: "findLast", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: predicate is not a function")
            }
            var i = len64 - 1
            while i >= 0 {
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: i)
                let eIdx = vm.pushTempRoot(elem)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: eIdx), .number(Double(i)), vm.tempRoot(at: mark)])
                let curElem = vm.tempRoot(at: eIdx)
                vm.popTempRoots(to: eIdx)
                if vm.isTruthy(res) { return curElem }
                i -= 1
            }
            return .undefined
        }, name: "findLast", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "findLastIndex", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: predicate is not a function")
            }
            var i = len64 - 1
            while i >= 0 {
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: i)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isTruthy(res) { return .number(Double(i)) }
                i -= 1
            }
            return .number(-1)
        }, name: "findLastIndex", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "lastIndexOf", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let fIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let rawLen = try vm.getArrayLikeRawLength(vm.tempRoot(at: mark))
            if rawLen == 0.0 { return .number(-1) }
            let fromD: Double
            if fIdx >= 0 {
                let n = try vm.toNumberThrowing(vm.tempRoot(at: fIdx))
                if n.isNaN { fromD = 0.0 }
                else if !n.isFinite { fromD = n < 0 ? -1.0 : rawLen - 1.0 }
                else {
                    let t = trunc(n)
                    fromD = t >= 0.0 ? min(t, rawLen - 1.0) : rawLen + t
                }
            } else {
                fromD = rawLen - 1.0
            }
            if fromD < 0.0 { return .number(-1) }
            let search = sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined
            let curTarget = vm.tempRoot(at: mark)
            let from = Int64(fromD)
            if vm.iteratesSparsely(curTarget, count: from + 1) {
                let keys = try vm.collectSparseIntegerKeys(curTarget, minInclusive: 0, maxExclusive: from + 1).sorted(by: >)
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    if vm.strictEqual(elem, sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined) {
                        return .number(Double(k))
                    }
                }
                return .number(-1)
            }
            var i = min(from, Int64(vm.indexLoopCount(curTarget, length: from + 1)) - 1)
            while i >= 0 {
                if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: i) {
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: i)
                    if vm.strictEqual(elem, sIdx >= 0 ? vm.tempRoot(at: sIdx) : search) { return .number(Double(i)) }
                }
                i -= 1
            }
            return .number(-1)
        }, name: "lastIndexOf", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("lastIndexOf")), CH_NATIVE_FAST_ARRAY_LAST_INDEX_OF)

        try defineBuiltin(arrProtoVal, name: "reduceRight", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let initIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: Array.prototype.reduceRight callback is not a function")
            }
            var hasAcc = initIdx >= 0
            let accIdx = vm.pushTempRoot(hasAcc ? vm.tempRoot(at: initIdx) : .undefined)
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: 0, maxExclusive: len64).sorted(by: >)
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    if !hasAcc {
                        vm.tempRoots[accIdx] = elem
                        hasAcc = true
                    } else {
                        let next = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: accIdx), elem, .number(Double(k)), vm.tempRoot(at: mark)])
                        vm.tempRoots[accIdx] = next
                    }
                }
                if !hasAcc { throw VMError.jsException("TypeError: Reduce of empty array with no initial value") }
                return vm.tempRoot(at: accIdx)
            }
            var i = len64 - 1
            var steps = 0
            while i >= 0 && steps < (1 << 20) {
                steps += 1
                if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: i) {
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: i)
                    if !hasAcc {
                        vm.tempRoots[accIdx] = elem
                        hasAcc = true
                    } else {
                        let next = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: accIdx), elem, .number(Double(i)), vm.tempRoot(at: mark)])
                        vm.tempRoots[accIdx] = next
                    }
                }
                i -= 1
            }
            if !hasAcc { throw VMError.jsException("TypeError: Reduce of empty array with no initial value") }
            return vm.tempRoot(at: accIdx)
        }, name: "reduceRight", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "flat", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let dArgIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let srcLen = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            let depth: Int
            if dArgIdx < 0 || vm.tempRoot(at: dArgIdx).isUndefined {
                depth = 1
            } else {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: dArgIdx))
                depth = extraBoundedInt(d, min: 0, max: 64)
            }
            let (out, isPlain) = try vm.arraySpeciesCreate(vm.tempRoot(at: mark), length: 0)
            let outIdx = vm.pushTempRoot(out)
            var targetIdx: Int64 = 0
            func flattenInto(_ srcIdx: Int, srcLen len: Int, depth curDepth: Int) throws {
                for i in 0..<len {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: srcIdx), index: Int64(i))) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: srcIdx), index: Int64(i))
                    let eIdx = vm.pushTempRoot(elem)
                    let shouldFlatten: Bool = curDepth > 0 ? (try vm.isArrayThrowing(vm.tempRoot(at: eIdx))) : false
                    if shouldFlatten {
                        let subLen = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: eIdx))
                        try flattenInto(eIdx, srcLen: subLen, depth: curDepth - 1)
                    } else {
                        if Double(targetIdx) >= 9_007_199_254_740_991.0 {
                            throw VMError.jsException("TypeError: Array length exceeds 2^53 - 1")
                        }
                        if isPlain {
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: eIdx))
                        } else {
                            try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(targetIdx), value: vm.tempRoot(at: eIdx))
                        }
                        targetIdx += 1
                    }
                    vm.popTempRoots(to: eIdx)
                }
            }
            try flattenInto(mark, srcLen: srcLen, depth: depth)
            return vm.tempRoot(at: outIdx)
        }, name: "flat", length: 0), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "flatMap", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: flatMap callback is not a function")
            }
            let (out, isPlain) = try vm.arraySpeciesCreate(vm.tempRoot(at: mark), length: 0)
            let outIdx = vm.pushTempRoot(out)
            var targetIdx: Int64 = 0
            for i in 0..<len {
                if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                let mapped = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                let mIdx = vm.pushTempRoot(mapped)
                if try vm.isArrayThrowing(vm.tempRoot(at: mIdx)) {
                    let mLen = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mIdx))
                    for j in 0..<mLen {
                        if !(try vm.hasIndexedElement(vm.tempRoot(at: mIdx), index: Int64(j))) { continue }
                        let sub = try vm.getIndexedElementThrowing(vm.tempRoot(at: mIdx), index: Int64(j))
                        if isPlain {
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: sub)
                        } else {
                            try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(targetIdx), value: sub)
                        }
                        targetIdx += 1
                    }
                } else {
                    if isPlain {
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: mIdx))
                    } else {
                        try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(targetIdx), value: vm.tempRoot(at: mIdx))
                    }
                    targetIdx += 1
                }
                vm.popTempRoots(to: mIdx)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "flatMap", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("flatMap")), CH_NATIVE_FAST_ARRAY_FLAT_MAP)

        try defineBuiltin(arrProtoVal, name: "fill", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let valIdx = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let sIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let eIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            let startD = sIdx >= 0 && !vm.tempRoot(at: sIdx).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: sIdx)) : 0.0
            let endD = eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: eIdx)) : Double(len64)
            func rel64(_ d: Double, _ len: Int64) -> Int64 {
                if d.isNaN { return 0 }
                if !d.isFinite { return d < 0 ? 0 : len }
                let t = trunc(d)
                if t < 0 { let r = Double(len) + t; return r <= 0 ? 0 : Int64(r) }
                return t >= Double(len) ? len : Int64(t)
            }
            let s = rel64(startD, len64)
            let e = rel64(endD, len64)
            var i = s
            while i < e {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i)), value: vm.tempRoot(at: valIdx), strict: true)
                i += 1
            }
            return vm.tempRoot(at: mark)
        }, name: "fill", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("fill")), CH_NATIVE_FAST_ARRAY_FILL)

        try defineBuiltin(arrProtoVal, name: "copyWithin", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let a2 = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            func rel64(_ d: Double, _ len: Int64) -> Int64 {
                if d.isNaN { return 0 }
                if !d.isFinite { return d < 0 ? 0 : len }
                let t = trunc(d)
                if t < 0 { let r = Double(len) + t; return r <= 0 ? 0 : Int64(r) }
                return t >= Double(len) ? len : Int64(t)
            }
            var to = rel64(a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0, len64)
            var from = rel64(a1 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : 0.0, len64)
            let final = rel64(a2 >= 0 && !vm.tempRoot(at: a2).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a2)) : Double(len64), len64)
            var count = min(final - from, len64 - to)
            if count <= 0 { return vm.tempRoot(at: mark) }
            var direction: Int64 = 1
            if from < to && to < from + count {
                direction = -1
                from = from + count - 1
                to = to + count - 1
            }
            while count > 0 {
                let toKey = String(to)
                if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: from) {
                    let v = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: from)
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(toKey), value: v, strict: true)
                } else {
                    try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: toKey)
                }
                from += direction
                to += direction
                count -= 1
            }
            return vm.tempRoot(at: mark)
        }, name: "copyWithin", length: 2), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "shift", value: try registerNativeFunction({ vm, thisVal, _ in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if len64 == 0 {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(0), strict: true)
                return .undefined
            }
            if vm.isArrayValue(vm.tempRoot(at: mark)), let ptr = vm.tempRoot(at: mark).asPtr, !ptr.isNull {
                let ac = vm.heap.rawPtr(ptr).load(as: ChArrayCell.self)
                if ac.storage != 0 && (ac.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) == 0 {
                    let len = Int(len64)
                    let stPtr = HeapPtr32(unchecked: ac.storage)
                    if ac.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                        let da = vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChDoubleArrayCell.self)
                        if Int(da.pointee.len) == len {
                            let elems = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                            let first = JSValue.number(elems[0])
                            for i in 1..<len { elems[i - 1] = elems[i] }
                            da.pointee.len = UInt32(len - 1)
                            vm.heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self).pointee.header.extra = UInt32(len - 1)
                            return first
                        }
                    } else {
                        let sa = vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                        if Int(sa.pointee.len) == len {
                            let elems = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                            var hasHole = false
                            for i in 0..<len { if elems[i] == CH_SV_EMPTY { hasHole = true; break } }
                            if !hasHole {
                                let first = vm.heap.unpackSmallValue(SmallValue(raw: elems[0]))
                                for i in 1..<len { elems[i - 1] = elems[i] }
                                sa.pointee.len = UInt32(len - 1)
                                vm.heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self).pointee.header.extra = UInt32(len - 1)
                                return first
                            }
                        }
                    }
                }
            }
            let first = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: 0)
            let firstIdx = vm.pushTempRoot(first)
            var k: Int64 = 1
            while k < len64 {
                let toKey = String(k - 1)
                if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k) {
                    let v = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(toKey), value: v, strict: true)
                } else {
                    try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: toKey)
                }
                k += 1
            }
            try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: String(len64 - 1))
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(Double(len64 - 1)), strict: true)
            return vm.tempRoot(at: firstIdx)
        }, name: "shift", length: 0), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "unshift", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let rawLen = try vm.getArrayLikeRawLength(vm.tempRoot(at: mark))
            let addCount = argRoots.count
            if addCount > 0 {
                if rawLen + Double(addCount) > 9_007_199_254_740_991.0 {
                    throw VMError.jsException("TypeError: Invalid array length")
                }
                var k = Int64(rawLen)
                while k > 0 {
                    let from = k - 1
                    let toKey = String(k + Int64(addCount) - 1)
                    if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: from) {
                        let v = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: from)
                        try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(toKey), value: v, strict: true)
                    } else {
                        try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: toKey)
                    }
                    k -= 1
                }
                for j in 0..<addCount {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(j)), value: vm.tempRoot(at: argRoots[j]), strict: true)
                }
            }
            let newLen = rawLen + Double(addCount)
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(newLen), strict: true)
            return .number(newLen)
        }, name: "unshift", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "splice", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let rawLen = try vm.getArrayLikeRawLength(vm.tempRoot(at: mark))
            let len64 = Int64(rawLen)
            let insertCount = max(0, argRoots.count - 2)
            let startD = argRoots.isEmpty ? 0.0 : try vm.toNumberThrowing(vm.tempRoot(at: argRoots[0]))
            let actualStartD: Double
            if startD.isNaN { actualStartD = 0.0 }
            else if !startD.isFinite { actualStartD = startD < 0 ? 0.0 : rawLen }
            else {
                let t = trunc(startD)
                actualStartD = t < 0 ? max(rawLen + t, 0.0) : min(t, rawLen)
            }
            let actualDeleteD: Double
            if argRoots.isEmpty {
                actualDeleteD = 0.0
            } else if argRoots.count == 1 {
                actualDeleteD = rawLen - actualStartD
            } else {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: argRoots[1]))
                actualDeleteD = d.isNaN || d <= 0.0 ? 0.0 : min(d.isFinite ? trunc(d) : rawLen - actualStartD, rawLen - actualStartD)
            }
            if rawLen - actualDeleteD + Double(insertCount) > 9_007_199_254_740_991.0 {
                throw VMError.jsException("TypeError: Invalid array length")
            }
            let (deleted, isPlain) = try vm.arraySpeciesCreate(vm.tempRoot(at: mark), length: actualDeleteD)
            let delIdx = vm.pushTempRoot(deleted)
            let start64 = Int64(actualStartD)
            let delCount64 = Int64(actualDeleteD)
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: delCount64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: start64, maxExclusive: start64 + delCount64).sorted()
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let el = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    try vm.createDataPropertyOrThrow(vm.tempRoot(at: delIdx), key: String(k - start64), value: el)
                }
            } else {
                var k: Int64 = 0
                while k < delCount64 {
                    if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: start64 + k) {
                        let el = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: start64 + k)
                        if isPlain && vm.arrayStoresDensely(vm.tempRoot(at: delIdx), index: k) {
                            try vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: delIdx), index: Int(k), value: el)
                        } else {
                            try vm.createDataPropertyOrThrow(vm.tempRoot(at: delIdx), key: String(k), value: el)
                        }
                    }
                    k += 1
                }
            }
            try vm.setProperty(vm.tempRoot(at: delIdx), atomId: vm.internAtom("length"), value: .number(actualDeleteD), strict: true)

            let ins64 = Int64(insertCount)
            if ins64 < delCount64 {
                var k = start64
                while k < len64 - delCount64 {
                    let from = k + delCount64
                    let toKey = String(k + ins64)
                    if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: from) {
                        let v = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: from)
                        try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(toKey), value: v, strict: true)
                    } else {
                        try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: toKey)
                    }
                    k += 1
                }
                var d = len64
                while d > len64 - delCount64 + ins64 {
                    try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: String(d - 1))
                    d -= 1
                }
            } else if ins64 > delCount64 {
                var k = len64 - delCount64
                while k > start64 {
                    let from = k + delCount64 - 1
                    let toKey = String(k + ins64 - 1)
                    if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: from) {
                        let v = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: from)
                        try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(toKey), value: v, strict: true)
                    } else {
                        try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: toKey)
                    }
                    k -= 1
                }
            }
            for i in 0..<insertCount {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(start64 + Int64(i))), value: vm.tempRoot(at: argRoots[2 + i]), strict: true)
            }
            let newLen = Double(len64 - delCount64 + ins64)
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(newLen), strict: true)
            return vm.tempRoot(at: delIdx)
        }, name: "splice", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("shift")), CH_NATIVE_FAST_ARRAY_SHIFT)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("unshift")), CH_NATIVE_FAST_ARRAY_UNSHIFT)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("splice")), CH_NATIVE_FAST_ARRAY_SPLICE)

        try defineBuiltin(arrProtoVal, name: "sort", value: try registerNativeFunction({ vm, thisVal, args in
            let cmp = args.count > 0 ? args[0] : .undefined
            if !cmp.isUndefined && !vm.isCallable(cmp) {
                throw VMError.jsException("TypeError: The comparison function must be either a function or undefined")
            }
            let cmpIdx = vm.pushTempRoot(cmp)
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: cmpIdx) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if len64 <= 1 { return vm.tempRoot(at: mark) }

            // Collect existing non-undefined elements (ES2019+ SortIndexedProperties skipHoles)
            let sparse = vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64)
            let loopCount = sparse ? 0 : vm.indexLoopCount(vm.tempRoot(at: mark), length: len64)
            return try vm.withRootedValueBuffer(capacity: min(loopCount, 4096)) { items in
                var undefinedCount: Int64 = 0
                if sparse {
                    let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: 0, maxExclusive: len64).sorted()
                    for k in keys {
                        if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                        let v = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                        if v.isUndefined {
                            undefinedCount += 1
                        } else {
                            try items.append(v)
                        }
                    }
                } else {
                    for i in 0..<loopCount {
                        let v: JSValue
                        if let own = vm.ownDenseElement(vm.tempRoot(at: mark), index: i) {
                            v = own
                        } else {
                            if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                            v = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                        }
                        if v.isUndefined {
                            undefinedCount += 1
                        } else {
                            try items.append(v)
                        }
                    }
                }

                // A stable sort. An error from the comparator leaves the array as it was.
                try vm.sortValues(items, comparatorRoot: cmpIdx)

                let itemCount = Int64(items.count)
                try vm.setIndexedElementsStrict(objectRoot: mark, from: items)
                var j = itemCount
                while j < itemCount + undefinedCount {
                    try vm.setIndexedElementStrict(vm.tempRoot(at: mark), index: j, value: .undefined)
                    j += 1
                }
                if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64) {
                    let tailKeys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: itemCount + undefinedCount, maxExclusive: len64).sorted()
                    for k in tailKeys {
                        try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: String(k))
                    }
                } else {
                    while j < len64 {
                        try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: String(j))
                        j += 1
                    }
                }
                return vm.tempRoot(at: mark)
            }
        }, name: "sort", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "toReversed", value: try registerNativeFunction({ vm, thisVal, _ in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if len64 > Int64(UInt32.max) { throw VMError.jsException("RangeError: Invalid array length") }
            let len = Int(len64)
            let out = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            for i in stride(from: len - 1, through: 0, by: -1) {
                let el = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: el)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "toReversed", length: 0), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "toSorted", value: try registerNativeFunction({ vm, thisVal, args in
            let cmp = args.count > 0 ? args[0] : .undefined
            if !cmp.isUndefined && !vm.isCallable(cmp) {
                throw VMError.jsException("TypeError: The comparison function must be either a function or undefined")
            }
            let cmpIdx = vm.pushTempRoot(cmp)
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: cmpIdx) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if len64 > Int64(UInt32.max) { throw VMError.jsException("RangeError: Invalid array length") }
            let len = Int(len64)
            return try vm.withRootedValueBuffer(capacity: min(len, 4096)) { items in
                // Holes are read as `undefined` (or as the value of the prototype), and all
                // `undefined` values go to the end without a call of the comparator.
                var undefinedCount = 0
                for i in 0..<len {
                    let v = try vm.ownDenseElement(vm.tempRoot(at: mark), index: i)
                        ?? vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                    if v.isUndefined {
                        undefinedCount += 1
                    } else {
                        try items.append(v)
                    }
                }
                try vm.sortValues(items, comparatorRoot: cmpIdx)
                let out = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let outIdx = vm.pushTempRoot(out)
                for i in 0..<items.count {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: items[i])
                }
                for _ in 0..<undefinedCount {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: .undefined)
                }
                return vm.tempRoot(at: outIdx)
            }
        }, name: "toSorted", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "toSpliced", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let rawLen = try vm.getArrayLikeRawLength(vm.tempRoot(at: mark))
            let len64 = Int64(rawLen)
            let insertCount = max(0, argRoots.count - 2)
            let startD = argRoots.isEmpty ? 0.0 : try vm.toNumberThrowing(vm.tempRoot(at: argRoots[0]))
            let actualStartD: Double
            if startD.isNaN { actualStartD = 0.0 }
            else if !startD.isFinite { actualStartD = startD < 0 ? 0.0 : rawLen }
            else {
                let t = trunc(startD)
                actualStartD = t < 0 ? max(rawLen + t, 0.0) : min(t, rawLen)
            }
            let actualSkipD: Double
            if argRoots.isEmpty {
                actualSkipD = 0.0
            } else if argRoots.count == 1 {
                actualSkipD = rawLen - actualStartD
            } else {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: argRoots[1]))
                actualSkipD = d.isNaN || d <= 0.0 ? 0.0 : min(d.isFinite ? trunc(d) : rawLen - actualStartD, rawLen - actualStartD)
            }
            let newLenD = rawLen + Double(insertCount) - actualSkipD
            if newLenD > 9_007_199_254_740_991.0 {
                throw VMError.jsException("TypeError: Invalid array length")
            }
            if newLenD > Double(UInt32.max) {
                throw VMError.jsException("RangeError: Invalid array length")
            }
            let start64 = Int64(actualStartD)
            let skip64 = Int64(actualSkipD)
            let out = try vm.allocArray(capacity: min(Int(newLenD), 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            var k: Int64 = 0
            while k < start64 {
                let el = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: el)
                k += 1
            }
            for i in 0..<insertCount {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: argRoots[2 + i]))
            }
            k = start64 + skip64
            while k < len64 {
                let el = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: el)
                k += 1
            }
            return vm.tempRoot(at: outIdx)
        }, name: "toSpliced", length: 2), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "with", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let rel64: Int64
            if idxD.isNaN { rel64 = 0 }
            else if !idxD.isFinite { rel64 = idxD < 0 ? -len64 - 1 : len64 }
            else {
                let t = trunc(idxD)
                if t >= Double(len64) { rel64 = len64 }
                else if t <= Double(-len64 - 1) { rel64 = -len64 - 1 }
                else { rel64 = Int64(t) }
            }
            let actualIdx64 = rel64 >= 0 ? rel64 : len64 + rel64
            guard actualIdx64 >= 0 && actualIdx64 < len64 else {
                throw VMError.jsException("RangeError: Invalid index")
            }
            if len64 > Int64(UInt32.max) { throw VMError.jsException("RangeError: Invalid array length") }
            let len = Int(len64)
            let actualIdx = Int(actualIdx64)
            let out = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            for i in 0..<len {
                let el = (i == actualIdx) ? vm.tempRoot(at: a1) : try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: el)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "with", length: 2), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "toLocaleString", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let locIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            var parts: [String] = []
            parts.reserveCapacity(min(len, 4096))
            for i in 0..<len {
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                if elem.isNull || elem.isUndefined {
                    parts.append("")
                } else {
                    let eIdx = vm.pushTempRoot(elem)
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

        // Array iterators: keys(), values(), entries(), [Symbol.iterator] (shared %ArrayIteratorPrototype%)
        let keysFn = try registerNativeFunction({ vm, thisVal, _ in
            let obj = try vm.toObjectThrowing(thisVal)
            return try vm.createArrayIterator(target: obj, kind: 0)
        }, name: "keys", length: 0)
        let valuesFn = try registerNativeFunction({ vm, thisVal, _ in
            let obj = try vm.toObjectThrowing(thisVal)
            return try vm.createArrayIterator(target: obj, kind: 1)
        }, name: "values", length: 0)
        let entriesFn = try registerNativeFunction({ vm, thisVal, _ in
            let obj = try vm.toObjectThrowing(thisVal)
            return try vm.createArrayIterator(target: obj, kind: 2)
        }, name: "entries", length: 0)
        try defineBuiltin(arrProtoVal, name: "keys", value: keysFn, attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "values", value: valuesFn, attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "entries", value: entriesFn, attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: JSVM.symIterator, value: valuesFn, attrs: .builtinMethod)
        self.arrayValuesFn = valuesFn
        statePtr.pointee.argsValuesFn = valuesFn.raw
    }

    // MARK: - Extended String Methods

    private func installExtraStringBuiltins() throws {
        let strCtor = getGlobal("String")
        let strProtoVal = JSValue.object(stringProto)

        try defineBuiltin(strCtor, name: "fromCodePoint", value: try registerNativeFunction({ vm, _, args in
            // Fast path: all arguments are numbers (zero temp-root stack traffic)
            var allNumbers = true
            for a in args {
                if !a.isNumber { allNumbers = false; break }
            }
            var units: [UInt16] = []
            units.reserveCapacity(args.count)
            if allNumbers {
                for a in args {
                    let d = a.asNumber ?? .nan
                    guard d.isFinite && trunc(d) == d && d >= 0.0 && d <= 0x10FFFF else {
                        throw VMError.jsException("RangeError: Invalid code point")
                    }
                    let cp = UInt32(d)
                    if cp <= 0xFFFF {
                        units.append(UInt16(cp))
                    } else {
                        let v = cp - 0x10000
                        units.append(UInt16(0xD800 + (v >> 10)))
                        units.append(UInt16(0xDC00 + (v & 0x3FF)))
                    }
                }
                return try vm.allocStringFromUTF16Slice(units, start: 0, end: units.count)
            }
            let mark = vm.tempRoots.count
            var roots: [Int] = []
            roots.reserveCapacity(args.count)
            for a in args { roots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            for r in roots {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: r))
                guard d.isFinite && trunc(d) == d && d >= 0.0 && d <= 0x10FFFF else {
                    throw VMError.jsException("RangeError: Invalid code point")
                }
                let cp = UInt32(d)
                if cp <= 0xFFFF {
                    units.append(UInt16(cp))
                } else {
                    let v = cp - 0x10000
                    units.append(UInt16(0xD800 + (v >> 10)))
                    units.append(UInt16(0xDC00 + (v & 0x3FF)))
                }
            }
            return try vm.allocStringFromUTF16Slice(units, start: 0, end: units.count)
        }, name: "fromCodePoint", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strCtor, name: "raw", value: try registerNativeFunction({ vm, _, args in
            guard let template = args.first, !template.isUndefined && !template.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(template)
            var subRoots: [Int] = []
            if args.count > 1 {
                for i in 1..<args.count { subRoots.append(vm.pushTempRoot(args[i])) }
            }
            defer { vm.popTempRoots(to: mark) }
            let raw = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("raw"))
            guard !raw.isUndefined && !raw.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let rawIdx = vm.pushTempRoot(raw)
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: rawIdx))
            if len == 0 { return try vm.allocString("") }
            var result = ""
            for i in 0..<len {
                let seg = try vm.getPropertyThrowing(vm.tempRoot(at: rawIdx), atomId: vm.internAtom(String(i)))
                result += try vm.toJSString(seg)
                if i + 1 < len && i < subRoots.count {
                    result += try vm.toJSString(vm.tempRoot(at: subRoots[i]))
                }
            }
            return try vm.allocString(result)
        }, name: "raw", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "at", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.at called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let units = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let rel = extraBoundedInt(idxD, min: -units.count - 1, max: units.count)
            let k = rel >= 0 ? rel : units.count + rel
            guard k >= 0 && k < units.count else { return .undefined }
            return try vm.allocStringFromUTF16Slice(units, start: k, end: k + 1)
        }, name: "at", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("at")), CH_NATIVE_FAST_STR_AT)

        try defineBuiltin(strProtoVal, name: "codePointAt", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.codePointAt called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            if vm.isAsciiString(vm.tempRoot(at: mark)) {
                // ASCII strings have no surrogates and index by byte (see charCodeAt).
                let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
                guard let bytes = vm.readStringBytes(vm.tempRoot(at: mark)) else { return .undefined }
                let idx = extraBoundedInt(idxD, min: -1, max: bytes.count)
                guard idx >= 0 && idx < bytes.count else { return .undefined }
                return .number(Double(bytes[idx]))
            }
            let units = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let idx = extraBoundedInt(idxD, min: -1, max: units.count)
            guard idx >= 0 && idx < units.count else { return .undefined }
            let first = units[idx]
            if first >= 0xD800 && first <= 0xDBFF && idx + 1 < units.count {
                let second = units[idx + 1]
                if second >= 0xDC00 && second <= 0xDFFF {
                    let cp = ((UInt32(first) - 0xD800) << 10) + (UInt32(second) - 0xDC00) + 0x10000
                    return .number(Double(cp))
                }
            }
            return .number(Double(first))
        }, name: "codePointAt", length: 1), attrs: .builtinMethod)

        func padString(_ vm: JSVM, _ thisVal: JSValue, _ args: UnsafeBufferPointer<JSValue>, isStart: Bool) throws -> JSValue {
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.pad called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let sVal = try vm.toJSStringValue(vm.tempRoot(at: mark))
            let sIdx = vm.pushTempRoot(sVal)
            let sUnits = vm.readStringUTF16(vm.tempRoot(at: sIdx))
            let sLen = sUnits.count
            let maxLenD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let maxLen = extraBoundedInt(maxLenD, min: 0, max: 1 << 22)
            if maxLen <= sLen { return vm.tempRoot(at: sIdx) }
            let fUnits: [UInt16]
            if a1 < 0 || vm.tempRoot(at: a1).isUndefined {
                fUnits = [0x20]
            } else {
                fUnits = try vm.toJSStringUTF16(vm.tempRoot(at: a1))
            }
            if fUnits.isEmpty { return vm.tempRoot(at: sIdx) }
            let padNeeded = maxLen - sLen
            var out: [UInt16] = []
            out.reserveCapacity(maxLen)
            if isStart {
                for i in 0..<padNeeded { out.append(fUnits[i % fUnits.count]) }
                out.append(contentsOf: sUnits)
            } else {
                out.append(contentsOf: sUnits)
                for i in 0..<padNeeded { out.append(fUnits[i % fUnits.count]) }
            }
            return try vm.allocStringFromUTF16Slice(out, start: 0, end: out.count)
        }

        let padStartFn = try registerNativeFunction({ vm, thisVal, args in
            try padString(vm, thisVal, args, isStart: true)
        }, name: "padStart", length: 1)
        try defineBuiltin(strProtoVal, name: "padStart", value: padStartFn, attrs: .builtinMethod)
        setNativeFastKind(padStartFn, CH_NATIVE_FAST_STR_PAD_START)
        let padEndFn = try registerNativeFunction({ vm, thisVal, args in
            try padString(vm, thisVal, args, isStart: false)
        }, name: "padEnd", length: 1)
        try defineBuiltin(strProtoVal, name: "padEnd", value: padEndFn, attrs: .builtinMethod)
        setNativeFastKind(padEndFn, CH_NATIVE_FAST_STR_PAD_END)

        let trimStartFn = try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.trimStart called on null or undefined") }
            return try vm.allocString(JSVM.trimJSWhitespaceStart(try vm.toJSString(thisVal)))
        }, name: "trimStart", length: 0)
        let trimEndFn = try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.trimEnd called on null or undefined") }
            return try vm.allocString(JSVM.trimJSWhitespaceEnd(try vm.toJSString(thisVal)))
        }, name: "trimEnd", length: 0)
        try defineBuiltin(strProtoVal, name: "trimStart", value: trimStartFn, attrs: .builtinMethod)
        try defineBuiltin(strProtoVal, name: "trimLeft", value: trimStartFn, attrs: .builtinMethod)
        try defineBuiltin(strProtoVal, name: "trimEnd", value: trimEndFn, attrs: .builtinMethod)
        try defineBuiltin(strProtoVal, name: "trimRight", value: trimEndFn, attrs: .builtinMethod)
        setNativeFastKind(trimStartFn, CH_NATIVE_FAST_STR_TRIM_START)
        setNativeFastKind(trimEndFn, CH_NATIVE_FAST_STR_TRIM_END)

        try defineBuiltin(strProtoVal, name: "normalize", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.normalize called on null or undefined") }
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let form = (a0 < 0 || vm.tempRoot(at: a0).isUndefined) ? "NFC" : try vm.toJSString(vm.tempRoot(at: a0))
            switch form {
            case "NFC": return try vm.allocString(s.precomposedStringWithCanonicalMapping)
            case "NFD": return try vm.allocString(s.decomposedStringWithCanonicalMapping)
            case "NFKC": return try vm.allocString(s.precomposedStringWithCompatibilityMapping)
            case "NFKD": return try vm.allocString(s.decomposedStringWithCompatibilityMapping)
            default: throw VMError.jsException("RangeError: The normalization form should be one of NFC, NFD, NFKC, NFKD.")
            }
        }, name: "normalize", length: 0), attrs: .builtinMethod)

        let replaceAllFn = try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.replaceAll called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            if a0 >= 0 {
                let sv = vm.tempRoot(at: a0)
                if sv.isObject || sv.isClosure {
                    if try vm.isRegExpThrowing(sv) {
                        let flagsVal = try vm.getPropertyThrowing(vm.tempRoot(at: a0), atomId: vm.internAtom("flags"))
                        if flagsVal.isNull || flagsVal.isUndefined {
                            throw VMError.jsException("TypeError: String.prototype.replaceAll called with a non-global RegExp argument")
                        }
                        let flg = try vm.toJSString(flagsVal)
                        if !flg.contains("g") {
                            throw VMError.jsException("TypeError: String.prototype.replaceAll called with a non-global RegExp argument")
                        }
                    }
                    if let replacer = try vm.getMethodThrowing(vm.tempRoot(at: a0), atomId: vm.internAtom(JSVM.symReplace)) {
                        let rIdx = vm.pushTempRoot(replacer)
                        let repArg = a1 >= 0 ? vm.tempRoot(at: a1) : .undefined
                        return try vm.call(vm.tempRoot(at: rIdx), thisVal: vm.tempRoot(at: a0), args: [vm.tempRoot(at: mark), repArg])
                    }
                }
            }

            let sVal = try vm.toJSStringValue(vm.tempRoot(at: mark))
            let sIdx = vm.pushTempRoot(sVal)
            let searchVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let searchIdx = vm.pushTempRoot(searchVal)
            let repArg = a1 >= 0 ? vm.tempRoot(at: a1) : .undefined
            let isFunctional = vm.isCallable(repArg)
            var repTemplateUnits: [UInt16] = []
            if !isFunctional {
                repTemplateUnits = try vm.toJSStringUTF16(repArg)
            }

            let sUnits = vm.readStringUTF16(vm.tempRoot(at: sIdx))
            let searchUnits = vm.readStringUTF16(vm.tempRoot(at: searchIdx))
            let sLen = sUnits.count
            let searchLen = searchUnits.count

            var matchPositions: [Int] = []
            if searchLen == 0 {
                matchPositions.reserveCapacity(sLen + 1)
                for i in 0...sLen { matchPositions.append(i) }
            } else if searchLen <= sLen {
                var pos = 0
                while pos + searchLen <= sLen {
                    var ok = true
                    for j in 0..<searchLen {
                        if sUnits[pos + j] != searchUnits[j] { ok = false; break }
                    }
                    if ok {
                        matchPositions.append(pos)
                        pos += searchLen
                    } else {
                        pos += 1
                    }
                }
            }
            if matchPositions.isEmpty { return vm.tempRoot(at: sIdx) }

            var out: [UInt16] = []
            out.reserveCapacity(sLen + matchPositions.count * 4)
            var endOfLastMatch = 0
            for pos in matchPositions {
                if pos > endOfLastMatch {
                    out.append(contentsOf: sUnits[endOfLastMatch..<pos])
                }
                let replacementUnits: [UInt16]
                if isFunctional {
                    let ret = try vm.call(vm.tempRoot(at: a1), thisVal: .undefined, args: [
                        vm.tempRoot(at: searchIdx),
                        .number(Double(pos)),
                        vm.tempRoot(at: sIdx),
                    ])
                    replacementUnits = try vm.toJSStringUTF16(ret)
                } else {
                    replacementUnits = try vm.getSubstitutionUTF16(
                        matched: searchUnits,
                        str: sUnits,
                        position: pos,
                        captures: [],
                        namedCaptures: .undefined,
                        template: repTemplateUnits
                    )
                }
                out.append(contentsOf: replacementUnits)
                endOfLastMatch = pos + searchLen
            }
            if endOfLastMatch < sLen {
                out.append(contentsOf: sUnits[endOfLastMatch..<sLen])
            }
            return try vm.allocStringFromUTF16Slice(out, start: 0, end: out.count)
        }, name: "replaceAll", length: 2)
        try defineBuiltin(strProtoVal, name: "replaceAll", value: replaceAllFn, attrs: .builtinMethod)
        setNativeFastKind(replaceAllFn, CH_NATIVE_FAST_STR_REPLACE_ALL)

        try defineBuiltin(strProtoVal, name: "match", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.match called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            if a0 >= 0 {
                let reArg = vm.tempRoot(at: a0)
                if reArg.isObject || reArg.isClosure {
                    if let matcher = try vm.getMethodThrowing(reArg, atomId: vm.internAtom(JSVM.symMatch)) {
                        let mIdx = vm.pushTempRoot(matcher)
                        return try vm.call(vm.tempRoot(at: mIdx), thisVal: vm.tempRoot(at: a0), args: [vm.tempRoot(at: mark)])
                    }
                }
            }
            let sVal = try vm.toJSStringValue(vm.tempRoot(at: mark))
            let sIdx = vm.pushTempRoot(sVal)
            let pat = (a0 < 0 || vm.tempRoot(at: a0).isUndefined) ? "" : try vm.toJSString(vm.tempRoot(at: a0))
            let rx = try vm.createRegExpObject(pattern: pat, flags: "")
            let rxIdx = vm.pushTempRoot(rx)
            let matchFn = try vm.getPropertyThrowing(vm.tempRoot(at: rxIdx), atomId: vm.internAtom(JSVM.symMatch))
            let fnIdx = vm.pushTempRoot(matchFn)
            return try vm.call(vm.tempRoot(at: fnIdx), thisVal: vm.tempRoot(at: rxIdx), args: [vm.tempRoot(at: sIdx)])
        }, name: "match", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "matchAll", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.matchAll called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            if a0 >= 0 {
                let reArg = vm.tempRoot(at: a0)
                if reArg.isObject || reArg.isClosure {
                    if try vm.isRegExpThrowing(reArg) {
                        let flagsVal = try vm.getPropertyThrowing(vm.tempRoot(at: a0), atomId: vm.internAtom("flags"))
                        if flagsVal.isNull || flagsVal.isUndefined {
                            throw VMError.jsException("TypeError: String.prototype.matchAll called with a non-global RegExp argument")
                        }
                        let flg = try vm.toJSString(flagsVal)
                        if !flg.contains("g") {
                            throw VMError.jsException("TypeError: String.prototype.matchAll called with a non-global RegExp argument")
                        }
                    }
                    if let matcher = try vm.getMethodThrowing(vm.tempRoot(at: a0), atomId: vm.internAtom(JSVM.symMatchAll)) {
                        let mIdx = vm.pushTempRoot(matcher)
                        return try vm.call(vm.tempRoot(at: mIdx), thisVal: vm.tempRoot(at: a0), args: [vm.tempRoot(at: mark)])
                    }
                }
            }
            let sVal = try vm.toJSStringValue(vm.tempRoot(at: mark))
            let sIdx = vm.pushTempRoot(sVal)
            let pat = (a0 < 0 || vm.tempRoot(at: a0).isUndefined) ? "" : try vm.toJSString(vm.tempRoot(at: a0))
            let rx = try vm.createRegExpObject(pattern: pat, flags: "g")
            let rxIdx = vm.pushTempRoot(rx)
            let matchAllFn = try vm.getPropertyThrowing(vm.tempRoot(at: rxIdx), atomId: vm.internAtom(JSVM.symMatchAll))
            let fnIdx = vm.pushTempRoot(matchAllFn)
            return try vm.call(vm.tempRoot(at: fnIdx), thisVal: vm.tempRoot(at: rxIdx), args: [vm.tempRoot(at: sIdx)])
        }, name: "matchAll", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "search", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.search called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            if a0 >= 0 {
                let reArg = vm.tempRoot(at: a0)
                if reArg.isObject || reArg.isClosure {
                    if let searcher = try vm.getMethodThrowing(reArg, atomId: vm.internAtom(JSVM.symSearch)) {
                        let sIdx = vm.pushTempRoot(searcher)
                        return try vm.call(vm.tempRoot(at: sIdx), thisVal: vm.tempRoot(at: a0), args: [vm.tempRoot(at: mark)])
                    }
                }
            }
            let sVal = try vm.toJSStringValue(vm.tempRoot(at: mark))
            let sIdx = vm.pushTempRoot(sVal)
            let pat = (a0 < 0 || vm.tempRoot(at: a0).isUndefined) ? "" : try vm.toJSString(vm.tempRoot(at: a0))
            let rx = try vm.createRegExpObject(pattern: pat, flags: "")
            let rxIdx = vm.pushTempRoot(rx)
            let searchFn = try vm.getPropertyThrowing(vm.tempRoot(at: rxIdx), atomId: vm.internAtom(JSVM.symSearch))
            let fnIdx = vm.pushTempRoot(searchFn)
            return try vm.call(vm.tempRoot(at: fnIdx), thisVal: vm.tempRoot(at: rxIdx), args: [vm.tempRoot(at: sIdx)])
        }, name: "search", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "substr", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.substr called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let units = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            let size = units.count
            let startD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let start = extraResolveRelativeIndex(startD, length: size)
            let lenD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : Double(size)
            let count = min(extraBoundedInt(lenD, min: 0, max: size), size - start)
            if count <= 0 || start >= size { return try vm.allocString("") }
            return try vm.allocStringFromUTF16Slice(units, start: start, end: start + count)
        }, name: "substr", length: 2), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "toLocaleLowerCase", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.toLocaleLowerCase called on null or undefined") }
            let mark = vm.tempRoots.count
            let locIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            if locIdx < 0 || vm.tempRoot(at: locIdx).isUndefined {
                return try vm.allocString(JSVM.jsToLowerCase(s))
            }
            let out = try vm.intlToLocaleCase(s, localesVal: vm.tempRoot(at: locIdx), upper: false)
            return try vm.allocString(out)
        }, name: "toLocaleLowerCase", length: 0), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "toLocaleUpperCase", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.toLocaleUpperCase called on null or undefined") }
            let mark = vm.tempRoots.count
            let locIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            if locIdx < 0 || vm.tempRoot(at: locIdx).isUndefined {
                return try vm.allocString(s.uppercased())
            }
            let out = try vm.intlToLocaleCase(s, localesVal: vm.tempRoot(at: locIdx), upper: true)
            return try vm.allocString(out)
        }, name: "toLocaleUpperCase", length: 0), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "localeCompare", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.localeCompare called on null or undefined") }
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let a2 = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let a = try vm.toJSString(thisVal)
            let b = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let locVal = a1 >= 0 ? vm.tempRoot(at: a1) : .undefined
            let optVal = a2 >= 0 ? vm.tempRoot(at: a2) : .undefined
            let cmp = try vm.intlCompareStrings(a, b, localesVal: locVal, optionsVal: optVal)
            return .number(cmp)
        }, name: "localeCompare", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "isWellFormed", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.isWellFormed called on null or undefined") }
            let units = try vm.toJSStringUTF16(thisVal)
            var i = 0
            while i < units.count {
                let u = units[i]
                if u >= 0xD800 && u <= 0xDBFF {
                    if i + 1 >= units.count || units[i + 1] < 0xDC00 || units[i + 1] > 0xDFFF { return .bool(false) }
                    i += 2
                } else if u >= 0xDC00 && u <= 0xDFFF {
                    return .bool(false)
                } else {
                    i += 1
                }
            }
            return .bool(true)
        }, name: "isWellFormed", length: 0), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "toWellFormed", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.toWellFormed called on null or undefined") }
            var units = try vm.toJSStringUTF16(thisVal)
            var i = 0
            while i < units.count {
                let u = units[i]
                if u >= 0xD800 && u <= 0xDBFF {
                    if i + 1 < units.count && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF {
                        i += 2
                    } else {
                        units[i] = 0xFFFD
                        i += 1
                    }
                } else if u >= 0xDC00 && u <= 0xDFFF {
                    units[i] = 0xFFFD
                    i += 1
                } else {
                    i += 1
                }
            }
            return try vm.allocStringFromUTF16Slice(units, start: 0, end: units.count)
        }, name: "toWellFormed", length: 0), attrs: .builtinMethod)
    }

    // MARK: - Extended Number.prototype Methods

    private func installExtraNumberBuiltins() throws {
        let numProtoVal = JSValue.object(numberProto)
        func unwrapNum(_ vm: JSVM, _ thisVal: JSValue, _ method: String) throws -> Double {
            if let n = thisVal.asNumber { return n }
            if vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                if let n = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim)).asNumber { return n }
            }
            throw VMError.jsException("TypeError: Number.prototype.\(method) requires a number")
        }

        let toFixedFn = try registerNativeFunction({ vm, thisVal, args in
            let n = try unwrapNum(vm, thisVal, "toFixed")
            let dArg = args.isEmpty || args[0].isUndefined ? 0.0 : try vm.toNumberThrowing(args[0])
            let digits = extraBoundedInt(dArg, min: -1, max: 101)
            if digits < 0 || digits > 100 {
                throw VMError.jsException("RangeError: toFixed() digits argument must be between 0 and 100")
            }
            if !n.isFinite { return try vm.allocString(vm.toDisplayString(.number(n))) }
            if fabs(n) >= 1e21 { return try vm.allocString(vm.toDisplayString(.number(n))) }
            return try vm.allocString(String(format: "%.\(digits)f", n == 0.0 ? 0.0 : n))
        }, name: "toFixed", length: 1)
        setNativeFastKind(toFixedFn, CH_NATIVE_FAST_NUMBER_TO_FIXED)
        try defineBuiltin(numProtoVal, name: "toFixed", value: toFixedFn, attrs: .builtinMethod)

        try defineBuiltin(numProtoVal, name: "toExponential", value: try registerNativeFunction({ vm, thisVal, args in
            let n = try unwrapNum(vm, thisVal, "toExponential")
            let hasDigits = !args.isEmpty && !args[0].isUndefined
            let dArg = hasDigits ? try vm.toNumberThrowing(args[0]) : 0.0
            if !n.isFinite { return try vm.allocString(vm.toDisplayString(.number(n))) }
            let digits = extraBoundedInt(dArg, min: -1, max: 101)
            if hasDigits && (digits < 0 || digits > 100) {
                throw VMError.jsException("RangeError: toExponential() argument must be between 0 and 100")
            }
            if n == 0.0 {
                if !hasDigits || digits == 0 { return try vm.allocString("0e+0") }
                return try vm.allocString("0." + String(repeating: "0", count: digits) + "e+0")
            }
            let sign = n < 0 ? "-" : ""
            let mag = fabs(n)
            if !hasDigits {
                let (dStr, exp) = shortestDecimalDigits(mag: mag, displayStr: vm.toDisplayString(.number(mag)))
                let expSign = exp >= 0 ? "+" : ""
                if dStr.count == 1 {
                    return try vm.allocString("\(sign)\(dStr)e\(expSign)\(exp)")
                }
                return try vm.allocString("\(sign)\(dStr.first!).\(dStr.dropFirst())e\(expSign)\(exp)")
            }
            let (dArr, exp) = exactSignificantDigits(mag: mag, count: digits + 1)
            let dStr = String(dArr.map { Character(UnicodeScalar(48 + UInt32($0))!) })
            let expSign = exp >= 0 ? "+" : ""
            if digits == 0 {
                return try vm.allocString("\(sign)\(dStr)e\(expSign)\(exp)")
            }
            return try vm.allocString("\(sign)\(dStr.first!).\(dStr.dropFirst())e\(expSign)\(exp)")
        }, name: "toExponential", length: 1), attrs: .builtinMethod)

        try defineBuiltin(numProtoVal, name: "toPrecision", value: try registerNativeFunction({ vm, thisVal, args in
            let n = try unwrapNum(vm, thisVal, "toPrecision")
            if args.isEmpty || args[0].isUndefined {
                return try vm.allocString(vm.toDisplayString(.number(n)))
            }
            let pArg = try vm.toNumberThrowing(args[0])
            if !n.isFinite { return try vm.allocString(vm.toDisplayString(.number(n))) }
            let prec = extraBoundedInt(pArg, min: 0, max: 101)
            if prec < 1 || prec > 100 {
                throw VMError.jsException("RangeError: toPrecision() argument must be between 1 and 100")
            }
            if n == 0.0 {
                if prec == 1 { return try vm.allocString("0") }
                return try vm.allocString("0." + String(repeating: "0", count: prec - 1))
            }
            let sign = n < 0 ? "-" : ""
            let mag = fabs(n)
            let (dArr, exp) = exactSignificantDigits(mag: mag, count: prec)
            let dStr = String(dArr.map { Character(UnicodeScalar(48 + UInt32($0))!) })
            if exp < -6 || exp >= prec {
                let expSign = exp >= 0 ? "+" : ""
                if prec == 1 {
                    return try vm.allocString("\(sign)\(dStr)e\(expSign)\(exp)")
                }
                return try vm.allocString("\(sign)\(dStr.first!).\(dStr.dropFirst())e\(expSign)\(exp)")
            }
            if exp == prec - 1 {
                return try vm.allocString("\(sign)\(dStr)")
            }
            if exp >= 0 {
                let splitIdx = dStr.index(dStr.startIndex, offsetBy: exp + 1)
                return try vm.allocString("\(sign)\(dStr[..<splitIdx]).\(dStr[splitIdx...])")
            }
            return try vm.allocString("\(sign)0." + String(repeating: "0", count: -exp - 1) + dStr)
        }, name: "toPrecision", length: 1), attrs: .builtinMethod)

        try defineBuiltin(numProtoVal, name: "toLocaleString", value: try registerNativeFunction({ vm, thisVal, args in
            let n = try unwrapNum(vm, thisVal, "toLocaleString")
            let locVal = args.count > 0 ? args[0] : .undefined
            let optVal = args.count > 1 ? args[1] : .undefined
            let str = try vm.intlFormatNumber(.number(n), localesVal: locVal, optionsVal: optVal)
            return try vm.allocString(str)
        }, name: "toLocaleString", length: 0), attrs: .builtinMethod)
    }

    // MARK: - Date Built-in

    private func installDateBuiltin() throws {
        let dateProtoVal = JSValue.object(dateProto)
        let dateValAtom = internAtom(JSVM.dateValueAtomName)
        let (dateShapeId, datePrimSlot) = shapes.transitionAdd(from: shapes.rootShapeId, atomId: dateValAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true)
        self.dateShapeId = dateShapeId
        self.statePtr.pointee.dateShapeId = dateShapeId

        @inline(__always)
        func timeClip(_ t: Double) -> Double {
            if !t.isFinite || fabs(t) > 8.64e15 { return .nan }
            let tr = trunc(t)
            return tr == 0.0 ? 0.0 : tr
        }

        @inline(__always)
        func makeDateObj(_ vm: JSVM, ms: Double) throws -> JSValue {
            let clamped = timeClip(ms)
            let p = try vm.allocObjectCell(inlineCap: 4, proto: vm.dateProto)
            let mark = vm.pushTempRoot(.object(p))
            defer { vm.popTempRoots(to: mark) }
            vm.syncFromC()
            let sv = try vm.heap.packSmallValue(.number(clamped), roots: vm)
            let curPtr = vm.tempRoot(at: mark).asPtr!
            let raw = vm.heap.rawPtr(curPtr)
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = dateShapeId
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[Int(datePrimSlot)] = sv.raw
            vm.heap.writeBarrier(container: curPtr.raw, stored: sv)
            vm.syncToC()
            return vm.tempRoot(at: mark)
        }

        @inline(__always)
        func unwrapDateMs(_ vm: JSVM, _ thisVal: JSValue) throws -> Double {
            if thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull {
                let raw = vm.heap.rawPtr(ptr)
                let hdr = raw.load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_OBJECT {
                    if hdr.extra == dateShapeId {
                        let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                        if let n = vm.heap.unpackSmallValue(SmallValue(raw: slots[Int(datePrimSlot)])).asNumber {
                            return n
                        }
                    } else if let slot = vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: dateValAtom) {
                        if slot < hdr.aux {
                            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                            if let n = vm.heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)])).asNumber {
                                return n
                            }
                        } else {
                            let pv = vm.getProperty(thisVal, atomId: dateValAtom)
                            if let n = pv.asNumber { return n }
                        }
                    }
                }
            }
            throw VMError.jsException("TypeError: this is not a Date object.")
        }

        @inline(__always)
        func setDateMs(_ vm: JSVM, thisRootIdx: Int, ms: Double) throws -> Double {
            let clipped = timeClip(ms)
            vm.syncFromC()
            let sv = try vm.heap.packSmallValue(.number(clipped), roots: vm)
            let curVal = vm.tempRoot(at: thisRootIdx)
            guard let ptr = curVal.asPtr, !ptr.isNull else {
                vm.syncToC()
                return clipped
            }
            let raw = vm.heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            if hdr.extra == dateShapeId {
                let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[Int(datePrimSlot)] = sv.raw
                vm.heap.writeBarrier(container: ptr.raw, stored: sv)
                vm.syncToC()
                return clipped
            }
            if let slot = vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: dateValAtom), slot < hdr.aux {
                let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[Int(slot)] = sv.raw
                vm.heap.writeBarrier(container: ptr.raw, stored: sv)
                vm.syncToC()
                return clipped
            }
            vm.syncToC()
            try vm.defineOwnProperty(curVal, atomId: dateValAtom, value: .number(clipped), attrs: [.writable])
            return clipped
        }

        // Pure-integer Howard Hinnant Gregorian civil date <-> days since 1970-01-01
        @inline(__always)
        func daysFromCivil(year y0: Int64, month m0: Int64, day d: Int64) -> Int64 {
            let y = y0 - (m0 <= 2 ? 1 : 0)
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (m0 + (m0 > 2 ? -3 : 9)) + 2) / 5 + d - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            return era * 146097 + doe - 719468
        }

        @inline(__always)
        func civilFromDays(_ z: Int64) -> (year: Int64, month0: Int64, day: Int64) {
            let z1 = z + 719468
            let era = (z1 >= 0 ? z1 : z1 - 146096) / 146097
            let doe = z1 - era * 146097
            let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
            let y = yoe + era * 400
            let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
            let mp = (5 * doy + 2) / 153
            let d = doy - (153 * mp + 2) / 5 + 1
            let m1 = mp + (mp < 10 ? 3 : -9)
            let year = y + (m1 <= 2 ? 1 : 0)
            return (year, m1 - 1, d)
        }

        @inline(__always)
        func weekdayFromDays(_ z: Int64) -> Int64 {
            ((z + 4) % 7 + 7) % 7 // 0=Sun..6=Sat (1970-01-01 is Thu=4)
        }

        @inline(__always)
        func splitDayAndTime(_ t: Double) -> (dayNum: Int64, timeWithinDay: Int64) {
            guard t.isFinite && fabs(t) <= 8.7e15 else { return (0, 0) }
            let ti = Int64(trunc(t))
            let dayNum = ti >= 0 ? ti / 86_400_000 : (ti - 86_399_999) / 86_400_000
            let tod = ti - dayNum * 86_400_000
            return (dayNum, tod)
        }

        @inline(__always)
        func isLeapYear(_ y: Int64) -> Bool {
            (y % 4 == 0) && ((y % 100 != 0) || (y % 400 == 0))
        }

        func localOffsetMs(utcMs: Double) -> Double {
            guard utcMs.isFinite && fabs(utcMs) <= 8.7e15 else { return 0.0 }
            var queryMs = utcMs
            // For timestamps far outside POSIX range, map to an equivalent year (2000..2027)
            if fabs(utcMs) > 6.3e13 {
                let (dayNum, tod) = splitDayAndTime(utcMs)
                let (y, m0, d) = civilFromDays(dayNum)
                let leap = isLeapYear(y)
                let jan1Wd = weekdayFromDays(daysFromCivil(year: y, month: 1, day: 1))
                // Equivalent years in 2000..2027 matching (leap, jan1Wd)
                let nonLeapEquiv: [Int64] = [2017, 2018, 2019, 2014, 2015, 2021, 2022]
                let leapEquiv: [Int64] = [2012, 2024, 2008, 2020, 2004, 2016, 2000]
                let eqY = leap ? leapEquiv[Int(jan1Wd)] : nonLeapEquiv[Int(jan1Wd)]
                let eqDay = daysFromCivil(year: eqY, month: m0 + 1, day: d)
                queryMs = Double(eqDay) * 86_400_000.0 + Double(tod)
            }
            return Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: queryMs / 1000.0))) * 1000.0
        }

        @inline(__always)
        func localTime(_ utcMs: Double) -> Double {
            guard utcMs.isFinite else { return .nan }
            return utcMs + localOffsetMs(utcMs: utcMs)
        }

        @inline(__always)
        func utcFromLocal(_ localMs: Double) -> Double {
            guard localMs.isFinite && fabs(localMs) <= 8.7e15 else { return .nan }
            let off1 = localOffsetMs(utcMs: localMs)
            let guess = localMs - off1
            let off2 = localOffsetMs(utcMs: guess)
            return localMs - off2
        }

        @inline(__always)
        func makeTime(_ h: Double, _ m: Double, _ s: Double, _ ms: Double) -> Double {
            guard h.isFinite && m.isFinite && s.isFinite && ms.isFinite else { return .nan }
            return trunc(h) * 3_600_000.0 + trunc(m) * 60_000.0 + trunc(s) * 1_000.0 + trunc(ms)
        }

        @inline(__always)
        func makeDay(_ year: Double, _ month: Double, _ date: Double) -> Double {
            guard year.isFinite && month.isFinite && date.isFinite else { return .nan }
            let y = trunc(year)
            let m = trunc(month)
            let dt = trunc(date)
            let ym = y + floor(m / 12.0)
            guard ym.isFinite && fabs(ym) <= 1e7 else { return .nan }
            let mRem = m - floor(m / 12.0) * 12.0
            let mn = ((Int64(mRem) % 12) + 12) % 12
            let days = Double(daysFromCivil(year: Int64(ym), month: mn + 1, day: 1)) + dt - 1.0
            return days
        }

        @inline(__always)
        func makeDate(_ day: Double, _ time: Double) -> Double {
            guard day.isFinite && time.isFinite else { return .nan }
            return day * 86_400_000.0 + time
        }

        func makeCalendarMs(year: Double, month: Double, day: Double, hour: Double, min: Double, sec: Double, ms: Double, twoDigitYear: Bool) -> Double {
            guard year.isFinite && month.isFinite && day.isFinite && hour.isFinite && min.isFinite && sec.isFinite && ms.isFinite else {
                return .nan
            }
            var y = trunc(year)
            if twoDigitYear && y >= 0.0 && y <= 99.0 { y += 1900.0 }
            let d = makeDay(y, month, day)
            let t = makeTime(hour, min, sec, ms)
            return makeDate(d, t)
        }

        let dayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

        func pad4Year(_ y: Int64) -> String {
            if y < 0 {
                let ay = -y
                return ay < 10000 ? String(format: "-%04lld", ay) : "-\(ay)"
            }
            return y < 10000 ? String(format: "%04lld", y) : "\(y)"
        }

        func formatISO(_ ms: Double) -> String {
            let (dayNum, tod) = splitDayAndTime(ms)
            let (y, m0, d) = civilFromDays(dayNum)
            let h = tod / 3_600_000
            let mi = (tod / 60_000) % 60
            let s = (tod / 1_000) % 60
            let millis = tod % 1_000
            let yStr: String
            if y < 0 {
                yStr = String(format: "-%06lld", -y)
            } else if y > 9999 {
                yStr = String(format: "+%06lld", y)
            } else {
                yStr = String(format: "%04lld", y)
            }
            return "\(yStr)-\(String(format: "%02lld-%02lldT%02lld:%02lld:%02lld.%03lldZ", m0 + 1, d, h, mi, s, millis))"
        }

        func formatDateString(_ localMs: Double) -> String {
            let (dayNum, _) = splitDayAndTime(localMs)
            let (y, m0, d) = civilFromDays(dayNum)
            let wd = Int(weekdayFromDays(dayNum))
            return "\(dayNames[wd]) \(monthNames[Int(m0)]) \(String(format: "%02lld", d)) \(pad4Year(y))"
        }

        func formatTimeString(_ localMs: Double, offsetMs: Double) -> String {
            let (_, tod) = splitDayAndTime(localMs)
            let h = tod / 3_600_000
            let mi = (tod / 60_000) % 60
            let s = (tod / 1_000) % 60
            let totalMin = Int64(trunc(offsetMs / 60_000.0))
            let sign = totalMin < 0 ? "-" : "+"
            let absMin = abs(totalMin)
            let offH = absMin / 60
            let offM = absMin % 60
            return "\(String(format: "%02lld:%02lld:%02lld", h, mi, s)) GMT\(sign)\(String(format: "%02lld%02lld", offH, offM))"
        }

        func formatToString(_ utcMs: Double) -> String {
            guard utcMs.isFinite else { return "Invalid Date" }
            let off = localOffsetMs(utcMs: utcMs)
            let loc = utcMs + off
            return "\(formatDateString(loc)) \(formatTimeString(loc, offsetMs: off))"
        }

        func formatUTCString(_ utcMs: Double) -> String {
            guard utcMs.isFinite else { return "Invalid Date" }
            let (dayNum, tod) = splitDayAndTime(utcMs)
            let (y, m0, d) = civilFromDays(dayNum)
            let wd = Int(weekdayFromDays(dayNum))
            let h = tod / 3_600_000
            let mi = (tod / 60_000) % 60
            let s = (tod / 1_000) % 60
            return "\(dayNames[wd]), \(String(format: "%02lld", d)) \(monthNames[Int(m0)]) \(pad4Year(y)) \(String(format: "%02lld:%02lld:%02lld", h, mi, s)) GMT"
        }

        func parseMonthAbbr(_ s: Substring) -> Int64? {
            switch s.lowercased() {
            case "jan": return 1
            case "feb": return 2
            case "mar": return 3
            case "apr": return 4
            case "may": return 5
            case "jun": return 6
            case "jul": return 7
            case "aug": return 8
            case "sep": return 9
            case "oct": return 10
            case "nov": return 11
            case "dec": return 12
            default: return nil
            }
        }

        func parseLegacyDateString(_ trimmed: String) -> Double {
            // Strip parenthesized timezone name suffix, e.g. "(Central European Standard Time)"
            var s = trimmed
            if let parenIdx = s.firstIndex(of: "(") {
                s = String(s[..<parenIdx]).trimmingCharacters(in: .whitespaces)
            }
            let parts = s.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," })
            guard parts.count >= 3 else { return .nan }
            var i = 0
            let weekdays: Set<String> = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
            if weekdays.contains(parts[0].lowercased()) { i = 1 }
            guard i + 2 < parts.count else { return .nan }

            let year: Int64
            let month: Int64
            let day: Int64
            if let m = parseMonthAbbr(parts[i]), let d = Int64(parts[i + 1]), let y = Int64(parts[i + 2]) {
                // "Jan 01 1970 ..." (Date.prototype.toString / toDateString)
                month = m; day = d; year = y; i += 3
            } else if let d = Int64(parts[i]), let m = parseMonthAbbr(parts[i + 1]), let y = Int64(parts[i + 2]) {
                // "01 Jan 1970 ..." (RFC 2822 / Date.prototype.toUTCString)
                day = d; month = m; year = y; i += 3
            } else {
                return .nan
            }
            guard (1...31).contains(day) else { return .nan }

            var hh: Int64 = 0
            var mm: Int64 = 0
            var ss: Int64 = 0
            var hasTz = false
            var tzOffsetMs: Int64 = 0

            if i < parts.count {
                let tParts = parts[i].split(separator: ":")
                if tParts.count >= 2, let hVal = Int64(tParts[0]), let mVal = Int64(tParts[1]),
                   (0...24).contains(hVal), (0...59).contains(mVal) {
                    hh = hVal; mm = mVal
                    if tParts.count >= 3, let sVal = Int64(tParts[2]), (0...59).contains(sVal) {
                        ss = sVal
                    }
                    i += 1
                }
            }
            if i < parts.count {
                let tz = String(parts[i]).uppercased()
                if tz == "GMT" || tz == "UTC" || tz == "Z" {
                    hasTz = true; tzOffsetMs = 0
                } else if tz.hasPrefix("GMT+") || tz.hasPrefix("GMT-") || tz.hasPrefix("UTC+") || tz.hasPrefix("UTC-") {
                    let sign: Int64 = tz.contains("-") ? -1 : 1
                    let digits = tz.dropFirst(4).filter { $0.isNumber }
                    if digits.count == 4, let tzh = Int64(digits.prefix(2)), let tzm = Int64(digits.suffix(2)) {
                        hasTz = true; tzOffsetMs = sign * (tzh * 60 + tzm) * 60_000
                    } else if digits.count == 2, let tzh = Int64(digits) {
                        hasTz = true; tzOffsetMs = sign * tzh * 3_600_000
                    }
                } else if (tz.hasPrefix("+") || tz.hasPrefix("-")) && tz.count == 5,
                          let tzh = Int64(tz.dropFirst(1).prefix(2)), let tzm = Int64(tz.suffix(2)) {
                    let sign: Int64 = tz.hasPrefix("-") ? -1 : 1
                    hasTz = true; tzOffsetMs = sign * (tzh * 60 + tzm) * 60_000
                }
            }

            let days = daysFromCivil(year: year, month: month, day: day)
            let baseMs = Double(days) * 86_400_000.0 + Double((hh * 3600 + mm * 60 + ss) * 1000)
            if hasTz {
                return timeClip(baseMs - Double(tzOffsetMs))
            }
            return timeClip(utcFromLocal(baseMs))
        }

        func parseISODateCString(_ cstr: UnsafePointer<CChar>, count: Int) -> Double {
            var p = UnsafeRawPointer(cstr).assumingMemoryBound(to: UInt8.self)
            var len = count
            while len > 0 && (p[0] == 0x20 || p[0] == 0x09 || p[0] == 0x0A || p[0] == 0x0D) {
                p += 1; len -= 1
            }
            while len > 0 && (p[len - 1] == 0x20 || p[len - 1] == 0x09 || p[len - 1] == 0x0A || p[len - 1] == 0x0D) {
                len -= 1
            }
            guard len >= 4 else { return .nan }

            @inline(__always)
            func readDigits(_ idx: Int, _ count: Int) -> Int64? {
                guard idx + count <= len else { return nil }
                var v: Int64 = 0
                for k in 0..<count {
                    let b = p[idx + k]
                    guard b >= 0x30 && b <= 0x39 else { return nil }
                    v = v * 10 + Int64(b - 0x30)
                }
                return v
            }

            var idx = 0
            let year: Int64
            if p[0] == 0x2B || p[0] == 0x2D {
                let neg = (p[0] == 0x2D)
                guard let y6 = readDigits(1, 6) else { return .nan }
                if neg && y6 == 0 { return .nan }
                year = neg ? -y6 : y6
                idx = 7
            } else {
                guard let y4 = readDigits(0, 4) else { return .nan }
                year = y4
                idx = 4
            }

            var month: Int64 = 1
            var day: Int64 = 1
            if idx < len && p[idx] == 0x2D {
                guard let m = readDigits(idx + 1, 2), (1...12).contains(m) else { return .nan }
                month = m
                idx += 3
                if idx < len && p[idx] == 0x2D {
                    guard let d = readDigits(idx + 1, 2), (1...31).contains(d) else { return .nan }
                    day = d
                    idx += 3
                }
            }

            if idx == len {
                return timeClip(Double(daysFromCivil(year: year, month: month, day: day)) * 86_400_000.0)
            }

            guard p[idx] == 0x54 || p[idx] == 0x74 else { return .nan }
            idx += 1
            guard let hh = readDigits(idx, 2), idx + 2 < len, p[idx + 2] == 0x3A,
                  let mm = readDigits(idx + 3, 2),
                  (0...24).contains(hh), (0...59).contains(mm) else { return .nan }
            idx += 5

            var ss: Int64 = 0
            var ms: Int64 = 0
            if idx < len && p[idx] == 0x3A {
                guard let sVal = readDigits(idx + 1, 2), (0...59).contains(sVal) else { return .nan }
                ss = sVal
                idx += 3
                if idx < len && p[idx] == 0x2E {
                    idx += 1
                    var frac: Int64 = 0
                    var digits = 0
                    while idx < len && p[idx] >= 0x30 && p[idx] <= 0x39 {
                        if digits < 3 {
                            frac = frac * 10 + Int64(p[idx] - 0x30)
                            digits += 1
                        }
                        idx += 1
                    }
                    if digits == 0 { return .nan }
                    while digits < 3 { frac *= 10; digits += 1 }
                    ms = frac
                }
            }
            if hh == 24 && (mm != 0 || ss != 0 || ms != 0) { return .nan }

            if idx < len {
                var tzOffsetMs: Int64 = 0
                if p[idx] == 0x5A || p[idx] == 0x7A {
                    idx += 1
                } else if p[idx] == 0x2B || p[idx] == 0x2D {
                    let sign: Int64 = (p[idx] == 0x2D) ? -1 : 1
                    idx += 1
                    guard let tzh = readDigits(idx, 2), (0...23).contains(tzh) else { return .nan }
                    idx += 2
                    if idx < len && p[idx] == 0x3A { idx += 1 }
                    guard let tzm = readDigits(idx, 2), (0...59).contains(tzm) else { return .nan }
                    idx += 2
                    tzOffsetMs = sign * (tzh * 60 + tzm) * 60_000
                } else {
                    return .nan
                }
                guard idx == len else { return .nan }
                let days = daysFromCivil(year: year, month: month, day: day)
                let utcMs = Double(days) * 86_400_000.0 + Double((hh * 3600 + mm * 60 + ss) * 1000 + ms - tzOffsetMs)
                return timeClip(utcMs)
            }

            let days = daysFromCivil(year: year, month: month, day: day)
            let localMs = Double(days) * 86_400_000.0 + Double((hh * 3600 + mm * 60 + ss) * 1000 + ms)
            return timeClip(utcFromLocal(localMs))
        }

        // Fast zero-allocation ISO-8601 date string parser with legacy RFC 2822 / toString fallback
        func parseJSDateString(_ raw: String) -> Double {
            let count = raw.utf8.count
            guard count > 0 else { return .nan }
            let isoRes = raw.withCString { parseISODateCString($0, count: count) }
            if isoRes.isFinite { return isoRes }
            return parseLegacyDateString(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let dateCtor = try registerNativeFunction({ vm, _, _ in
            let nowMs = floor(Date().timeIntervalSince1970 * 1000.0)
            return try vm.allocString(formatToString(nowMs))
        }, name: "Date", length: 7, isConstructor: true, constructor: { vm, _, args in
            if args.isEmpty {
                return try makeDateObj(vm, ms: floor(Date().timeIntervalSince1970 * 1000.0))
            }
            if args.count == 1 {
                let v = args[0]
                if vm.isDateObject(v) {
                    let n = try unwrapDateMs(vm, v)
                    return try makeDateObj(vm, ms: n)
                }
                let prim = try vm.toPrimitiveThrowing(v, hint: .default)
                if prim.isString && !vm.isSymbolValue(prim), let s = vm.readString(prim) {
                    return try makeDateObj(vm, ms: parseJSDateString(s))
                }
                let n = try vm.toNumberThrowing(prim)
                return try makeDateObj(vm, ms: n)
            }
            let mark = vm.tempRoots.count
            var roots: [Int] = []
            for a in args { roots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let y = try vm.toNumberThrowing(vm.tempRoot(at: roots[0]))
            let m = try vm.toNumberThrowing(vm.tempRoot(at: roots[1]))
            let d = roots.count > 2 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[2])) : 1.0
            let h = roots.count > 3 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[3])) : 0.0
            let mi = roots.count > 4 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[4])) : 0.0
            let s = roots.count > 5 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[5])) : 0.0
            let ms = roots.count > 6 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[6])) : 0.0
            let localMs = makeCalendarMs(year: y, month: m, day: d, hour: h, min: mi, sec: s, ms: ms, twoDigitYear: true)
            return try makeDateObj(vm, ms: utcFromLocal(localMs))
        }, prototype: dateProto)

        try defineBuiltin(dateCtor, name: "now", value: try registerNativeFunction({ _, _, _ in
            .number(floor(Date().timeIntervalSince1970 * 1000.0))
        }, name: "now", length: 0), attrs: .builtinMethod)
        setNativeFastKind(getProperty(dateCtor, atomId: internAtom("now")), CH_NATIVE_FAST_DATE_NOW)
        try defineBuiltin(dateCtor, name: "UTC", value: try registerNativeFunction({ vm, _, args in
            if args.isEmpty { return .nan }
            let mark = vm.tempRoots.count
            var roots: [Int] = []
            for a in args { roots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let y = try vm.toNumberThrowing(vm.tempRoot(at: roots[0]))
            let m = roots.count > 1 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[1])) : 0.0
            let d = roots.count > 2 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[2])) : 1.0
            let h = roots.count > 3 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[3])) : 0.0
            let mi = roots.count > 4 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[4])) : 0.0
            let s = roots.count > 5 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[5])) : 0.0
            let ms = roots.count > 6 ? try vm.toNumberThrowing(vm.tempRoot(at: roots[6])) : 0.0
            return .number(timeClip(makeCalendarMs(year: y, month: m, day: d, hour: h, min: mi, sec: s, ms: ms, twoDigitYear: true)))
        }, name: "UTC", length: 7), attrs: .builtinMethod)
        try defineBuiltin(dateCtor, name: "parse", value: try registerNativeFunction({ vm, _, args in
            guard let a0 = args.first else { return .nan }
            let s = try vm.toJSString(a0)
            return .number(parseJSDateString(s))
        }, name: "parse", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(dateCtor, atomId: internAtom("parse")), CH_NATIVE_FAST_DATE_PARSE)
        self.defaultDateCtor = dateCtor
        self.statePtr.pointee.dateCtor = dateCtor.raw
        self.statePtr.pointee.dateProto = dateProto.raw

        try defineBuiltin(dateProtoVal, name: "constructor", value: dateCtor, attrs: .builtinMethod)

        // Getters (UTC & Local)
        let dateGetTimeFn = try registerNativeFunction({ vm, thisVal, _ in
            .number(try unwrapDateMs(vm, thisVal))
        }, name: "getTime", length: 0)
        setNativeFastKind(dateGetTimeFn, CH_NATIVE_FAST_DATE_GET_TIME)
        try defineBuiltin(dateProtoVal, name: "getTime", value: dateGetTimeFn, attrs: .builtinMethod)
        let dateValueOfFn = try registerNativeFunction({ vm, thisVal, _ in
            .number(try unwrapDateMs(vm, thisVal))
        }, name: "valueOf", length: 0)
        setNativeFastKind(dateValueOfFn, CH_NATIVE_FAST_DATE_GET_TIME)
        try defineBuiltin(dateProtoVal, name: "valueOf", value: dateValueOfFn, attrs: .builtinMethod)

        func addDateGetter(_ name: String, isUTC: Bool, extract: @escaping (Int64, Int64) -> Int64) throws {
            try defineBuiltin(dateProtoVal, name: name, value: try registerNativeFunction({ vm, thisVal, _ in
                let ms = try unwrapDateMs(vm, thisVal)
                guard ms.isFinite else { return .nan }
                let t = isUTC ? ms : localTime(ms)
                let (dayNum, tod) = splitDayAndTime(t)
                return .number(Double(extract(dayNum, tod)))
            }, name: name, length: 0), attrs: .builtinMethod)
        }

        try addDateGetter("getFullYear", isUTC: false) { dayNum, _ in civilFromDays(dayNum).year }
        try addDateGetter("getUTCFullYear", isUTC: true) { dayNum, _ in civilFromDays(dayNum).year }
        try addDateGetter("getYear", isUTC: false) { dayNum, _ in civilFromDays(dayNum).year - 1900 }
        try addDateGetter("getMonth", isUTC: false) { dayNum, _ in civilFromDays(dayNum).month0 }
        try addDateGetter("getUTCMonth", isUTC: true) { dayNum, _ in civilFromDays(dayNum).month0 }
        try addDateGetter("getDate", isUTC: false) { dayNum, _ in civilFromDays(dayNum).day }
        try addDateGetter("getUTCDate", isUTC: true) { dayNum, _ in civilFromDays(dayNum).day }
        try addDateGetter("getDay", isUTC: false) { dayNum, _ in weekdayFromDays(dayNum) }
        try addDateGetter("getUTCDay", isUTC: true) { dayNum, _ in weekdayFromDays(dayNum) }
        try addDateGetter("getHours", isUTC: false) { _, tod in tod / 3_600_000 }
        try addDateGetter("getUTCHours", isUTC: true) { _, tod in tod / 3_600_000 }
        try addDateGetter("getMinutes", isUTC: false) { _, tod in (tod / 60_000) % 60 }
        try addDateGetter("getUTCMinutes", isUTC: true) { _, tod in (tod / 60_000) % 60 }
        try addDateGetter("getSeconds", isUTC: false) { _, tod in (tod / 1_000) % 60 }
        try addDateGetter("getUTCSeconds", isUTC: true) { _, tod in (tod / 1_000) % 60 }
        try addDateGetter("getMilliseconds", isUTC: false) { _, tod in tod % 1_000 }
        try addDateGetter("getUTCMilliseconds", isUTC: true) { _, tod in tod % 1_000 }

        try defineBuiltin(dateProtoVal, name: "getTimezoneOffset", value: try registerNativeFunction({ vm, thisVal, _ in
            let ms = try unwrapDateMs(vm, thisVal)
            guard ms.isFinite else { return .nan }
            let offMin = -localOffsetMs(utcMs: ms) / 60_000.0
            return .number(offMin == 0.0 ? 0.0 : offMin)
        }, name: "getTimezoneOffset", length: 0), attrs: .builtinMethod)

        // Setters (UTC & Local)
        try defineBuiltin(dateProtoVal, name: "setTime", value: try registerNativeFunction({ vm, thisVal, args in
            _ = try unwrapDateMs(vm, thisVal)
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let t = args.isEmpty ? Double.nan : try vm.toNumberThrowing(args[0])
            return .number(try setDateMs(vm, thisRootIdx: mark, ms: t))
        }, name: "setTime", length: 1), attrs: .builtinMethod)

        func installTimeSetter(_ name: String, length: Int, isUTC: Bool, firstField: Int) throws {
            // firstField: 0=hour, 1=min, 2=sec, 3=ms
            try defineBuiltin(dateProtoVal, name: name, value: try registerNativeFunction({ vm, thisVal, args in
                let rawMs = try unwrapDateMs(vm, thisVal)
                let mark = vm.pushTempRoot(thisVal)
                var argRoots: [Int] = []
                let maxTake = 4 - firstField
                for k in 0..<min(args.count, maxTake) { argRoots.append(vm.pushTempRoot(args[k])) }
                defer { vm.popTempRoots(to: mark) }

                var nums: [Double] = []
                nums.reserveCapacity(maxTake)
                if argRoots.isEmpty {
                    nums.append(.nan)
                } else {
                    for r in argRoots {
                        nums.append(try vm.toNumberThrowing(vm.tempRoot(at: r)))
                    }
                }
                guard rawMs.isFinite else {
                    return .nan
                }
                let t = isUTC ? rawMs : localTime(rawMs)
                let (dayNum, tod) = splitDayAndTime(t)
                var f: [Double] = [
                    Double(tod / 3_600_000),
                    Double((tod / 60_000) % 60),
                    Double((tod / 1_000) % 60),
                    Double(tod % 1_000),
                ]
                for (offset, val) in nums.enumerated() {
                    f[firstField + offset] = val
                }
                let newT = makeDate(Double(dayNum), makeTime(f[0], f[1], f[2], f[3]))
                let outMs = isUTC ? newT : utcFromLocal(newT)
                return .number(try setDateMs(vm, thisRootIdx: mark, ms: outMs))
            }, name: name, length: length), attrs: .builtinMethod)
        }

        try installTimeSetter("setMilliseconds", length: 1, isUTC: false, firstField: 3)
        try installTimeSetter("setUTCMilliseconds", length: 1, isUTC: true, firstField: 3)
        try installTimeSetter("setSeconds", length: 2, isUTC: false, firstField: 2)
        try installTimeSetter("setUTCSeconds", length: 2, isUTC: true, firstField: 2)
        try installTimeSetter("setMinutes", length: 3, isUTC: false, firstField: 1)
        try installTimeSetter("setUTCMinutes", length: 3, isUTC: true, firstField: 1)
        try installTimeSetter("setHours", length: 4, isUTC: false, firstField: 0)
        try installTimeSetter("setUTCHours", length: 4, isUTC: true, firstField: 0)

        func installDateSetter(_ name: String, length: Int, isUTC: Bool, firstField: Int, allowNaNBase: Bool) throws {
            // firstField: 0=year, 1=month, 2=date
            try defineBuiltin(dateProtoVal, name: name, value: try registerNativeFunction({ vm, thisVal, args in
                let rawMs = try unwrapDateMs(vm, thisVal)
                let mark = vm.pushTempRoot(thisVal)
                var argRoots: [Int] = []
                let maxTake = 3 - firstField
                for k in 0..<min(args.count, maxTake) { argRoots.append(vm.pushTempRoot(args[k])) }
                defer { vm.popTempRoots(to: mark) }

                var nums: [Double] = []
                nums.reserveCapacity(maxTake)
                if argRoots.isEmpty {
                    nums.append(.nan)
                } else {
                    for r in argRoots {
                        nums.append(try vm.toNumberThrowing(vm.tempRoot(at: r)))
                    }
                }
                let t: Double
                if !rawMs.isFinite {
                    if !allowNaNBase {
                        return .nan
                    }
                    t = 0.0
                } else {
                    t = isUTC ? rawMs : localTime(rawMs)
                }
                let (dayNum, tod) = splitDayAndTime(t)
                let (cy, cm0, cd) = civilFromDays(dayNum)
                var f: [Double] = [Double(cy), Double(cm0), Double(cd)]
                for (offset, val) in nums.enumerated() {
                    f[firstField + offset] = val
                }
                let newT = makeDate(makeDay(f[0], f[1], f[2]), Double(tod))
                let outMs = isUTC ? newT : utcFromLocal(newT)
                return .number(try setDateMs(vm, thisRootIdx: mark, ms: outMs))
            }, name: name, length: length), attrs: .builtinMethod)
        }

        try installDateSetter("setDate", length: 1, isUTC: false, firstField: 2, allowNaNBase: false)
        try installDateSetter("setUTCDate", length: 1, isUTC: true, firstField: 2, allowNaNBase: false)
        try installDateSetter("setMonth", length: 2, isUTC: false, firstField: 1, allowNaNBase: false)
        try installDateSetter("setUTCMonth", length: 2, isUTC: true, firstField: 1, allowNaNBase: false)
        try installDateSetter("setFullYear", length: 3, isUTC: false, firstField: 0, allowNaNBase: true)
        try installDateSetter("setUTCFullYear", length: 3, isUTC: true, firstField: 0, allowNaNBase: true)

        try defineBuiltin(dateProtoVal, name: "setYear", value: try registerNativeFunction({ vm, thisVal, args in
            let rawMs = try unwrapDateMs(vm, thisVal)
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let yNum = args.isEmpty ? Double.nan : try vm.toNumberThrowing(args[0])
            if yNum.isNaN {
                return .number(try setDateMs(vm, thisRootIdx: mark, ms: .nan))
            }
            let t = rawMs.isFinite ? localTime(rawMs) : 0.0
            let (dayNum, tod) = splitDayAndTime(t)
            let (_, cm0, cd) = civilFromDays(dayNum)
            var y = trunc(yNum)
            if y >= 0.0 && y <= 99.0 { y += 1900.0 }
            let newT = makeDate(makeDay(y, Double(cm0), Double(cd)), Double(tod))
            return .number(try setDateMs(vm, thisRootIdx: mark, ms: utcFromLocal(newT)))
        }, name: "setYear", length: 1), attrs: .builtinMethod)

        // Formatters
        try defineBuiltin(dateProtoVal, name: "toISOString", value: try registerNativeFunction({ vm, thisVal, _ in
            let ms = try unwrapDateMs(vm, thisVal)
            guard ms.isFinite else { throw VMError.jsException("RangeError: Invalid time value") }
            return try vm.allocString(formatISO(ms))
        }, name: "toISOString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toJSON", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let tv = try vm.toPrimitiveThrowing(vm.tempRoot(at: mark), hint: .number)
            if let n = tv.asNumber, !n.isFinite { return .null }
            let toISO = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("toISOString"))
            return try vm.call(toISO, thisVal: vm.tempRoot(at: mark), args: [])
        }, name: "toJSON", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toString", value: try registerNativeFunction({ vm, thisVal, _ in
            let ms = try unwrapDateMs(vm, thisVal)
            return try vm.allocString(formatToString(ms))
        }, name: "toString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toDateString", value: try registerNativeFunction({ vm, thisVal, _ in
            let ms = try unwrapDateMs(vm, thisVal)
            guard ms.isFinite else { return try vm.allocString("Invalid Date") }
            return try vm.allocString(formatDateString(localTime(ms)))
        }, name: "toDateString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toTimeString", value: try registerNativeFunction({ vm, thisVal, _ in
            let ms = try unwrapDateMs(vm, thisVal)
            guard ms.isFinite else { return try vm.allocString("Invalid Date") }
            let off = localOffsetMs(utcMs: ms)
            return try vm.allocString(formatTimeString(ms + off, offsetMs: off))
        }, name: "toTimeString", length: 0), attrs: .builtinMethod)
        let toUTCStringFn = try registerNativeFunction({ vm, thisVal, _ in
            let ms = try unwrapDateMs(vm, thisVal)
            return try vm.allocString(formatUTCString(ms))
        }, name: "toUTCString", length: 0)
        try defineBuiltin(dateProtoVal, name: "toUTCString", value: toUTCStringFn, attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toGMTString", value: toUTCStringFn, attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toLocaleString", value: try registerNativeFunction({ vm, thisVal, args in
            let ms = try unwrapDateMs(vm, thisVal)
            let locVal = args.count > 0 ? args[0] : .undefined
            let optVal = args.count > 1 ? args[1] : .undefined
            return try vm.allocString(try vm.intlFormatDate(ms: ms, localesVal: locVal, optionsVal: optVal, required: "any", defaults: "all"))
        }, name: "toLocaleString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toLocaleDateString", value: try registerNativeFunction({ vm, thisVal, args in
            let ms = try unwrapDateMs(vm, thisVal)
            let locVal = args.count > 0 ? args[0] : .undefined
            let optVal = args.count > 1 ? args[1] : .undefined
            return try vm.allocString(try vm.intlFormatDate(ms: ms, localesVal: locVal, optionsVal: optVal, required: "date", defaults: "date"))
        }, name: "toLocaleDateString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toLocaleTimeString", value: try registerNativeFunction({ vm, thisVal, args in
            let ms = try unwrapDateMs(vm, thisVal)
            let locVal = args.count > 0 ? args[0] : .undefined
            let optVal = args.count > 1 ? args[1] : .undefined
            return try vm.allocString(try vm.intlFormatDate(ms: ms, localesVal: locVal, optionsVal: optVal, required: "time", defaults: "time"))
        }, name: "toLocaleTimeString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: JSVM.symToPrimitive, value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Date.prototype[Symbol.toPrimitive] requires an object")
            }
            guard let first = args.first, first.isString && !vm.isSymbolValue(first), let hint = vm.readString(first) else {
                throw VMError.jsException("TypeError: Invalid hint")
            }
            let order: [String]
            if hint == "string" || hint == "default" {
                order = ["toString", "valueOf"]
            } else if hint == "number" {
                order = ["valueOf", "toString"]
            } else {
                throw VMError.jsException("TypeError: Invalid hint")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            for m in order {
                let fn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(m))
                if vm.isCallable(fn) {
                    let res = try vm.call(fn, thisVal: vm.tempRoot(at: mark), args: [])
                    if !res.isObject && !res.isClosure { return res }
                }
            }
            throw VMError.jsException("TypeError: Cannot convert object to primitive value")
        }, name: "[Symbol.toPrimitive]", length: 1), attrs: [.configurable])

        try defineBuiltin(.object(globalObject), name: "Date", value: dateCtor, attrs: .builtinMethod)
    }
}

private func extraBoundedInt(_ d: Double, min minVal: Int, max maxVal: Int) -> Int {
    if d.isNaN { return 0 }
    if !d.isFinite { return d < 0 ? minVal : maxVal }
    let t = trunc(d)
    if t <= Double(minVal) { return minVal }
    if t >= Double(maxVal) { return maxVal }
    return Int(t)
}

private func extraResolveRelativeIndex(_ d: Double, length: Int) -> Int {
    if d.isNaN { return 0 }
    if !d.isFinite { return d < 0 ? 0 : length }
    let t = trunc(d)
    if t < 0 {
        let shifted = Double(length) + t
        return shifted <= 0 ? 0 : Int(shifted)
    }
    return t >= Double(length) ? length : Int(t)
}

/// Exact unsigned big-integer arithmetic (base 2^32, little-endian limbs) for ES Number formatting.
private struct DecimalBigInt {
    var limbs: [UInt32]

    init(_ v: UInt64) {
        if v == 0 { limbs = [] }
        else if v <= UInt64(UInt32.max) { limbs = [UInt32(v)] }
        else { limbs = [UInt32(truncatingIfNeeded: v), UInt32(v >> 32)] }
    }

    mutating func trim() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    mutating func mulSmall(_ m: UInt32) {
        if limbs.isEmpty || m == 1 { return }
        if m == 0 { limbs = []; return }
        var carry: UInt64 = 0
        let m64 = UInt64(m)
        for i in 0..<limbs.count {
            let prod = UInt64(limbs[i]) * m64 + carry
            limbs[i] = UInt32(truncatingIfNeeded: prod)
            carry = prod >> 32
        }
        if carry != 0 { limbs.append(UInt32(carry)) }
    }

    mutating func shl(_ bits: Int) {
        if limbs.isEmpty || bits <= 0 { return }
        let wordShift = bits >> 5
        let bitShift = bits & 31
        if bitShift == 0 {
            limbs.insert(contentsOf: repeatElement(UInt32(0), count: wordShift), at: 0)
            return
        }
        var carry: UInt32 = 0
        for i in 0..<limbs.count {
            let v = limbs[i]
            limbs[i] = (v << bitShift) | carry
            carry = v >> (32 - bitShift)
        }
        if carry != 0 { limbs.append(carry) }
        if wordShift > 0 {
            limbs.insert(contentsOf: repeatElement(UInt32(0), count: wordShift), at: 0)
        }
    }

    mutating func mulPow5(_ exp: Int) {
        var rem = exp
        while rem >= 13 { mulSmall(1_220_703_125); rem -= 13 }
        var p: UInt32 = 1
        while rem > 0 { p &*= 5; rem -= 1 }
        if p > 1 { mulSmall(p) }
    }

    static func compare(_ a: DecimalBigInt, _ b: DecimalBigInt) -> Int {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count ? -1 : 1 }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) {
            if a.limbs[i] != b.limbs[i] { return a.limbs[i] < b.limbs[i] ? -1 : 1 }
        }
        return 0
    }

    mutating func subInPlace(_ b: DecimalBigInt) {
        var borrow: Int64 = 0
        for i in 0..<limbs.count {
            let av = Int64(limbs[i])
            let bv = i < b.limbs.count ? Int64(b.limbs[i]) : 0
            var diff = av - bv - borrow
            if diff < 0 {
                diff += (Int64(1) << 32)
                borrow = 1
            } else {
                borrow = 0
            }
            limbs[i] = UInt32(diff)
        }
        trim()
    }
}

private func shortestDecimalDigits(mag: Double, displayStr: String) -> (digits: String, exp: Int) {
    let s = displayStr.hasPrefix("-") ? String(displayStr.dropFirst()) : displayStr
    let parts = s.split(separator: "e", maxSplits: 1)
    let mantPart = String(parts[0])
    let baseExp = parts.count == 2 ? (Int(parts[1]) ?? 0) : 0
    var dotIdx = mantPart.count
    var rawDigits: [Character] = []
    rawDigits.reserveCapacity(mantPart.count)
    for (i, ch) in mantPart.enumerated() {
        if ch == "." { dotIdx = i }
        else { rawDigits.append(ch) }
    }
    var exp = dotIdx - 1 + baseExp
    var start = 0
    while start < rawDigits.count && rawDigits[start] == "0" {
        start += 1
        exp -= 1
    }
    var end = rawDigits.count
    while end > start + 1 && rawDigits[end - 1] == "0" {
        end -= 1
    }
    if start >= end { return ("0", 0) }
    return (String(rawDigits[start..<end]), exp)
}

private func exactSignificantDigits(mag: Double, count k: Int) -> (digits: [UInt8], exp: Int) {
    let bits = mag.bitPattern
    let rawExp = Int((bits >> 52) & 0x7FF)
    let frac = bits & ((UInt64(1) << 52) - 1)
    let mant: UInt64 = rawExp == 0 ? frac : ((UInt64(1) << 52) | frac)
    let binExp: Int = rawExp == 0 ? -1074 : (rawExp - 1075)

    var e = Int(floor(log10(mag)))
    let p2 = binExp - e
    let p5 = -e
    var num = DecimalBigInt(mant)
    var den = DecimalBigInt(1)
    if p2 >= 0 { num.shl(p2) } else { den.shl(-p2) }
    if p5 >= 0 { num.mulPow5(p5) } else { den.mulPow5(-p5) }

    while DecimalBigInt.compare(num, den) < 0 {
        num.mulSmall(10)
        e -= 1
    }
    var tenDen = den
    tenDen.mulSmall(10)
    while DecimalBigInt.compare(num, tenDen) >= 0 {
        den = tenDen
        tenDen.mulSmall(10)
        e += 1
    }

    var digits = [UInt8]()
    digits.reserveCapacity(k)
    for i in 0..<k {
        var d: UInt8 = 0
        while DecimalBigInt.compare(num, den) >= 0 {
            num.subInPlace(den)
            d += 1
        }
        digits.append(d)
        if i + 1 < k {
            num.mulSmall(10)
        }
    }
    // ES round-half-away-from-zero: round up when 2 * rem >= den
    num.shl(1)
    if DecimalBigInt.compare(num, den) >= 0 {
        var carry = true
        for i in stride(from: k - 1, through: 0, by: -1) {
            if digits[i] < 9 {
                digits[i] += 1
                carry = false
                break
            } else {
                digits[i] = 0
            }
        }
        if carry {
            e += 1
            digits = [UInt8](repeating: 0, count: k)
            digits[0] = 1
        }
    }
    return (digits, e)
}
