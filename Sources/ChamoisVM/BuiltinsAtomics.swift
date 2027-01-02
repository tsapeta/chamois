import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore

extension JSVM {
    private func resolveAtomicReadyItems(_ items: UnsafeBufferPointer<ChAtomicReadyItem>) throws -> Int {
        var resolvedCount = 0
        for item in items {
            if let resRoot = asyncAtomicResolvers.removeValue(forKey: item.waiterId) {
                let s = try allocString(item.outcome == UInt32(CH_ATOMIC_WAIT_OK.rawValue) ? "ok" : "timed-out")
                let sIdx = pushTempRoot(s)
                _ = try? call(getRoot(resRoot), thisVal: .undefined, args: [tempRoot(at: sIdx)])
                popTempRoots(to: sIdx)
                unpinRoot(resRoot)
                resolvedCount += 1
            }
        }
        return resolvedCount
    }

    /// Resolve any `Atomics.waitAsync` promises for this VM that were notified by another thread
    /// or reached their timeout deadline. Returns the number of promises resolved.
    @discardableResult
    public func pollAtomicAsyncWaiters() throws -> Int {
        try withUnsafeTemporaryAllocation(of: ChAtomicReadyItem.self, capacity: 16) { stackBuf in
            var heapBuf: UnsafeMutablePointer<ChAtomicReadyItem>? = nil
            var hasPending: Int32 = 0
            let count = ch_atomics_poll_async(vmId, stackBuf.baseAddress!, stackBuf.count, &heapBuf, &hasPending)
            defer { if let h = heapBuf { free(h) } }
            guard count > 0 else { return 0 }
            let ptr = heapBuf ?? stackBuf.baseAddress!
            return try resolveAtomicReadyItems(UnsafeBufferPointer(start: ptr, count: count))
        }
    }

    /// True if this VM currently has any pending or ready `Atomics.waitAsync` waiters.
    public var hasPendingAtomicAsyncWaiters: Bool {
        !asyncAtomicResolvers.isEmpty || ch_atomics_has_pending_async(vmId) != 0
    }

    /// Unblock any synchronous `Atomics.wait` call currently sleeping on this VM (used during worker shutdown).
    public func abortAtomicSyncWaiters() {
        ch_atomics_abort_sync_waiters(vmId)
    }

    /// Unblock any synchronous `Atomics.wait` call currently sleeping on the VM with `vmId`.
    public static func abortAtomicSyncWaiters(forVmId vmId: UInt32) {
        ch_atomics_abort_sync_waiters(vmId)
    }

