import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - GC-Tracked Collection Backings (Map, Set, WeakMap, WeakSet)

struct JSMapEntry {
    var key: JSValue
    var value: JSValue
    var alive: Bool
}

final class JSMapBacking {
    var ownerPtr: HeapPtr32
    var entries: [JSMapEntry]
    var liveCount: Int

    init(ownerPtr: HeapPtr32, entries: [JSMapEntry] = [], liveCount: Int = 0) {
        self.ownerPtr = ownerPtr
        self.entries = entries
        self.liveCount = liveCount
    }
}

struct JSSetEntry {
    var value: JSValue
    var alive: Bool
}

final class JSSetBacking {
    var ownerPtr: HeapPtr32
    var entries: [JSSetEntry]
    var liveCount: Int
    /// O(1) index for non-heap primitive values (canonicalized -0 -> +0 and canonical NaN -> entry index).
    var primIndex: [UInt64: Int] = [:]
    /// O(1) index for JS string values (String -> entry index).
    var strIndex: [String: Int] = [:]
    /// Indices into `entries` holding heap-allocated non-string values (objects, symbols, bigints).
    var heapIndices: [Int] = []

    init(ownerPtr: HeapPtr32, entries: [JSSetEntry] = [], liveCount: Int = 0) {
        self.ownerPtr = ownerPtr
        self.entries = entries
        self.liveCount = liveCount
    }
}

struct JSWeakMapEntry {
    var keyPtr: HeapPtr32
    var keyTag: UInt64
    var value: JSValue
}

struct JSWeakMapBacking {
    var ownerPtr: HeapPtr32
    var entries: [JSWeakMapEntry]
}

struct JSWeakSetEntry {
    var keyPtr: HeapPtr32
    var keyTag: UInt64
}

struct JSWeakSetBacking {
    var ownerPtr: HeapPtr32
    var entries: [JSWeakSetEntry]
}

// MARK: - Ephemeron Tracing & Weak Compaction for Collections

