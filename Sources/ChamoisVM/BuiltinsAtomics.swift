import CChamoisABI
import ChamoisCore
import Foundation

/// Pending `Atomics.waitAsync` waiter entry tracked on the VM.
struct AtomicAsyncWaiter {
    let bufferAddr: UInt
    let byteOffset: Int
    let resolveRoot: HostRoot
    var notified: Bool = false
}

extension JSVM {
    func installAtomicsBuiltin() throws {
        let atomicsPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let atomicsVal = JSValue.object(atomicsPtr)
        let aIdx = pushTempRoot(atomicsVal)
        defer { popTempRoots(to: aIdx) }

        func elementSize(for kind: UInt32) -> Int {
            switch kind {
            case CH_TA_INT8, CH_TA_UINT8: return 1
            case CH_TA_INT16, CH_TA_UINT16: return 2
            case CH_TA_INT32, CH_TA_UINT32: return 4
            case CH_TA_BIGINT64, CH_TA_BIGUINT64: return 8
            default: return 0
            }
        }

        func isIntegerTAKind(_ kind: UInt32, waitable: Bool) -> Bool {
            if waitable {
                return kind == CH_TA_INT32 || kind == CH_TA_BIGINT64
            }
            switch kind {
            case CH_TA_INT8, CH_TA_UINT8, CH_TA_INT16, CH_TA_UINT16,
                 CH_TA_INT32, CH_TA_UINT32, CH_TA_BIGINT64, CH_TA_BIGUINT64:
                return true
            default:
                return false
            }
        }

        /// ES2024 ValidateIntegerTypedArray(typedArray, waitable)
        /// Returns `(kind, elemSize, liveLength, isShared)`.
        func validateIntegerTypedArray(
            _ vm: JSVM,
            _ val: JSValue,
            waitable: Bool = false,
            requireShared: Bool = false,
            forWrite: Bool = false
        ) throws -> (kind: UInt32, elemSize: Int, liveLen: Int, isShared: Bool) {
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Atomics operation requires a TypedArray")
            }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: Atomics operation requires a TypedArray")
            }
            let kind = UInt32(hdr.aux)
            guard isIntegerTAKind(kind, waitable: waitable) else {
                throw VMError.jsException("TypeError: TypedArray is not an integer TypedArray for Atomics")
            }
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else {
                throw VMError.jsException("TypeError: TypedArray has no backing buffer")
            }
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            let isShared = (ab.header.aux & UInt16(CH_AB_AUX_SHARED)) != 0
            if requireShared && !isShared {
                throw VMError.jsException("TypeError: Atomics operation requires a SharedArrayBuffer")
            }
            if forWrite && (ab.header.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                throw VMError.jsException("TypeError: Cannot mutate an immutable ArrayBuffer")
            }
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: TypedArray buffer is detached")
            }
            let esz = elementSize(for: kind)
            let curBytes = Int(ab.header.extra)
            let byteOff = Int(ta.byteOffset)
            if (ab.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0 {
                if byteOff > curBytes {
                    throw VMError.jsException("TypeError: TypedArray is out of bounds")
                }
                if (ta.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) == 0 {
                    if byteOff + Int(ta.header.extra) * esz > curBytes {
                        throw VMError.jsException("TypeError: TypedArray is out of bounds")
                    }
                }
            }
            let liveLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            return (kind, esz, liveLen, isShared)
        }

        /// ES2024 ValidateAtomicAccess(taRecord, requestIndex)
        func validateAtomicIndex(_ vm: JSVM, liveLen: Int, indexArg: JSValue) throws -> Int {
            let n: Double
            if indexArg.isUndefined {
                n = 0.0
            } else {
                let raw = try vm.toNumberThrowing(indexArg)
                if raw.isNaN || raw == 0.0 {
                    n = 0.0
                } else if raw.isInfinite {
                    throw VMError.jsException("RangeError: Invalid atomic access index")
                } else {
                    n = raw.rounded(.towardZero)
                }
            }
            if n < 0.0 || n > 9_007_199_254_740_991.0 {
                throw VMError.jsException("RangeError: Invalid atomic access index")
            }
            let idx = Int(n)
            if idx >= liveLen {
                throw VMError.jsException("RangeError: Atomic access index out of range")
            }
            return idx
        }

        /// Re-resolve live raw element pointer after user coercions (which may detach or shrink the buffer).
        /// Returns `nil` if the buffer was detached or shrunk out-of-bounds during coercion.
        func resolveLiveElementPtr(
            _ vm: JSVM,
            taVal: JSValue,
            index: Int,
            elemSize: Int
        ) -> (ptr: UnsafeMutableRawPointer, baseAddr: UInt, byteOffset: Int)? {
            guard taVal.isObject, let ptr = taVal.asPtr, !ptr.isNull else { return nil }
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else { return nil }
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 { return nil }
            guard let data = ab.data else { return nil }
            let liveLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            if index < 0 || index >= liveLen { return nil }
            let byteOff = Int(ta.byteOffset) + index * elemSize
            if byteOff + elemSize > Int(ab.header.extra) { return nil }
            return (UnsafeMutableRawPointer(data.advanced(by: byteOff)), UInt(bitPattern: data), byteOff)
        }

        func toIntegerOrInfinity(_ vm: JSVM, _ val: JSValue) throws -> Double {
            let n = try vm.toNumberThrowing(val)
            if n.isNaN || n == 0.0 { return 0.0 }
            if n.isInfinite { return n }
            return n.rounded(.towardZero)
        }

        func numberToUInt32Wrapping(_ d: Double) -> UInt32 {
            if !d.isFinite || d == 0.0 { return 0 }
            let t = d.rounded(.towardZero)
            var m = t.truncatingRemainder(dividingBy: 4_294_967_296.0)
            if m < 0 { m += 4_294_967_296.0 }
            return UInt32(m)
        }

        func boxResult(_ vm: JSVM, kind: UInt32, rawU64: UInt64) throws -> JSValue {
            switch kind {
            case CH_TA_INT8: return .number(Double(Int8(truncatingIfNeeded: rawU64)))
            case CH_TA_UINT8: return .number(Double(UInt8(truncatingIfNeeded: rawU64)))
            case CH_TA_INT16: return .number(Double(Int16(truncatingIfNeeded: rawU64)))
            case CH_TA_UINT16: return .number(Double(UInt16(truncatingIfNeeded: rawU64)))
            case CH_TA_INT32: return .number(Double(Int32(truncatingIfNeeded: rawU64)))
            case CH_TA_UINT32: return .number(Double(UInt32(truncatingIfNeeded: rawU64)))
            case CH_TA_BIGINT64: return try vm.allocBigInt(int64: Int64(bitPattern: rawU64))
            case CH_TA_BIGUINT64: return try vm.allocBigInt(uint64: rawU64)
            default: return .undefined
            }
        }

        func performRMW(_ vm: JSVM, op: Int32, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
            let taArg = args.count > 0 ? args[0] : .undefined
            let idxArg = args.count > 1 ? args[1] : .undefined
            let valArg = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(taArg)
            let iIdx = vm.pushTempRoot(idxArg)
            let vIdx = vm.pushTempRoot(valArg)
            defer { vm.popTempRoots(to: mark) }

            let info = try validateIntegerTypedArray(vm, vm.tempRoot(at: mark), forWrite: true)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))

            let isBigInt = (info.kind == CH_TA_BIGINT64 || info.kind == CH_TA_BIGUINT64)
            let coercedU64: UInt64
            if isBigInt {
                let bi = try vm.toBigIntThrowing(vm.tempRoot(at: vIdx))
                coercedU64 = info.kind == CH_TA_BIGINT64
                    ? UInt64(bitPattern: vm.bigIntToInt64Truncating(bi))
                    : vm.bigIntToUInt64Truncating(bi)
            } else {
                let d = try toIntegerOrInfinity(vm, vm.tempRoot(at: vIdx))
                coercedU64 = UInt64(numberToUInt32Wrapping(d))
            }

            guard let loc = resolveLiveElementPtr(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer was detached or resized out of bounds")
            }
            let oldU64: UInt64
            switch info.elemSize {
            case 1: oldU64 = UInt64(ch_atomic_rmw_u8(loc.ptr, op, UInt8(truncatingIfNeeded: coercedU64)))
            case 2: oldU64 = UInt64(ch_atomic_rmw_u16(loc.ptr, op, UInt16(truncatingIfNeeded: coercedU64)))
            case 4: oldU64 = UInt64(ch_atomic_rmw_u32(loc.ptr, op, UInt32(truncatingIfNeeded: coercedU64)))
            default: oldU64 = ch_atomic_rmw_u64(loc.ptr, op, coercedU64)
            }
            return try boxResult(vm, kind: info.kind, rawU64: oldU64)
        }

        // Atomics.add / sub / and / or / xor / exchange
        let rmwSpecs: [(String, Int32)] = [
            ("add", 0), ("sub", 1), ("and", 2), ("or", 3), ("xor", 4), ("exchange", 5)
        ]
        for (opName, opCode) in rmwSpecs {
            let fn = try registerNativeFunction({ vm, _, args in
                try performRMW(vm, op: opCode, args: args)
            }, name: opName, length: 3)
            try defineBuiltin(tempRoot(at: aIdx), name: opName, value: fn, attrs: .builtinMethod)
        }

        // Atomics.compareExchange(typedArray, index, expectedValue, replacementValue)
        let cmpxchgFn = try registerNativeFunction({ vm, _, args in
            let taArg = args.count > 0 ? args[0] : .undefined
            let idxArg = args.count > 1 ? args[1] : .undefined
            let expArg = args.count > 2 ? args[2] : .undefined
            let repArg = args.count > 3 ? args[3] : .undefined
            let mark = vm.pushTempRoot(taArg)
            let iIdx = vm.pushTempRoot(idxArg)
            let eIdx = vm.pushTempRoot(expArg)
            let rIdx = vm.pushTempRoot(repArg)
            defer { vm.popTempRoots(to: mark) }

            let info = try validateIntegerTypedArray(vm, vm.tempRoot(at: mark), forWrite: true)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))

            let isBigInt = (info.kind == CH_TA_BIGINT64 || info.kind == CH_TA_BIGUINT64)
            let expU64: UInt64
            let repU64: UInt64
            if isBigInt {
                let biExp = try vm.toBigIntThrowing(vm.tempRoot(at: eIdx))
                let biRep = try vm.toBigIntThrowing(vm.tempRoot(at: rIdx))
                expU64 = info.kind == CH_TA_BIGINT64
                    ? UInt64(bitPattern: vm.bigIntToInt64Truncating(biExp))
                    : vm.bigIntToUInt64Truncating(biExp)
                repU64 = info.kind == CH_TA_BIGINT64
                    ? UInt64(bitPattern: vm.bigIntToInt64Truncating(biRep))
                    : vm.bigIntToUInt64Truncating(biRep)
            } else {
                let dExp = try toIntegerOrInfinity(vm, vm.tempRoot(at: eIdx))
                let dRep = try toIntegerOrInfinity(vm, vm.tempRoot(at: rIdx))
                expU64 = UInt64(numberToUInt32Wrapping(dExp))
                repU64 = UInt64(numberToUInt32Wrapping(dRep))
            }

            guard let loc = resolveLiveElementPtr(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer was detached or resized out of bounds")
            }
            let oldU64: UInt64
            switch info.elemSize {
            case 1: oldU64 = UInt64(ch_atomic_cmpxchg_u8(loc.ptr, UInt8(truncatingIfNeeded: expU64), UInt8(truncatingIfNeeded: repU64)))
            case 2: oldU64 = UInt64(ch_atomic_cmpxchg_u16(loc.ptr, UInt16(truncatingIfNeeded: expU64), UInt16(truncatingIfNeeded: repU64)))
            case 4: oldU64 = UInt64(ch_atomic_cmpxchg_u32(loc.ptr, UInt32(truncatingIfNeeded: expU64), UInt32(truncatingIfNeeded: repU64)))
            default: oldU64 = ch_atomic_cmpxchg_u64(loc.ptr, expU64, repU64)
            }
            return try boxResult(vm, kind: info.kind, rawU64: oldU64)
        }, name: "compareExchange", length: 4)
        try defineBuiltin(tempRoot(at: aIdx), name: "compareExchange", value: cmpxchgFn, attrs: .builtinMethod)

        // Atomics.load(typedArray, index)
        let loadFn = try registerNativeFunction({ vm, _, args in
            let taArg = args.count > 0 ? args[0] : .undefined
            let idxArg = args.count > 1 ? args[1] : .undefined
            let mark = vm.pushTempRoot(taArg)
            let iIdx = vm.pushTempRoot(idxArg)
            defer { vm.popTempRoots(to: mark) }

            let info = try validateIntegerTypedArray(vm, vm.tempRoot(at: mark))
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))
            guard let loc = resolveLiveElementPtr(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer was detached or resized out of bounds")
            }
            let rawU64: UInt64
            switch info.elemSize {
            case 1: rawU64 = UInt64(ch_atomic_load_u8(loc.ptr))
            case 2: rawU64 = UInt64(ch_atomic_load_u16(loc.ptr))
            case 4: rawU64 = UInt64(ch_atomic_load_u32(loc.ptr))
            default: rawU64 = ch_atomic_load_u64(loc.ptr)
            }
            return try boxResult(vm, kind: info.kind, rawU64: rawU64)
        }, name: "load", length: 2)
        try defineBuiltin(tempRoot(at: aIdx), name: "load", value: loadFn, attrs: .builtinMethod)

        // Atomics.store(typedArray, index, value)
        let storeFn = try registerNativeFunction({ vm, _, args in
            let taArg = args.count > 0 ? args[0] : .undefined
            let idxArg = args.count > 1 ? args[1] : .undefined
            let valArg = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(taArg)
            let iIdx = vm.pushTempRoot(idxArg)
            let vIdx = vm.pushTempRoot(valArg)
            defer { vm.popTempRoots(to: mark) }

            let info = try validateIntegerTypedArray(vm, vm.tempRoot(at: mark), forWrite: true)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))

            let isBigInt = (info.kind == CH_TA_BIGINT64 || info.kind == CH_TA_BIGUINT64)
            let retValIdx: Int
            let storeU64: UInt64
            if isBigInt {
                let bi = try vm.toBigIntThrowing(vm.tempRoot(at: vIdx))
                retValIdx = vm.pushTempRoot(bi)
                storeU64 = info.kind == CH_TA_BIGINT64
                    ? UInt64(bitPattern: vm.bigIntToInt64Truncating(bi))
                    : vm.bigIntToUInt64Truncating(bi)
            } else {
                let d = try toIntegerOrInfinity(vm, vm.tempRoot(at: vIdx))
                retValIdx = vm.pushTempRoot(.number(d))
                storeU64 = UInt64(numberToUInt32Wrapping(d))
            }

            guard let loc = resolveLiveElementPtr(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer was detached or resized out of bounds")
            }
            switch info.elemSize {
            case 1: ch_atomic_store_u8(loc.ptr, UInt8(truncatingIfNeeded: storeU64))
            case 2: ch_atomic_store_u16(loc.ptr, UInt16(truncatingIfNeeded: storeU64))
            case 4: ch_atomic_store_u32(loc.ptr, UInt32(truncatingIfNeeded: storeU64))
            default: ch_atomic_store_u64(loc.ptr, storeU64)
            }
            return vm.tempRoot(at: retValIdx)
        }, name: "store", length: 3)
        try defineBuiltin(tempRoot(at: aIdx), name: "store", value: storeFn, attrs: .builtinMethod)

        // Atomics.isLockFree(size)
        let isLockFreeFn = try registerNativeFunction({ vm, _, args in
            let arg = args.isEmpty ? .undefined : args[0]
            let n = try toIntegerOrInfinity(vm, arg)
            return .bool(n == 1.0 || n == 2.0 || n == 4.0 || n == 8.0)
        }, name: "isLockFree", length: 1)
        try defineBuiltin(tempRoot(at: aIdx), name: "isLockFree", value: isLockFreeFn, attrs: .builtinMethod)

        // Atomics.pause([iterationNumber])
        let pauseFn = try registerNativeFunction({ _, _, args in
            let arg = args.isEmpty ? .undefined : args[0]
            var count = 0
            if !arg.isUndefined {
                guard let d = arg.asNumber, d.isFinite, d.rounded(.towardZero) == d else {
                    throw VMError.jsException("TypeError: Atomics.pause argument must be an integral Number")
                }
                count = min(max(Int(d), 0), 1024)
            }
            for _ in 0..<count {
                ch_atomic_pause()
            }
            return .undefined
        }, name: "pause", length: 0)
        try defineBuiltin(tempRoot(at: aIdx), name: "pause", value: pauseFn, attrs: .builtinMethod)

        // Atomics.wait(typedArray, index, value, timeout)
        let waitFn = try registerNativeFunction({ vm, _, args in
            let taArg = args.count > 0 ? args[0] : .undefined
            let idxArg = args.count > 1 ? args[1] : .undefined
            let valArg = args.count > 2 ? args[2] : .undefined
            let tArg = args.count > 3 ? args[3] : .undefined
            let mark = vm.pushTempRoot(taArg)
            let iIdx = vm.pushTempRoot(idxArg)
            let vIdx = vm.pushTempRoot(valArg)
            let tIdx = vm.pushTempRoot(tArg)
            defer { vm.popTempRoots(to: mark) }

            let info = try validateIntegerTypedArray(vm, vm.tempRoot(at: mark), waitable: true, requireShared: true)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))

            let expected64: Int64
            if info.kind == CH_TA_BIGINT64 {
                let bi = try vm.toBigIntThrowing(vm.tempRoot(at: vIdx))
                expected64 = vm.bigIntToInt64Truncating(bi)
            } else {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: vIdx))
                expected64 = Int64(Int32(bitPattern: numberToUInt32Wrapping(d)))
            }
            let rawT = try vm.toNumberThrowing(vm.tempRoot(at: tIdx))
            let timeoutMs = rawT.isNaN ? Double.infinity : max(rawT, 0.0)
            guard vm.canBlock else {
                throw VMError.jsException("TypeError: Atomics.wait cannot suspend this agent")
            }

            guard let loc = resolveLiveElementPtr(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer is out of bounds")
            }
            let current64: Int64 = info.kind == CH_TA_BIGINT64
                ? Int64(bitPattern: ch_atomic_load_u64(loc.ptr))
                : Int64(Int32(bitPattern: ch_atomic_load_u32(loc.ptr)))
            if current64 != expected64 {
                return try vm.allocString("not-equal")
            }
            if timeoutMs == 0.0 {
                return try vm.allocString("timed-out")
            }
            if timeoutMs.isFinite {
                let sleepUs = useconds_t(min(timeoutMs * 1000.0, 250_000.0))
                if sleepUs > 0 { usleep(sleepUs) }
                return try vm.allocString("timed-out")
            }
            throw VMError.jsException("TypeError: Atomics.wait cannot block indefinitely on the main thread")
        }, name: "wait", length: 4)
        try defineBuiltin(tempRoot(at: aIdx), name: "wait", value: waitFn, attrs: .builtinMethod)

        // Atomics.waitAsync(typedArray, index, value, timeout)
        let promiseCtor = getProperty(.object(globalObject), atomId: internAtom("Promise"))
        let promiseCtorRoot = pinOldIntrinsicRoot(promiseCtor)
        let waitAsyncFn = try registerNativeFunction({ vm, _, args in
            let taArg = args.count > 0 ? args[0] : .undefined
            let idxArg = args.count > 1 ? args[1] : .undefined
            let valArg = args.count > 2 ? args[2] : .undefined
            let tArg = args.count > 3 ? args[3] : .undefined
            let mark = vm.pushTempRoot(taArg)
            let iIdx = vm.pushTempRoot(idxArg)
            let vIdx = vm.pushTempRoot(valArg)
            let tIdx = vm.pushTempRoot(tArg)
            defer { vm.popTempRoots(to: mark) }

            let info = try validateIntegerTypedArray(vm, vm.tempRoot(at: mark), waitable: true, requireShared: true)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))

            let expected64: Int64
            if info.kind == CH_TA_BIGINT64 {
                let bi = try vm.toBigIntThrowing(vm.tempRoot(at: vIdx))
                expected64 = vm.bigIntToInt64Truncating(bi)
            } else {
                let d = try vm.toNumberThrowing(vm.tempRoot(at: vIdx))
                expected64 = Int64(Int32(bitPattern: numberToUInt32Wrapping(d)))
            }
            let rawT = try vm.toNumberThrowing(vm.tempRoot(at: tIdx))
            let timeoutMs = rawT.isNaN ? Double.infinity : max(rawT, 0.0)

            guard let loc = resolveLiveElementPtr(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer is out of bounds")
            }
            let current64: Int64 = info.kind == CH_TA_BIGINT64
                ? Int64(bitPattern: ch_atomic_load_u64(loc.ptr))
                : Int64(Int32(bitPattern: ch_atomic_load_u32(loc.ptr)))

            let resObjPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let resObjIdx = vm.pushTempRoot(.object(resObjPtr))
            if current64 != expected64 {
                let s = try vm.allocString("not-equal")
                try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("async"), value: .bool(false), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("value"), value: s, attrs: .defaultData)
                return vm.tempRoot(at: resObjIdx)
            }
            if timeoutMs == 0.0 {
                let s = try vm.allocString("timed-out")
                try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("async"), value: .bool(false), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("value"), value: s, attrs: .defaultData)
                return vm.tempRoot(at: resObjIdx)
            }

            var capturedResolve: HostRoot? = nil
            let execFn = try vm.registerNativeFunction({ vm2, _, pArgs in
                if !pArgs.isEmpty {
                    capturedResolve = vm2.pinRoot(pArgs[0])
                }
                return .undefined
            }, name: "", length: 2)
            let exIdx = vm.pushTempRoot(execFn)
            let pArgs = [vm.tempRoot(at: exIdx)]
            let promise = try pArgs.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.getOldIntrinsicRoot(promiseCtorRoot), args: buf)
            }
            let pIdx = vm.pushTempRoot(promise)
            if let resRoot = capturedResolve {
                vm.atomicWaiters.append(AtomicAsyncWaiter(
                    bufferAddr: loc.baseAddr,
                    byteOffset: loc.byteOffset,
                    resolveRoot: resRoot
                ))
            }
            try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("async"), value: .bool(true), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("value"), value: vm.tempRoot(at: pIdx), attrs: .defaultData)
            return vm.tempRoot(at: resObjIdx)
        }, name: "waitAsync", length: 4)
        try defineBuiltin(tempRoot(at: aIdx), name: "waitAsync", value: waitAsyncFn, attrs: .builtinMethod)

        // Atomics.notify(typedArray, index, count)
        let notifyFn = try registerNativeFunction({ vm, _, args in
            let taArg = args.count > 0 ? args[0] : .undefined
            let idxArg = args.count > 1 ? args[1] : .undefined
            let cntArg = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(taArg)
            let iIdx = vm.pushTempRoot(idxArg)
            let cIdx = vm.pushTempRoot(cntArg)
            defer { vm.popTempRoots(to: mark) }

            let info = try validateIntegerTypedArray(vm, vm.tempRoot(at: mark), waitable: true, requireShared: false)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))
            let maxWake: Int
            let cVal = vm.tempRoot(at: cIdx)
            if cVal.isUndefined {
                maxWake = Int.max
            } else {
                let d = try toIntegerOrInfinity(vm, cVal)
                if d <= 0.0 {
                    maxWake = 0
                } else if d.isInfinite || d >= Double(Int.max) {
                    maxWake = Int.max
                } else {
                    maxWake = Int(d)
                }
            }
            if !info.isShared || maxWake == 0 {
                return .number(0.0)
            }
            guard let loc = resolveLiveElementPtr(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                return .number(0.0)
            }
            var woken = 0
            var toResolve: [HostRoot] = []
            for i in 0..<vm.atomicWaiters.count {
                if woken >= maxWake { break }
                if !vm.atomicWaiters[i].notified
                    && vm.atomicWaiters[i].bufferAddr == loc.baseAddr
                    && vm.atomicWaiters[i].byteOffset == loc.byteOffset {
                    vm.atomicWaiters[i].notified = true
                    toResolve.append(vm.atomicWaiters[i].resolveRoot)
                    woken += 1
                }
            }
            vm.atomicWaiters.removeAll(where: { $0.notified })
            for resRoot in toResolve {
                let okStr = try vm.allocString("ok")
                let okIdx = vm.pushTempRoot(okStr)
                _ = try? vm.call(vm.getRoot(resRoot), thisVal: .undefined, args: [vm.tempRoot(at: okIdx)])
                vm.popTempRoots(to: okIdx)
                vm.unpinRoot(resRoot)
            }
            return .number(Double(woken))
        }, name: "notify", length: 3)
        try defineBuiltin(tempRoot(at: aIdx), name: "notify", value: notifyFn, attrs: .builtinMethod)

        let tagStr = try allocString("Atomics", oldGen: true)
        try defineBuiltin(tempRoot(at: aIdx), name: "\(JSVM.symPrefix)toStringTag", value: tagStr, attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "Atomics", value: tempRoot(at: aIdx), attrs: .builtinMethod)
    }
}