    func installAtomicsBuiltin() throws {
        let atomicsPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let atomicsVal = JSValue.object(atomicsPtr)
        let aIdx = pushTempRoot(atomicsVal)
        defer { popTempRoots(to: aIdx) }

        func validateTA(
            _ vm: JSVM,
            _ val: JSValue,
            waitable: Bool = false,
            requireShared: Bool = false,
            forWrite: Bool = false
        ) throws -> ChAtomicTaInfo {
            var info = ChAtomicTaInfo()
            let st = ch_atomics_validate_ta(
                vm.statePtr.pointee.cageBase,
                val.raw,
                waitable ? 1 : 0,
                requireShared ? 1 : 0,
                forWrite ? 1 : 0,
                &info
            )
            switch st {
            case CH_ATOMIC_ERR_OK:
                return info
            case CH_ATOMIC_ERR_NOT_TA:
                throw VMError.jsException("TypeError: Atomics operation requires a TypedArray")
            case CH_ATOMIC_ERR_NOT_INT_TA:
                throw VMError.jsException("TypeError: TypedArray is not an integer TypedArray for Atomics")
            case CH_ATOMIC_ERR_NO_BUFFER:
                throw VMError.jsException("TypeError: TypedArray has no backing buffer")
            case CH_ATOMIC_ERR_NOT_SHARED:
                throw VMError.jsException("TypeError: Atomics operation requires a SharedArrayBuffer")
            case CH_ATOMIC_ERR_IMMUTABLE:
                throw VMError.jsException("TypeError: Cannot mutate an immutable ArrayBuffer")
            case CH_ATOMIC_ERR_DETACHED:
                throw VMError.jsException("TypeError: TypedArray buffer is detached")
            default:
                throw VMError.jsException("TypeError: TypedArray is out of bounds")
            }
        }

        func validateAtomicIndex(_ vm: JSVM, liveLen: UInt32, indexArg: JSValue) throws -> Int {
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
            if idx >= Int(liveLen) {
                throw VMError.jsException("RangeError: Atomic access index out of range")
            }
            return idx
        }

        func resolveLoc(_ vm: JSVM, taVal: JSValue, index: Int, elemSize: UInt32) -> ChAtomicElemLoc? {
            var loc = ChAtomicElemLoc()
            guard ch_atomics_resolve_ptr(vm.statePtr.pointee.cageBase, taVal.raw, index, elemSize, &loc) != 0 else {
                return nil
            }
            return loc
        }

        func toIntegerOrInfinity(_ vm: JSVM, _ val: JSValue) throws -> Double {
            let n = try vm.toNumberThrowing(val)
            if n.isNaN || n == 0.0 { return 0.0 }
            if n.isInfinite { return n }
            return n.rounded(.towardZero)
        }

        func coerceAtomicValue(_ vm: JSVM, kind: UInt32, val: JSValue) throws -> (bits: UInt64, storeReturn: JSValue) {
            if kind == CH_TA_BIGINT64 || kind == CH_TA_BIGUINT64 {
                let bi = try vm.toBigIntThrowing(val)
                let bits = kind == CH_TA_BIGINT64
                    ? UInt64(bitPattern: vm.bigIntToInt64Truncating(bi))
                    : vm.bigIntToUInt64Truncating(bi)
                return (bits, bi)
            }
            let d = try toIntegerOrInfinity(vm, val)
            return (UInt64(ch_f64_to_u32(d)), .number(d))
        }

        func boxAtomicResult(_ vm: JSVM, kind: UInt32, rawU64: UInt64) throws -> JSValue {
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

        func addAtomicsMethod(_ name: String, length: Int, fastOp: ChAtomicsFastOp? = nil, _ body: @escaping NativeFunction) throws {
            let fn = try registerNativeFunction(body, name: name, length: length)
            if let fastOp {
                setNativeFastKind(fn, CH_NATIVE_FAST_ATOMICS | (UInt32(fastOp.rawValue) << 8))
            }
            try defineBuiltin(tempRoot(at: aIdx), name: name, value: fn, attrs: .builtinMethod)
        }

        // Atomics.add / sub / and / or / xor / exchange
        let rmwSpecs: [(String, ChAtomicsFastOp)] = [
            ("add", CH_ATOMICS_OP_ADD),
            ("sub", CH_ATOMICS_OP_SUB),
            ("and", CH_ATOMICS_OP_AND),
            ("or", CH_ATOMICS_OP_OR),
            ("xor", CH_ATOMICS_OP_XOR),
            ("exchange", CH_ATOMICS_OP_EXCHANGE),
        ]
        for (opName, fastOp) in rmwSpecs {
            let opCode = Int32(fastOp.rawValue)
            try addAtomicsMethod(opName, length: 3, fastOp: fastOp) { vm, _, args in
                let mark = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
                let iIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
                let vIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
                defer { vm.popTempRoots(to: mark) }
                let info = try validateTA(vm, vm.tempRoot(at: mark), forWrite: true)
                let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))
                let (valBits, _) = try coerceAtomicValue(vm, kind: info.kind, val: vm.tempRoot(at: vIdx))
                guard let loc = resolveLoc(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                    throw VMError.jsException("TypeError: TypedArray buffer was detached or resized out of bounds")
                }
                let oldU64 = ch_atomics_elem_rmw(loc.ptr, info.elemSize, opCode, valBits)
                return try boxAtomicResult(vm, kind: info.kind, rawU64: oldU64)
            }
        }

