import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - %ArrayIteratorPrototype% & ES2025/ES2026 Iterator Helpers

extension JSVM {
    // Internal slot atom names for ArrayIterator, WrapForValidIterator, and IteratorHelper
    private static let arrIterTargetAtomName = "\(internalPrefix)ai_t"
    private static let arrIterIndexAtomName = "\(internalPrefix)ai_i"
    private static let arrIterKindAtomName = "\(internalPrefix)ai_k"

    private static let wrapIterAtomName = "\(internalPrefix)wi_it"
    private static let wrapNextAtomName = "\(internalPrefix)wi_nx"

    private static let ihKindAtomName = "\(internalPrefix)ih_k"
    private static let ihStateAtomName = "\(internalPrefix)ih_s"
    private static let ihIterAtomName = "\(internalPrefix)ih_it"
    private static let ihNextAtomName = "\(internalPrefix)ih_nx"
    private static let ihFnAtomName = "\(internalPrefix)ih_fn"
    private static let ihCountAtomName = "\(internalPrefix)ih_c"
    private static let ihInnerIterAtomName = "\(internalPrefix)ih_ii"
    private static let ihInnerNextAtomName = "\(internalPrefix)ih_in"
    private static let ihItemsAtomName = "\(internalPrefix)ih_ls"
    private static let ihMethodsAtomName = "\(internalPrefix)ih_ms"
    private static let ihAuxAtomName = "\(internalPrefix)ih_ax"
    private static let ihAux2AtomName = "\(internalPrefix)ih_a2"

    /// The shape of every array iterator: the internal slots ai_t, ai_i, and ai_k in inline slots
    /// 0, 1, and 2 (see `ChVmState.arrayIterShape`). The slots are internal, non-configurable data
    /// properties, so all iterators share it. It is built once here, with unique transitions, so
    /// that a script can not make a plain object with this shape.
    func arrayIteratorShape() -> UInt32 {
        let cached = statePtr.pointee.arrayIterShape
        if cached != 0 { return cached }
        var shape = shapes.rootShapeId
        shape = shapes.transitionAdd(from: shape, atomId: internAtom(JSVM.arrIterTargetAtomName), inlineCap: ShapeTable.allInline, attrs: [], unique: true).nextShape
        shape = shapes.transitionAdd(from: shape, atomId: internAtom(JSVM.arrIterIndexAtomName), inlineCap: ShapeTable.allInline, attrs: [], unique: true).nextShape
        shape = shapes.transitionAdd(from: shape, atomId: internAtom(JSVM.arrIterKindAtomName), inlineCap: ShapeTable.allInline, attrs: [], unique: true).nextShape
        statePtr.pointee.arrayIterShape = shape
        return shape
    }

    /// True when iterating an array whose @@iterator is `iterFn` runs no user code, so a builtin
    /// can read the elements directly: `iterFn` is %Array.prototype.values% and the `next` of
    /// %ArrayIteratorPrototype% is still the builtin.
    func usesIntrinsicArrayIteration(_ iterFn: JSValue) -> Bool {
        guard !arrayValuesFn.isUndefined, iterFn == arrayValuesFn, !arrayIterProto.isNull else { return false }
        let nextFn = getProperty(.object(arrayIterProto), atomId: internAtom("next"))
        guard nextFn.isObject, let p = nextFn.asPtr, !p.isNull else { return false }
        let hdr = heap.rawPtr(p).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_NATIVE_FN && UInt32(hdr.aux) == CH_NATIVE_FAST_ARRAY_ITER_NEXT
    }

    /// True when iterating a string whose @@iterator is `iterFn` runs no user code: `iterFn` is the
    /// builtin, and %StringIteratorPrototype% did not change.
    func usesIntrinsicStringIteration(_ iterFn: JSValue) -> Bool {
        guard iterFn == defaultStringIterFn, !stringIterProto.isNull,
              heap.rawPtr(stringIterProto).load(as: ChCellHeader.self).extra == defaultStringIterProtoShape else { return false }
        return getProperty(.object(stringIterProto), atomId: internAtom("next")) == defaultStringIterNextFn
    }

    /// The code point that a string iterator reads at byte `pos` of a WTF-8 string.
    struct StringCodePoint {
        /// The UTF-8 bytes of the code point. The first `count` bytes are used.
        var utf8: (UInt8, UInt8, UInt8, UInt8)
        var count: Int
        /// The number of bytes in the string. A surrogate pair that the string keeps as two halves
        /// of three bytes gives one code point of four bytes.
        var step: Int

        init(in bytes: UnsafeBufferPointer<UInt8>, at pos: Int) {
            let b0 = bytes[pos]
            let left = bytes.count - pos
            if b0 >= 0xC0 && b0 < 0xE0 && left >= 2 {
                utf8 = (b0, bytes[pos + 1], 0, 0)
                count = 2
            } else if b0 >= 0xE0 && b0 < 0xF0 && left >= 3 {
                let b1 = bytes[pos + 1], b2 = bytes[pos + 2]
                if b0 == 0xED && b1 >= 0xA0 && b1 <= 0xAF && left >= 6 &&
                    bytes[pos + 3] == 0xED && bytes[pos + 4] >= 0xB0 && bytes[pos + 4] <= 0xBF {
                    let hi = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
                    let lo = (UInt32(bytes[pos + 3] & 0x0F) << 12) | (UInt32(bytes[pos + 4] & 0x3F) << 6) | UInt32(bytes[pos + 5] & 0x3F)
                    let cp = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
                    utf8 = (
                        UInt8(0xF0 | (cp >> 18)),
                        UInt8(0x80 | ((cp >> 12) & 0x3F)),
                        UInt8(0x80 | ((cp >> 6) & 0x3F)),
                        UInt8(0x80 | (cp & 0x3F))
                    )
                    count = 4
                    step = 6
                    return
                }
                utf8 = (b0, b1, b2, 0)
                count = 3
            } else if b0 >= 0xF0 && b0 < 0xF8 && left >= 4 {
                utf8 = (b0, bytes[pos + 1], bytes[pos + 2], bytes[pos + 3])
                count = 4
            } else {
                utf8 = (b0, 0, 0, 0)
                count = 1
            }
            step = count
        }
    }

    /// The string value of a code point. The value is not rooted.
    func stringValue(of cp: StringCodePoint) throws -> JSValue {
        if cp.count == 1, let ascii = asciiCharString(cp.utf8.0) { return ascii }
        return try withUnsafeBytes(of: cp.utf8) { raw in
            try allocStringInline(bytes: UnsafeBufferPointer(rebasing: raw.bindMemory(to: UInt8.self)[0..<cp.count]))
        }
    }

    /// IteratorToList(GetIteratorFromMethod(items, method)) for the values at the temp roots
    /// `itemsIdx` and `methodIdx`: a new array with the values of the iterable. It has no holes,
    /// and its elements are all in dense storage. Arrays without holes do not use the iterator protocol
    /// when no script code can see the difference.
    func iterableToList(itemsIdx: Int, methodIdx: Int) throws -> JSValue {
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }
        if isArrayValue(tempRoot(at: itemsIdx)), usesIntrinsicArrayIteration(tempRoot(at: methodIdx)),
           let copy = try copyPackedArray(srcIdx: itemsIdx) {
            return copy
        }
        let outIdx = pushTempRoot(try allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
        let (iterIdx, nextIdx) = try openIterator(itemsIdx: itemsIdx, methodIdx: methodIdx)
        while let value = try iteratorStepValue(iterIdx: iterIdx, nextIdx: nextIdx) {
            try arrayPush(arrayVal: tempRoot(at: outIdx), element: value)
        }
        return tempRoot(at: outIdx)
    }

    /// The next value of the iterator at the temp root `iterIdx`, or nil when the iterator is done.
    /// `nextIdx` is the temp root of its `next` method. The value is not rooted. The C function
    /// makes no `{ value, done }` object for the native iterators.
    /// @ref LLP 0003#iteration-in-c -- the values and the order of calls are those of the general path
    func iteratorStepValue(iterIdx: Int, nextIdx: Int) throws -> JSValue? {
        let iterAndNext = (tempRoot(at: iterIdx).raw, tempRoot(at: nextIdx).raw)
        var value: UInt64 = 0
        var done: Int32 = 0
        syncToC()
        let status = withUnsafeBytes(of: iterAndNext) {
            ch_iterator_step_value(statePtr, $0.bindMemory(to: UInt64.self).baseAddress!, &done, &value)
        }
        syncFromC()
        guard status == CH_DISPATCH_OK else { throw dispatchFailure(status) }
        return done == 0 ? JSValue(raw: value) : nil
    }

    /// GetIteratorFromMethod(items, method) for the values at the temp roots `itemsIdx` and
    /// `methodIdx`. It pushes the iterator and its `next` method as temp roots.
    func openIterator(itemsIdx: Int, methodIdx: Int) throws -> (iterIdx: Int, nextIdx: Int) {
        let iter = try call(tempRoot(at: methodIdx), thisVal: tempRoot(at: itemsIdx), args: [])
        guard iter.isObject || iter.isClosure else {
            throw VMError.jsException("TypeError: Iterator result is not an object")
        }
        let iterIdx = pushTempRoot(iter)
        let next = try getPropertyThrowing(iter, atomId: internAtom("next"))
        return (iterIdx, pushTempRoot(next))
    }

    /// GetIterator(items) for the value at the temp root `itemsIdx`. `notIterable` is the message of
    /// the TypeError for a value that is not iterable.
    func openIterator(itemsIdx: Int, notIterable: @autoclosure () -> String) throws -> (iterIdx: Int, nextIdx: Int) {
        let method = try getPropertyThrowing(tempRoot(at: itemsIdx), atomId: internAtom(JSVM.symIterator))
        guard isCallable(method) else { throw VMError.jsException("TypeError: \(notIterable())") }
        return try openIterator(itemsIdx: itemsIdx, methodIdx: pushTempRoot(method))
    }

