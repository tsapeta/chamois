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
            if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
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

    func makePropertyDescriptorObject(for obj: JSValue, key: String) throws -> JSValue {
        guard let info = try getOwnPropertyDescriptorInfo(obj, key: key) else {
            return .undefined
        }
        switch info {
        case .data(let val, let attrs):
            let valIdx = pushTempRoot(val)
            defer { popTempRoots(to: valIdx) }
            let descPtr = try allocObjectCell(inlineCap: 4, proto: objectProto)
            let descIdx = pushTempRoot(.object(descPtr))
            try setProperty(tempRoot(at: descIdx), atomId: internAtom("value"), value: tempRoot(at: valIdx))
            try setProperty(tempRoot(at: descIdx), atomId: internAtom("writable"), value: .bool(attrs.contains(.writable)))
            try setProperty(tempRoot(at: descIdx), atomId: internAtom("enumerable"), value: .bool(attrs.contains(.enumerable)))
            try setProperty(tempRoot(at: descIdx), atomId: internAtom("configurable"), value: .bool(attrs.contains(.configurable)))
            return tempRoot(at: descIdx)
        case .accessor(let gVal, let sVal, let attrs):
            let gIdx = pushTempRoot(gVal)
            let sIdx = pushTempRoot(sVal)
            defer { popTempRoots(to: gIdx) }
            let descPtr = try allocObjectCell(inlineCap: 4, proto: objectProto)
            let descIdx = pushTempRoot(.object(descPtr))
            try setProperty(tempRoot(at: descIdx), atomId: internAtom("get"), value: tempRoot(at: gIdx))
            try setProperty(tempRoot(at: descIdx), atomId: internAtom("set"), value: tempRoot(at: sIdx))
            try setProperty(tempRoot(at: descIdx), atomId: internAtom("enumerable"), value: .bool(attrs.contains(.enumerable)))
            try setProperty(tempRoot(at: descIdx), atomId: internAtom("configurable"), value: .bool(attrs.contains(.configurable)))
            return tempRoot(at: descIdx)
        }
    }

    @discardableResult
    func definePropertyWithDescriptor(target: JSValue, key keyStr: String, desc: JSValue, throwOnReject: Bool = true) throws -> Bool {
        guard desc.isObject || desc.isClosure else {
            throw VMError.jsException("TypeError: Property description must be an object")
        }
        let mark = pushTempRoot(target)
        let descIdx = pushTempRoot(desc)
        defer { popTempRoots(to: mark) }

        let d0 = tempRoot(at: descIdx)
        let hasGet = hasPropertyIn(d0, key: "get")
        let hasSet = hasPropertyIn(d0, key: "set")
        let hasValue = hasPropertyIn(d0, key: "value")
        let hasWritable = hasPropertyIn(d0, key: "writable")
        let hasEnum = hasPropertyIn(d0, key: "enumerable")
        let hasConfig = hasPropertyIn(d0, key: "configurable")

        if (hasGet || hasSet) && (hasValue || hasWritable) {
            throw VMError.jsException("TypeError: Invalid property descriptor. Cannot both specify accessors and a value or writable attribute")
        }

        if hasGet || hasSet {
            let getter = hasGet ? try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("get")) : .undefined
            let getIdx = pushTempRoot(getter)
            let setter = hasSet ? try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("set")) : .undefined
            let setIdx = pushTempRoot(setter)
            let gNow = tempRoot(at: getIdx)
            let sNow = tempRoot(at: setIdx)
            if hasGet && !gNow.isUndefined && !gNow.isClosure && !isNativeFunction(gNow) {
                throw VMError.jsException("TypeError: Getter must be a function")
            }
            if hasSet && !sNow.isUndefined && !sNow.isClosure && !isNativeFunction(sNow) {
                throw VMError.jsException("TypeError: Setter must be a function")
            }
            let dNow = tempRoot(at: descIdx)
            let reqEnum = hasEnum ? isTruthy(try getPropertyThrowing(dNow, atomId: internAtom("enumerable"))) : nil
            let reqConfig = hasConfig ? isTruthy(try getPropertyThrowing(dNow, atomId: internAtom("configurable"))) : nil
            let curTarget = tempRoot(at: mark)
            let existingAttrs = getOwnPropertyAttrs(curTarget, key: keyStr)
            if existingAttrs == nil && !isObjectExtensible(curTarget) {
                if throwOnReject {
                    throw VMError.jsException("TypeError: Cannot define property \(keyStr), object is not extensible")
                }
                return false
            }
            if let cur = existingAttrs, !cur.contains(.configurable) {
                if throwOnReject {
                    throw VMError.jsException("TypeError: Cannot redefine property: \(keyStr)")
                }
                return false
            }
            var a: PropAttrs = existingAttrs ?? []
            if let reqEnum { if reqEnum { a.insert(.enumerable) } else { a.remove(.enumerable) } }
            if let reqConfig { if reqConfig { a.insert(.configurable) } else { a.remove(.configurable) } }
            try defineJSAccessor(
                on: tempRoot(at: mark),
                name: keyStr,
                getter: hasGet ? tempRoot(at: getIdx) : nil,
                setter: hasSet ? tempRoot(at: setIdx) : nil,
                mergeExisting: existingAttrs != nil,
                attrs: a
            )
            return true
        }

        let newVal: JSValue? = hasValue ? try getPropertyThrowing(tempRoot(at: descIdx), atomId: internAtom("value")) : nil
        let newValIdx = newVal.map { pushTempRoot($0) }
        let dNow = tempRoot(at: descIdx)
        let reqWritable = hasWritable ? isTruthy(try getPropertyThrowing(dNow, atomId: internAtom("writable"))) : nil
        let reqEnum = hasEnum ? isTruthy(try getPropertyThrowing(dNow, atomId: internAtom("enumerable"))) : nil
        let reqConfig = hasConfig ? isTruthy(try getPropertyThrowing(dNow, atomId: internAtom("configurable"))) : nil

        let curTarget = tempRoot(at: mark)
        let existingAttrs = getOwnPropertyAttrs(curTarget, key: keyStr)
        let finalAttrs: PropAttrs
        if let cur = existingAttrs {
            if !cur.contains(.configurable) {
                if reqConfig == true {
                    if throwOnReject { throw VMError.jsException("TypeError: Cannot redefine property: \(keyStr)") }
                    return false
                }
                if let reqEnum, reqEnum != cur.contains(.enumerable) {
                    if throwOnReject { throw VMError.jsException("TypeError: Cannot redefine property: \(keyStr)") }
                    return false
                }
                if !cur.contains(.writable) {
                    if reqWritable == true {
                        if throwOnReject { throw VMError.jsException("TypeError: Cannot redefine property: \(keyStr)") }
                        return false
                    }
                    if let newValIdx {
                        if case .data(let curVal, _) = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: keyStr) {
                            if !sameValue(curVal, tempRoot(at: newValIdx)) {
                                if throwOnReject { throw VMError.jsException("TypeError: Cannot redefine property: \(keyStr)") }
                                return false
                            }
                        }
                    }
                }
            }
            var a = cur
            if let reqWritable { if reqWritable { a.insert(.writable) } else { a.remove(.writable) } }
            if let reqEnum { if reqEnum { a.insert(.enumerable) } else { a.remove(.enumerable) } }
            if let reqConfig { if reqConfig { a.insert(.configurable) } else { a.remove(.configurable) } }
            finalAttrs = a
        } else {
            if !isObjectExtensible(curTarget) {
                if throwOnReject {
                    throw VMError.jsException("TypeError: Cannot define property \(keyStr), object is not extensible")
                }
                return false
            }
            var a: PropAttrs = []
            if reqWritable == true { a.insert(.writable) }
            if reqEnum == true { a.insert(.enumerable) }
            if reqConfig == true { a.insert(.configurable) }
            finalAttrs = a
        }
        let writeVal: JSValue? = newValIdx != nil ? tempRoot(at: newValIdx!) : (existingAttrs == nil ? .undefined : nil)
        try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(keyStr), value: writeVal, attrs: finalAttrs)
        return true
    }

    func definePropertiesOnObject(_ target: JSValue, properties: JSValue) throws {
        guard !properties.isUndefined && !properties.isNull else {
            throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
        }
        let mark = pushTempRoot(target)
        let propsIdx = pushTempRoot(properties)
        defer { popTempRoots(to: mark) }

        let keysArr = try ownPropertyNamesArray(tempRoot(at: propsIdx), onlyEnumerable: true)
        let keysIdx = pushTempRoot(keysArr)
        let symArr = try ownPropertySymbolsArray(tempRoot(at: propsIdx))
        let symsIdx = pushTempRoot(symArr)

        var allKeys: [String] = []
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
            try definePropertyWithDescriptor(target: tempRoot(at: mark), key: k, desc: tempRoot(at: dIdx))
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
        if let sid = collectionIdOf(tempRoot(at: mark)), let sb = setBackings[sid] {
            let iterFn = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom(JSVM.symIterator))
            let defaultIter = getProperty(.object(setProto), atomId: internAtom(JSVM.symIterator))
            if iterFn.isUndefined || iterFn == defaultIter {
                let count = sb.liveCount
                let out = try allocArray(capacity: count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let outIdx = pushTempRoot(out)
                if count > 0, let curSb = setBackings[sid] {
                    // Bulk-pack live entries directly into the pre-allocated ChSmallValueArrayCell
                    syncFromC()
                    var writeIdx = 0
                    for i in 0..<curSb.entries.count {
                        // Reload backing in case GC relocated entries
                        guard let liveSb = setBackings[sid], i < liveSb.entries.count else { break }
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
            let defaultIter = getProperty(.object(arrayProto), atomId: internAtom(JSVM.symIterator))
            if iterFn.isUndefined || iterFn == defaultIter {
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
        try installReflectBuiltin()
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

        try defineBuiltin(objCtor, name: "fromEntries", value: try registerNativeFunction({ vm, _, args in
            guard let iter = args.first, !iter.isUndefined && !iter.isNull else {
                throw VMError.jsException("TypeError: Object.fromEntries requires an iterable")
            }
            let entries = try vm.collectIterableToArray(iter)
            let mark = vm.pushTempRoot(entries)
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            defer { vm.popTempRoots(to: mark) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            for i in 0..<len {
                let entry = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                guard entry.isObject || entry.isClosure else {
                    throw VMError.jsException("TypeError: Iterator value is not an entry object")
                }
                let eIdx = vm.pushTempRoot(entry)
                let kVal = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("0"))
                let kIdx = vm.pushTempRoot(kVal)
                let vVal = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("1"))
                let vIdx = vm.pushTempRoot(vVal)
                let keyStr = try vm.toPropertyKey(vm.tempRoot(at: kIdx))
                try vm.defineOwnProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom(keyStr), value: vm.tempRoot(at: vIdx), attrs: .defaultData)
                vm.popTempRoots(to: eIdx)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "fromEntries", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "hasOwn", value: try registerNativeFunction({ vm, _, args in
            guard let obj = args.first, !obj.isUndefined && !obj.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let key = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            return .bool(vm.hasOwnProperty(vm.tempRoot(at: mark), key: key))
        }, name: "hasOwn", length: 2), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "groupBy", value: try registerNativeFunction({ vm, _, args in
            guard args.count >= 2, !args[0].isUndefined && !args[0].isNull else {
                throw VMError.jsException("TypeError: Object.groupBy requires an iterable and a callback")
            }
            let cb = args[1]
            guard cb.isClosure || vm.isNativeFunction(cb) else {
                throw VMError.jsException("TypeError: Object.groupBy callback is not a function")
            }
            let cbIdx = vm.pushTempRoot(cb)
            let items = try vm.collectIterableToArray(args[0])
            let itemsIdx = vm.pushTempRoot(items)
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            defer { vm.popTempRoots(to: cbIdx) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: itemsIdx))
            for i in 0..<len {
                let item = vm.getIndexedElement(vm.tempRoot(at: itemsIdx), index: i)
                let itemIdx = vm.pushTempRoot(item)
                let kVal = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [vm.tempRoot(at: itemIdx), .number(Double(i))])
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
                vm.popTempRoots(to: itemIdx)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "groupBy", length: 2), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "preventExtensions", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            if arg.isObject || arg.isClosure { vm.preventObjectExtensions(arg) }
            return arg
        }, name: "preventExtensions", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "isExtensible", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            return .bool(vm.isObjectExtensible(arg))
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
            return .bool(vm.isObjectSealed(arg))
        }, name: "isSealed", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "freeze", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            if arg.isObject || arg.isClosure {
                let mark = vm.pushTempRoot(arg)
                defer { vm.popTempRoots(to: mark) }
                try vm.freezeObject(arg)
                return vm.tempRoot(at: mark)
            }
            return arg
        }, name: "freeze", length: 1), attrs: .builtinMethod)

        try defineBuiltin(objCtor, name: "isFrozen", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            return .bool(vm.isObjectFrozen(arg))
        }, name: "isFrozen", length: 1), attrs: .builtinMethod)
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
            guard target.isClosure || vm.isNativeFunction(target) else {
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
            var callArgs: [JSValue] = []
            callArgs.reserveCapacity(min(len, 4096))
            for i in 0..<len {
                let v = try vm.getPropertyThrowing(vm.tempRoot(at: listIdx), atomId: vm.internAtom(String(i)))
                callArgs.append(v)
            }
            return try vm.call(vm.tempRoot(at: mark), thisVal: vm.tempRoot(at: thisIdx), args: callArgs)
        }, name: "apply", length: 3), attrs: .builtinMethod)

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
            let inst = try argVals.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.tempRoot(at: mark), args: buf)
            }
            let nt = vm.tempRoot(at: ntIdx)
            if nt != vm.tempRoot(at: mark) && inst.isObject {
                let instIdx = vm.pushTempRoot(inst)
                let ntProto = try vm.getPropertyThrowing(nt, atomId: vm.internAtom("prototype"))
                if ntProto.isObject {
                    _ = vm.setProtoChecked(vm.tempRoot(at: instIdx), ntProto)
                }
                return vm.tempRoot(at: instIdx)
            }
            return inst
        }, name: "construct", length: 2), attrs: .builtinMethod)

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
            let ok = try vm.definePropertyWithDescriptor(
                target: vm.tempRoot(at: mark),
                key: keyStr,
                desc: vm.tempRoot(at: descIdx),
                throwOnReject: false
            )
            return .bool(ok)
        }, name: "defineProperty", length: 3), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "deleteProperty", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.deleteProperty called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            return .bool(vm.deleteProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr)))
        }, name: "deleteProperty", length: 2), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "get", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.get called on non-object")
            }
            let receiver = args.count > 2 ? args[2] : target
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
            return vm.getPrototypeOfValue(target)
        }, name: "getPrototypeOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "has", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.has called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            return .bool(vm.hasPropertyIn(vm.tempRoot(at: mark), key: keyStr))
        }, name: "has", length: 2), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "isExtensible", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.isExtensible called on non-object")
            }
            return .bool(vm.isObjectExtensible(target))
        }, name: "isExtensible", length: 1), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "ownKeys", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.ownKeys called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: mark) }
            let names = try vm.ownPropertyNamesArray(target, onlyEnumerable: false)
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
            vm.preventObjectExtensions(target)
            return .bool(true)
        }, name: "preventExtensions", length: 1), attrs: .builtinMethod)

        try defineBuiltin(reflectObj, name: "set", value: try registerNativeFunction({ vm, _, args in
            let target = args.count > 0 ? args[0] : .undefined
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Reflect.set called on non-object")
            }
            let val = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(target)
            let valIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: mark) }
            let keyStr = args.count > 1 ? try vm.toPropertyKey(args[1]) : "undefined"
            let curTarget = vm.tempRoot(at: mark)
            if let existing = vm.getOwnPropertyAttrs(curTarget, key: keyStr) {
                if !existing.contains(.writable) {
                    if let p = curTarget.asPtr, vm.lookupOwnAccessor(p, atomId: vm.internAtom(keyStr)) == nil {
                        return .bool(false)
                    }
                }
            } else if !vm.isObjectExtensible(curTarget) {
                return .bool(false)
            }
            do {
                try vm.setProperty(curTarget, atomId: vm.internAtom(keyStr), value: vm.tempRoot(at: valIdx), strict: true)
                return .bool(true)
            } catch VMError.jsException(let msg) where msg.hasPrefix("TypeError: Cannot assign") || msg.hasPrefix("TypeError: Cannot set property") || msg.hasPrefix("TypeError: Cannot add property") {
                return .bool(false)
            }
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
            return .bool(vm.setProtoChecked(target, proto))
        }, name: "setPrototypeOf", length: 2), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "Reflect", value: reflectObj, attrs: .builtinMethod)
    }

    // MARK: - Extended Array Methods

    private func installExtraArrayBuiltins() throws {
        let arrCtor = getGlobal("Array")
        let arrProtoVal = JSValue.object(arrayProto)

        try defineBuiltin(arrCtor, name: "of", value: try registerNativeFunction({ vm, _, args in
            let mark = vm.tempRoots.count
            var roots: [Int] = []
            for a in args { roots.append(vm.pushTempRoot(a)) }
            let out = try vm.allocArray(capacity: max(args.count, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            defer { vm.popTempRoots(to: mark) }
            for r in roots {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: r))
            }
            return vm.tempRoot(at: outIdx)
        }, name: "of", length: 0), attrs: .builtinMethod)

        try defineBuiltin(arrCtor, name: "from", value: try registerNativeFunction({ vm, _, args in
            guard let itemsArg = args.first, !itemsArg.isUndefined && !itemsArg.isNull else {
                throw VMError.jsException("TypeError: Array.from requires an array-like or iterable object")
            }
            let mapFn = args.count > 1 ? args[1] : .undefined
            if !mapFn.isUndefined && !mapFn.isClosure && !vm.isNativeFunction(mapFn) {
                throw VMError.jsException("TypeError: Array.from mapFn is not a function")
            }
            let mark = vm.pushTempRoot(itemsArg)
            let mapIdx = vm.pushTempRoot(mapFn)
            let thisIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let collected = try vm.collectIterableToArray(vm.tempRoot(at: mark))
            if vm.tempRoot(at: mapIdx).isUndefined { return collected }
            let colIdx = vm.pushTempRoot(collected)
            let len = vm.getArrayLikeLength(collected)
            let out = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            for i in 0..<len {
                let el = vm.getIndexedElement(vm.tempRoot(at: colIdx), index: i)
                let mapped = try vm.call(vm.tempRoot(at: mapIdx), thisVal: vm.tempRoot(at: thisIdx), args: [el, .number(Double(i))])
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: mapped)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "from", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "at", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let rel = extraBoundedInt(idxD, min: -len - 1, max: len)
            let k = rel >= 0 ? rel : len + rel
            guard k >= 0 && k < len else { return .undefined }
            return vm.getIndexedElement(vm.tempRoot(at: mark), index: k)
        }, name: "at", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "find", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: predicate is not a function")
            }
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let eIdx = vm.pushTempRoot(elem)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: eIdx), .number(Double(i)), vm.tempRoot(at: mark)])
                let curElem = vm.tempRoot(at: eIdx)
                vm.popTempRoots(to: eIdx)
                if vm.isTruthy(res) { return curElem }
            }
            return .undefined
        }, name: "find", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "findIndex", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: predicate is not a function")
            }
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isTruthy(res) { return .number(Double(i)) }
            }
            return .number(-1)
        }, name: "findIndex", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "findLast", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: predicate is not a function")
            }
            for i in stride(from: len - 1, through: 0, by: -1) {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let eIdx = vm.pushTempRoot(elem)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: eIdx), .number(Double(i)), vm.tempRoot(at: mark)])
                let curElem = vm.tempRoot(at: eIdx)
                vm.popTempRoots(to: eIdx)
                if vm.isTruthy(res) { return curElem }
            }
            return .undefined
        }, name: "findLast", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "findLastIndex", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: predicate is not a function")
            }
            for i in stride(from: len - 1, through: 0, by: -1) {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let res = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isTruthy(res) { return .number(Double(i)) }
            }
            return .number(-1)
        }, name: "findLastIndex", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "lastIndexOf", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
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
            if from > 65_536 && !vm.isProxyValue(curTarget) {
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
            var i = min(from, Int64(1 << 20))
            while i >= 0 {
                if try vm.hasIndexedElement(vm.tempRoot(at: mark), index: i) {
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: i)
                    if vm.strictEqual(elem, sIdx >= 0 ? vm.tempRoot(at: sIdx) : search) { return .number(Double(i)) }
                }
                i -= 1
            }
            return .number(-1)
        }, name: "lastIndexOf", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "reduceRight", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let initIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len64 = try vm.getArrayLikeLength64Throwing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: Array.prototype.reduceRight callback is not a function")
            }
            var hasAcc = initIdx >= 0
            let accIdx = vm.pushTempRoot(hasAcc ? vm.tempRoot(at: initIdx) : .undefined)
            if len64 > 65_536 && !vm.isProxyValue(vm.tempRoot(at: mark)) {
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
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let dArgIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let depth: Int
            if dArgIdx < 0 || vm.tempRoot(at: dArgIdx).isUndefined {
                depth = 1
            } else {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: dArgIdx))
                depth = extraBoundedInt(d, min: 0, max: 64)
            }
            let out = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            func flattenInto(_ srcIdx: Int, depth curDepth: Int) throws {
                let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: srcIdx))
                for i in 0..<len {
                    if !(try vm.hasIndexedElement(vm.tempRoot(at: srcIdx), index: Int64(i))) { continue }
                    let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: srcIdx), index: Int64(i))
                    if curDepth > 0 && vm.isArrayValue(elem) {
                        let subIdx = vm.pushTempRoot(elem)
                        try flattenInto(subIdx, depth: curDepth - 1)
                        vm.popTempRoots(to: subIdx)
                    } else {
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: elem)
                    }
                }
            }
            try flattenInto(mark, depth: depth)
            return vm.tempRoot(at: outIdx)
        }, name: "flat", length: 0), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "flatMap", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            guard cbIdx >= 0, (vm.tempRoot(at: cbIdx).isClosure || vm.isNativeFunction(vm.tempRoot(at: cbIdx))) else {
                throw VMError.jsException("TypeError: flatMap callback is not a function")
            }
            let out = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            for i in 0..<len {
                if !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(i))) { continue }
                let elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(i))
                let mapped = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [elem, .number(Double(i)), vm.tempRoot(at: mark)])
                if vm.isArrayValue(mapped) {
                    let mIdx = vm.pushTempRoot(mapped)
                    let mLen = vm.getArrayLikeLength(mapped)
                    for j in 0..<mLen {
                        if !(try vm.hasIndexedElement(vm.tempRoot(at: mIdx), index: Int64(j))) { continue }
                        let sub = try vm.getIndexedElementThrowing(vm.tempRoot(at: mIdx), index: Int64(j))
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: sub)
                    }
                    vm.popTempRoots(to: mIdx)
                } else {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: mapped)
                }
            }
            return vm.tempRoot(at: outIdx)
        }, name: "flatMap", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "fill", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let valIdx = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let sIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let eIdx = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            let startD = sIdx >= 0 && !vm.tempRoot(at: sIdx).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: sIdx)) : 0.0
            let endD = eIdx >= 0 && !vm.tempRoot(at: eIdx).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: eIdx)) : Double(len)
            let s = extraResolveRelativeIndex(startD, length: len)
            let e = extraResolveRelativeIndex(endD, length: len)
            for i in s..<max(s, e) {
                let curTarget = vm.tempRoot(at: mark)
                let curVal = vm.tempRoot(at: valIdx)
                if vm.isArrayValue(curTarget) {
                    vm.syncToC()
                    let st = vm.statePtr.pointee.ops.setElem(vm.statePtr, curTarget.raw, JSValue.number(Double(i)).raw, curVal.raw)
                    vm.syncFromC()
                    if st == CH_DISPATCH_OOM { throw HeapError.outOfMemory }
                    if st == CH_DISPATCH_THROW { throw VMError.jsException("TypeError: Cannot assign to array element") }
                } else {
                    try vm.setProperty(curTarget, atomId: vm.internAtom(String(i)), value: curVal, strict: true)
                }
            }
            return vm.tempRoot(at: mark)
        }, name: "fill", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "copyWithin", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            let a2 = args.count > 2 ? vm.pushTempRoot(args[2]) : -1
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            let to = extraResolveRelativeIndex(a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0, length: len)
            let from = extraResolveRelativeIndex(a1 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : 0.0, length: len)
            let final = extraResolveRelativeIndex(a2 >= 0 && !vm.tempRoot(at: a2).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a2)) : Double(len), length: len)
            let count = min(final - from, len - to)
            if count <= 0 { return vm.tempRoot(at: mark) }
            var copiedRoots: [Int] = []
            copiedRoots.reserveCapacity(count)
            for i in 0..<count {
                copiedRoots.append(vm.pushTempRoot(vm.getIndexedElement(vm.tempRoot(at: mark), index: from + i)))
            }
            for i in 0..<count {
                let curTarget = vm.tempRoot(at: mark)
                let v = vm.tempRoot(at: copiedRoots[i])
                if vm.isArrayValue(curTarget) {
                    vm.syncToC()
                    let st = vm.statePtr.pointee.ops.setElem(vm.statePtr, curTarget.raw, JSValue.number(Double(to + i)).raw, v.raw)
                    vm.syncFromC()
                    if st == CH_DISPATCH_OOM { throw HeapError.outOfMemory }
                } else {
                    try vm.setProperty(curTarget, atomId: vm.internAtom(String(to + i)), value: v, strict: true)
                }
            }
            return vm.tempRoot(at: mark)
        }, name: "copyWithin", length: 2), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "shift", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            if len == 0 {
                if !vm.isArrayValue(vm.tempRoot(at: mark)) {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(0), strict: true)
                }
                return .undefined
            }
            let first = vm.getIndexedElement(vm.tempRoot(at: mark), index: 0)
            let firstIdx = vm.pushTempRoot(first)
            if vm.isArrayValue(vm.tempRoot(at: mark)), let ptr = vm.tempRoot(at: mark).asPtr {
                let ac = vm.heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self)
                if ac.pointee.storage != 0 {
                    let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
                    if ac.pointee.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                        let da = vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChDoubleArrayCell.self)
                        let elems = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                        for i in 1..<len { elems[i - 1] = elems[i] }
                        da.pointee.len = UInt32(len - 1)
                    } else {
                        let sa = vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                        let elems = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                        for i in 1..<len { elems[i - 1] = elems[i] }
                        sa.pointee.len = UInt32(len - 1)
                    }
                }
                ac.pointee.header.extra = UInt32(len - 1)
            } else {
                for i in 1..<len {
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i)))
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i - 1)), value: v, strict: true)
                }
                _ = vm.deleteProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(len - 1)))
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(Double(len - 1)), strict: true)
            }
            return vm.tempRoot(at: firstIdx)
        }, name: "shift", length: 0), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "unshift", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let rawLen = try vm.getArrayLikeRawLength(vm.tempRoot(at: mark))
            let addCount = args.count
            if addCount > 0 && rawLen + Double(addCount) > 9007199254740991.0 {
                throw VMError.jsException("TypeError: Invalid array length")
            }
            if addCount == 0 {
                if !vm.isArrayValue(vm.tempRoot(at: mark)) {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(rawLen), strict: true)
                }
                return .number(rawLen)
            }
            if rawLen > 65536.0 || vm.isSparseArray(vm.tempRoot(at: mark)) {
                throw VMError.jsException("RangeError: Invalid array length")
            }
            let len = Int(rawLen)
            let newLen = len + addCount
            var oldRoots: [Int] = []
            oldRoots.reserveCapacity(len)
            for i in 0..<len {
                oldRoots.append(vm.pushTempRoot(vm.getIndexedElement(vm.tempRoot(at: mark), index: i)))
            }
            if vm.isArrayValue(vm.tempRoot(at: mark)) {
                // Resize by pushing addCount undefined slots, then writing in place
                for _ in 0..<addCount {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: .undefined)
                }
                for i in 0..<addCount {
                    vm.syncToC()
                    _ = vm.statePtr.pointee.ops.setElem(vm.statePtr, vm.tempRoot(at: mark).raw, JSValue.number(Double(i)).raw, vm.tempRoot(at: argRoots[i]).raw)
                    vm.syncFromC()
                }
                for i in 0..<len {
                    vm.syncToC()
                    _ = vm.statePtr.pointee.ops.setElem(vm.statePtr, vm.tempRoot(at: mark).raw, JSValue.number(Double(addCount + i)).raw, vm.tempRoot(at: oldRoots[i]).raw)
                    vm.syncFromC()
                }
            } else {
                for i in stride(from: len - 1, through: 0, by: -1) {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i + addCount)), value: vm.tempRoot(at: oldRoots[i]), strict: true)
                }
                for i in 0..<addCount {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i)), value: vm.tempRoot(at: argRoots[i]), strict: true)
                }
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(Double(newLen)), strict: true)
            }
            return .number(Double(newLen))
        }, name: "unshift", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "splice", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let rawLen = try vm.getArrayLikeRawLength(vm.tempRoot(at: mark))
            let insertCount = max(0, args.count - 2)
            let startD = args.isEmpty ? 0.0 : try vm.toNumberThrowing(vm.tempRoot(at: argRoots[0]))
            let actualStartD: Double
            if startD.isNaN { actualStartD = 0.0 }
            else if !startD.isFinite { actualStartD = startD < 0 ? 0.0 : rawLen }
            else {
                let t = trunc(startD)
                actualStartD = t < 0 ? max(rawLen + t, 0.0) : min(t, rawLen)
            }
            let actualDeleteD: Double
            if args.isEmpty {
                actualDeleteD = 0.0
            } else if args.count == 1 {
                actualDeleteD = rawLen - actualStartD
            } else {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: argRoots[1]))
                actualDeleteD = d.isNaN || d <= 0.0 ? 0.0 : min(d.isFinite ? trunc(d) : rawLen - actualStartD, rawLen - actualStartD)
            }
            if rawLen - actualDeleteD + Double(insertCount) > 9007199254740991.0 {
                throw VMError.jsException("TypeError: Invalid array length")
            }
            if rawLen > 65536.0 || vm.isSparseArray(vm.tempRoot(at: mark)) {
                throw VMError.jsException("RangeError: Invalid array length")
            }
            let len = Int(rawLen)
            let start = Int(actualStartD)
            let deleteCount = Int(actualDeleteD)
            let deleted = try vm.allocArray(capacity: min(deleteCount, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let delIdx = vm.pushTempRoot(deleted)
            for i in 0..<deleteCount {
                let el = vm.getIndexedElement(vm.tempRoot(at: mark), index: start + i)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: delIdx), element: el)
            }
            let tailCount = max(0, len - (start + deleteCount))
            var tailRoots: [Int] = []
            tailRoots.reserveCapacity(tailCount)
            for i in 0..<tailCount {
                tailRoots.append(vm.pushTempRoot(vm.getIndexedElement(vm.tempRoot(at: mark), index: start + deleteCount + i)))
            }
            let newLen = len - deleteCount + insertCount
            if vm.isArrayValue(vm.tempRoot(at: mark)) {
                while vm.getArrayLikeLength(vm.tempRoot(at: mark)) < newLen {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: .undefined)
                }
                for i in 0..<insertCount {
                    vm.syncToC()
                    _ = vm.statePtr.pointee.ops.setElem(vm.statePtr, vm.tempRoot(at: mark).raw, JSValue.number(Double(start + i)).raw, vm.tempRoot(at: argRoots[2 + i]).raw)
                    vm.syncFromC()
                }
                for i in 0..<tailCount {
                    vm.syncToC()
                    _ = vm.statePtr.pointee.ops.setElem(vm.statePtr, vm.tempRoot(at: mark).raw, JSValue.number(Double(start + insertCount + i)).raw, vm.tempRoot(at: tailRoots[i]).raw)
                    vm.syncFromC()
                }
                if let ptr = vm.tempRoot(at: mark).asPtr {
                    let ac = vm.heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self)
                    ac.pointee.header.extra = UInt32(newLen)
                    if ac.pointee.storage != 0 {
                        let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
                        if ac.pointee.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                            vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChDoubleArrayCell.self).pointee.len = UInt32(newLen)
                        } else {
                            vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self).pointee.len = UInt32(newLen)
                        }
                    }
                }
            } else {
                for i in 0..<insertCount {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(start + i)), value: vm.tempRoot(at: argRoots[2 + i]), strict: true)
                }
                for i in 0..<tailCount {
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(start + insertCount + i)), value: vm.tempRoot(at: tailRoots[i]), strict: true)
                }
                if newLen < len {
                    for i in newLen..<len {
                        _ = vm.deleteProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i)))
                    }
                }
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(Double(newLen)), strict: true)
            }
            return vm.tempRoot(at: delIdx)
        }, name: "splice", length: 2), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "sort", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let cmp = args.count > 0 ? args[0] : .undefined
            if !cmp.isUndefined && !cmp.isClosure && !vm.isNativeFunction(cmp) {
                throw VMError.jsException("TypeError: The comparison function must be either a function or undefined")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cmpIdx = vm.pushTempRoot(cmp)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            if len <= 1 { return vm.tempRoot(at: mark) }
            var elemRoots: [Int] = []
            elemRoots.reserveCapacity(len)
            for i in 0..<len {
                elemRoots.append(vm.pushTempRoot(vm.getIndexedElement(vm.tempRoot(at: mark), index: i)))
            }
            // Stable merge sort on rooted indices (ES2019 requires stable sort!)
            func compareIndices(_ aIdx: Int, _ bIdx: Int) throws -> Bool {
                let a = vm.tempRoot(at: aIdx)
                let b = vm.tempRoot(at: bIdx)
                if a.isUndefined && b.isUndefined { return false }
                if a.isUndefined { return false }
                if b.isUndefined { return true }
                let cmpFn = vm.tempRoot(at: cmpIdx)
                if !cmpFn.isUndefined {
                    let res = try vm.call(cmpFn, thisVal: .undefined, args: [a, b])
                    let n = try vm.toNumberThrowing(res)
                    return !n.isNaN && n < 0.0
                }
                let sa = try vm.toJSString(a)
                let sb = try vm.toJSString(vm.tempRoot(at: bIdx))
                return sa.utf16.lexicographicallyPrecedes(sb.utf16)
            }
            func mergeSort(_ arr: [Int]) throws -> [Int] {
                if arr.count <= 1 { return arr }
                let mid = arr.count / 2
                let left = try mergeSort(Array(arr[0..<mid]))
                let right = try mergeSort(Array(arr[mid..<arr.count]))
                var merged: [Int] = []
                merged.reserveCapacity(arr.count)
                var li = 0, ri = 0
                while li < left.count && ri < right.count {
                    if try compareIndices(right[ri], left[li]) {
                        merged.append(right[ri]); ri += 1
                    } else {
                        merged.append(left[li]); li += 1
                    }
                }
                while li < left.count { merged.append(left[li]); li += 1 }
                while ri < right.count { merged.append(right[ri]); ri += 1 }
                return merged
            }
            let sorted = try mergeSort(elemRoots)
            for i in 0..<len {
                let curTarget = vm.tempRoot(at: mark)
                let v = vm.tempRoot(at: sorted[i])
                if vm.isArrayValue(curTarget) {
                    vm.syncToC()
                    _ = vm.statePtr.pointee.ops.setElem(vm.statePtr, curTarget.raw, JSValue.number(Double(i)).raw, v.raw)
                    vm.syncFromC()
                } else {
                    try vm.setProperty(curTarget, atomId: vm.internAtom(String(i)), value: v, strict: true)
                }
            }
            return vm.tempRoot(at: mark)
        }, name: "sort", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "toReversed", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            let out = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            for i in stride(from: len - 1, through: 0, by: -1) {
                let el = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: el)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "toReversed", length: 0), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "toSorted", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let cmp = args.count > 0 ? args[0] : .undefined
            if !cmp.isUndefined && !cmp.isClosure && !vm.isNativeFunction(cmp) {
                throw VMError.jsException("TypeError: The comparison function must be either a function or undefined")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cmpIdx = vm.pushTempRoot(cmp)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            let copy = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let copyIdx = vm.pushTempRoot(copy)
            for i in 0..<len {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: copyIdx), element: vm.getIndexedElement(vm.tempRoot(at: mark), index: i))
            }
            let sortFn = vm.getProperty(.object(vm.arrayProto), atomId: vm.internAtom("sort"))
            let curCmp = vm.tempRoot(at: cmpIdx)
            return try vm.call(sortFn, thisVal: vm.tempRoot(at: copyIdx), args: curCmp.isUndefined ? [] : [curCmp])
        }, name: "toSorted", length: 1), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "toSpliced", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            let copy = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let copyIdx = vm.pushTempRoot(copy)
            for i in 0..<len {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: copyIdx), element: vm.getIndexedElement(vm.tempRoot(at: mark), index: i))
            }
            let spliceFn = vm.getProperty(.object(vm.arrayProto), atomId: vm.internAtom("splice"))
            let spliceArgs = argRoots.map { vm.tempRoot(at: $0) }
            _ = try vm.call(spliceFn, thisVal: vm.tempRoot(at: copyIdx), args: spliceArgs)
            return vm.tempRoot(at: copyIdx)
        }, name: "toSpliced", length: 2), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "with", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let rel = extraBoundedInt(idxD, min: -len - 1, max: len)
            let actualIdx = rel >= 0 ? rel : len + rel
            guard actualIdx >= 0 && actualIdx < len else {
                throw VMError.jsException("RangeError: Invalid index")
            }
            let out = try vm.allocArray(capacity: min(len, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(out)
            for i in 0..<len {
                let el = (i == actualIdx) ? vm.tempRoot(at: a1) : vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: el)
            }
            return vm.tempRoot(at: outIdx)
        }, name: "with", length: 2), attrs: .builtinMethod)

        try defineBuiltin(arrProtoVal, name: "toLocaleString", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let len = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mark))
            var parts: [String] = []
            parts.reserveCapacity(min(len, 4096))
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                if elem.isNull || elem.isUndefined {
                    parts.append("")
                } else {
                    let eIdx = vm.pushTempRoot(elem)
                    let fn = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom("toLocaleString"))
                    let res = try vm.call(fn, thisVal: vm.tempRoot(at: eIdx), args: [])
                    parts.append(try vm.toJSString(res))
                    vm.popTempRoots(to: eIdx)
                }
            }
            return try vm.allocString(parts.joined(separator: ","))
        }, name: "toLocaleString", length: 0), attrs: .builtinMethod)

        // Array iterators: keys(), values(), entries(), [Symbol.iterator]
        func makeArrayIterator(_ vm: JSVM, target: JSValue, kind: Int) throws -> JSValue {
            // kind: 0 = keys, 1 = values, 2 = entries
            let arrRoot = vm.pinRoot(target)
            var idx = 0
            let iterObjPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let iterIdx = vm.pushTempRoot(.object(iterObjPtr))
            defer { vm.popTempRoots(to: iterIdx) }
            let nextFn = try vm.registerNativeFunction({ vm2, _, _ in
                let arr = vm2.getRoot(arrRoot)
                let len = vm2.getArrayLikeLength(arr)
                let resPtr = try vm2.allocObjectCell(inlineCap: 4, proto: vm2.objectProto)
                let resIdx = vm2.pushTempRoot(.object(resPtr))
                defer { vm2.popTempRoots(to: resIdx) }
                if idx >= len {
                    try vm2.setProperty(vm2.tempRoot(at: resIdx), atomId: vm2.internAtom("value"), value: .undefined)
                    try vm2.setProperty(vm2.tempRoot(at: resIdx), atomId: vm2.internAtom("done"), value: .bool(true))
                    return vm2.tempRoot(at: resIdx)
                }
                let curIdx = idx
                idx += 1
                let val: JSValue
                if kind == 0 {
                    val = .number(Double(curIdx))
                } else if kind == 1 {
                    val = vm2.getIndexedElement(vm2.getRoot(arrRoot), index: curIdx)
                } else {
                    let el = vm2.getIndexedElement(vm2.getRoot(arrRoot), index: curIdx)
                    let elIdx = vm2.pushTempRoot(el)
                    let pair = try vm2.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let pIdx = vm2.pushTempRoot(pair)
                    try vm2.arrayPush(arrayVal: vm2.tempRoot(at: pIdx), element: .number(Double(curIdx)))
                    try vm2.arrayPush(arrayVal: vm2.tempRoot(at: pIdx), element: vm2.tempRoot(at: elIdx))
                    val = vm2.tempRoot(at: pIdx)
                    vm2.popTempRoots(to: elIdx)
                }
                try vm2.setProperty(vm2.tempRoot(at: resIdx), atomId: vm2.internAtom("value"), value: val)
                try vm2.setProperty(vm2.tempRoot(at: resIdx), atomId: vm2.internAtom("done"), value: .bool(false))
                return vm2.tempRoot(at: resIdx)
            }, name: "next", length: 0)
            try vm.defineBuiltin(vm.tempRoot(at: iterIdx), name: "next", value: nextFn, attrs: .builtinMethod)
            try vm.defineBuiltin(vm.tempRoot(at: iterIdx), name: JSVM.symIterator, value: try vm.registerNativeFunction({ _, thisV, _ in thisV }, name: "[Symbol.iterator]", length: 0), attrs: .builtinMethod)
            return vm.tempRoot(at: iterIdx)
        }

        let keysFn = try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            return try makeArrayIterator(vm, target: thisVal, kind: 0)
        }, name: "keys", length: 0)
        let valuesFn = try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            return try makeArrayIterator(vm, target: thisVal, kind: 1)
        }, name: "values", length: 0)
        let entriesFn = try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: Cannot convert undefined or null to object") }
            return try makeArrayIterator(vm, target: thisVal, kind: 2)
        }, name: "entries", length: 0)
        try defineBuiltin(arrProtoVal, name: "keys", value: keysFn, attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "values", value: valuesFn, attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: "entries", value: entriesFn, attrs: .builtinMethod)
        try defineBuiltin(arrProtoVal, name: JSVM.symIterator, value: valuesFn, attrs: .builtinMethod)
    }

    // MARK: - Extended String Methods

    private func installExtraStringBuiltins() throws {
        let strCtor = getGlobal("String")
        let strProtoVal = JSValue.object(stringProto)

        try defineBuiltin(strCtor, name: "fromCodePoint", value: try registerNativeFunction({ vm, _, args in
            let mark = vm.tempRoots.count
            var roots: [Int] = []
            for a in args { roots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            var out = ""
            out.reserveCapacity(args.count)
            for r in roots {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: r))
                guard d.isFinite && trunc(d) == d && d >= 0.0 && d <= 0x10FFFF else {
                    throw VMError.jsException("RangeError: Invalid code point")
                }
                guard let sc = Unicode.Scalar(UInt32(d)) else {
                    throw VMError.jsException("RangeError: Invalid code point")
                }
                out.unicodeScalars.append(sc)
            }
            return try vm.allocString(out)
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
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let units = Array(s.utf16)
            let idxD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let rel = extraBoundedInt(idxD, min: -units.count - 1, max: units.count)
            let k = rel >= 0 ? rel : units.count + rel
            guard k >= 0 && k < units.count else { return .undefined }
            return try vm.allocString(String(decoding: [units[k]], as: UTF16.self))
        }, name: "at", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "codePointAt", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.codePointAt called on null or undefined") }
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let units = Array(s.utf16)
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
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let sLen = s.utf16.count
            let maxLenD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let maxLen = extraBoundedInt(maxLenD, min: 0, max: 1 << 22)
            if maxLen <= sLen { return try vm.allocString(s) }
            let filler: String
            if a1 < 0 || vm.tempRoot(at: a1).isUndefined {
                filler = " "
            } else {
                filler = try vm.toJSString(vm.tempRoot(at: a1))
            }
            let fUnits = Array(filler.utf16)
            if fUnits.isEmpty { return try vm.allocString(s) }
            let padNeeded = maxLen - sLen
            var padUnits: [UInt16] = []
            padUnits.reserveCapacity(padNeeded)
            for i in 0..<padNeeded { padUnits.append(fUnits[i % fUnits.count]) }
            let padStr = String(decoding: padUnits, as: UTF16.self)
            return try vm.allocString(isStart ? (padStr + s) : (s + padStr))
        }

        try defineBuiltin(strProtoVal, name: "padStart", value: try registerNativeFunction({ vm, thisVal, args in
            try padString(vm, thisVal, args, isStart: true)
        }, name: "padStart", length: 1), attrs: .builtinMethod)
        try defineBuiltin(strProtoVal, name: "padEnd", value: try registerNativeFunction({ vm, thisVal, args in
            try padString(vm, thisVal, args, isStart: false)
        }, name: "padEnd", length: 1), attrs: .builtinMethod)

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

        try defineBuiltin(strProtoVal, name: "replaceAll", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.replaceAll called on null or undefined") }
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let search = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let rep = a1 >= 0 ? try vm.toJSString(vm.tempRoot(at: a1)) : "undefined"
            if search.isEmpty {
                let chars = s.utf16.map { String(decoding: [$0], as: UTF16.self) }
                return try vm.allocString(rep + chars.joined(separator: rep) + rep)
            }
            return try vm.allocString(s.replacingOccurrences(of: search, with: rep))
        }, name: "replaceAll", length: 2), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "match", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.match called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(vm.tempRoot(at: mark))
            let arg = a0 >= 0 ? vm.tempRoot(at: a0) : .undefined
            let reObj: JSValue
            if arg.isObject, vm.hasOwnProperty(arg, key: "source"), vm.hasOwnProperty(arg, key: "flags") {
                reObj = arg
            } else {
                let pat = arg.isUndefined ? "" : try vm.toJSString(arg)
                let reCtor = vm.getGlobal("RegExp")
                let patVal = try vm.allocString(pat)
                var p = patVal
                reObj = try withUnsafePointer(to: &p) { try vm.constructValue(reCtor, args: UnsafeBufferPointer(start: $0, count: 1)) }
            }
            let reIdx = vm.pushTempRoot(reObj)
            let execFn = try vm.getPropertyThrowing(vm.tempRoot(at: reIdx), atomId: vm.internAtom("exec"))
            let sVal = try vm.allocString(s)
            return try vm.call(execFn, thisVal: vm.tempRoot(at: reIdx), args: [sVal])
        }, name: "match", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "search", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.search called on null or undefined") }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(vm.tempRoot(at: mark))
            let arg = a0 >= 0 ? vm.tempRoot(at: a0) : .undefined
            let pat: String
            var opts: NSRegularExpression.Options = []
            if arg.isObject, vm.hasOwnProperty(arg, key: "source") {
                let rawP = try vm.toJSString(try vm.getPropertyThrowing(arg, atomId: vm.internAtom("source")))
                pat = rawP.isEmpty ? "(?:)" : rawP
                let flg = try vm.toJSString(try vm.getPropertyThrowing(arg, atomId: vm.internAtom("flags")))
                if flg.contains("i") { opts.insert(.caseInsensitive) }
                if flg.contains("m") { opts.insert(.anchorsMatchLines) }
                if flg.contains("s") { opts.insert(.dotMatchesLineSeparators) }
            } else {
                let rawP = arg.isUndefined ? "" : try vm.toJSString(arg)
                pat = rawP.isEmpty ? "(?:)" : rawP
            }
            guard let regex = try? NSRegularExpression(pattern: pat, options: opts) else {
                throw VMError.jsException("SyntaxError: Invalid regular expression")
            }
            let nsStr = s as NSString
            guard let m = regex.firstMatch(in: s, options: [], range: NSRange(location: 0, length: nsStr.length)) else {
                return .number(-1)
            }
            return .number(Double(m.range.location))
        }, name: "search", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "substr", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.substr called on null or undefined") }
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let units = Array(s.utf16)
            let size = units.count
            let startD = a0 >= 0 ? try vm.toNumberThrowing(vm.tempRoot(at: a0)) : 0.0
            let start = extraResolveRelativeIndex(startD, length: size)
            let lenD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? try vm.toNumberThrowing(vm.tempRoot(at: a1)) : Double(size)
            let count = min(extraBoundedInt(lenD, min: 0, max: size), size - start)
            if count <= 0 || start >= size { return try vm.allocString("") }
            return try vm.allocString(String(decoding: units[start..<(start + count)], as: UTF16.self))
        }, name: "substr", length: 2), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "toLocaleLowerCase", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.toLocaleLowerCase called on null or undefined") }
            return try vm.allocString(try vm.toJSString(thisVal).lowercased())
        }, name: "toLocaleLowerCase", length: 0), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "toLocaleUpperCase", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.toLocaleUpperCase called on null or undefined") }
            return try vm.allocString(try vm.toJSString(thisVal).uppercased())
        }, name: "toLocaleUpperCase", length: 0), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "localeCompare", value: try registerNativeFunction({ vm, thisVal, args in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.localeCompare called on null or undefined") }
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let a = try vm.toJSString(thisVal)
            let b = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let ord = a.localizedStandardCompare(b)
            return .number(ord == .orderedAscending ? -1 : (ord == .orderedDescending ? 1 : 0))
        }, name: "localeCompare", length: 1), attrs: .builtinMethod)

        try defineBuiltin(strProtoVal, name: "isWellFormed", value: try registerNativeFunction({ vm, thisVal, _ in
            if thisVal.isNull || thisVal.isUndefined { throw VMError.jsException("TypeError: String.prototype.isWellFormed called on null or undefined") }
            let s = try vm.toJSString(thisVal)
            let units = Array(s.utf16)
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
            return try vm.allocString(try vm.toJSString(thisVal))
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

        try defineBuiltin(numProtoVal, name: "toFixed", value: try registerNativeFunction({ vm, thisVal, args in
            let n = try unwrapNum(vm, thisVal, "toFixed")
            let dArg = args.isEmpty || args[0].isUndefined ? 0.0 : try vm.toNumberThrowing(args[0])
            let digits = extraBoundedInt(dArg, min: -1, max: 101)
            if digits < 0 || digits > 100 {
                throw VMError.jsException("RangeError: toFixed() digits argument must be between 0 and 100")
            }
            if !n.isFinite { return try vm.allocString(vm.toDisplayString(.number(n))) }
            if fabs(n) >= 1e21 { return try vm.allocString(vm.toDisplayString(.number(n))) }
            return try vm.allocString(String(format: "%.\(digits)f", n == 0.0 ? 0.0 : n))
        }, name: "toFixed", length: 1), attrs: .builtinMethod)

        try defineBuiltin(numProtoVal, name: "toExponential", value: try registerNativeFunction({ vm, thisVal, args in
            let n = try unwrapNum(vm, thisVal, "toExponential")
            let hasDigits = !args.isEmpty && !args[0].isUndefined
            let dArg = hasDigits ? try vm.toNumberThrowing(args[0]) : 0.0
            if !n.isFinite { return try vm.allocString(vm.toDisplayString(.number(n))) }
            let digits = extraBoundedInt(dArg, min: -1, max: 101)
            if hasDigits && (digits < 0 || digits > 100) {
                throw VMError.jsException("RangeError: toExponential() argument must be between 0 and 100")
            }
            let raw = hasDigits ? String(format: "%.\(digits)e", n == 0.0 ? 0.0 : n) : String(format: "%e", n == 0.0 ? 0.0 : n)
            // Normalize C exponent e+05 -> e+5
            if let eRange = raw.range(of: "e+") ?? raw.range(of: "e-") {
                let mant = String(raw[..<eRange.lowerBound])
                let sign = String(raw[eRange])
                let expNum = Int(raw[eRange.upperBound...]) ?? 0
                return try vm.allocString("\(mant)\(sign)\(expNum)")
            }
            return try vm.allocString(raw)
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
            return try vm.allocString(String(format: "%.\(prec)g", n == 0.0 ? 0.0 : n))
        }, name: "toPrecision", length: 1), attrs: .builtinMethod)

        try defineBuiltin(numProtoVal, name: "toLocaleString", value: try registerNativeFunction({ vm, thisVal, _ in
            let n = try unwrapNum(vm, thisVal, "toLocaleString")
            return try vm.allocString(vm.toDisplayString(.number(n)))
        }, name: "toLocaleString", length: 0), attrs: .builtinMethod)
    }

    // MARK: - Date Built-in

    private func installDateBuiltin() throws {
        let dateProtoVal = JSValue.object(dateProto)
        let symPrimAtom = internAtom(JSVM.symPrim)
        let (dateShapeId, datePrimSlot) = shapes.transitionAdd(from: shapes.rootShapeId, atomId: symPrimAtom, attrs: [])

        @inline(__always)
        func makeDateObj(_ vm: JSVM, ms: Double) throws -> JSValue {
            let clamped = (ms.isFinite && fabs(ms) <= 8.64e15) ? trunc(ms) : Double.nan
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
                    } else if let slot = vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: symPrimAtom) {
                        if slot < hdr.aux {
                            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                            if let n = vm.heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)])).asNumber {
                                return n
                            }
                        } else {
                            let pv = vm.getProperty(thisVal, atomId: symPrimAtom)
                            if let n = pv.asNumber { return n }
                        }
                    }
                }
            }
            throw VMError.jsException("TypeError: this is not a Date object.")
        }

        // Pure-integer Howard Hinnant Gregorian civil date -> days since 1970-01-01 (zero Foundation/ICU overhead)
        @inline(__always)
        func daysFromCivil(year y0: Int64, month m0: Int64, day d: Int64) -> Int64 {
            let y = y0 - (m0 <= 2 ? 1 : 0)
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (m0 + (m0 > 2 ? -3 : 9)) + 2) / 5 + d - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            return era * 146097 + doe - 719468
        }

        func formatISO(_ ms: Double) -> String {
            let date = Date(timeIntervalSince1970: ms / 1000.0)
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 0)!
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
            let y = comps.year ?? 1970
            let mo = comps.month ?? 1
            let d = comps.day ?? 1
            let h = comps.hour ?? 0
            let mi = comps.minute ?? 0
            let s = comps.second ?? 0
            let millis = Int(floor(ms.truncatingRemainder(dividingBy: 1000.0) + 1000.0)) % 1000
            let yStr = y < 0 ? String(format: "-%06d", -y) : (y > 9999 ? String(format: "+%06d", y) : String(format: "%04d", y))
            return String(format: "%@-%02d-%02dT%02d:%02d:%02d.%03dZ", yStr, mo, d, h, mi, s, millis)
        }

        func makeUTCMs(year: Double, month: Double, day: Double, hour: Double, min: Double, sec: Double, ms: Double) -> Double {
            guard year.isFinite && month.isFinite && day.isFinite && hour.isFinite && min.isFinite && sec.isFinite && ms.isFinite else {
                return .nan
            }
            if fabs(year) > 1e7 || fabs(month) > 1e8 || fabs(day) > 1e8 || fabs(hour) > 1e9 || fabs(min) > 1e10 || fabs(sec) > 1e11 || fabs(ms) > 1e16 {
                return .nan
            }
            var y = Int64(trunc(year))
            if y >= 0 && y <= 99 { y += 1900 }
            let mTotal = Int64(trunc(month))
            let yAdj = y + (mTotal >= 0 ? mTotal / 12 : (mTotal - 11) / 12)
            let mNorm = ((mTotal % 12) + 12) % 12 + 1 // 1...12
            let days = daysFromCivil(year: yAdj, month: mNorm, day: 1) + (Int64(trunc(day)) - 1)
            let totalMs = Double(days) * 86_400_000.0
                + trunc(hour) * 3_600_000.0
                + trunc(min) * 60_000.0
                + trunc(sec) * 1_000.0
                + trunc(ms)
            return totalMs
        }

        // Fast zero-allocation ISO-8601 date string parser (handles YYYY, YYYY-MM, YYYY-MM-DD,
        // and YYYY-MM-DDTHH:mm[:ss[.sss...]][Z|±HH:mm] without Foundation/ICU overhead)
        func parseJSDateString(_ raw: String) -> Double {
            let utf8 = raw.utf8
            guard !utf8.isEmpty else { return .nan }
            return raw.withCString { cstr in
                var p = UnsafeRawPointer(cstr).assumingMemoryBound(to: UInt8.self)
                var len = raw.utf8.count
                // Trim leading/trailing ASCII whitespace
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

                // Parse year: YYYY or ±YYYYYY
                var idx = 0
                let year: Int64
                if p[0] == 0x2B || p[0] == 0x2D { // + or -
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

                // Date-only forms (YYYY, YYYY-MM, YYYY-MM-DD) are UTC midnight per ES spec
                if idx == len {
                    return Double(daysFromCivil(year: year, month: month, day: day)) * 86_400_000.0
                }

                // Time part: T or t followed by HH:mm[:ss[.sss...]][Z|±HH:mm]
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

                // Timezone suffix
                if idx < len {
                    var tzOffsetMs: Int64 = 0
                    if p[idx] == 0x5A || p[idx] == 0x7A { // Z / z
                        idx += 1
                    } else if p[idx] == 0x2B || p[idx] == 0x2D { // +HH:mm or -HH:mm (or ±HHmm)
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
                    let utcMs = days * 86_400_000 + (hh * 3600 + mm * 60 + ss) * 1000 + ms - tzOffsetMs
                    return Double(utcMs)
                }

                // Zone-less ISO date-time -> local timezone per ES spec
                var comps = DateComponents()
                comps.calendar = Calendar(identifier: .gregorian)
                comps.timeZone = TimeZone.current
                comps.year = Int(year); comps.month = Int(month); comps.day = Int(day)
                comps.hour = Int(hh); comps.minute = Int(mm); comps.second = Int(ss)
                if let dt = comps.calendar?.date(from: comps) {
                    return floor(dt.timeIntervalSince1970 * 1000.0) + Double(ms)
                }
                return .nan
            }
        }

        let dateCtor = try registerNativeFunction({ vm, _, _ in
            let nowMs = floor(Date().timeIntervalSince1970 * 1000.0)
            return try vm.allocString(formatISO(nowMs))
        }, name: "Date", length: 7, isConstructor: true, constructor: { vm, _, args in
            if args.isEmpty {
                return try makeDateObj(vm, ms: floor(Date().timeIntervalSince1970 * 1000.0))
            }
            if args.count == 1 {
                let v = args[0]
                if v.isObject && vm.hasOwnProperty(v, key: JSVM.symPrim) {
                    let pv = vm.getProperty(v, atomId: vm.internAtom(JSVM.symPrim))
                    if let n = pv.asNumber { return try makeDateObj(vm, ms: n) }
                }
                let prim = try vm.toPrimitiveThrowing(v, hint: .default)
                if prim.isString, let s = vm.readString(prim) {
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
            return try makeDateObj(vm, ms: makeUTCMs(year: y, month: m, day: d, hour: h, min: mi, sec: s, ms: ms))
        }, prototype: dateProto)

        try defineBuiltin(dateCtor, name: "now", value: try registerNativeFunction({ _, _, _ in
            .number(floor(Date().timeIntervalSince1970 * 1000.0))
        }, name: "now", length: 0), attrs: .builtinMethod)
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
            return .number(makeUTCMs(year: y, month: m, day: d, hour: h, min: mi, sec: s, ms: ms))
        }, name: "UTC", length: 7), attrs: .builtinMethod)
        try defineBuiltin(dateCtor, name: "parse", value: try registerNativeFunction({ vm, _, args in
            guard let a0 = args.first else { return .nan }
            let s = try vm.toJSString(a0)
            return .number(parseJSDateString(s))
        }, name: "parse", length: 1), attrs: .builtinMethod)

        try defineBuiltin(dateProtoVal, name: "constructor", value: dateCtor, attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "getTime", value: try registerNativeFunction({ vm, thisVal, _ in
            .number(try unwrapDateMs(vm, thisVal))
        }, name: "getTime", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "valueOf", value: try registerNativeFunction({ vm, thisVal, _ in
            .number(try unwrapDateMs(vm, thisVal))
        }, name: "valueOf", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toISOString", value: try registerNativeFunction({ vm, thisVal, _ in
            let ms = try unwrapDateMs(vm, thisVal)
            guard ms.isFinite else { throw VMError.jsException("RangeError: Invalid time value") }
            return try vm.allocString(formatISO(ms))
        }, name: "toISOString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toJSON", value: try registerNativeFunction({ vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let tv = try vm.toPrimitiveThrowing(thisVal, hint: .number)
            if let n = tv.asNumber, !n.isFinite { return .null }
            let toISO = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("toISOString"))
            return try vm.call(toISO, thisVal: vm.tempRoot(at: mark), args: [])
        }, name: "toJSON", length: 1), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: "toString", value: try registerNativeFunction({ vm, thisVal, _ in
            let ms = try unwrapDateMs(vm, thisVal)
            guard ms.isFinite else { return try vm.allocString("Invalid Date") }
            return try vm.allocString(formatISO(ms))
        }, name: "toString", length: 0), attrs: .builtinMethod)
        try defineBuiltin(dateProtoVal, name: JSVM.symToPrimitive, value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Date.prototype[Symbol.toPrimitive] requires an object")
            }
            let hint = args.isEmpty ? "" : try vm.toJSString(args[0])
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
                if fn.isClosure || vm.isNativeFunction(fn) {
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