        // Atomics.compareExchange(typedArray, index, expectedValue, replacementValue)
        try addAtomicsMethod("compareExchange", length: 4, fastOp: CH_ATOMICS_OP_COMPARE_EXCHANGE) { vm, _, args in
            let mark = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let iIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let eIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            let rIdx = vm.pushTempRoot(args.count > 3 ? args[3] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let info = try validateTA(vm, vm.tempRoot(at: mark), forWrite: true)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))
            let (expBits, _) = try coerceAtomicValue(vm, kind: info.kind, val: vm.tempRoot(at: eIdx))
            let (repBits, _) = try coerceAtomicValue(vm, kind: info.kind, val: vm.tempRoot(at: rIdx))
            guard let loc = resolveLoc(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer was detached or resized out of bounds")
            }
            let oldU64 = ch_atomics_elem_cmpxchg(loc.ptr, info.elemSize, expBits, repBits)
            return try boxAtomicResult(vm, kind: info.kind, rawU64: oldU64)
        }

        // Atomics.load(typedArray, index)
        try addAtomicsMethod("load", length: 2, fastOp: CH_ATOMICS_OP_LOAD) { vm, _, args in
            let mark = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let iIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let info = try validateTA(vm, vm.tempRoot(at: mark))
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))
            guard let loc = resolveLoc(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer was detached or resized out of bounds")
            }
            return try boxAtomicResult(vm, kind: info.kind, rawU64: ch_atomics_elem_load(loc.ptr, info.elemSize))
        }

        // Atomics.store(typedArray, index, value)
        try addAtomicsMethod("store", length: 3, fastOp: CH_ATOMICS_OP_STORE) { vm, _, args in
            let mark = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let iIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let vIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let info = try validateTA(vm, vm.tempRoot(at: mark), forWrite: true)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))
            let (storeBits, retVal) = try coerceAtomicValue(vm, kind: info.kind, val: vm.tempRoot(at: vIdx))
            let retIdx = vm.pushTempRoot(retVal)
            guard let loc = resolveLoc(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer was detached or resized out of bounds")
            }
            ch_atomics_elem_store(loc.ptr, info.elemSize, storeBits)
            return vm.tempRoot(at: retIdx)
        }

        // Atomics.isLockFree(size)
        try addAtomicsMethod("isLockFree", length: 1, fastOp: CH_ATOMICS_OP_IS_LOCK_FREE) { vm, _, args in
            let n = try toIntegerOrInfinity(vm, args.isEmpty ? .undefined : args[0])
            return .bool(n == 1.0 || n == 2.0 || n == 4.0 || n == 8.0)
        }

        // Atomics.pause([iterationNumber])
        try addAtomicsMethod("pause", length: 0, fastOp: CH_ATOMICS_OP_PAUSE) { _, _, args in
            let arg = args.isEmpty ? .undefined : args[0]
            var count = 0
            if !arg.isUndefined {
                guard let d = arg.asNumber, d.isFinite, d.rounded(.towardZero) == d else {
                    throw VMError.jsException("TypeError: Atomics.pause argument must be an integral Number")
                }
                count = min(max(Int(d), 0), 1024)
            }
            for _ in 0..<count { ch_atomic_pause() }
            return .undefined
        }

        func parseWaitArgs(
            _ vm: JSVM,
            taIdx: Int,
            iIdx: Int,
            vIdx: Int,
            tIdx: Int
        ) throws -> (info: ChAtomicTaInfo, index: Int, expected64: Int64, timeoutMs: Double) {
            let info = try validateTA(vm, vm.tempRoot(at: taIdx), waitable: true, requireShared: true)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))
            let expected64: Int64
            if info.kind == CH_TA_BIGINT64 {
                expected64 = vm.bigIntToInt64Truncating(try vm.toBigIntThrowing(vm.tempRoot(at: vIdx)))
            } else {
                expected64 = Int64(ch_f64_to_i32(try vm.toNumberThrowing(vm.tempRoot(at: vIdx))))
            }
            let rawT = try vm.toNumberThrowing(vm.tempRoot(at: tIdx))
            let timeoutMs = rawT.isNaN ? Double.infinity : max(rawT, 0.0)
            return (info, index, expected64, timeoutMs)
        }

        // Atomics.wait(typedArray, index, value, timeout)
        try addAtomicsMethod("wait", length: 4) { vm, _, args in
            let mark = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let iIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let vIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            let tIdx = vm.pushTempRoot(args.count > 3 ? args[3] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (info, index, expected64, timeoutMs) = try parseWaitArgs(vm, taIdx: mark, iIdx: iIdx, vIdx: vIdx, tIdx: tIdx)
            guard vm.canBlock else {
                throw VMError.jsException("TypeError: Atomics.wait cannot suspend this agent")
            }
            guard let loc = resolveLoc(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer is out of bounds")
            }
            let outcome = ch_atomics_wait_sync(
                vm.vmId, loc.baseAddr, loc.byteOffset, loc.ptr,
                info.kind == CH_TA_BIGINT64 ? 1 : 0, expected64, timeoutMs
            )
            let str = outcome == CH_ATOMIC_WAIT_OK ? "ok" : (outcome == CH_ATOMIC_WAIT_NOT_EQUAL ? "not-equal" : "timed-out")
            return try vm.allocString(str)
        }

        // Atomics.waitAsync(typedArray, index, value, timeout)
        let promiseCtor = getProperty(.object(globalObject), atomId: internAtom("Promise"))
        let promiseCtorRoot = pinOldIntrinsicRoot(promiseCtor)
        try addAtomicsMethod("waitAsync", length: 4) { vm, _, args in
            let mark = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let iIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let vIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            let tIdx = vm.pushTempRoot(args.count > 3 ? args[3] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let (info, index, expected64, timeoutMs) = try parseWaitArgs(vm, taIdx: mark, iIdx: iIdx, vIdx: vIdx, tIdx: tIdx)
            guard let loc = resolveLoc(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                throw VMError.jsException("TypeError: TypedArray buffer is out of bounds")
            }
            let isBigInt64 = info.kind == CH_TA_BIGINT64
            let current64: Int64 = isBigInt64
                ? Int64(bitPattern: ch_atomic_load_u64(loc.ptr))
                : Int64(Int32(bitPattern: ch_atomic_load_u32(loc.ptr)))

            func makeSyncResult(_ outcome: String) throws -> JSValue {
                let resObjPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                let resObjIdx = vm.pushTempRoot(.object(resObjPtr))
                defer { vm.popTempRoots(to: resObjIdx) }
                let s = try vm.allocString(outcome)
                try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("async"), value: .bool(false), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("value"), value: s, attrs: .defaultData)
                return vm.tempRoot(at: resObjIdx)
            }

            if current64 != expected64 { return try makeSyncResult("not-equal") }
            if timeoutMs == 0.0 { return try makeSyncResult("timed-out") }

            var capturedResolve: HostRoot? = nil
            let execFn = try vm.registerNativeFunction({ vm2, _, pArgs in
                if !pArgs.isEmpty { capturedResolve = vm2.pinRoot(pArgs[0]) }
                return .undefined
            }, name: "", length: 2)
            let exIdx = vm.pushTempRoot(execFn)
            let pArgs = [vm.tempRoot(at: exIdx)]
            let promise = try pArgs.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.getOldIntrinsicRoot(promiseCtorRoot), args: buf)
            }
            let pIdx = vm.pushTempRoot(promise)

            guard let liveLoc = resolveLoc(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                if let r = capturedResolve { vm.unpinRoot(r) }
                throw VMError.jsException("TypeError: TypedArray buffer is out of bounds")
            }
            var wid: UInt64 = 0
            let enq = ch_atomics_register_async(
                vm.vmId, liveLoc.baseAddr, liveLoc.byteOffset, liveLoc.ptr,
                isBigInt64 ? 1 : 0, expected64, timeoutMs, &wid
            )
            if enq == CH_ATOMIC_WAIT_NOT_EQUAL {
                if let r = capturedResolve { vm.unpinRoot(r) }
                return try makeSyncResult("not-equal")
            }
            if enq == CH_ATOMIC_WAIT_TIMED_OUT {
                if let r = capturedResolve { vm.unpinRoot(r) }
                return try makeSyncResult("timed-out")
            }
            if let resRoot = capturedResolve { vm.asyncAtomicResolvers[wid] = resRoot }
            let resObjPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let resObjIdx = vm.pushTempRoot(.object(resObjPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("async"), value: .bool(true), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: resObjIdx), atomId: vm.internAtom("value"), value: vm.tempRoot(at: pIdx), attrs: .defaultData)
            return vm.tempRoot(at: resObjIdx)
        }

        // Atomics.notify(typedArray, index, count)
        try addAtomicsMethod("notify", length: 3) { vm, _, args in
            let mark = vm.pushTempRoot(args.count > 0 ? args[0] : .undefined)
            let iIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let cIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let info = try validateTA(vm, vm.tempRoot(at: mark), waitable: true, requireShared: false)
            let index = try validateAtomicIndex(vm, liveLen: info.liveLen, indexArg: vm.tempRoot(at: iIdx))
            let maxWake: UInt64
            let cVal = vm.tempRoot(at: cIdx)
            if cVal.isUndefined {
                maxWake = UInt64.max
            } else {
                let d = try toIntegerOrInfinity(vm, cVal)
                if d <= 0.0 { maxWake = 0 }
                else if d.isInfinite || d >= Double(Int.max) { maxWake = UInt64.max }
                else { maxWake = UInt64(d) }
            }
            if info.isShared == 0 || maxWake == 0 { return .number(0.0) }
            guard let loc = resolveLoc(vm, taVal: vm.tempRoot(at: mark), index: index, elemSize: info.elemSize) else {
                return .number(0.0)
            }
            return try withUnsafeTemporaryAllocation(of: ChAtomicReadyItem.self, capacity: 16) { stackBuf in
                var heapBuf: UnsafeMutablePointer<ChAtomicReadyItem>? = nil
                var readyCount = 0
                let woken = ch_atomics_notify(
                    vm.vmId, loc.baseAddr, loc.byteOffset, maxWake,
                    stackBuf.baseAddress!, stackBuf.count, &heapBuf, &readyCount
                )
                defer { if let h = heapBuf { free(h) } }
                if readyCount > 0 {
                    let ptr = heapBuf ?? stackBuf.baseAddress!
                    _ = try vm.resolveAtomicReadyItems(UnsafeBufferPointer(start: ptr, count: readyCount))
                }
                return .number(Double(woken))
            }
        }

        let tagStr = try allocString("Atomics", oldGen: true)
        try defineBuiltin(tempRoot(at: aIdx), name: "\(JSVM.symPrefix)toStringTag", value: tagStr, attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "Atomics", value: tempRoot(at: aIdx), attrs: .builtinMethod)
    }
}