    /// Appends the values of the iterable at the temp root `itemsIdx` to the new plain array at the
    /// temp root `arrayIdx`.
    func appendIterable(itemsIdx: Int, arrayIdx: Int, notIterable: @autoclosure () -> String) throws {
        var out: UInt64 = 0
        syncToC()
        let status = ch_append_iterable(statePtr, tempRoot(at: arrayIdx).raw, tempRoot(at: itemsIdx).raw, &out)
        syncFromC()
        if status == CH_DISPATCH_OK { return }
        guard status == CH_DISPATCH_FALLBACK else { throw dispatchFailure(status) }

        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }
        let (iterIdx, nextIdx) = try openIterator(itemsIdx: itemsIdx, notIterable: notIterable())
        while let value = try iteratorStepValue(iterIdx: iterIdx, nextIdx: nextIdx) {
            try arrayPush(arrayVal: tempRoot(at: arrayIdx), element: value)
        }
    }

    /// A copy of the array at the temp root `srcIdx`, or nil when the array has a hole or can have
    /// an element that is not in its dense storage (to read such an element can run a getter).
    private func copyPackedArray(srcIdx: Int) throws -> JSValue? {
        let src = heap.rawPtr(tempRoot(at: srcIdx).asPtr!).load(as: ChArrayCell.self)
        let count = Int(src.header.extra)
        guard (src.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0, denseElementCount(src) == count else { return nil }
        let isDouble = src.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE)
        if !isDouble && count > 0 {
            let slots = heap.rawPtr(HeapPtr32(unchecked: src.storage)).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
                .assumingMemoryBound(to: UInt32.self)
            for i in 0..<count where slots[i] == CH_SV_EMPTY { return nil }
        }
        let out = try allocArray(capacity: count, elementsKind: src.header.aux)
        if count == 0 { return out }
        // The allocation can move the source array and its storage.
        let from = heap.rawPtr(HeapPtr32(unchecked: heap.rawPtr(tempRoot(at: srcIdx).asPtr!).load(as: ChArrayCell.self).storage))
        let outCell = heap.rawPtr(out.asPtr!).assumingMemoryBound(to: ChArrayCell.self)
        let toPtr = HeapPtr32(unchecked: outCell.pointee.storage)
        let to = heap.rawPtr(toPtr)
        if isDouble {
            memcpy(to.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride), from.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride), count * 8)
            to.assumingMemoryBound(to: ChDoubleArrayCell.self).pointee.len = UInt32(count)
        } else {
            let slots = to.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
            memcpy(slots, from.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride), count * 4)
            to.assumingMemoryBound(to: ChSmallValueArrayCell.self).pointee.len = UInt32(count)
            if !heap.isInNursery(toPtr.raw) {
                let svs = slots.assumingMemoryBound(to: UInt32.self)
                for i in 0..<count { heap.writeBarrier(container: toPtr.raw, stored: SmallValue(raw: svs[i])) }
            }
        }
        outCell.pointee.header.extra = UInt32(count)
        return out
    }

    func createArrayIterator(target: JSValue, kind: Int) throws -> JSValue {
        let mark = pushTempRoot(target)
        defer { popTempRoots(to: mark) }
        let iterPtr = try allocObjectCell(inlineCap: 4, shapeId: arrayIteratorShape(), proto: arrayIterProto)
        let iterIdx = pushTempRoot(.object(iterPtr))
        syncFromC()
        // Packing the target can allocate a heap double (a GC point), so read the iterator after it.
        let targetSv = try heap.packSmallValue(tempRoot(at: mark), roots: self)
        let cur = tempRoot(at: iterIdx).asPtr!
        let slots = heap.rawPtr(cur).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        slots[0] = targetSv.raw
        slots[1] = UInt32(CH_STAG_SMI)
        slots[2] = (UInt32(kind) << 3) | UInt32(CH_STAG_SMI)
        heap.writeBarrier(container: cur.raw, stored: targetSv)
        syncToC()
        return tempRoot(at: iterIdx)
    }

    func installIteratorHelpersBuiltins() throws {
        let nextAtom = internAtom("next")
        let valueAtom = internAtom("value")
        let doneAtom = internAtom("done")

        let arrIterTargetAtom = internAtom(JSVM.arrIterTargetAtomName)
        let arrIterIndexAtom = internAtom(JSVM.arrIterIndexAtomName)
        let arrIterKindAtom = internAtom(JSVM.arrIterKindAtomName)

        @inline(__always)
        func checkIterFuel(_ vm: JSVM) throws {
            if vm.statePtr.pointee.fuelBudgetLeft > 0 {
                vm.statePtr.pointee.fuelBudgetLeft -= 1
                if vm.statePtr.pointee.fuelBudgetLeft == 0 {
                    throw VMError.outOfFuel
                }
            }
        }

        @inline(__always)
        func makeResult(_ vm: JSVM, value: JSValue, done: Bool) throws -> JSValue {
            let vIdx = vm.pushTempRoot(value)
            let objPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            defer { vm.popTempRoots(to: vIdx) }
            try vm.setProperty(vm.tempRoot(at: objIdx), atomId: valueAtom, value: vm.tempRoot(at: vIdx))
            try vm.setProperty(vm.tempRoot(at: objIdx), atomId: doneAtom, value: .bool(done))
            return vm.tempRoot(at: objIdx)
        }

        // 1. %ArrayIteratorPrototype%
        let arrIterProtoVal = JSValue.object(arrayIterProto)
        try defineBuiltin(arrIterProtoVal, name: JSVM.symToStringTag, value: try allocString("Array Iterator", oldGen: true), attrs: .builtinMeta)
        try defineBuiltin(arrIterProtoVal, name: "next", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let targetVal = vm.readOwnInternalSlot(thisVal, atomId: arrIterTargetAtom),
                  let idxVal = vm.readOwnInternalSlot(thisVal, atomId: arrIterIndexAtom),
                  let kindVal = vm.readOwnInternalSlot(thisVal, atomId: arrIterKindAtom) else {
                throw VMError.jsException("TypeError: Method %ArrayIteratorPrototype%.next called on incompatible receiver")
            }
            if targetVal.isUndefined {
                return try makeResult(vm, value: .undefined, done: true)
            }
            let mark = vm.pushTempRoot(thisVal)
            let targetIdx = vm.pushTempRoot(targetVal)
            defer { vm.popTempRoots(to: mark) }

            // Read index BEFORE reading length (spec 23.1.5.2.1 step 4 before step 6/7)
            let index = Int64(idxVal.asNumber ?? 0)
            let kind = Int(kindVal.asNumber ?? 1)
            let curTarget = vm.tempRoot(at: targetIdx)

            let len: Int64
            var isTypedArray = false
            var taKind: UInt16 = 0
            if curTarget.isObject, let tPtr = curTarget.asPtr, !tPtr.isNull {
                let tHdr = vm.heap.rawPtr(tPtr).load(as: ChCellHeader.self)
                if UInt32(tHdr.kind) == CH_CELL_TYPED_ARRAY {
                    isTypedArray = true
                    taKind = tHdr.aux
                    let ta = vm.heap.rawPtr(tPtr).load(as: ChTypedArrayCell.self)
                    guard ta.buffer != 0 else {
                        throw VMError.jsException("TypeError: Detached ArrayBuffer")
                    }
                    let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                    guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                        throw VMError.jsException("TypeError: Cannot perform %ArrayIteratorPrototype%.next on a detached ArrayBuffer")
                    }
                    let elemSize = Int(ch_typed_array_elem_size(taKind))
                    let abLen = Int(ab.header.extra)
                    let byteOff = Int(ta.byteOffset)
                    if (ta.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) != 0 {
                        guard byteOff <= abLen else {
                            throw VMError.jsException("TypeError: TypedArray is out of bounds")
                        }
                        len = Int64((abLen - byteOff) / elemSize)
                    } else {
                        let fixedLen = Int(ta.header.extra)
                        guard byteOff + fixedLen * elemSize <= abLen else {
                            throw VMError.jsException("TypeError: TypedArray is out of bounds")
                        }
                        len = Int64(fixedLen)
                    }
                } else {
                    len = try vm.getArrayLikeLength64Throwing(curTarget)
                }
            } else {
                len = try vm.getArrayLikeLength64Throwing(curTarget)
            }

            if index >= len {
                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: arrIterTargetAtom, value: .undefined, attrs: [])
                return try makeResult(vm, value: .undefined, done: true)
            }

            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: arrIterIndexAtom, value: .number(Double(index + 1)), attrs: [])

            let outVal: JSValue
            if kind == 0 {
                outVal = .number(Double(index))
            } else {
                let elem: JSValue
                if isTypedArray {
                    if taKind == UInt16(CH_TA_BIGINT64) || taKind == UInt16(CH_TA_BIGUINT64) {
                        elem = try vm.readBigIntTypedArrayElement(vm.tempRoot(at: targetIdx), index: Int(index))
                    } else {
                        var outRaw: UInt64 = CH_ETAG_UNDEFINED
                        _ = ch_get_elem_fast(vm.statePtr, vm.statePtr.pointee.cageBase, vm.tempRoot(at: targetIdx).raw, JSValue.number(Double(index)).raw, &outRaw)
                        elem = JSValue(raw: outRaw)
                    }
                } else {
                    elem = try vm.getIndexedElementThrowing(vm.tempRoot(at: targetIdx), index: index)
                }
                if kind == 1 {
                    outVal = elem
                } else {
                    let elemIdx = vm.pushTempRoot(elem)
                    let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let pIdx = vm.pushTempRoot(pair)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: .number(Double(index)))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: elemIdx))
                    outVal = vm.tempRoot(at: pIdx)
                }
            }
            return try makeResult(vm, value: outVal, done: false)
        }, name: "next", length: 0), attrs: .builtinMethod)
        setNativeFastKind(getProperty(arrIterProtoVal, atomId: nextAtom), CH_NATIVE_FAST_ARRAY_ITER_NEXT)

        let iterGroup = try defineLazyGroup(
            on: .object(globalObject),
            keys: [("Iterator", .builtinMethod)],
            keyPrefix: "chamois.lazy.iterator"
        ) { vm, _ in
            try vm.installIteratorConstructorAndHelpers()
        }
        try defineLazyGroup(
            on: .object(iteratorProto),
            keys: [
                ("constructor", [.configurable]),
                (JSVM.symToStringTag, [.configurable]),
                ("\(JSVM.symPrefix)dispose", .builtinMethod),
                ("map", .builtinMethod),
                ("filter", .builtinMethod),
                ("take", .builtinMethod),
                ("drop", .builtinMethod),
                ("flatMap", .builtinMethod),
                ("chunks", .builtinMethod),
                ("windows", .builtinMethod),
                ("reduce", .builtinMethod),
                ("toArray", .builtinMethod),
                ("forEach", .builtinMethod),
                ("some", .builtinMethod),
                ("every", .builtinMethod),
                ("find", .builtinMethod),
                ("join", .builtinMethod),
                ("includes", .builtinMethod),
            ],
            keyPrefix: "chamois.lazy.iterator",
            existingGroup: iterGroup
        ) { vm, _ in
            try vm.installIteratorConstructorAndHelpers()
        }
    }

    private func installIteratorConstructorAndHelpers() throws {
        let nextAtom = internAtom("next")
        let returnAtom = internAtom("return")
        let valueAtom = internAtom("value")
        let doneAtom = internAtom("done")
        let symIterAtom = internAtom(JSVM.symIterator)
        let symDisposeAtom = internAtom("\(JSVM.symPrefix)dispose")

        let wrapIterAtom = internAtom(JSVM.wrapIterAtomName)
        let wrapNextAtom = internAtom(JSVM.wrapNextAtomName)

        let ihKindAtom = internAtom(JSVM.ihKindAtomName)
        let ihStateAtom = internAtom(JSVM.ihStateAtomName)
        let ihIterAtom = internAtom(JSVM.ihIterAtomName)
        let ihNextAtom = internAtom(JSVM.ihNextAtomName)
        let ihFnAtom = internAtom(JSVM.ihFnAtomName)
        let ihCountAtom = internAtom(JSVM.ihCountAtomName)
        let ihInnerIterAtom = internAtom(JSVM.ihInnerIterAtomName)
        let ihInnerNextAtom = internAtom(JSVM.ihInnerNextAtomName)
        let ihItemsAtom = internAtom(JSVM.ihItemsAtomName)
        let ihMethodsAtom = internAtom(JSVM.ihMethodsAtomName)
        let ihAuxAtom = internAtom(JSVM.ihAuxAtomName)
        let ihAux2Atom = internAtom(JSVM.ihAux2AtomName)

        @inline(__always)
        func checkIterFuel(_ vm: JSVM) throws {
            if vm.statePtr.pointee.fuelBudgetLeft > 0 {
                vm.statePtr.pointee.fuelBudgetLeft -= 1
                if vm.statePtr.pointee.fuelBudgetLeft == 0 {
                    throw VMError.outOfFuel
                }
            }
        }

        @inline(__always)
        func makeResult(_ vm: JSVM, value: JSValue, done: Bool) throws -> JSValue {
            let vIdx = vm.pushTempRoot(value)
            let objPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            defer { vm.popTempRoots(to: vIdx) }
            try vm.setProperty(vm.tempRoot(at: objIdx), atomId: valueAtom, value: vm.tempRoot(at: vIdx))
            try vm.setProperty(vm.tempRoot(at: objIdx), atomId: doneAtom, value: .bool(done))
            return vm.tempRoot(at: objIdx)
        }

        // MARK: - ECMA-262 Iterator Abstract Operations

        func getMethod(_ vm: JSVM, _ objIdx: Int, atomId: UInt32) throws -> JSValue {
            let fn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: atomId)
            if fn.isUndefined || fn.isNull { return .undefined }
            guard vm.isCallable(fn) else {
                throw VMError.jsException("TypeError: Property is not a function")
            }
            return fn
        }

        func iteratorCloseNormal(_ vm: JSVM, iterIdx: Int) throws {
            let retFn = try getMethod(vm, iterIdx, atomId: returnAtom)
            if retFn.isUndefined { return }
            let retIdx = vm.pushTempRoot(retFn)
            let innerRes = try vm.call(vm.tempRoot(at: retIdx), thisVal: vm.tempRoot(at: iterIdx), args: [])
            vm.popTempRoots(to: retIdx)
            guard innerRes.isObject || innerRes.isClosure else {
                throw VMError.jsException("TypeError: Iterator result is not an object")
            }
        }

        func iteratorStepValue(_ vm: JSVM, iterIdx: Int, nextIdx: Int) throws -> JSValue? {
            try vm.iteratorStepValue(iterIdx: iterIdx, nextIdx: nextIdx)
        }

        func getIteratorFlattenable(_ vm: JSVM, objIdx: Int, rejectStrings: Bool) throws -> (iterIdx: Int, nextIdx: Int) {
            let obj = vm.tempRoot(at: objIdx)
            let isObj = obj.isObject || obj.isClosure
            if !isObj && (rejectStrings || !obj.isString) {
                throw VMError.jsException("TypeError: Value is not an iterable or iterator object")
            }
            let method = try getMethod(vm, objIdx, atomId: symIterAtom)
            let iter: JSValue
            if method.isUndefined {
                iter = vm.tempRoot(at: objIdx)
            } else {
                let mIdx = vm.pushTempRoot(method)
                let called = try vm.call(vm.tempRoot(at: mIdx), thisVal: vm.tempRoot(at: objIdx), args: [])
                vm.popTempRoots(to: mIdx)
                guard called.isObject || called.isClosure else {
                    throw VMError.jsException("TypeError: Iterator is not an object")
                }
                iter = called
            }
            let itIdx = vm.pushTempRoot(iter)
            let nextMethod = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: nextAtom)
            let nxIdx = vm.pushTempRoot(nextMethod)
            return (itIdx, nxIdx)
        }

        func requireIterObject(_ val: JSValue, method: String) throws {
            guard val.isObject || val.isClosure else {
                throw VMError.jsException("TypeError: Method Iterator.prototype.\(method) called on non-object")
            }
        }

        func requireCallableClosing(_ vm: JSVM, iterIdx: Int, fn: JSValue, method: String) throws {
            if !vm.isCallable(fn) {
                let err = VMError.jsException("TypeError: Iterator.prototype.\(method) argument is not a function")
                vm.iteratorCloseAbrupt(vm.tempRoot(at: iterIdx))
                throw err
            }
        }

        func iteratorCloseAllNormal(_ vm: JSVM, itersIdx: Int, openIdx: Int? = nil) throws {
            let count = vm.getArrayLikeLength(vm.tempRoot(at: itersIdx))
            var firstError: Error? = nil
            var savedExc: JSValue? = nil
            var excIdx = -1
            let mark = vm.tempRoots.count
            defer { vm.popTempRoots(to: mark) }
            for i in stride(from: count - 1, through: 0, by: -1) {
                if let openIdx {
                    if !vm.isTruthy(vm.getIndexedElement(vm.tempRoot(at: openIdx), index: i)) {
                        continue
                    }
                    try vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: openIdx), index: i, value: .bool(false))
                }
                let it = vm.getIndexedElement(vm.tempRoot(at: itersIdx), index: i)
                if it.isUndefined { continue }
                let itIdx = vm.pushTempRoot(it)
                if firstError == nil {
                    do {
                        try iteratorCloseNormal(vm, iterIdx: itIdx)
                    } catch {
                        firstError = error
                        if vm.hasPendingJSException {
                            savedExc = JSValue(raw: vm.statePtr.pointee.exception)
                            excIdx = vm.pushTempRoot(savedExc!)
                            vm.hasPendingJSException = false
                        }
                    }
                } else {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                }
                if excIdx < 0 {
                    vm.popTempRoots(to: itIdx)
                }
            }
            if let err = firstError {
                if excIdx >= 0 {
                    vm.statePtr.pointee.exception = vm.tempRoot(at: excIdx).raw
                    vm.hasPendingJSException = true
                }
                throw err
            }
        }

        func iteratorCloseAllAbrupt(_ vm: JSVM, itersIdx: Int, openIdx: Int? = nil, skipIndex: Int = -1) {
            let count = vm.getArrayLikeLength(vm.tempRoot(at: itersIdx))
            for i in stride(from: count - 1, through: 0, by: -1) {
                if i == skipIndex { continue }
                if let openIdx {
                    if !vm.isTruthy(vm.getIndexedElement(vm.tempRoot(at: openIdx), index: i)) {
                        continue
                    }
                    try? vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: openIdx), index: i, value: .bool(false))
                }
                let it = vm.getIndexedElement(vm.tempRoot(at: itersIdx), index: i)
                if !it.isUndefined {
                    vm.iteratorCloseAbrupt(it)
                }
            }
        }

        func parseNonNegativeIntegerOrInfinityClosing(_ vm: JSVM, iterIdx: Int, argIdx: Int, method: String) throws -> Double {
            let num: Double
            do {
                num = try vm.toNumberThrowing(argIdx >= 0 ? vm.tempRoot(at: argIdx) : .undefined)
            } catch {
                vm.iteratorCloseAbrupt(vm.tempRoot(at: iterIdx))
                throw error
            }
            if num.isNaN {
                vm.iteratorCloseAbrupt(vm.tempRoot(at: iterIdx))
                throw VMError.jsException("RangeError: Iterator.prototype.\(method) limit must not be NaN")
            }
            if num.isFinite && num > 9_007_199_254_740_991.0 {
                vm.iteratorCloseAbrupt(vm.tempRoot(at: iterIdx))
                throw VMError.jsException("RangeError: Iterator.prototype.\(method) limit exceeds MAX_SAFE_INTEGER")
            }
            let intLimit = num.isInfinite ? num : (num == 0 ? 0.0 : trunc(num))
            if intLimit < 0 {
                vm.iteratorCloseAbrupt(vm.tempRoot(at: iterIdx))
                throw VMError.jsException("RangeError: Iterator.prototype.\(method) limit must be non-negative")
            }
            return intLimit
        }

        func parsePositiveChunkSizeClosing(_ vm: JSVM, iterIdx: Int, sizeVal: JSValue, method: String) throws -> Int {
            guard let d = sizeVal.asNumber, d.isFinite, trunc(d) == d else {
                vm.iteratorCloseAbrupt(vm.tempRoot(at: iterIdx))
                throw VMError.jsException("TypeError: Iterator.prototype.\(method) size must be an integer")
            }
            if d < 1.0 || d > Double(UInt32.max) {
                vm.iteratorCloseAbrupt(vm.tempRoot(at: iterIdx))
                throw VMError.jsException("RangeError: Iterator.prototype.\(method) size out of range")
            }
            return Int(d)
        }

        // 2. Iterator Constructor (abstract, subclassable)
        let iterProtoVal = JSValue.object(iteratorProto)
        let iterCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Abstract class Iterator not directly constructable")
        }, name: "Iterator", length: 0, isConstructor: true, constructor: { vm, _, _ in
            let nt = vm.currentNewTarget
            if nt.isUndefined || nt == vm.defaultIteratorCtor {
                throw VMError.jsException("TypeError: Abstract class Iterator not directly constructable")
            }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.iteratorProto)
            return .object(objPtr)
        }, prototype: iteratorProto)
        self.defaultIteratorCtor = iterCtor

        // 3. Iterator.prototype.constructor & [Symbol.toStringTag] accessors (ES2025)
        let iterCtorGet = try registerNativeFunction({ vm, _, _ in
            vm.defaultIteratorCtor
        }, name: "get constructor", length: 0)
        let iterCtorSet = try registerNativeFunction({ vm, thisVal, args in
            try vm.setterThatIgnoresPrototypeProperties(
                thisVal: thisVal,
                homePtr: vm.iteratorProto,
                key: "constructor",
                value: args.first ?? .undefined
            )
            return .undefined
        }, name: "set constructor", length: 1)
        try defineJSAccessor(on: iterProtoVal, name: "constructor", getter: iterCtorGet, setter: iterCtorSet, mergeExisting: false, attrs: [.configurable])

        let iterTagGet = try registerNativeFunction({ vm, _, _ in
            try vm.allocString("Iterator")
        }, name: "get [Symbol.toStringTag]", length: 0)
        let iterTagSet = try registerNativeFunction({ vm, thisVal, args in
            try vm.setterThatIgnoresPrototypeProperties(
                thisVal: thisVal,
                homePtr: vm.iteratorProto,
                key: JSVM.symToStringTag,
                value: args.first ?? .undefined
            )
            return .undefined
        }, name: "set [Symbol.toStringTag]", length: 1)
        try defineJSAccessor(on: iterProtoVal, name: JSVM.symToStringTag, getter: iterTagGet, setter: iterTagSet, mergeExisting: false, attrs: [.configurable])

        // Iterator.prototype[Symbol.dispose]()
        try defineBuiltin(iterProtoVal, name: "\(JSVM.symPrefix)dispose", value: try registerNativeFunction({ vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let retFn = try getMethod(vm, mark, atomId: returnAtom)
            if !retFn.isUndefined {
                let rIdx = vm.pushTempRoot(retFn)
                _ = try vm.call(vm.tempRoot(at: rIdx), thisVal: vm.tempRoot(at: mark), args: [])
            }
            return .undefined
        }, name: "[Symbol.dispose]", length: 0), attrs: .builtinMethod)

        // 4. %WrapForValidIteratorPrototype% & Iterator.from(O)
        let wrapProtoVal = JSValue.object(wrapForValidIteratorProto)
        try defineBuiltin(wrapProtoVal, name: "next", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let itVal = vm.readOwnInternalSlot(thisVal, atomId: wrapIterAtom),
                  let nxVal = vm.readOwnInternalSlot(thisVal, atomId: wrapNextAtom) else {
                throw VMError.jsException("TypeError: Method %WrapForValidIteratorPrototype%.next called on incompatible receiver")
            }
            guard vm.isCallable(nxVal) else {
                throw VMError.jsException("TypeError: Iterator next is not a function")
            }
            let mark = vm.pushTempRoot(itVal)
            let nxIdx = vm.pushTempRoot(nxVal)
            defer { vm.popTempRoots(to: mark) }
            return try vm.call(vm.tempRoot(at: nxIdx), thisVal: vm.tempRoot(at: mark), args: [])
        }, name: "next", length: 0), attrs: .builtinMethod)

        try defineBuiltin(wrapProtoVal, name: "return", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let itVal = vm.readOwnInternalSlot(thisVal, atomId: wrapIterAtom) else {
                throw VMError.jsException("TypeError: Method %WrapForValidIteratorPrototype%.return called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(itVal)
            defer { vm.popTempRoots(to: mark) }
            let retFn = try getMethod(vm, mark, atomId: returnAtom)
            if retFn.isUndefined {
                return try makeResult(vm, value: .undefined, done: true)
            }
            let rIdx = vm.pushTempRoot(retFn)
            return try vm.call(vm.tempRoot(at: rIdx), thisVal: vm.tempRoot(at: mark), args: [])
        }, name: "return", length: 0), attrs: .builtinMethod)

        try defineBuiltin(iterCtor, name: "from", value: try registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            let mark = vm.pushTempRoot(arg)
            defer { vm.popTempRoots(to: mark) }
            let (itIdx, nxIdx) = try getIteratorFlattenable(vm, objIdx: mark, rejectStrings: false)
            if vm.instanceOf(vm.tempRoot(at: itIdx), vm.defaultIteratorCtor) {
                return vm.tempRoot(at: itIdx)
            }
            let wrapPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.wrapForValidIteratorProto)
            let wrapIdx = vm.pushTempRoot(.object(wrapPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: wrapIdx), atomId: wrapIterAtom, value: vm.tempRoot(at: itIdx), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: wrapIdx), atomId: wrapNextAtom, value: vm.tempRoot(at: nxIdx), attrs: [])
            return vm.tempRoot(at: wrapIdx)
        }, name: "from", length: 1), attrs: .builtinMethod)

        // 5. %IteratorHelperPrototype%
        // ihKind: 0=map, 1=filter, 2=take, 3=drop, 4=flatMap, 5=concat, 6=chunks, 7=windows, 8=zip, 9=zipKeyed
        // ihState: 0=suspendedStart, 1=suspendedYield, 2=executing, 3=completed
        let ihProtoVal = JSValue.object(iteratorHelperProto)
        try defineBuiltin(ihProtoVal, name: JSVM.symToStringTag, value: try allocString("Iterator Helper", oldGen: true), attrs: .builtinMeta)

        func makeIterHelper(
            _ vm: JSVM,
            kind: Int,
            iterIdx: Int,
            nextIdx: Int,
            fnIdx: Int,
            countVal: Double = 0,
            itemsIdx: Int = -1,
            methodsIdx: Int = -1,
            auxVal: JSValue = .undefined,
            aux2Val: JSValue = .undefined
        ) throws -> JSValue {
            let mark = vm.tempRoots.count
            let a1Idx = vm.pushTempRoot(auxVal)
            let a2Idx = vm.pushTempRoot(aux2Val)
            defer { vm.popTempRoots(to: mark) }
            let ptr = try vm.allocObjectCell(inlineCap: 12, proto: vm.iteratorHelperProto)
            let idx = vm.pushTempRoot(.object(ptr))
            try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihKindAtom, value: .number(Double(kind)), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihStateAtom, value: .number(0), attrs: [])
            if iterIdx >= 0 {
                try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihIterAtom, value: vm.tempRoot(at: iterIdx), attrs: [])
            }
            if nextIdx >= 0 {
                try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihNextAtom, value: vm.tempRoot(at: nextIdx), attrs: [])
            }
            if fnIdx >= 0 {
                try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihFnAtom, value: vm.tempRoot(at: fnIdx), attrs: [])
            }
            try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihCountAtom, value: .number(countVal), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihInnerIterAtom, value: .undefined, attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihInnerNextAtom, value: .undefined, attrs: [])
            if itemsIdx >= 0 {
                try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihItemsAtom, value: vm.tempRoot(at: itemsIdx), attrs: [])
            }
            if methodsIdx >= 0 {
                try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihMethodsAtom, value: vm.tempRoot(at: methodsIdx), attrs: [])
            }
            if !vm.tempRoot(at: a1Idx).isUndefined {
                try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihAuxAtom, value: vm.tempRoot(at: a1Idx), attrs: [])
            }
            if !vm.tempRoot(at: a2Idx).isUndefined {
                try vm.defineOwnProperty(vm.tempRoot(at: idx), atomId: ihAux2Atom, value: vm.tempRoot(at: a2Idx), attrs: [])
            }
            return vm.tempRoot(at: idx)
        }

        try defineBuiltin(ihProtoVal, name: "next", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let stateVal = vm.readOwnInternalSlot(thisVal, atomId: ihStateAtom),
                  let kindVal = vm.readOwnInternalSlot(thisVal, atomId: ihKindAtom) else {
                throw VMError.jsException("TypeError: Method %IteratorHelperPrototype%.next called on incompatible receiver")
            }
            let state = Int(stateVal.asNumber ?? 3)
            if state == 2 {
                throw VMError.jsException("TypeError: Generator is already running")
            }
            if state == 3 {
                return try makeResult(vm, value: .undefined, done: true)
            }
            let kind = Int(kindVal.asNumber ?? 0)
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(2), attrs: [])

            do {
                switch kind {
                case 0: // map
                    let itIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihIterAtom) ?? .undefined)
                    let nxIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihNextAtom) ?? .undefined)
                    let fnIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihFnAtom) ?? .undefined)
                    guard let val = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        return try makeResult(vm, value: .undefined, done: true)
                    }
                    let valIdx = vm.pushTempRoot(val)
                    let counter = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 0
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihCountAtom, value: .number(counter + 1), attrs: [])
                    let mapped: JSValue
                    do {
                        mapped = try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: valIdx), .number(counter)])
                    } catch {
                        vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                        throw error
                    }
                    let mIdx = vm.pushTempRoot(mapped)
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                    return try makeResult(vm, value: vm.tempRoot(at: mIdx), done: false)

                case 1: // filter
                    let itIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihIterAtom) ?? .undefined)
                    let nxIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihNextAtom) ?? .undefined)
                    let fnIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihFnAtom) ?? .undefined)
                    while true {
                        try checkIterFuel(vm)
                        guard let val = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                            return try makeResult(vm, value: .undefined, done: true)
                        }
                        let valIdx = vm.pushTempRoot(val)
                        let counter = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 0
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihCountAtom, value: .number(counter + 1), attrs: [])
                        let selected: JSValue
                        do {
                            selected = try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: valIdx), .number(counter)])
                        } catch {
                            vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                            throw error
                        }
                        if vm.isTruthy(selected) {
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                            return try makeResult(vm, value: vm.tempRoot(at: valIdx), done: false)
                        }
                        vm.popTempRoots(to: valIdx)
                    }

                case 2: // take
                    let itIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihIterAtom) ?? .undefined)
                    let nxIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihNextAtom) ?? .undefined)
                    let rem = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 0
                    if rem == 0 {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        try iteratorCloseNormal(vm, iterIdx: itIdx)
                        return try makeResult(vm, value: .undefined, done: true)
                    }
                    if rem.isFinite {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihCountAtom, value: .number(rem - 1), attrs: [])
                    }
                    guard let val = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        return try makeResult(vm, value: .undefined, done: true)
                    }
                    let valIdx = vm.pushTempRoot(val)
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                    return try makeResult(vm, value: vm.tempRoot(at: valIdx), done: false)

                case 3: // drop
                    let itIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihIterAtom) ?? .undefined)
                    let nxIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihNextAtom) ?? .undefined)
                    var rem = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 0
                    while rem > 0 {
                        try checkIterFuel(vm)
                        if rem.isFinite {
                            rem -= 1
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihCountAtom, value: .number(rem), attrs: [])
                        }
                        guard let _ = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                            return try makeResult(vm, value: .undefined, done: true)
                        }
                    }
                    guard let val = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        return try makeResult(vm, value: .undefined, done: true)
                    }
                    let valIdx = vm.pushTempRoot(val)
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                    return try makeResult(vm, value: vm.tempRoot(at: valIdx), done: false)

                case 4: // flatMap
                    let itIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihIterAtom) ?? .undefined)
                    let nxIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihNextAtom) ?? .undefined)
                    let fnIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihFnAtom) ?? .undefined)
                    while true {
                        try checkIterFuel(vm)
                        let curInner = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom) ?? .undefined
                        if !curInner.isUndefined {
                            let iiIdx = vm.pushTempRoot(curInner)
                            let inIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerNextAtom) ?? .undefined)
                            let innerVal: JSValue?
                            do {
                                innerVal = try iteratorStepValue(vm, iterIdx: iiIdx, nextIdx: inIdx)
                            } catch {
                                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: .undefined, attrs: [])
                                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerNextAtom, value: .undefined, attrs: [])
                                vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                                throw error
                            }
                            if let v = innerVal {
                                let vIdx = vm.pushTempRoot(v)
                                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                                return try makeResult(vm, value: vm.tempRoot(at: vIdx), done: false)
                            }
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: .undefined, attrs: [])
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerNextAtom, value: .undefined, attrs: [])
                            vm.popTempRoots(to: iiIdx)
                        }
                        guard let outerVal = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                            return try makeResult(vm, value: .undefined, done: true)
                        }
                        let oIdx = vm.pushTempRoot(outerVal)
                        let counter = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 0
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihCountAtom, value: .number(counter + 1), attrs: [])
                        let mapped: JSValue
                        do {
                            mapped = try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: oIdx), .number(counter)])
                        } catch {
                            vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                            throw error
                        }
                        let mIdx = vm.pushTempRoot(mapped)
                        let (innerItIdx, innerNxIdx): (Int, Int)
                        do {
                            (innerItIdx, innerNxIdx) = try getIteratorFlattenable(vm, objIdx: mIdx, rejectStrings: true)
                        } catch {
                            vm.iteratorCloseAbrupt(vm.tempRoot(at: itIdx))
                            throw error
                        }
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: vm.tempRoot(at: innerItIdx), attrs: [])
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerNextAtom, value: vm.tempRoot(at: innerNxIdx), attrs: [])
                        vm.popTempRoots(to: oIdx)
                    }

                case 5: // concat
                    let itemsIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihItemsAtom) ?? .undefined)
                    let methodsIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihMethodsAtom) ?? .undefined)
                    let totalItems = vm.getArrayLikeLength(vm.tempRoot(at: itemsIdx))
                    while true {
                        try checkIterFuel(vm)
                        let curInner = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom) ?? .undefined
                        if !curInner.isUndefined {
                            let iiIdx = vm.pushTempRoot(curInner)
                            let inIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerNextAtom) ?? .undefined)
                            if let v = try iteratorStepValue(vm, iterIdx: iiIdx, nextIdx: inIdx) {
                                let vIdx = vm.pushTempRoot(v)
                                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                                return try makeResult(vm, value: vm.tempRoot(at: vIdx), done: false)
                            }
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: .undefined, attrs: [])
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerNextAtom, value: .undefined, attrs: [])
                            vm.popTempRoots(to: iiIdx)
                        }
                        let pos = Int(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 0)
                        if pos >= totalItems {
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                            return try makeResult(vm, value: .undefined, done: true)
                        }
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihCountAtom, value: .number(Double(pos + 1)), attrs: [])
                        let itemVal = vm.getIndexedElement(vm.tempRoot(at: itemsIdx), index: pos)
                        let methodVal = vm.getIndexedElement(vm.tempRoot(at: methodsIdx), index: pos)
                        let itemRoot = vm.pushTempRoot(itemVal)
                        let methodRoot = vm.pushTempRoot(methodVal)
                        let iterObj = try vm.call(vm.tempRoot(at: methodRoot), thisVal: vm.tempRoot(at: itemRoot), args: [])
                        guard iterObj.isObject || iterObj.isClosure else {
                            throw VMError.jsException("TypeError: Iterator is not an object")
                        }
                        let iterObjIdx = vm.pushTempRoot(iterObj)
                        let nextMethod = try vm.getPropertyThrowing(vm.tempRoot(at: iterObjIdx), atomId: nextAtom)
                        let nextMIdx = vm.pushTempRoot(nextMethod)
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: vm.tempRoot(at: iterObjIdx), attrs: [])
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerNextAtom, value: vm.tempRoot(at: nextMIdx), attrs: [])
                        vm.popTempRoots(to: itemRoot)
                    }

                case 6: // chunks
                    if vm.isTruthy(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom) ?? .bool(false)) {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        return try makeResult(vm, value: .undefined, done: true)
                    }
                    let itIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihIterAtom) ?? .undefined)
                    let nxIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihNextAtom) ?? .undefined)
                    let chunkSize = Int(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 1)
                    let chunkArr = try vm.allocArray(capacity: min(chunkSize, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let chunkIdx = vm.pushTempRoot(chunkArr)
                    var count = 0
                    var hitDone = false
                    while count < chunkSize {
                        try checkIterFuel(vm)
                        guard let v = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                            hitDone = true
                            break
                        }
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: chunkIdx), element: v)
                        count += 1
                    }
                    if count == 0 {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        return try makeResult(vm, value: .undefined, done: true)
                    }
                    if hitDone {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: .bool(true), attrs: [])
                    }
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                    return try makeResult(vm, value: vm.tempRoot(at: chunkIdx), done: false)

                case 7: // windows
                    if vm.isTruthy(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom) ?? .bool(false)) {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        return try makeResult(vm, value: .undefined, done: true)
                    }
                    let itIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihIterAtom) ?? .undefined)
                    let nxIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihNextAtom) ?? .undefined)
                    let winSize = Int(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 1)
                    let allowPartial = vm.isTruthy(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihAuxAtom) ?? .bool(false))
                    var bufVal = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihItemsAtom) ?? .undefined
                    if bufVal.isUndefined {
                        bufVal = try vm.allocArray(capacity: min(winSize, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let bTmp = vm.pushTempRoot(bufVal)
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihItemsAtom, value: vm.tempRoot(at: bTmp), attrs: [])
                        bufVal = vm.tempRoot(at: bTmp)
                        vm.popTempRoots(to: bTmp)
                    }
                    let bufIdx = vm.pushTempRoot(bufVal)
                    let curBufLen = vm.getArrayLikeLength(vm.tempRoot(at: bufIdx))
                    if curBufLen == winSize {
                        guard let v = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                            return try makeResult(vm, value: .undefined, done: true)
                        }
                        let vIdx = vm.pushTempRoot(v)
                        let nextBuf = try vm.allocArray(capacity: min(winSize, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let nbIdx = vm.pushTempRoot(nextBuf)
                        let outArr = try vm.allocArray(capacity: min(winSize, 4096), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let outIdx = vm.pushTempRoot(outArr)
                        for i in 1..<winSize {
                            let el = vm.getIndexedElement(vm.tempRoot(at: bufIdx), index: i)
                            let elIdx = vm.pushTempRoot(el)
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: nbIdx), element: vm.tempRoot(at: elIdx))
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: elIdx))
                            vm.popTempRoots(to: elIdx)
                        }
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: nbIdx), element: vm.tempRoot(at: vIdx))
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: vIdx))
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihItemsAtom, value: vm.tempRoot(at: nbIdx), attrs: [])
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                        return try makeResult(vm, value: vm.tempRoot(at: outIdx), done: false)
                    } else {
                        var hitDone = false
                        var filled = curBufLen
                        while filled < winSize {
                            try checkIterFuel(vm)
                            guard let v = try iteratorStepValue(vm, iterIdx: itIdx, nextIdx: nxIdx) else {
                                hitDone = true
                                break
                            }
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: bufIdx), element: v)
                            filled += 1
                        }
                        if filled == 0 || (hitDone && !allowPartial) {
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                            return try makeResult(vm, value: .undefined, done: true)
                        }
                        if hitDone {
                            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: .bool(true), attrs: [])
                        }
                        let outArr = try vm.allocArray(capacity: filled, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        let outIdx = vm.pushTempRoot(outArr)
                        for i in 0..<filled {
                            let el = vm.getIndexedElement(vm.tempRoot(at: bufIdx), index: i)
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: el)
                        }
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                        return try makeResult(vm, value: vm.tempRoot(at: outIdx), done: false)
                    }

                case 8, 9: // zip (8), zipKeyed (9)
                    let itersIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihItemsAtom) ?? .undefined)
                    let nextsIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihMethodsAtom) ?? .undefined)
                    let openIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom) ?? .undefined)
                    let padIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihAuxAtom) ?? .undefined)
                    let keysIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihAux2Atom) ?? .undefined)
                    let zipMode = Int(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihCountAtom)?.asNumber ?? 0) // 0=shortest, 1=longest, 2=strict
                    let iterCount = vm.getArrayLikeLength(vm.tempRoot(at: itersIdx))
                    if iterCount == 0 {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        return try makeResult(vm, value: .undefined, done: true)
                    }

                    let resultsArr = try vm.allocArray(capacity: iterCount, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let resultsIdx = vm.pushTempRoot(resultsArr)
                    var anyOpenRemaining = false

                    for i in 0..<iterCount {
                        let isOpen = vm.isTruthy(vm.getIndexedElement(vm.tempRoot(at: openIdx), index: i))
                        if !isOpen {
                            // Only reachable in mode == 1 ("longest")
                            let padVal = vm.getIndexedElement(vm.tempRoot(at: padIdx), index: i)
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: resultsIdx), element: padVal)
                            continue
                        }
                        let itVal = vm.getIndexedElement(vm.tempRoot(at: itersIdx), index: i)
                        let nxVal = vm.getIndexedElement(vm.tempRoot(at: nextsIdx), index: i)
                        let iItIdx = vm.pushTempRoot(itVal)
                        let iNxIdx = vm.pushTempRoot(nxVal)
                        let stepVal: JSValue?
                        do {
                            stepVal = try iteratorStepValue(vm, iterIdx: iItIdx, nextIdx: iNxIdx)
                        } catch {
                            try? vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: openIdx), index: i, value: .bool(false))
                            iteratorCloseAllAbrupt(vm, itersIdx: itersIdx, openIdx: openIdx)
                            throw error
                        }
                        vm.popTempRoots(to: iItIdx)
                        if let v = stepVal {
                            anyOpenRemaining = true
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: resultsIdx), element: v)
                        } else {
                            try vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: openIdx), index: i, value: .bool(false))
                            if zipMode == 0 {
                                // shortest: close all remaining open iterators in reverse order
                                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                                try iteratorCloseAllNormal(vm, itersIdx: itersIdx, openIdx: openIdx)
                                return try makeResult(vm, value: .undefined, done: true)
                            } else if zipMode == 2 {
                                // strict
                                if i == 0 {
                                    for k in 1..<iterCount {
                                        let kItIdx = vm.pushTempRoot(vm.getIndexedElement(vm.tempRoot(at: itersIdx), index: k))
                                        let kNxIdx = vm.pushTempRoot(vm.getIndexedElement(vm.tempRoot(at: nextsIdx), index: k))
                                        let kVal: JSValue?
                                        do {
                                            kVal = try iteratorStepValue(vm, iterIdx: kItIdx, nextIdx: kNxIdx)
                                        } catch {
                                            try? vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: openIdx), index: k, value: .bool(false))
                                            iteratorCloseAllAbrupt(vm, itersIdx: itersIdx, openIdx: openIdx)
                                            throw error
                                        }
                                        vm.popTempRoots(to: kItIdx)
                                        if kVal == nil {
                                            try vm.arraySetDenseElement(arrayVal: vm.tempRoot(at: openIdx), index: k, value: .bool(false))
                                        } else {
                                            iteratorCloseAllAbrupt(vm, itersIdx: itersIdx, openIdx: openIdx)
                                            throw VMError.jsException("TypeError: Iterator.zip strict mode requires all iterators to have the same length")
                                        }
                                    }
                                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                                    return try makeResult(vm, value: .undefined, done: true)
                                } else {
                                    iteratorCloseAllAbrupt(vm, itersIdx: itersIdx, openIdx: openIdx)
                                    throw VMError.jsException("TypeError: Iterator.zip strict mode requires all iterators to have the same length")
                                }
                            } else {
                                // longest
                                let padVal = vm.getIndexedElement(vm.tempRoot(at: padIdx), index: i)
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: resultsIdx), element: padVal)
                            }
                        }
                    }

                    if !anyOpenRemaining {
                        try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                        return try makeResult(vm, value: .undefined, done: true)
                    }

                    let yieldVal: JSValue
                    if kind == 8 {
                        yieldVal = vm.tempRoot(at: resultsIdx)
                    } else {
                        let outObjPtr = try vm.allocObjectCell(inlineCap: UInt16(min(max(iterCount, 4), 16)), proto: .null)
                        let outObjIdx = vm.pushTempRoot(.object(outObjPtr))
                        for i in 0..<iterCount {
                            let kVal = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                            let vVal = vm.getIndexedElement(vm.tempRoot(at: resultsIdx), index: i)
                            let vRoot = vm.pushTempRoot(vVal)
                            let keyStr = try vm.toPropertyKey(kVal)
                            try vm.defineOwnProperty(vm.tempRoot(at: outObjIdx), atomId: vm.internAtom(keyStr), value: vm.tempRoot(at: vRoot), attrs: .defaultData)
                            vm.popTempRoots(to: vRoot)
                        }
                        yieldVal = vm.tempRoot(at: outObjIdx)
                    }
                    let yIdx = vm.pushTempRoot(yieldVal)
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(1), attrs: [])
                    return try makeResult(vm, value: vm.tempRoot(at: yIdx), done: false)

                default:
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                    return try makeResult(vm, value: .undefined, done: true)
                }
            } catch {
                try? vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
                throw error
            }
        }, name: "next", length: 0), attrs: .builtinMethod)

        try defineBuiltin(ihProtoVal, name: "return", value: try registerNativeFunction({ vm, thisVal, _ in
            guard let stateVal = vm.readOwnInternalSlot(thisVal, atomId: ihStateAtom),
                  let kindVal = vm.readOwnInternalSlot(thisVal, atomId: ihKindAtom) else {
                throw VMError.jsException("TypeError: Method %IteratorHelperPrototype%.return called on incompatible receiver")
            }
            let state = Int(stateVal.asNumber ?? 3)
            if state == 2 {
                throw VMError.jsException("TypeError: Generator is already running")
            }
            if state == 3 {
                return try makeResult(vm, value: .undefined, done: true)
            }
            let kind = Int(kindVal.asNumber ?? 0)
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }

            // Spec 27.1.2.1.2:
            // - suspended-start (state == 0): set state = completed (3) BEFORE closing underlying iterator(s)
            // - suspended-yield (state == 1): GeneratorResumeAbrupt sets state = executing (2) during close, then completed (3)
            let duringCloseState: Double = (state == 0) ? 3.0 : 2.0
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(duringCloseState), attrs: [])
            defer {
                try? vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihStateAtom, value: .number(3), attrs: [])
            }

            if kind == 5 {
                // concat: only close active inner iterator if one is open
                if state == 1, let inner = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom), !inner.isUndefined {
                    let iiIdx = vm.pushTempRoot(inner)
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: .undefined, attrs: [])
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerNextAtom, value: .undefined, attrs: [])
                    try iteratorCloseNormal(vm, iterIdx: iiIdx)
                }
                return try makeResult(vm, value: .undefined, done: true)
            }

            if kind == 8 || kind == 9 {
                // zip / zipKeyed: close all still-open input iterators in reverse order
                let itersIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihItemsAtom) ?? .undefined)
                let openIdx = vm.pushTempRoot(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom) ?? .undefined)
                try iteratorCloseAllNormal(vm, itersIdx: itersIdx, openIdx: openIdx)
                return try makeResult(vm, value: .undefined, done: true)
            }

            if (kind == 6 || kind == 7),
               vm.isTruthy(vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom) ?? .bool(false)) {
                // chunks / windows already received done:true from underlying before yielding final partial chunk/window
                return try makeResult(vm, value: .undefined, done: true)
            }

            let outer = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihIterAtom) ?? .undefined
            let outerIdx = vm.pushTempRoot(outer)
            if kind == 4 && state == 1,
               let inner = vm.readOwnInternalSlot(vm.tempRoot(at: mark), atomId: ihInnerIterAtom),
               !inner.isUndefined {
                let iiIdx = vm.pushTempRoot(inner)
                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerIterAtom, value: .undefined, attrs: [])
                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: ihInnerNextAtom, value: .undefined, attrs: [])
                do {
                    try iteratorCloseNormal(vm, iterIdx: iiIdx)
                } catch {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: outerIdx))
                    throw error
                }
            }
            if !vm.tempRoot(at: outerIdx).isUndefined {
                try iteratorCloseNormal(vm, iterIdx: outerIdx)
            }
            return try makeResult(vm, value: .undefined, done: true)
        }, name: "return", length: 0), attrs: .builtinMethod)

        // 6. Iterator.concat(...items)
        try defineBuiltin(iterCtor, name: "concat", value: try registerNativeFunction({ vm, _, args in
            let mark = vm.tempRoots.count
            var argRoots: [Int] = []
            argRoots.reserveCapacity(args.count)
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }

            let itemsArr = try vm.allocArray(capacity: max(args.count, 2), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let itemsIdx = vm.pushTempRoot(itemsArr)
            let methodsArr = try vm.allocArray(capacity: max(args.count, 2), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let methodsIdx = vm.pushTempRoot(methodsArr)

            for r in argRoots {
                let item = vm.tempRoot(at: r)
                guard item.isObject || item.isClosure else {
                    throw VMError.jsException("TypeError: Iterator.concat argument is not an object")
                }
                let method = try getMethod(vm, r, atomId: symIterAtom)
                guard !method.isUndefined else {
                    throw VMError.jsException("TypeError: Iterator.concat argument is not iterable")
                }
                let mIdx = vm.pushTempRoot(method)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: itemsIdx), element: vm.tempRoot(at: r))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: methodsIdx), element: vm.tempRoot(at: mIdx))
                vm.popTempRoots(to: mIdx)
            }
            return try makeIterHelper(vm, kind: 5, iterIdx: -1, nextIdx: -1, fnIdx: -1, countVal: 0, itemsIdx: itemsIdx, methodsIdx: methodsIdx)
        }, name: "concat", length: 0), attrs: .builtinMethod)

        // 6b. Iterator.zip(iterables [, options]) & Iterator.zipKeyed(iterables [, options])
        func parseZipOptions(_ vm: JSVM, optIdx: Int) throws -> (mode: Int, padOptIdx: Int) {
            let optVal = optIdx >= 0 ? vm.tempRoot(at: optIdx) : .undefined
            if optVal.isUndefined {
                return (0, -1)
            }
            guard optVal.isObject || optVal.isClosure else {
                throw VMError.jsException("TypeError: Iterator.zip options must be an object or undefined")
            }
            let modeVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("mode"))
            let mode: Int
            if modeVal.isUndefined {
                mode = 0
            } else if let modeStr = vm.readString(modeVal) {
                switch modeStr {
                case "shortest": mode = 0
                case "longest": mode = 1
                case "strict": mode = 2
                default:
                    throw VMError.jsException("TypeError: Invalid Iterator.zip mode '\(modeStr)'")
                }
            } else {
                throw VMError.jsException("TypeError: Invalid Iterator.zip mode")
            }
            var padOptIdx = -1
            if mode == 1 {
                let padVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("padding"))
                if !padVal.isUndefined {
                    guard padVal.isObject || padVal.isClosure else {
                        throw VMError.jsException("TypeError: Iterator.zip padding must be an object or undefined")
                    }
                    padOptIdx = vm.pushTempRoot(padVal)
                }
            }
            return (mode, padOptIdx)
        }

        try defineBuiltin(iterCtor, name: "zip", value: try registerNativeFunction({ vm, _, args in
            let iterablesArg = args.first ?? .undefined
            guard iterablesArg.isObject || iterablesArg.isClosure else {
                throw VMError.jsException("TypeError: Iterator.zip iterables must be an object")
            }
            let mark = vm.pushTempRoot(iterablesArg)
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            let (mode, padOptIdx) = try parseZipOptions(vm, optIdx: optIdx)

            // GetIterator(iterables, sync)
            let iterMethod = try getMethod(vm, mark, atomId: symIterAtom)
            guard !iterMethod.isUndefined else {
                throw VMError.jsException("TypeError: Iterator.zip iterables is not iterable")
            }
            let imIdx = vm.pushTempRoot(iterMethod)
            let outerIter = try vm.call(vm.tempRoot(at: imIdx), thisVal: vm.tempRoot(at: mark), args: [])
            guard outerIter.isObject || outerIter.isClosure else {
                throw VMError.jsException("TypeError: Iterator is not an object")
            }
            let outerItIdx = vm.pushTempRoot(outerIter)
            let outerNxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: outerItIdx), atomId: nextAtom))

            let itersArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let itersIdx = vm.pushTempRoot(itersArr)
            let nextsArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let nextsIdx = vm.pushTempRoot(nextsArr)
            let openArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let openIdx = vm.pushTempRoot(openArr)

            var outerDone = true
            do {
                while true {
                    try checkIterFuel(vm)
                    outerDone = true
                    guard let item = try iteratorStepValue(vm, iterIdx: outerItIdx, nextIdx: outerNxIdx) else {
                        break
                    }
                    outerDone = false
                    let itemIdx = vm.pushTempRoot(item)
                    let (itIdx, nxIdx) = try getIteratorFlattenable(vm, objIdx: itemIdx, rejectStrings: true)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: itersIdx), element: vm.tempRoot(at: itIdx))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: nextsIdx), element: vm.tempRoot(at: nxIdx))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: openIdx), element: .bool(true))
                    vm.popTempRoots(to: itemIdx)
                }
            } catch {
                iteratorCloseAllAbrupt(vm, itersIdx: itersIdx)
                if !outerDone {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: outerItIdx))
                }
                throw error
            }

            let count = vm.getArrayLikeLength(vm.tempRoot(at: itersIdx))
            let padArr = try vm.allocArray(capacity: max(count, 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let padIdx = vm.pushTempRoot(padArr)
            if mode == 1 {
                if padOptIdx < 0 {
                    for _ in 0..<count {
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: padIdx), element: .undefined)
                    }
                } else {
                    var padIterIdx = -1
                    var padDone = true
                    do {
                        let pMethod = try getMethod(vm, padOptIdx, atomId: symIterAtom)
                        guard !pMethod.isUndefined else {
                            throw VMError.jsException("TypeError: Iterator.zip padding is not iterable")
                        }
                        let pmIdx = vm.pushTempRoot(pMethod)
                        let pIter = try vm.call(vm.tempRoot(at: pmIdx), thisVal: vm.tempRoot(at: padOptIdx), args: [])
                        guard pIter.isObject || pIter.isClosure else {
                            throw VMError.jsException("TypeError: Padding iterator is not an object")
                        }
                        padIterIdx = vm.pushTempRoot(pIter)
                        let pNxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: padIterIdx), atomId: nextAtom))
                        padDone = false
                        var taken = 0
                        while taken < count {
                            try checkIterFuel(vm)
                            padDone = true
                            guard let pv = try iteratorStepValue(vm, iterIdx: padIterIdx, nextIdx: pNxIdx) else {
                                break
                            }
                            padDone = false
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: padIdx), element: pv)
                            taken += 1
                        }
                        while taken < count {
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: padIdx), element: .undefined)
                            taken += 1
                        }
                        if !padDone {
                            padDone = true
                            try iteratorCloseNormal(vm, iterIdx: padIterIdx)
                        }
                    } catch {
                        if !padDone && padIterIdx >= 0 {
                            vm.iteratorCloseAbrupt(vm.tempRoot(at: padIterIdx))
                        }
                        iteratorCloseAllAbrupt(vm, itersIdx: itersIdx)
                        throw error
                    }
                }
            }

            let helper = try makeIterHelper(
                vm,
                kind: 8,
                iterIdx: -1,
                nextIdx: -1,
                fnIdx: -1,
                countVal: Double(mode),
                itemsIdx: itersIdx,
                methodsIdx: nextsIdx,
                auxVal: vm.tempRoot(at: padIdx)
            )
            let hIdx = vm.pushTempRoot(helper)
            try vm.defineOwnProperty(vm.tempRoot(at: hIdx), atomId: ihInnerIterAtom, value: vm.tempRoot(at: openIdx), attrs: [])
            return vm.tempRoot(at: hIdx)
        }, name: "zip", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterCtor, name: "zipKeyed", value: try registerNativeFunction({ vm, _, args in
            let iterablesArg = args.first ?? .undefined
            guard iterablesArg.isObject || iterablesArg.isClosure else {
                throw VMError.jsException("TypeError: Iterator.zipKeyed iterables must be an object")
            }
            let mark = vm.pushTempRoot(iterablesArg)
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            let (mode, padOptIdx) = try parseZipOptions(vm, optIdx: optIdx)

            // [[OwnPropertyKeys]]()
            let allKeys: JSValue
            if vm.isProxyValue(vm.tempRoot(at: mark)) {
                allKeys = try vm.proxyOwnKeys(proxy: vm.tempRoot(at: mark))
            } else {
                let names = try vm.ownPropertyNamesArray(vm.tempRoot(at: mark), onlyEnumerable: false)
                let nIdx = vm.pushTempRoot(names)
                let syms = try vm.ownPropertySymbolsArray(vm.tempRoot(at: mark))
                let sIdx = vm.pushTempRoot(syms)
                let slen = vm.getArrayLikeLength(syms)
                for i in 0..<slen {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: nIdx), element: vm.getIndexedElement(vm.tempRoot(at: sIdx), index: i))
                }
                allKeys = vm.tempRoot(at: nIdx)
                vm.popTempRoots(to: nIdx)
            }
            let allKeysIdx = vm.pushTempRoot(allKeys)
            let keyCount = vm.getArrayLikeLength(allKeys)

            let keysArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let keysIdx = vm.pushTempRoot(keysArr)
            let itersArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let itersIdx = vm.pushTempRoot(itersArr)
            let nextsArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let nextsIdx = vm.pushTempRoot(nextsArr)
            let openArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let openIdx = vm.pushTempRoot(openArr)

            do {
                for ki in 0..<keyCount {
                    let kVal = vm.getIndexedElement(vm.tempRoot(at: allKeysIdx), index: ki)
                    let kIdx = vm.pushTempRoot(kVal)
                    let keyStr = try vm.toPropertyKey(vm.tempRoot(at: kIdx))
                    guard let desc = try vm.getOwnPropertyDescriptorInfo(vm.tempRoot(at: mark), key: keyStr) else {
                        vm.popTempRoots(to: kIdx)
                        continue
                    }
                    let isEnum: Bool
                    switch desc {
                    case .data(_, let a), .accessor(_, _, let a): isEnum = a.contains(.enumerable)
                    }
                    if !isEnum {
                        vm.popTempRoots(to: kIdx)
                        continue
                    }
                    let propVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr))
                    if propVal.isUndefined {
                        vm.popTempRoots(to: kIdx)
                        continue
                    }
                    let pIdx = vm.pushTempRoot(propVal)
                    let (itIdx, nxIdx) = try getIteratorFlattenable(vm, objIdx: pIdx, rejectStrings: true)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: keysIdx), element: vm.tempRoot(at: kIdx))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: itersIdx), element: vm.tempRoot(at: itIdx))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: nextsIdx), element: vm.tempRoot(at: nxIdx))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: openIdx), element: .bool(true))
                    vm.popTempRoots(to: kIdx)
                }
            } catch {
                iteratorCloseAllAbrupt(vm, itersIdx: itersIdx)
                throw error
            }

            let count = vm.getArrayLikeLength(vm.tempRoot(at: itersIdx))
            let padArr = try vm.allocArray(capacity: max(count, 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let padIdx = vm.pushTempRoot(padArr)
            if mode == 1 {
                if padOptIdx < 0 {
                    for _ in 0..<count {
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: padIdx), element: .undefined)
                    }
                } else {
                    do {
                        for i in 0..<count {
                            let kVal = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                            let keyStr = try vm.toPropertyKey(kVal)
                            let pv = try vm.getPropertyThrowing(vm.tempRoot(at: padOptIdx), atomId: vm.internAtom(keyStr))
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: padIdx), element: pv)
                        }
                    } catch {
                        iteratorCloseAllAbrupt(vm, itersIdx: itersIdx)
                        throw error
                    }
                }
            }

            let helper = try makeIterHelper(
                vm,
                kind: 9,
                iterIdx: -1,
                nextIdx: -1,
                fnIdx: -1,
                countVal: Double(mode),
                itemsIdx: itersIdx,
                methodsIdx: nextsIdx,
                auxVal: vm.tempRoot(at: padIdx),
                aux2Val: vm.tempRoot(at: keysIdx)
            )
            let hIdx = vm.pushTempRoot(helper)
            try vm.defineOwnProperty(vm.tempRoot(at: hIdx), atomId: ihInnerIterAtom, value: vm.tempRoot(at: openIdx), attrs: [])
            return vm.tempRoot(at: hIdx)
        }, name: "zipKeyed", length: 1), attrs: .builtinMethod)

        // 7. Lazy Iterator.prototype Helpers: map, filter, take, drop, flatMap, chunks, windows
        try defineBuiltin(iterProtoVal, name: "map", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "map")
            let mark = vm.pushTempRoot(thisVal)
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: mark) }
            try requireCallableClosing(vm, iterIdx: mark, fn: vm.tempRoot(at: fnIdx), method: "map")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            return try makeIterHelper(vm, kind: 0, iterIdx: mark, nextIdx: nxIdx, fnIdx: fnIdx)
        }, name: "map", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "filter", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "filter")
            let mark = vm.pushTempRoot(thisVal)
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: mark) }
            try requireCallableClosing(vm, iterIdx: mark, fn: vm.tempRoot(at: fnIdx), method: "filter")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            return try makeIterHelper(vm, kind: 1, iterIdx: mark, nextIdx: nxIdx, fnIdx: fnIdx)
        }, name: "filter", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "take", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "take")
            let mark = vm.pushTempRoot(thisVal)
            let limIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let intLimit = try parseNonNegativeIntegerOrInfinityClosing(vm, iterIdx: mark, argIdx: limIdx, method: "take")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            return try makeIterHelper(vm, kind: 2, iterIdx: mark, nextIdx: nxIdx, fnIdx: -1, countVal: intLimit)
        }, name: "take", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "drop", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "drop")
            let mark = vm.pushTempRoot(thisVal)
            let limIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let intLimit = try parseNonNegativeIntegerOrInfinityClosing(vm, iterIdx: mark, argIdx: limIdx, method: "drop")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            return try makeIterHelper(vm, kind: 3, iterIdx: mark, nextIdx: nxIdx, fnIdx: -1, countVal: intLimit)
        }, name: "drop", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "flatMap", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "flatMap")
            let mark = vm.pushTempRoot(thisVal)
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: mark) }
            try requireCallableClosing(vm, iterIdx: mark, fn: vm.tempRoot(at: fnIdx), method: "flatMap")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            return try makeIterHelper(vm, kind: 4, iterIdx: mark, nextIdx: nxIdx, fnIdx: fnIdx)
        }, name: "flatMap", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "chunks", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "chunks")
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let size = try parsePositiveChunkSizeClosing(vm, iterIdx: mark, sizeVal: args.first ?? .undefined, method: "chunks")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            return try makeIterHelper(vm, kind: 6, iterIdx: mark, nextIdx: nxIdx, fnIdx: -1, countVal: Double(size))
        }, name: "chunks", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "windows", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "windows")
            let mark = vm.pushTempRoot(thisVal)
            let underIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let size = try parsePositiveChunkSizeClosing(vm, iterIdx: mark, sizeVal: args.first ?? .undefined, method: "windows")
            let allowPartial: Bool
            if underIdx < 0 || vm.tempRoot(at: underIdx).isUndefined {
                allowPartial = false
            } else if let s = vm.readString(vm.tempRoot(at: underIdx)) {
                if s == "only-full" {
                    allowPartial = false
                } else if s == "allow-partial" {
                    allowPartial = true
                } else {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw VMError.jsException("TypeError: Invalid undersized option '\(s)' for Iterator.prototype.windows")
                }
            } else {
                vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                throw VMError.jsException("TypeError: Invalid undersized option for Iterator.prototype.windows")
            }
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            return try makeIterHelper(vm, kind: 7, iterIdx: mark, nextIdx: nxIdx, fnIdx: -1, countVal: Double(size), auxVal: .bool(allowPartial))
        }, name: "windows", length: 1), attrs: .builtinMethod)

        // 8. Eager Iterator.prototype Consumers: reduce, toArray, forEach, some, every, find, join, includes
        try defineBuiltin(iterProtoVal, name: "reduce", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "reduce")
            let mark = vm.pushTempRoot(thisVal)
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            let hasInit = args.count >= 2
            let accIdx = vm.pushTempRoot(hasInit ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            try requireCallableClosing(vm, iterIdx: mark, fn: vm.tempRoot(at: fnIdx), method: "reduce")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))

            var counter: Double = 0
            if !hasInit {
                guard let firstVal = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    throw VMError.jsException("TypeError: Reduce of empty iterator with no initial value")
                }
                vm.tempRoots[accIdx] = firstVal
                counter = 1
            }
            while true {
                try checkIterFuel(vm)
                guard let val = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return vm.tempRoot(at: accIdx)
                }
                let valIdx = vm.pushTempRoot(val)
                let nextAcc: JSValue
                do {
                    nextAcc = try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: accIdx), vm.tempRoot(at: valIdx), .number(counter)])
                } catch {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw error
                }
                vm.tempRoots[accIdx] = nextAcc
                vm.popTempRoots(to: valIdx)
                counter += 1
            }
        }, name: "reduce", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "toArray", value: try registerNativeFunction({ vm, thisVal, _ in
            try requireIterObject(thisVal, method: "toArray")
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            let outArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            while true {
                try checkIterFuel(vm)
                guard let val = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return vm.tempRoot(at: outIdx)
                }
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: val)
            }
        }, name: "toArray", length: 0), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "forEach", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "forEach")
            let mark = vm.pushTempRoot(thisVal)
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: mark) }
            try requireCallableClosing(vm, iterIdx: mark, fn: vm.tempRoot(at: fnIdx), method: "forEach")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            var counter: Double = 0
            while true {
                try checkIterFuel(vm)
                guard let val = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return .undefined
                }
                let valIdx = vm.pushTempRoot(val)
                do {
                    _ = try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: valIdx), .number(counter)])
                } catch {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw error
                }
                vm.popTempRoots(to: valIdx)
                counter += 1
            }
        }, name: "forEach", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "some", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "some")
            let mark = vm.pushTempRoot(thisVal)
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: mark) }
            try requireCallableClosing(vm, iterIdx: mark, fn: vm.tempRoot(at: fnIdx), method: "some")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            var counter: Double = 0
            while true {
                try checkIterFuel(vm)
                guard let val = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return .bool(false)
                }
                let valIdx = vm.pushTempRoot(val)
                let res: JSValue
                do {
                    res = try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: valIdx), .number(counter)])
                } catch {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw error
                }
                vm.popTempRoots(to: valIdx)
                if vm.isTruthy(res) {
                    try iteratorCloseNormal(vm, iterIdx: mark)
                    return .bool(true)
                }
                counter += 1
            }
        }, name: "some", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "every", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "every")
            let mark = vm.pushTempRoot(thisVal)
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: mark) }
            try requireCallableClosing(vm, iterIdx: mark, fn: vm.tempRoot(at: fnIdx), method: "every")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            var counter: Double = 0
            while true {
                try checkIterFuel(vm)
                guard let val = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return .bool(true)
                }
                let valIdx = vm.pushTempRoot(val)
                let res: JSValue
                do {
                    res = try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: valIdx), .number(counter)])
                } catch {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw error
                }
                vm.popTempRoots(to: valIdx)
                if !vm.isTruthy(res) {
                    try iteratorCloseNormal(vm, iterIdx: mark)
                    return .bool(false)
                }
                counter += 1
            }
        }, name: "every", length: 1), attrs: .builtinMethod)

        try defineBuiltin(iterProtoVal, name: "find", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "find")
            let mark = vm.pushTempRoot(thisVal)
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: mark) }
            try requireCallableClosing(vm, iterIdx: mark, fn: vm.tempRoot(at: fnIdx), method: "find")
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            var counter: Double = 0
            while true {
                try checkIterFuel(vm)
                guard let val = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return .undefined
                }
                let valIdx = vm.pushTempRoot(val)
                let res: JSValue
                do {
                    res = try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: valIdx), .number(counter)])
                } catch {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw error
                }
                if vm.isTruthy(res) {
                    try iteratorCloseNormal(vm, iterIdx: mark)
                    return vm.tempRoot(at: valIdx)
                }
                vm.popTempRoots(to: valIdx)
                counter += 1
            }
        }, name: "find", length: 1), attrs: .builtinMethod)

        // ES2026 Iterator.prototype.join(separator)
        try defineBuiltin(iterProtoVal, name: "join", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "join")
            let mark = vm.pushTempRoot(thisVal)
            let sepArgIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            var separator = WTF8Builder()
            if sepArgIdx < 0 || vm.tempRoot(at: sepArgIdx).isUndefined {
                separator.append(",")
            } else {
                do {
                    try vm.appendString(of: vm.tempRoot(at: sepArgIdx), to: &separator)
                } catch {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw error
                }
            }
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            var out = WTF8Builder()
            var isFirst = true
            while true {
                try checkIterFuel(vm)
                guard let val = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return try vm.allocString(out)
                }
                if !isFirst { separator.bytes.withUnsafeBufferPointer { out.append($0) } }
                isFirst = false
                if !val.isUndefined && !val.isNull {
                    let valIdx = vm.pushTempRoot(val)
                    do {
                        try vm.appendString(of: vm.tempRoot(at: valIdx), to: &out)
                    } catch {
                        vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                        throw error
                    }
                    vm.popTempRoots(to: valIdx)
                }
            }
        }, name: "join", length: 1), attrs: .builtinMethod)

        // ES2026 Iterator.prototype.includes(searchElement [, skippedElements])
        try defineBuiltin(iterProtoVal, name: "includes", value: try registerNativeFunction({ vm, thisVal, args in
            try requireIterObject(thisVal, method: "includes")
            let mark = vm.pushTempRoot(thisVal)
            let searchIdx = vm.pushTempRoot(args.first ?? .undefined)
            let skipArg = args.count > 1 ? args[1] : .undefined
            defer { vm.popTempRoots(to: mark) }
            var skipCount: Double = 0
            if !skipArg.isUndefined {
                guard let d = skipArg.asNumber else {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw VMError.jsException("TypeError: Iterator.prototype.includes skippedElements must be a number")
                }
                if d.isNaN || (d.isFinite && trunc(d) != d) {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw VMError.jsException("TypeError: Iterator.prototype.includes skippedElements must be an integer or +Infinity")
                }
                if d < 0 || (d.isFinite && d > 9_007_199_254_740_991.0) {
                    vm.iteratorCloseAbrupt(vm.tempRoot(at: mark))
                    throw VMError.jsException("RangeError: Iterator.prototype.includes skippedElements out of range")
                }
                skipCount = (d == 0) ? 0.0 : d
            }
            let nxIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: nextAtom))
            while skipCount > 0 {
                try checkIterFuel(vm)
                if skipCount.isFinite { skipCount -= 1 }
                guard let _ = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return .bool(false)
                }
            }
            while true {
                try checkIterFuel(vm)
                guard let val = try iteratorStepValue(vm, iterIdx: mark, nextIdx: nxIdx) else {
                    return .bool(false)
                }
                if vm.sameValueZero(val, vm.tempRoot(at: searchIdx)) {
                    try iteratorCloseNormal(vm, iterIdx: mark)
                    return .bool(true)
                }
            }
        }, name: "includes", length: 1), attrs: .builtinMethod)

        _ = symDisposeAtom
        try defineBuiltin(.object(globalObject), name: "Iterator", value: iterCtor, attrs: .builtinMethod)
        // Refresh the fast for-of shape guard on `%IteratorPrototype%` when `return` is still absent.
        if activeRealmId == 0 && !iteratorProto.isNull {
            let ipHdr = heap.rawPtr(iteratorProto).load(as: ChCellHeader.self)
            if shapes.lookupSlot(shapeId: ipHdr.extra, atomId: returnAtom) == nil {
                statePtr.pointee.pristineIteratorProtoShape = ipHdr.extra
                pristineIteratorProtoIterSlot = shapes.lookupSlot(shapeId: ipHdr.extra, atomId: internAtom(JSVM.symIterator)).map { UInt32($0) } ?? .max
                statePtr.pointee.pristineIteratorProtoIterSlot = pristineIteratorProtoIterSlot
            }
        }
    }
}