extension JSVM {
    func visitCollectionEphemerons(
        resolveAlive: (UInt32) -> UInt32?,
        visitValue: (inout JSValue) -> Void
    ) -> Bool {
        if mapBackings.isEmpty && setBackings.isEmpty && weakMapBackings.isEmpty && arrayExpandos.isEmpty {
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
                for i in 0..<backing.entries.count where backing.entries[i].alive {
                    visitValue(&backing.entries[i].key)
                    visitValue(&backing.entries[i].value)
                    visitedAny = true
                }
            }
        }
        if !setBackings.isEmpty {
            for (_, backing) in setBackings {
                guard resolveAlive(backing.ownerPtr.raw) != nil else { continue }
                for i in 0..<backing.entries.count where backing.entries[i].alive {
                    visitValue(&backing.entries[i].value)
                    visitedAny = true
                }
            }
        }
        if !weakMapBackings.isEmpty {
            for id in weakMapBackings.keys {
                guard var backing = weakMapBackings[id], resolveAlive(backing.ownerPtr.raw) != nil else { continue }
                for i in 0..<backing.entries.count {
                    if resolveAlive(backing.entries[i].keyPtr.raw) != nil {
                        visitValue(&backing.entries[i].value)
                        visitedAny = true
                    }
                }
                weakMapBackings[id] = backing
            }
        }
        return visitedAny
    }

    func updateCollectionWeakRefs(resolveAlive: (UInt32) -> UInt32?) {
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
                }
            }
            setBackings = next
        }
        if !weakMapBackings.isEmpty {
            var next: [UInt32: JSWeakMapBacking] = [:]
            next.reserveCapacity(weakMapBackings.count)
            for (id, var b) in weakMapBackings {
                if let newOwner = resolveAlive(b.ownerPtr.raw) {
                    b.ownerPtr = HeapPtr32(unchecked: newOwner)
                    var liveEntries: [JSWeakMapEntry] = []
                    liveEntries.reserveCapacity(b.entries.count)
                    for var e in b.entries {
                        if let newKey = resolveAlive(e.keyPtr.raw) {
                            e.keyPtr = HeapPtr32(unchecked: newKey)
                            liveEntries.append(e)
                        }
                    }
                    b.entries = liveEntries
                    next[id] = b
                }
            }
            weakMapBackings = next
        }
        if !weakSetBackings.isEmpty {
            var next: [UInt32: JSWeakSetBacking] = [:]
            next.reserveCapacity(weakSetBackings.count)
            for (id, var b) in weakSetBackings {
                if let newOwner = resolveAlive(b.ownerPtr.raw) {
                    b.ownerPtr = HeapPtr32(unchecked: newOwner)
                    var liveEntries: [JSWeakSetEntry] = []
                    liveEntries.reserveCapacity(b.entries.count)
                    for var e in b.entries {
                        if let newKey = resolveAlive(e.keyPtr.raw) {
                            e.keyPtr = HeapPtr32(unchecked: newKey)
                            liveEntries.append(e)
                        }
                    }
                    b.entries = liveEntries
                    next[id] = b
                }
            }
            weakSetBackings = next
        }
    }

    // MARK: - BigInt64 / BigUint64 TypedArray Element Access

    func readBigIntTypedArrayElement(_ taVal: JSValue, index: Int) throws -> JSValue {
        guard taVal.isObject, let ptr = taVal.asPtr, !ptr.isNull else { return .undefined }
        let ta = heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
        guard index >= 0 && index < Int(ta.header.extra), ta.buffer != 0 else { return .undefined }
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
        let ta = heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
        guard index >= 0 && index < Int(ta.header.extra), ta.buffer != 0 else { return }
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
        try installAllTypedArraysAndDataView()
        try installMapAndSetBuiltins()
        try installWeakCollectionsBuiltins()
        try installProxyBuiltin()
    }

    private func installAllTypedArraysAndDataView() throws {
        func safeTypedLength(_ vm: JSVM, _ arg: JSValue?) throws -> Int {
            guard let arg else { return 0 }
            let n = try vm.toNumberThrowing(arg)
            if n.isNaN || n == 0.0 { return 0 }
            if !n.isFinite || n < 0 || n > Double(1 << 26) {
                throw VMError.jsException("RangeError: Invalid typed array length")
            }
            return Int(trunc(n))
        }

        // ArrayBuffer.isView
        let abCtor = getGlobal("ArrayBuffer")
        try defineBuiltin(abCtor, name: "isView", value: try registerNativeFunction({ vm, _, args in
            guard let first = args.first, first.isObject, let ptr = first.asPtr, !ptr.isNull else {
                return .bool(false)
            }
            let k = UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
            return .bool(k == CH_CELL_TYPED_ARRAY || k == CH_CELL_DATA_VIEW)
        }, name: "isView", length: 1), attrs: .builtinMethod)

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

        func constructTypedArray(_ vm: JSVM, kind: UInt16, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
            let elemSize = Int(ch_typed_array_elem_size(kind))
            guard let first = args.first, !first.isUndefined else {
                return try vm.allocTypedArray(kind: kind, length: 0).typedArray
            }
            if first.isObject, let ptr = first.asPtr, !ptr.isNull {
                let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER {
                    let mark = vm.pushTempRoot(first)
                    let offIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
                    let lenIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
                    defer { vm.popTempRoots(to: mark) }
                    let ab0 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
                    if (ab0.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                        throw VMError.jsException("TypeError: Cannot construct TypedArray on a detached ArrayBuffer")
                    }
                    let totalBytes = Int(ab0.header.extra)
                    let byteOffset = (offIdx >= 0 && !vm.tempRoot(at: offIdx).isUndefined) ? try safeTypedLength(vm, vm.tempRoot(at: offIdx)) : 0
                    guard byteOffset % elemSize == 0 && byteOffset <= totalBytes else {
                        throw VMError.jsException("RangeError: Invalid typed array byteOffset")
                    }
                    let count: Int
                    if lenIdx >= 0 && !vm.tempRoot(at: lenIdx).isUndefined {
                        count = try safeTypedLength(vm, vm.tempRoot(at: lenIdx))
                        guard byteOffset + count * elemSize <= totalBytes else {
                            throw VMError.jsException("RangeError: Invalid typed array length")
                        }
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
                        flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                        aux: kind,
                        extra: UInt32(count)
                    )
                    ta.pointee.buffer = movedAb.raw
                    ta.pointee.byteOffset = UInt32(byteOffset)
                    vm.heap.writeBarrier(container: taPtr.raw, stored: .object(movedAb))
                    return .object(taPtr)
                }
                if UInt32(hdr.kind) == CH_CELL_ARRAY || UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY || UInt32(hdr.kind) == CH_CELL_OBJECT {
                    let mark = vm.pushTempRoot(first)
                    defer { vm.popTempRoots(to: mark) }
                    let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
                    guard len >= 0 && len <= (1 << 26) else {
                        throw VMError.jsException("RangeError: Invalid typed array length")
                    }
                    let (taVal, abVal) = try vm.allocTypedArray(kind: kind, length: len)
                    let taIdx = vm.pushTempRoot(taVal)
                    let abIdx = vm.pushTempRoot(abVal)
                    let isBigIntTA = (UInt32(kind) == CH_TA_BIGINT64 || UInt32(kind) == CH_TA_BIGUINT64)
                    for i in 0..<len {
                        let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                        if isBigIntTA {
                            try vm.writeBigIntTypedArrayElement(vm.tempRoot(at: taIdx), index: i, value: elem)
                        } else {
                            let num = try vm.toNumberThrowing(elem)
                            guard let abPtr = vm.tempRoot(at: abIdx).asPtr,
                                  let data = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self).data else { continue }
                            writeNumericElem(data, kind: kind, index: i, num: num)
                        }
                    }
                    return vm.tempRoot(at: taIdx)
                }
            }
            let len = try safeTypedLength(vm, first)
            return try vm.allocTypedArray(kind: kind, length: len).typedArray
        }

        // Install all 11 TypedArray constructors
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
            let ctor = try registerNativeFunction({ vm, _, args in
                try constructTypedArray(vm, kind: spec.kind, args: args)
            }, name: spec.name, length: 3, isConstructor: true, prototype: spec.proto)
            try defineBuiltin(ctor, name: "BYTES_PER_ELEMENT", value: .number(elemSize), attrs: [])
            try defineBuiltin(.object(spec.proto), name: "constructor", value: ctor, attrs: .builtinMethod)
            try defineBuiltin(.object(spec.proto), name: "BYTES_PER_ELEMENT", value: .number(elemSize), attrs: [])
            try defineBuiltin(.object(globalObject), name: spec.name, value: ctor, attrs: .builtinMethod)
        }

        // %TypedArray%.prototype getters (byteLength, byteOffset, length, buffer, [Symbol.toStringTag])
        let taByteLengthGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.byteLength called on incompatible receiver")
            }
            let raw = vm.heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.byteLength called on incompatible receiver")
            }
            let ta = raw.load(as: ChTypedArrayCell.self)
            if ta.buffer != 0 {
                let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return .number(0) }
            }
            return .number(Double(hdr.extra * ch_typed_array_elem_size(hdr.aux)))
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
            let ta = raw.load(as: ChTypedArrayCell.self)
            if ta.buffer != 0 {
                let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return .number(0) }
            }
            return .number(Double(ta.byteOffset))
        }
        try defineAccessor(on: typedArrayProto, name: "byteOffset", getter: taByteOffsetGetter, setter: nil, getterValue: try registerNativeFunction(taByteOffsetGetter, name: "get byteOffset", length: 0), attrs: [.configurable])

        let taLengthGetter: NativeFunction = { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.length called on incompatible receiver")
            }
            let raw = vm.heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: Method get TypedArray.prototype.length called on incompatible receiver")
            }
            let ta = raw.load(as: ChTypedArrayCell.self)
            if ta.buffer != 0 {
                let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return .number(0) }
            }
            return .number(Double(hdr.extra))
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

        let taProtoVal = JSValue.object(typedArrayProto)
        try defineBuiltin(taProtoVal, name: "fill", value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else { return thisVal }
            let mark = vm.pushTempRoot(thisVal)
            let vIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let raw = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else { return vm.tempRoot(at: mark) }
            let len = Int(hdr.extra)
            let kind = hdr.aux
            if UInt32(kind) == CH_TA_BIGINT64 || UInt32(kind) == CH_TA_BIGUINT64 {
                let v = vIdx >= 0 ? vm.tempRoot(at: vIdx) : .undefined
                for i in 0..<len { try vm.writeBigIntTypedArrayElement(vm.tempRoot(at: mark), index: i, value: v) }
                return vm.tempRoot(at: mark)
            }
            let valNum = vIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: vIdx)) : 0.0
            let ta = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else { return vm.tempRoot(at: mark) }
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else { return vm.tempRoot(at: mark) }
            let base = data.advanced(by: Int(ta.byteOffset))
            if UInt32(kind) == CH_TA_UINT8 {
                memset(base, Int32(ch_f64_to_u32(valNum) & 0xff), len)
            } else {
                for i in 0..<len { writeNumericElem(base, kind: kind, index: i, num: valNum) }
            }
            return vm.tempRoot(at: mark)
        }, name: "fill", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "subarray", value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: TypedArray.prototype.subarray called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let bIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let eIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let ta0 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
            guard UInt32(ta0.header.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: TypedArray.prototype.subarray called on incompatible receiver")
            }
            let len = Int(ta0.header.extra)
            let kind = ta0.header.aux
            let elemSize = Int(ch_typed_array_elem_size(kind))
            func clampRel(_ d: Double) -> Int {
                if d.isNaN { return 0 }
                if !d.isFinite { return d < 0 ? 0 : len }
                let t = trunc(d)
                if t < 0 { return max(0, len + Int(t)) }
                return min(len, Int(t))
            }
            let begin = (bIdx >= 0 && !vm.tempRoot(at: bIdx).isUndefined) ? clampRel(try vm.toNumberThrowing(vm.tempRoot(at: bIdx))) : 0
            let end = (eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined) ? clampRel(try vm.toNumberThrowing(vm.tempRoot(at: eIdx))) : len
            let newLen = max(0, end - begin)
            let taCur = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
            let newByteOff = Int(taCur.byteOffset) + begin * elemSize
            let bufIdx = vm.pushTempRoot(.object(HeapPtr32(unchecked: taCur.buffer)))
            vm.syncFromC()
            let newPtr = try vm.heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: vm)
            vm.syncToC()
            let movedBuf = vm.tempRoot(at: bufIdx).asPtr!
            let isOld = !vm.heap.isInNursery(newPtr.raw)
            let dst = vm.heap.rawPtr(newPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
            dst.pointee.header = ChCellHeader(kind: UInt8(CH_CELL_TYPED_ARRAY), flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0, aux: kind, extra: UInt32(newLen))
            dst.pointee.buffer = movedBuf.raw
            dst.pointee.byteOffset = UInt32(newByteOff)
            vm.heap.writeBarrier(container: newPtr.raw, stored: .object(movedBuf))
            return .object(newPtr)
        }, name: "subarray", length: 2), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "set", value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull,
                  UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: TypedArray.prototype.set called on incompatible receiver")
            }
            guard let src = args.first else { return .undefined }
            let mark = vm.pushTempRoot(thisVal)
            let srcIdx = vm.pushTempRoot(src)
            let offIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let offset = (offIdx >= 0 && !vm.tempRoot(at: offIdx).isUndefined) ? try safeTypedLength(vm, vm.tempRoot(at: offIdx)) : 0
            let ta = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
            let dstLen = Int(ta.header.extra)
            let kind = ta.header.aux
            let srcLen = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: srcIdx))
            guard offset + srcLen <= dstLen else {
                throw VMError.jsException("RangeError: offset is out of bounds")
            }
            let isBigIntTA = (UInt32(kind) == CH_TA_BIGINT64 || UInt32(kind) == CH_TA_BIGUINT64)
            for i in 0..<srcLen {
                let elem = vm.getIndexedElement(vm.tempRoot(at: srcIdx), index: i)
                if isBigIntTA {
                    try vm.writeBigIntTypedArrayElement(vm.tempRoot(at: mark), index: offset + i, value: elem)
                } else {
                    let num = try vm.toNumberThrowing(elem)
                    let curTa = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
                    let ab = vm.heap.rawPtr(HeapPtr32(unchecked: curTa.buffer)).load(as: ChArrayBufferCell.self)
                    guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else {
                        throw VMError.jsException("TypeError: Cannot perform TypedArray.prototype.set on a detached ArrayBuffer")
                    }
                    writeNumericElem(data.advanced(by: Int(curTa.byteOffset)), kind: kind, index: offset + i, num: num)
                }
            }
            return .undefined
        }, name: "set", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "slice", value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: TypedArray.prototype.slice called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let eIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let ta0 = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
            guard UInt32(ta0.header.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: TypedArray.prototype.slice called on incompatible receiver")
            }
            let len = Int(ta0.header.extra)
            let kind = ta0.header.aux
            let elemSize = Int(ch_typed_array_elem_size(kind))
            func clampRel(_ d: Double) -> Int {
                if d.isNaN { return 0 }
                if !d.isFinite { return d < 0 ? 0 : len }
                let t = trunc(d)
                return t < 0 ? max(0, len + Int(t)) : min(len, Int(t))
            }
            let begin = (sIdx >= 0 && !vm.tempRoot(at: sIdx).isUndefined) ? clampRel(try vm.toNumberThrowing(vm.tempRoot(at: sIdx))) : 0
            let end = (eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined) ? clampRel(try vm.toNumberThrowing(vm.tempRoot(at: eIdx))) : len
            let count = max(0, end - begin)
            let (newTa, newAb) = try vm.allocTypedArray(kind: kind, length: count)
            if count > 0 {
                let srcTa = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChTypedArrayCell.self)
                let srcAb = vm.heap.rawPtr(HeapPtr32(unchecked: srcTa.buffer)).load(as: ChArrayBufferCell.self)
                let dstAb = vm.heap.rawPtr(newAb.asPtr!).load(as: ChArrayBufferCell.self)
                if let srcData = srcAb.data, let dstData = dstAb.data {
                    memcpy(dstData, srcData.advanced(by: Int(srcTa.byteOffset) + begin * elemSize), count * elemSize)
                }
            }
            return newTa
        }, name: "slice", length: 2), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "join", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let sep = (args.isEmpty || args[0].isUndefined) ? "," : try vm.toJSString(args[0])
            defer { vm.popTempRoots(to: mark) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            var parts: [String] = []
            parts.reserveCapacity(len)
            for i in 0..<len {
                let el = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                parts.append(vm.toDisplayString(el))
            }
            return try vm.allocString(parts.joined(separator: sep))
        }, name: "join", length: 1), attrs: .builtinMethod)

        try defineBuiltin(taProtoVal, name: "toString", value: getProperty(taProtoVal, atomId: internAtom("join")), attrs: .builtinMethod)

        // DataView constructor & prototype
        let dvCtor = try registerNativeFunction({ vm, _, args in
            guard let bufVal = args.first, bufVal.isObject, let bufPtr = bufVal.asPtr, !bufPtr.isNull,
                  UInt32(vm.heap.rawPtr(bufPtr).load(as: ChCellHeader.self).kind) == CH_CELL_ARRAY_BUFFER else {
                throw VMError.jsException("TypeError: First argument to DataView constructor must be an ArrayBuffer")
            }
            let mark = vm.pushTempRoot(bufVal)
            let offIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let lenIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let ab = vm.heap.rawPtr(vm.tempRoot(at: mark).asPtr!).load(as: ChArrayBufferCell.self)
            let totalBytes = Int(ab.header.extra)
            let byteOffset = (offIdx >= 0 && !vm.tempRoot(at: offIdx).isUndefined) ? try safeTypedLength(vm, vm.tempRoot(at: offIdx)) : 0
            guard byteOffset <= totalBytes else {
                throw VMError.jsException("RangeError: Start offset is outside the bounds of the buffer")
            }
            let byteLength: Int
            if lenIdx >= 0 && !vm.tempRoot(at: lenIdx).isUndefined {
                byteLength = try safeTypedLength(vm, vm.tempRoot(at: lenIdx))
                guard byteOffset + byteLength <= totalBytes else {
                    throw VMError.jsException("RangeError: Invalid DataView length")
                }
            } else {
                byteLength = totalBytes - byteOffset
            }
            vm.syncFromC()
            let dvPtr = try vm.heap.alloc(bytes: MemoryLayout<ChDataViewCell>.stride, roots: vm)
            vm.syncToC()
            let movedAb = vm.tempRoot(at: mark).asPtr!
            let isOld = !vm.heap.isInNursery(dvPtr.raw)
            let dv = vm.heap.rawPtr(dvPtr).assumingMemoryBound(to: ChDataViewCell.self)
            dv.pointee.header = ChCellHeader(kind: UInt8(CH_CELL_DATA_VIEW), flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0, aux: 0, extra: UInt32(byteLength))
            dv.pointee.buffer = movedAb.raw
            dv.pointee.byteOffset = UInt32(byteOffset)
            vm.heap.writeBarrier(container: dvPtr.raw, stored: .object(movedAb))
            return .object(dvPtr)
        }, name: "DataView", length: 1, isConstructor: true, prototype: dataViewProto)

        let dvProtoVal = JSValue.object(dataViewProto)
        try defineBuiltin(dvProtoVal, name: "constructor", value: dvCtor, attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: JSVM.symToStringTag, value: try allocString("DataView", oldGen: true), attrs: .builtinMeta)

        func dvResolve(_ vm: JSVM, _ thisVal: JSValue, byteOffset: Int, width: Int) throws -> UnsafeMutablePointer<UInt8> {
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: DataView method called on incompatible receiver")
            }
            let dv = vm.heap.rawPtr(ptr).load(as: ChDataViewCell.self)
            guard UInt32(dv.header.kind) == CH_CELL_DATA_VIEW, dv.buffer != 0 else {
                throw VMError.jsException("TypeError: DataView method called on incompatible receiver")
            }
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: dv.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else {
                throw VMError.jsException("TypeError: DataView has a detached ArrayBuffer")
            }
            guard byteOffset >= 0 && byteOffset + width <= Int(dv.header.extra) else {
                throw VMError.jsException("RangeError: Offset is outside the bounds of the DataView")
            }
            return data.advanced(by: Int(dv.byteOffset) + byteOffset)
        }

        try defineBuiltin(dvProtoVal, name: "getUint8", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            return .number(Double(try dvResolve(vm, tv, byteOffset: off, width: 1)[0]))
        }, name: "getUint8", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setUint8", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let v = args.count > 1 ? ch_f64_to_u32(try vm.toNumberThrowing(args[1])) : 0
            try dvResolve(vm, tv, byteOffset: off, width: 1)[0] = UInt8(truncatingIfNeeded: v)
            return .undefined
        }, name: "setUint8", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getInt8", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            return .number(Double(Int8(bitPattern: try dvResolve(vm, tv, byteOffset: off, width: 1)[0])))
        }, name: "getInt8", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setInt8", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let v = args.count > 1 ? ch_f64_to_i32(try vm.toNumberThrowing(args[1])) : 0
            try dvResolve(vm, tv, byteOffset: off, width: 1)[0] = UInt8(bitPattern: Int8(truncatingIfNeeded: v))
            return .undefined
        }, name: "setInt8", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getInt16", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let le = args.count > 1 && vm.isTruthy(args[1])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 2)
            var bits: UInt16 = 0; memcpy(&bits, p, 2)
            return .number(Double(Int16(bitPattern: le ? UInt16(littleEndian: bits) : UInt16(bigEndian: bits))))
        }, name: "getInt16", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setInt16", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let val = args.count > 1 ? Int16(truncatingIfNeeded: ch_f64_to_i32(try vm.toNumberThrowing(args[1]))) : 0
            let le = args.count > 2 && vm.isTruthy(args[2])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 2)
            var bits = le ? UInt16(bitPattern: val).littleEndian : UInt16(bitPattern: val).bigEndian
            memcpy(p, &bits, 2)
            return .undefined
        }, name: "setInt16", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getUint16", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let le = args.count > 1 && vm.isTruthy(args[1])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 2)
            var bits: UInt16 = 0; memcpy(&bits, p, 2)
            return .number(Double(le ? UInt16(littleEndian: bits) : UInt16(bigEndian: bits)))
        }, name: "getUint16", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setUint16", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let val = args.count > 1 ? UInt16(truncatingIfNeeded: ch_f64_to_u32(try vm.toNumberThrowing(args[1]))) : 0
            let le = args.count > 2 && vm.isTruthy(args[2])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 2)
            var bits = le ? val.littleEndian : val.bigEndian
            memcpy(p, &bits, 2)
            return .undefined
        }, name: "setUint16", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getInt32", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let le = args.count > 1 && vm.isTruthy(args[1])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 4)
            var bits: UInt32 = 0; memcpy(&bits, p, 4)
            return .number(Double(Int32(bitPattern: le ? UInt32(littleEndian: bits) : UInt32(bigEndian: bits))))
        }, name: "getInt32", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setInt32", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let val = args.count > 1 ? ch_f64_to_i32(try vm.toNumberThrowing(args[1])) : 0
            let le = args.count > 2 && vm.isTruthy(args[2])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 4)
            var bits = le ? UInt32(bitPattern: val).littleEndian : UInt32(bitPattern: val).bigEndian
            memcpy(p, &bits, 4)
            return .undefined
        }, name: "setInt32", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getUint32", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let le = args.count > 1 && vm.isTruthy(args[1])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 4)
            var bits: UInt32 = 0; memcpy(&bits, p, 4)
            return .number(Double(le ? UInt32(littleEndian: bits) : UInt32(bigEndian: bits)))
        }, name: "getUint32", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setUint32", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let val = args.count > 1 ? ch_f64_to_u32(try vm.toNumberThrowing(args[1])) : 0
            let le = args.count > 2 && vm.isTruthy(args[2])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 4)
            var bits = le ? val.littleEndian : val.bigEndian
            memcpy(p, &bits, 4)
            return .undefined
        }, name: "setUint32", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getFloat32", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let le = args.count > 1 && vm.isTruthy(args[1])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 4)
            var bits: UInt32 = 0; memcpy(&bits, p, 4)
            return .number(Double(Float(bitPattern: le ? UInt32(littleEndian: bits) : UInt32(bigEndian: bits))))
        }, name: "getFloat32", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setFloat32", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let val = args.count > 1 ? Float(try vm.toNumberThrowing(args[1])) : 0
            let le = args.count > 2 && vm.isTruthy(args[2])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 4)
            var bits = le ? val.bitPattern.littleEndian : val.bitPattern.bigEndian
            memcpy(p, &bits, 4)
            return .undefined
        }, name: "setFloat32", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getFloat64", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let le = args.count > 1 && vm.isTruthy(args[1])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 8)
            var bits: UInt64 = 0; memcpy(&bits, p, 8)
            return .number(Double(bitPattern: le ? UInt64(littleEndian: bits) : UInt64(bigEndian: bits)))
        }, name: "getFloat64", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setFloat64", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let val = args.count > 1 ? try vm.toNumberThrowing(args[1]) : 0.0
            let le = args.count > 2 && vm.isTruthy(args[2])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 8)
            var bits = le ? val.bitPattern.littleEndian : val.bitPattern.bigEndian
            memcpy(p, &bits, 8)
            return .undefined
        }, name: "setFloat64", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getBigInt64", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let le = args.count > 1 && vm.isTruthy(args[1])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 8)
            var bits: UInt64 = 0; memcpy(&bits, p, 8)
            let v = Int64(bitPattern: le ? UInt64(littleEndian: bits) : UInt64(bigEndian: bits))
            return try vm.allocBigInt(int64: v)
        }, name: "getBigInt64", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setBigInt64", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let mark = vm.pushTempRoot(tv)
            defer { vm.popTempRoots(to: mark) }
            let bi = try vm.toBigIntThrowing(args.count > 1 ? args[1] : .undefined)
            let le = args.count > 2 && vm.isTruthy(args[2])
            let v = UInt64(bitPattern: vm.bigIntToInt64Truncating(bi))
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 8)
            var bits = le ? v.littleEndian : v.bigEndian
            memcpy(p, &bits, 8)
            return .undefined
        }, name: "setBigInt64", length: 2), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "getBigUint64", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let le = args.count > 1 && vm.isTruthy(args[1])
            let p = try dvResolve(vm, tv, byteOffset: off, width: 8)
            var bits: UInt64 = 0; memcpy(&bits, p, 8)
            return try vm.allocBigInt(uint64: le ? UInt64(littleEndian: bits) : UInt64(bigEndian: bits))
        }, name: "getBigUint64", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dvProtoVal, name: "setBigUint64", value: try registerNativeFunction({ vm, tv, args in
            let off = try safeTypedLength(vm, args.first)
            let mark = vm.pushTempRoot(tv)
            defer { vm.popTempRoots(to: mark) }
            let bi = try vm.toBigIntThrowing(args.count > 1 ? args[1] : .undefined)
            let le = args.count > 2 && vm.isTruthy(args[2])
            let v = vm.bigIntToUInt64Truncating(bi)
            let p = try dvResolve(vm, vm.tempRoot(at: mark), byteOffset: off, width: 8)
            var bits = le ? v.littleEndian : v.bigEndian
            memcpy(p, &bits, 8)
            return .undefined
        }, name: "setBigUint64", length: 2), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "DataView", value: dvCtor, attrs: .builtinMethod)
    }

    // MARK: - Map & Set

    func collectionIdOf(_ val: JSValue) -> UInt32? {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return nil }
        let atom = internAtom(JSVM.collectionIdAtomName)
        guard let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atom) else { return nil }
        let v: JSValue
        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            v = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
        } else {
            let oc = raw.load(as: ChObjectCell.self)
            guard oc.overflow != 0 else { return nil }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            v = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot - hdr.aux)]))
        }
        guard let n = v.asNumber else { return nil }
        return UInt32(n)
    }

    private func installMapAndSetBuiltins() throws {
        let cidAtom = internAtom(JSVM.collectionIdAtomName)

        // Map
        let mapCtor = try registerNativeFunction({ vm, _, args in
            let mark = vm.tempRoots.count
            let iterIdx = (args.count > 0 && !args[0].isUndefined && !args[0].isNull) ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.mapProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: cidAtom, value: .number(Double(id)), attrs: [])
            vm.mapBackings[id] = JSMapBacking(ownerPtr: vm.tempRoot(at: objIdx).asPtr!, entries: [], liveCount: 0)
            if iterIdx >= 0 {
                let arr = try vm.collectIterableToArray(vm.tempRoot(at: iterIdx))
                let arrIdx = vm.pushTempRoot(arr)
                let len = vm.getArrayLikeLength(arr)
                let setFn = vm.getProperty(.object(vm.mapProto), atomId: vm.internAtom("set"))
                let setIdx = vm.pushTempRoot(setFn)
                for i in 0..<len {
                    let entry = vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i)
                    guard entry.isObject || entry.isClosure else {
                        throw VMError.jsException("TypeError: Iterator value is not an entry object")
                    }
                    let eIdx = vm.pushTempRoot(entry)
                    let k = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("0"))
                    let kIdx = vm.pushTempRoot(k)
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("1"))
                    _ = try vm.call(vm.tempRoot(at: setIdx), thisVal: vm.tempRoot(at: objIdx), args: [vm.tempRoot(at: kIdx), v])
                    vm.popTempRoots(to: eIdx)
                }
            }
            return vm.tempRoot(at: objIdx)
        }, name: "Map", length: 0, isConstructor: true, prototype: mapProto)

        let mapProtoVal = JSValue.object(mapProto)
        try defineBuiltin(mapProtoVal, name: "constructor", value: mapCtor, attrs: .builtinMethod)
        try defineBuiltin(mapProtoVal, name: JSVM.symToStringTag, value: try allocString("Map", oldGen: true), attrs: .builtinMeta)

        let mapSizeGetter: NativeFunction = { vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method get Map.prototype.size called on incompatible receiver")
            }
            return .number(Double(b.liveCount))
        }
        try defineAccessor(on: mapProto, name: "size", getter: mapSizeGetter, setter: nil, getterValue: try registerNativeFunction(mapSizeGetter, name: "get size", length: 0), attrs: [.configurable])

        try defineBuiltin(mapProtoVal, name: "get", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method Map.prototype.get called on incompatible receiver")
            }
            let key = args.isEmpty ? .undefined : args[0]
            for e in b.entries where e.alive {
                if vm.sameValueZero(e.key, key) { return e.value }
            }
            return .undefined
        }, name: "get", length: 1), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "has", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method Map.prototype.has called on incompatible receiver")
            }
            let key = args.isEmpty ? .undefined : args[0]
            for e in b.entries where e.alive {
                if vm.sameValueZero(e.key, key) { return .bool(true) }
            }
            return .bool(false)
        }, name: "has", length: 1), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "set", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method Map.prototype.set called on incompatible receiver")
            }
            var key = args.count > 0 ? args[0] : .undefined
            if let n = key.asNumber, n == 0.0 { key = .number(0.0) }
            let val = args.count > 1 ? args[1] : .undefined
            for i in 0..<b.entries.count where b.entries[i].alive {
                if vm.sameValueZero(b.entries[i].key, key) {
                    b.entries[i].value = val
                    return thisVal
                }
            }
            b.entries.append(JSMapEntry(key: key, value: val, alive: true))
            b.liveCount += 1
            return thisVal
        }, name: "set", length: 2), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "delete", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method Map.prototype.delete called on incompatible receiver")
            }
            let key = args.isEmpty ? .undefined : args[0]
            for i in 0..<b.entries.count where b.entries[i].alive {
                if vm.sameValueZero(b.entries[i].key, key) {
                    b.entries[i].alive = false
                    b.entries[i].key = .undefined
                    b.entries[i].value = .undefined
                    b.liveCount -= 1
                    return .bool(true)
                }
            }
            return .bool(false)
        }, name: "delete", length: 1), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "clear", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method Map.prototype.clear called on incompatible receiver")
            }
            b.entries.removeAll(keepingCapacity: true)
            b.liveCount = 0
            return .undefined
        }, name: "clear", length: 0), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "forEach", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.mapBackings[id] != nil else {
                throw VMError.jsException("TypeError: Method Map.prototype.forEach called on incompatible receiver")
            }
            guard let cb = args.first, cb.isClosure || vm.isNativeFunction(cb) else {
                throw VMError.jsException("TypeError: Map.prototype.forEach callback is not a function")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(cb)
            let tArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let b = vm.mapBackings[id], i < b.entries.count {
                let entry = b.entries[i]
                i += 1
                if !entry.alive { continue }
                let thisArg = tArgIdx >= 0 ? vm.tempRoot(at: tArgIdx) : .undefined
                _ = try vm.call(vm.tempRoot(at: cbIdx), thisVal: thisArg, args: [entry.value, entry.key, vm.tempRoot(at: mark)])
            }
            return .undefined
        }, name: "forEach", length: 1), attrs: .builtinMethod)

        func makeArrayIterator(_ vm: JSVM, _ arrVal: JSValue) throws -> JSValue {
            let iterFn = try vm.getPropertyThrowing(arrVal, atomId: vm.internAtom(JSVM.symIterator))
            return try vm.call(iterFn, thisVal: arrVal, args: [])
        }

        try defineBuiltin(mapProtoVal, name: "keys", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method Map.prototype.keys called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let arr = try vm.allocArray(capacity: b.liveCount, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let cur = vm.mapBackings[id], i < cur.entries.count {
                let e = cur.entries[i]; i += 1
                if e.alive { try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: e.key) }
            }
            return try makeArrayIterator(vm, vm.tempRoot(at: arrIdx))
        }, name: "keys", length: 0), attrs: .builtinMethod)

        try defineBuiltin(mapProtoVal, name: "values", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method Map.prototype.values called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let arr = try vm.allocArray(capacity: b.liveCount, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let cur = vm.mapBackings[id], i < cur.entries.count {
                let e = cur.entries[i]; i += 1
                if e.alive { try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: e.value) }
            }
            return try makeArrayIterator(vm, vm.tempRoot(at: arrIdx))
        }, name: "values", length: 0), attrs: .builtinMethod)

        let mapEntriesFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.mapBackings[id] else {
                throw VMError.jsException("TypeError: Method Map.prototype.entries called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let arr = try vm.allocArray(capacity: b.liveCount, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let cur = vm.mapBackings[id], i < cur.entries.count {
                let e = cur.entries[i]; i += 1
                if !e.alive { continue }
                let kIdx = vm.pushTempRoot(e.key)
                let vIdx = vm.pushTempRoot(e.value)
                let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let pIdx = vm.pushTempRoot(pair)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: kIdx))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: vIdx))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: pIdx))
                vm.popTempRoots(to: kIdx)
            }
            return try makeArrayIterator(vm, vm.tempRoot(at: arrIdx))
        }, name: "entries", length: 0)
        try defineBuiltin(mapProtoVal, name: "entries", value: mapEntriesFn, attrs: .builtinMethod)
        try defineBuiltin(mapProtoVal, name: JSVM.symIterator, value: mapEntriesFn, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "Map", value: mapCtor, attrs: .builtinMethod)

        // O(1) primitive/string Set helpers (100% GC-safe: no cage offsets in indices)
        @inline(__always)
        func canonicalPrimKey(_ v: JSValue) -> UInt64? {
            if let n = v.asNumber {
                if n.isNaN { return JSValue.nan.raw }
                if n == 0.0 { return JSValue.number(0.0).raw }
                return v.raw
            }
            if v.isBool || v.isNull || v.isUndefined { return v.raw }
            return nil
        }

        @inline(__always)
        func setAddFast(_ vm: JSVM, backing: JSSetBacking, rawVal: JSValue) {
            var val = rawVal
            if let n = val.asNumber, n == 0.0 { val = .number(0.0) }
            if let pk = canonicalPrimKey(val) {
                if backing.primIndex[pk] != nil { return }
                let idx = backing.entries.count
                backing.entries.append(JSSetEntry(value: val, alive: true))
                backing.primIndex[pk] = idx
                backing.liveCount += 1
                return
            }
            if val.isString, let s = vm.readString(val) {
                if backing.strIndex[s] != nil { return }
                let idx = backing.entries.count
                backing.entries.append(JSSetEntry(value: val, alive: true))
                backing.strIndex[s] = idx
                backing.liveCount += 1
                return
            }
            for hi in backing.heapIndices {
                if backing.entries[hi].alive && vm.sameValueZero(backing.entries[hi].value, val) {
                    return
                }
            }
            let idx = backing.entries.count
            backing.entries.append(JSSetEntry(value: val, alive: true))
            backing.heapIndices.append(idx)
            backing.liveCount += 1
        }

        // Pre-built 1-slot shape for Set/Map instances (slot 0 = cidAtom, non-writable/non-enumerable/non-configurable)
        let collectionShapeId = shapes.transitionAdd(from: shapes.rootShapeId, atomId: cidAtom, attrs: []).nextShape
        let addAtom = internAtom("add")
        let symIterAtom = internAtom(JSVM.symIterator)

        // Set
        var defaultSetAddFnId: UInt32 = UInt32.max
        let setCtor = try registerNativeFunction({ vm, _, args in
            let mark = vm.tempRoots.count
            let iterIdx = (args.count > 0 && !args[0].isUndefined && !args[0].isNull) ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let objPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.setProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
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
            if iterIdx >= 0 {
                let iterVal = vm.tempRoot(at: iterIdx)
                // Fast path: plain JS array with unmodified Set.prototype.add & Array.prototype[Symbol.iterator]
                if vm.isArrayValue(iterVal), let arrPtr = iterVal.asPtr, !arrPtr.isNull {
                    let hdr = vm.heap.rawPtr(arrPtr).load(as: ChCellHeader.self)
                    let addFn = vm.getProperty(.object(vm.setProto), atomId: addAtom)
                    var isDefaultAdd = false
                    if addFn.isObject, let ap = addFn.asPtr, !ap.isNull {
                        let aHdr = vm.heap.rawPtr(ap).load(as: ChCellHeader.self)
                        isDefaultAdd = (UInt32(aHdr.kind) == CH_CELL_NATIVE_FN && aHdr.extra == defaultSetAddFnId)
                    }
                    let arrIter = vm.getProperty(iterVal, atomId: symIterAtom)
                    let defaultArrIter = vm.getProperty(.object(vm.arrayProto), atomId: symIterAtom)
                    if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0 && isDefaultAdd && arrIter == defaultArrIter {
                        let ac = vm.heap.rawPtr(arrPtr).load(as: ChArrayCell.self)
                        let len = Int(hdr.extra)
                        if ac.storage != 0 {
                            backing.entries.reserveCapacity(len)
                            let stRaw = vm.heap.rawPtr(HeapPtr32(unchecked: ac.storage))
                            if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                                let da = stRaw.load(as: ChDoubleArrayCell.self)
                                let n = min(len, Int(da.len))
                                let elems = stRaw.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                                backing.primIndex.reserveCapacity(n)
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
                                backing.primIndex.reserveCapacity(n)
                                for i in 0..<n {
                                    let sv = elems[i]
                                    let el: JSValue = (sv == CH_SV_EMPTY) ? .undefined : vm.heap.unpackSmallValue(SmallValue(raw: sv))
                                    setAddFast(vm, backing: backing, rawVal: el)
                                }
                                for _ in n..<len {
                                    setAddFast(vm, backing: backing, rawVal: .undefined)
                                }
                            }
                            return vm.tempRoot(at: objIdx)
                        }
                    }
                }
                let arr = try vm.collectIterableToArray(vm.tempRoot(at: iterIdx))
                let arrIdx = vm.pushTempRoot(arr)
                let len = vm.getArrayLikeLength(arr)
                let addFn = vm.getProperty(.object(vm.setProto), atomId: addAtom)
                let addIdx = vm.pushTempRoot(addFn)
                for i in 0..<len {
                    let el = vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i)
                    _ = try vm.call(vm.tempRoot(at: addIdx), thisVal: vm.tempRoot(at: objIdx), args: [el])
                }
            }
            return vm.tempRoot(at: objIdx)
        }, name: "Set", length: 0, isConstructor: true, prototype: setProto)

        let setProtoVal = JSValue.object(setProto)
        try defineBuiltin(setProtoVal, name: "constructor", value: setCtor, attrs: .builtinMethod)
        try defineBuiltin(setProtoVal, name: JSVM.symToStringTag, value: try allocString("Set", oldGen: true), attrs: .builtinMeta)

        let setSizeGetter: NativeFunction = { vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBackings[id] else {
                throw VMError.jsException("TypeError: Method get Set.prototype.size called on incompatible receiver")
            }
            return .number(Double(b.liveCount))
        }
        try defineAccessor(on: setProto, name: "size", getter: setSizeGetter, setter: nil, getterValue: try registerNativeFunction(setSizeGetter, name: "get size", length: 0), attrs: [.configurable])

        try defineBuiltin(setProtoVal, name: "has", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBackings[id] else {
                throw VMError.jsException("TypeError: Method Set.prototype.has called on incompatible receiver")
            }
            let val = args.isEmpty ? .undefined : args[0]
            if let pk = canonicalPrimKey(val) {
                return .bool(b.primIndex[pk] != nil)
            }
            if val.isString, let s = vm.readString(val) {
                return .bool(b.strIndex[s] != nil)
            }
            for hi in b.heapIndices where b.entries[hi].alive {
                if vm.sameValueZero(b.entries[hi].value, val) { return .bool(true) }
            }
            return .bool(false)
        }, name: "has", length: 1), attrs: .builtinMethod)

        let setAddBuiltin = try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBackings[id] else {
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

        try defineBuiltin(setProtoVal, name: "delete", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBackings[id] else {
                throw VMError.jsException("TypeError: Method Set.prototype.delete called on incompatible receiver")
            }
            let val = args.isEmpty ? .undefined : args[0]
            if let pk = canonicalPrimKey(val) {
                guard let idx = b.primIndex.removeValue(forKey: pk) else { return .bool(false) }
                b.entries[idx].alive = false
                b.entries[idx].value = .undefined
                b.liveCount -= 1
                return .bool(true)
            }
            if val.isString, let s = vm.readString(val) {
                guard let idx = b.strIndex.removeValue(forKey: s) else { return .bool(false) }
                b.entries[idx].alive = false
                b.entries[idx].value = .undefined
                b.liveCount -= 1
                return .bool(true)
            }
            for hi in b.heapIndices where b.entries[hi].alive {
                if vm.sameValueZero(b.entries[hi].value, val) {
                    b.entries[hi].alive = false
                    b.entries[hi].value = .undefined
                    b.liveCount -= 1
                    return .bool(true)
                }
            }
            return .bool(false)
        }, name: "delete", length: 1), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "clear", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBackings[id] else {
                throw VMError.jsException("TypeError: Method Set.prototype.clear called on incompatible receiver")
            }
            b.entries.removeAll(keepingCapacity: true)
            b.primIndex.removeAll(keepingCapacity: true)
            b.strIndex.removeAll(keepingCapacity: true)
            b.heapIndices.removeAll(keepingCapacity: true)
            b.liveCount = 0
            return .undefined
        }, name: "clear", length: 0), attrs: .builtinMethod)

        try defineBuiltin(setProtoVal, name: "forEach", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), vm.setBackings[id] != nil else {
                throw VMError.jsException("TypeError: Method Set.prototype.forEach called on incompatible receiver")
            }
            guard let cb = args.first, cb.isClosure || vm.isNativeFunction(cb) else {
                throw VMError.jsException("TypeError: Set.prototype.forEach callback is not a function")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(cb)
            let tArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let b = vm.setBackings[id], i < b.entries.count {
                let e = b.entries[i]; i += 1
                if !e.alive { continue }
                let thisArg = tArgIdx >= 0 ? vm.tempRoot(at: tArgIdx) : .undefined
                _ = try vm.call(vm.tempRoot(at: cbIdx), thisVal: thisArg, args: [e.value, e.value, vm.tempRoot(at: mark)])
            }
            return .undefined
        }, name: "forEach", length: 1), attrs: .builtinMethod)

        let setValuesFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBackings[id] else {
                throw VMError.jsException("TypeError: Method Set.prototype.values called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let arr = try vm.allocArray(capacity: b.liveCount, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let cur = vm.setBackings[id], i < cur.entries.count {
                let e = cur.entries[i]; i += 1
                if e.alive { try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: e.value) }
            }
            return try makeArrayIterator(vm, vm.tempRoot(at: arrIdx))
        }, name: "values", length: 0)
        try defineBuiltin(setProtoVal, name: "values", value: setValuesFn, attrs: .builtinMethod)
        try defineBuiltin(setProtoVal, name: "keys", value: setValuesFn, attrs: .builtinMethod)
        try defineBuiltin(setProtoVal, name: JSVM.symIterator, value: setValuesFn, attrs: .builtinMethod)
        try defineBuiltin(setProtoVal, name: "entries", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.setBackings[id] else {
                throw VMError.jsException("TypeError: Method Set.prototype.entries called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let arr = try vm.allocArray(capacity: b.liveCount, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            var i = 0
            while let cur = vm.setBackings[id], i < cur.entries.count {
                let e = cur.entries[i]; i += 1
                if !e.alive { continue }
                let vIdx = vm.pushTempRoot(e.value)
                let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let pIdx = vm.pushTempRoot(pair)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: vIdx))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: vIdx))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: pIdx))
                vm.popTempRoots(to: vIdx)
            }
            return try makeArrayIterator(vm, vm.tempRoot(at: arrIdx))
        }, name: "entries", length: 0), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "Set", value: setCtor, attrs: .builtinMethod)
    }

    // MARK: - WeakMap & WeakSet (Ephemeron GC-Safe)

    private func installWeakCollectionsBuiltins() throws {
        let cidAtom = internAtom(JSVM.collectionIdAtomName)

        func weakKeyPtr(_ val: JSValue) -> (HeapPtr32, UInt64)? {
            if val.isObject, let p = val.asPtr, !p.isNull { return (p, CH_PTAG_OBJECT) }
            if val.isClosure, let p = val.asPtr, !p.isNull { return (p, CH_PTAG_CLOSURE) }
            return nil
        }

        // WeakMap
        let wmCtor = try registerNativeFunction({ vm, _, args in
            let mark = vm.tempRoots.count
            let iterIdx = (args.count > 0 && !args[0].isUndefined && !args[0].isNull) ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.weakMapProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: cidAtom, value: .number(Double(id)), attrs: [])
            vm.weakMapBackings[id] = JSWeakMapBacking(ownerPtr: vm.tempRoot(at: objIdx).asPtr!, entries: [])
            if iterIdx >= 0 {
                let arr = try vm.collectIterableToArray(vm.tempRoot(at: iterIdx))
                let arrIdx = vm.pushTempRoot(arr)
                let len = vm.getArrayLikeLength(arr)
                let setFn = vm.getProperty(.object(vm.weakMapProto), atomId: vm.internAtom("set"))
                let setIdx = vm.pushTempRoot(setFn)
                for i in 0..<len {
                    let entry = vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i)
                    let eIdx = vm.pushTempRoot(entry)
                    let k = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("0"))
                    let kIdx = vm.pushTempRoot(k)
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("1"))
                    _ = try vm.call(vm.tempRoot(at: setIdx), thisVal: vm.tempRoot(at: objIdx), args: [vm.tempRoot(at: kIdx), v])
                    vm.popTempRoots(to: eIdx)
                }
            }
            return vm.tempRoot(at: objIdx)
        }, name: "WeakMap", length: 0, isConstructor: true, prototype: weakMapProto)

        let wmProtoVal = JSValue.object(weakMapProto)
        try defineBuiltin(wmProtoVal, name: "constructor", value: wmCtor, attrs: .builtinMethod)
        try defineBuiltin(wmProtoVal, name: JSVM.symToStringTag, value: try allocString("WeakMap", oldGen: true), attrs: .builtinMeta)

        try defineBuiltin(wmProtoVal, name: "get", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakMapBackings[id] else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.get called on incompatible receiver")
            }
            guard let first = args.first, let (kp, kt) = weakKeyPtr(first) else { return .undefined }
            for e in b.entries where e.keyPtr == kp && e.keyTag == kt { return e.value }
            return .undefined
        }, name: "get", length: 1), attrs: .builtinMethod)

        try defineBuiltin(wmProtoVal, name: "has", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakMapBackings[id] else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.has called on incompatible receiver")
            }
            guard let first = args.first, let (kp, kt) = weakKeyPtr(first) else { return .bool(false) }
            for e in b.entries where e.keyPtr == kp && e.keyTag == kt { return .bool(true) }
            return .bool(false)
        }, name: "has", length: 1), attrs: .builtinMethod)

        try defineBuiltin(wmProtoVal, name: "set", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), var b = vm.weakMapBackings[id] else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.set called on incompatible receiver")
            }
            guard let first = args.first, let (kp, kt) = weakKeyPtr(first) else {
                throw VMError.jsException("TypeError: Invalid value used as weak map key")
            }
            let val = args.count > 1 ? args[1] : .undefined
            for i in 0..<b.entries.count where b.entries[i].keyPtr == kp && b.entries[i].keyTag == kt {
                b.entries[i].value = val
                vm.weakMapBackings[id] = b
                return thisVal
            }
            b.entries.append(JSWeakMapEntry(keyPtr: kp, keyTag: kt, value: val))
            vm.weakMapBackings[id] = b
            return thisVal
        }, name: "set", length: 2), attrs: .builtinMethod)

        try defineBuiltin(wmProtoVal, name: "delete", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), var b = vm.weakMapBackings[id] else {
                throw VMError.jsException("TypeError: Method WeakMap.prototype.delete called on incompatible receiver")
            }
            guard let first = args.first, let (kp, kt) = weakKeyPtr(first) else { return .bool(false) }
            if let idx = b.entries.firstIndex(where: { $0.keyPtr == kp && $0.keyTag == kt }) {
                b.entries.remove(at: idx)
                vm.weakMapBackings[id] = b
                return .bool(true)
            }
            return .bool(false)
        }, name: "delete", length: 1), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "WeakMap", value: wmCtor, attrs: .builtinMethod)

        // WeakSet
        let wsCtor = try registerNativeFunction({ vm, _, args in
            let mark = vm.tempRoots.count
            let iterIdx = (args.count > 0 && !args[0].isUndefined && !args[0].isNull) ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.weakSetProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            let id = vm.nextCollectionId
            vm.nextCollectionId &+= 1
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: cidAtom, value: .number(Double(id)), attrs: [])
            vm.weakSetBackings[id] = JSWeakSetBacking(ownerPtr: vm.tempRoot(at: objIdx).asPtr!, entries: [])
            if iterIdx >= 0 {
                let arr = try vm.collectIterableToArray(vm.tempRoot(at: iterIdx))
                let arrIdx = vm.pushTempRoot(arr)
                let len = vm.getArrayLikeLength(arr)
                let addFn = vm.getProperty(.object(vm.weakSetProto), atomId: vm.internAtom("add"))
                let addIdx = vm.pushTempRoot(addFn)
                for i in 0..<len {
                    let el = vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i)
                    _ = try vm.call(vm.tempRoot(at: addIdx), thisVal: vm.tempRoot(at: objIdx), args: [el])
                }
            }
            return vm.tempRoot(at: objIdx)
        }, name: "WeakSet", length: 0, isConstructor: true, prototype: weakSetProto)

        let wsProtoVal = JSValue.object(weakSetProto)
        try defineBuiltin(wsProtoVal, name: "constructor", value: wsCtor, attrs: .builtinMethod)
        try defineBuiltin(wsProtoVal, name: JSVM.symToStringTag, value: try allocString("WeakSet", oldGen: true), attrs: .builtinMeta)

        try defineBuiltin(wsProtoVal, name: "has", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), let b = vm.weakSetBackings[id] else {
                throw VMError.jsException("TypeError: Method WeakSet.prototype.has called on incompatible receiver")
            }
            guard let first = args.first, let (kp, kt) = weakKeyPtr(first) else { return .bool(false) }
            return .bool(b.entries.contains { $0.keyPtr == kp && $0.keyTag == kt })
        }, name: "has", length: 1), attrs: .builtinMethod)

        try defineBuiltin(wsProtoVal, name: "add", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), var b = vm.weakSetBackings[id] else {
                throw VMError.jsException("TypeError: Method WeakSet.prototype.add called on incompatible receiver")
            }
            guard let first = args.first, let (kp, kt) = weakKeyPtr(first) else {
                throw VMError.jsException("TypeError: Invalid value used in weak set")
            }
            if !b.entries.contains(where: { $0.keyPtr == kp && $0.keyTag == kt }) {
                b.entries.append(JSWeakSetEntry(keyPtr: kp, keyTag: kt))
                vm.weakSetBackings[id] = b
            }
            return thisVal
        }, name: "add", length: 1), attrs: .builtinMethod)

        try defineBuiltin(wsProtoVal, name: "delete", value: try registerNativeFunction({ vm, thisVal, args in
            guard let id = vm.collectionIdOf(thisVal), var b = vm.weakSetBackings[id] else {
                throw VMError.jsException("TypeError: Method WeakSet.prototype.delete called on incompatible receiver")
            }
            guard let first = args.first, let (kp, kt) = weakKeyPtr(first) else { return .bool(false) }
            if let idx = b.entries.firstIndex(where: { $0.keyPtr == kp && $0.keyTag == kt }) {
                b.entries.remove(at: idx)
                vm.weakSetBackings[id] = b
                return .bool(true)
            }
            return .bool(false)
        }, name: "delete", length: 1), attrs: .builtinMethod)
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
        let handlerVal = JSValue.object(HeapPtr32(unchecked: pc.handler))
        return (targetVal, handlerVal)
    }

    private func atomToJSPropertyKey(_ atomId: UInt32) throws -> JSValue {
        if let sym = lookupSymbolByAtomId(atomId) { return sym }
        return try allocString(atomName(atomId))
    }

    func proxyGet(proxy: JSValue, atomId: UInt32, receiver: JSValue) throws -> JSValue {
        let (target, handler) = try unpackProxy(proxy, trapOp: "get")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let recvIdx = pushTempRoot(receiver)
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("get"))
        if trap.isUndefined || trap.isNull {
            return try getPropertyThrowing(tempRoot(at: mark), atomId: atomId)
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(atomId)
        return try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal, tempRoot(at: recvIdx)])
    }

    func proxySet(proxy: JSValue, atomId: UInt32, value: JSValue, receiver: JSValue, strict: Bool) throws {
        let (target, handler) = try unpackProxy(proxy, trapOp: "set")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let valIdx = pushTempRoot(value)
        let recvIdx = pushTempRoot(receiver)
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("set"))
        if trap.isUndefined || trap.isNull {
            try setProperty(tempRoot(at: mark), atomId: atomId, value: tempRoot(at: valIdx), strict: strict)
            return
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(atomId)
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal, tempRoot(at: valIdx), tempRoot(at: recvIdx)])
        if !isTruthy(res) && strict {
            throw VMError.jsException("TypeError: 'set' on proxy returned falsish for property '\(atomName(atomId))'")
        }
    }

    func proxyHas(proxy: JSValue, key: String) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "has")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("has"))
        if trap.isUndefined || trap.isNull {
            return hasPropertyIn(tempRoot(at: mark), key: key)
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(internAtom(key))
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal])
        return isTruthy(res)
    }

    func proxyDeleteProperty(proxy: JSValue, atomId: UInt32) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "deleteProperty")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("deleteProperty"))
        if trap.isUndefined || trap.isNull {
            return deleteProperty(tempRoot(at: mark), atomId: atomId)
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(atomId)
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal])
        return isTruthy(res)
    }

    func proxyGetPrototypeOf(proxy: JSValue) throws -> JSValue {
        let (target, handler) = try unpackProxy(proxy, trapOp: "getPrototypeOf")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("getPrototypeOf"))
        if trap.isUndefined || trap.isNull {
            return getPrototypeOfValue(tempRoot(at: mark))
        }
        let trapIdx = pushTempRoot(trap)
        return try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark)])
    }

    func proxySetPrototypeOf(proxy: JSValue, proto: JSValue) throws -> Bool {
        let (target, handler) = try unpackProxy(proxy, trapOp: "setPrototypeOf")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let pIdx = pushTempRoot(proto)
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("setPrototypeOf"))
        if trap.isUndefined || trap.isNull {
            return setProtoChecked(tempRoot(at: mark), tempRoot(at: pIdx))
        }
        let trapIdx = pushTempRoot(trap)
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), tempRoot(at: pIdx)])
        return isTruthy(res)
    }

    func proxyApply(proxy: JSValue, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        let (target, handler) = try unpackProxy(proxy, trapOp: "apply")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let thisIdx = pushTempRoot(thisVal)
        var argRoots: [Int] = []
        for a in args { argRoots.append(pushTempRoot(a)) }
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("apply"))
        if trap.isUndefined || trap.isNull {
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

    func proxyConstruct(proxy: JSValue, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        let (target, handler) = try unpackProxy(proxy, trapOp: "construct")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        let pIdx = pushTempRoot(proxy)
        var argRoots: [Int] = []
        for a in args { argRoots.append(pushTempRoot(a)) }
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("construct"))
        if trap.isUndefined || trap.isNull {
            let argVals = argRoots.map { tempRoot(at: $0) }
            return try argVals.withUnsafeBufferPointer { buf in
                try constructValue(tempRoot(at: mark), args: buf)
            }
        }
        let trapIdx = pushTempRoot(trap)
        let argArr = try allocArray(capacity: argRoots.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let arrIdx = pushTempRoot(argArr)
        for r in argRoots {
            try arrayPush(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: r))
        }
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), tempRoot(at: arrIdx), tempRoot(at: pIdx)])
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
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("ownKeys"))
        if trap.isUndefined || trap.isNull {
            return try ownPropertyNamesArray(tempRoot(at: mark), onlyEnumerable: false)
        }
        let trapIdx = pushTempRoot(trap)
        return try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark)])
    }

    func proxyGetOwnPropertyDescriptor(proxy: JSValue, key: String) throws -> OwnPropertyInfo? {
        let (target, handler) = try unpackProxy(proxy, trapOp: "getOwnPropertyDescriptor")
        let mark = pushTempRoot(target)
        let hIdx = pushTempRoot(handler)
        defer { popTempRoots(to: mark) }
        let trap = try getPropertyThrowing(tempRoot(at: hIdx), atomId: internAtom("getOwnPropertyDescriptor"))
        if trap.isUndefined || trap.isNull {
            return try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: key)
        }
        let trapIdx = pushTempRoot(trap)
        let keyVal = try atomToJSPropertyKey(internAtom(key))
        let res = try call(tempRoot(at: trapIdx), thisVal: tempRoot(at: hIdx), args: [tempRoot(at: mark), keyVal])
        if res.isUndefined { return nil }
        let rIdx = pushTempRoot(res)
        let val = try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("value"))
        var attrs: PropAttrs = []
        if isTruthy(try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("writable"))) { attrs.insert(.writable) }
        if isTruthy(try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("enumerable"))) { attrs.insert(.enumerable) }
        if isTruthy(try getPropertyThrowing(tempRoot(at: rIdx), atomId: internAtom("configurable"))) { attrs.insert(.configurable) }
        return .data(value: val, attrs: attrs)
    }

    func allocProxy(target: JSValue, handler: JSValue) throws -> JSValue {
        guard (target.isObject || target.isClosure), (handler.isObject || handler.isClosure),
              target.asPtr != nil, handler.asPtr != nil else {
            throw VMError.jsException("TypeError: Cannot create proxy with a non-object as target or handler")
        }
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
            aux: 0,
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
            let pRoot = vm.pinRoot(vm.tempRoot(at: mark))
            let revokeFn = try vm.registerNativeFunction({ vm2, _, _ in
                let p = vm2.getRoot(pRoot)
                if let ptr = p.asPtr, !ptr.isNull {
                    let cell = vm2.heap.rawPtr(ptr).assumingMemoryBound(to: ChProxyCell.self)
                    cell.pointee.target = 0
                    cell.pointee.handler = 0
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
