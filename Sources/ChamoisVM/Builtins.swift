import CChamoisABI
import ChamoisCore
import Foundation

extension JSVM {
    static let symPrefix = "\u{E000}@@"
    static let privPrefix = "\u{E001}#"
    static let symToStringTag = "\u{E000}@@toStringTag"
    static let symIterator = "\u{E000}@@iterator"
    static let symToPrimitive = "\u{E000}@@toPrimitive"
    static let symPrim = "\u{E000}@@prim"
    static let symRawJSON = "\u{E000}@@rawJSON"
    static let dateValueAtomName = "\u{E001}date"

    func isDateObject(_ val: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return false }
        return shapes.lookupSlot(shapeId: hdr.extra, atomId: internAtom(JSVM.dateValueAtomName)) != nil
    }

    /// The builtinTag of Object.prototype.toString for a value that is not undefined or null.
    /// `cacheTag` (CH_OBJECT_TAG_*) is not 0 when all plain objects with the same shape, or all arrays,
    /// have this tag.
    func builtinObjectTag(_ value: JSValue) throws -> (name: String, cacheTag: UInt32) {
        if value.isBool { return ("Boolean", 0) }
        if value.isNumber { return ("Number", 0) }
        if value.isString && !isSymbolValue(value) { return ("String", 0) }
        if value.isClosure { return ("Function", 0) }
        guard value.isObject, let ptr = value.asPtr, !ptr.isNull else { return ("Object", 0) }
        if try isArrayThrowing(value) { return ("Array", isArrayValue(value) ? CH_OBJECT_TAG_ARRAY : 0) }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        let isPlain = UInt32(hdr.kind) == CH_CELL_OBJECT
        if isPlain {
            if shapes.lookupSlot(shapeId: hdr.extra, atomId: atom(.dateValue)) != nil { return ("Date", CH_OBJECT_TAG_DATE) }
            if isRegExpObject(value) { return ("RegExp", CH_OBJECT_TAG_REGEXP) }
            if (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 { return ("Arguments", 0) }
        }
        if isCallable(value) { return ("Function", 0) }
        guard isPlain else {
            // Values of a different kind have no internal slots, but script code can read `symPrim` of a host object.
            return (try primitiveObjectTag(value) ?? "Object", 0)
        }
        if shapes.lookupSlot(shapeId: hdr.extra, atomId: atom(.primitiveValue)) != nil {
            return (try primitiveObjectTag(value) ?? "Object", 0)
        }
        if shapes.lookupSlot(shapeId: hdr.extra, atomId: atom(.errorData)) != nil, hasErrorDataSlot(value) {
            return ("Error", CH_OBJECT_TAG_ERROR)
        }
        return ("Object", CH_OBJECT_TAG_OBJECT)
    }

    /// The tag of a Boolean, Number, or String object, or nil.
    private func primitiveObjectTag(_ value: JSValue) throws -> String? {
        guard hasOwnProperty(value, key: JSVM.symPrim) else { return nil }
        let prim = getProperty(value, atomId: atom(.primitiveValue))
        if prim.isBool { return "Boolean" }
        if prim.isNumber { return "Number" }
        return prim.isString && !isSymbolValue(prim) ? "String" : nil
    }

    /// Puts an entry for `ch_interp_object_to_string` into `absentCache`. `value` is a plain object or an
    /// array for which `value[Symbol.toStringTag]` gave undefined.
    // @ref LLP 0003#pic-invalidation-and-epochs -- the entry has the rules of CH_PIC_PROTO_ABSENT
    func recordObjectTag(_ value: JSValue, tag: UInt32) {
        guard value.isObject, var ptr = value.asPtr, !ptr.isNull else { return }
        let isArray = tag == CH_OBJECT_TAG_ARRAY
        if isArray {
            let array = heap.rawPtr(ptr).load(as: ChArrayCell.self)
            guard (array.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0, array.proto == arrayProto.raw else { return }
            ptr = arrayProto
        }
        let holder = heap.rawPtr(ptr).load(as: ChObjectCell.self)
        guard UInt32(holder.header.kind) == CH_CELL_OBJECT, holder.proto != 0,
              (holder.header.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0,
              !shapes.hasLazyProps(holder.header.extra),
              shapes.lookupSlot(shapeId: holder.header.extra, atomId: atom(.toStringTag)) == nil else { return }
        _ = recordProtoAbsentPIC(
            ic: nil, receiverShape: holder.header.extra, proto: holder.proto, atomId: atom(.toStringTag),
            entryAtom: isArray ? CH_ATOM_ARRAY_TAG : CH_ATOM_OBJECT_TAG, entryPad: tag
        )
    }

    func isArrayThrowing(_ val: JSValue) throws -> Bool {
        var cur = val
        var depth = 0
        while cur.isObject, let ptr = cur.asPtr, !ptr.isNull, depth < 64 {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            let kind = UInt32(hdr.kind)
            if kind == CH_CELL_ARRAY { return true }
            if isAnyRealmArrayProto(ptr) { return true }
            if kind == CH_CELL_PROXY {
                let pc = heap.rawPtr(ptr).load(as: ChProxyCell.self)
                guard pc.handler != 0 && pc.target != 0 else {
                    throw VMError.jsException("TypeError: Cannot perform 'IsArray' on a proxy that has been revoked")
                }
                let tPtr = HeapPtr32(unchecked: pc.target)
                let tHdr = heap.rawPtr(tPtr).load(as: ChCellHeader.self)
                cur = UInt32(tHdr.kind) == CH_CELL_CLOSURE ? .closure(tPtr) : .object(tPtr)
                depth += 1
                continue
            }
            return false
        }
        return false
    }

    /// Allocate a plain JS Array with initial `length` (holes filled with `CH_SV_EMPTY`).
    func allocArrayWithLength(_ length: Double) throws -> JSValue {
        if !length.isFinite || length < 0.0 || trunc(length) != length || length > Double(UInt32.max) {
            throw VMError.jsException("RangeError: Invalid array length")
        }
        let len = Int(length)
        if len > JSVM.denseArrayPreallocLimit {
            return try allocSparseArray(length: UInt32(len))
        }
        let arr = try allocArray(capacity: max(len, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
        if len > 0, let ptr = arr.asPtr {
            let ac = heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self)
            let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
            let sa = heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            let slots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            for i in 0..<len { slots[i] = CH_SV_EMPTY }
            sa.pointee.len = UInt32(len)
            ac.pointee.header.extra = UInt32(len)
        }
        return arr
    }

    /// ECMA-262 10.4.2.3 ArraySpeciesCreate(originalArray, length).
    func arraySpeciesCreate(_ originalArray: JSValue, length: Double) throws -> (val: JSValue, isPlain: Bool) {
        let lenNorm = length == 0.0 ? 0.0 : length
        let mark = pushTempRoot(originalArray)
        defer { popTempRoots(to: mark) }
        let isArr = try isArrayThrowing(tempRoot(at: mark))
        if !isArr {
            return (try allocArrayWithLength(lenNorm), true)
        }
        var cVal = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom("constructor"))
        let cIdx = pushTempRoot(cVal)
        if isConstructorValue(cVal) {
            // Step 5.b: If SameValue(thisRealm, realmC) is false and SameValue(C, realmC.Array) is true, set C = undefined
            let realmC = try getFunctionRealm(cVal)
            if realmC != activeRealmId, !realms.isEmpty, Int(realmC) < realms.count {
                let realmArrCtor = getProperty(.object(realms[Int(realmC)].globalObject), atomId: internAtom("Array"))
                if sameValue(tempRoot(at: cIdx), realmArrCtor) {
                    cVal = .undefined
                    tempRoots[cIdx] = .undefined
                }
            }
        }
        cVal = tempRoot(at: cIdx)
        if cVal.isObject || cVal.isClosure {
            let sp = try getPropertyThrowing(cVal, atomId: internAtom("\(JSVM.symPrefix)species"))
            cVal = sp.isNull ? .undefined : sp
            tempRoots[cIdx] = cVal
        }
        if cVal.isUndefined {
            return (try allocArrayWithLength(lenNorm), true)
        }
        guard isConstructorValue(cVal) else {
            throw VMError.jsException("TypeError: Array species constructor is not a constructor")
        }
        if cVal == getGlobal("Array") {
            return (try allocArrayWithLength(lenNorm), true)
        }
        var lenArg = JSValue.number(lenNorm)
        let res = try withUnsafePointer(to: &lenArg) { p in
            try constructValue(tempRoot(at: cIdx), args: UnsafeBufferPointer(start: p, count: 1))
        }
        return (res, false)
    }

    @discardableResult
    func deletePropertyOrThrow(_ obj: JSValue, key: String) throws -> Bool {
        let ok = try deletePropertyThrowing(obj, atomId: internAtom(key))
        if !ok {
            throw VMError.jsException("TypeError: Cannot delete property '\(key)'")
        }
        return true
    }

    /// Convert any JS value to a Swift Bool using JS ToBoolean semantics.
    @inline(__always)
    public func isTruthy(_ val: JSValue) -> Bool {
        if val.isUndefined || val.isNull { return false }
        if let b = val.asBool { return b }
        if let n = val.asNumber { return n != 0.0 && !n.isNaN }
        if val.isCell, let ptr = val.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_BIGINT { return hdr.extra != 0 }
            return true
        }
        if let buf = readStringBytes(val) { return buf.count > 0 }
        return true
    }

    /// Convert any JS value to a JS string using ECMAScript ToString (7.1.17).
    public func toJSString(_ val: JSValue) throws -> String {
        if val.isCell {
            if isSymbolValue(val) {
                throw VMError.jsException("TypeError: Cannot convert a Symbol value to a string")
            }
            if isBigIntValue(val) {
                return bigIntToString(val, radix: 10)
            }
        }
        if val.isString {
            return readString(val) ?? ""
        }
        if val.isUndefined { return "undefined" }
        if val.isNull { return "null" }
        if let b = val.asBool { return b ? "true" : "false" }
        if val.isNumber { return toDisplayString(val) }
        if val.isObject || val.isClosure {
            let prim = try toPrimitiveThrowing(val, hint: .string)
            return try toJSString(prim)
        }
        return toDisplayString(val)
    }

    @inline(__always)
    func isNativeFunction(_ val: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_NATIVE_FN
    }

    @inline(__always)
    func isArrayValue(_ val: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_ARRAY
    }

    @inline(__always)
    func isProxyValue(_ val: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_PROXY
    }

    func getIndexedElement(_ obj: JSValue, index: Int) -> JSValue {
        if obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
                let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
                guard index >= 0 && index < liveLen else { return .undefined }
                if hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64) {
                    return (try? readBigIntTypedArrayElement(obj, index: index)) ?? .undefined
                }
                var out: UInt64 = CH_ETAG_UNDEFINED
                if ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, obj.raw, JSValue.number(Double(index)).raw, &out) != 0 {
                    return JSValue(raw: out)
                }
                return .undefined
            }
            if UInt32(hdr.kind) == CH_CELL_ARRAY {
                var out: UInt64 = CH_ETAG_UNDEFINED
                if ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, obj.raw, JSValue.number(Double(index)).raw, &out) != 0 {
                    return JSValue(raw: out)
                }
                return getProperty(obj, atomId: internAtom(String(index)))
            }
        }
        return getProperty(obj, atomId: internAtom(String(index)))
    }

    func getIndexedElementThrowing(_ obj: JSValue, index: Int64) throws -> JSValue {
        if index >= 0 && index <= Int64(Int32.max), obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
                let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
                let idx = Int(index)
                guard idx < liveLen else { return .undefined }
                if hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64) {
                    return try readBigIntTypedArrayElement(obj, index: idx)
                }
                var out: UInt64 = CH_ETAG_UNDEFINED
                if ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, obj.raw, JSValue.number(Double(idx)).raw, &out) != 0 {
                    return JSValue(raw: out)
                }
                return .undefined
            }
            if UInt32(hdr.kind) == CH_CELL_ARRAY {
                var out: UInt64 = CH_ETAG_UNDEFINED
                if ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, obj.raw, JSValue.number(Double(index)).raw, &out) != 0 {
                    return JSValue(raw: out)
                }
            }
        }
        return try getPropertyThrowing(obj, atomId: internAtom(String(index)))
    }

    func hasIndexedElement(_ obj: JSValue, index: Int64) throws -> Bool {
        if index < 0 { return false }
        if obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
            let raw = heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            switch UInt32(hdr.kind) {
            case CH_CELL_TYPED_ARRAY:
                let liveLen = Int64(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
                return index < liveLen
            case CH_CELL_ARRAY:
                if index < Int64(hdr.extra) {
                    let ac = raw.load(as: ChArrayCell.self)
                    if ac.storage != 0 {
                        let stRaw = heap.rawPtr(HeapPtr32(unchecked: ac.storage))
                        if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                            if index < Int64(stRaw.load(as: ChDoubleArrayCell.self).len) {
                                return true
                            }
                        } else {
                            let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                            if index < Int64(sa.len) {
                                let sv = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + Int(index) * 4).load(as: UInt32.self)
                                if sv != CH_SV_EMPTY { return true }
                            }
                        }
                    }
                }
                if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr) {
                    if hasOwnProperty(expVal, key: String(index)) { return true }
                }
                let protoOff = raw.load(as: ChArrayCell.self).proto
                if protoOff != 0 {
                    return hasPropertyIn(.object(HeapPtr32(unchecked: protoOff)), key: String(index))
                }
                return false
            case CH_CELL_PROXY:
                return try proxyHas(proxy: obj, atomId: internAtom(String(index)))
            default:
                break
            }
        }
        return hasPropertyIn(obj, key: String(index))
    }

    func collectSparseIntegerKeys(_ obj: JSValue, minInclusive: Int64, maxExclusive: Int64) throws -> [Int64] {
        var seen = Set<Int64>()
        var cur = obj
        var steps = 0
        while steps < 64 && !cur.isNull && !cur.isUndefined {
            if cur.isObject, let ptr = cur.asPtr, !ptr.isNull {
                let raw = heap.rawPtr(ptr)
                let hdr = raw.load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_ARRAY {
                    let ac = raw.load(as: ChArrayCell.self)
                    if ac.storage != 0 {
                        let stRaw = heap.rawPtr(HeapPtr32(unchecked: ac.storage))
                        if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                            let cnt = min(Int64(hdr.extra), Int64(stRaw.load(as: ChDoubleArrayCell.self).len))
                            let lo = max(0, minInclusive)
                            let hi = min(cnt, maxExclusive)
                            if lo < hi {
                                for k in lo..<hi { seen.insert(k) }
                            }
                        } else {
                            let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                            let cnt = min(Int64(hdr.extra), Int64(sa.len))
                            let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                            let lo = max(0, minInclusive)
                            let hi = min(cnt, maxExclusive)
                            if lo < hi {
                                for k in lo..<hi where slots[Int(k)] != CH_SV_EMPTY { seen.insert(k) }
                            }
                        }
                    }
                    if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr), let expPtr = expVal.asPtr {
                        let expHdr = heap.rawPtr(expPtr).load(as: ChCellHeader.self)
                        for (atomId, _) in shapes.orderedEntries(of: expHdr.extra, enumerableOnly: false) {
                            let ks = atomName(atomId)
                            if let k = Int64(ks), k >= minInclusive, k < maxExclusive, String(k) == ks {
                                seen.insert(k)
                            }
                        }
                    }
                } else if UInt32(hdr.kind) == CH_CELL_OBJECT {
                    for (atomId, _) in shapes.orderedEntries(of: hdr.extra, enumerableOnly: false) {
                        let ks = atomName(atomId)
                        if let k = Int64(ks), k >= minInclusive, k < maxExclusive, String(k) == ks {
                            seen.insert(k)
                        }
                    }
                }
            }
            cur = getPrototypeOfValue(cur)
            steps += 1
        }
        return Array(seen)
    }

    func getArrayLikeLength(_ obj: JSValue) -> Int {
        if obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_ARRAY {
                return Int(hdr.extra)
            }
            if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
                return Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
            }
        }
        let lenVal = getProperty(obj, atomId: internAtom("length"))
        let n = toNumber(lenVal)
        return clampIndex(n, limit: 1 << 24)
    }

    func installBuiltins() throws {
        // 0. Core global constants & functions
        try defineBuiltin(.object(globalObject), name: "Infinity", value: .number(.infinity), attrs: .builtinConst)
        try defineBuiltin(.object(globalObject), name: "NaN", value: .nan, attrs: .builtinConst)
        try defineBuiltin(.object(globalObject), name: "undefined", value: .undefined, attrs: .builtinConst)
        try defineBuiltin(.object(globalObject), name: "globalThis", value: .object(globalObject), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "isNaN", value: try registerNativeFunction({ vm, _, args in
            .bool((args.isEmpty ? Double.nan : try vm.toNumberThrowing(args[0])).isNaN)
        }, name: "isNaN", length: 1), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "isFinite", value: try registerNativeFunction({ vm, _, args in
            .bool((args.isEmpty ? Double.nan : try vm.toNumberThrowing(args[0])).isFinite)
        }, name: "isFinite", length: 1), attrs: .builtinMethod)
        let parseIntFn = try registerNativeFunction({ vm, _, args in
            guard !args.isEmpty else { return .nan }
            let mark = vm.tempRoots.count
            let rIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let rawStr = try vm.toJSString(args[0])
            let radixArg = rIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: rIdx)) : 0.0
            return .number(jsParseInt(rawStr, radixArg: radixArg))
        }, name: "parseInt", length: 2)
        setNativeFastKind(parseIntFn, CH_NATIVE_FAST_PARSE_INT)
        try defineBuiltin(.object(globalObject), name: "parseInt", value: parseIntFn, attrs: .builtinMethod)
        let parseFloatFn = try registerNativeFunction({ vm, _, args in
            guard !args.isEmpty else { return .nan }
            let rawStr = try vm.toJSString(args[0])
            return .number(jsParseFloat(rawStr))
        }, name: "parseFloat", length: 1)
        setNativeFastKind(parseFloatFn, CH_NATIVE_FAST_PARSE_FLOAT)
        try defineBuiltin(.object(globalObject), name: "parseFloat", value: parseFloatFn, attrs: .builtinMethod)

        // 1. Function & Function.prototype
        let fnProtoVal = JSValue.object(functionProto)
        try defineOwnProperty(fnProtoVal, atomId: internAtom("length"), value: .number(0), attrs: .builtinMeta)
        let emptyFnName = try allocString("")
        try defineOwnProperty(fnProtoVal, atomId: internAtom("name"), value: emptyFnName, attrs: .builtinMeta)
        try defineBuiltin(fnProtoVal, name: "call", value: try registerNativeFunction({ vm, thisVal, args in
            guard vm.isCallable(thisVal) else {
                throw VMError.jsException("TypeError: Function.prototype.call called on non-callable")
            }
            let targetThis = args.isEmpty ? .undefined : args[0]
            let callArgs: [JSValue] = args.count > 1 ? Array(args[1...]) : []
            return try vm.call(thisVal, thisVal: targetThis, args: callArgs)
        }, name: "call", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(fnProtoVal, atomId: internAtom("call")), CH_NATIVE_FAST_FN_CALL)
        try defineBuiltin(fnProtoVal, name: "apply", value: try registerNativeFunction({ vm, thisVal, args in
            guard vm.isCallable(thisVal) else {
                throw VMError.jsException("TypeError: Function.prototype.apply called on non-callable")
            }
            let targetThis = args.isEmpty ? .undefined : args[0]
            if args.count > 1 && !args[1].isUndefined && !args[1].isNull {
                let argList = args[1]
                guard argList.isObject || argList.isClosure else {
                    throw VMError.jsException("TypeError: CreateListFromArrayLike called on non-object")
                }
                let mark = vm.pushTempRoot(thisVal)
                let thisIdx = vm.pushTempRoot(targetThis)
                let listIdx = vm.pushTempRoot(argList)
                defer { vm.popTempRoots(to: mark) }
                let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: listIdx))
                var argRoots: [Int] = []
                argRoots.reserveCapacity(len)
                if vm.isArrayValue(vm.tempRoot(at: listIdx)) {
                    for i in 0..<len {
                        let el = vm.getIndexedElement(vm.tempRoot(at: listIdx), index: i)
                        argRoots.append(vm.pushTempRoot(el))
                    }
                } else {
                    for i in 0..<len {
                        let el = try vm.getPropertyThrowing(vm.tempRoot(at: listIdx), atomId: vm.internAtom(String(i)))
                        argRoots.append(vm.pushTempRoot(el))
                    }
                }
                let callArgs = argRoots.map { vm.tempRoot(at: $0) }
                return try vm.call(vm.tempRoot(at: mark), thisVal: vm.tempRoot(at: thisIdx), args: callArgs)
            }
            return try vm.call(thisVal, thisVal: targetThis, args: [])
        }, name: "apply", length: 2), attrs: .builtinMethod)
        let fnApplyVal = getProperty(fnProtoVal, atomId: internAtom("apply"))
        defaultFnApplyFn = fnApplyVal
        setNativeFastKind(fnApplyVal, CH_NATIVE_FAST_FN_APPLY)
        try defineBuiltin(fnProtoVal, name: "bind", value: try registerNativeFunction({ vm, thisVal, args in
            guard vm.isCallable(thisVal) else {
                throw VMError.jsException("TypeError: Bind must be called on a function")
            }
            return try vm.bindFunction(thisVal, args: args)
        }, name: "bind", length: 1), attrs: .builtinMethod)
        try defineBuiltin(fnProtoVal, name: "toString", value: try registerNativeFunction({ vm, thisVal, _ in
            guard vm.isCallable(thisVal) else {
                throw VMError.jsException("TypeError: Function.prototype.toString requires that 'this' be a Function")
            }
            if thisVal.isClosure, let ptr = thisVal.asPtr {
                let cl = vm.heap.rawPtr(ptr).load(as: ChClosureCell.self)
                if let (mod, localId) = vm.resolveFunctionOrigin(cl.header.extra) {
                    if localId >= 0 && localId < mod.functionCount,
                       let src = mod.functionSourceText(localId: localId) {
                        return try vm.allocString(src)
                    }
                }
            }
            return try vm.allocString("function () { [native code] }")
        }, name: "toString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(fnProtoVal, name: "\(JSVM.symPrefix)hasInstance", value: try registerNativeFunction({ vm, thisVal, args in
            let v = args.isEmpty ? .undefined : args[0]
            return .bool(try vm.ordinaryHasInstance(ctor: thisVal, value: v))
        }, name: "[Symbol.hasInstance]", length: 1), attrs: [])
        let fnCtor = try registerNativeFunction({ _, _, _ in
            // installDynamicCodeBuiltins replaces this constructor before any script runs.
            throw VMError.jsException("EvalError: The Function constructor is not available")
        }, name: "Function", length: 1, isConstructor: true, prototype: functionProto)
        try defineBuiltin(fnProtoVal, name: "constructor", value: fnCtor, attrs: .builtinMethod)
        let throwTypeErrorFn = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: 'caller', 'callee', and 'arguments' properties may not be accessed on strict mode functions or the arguments objects for calls to them")
        }, name: "", length: 0)
        self.throwTypeErrorFn = throwTypeErrorFn
        try freezeObject(throwTypeErrorFn)
        try defineJSAccessor(on: fnProtoVal, name: "caller", getter: throwTypeErrorFn, setter: throwTypeErrorFn, mergeExisting: false, attrs: [.configurable])
        try defineJSAccessor(on: fnProtoVal, name: "arguments", getter: throwTypeErrorFn, setter: throwTypeErrorFn, mergeExisting: false, attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "Function", value: fnCtor, attrs: .builtinMethod)

        // 2. Error hierarchy (Error, TypeError, SyntaxError, ReferenceError, RangeError, URIError, EvalError)
        let errProtoVal = JSValue.object(errorProto)
        try defineBuiltin(errProtoVal, name: "name", value: try allocString("Error", oldGen: true), attrs: .builtinMethod)
        try defineBuiltin(errProtoVal, name: "message", value: try allocString("", oldGen: true), attrs: .builtinMethod)
        try defineBuiltin(errProtoVal, name: "toString", value: try registerNativeFunction({ vm, thisVal, _ in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Error.prototype.toString requires an object")
            }
            let mark = vm.tempRoots.count
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let nameVal = try vm.getPropertyThrowing(vm.tempRoot(at: thisIdx), atomId: vm.internAtom("name"))
            let nameStr = nameVal.isUndefined ? "Error" : try vm.toJSString(nameVal)
            let msgVal = try vm.getPropertyThrowing(vm.tempRoot(at: thisIdx), atomId: vm.internAtom("message"))
            let msgStr = msgVal.isUndefined ? "" : try vm.toJSString(msgVal)
            if nameStr.isEmpty { return try vm.allocString(msgStr) }
            if msgStr.isEmpty { return try vm.allocString(nameStr) }
            return try vm.allocString("\(nameStr): \(msgStr)")
        }, name: "toString", length: 0), attrs: .builtinMethod)
        let errStackGetter = try registerNativeFunction({ vm, thisVal, _ in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Method get Error.prototype.stack called on non-object")
            }
            return try vm.materializeErrorStack(thisVal) ?? .undefined
        }, name: "get stack", length: 0)
        let errStackSetter = try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Method set Error.prototype.stack called on non-object")
            }
            let val = args.first ?? .undefined
            guard val.isString else {
                throw VMError.jsException("TypeError: Error.prototype.stack setter requires a string value")
            }
            try vm.setterThatIgnoresPrototypeProperties(thisVal: thisVal, homePtr: vm.errorProto, key: "stack", value: val)
            return .undefined
        }, name: "set stack", length: 1)
        try defineJSAccessor(on: errProtoVal, name: "stack", getter: errStackGetter, setter: errStackSetter, mergeExisting: false, attrs: [.configurable])

        func installErrorType(_ name: String, protoPtr: HeapPtr32) throws {
            let protoVal = JSValue.object(protoPtr)
            let ctor = try registerNativeFunction({ vm, _, args in
                let mark = vm.tempRoots.count
                let msgArgIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
                let optArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
                defer { vm.popTempRoots(to: mark) }
                let hasMsg = msgArgIdx >= 0 && !vm.tempRoot(at: msgArgIdx).isUndefined
                let msg = hasMsg ? try vm.toJSString(vm.tempRoot(at: msgArgIdx)) : ""
                let optVal = optArgIdx >= 0 ? vm.tempRoot(at: optArgIdx) : nil
                return try vm.makeError(name: name, message: msg, hasMessage: hasMsg, options: optVal)
            }, name: name, length: 1, isConstructor: true, prototype: protoPtr)
            try defineBuiltin(protoVal, name: "name", value: try allocString(name, oldGen: true), attrs: .builtinMethod)
            try defineBuiltin(protoVal, name: "message", value: try allocString("", oldGen: true), attrs: .builtinMethod)
            try defineBuiltin(protoVal, name: "constructor", value: ctor, attrs: .builtinMethod)
            errorCtors[name] = ctor
            errorProtos[name] = protoPtr
            try defineBuiltin(.object(globalObject), name: name, value: ctor, attrs: .builtinMethod)
        }

        try installErrorType("Error", protoPtr: errorProto)
        let baseErrorCtor = errorCtors["Error"]!
        // ES2025 Error.isError(arg)
        try defineBuiltin(baseErrorCtor, name: "isError", value: try registerNativeFunction({ vm, _, args in
            guard let arg = args.first else { return .bool(false) }
            return .bool(vm.hasErrorDataSlot(arg))
        }, name: "isError", length: 1), attrs: .builtinMethod)
        for subName in ["TypeError", "SyntaxError", "ReferenceError", "RangeError", "URIError", "EvalError"] {
            let subProto = try allocObjectCell(inlineCap: 6, proto: errorProto, oldGen: true)
            try installErrorType(subName, protoPtr: subProto)
            if let subCtor = errorCtors[subName], let sp = subCtor.asPtr {
                let fid = heap.rawPtr(sp).load(as: ChCellHeader.self).extra
                setNativeFnCustomProto(fid, baseErrorCtor)
            }
        }
        // ES2021 AggregateError(errors, message, options)
        let aggErrProto = try allocObjectCell(inlineCap: 6, proto: errorProto, oldGen: true)
        let aggErrProtoVal = JSValue.object(aggErrProto)
        let aggErrCtor = try registerNativeFunction({ vm, _, args in
            let errorsArg = args.count > 0 ? args[0] : .undefined
            let msgArg = args.count > 1 ? args[1] : .undefined
            let optArg = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(errorsArg)
            let msgIdx = vm.pushTempRoot(msgArg)
            let optIdx = vm.pushTempRoot(optArg)
            defer { vm.popTempRoots(to: mark) }
            let protoPtr = vm.errorProtos["AggregateError"] ?? vm.errorProto
            let errPtr = try vm.allocObjectCell(inlineCap: 6, proto: protoPtr)
            let errIdx = vm.pushTempRoot(.object(errPtr))
            var msgStr = ""
            if !vm.tempRoot(at: msgIdx).isUndefined {
                msgStr = try vm.toJSString(vm.tempRoot(at: msgIdx))
                let msgVal = try vm.allocString(msgStr)
                try vm.defineOwnProperty(vm.tempRoot(at: errIdx), atomId: vm.internAtom("message"), value: msgVal, attrs: .builtinMethod)
            }
            let stackHeader = msgStr.isEmpty ? "AggregateError" : "AggregateError: \(msgStr)"
            let stackToken = vm.captureLazyErrorStack(owner: vm.tempRoot(at: errIdx).asPtr!, header: stackHeader)
            try vm.defineOwnProperty(vm.tempRoot(at: errIdx), atomId: vm.internAtom(JSVM.errorDataAtomName), value: stackToken, attrs: [])
            try vm.installErrorCause(vm.tempRoot(at: errIdx), options: vm.tempRoot(at: optIdx))
            let listIdx = vm.pushTempRoot(try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
            try vm.appendIterable(itemsIdx: mark, arrayIdx: listIdx, notIterable: "The errors argument of AggregateError is not iterable")
            try vm.defineOwnProperty(vm.tempRoot(at: errIdx), atomId: vm.internAtom("errors"), value: vm.tempRoot(at: listIdx), attrs: .builtinMethod)
            return vm.tempRoot(at: errIdx)
        }, name: "AggregateError", length: 2, isConstructor: true, prototype: aggErrProto)
        if let ap = aggErrCtor.asPtr {
            let fid = heap.rawPtr(ap).load(as: ChCellHeader.self).extra
            setNativeFnCustomProto(fid, baseErrorCtor)
        }
        try defineBuiltin(aggErrProtoVal, name: "name", value: try allocString("AggregateError", oldGen: true), attrs: .builtinMethod)
        try defineBuiltin(aggErrProtoVal, name: "message", value: try allocString("", oldGen: true), attrs: .builtinMethod)
        try defineBuiltin(aggErrProtoVal, name: "constructor", value: aggErrCtor, attrs: .builtinMethod)
        errorCtors["AggregateError"] = aggErrCtor
        errorProtos["AggregateError"] = aggErrProto
        try defineBuiltin(.object(globalObject), name: "AggregateError", value: aggErrCtor, attrs: .builtinMethod)

        // 3. Math namespace (full ES2024 constants & functions with spec descriptor attributes)
        let mathPtr = try allocObjectCell(inlineCap: 48, proto: objectProto, oldGen: true)
        let mathObj = JSValue.object(mathPtr)
        try defineBuiltin(mathObj, name: "E", value: .number(2.718281828459045), attrs: .builtinConst)
        try defineBuiltin(mathObj, name: "LN2", value: .number(0.6931471805599453), attrs: .builtinConst)
        try defineBuiltin(mathObj, name: "LN10", value: .number(2.302585092994046), attrs: .builtinConst)
        try defineBuiltin(mathObj, name: "LOG2E", value: .number(1.4426950408889634), attrs: .builtinConst)
        try defineBuiltin(mathObj, name: "LOG10E", value: .number(0.4342944819032518), attrs: .builtinConst)
        try defineBuiltin(mathObj, name: "PI", value: .number(.pi), attrs: .builtinConst)
        try defineBuiltin(mathObj, name: "SQRT1_2", value: .number(0.5.squareRoot()), attrs: .builtinConst)
        try defineBuiltin(mathObj, name: "SQRT2", value: .number(2.0.squareRoot()), attrs: .builtinConst)
        try defineBuiltin(mathObj, name: JSVM.symToStringTag, value: try allocString("Math", oldGen: true), attrs: .builtinMeta)

        let mathFastKinds: [String: UInt32] = [
            "floor": CH_NATIVE_FAST_MATH_FLOOR, "ceil": CH_NATIVE_FAST_MATH_CEIL,
            "trunc": CH_NATIVE_FAST_MATH_TRUNC, "abs": CH_NATIVE_FAST_MATH_ABS,
            "sqrt": CH_NATIVE_FAST_MATH_SQRT, "round": CH_NATIVE_FAST_MATH_ROUND,
            "min": CH_NATIVE_FAST_MATH_MIN, "max": CH_NATIVE_FAST_MATH_MAX,
            "pow": CH_NATIVE_FAST_MATH_POW, "sin": CH_NATIVE_FAST_MATH_SIN,
            "cos": CH_NATIVE_FAST_MATH_COS, "log": CH_NATIVE_FAST_MATH_LOG,
            "exp": CH_NATIVE_FAST_MATH_EXP, "atan2": CH_NATIVE_FAST_MATH_ATAN2,
            "imul": CH_NATIVE_FAST_MATH_IMUL, "clz32": CH_NATIVE_FAST_MATH_CLZ32,
            "random": CH_NATIVE_FAST_MATH_RANDOM,
        ]
        func addMathFn(_ name: String, length: Int, _ fn: @escaping NativeFunction) throws {
            let f = try registerNativeFunction(fn, name: name, length: length)
            if let kind = mathFastKinds[name] { setNativeFastKind(f, kind) }
            try defineBuiltin(mathObj, name: name, value: f, attrs: .builtinMethod)
        }

        try addMathFn("abs", length: 1) { vm, _, args in
            .number(fabs(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("acos", length: 1) { vm, _, args in
            .number(acos(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("acosh", length: 1) { vm, _, args in
            .number(acosh(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("asin", length: 1) { vm, _, args in
            .number(asin(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("asinh", length: 1) { vm, _, args in
            .number(asinh(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("atan", length: 1) { vm, _, args in
            .number(atan(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("atanh", length: 1) { vm, _, args in
            .number(atanh(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("atan2", length: 2) { vm, _, args in
            let mark = vm.tempRoots.count
            for a in args { _ = vm.pushTempRoot(a) }
            defer { vm.popTempRoots(to: mark) }
            let y = args.count > 0 ? try vm.toNumberThrowing(vm.tempRoot(at: mark)) : .nan
            let x = args.count > 1 ? try vm.toNumberThrowing(vm.tempRoot(at: mark + 1)) : .nan
            return .number(atan2(y, x))
        }
        try addMathFn("cbrt", length: 1) { vm, _, args in
            .number(cbrt(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("ceil", length: 1) { vm, _, args in
            .number(ceil(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("clz32", length: 1) { vm, _, args in
            let x = args.isEmpty ? 0.0 : try vm.toNumberThrowing(args[0])
            let u = UInt32(bitPattern: ch_f64_to_i32(x))
            return .number(Double(u.leadingZeroBitCount))
        }
        try addMathFn("cos", length: 1) { vm, _, args in
            .number(cos(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("cosh", length: 1) { vm, _, args in
            .number(cosh(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("exp", length: 1) { vm, _, args in
            .number(exp(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("expm1", length: 1) { vm, _, args in
            .number(expm1(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("floor", length: 1) { vm, _, args in
            .number(floor(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("fround", length: 1) { vm, _, args in
            let x = args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])
            return .number(Double(Float(x)))
        }
        try addMathFn("f16round", length: 1) { vm, _, args in
            let x = args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])
            #if arch(arm64)
            return .number(Double(Float16(x)))
            #else
            return .number(Double(Float(x)))
            #endif
        }
        try addMathFn("hypot", length: 2) { vm, _, args in
            if args.isEmpty { return .number(0.0) }
            let mark = vm.tempRoots.count
            for a in args { _ = vm.pushTempRoot(a) }
            defer { vm.popTempRoots(to: mark) }
            var vals: [Double] = []
            vals.reserveCapacity(args.count)
            var hasInf = false
            var hasNaN = false
            var maxAbs = 0.0
            for i in 0..<args.count {
                let n = try vm.toNumberThrowing(vm.tempRoot(at: mark + i))
                if n.isInfinite { hasInf = true }
                else if n.isNaN { hasNaN = true }
                else {
                    let av = fabs(n)
                    if av > maxAbs { maxAbs = av }
                }
                vals.append(n)
            }
            if hasInf { return .number(.infinity) }
            if hasNaN { return .nan }
            if maxAbs == 0.0 { return .number(0.0) }
            var sum = 0.0
            var comp = 0.0
            for v in vals {
                let scaled = v / maxAbs
                let sq = scaled * scaled
                let y = sq - comp
                let t = sum + y
                comp = (t - sum) - y
                sum = t
            }
            return .number(maxAbs * sqrt(sum))
        }
        try addMathFn("imul", length: 2) { vm, _, args in
            let a = args.count > 0 ? ch_f64_to_i32(try vm.toNumberThrowing(args[0])) : 0
            let b = args.count > 1 ? ch_f64_to_i32(try vm.toNumberThrowing(args[1])) : 0
            return .number(Double(a &* b))
        }
        try addMathFn("log", length: 1) { vm, _, args in
            .number(log(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("log1p", length: 1) { vm, _, args in
            .number(log1p(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("log10", length: 1) { vm, _, args in
            .number(log10(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("log2", length: 1) { vm, _, args in
            .number(log2(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("max", length: 2) { vm, _, args in
            let mark = vm.tempRoots.count
            for a in args { _ = vm.pushTempRoot(a) }
            defer { vm.popTempRoots(to: mark) }
            var m = -Double.infinity
            var sawNaN = false
            for i in 0..<args.count {
                let n = try vm.toNumberThrowing(vm.tempRoot(at: mark + i))
                if n.isNaN { sawNaN = true; continue }
                if !sawNaN {
                    if n > m || (n == 0.0 && m == 0.0 && n.sign == .plus && m.sign == .minus) {
                        m = n
                    }
                }
            }
            return sawNaN ? .nan : .number(m)
        }
        try addMathFn("min", length: 2) { vm, _, args in
            let mark = vm.tempRoots.count
            for a in args { _ = vm.pushTempRoot(a) }
            defer { vm.popTempRoots(to: mark) }
            var m = Double.infinity
            var sawNaN = false
            for i in 0..<args.count {
                let n = try vm.toNumberThrowing(vm.tempRoot(at: mark + i))
                if n.isNaN { sawNaN = true; continue }
                if !sawNaN {
                    if n < m || (n == 0.0 && m == 0.0 && n.sign == .minus && m.sign == .plus) {
                        m = n
                    }
                }
            }
            return sawNaN ? .nan : .number(m)
        }
        try addMathFn("pow", length: 2) { vm, _, args in
            let base = args.count > 0 ? try vm.toNumberThrowing(args[0]) : .nan
            let exponent = args.count > 1 ? try vm.toNumberThrowing(args[1]) : .nan
            return .number(ch_js_math_pow(base, exponent))
        }
        try addMathFn("random", length: 0) { _, _, _ in
            .number(Double.random(in: 0.0..<1.0))
        }
        try addMathFn("round", length: 1) { vm, _, args in
            let x = args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])
            if !x.isFinite || x == 0.0 { return .number(x) }
            if x < 0.0 && x >= -0.5 { return .number(-0.0) }
            if x > 0.0 && x < 0.5 { return .number(0.0) }
            let f = floor(x)
            if x - f >= 0.5 { return .number(f + 1.0) }
            return .number(f)
        }
        try addMathFn("sign", length: 1) { vm, _, args in
            let x = args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])
            if x.isNaN || x == 0.0 { return .number(x) }
            return .number(x > 0.0 ? 1.0 : -1.0)
        }
        try addMathFn("sin", length: 1) { vm, _, args in
            .number(sin(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("sinh", length: 1) { vm, _, args in
            .number(sinh(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("sqrt", length: 1) { vm, _, args in
            .number(sqrt(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("sumPrecise", length: 1) { vm, _, args in
            let items = args.first ?? .undefined
            if items.isNull || items.isUndefined {
                throw VMError.jsException("TypeError: Math.sumPrecise requires an iterable")
            }
            let mark = vm.pushTempRoot(items)
            defer { vm.popTempRoots(to: mark) }
            let (itIdx, nextIdx) = try vm.openIterator(itemsIdx: mark, notIterable: "Math.sumPrecise argument is not iterable")
            var state: Int = 0 // 0 = -0.0, 1 = finite, 2 = +inf, 3 = -inf, 4 = NaN
            // Exact 2176-bit (34 x UInt64) Kulisch superaccumulators for positive and negative finite doubles
            var posLimbs = [UInt64](repeating: 0, count: 34)
            var negLimbs = [UInt64](repeating: 0, count: 34)
            @inline(__always)
            func addMag(_ limbs: inout [UInt64], sig: UInt64, bitPos: Int) {
                var word = bitPos >> 6
                let shift = bitPos & 63
                let lo = sig << shift
                let hi = shift == 0 ? 0 : (sig >> (64 - shift))
                let (s0, c0) = limbs[word].addingReportingOverflow(lo)
                limbs[word] = s0
                word += 1
                var carry: UInt64 = c0 ? 1 : 0
                if hi != 0 || carry != 0 {
                    let (s1, c1) = limbs[word].addingReportingOverflow(hi)
                    let (s2, c2) = s1.addingReportingOverflow(carry)
                    limbs[word] = s2
                    carry = (c1 ? 1 : 0) + (c2 ? 1 : 0)
                    word += 1
                    while carry != 0 && word < 34 {
                        let (sn, cn) = limbs[word].addingReportingOverflow(carry)
                        limbs[word] = sn
                        carry = cn ? 1 : 0
                        word += 1
                    }
                }
            }
            while let elem = try vm.iteratorStepValue(iterIdx: itIdx, nextIdx: nextIdx) {
                guard let n = elem.asNumber else {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                    throw VMError.jsException("TypeError: Math.sumPrecise element is not a number")
                }
                if state == 4 { continue }
                if n.isNaN { state = 4; continue }
                if n == .infinity {
                    state = (state == 3) ? 4 : 2
                    continue
                }
                if n == -.infinity {
                    state = (state == 2) ? 4 : 3
                    continue
                }
                if state == 2 || state == 3 { continue }
                if n == 0.0 {
                    if n.sign == .plus && state == 0 { state = 1 }
                    continue
                }
                state = 1
                let bits = n.bitPattern
                let isNeg = (bits >> 63) != 0
                let rawExp = Int((bits >> 52) & 0x7FF)
                let frac = bits & ((UInt64(1) << 52) - 1)
                let sig: UInt64 = rawExp == 0 ? frac : ((UInt64(1) << 52) | frac)
                let bitPos = rawExp == 0 ? 0 : (rawExp - 1)
                if isNeg {
                    addMag(&negLimbs, sig: sig, bitPos: bitPos)
                } else {
                    addMag(&posLimbs, sig: sig, bitPos: bitPos)
                }
            }
            switch state {
            case 0: return .number(-0.0)
            case 2: return .number(.infinity)
            case 3: return .number(-.infinity)
            case 4: return .nan
            default:
                var cmp = 0
                for idx in stride(from: 33, through: 0, by: -1) {
                    if posLimbs[idx] != negLimbs[idx] {
                        cmp = posLimbs[idx] > negLimbs[idx] ? 1 : -1
                        break
                    }
                }
                if cmp == 0 { return .number(0.0) }
                let isNeg = cmp < 0
                var diff = [UInt64](repeating: 0, count: 34)
                var borrow: UInt64 = 0
                for idx in 0..<34 {
                    let a = isNeg ? negLimbs[idx] : posLimbs[idx]
                    let b = isNeg ? posLimbs[idx] : negLimbs[idx]
                    let (d1, b1) = a.subtractingReportingOverflow(b)
                    let (d2, b2) = d1.subtractingReportingOverflow(borrow)
                    diff[idx] = d2
                    borrow = (b1 || b2) ? 1 : 0
                }
                var topWord = 33
                while topWord > 0 && diff[topWord] == 0 { topWord -= 1 }
                let topBit = topWord * 64 + (63 - diff[topWord].leadingZeroBitCount)
                let msbExp = topBit - 1074
                if msbExp > 1023 {
                    return .number(isNeg ? -.infinity : .infinity)
                }
                let signBit: UInt64 = isNeg ? (UInt64(1) << 63) : 0
                if topBit < 52 {
                    return .number(Double(bitPattern: signBit | diff[0]))
                }
                let lsbPos = topBit - 52
                let w = lsbPos >> 6
                let sh = lsbPos & 63
                var mant: UInt64 = (diff[w] >> sh)
                if sh > 11 && w + 1 < 34 {
                    mant |= (diff[w + 1] << (64 - sh))
                }
                mant &= (UInt64(1) << 53) - 1
                var roundBit = false
                var sticky = false
                if lsbPos > 0 {
                    let rPos = lsbPos - 1
                    roundBit = ((diff[rPos >> 6] >> (rPos & 63)) & 1) != 0
                    if rPos > 0 {
                        let rw = rPos >> 6
                        let rsh = rPos & 63
                        if rsh > 0 && (diff[rw] & ((UInt64(1) << rsh) - 1)) != 0 {
                            sticky = true
                        }
                        if !sticky {
                            for k in 0..<rw {
                                if diff[k] != 0 { sticky = true; break }
                            }
                        }
                    }
                }
                if roundBit && (sticky || (mant & 1) != 0) {
                    mant += 1
                }
                var exp = msbExp
                if mant == (UInt64(1) << 53) {
                    mant >>= 1
                    exp += 1
                    if exp > 1023 {
                        return .number(isNeg ? -.infinity : .infinity)
                    }
                }
                let biasedExp = UInt64(exp + 1023) << 52
                let fracBits = mant & ((UInt64(1) << 52) - 1)
                return .number(Double(bitPattern: signBit | biasedExp | fracBits))
            }
        }
        try addMathFn("tan", length: 1) { vm, _, args in
            .number(tan(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("tanh", length: 1) { vm, _, args in
            .number(tanh(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try addMathFn("trunc", length: 1) { vm, _, args in
            .number(trunc(args.isEmpty ? .nan : try vm.toNumberThrowing(args[0])))
        }
        try defineBuiltin(.object(globalObject), name: "Math", value: mathObj, attrs: .builtinMethod)

        // 4. console (log, info, debug, warn, error) and performance.now()
        let consolePtr = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        let consoleObj = JSValue.object(consolePtr)
        let consoleLogFn = try registerNativeFunction({ vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            vm.consoleOutput.append(line)
            vm.onConsoleLog?(line)
            return .undefined
        }, name: "log", length: 0)
        try setProperty(consoleObj, atomId: internAtom("log"), value: consoleLogFn)
        try setProperty(consoleObj, atomId: internAtom("info"), value: try registerNativeFunction({ vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            vm.consoleOutput.append(line)
            vm.onConsoleLog?(line)
            return .undefined
        }, name: "info", length: 0))
        try setProperty(consoleObj, atomId: internAtom("debug"), value: try registerNativeFunction({ vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            vm.consoleOutput.append(line)
            vm.onConsoleLog?(line)
            return .undefined
        }, name: "debug", length: 0))
        try setProperty(consoleObj, atomId: internAtom("warn"), value: try registerNativeFunction({ vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            vm.consoleOutput.append(line)
            (vm.onConsoleWarn ?? vm.onConsoleLog)?(line)
            return .undefined
        }, name: "warn", length: 0))
        try setProperty(consoleObj, atomId: internAtom("error"), value: try registerNativeFunction({ vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            vm.consoleOutput.append(line)
            (vm.onConsoleError ?? vm.onConsoleLog)?(line)
            return .undefined
        }, name: "error", length: 0))
        try setGlobal("console", consoleObj)

        let perfPtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let perfObj = JSValue.object(perfPtr)
        try defineBuiltin(perfObj, name: "now", value: try registerNativeFunction({ vm, _, _ in
            let elapsedNs = ChamoisPlatform.monotonicNanoseconds() &- vm.vmStartUptimeNs
            return .number(Double(elapsedNs) / 1_000_000.0)
        }, name: "now", length: 0), attrs: .builtinMethod)
        try defineBuiltin(perfObj, name: "timeOrigin", value: .number(vmTimeOriginMs), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "performance", value: perfObj, attrs: .builtinMethod)

        // 5. ArrayBuffer, TypedArrays, DataView, Map, Set, WeakMap, WeakSet, Proxy
        try installCollectionsAndTypedArrays()

        // 6. Array & Array.prototype
        let arrCtor = try registerNativeFunction({ vm, _, args in
            if args.count == 1, let n = args[0].asNumber {
                if !n.isFinite || n < 0 || n.rounded() != n || n > 4294967295.0 {
                    throw VMError.jsException("RangeError: Invalid array length")
                }
                let len = Int(n)
                if len > JSVM.denseArrayPreallocLimit {
                    return try vm.allocSparseArray(length: UInt32(len))
                }
                let arr = try vm.allocArray(capacity: max(len, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                if len > 0, let ptr = arr.asPtr {
                    let ac = vm.heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self)
                    let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
                    let sa = vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                    let slots = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for i in 0..<len { slots[i] = CH_SV_EMPTY }
                    sa.pointee.len = UInt32(len)
                    ac.pointee.header.extra = UInt32(len)
                }
                return arr
            }
            let mark = vm.tempRoots.count
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            let arr = try vm.allocArray(capacity: max(args.count, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            for r in argRoots {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: r))
            }
            return vm.tempRoot(at: arrIdx)
        }, name: "Array", length: 1, isConstructor: true, prototype: arrayProto)
        try defineBuiltin(arrCtor, name: "isArray", value: try registerNativeFunction({ vm, _, args in
            guard let a0 = args.first else { return .bool(false) }
            return .bool(try vm.isArrayThrowing(a0))
        }, name: "isArray", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrCtor, atomId: internAtom("isArray")), CH_NATIVE_FAST_ARRAY_IS_ARRAY)
        let arrSpeciesGetter = try registerNativeFunction({ _, thisVal, _ in
            thisVal
        }, name: "get [Symbol.species]", length: 0)
        try defineJSAccessor(on: arrCtor, name: "\(JSVM.symPrefix)species", getter: arrSpeciesGetter, setter: nil, mergeExisting: false, attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "Array", value: arrCtor, attrs: .builtinMethod)

        // C does the common cases (ch_interp_object_to_string) with the entries of `recordObjectTag`.
        let objToStringImpl: NativeFunction = { vm, thisVal, _ in
            if thisVal.isUndefined { return try vm.allocString("[object Undefined]") }
            if thisVal.isNull { return try vm.allocString("[object Null]") }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let builtin = try vm.builtinObjectTag(thisVal)
            let tagVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.atom(.toStringTag))
            if tagVal.isString && !vm.isSymbolValue(tagVal), let tagStr = vm.readString(tagVal) {
                return try vm.allocString("[object \(tagStr)]")
            }
            if builtin.cacheTag != 0 && tagVal.isUndefined {
                vm.recordObjectTag(vm.tempRoot(at: mark), tag: builtin.cacheTag)
            }
            return try vm.allocString("[object \(builtin.name)]")
        }

        let arrProtoVal = JSValue.object(arrayProto)
        try defineOwnProperty(arrProtoVal, atomId: internAtom("length"), value: .number(0), attrs: [.writable])
        try defineBuiltin(arrProtoVal, name: "constructor", value: arrCtor, attrs: .builtinMethod)
        let arrayPushFn = try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let argCount = args.count
            for a in args { _ = vm.pushTempRoot(a) }
            defer { vm.popTempRoots(to: mark) }
            if vm.isArrayValue(vm.tempRoot(at: mark)), let p0 = vm.tempRoot(at: mark).asPtr, !p0.isNull {
                let ac0 = vm.heap.rawPtr(p0).load(as: ChArrayCell.self)
                let fastOk = ac0.storage != 0
                    && ac0.proto == vm.arrayProto.raw
                    && (ac0.header.flags & UInt8(CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) == 0
                    && vm.isArrayLengthWritable(p0)
                    && (argCount == 0 || vm.arrayStoresDensely(p0, index: Int(ac0.header.extra) + argCount - 1))
                    && (vm.numberKeysAbsent(on: vm.arrayProto)
                        || !(0..<argCount).contains { vm.arrayProtoChainHasIndex(Int(ac0.header.extra) + $0) })
                if fastOk {
                    for i in 0..<argCount {
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: vm.tempRoot(at: mark + 1 + i))
                    }
                    if let p = vm.tempRoot(at: mark).asPtr {
                        let hdr = vm.heap.rawPtr(p).load(as: ChCellHeader.self)
                        return .number(Double(hdr.extra))
                    }
                    return .number(0)
                }
            }
            var len = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if Double(len) + Double(argCount) > 9_007_199_254_740_991.0 {
                throw VMError.jsException("TypeError: Array length exceeds 2^53 - 1")
            }
            for i in 0..<argCount {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(len)), value: vm.tempRoot(at: mark + 1 + i), strict: true)
                len += 1
            }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(Double(len)), strict: true)
            return .number(Double(len))
        }, name: "push", length: 1)
        try defineBuiltin(arrProtoVal, name: "push", value: arrayPushFn, attrs: .builtinMethod)
        setNativeFastKind(arrayPushFn, CH_NATIVE_FAST_ARRAY_PUSH)
        if statePtr.pointee.arrayPushNativeId == 0, let p = arrayPushFn.asPtr, !p.isNull {
            statePtr.pointee.arrayPushNativeId = heap.rawPtr(p).load(as: ChCellHeader.self).extra
        }
        let arrayPopFn = try registerNativeFunction({ vm, thisVal, _ in
            let obj = try vm.toObjectThrowing(thisVal)
            if obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
                let ac = vm.heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self)
                if UInt32(ac.pointee.header.kind) == CH_CELL_ARRAY &&
                   (ac.pointee.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) == 0 {
                    let len = Int(ac.pointee.header.extra)
                    if len == 0 {
                        if vm.isArrayLengthWritable(ptr) { return .undefined }
                    } else {
                        let idx = len - 1
                        if ac.pointee.storage != 0 {
                            var out: UInt64 = CH_ETAG_UNDEFINED
                            if ch_get_elem_fast(vm.statePtr, vm.statePtr.pointee.cageBase, obj.raw, JSValue.number(Double(idx)).raw, &out) != 0 {
                                ac.pointee.header.extra = UInt32(idx)
                                let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
                                if ac.pointee.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                                    vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChDoubleArrayCell.self).pointee.len = UInt32(idx)
                                } else {
                                    vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self).pointee.len = UInt32(idx)
                                }
                                return JSValue(raw: out)
                            }
                        }
                    }
                }
            }
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if len == 0 {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(0), strict: true)
                return .undefined
            }
            let idx = len - 1
            let keyStr = String(idx)
            let el = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr))
            let elIdx = vm.pushTempRoot(el)
            try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: keyStr)
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(Double(idx)), strict: true)
            return vm.tempRoot(at: elIdx)
        }, name: "pop", length: 0)
        setNativeFastKind(arrayPopFn, CH_NATIVE_FAST_ARRAY_POP)
        try defineBuiltin(arrProtoVal, name: "pop", value: arrayPopFn, attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "map", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: Array.prototype.map callback is not a function")
            }
            let (outArr, isPlain) = try vm.arraySpeciesCreate(vm.tempRoot(at: mark), length: Double(len64))
            let outIdx = vm.pushTempRoot(outArr)
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: 0, maxExclusive: len64).sorted()
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    let mapped = try vm.call(
                        vm.tempRoot(at: cbIdx),
                        thisVal: vm.tempRoot(at: thisArgIdx),
                        args: [elem, .number(Double(k)), vm.tempRoot(at: mark)]
                    )
                    try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(k), value: mapped)
                }
                return vm.tempRoot(at: outIdx)
            }
            let len = vm.indexLoopCount(vm.tempRoot(at: mark), length: len64)
            for i in 0..<len {
                if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                let mapped = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
                if isPlain && vm.arrayStoresDensely(vm.tempRoot(at: outIdx), index: Int64(i)) {
                    try vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: outIdx), index: i, value: mapped)
                } else {
                    try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(i), value: mapped)
                }
            }
            return vm.tempRoot(at: outIdx)
        }, name: "map", length: 1), attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "forEach", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: Array.prototype.forEach callback is not a function")
            }
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: 0, maxExclusive: len64).sorted()
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    _ = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(k)), vm.tempRoot(at: mark)])
                }
                return .undefined
            }
            let len = vm.indexLoopCount(vm.tempRoot(at: mark), length: len64)
            for i in 0..<len {
                if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                _ = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
            }
            return .undefined
        }, name: "forEach", length: 1), attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "filter", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: Array.prototype.filter callback is not a function")
            }
            let (outArr, isPlain) = try vm.arraySpeciesCreate(vm.tempRoot(at: mark), length: 0)
            let outIdx = vm.pushTempRoot(outArr)
            var toIdx = 0
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: 0, maxExclusive: len64).sorted()
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    let elemRoot = vm.pushTempRoot(elem)
                    let keep = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: elemRoot), .number(Double(k)), vm.tempRoot(at: mark)])
                    if vm.isTruthy(keep) {
                        if isPlain {
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: elemRoot))
                        } else {
                            try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(toIdx), value: vm.tempRoot(at: elemRoot))
                        }
                        toIdx += 1
                    }
                    vm.popTempRoots(to: elemRoot)
                }
                return vm.tempRoot(at: outIdx)
            }
            let len = vm.indexLoopCount(vm.tempRoot(at: mark), length: len64)
            for i in 0..<len {
                if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                let elemRoot = vm.pushTempRoot(elem)
                let keep = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [vm.tempRoot(at: elemRoot), .number(Double(i)), vm.tempRoot(at: mark)]
                )
                if vm.isTruthy(keep) {
                    if isPlain {
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: elemRoot))
                    } else {
                        try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(toIdx), value: vm.tempRoot(at: elemRoot))
                    }
                    toIdx += 1
                }
                vm.popTempRoots(to: elemRoot)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "filter", length: 1), attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "reduce", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let initIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: Array.prototype.reduce callback is not a function")
            }
            var hasAcc = initIdx >= 0
            let accIdx = vm.pushTempRoot(hasAcc ? vm.tempRoot(at: initIdx) : .undefined)
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: 0, maxExclusive: len64).sorted()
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
            let len = vm.indexLoopCount(vm.tempRoot(at: mark), length: len64)
            for i in 0..<len {
                if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                if !hasAcc {
                    vm.tempRoots[accIdx] = elem
                    hasAcc = true
                } else {
                    let next = try vm.call(
                        vm.tempRoot(at: cbIdx),
                        thisVal: .undefined,
                        args: [vm.tempRoot(at: accIdx), elem, .number(Double(i)), vm.tempRoot(at: mark)]
                    )
                    vm.tempRoots[accIdx] = next
                }
            }
            if !hasAcc {
                throw VMError.jsException("TypeError: Reduce of empty array with no initial value")
            }
            return vm.tempRoot(at: accIdx)
        }, name: "reduce", length: 1), attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "some", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: Array.prototype.some callback is not a function")
            }
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: 0, maxExclusive: len64).sorted()
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(k)), vm.tempRoot(at: mark)])
                    if vm.isTruthy(res) { return .bool(true) }
                }
                return .bool(false)
            }
            let len = vm.indexLoopCount(vm.tempRoot(at: mark), length: len64)
            for i in 0..<len {
                if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                let res = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
                if vm.isTruthy(res) { return .bool(true) }
            }
            return .bool(false)
        }, name: "some", length: 1), attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "every", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, vm.isCallable(vm.tempRoot(at: cbIdx)) else {
                throw VMError.jsException("TypeError: Array.prototype.every callback is not a function")
            }
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: 0, maxExclusive: len64).sorted()
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(k)), vm.tempRoot(at: mark)])
                    if !vm.isTruthy(res) { return .bool(false) }
                }
                return .bool(true)
            }
            let len = vm.indexLoopCount(vm.tempRoot(at: mark), length: len64)
            for i in 0..<len {
                if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                let res = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
                if !vm.isTruthy(res) { return .bool(false) }
            }
            return .bool(true)
        }, name: "every", length: 1), attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "join", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let sepArgIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            var separator = WTF8Builder()
            if sepArgIdx < 0 || vm.tempRoot(at: sepArgIdx).isUndefined {
                separator.append(",")
            } else {
                try vm.appendString(of: vm.tempRoot(at: sepArgIdx), to: &separator)
            }
            var out = WTF8Builder()
            for i in 0..<len {
                if i > 0 { separator.bytes.withUnsafeBufferPointer { out.append($0) } }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                if !elem.isUndefined && !elem.isNull { try vm.appendString(of: elem, to: &out) }
            }
            return try vm.allocString(out)
        }, name: "join", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("join")), CH_NATIVE_FAST_ARRAY_JOIN)
        let arrToStringFn = try registerNativeFunction({ vm, thisVal, _ in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let joinFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("join"))
            if vm.isCallable(joinFn) {
                return try vm.call(joinFn, thisVal: vm.tempRoot(at: mark), args: [])
            }
            return try objToStringImpl(vm, vm.tempRoot(at: mark), UnsafeBufferPointer(start: nil, count: 0))
        }, name: "toString", length: 0)
        try defineBuiltin(arrProtoVal, name: "toString", value: arrToStringFn, attrs: .builtinMethod)
        try defineBuiltin(.object(typedArrayProto), name: "toString", value: arrToStringFn, attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "slice", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            let startD = a0 >= 0 && !vm.tempRoot(at: a0).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let endD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : Double(len64)
            func rel64(_ d: Double, _ len: Int64) -> Int64 {
                if d.isNaN { return 0 }
                if !d.isFinite { return d < 0 ? 0 : len }
                let t = trunc(d)
                if t < 0 { let r = Double(len) + t; return r <= 0 ? 0 : Int64(r) }
                return t >= Double(len) ? len : Int64(t)
            }
            let s64 = rel64(startD, len64)
            let e64 = rel64(endD, len64)
            let count64 = max(e64 - s64, 0)
            let (outArr, isPlain) = try vm.arraySpeciesCreate(vm.tempRoot(at: mark), length: Double(count64))
            let outIdx = vm.pushTempRoot(outArr)
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: count64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: s64, maxExclusive: e64).sorted()
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(k - s64), value: elem)
                }
                if !isPlain {
                    try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("length"), value: .number(Double(count64)), strict: true)
                }
                return vm.tempRoot(at: outIdx)
            }
            var n: Int64 = 0
            var k = s64
            while k < e64 {
                if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k) {
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    if isPlain && vm.arrayStoresDensely(vm.tempRoot(at: outIdx), index: n) {
                        try vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: outIdx), index: Int(n), value: elem)
                    } else {
                        try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(n), value: elem)
                    }
                }
                k += 1
                n += 1
            }
            if !isPlain {
                try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("length"), value: .number(Double(n)), strict: true)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "slice", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("slice")), CH_NATIVE_FAST_ARRAY_SLICE)
        try defineBuiltin(arrProtoVal, name: "indexOf", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let fIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if len64 == 0 { return .number(-1) }
            let fromD = fIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: fIdx)) : 0.0
            let from64: Int64
            if fromD.isNaN { from64 = 0 }
            else if !fromD.isFinite { from64 = fromD < 0 ? 0 : len64 }
            else {
                let t = trunc(fromD)
                if t >= 0 { from64 = t >= Double(len64) ? len64 : Int64(t) }
                else {
                    let rel = Double(len64) + t
                    from64 = rel <= 0 ? 0 : Int64(rel)
                }
            }
            if from64 >= len64 { return .number(-1) }
            let search = sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64 - from64) {
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: from64, maxExclusive: len64).sorted()
                for k in keys {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: k)) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    if vm.strictEqual(elem, sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined) { return .number(Double(k)) }
                }
                return .number(-1)
            }
            var i = from64
            while i < len64 {
                if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: i) {
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: i)
                    if vm.strictEqual(elem, sIdx >= 0 ? vm.tempRoot(at: sIdx) : search) { return .number(Double(i)) }
                }
                i += 1
            }
            return .number(-1)
        }, name: "indexOf", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("indexOf")), CH_NATIVE_FAST_ARRAY_INDEX_OF)
        try defineBuiltin(arrProtoVal, name: "includes", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let sIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let fIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if len64 == 0 { return .bool(false) }
            let fromD = fIdx >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: fIdx)) : 0.0
            let from64: Int64
            if fromD.isNaN { from64 = 0 }
            else if !fromD.isFinite { from64 = fromD < 0 ? 0 : len64 }
            else {
                let t = trunc(fromD)
                if t >= 0 { from64 = t >= Double(len64) ? len64 : Int64(t) }
                else {
                    let rel = Double(len64) + t
                    from64 = rel <= 0 ? 0 : Int64(rel)
                }
            }
            if from64 >= len64 { return .bool(false) }
            if vm.iteratesSparsely(vm.tempRoot(at: mark), count: len64 - from64) {
                let search0 = sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined
                let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: mark), minInclusive: from64, maxExclusive: len64).sorted()
                var prev = from64
                for k in keys {
                    if k > prev && search0.isUndefined { return .bool(true) }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: k)
                    let search = sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined
                    if vm.sameValueZero(elem, search) { return .bool(true) }
                    prev = k + 1
                }
                if prev < len64 && (sIdx < 0 || vm.tempRoot(at: sIdx).isUndefined) { return .bool(true) }
                return .bool(false)
            }
            var i = from64
            while i < len64 {
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: i)
                let search = sIdx >= 0 ? vm.tempRoot(at: sIdx) : .undefined
                if vm.sameValueZero(elem, search) { return .bool(true) }
                i += 1
            }
            return .bool(false)
        }, name: "includes", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("includes")), CH_NATIVE_FAST_ARRAY_INCLUDES)
        let iterKinds: [(String, UInt32)] = [
            ("forEach", CH_NATIVE_FAST_ARRAY_FOR_EACH), ("map", CH_NATIVE_FAST_ARRAY_MAP), ("filter", CH_NATIVE_FAST_ARRAY_FILTER),
            ("some", CH_NATIVE_FAST_ARRAY_SOME), ("every", CH_NATIVE_FAST_ARRAY_EVERY),
            ("reduce", CH_NATIVE_FAST_ARRAY_REDUCE),
        ]
        for (name, kind) in iterKinds {
            setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom(name)), kind)
        }
        try defineBuiltin(arrProtoVal, name: "concat", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let (outArr, isPlain) = try vm.arraySpeciesCreate(vm.tempRoot(at: mark), length: 0)
            let outIdx = vm.pushTempRoot(outArr)
            var outLen: Int64 = 0

            func appendItem(_ itemIdx: Int) throws {
                let item = vm.tempRoot(at: itemIdx)
                let shouldSpread: Bool
                if item.isObject || item.isClosure {
                    let spreadable = try vm.getPropertyThrowing(item, atomId: vm.internAtom("\(JSVM.symPrefix)isConcatSpreadable"))
                    if !spreadable.isUndefined {
                        shouldSpread = vm.isTruthy(spreadable)
                    } else {
                        shouldSpread = try vm.isArrayThrowing(vm.tempRoot(at: itemIdx))
                    }
                } else {
                    shouldSpread = false
                }
                if shouldSpread {
                    let n64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: itemIdx))
                    if Double(outLen) + Double(n64) > 9_007_199_254_740_991.0 {
                        throw VMError.jsException("TypeError: Array length exceeds 2^53 - 1")
                    }
                    if vm.iteratesSparsely(vm.tempRoot(at: itemIdx), count: n64) {
                        let keys = try vm.collectSparseIntegerKeys(vm.tempRoot(at: itemIdx), minInclusive: 0, maxExclusive: n64).sorted()
                        for k in keys {
                            if !(try vm.hasIndexedElement(vm.tempRoot(at: itemIdx), index: k)) { continue }
                            let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: itemIdx), index: k)
                            try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(outLen + k), value: elem)
                        }
                        outLen += n64
                    } else {
                        var k: Int64 = 0
                        while k < n64 {
                            if try vm.hasIndexedElement(vm.tempRoot(at: itemIdx), index: k) {
                                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: itemIdx), index: k)
                                if isPlain && vm.arrayStoresDensely(vm.tempRoot(at: outIdx), index: outLen) {
                                    try vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: outIdx), index: Int(outLen), value: elem)
                                } else {
                                    try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(outLen), value: elem)
                                }
                            }
                            outLen += 1
                            k += 1
                        }
                    }
                } else {
                    if Double(outLen) + 1.0 > 9_007_199_254_740_991.0 {
                        throw VMError.jsException("TypeError: Array length exceeds 2^53 - 1")
                    }
                    if isPlain && vm.arrayStoresDensely(vm.tempRoot(at: outIdx), index: outLen) {
                        try vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: outIdx), index: Int(outLen), value: vm.tempRoot(at: itemIdx))
                    } else {
                        try vm.createDataPropertyOrThrow(vm.tempRoot(at: outIdx), key: String(outLen), value: vm.tempRoot(at: itemIdx))
                    }
                    outLen += 1
                }
            }
            try appendItem(mark)
            for r in argRoots { try appendItem(r) }
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("length"), value: .number(Double(outLen)), strict: true)
            return vm.tempRoot(at: outIdx)
        }, name: "concat", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("concat")), CH_NATIVE_FAST_ARRAY_CONCAT)
        try defineBuiltin(arrProtoVal, name: "reverse", value: try registerNativeFunction({ vm, thisVal, _ in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            if len64 <= 1 { return vm.tempRoot(at: mark) }
            if vm.isArrayValue(vm.tempRoot(at: mark)), let ptr = vm.tempRoot(at: mark).asPtr, !ptr.isNull {
                let ac = vm.heap.rawPtr(ptr).load(as: ChArrayCell.self)
                if ac.storage != 0 && (ac.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) == 0 {
                    let stPtr = HeapPtr32(unchecked: ac.storage)
                    let len = Int(len64)
                    if ac.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                        let da = vm.heap.rawPtr(stPtr).load(as: ChDoubleArrayCell.self)
                        if Int(da.len) == len {
                            let elems = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                            var lo = 0, hi = len - 1
                            while lo < hi {
                                let tmp = elems[lo]; elems[lo] = elems[hi]; elems[hi] = tmp
                                lo += 1; hi -= 1
                            }
                            return vm.tempRoot(at: mark)
                        }
                    } else {
                        let sa = vm.heap.rawPtr(stPtr).load(as: ChSmallValueArrayCell.self)
                        if Int(sa.len) == len {
                            let elems = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                            var hasHole = false
                            for i in 0..<len { if elems[i] == CH_SV_EMPTY { hasHole = true; break } }
                            if !hasHole {
                                var lo = 0, hi = len - 1
                                while lo < hi {
                                    let tmp = elems[lo]; elems[lo] = elems[hi]; elems[hi] = tmp
                                    lo += 1; hi -= 1
                                }
                                return vm.tempRoot(at: mark)
                            }
                        }
                    }
                }
            }
            // Generic ES 23.1.3.25 Array.prototype.reverse
            let mid = len64 / 2
            var lo: Int64 = 0
            while lo < mid {
                let hi = len64 - lo - 1
                let loKey = String(lo)
                let hiKey = String(hi)
                let loExists = try vm.hasIndexedElement(vm.tempRoot(at: mark), index: lo)
                let loValIdx = loExists ? vm.pushTempRoot(try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: lo)) : -1
                let hiExists = try vm.hasIndexedElement(vm.tempRoot(at: mark), index: hi)
                let hiValIdx = hiExists ? vm.pushTempRoot(try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: hi)) : -1
                if loExists && hiExists {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(loKey), value: vm.tempRoot(at: hiValIdx), strict: true)
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(hiKey), value: vm.tempRoot(at: loValIdx), strict: true)
                } else if !loExists && hiExists {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(loKey), value: vm.tempRoot(at: hiValIdx), strict: true)
                    try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: hiKey)
                } else if loExists && !hiExists {
                    try vm.deletePropertyOrThrow(vm.tempRoot(at: mark), key: loKey)
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(hiKey), value: vm.tempRoot(at: loValIdx), strict: true)
                }
                if loValIdx >= 0 { vm.popTempRoots(to: loValIdx) }
                else if hiValIdx >= 0 { vm.popTempRoots(to: hiValIdx) }
                lo += 1
            }
            return vm.tempRoot(at: mark)
        }, name: "reverse", length: 0), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrProtoVal, atomId: internAtom("reverse")), CH_NATIVE_FAST_ARRAY_REVERSE)

        // 7. String & String.prototype
        let strCtor = try registerNativeFunction({ vm, _, args in
            if args.isEmpty { return try vm.allocString("") }
            if vm.isSymbolValue(args[0]) {
                let desc = vm.symbolDescription(args[0]) ?? ""
                return try vm.allocString("Symbol(\(desc))")
            }
            return try vm.toJSStringValue(args[0])
        }, name: "String", length: 1, isConstructor: true, constructor: { vm, _, args in
            let strVal = args.isEmpty ? try vm.allocString("") : try vm.toJSStringValue(args[0])
            let mark = vm.pushTempRoot(strVal)
            let units = vm.readStringUTF16(vm.tempRoot(at: mark))
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.stringProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            defer { vm.popTempRoots(to: mark) }
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: vm.internAtom(JSVM.symPrim), value: vm.tempRoot(at: mark), attrs: .builtinConst)
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: vm.internAtom("length"), value: .number(Double(units.count)), attrs: .builtinConst)
            for idx in 0..<units.count {
                let ch = try vm.allocStringFromUTF16Slice(units, start: idx, end: idx + 1)
                try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: vm.internAtom(String(idx)), value: ch, attrs: [.enumerable])
            }
            return vm.tempRoot(at: objIdx)
        }, prototype: stringProto)
        let strFromCharCodeFn = try registerNativeFunction({ vm, _, args in
            let mark = vm.tempRoots.count
            var roots: [Int] = []
            roots.reserveCapacity(args.count)
            for a in args { roots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            var units: [UInt16] = []
            units.reserveCapacity(args.count)
            for r in roots {
                let n = ch_f64_to_i32(try vm.toNumberThrowing(vm.tempRoot(at: r)))
                units.append(UInt16(truncatingIfNeeded: n))
            }
            return try vm.allocStringFromUTF16Slice(units, start: 0, end: units.count)
        }, name: "fromCharCode", length: 1)
        setNativeFastKind(strFromCharCodeFn, CH_NATIVE_FAST_STR_FROM_CHAR_CODE)
        try defineBuiltin(strCtor, name: "fromCharCode", value: strFromCharCodeFn, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "String", value: strCtor, attrs: .builtinMethod)
        setNativeFastKind(strCtor, CH_NATIVE_FAST_TO_STRING)

        let strProtoVal = JSValue.object(stringProto)
        try defineOwnProperty(strProtoVal, atomId: internAtom(JSVM.symPrim), value: try allocString("", oldGen: true), attrs: [])
        try defineBuiltin(strProtoVal, name: "length", value: .number(0), attrs: [])
        try defineBuiltin(strProtoVal, name: "constructor", value: strCtor, attrs: .builtinMethod)
        try defineBuiltin(strProtoVal, name: "toString", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isString && !vm.isSymbolValue(thisVal) { return thisVal }
            if vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                if pv.isString && !vm.isSymbolValue(pv) { return pv }
            }
            throw VMError.jsException("TypeError: String.prototype.toString requires a string")
        }, name: "toString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(strProtoVal, name: "valueOf", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isString && !vm.isSymbolValue(thisVal) { return thisVal }
            if vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                if pv.isString && !vm.isSymbolValue(pv) { return pv }
            }
            throw VMError.jsException("TypeError: String.prototype.valueOf requires a string")
        }, name: "valueOf", length: 0), attrs: .builtinMethod)
        try defineBuiltin(strProtoVal, name: "charCodeAt", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.charCodeAt called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let curThis = vm.tempRoot(at: mark)
            if vm.isAsciiString(curThis) {
                // ASCII strings index by byte. ToString(this) is the identity for a string, so
                // running ToNumber(pos) first is not observable; re-read the rooted string after it.
                let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
                guard let bytes = vm.readStringBytes(vm.tempRoot(at: mark)) else { return .nan }
                let idx = idxD.isNaN ? 0 : safeBoundedInt(idxD, min: -1, max: bytes.count)
                guard idx >= 0 && idx < bytes.count else { return .nan }
                return .number(Double(bytes[idx]))
            }
            let units: [UInt16] = curThis.isString ? vm.readStringUTF16(curThis) : Array(try vm.toJSString(curThis).utf16)
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let idx = idxD.isNaN ? 0 : safeBoundedInt(idxD, min: -1, max: units.count)
            guard idx >= 0 && idx < units.count else { return .nan }
            return .number(Double(units[idx]))
        }, name: "charCodeAt", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("charCodeAt")), CH_NATIVE_FAST_STR_CHAR_CODE_AT)
        try defineBuiltin(strProtoVal, name: "charAt", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.charAt called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let curThis = vm.tempRoot(at: mark)
            if vm.isAsciiString(curThis) {
                // Same order argument as charCodeAt. Copy the byte out before the allocation can move it.
                let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
                guard let bytes = vm.readStringBytes(vm.tempRoot(at: mark)) else { return try vm.allocString("") }
                let idx = idxD.isNaN ? 0 : safeBoundedInt(idxD, min: -1, max: bytes.count)
                guard idx >= 0 && idx < bytes.count else { return try vm.allocString("") }
                var b = bytes[idx]
                if let c = vm.asciiCharString(b) { return c }
                return try withUnsafePointer(to: &b) { ptr in
                    try vm.allocStringInline(bytes: UnsafeBufferPointer(start: ptr, count: 1))
                }
            }
            let units: [UInt16] = curThis.isString ? vm.readStringUTF16(curThis) : Array(try vm.toJSString(curThis).utf16)
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let idx = idxD.isNaN ? 0 : safeBoundedInt(idxD, min: -1, max: units.count)
            guard idx >= 0 && idx < units.count else { return try vm.allocString("") }
            var u = units[idx]
            return try withUnsafePointer(to: &u) { ptr in
                try vm.allocStringFromUTF16(ptr, count: 1)
            }
        }, name: "charAt", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("charAt")), CH_NATIVE_FAST_STR_CHAR_AT)
        try defineBuiltin(strProtoVal, name: "slice", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.slice called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let curThis = vm.tempRoot(at: mark)
            if curThis.isString, let ptr = curThis.asPtr, !ptr.isNull {
                let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if (hdr.flags & UInt8(CH_FLAG_ASCII)) != 0 {
                    let n = Int(hdr.extra)
                    let startD = a0 >= 0 && !vm.tempRoot(at: a0).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
                    let endD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : Double(n)
                    let start = resolveRelativeIndex(startD, length: n)
                    let end = resolveRelativeIndex(endD, length: n)
                    if start >= end { return try vm.allocString("") }
                    if start == 0 && end == n { return vm.tempRoot(at: mark) }
                    if let buf = vm.readStringBytes(vm.tempRoot(at: mark)) {
                        if end - start == 1, let cached = vm.asciiCharString(buf[start]) { return cached }
                        let slice = Array(buf[start..<end])
                        return try slice.withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
                    }
                }
            }
            let units = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            let n = units.count
            let startD = a0 >= 0 && !vm.tempRoot(at: a0).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let endD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : Double(n)
            let start = resolveRelativeIndex(startD, length: n)
            let end = resolveRelativeIndex(endD, length: n)
            if start >= end { return try vm.allocString("") }
            return try vm.allocStringFromUTF16Slice(units, start: start, end: end)
        }, name: "slice", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("slice")), CH_NATIVE_FAST_STR_SLICE)
        try defineBuiltin(strProtoVal, name: "substring", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.substring called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let curThis = vm.tempRoot(at: mark)
            if curThis.isString, let ptr = curThis.asPtr, !ptr.isNull {
                let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if (hdr.flags & UInt8(CH_FLAG_ASCII)) != 0 {
                    let n = Int(hdr.extra)
                    let startD = a0 >= 0 && !vm.tempRoot(at: a0).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
                    let endD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : Double(n)
                    var start = clampIndex(startD, limit: n)
                    var end = clampIndex(endD, limit: n)
                    if start > end { swap(&start, &end) }
                    if start == end { return try vm.allocString("") }
                    if start == 0 && end == n { return vm.tempRoot(at: mark) }
                    if let buf = vm.readStringBytes(vm.tempRoot(at: mark)) {
                        if end - start == 1, let cached = vm.asciiCharString(buf[start]) { return cached }
                        let slice = Array(buf[start..<end])
                        return try slice.withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
                    }
                }
            }
            let units = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            let n = units.count
            let startD = a0 >= 0 && !vm.tempRoot(at: a0).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let endD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : Double(n)
            var start = clampIndex(startD, limit: n)
            var end = clampIndex(endD, limit: n)
            if start > end { swap(&start, &end) }
            if start == end { return try vm.allocString("") }
            return try vm.allocStringFromUTF16Slice(units, start: start, end: end)
        }, name: "substring", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("substring")), CH_NATIVE_FAST_STR_SUBSTRING)
        try defineBuiltin(strProtoVal, name: "indexOf", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.indexOf called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let sUnits = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            let nUnits = a0 >= 0 ? try vm.toJSStringUTF16(vm.tempRoot(at: a0)) : Array("undefined".utf16)
            let posD = a1 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : 0.0
            let start = clampIndex(posD, limit: sUnits.count)
            if nUnits.isEmpty { return .number(Double(start)) }
            if nUnits.count > sUnits.count { return .number(-1) }
            let limit = sUnits.count - nUnits.count
            if start > limit { return .number(-1) }
            for i in start...limit {
                var match = true
                for j in 0..<nUnits.count {
                    if sUnits[i + j] != nUnits[j] { match = false; break }
                }
                if match { return .number(Double(i)) }
            }
            return .number(-1)
        }, name: "indexOf", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("indexOf")), CH_NATIVE_FAST_STR_INDEX_OF)
        try defineBuiltin(strProtoVal, name: "lastIndexOf", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.lastIndexOf called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let sUnits = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            let nUnits = a0 >= 0 ? try vm.toJSStringUTF16(vm.tempRoot(at: a0)) : Array("undefined".utf16)
            let posD = a1 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : Double.infinity
            let maxStart = sUnits.count - nUnits.count
            if maxStart < 0 { return .number(-1) }
            let start = posD.isNaN ? maxStart : clampIndex(posD, limit: maxStart)
            if nUnits.isEmpty { return .number(Double(start)) }
            for i in stride(from: start, through: 0, by: -1) {
                var match = true
                for j in 0..<nUnits.count {
                    if sUnits[i + j] != nUnits[j] { match = false; break }
                }
                if match { return .number(Double(i)) }
            }
            return .number(-1)
        }, name: "lastIndexOf", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("lastIndexOf")), CH_NATIVE_FAST_STR_LAST_INDEX_OF)
        try defineBuiltin(strProtoVal, name: "includes", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.includes called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let sUnits = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            if a0 >= 0, try vm.isRegExpThrowing(vm.tempRoot(at: a0)) {
                throw VMError.jsException("TypeError: First argument to String.prototype.includes must not be a regular expression")
            }
            let nUnits = a0 >= 0 ? try vm.toJSStringUTF16(vm.tempRoot(at: a0)) : Array("undefined".utf16)
            let pos = a1 >= 0 ? clampIndex(try vm.toNumberThrowing(vm.tempRoot(at: a1)), limit: sUnits.count) : 0
            if nUnits.isEmpty { return .bool(true) }
            if pos + nUnits.count > sUnits.count { return .bool(false) }
            for i in pos...(sUnits.count - nUnits.count) {
                var match = true
                for j in 0..<nUnits.count {
                    if sUnits[i + j] != nUnits[j] { match = false; break }
                }
                if match { return .bool(true) }
            }
            return .bool(false)
        }, name: "includes", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("includes")), CH_NATIVE_FAST_STR_INCLUDES)
        try defineBuiltin(strProtoVal, name: "startsWith", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.startsWith called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let sUnits = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            if a0 >= 0, try vm.isRegExpThrowing(vm.tempRoot(at: a0)) {
                throw VMError.jsException("TypeError: First argument to String.prototype.startsWith must not be a regular expression")
            }
            let nUnits = a0 >= 0 ? try vm.toJSStringUTF16(vm.tempRoot(at: a0)) : Array("undefined".utf16)
            let pos = a1 >= 0 ? clampIndex(try vm.toNumberThrowing(vm.tempRoot(at: a1)), limit: sUnits.count) : 0
            if pos + nUnits.count > sUnits.count { return .bool(false) }
            for j in 0..<nUnits.count {
                if sUnits[pos + j] != nUnits[j] { return .bool(false) }
            }
            return .bool(true)
        }, name: "startsWith", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("startsWith")), CH_NATIVE_FAST_STR_STARTS_WITH)
        try defineBuiltin(strProtoVal, name: "endsWith", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.endsWith called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let sUnits = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            if a0 >= 0, try vm.isRegExpThrowing(vm.tempRoot(at: a0)) {
                throw VMError.jsException("TypeError: First argument to String.prototype.endsWith must not be a regular expression")
            }
            let nUnits = a0 >= 0 ? try vm.toJSStringUTF16(vm.tempRoot(at: a0)) : Array("undefined".utf16)
            let endPos = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined
                ? clampIndex(try vm.toNumberThrowing(vm.tempRoot(at: a1)), limit: sUnits.count)
                : sUnits.count
            let start = endPos - nUnits.count
            if start < 0 { return .bool(false) }
            for j in 0..<nUnits.count {
                if sUnits[start + j] != nUnits[j] { return .bool(false) }
            }
            return .bool(true)
        }, name: "endsWith", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("endsWith")), CH_NATIVE_FAST_STR_ENDS_WITH)
        try defineBuiltin(strProtoVal, name: "split", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.split called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            // Step 2: delegate to separator[Symbol.split] if separator is an Object
            if a0 >= 0 {
                let sepVal = vm.tempRoot(at: a0)
                if sepVal.isObject || sepVal.isClosure {
                    if let splitter = try vm.getMethodThrowing(sepVal, atomId: vm.internAtom(JSVM.symSplit)) {
                        let spIdx = vm.pushTempRoot(splitter)
                        let limArg = a1 >= 0 ? vm.tempRoot(at: a1) : .undefined
                        return try vm.call(vm.tempRoot(at: spIdx), thisVal: vm.tempRoot(at: a0), args: [vm.tempRoot(at: mark), limArg])
                    }
                }
            }

            let sVal = try vm.toJSStringValue(vm.tempRoot(at: mark))
            let sIdx = vm.pushTempRoot(sVal)
            let lim: UInt32
            if a1 < 0 || vm.tempRoot(at: a1).isUndefined {
                lim = UInt32.max
            } else {
                lim = ch_f64_to_u32(try vm.toNumberThrowing(vm.tempRoot(at: a1)))
            }
            let sepIsUndefined = (a0 < 0 || vm.tempRoot(at: a0).isUndefined)
            let sepUnits: [UInt16] = sepIsUndefined ? [] : try vm.toJSStringUTF16(vm.tempRoot(at: a0))
            let arr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            if lim == 0 { return vm.tempRoot(at: arrIdx) }
            if sepIsUndefined {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: sIdx))
                return vm.tempRoot(at: arrIdx)
            }
            let sUnits = vm.readStringUTF16(vm.tempRoot(at: sIdx))
            let sLen = sUnits.count
            let rLen = sepUnits.count
            if rLen == 0 {
                let count = Int(min(UInt64(sLen), UInt64(lim)))
                for i in 0..<count {
                    let piece = try vm.allocStringFromUTF16Slice(sUnits, start: i, end: i + 1)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: piece)
                }
                return vm.tempRoot(at: arrIdx)
            }
            if sLen == 0 {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: sIdx))
                return vm.tempRoot(at: arrIdx)
            }
            var count: UInt32 = 0
            var p = 0
            var q = 0
            while q + rLen <= sLen {
                var matched = true
                for j in 0..<rLen {
                    if sUnits[q + j] != sepUnits[j] { matched = false; break }
                }
                if matched {
                    let piece = try vm.allocStringFromUTF16Slice(sUnits, start: p, end: q)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: piece)
                    count += 1
                    if count == lim { return vm.tempRoot(at: arrIdx) }
                    p = q + rLen
                    q = p
                } else {
                    q += 1
                }
            }
            let tail = try vm.allocStringFromUTF16Slice(sUnits, start: p, end: sLen)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: tail)
            return vm.tempRoot(at: arrIdx)
        }, name: "split", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("split")), CH_NATIVE_FAST_STR_SPLIT)
        try defineBuiltin(strProtoVal, name: "toLowerCase", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.toLowerCase called on null or undefined") }
            return try vm.mapString(thisVal) { JSVM.jsToLowerCase($0) }
        }, name: "toLowerCase", length: 0), attrs: .builtinMethod)
        try defineBuiltin(strProtoVal, name: "toUpperCase", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.toUpperCase called on null or undefined") }
            return try vm.mapString(thisVal) { $0.uppercased() }
        }, name: "toUpperCase", length: 0), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("toUpperCase")), CH_NATIVE_FAST_STR_TO_UPPER)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("toLowerCase")), CH_NATIVE_FAST_STR_TO_LOWER)
        try defineBuiltin(strProtoVal, name: "trim", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.trim called on null or undefined") }
            return try vm.trimmedString(thisVal, start: true, end: true)
        }, name: "trim", length: 0), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("trim")), CH_NATIVE_FAST_STR_TRIM)
        let strIterProtoVal = JSValue.object(stringIterProto)
        let strIterStrAtom = internAtom("\(JSVM.internalPrefix)str")
        let strIterPosAtom = internAtom("\(JSVM.internalPrefix)pos")
        // One shape for all string iterators, with the slots that Dispatch.c reads (0 = the string,
        // 1 = the byte position).
        let strIterShape = shapes.transitionAdd(
            from: shapes.transitionAdd(
                from: shapes.rootShapeId, atomId: strIterStrAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true
            ).nextShape,
            atomId: strIterPosAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true
        ).nextShape
        if activeRealmId == 0 { stringIterShapeId = strIterShape }
        try defineBuiltin(strIterProtoVal, name: JSVM.symToStringTag, value: try allocString("String Iterator", oldGen: true), attrs: .builtinMeta)
        let strIterNextFn = try registerNativeFunction({ vm, iterThis, _ in
            guard iterThis.isObject,
                  let ptr = iterThis.asPtr, !ptr.isNull,
                  UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_OBJECT,
                  vm.shapes.lookupSlot(shapeId: vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).extra, atomId: strIterStrAtom) != nil else {
                throw VMError.jsException("TypeError: %StringIteratorPrototype%.next called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(iterThis)
            defer { vm.popTempRoots(to: mark) }
            let strVal = vm.getProperty(vm.tempRoot(at: mark), atomId: strIterStrAtom)
            if strVal.isUndefined {
                return try vm.makeIterResult(value: .undefined, done: true)
            }
            let pos = Int(vm.getProperty(vm.tempRoot(at: mark), atomId: strIterPosAtom).asNumber ?? 0)
            guard let bytes = vm.readStringBytes(strVal), pos < bytes.count else {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: strIterStrAtom, value: .undefined)
                return try vm.makeIterResult(value: .undefined, done: true)
            }
            let cp = StringCodePoint(in: bytes, at: pos)
            try vm.setProperty(vm.tempRoot(at: mark), atomId: strIterPosAtom, value: .number(Double(pos + cp.step)))
            let val = try vm.stringValue(of: cp)
            return try vm.makeIterResult(value: val, done: false)
        }, name: "next", length: 0)
        try defineBuiltin(strIterProtoVal, name: "next", value: strIterNextFn, attrs: .builtinMethod)
        self.defaultStringIterNextFn = strIterNextFn
        self.defaultStringIterProtoShape = heap.rawPtr(self.stringIterProto).load(as: ChCellHeader.self).extra

        let strIterFn = try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype[Symbol.iterator] called on null or undefined") }
            let sVal = try vm.toJSStringValue(thisVal)
            let sIdx = vm.pushTempRoot(sVal)
            defer { vm.popTempRoots(to: sIdx) }
            let iterPtr = try vm.allocObjectCell(inlineCap: 4, shapeId: strIterShape, proto: vm.stringIterProto)
            let slots = vm.heap.rawPtr(iterPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            let strSv = SmallValue.string(vm.tempRoot(at: sIdx).asPtr!)
            slots[0] = strSv.raw
            slots[1] = CH_STAG_SMI
            vm.heap.writeBarrier(container: iterPtr.raw, stored: strSv)
            return .object(iterPtr)
        }, name: "[Symbol.iterator]", length: 0)
        try defineBuiltin(strProtoVal, name: JSVM.symIterator, value: strIterFn, attrs: .builtinMethod)
        self.defaultStringIterFn = strIterFn
        if activeRealmId == 0 {
            setNativeFastKind(strIterFn, CH_NATIVE_FAST_STRING_ITER)
            setNativeFastKind(strIterNextFn, CH_NATIVE_FAST_STRING_ITER_NEXT)
        }
        try defineBuiltin(strProtoVal, name: "repeat", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.repeat called on null or undefined") }
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            var part = WTF8Builder()
            try vm.appendString(of: thisVal, to: &part)
            let n = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let cntD = n.isNaN ? 0.0 : trunc(n)
            if cntD < 0 || !cntD.isFinite {
                throw VMError.jsException("RangeError: Invalid count value")
            }
            if cntD == 0 || part.bytes.isEmpty { return try vm.allocString("") }
            if cntD > Double(1 << 22) {
                throw VMError.jsException("RangeError: Invalid count value")
            }
            let count = Int(cntD)
            var out = WTF8Builder()
            out.reserveCapacity(part.bytes.count * count)
            part.bytes.withUnsafeBufferPointer { for _ in 0..<count { out.append($0) } }
            return try vm.allocString(out)
        }, name: "repeat", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("repeat")), CH_NATIVE_FAST_STR_REPEAT)
        try defineBuiltin(strProtoVal, name: "concat", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.concat called on null or undefined") }
            let mark = vm.tempRoots.count
            let accIdx = vm.pushTempRoot(thisVal)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            // The same path as `a + b`: no Swift `String`, and `s = s.concat(x)` uses an append buffer.
            vm.tempRoots[accIdx] = try vm.toJSStringValue(vm.tempRoot(at: accIdx))
            for r in argRoots {
                vm.tempRoots[accIdx] = try vm.concatStringValues(vm.tempRoot(at: accIdx), vm.tempRoot(at: r))
            }
            return vm.tempRoot(at: accIdx)
        }, name: "concat", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(strProtoVal, atomId: internAtom("concat")), CH_NATIVE_FAST_STR_CONCAT)
        let strReplaceFnVal = try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.replace called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            // Step 2: delegate to searchValue[Symbol.replace] if searchValue is an Object
            if a0 >= 0 {
                let sv = vm.tempRoot(at: a0)
                if sv.isObject || sv.isClosure {
                    if a1 >= 0, let fast = try vm.tryPristineStringReplaceRegExp(strIdx: mark, rxIdx: a0, repIdx: a1) {
                        return fast
                    }
                    if a1 >= 0, vm.isCallable(vm.tempRoot(at: a1)),
                       vm.tempRoot(at: mark).isString, !vm.isSymbolValue(vm.tempRoot(at: mark)),
                       vm.isPristineRegExpWithMethod(sv, slot: vm.pristineRegExpProtoReplaceSlot, nativeId: vm.defaultRegExpReplaceNativeId),
                       let fast = try vm.replaceRegExpMatches(strIdx: mark, rxIdx: a0, replacementIdx: a1) {
                        return fast
                    }
                    if let replacer = try vm.getMethodThrowing(sv, atomId: vm.internAtom(JSVM.symReplace)) {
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
            var repIdx = -1
            if !isFunctional {
                let repVal = try vm.toJSStringValue(repArg)
                repIdx = vm.pushTempRoot(repVal)
            }

            // ASCII fast path for non-functional plain string replace: uses memchr/memmem directly
            // on cage bytes and copies prefix + replacement + suffix in one allocation when no '$'.
            if !isFunctional,
               vm.isAsciiString(vm.tempRoot(at: sIdx)),
               vm.isAsciiString(vm.tempRoot(at: searchIdx)),
               vm.isAsciiString(vm.tempRoot(at: repIdx)),
               let sBuf = vm.readStringBytes(vm.tempRoot(at: sIdx)),
               let searchBuf = vm.readStringBytes(vm.tempRoot(at: searchIdx)),
               let repBuf = vm.readStringBytes(vm.tempRoot(at: repIdx)) {
                let sLen = sBuf.count
                let searchLen = searchBuf.count
                let foundBytePos: Int?
                if searchLen == 0 {
                    foundBytePos = 0
                } else if searchLen > sLen {
                    foundBytePos = nil
                } else if let sBase = sBuf.baseAddress, let qBase = searchBuf.baseAddress {
                    if searchLen == 1 {
                        if let hit = memchr(sBase, Int32(qBase[0]), sLen) {
                            foundBytePos = UnsafeRawPointer(hit) - UnsafeRawPointer(sBase)
                        } else {
                            foundBytePos = nil
                        }
                    } else if let hit = ch_memmem(sBase, sLen, qBase, searchLen) {
                        foundBytePos = UnsafeRawPointer(hit) - UnsafeRawPointer(sBase)
                    } else {
                        foundBytePos = nil
                    }
                } else {
                    foundBytePos = nil
                }
                guard let pos = foundBytePos else { return vm.tempRoot(at: sIdx) }
                let repLen = repBuf.count
                let hasDollar = repLen > 0 && repBuf.baseAddress != nil && memchr(repBuf.baseAddress!, 0x24, repLen) != nil
                if !hasDollar {
                    let outLen = sLen - searchLen + repLen
                    if outLen == 0 { return try vm.allocString("") }
                    let total = MemoryLayout<ChStringInlineCell>.stride + outLen
                    vm.syncFromC()
                    let outPtr = try vm.heap.alloc(bytes: total, roots: vm)
                    vm.syncToC()
                    // Re-derive source cage pointers after heap.alloc (GC may have relocated cells).
                    guard let sBuf2 = vm.readStringBytes(vm.tempRoot(at: sIdx)),
                          let repBuf2 = vm.readStringBytes(vm.tempRoot(at: repIdx)) else {
                        return try vm.allocString("")
                    }
                    let isOld = !vm.heap.isInNursery(outPtr.raw)
                    let dstRaw = vm.heap.rawPtr(outPtr)
                    let cell = dstRaw.assumingMemoryBound(to: ChStringInlineCell.self)
                    cell.pointee.header = ChCellHeader(
                        kind: UInt8(CH_CELL_STRING_INLINE),
                        flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_ASCII),
                        aux: 0,
                        extra: UInt32(outLen)
                    )
                    cell.pointee.hash = 0
                    cell.pointee.pad = 0
                    let dstBody = dstRaw.advanced(by: MemoryLayout<ChStringInlineCell>.stride)
                    if pos > 0, let sb = sBuf2.baseAddress {
                        memcpy(dstBody, sb, pos)
                    }
                    if repLen > 0, let rb = repBuf2.baseAddress {
                        memcpy(dstBody.advanced(by: pos), rb, repLen)
                    }
                    let suffixStart = pos + searchLen
                    let suffixLen = sLen - suffixStart
                    if suffixLen > 0, let sb = sBuf2.baseAddress {
                        memcpy(dstBody.advanced(by: pos + repLen), sb.advanced(by: suffixStart), suffixLen)
                    }
                    return .string(outPtr)
                }
            }

            let repTemplateUnits: [UInt16] = repIdx >= 0 ? vm.readStringUTF16(vm.tempRoot(at: repIdx)) : []

            let sUnits = vm.readStringUTF16(vm.tempRoot(at: sIdx))
            let searchUnits = vm.readStringUTF16(vm.tempRoot(at: searchIdx))
            var foundPos: Int? = nil
            if searchUnits.isEmpty {
                foundPos = 0
            } else if searchUnits.count <= sUnits.count {
                let limit = sUnits.count - searchUnits.count
                for i in 0...limit {
                    var ok = true
                    for j in 0..<searchUnits.count {
                        if sUnits[i + j] != searchUnits[j] { ok = false; break }
                    }
                    if ok { foundPos = i; break }
                }
            }
            guard let pos = foundPos else { return vm.tempRoot(at: sIdx) }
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
            var out: [UInt16] = []
            out.reserveCapacity(sUnits.count - searchUnits.count + replacementUnits.count)
            if pos > 0 { out.append(contentsOf: sUnits[0..<pos]) }
            out.append(contentsOf: replacementUnits)
            let afterPos = pos + searchUnits.count
            if afterPos < sUnits.count { out.append(contentsOf: sUnits[afterPos..<sUnits.count]) }
            return try vm.allocStringFromUTF16Slice(out, start: 0, end: out.count)
        }, name: "replace", length: 2)
        try defineBuiltin(strProtoVal, name: "replace", value: strReplaceFnVal, attrs: .builtinMethod)
        setNativeFastKind(strReplaceFnVal, CH_NATIVE_FAST_STR_REPLACE)

        // 8. Number & Number.prototype
        func toNumberForNumberCtor(_ vm: JSVM, _ val: JSValue) throws -> Double {
            let mark = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: mark) }
            var cur = vm.tempRoot(at: mark)
            if cur.isObject || cur.isClosure {
                cur = try vm.toPrimitiveThrowing(cur, hint: .number)
            }
            if vm.isBigIntValue(cur), let parts = vm.readBigIntParts(cur) {
                return vm.bigIntToDouble(parts)
            }
            return try vm.toNumberThrowing(cur)
        }
        let numCtor = try registerNativeFunction({ vm, _, args in
            if args.isEmpty { return .number(0.0) }
            return .number(try toNumberForNumberCtor(vm, args[0]))
        }, name: "Number", length: 1, isConstructor: true, constructor: { vm, _, args in
            let n = args.isEmpty ? 0.0 : try toNumberForNumberCtor(vm, args[0])
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.numberProto)
            let mark = vm.pushTempRoot(.object(objPtr))
            defer { vm.popTempRoots(to: mark) }
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(JSVM.symPrim), value: .number(n), attrs: .builtinConst)
            return vm.tempRoot(at: mark)
        }, prototype: numberProto)
        try defineBuiltin(numCtor, name: "MAX_VALUE", value: .number(Double.greatestFiniteMagnitude), attrs: .builtinConst)
        try defineBuiltin(numCtor, name: "MIN_VALUE", value: .number(Double.leastNonzeroMagnitude), attrs: .builtinConst)
        try defineBuiltin(numCtor, name: "MAX_SAFE_INTEGER", value: .number(9007199254740991.0), attrs: .builtinConst)
        try defineBuiltin(numCtor, name: "MIN_SAFE_INTEGER", value: .number(-9007199254740991.0), attrs: .builtinConst)
        try defineBuiltin(numCtor, name: "EPSILON", value: .number(Double.ulpOfOne), attrs: .builtinConst)
        try defineBuiltin(numCtor, name: "POSITIVE_INFINITY", value: .number(.infinity), attrs: .builtinConst)
        try defineBuiltin(numCtor, name: "NEGATIVE_INFINITY", value: .number(-.infinity), attrs: .builtinConst)
        try defineBuiltin(numCtor, name: "NaN", value: .nan, attrs: .builtinConst)
        try defineBuiltin(numCtor, name: "isNaN", value: try registerNativeFunction({ _, _, args in
            guard let n = args.first?.asNumber else { return .bool(false) }
            return .bool(n.isNaN)
        }, name: "isNaN", length: 1), attrs: .builtinMethod)
        try defineBuiltin(numCtor, name: "isFinite", value: try registerNativeFunction({ _, _, args in
            guard let n = args.first?.asNumber else { return .bool(false) }
            return .bool(n.isFinite)
        }, name: "isFinite", length: 1), attrs: .builtinMethod)
        try defineBuiltin(numCtor, name: "isInteger", value: try registerNativeFunction({ _, _, args in
            guard let n = args.first?.asNumber else { return .bool(false) }
            return .bool(n.isFinite && trunc(n) == n)
        }, name: "isInteger", length: 1), attrs: .builtinMethod)
        try defineBuiltin(numCtor, name: "isSafeInteger", value: try registerNativeFunction({ _, _, args in
            guard let n = args.first?.asNumber else { return .bool(false) }
            return .bool(n.isFinite && trunc(n) == n && fabs(n) <= 9007199254740991.0)
        }, name: "isSafeInteger", length: 1), attrs: .builtinMethod)
        setNativeFastKind(numCtor, CH_NATIVE_FAST_NUMBER_CTOR)
        setNativeFastKind(getProperty(numCtor, atomId: internAtom("isNaN")), CH_NATIVE_FAST_NUMBER_IS_NAN)
        setNativeFastKind(getProperty(numCtor, atomId: internAtom("isFinite")), CH_NATIVE_FAST_NUMBER_IS_FINITE)
        setNativeFastKind(getProperty(numCtor, atomId: internAtom("isInteger")), CH_NATIVE_FAST_NUMBER_IS_INTEGER)
        setNativeFastKind(getProperty(numCtor, atomId: internAtom("isSafeInteger")), CH_NATIVE_FAST_NUMBER_IS_SAFE_INTEGER)
        try defineBuiltin(numCtor, name: "parseInt", value: getGlobal("parseInt"), attrs: .builtinMethod)
        try defineBuiltin(numCtor, name: "parseFloat", value: getGlobal("parseFloat"), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "Number", value: numCtor, attrs: .builtinMethod)

        let numProtoVal = JSValue.object(numberProto)
        try defineOwnProperty(numProtoVal, atomId: internAtom(JSVM.symPrim), value: .number(0.0), attrs: [])
        try defineBuiltin(numProtoVal, name: "constructor", value: numCtor, attrs: .builtinMethod)
        try defineBuiltin(numProtoVal, name: "valueOf", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNumber { return thisVal }
            if vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                if pv.isNumber { return pv }
            }
            throw VMError.jsException("TypeError: Number.prototype.valueOf requires a number")
        }, name: "valueOf", length: 0), attrs: .builtinMethod)
        try defineBuiltin(numProtoVal, name: "toString", value: try registerNativeFunction({ vm, thisVal, args in
            let numVal: JSValue
            if thisVal.isNumber {
                numVal = thisVal
            } else if vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                guard pv.isNumber else {
                    throw VMError.jsException("TypeError: Number.prototype.toString requires a number")
                }
                numVal = pv
            } else {
                throw VMError.jsException("TypeError: Number.prototype.toString requires a number")
            }
            let n = numVal.asNumber!
            let radix: Int
            if args.isEmpty || args[0].isUndefined {
                radix = 10
            } else {
                let rd = try vm.toNumberThrowing(args[0])
                radix = safeBoundedInt(rd, min: 0, max: 100)
            }
            if radix < 2 || radix > 36 {
                throw VMError.jsException("RangeError: toString() radix must be between 2 and 36")
            }
            if radix == 10 || !n.isFinite {
                return try vm.allocString(vm.toDisplayString(numVal))
            }
            if n == 0.0 { return try vm.allocString("0") }
            if trunc(n) == n && fabs(n) < Double(Int64.max / 2) {
                return try vm.allocString(String(Int64(n), radix: radix))
            }
            return try vm.allocString(vm.toDisplayString(numVal))
        }, name: "toString", length: 1), attrs: .builtinMethod)

        // 9. Boolean & Boolean.prototype
        let boolCtor = try registerNativeFunction({ vm, _, args in
            .bool(!args.isEmpty && vm.isTruthy(args[0]))
        }, name: "Boolean", length: 1, isConstructor: true, constructor: { vm, _, args in
            let b = !args.isEmpty && vm.isTruthy(args[0])
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.booleanProto)
            let mark = vm.pushTempRoot(.object(objPtr))
            defer { vm.popTempRoots(to: mark) }
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(JSVM.symPrim), value: .bool(b), attrs: .builtinConst)
            return vm.tempRoot(at: mark)
        }, prototype: booleanProto)
        try defineBuiltin(.object(globalObject), name: "Boolean", value: boolCtor, attrs: .builtinMethod)
        setNativeFastKind(boolCtor, CH_NATIVE_FAST_BOOLEAN)

        let boolProtoVal = JSValue.object(booleanProto)
        try defineOwnProperty(boolProtoVal, atomId: internAtom(JSVM.symPrim), value: .bool(false), attrs: [])
        try defineBuiltin(boolProtoVal, name: "constructor", value: boolCtor, attrs: .builtinMethod)
        try defineBuiltin(boolProtoVal, name: "valueOf", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isBool { return thisVal }
            if vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                if pv.isBool { return pv }
            }
            throw VMError.jsException("TypeError: Boolean.prototype.valueOf requires a boolean")
        }, name: "valueOf", length: 0), attrs: .builtinMethod)
        try defineBuiltin(boolProtoVal, name: "toString", value: try registerNativeFunction({ vm, thisVal, _ in
            let b: Bool
            if let bv = thisVal.asBool {
                b = bv
            } else if vm.hasOwnProperty(thisVal, key: JSVM.symPrim),
                      let bv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim)).asBool {
                b = bv
            } else {
                throw VMError.jsException("TypeError: Boolean.prototype.toString requires a boolean")
            }
            return try vm.allocString(b ? "true" : "false")
        }, name: "toString", length: 0), attrs: .builtinMethod)

        // 10. Object & Object.prototype
        let objCtor = try registerNativeFunction({ vm, _, args in
            if !vm.currentNewTarget.isUndefined && vm.currentNewTarget != vm.getGlobal("Object") {
                let proto = try vm.resolveNewTargetPrototype(defaultProtoKind: .object) ?? vm.objectProto
                let p = try vm.allocObjectCell(inlineCap: 4, proto: proto)
                return .object(p)
            }
            if args.isEmpty || args[0].isUndefined || args[0].isNull {
                let p = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                return .object(p)
            }
            return try vm.toObjectThrowing(args[0])
        }, name: "Object", length: 1, isConstructor: true, prototype: objectProto)

        let objProtoVal = JSValue.object(objectProto)
        try defineBuiltin(objProtoVal, name: "constructor", value: objCtor, attrs: .builtinMethod)
        try defineBuiltin(objProtoVal, name: "valueOf", value: try registerNativeFunction({ vm, thisVal, _ in
            return try vm.toObjectThrowing(thisVal)
        }, name: "valueOf", length: 0), attrs: .builtinMethod)
        try defineBuiltin(objProtoVal, name: "toString", value: try registerNativeFunction(objToStringImpl, name: "toString", length: 0), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objProtoVal, atomId: internAtom("toString")), CH_NATIVE_FAST_OBJECT_TO_STRING)
        try defineBuiltin(objProtoVal, name: "toLocaleString", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let toStr = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("toString"))
            return try vm.call(toStr, thisVal: vm.tempRoot(at: mark), args: [])
        }, name: "toLocaleString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(objProtoVal, name: "hasOwnProperty", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isObject, let p = thisVal.asPtr, !p.isNull, args.count > 0 {
                let hdr = vm.heap.rawPtr(p).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_OBJECT,
                   (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
                   !vm.shapes.hasSymPrim(hdr.extra),
                   !vm.shapes.hasLazyProps(hdr.extra),
                   let atom = vm.internAtomFromAsciiString(args[0]) {
                    let found = vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: atom) != nil
                    vm.recordOwnKeyValue(shapeId: hdr.extra, keyVal: args[0], present: found)
                    return .bool(found)
                }
            }
            let mark = vm.pushTempRoot(thisVal)
            let keyArgIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let key = keyArgIdx >= 0 ? try vm.toPropertyKey(vm.tempRoot(at: keyArgIdx)) : "undefined"
            let obj = try vm.toObjectThrowing(vm.tempRoot(at: mark))
            if vm.isProxyValue(obj) {
                return .bool(try vm.getOwnPropertyDescriptorInfo(obj, key: key) != nil)
            }
            return .bool(vm.hasOwnProperty(obj, key: key))
        }, name: "hasOwnProperty", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objProtoVal, atomId: internAtom("hasOwnProperty")), CH_NATIVE_FAST_HAS_OWN_PROPERTY)
        try defineBuiltin(objProtoVal, name: "propertyIsEnumerable", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let key = args.isEmpty ? "undefined" : try vm.toPropertyKey(args[0])
            let cur = vm.tempRoot(at: mark)
            if vm.isProxyValue(cur) {
                guard let info = try vm.getOwnPropertyDescriptorInfo(cur, key: key) else { return .bool(false) }
                switch info {
                case .data(_, let attrs), .accessor(_, _, let attrs):
                    return .bool(attrs.contains(.enumerable))
                }
            }
            guard let attrs = vm.getOwnPropertyAttrs(cur, key: key) else { return .bool(false) }
            return .bool(attrs.contains(.enumerable))
        }, name: "propertyIsEnumerable", length: 1), attrs: .builtinMethod)
        try defineBuiltin(objProtoVal, name: "isPrototypeOf", value: try registerNativeFunction({ vm, thisVal, args in
            guard let target = args.first, target.isObject || target.isClosure else { return .bool(false) }
            guard !thisVal.isNull && !thisVal.isUndefined else {
                throw VMError.jsException("TypeError: Object.prototype.isPrototypeOf called on null or undefined")
            }
            guard thisVal.isObject || thisVal.isClosure else { return .bool(false) }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            var cur = try vm.getPrototypeOfThrowing(target)
            var steps = 0
            while !cur.isNull && !cur.isUndefined && steps < 64 {
                if cur == vm.tempRoot(at: mark) { return .bool(true) }
                cur = try vm.getPrototypeOfThrowing(cur)
                steps += 1
            }
            return .bool(false)
        }, name: "isPrototypeOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objProtoVal, name: "__defineGetter__", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let pArgIdx = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let fnArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            guard vm.isCallable(vm.tempRoot(at: fnArgIdx)) else {
                throw VMError.jsException("TypeError: Object.prototype.__defineGetter__: Expecting function")
            }
            let key = try vm.toPropertyKey(vm.tempRoot(at: pArgIdx))
            let descPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let descIdx = vm.pushTempRoot(.object(descPtr))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("get"), value: vm.tempRoot(at: fnArgIdx))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("enumerable"), value: .bool(true))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("configurable"), value: .bool(true))
            _ = try vm.definePropertyWithDescriptor(target: vm.tempRoot(at: mark), key: key, desc: vm.tempRoot(at: descIdx), throwOnReject: true)
            return .undefined
        }, name: "__defineGetter__", length: 2), attrs: .builtinMethod)

        try defineBuiltin(objProtoVal, name: "__defineSetter__", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let pArgIdx = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let fnArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            guard vm.isCallable(vm.tempRoot(at: fnArgIdx)) else {
                throw VMError.jsException("TypeError: Object.prototype.__defineSetter__: Expecting function")
            }
            let key = try vm.toPropertyKey(vm.tempRoot(at: pArgIdx))
            let descPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let descIdx = vm.pushTempRoot(.object(descPtr))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("set"), value: vm.tempRoot(at: fnArgIdx))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("enumerable"), value: .bool(true))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("configurable"), value: .bool(true))
            _ = try vm.definePropertyWithDescriptor(target: vm.tempRoot(at: mark), key: key, desc: vm.tempRoot(at: descIdx), throwOnReject: true)
            return .undefined
        }, name: "__defineSetter__", length: 2), attrs: .builtinMethod)

        try defineBuiltin(objProtoVal, name: "__lookupGetter__", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let pArgIdx = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let key = try vm.toPropertyKey(vm.tempRoot(at: pArgIdx))
            var cur = vm.tempRoot(at: mark)
            var steps = 0
            while !cur.isNull && !cur.isUndefined && steps < 128 {
                let cIdx = vm.pushTempRoot(cur)
                if let desc = try vm.getOwnPropertyDescriptorInfo(vm.tempRoot(at: cIdx), key: key) {
                    vm.popTempRoots(to: cIdx)
                    if case .accessor(let g, _, _) = desc { return g }
                    return .undefined
                }
                cur = try vm.getPrototypeOfThrowing(vm.tempRoot(at: cIdx))
                vm.popTempRoots(to: cIdx)
                steps += 1
            }
            return .undefined
        }, name: "__lookupGetter__", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objProtoVal, name: "__lookupSetter__", value: try registerNativeFunction({ vm, thisVal, args in
            let obj = try vm.toObjectThrowing(thisVal)
            let mark = vm.pushTempRoot(obj)
            let pArgIdx = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let key = try vm.toPropertyKey(vm.tempRoot(at: pArgIdx))
            var cur = vm.tempRoot(at: mark)
            var steps = 0
            while !cur.isNull && !cur.isUndefined && steps < 128 {
                let cIdx = vm.pushTempRoot(cur)
                if let desc = try vm.getOwnPropertyDescriptorInfo(vm.tempRoot(at: cIdx), key: key) {
                    vm.popTempRoots(to: cIdx)
                    if case .accessor(_, let s, _) = desc { return s }
                    return .undefined
                }
                cur = try vm.getPrototypeOfThrowing(vm.tempRoot(at: cIdx))
                vm.popTempRoots(to: cIdx)
                steps += 1
            }
            return .undefined
        }, name: "__lookupSetter__", length: 1), attrs: .builtinMethod)

        let protoGetterFn: NativeFunction = { vm, thisVal, _ in
            if thisVal.isUndefined || thisVal.isNull {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            return try vm.getPrototypeOfThrowing(thisVal)
        }
        let protoSetterFn: NativeFunction = { vm, thisVal, args in
            if thisVal.isUndefined || thisVal.isNull {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let protoArg = args.isEmpty ? .undefined : args[0]
            guard protoArg.isNull || protoArg.isObject || protoArg.isClosure else {
                return .undefined
            }
            guard thisVal.isObject || thisVal.isClosure else {
                return .undefined
            }
            if !(try vm.setPrototypeOfThrowing(thisVal, protoArg)) {
                throw VMError.jsException("TypeError: Cyclic __proto__ value")
            }
            return .undefined
        }
        let protoGetterVal = try registerNativeFunction(protoGetterFn, name: "get __proto__", length: 0)
        let protoSetterVal = try registerNativeFunction(protoSetterFn, name: "set __proto__", length: 1)
        try defineAccessor(
            on: objectProto,
            name: "__proto__",
            getter: protoGetterFn,
            setter: protoSetterFn,
            getterValue: protoGetterVal,
            setterValue: protoSetterVal,
            attrs: [.configurable]
        )

        try defineBuiltin(objCtor, name: "keys", value: try registerNativeFunction({ vm, _, args in
            guard let arg = args.first else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            if arg.isUndefined || arg.isNull {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let argMark = vm.pushTempRoot(arg)
            defer { vm.popTempRoots(to: argMark) }
            let keys = try vm.ownPropertyNamesArray(vm.tempRoot(at: argMark), onlyEnumerable: true)
            return try vm.recordObjectKeys(target: vm.tempRoot(at: argMark), keys: keys)
        }, name: "keys", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("keys")), CH_NATIVE_FAST_OBJECT_KEYS)
        try defineBuiltin(objCtor, name: "values", value: try registerNativeFunction({ vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(arg)
            defer { vm.popTempRoots(to: mark) }
            // Fast path for plain non-global, non-arguments objects whose own keys are all plain non-index strings.
            if arg.isObject, let ptr = arg.asPtr, !ptr.isNull, !vm.isAnyRealmGlobalObject(ptr) {
                let hdr0 = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr0.kind) == CH_CELL_OBJECT, (hdr0.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0, !vm.shapes.hasLazyProps(hdr0.extra) {
                    let shape0 = hdr0.extra
                    var allPlain = true
                    var enumCount = 0
                    vm.shapes.forEachEntry(of: shape0, enumerableOnly: false) { atom, _, attrs in
                        if !vm.atomTable.isPlainNonIndexStringAtom(atom) {
                            if !vm.atomTable.isSpecialPrefixAtom(atom) { allPlain = false }
                        } else if attrs.contains(.enumerable) {
                            enumCount += 1
                        }
                    }
                    if allPlain {
                        vm.noteAssignSource(vm.tempRoot(at: mark))
                        let outArr = try vm.allocArray(capacity: min(max(enumCount, 1), 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let outIdx = vm.pushTempRoot(outArr)
                        try vm.shapes.forEachEntry(of: shape0, enumerableOnly: false) { atom, slot, attrs in
                            guard vm.atomTable.isPlainNonIndexStringAtom(atom) else { return }
                            let curObj = vm.tempRoot(at: mark)
                            let curPtr = curObj.asPtr!
                            let curRaw = vm.heap.rawPtr(curPtr)
                            let curHdr = curRaw.load(as: ChCellHeader.self)
                            if curHdr.extra == shape0 {
                                guard attrs.contains(.enumerable) else { return }
                                let val: JSValue
                                if slot < curHdr.aux {
                                    let sv = curRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
                                    val = vm.heap.unpackSmallValue(SmallValue(raw: sv))
                                } else {
                                    let oc = curRaw.load(as: ChObjectCell.self)
                                    if oc.overflow != 0 {
                                        let ovfRaw = vm.heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                                        let ovfIdx = (Int(slot) - Int(curHdr.aux))
                                        let ovfLen = Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len)
                                        val = ovfIdx < ovfLen
                                            ? vm.heap.unpackSmallValue(SmallValue(raw: ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)))
                                            : .undefined
                                    } else {
                                        val = .undefined
                                    }
                                }
                                let finalVal = vm.asAccessorCell(val) != nil
                                    ? try vm.getPropertyThrowing(curObj, atomId: atom)
                                    : val
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: finalVal)
                            } else {
                                guard let (_, curAttrs) = vm.shapes.lookupSlotAndAttrs(shapeId: curHdr.extra, atomId: atom),
                                      curAttrs.contains(.enumerable) else { return }
                                let val = try vm.getPropertyThrowing(curObj, atomId: atom)
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: val)
                            }
                        }
                        return vm.tempRoot(at: outIdx)
                    }
                }
            }
            let keysArr = try vm.ownPropertyNamesArray(vm.tempRoot(at: mark), onlyEnumerable: false)
            let keysIdx = vm.pushTempRoot(keysArr)
            let len = vm.getArrayLikeLength(keysArr)
            let outArr = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            for i in 0..<len {
                let k = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                if let ks = vm.readString(k) {
                    guard let desc = try vm.getOwnPropertyDescriptorInfo(vm.tempRoot(at: mark), key: ks) else { continue }
                    let isEnum: Bool
                    switch desc {
                    case .data(_, let a), .accessor(_, _, let a): isEnum = a.contains(.enumerable)
                    }
                    if !isEnum { continue }
                    let val = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(ks))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: val)
                }
            }
            return vm.tempRoot(at: outIdx)
        }, name: "values", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("values")), CH_NATIVE_FAST_OBJECT_VALUES)
        try defineBuiltin(objCtor, name: "entries", value: try registerNativeFunction({ vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(arg)
            defer { vm.popTempRoots(to: mark) }
            // Fast path for plain non-global, non-arguments objects (both plain non-index keys and
            // array-index keys sorted ascending first). Skips ownPropertyNamesArray, String keys,
            // and redundant getOwnPropertyDescriptorInfo / internAtom calls.
            if arg.isObject, let ptr = arg.asPtr, !ptr.isNull, !vm.isAnyRealmGlobalObject(ptr) {
                let hdr0 = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr0.kind) == CH_CELL_OBJECT, (hdr0.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0, !vm.shapes.hasLazyProps(hdr0.extra) {
                    let shape0 = hdr0.extra
                    var allPlain = true
                    var enumCount = 0
                    vm.shapes.forEachEntry(of: shape0, enumerableOnly: false) { atom, _, attrs in
                        if !vm.atomTable.isPlainNonIndexStringAtom(atom) {
                            if !vm.atomTable.isSpecialPrefixAtom(atom) { allPlain = false }
                        } else if attrs.contains(.enumerable) {
                            enumCount += 1
                        }
                    }
                    @inline(__always)
                    func appendEntryForAtom(_ atom: UInt32, _ slot: UInt32, _ attrs: PropAttrs, outIdx: Int) throws {
                        let curObj = vm.tempRoot(at: mark)
                        let curPtr = curObj.asPtr!
                        let curRaw = vm.heap.rawPtr(curPtr)
                        let curHdr = curRaw.load(as: ChCellHeader.self)
                        let finalVal: JSValue
                        if curHdr.extra == shape0 {
                            guard attrs.contains(.enumerable) else { return }
                            let val: JSValue
                            if slot < curHdr.aux {
                                let sv = curRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
                                val = vm.heap.unpackSmallValue(SmallValue(raw: sv))
                            } else {
                                let oc = curRaw.load(as: ChObjectCell.self)
                                if oc.overflow != 0 {
                                    let ovfRaw = vm.heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                                    let ovfIdx = (Int(slot) - Int(curHdr.aux))
                                    let ovfLen = Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len)
                                    val = ovfIdx < ovfLen
                                        ? vm.heap.unpackSmallValue(SmallValue(raw: ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)))
                                        : .undefined
                                } else {
                                    val = .undefined
                                }
                            }
                            finalVal = vm.asAccessorCell(val) != nil
                                ? try vm.getPropertyThrowing(curObj, atomId: atom)
                                : val
                        } else {
                            guard let (_, curAttrs) = vm.shapes.lookupSlotAndAttrs(shapeId: curHdr.extra, atomId: atom),
                                  curAttrs.contains(.enumerable) else { return }
                            finalVal = try vm.getPropertyThrowing(curObj, atomId: atom)
                        }
                        let valIdx = vm.pushTempRoot(finalVal)
                        let kVal = try vm.allocStringFromAtom(atom)
                        let kIdx = vm.pushTempRoot(kVal)
                        let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let pairIdx = vm.pushTempRoot(pair)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: pairIdx), element: vm.tempRoot(at: kIdx))
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: pairIdx), element: vm.tempRoot(at: valIdx))
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: pairIdx))
                        vm.popTempRoots(to: valIdx)
                    }
                    if allPlain {
                        vm.noteAssignSource(vm.tempRoot(at: mark))
                        let outArr = try vm.allocArray(capacity: min(max(enumCount, 1), 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let outIdx = vm.pushTempRoot(outArr)
                        try vm.shapes.forEachEntry(of: shape0, enumerableOnly: false) { atom, slot, attrs in
                            guard vm.atomTable.isPlainNonIndexStringAtom(atom) else { return }
                            try appendEntryForAtom(atom, slot, attrs, outIdx: outIdx)
                        }
                        try vm.recordPlainObjectEntriesShape(target: vm.tempRoot(at: mark), shapeId: shape0)
                        return vm.tempRoot(at: outIdx)
                    } else {
                        var idxEntries: [(UInt32, UInt32, UInt32, PropAttrs)] = []
                        var strEntries: [(UInt32, UInt32, PropAttrs)] = []
                        vm.shapes.forEachEntry(of: shape0, enumerableOnly: false) { atom, slot, attrs in
                            if vm.atomTable.isSpecialPrefixAtom(atom) { return }
                            if let idx = vm.atomTable.parseCanonicalArrayIndex(atom) {
                                idxEntries.append((idx, atom, slot, attrs))
                            } else {
                                strEntries.append((atom, slot, attrs))
                            }
                        }
                        if idxEntries.count > 1 {
                            idxEntries.sort { $0.0 < $1.0 }
                        }
                        let estCap = min(max(idxEntries.count + strEntries.count, 1), 4096)
                        let outArr = try vm.allocArray(capacity: estCap, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let outIdx = vm.pushTempRoot(outArr)
                        for (_, atom, slot, attrs) in idxEntries {
                            try appendEntryForAtom(atom, slot, attrs, outIdx: outIdx)
                        }
                        for (atom, slot, attrs) in strEntries {
                            try appendEntryForAtom(atom, slot, attrs, outIdx: outIdx)
                        }
                        return vm.tempRoot(at: outIdx)
                    }
                }
            }
            let keysArr = try vm.ownPropertyNamesArray(vm.tempRoot(at: mark), onlyEnumerable: false)
            let keysIdx = vm.pushTempRoot(keysArr)
            let len = vm.getArrayLikeLength(keysArr)
            let outArr = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            for i in 0..<len {
                let k = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                let kIdx = vm.pushTempRoot(k)
                if let ks = vm.readString(k) {
                    if let desc = try vm.getOwnPropertyDescriptorInfo(vm.tempRoot(at: mark), key: ks) {
                        let isEnum: Bool
                        switch desc {
                        case .data(_, let a), .accessor(_, _, let a): isEnum = a.contains(.enumerable)
                        }
                        if isEnum {
                            let val = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(ks))
                            let valIdx = vm.pushTempRoot(val)
                            let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                            let pairIdx = vm.pushTempRoot(pair)
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: pairIdx), element: vm.tempRoot(at: kIdx))
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: pairIdx), element: vm.tempRoot(at: valIdx))
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: pairIdx))
                        }
                    }
                }
                vm.popTempRoots(to: kIdx)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "entries", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("entries")), CH_NATIVE_FAST_OBJECT_ENTRIES)
        try defineBuiltin(objCtor, name: "getOwnPropertyNames", value: try registerNativeFunction({ vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            return try vm.ownPropertyNamesArray(arg, onlyEnumerable: false)
        }, name: "getOwnPropertyNames", length: 1), attrs: .builtinMethod)
        try defineBuiltin(objCtor, name: "getOwnPropertySymbols", value: try registerNativeFunction({ vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            return try vm.ownPropertySymbolsArray(arg)
        }, name: "getOwnPropertySymbols", length: 1), attrs: .builtinMethod)
        try defineBuiltin(objCtor, name: "create", value: try registerNativeFunction({ vm, _, args in
            let protoArg = args.isEmpty ? .undefined : args[0]
            let propsArg = args.count > 1 ? args[1] : .undefined
            let protoPtr: HeapPtr32
            if protoArg.isNull {
                protoPtr = .null
            } else if protoArg.isObject, let p = protoArg.asPtr {
                protoPtr = p
            } else if protoArg.isClosure, let p = protoArg.asPtr {
                protoPtr = p
            } else {
                throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
            }
            let mark = vm.pushTempRoot(propsArg)
            defer { vm.popTempRoots(to: mark) }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: protoPtr)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            let props = vm.tempRoot(at: mark)
            if !props.isUndefined {
                try vm.definePropertiesOnObject(vm.tempRoot(at: objIdx), properties: props)
            }
            return vm.tempRoot(at: objIdx)
        }, name: "create", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("create")), CH_NATIVE_FAST_OBJECT_CREATE)
        try defineBuiltin(objCtor, name: "getPrototypeOf", value: try registerNativeFunction({ vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            return try vm.getPrototypeOfThrowing(arg)
        }, name: "getPrototypeOf", length: 1), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("getPrototypeOf")), CH_NATIVE_FAST_GET_PROTOTYPE_OF)
        try defineBuiltin(objCtor, name: "setPrototypeOf", value: try registerNativeFunction({ vm, _, args in
            let objArg = args.count > 0 ? args[0] : .undefined
            let protoArg = args.count > 1 ? args[1] : .undefined
            if objArg.isUndefined || objArg.isNull {
                throw VMError.jsException("TypeError: Object.setPrototypeOf called on null or undefined")
            }
            guard protoArg.isNull || protoArg.isObject || protoArg.isClosure else {
                throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
            }
            guard objArg.isObject || objArg.isClosure else {
                return objArg
            }
            let mark = vm.pushTempRoot(objArg)
            defer { vm.popTempRoots(to: mark) }
            if !(try vm.setPrototypeOfThrowing(objArg, protoArg)) {
                throw VMError.jsException("TypeError: Cannot set prototype of object")
            }
            return vm.tempRoot(at: mark)
        }, name: "setPrototypeOf", length: 2), attrs: .builtinMethod)
        try defineBuiltin(objCtor, name: "defineProperty", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            let keyArg = args.count > 1 ? args[1] : .undefined
            let descArg = args.count > 2 ? args[2] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Object.defineProperty called on non-object")
            }
            // Fast path for defining a brand-new own ASCII property (accessor or data) on a plain
            // extensible object with a plain descriptor (e.g. Babel/Metro ES module export getters):
            // skips Swift String allocation, getOwnPropertyDescriptorInfo, and repeated internAtom.
            if target.isObject, let tPtr = target.asPtr, !tPtr.isNull {
                let tHdr = vm.heap.rawPtr(tPtr).load(as: ChCellHeader.self)
                if UInt32(tHdr.kind) == CH_CELL_OBJECT,
                   (tHdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS)) == 0,
                   !vm.shapes.hasSymPrim(tHdr.extra),
                   !vm.shapes.hasLazyProps(tHdr.extra),
                   let atom = vm.internAtomFromAsciiString(keyArg),
                   vm.shapes.lookupSlot(shapeId: tHdr.extra, atomId: atom) == nil,
                   let f = vm.descriptorFieldsFast(descArg) {
                    let hasGet = f.get != nil
                    let hasSet = f.set != nil
                    let hasValue = f.value != nil
                    let hasWritable = f.writable != nil
                    if let g = f.get, !g.isUndefined && !vm.isCallable(g) {
                        throw VMError.jsException("TypeError: Getter must be a function")
                    }
                    if let s = f.set, !s.isUndefined && !vm.isCallable(s) {
                        throw VMError.jsException("TypeError: Setter must be a function")
                    }
                    if (hasGet || hasSet) && (hasValue || hasWritable) {
                        throw VMError.jsException("TypeError: Invalid property descriptor. Cannot both specify accessors and a value or writable attribute")
                    }
                    var attrs: PropAttrs = []
                    if let e = f.enumerable, vm.isTruthy(e) { attrs.insert(.enumerable) }
                    if let c = f.configurable, vm.isTruthy(c) { attrs.insert(.configurable) }
                    let mark = vm.pushTempRoot(target)
                    defer { vm.popTempRoots(to: mark) }
                    if hasGet || hasSet {
                        try vm.defineNewPlainObjectAccessor(
                            on: target,
                            atomId: atom,
                            getter: hasGet ? f.get! : .undefined,
                            setter: hasSet ? f.set! : .undefined,
                            attrs: attrs
                        )
                        return vm.tempRoot(at: mark)
                    }
                    if let w = f.writable, vm.isTruthy(w) { attrs.insert(.writable) }
                    let oldShape = tHdr.extra
                    let keyIdx = vm.pushTempRoot(keyArg)
                    let descIdx = vm.pushTempRoot(descArg)
                    let valIdx = vm.pushTempRoot(f.value ?? .undefined)
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: atom, value: vm.tempRoot(at: valIdx), attrs: attrs)
                    vm.noteDefinePropertyByAtom(
                        target: vm.tempRoot(at: mark), key: vm.tempRoot(at: keyIdx), atomId: atom, oldShape: oldShape,
                        desc: vm.tempRoot(at: descIdx)
                    )
                    return vm.tempRoot(at: mark)
                }
            }
            let mark = vm.pushTempRoot(target)
            let descIdx = vm.pushTempRoot(descArg)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = try vm.toPropertyKey(keyArg)
            let keyIdx = vm.pushTempRoot(keyArg)
            let t0 = vm.tempRoot(at: mark)
            let oldShape: UInt32? = t0.isObject ? t0.asPtr.map { vm.heap.rawPtr($0).load(as: ChCellHeader.self).extra } : nil
            _ = try vm.definePropertyWithDescriptor(target: vm.tempRoot(at: mark), key: keyStr, desc: vm.tempRoot(at: descIdx))
            if let oldShape {
                vm.noteDefineProperty(
                    target: vm.tempRoot(at: mark), key: vm.tempRoot(at: keyIdx), keyName: keyStr, oldShape: oldShape,
                    desc: vm.tempRoot(at: descIdx)
                )
            }
            return vm.tempRoot(at: mark)
        }, name: "defineProperty", length: 3), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("defineProperty")), CH_NATIVE_FAST_OBJECT_DEFINE_PROPERTY)
        try defineBuiltin(objCtor, name: "getOwnPropertyDescriptor", value: try registerNativeFunction({ vm, _, args in
            guard let obj = args.first, !obj.isUndefined && !obj.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            // Zero-copy ASCII fast path for plain non-arguments objects (skips String allocation & 4x setProperty).
            if obj.isObject, let ptr = obj.asPtr, !ptr.isNull, args.count > 1 {
                let raw = vm.heap.rawPtr(ptr)
                let hdr = raw.load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_OBJECT,
                   (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
                   !vm.shapes.hasSymPrim(hdr.extra),
                   !vm.shapes.hasLazyProps(hdr.extra),
                   let atom = vm.internAtomFromAsciiString(args[1]) {
                    guard let (slot, attrs) = vm.shapes.lookupSlotAndAttrs(shapeId: hdr.extra, atomId: atom) else {
                        return .undefined
                    }
                    let val: JSValue
                    if slot < hdr.aux {
                        let sv = raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
                        val = vm.heap.unpackSmallValue(SmallValue(raw: sv))
                    } else {
                        let oc = raw.load(as: ChObjectCell.self)
                        if oc.overflow != 0 {
                            let ovfRaw = vm.heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                            let ovf = ovfRaw.load(as: ChSmallValueArrayCell.self)
                            let ovfIdx = (Int(slot) - Int(hdr.aux))
                            if ovfIdx < Int(ovf.len) {
                                let sv = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)
                                val = vm.heap.unpackSmallValue(SmallValue(raw: sv))
                            } else {
                                val = .undefined
                            }
                        } else {
                            val = .undefined
                        }
                    }
                    if let acc = vm.asAccessorCell(val) {
                        return try vm.allocAccessorPropertyDescriptor(
                            get: vm.accessorGetterJSValue(acc),
                            set: vm.accessorSetterJSValue(acc),
                            attrs: attrs
                        )
                    }
                    return try vm.allocDataPropertyDescriptor(value: val, attrs: attrs)
                }
            }
            let mark = vm.pushTempRoot(obj)
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            defer { vm.popTempRoots(to: mark) }
            return try vm.makePropertyDescriptorObject(for: vm.tempRoot(at: mark), key: keyStr)
        }, name: "getOwnPropertyDescriptor", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("getOwnPropertyDescriptor")), CH_NATIVE_FAST_OBJECT_GET_OWN_PROP_DESC)
        try defineBuiltin(objCtor, name: "is", value: try registerNativeFunction({ vm, _, args in
            let a = args.count > 0 ? args[0] : .undefined
            let b = args.count > 1 ? args[1] : .undefined
            return .bool(vm.sameValue(a, b))
        }, name: "is", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("is")), CH_NATIVE_FAST_OBJECT_IS)
        try defineBuiltin(objCtor, name: "assign", value: try registerNativeFunction({ vm, _, args in
            guard let targetArg = args.first else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let targetObj = try vm.toObjectThrowing(targetArg)
            let mark = vm.pushTempRoot(targetObj)
            var srcRoots: [Int] = []
            if args.count > 1 {
                for i in 1..<args.count { srcRoots.append(vm.pushTempRoot(args[i])) }
            }
            defer { vm.popTempRoots(to: mark) }
            for sr in srcRoots {
                let rawSrc = vm.tempRoot(at: sr)
                if rawSrc.isUndefined || rawSrc.isNull { continue }
                vm.noteAssignSource(rawSrc)
                let fromObj = try vm.toObjectThrowing(rawSrc)
                let fromIdx = vm.pushTempRoot(fromObj)
                if vm.isProxyValue(vm.tempRoot(at: fromIdx)) {
                    let allKeys = try vm.proxyOwnKeys(proxy: vm.tempRoot(at: fromIdx))
                    let akIdx = vm.pushTempRoot(allKeys)
                    let len = vm.getArrayLikeLength(allKeys)
                    for i in 0..<len {
                        let k = vm.getIndexedElement(vm.tempRoot(at: akIdx), index: i)
                        let ks = try vm.toPropertyKey(k)
                        if let desc = try vm.proxyGetOwnPropertyDescriptor(proxy: vm.tempRoot(at: fromIdx), key: ks) {
                            let isEnum: Bool
                            switch desc {
                            case .data(_, let a), .accessor(_, _, let a): isEnum = a.contains(.enumerable)
                            }
                            if isEnum {
                                let atom = vm.internAtom(ks)
                                let v = try vm.getPropertyThrowing(vm.tempRoot(at: fromIdx), atomId: atom)
                                try vm.setProperty(vm.tempRoot(at: mark), atomId: atom, value: v, strict: true)
                            }
                        }
                    }
                    vm.popTempRoots(to: fromIdx)
                    continue
                }
                // Fast path for plain non-global, non-arguments objects with no canonical array indices:
                // walks shape entries directly without allocating key/symbol JS arrays or Swift strings.
                let curFrom = vm.tempRoot(at: fromIdx)
                if curFrom.isObject, let fPtr = curFrom.asPtr, !fPtr.isNull, !vm.isAnyRealmGlobalObject(fPtr) {
                    let fHdr = vm.heap.rawPtr(fPtr).load(as: ChCellHeader.self)
                    if UInt32(fHdr.kind) == CH_CELL_OBJECT,
                       (fHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
                       !vm.shapes.hasSymPrim(fHdr.extra),
                       !vm.shapes.hasLazyProps(fHdr.extra) {
                        let srcShape = fHdr.extra
                        var hasIndex = false
                        var hasSymbols = false
                        vm.shapes.forEachEntry(of: srcShape, enumerableOnly: false) { atom, _, _ in
                            if !vm.atomTable.isPlainNonIndexStringAtom(atom) {
                                if vm.atomTable.isSymbolAtom(atom) {
                                    hasSymbols = true
                                } else if !vm.atomTable.isSpecialPrefixAtom(atom) {
                                    hasIndex = true
                                }
                            }
                        }
                        if !hasIndex {
                            // Capture pre-merge target shape/inlineCap for ChVmState.assignMergeCache.
                            var mergeTargetShape: UInt32 = 0
                            var mergeTargetInlineCap: UInt16 = 0
                            var canRecordMerge = false
                            if !hasSymbols,
                               let tPtr0 = vm.tempRoot(at: mark).asPtr, !tPtr0.isNull, tPtr0 != fPtr {
                                let tOc0 = vm.heap.rawPtr(tPtr0).load(as: ChObjectCell.self)
                                if UInt32(tOc0.header.kind) == CH_CELL_OBJECT,
                                   tOc0.proto == vm.objectProto.raw,
                                   (tOc0.header.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) == 0 {
                                    mergeTargetShape = tOc0.header.extra
                                    mergeTargetInlineCap = tOc0.header.aux
                                    canRecordMerge = true
                                }
                            }
                            var sawAccessorOrShapeChange = false
                            var symAtoms: [(atom: UInt32, slot: UInt32, attrs: PropAttrs)] = []
                            try vm.shapes.forEachEntry(of: srcShape, enumerableOnly: false) { atom, slot, attrs in
                                if vm.atomTable.isSymbolAtom(atom) {
                                    if hasSymbols { symAtoms.append((atom, slot, attrs)) }
                                    return
                                }
                                guard vm.atomTable.isPlainNonIndexStringAtom(atom) else { return }
                                let srcNow = vm.tempRoot(at: fromIdx)
                                let sPtr = srcNow.asPtr!
                                let sRaw = vm.heap.rawPtr(sPtr)
                                let sHdr = sRaw.load(as: ChCellHeader.self)
                                let val: JSValue
                                if sHdr.extra == srcShape {
                                    guard attrs.contains(.enumerable) else { return }
                                    let rawVal: JSValue
                                    if slot < sHdr.aux {
                                        let sv = sRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
                                        rawVal = vm.heap.unpackSmallValue(SmallValue(raw: sv))
                                    } else {
                                        let oc = sRaw.load(as: ChObjectCell.self)
                                        if oc.overflow != 0 {
                                            let ovfRaw = vm.heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                                            let ovfIdx = (Int(slot) - Int(sHdr.aux))
                                            let ovfLen = Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len)
                                            rawVal = ovfIdx < ovfLen
                                                ? vm.heap.unpackSmallValue(SmallValue(raw: ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)))
                                                : .undefined
                                        } else {
                                            rawVal = .undefined
                                        }
                                    }
                                    if vm.asAccessorCell(rawVal) != nil {
                                        sawAccessorOrShapeChange = true
                                        val = try vm.getPropertyThrowing(srcNow, atomId: atom)
                                    } else {
                                        val = rawVal
                                    }
                                } else {
                                    sawAccessorOrShapeChange = true
                                    guard let (_, curAttrs) = vm.shapes.lookupSlotAndAttrs(shapeId: sHdr.extra, atomId: atom),
                                          curAttrs.contains(.enumerable) else { return }
                                    val = try vm.getPropertyThrowing(srcNow, atomId: atom)
                                }
                                try vm.setProperty(vm.tempRoot(at: mark), atomId: atom, value: val, strict: true)
                            }
                            if canRecordMerge && !sawAccessorOrShapeChange,
                               let tPtrAfter = vm.tempRoot(at: mark).asPtr, !tPtrAfter.isNull {
                                let tOcAfter = vm.heap.rawPtr(tPtrAfter).load(as: ChObjectCell.self)
                                if UInt32(tOcAfter.header.kind) == CH_CELL_OBJECT,
                                   tOcAfter.header.aux == mergeTargetInlineCap {
                                    vm.recordAssignMerge(
                                        targetShape: mergeTargetShape,
                                        targetInlineCap: mergeTargetInlineCap,
                                        srcShape: srcShape,
                                        resultShape: tOcAfter.header.extra
                                    )
                                }
                            }
                            if !symAtoms.isEmpty {
                                for (atom, slot, attrs) in symAtoms {
                                    let srcNow = vm.tempRoot(at: fromIdx)
                                    let sPtr = srcNow.asPtr!
                                    let sRaw = vm.heap.rawPtr(sPtr)
                                    let sHdr = sRaw.load(as: ChCellHeader.self)
                                    let val: JSValue
                                    if sHdr.extra == srcShape {
                                        guard attrs.contains(.enumerable) else { continue }
                                        let rawVal: JSValue
                                        if slot < sHdr.aux {
                                            let sv = sRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
                                            rawVal = vm.heap.unpackSmallValue(SmallValue(raw: sv))
                                        } else {
                                            let oc = sRaw.load(as: ChObjectCell.self)
                                            if oc.overflow != 0 {
                                                let ovfRaw = vm.heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                                                let ovfIdx = (Int(slot) - Int(sHdr.aux))
                                                let ovfLen = Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len)
                                                rawVal = ovfIdx < ovfLen
                                                    ? vm.heap.unpackSmallValue(SmallValue(raw: ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)))
                                                    : .undefined
                                            } else {
                                                rawVal = .undefined
                                            }
                                        }
                                        val = vm.asAccessorCell(rawVal) != nil
                                            ? try vm.getPropertyThrowing(srcNow, atomId: atom)
                                            : rawVal
                                    } else {
                                        guard let (_, curAttrs) = vm.shapes.lookupSlotAndAttrs(shapeId: sHdr.extra, atomId: atom),
                                              curAttrs.contains(.enumerable) else { continue }
                                        val = try vm.getPropertyThrowing(srcNow, atomId: atom)
                                    }
                                    try vm.setProperty(vm.tempRoot(at: mark), atomId: atom, value: val, strict: true)
                                }
                            }
                            vm.popTempRoots(to: fromIdx)
                            continue
                        }
                    }
                }
                let keysArr = try vm.ownPropertyNamesArray(vm.tempRoot(at: fromIdx), onlyEnumerable: true)
                let keysIdx = vm.pushTempRoot(keysArr)
                let len = vm.getArrayLikeLength(keysArr)
                for i in 0..<len {
                    let k = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                    if let ks = vm.readString(k) {
                        if let attrs = vm.getOwnPropertyAttrs(vm.tempRoot(at: fromIdx), key: ks),
                           attrs.contains(.enumerable) {
                            let atom = vm.internAtom(ks)
                            let v = try vm.getPropertyThrowing(vm.tempRoot(at: fromIdx), atomId: atom)
                            try vm.setProperty(vm.tempRoot(at: mark), atomId: atom, value: v, strict: true)
                        }
                    }
                }
                let symsArr = try vm.ownPropertySymbolsArray(vm.tempRoot(at: fromIdx))
                let symsIdx = vm.pushTempRoot(symsArr)
                let slen = vm.getArrayLikeLength(symsArr)
                for i in 0..<slen {
                    let sym = vm.getIndexedElement(vm.tempRoot(at: symsIdx), index: i)
                    let ks = try vm.toPropertyKey(sym)
                    if let attrs = vm.getOwnPropertyAttrs(vm.tempRoot(at: fromIdx), key: ks),
                       attrs.contains(.enumerable) {
                        let atom = vm.internAtom(ks)
                        let v = try vm.getPropertyThrowing(vm.tempRoot(at: fromIdx), atomId: atom)
                        try vm.setProperty(vm.tempRoot(at: mark), atomId: atom, value: v, strict: true)
                    }
                }
                vm.popTempRoots(to: fromIdx)
            }
            return vm.tempRoot(at: mark)
        }, name: "assign", length: 2), attrs: .builtinMethod)
        setNativeFastKind(getProperty(objCtor, atomId: internAtom("assign")), CH_NATIVE_FAST_OBJECT_ASSIGN)
        try defineBuiltin(.object(globalObject), name: "Object", value: objCtor, attrs: .builtinMethod)

        // 11. Reflect (full namespace installed in BuiltinsExtra.swift)

        // 12. Internal compiler runtime helpers (__ch_delete, __ch_in, __ch_for_in_keys)
        try setGlobal("__ch_delete", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .bool(true) }
            let strict = args.count >= 3 && vm.isTruthy(args[2])
            let target = args[0]
            if target.isNull || target.isUndefined {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let key = try vm.toPropertyKey(args[1])
            let deleted = try vm.deletePropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(key))
            if !deleted && strict {
                throw VMError.jsException("TypeError: Cannot delete property '\(key)'")
            }
            return .bool(deleted)
        })
        try setGlobal("__ch_in", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .bool(false) }
            let obj = args[1]
            guard obj.isObject || obj.isClosure else {
                throw VMError.jsException("TypeError: Cannot use 'in' operator to search for key in non-object")
            }
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let atom = try vm.toPropertyAtom(args[0])
            return .bool(try vm.hasPropertyInThrowing(vm.tempRoot(at: mark), atomId: atom))
        })
        setNativeFastKind(getGlobal("__ch_in"), CH_NATIVE_FAST_IN)
        try setGlobal("__ch_typeof_global", try registerNativeFunction { vm, _, args in
            guard let first = args.first, let name = vm.readString(first) else {
                return JSValue(raw: vm.statePtr.pointee.typeofUndefined)
            }
            let atom = vm.internAtom(name)
            if !vm.globalLexAtoms.isEmpty && vm.globalLexAtoms.contains(atom) {
                if vm.globalLexTDZ.contains(atom) {
                    throw VMError.jsException("ReferenceError: Cannot access '\(name)' before initialization")
                }
                let val = try vm.getPropertyThrowing(.object(vm.globalLexEnv), atomId: atom)
                return JSValue(raw: ch_typeof_fast(vm.statePtr, vm.statePtr.pointee.cageBase, val.raw))
            }
            if !vm.hasPropertyAtom(.object(vm.globalObject), atomId: atom) {
                return JSValue(raw: vm.statePtr.pointee.typeofUndefined)
            }
            let val = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: atom)
            return JSValue(raw: ch_typeof_fast(vm.statePtr, vm.statePtr.pointee.cageBase, val.raw))
        })
        try setGlobal("__ch_delete_global", try registerNativeFunction { vm, _, args in
            guard let first = args.first, let name = vm.readString(first) else { return .bool(true) }
            let atom = vm.internAtom(name)
            if !vm.globalLexAtoms.isEmpty && vm.globalLexAtoms.contains(atom) {
                return .bool(false)
            }
            let ok = try vm.deletePropertyThrowing(.object(vm.globalObject), atomId: atom)
            if ok { vm.globalVarAtoms.remove(atom) }
            return .bool(ok)
        })
        try setGlobal("__ch_tdz_err", try registerNativeFunction { vm, _, args in
            let name = args.first.flatMap { vm.readString($0) } ?? ""
            throw VMError.jsException("ReferenceError: Cannot access '\(name)' before initialization")
        })
        try setGlobal("__ch_to_str", try registerNativeFunction { vm, _, args in
            let v = args.isEmpty ? .undefined : args[0]
            if v.isString && !vm.isSymbolValue(v) { return v }
            return try vm.toJSStringValue(v)
        })
        setNativeFastKind(getGlobal("__ch_to_str"), CH_NATIVE_FAST_TO_STRING)
        try setGlobal("__ch_tpl_prim", try registerNativeFunction { vm, _, args in
            let v = args.isEmpty ? .undefined : args[0]
            if (v.isString && !vm.isSymbolValue(v)) || v.isNumber || v.isBool || v.isNull || v.isUndefined {
                return v
            }
            return try vm.toJSStringValue(v)
        })
        setNativeFastKind(getGlobal("__ch_tpl_prim"), CH_NATIVE_FAST_TPL_PRIM)
        try setGlobal("__ch_tpl_concat", try registerNativeFunction { vm, _, args in
            if args.isEmpty { return try vm.allocString("") }
            var out = WTF8Builder()
            for i in 0..<args.count {
                try vm.appendString(of: args[i], to: &out)
            }
            return try vm.allocString(out)
        })
        setNativeFastKind(getGlobal("__ch_tpl_concat"), CH_NATIVE_FAST_TEMPLATE_CONCAT)
        try setGlobal("__ch_set_proto_init", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let proto = args[1]
            if proto.isNull || proto.isObject || proto.isClosure {
                _ = try vm.setPrototypeOfThrowing(args[0], proto)
            }
            return .undefined
        })
        try setGlobal("__ch_priv_key", try registerNativeFunction { vm, _, args in
            let pName = args.first.flatMap { vm.readString($0) } ?? ""
            let id = vm.nextPrivateKeyId
            vm.nextPrivateKeyId &+= 1
            return try vm.allocString("\(JSVM.privPrefix)#\(id)_\(pName)")
        })
        try setGlobal("__ch_rest_from_args", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV)) }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            let start = max(0, Int(trunc(args[1].asNumber ?? 0.0)))
            let lenVal = vm.getProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"))
            let argc = max(0, Int(trunc(lenVal.asNumber ?? 0.0)))
            let count = max(argc - start, 0)
            let arr = try vm.allocArray(capacity: count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            if start < argc {
                for i in start..<argc {
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i)))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: v)
                }
            }
            return vm.tempRoot(at: arrIdx)
        })
        try setGlobal("__ch_bind_mapped_arg", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let cellIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            let idx = Int(trunc(args[1].asNumber ?? -1.0))
            guard idx >= 0 else { return .undefined }
            let curArgs = vm.tempRoot(at: mark)
            guard curArgs.isObject, let ptr = curArgs.asPtr, !ptr.isNull else { return .undefined }
            let lenVal = vm.getProperty(curArgs, atomId: vm.internAtom("length"))
            let argc = Int(trunc(lenVal.asNumber ?? 0.0))
            guard idx < argc else { return .undefined }
            try vm.bindMappedArgument(argsIdx: mark, index: idx, cellIdx: cellIdx)
            return .undefined
        })
        setNativeFastKind(getGlobal("__ch_bind_mapped_arg"), CH_NATIVE_FAST_BIND_MAPPED_ARG)
        try setGlobal("__ch_to_numeric", try registerNativeFunction { vm, _, args in
            let v = args.first ?? .undefined
            if v.isNumber || vm.isBigIntValue(v) { return v }
            let prim = try vm.toPrimitiveThrowing(v, hint: .number)
            if vm.isBigIntValue(prim) { return prim }
            return .number(try vm.toNumberThrowing(prim))
        })
        setNativeFastKind(getGlobal("__ch_to_numeric"), CH_NATIVE_FAST_TO_NUMERIC)
        try setGlobal("__ch_assert_global", try registerNativeFunction { vm, _, args in
            guard let first = args.first, let name = vm.readString(first) else { return .undefined }
            let atom = vm.internAtom(name)
            if !vm.globalLexAtoms.isEmpty && vm.globalLexAtoms.contains(atom) {
                if vm.globalLexTDZ.contains(atom) {
                    throw VMError.jsException("ReferenceError: Cannot access '\(name)' before initialization")
                }
                return .undefined
            }
            if !vm.hasPropertyAtom(.object(vm.globalObject), atomId: atom) {
                throw VMError.jsException("ReferenceError: \(name) is not defined")
            }
            return .undefined
        })
        try setGlobal("__ch_template_site", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let siteId = UInt64(max(0.0, trunc(args[0].asNumber ?? 0.0)))
            let key = (UInt64(vm.activeRealmId) << 40) | siteId
            if let cached = vm.templateSites[key] {
                return cached
            }
            let mark = vm.pushTempRoot(args[1])
            let rawIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            try vm.freezeObject(vm.tempRoot(at: rawIdx))
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("raw"), value: vm.tempRoot(at: rawIdx), attrs: [])
            try vm.freezeObject(vm.tempRoot(at: mark))
            let site = vm.tempRoot(at: mark)
            vm.setTemplateSite(key, site)
            return site
        })
        try setGlobal("__ch_require_obj", try registerNativeFunction { _, _, args in
            let v = args.first ?? .undefined
            if v.isNull || v.isUndefined {
                throw VMError.jsException("TypeError: Cannot destructure property of 'null' or 'undefined'")
            }
            return v
        })
        setNativeFastKind(getGlobal("__ch_require_obj"), CH_NATIVE_FAST_REQUIRE_OBJ)
        try setGlobal("__ch_to_prop_key", try registerNativeFunction { vm, _, args in
            let v = args.first ?? .undefined
            if vm.isSymbolValue(v) { return v }
            if v.isString { return v }
            if let n = v.asNumber, n.isFinite && n >= 0 && n <= 4294967294.0 && trunc(n) == n {
                return v
            }
            let prim = try vm.toPrimitiveThrowing(v, hint: .string)
            if vm.isSymbolValue(prim) { return prim }
            let s = try vm.toJSString(prim)
            return try vm.allocString(s)
        })
        setNativeFastKind(getGlobal("__ch_to_prop_key"), CH_NATIVE_FAST_TO_PROP_KEY)
        statePtr.pointee.toPropKeyAtom = internAtom("__ch_to_prop_key")
        try setGlobal("__ch_class_extends", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let ctor = args[0]
            let proto = args[1]
            let superClass = args[2]
            let mark = vm.pushTempRoot(ctor)
            let pIdx = vm.pushTempRoot(proto)
            let sIdx = vm.pushTempRoot(superClass)
            defer { vm.popTempRoots(to: mark) }
            if superClass.isNull {
                _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: pIdx), .null)
                return .undefined
            }
            guard vm.isConstructorValue(superClass) else {
                throw VMError.jsException("TypeError: Class extends value is not a constructor or null")
            }
            let superProto = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("prototype"))
            guard superProto.isNull || superProto.isObject || superProto.isClosure else {
                throw VMError.jsException("TypeError: Class extends value does not have valid prototype property")
            }
            let spIdx = vm.pushTempRoot(superProto)
            _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: pIdx), vm.tempRoot(at: spIdx))
            _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: mark), vm.tempRoot(at: sIdx))
            return .undefined
        })
        try setGlobal("__ch_script_init", try registerNativeFunction { vm, _, args in
            // ES 16.1.7 GlobalDeclarationInstantiation (atomic validation before any mutation)
            func splitNames(_ idx: Int) -> [String] {
                guard idx < args.count, let s = vm.readString(args[idx]), !s.isEmpty else { return [] }
                return s.split(separator: ",").map(String.init)
            }
            let lexNames = splitNames(0)
            let constNames = Set(splitNames(1))
            let varNames = splitNames(2)
            let funcNames = splitNames(3)
            let globalVal = JSValue.object(vm.globalObject)

            // Step 5: Check lexical names against existing var/lex declarations & restricted global properties
            for name in lexNames {
                let atom = vm.internAtom(name)
                if vm.globalVarAtoms.contains(atom) || vm.globalLexAtoms.contains(atom) {
                    throw VMError.jsException("SyntaxError: Identifier '\(name)' has already been declared")
                }
                if let desc = try vm.getOwnPropertyDescriptorInfo(globalVal, key: name) {
                    let isConfig: Bool
                    switch desc {
                    case .data(_, let attrs): isConfig = attrs.contains(.configurable)
                    case .accessor(_, _, let attrs): isConfig = attrs.contains(.configurable)
                    }
                    if !isConfig {
                        throw VMError.jsException("SyntaxError: Identifier '\(name)' has already been declared")
                    }
                }
            }
            // Step 6: Check var & function names against existing global lexical declarations
            let funcSet = Set(funcNames)
            for name in funcNames {
                if vm.globalLexAtoms.contains(vm.internAtom(name)) {
                    throw VMError.jsException("SyntaxError: Identifier '\(name)' has already been declared")
                }
            }
            for name in varNames {
                if vm.globalLexAtoms.contains(vm.internAtom(name)) {
                    throw VMError.jsException("SyntaxError: Identifier '\(name)' has already been declared")
                }
            }
            // Step 10: CanDeclareGlobalFunction for each function declaration
            for name in funcNames {
                if let desc = try vm.getOwnPropertyDescriptorInfo(globalVal, key: name) {
                    switch desc {
                    case .data(_, let attrs):
                        if !attrs.contains(.configurable) && !(attrs.contains(.writable) && attrs.contains(.enumerable)) {
                            throw VMError.jsException("TypeError: Cannot declare global function '\(name)'")
                        }
                    case .accessor(_, _, let attrs):
                        if !attrs.contains(.configurable) {
                            throw VMError.jsException("TypeError: Cannot declare global function '\(name)'")
                        }
                    }
                } else if !vm.isObjectExtensible(globalVal) {
                    throw VMError.jsException("TypeError: Cannot declare global function '\(name)' on non-extensible global object")
                }
            }
            // Step 12: CanDeclareGlobalVar for each var declaration (not already a function declaration)
            for name in varNames where !funcSet.contains(name) {
                if !vm.hasOwnProperty(globalVal, key: name) && !vm.isObjectExtensible(globalVal) {
                    throw VMError.jsException("TypeError: Cannot declare global variable '\(name)' on non-extensible global object")
                }
            }

            // All checks passed! Now instantiate bindings atomically.
            if !lexNames.isEmpty {
                if vm.globalLexEnv.isNull {
                    vm.globalLexEnv = try vm.allocObjectCell(inlineCap: 64, proto: .null, oldGen: true)
                    vm.statePtr.pointee.globalLexEnv = vm.globalLexEnv.raw
                    vm.cStateDirty = true
                }
                for name in lexNames {
                    let atom = vm.internAtom(name)
                    vm.globalLexAtoms.insert(atom)
                    vm.globalLexTDZ.insert(atom)
                    if constNames.contains(name) {
                        vm.globalLexConsts.insert(atom)
                    }
                    try vm.defineOwnProperty(.object(vm.globalLexEnv), atomId: atom, value: .empty, attrs: .defaultData)
                }
                vm.invalidatePICs()
            }
            for name in funcNames {
                vm.globalVarAtoms.insert(vm.internAtom(name))
            }
            for name in varNames where !funcSet.contains(name) {
                let atom = vm.internAtom(name)
                if !vm.hasOwnProperty(.object(vm.globalObject), key: name) {
                    try vm.defineOwnProperty(.object(vm.globalObject), atomId: atom, value: .undefined, attrs: [.writable, .enumerable])
                }
                vm.globalVarAtoms.insert(atom)
            }
            return .undefined
        })
        try setGlobal("__ch_decl_func", try registerNativeFunction { vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[0]) else { return .undefined }
            let isConfigurable = args.count >= 3 && vm.isTruthy(args[2])
            let valIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: valIdx) }
            let globalVal = JSValue.object(vm.globalObject)
            let atom = vm.internAtom(name)
            if let desc = try vm.getOwnPropertyDescriptorInfo(globalVal, key: name) {
                let existingConfig: Bool
                let existingAttrs: PropAttrs
                switch desc {
                case .data(_, let a): existingConfig = a.contains(.configurable); existingAttrs = a
                case .accessor(_, _, let a): existingConfig = a.contains(.configurable); existingAttrs = a
                }
                if existingConfig {
                    let attrs: PropAttrs = isConfigurable ? .defaultData : [.writable, .enumerable]
                    try vm.defineOwnProperty(.object(vm.globalObject), atomId: atom, value: vm.tempRoot(at: valIdx), attrs: attrs)
                } else {
                    try vm.defineOwnProperty(.object(vm.globalObject), atomId: atom, value: vm.tempRoot(at: valIdx), attrs: existingAttrs)
                }
            } else {
                let attrs: PropAttrs = isConfigurable ? .defaultData : [.writable, .enumerable]
                try vm.defineOwnProperty(.object(vm.globalObject), atomId: atom, value: vm.tempRoot(at: valIdx), attrs: attrs)
            }
            return .undefined
        })
        try setGlobal("__ch_decl_var", try registerNativeFunction { vm, _, args in
            guard let first = args.first, let name = vm.readString(first) else { return .undefined }
            let isConfigurable = args.count >= 2 && vm.isTruthy(args[1])
            let atom = vm.internAtom(name)
            if !vm.hasOwnProperty(.object(vm.globalObject), key: name) {
                let attrs: PropAttrs = isConfigurable ? .defaultData : [.writable, .enumerable]
                try vm.defineOwnProperty(.object(vm.globalObject), atomId: atom, value: .undefined, attrs: attrs)
            }
            if !isConfigurable {
                vm.globalVarAtoms.insert(atom)
            }
            return .undefined
        })
        try setGlobal("__ch_decl_lex", try registerNativeFunction { vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[0]) else { return .undefined }
            let isConst = args.count >= 3 && vm.isTruthy(args[2])
            let valIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: valIdx) }
            if vm.globalLexEnv.isNull {
                vm.globalLexEnv = try vm.allocObjectCell(inlineCap: 64, proto: .null, oldGen: true)
                vm.statePtr.pointee.globalLexEnv = vm.globalLexEnv.raw
                vm.cStateDirty = true
            }
            let atom = vm.internAtom(name)
            vm.globalLexAtoms.insert(atom)
            vm.globalLexTDZ.remove(atom)
            if isConst {
                vm.globalLexConsts.insert(atom)
            }
            let lexAttrs: PropAttrs = isConst ? [.enumerable] : .defaultData
            try vm.defineOwnProperty(.object(vm.globalLexEnv), atomId: atom, value: vm.tempRoot(at: valIdx), attrs: lexAttrs)
            vm.invalidatePICs()
            return .undefined
        })
        try setGlobal("__ch_for_in_keys", try registerNativeFunction { vm, _, args in
            guard let target = args.first, !target.isUndefined && !target.isNull else {
                return try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            }
            var cachedKeys: UInt64 = 0
            if ch_for_in_cache_lookup(vm.statePtr, target.raw, &cachedKeys) != 0 {
                return JSValue(raw: cachedKeys)
            }
            // Fast path: plain CH_CELL_OBJECT prototype chain (no Proxies, arrays, arguments, or host objects).
            // Walks ShapeTable entries directly by UInt32 atom ID and stops at pristine Object.prototype.
            if target.isObject, let startPtr = target.asPtr, !startPtr.isNull {
                var chain: [(shapeId: UInt32, isGlobal: Bool)] = []
                var cur = startPtr
                var plainChainOk = true
                var chainSteps = 0
                let pristineOpShape = vm.statePtr.pointee.pristineObjectProtoShape
                while !cur.isNull {
                    if chainSteps >= 64 { plainChainOk = false; break }
                    let oc = vm.heap.rawPtr(cur).load(as: ChObjectCell.self)
                    if UInt32(oc.header.kind) != CH_CELL_OBJECT || (oc.header.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 || vm.shapes.hasLazyProps(oc.header.extra) {
                        plainChainOk = false
                        break
                    }
                    if cur == vm.objectProto && pristineOpShape != 0 && oc.header.extra == pristineOpShape {
                        break
                    }
                    chain.append((oc.header.extra, vm.isAnyRealmGlobalObject(cur)))
                    cur = HeapPtr32(unchecked: oc.proto)
                    chainSteps += 1
                }
                if plainChainOk {
                    let mark = vm.pushTempRoot(target)
                    defer { vm.popTempRoots(to: mark) }
                    if chain.isEmpty {
                        let outArr = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let outIdx = vm.pushTempRoot(outArr)
                        vm.recordForInCache(target: vm.tempRoot(at: mark), keys: vm.tempRoot(at: outIdx), fromProto: false)
                        return vm.tempRoot(at: outIdx)
                    }
                    if chain.count == 1 {
                        let (shape0, isGlobal0) = chain[0]
                        let cap = min(max(vm.shapes.liveCount(of: shape0), 4), 4096)
                        let outArr = try vm.allocArray(capacity: cap, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let outIdx = vm.pushTempRoot(outArr)
                        try vm.pushOrderedShapeKeys(shapeId: shape0, onlyEnumerable: true, into: outIdx, skipCompilerHelpers: isGlobal0)
                        vm.recordForInCache(target: vm.tempRoot(at: mark), keys: vm.tempRoot(at: outIdx), fromProto: false)
                        return vm.tempRoot(at: outIdx)
                    }
                    var seenAtoms: Set<UInt32> = []
                    var outAtoms: [UInt32] = []
                    var keyFromProto = false
                    for (level, entry) in chain.enumerated() {
                        var levelIndices: [(UInt32, UInt32)] = []
                        var levelOthers: [UInt32] = []
                        vm.shapes.forEachEntry(of: entry.shapeId, enumerableOnly: false) { atomId, _, attrs in
                            if vm.atomTable.isSpecialPrefixAtom(atomId) { return }
                            if entry.isGlobal && vm.atomTable.isCompilerHelperAtom(atomId) { return }
                            // Non-enumerable child properties still shadow enumerable prototype properties.
                            if !seenAtoms.insert(atomId).inserted { return }
                            guard attrs.contains(.enumerable) else { return }
                            if vm.atomTable.isPlainNonIndexStringAtom(atomId) {
                                levelOthers.append(atomId)
                            } else if let idx = vm.atomTable.parseCanonicalArrayIndex(atomId) {
                                levelIndices.append((idx, atomId))
                            } else {
                                levelOthers.append(atomId)
                            }
                        }
                        if levelIndices.count > 1 {
                            levelIndices.sort { $0.0 < $1.0 }
                        }
                        if level > 0 && (!levelIndices.isEmpty || !levelOthers.isEmpty) {
                            keyFromProto = true
                        }
                        for (_, atomId) in levelIndices { outAtoms.append(atomId) }
                        for atomId in levelOthers { outAtoms.append(atomId) }
                    }
                    let outArr = try vm.allocArray(capacity: min(max(outAtoms.count, 4), 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let outIdx = vm.pushTempRoot(outArr)
                    for atomId in outAtoms {
                        let s = try vm.allocStringFromAtom(atomId)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: s)
                    }
                    vm.recordForInCache(target: vm.tempRoot(at: mark), keys: vm.tempRoot(at: outIdx), fromProto: keyFromProto)
                    return vm.tempRoot(at: outIdx)
                }
            }
            let mark = vm.pushTempRoot(target)
            let curIdx = vm.pushTempRoot(target)
            let outArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            var seen: Set<UTF8Key> = []
            var keyFromProto = false
            var steps = 0
            while steps < 64 {
                let cur = vm.tempRoot(at: curIdx)
                if cur.isNull || cur.isUndefined { break }
                let allKeys = try vm.ownPropertyNamesArray(cur, onlyEnumerable: false)
                let keysIdx = vm.pushTempRoot(allKeys)
                let len = vm.getArrayLikeLength(allKeys)
                for i in 0..<len {
                    let k = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                    let kIdx = vm.pushTempRoot(k)
                    if let ks = vm.readString(k), seen.insert(UTF8Key(ks)).inserted {
                        let isEnum: Bool
                        if vm.isProxyValue(vm.tempRoot(at: curIdx)) {
                            isEnum = true // `__ch_for_in_has` asks the proxy when the loop comes to the key
                        } else if let attrs = vm.getOwnPropertyAttrs(vm.tempRoot(at: curIdx), key: ks) {
                            isEnum = attrs.contains(.enumerable)
                        } else {
                            isEnum = false
                        }
                        if isEnum {
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: kIdx))
                            if steps > 0 { keyFromProto = true }
                        }
                    }
                    vm.popTempRoots(to: kIdx)
                }
                vm.popTempRoots(to: keysIdx)
                let nextProto = try vm.getPrototypeOfThrowing(vm.tempRoot(at: curIdx))
                vm.tempRoots[curIdx] = nextProto
                steps += 1
            }
            vm.recordForInCache(target: vm.tempRoot(at: mark), keys: vm.tempRoot(at: outIdx), fromProto: keyFromProto)
            return vm.tempRoot(at: outIdx)
        })
        setNativeFastKind(getGlobal("__ch_for_in_keys"), CH_NATIVE_FAST_FOR_IN_KEYS)
        let forInHasFn = try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .bool(true) }
            let obj = args[0]
            if !(obj.isObject || obj.isClosure) { return .bool(true) }
            guard let ks = vm.readString(args[1]) else { return .bool(true) }
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            var cur = obj
            var steps = 0
            while steps < 64 {
                if vm.isProxyValue(cur) {
                    let curIdx = vm.pushTempRoot(cur)
                    switch try vm.getOwnPropertyDescriptorInfo(cur, key: ks) {
                    case .data(_, let attrs)?, .accessor(_, _, let attrs)?: return .bool(attrs.contains(.enumerable))
                    case nil: break
                    }
                    cur = vm.tempRoot(at: curIdx)
                } else if vm.hasOwnProperty(cur, key: ks) {
                    if let attrs = vm.getOwnPropertyAttrs(cur, key: ks) {
                        return .bool(attrs.contains(.enumerable))
                    }
                    return .bool(true)
                }
                let next = try vm.getPrototypeOfThrowing(cur)
                if next.isNull || next.isUndefined { return .bool(false) }
                cur = next
                steps += 1
            }
            return .bool(false)
        }
        try setGlobal("__ch_for_in_has", forInHasFn)
        setNativeFastKind(forInHasFn, CH_NATIVE_FAST_FOR_IN_HAS)
        try setGlobal("__ch_slice", try registerNativeFunction { vm, _, args in
            guard let src = args.first else {
                return try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            }
            let start = args.count > 1 ? safeBoundedInt(vm.toNumber(args[1]), min: 0, max: 1 << 20) : 0
            let mark = vm.pushTempRoot(src)
            let len = vm.getArrayLikeLength(src)
            let count = max(len - start, 0)
            let outArr = try vm.allocArray(capacity: count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            if start < len {
                for i in start..<len {
                    let el = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: el)
                }
            }
            return vm.tempRoot(at: outIdx)
        })
        try setGlobal("__ch_get_iter", try registerNativeFunction { vm, _, args in
            guard let target = args.first, !target.isUndefined && !target.isNull else {
                throw VMError.jsException("TypeError: \(vm.toDisplayString(args.first ?? .undefined)) is not iterable")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let iterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(JSVM.symIterator))
            guard vm.isCallable(iterMethod) else {
                throw VMError.jsException("TypeError: \(vm.toDisplayString(vm.tempRoot(at: mark))) is not iterable")
            }
            let iter = try vm.call(iterMethod, thisVal: vm.tempRoot(at: mark), args: [])
            guard iter.isObject || iter.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            return iter
        })
        setNativeFastKind(getGlobal("__ch_get_iter"), CH_NATIVE_FAST_GET_ITER)
        // C code decides (ch_interp_plain_array). `false` is always correct: the iteration protocol runs.
        try setGlobal("__ch_plain_array", try registerNativeFunction { _, _, _ in .false })
        setNativeFastKind(getGlobal("__ch_plain_array"), CH_NATIVE_FAST_PLAIN_ARRAY)
        try setGlobal("__ch_iter_step", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: Iterator next is not callable")
            }
            let step = try vm.call(args[1], thisVal: args[0], args: [])
            guard step.isObject || step.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            return step
        })
        setNativeFastKind(getGlobal("__ch_iter_step"), CH_NATIVE_FAST_ITER_STEP)
        try setGlobal("__ch_iter_step_arg", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: Iterator next is not callable")
            }
            let callArgs: [JSValue] = args.count >= 3 ? [args[2]] : []
            let step = try vm.call(args[1], thisVal: args[0], args: callArgs)
            guard step.isObject || step.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            return step
        })
        setNativeFastKind(getGlobal("__ch_iter_step_arg"), CH_NATIVE_FAST_ITER_STEP_ARG)
        try setGlobal("__ch_iter_throw_or_close", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: The iterator does not provide a 'throw' method")
            }
            let mark = vm.pushTempRoot(args[0])
            let argIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            let throwFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("throw"))
            if throwFn.isUndefined || throwFn.isNull {
                let retFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("return"))
                if !retFn.isUndefined && !retFn.isNull {
                    guard vm.isCallable(retFn) else {
                        throw VMError.jsException("TypeError: Iterator return is not a function")
                    }
                    let res = try vm.call(retFn, thisVal: vm.tempRoot(at: mark), args: [])
                    guard res.isObject || res.isClosure else {
                        throw VMError.jsException("TypeError: Iterator result is not an object")
                    }
                }
                throw VMError.jsException("TypeError: The iterator does not provide a 'throw' method")
            }
            guard vm.isCallable(throwFn) else {
                throw VMError.jsException("TypeError: Iterator throw is not a function")
            }
            let step = try vm.call(throwFn, thisVal: vm.tempRoot(at: mark), args: [vm.tempRoot(at: argIdx)])
            guard step.isObject || step.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            return step
        })
        try setGlobal("__ch_iter_return_or_done", try registerNativeFunction { vm, _, args in
            guard let iter = args.first else { return .undefined }
            let mark = vm.pushTempRoot(iter)
            let valIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let retFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("return"))
            if retFn.isUndefined || retFn.isNull {
                return .undefined // sentinel: no return method on delegated iterator
            }
            guard vm.isCallable(retFn) else {
                throw VMError.jsException("TypeError: Iterator return is not a function")
            }
            let step = try vm.call(retFn, thisVal: vm.tempRoot(at: mark), args: [vm.tempRoot(at: valIdx)])
            guard step.isObject || step.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            return step
        })

        // %IteratorPrototype%, %GeneratorPrototype%, %AsyncIteratorPrototype%, %AsyncGeneratorPrototype%
        let iterProtoVal = JSValue.object(iteratorProto)
        let iterSelfFn = try registerNativeFunction({ _, thisVal, _ in
            thisVal
        }, name: "[Symbol.iterator]", length: 0)
        setNativeFastKind(iterSelfFn, CH_NATIVE_FAST_ITER_SELF)
        try defineBuiltin(iterProtoVal, name: JSVM.symIterator, value: iterSelfFn, attrs: .builtinMethod)

        let genProtoVal = JSValue.object(generatorProto)
        let genFnProtoVal = JSValue.object(generatorFunctionProto)
        try defineBuiltin(genFnProtoVal, name: "prototype", value: genProtoVal, attrs: .builtinMeta)
        try defineBuiltin(genFnProtoVal, name: JSVM.symToStringTag, value: try allocString("GeneratorFunction", oldGen: true), attrs: .builtinMeta)
        try defineBuiltin(genProtoVal, name: "constructor", value: genFnProtoVal, attrs: .builtinMeta)
        try defineBuiltin(genProtoVal, name: JSVM.symToStringTag, value: try allocString("Generator", oldGen: true), attrs: .builtinMeta)
        let genStepAtom = internAtom("\(JSVM.internalPrefix)gen_step")
        let genStateAtom = internAtom("\(JSVM.internalPrefix)gen_state")

        func generatorShape(_ vm: JSVM) -> UInt32 {
            let cached = vm.statePtr.pointee.genShapeId
            if cached != 0 { return cached }
            var shape = vm.shapes.rootShapeId
            shape = vm.shapes.transitionAdd(from: shape, atomId: genStepAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
            shape = vm.shapes.transitionAdd(from: shape, atomId: genStateAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
            vm.statePtr.pointee.genShapeId = shape
            return shape
        }

        func makeIterResult(_ vm: JSVM, value: JSValue, done: Bool) throws -> JSValue {
            let vIdx = vm.pushTempRoot(value)
            defer { vm.popTempRoots(to: vIdx) }
            let shape = vm.statePtr.pointee.iterResultShape
            if shape != 0 {
                let obj = try vm.allocObjectCell(inlineCap: 4, shapeId: shape, proto: vm.objectProto)
                let oIdx = vm.pushTempRoot(.object(obj))
                vm.syncFromC()
                let valSv = try vm.heap.packSmallValue(vm.tempRoot(at: vIdx), roots: vm)
                vm.syncToC()
                let cur = vm.tempRoot(at: oIdx).asPtr!
                let slots = vm.heap.rawPtr(cur).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[0] = valSv.raw
                slots[1] = done ? CH_SV_TRUE : CH_SV_FALSE
                vm.heap.writeBarrier(container: cur.raw, stored: valSv)
                return vm.tempRoot(at: oIdx)
            }
            let obj = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let oIdx = vm.pushTempRoot(.object(obj))
            try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("value"), value: vm.tempRoot(at: vIdx))
            try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("done"), value: .bool(done))
            return vm.tempRoot(at: oIdx)
        }

        func generatorResume(_ vm: JSVM, _ thisVal: JSValue, cmd: Int, arg: JSValue, method: String) throws -> JSValue {
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method Generator.prototype.\(method) called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let argIdx = vm.pushTempRoot(arg)
            defer { vm.popTempRoots(to: mark) }
            let stepFn = vm.hasOwnSlot(thisVal, atomId: genStepAtom) ? vm.getProperty(vm.tempRoot(at: mark), atomId: genStepAtom) : .undefined
            guard stepFn.isClosure || vm.isNativeFunction(stepFn) else {
                throw VMError.jsException("TypeError: Method Generator.prototype.\(method) called on incompatible receiver")
            }
            let stepIdx = vm.pushTempRoot(stepFn)
            let state = Int(vm.getProperty(vm.tempRoot(at: mark), atomId: genStateAtom).asNumber ?? 3)
            if state == 1 {
                throw VMError.jsException("TypeError: Generator is already running")
            }
            if state == 3 {
                if cmd == 2 {
                    let thrown = vm.tempRoot(at: argIdx)
                    vm.statePtr.pointee.exception = thrown.raw
                    vm.hasPendingJSException = true
                    throw VMError.jsException(vm.toDisplayString(thrown))
                }
                if cmd == 1 { return try makeIterResult(vm, value: vm.tempRoot(at: argIdx), done: true) }
                return try makeIterResult(vm, value: .undefined, done: true)
            }
            if state == 0 && cmd != 0 {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: genStateAtom, value: .number(3))
                if cmd == 2 {
                    let thrown = vm.tempRoot(at: argIdx)
                    vm.statePtr.pointee.exception = thrown.raw
                    vm.hasPendingJSException = true
                    throw VMError.jsException(vm.toDisplayString(thrown))
                }
                return try makeIterResult(vm, value: vm.tempRoot(at: argIdx), done: true)
            }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: genStateAtom, value: .number(1))
            do {
                let res = try vm.call(vm.tempRoot(at: stepIdx), thisVal: .undefined, args: [.number(Double(cmd)), vm.tempRoot(at: argIdx)])
                let resIdx = vm.pushTempRoot(res)
                // Not a read of `done`: `yield*` can return the object of an iterator with a getter.
                let nextState: Double = ch_generator_result_is_done(vm.statePtr, res.raw) != 0 ? 3.0 : 2.0
                try vm.setProperty(vm.tempRoot(at: mark), atomId: genStateAtom, value: .number(nextState))
                return vm.tempRoot(at: resIdx)
            } catch {
                try? vm.setProperty(vm.tempRoot(at: mark), atomId: genStateAtom, value: .number(3))
                throw error
            }
        }

        let genNextFn = try registerNativeFunction({ vm, tv, args in
            try generatorResume(vm, tv, cmd: 0, arg: args.first ?? .undefined, method: "next")
        }, name: "next", length: 1)
        setNativeFastKind(genNextFn, CH_NATIVE_FAST_GEN_NEXT)
        try defineBuiltin(genProtoVal, name: "next", value: genNextFn, attrs: .builtinMethod)
        let genReturnFn = try registerNativeFunction({ vm, tv, args in
            try generatorResume(vm, tv, cmd: 1, arg: args.first ?? .undefined, method: "return")
        }, name: "return", length: 1)
        setNativeFastKind(genReturnFn, CH_NATIVE_FAST_GEN_RETURN)
        try defineBuiltin(genProtoVal, name: "return", value: genReturnFn, attrs: .builtinMethod)
        let genThrowFn = try registerNativeFunction({ vm, tv, args in
            try generatorResume(vm, tv, cmd: 2, arg: args.first ?? .undefined, method: "throw")
        }, name: "throw", length: 1)
        setNativeFastKind(genThrowFn, CH_NATIVE_FAST_GEN_THROW)
        try defineBuiltin(genProtoVal, name: "throw", value: genThrowFn, attrs: .builtinMethod)

        try setGlobal("__ch_make_generator", try registerNativeFunction { vm, _, args in
            let stepFn = args.first ?? .undefined
            let mark = vm.pushTempRoot(stepFn)
            defer { vm.popTempRoots(to: mark) }
            var instProto = vm.generatorProto
            if let fp = vm.statePtr.pointee.fp, fp.pointee.closure != 0 {
                let genFn = JSValue.closure(HeapPtr32(unchecked: fp.pointee.closure))
                if let pVal = try? vm.getPropertyThrowing(genFn, atomId: vm.internAtom("prototype")),
                   pVal.isObject, let pPtr = pVal.asPtr, !pPtr.isNull {
                    instProto = pPtr
                }
            }
            let protoIdx = vm.pushTempRoot(.object(instProto))
            let genShape = generatorShape(vm)
            let genPtr = try vm.allocObjectCell(inlineCap: 4, shapeId: genShape, proto: vm.tempRoot(at: protoIdx).asPtr ?? vm.generatorProto)
            let genIdx = vm.pushTempRoot(.object(genPtr))
            vm.syncFromC()
            let stepSv = try vm.heap.packSmallValue(vm.tempRoot(at: mark), roots: vm)
            vm.syncToC()
            let cur = vm.tempRoot(at: genIdx).asPtr!
            let slots = vm.heap.rawPtr(cur).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = stepSv.raw
            slots[1] = CH_STAG_SMI
            vm.heap.writeBarrier(container: cur.raw, stored: stepSv)
            return vm.tempRoot(at: genIdx)
        })

        setNativeFastKind(getGlobal("__ch_make_generator"), CH_NATIVE_FAST_MAKE_GENERATOR)

        try setGlobal("__ch_iter_close", try registerNativeFunction { vm, _, args in
            guard let iter = args.first, iter.isObject || iter.isClosure else { return .undefined }
            let mark = vm.pushTempRoot(iter)
            defer { vm.popTempRoots(to: mark) }
            let retFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("return"))
            if retFn.isUndefined || retFn.isNull { return .undefined }
            guard vm.isCallable(retFn) else {
                throw VMError.jsException("TypeError: Iterator return is not a function")
            }
            let res = try vm.call(retFn, thisVal: vm.tempRoot(at: mark), args: [])
            guard res.isObject || res.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            return .undefined
        })
        setNativeFastKind(getGlobal("__ch_iter_close"), CH_NATIVE_FAST_ITER_CLOSE)
        try setGlobal("__ch_iter_close_quiet", try registerNativeFunction { vm, _, args in
            guard let iter = args.first, iter.isObject || iter.isClosure else { return .undefined }
            let mark = vm.pushTempRoot(iter)
            defer { vm.popTempRoots(to: mark) }
            if let retFn = try? vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("return")),
               !retFn.isUndefined && !retFn.isNull,
               vm.isCallable(retFn) {
                _ = try? vm.call(retFn, thisVal: vm.tempRoot(at: mark), args: [])
            }
            return .undefined
        })
        try setGlobal("__ch_spread_into", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let srcIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            let src = vm.tempRoot(at: srcIdx)
            if src.isUndefined || src.isNull {
                throw VMError.jsException("TypeError: Cannot spread null or undefined")
            }
            try vm.appendIterable(itemsIdx: srcIdx, arrayIdx: mark, notIterable: "Spread syntax requires iterable")
            return vm.tempRoot(at: mark)
        })
        setNativeFastKind(getGlobal("__ch_spread_into"), CH_NATIVE_FAST_SPREAD_INTO)
        // __ch_spread_new(src, reserve): the new array [...src], which gets about `reserve` more elements.
        try setGlobal("__ch_spread_new", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            if args[0].isUndefined || args[0].isNull {
                throw VMError.jsException("TypeError: Cannot spread null or undefined")
            }
            let arrayIdx = vm.pushTempRoot(try vm.allocArray(elementsKind: UInt16(CH_ELEM_PACKED_SV)))
            try vm.appendIterable(itemsIdx: mark, arrayIdx: arrayIdx, notIterable: "Spread syntax requires iterable")
            return vm.tempRoot(at: arrayIdx)
        })
        setNativeFastKind(getGlobal("__ch_spread_new"), CH_NATIVE_FAST_SPREAD_NEW)
        try setGlobal("__ch_obj_rest", try registerNativeFunction { vm, _, args in
            guard let src = args.first, !src.isUndefined && !src.isNull else {
                throw VMError.jsException("TypeError: Cannot destructure null or undefined")
            }
            // Fast path for plain non-arguments objects with plain string data properties (e.g. React props rest):
            // copies directly from shape entries without allocating ownPropertyNames/Symbols arrays or Set<String>.
            if src.isObject, let srcPtr = src.asPtr, !srcPtr.isNull {
                let srcRaw = vm.heap.rawPtr(srcPtr)
                let srcHdr = srcRaw.load(as: ChCellHeader.self)
                if UInt32(srcHdr.kind) == CH_CELL_OBJECT,
                   (srcHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
                   !vm.shapes.hasSymPrim(srcHdr.extra),
                   !vm.shapes.hasLazyProps(srcHdr.extra) {
                    var exclAtoms: [UInt32] = []
                    var exclOk = true
                    var allExclAsciiInline = true
                    if args.count > 1 {
                        let exclArr = args[1]
                        let elen = vm.getArrayLikeLength(exclArr)
                        if elen > 0 {
                            exclAtoms.reserveCapacity(elen)
                            for i in 0..<elen {
                                let k = vm.getIndexedElement(exclArr, index: i)
                                if let a = vm.internAtomFromAsciiString(k) {
                                    exclAtoms.append(a)
                                    if let kp = k.asPtr, !kp.isNull {
                                        let kh = vm.heap.rawPtr(kp).load(as: ChCellHeader.self)
                                        if UInt32(kh.kind) != CH_CELL_STRING_INLINE || kh.extra == 0 || a == 0 {
                                            allExclAsciiInline = false
                                        }
                                    } else {
                                        allExclAsciiInline = false
                                    }
                                } else if k.isCell, let kp = k.asPtr, !kp.isNull {
                                    allExclAsciiInline = false
                                    let kh = vm.heap.rawPtr(kp).load(as: ChCellHeader.self)
                                    if UInt32(kh.kind) == CH_CELL_SYMBOL {
                                        exclAtoms.append(vm.heap.rawPtr(kp).load(as: ChSymbolCell.self).atomId)
                                    } else {
                                        exclOk = false
                                        break
                                    }
                                } else {
                                    exclOk = false
                                    break
                                }
                            }
                        }
                    }
                    if exclOk {
                        let entries = vm.shapes.orderedEntries(of: srcHdr.extra, enumerableOnly: true)
                        var kept: [(atomId: UInt32, slot: UInt32)] = []
                        kept.reserveCapacity(entries.count)
                        var fastOk = true
                        for e in entries {
                            if !vm.atomTable.isPlainNonIndexStringAtom(e.atomId) {
                                fastOk = false
                                break
                            }
                            if exclAtoms.contains(e.atomId) { continue }
                            let sv: UInt32
                            if e.slot < srcHdr.aux {
                                sv = srcRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(e.slot) * 4).load(as: UInt32.self)
                            } else {
                                let oc = srcRaw.load(as: ChObjectCell.self)
                                if oc.overflow != 0 {
                                    let ovfRaw = vm.heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                                    let ovf = ovfRaw.load(as: ChSmallValueArrayCell.self)
                                    let ovfIdx = (Int(e.slot) - Int(srcHdr.aux))
                                    sv = ovfIdx < Int(ovf.len) ? ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self) : CH_SV_UNDEFINED
                                } else {
                                    sv = CH_SV_UNDEFINED
                                }
                            }
                            if vm.asAccessorCell(vm.heap.unpackSmallValue(SmallValue(raw: sv))) != nil {
                                fastOk = false
                                break
                            }
                            kept.append(e)
                        }
                        if fastOk {
                            let srcShapeId = srcHdr.extra
                            let canCacheRest = allExclAsciiInline
                                && exclAtoms.count <= Int(CH_OBJ_REST_MAX_EXCL)
                                && kept.count <= Int(CH_OBJ_REST_MAX_COPY)
                                && kept.allSatisfy({ $0.slot < 256 })
                            let mark = vm.pushTempRoot(src)
                            let outCap: UInt16 = kept.count <= 4 ? 4 : UInt16(min((kept.count + 3) & ~3, 32))
                            let outPtr = try vm.allocObjectCell(inlineCap: outCap, proto: vm.objectProto)
                            let outIdx = vm.pushTempRoot(.object(outPtr))
                            defer { vm.popTempRoots(to: mark) }
                            for e in kept {
                                let curPtr = vm.tempRoot(at: mark).asPtr!
                                let curRaw = vm.heap.rawPtr(curPtr)
                                let curHdr = curRaw.load(as: ChCellHeader.self)
                                let sv: UInt32
                                if e.slot < curHdr.aux {
                                    sv = curRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(e.slot) * 4).load(as: UInt32.self)
                                } else {
                                    let oc = curRaw.load(as: ChObjectCell.self)
                                    if oc.overflow != 0 {
                                        let ovfRaw = vm.heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                                        let ovf = ovfRaw.load(as: ChSmallValueArrayCell.self)
                                        let ovfIdx = (Int(e.slot) - Int(curHdr.aux))
                                        sv = ovfIdx < Int(ovf.len) ? ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self) : CH_SV_UNDEFINED
                                    } else {
                                        sv = CH_SV_UNDEFINED
                                    }
                                }
                                let val = vm.heap.unpackSmallValue(SmallValue(raw: sv))
                                try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: e.atomId, value: val, attrs: .defaultData)
                            }
                            let outVal = vm.tempRoot(at: outIdx)
                            if canCacheRest, let finalOutPtr = outVal.asPtr, !finalOutPtr.isNull {
                                let outHdr = vm.heap.rawPtr(finalOutPtr).load(as: ChCellHeader.self)
                                // @ref LLP 0003#dictionary-shapes -- no cache gives a dictionary shape to a second object
                                if UInt32(outHdr.kind) == CH_CELL_OBJECT && Int(outHdr.aux) >= kept.count,
                                   !ShapeTable.isDictionary(srcShapeId), !ShapeTable.isDictionary(outHdr.extra) {
                                    var entry = ChObjRestEntry()
                                    entry.srcShapeId = srcShapeId
                                    entry.dstShapeId = outHdr.extra
                                    entry.epoch = vm.statePtr.pointee.picEpoch
                                    entry.dstInlineCap = outHdr.aux
                                    entry.exclCount = UInt8(exclAtoms.count)
                                    entry.numCopy = UInt8(kept.count)
                                    entry.valid = 1
                                    withUnsafeMutableBytes(of: &entry.exclAtoms) { rawAtoms in
                                        let dst = rawAtoms.bindMemory(to: UInt32.self)
                                        for (i, a) in exclAtoms.enumerated() {
                                            dst[i] = a
                                        }
                                    }
                                    withUnsafeMutableBytes(of: &entry.srcSlots) { rawSlots in
                                        for (i, e) in kept.enumerated() {
                                            rawSlots[i] = UInt8(e.slot)
                                        }
                                    }
                                    let idx = exclAtoms.withUnsafeBufferPointer { buf in
                                        Int(ch_obj_rest_hash(srcShapeId, buf.baseAddress, UInt32(buf.count)))
                                    }
                                    vm.ensureObjRestCache()[idx] = entry
                                }
                            }
                            return outVal
                        }
                    }
                }
            }
            let mark = vm.pushTempRoot(src)
            let exclIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            defer { vm.popTempRoots(to: mark) }
            var excluded: Set<UTF8Key> = []
            if exclIdx >= 0 {
                let exclArr = vm.tempRoot(at: exclIdx)
                let elen = vm.getArrayLikeLength(exclArr)
                for i in 0..<elen {
                    let k = vm.getIndexedElement(vm.tempRoot(at: exclIdx), index: i)
                    excluded.insert(UTF8Key(try vm.toPropertyKey(k)))
                }
            }
            if vm.isProxyValue(vm.tempRoot(at: mark)) {
                let allKeys = try vm.proxyOwnKeys(proxy: vm.tempRoot(at: mark))
                let akIdx = vm.pushTempRoot(allKeys)
                let len = vm.getArrayLikeLength(allKeys)
                for i in 0..<len {
                    let k = vm.getIndexedElement(vm.tempRoot(at: akIdx), index: i)
                    let ks = try vm.toPropertyKey(k)
                    if excluded.contains(UTF8Key(ks)) { continue }
                    if let desc = try vm.proxyGetOwnPropertyDescriptor(proxy: vm.tempRoot(at: mark), key: ks) {
                        let isEnum: Bool
                        switch desc {
                        case .data(_, let a), .accessor(_, _, let a): isEnum = a.contains(.enumerable)
                        }
                        if isEnum {
                            let atom = vm.internAtom(ks)
                            let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: atom)
                            try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: atom, value: v, attrs: .defaultData)
                        }
                    }
                }
                return vm.tempRoot(at: outIdx)
            }
            let keysArr = try vm.ownPropertyNamesArray(vm.tempRoot(at: mark), onlyEnumerable: true)
            let keysIdx = vm.pushTempRoot(keysArr)
            let klen = vm.getArrayLikeLength(keysArr)
            for i in 0..<klen {
                let kVal = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                if let ks = vm.readString(kVal), !excluded.contains(UTF8Key(ks)) {
                    let atom = vm.internAtom(ks)
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: atom)
                    try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: atom, value: v, attrs: .defaultData)
                }
            }
            let symsArr = try vm.ownPropertySymbolsArray(vm.tempRoot(at: mark))
            let symsIdx = vm.pushTempRoot(symsArr)
            let slen = vm.getArrayLikeLength(symsArr)
            for i in 0..<slen {
                let sym = vm.getIndexedElement(vm.tempRoot(at: symsIdx), index: i)
                let ks = try vm.toPropertyKey(sym)
                if !excluded.contains(UTF8Key(ks)),
                   let attrs = vm.getOwnPropertyAttrs(vm.tempRoot(at: mark), key: ks),
                   attrs.contains(.enumerable) {
                    let atom = vm.internAtom(ks)
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: atom)
                    try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: atom, value: v, attrs: .defaultData)
                }
            }
            return vm.tempRoot(at: outIdx)
        })
        setNativeFastKind(getGlobal("__ch_obj_rest"), CH_NATIVE_FAST_OBJ_REST)
        try setGlobal("__ch_def_field", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let keyIdx = vm.pushTempRoot(args[1])
            let valIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            let ks = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            let obj = vm.tempRoot(at: mark)
            if vm.isProxyValue(obj) {
                let dPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                let dIdx = vm.pushTempRoot(.object(dPtr))
                try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("value"), value: vm.tempRoot(at: valIdx), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("writable"), value: .bool(true), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("enumerable"), value: .bool(true), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("configurable"), value: .bool(true), attrs: .defaultData)
                _ = try vm.proxyDefineProperty(proxy: vm.tempRoot(at: mark), key: ks, desc: vm.tempRoot(at: dIdx), throwOnReject: true)
                return .undefined
            }
            if ks == "prototype", obj.isClosure, let ptr = obj.asPtr, !ptr.isNull {
                let flags = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).flags
                if (flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 {
                    throw VMError.jsException("TypeError: Cannot redefine property: prototype")
                }
            }
            if !vm.hasOwnProperty(obj, key: ks) && !vm.isObjectExtensible(obj) {
                throw VMError.jsException("TypeError: Cannot define property '\(ks)', object is not extensible")
            }
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(ks), value: vm.tempRoot(at: valIdx), attrs: .defaultData)
            return .undefined
        })
        let defNameAtomId = internAtom("name")
        let defProtoAtomId = internAtom("prototype")
        try setGlobal("__ch_def_accessor", try registerNativeFunction { vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let isEnum = args.count < 5 || vm.isTruthy(args[4])
            let isConfig = args.count < 6 || vm.isTruthy(args[5])
            var attrs: PropAttrs = []
            if isEnum { attrs.insert(.enumerable) }
            if isConfig { attrs.insert(.configurable) }
            let mark = vm.pushTempRoot(args[0])
            let keyIdx = vm.pushTempRoot(args[1])
            let getIdx = vm.pushTempRoot(args[2])
            let setIdx = vm.pushTempRoot(args[3])
            defer { vm.popTempRoots(to: mark) }
            let rawKey = vm.tempRoot(at: keyIdx)
            if rawKey.isString, let atomId = vm.internAtomFromAsciiString(rawKey) {
                let targetNow = vm.tempRoot(at: mark)
                if atomId == defProtoAtomId, targetNow.isClosure, let ptr = targetNow.asPtr, !ptr.isNull {
                    let flags = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).flags
                    if (flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 {
                        throw VMError.jsException("TypeError: Cannot redefine property: prototype")
                    }
                }
                let getter = vm.tempRoot(at: getIdx)
                if getter.isClosure, let gPtr = getter.asPtr, !gPtr.isNull {
                    let cl = vm.heap.rawPtr(gPtr).load(as: ChClosureCell.self)
                    if !vm.closureHasCompiledName(cl, prefix: "get ", atomId: atomId) {
                        let nameVal = try vm.allocString("get \(vm.atomName(atomId))")
                        try vm.defineOwnProperty(vm.tempRoot(at: getIdx), atomId: defNameAtomId, value: nameVal, attrs: .builtinMeta)
                    }
                }
                let setter = vm.tempRoot(at: setIdx)
                if setter.isClosure, let sPtr = setter.asPtr, !sPtr.isNull {
                    let cl = vm.heap.rawPtr(sPtr).load(as: ChClosureCell.self)
                    if !vm.closureHasCompiledName(cl, prefix: "set ", atomId: atomId) {
                        let nameVal = try vm.allocString("set \(vm.atomName(atomId))")
                        try vm.defineOwnProperty(vm.tempRoot(at: setIdx), atomId: defNameAtomId, value: nameVal, attrs: .builtinMeta)
                    }
                }
                let gNow = vm.tempRoot(at: getIdx)
                let sNow = vm.tempRoot(at: setIdx)
                let defTarget = vm.tempRoot(at: mark)
                if defTarget.isObject, let tPtr = defTarget.asPtr, !tPtr.isNull {
                    let tHdr = vm.heap.rawPtr(tPtr).load(as: ChCellHeader.self)
                    if UInt32(tHdr.kind) == CH_CELL_OBJECT,
                       (tHdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS)) == 0,
                       !vm.shapes.hasSymPrim(tHdr.extra),
                       !vm.shapes.hasLazyProps(tHdr.extra),
                       vm.shapes.lookupSlot(shapeId: tHdr.extra, atomId: atomId) == nil {
                        try vm.defineNewPlainObjectAccessor(
                            on: defTarget,
                            atomId: atomId,
                            getter: gNow,
                            setter: sNow,
                            attrs: attrs
                        )
                        return vm.tempRoot(at: mark)
                    }
                }
                try vm.defineJSAccessor(
                    on: defTarget,
                    atomId: atomId,
                    getter: gNow.isUndefined ? nil : gNow,
                    setter: sNow.isUndefined ? nil : sNow,
                    mergeExisting: true,
                    attrs: attrs
                )
                return vm.tempRoot(at: mark)
            }
            let keyStr = try vm.toPropertyKey(rawKey)
            let targetNow = vm.tempRoot(at: mark)
            if keyStr == "prototype", targetNow.isClosure, let ptr = targetNow.asPtr, !ptr.isNull {
                let flags = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).flags
                if (flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 {
                    throw VMError.jsException("TypeError: Cannot redefine property: prototype")
                }
            }
            let baseFnName: String = {
                let rk = vm.tempRoot(at: keyIdx)
                if vm.isSymbolValue(rk) {
                    if let desc = vm.symbolDescription(rk) { return "[\(desc)]" }
                    return ""
                }
                return keyStr
            }()
            let getter = vm.tempRoot(at: getIdx)
            if getter.isClosure, let gPtr = getter.asPtr, !gPtr.isNull {
                let cl = vm.heap.rawPtr(gPtr).load(as: ChClosureCell.self)
                let expected = "get \(baseFnName)"
                if cl.pad != 0 || vm.closureIntrinsicName(fnId: Int(cl.header.extra)) != expected {
                    let nameVal = try vm.allocString(expected)
                    try vm.defineOwnProperty(vm.tempRoot(at: getIdx), atomId: defNameAtomId, value: nameVal, attrs: .builtinMeta)
                }
            }
            let setter = vm.tempRoot(at: setIdx)
            if setter.isClosure, let sPtr = setter.asPtr, !sPtr.isNull {
                let cl = vm.heap.rawPtr(sPtr).load(as: ChClosureCell.self)
                let expected = "set \(baseFnName)"
                if cl.pad != 0 || vm.closureIntrinsicName(fnId: Int(cl.header.extra)) != expected {
                    let nameVal = try vm.allocString(expected)
                    try vm.defineOwnProperty(vm.tempRoot(at: setIdx), atomId: defNameAtomId, value: nameVal, attrs: .builtinMeta)
                }
            }
            let gNow = vm.tempRoot(at: getIdx)
            let sNow = vm.tempRoot(at: setIdx)
            var defTarget = vm.tempRoot(at: mark)
            if keyStr.hasPrefix(JSVM.privPrefix) {
                if vm.isProxyValue(defTarget) {
                    let expPtr = try vm.ensureGenericExpando(defTarget)
                    defTarget = .object(expPtr)
                }
                if let existing = try vm.getOwnPropertyDescriptorInfo(defTarget, key: keyStr) {
                    if case .accessor(let curG, let curS, _) = existing {
                        if (!gNow.isUndefined && !curG.isUndefined) || (!sNow.isUndefined && !curS.isUndefined) {
                            throw VMError.jsException("TypeError: Cannot initialize private member twice on the same object")
                        }
                    } else {
                        throw VMError.jsException("TypeError: Cannot initialize private member twice on the same object")
                    }
                }
            }
            try vm.defineJSAccessor(
                on: defTarget,
                name: keyStr,
                getter: gNow.isUndefined ? nil : gNow,
                setter: sNow.isUndefined ? nil : sNow,
                mergeExisting: true,
                attrs: attrs
            )
            return vm.tempRoot(at: mark)
        })
        try setGlobal("__ch_def_method", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let keyIdx = vm.pushTempRoot(args[1])
            let fnIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            let rawKey = vm.tempRoot(at: keyIdx)
            if rawKey.isString, let atomId = vm.internAtomFromAsciiString(rawKey) {
                let targetNow = vm.tempRoot(at: mark)
                if atomId == defProtoAtomId, targetNow.isClosure, let ptr = targetNow.asPtr, !ptr.isNull {
                    let flags = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).flags
                    if (flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 {
                        throw VMError.jsException("TypeError: Cannot redefine property: prototype")
                    }
                }
                let fnNow = vm.tempRoot(at: fnIdx)
                if fnNow.isClosure, let fnPtr = fnNow.asPtr, !fnPtr.isNull {
                    let cl = vm.heap.rawPtr(fnPtr).load(as: ChClosureCell.self)
                    if !vm.closureHasCompiledName(cl, atomId: atomId) {
                        let nameVal = try vm.allocStringFromAtom(atomId)
                        try vm.defineOwnProperty(vm.tempRoot(at: fnIdx), atomId: defNameAtomId, value: nameVal, attrs: .builtinMeta)
                    }
                }
                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: atomId, value: vm.tempRoot(at: fnIdx), attrs: .builtinMethod)
                return vm.tempRoot(at: mark)
            }
            let keyStr = try vm.toPropertyKey(rawKey)
            let targetNow = vm.tempRoot(at: mark)
            if keyStr == "prototype", targetNow.isClosure, let ptr = targetNow.asPtr, !ptr.isNull {
                let flags = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).flags
                if (flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 {
                    throw VMError.jsException("TypeError: Cannot redefine property: prototype")
                }
            }
            let fnNow = vm.tempRoot(at: fnIdx)
            if fnNow.isClosure, let fnPtr = fnNow.asPtr, !fnPtr.isNull {
                let rk = vm.tempRoot(at: keyIdx)
                let fnName: String = vm.isSymbolValue(rk) ? (vm.symbolDescription(rk).map { "[\($0)]" } ?? "") : keyStr
                let cl = vm.heap.rawPtr(fnPtr).load(as: ChClosureCell.self)
                if cl.pad != 0 || vm.closureIntrinsicName(fnId: Int(cl.header.extra)) != fnName {
                    let nameVal = try vm.allocString(fnName)
                    try vm.defineOwnProperty(vm.tempRoot(at: fnIdx), atomId: defNameAtomId, value: nameVal, attrs: .builtinMeta)
                }
            }
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr), value: vm.tempRoot(at: fnIdx), attrs: .builtinMethod)
            return vm.tempRoot(at: mark)
        })
        try setGlobal("__ch_def_computed_prop", try registerNativeFunction { vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let isAnonFn = vm.isTruthy(args[3])
            let mark = vm.pushTempRoot(args[0])
            let keyIdx = vm.pushTempRoot(args[1])
            let valIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            let rawKey = vm.tempRoot(at: keyIdx)
            let keyStr = try vm.toPropertyKey(rawKey)
            let valNow = vm.tempRoot(at: valIdx)
            if isAnonFn && valNow.isClosure {
                let rk = vm.tempRoot(at: keyIdx)
                let fnName: String = vm.isSymbolValue(rk) ? (vm.symbolDescription(rk).map { "[\($0)]" } ?? "") : keyStr
                let nameVal = try vm.allocString(fnName)
                try vm.defineOwnProperty(vm.tempRoot(at: valIdx), atomId: vm.internAtom("name"), value: nameVal, attrs: .builtinMeta)
            }
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr), value: vm.tempRoot(at: valIdx), attrs: .defaultData)
            return vm.tempRoot(at: mark)
        })
        let defPrivFn = try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let writable = args.count < 4 || vm.isTruthy(args[3])
            let target = args[0]
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Cannot define private member on non-object")
            }
            let mark = vm.pushTempRoot(target)
            let keyIdx = vm.pushTempRoot(args[1])
            let valIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            var storeTarget = vm.tempRoot(at: mark)
            let isProxy = vm.isProxyValue(storeTarget)
            if isProxy {
                let expPtr = try vm.ensureGenericExpando(storeTarget)
                storeTarget = .object(expPtr)
            }
            if vm.hasOwnProperty(storeTarget, key: keyStr) {
                throw VMError.jsException("TypeError: Cannot initialize private member twice on the same object")
            }
            let attrs: PropAttrs = writable ? [.writable] : []
            let oldShape: UInt32 = (!isProxy && storeTarget.isObject && storeTarget.asPtr != nil && !storeTarget.asPtr!.isNull)
                ? vm.heap.rawPtr(storeTarget.asPtr!).load(as: ChCellHeader.self).extra : 0
            let atom = vm.internAtom(keyStr)
            try vm.defineOwnProperty(storeTarget, atomId: atom, value: vm.tempRoot(at: valIdx), attrs: attrs)
            if !isProxy {
                let curObj = vm.tempRoot(at: mark)
                let curKey = vm.tempRoot(at: keyIdx)
                if curObj.isObject, curKey.isString, let ptr = curObj.asPtr, !ptr.isNull, !vm.isAnyRealmGlobalObject(ptr) {
                    let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                    if UInt32(hdr.kind) == CH_CELL_OBJECT,
                       hdr.extra != oldShape,
                       (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN | CH_FLAG_OLD_GEN | CH_FLAG_PROTO_HOLDER | CH_FLAG_ARGUMENTS)) == 0,
                       !ShapeTable.isDictionary(oldShape), !ShapeTable.isDictionary(hdr.extra),
                       !vm.shapes.hasLazyProps(oldShape),
                       let slot = vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: atom), slot < hdr.aux {
                        var lo: UInt64 = 0, hi: UInt64 = 0, hi2: UInt64 = 0, hi3: UInt64 = 0, len: UInt32 = 0, cIdx: UInt32 = 0
                        if ch_byval_pack_key(vm.statePtr.pointee.cageBase, curKey.raw, &lo, &hi, &hi2, &hi3, &len, &cIdx, oldShape) != 0 {
                            let ke = (vm.statePtr.pointee.picEpoch << 8) | (CH_PIC_ADD_INLINE & 0xff)
                            var entry = ChByValEntry(
                                keyLo: lo, keyHi: hi, keyHi2: hi2, keyHi3: hi3, shapeId: oldShape, aux: hdr.extra, slot: slot, kindEpoch: ke, keyLen: len, pad: UInt32(attrs.rawValue)
                            )
                            ch_byval_store(vm.ensureByValDefine(), cIdx, &entry)
                        }
                    }
                }
            }
            return vm.tempRoot(at: mark)
        }
        try setGlobal("__ch_def_priv", defPrivFn)
        setNativeFastKind(defPrivFn, CH_NATIVE_FAST_DEF_PRIV)
        let privGetFn = try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let target = args[0]
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Cannot read private member from non-object")
            }
            let mark = vm.pushTempRoot(target)
            let keyIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            let curTarget = vm.tempRoot(at: mark)
            if vm.isProxyValue(curTarget) {
                guard let ptr = curTarget.asPtr, !ptr.isNull,
                      let expVal = vm.arrayExpandos[ptr.raw],
                      let info = try vm.getOwnPropertyDescriptorInfo(expVal, key: keyStr) else {
                    throw VMError.jsException("TypeError: Cannot read private member from an object whose class did not declare it")
                }
                switch info {
                case .data(let v, _):
                    return v
                case .accessor(let getter, _, _):
                    if getter.isUndefined {
                        throw VMError.jsException("TypeError: Private property was defined without a getter")
                    }
                    return try vm.call(getter, thisVal: vm.tempRoot(at: mark), args: [])
                }
            }
            guard let info = try vm.getOwnPropertyDescriptorInfo(curTarget, key: keyStr) else {
                throw VMError.jsException("TypeError: Cannot read private member from an object whose class did not declare it")
            }
            if case .accessor(let getter, _, _) = info, getter.isUndefined {
                throw VMError.jsException("TypeError: Private property was defined without a getter")
            }
            let atom = vm.internAtom(keyStr)
            if case .data(let v, _) = info, curTarget.isObject, let ptr = curTarget.asPtr, !ptr.isNull {
                let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                let curKey = vm.tempRoot(at: keyIdx)
                if UInt32(hdr.kind) == CH_CELL_OBJECT,
                   curKey.isString,
                   (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
                   !ShapeTable.isDictionary(hdr.extra),
                   let slot = vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: atom) {
                    var lo: UInt64 = 0, hi: UInt64 = 0, hi2: UInt64 = 0, hi3: UInt64 = 0, len: UInt32 = 0, cIdx: UInt32 = 0
                    if ch_byval_pack_key(vm.statePtr.pointee.cageBase, curKey.raw, &lo, &hi, &hi2, &hi3, &len, &cIdx, hdr.extra) != 0 {
                        let isInline = slot < hdr.aux
                        let kind = isInline ? CH_PIC_OWN_INLINE : CH_PIC_OWN_OVERFLOW
                        let slotVal = isInline ? slot : (slot - UInt32(hdr.aux))
                        let ke = (vm.statePtr.pointee.picEpoch << 8) | (kind & 0xff)
                        var entry = ChByValEntry(
                            keyLo: lo, keyHi: hi, keyHi2: hi2, keyHi3: hi3, shapeId: hdr.extra, aux: 0, slot: slotVal, kindEpoch: ke, keyLen: len, pad: 0
                        )
                        ch_byval_store(vm.ensureByValGet(), cIdx, &entry)
                    }
                }
                return v
            }
            return try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: atom)
        }
        try setGlobal("__ch_priv_get", privGetFn)
        setNativeFastKind(privGetFn, CH_NATIVE_FAST_PRIV_GET)

        let privSetFn = try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let target = args[0]
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Cannot write private member on non-object")
            }
            let mark = vm.pushTempRoot(target)
            let keyIdx = vm.pushTempRoot(args[1])
            let valIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            let curTarget = vm.tempRoot(at: mark)
            if vm.isProxyValue(curTarget) {
                guard let ptr = curTarget.asPtr, !ptr.isNull,
                      let expVal = vm.arrayExpandos[ptr.raw],
                      let info = try vm.getOwnPropertyDescriptorInfo(expVal, key: keyStr) else {
                    throw VMError.jsException("TypeError: Cannot write private member to an object whose class did not declare it")
                }
                let expIdx = vm.pushTempRoot(expVal)
                switch info {
                case .data(_, let attrs):
                    if !attrs.contains(.writable) {
                        throw VMError.jsException("TypeError: Private method is not writable")
                    }
                    try vm.setProperty(vm.tempRoot(at: expIdx), atomId: vm.internAtom(keyStr), value: vm.tempRoot(at: valIdx))
                case .accessor(_, let setter, _):
                    if setter.isUndefined {
                        throw VMError.jsException("TypeError: Private property was defined without a setter")
                    }
                    _ = try vm.call(setter, thisVal: vm.tempRoot(at: mark), args: [vm.tempRoot(at: valIdx)])
                }
                return vm.tempRoot(at: valIdx)
            }
            guard let info = try vm.getOwnPropertyDescriptorInfo(curTarget, key: keyStr) else {
                throw VMError.jsException("TypeError: Cannot write private member to an object whose class did not declare it")
            }
            var isWritableData = false
            switch info {
            case .data(_, let attrs):
                if !attrs.contains(.writable) {
                    throw VMError.jsException("TypeError: Private method is not writable")
                }
                isWritableData = true
            case .accessor(_, let setter, _):
                if setter.isUndefined {
                    throw VMError.jsException("TypeError: Private property was defined without a setter")
                }
            }
            let atom = vm.internAtom(keyStr)
            try vm.setProperty(vm.tempRoot(at: mark), atomId: atom, value: vm.tempRoot(at: valIdx))
            if isWritableData {
                let updatedTarget = vm.tempRoot(at: mark)
                let curKey = vm.tempRoot(at: keyIdx)
                if updatedTarget.isObject, curKey.isString, let ptr = updatedTarget.asPtr, !ptr.isNull {
                    let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                    if UInt32(hdr.kind) == CH_CELL_OBJECT,
                       (hdr.flags & UInt8(CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS)) == 0,
                       !ShapeTable.isDictionary(hdr.extra) {
                        vm.recordByValSet(oldShape: hdr.extra, newShape: hdr.extra, obj: updatedTarget, key: curKey, atomId: atom)
                    }
                }
            }
            return vm.tempRoot(at: valIdx)
        }
        try setGlobal("__ch_priv_set", privSetFn)
        setNativeFastKind(privSetFn, CH_NATIVE_FAST_PRIV_SET)

        let privInFn = try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .bool(false) }
            let target = args[0]
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Cannot use 'in' operator to search for private field in non-object")
            }
            let mark = vm.pushTempRoot(target)
            let keyIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            let curTarget = vm.tempRoot(at: mark)
            if vm.isProxyValue(curTarget) {
                guard let ptr = curTarget.asPtr, !ptr.isNull, let expVal = vm.arrayExpandos[ptr.raw] else {
                    return .bool(false)
                }
                return .bool(vm.hasOwnProperty(expVal, key: keyStr))
            }
            return .bool(vm.hasOwnProperty(curTarget, key: keyStr))
        }
        try setGlobal("__ch_priv_in", privInFn)
        setNativeFastKind(privInFn, CH_NATIVE_FAST_PRIV_IN)
        try setGlobal("__ch_super_base", try registerNativeFunction { vm, _, args in
            guard let homeObj = args.first else { return .null }
            return try vm.getPrototypeOfThrowing(homeObj)
        })
        try setGlobal("__ch_super_get_base", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let superProto = args[0]
            if superProto.isNull || superProto.isUndefined {
                throw VMError.jsException("TypeError: Cannot read properties of null")
            }
            let mark = vm.pushTempRoot(superProto)
            let recvIdx = vm.pushTempRoot(args[1])
            let keyIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            let atomId = vm.internAtom(keyStr)
            return try vm.lookupPropertyWithReceiver(on: vm.tempRoot(at: mark), receiver: vm.tempRoot(at: recvIdx), atomId: atomId)
        })
        try setGlobal("__ch_super_set_base", try registerNativeFunction { vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let strict = args.count < 5 || vm.isTruthy(args[4])
            let superProto = args[0]
            if superProto.isNull || superProto.isUndefined {
                throw VMError.jsException("TypeError: Cannot set properties of null")
            }
            let mark = vm.pushTempRoot(superProto)
            let recvIdx = vm.pushTempRoot(args[1])
            let keyIdx = vm.pushTempRoot(args[2])
            let valIdx = vm.pushTempRoot(args[3])
            defer { vm.popTempRoots(to: mark) }
            let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            let atomId = vm.internAtom(keyStr)
            let ok = try vm.setPropertyWithReceiver(
                target: vm.tempRoot(at: mark),
                atomId: atomId,
                value: vm.tempRoot(at: valIdx),
                receiver: vm.tempRoot(at: recvIdx)
            )
            if !ok && strict {
                throw VMError.jsException("TypeError: Cannot assign to super property '\(keyStr)'")
            }
            return vm.tempRoot(at: valIdx)
        })
        let getSuperCtorFn = try registerNativeFunction { vm, _, args in
            guard let cls = args.first else { return .null }
            return try vm.getPrototypeOfThrowing(cls)
        }
        setNativeFastKind(getSuperCtorFn, CH_NATIVE_FAST_GET_PROTOTYPE_OF)
        try setGlobal("__ch_get_super_ctor", getSuperCtorFn)
        let bindThisCellFn = try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let thisCell = args[0]
            let inst = args[1]
            let mark = vm.pushTempRoot(thisCell)
            let instIdx = vm.pushTempRoot(inst)
            defer { vm.popTempRoots(to: mark) }
            let cur = vm.readUpvalCellValue(vm.tempRoot(at: mark))
            if !cur.isEmpty {
                throw VMError.jsException("ReferenceError: Super constructor may only be called once")
            }
            try vm.writeUpvalCellValue(vm.tempRoot(at: mark), value: vm.tempRoot(at: instIdx))
            return vm.tempRoot(at: instIdx)
        }
        setNativeFastKind(bindThisCellFn, CH_NATIVE_FAST_BIND_THIS_CELL)
        try setGlobal("__ch_bind_this_cell", bindThisCellFn)
        let peekThisCellFn = try registerNativeFunction { vm, _, args in
            guard let thisCell = args.first else { return .empty }
            return vm.readUpvalCellValue(thisCell)
        }
        setNativeFastKind(peekThisCellFn, CH_NATIVE_FAST_PEEK_THIS_CELL)
        try setGlobal("__ch_peek_this_cell", peekThisCellFn)
        try setGlobal("__ch_super_get", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let recvIdx = vm.pushTempRoot(args[1])
            let keyIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            let superProto = try vm.getPrototypeOfThrowing(vm.tempRoot(at: mark))
            if superProto.isNull || superProto.isUndefined {
                throw VMError.jsException("TypeError: Cannot read properties of null")
            }
            let spIdx = vm.pushTempRoot(superProto)
            let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            let atomId = vm.internAtom(keyStr)
            let curSuperProto = vm.tempRoot(at: spIdx)
            if vm.tempRoot(at: keyIdx).isString {
                // Lets the C path (CH_NATIVE_FAST_SUPER_GET) read an own data property next time.
                vm.recordByValGet(obj: curSuperProto, key: vm.tempRoot(at: keyIdx), atomId: atomId)
            }
            return try vm.lookupPropertyWithReceiver(on: curSuperProto, receiver: vm.tempRoot(at: recvIdx), atomId: atomId)
        })
        setNativeFastKind(getGlobal("__ch_super_get"), CH_NATIVE_FAST_SUPER_GET)
        try setGlobal("__ch_super_set", try registerNativeFunction { vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let strict = args.count < 5 || vm.isTruthy(args[4])
            let mark = vm.pushTempRoot(args[0])
            let recvIdx = vm.pushTempRoot(args[1])
            let keyIdx = vm.pushTempRoot(args[2])
            let valIdx = vm.pushTempRoot(args[3])
            defer { vm.popTempRoots(to: mark) }
            let superProto = try vm.getPrototypeOfThrowing(vm.tempRoot(at: mark))
            if superProto.isNull || superProto.isUndefined {
                throw VMError.jsException("TypeError: Cannot set properties of null")
            }
            let spIdx = vm.pushTempRoot(superProto)
            let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
            let atomId = vm.internAtom(keyStr)
            let ok = try vm.setPropertyWithReceiver(
                target: vm.tempRoot(at: spIdx),
                atomId: atomId,
                value: vm.tempRoot(at: valIdx),
                receiver: vm.tempRoot(at: recvIdx)
            )
            if !ok && strict {
                throw VMError.jsException("TypeError: Cannot assign to super property '\(keyStr)'")
            }
            return vm.tempRoot(at: valIdx)
        })
        try setGlobal("__ch_construct", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: Value is not a constructor")
            }
            let mark = vm.pushTempRoot(args[0])
            let arrIdx = vm.pushTempRoot(args[1])
            let ntIdx = args.count >= 3 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let arr = vm.tempRoot(at: arrIdx)
            let len = vm.getArrayLikeLength(arr)
            var callArgs: [JSValue] = []
            callArgs.reserveCapacity(len)
            for i in 0..<len {
                callArgs.append(vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i))
            }
            let nt: JSValue? = ntIdx >= 0 ? vm.tempRoot(at: ntIdx) : nil
            return try callArgs.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.tempRoot(at: mark), args: buf, newTarget: nt)
            }
        })
        // The same steps as Reflect.construct for closure targets and array argument lists.
        setNativeFastKind(getGlobal("__ch_construct"), CH_NATIVE_FAST_REFLECT_CONSTRUCT)
        // `super(args)` with no spread: __ch_construct_args(target, newTarget, ...args), the steps
        // of __ch_construct with the arguments passed directly instead of in an array.
        try setGlobal("__ch_construct_args", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: Value is not a constructor")
            }
            let mark = vm.pushTempRoot(args[0])
            let ntIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            return try vm.constructValue(vm.tempRoot(at: mark), args: UnsafeBufferPointer(rebasing: args[2...]), newTarget: vm.tempRoot(at: ntIdx))
        })
        setNativeFastKind(getGlobal("__ch_construct_args"), CH_NATIVE_FAST_CONSTRUCT_ARGS)
        // Default derived class constructor (`class Sub extends Base {}`): forwards the current
        // frame's incoming arguments directly to Construct(target, argumentsList, newTarget) without
        // allocating an `arguments` object or invoking @@iterator.
        try setGlobal("__ch_construct_forward", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let mark = vm.tempRoots.count
            let targetIdx = vm.pushTempRoot(args[0])
            let ntIdx = vm.pushTempRoot(args[1])
            var argCount = 0
            if let curFp = vm.statePtr.pointee.fp, let argPtr = curFp.pointee.argPtr {
                argCount = Int(curFp.pointee.argc)
                for i in 0..<argCount {
                    _ = vm.pushTempRoot(JSValue(raw: argPtr[i]))
                }
            }
            defer { vm.popTempRoots(to: mark) }
            var fwdArgs: [JSValue] = []
            fwdArgs.reserveCapacity(argCount)
            for i in 0..<argCount {
                fwdArgs.append(vm.tempRoot(at: ntIdx + 1 + i))
            }
            return try fwdArgs.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.tempRoot(at: targetIdx), args: buf, newTarget: vm.tempRoot(at: ntIdx))
            }
        })
        setNativeFastKind(getGlobal("__ch_construct_forward"), CH_NATIVE_FAST_CONSTRUCT_FORWARD)

        // 13. Symbol, BigInt (lazy), Promise & Microtasks (JSIPrimitives.swift)
        try installSymbolBuiltin()
        let bigIntGroup = try defineLazyGroup(
            on: .object(globalObject),
            keys: [
                ("BigInt", .builtinMethod),
                ("__ch_bigint", .defaultData),
                ("__ch_pow", .defaultData),
            ],
            keyPrefix: "chamois.lazy.bigint"
        ) { vm, _ in
            try vm.installBigIntBuiltin()
        }
        try defineLazyGroup(
            on: .object(bigintProto),
            keys: [
                ("constructor", .builtinMethod),
                (JSVM.symToStringTag, .builtinMeta),
                ("valueOf", .builtinMethod),
                ("toString", .builtinMethod),
                ("toLocaleString", .builtinMethod),
            ],
            keyPrefix: "chamois.lazy.bigint",
            existingGroup: bigIntGroup
        ) { vm, _ in
            try vm.installBigIntBuiltin()
        }
        try installPromiseBuiltin()
        try installAsyncIterationRuntime()
        try installIteratorHelpersBuiltins()

        // 14. RegExp (spec-compliant RegExp + Symbol.match/matchAll/replace/search/split)
        try installRegExpBuiltin()

        // 15. JSON (native C11 JSON.parse & JSON.stringify)
        try installJSONBuiltin()

        // 16. Extended ES6-ES2025 built-in methods (Object, Reflect [lazy], Array, String, Number, Date)
        try installExtraBuiltins()

        // 17. ES2025 Explicit Resource Management, with-env, dynamic import, URI, WeakRef & FinalizationRegistry
        try installES2025AndRuntimeBuiltins()
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [("Intl", [.writable, .configurable])],
            keyPrefix: "chamois.lazy.intl"
        ) { vm, _ in
            try vm.installIntlBuiltins()
        }

        // 18. Register constructor -> intrinsic prototype mapping for cross-realm GetPrototypeFromConstructor
        registerActiveRealmCtorProtoKinds()

        // 19. eval and the Function constructors (DynamicCode.swift). Last: they replace the
        // Function constructor and the direct-eval helpers that were defined above.
        try installDynamicCodeBuiltins()
    }

    // MARK: - Comparison & Introspection Helpers

    func strictEqual(_ a: JSValue, _ b: JSValue) -> Bool {
        if a.isString && b.isString { return stringsEqual(a, b) }
        if a.isCell && b.isCell && isBigIntValue(a) && isBigIntValue(b) { return bigIntEquals(a, b) }
        if let na = a.asNumber, let nb = b.asNumber { return na == nb }
        return a == b
    }

    func sameValueZero(_ a: JSValue, _ b: JSValue) -> Bool {
        if let na = a.asNumber, let nb = b.asNumber {
            if na.isNaN && nb.isNaN { return true }
            return na == nb
        }
        return strictEqual(a, b)
    }

    func sameValue(_ a: JSValue, _ b: JSValue) -> Bool {
        if let na = a.asNumber, let nb = b.asNumber {
            if na.isNaN && nb.isNaN { return true }
            if na == 0.0 && nb == 0.0 { return na.sign == nb.sign }
            return na == nb
        }
        return strictEqual(a, b)
    }

    func hasOwnProperty(_ obj: JSValue, key: String) -> Bool {
        getOwnPropertyAttrs(obj, key: key) != nil
    }

    /// Whether the prototype chain of a plain array may have a property named by the array index
    /// `idx` (a setter or a read-only property there changes `a[idx] = v` for a hole or a new
    /// element). The usual chain has no such names (`numberKeysAbsent`), so that case needs no string
    /// key. A chain that is not Array.prototype and Object.prototype counts as having one.
    func arrayProtoChainHasIndex(_ idx: Int) -> Bool {
        if numberKeysAbsent(on: arrayProto) { return false }
        if arrayProto.isNull || objectProto.isNull { return true }
        guard heap.rawPtr(arrayProto).load(as: ChObjectCell.self).proto == objectProto.raw,
              heap.rawPtr(objectProto).load(as: ChObjectCell.self).proto == 0 else { return true }
        let key = String(idx)
        return hasOwnProperty(.object(arrayProto), key: key) || hasOwnProperty(.object(objectProto), key: key)
    }

    /// Whether no finite number key names a property of `proto`, which is Array.prototype or
    /// String.prototype, or of its prototype Object.prototype. Keeps the shapes that it checked in
    /// ChVmState.safe...ProtoShape, where C code compares them.
    // @ref LLP 0003#element-reads-without-a-property -- the kept shapes have no epoch, so no dictionary shapes
    func numberKeysAbsent(on proto: HeapPtr32) -> Bool {
        guard !proto.isNull, !objectProto.isNull else { return false }
        let p = heap.rawPtr(proto).load(as: ChObjectCell.self)
        let op = heap.rawPtr(objectProto).load(as: ChObjectCell.self)
        guard UInt32(p.header.kind) == CH_CELL_OBJECT, p.proto == objectProto.raw, op.proto == 0 else { return false }
        let isString = proto == stringProto
        let safeShape = isString ? statePtr.pointee.safeStringProtoShape : statePtr.pointee.safeArrayProtoShape
        if p.header.extra == safeShape && op.header.extra == statePtr.pointee.safeObjectProtoShape { return true }
        guard !shapes.shapeHasNumberLikeKey(p.header.extra, atoms: atomTable),
              !shapes.shapeHasNumberLikeKey(op.header.extra, atoms: atomTable) else { return false }
        if !ShapeTable.isDictionary(p.header.extra) && !ShapeTable.isDictionary(op.header.extra) {
            if isString {
                statePtr.pointee.safeStringProtoShape = p.header.extra
            } else {
                statePtr.pointee.safeArrayProtoShape = p.header.extra
            }
            statePtr.pointee.safeObjectProtoShape = op.header.extra
        }
        return true
    }

    @inline(__always)
    func wrapProtoPtr(_ p: UInt32) -> JSValue {
        guard p != 0 else { return .null }
        let ptr = HeapPtr32(unchecked: p)
        let kind = UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
        return kind == CH_CELL_CLOSURE ? .closure(ptr) : .object(ptr)
    }

    @_spi(ChamoisInternal)
    public func getPrototypeOfThrowing(_ val: JSValue) throws -> JSValue {
        if val.isCell {
            if isSymbolValue(val) { return .object(symbolProto) }
            if isBigIntValue(val) { return .object(bigintProto) }
            return .null
        }
        if val.isString { return .object(stringProto) }
        if val.isNumber { return .object(numberProto) }
        if val.isBool { return .object(booleanProto) }
        if val.isClosure, let ptr = val.asPtr, !ptr.isNull {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if cl.pad != 0 {
                let p = heap.rawPtr(HeapPtr32(unchecked: cl.pad)).load(as: ChObjectCell.self).proto
                return wrapProtoPtr(p)
            }
            return .object(closureDefaultProto(fnId: Int(cl.header.extra)))
        }
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return .null }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            return wrapProtoPtr(raw.load(as: ChObjectCell.self).proto)
        case CH_CELL_ARRAY:
            return wrapProtoPtr(raw.load(as: ChArrayCell.self).proto)
        case CH_CELL_NATIVE_FN:
            return nativeFnPrototype(raw.load(as: ChNativeFnCell.self))
        case CH_CELL_HOST_OBJECT:
            return wrapProtoPtr(raw.load(as: ChHostObjectCell.self).proto)
        case CH_CELL_JSI_HOST_OBJ:
            return wrapProtoPtr(raw.load(as: ChJsiHostObjectCell.self).proto)
        case CH_CELL_ARRAY_BUFFER:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let expPtr = expVal.asPtr {
                return wrapProtoPtr(heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto)
            }
            return .object((hdr.aux & UInt16(CH_AB_AUX_SHARED)) != 0 ? sharedArrayBufferProto : arrayBufferProto)
        case CH_CELL_TYPED_ARRAY:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let expPtr = expVal.asPtr {
                return wrapProtoPtr(heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto)
            }
            return .object(typedArraySubProto(for: hdr.aux))
        case CH_CELL_DATA_VIEW:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let expPtr = expVal.asPtr {
                return wrapProtoPtr(heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto)
            }
            return .object(dataViewProto)
        case CH_CELL_PROXY:
            return try proxyGetPrototypeOf(proxy: val)
        default:
            return .null
        }
    }

    func getPrototypeOfValue(_ val: JSValue) -> JSValue {
        (try? getPrototypeOfThrowing(val)) ?? .null
    }

    @inline(__always)
    static func isCanonicalArrayIndex(_ s: String) -> Bool {
        return parseCanonicalArrayIndex(s) != nil
    }

    private static func parseCanonicalArrayIndex(_ s: String) -> UInt32? {
        let utf8 = s.utf8
        guard !utf8.isEmpty && utf8.count <= 10 else { return nil }
        let first = utf8[utf8.startIndex]
        if first == UInt8(ascii: "0") { return utf8.count == 1 ? 0 : nil }
        if first < UInt8(ascii: "1") || first > UInt8(ascii: "9") { return nil }
        var val: UInt64 = 0
        for b in utf8 {
            if b < UInt8(ascii: "0") || b > UInt8(ascii: "9") { return nil }
            val = val * 10 + UInt64(b - UInt8(ascii: "0"))
        }
        return val < UInt64(UInt32.max) ? UInt32(val) : nil
    }

    private func pushOrderedShapeKeys(
        shapeId: UInt32,
        onlyEnumerable: Bool,
        into arrRootIdx: Int,
        skipCompilerHelpers: Bool = false,
        extraAtoms: [UInt32] = []
    ) throws {
        var allPlainNonIndex = true
        shapes.forEachEntry(of: shapeId, enumerableOnly: onlyEnumerable) { atomId, _, _ in
            if !atomTable.isPlainNonIndexStringAtom(atomId) {
                if !atomTable.isSpecialPrefixAtom(atomId) {
                    allPlainNonIndex = false
                }
            }
        }
        if allPlainNonIndex && !extraAtoms.isEmpty {
            for atomId in extraAtoms {
                if !atomTable.isPlainNonIndexStringAtom(atomId) && !atomTable.isSpecialPrefixAtom(atomId) {
                    allPlainNonIndex = false
                    break
                }
            }
        }
        if allPlainNonIndex {
            try shapes.forEachEntry(of: shapeId, enumerableOnly: onlyEnumerable) { atomId, _, _ in
                guard atomTable.isPlainNonIndexStringAtom(atomId) else { return }
                if skipCompilerHelpers && atomTable.isCompilerHelperAtom(atomId) { return }
                let s = try allocStringFromAtom(atomId)
                try arrayPush(arrayVal: tempRoot(at: arrRootIdx), element: s)
            }
            for atomId in extraAtoms {
                guard atomTable.isPlainNonIndexStringAtom(atomId) else { continue }
                if skipCompilerHelpers && atomTable.isCompilerHelperAtom(atomId) { continue }
                let s = try allocStringFromAtom(atomId)
                try arrayPush(arrayVal: tempRoot(at: arrRootIdx), element: s)
            }
            return
        }
        var indices: [(UInt32, UInt32)] = []
        var others: [UInt32] = []
        others.reserveCapacity(shapes.liveCount(of: shapeId) + extraAtoms.count)
        shapes.forEachEntry(of: shapeId, enumerableOnly: onlyEnumerable) { atomId, _, _ in
            if atomTable.isSpecialPrefixAtom(atomId) { return }
            if skipCompilerHelpers && atomTable.isCompilerHelperAtom(atomId) { return }
            if let idx = atomTable.parseCanonicalArrayIndex(atomId) {
                indices.append((idx, atomId))
            } else {
                others.append(atomId)
            }
        }
        for atomId in extraAtoms {
            if atomTable.isSpecialPrefixAtom(atomId) { continue }
            if skipCompilerHelpers && atomTable.isCompilerHelperAtom(atomId) { continue }
            if let idx = atomTable.parseCanonicalArrayIndex(atomId) {
                indices.append((idx, atomId))
            } else {
                others.append(atomId)
            }
        }
        if indices.count > 1 {
            indices.sort { $0.0 < $1.0 }
        }
        for (_, atomId) in indices {
            let s = try allocStringFromAtom(atomId)
            try arrayPush(arrayVal: tempRoot(at: arrRootIdx), element: s)
        }
        for atomId in others {
            let s = try allocStringFromAtom(atomId)
            try arrayPush(arrayVal: tempRoot(at: arrRootIdx), element: s)
        }
    }

    func ownPropertyNamesArray(_ obj: JSValue, onlyEnumerable: Bool) throws -> JSValue {
        if obj.isString, let ptr = obj.asPtr, !ptr.isNull {
            let len = Int(ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw))
            let arr = try allocArray(capacity: len + (onlyEnumerable ? 0 : 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: mark) }
            for i in 0..<len {
                let s = try allocString(String(i))
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            if !onlyEnumerable {
                let s = try allocString("length")
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            return tempRoot(at: mark)
        }
        if obj.isClosure, let ptr = obj.asPtr, !ptr.isNull {
            // The array allocation can run a GC that moves the closure and its property object.
            // Thus the closure is a root, and its cell is read after the allocation.
            let objIdx = pushTempRoot(obj)
            defer { popTempRoots(to: objIdx) }
            let arr = try allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            let cl = heap.rawPtr(tempRoot(at: objIdx).asPtr ?? ptr).load(as: ChClosureCell.self)
            let pad = cl.pad
            let hasProtoProp = closureHasPrototypeProperty(cl)
            if pad != 0 {
                let pShape = heap.rawPtr(HeapPtr32(unchecked: pad)).load(as: ChCellHeader.self).extra
                try pushOrderedShapeKeys(shapeId: pShape, onlyEnumerable: onlyEnumerable, into: mark)
            }
            if !onlyEnumerable {
                if pad == 0 {
                    for n in ["length", "name"] {
                        let s = try allocString(n)
                        try arrayPush(arrayVal: tempRoot(at: mark), element: s)
                    }
                    if hasProtoProp {
                        let s = try allocString("prototype")
                        try arrayPush(arrayVal: tempRoot(at: mark), element: s)
                    }
                }
            }
            return tempRoot(at: mark)
        }
        guard obj.isObject, let ptr = obj.asPtr, !ptr.isNull else {
            return try allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            let shapeId = hdr.extra
            let pending = shapes.hasLazyProps(shapeId)
                ? pendingLazyAtoms(objPtr: ptr, shapeId: shapeId, onlyEnumerable: onlyEnumerable)
                : []
            let cap = min(max(shapes.liveCount(of: shapeId) + pending.count, 4), 4096)
            // Read before the allocation: a GC can move the object, and `ptr` is not a root.
            let isGlobal = isAnyRealmGlobalObject(ptr)
            let arr = try allocArray(capacity: cap, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: mark) }
            try pushOrderedShapeKeys(
                shapeId: shapeId,
                onlyEnumerable: onlyEnumerable,
                into: mark,
                skipCompilerHelpers: isGlobal,
                extraAtoms: pending
            )
            return tempRoot(at: mark)
        case CH_CELL_ARRAY:
            let len = Int(hdr.extra)
            var indices: [UInt32] = []
            var expandoIndexSet: Set<UInt32> = []
            var expandoOthers: [String] = []
            if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0,
               let expVal = readArrayExpando(ptr),
               let expPtr = expVal.asPtr, !expPtr.isNull {
                let expShape = heap.rawPtr(expPtr).load(as: ChCellHeader.self).extra
                let allExp = shapes.orderedEntries(of: expShape, enumerableOnly: false)
                for (atomId, _) in allExp {
                    let name = atomName(atomId)
                    if name == "length" || name.hasPrefix(JSVM.symPrefix) || name.hasPrefix(JSVM.privPrefix) || name.hasPrefix(JSVM.internalPrefix) { continue }
                    let isEnum = shapes.attrs(of: expShape, atomId: atomId).contains(.enumerable)
                    if let idx = Self.parseCanonicalArrayIndex(name) {
                        expandoIndexSet.insert(idx)
                        if !onlyEnumerable || isEnum {
                            indices.append(idx)
                        }
                    } else if !onlyEnumerable || isEnum {
                        expandoOthers.append(name)
                    }
                }
            }
            let arrCell = raw.load(as: ChArrayCell.self)
            if arrCell.storage != 0 {
                let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell.storage))
                if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                    let dLen = min(len, Int(stRaw.load(as: ChDoubleArrayCell.self).len))
                    indices.reserveCapacity(indices.count + dLen)
                    for i in 0..<dLen {
                        let u = UInt32(i)
                        if expandoIndexSet.isEmpty || !expandoIndexSet.contains(u) {
                            indices.append(u)
                        }
                    }
                } else {
                    let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                    let sLen = min(len, Int(sa.len))
                    let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for i in 0..<sLen {
                        if slots[i] != CH_SV_EMPTY {
                            let u = UInt32(i)
                            if expandoIndexSet.isEmpty || !expandoIndexSet.contains(u) {
                                indices.append(u)
                            }
                        }
                    }
                }
            }
            if !expandoIndexSet.isEmpty && indices.count > 1 {
                indices.sort()
            }
            let arr = try allocArray(capacity: indices.count + expandoOthers.count + (onlyEnumerable ? 0 : 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: mark) }
            for idx in indices {
                let s = try allocString(String(idx))
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            if !onlyEnumerable {
                let s = try allocString("length")
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            for name in expandoOthers {
                let s = try allocString(name)
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            return tempRoot(at: mark)
        case CH_CELL_TYPED_ARRAY:
            let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
            let objIdx = pushTempRoot(obj)
            let arr = try allocArray(capacity: liveLen, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: objIdx) }
            for i in 0..<liveLen {
                let s = try allocString(String(i))
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            if !arrayExpandos.isEmpty, let curPtr = tempRoot(at: objIdx).asPtr,
               let expVal = arrayExpandos[curPtr.raw], let expPtr = expVal.asPtr, !expPtr.isNull {
                let expShape = heap.rawPtr(expPtr).load(as: ChCellHeader.self).extra
                try pushOrderedShapeKeys(shapeId: expShape, onlyEnumerable: onlyEnumerable, into: mark)
            }
            return tempRoot(at: mark)
        case CH_CELL_NATIVE_FN:
            let objIdx = pushTempRoot(obj)
            let arr = try allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = pushTempRoot(arr)
            defer { popTempRoots(to: objIdx) }
            let nf = heap.rawPtr(tempRoot(at: objIdx).asPtr!).load(as: ChNativeFnCell.self)
            if nf.hostId != 0 {
                let pShape = heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).load(as: ChCellHeader.self).extra
                try pushOrderedShapeKeys(shapeId: pShape, onlyEnumerable: onlyEnumerable, into: arrIdx)
            } else if !onlyEnumerable {
                for n in ["length", "name"] {
                    let s = try allocString(n)
                    try arrayPush(arrayVal: tempRoot(at: arrIdx), element: s)
                }
            }
            let nfNow = heap.rawPtr(tempRoot(at: objIdx).asPtr!).load(as: ChNativeFnCell.self)
            if !onlyEnumerable && nfNow.proto != 0 {
                let s = try allocString("prototype")
                try arrayPush(arrayVal: tempRoot(at: arrIdx), element: s)
            }
            return tempRoot(at: arrIdx)
        case CH_CELL_JSI_HOST_OBJ:
            let allKeys = try jsiHostObjectKeysArray(obj)
            let akIdx = pushTempRoot(allKeys)
            let out = try allocArray(capacity: getArrayLikeLength(allKeys), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = pushTempRoot(out)
            defer { popTempRoots(to: akIdx) }
            let len = getArrayLikeLength(tempRoot(at: akIdx))
            var seen = Set<UTF8Key>()
            seen.reserveCapacity(len)
            for i in 0..<len {
                let k = getIndexedElement(tempRoot(at: akIdx), index: i)
                if k.isString, let s = readString(k) {
                    if seen.insert(UTF8Key(s)).inserted {
                        try arrayPush(arrayVal: tempRoot(at: outIdx), element: k)
                    }
                }
            }
            return tempRoot(at: outIdx)
        case CH_CELL_PROXY:
            let objIdx = pushTempRoot(obj)
            let allKeys = try proxyOwnKeys(proxy: tempRoot(at: objIdx))
            let akIdx = pushTempRoot(allKeys)
            let out = try allocArray(capacity: getArrayLikeLength(allKeys), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = pushTempRoot(out)
            defer { popTempRoots(to: objIdx) }
            let len = getArrayLikeLength(tempRoot(at: akIdx))
            for i in 0..<len {
                let k = getIndexedElement(tempRoot(at: akIdx), index: i)
                if k.isString && !isSymbolValue(k), let ks = readString(k) {
                    let kIdx = pushTempRoot(k)
                    if onlyEnumerable {
                        if let desc = try proxyGetOwnPropertyDescriptor(proxy: tempRoot(at: objIdx), key: ks) {
                            let isEnum: Bool
                            switch desc {
                            case .data(_, let a), .accessor(_, _, let a): isEnum = a.contains(.enumerable)
                            }
                            if isEnum {
                                try arrayPush(arrayVal: tempRoot(at: outIdx), element: tempRoot(at: kIdx))
                            }
                        }
                    } else {
                        try arrayPush(arrayVal: tempRoot(at: outIdx), element: tempRoot(at: kIdx))
                    }
                    popTempRoots(to: kIdx)
                }
            }
            return tempRoot(at: outIdx)
        default:
            return try allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        }
    }

    func ownPropertySymbolsArray(_ obj: JSValue) throws -> JSValue {
        let objIdx = pushTempRoot(obj)
        let arr = try allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let arrIdx = pushTempRoot(arr)
        defer { popTempRoots(to: objIdx) }
        let curObj = tempRoot(at: objIdx)
        func pushSymbolsFromObject(_ oPtr: HeapPtr32) throws {
            let oHdr = heap.rawPtr(oPtr).load(as: ChCellHeader.self)
            let entries = shapes.orderedEntries(of: oHdr.extra, enumerableOnly: false)
            let pending = shapes.hasLazyProps(oHdr.extra)
                ? pendingLazyAtoms(objPtr: oPtr, shapeId: oHdr.extra, onlyEnumerable: false)
                : []
            for (atomId, _) in entries {
                let name = atomName(atomId)
                if name.hasPrefix(JSVM.symPrefix), let symVal = lookupSymbolByAtomId(atomId) {
                    try arrayPush(arrayVal: tempRoot(at: arrIdx), element: symVal)
                }
            }
            for atomId in pending {
                let name = atomName(atomId)
                if name.hasPrefix(JSVM.symPrefix), let symVal = lookupSymbolByAtomId(atomId) {
                    try arrayPush(arrayVal: tempRoot(at: arrIdx), element: symVal)
                }
            }
        }
        if curObj.isClosure, let ptr = curObj.asPtr, !ptr.isNull {
            let pad = heap.rawPtr(ptr).load(as: ChClosureCell.self).pad
            if pad != 0 {
                try pushSymbolsFromObject(HeapPtr32(unchecked: pad))
            }
            return tempRoot(at: arrIdx)
        }
        guard curObj.isObject, let ptr = curObj.asPtr, !ptr.isNull else { return tempRoot(at: arrIdx) }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        let kind = UInt32(hdr.kind)
        if kind == CH_CELL_OBJECT {
            try pushSymbolsFromObject(ptr)
        } else if kind == CH_CELL_NATIVE_FN {
            let hostId = heap.rawPtr(ptr).load(as: ChNativeFnCell.self).hostId
            if hostId != 0 {
                try pushSymbolsFromObject(HeapPtr32(unchecked: hostId))
            }
        } else if kind == CH_CELL_ARRAY || kind == CH_CELL_TYPED_ARRAY || kind == CH_CELL_ARRAY_BUFFER || kind == CH_CELL_DATA_VIEW {
            let expVal: JSValue? = (kind == CH_CELL_ARRAY) ? readArrayExpando(ptr) : (arrayExpandos.isEmpty ? nil : arrayExpandos[ptr.raw])
            if let expVal, let expPtr = expVal.asPtr, !expPtr.isNull {
                try pushSymbolsFromObject(expPtr)
            }
        } else if kind == CH_CELL_JSI_HOST_OBJ {
            let allKeys = try jsiHostObjectKeysArray(tempRoot(at: objIdx))
            let akIdx = pushTempRoot(allKeys)
            let len = getArrayLikeLength(allKeys)
            for i in 0..<len {
                let k = getIndexedElement(tempRoot(at: akIdx), index: i)
                if isSymbolValue(k) {
                    try arrayPush(arrayVal: tempRoot(at: arrIdx), element: k)
                }
            }
        } else if UInt32(hdr.kind) == CH_CELL_PROXY {
            let allKeys = try proxyOwnKeys(proxy: tempRoot(at: objIdx))
            let akIdx = pushTempRoot(allKeys)
            let len = getArrayLikeLength(allKeys)
            for i in 0..<len {
                let k = getIndexedElement(tempRoot(at: akIdx), index: i)
                if isSymbolValue(k) {
                    try arrayPush(arrayVal: tempRoot(at: arrIdx), element: k)
                }
            }
        }
        return tempRoot(at: arrIdx)
    }

    // MARK: - ES2018 Async Iteration & AsyncGenerator Runtime

    private func installAsyncIterationRuntime() throws {
        let promiseCtor = getGlobal("Promise")
        let promiseCtorRoot = pinOldIntrinsicRoot(promiseCtor)
        let promiseResolveRoot = pinOldIntrinsicRoot(getProperty(promiseCtor, atomId: internAtom("resolve")))
        let promiseRejectRoot = pinOldIntrinsicRoot(getProperty(promiseCtor, atomId: internAtom("reject")))
        let promiseWithResolversRoot = pinOldIntrinsicRoot(getProperty(promiseCtor, atomId: internAtom("withResolvers")))
        let promiseThenRoot = pinOldIntrinsicRoot(getProperty(.object(promiseProto), atomId: internAtom("then")))
        let performPromiseThenRoot = pinOldIntrinsicRoot(getGlobal("__ch_perform_promise_then"))

        let asyncIterProtoVal = JSValue.object(asyncIteratorProto)
        try defineBuiltin(asyncIterProtoVal, name: "\(JSVM.symPrefix)asyncIterator", value: try registerNativeFunction({ _, thisVal, _ in
            thisVal
        }, name: "[Symbol.asyncIterator]", length: 0), attrs: .builtinMethod)

        let asyncDisposeUnwrapRoot = pinOldIntrinsicRoot(try registerNativeFunction({ _, _, _ in
            .undefined
        }, name: "", length: 1))
        try defineBuiltin(asyncIterProtoVal, name: "\(JSVM.symPrefix)asyncDispose", value: try registerNativeFunction({ vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            do {
                let retVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("return"))
                if retVal.isUndefined || retVal.isNull {
                    return try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [.undefined])
                }
                guard vm.isCallable(retVal) else {
                    throw VMError.jsException("TypeError: Property 'return' is not a function")
                }
                let result = try vm.call(retVal, thisVal: vm.tempRoot(at: mark), args: [])
                let resIdx = vm.pushTempRoot(result)
                let wrapped = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: resIdx)])
                let wrapIdx = vm.pushTempRoot(wrapped)
                return try vm.call(vm.getOldIntrinsicRoot(promiseThenRoot), thisVal: vm.tempRoot(at: wrapIdx), args: [vm.getOldIntrinsicRoot(asyncDisposeUnwrapRoot)])
            } catch {
                let errVal: JSValue
                if vm.hasPendingJSException {
                    vm.hasPendingJSException = false
                    errVal = JSValue(raw: vm.statePtr.pointee.exception)
                } else if case VMError.jsException(let msg) = error, let eObj = try? vm.makeErrorFromExceptionMessage(msg) {
                    errVal = eObj
                } else {
                    errVal = (try? vm.allocString(String(describing: error))) ?? .undefined
                }
                let errIdx = vm.pushTempRoot(errVal)
                return try vm.call(vm.getOldIntrinsicRoot(promiseRejectRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: errIdx)])
            }
        }, name: "[Symbol.asyncDispose]", length: 0), attrs: .builtinMethod)

        let asyncFnProtoVal = JSValue.object(asyncFunctionProto)
        try defineBuiltin(asyncFnProtoVal, name: JSVM.symToStringTag, value: try allocString("AsyncFunction", oldGen: true), attrs: .builtinMeta)

        let asyncGenProtoVal = JSValue.object(asyncGeneratorProto)
        let asyncGenFnProtoVal = JSValue.object(asyncGeneratorFunctionProto)
        try defineBuiltin(asyncGenFnProtoVal, name: "prototype", value: asyncGenProtoVal, attrs: .builtinMeta)
        try defineBuiltin(asyncGenFnProtoVal, name: JSVM.symToStringTag, value: try allocString("AsyncGeneratorFunction", oldGen: true), attrs: .builtinMeta)
        try defineBuiltin(asyncGenProtoVal, name: "constructor", value: asyncGenFnProtoVal, attrs: .builtinMeta)
        try defineBuiltin(asyncGenProtoVal, name: JSVM.symToStringTag, value: try allocString("AsyncGenerator", oldGen: true), attrs: .builtinMeta)

        // Pre-interned atoms for async generator state, O(1) FIFO queue, and AsyncFromSyncIterator
        let genStepAtom = internAtom("\(JSVM.internalPrefix)gen_step")
        let genStateAtom = internAtom("\(JSVM.internalPrefix)gen_state")
        let genQueueAtom = internAtom("\(JSVM.internalPrefix)gen_queue")
        let genHeadAtom = internAtom("\(JSVM.internalPrefix)gen_head")
        let genHeadPromiseAtom = internAtom("\(JSVM.internalPrefix)gen_head_p")
        let genResumeAtom = internAtom("\(JSVM.internalPrefix)gen_resume")
        let reqCmdAtom = internAtom("c")
        let reqArgAtom = internAtom("a")
        let reqResAtom = internAtom("r")
        let reqRejAtom = internAtom("j")
        let reqPromAtom = internAtom("p")
        let awaitMarkerAtom = internAtom("__ch_await")
        let afsiIterAtom = internAtom("\(JSVM.internalPrefix)afsi_iter")
        let afsiNextAtom = internAtom("\(JSVM.internalPrefix)afsi_next")
        let valueAtom = internAtom("value")
        let doneAtom = internAtom("done")
        let nextAtom = internAtom("next")
        let returnAtom = internAtom("return")
        let throwAtom = internAtom("throw")
        let lengthAtom = internAtom("length")
        let promiseAtom = internAtom("promise")
        let resolveAtom = internAtom("resolve")
        let rejectAtom = internAtom("reject")
        let symAsyncIterAtom = internAtom("\(JSVM.symPrefix)asyncIterator")
        let symIterAtom = internAtom(JSVM.symIterator)

        // Pre-built unique 6-slot shape for AsyncGenerator instances (inline slots 0..5):
        // 0=genStep, 1=genState, 2=genQueue, 3=genHead, 4=genHeadPromise, 5=genResume.
        var agShape = shapes.rootShapeId
        agShape = shapes.transitionAdd(from: agShape, atomId: genStepAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        agShape = shapes.transitionAdd(from: agShape, atomId: genStateAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        agShape = shapes.transitionAdd(from: agShape, atomId: genQueueAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        agShape = shapes.transitionAdd(from: agShape, atomId: genHeadAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        agShape = shapes.transitionAdd(from: agShape, atomId: genHeadPromiseAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        agShape = shapes.transitionAdd(from: agShape, atomId: genResumeAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        let finalAsyncGenShape = agShape
        if activeRealmId == 0 {
            self.asyncGenShapeId = finalAsyncGenShape
            self.statePtr.pointee.asyncGenShapeId = finalAsyncGenShape
        }

        // Zero-leak nursery-allocated helper bytecode closures for Promise .then callbacks
        let helperMod = BytecodeModule(
            functions: [
                // 0: agCb(v) -> uv[0](uv[1], uv[2], v)
                FunctionBytecode(
                    name: "",
                    numRegs: 5,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 3,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 0),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 2),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 3),
                        Insn.abc(CH_OP_RET, a: 1),
                    ],
                    consts: []
                ),
                // 1: afsiFul(v) -> uv[0](uv[1], v)
                FunctionBytecode(
                    name: "",
                    numRegs: 4,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 2,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 0),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 1),
                        Insn.abc(CH_OP_MOVE, a: 3, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 2),
                        Insn.abc(CH_OP_RET, a: 1),
                    ],
                    consts: []
                ),
                // 2: afsiRej(e) -> uv[0](uv[1], uv[2], e)
                FunctionBytecode(
                    name: "",
                    numRegs: 5,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 3,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 0),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 2),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 3),
                        Insn.abc(CH_OP_RET, a: 1),
                    ],
                    consts: []
                ),
                // 3: agResume(v, isRej) -> uv[0](uv[1], v, isRej)
                FunctionBytecode(
                    name: "",
                    numRegs: 6,
                    numParams: 2,
                    formalLength: 2,
                    isNonConstructor: true,
                    numUpvalues: 2,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 1),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_MOVE, a: 5, b: 1),
                        Insn.abc(CH_OP_CALL, a: 2, b: 2, c: 3),
                        Insn.abc(CH_OP_RET, a: 2),
                    ],
                    consts: []
                ),
            ],
            strings: [],
            atoms: [],
            entryFunctionId: 0
        )
        let loadedMod = try loadModule(helperMod, sourceURL: "<chamois:async-iter>")
        let agCbFnId = loadedMod.baseFnId + 0
        let afsiFulFnId = loadedMod.baseFnId + 1
        let afsiRejFnId = loadedMod.baseFnId + 2
        let agResumeFnId = loadedMod.baseFnId + 3

        func allocHelperClosure(_ vm: JSVM, fnId: UInt32, upvalues: [JSValue]) throws -> JSValue {
            let mark = vm.tempRoots.count
            var uvRoots: [Int] = []
            uvRoots.reserveCapacity(upvalues.count)
            for u in upvalues { uvRoots.append(vm.pushTempRoot(u)) }
            defer { vm.popTempRoots(to: mark) }
            let clVal = try vm.allocClosure(fnId: fnId)
            let clIdx = vm.pushTempRoot(clVal)
            vm.syncFromC()
            for (i, rIdx) in uvRoots.enumerated() {
                let sv = try vm.heap.packSmallValue(vm.tempRoot(at: rIdx), roots: vm)
                let curClPtr = vm.tempRoot(at: clIdx).asPtr!
                let slots = vm.heap.rawPtr(curClPtr)
                    .advanced(by: MemoryLayout<ChClosureCell>.stride)
                    .assumingMemoryBound(to: UInt32.self)
                slots[i] = sv.raw
                vm.heap.writeBarrier(container: curClPtr.raw, stored: sv)
            }
            vm.syncToC()
            return vm.tempRoot(at: clIdx)
        }

        func extractPendingError(_ vm: JSVM, _ msg: String) throws -> JSValue {
            if vm.hasPendingJSException {
                vm.hasPendingJSException = false
                return JSValue(raw: vm.statePtr.pointee.exception)
            }
            return try vm.makeErrorFromExceptionMessage(msg)
        }

        func rejectPromise(_ vm: JSVM, _ err: JSValue) throws -> JSValue {
            let mark = vm.pushTempRoot(err)
            defer { vm.popTempRoots(to: mark) }
            return try vm.call(vm.getOldIntrinsicRoot(promiseRejectRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: mark)])
        }

        func makeIterResult(_ vm: JSVM, value: JSValue, done: Bool) throws -> JSValue {
            let vIdx = vm.pushTempRoot(value)
            defer { vm.popTempRoots(to: vIdx) }
            let shape = vm.statePtr.pointee.iterResultShape
            if shape != 0 {
                let obj = try vm.allocObjectCell(inlineCap: 4, shapeId: shape, proto: vm.objectProto)
                let oIdx = vm.pushTempRoot(.object(obj))
                vm.syncFromC()
                let valSv = try vm.heap.packSmallValue(vm.tempRoot(at: vIdx), roots: vm)
                vm.syncToC()
                let curPtr = vm.tempRoot(at: oIdx).asPtr!
                let slots = vm.heap.rawPtr(curPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[0] = valSv.raw
                slots[1] = done ? CH_SV_TRUE : CH_SV_FALSE
                vm.heap.writeBarrier(container: curPtr.raw, stored: valSv)
                return vm.tempRoot(at: oIdx)
            }
            let obj = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let oIdx = vm.pushTempRoot(.object(obj))
            try vm.setProperty(vm.tempRoot(at: oIdx), atomId: valueAtom, value: vm.tempRoot(at: vIdx))
            try vm.setProperty(vm.tempRoot(at: oIdx), atomId: doneAtom, value: .bool(done))
            return vm.tempRoot(at: oIdx)
        }

        func peekRequest(_ vm: JSVM, genIdx: Int) -> JSValue? {
            let gen = vm.tempRoot(at: genIdx)
            let q = vm.getProperty(gen, atomId: genQueueAtom)
            guard vm.isArrayValue(q) else { return nil }
            let head = Int(vm.getProperty(gen, atomId: genHeadAtom).asNumber ?? 0)
            let len = vm.getArrayLikeLength(q)
            if head >= len { return nil }
            return vm.getIndexedElement(q, index: head)
        }

        func popRequest(_ vm: JSVM, genIdx: Int) throws {
            let gen = vm.tempRoot(at: genIdx)
            let q = vm.getProperty(gen, atomId: genQueueAtom)
            guard vm.isArrayValue(q) else { return }
            let qIdx = vm.pushTempRoot(q)
            defer { vm.popTempRoots(to: qIdx) }
            let nextHead = Int(vm.getProperty(vm.tempRoot(at: genIdx), atomId: genHeadAtom).asNumber ?? 0) + 1
            let len = vm.getArrayLikeLength(vm.tempRoot(at: qIdx))
            if nextHead >= len {
                try vm.setProperty(vm.tempRoot(at: qIdx), atomId: lengthAtom, value: .number(0))
                try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genHeadAtom, value: .number(0))
                try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genQueueAtom, value: .undefined)
            } else {
                try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genHeadAtom, value: .number(Double(nextHead)))
            }
        }

        func settleRequest(_ vm: JSVM, reqIdx: Int, isReject: Bool, valIdx: Int) {
            let req = vm.tempRoot(at: reqIdx)
            let directP = vm.getProperty(req, atomId: reqPromAtom)
            if !directP.isUndefined, let hook = vm.settlePromiseHook {
                let pIdx = vm.pushTempRoot(directP)
                defer { vm.popTempRoots(to: pIdx) }
                _ = try? hook(vm, vm.tempRoot(at: pIdx), isReject ? 2 : 1, vm.tempRoot(at: valIdx))
                return
            }
            let fn = vm.getProperty(req, atomId: isReject ? reqRejAtom : reqResAtom)
            let fnIdx = vm.pushTempRoot(fn)
            defer { vm.popTempRoots(to: fnIdx) }
            _ = try? vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: valIdx)])
        }

        func finishActiveRequest(_ vm: JSVM, genIdx: Int, isReject: Bool, valIdx: Int) throws {
            let hp = vm.getProperty(vm.tempRoot(at: genIdx), atomId: genHeadPromiseAtom)
            if !hp.isUndefined {
                let hpIdx = vm.pushTempRoot(hp)
                defer { vm.popTempRoots(to: hpIdx) }
                try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genHeadPromiseAtom, value: .undefined)
                if let hook = vm.settlePromiseHook {
                    _ = try? hook(vm, vm.tempRoot(at: hpIdx), isReject ? 2 : 1, vm.tempRoot(at: valIdx))
                }
                return
            }
            if let req = peekRequest(vm, genIdx: genIdx) {
                let reqIdx = vm.pushTempRoot(req)
                defer { vm.popTempRoots(to: reqIdx) }
                try popRequest(vm, genIdx: genIdx)
                settleRequest(vm, reqIdx: reqIdx, isReject: isReject, valIdx: valIdx)
            }
        }

        let agCbNativeRoot = pinOldIntrinsicRoot(.undefined)
        let agResumeNativeRoot = pinOldIntrinsicRoot(.undefined)

        func awaitForAsyncGen(_ vm: JSVM, genIdx: Int, awIdx: Int) throws {
            if vm.activeRealmId == 0, let awaitHook = vm.awaitDirectHook {
                let cached = vm.getProperty(vm.tempRoot(at: genIdx), atomId: genResumeAtom)
                let cl: JSValue
                if cached.isClosure {
                    cl = cached
                } else {
                    cl = try allocHelperClosure(vm, fnId: agResumeFnId, upvalues: [vm.getOldIntrinsicRoot(agResumeNativeRoot), vm.tempRoot(at: genIdx)])
                    let cIdx = vm.pushTempRoot(cl)
                    try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genResumeAtom, value: vm.tempRoot(at: cIdx))
                    vm.popTempRoots(to: cIdx)
                }
                try awaitHook(vm, vm.tempRoot(at: awIdx), cl)
                return
            }
            let pVal: JSValue
            do {
                pVal = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: awIdx)])
            } catch VMError.jsException(let msg) {
                let err = try extractPendingError(vm, msg)
                pVal = try rejectPromise(vm, err)
            }
            let pIdx = vm.pushTempRoot(pVal)
            let onFul = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(agCbNativeRoot), vm.tempRoot(at: genIdx), .number(3)])
            let onFulIdx = vm.pushTempRoot(onFul)
            let onRej = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(agCbNativeRoot), vm.tempRoot(at: genIdx), .number(4)])
            let onRejIdx = vm.pushTempRoot(onRej)
            _ = try vm.call(vm.getOldIntrinsicRoot(promiseThenRoot), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: onFulIdx), vm.tempRoot(at: onRejIdx)])
            vm.popTempRoots(to: pIdx)
        }

        func drainAsyncGen(_ vm: JSVM, genIdx: Int) throws {
            while true {
                let gen = vm.tempRoot(at: genIdx)
                let state = Int(vm.getProperty(gen, atomId: genStateAtom).asNumber ?? 3)
                if state == 1 { return }
                guard let req = peekRequest(vm, genIdx: genIdx) else { return }
                let reqIdx = vm.pushTempRoot(req)
                let cmd = Int(vm.getProperty(req, atomId: reqCmdAtom).asNumber ?? 0)
                let argIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: reqIdx), atomId: reqArgAtom))

                if state == 3 || (state == 0 && cmd != 0) {
                    try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(3))
                    if cmd == 0 {
                        try popRequest(vm, genIdx: genIdx)
                        let ir = try makeIterResult(vm, value: .undefined, done: true)
                        let irIdx = vm.pushTempRoot(ir)
                        settleRequest(vm, reqIdx: reqIdx, isReject: false, valIdx: irIdx)
                        vm.popTempRoots(to: reqIdx)
                        continue
                    } else if cmd == 2 {
                        try popRequest(vm, genIdx: genIdx)
                        settleRequest(vm, reqIdx: reqIdx, isReject: true, valIdx: argIdx)
                        vm.popTempRoots(to: reqIdx)
                        continue
                    } else {
                        // cmd == 1 (.return(v)) on completed/unstarted: await v then resolve { value: awaited, done: true }
                        try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(1))
                        let pVal: JSValue
                        do {
                            pVal = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: argIdx)])
                        } catch VMError.jsException(let msg) {
                            let err = try extractPendingError(vm, msg)
                            let errIdx = vm.pushTempRoot(err)
                            try popRequest(vm, genIdx: genIdx)
                            try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(3))
                            settleRequest(vm, reqIdx: reqIdx, isReject: true, valIdx: errIdx)
                            vm.popTempRoots(to: reqIdx)
                            continue
                        }
                        let pIdx = vm.pushTempRoot(pVal)
                        let onFul = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(agCbNativeRoot), vm.tempRoot(at: genIdx), .number(5)])
                        let onFulIdx = vm.pushTempRoot(onFul)
                        let onRej = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(agCbNativeRoot), vm.tempRoot(at: genIdx), .number(6)])
                        let onRejIdx = vm.pushTempRoot(onRej)
                        _ = try vm.call(vm.getOldIntrinsicRoot(promiseThenRoot), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: onFulIdx), vm.tempRoot(at: onRejIdx)])
                        vm.popTempRoots(to: reqIdx)
                        return
                    }
                }

                try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(1))
                let liveArg = vm.tempRoot(at: argIdx)
                vm.popTempRoots(to: reqIdx)
                let stepArgIdx = vm.pushTempRoot(liveArg)
                try stepAsyncGen(vm, genIdx: genIdx, stepCmd: cmd, stepArgIdx: stepArgIdx)
                vm.popTempRoots(to: stepArgIdx)
                return
            }
        }

        func stepAsyncGen(_ vm: JSVM, genIdx: Int, stepCmd: Int, stepArgIdx: Int) throws {
            let mark = vm.tempRoots.count
            defer { vm.popTempRoots(to: mark) }
            let stepFn = vm.getProperty(vm.tempRoot(at: genIdx), atomId: genStepAtom)
            let stepFnIdx = vm.pushTempRoot(stepFn)
            do {
                let res = try vm.call(vm.tempRoot(at: stepFnIdx), thisVal: .undefined, args: [.number(Double(stepCmd)), vm.tempRoot(at: stepArgIdx)])
                let resIdx = vm.pushTempRoot(res)
                let awaitFlag = vm.getProperty(vm.tempRoot(at: resIdx), atomId: awaitMarkerAtom)
                if vm.isTruthy(awaitFlag) {
                    let awaitedVal = vm.getProperty(vm.tempRoot(at: resIdx), atomId: valueAtom)
                    let awIdx = vm.pushTempRoot(awaitedVal)
                    try awaitForAsyncGen(vm, genIdx: genIdx, awIdx: awIdx)
                    return
                }
                let doneVal = try vm.getPropertyThrowing(vm.tempRoot(at: resIdx), atomId: doneAtom)
                let isDone = vm.isTruthy(doneVal)
                try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(isDone ? 3.0 : 2.0))
                try finishActiveRequest(vm, genIdx: genIdx, isReject: false, valIdx: resIdx)
                try drainAsyncGen(vm, genIdx: genIdx)
            } catch VMError.jsException(let msg) {
                let errVal = try extractPendingError(vm, msg)
                let errIdx = vm.pushTempRoot(errVal)
                try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(3))
                try finishActiveRequest(vm, genIdx: genIdx, isReject: true, valIdx: errIdx)
                try drainAsyncGen(vm, genIdx: genIdx)
            }
        }

        let agCbNative = try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let genIdx = vm.pushTempRoot(args[0])
            let valIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: genIdx) }
            let mode = Int(args[1].asNumber ?? 3)
            if mode == 3 || mode == 4 {
                try stepAsyncGen(vm, genIdx: genIdx, stepCmd: mode == 4 ? 4 : 0, stepArgIdx: valIdx)
            } else if mode == 5 || mode == 6 {
                try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(3))
                if let req = peekRequest(vm, genIdx: genIdx) {
                    let reqIdx = vm.pushTempRoot(req)
                    try popRequest(vm, genIdx: genIdx)
                    if mode == 5 {
                        let ir = try makeIterResult(vm, value: vm.tempRoot(at: valIdx), done: true)
                        let irIdx = vm.pushTempRoot(ir)
                        settleRequest(vm, reqIdx: reqIdx, isReject: false, valIdx: irIdx)
                    } else {
                        settleRequest(vm, reqIdx: reqIdx, isReject: true, valIdx: valIdx)
                    }
                    vm.popTempRoots(to: reqIdx)
                }
                try drainAsyncGen(vm, genIdx: genIdx)
            }
            return .undefined
        }
        setOldIntrinsicRoot(agCbNativeRoot, agCbNative)

        let agResumeNative = try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let genIdx = vm.pushTempRoot(args[0])
            let valIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: genIdx) }
            let isRej = args.count >= 3 && vm.isTruthy(args[2])
            try stepAsyncGen(vm, genIdx: genIdx, stepCmd: isRej ? 4 : 0, stepArgIdx: valIdx)
            return .undefined
        }
        setNativeFastKind(agResumeNative, CH_NATIVE_FAST_ASYNC_GEN_RESUME)
        setOldIntrinsicRoot(agResumeNativeRoot, agResumeNative)

        // Post-step fallback invoked by C ch_interp_async_gen_step_common (thisVal = gen, args = [p, val, mode]):
        // mode 0 = await, mode 1 = yield/return, mode 2 = throw.
        let agFinishNative = try registerNativeFunction { vm, thisVal, args in
            guard args.count >= 3 else { return .undefined }
            let genIdx = vm.pushTempRoot(thisVal)
            let pIdx = vm.pushTempRoot(args[0])
            let valIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: genIdx) }
            let mode = Int(args[2].asNumber ?? 1)
            if mode == 0 {
                try awaitForAsyncGen(vm, genIdx: genIdx, awIdx: valIdx)
                return .undefined
            }
            if mode == 1 {
                do {
                    let doneVal = try vm.getPropertyThrowing(vm.tempRoot(at: valIdx), atomId: doneAtom)
                    let isDone = vm.isTruthy(doneVal)
                    try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(isDone ? 3.0 : 2.0))
                    try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genHeadPromiseAtom, value: .undefined)
                    if let hook = vm.settlePromiseHook {
                        _ = try? hook(vm, vm.tempRoot(at: pIdx), 1, vm.tempRoot(at: valIdx))
                    }
                    try drainAsyncGen(vm, genIdx: genIdx)
                } catch VMError.jsException(let msg) {
                    let errVal = try extractPendingError(vm, msg)
                    let errIdx = vm.pushTempRoot(errVal)
                    try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(3))
                    try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genHeadPromiseAtom, value: .undefined)
                    if let hook = vm.settlePromiseHook {
                        _ = try? hook(vm, vm.tempRoot(at: pIdx), 2, vm.tempRoot(at: errIdx))
                    }
                    try drainAsyncGen(vm, genIdx: genIdx)
                }
                return .undefined
            }
            try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genStateAtom, value: .number(3))
            try vm.setProperty(vm.tempRoot(at: genIdx), atomId: genHeadPromiseAtom, value: .undefined)
            if let hook = vm.settlePromiseHook {
                _ = try? hook(vm, vm.tempRoot(at: pIdx), 2, vm.tempRoot(at: valIdx))
            }
            try drainAsyncGen(vm, genIdx: genIdx)
            return .undefined
        }
        if activeRealmId == 0, let fPtr = agFinishNative.asPtr, !fPtr.isNull {
            let fnId = heap.rawPtr(fPtr).load(as: ChCellHeader.self).extra
            self.agFinishNativeId = fnId
            self.statePtr.pointee.agFinishNativeId = fnId
        }
        _ = pinOldIntrinsicRoot(agFinishNative)

        func enqueueAsyncGen(_ vm: JSVM, _ thisVal: JSValue, cmd: Int, arg: JSValue, method: String) throws -> JSValue {
            let mark = vm.pushTempRoot(thisVal)
            let argIdx = vm.pushTempRoot(arg)
            defer { vm.popTempRoots(to: mark) }
            guard vm.hasOwnSlot(thisVal, atomId: genHeadAtom),
                  vm.isCallable(vm.getProperty(thisVal, atomId: genStepAtom)),
                  vm.getProperty(thisVal, atomId: genHeadAtom).isNumber,
                  let stateNum = vm.getProperty(thisVal, atomId: genStateAtom).asNumber else {
                let err = try vm.makeError(name: "TypeError", message: "Method AsyncGenerator.prototype.\(method) called on incompatible receiver")
                return try rejectPromise(vm, err)
            }
            let state = Int(stateNum)
            if vm.activeRealmId == 0, let allocP = vm.allocPromiseHook, vm.settlePromiseHook != nil {
                let p = try allocP(vm)
                let pIdx = vm.pushTempRoot(p)
                if cmd == 0 && (state == 0 || state == 2) &&
                   vm.getProperty(vm.tempRoot(at: mark), atomId: genQueueAtom).isUndefined &&
                   vm.getProperty(vm.tempRoot(at: mark), atomId: genHeadPromiseAtom).isUndefined {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: genStateAtom, value: .number(1))
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: genHeadPromiseAtom, value: vm.tempRoot(at: pIdx))
                    try stepAsyncGen(vm, genIdx: mark, stepCmd: 0, stepArgIdx: argIdx)
                    return vm.tempRoot(at: pIdx)
                }
                let reqPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
                let reqIdx = vm.pushTempRoot(.object(reqPtr))
                try vm.setProperty(vm.tempRoot(at: reqIdx), atomId: reqCmdAtom, value: .number(Double(cmd)))
                try vm.setProperty(vm.tempRoot(at: reqIdx), atomId: reqArgAtom, value: vm.tempRoot(at: argIdx))
                try vm.setProperty(vm.tempRoot(at: reqIdx), atomId: reqPromAtom, value: vm.tempRoot(at: pIdx))
                var q = vm.getProperty(vm.tempRoot(at: mark), atomId: genQueueAtom)
                if !vm.isArrayValue(q) {
                    q = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let qNewIdx = vm.pushTempRoot(q)
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: genQueueAtom, value: vm.tempRoot(at: qNewIdx))
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: genHeadAtom, value: .number(0))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: qNewIdx), element: vm.tempRoot(at: reqIdx))
                } else {
                    let qIdx = vm.pushTempRoot(q)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: qIdx), element: vm.tempRoot(at: reqIdx))
                }
                try drainAsyncGen(vm, genIdx: mark)
                return vm.tempRoot(at: pIdx)
            }
            let cap = try vm.call(vm.getOldIntrinsicRoot(promiseWithResolversRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [])
            let capIdx = vm.pushTempRoot(cap)
            let pIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: capIdx), atomId: promiseAtom))
            let rIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: capIdx), atomId: resolveAtom))
            let jIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: capIdx), atomId: rejectAtom))

            let reqPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let reqIdx = vm.pushTempRoot(.object(reqPtr))
            try vm.setProperty(vm.tempRoot(at: reqIdx), atomId: reqCmdAtom, value: .number(Double(cmd)))
            try vm.setProperty(vm.tempRoot(at: reqIdx), atomId: reqArgAtom, value: vm.tempRoot(at: argIdx))
            try vm.setProperty(vm.tempRoot(at: reqIdx), atomId: reqResAtom, value: vm.tempRoot(at: rIdx))
            try vm.setProperty(vm.tempRoot(at: reqIdx), atomId: reqRejAtom, value: vm.tempRoot(at: jIdx))

            var q = vm.getProperty(vm.tempRoot(at: mark), atomId: genQueueAtom)
            if !vm.isArrayValue(q) {
                q = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let qNewIdx = vm.pushTempRoot(q)
                try vm.setProperty(vm.tempRoot(at: mark), atomId: genQueueAtom, value: vm.tempRoot(at: qNewIdx))
                try vm.setProperty(vm.tempRoot(at: mark), atomId: genHeadAtom, value: .number(0))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: qNewIdx), element: vm.tempRoot(at: reqIdx))
            } else {
                let qIdx = vm.pushTempRoot(q)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: qIdx), element: vm.tempRoot(at: reqIdx))
            }
            try drainAsyncGen(vm, genIdx: mark)
            return vm.tempRoot(at: pIdx)
        }

        let asyncGenNextFn = try registerNativeFunction({ vm, tv, args in
            try enqueueAsyncGen(vm, tv, cmd: 0, arg: args.first ?? .undefined, method: "next")
        }, name: "next", length: 1)
        setNativeFastKind(asyncGenNextFn, CH_NATIVE_FAST_ASYNC_GEN_NEXT)
        try defineBuiltin(asyncGenProtoVal, name: "next", value: asyncGenNextFn, attrs: .builtinMethod)
        try defineBuiltin(asyncGenProtoVal, name: "return", value: try registerNativeFunction({ vm, tv, args in
            try enqueueAsyncGen(vm, tv, cmd: 1, arg: args.first ?? .undefined, method: "return")
        }, name: "return", length: 1), attrs: .builtinMethod)
        try defineBuiltin(asyncGenProtoVal, name: "throw", value: try registerNativeFunction({ vm, tv, args in
            try enqueueAsyncGen(vm, tv, cmd: 2, arg: args.first ?? .undefined, method: "throw")
        }, name: "throw", length: 1), attrs: .builtinMethod)

        try setGlobal("__ch_make_async_generator", try registerNativeFunction { vm, _, args in
            let stepFn = args.first ?? .undefined
            let mark = vm.pushTempRoot(stepFn)
            defer { vm.popTempRoots(to: mark) }
            var instProto = vm.asyncGeneratorProto
            if let fp = vm.statePtr.pointee.fp, fp.pointee.closure != 0 {
                let genFn = JSValue.closure(HeapPtr32(unchecked: fp.pointee.closure))
                if let pVal = try? vm.getPropertyThrowing(genFn, atomId: vm.internAtom("prototype")),
                   pVal.isObject, let pPtr = pVal.asPtr, !pPtr.isNull {
                    instProto = pPtr
                }
            }
            let protoIdx = vm.pushTempRoot(.object(instProto))
            let genPtr = try vm.allocObjectCell(inlineCap: 6, shapeId: finalAsyncGenShape, proto: vm.tempRoot(at: protoIdx).asPtr ?? vm.asyncGeneratorProto)
            let genIdx = vm.pushTempRoot(.object(genPtr))
            // Initialize slots to safe defaults before allocating agResumeCl (which can trigger GC).
            do {
                let raw = vm.heap.rawPtr(genPtr)
                let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[0] = CH_SV_UNDEFINED
                slots[1] = CH_STAG_SMI
                slots[2] = CH_SV_UNDEFINED
                slots[3] = CH_STAG_SMI
                slots[4] = CH_SV_UNDEFINED
                slots[5] = CH_SV_UNDEFINED
            }
            let resumeCl = try allocHelperClosure(vm, fnId: agResumeFnId, upvalues: [vm.getOldIntrinsicRoot(agResumeNativeRoot), vm.tempRoot(at: genIdx)])
            let resClIdx = vm.pushTempRoot(resumeCl)
            vm.syncFromC()
            let stepSv = try vm.heap.packSmallValue(vm.tempRoot(at: mark), roots: vm)
            let resumeSv = try vm.heap.packSmallValue(vm.tempRoot(at: resClIdx), roots: vm)
            let curPtr = vm.tempRoot(at: genIdx).asPtr!
            let slots = vm.heap.rawPtr(curPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = stepSv.raw
            slots[1] = CH_STAG_SMI
            slots[2] = CH_SV_UNDEFINED
            slots[3] = CH_STAG_SMI
            slots[4] = CH_SV_UNDEFINED
            slots[5] = resumeSv.raw
            vm.heap.writeBarrier(container: curPtr.raw, stored: stepSv)
            vm.heap.writeBarrier(container: curPtr.raw, stored: resumeSv)
            vm.syncToC()
            return vm.tempRoot(at: genIdx)
        })

        // %AsyncFromSyncIteratorPrototype%
        let afsiFulNative = try registerNativeFunction { vm, _, args in
            let done = args.count >= 1 ? vm.isTruthy(args[0]) : false
            let val = args.count >= 2 ? args[1] : .undefined
            return try makeIterResult(vm, value: val, done: done)
        }
        let afsiFulNativeRoot = pinOldIntrinsicRoot(afsiFulNative)

        let afsiRejNative = try registerNativeFunction { vm, _, args in
            let syncIter = args.count >= 1 ? args[0] : .undefined
            let shouldClose = args.count >= 2 ? vm.isTruthy(args[1]) : false
            let errVal = args.count >= 3 ? args[2] : .undefined
            let mark = vm.pushTempRoot(syncIter)
            let errIdx = vm.pushTempRoot(errVal)
            defer { vm.popTempRoots(to: mark) }
            if shouldClose, (syncIter.isObject || syncIter.isClosure) {
                if let retFn = try? vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: returnAtom),
                   !retFn.isUndefined && !retFn.isNull,
                   vm.isCallable(retFn) {
                    _ = try? vm.call(retFn, thisVal: vm.tempRoot(at: mark), args: [])
                }
            }
            let thrown = vm.tempRoot(at: errIdx)
            vm.statePtr.pointee.exception = thrown.raw
            vm.hasPendingJSException = true
            throw VMError.jsException(vm.toDisplayString(thrown))
        }
        let afsiRejNativeRoot = pinOldIntrinsicRoot(afsiRejNative)

        func asyncFromSyncContinuation(_ vm: JSVM, resultIdx: Int, syncIterIdx: Int, closeOnRejection: Bool) throws -> JSValue {
            let mark = vm.tempRoots.count
            defer { vm.popTempRoots(to: mark) }
            let doneVal = try vm.getPropertyThrowing(vm.tempRoot(at: resultIdx), atomId: doneAtom)
            let isDone = vm.isTruthy(doneVal)
            let val = try vm.getPropertyThrowing(vm.tempRoot(at: resultIdx), atomId: valueAtom)
            let valIdx = vm.pushTempRoot(val)
            let pVal: JSValue
            do {
                pVal = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: valIdx)])
            } catch {
                if closeOnRejection && !isDone {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: syncIterIdx))
                }
                throw error
            }
            let pIdx = vm.pushTempRoot(pVal)
            let onFul = try allocHelperClosure(vm, fnId: afsiFulFnId, upvalues: [vm.getOldIntrinsicRoot(afsiFulNativeRoot), .bool(isDone)])
            let onFulIdx = vm.pushTempRoot(onFul)
            if closeOnRejection && !isDone {
                let onRej = try allocHelperClosure(vm, fnId: afsiRejFnId, upvalues: [vm.getOldIntrinsicRoot(afsiRejNativeRoot), vm.tempRoot(at: syncIterIdx), .bool(true)])
                let onRejIdx = vm.pushTempRoot(onRej)
                return try vm.call(vm.getOldIntrinsicRoot(performPromiseThenRoot), thisVal: .undefined, args: [vm.tempRoot(at: pIdx), vm.tempRoot(at: onFulIdx), vm.tempRoot(at: onRejIdx)])
            }
            return try vm.call(vm.getOldIntrinsicRoot(performPromiseThenRoot), thisVal: .undefined, args: [vm.tempRoot(at: pIdx), vm.tempRoot(at: onFulIdx), .undefined])
        }

        let afsiProtoPtr = try allocObjectCell(inlineCap: 4, proto: asyncIteratorProto, oldGen: true)
        let afsiProtoRoot = pinOldIntrinsicRoot(.object(afsiProtoPtr))
        let afsiProtoVal = JSValue.object(afsiProtoPtr)

        try defineBuiltin(afsiProtoVal, name: "next", value: try registerNativeFunction({ vm, tv, args in
            let mark = vm.pushTempRoot(tv)
            let argIdx = args.isEmpty ? -1 : vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            do {
                let syncIter = vm.getProperty(vm.tempRoot(at: mark), atomId: afsiIterAtom)
                let syncNext = vm.getProperty(vm.tempRoot(at: mark), atomId: afsiNextAtom)
                let siIdx = vm.pushTempRoot(syncIter)
                let snIdx = vm.pushTempRoot(syncNext)
                let callArgs: [JSValue] = argIdx >= 0 ? [vm.tempRoot(at: argIdx)] : []
                let res = try vm.call(vm.tempRoot(at: snIdx), thisVal: vm.tempRoot(at: siIdx), args: callArgs)
                guard res.isObject || res.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let resIdx = vm.pushTempRoot(res)
                return try asyncFromSyncContinuation(vm, resultIdx: resIdx, syncIterIdx: siIdx, closeOnRejection: true)
            } catch VMError.jsException(let msg) {
                let err = try extractPendingError(vm, msg)
                return try rejectPromise(vm, err)
            }
        }, name: "next", length: 1), attrs: .builtinMethod)

        try defineBuiltin(afsiProtoVal, name: "return", value: try registerNativeFunction({ vm, tv, args in
            let mark = vm.pushTempRoot(tv)
            let argIdx = args.isEmpty ? -1 : vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            do {
                let syncIter = vm.getProperty(vm.tempRoot(at: mark), atomId: afsiIterAtom)
                let siIdx = vm.pushTempRoot(syncIter)
                let retFn = try vm.getPropertyThrowing(vm.tempRoot(at: siIdx), atomId: returnAtom)
                if retFn.isUndefined || retFn.isNull {
                    let ir = try makeIterResult(vm, value: argIdx >= 0 ? vm.tempRoot(at: argIdx) : .undefined, done: true)
                    let irIdx = vm.pushTempRoot(ir)
                    return try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: irIdx)])
                }
                guard vm.isCallable(retFn) else {
                    throw VMError.jsException("TypeError: Iterator return is not a function")
                }
                let rfIdx = vm.pushTempRoot(retFn)
                let callArgs: [JSValue] = argIdx >= 0 ? [vm.tempRoot(at: argIdx)] : []
                let res = try vm.call(vm.tempRoot(at: rfIdx), thisVal: vm.tempRoot(at: siIdx), args: callArgs)
                guard res.isObject || res.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let resIdx = vm.pushTempRoot(res)
                return try asyncFromSyncContinuation(vm, resultIdx: resIdx, syncIterIdx: siIdx, closeOnRejection: false)
            } catch VMError.jsException(let msg) {
                let err = try extractPendingError(vm, msg)
                return try rejectPromise(vm, err)
            }
        }, name: "return", length: 1), attrs: .builtinMethod)

        try defineBuiltin(afsiProtoVal, name: "throw", value: try registerNativeFunction({ vm, tv, args in
            let mark = vm.pushTempRoot(tv)
            let argIdx = args.isEmpty ? -1 : vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            do {
                let syncIter = vm.getProperty(vm.tempRoot(at: mark), atomId: afsiIterAtom)
                let siIdx = vm.pushTempRoot(syncIter)
                let throwFn = try vm.getPropertyThrowing(vm.tempRoot(at: siIdx), atomId: throwAtom)
                if throwFn.isUndefined || throwFn.isNull {
                    // ES2023+ 27.1.4.2.3 step 7: close syncIterator then reject with TypeError
                    let retFn = try vm.getPropertyThrowing(vm.tempRoot(at: siIdx), atomId: returnAtom)
                    if !retFn.isUndefined && !retFn.isNull {
                        guard vm.isCallable(retFn) else {
                            throw VMError.jsException("TypeError: Iterator return is not a function")
                        }
                        let closeRes = try vm.call(retFn, thisVal: vm.tempRoot(at: siIdx), args: [])
                        guard closeRes.isObject || closeRes.isClosure else {
                            throw VMError.jsException("TypeError: Iterator result is not an object")
                        }
                    }
                    throw VMError.jsException("TypeError: The iterator does not provide a 'throw' method")
                }
                guard vm.isCallable(throwFn) else {
                    throw VMError.jsException("TypeError: Iterator throw is not a function")
                }
                let tfIdx = vm.pushTempRoot(throwFn)
                let callArgs: [JSValue] = argIdx >= 0 ? [vm.tempRoot(at: argIdx)] : []
                let res = try vm.call(vm.tempRoot(at: tfIdx), thisVal: vm.tempRoot(at: siIdx), args: callArgs)
                guard res.isObject || res.isClosure else {
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                let resIdx = vm.pushTempRoot(res)
                return try asyncFromSyncContinuation(vm, resultIdx: resIdx, syncIterIdx: siIdx, closeOnRejection: true)
            } catch VMError.jsException(let msg) {
                let err = try extractPendingError(vm, msg)
                return try rejectPromise(vm, err)
            }
        }, name: "throw", length: 1), attrs: .builtinMethod)

        // __ch_get_async_iter(obj): ES2018 GetIterator(obj, async)
        try setGlobal("__ch_get_async_iter", try registerNativeFunction { vm, _, args in
            guard let target = args.first, !target.isUndefined && !target.isNull else {
                throw VMError.jsException("TypeError: \(vm.toDisplayString(args.first ?? .undefined)) is not async iterable")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let asyncMethod = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: symAsyncIterAtom)
            if !asyncMethod.isUndefined && !asyncMethod.isNull {
                guard vm.isCallable(asyncMethod) else {
                    throw VMError.jsException("TypeError: Symbol.asyncIterator is not a function")
                }
                let amIdx = vm.pushTempRoot(asyncMethod)
                let iter = try vm.call(vm.tempRoot(at: amIdx), thisVal: vm.tempRoot(at: mark), args: [])
                guard iter.isObject || iter.isClosure else {
                    throw VMError.jsException("TypeError: Async iterator result is not an object")
                }
                return iter
            }
            // Fallback to Symbol.iterator wrapped in %AsyncFromSyncIterator%
            let syncMethod = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: symIterAtom)
            guard !syncMethod.isUndefined && !syncMethod.isNull, vm.isCallable(syncMethod) else {
                throw VMError.jsException("TypeError: \(vm.toDisplayString(vm.tempRoot(at: mark))) is not async iterable")
            }
            let smIdx = vm.pushTempRoot(syncMethod)
            let syncIter = try vm.call(vm.tempRoot(at: smIdx), thisVal: vm.tempRoot(at: mark), args: [])
            guard syncIter.isObject || syncIter.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            let siIdx = vm.pushTempRoot(syncIter)
            let syncNext = try vm.getPropertyThrowing(vm.tempRoot(at: siIdx), atomId: nextAtom)
            let snIdx = vm.pushTempRoot(syncNext)
            let afsiProto = vm.getOldIntrinsicRoot(afsiProtoRoot).asPtr ?? vm.asyncIteratorProto
            let afsiPtr = try vm.allocObjectCell(inlineCap: 2, proto: afsiProto)
            let afsiIdx = vm.pushTempRoot(.object(afsiPtr))
            try vm.setProperty(vm.tempRoot(at: afsiIdx), atomId: afsiIterAtom, value: vm.tempRoot(at: siIdx))
            try vm.setProperty(vm.tempRoot(at: afsiIdx), atomId: afsiNextAtom, value: vm.tempRoot(at: snIdx))
            return vm.tempRoot(at: afsiIdx)
        })

        // __ch_async_iter_step_check(step): verify iterator result is an object
        let asyncIterStepCheckFn = try registerNativeFunction { _, _, args in
            guard let step = args.first, step.isObject || step.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
            return step
        }
        setNativeFastKind(asyncIterStepCheckFn, CH_NATIVE_FAST_ASYNC_ITER_STEP_CHECK)
        try setGlobal("__ch_async_iter_step_check", asyncIterStepCheckFn)

        // __ch_async_get_method(obj, name): ES6 GetMethod(obj, name)
        try setGlobal("__ch_async_get_method", try registerNativeFunction { vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[1]) else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            let fn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(name))
            if fn.isUndefined || fn.isNull { return .undefined }
            guard vm.isCallable(fn) else {
                throw VMError.jsException("TypeError: Iterator \(name) is not a function")
            }
            return fn
        })

        // __ch_async_call_method(thisObj, fn, ...args): verify callable and invoke
        let asyncCallMethodFn = try registerNativeFunction { vm, _, args in
            guard args.count >= 2, vm.isCallable(args[1]) else {
                throw VMError.jsException("TypeError: Iterator method is not a function")
            }
            let callArgs: [JSValue] = args.count > 2 ? Array(args.dropFirst(2)) : []
            return try vm.call(args[1], thisVal: args[0], args: callArgs)
        }
        setNativeFastKind(asyncCallMethodFn, CH_NATIVE_FAST_ASYNC_CALL_METHOD)
        try setGlobal("__ch_async_call_method", asyncCallMethodFn)

        // ES2025 Array.fromAsync(asyncItems, mapfn, thisArg)
        let faA = internAtom("a")
        let faSrc = internAtom("s")
        let faNext = internAtom("n")
        let faMap = internAtom("m")
        let faThis = internAtom("t")
        let faRes = internAtom("r")
        let faRej = internAtom("j")
        let faK = internAtom("k")
        let faLen = internAtom("l")
        let faPlain = internAtom("p")
        let faErr = internAtom("e")

        let faCbNativeRoot = pinOldIntrinsicRoot(.undefined)

        func faWriteElement(_ vm: JSVM, stIdx: Int, k: Int, valIdx: Int) throws {
            let st = vm.tempRoot(at: stIdx)
            let target = vm.getProperty(st, atomId: faA)
            let isPlain = vm.isTruthy(vm.getProperty(st, atomId: faPlain))
            if isPlain {
                try vm.arrayPush(arrayVal: target, element: vm.tempRoot(at: valIdx))
            } else {
                let tIdx = vm.pushTempRoot(target)
                defer { vm.popTempRoots(to: tIdx) }
                try vm.createDataPropertyOrThrow(vm.tempRoot(at: tIdx), key: String(k), value: vm.tempRoot(at: valIdx))
            }
        }

        func faRejectDirect(_ vm: JSVM, stIdx: Int, errVal: JSValue) throws {
            let eIdx = vm.pushTempRoot(errVal)
            let rejFn = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faRej)
            let jIdx = vm.pushTempRoot(rejFn)
            defer { vm.popTempRoots(to: eIdx) }
            _ = try? vm.call(vm.tempRoot(at: jIdx), thisVal: .undefined, args: [vm.tempRoot(at: eIdx)])
        }

        func faCloseAndReject(_ vm: JSVM, stIdx: Int, errVal: JSValue) throws {
            let eIdx = vm.pushTempRoot(errVal)
            defer { vm.popTempRoots(to: eIdx) }
            try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faErr, value: vm.tempRoot(at: eIdx))
            let iter = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faSrc)
            let itIdx = vm.pushTempRoot(iter)
            do {
                let retFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: returnAtom)
                if !retFn.isUndefined && !retFn.isNull && vm.isCallable(retFn) {
                    let rfIdx = vm.pushTempRoot(retFn)
                    let retRaw = try vm.call(vm.tempRoot(at: rfIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                    let rrIdx = vm.pushTempRoot(retRaw)
                    let pVal = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: rrIdx)])
                    let pIdx = vm.pushTempRoot(pVal)
                    let doneCb = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(97)])
                    let dIdx = vm.pushTempRoot(doneCb)
                    _ = try vm.call(vm.getOldIntrinsicRoot(promiseThenRoot), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: dIdx), vm.tempRoot(at: dIdx)])
                    return
                }
            } catch {
                // Swallow secondary error during abrupt AsyncIteratorClose so original error wins
            }
            try faRejectDirect(vm, stIdx: stIdx, errVal: vm.tempRoot(at: eIdx))
        }

        func advanceFromAsync(_ vm: JSVM, stIdx: Int, stage: Int, argIdx: Int) throws {
            let mark = vm.tempRoots.count
            defer { vm.popTempRoots(to: mark) }
            if stage == 97 {
                let savedErr = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faErr)
                try faRejectDirect(vm, stIdx: stIdx, errVal: savedErr)
                return
            }
            if stage == 98 {
                try faCloseAndReject(vm, stIdx: stIdx, errVal: vm.tempRoot(at: argIdx))
                return
            }
            if stage == 99 {
                try faRejectDirect(vm, stIdx: stIdx, errVal: vm.tempRoot(at: argIdx))
                return
            }
            do {
                switch stage {
                case 0: // Async/sync iterable: fetch next step
                    let iter = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faSrc)
                    let nextFn = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faNext)
                    let itIdx = vm.pushTempRoot(iter)
                    let nfIdx = vm.pushTempRoot(nextFn)
                    guard vm.isCallable(vm.tempRoot(at: nfIdx)) else {
                        throw VMError.jsException("TypeError: Iterator next is not a function")
                    }
                    let stepRaw = try vm.call(vm.tempRoot(at: nfIdx), thisVal: vm.tempRoot(at: itIdx), args: [])
                    let srIdx = vm.pushTempRoot(stepRaw)
                    let pVal = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: srIdx)])
                    let pIdx = vm.pushTempRoot(pVal)
                    let onFul = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(1)])
                    let fIdx = vm.pushTempRoot(onFul)
                    let onRej = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(99)])
                    let jIdx = vm.pushTempRoot(onRej)
                    _ = try vm.call(vm.getOldIntrinsicRoot(promiseThenRoot), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: fIdx), vm.tempRoot(at: jIdx)])

                case 1: // Got awaited step
                    let step = vm.tempRoot(at: argIdx)
                    guard step.isObject || step.isClosure else {
                        throw VMError.jsException("TypeError: Iterator result is not an object")
                    }
                    let doneVal = try vm.getPropertyThrowing(vm.tempRoot(at: argIdx), atomId: doneAtom)
                    let k = Int(vm.getProperty(vm.tempRoot(at: stIdx), atomId: faK).asNumber ?? 0)
                    if vm.isTruthy(doneVal) {
                        let aVal = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faA)
                        let aIdx = vm.pushTempRoot(aVal)
                        try vm.setProperty(vm.tempRoot(at: aIdx), atomId: lengthAtom, value: .number(Double(k)), strict: true)
                        let resFn = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faRes)
                        let rIdx = vm.pushTempRoot(resFn)
                        _ = try? vm.call(vm.tempRoot(at: rIdx), thisVal: .undefined, args: [vm.tempRoot(at: aIdx)])
                        return
                    }
                    let nextVal = try vm.getPropertyThrowing(vm.tempRoot(at: argIdx), atomId: valueAtom)
                    let nvIdx = vm.pushTempRoot(nextVal)
                    let mapFn = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faMap)
                    if !mapFn.isUndefined {
                        let mfIdx = vm.pushTempRoot(mapFn)
                        let thisArg = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faThis)
                        let taIdx = vm.pushTempRoot(thisArg)
                        let mapped: JSValue
                        do {
                            mapped = try vm.call(vm.tempRoot(at: mfIdx), thisVal: vm.tempRoot(at: taIdx), args: [vm.tempRoot(at: nvIdx), .number(Double(k))])
                        } catch VMError.jsException(let msg) {
                            let err = try extractPendingError(vm, msg)
                            try faCloseAndReject(vm, stIdx: stIdx, errVal: err)
                            return
                        }
                        let mIdx = vm.pushTempRoot(mapped)
                        let pVal: JSValue
                        do {
                            pVal = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: mIdx)])
                        } catch VMError.jsException(let msg) {
                            let err = try extractPendingError(vm, msg)
                            try faCloseAndReject(vm, stIdx: stIdx, errVal: err)
                            return
                        }
                        let pIdx = vm.pushTempRoot(pVal)
                        let onFul = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(2)])
                        let fIdx = vm.pushTempRoot(onFul)
                        let onRej = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(98)])
                        let jIdx = vm.pushTempRoot(onRej)
                        _ = try vm.call(vm.getOldIntrinsicRoot(promiseThenRoot), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: fIdx), vm.tempRoot(at: jIdx)])
                    } else {
                        try advanceFromAsync(vm, stIdx: stIdx, stage: 2, argIdx: nvIdx)
                    }

                case 2: // Store element into A and advance k
                    let k = Int(vm.getProperty(vm.tempRoot(at: stIdx), atomId: faK).asNumber ?? 0)
                    do {
                        try faWriteElement(vm, stIdx: stIdx, k: k, valIdx: argIdx)
                    } catch VMError.jsException(let msg) {
                        let err = try extractPendingError(vm, msg)
                        try faCloseAndReject(vm, stIdx: stIdx, errVal: err)
                        return
                    }
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faK, value: .number(Double(k + 1)))
                    try advanceFromAsync(vm, stIdx: stIdx, stage: 0, argIdx: argIdx)

                case 10: // Array-like: fetch element k and await it
                    let k = Int(vm.getProperty(vm.tempRoot(at: stIdx), atomId: faK).asNumber ?? 0)
                    let len = Int(vm.getProperty(vm.tempRoot(at: stIdx), atomId: faLen).asNumber ?? 0)
                    if k >= len {
                        let aVal = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faA)
                        let aIdx = vm.pushTempRoot(aVal)
                        try vm.setProperty(vm.tempRoot(at: aIdx), atomId: lengthAtom, value: .number(Double(len)), strict: true)
                        let resFn = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faRes)
                        let rIdx = vm.pushTempRoot(resFn)
                        _ = try? vm.call(vm.tempRoot(at: rIdx), thisVal: .undefined, args: [vm.tempRoot(at: aIdx)])
                        return
                    }
                    let srcObj = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faSrc)
                    let sIdx = vm.pushTempRoot(srcObj)
                    let rawEl = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom(String(k)))
                    let elIdx = vm.pushTempRoot(rawEl)
                    let pVal = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: elIdx)])
                    let pIdx = vm.pushTempRoot(pVal)
                    let onFul = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(11)])
                    let fIdx = vm.pushTempRoot(onFul)
                    let onRej = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(99)])
                    let jIdx = vm.pushTempRoot(onRej)
                    _ = try vm.call(vm.getOldIntrinsicRoot(promiseThenRoot), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: fIdx), vm.tempRoot(at: jIdx)])

                case 11: // Array-like: got awaited element
                    let k = Int(vm.getProperty(vm.tempRoot(at: stIdx), atomId: faK).asNumber ?? 0)
                    let mapFn = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faMap)
                    if !mapFn.isUndefined {
                        let mfIdx = vm.pushTempRoot(mapFn)
                        let thisArg = vm.getProperty(vm.tempRoot(at: stIdx), atomId: faThis)
                        let taIdx = vm.pushTempRoot(thisArg)
                        let mapped = try vm.call(vm.tempRoot(at: mfIdx), thisVal: vm.tempRoot(at: taIdx), args: [vm.tempRoot(at: argIdx), .number(Double(k))])
                        let mIdx = vm.pushTempRoot(mapped)
                        let pVal = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: mIdx)])
                        let pIdx = vm.pushTempRoot(pVal)
                        let onFul = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(12)])
                        let fIdx = vm.pushTempRoot(onFul)
                        let onRej = try allocHelperClosure(vm, fnId: agCbFnId, upvalues: [vm.getOldIntrinsicRoot(faCbNativeRoot), vm.tempRoot(at: stIdx), .number(99)])
                        let jIdx = vm.pushTempRoot(onRej)
                        _ = try vm.call(vm.getOldIntrinsicRoot(promiseThenRoot), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: fIdx), vm.tempRoot(at: jIdx)])
                    } else {
                        try advanceFromAsync(vm, stIdx: stIdx, stage: 12, argIdx: argIdx)
                    }

                case 12: // Array-like: store element and advance k
                    let k = Int(vm.getProperty(vm.tempRoot(at: stIdx), atomId: faK).asNumber ?? 0)
                    try faWriteElement(vm, stIdx: stIdx, k: k, valIdx: argIdx)
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faK, value: .number(Double(k + 1)))
                    try advanceFromAsync(vm, stIdx: stIdx, stage: 10, argIdx: argIdx)

                default:
                    break
                }
            } catch VMError.jsException(let msg) {
                let err = try extractPendingError(vm, msg)
                try faRejectDirect(vm, stIdx: stIdx, errVal: err)
            }
        }

        let faCbNative = try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let stIdx = vm.pushTempRoot(args[0])
            let argIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: stIdx) }
            let stage = Int(args[1].asNumber ?? 99)
            try advanceFromAsync(vm, stIdx: stIdx, stage: stage, argIdx: argIdx)
            return .undefined
        }
        setOldIntrinsicRoot(faCbNativeRoot, faCbNative)

        let arrCtorVal = getGlobal("Array")
        try defineBuiltin(arrCtorVal, name: "fromAsync", value: try registerNativeFunction({ vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let itemsIdx = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let mapIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let thisArgIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }

            let cap = try vm.call(vm.getOldIntrinsicRoot(promiseWithResolversRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [])
            let capIdx = vm.pushTempRoot(cap)
            let pIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: capIdx), atomId: promiseAtom))
            let rIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: capIdx), atomId: resolveAtom))
            let jIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: capIdx), atomId: rejectAtom))

            do {
                let mapVal = vm.tempRoot(at: mapIdx)
                if !mapVal.isUndefined && !vm.isCallable(mapVal) {
                    throw VMError.jsException("TypeError: Array.fromAsync mapfn is not a function")
                }
                let items = vm.tempRoot(at: itemsIdx)
                if items.isUndefined || items.isNull {
                    throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
                }
                let asyncMethod = try vm.getPropertyThrowing(vm.tempRoot(at: itemsIdx), atomId: symAsyncIterAtom)
                let usingAsync: JSValue
                if !asyncMethod.isUndefined && !asyncMethod.isNull {
                    guard vm.isCallable(asyncMethod) else {
                        throw VMError.jsException("TypeError: Symbol.asyncIterator is not a function")
                    }
                    usingAsync = asyncMethod
                } else {
                    usingAsync = .undefined
                }
                let usingAsyncIdx = vm.pushTempRoot(usingAsync)
                var usingSync: JSValue = .undefined
                if usingAsync.isUndefined {
                    let syncMethod = try vm.getPropertyThrowing(vm.tempRoot(at: itemsIdx), atomId: symIterAtom)
                    if !syncMethod.isUndefined && !syncMethod.isNull {
                        guard vm.isCallable(syncMethod) else {
                            throw VMError.jsException("TypeError: Symbol.iterator is not a function")
                        }
                        usingSync = syncMethod
                    }
                }
                let usingSyncIdx = vm.pushTempRoot(usingSync)

                let stPtr = try vm.allocObjectCell(inlineCap: 12, proto: .null)
                let stIdx = vm.pushTempRoot(.object(stPtr))
                try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faMap, value: vm.tempRoot(at: mapIdx))
                try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faThis, value: vm.tempRoot(at: thisArgIdx))
                try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faRes, value: vm.tempRoot(at: rIdx))
                try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faRej, value: vm.tempRoot(at: jIdx))
                try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faK, value: .number(0))

                let ctorVal = vm.tempRoot(at: mark)
                let ctorIsCtor = vm.isConstructorValue(ctorVal)
                let isDefaultArrayCtor = ctorVal == vm.getGlobal("Array")

                if !vm.tempRoot(at: usingAsyncIdx).isUndefined || !vm.tempRoot(at: usingSyncIdx).isUndefined {
                    let iterVal: JSValue
                    if !vm.tempRoot(at: usingAsyncIdx).isUndefined {
                        let it = try vm.call(vm.tempRoot(at: usingAsyncIdx), thisVal: vm.tempRoot(at: itemsIdx), args: [])
                        guard it.isObject || it.isClosure else {
                            throw VMError.jsException("TypeError: Async iterator result is not an object")
                        }
                        iterVal = it
                    } else {
                        let syncIt = try vm.call(vm.tempRoot(at: usingSyncIdx), thisVal: vm.tempRoot(at: itemsIdx), args: [])
                        guard syncIt.isObject || syncIt.isClosure else {
                            throw VMError.jsException("TypeError: Iterator result is not an object")
                        }
                        let siIdx = vm.pushTempRoot(syncIt)
                        let syncNext = try vm.getPropertyThrowing(vm.tempRoot(at: siIdx), atomId: nextAtom)
                        let snIdx = vm.pushTempRoot(syncNext)
                        let afsiProto = vm.getOldIntrinsicRoot(afsiProtoRoot).asPtr ?? vm.asyncIteratorProto
                        let afsiPtr = try vm.allocObjectCell(inlineCap: 2, proto: afsiProto)
                        let afsiIdx = vm.pushTempRoot(.object(afsiPtr))
                        try vm.setProperty(vm.tempRoot(at: afsiIdx), atomId: afsiIterAtom, value: vm.tempRoot(at: siIdx))
                        try vm.setProperty(vm.tempRoot(at: afsiIdx), atomId: afsiNextAtom, value: vm.tempRoot(at: snIdx))
                        iterVal = vm.tempRoot(at: afsiIdx)
                    }
                    let itIdx = vm.pushTempRoot(iterVal)
                    let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: nextAtom)
                    let nfIdx = vm.pushTempRoot(nextFn)
                    let aVal: JSValue
                    let isPlain: Bool
                    if ctorIsCtor && !isDefaultArrayCtor {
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
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faA, value: vm.tempRoot(at: aIdx))
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faPlain, value: .bool(isPlain))
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faSrc, value: vm.tempRoot(at: itIdx))
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faNext, value: vm.tempRoot(at: nfIdx))
                    let dummyIdx = vm.pushTempRoot(.undefined)
                    try advanceFromAsync(vm, stIdx: stIdx, stage: 0, argIdx: dummyIdx)
                } else {
                    let arrayLike = try vm.toObjectThrowing(vm.tempRoot(at: itemsIdx))
                    let alIdx = vm.pushTempRoot(arrayLike)
                    let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: alIdx), atomId: lengthAtom)
                    let lenD = try vm.toLengthThrowing(lenVal)
                    let aVal: JSValue
                    let isPlain: Bool
                    if ctorIsCtor && !isDefaultArrayCtor {
                        var lenArg = JSValue.number(lenD)
                        aVal = try withUnsafePointer(to: &lenArg) { p in
                            try vm.constructValue(vm.tempRoot(at: mark), args: UnsafeBufferPointer(start: p, count: 1))
                        }
                        isPlain = false
                    } else {
                        if lenD > Double(UInt32.max) {
                            throw VMError.jsException("RangeError: Invalid array length")
                        }
                        aVal = try vm.allocArray(capacity: min(Int(lenD), 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        isPlain = true
                    }
                    let len = Int(min(lenD, Double(Int.max)))
                    let aIdx = vm.pushTempRoot(aVal)
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faA, value: vm.tempRoot(at: aIdx))
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faPlain, value: .bool(isPlain))
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faSrc, value: vm.tempRoot(at: alIdx))
                    try vm.setProperty(vm.tempRoot(at: stIdx), atomId: faLen, value: .number(Double(len)))
                    let dummyIdx = vm.pushTempRoot(.undefined)
                    try advanceFromAsync(vm, stIdx: stIdx, stage: 10, argIdx: dummyIdx)
                }
            } catch VMError.jsException(let msg) {
                let err = try extractPendingError(vm, msg)
                let eIdx = vm.pushTempRoot(err)
                _ = try? vm.call(vm.tempRoot(at: jIdx), thisVal: .undefined, args: [vm.tempRoot(at: eIdx)])
            }
            return vm.tempRoot(at: pIdx)
        }, name: "fromAsync", length: 1), attrs: .builtinMethod)
    }

    static func jsToLowerCase(_ s: String) -> String {
        if s.utf8.allSatisfy({ $0 < 0x80 }) {
            return s.lowercased()
        }
        let scalars = Array(s.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        for i in 0..<scalars.count {
            let sc = scalars[i]
            if sc.value == 0x03A3 { // GREEK CAPITAL LETTER SIGMA -> Final_Sigma rule
                var precededByCased = false
                var j = i - 1
                while j >= 0 {
                    let prev = scalars[j]
                    if prev.properties.isCaseIgnorable || prev.value == 0x180E {
                        j -= 1
                        continue
                    }
                    precededByCased = prev.properties.isCased
                    break
                }
                var followedByCased = false
                var k = i + 1
                while k < scalars.count {
                    let next = scalars[k]
                    if next.properties.isCaseIgnorable || next.value == 0x180E {
                        k += 1
                        continue
                    }
                    followedByCased = next.properties.isCased
                    break
                }
                out.append(UnicodeScalar((precededByCased && !followedByCased) ? 0x03C2 : 0x03C3)!)
            } else {
                out.append(contentsOf: sc.properties.lowercaseMapping.unicodeScalars)
            }
        }
        return String(out)
    }
}

private func clampIndex(_ d: Double, limit: Int) -> Int {
    if d.isNaN || d <= 0.0 { return 0 }
    if !d.isFinite || d >= Double(limit) { return limit }
    return Int(trunc(d))
}

private func safeBoundedInt(_ d: Double, min minVal: Int, max maxVal: Int) -> Int {
    if d.isNaN { return 0 }
    if !d.isFinite { return d < 0 ? minVal : maxVal }
    let t = trunc(d)
    if t <= Double(minVal) { return minVal }
    if t >= Double(maxVal) { return maxVal }
    return Int(t)
}

private func resolveRelativeIndex(_ d: Double, length: Int) -> Int {
    if d.isNaN { return 0 }
    if !d.isFinite { return d < 0 ? 0 : length }
    let t = trunc(d)
    if t < 0 {
        let shifted = Double(length) + t
        return shifted <= 0 ? 0 : Int(shifted)
    }
    return t >= Double(length) ? length : Int(t)
}

private func jsParseInt(_ input: String, radixArg: Double) -> Double {
    let trimmed = JSVM.trimJSWhitespaceStart(input)
    if trimmed.isEmpty { return .nan }
    let scalars = Array(trimmed.unicodeScalars)
    var idx = 0
    var sign = 1.0
    if scalars[idx] == "-" { sign = -1.0; idx += 1 }
    else if scalars[idx] == "+" { idx += 1 }

    var radix = Int(ch_f64_to_i32(radixArg))
    var stripPrefix = true
    if radix != 0 {
        if radix < 2 || radix > 36 { return .nan }
        if radix != 16 { stripPrefix = false }
    } else {
        radix = 10
    }
    if stripPrefix && idx + 1 < scalars.count && scalars[idx] == "0" && (scalars[idx + 1] == "x" || scalars[idx + 1] == "X") {
        radix = 16
        idx += 2
    }
    var result = 0.0
    var sawDigit = false
    while idx < scalars.count {
        let v = scalars[idx].value
        let digit: Int
        if v >= 48 && v <= 57 { digit = Int(v - 48) }
        else if v >= 97 && v <= 122 { digit = Int(v - 97) + 10 }
        else if v >= 65 && v <= 90 { digit = Int(v - 65) + 10 }
        else { break }
        if digit >= radix { break }
        sawDigit = true
        result = result * Double(radix) + Double(digit)
        idx += 1
    }
    return sawDigit ? sign * result : .nan
}

private func jsParseFloat(_ input: String) -> Double {
    let trimmed = JSVM.trimJSWhitespaceStart(input)
    if trimmed.isEmpty { return .nan }
    if trimmed.hasPrefix("Infinity") || trimmed.hasPrefix("+Infinity") { return .infinity }
    if trimmed.hasPrefix("-Infinity") { return -.infinity }
    let bytes = Array(trimmed.utf8)
    var i = 0
    if i < bytes.count && (bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-")) { i += 1 }
    var sawDigit = false
    while i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") {
        sawDigit = true; i += 1
    }
    if i < bytes.count && bytes[i] == UInt8(ascii: ".") {
        i += 1
        while i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") {
            sawDigit = true; i += 1
        }
    }
    guard sawDigit else { return .nan }
    let beforeExp = i
    if i < bytes.count && (bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E")) {
        i += 1
        if i < bytes.count && (bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-")) { i += 1 }
        var sawExpDigit = false
        while i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") {
            sawExpDigit = true; i += 1
        }
        if !sawExpDigit { i = beforeExp }
    }
    let slice = String(decoding: bytes[0..<i], as: UTF8.self)
    return Double(slice) ?? .nan
}
