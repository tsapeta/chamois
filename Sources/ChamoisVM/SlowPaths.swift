import CChamoisABI
import ChamoisCore

/// The VM of a callback from C. The caller of the C code keeps the VM alive, so the callbacks use
/// `_withUnsafeGuaranteedRef`: a call then has no atomic retain and release of the VM.
@inline(__always)
private func recoverVM(_ state: UnsafeMutablePointer<ChVmState>?) -> Unmanaged<JSVM> {
    Unmanaged.fromOpaque(state!.pointee.swiftVm!)
}

@inline(__always)
private func handleSlowError(_ error: Error, vm: JSVM, state: UnsafeMutablePointer<ChVmState>?) -> Int32 {
    if case VMError.jsException(let msg) = error {
        if vm.hasPendingJSException {
            vm.hasPendingJSException = false
        } else {
            state!.pointee.exceptionPauseReported = 0
            if let errVal = try? vm.makeErrorFromExceptionMessage(msg) {
                state!.pointee.exception = errVal.raw
            }
        }
        vm.syncToC()
        return CH_DISPATCH_THROW
    }
    if error is HeapError {
        vm.syncToC()
        return CH_DISPATCH_OOM
    }
    if case VMError.outOfMemory = error {
        vm.syncToC()
        return CH_DISPATCH_OOM
    }
    if case VMError.outOfFuel = error {
        // The end of the fuel budget stops the script. It is not an exception that the script
        // can catch (a nested run or `eval` in a native function reports it this way).
        vm.syncToC()
        return CH_DISPATCH_BUDGET
    }
    if let s = try? vm.allocString(String(describing: error)) {
        state!.pointee.exception = s.raw
    }
    vm.syncToC()
    return CH_DISPATCH_THROW
}

extension JSVM {
    /// `ChVmState.iterOp`: the parts of the iteration protocol that the C code does not do.
    static func installIterationOp(_ state: UnsafeMutablePointer<ChVmState>) {
        state.pointee.jsonHost = jsonHostPointer
        state.pointee.iterOp = { state, op, aRaw, bRaw, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let value = JSValue(raw: aRaw)
            do {
                let result: JSValue
                switch op {
                case UInt32(CH_ITER_OP_GET):
                    result = try vm.getPropertyThrowing(value, atomId: UInt32(truncatingIfNeeded: bRaw))
                case UInt32(CH_ITER_OP_CALL):
                    result = try vm.invokeNativeFunction(value, thisVal: JSValue(raw: bRaw), args: UnsafeBufferPointer(start: nil, count: 0))
                case UInt32(CH_ITER_OP_CLOSE):
                    vm.iteratorCloseAbrupt(value)
                    result = .undefined
                default:
                    throw VMError.jsException("TypeError: Iterator result is not an object")
                }
                vm.syncToC()
                outVal!.pointee = result.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }
    }

    static func makeSlowOps() -> ChSlowOps {
        var ops = ChSlowOps()

        ops.writeBarrier = { state, objOff, sv in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.heap.writeBarrier(container: objOff, stored: SmallValue(raw: sv))
            return CH_DISPATCH_OK
        } }

        ops.loadStr = { state, strIdx, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            guard let fp = state!.pointee.fp else { return CH_DISPATCH_THROW }
            guard let (mod, _) = vm.resolveFunctionCode(fp.pointee.fnId) else { return CH_DISPATCH_THROW }
            let i = Int(strIdx)
            guard i >= 0 && i < mod.stringCount else { return CH_DISPATCH_THROW }
            let cached = mod.strPoolBuf[i]
            if cached != 0 {
                outVal!.pointee = cached
                return CH_DISPATCH_OK
            }
            do {
                let s = try vm.materializeModuleStringLocked(mod, index: i)
                vm.syncToC()
                outVal!.pointee = s.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.add = { state, lhsRaw, rhsRaw, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let lhs = JSValue(raw: lhsRaw)
            let rhs = JSValue(raw: rhsRaw)
            let mark = vm.tempRoots.count
            let lIdx = vm.pushTempRoot(lhs)
            let rIdx = vm.pushTempRoot(rhs)
            defer { vm.popTempRoots(to: mark) }
            do {
                if lhs.isObject || lhs.isClosure {
                    vm.tempRoots[lIdx] = try vm.toPrimitiveThrowing(vm.tempRoot(at: lIdx), hint: .default)
                }
                let curRhs = vm.tempRoot(at: rIdx)
                if curRhs.isObject || curRhs.isClosure {
                    vm.tempRoots[rIdx] = try vm.toPrimitiveThrowing(curRhs, hint: .default)
                }
                let lp = vm.tempRoot(at: lIdx)
                let rp = vm.tempRoot(at: rIdx)
                if lp.isString || rp.isString {
                    let s = try vm.concatStringValues(lp, rp)
                    vm.syncToC()
                    outVal!.pointee = s.raw
                    return CH_DISPATCH_OK
                }
                if vm.isBigIntValue(lp) || vm.isBigIntValue(rp) {
                    let bi = try vm.bigIntBinaryOp(op: UInt32(CH_OP_ADD.rawValue), lhs: lp, rhs: rp)
                    vm.syncToC()
                    outVal!.pointee = bi.raw
                    return CH_DISPATCH_OK
                }
                let ln = try vm.toNumberThrowing(lp)
                let rn = try vm.toNumberThrowing(vm.tempRoot(at: rIdx))
                vm.syncToC()
                outVal!.pointee = JSValue.number(ln + rn).raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.toNumber = { state, valRaw, outNum in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                outNum!.pointee = try vm.toNumberThrowing(JSValue(raw: valRaw))
                vm.syncToC()
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.abstractEq = { state, lhsRaw, rhsRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                let eq = try vm.abstractEqualThrowing(JSValue(raw: lhsRaw), JSValue(raw: rhsRaw))
                vm.syncToC()
                return eq ? 1 : 0
            } catch {
                _ = handleSlowError(error, vm: vm, state: state)
                return -1
            }
        } }

        ops.strictEq = { state, lhsRaw, rhsRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            let a = JSValue(raw: lhsRaw)
            let b = JSValue(raw: rhsRaw)
            if a.isString && b.isString {
                return vm.stringsEqual(a, b) ? 1 : 0
            }
            if a.isCell && b.isCell && vm.isBigIntValue(a) && vm.isBigIntValue(b) {
                return vm.bigIntEquals(a, b) ? 1 : 0
            }
            if let na = a.asNumber, let nb = b.asNumber {
                return na == nb ? 1 : 0
            }
            return a == b ? 1 : 0
        } }

        ops.compareLt = { state, lhsRaw, rhsRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                let res = try vm.compareLessThanThrowing(JSValue(raw: lhsRaw), JSValue(raw: rhsRaw), leftFirst: true)
                vm.syncToC()
                return res == true ? 1 : 0
            } catch {
                _ = handleSlowError(error, vm: vm, state: state)
                return -1
            }
        } }

        ops.compareLe = { state, lhsRaw, rhsRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                let res = try vm.compareLessThanThrowing(JSValue(raw: rhsRaw), JSValue(raw: lhsRaw), leftFirst: false)
                vm.syncToC()
                return res == false ? 1 : 0
            } catch {
                _ = handleSlowError(error, vm: vm, state: state)
                return -1
            }
        } }

        ops.newObject = { state, inlineCap, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            do {
                let ptr = try vm.allocObjectCell(inlineCap: UInt16(inlineCap))
                outVal!.pointee = JSValue.object(ptr).raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        } }

        ops.newArray = { state, len, elemKind, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            do {
                let arr = try vm.allocArray(capacity: max(Int(len), 4), elementsKind: UInt16(elemKind))
                outVal!.pointee = arr.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        } }

        ops.getProp = { state, objRaw, localAtomId, ic, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            let atomId = vm.resolveCurrentModuleAtom(localAtomId)
            vm.hasPendingJSException = false
            do {
                let val = try vm.getPropertyThrowing(JSValue(raw: objRaw), atomId: atomId, ic: ic)
                vm.syncToC()
                outVal!.pointee = val.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.getProtoProp = { state, receiverRaw, protoOff, localAtomId, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            let atomId = vm.resolveCurrentModuleAtom(localAtomId)
            vm.hasPendingJSException = false
            do {
                let val = try vm.lookupPropertyWithReceiver(
                    on: .object(HeapPtr32(unchecked: protoOff)),
                    receiver: JSValue(raw: receiverRaw),
                    atomId: atomId
                )
                vm.syncToC()
                outVal!.pointee = val.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.setProp = { state, objRaw, localAtomId, valRaw, ic in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            let isDefine = (localAtomId & 0x8000_0000) != 0
            let atomId = vm.resolveCurrentModuleAtom(localAtomId & 0x7fff_ffff)
            vm.hasPendingJSException = false
            do {
                if isDefine {
                    try vm.defineFieldProperty(
                        JSValue(raw: objRaw),
                        atomId: atomId,
                        value: JSValue(raw: valRaw),
                        ic: ic
                    )
                } else {
                    try vm.setProperty(
                        JSValue(raw: objRaw),
                        atomId: atomId,
                        value: JSValue(raw: valRaw),
                        ic: ic,
                        strict: vm.isCurrentFrameStrict()
                    )
                }
                vm.syncToC()
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.getElem = { state, objRaw, keyRaw, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let obj = JSValue(raw: objRaw)
            let key = JSValue(raw: keyRaw)
            do {
                let isPrivate = vm.isPrivateKey(key)
                if (obj.isNull || obj.isUndefined) && !isPrivate {
                    throw VMError.jsException("TypeError: Cannot read properties of \(obj.isNull ? "null" : "undefined")")
                }
                if let symAtom = vm.symbolAtomId(key) {
                    let val = try isPrivate ? vm.privateGet(obj, key: key) : vm.getPropertyThrowing(obj, atomId: symAtom)
                    vm.syncToC()
                    outVal!.pointee = val.raw
                    return CH_DISPATCH_OK
                }
                if key.isString {
                    if !obj.isString, let atom = vm.internAtomFromAsciiString(key) {
                        vm.recordByValGet(obj: obj, key: key, atomId: atom)
                        let val = try vm.getPropertyThrowing(obj, atomId: atom)
                        vm.syncToC()
                        outVal!.pointee = val.raw
                        return CH_DISPATCH_OK
                    }
                    if let keyStr = vm.readString(key) {
                        if obj.isString, let idx = Int(keyStr), idx >= 0, String(idx) == keyStr,
                           let ch = try vm.stringCodeUnitString(obj, index: idx) {
                            vm.syncToC()
                            outVal!.pointee = ch.raw
                            return CH_DISPATCH_OK
                        }
                        let atom = vm.internAtom(keyStr)
                        vm.recordByValGet(obj: obj, key: key, atomId: atom)
                        let val = try vm.getPropertyThrowing(obj, atomId: atom)
                        vm.syncToC()
                        outVal!.pointee = val.raw
                        return CH_DISPATCH_OK
                    }
                }
                if obj.isObject, let ptr = obj.asPtr, !ptr.isNull,
                   let n = key.asNumber, n.isFinite, n >= 0, trunc(n) == n {
                    let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                    if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY &&
                       (hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64)) {
                        let i = Int(n)
                        let liveLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
                        let val = i < liveLen ? try vm.readBigIntTypedArrayElement(obj, index: i) : .undefined
                        vm.syncToC()
                        outVal!.pointee = val.raw
                        return CH_DISPATCH_OK
                    }
                }
                if obj.isString, let n = key.asNumber, n.isFinite, n >= 0, n < 4294967296.0, trunc(n) == n,
                   let ch = try vm.stringCodeUnitString(obj, index: Int(n)) {
                    vm.syncToC()
                    outVal!.pointee = ch.raw
                    return CH_DISPATCH_OK
                }
                if vm.numberKeyIsAbsent(obj, key: key) {
                    vm.syncToC()
                    outVal!.pointee = JSValue.undefined.raw
                    return CH_DISPATCH_OK
                }
                let mark = vm.tempRoots.count
                let objIdx = vm.pushTempRoot(obj)
                let keyIdx = vm.pushTempRoot(key)
                defer { vm.popTempRoots(to: mark) }
                let atom = try vm.toPropertyAtom(vm.tempRoot(at: keyIdx))
                vm.recordIntKeyAtom(obj: vm.tempRoot(at: objIdx), key: vm.tempRoot(at: keyIdx), atomId: atom)
                let curObj = vm.tempRoot(at: objIdx)
                let keyStr = vm.atomName(atom)
                if curObj.isString, let idx = Int(keyStr), idx >= 0, String(idx) == keyStr,
                   let ch = try vm.stringCodeUnitString(curObj, index: idx) {
                    vm.syncToC()
                    outVal!.pointee = ch.raw
                    return CH_DISPATCH_OK
                }
                let val = try vm.getPropertyThrowing(curObj, atomId: atom)
                vm.syncToC()
                outVal!.pointee = val.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.setElem = { state, objRaw, keyRaw, valRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let obj = JSValue(raw: objRaw)
            let key = JSValue(raw: keyRaw)
            let val = JSValue(raw: valRaw)
            let strict = vm.isCurrentFrameStrict()
            do {
                let isPrivate = vm.isPrivateKey(key)
                if (obj.isNull || obj.isUndefined) && !isPrivate {
                    throw VMError.jsException("TypeError: Cannot set properties of \(obj.isNull ? "null" : "undefined")")
                }
                if let symAtom = vm.symbolAtomId(key) {
                    if isPrivate {
                        try vm.privateSet(obj, key: key, value: val)
                    } else {
                        try vm.setProperty(obj, atomId: symAtom, value: val, strict: strict)
                    }
                    vm.syncToC()
                    return CH_DISPATCH_OK
                }
                if obj.isObject, let ptr = obj.asPtr, !ptr.isNull,
                   let kd = key.asNumber, kd.isFinite, kd >= 0, trunc(kd) == kd {
                    let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                    if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY &&
                       (hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64)) {
                        let mark = vm.pushTempRoot(obj)
                        let vIdx = vm.pushTempRoot(val)
                        defer { vm.popTempRoots(to: mark) }
                        let bi = try vm.toBigIntThrowing(vm.tempRoot(at: vIdx))
                        if vm.isTypedArrayImmutable(vm.tempRoot(at: mark)) {
                            if strict {
                                throw VMError.jsException("TypeError: Cannot assign to an element of a TypedArray backed by an immutable ArrayBuffer")
                            }
                            vm.syncToC()
                            return CH_DISPATCH_OK
                        }
                        try vm.writeBigIntTypedArrayElement(vm.tempRoot(at: mark), index: Int(kd), value: bi)
                        vm.syncToC()
                        return CH_DISPATCH_OK
                    }
                }
                if key.isString {
                    let atom: UInt32
                    if let asciiAtom = vm.internAtomFromAsciiString(key) {
                        atom = asciiAtom
                    } else if let keyStr = vm.readString(key) {
                        atom = vm.internAtom(keyStr)
                    } else {
                        atom = vm.internAtom("")
                    }
                    let oldShape: UInt32? = {
                        guard obj.isObject, let p = obj.asPtr, !p.isNull else { return nil }
                        let h = vm.heap.rawPtr(p).load(as: ChCellHeader.self)
                        return UInt32(h.kind) == CH_CELL_OBJECT ? h.extra : nil
                    }()
                    let mark = vm.tempRoots.count
                    let objIdx = vm.pushTempRoot(obj)
                    let keyIdx = vm.pushTempRoot(key)
                    defer { vm.popTempRoots(to: mark) }
                    try vm.setProperty(obj, atomId: atom, value: val, strict: strict)
                    if let oldShape {
                        let curObj = vm.tempRoot(at: objIdx)
                        let curKey = vm.tempRoot(at: keyIdx)
                        if let p = curObj.asPtr, !p.isNull {
                            let newShape = vm.heap.rawPtr(p).load(as: ChCellHeader.self).extra
                            vm.recordByValSet(oldShape: oldShape, newShape: newShape, obj: curObj, key: curKey, atomId: atom)
                        }
                    }
                    vm.syncToC()
                    return CH_DISPATCH_OK
                }
                // Handle Array growth / PackedDouble -> PackedSV transition on indexed write
                if obj.isObject, let ptr = obj.asPtr, !ptr.isNull, let kd = key.asNumber, kd.isFinite, kd >= 0, kd < Double(JSVM.denseArrayLimit), trunc(kd) == kd {
                    let idx = Int(kd)
                    let arrCell = vm.heap.rawPtr(ptr).load(as: ChArrayCell.self)
                    let hdr = arrCell.header
                    if UInt32(hdr.kind) == CH_CELL_ARRAY &&
                       (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE)) == 0 &&
                       vm.arrayStoresDensely(ptr, index: idx) &&
                       (idx < Int(hdr.extra) || vm.isArrayLengthWritable(ptr)) &&
                       arrCell.proto == vm.arrayProto.raw &&
                       !vm.arrayProtoChainHasIndex(idx) {
                        if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 {
                            if strict {
                                throw VMError.jsException("TypeError: Cannot assign to read only property '\(idx)' of object")
                            }
                            vm.syncToC()
                            return CH_DISPATCH_OK
                        }
                        try vm.arraySetDenseElement(arrayVal: obj, index: idx, value: val)
                        return CH_DISPATCH_OK
                    }
                }
                let mark = vm.tempRoots.count
                let objIdx = vm.pushTempRoot(obj)
                let keyIdx = vm.pushTempRoot(key)
                let valIdx = vm.pushTempRoot(val)
                defer { vm.popTempRoots(to: mark) }
                let keyStr = try vm.toPropertyKey(vm.tempRoot(at: keyIdx))
                let atom = vm.internAtom(keyStr)
                vm.recordIntKeyAtom(obj: vm.tempRoot(at: objIdx), key: vm.tempRoot(at: keyIdx), atomId: atom)
                try vm.setProperty(vm.tempRoot(at: objIdx), atomId: atom, value: vm.tempRoot(at: valIdx), strict: strict)
                vm.syncToC()
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.setIndexStrict = { state, objRaw, index, valRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                try vm.setProperty(JSValue(raw: objRaw), atomId: vm.internAtom(String(index)), value: JSValue(raw: valRaw), strict: true)
                vm.syncToC()
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.getLength = { state, objRaw, outVal in
            // The callers did the lookup in the caches of the VM (chamois_cached_length) before.
            recoverVM(state)._withUnsafeGuaranteedRef { vm in
                vm.syncFromC()
                vm.hasPendingJSException = false
                let obj = JSValue(raw: objRaw)
                do {
                    if obj.isNull || obj.isUndefined {
                        throw VMError.jsException("TypeError: Cannot read properties of \(obj.isNull ? "null" : "undefined") (reading 'length')")
                    }
                    if obj.isString && !vm.isSymbolValue(obj), let ptr = obj.asPtr, !ptr.isNull {
                        let len = ch_string_utf16_len(vm.statePtr.pointee.cageBase, ptr.raw)
                        vm.syncToC()
                        outVal!.pointee = JSValue.number(Double(len)).raw
                        return CH_DISPATCH_OK
                    }
                    let val = try vm.getPropertyThrowing(obj, atomId: vm.lengthAtomCached)
                    vm.syncToC()
                    outVal!.pointee = val.raw
                    return CH_DISPATCH_OK
                } catch {
                    return handleSlowError(error, vm: vm, state: state)
                }
            }
        }

        ops.arrayPush = { state, arrRaw, valRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            do {
                try vm.arrayPush(arrayVal: JSValue(raw: arrRaw), element: JSValue(raw: valRaw))
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        } }

        ops.newClosure = { state, fnId, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            do {
                let cl = try vm.allocClosure(fnId: fnId)
                outVal!.pointee = cl.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        } }

        ops.newCell = { state, initRaw, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            do {
                let cell = try vm.allocUpvalCell(initial: JSValue(raw: initRaw))
                outVal!.pointee = cell.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        } }

        ops.boxDouble = { state, num, outSv in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            do {
                let sv = try vm.heap.packSmallValue(.number(num), roots: vm)
                vm.syncToC()
                outSv!.pointee = sv.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        } }

        ops.getGlobal = { state, localAtomId, ic, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let atomId = vm.resolveCurrentModuleAtom(localAtomId)
            do {
                if !vm.globalLexAtoms.isEmpty && vm.globalLexAtoms.contains(atomId) {
                    if vm.globalLexTDZ.contains(atomId) {
                        throw VMError.jsException("ReferenceError: Cannot access '\(vm.atomName(atomId))' before initialization")
                    }
                    let val = try vm.getPropertyThrowing(.object(vm.globalLexEnv), atomId: atomId, ic: nil)
                    vm.recordGlobalCache(atomId: atomId, isLex: true)
                    if let ic = ic {
                        vm.recordGlobalLexPIC(ic: ic, atomId: atomId)
                    }
                    vm.syncToC()
                    outVal!.pointee = val.raw
                    return CH_DISPATCH_OK
                }
                if !vm.hasPropertyAtom(.object(vm.globalObject), atomId: atomId) {
                    throw VMError.jsException("ReferenceError: \(vm.atomName(atomId)) is not defined")
                }
                if let ic { vm.dropStaleGlobalPIC(ic) }
                let val = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: atomId, ic: ic)
                vm.recordGlobalCache(atomId: atomId, isLex: false)
                vm.syncToC()
                outVal!.pointee = val.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.setGlobal = { state, localAtomId, valRaw, ic in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let atomId = vm.resolveCurrentModuleAtom(localAtomId)
            let strict = vm.isCurrentFrameStrict()
            do {
                if !vm.globalLexAtoms.isEmpty && vm.globalLexAtoms.contains(atomId) {
                    if vm.globalLexTDZ.contains(atomId) {
                        throw VMError.jsException("ReferenceError: Cannot access '\(vm.atomName(atomId))' before initialization")
                    }
                    if vm.globalLexConsts.contains(atomId) {
                        throw VMError.jsException("TypeError: Assignment to constant variable.")
                    }
                    try vm.setProperty(.object(vm.globalLexEnv), atomId: atomId, value: JSValue(raw: valRaw), ic: nil, strict: true)
                    if let ic = ic {
                        vm.recordGlobalLexPIC(ic: ic, atomId: atomId)
                    }
                    vm.syncToC()
                    return CH_DISPATCH_OK
                }
                if strict && !vm.hasPropertyAtom(.object(vm.globalObject), atomId: atomId) {
                    throw VMError.jsException("ReferenceError: \(vm.atomName(atomId)) is not defined")
                }
                if let ic { vm.dropStaleGlobalPIC(ic) }
                try vm.setProperty(
                    .object(vm.globalObject),
                    atomId: atomId,
                    value: JSValue(raw: valRaw),
                    ic: ic,
                    strict: strict
                )
                vm.syncToC()
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.callNative = { state, calleeRaw, thisRaw, argsPtr, argc, outRet in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let count = Int(argc)
            do {
                let ret: JSValue
                if count > 0, let base = argsPtr {
                    ret = try base.withMemoryRebound(to: JSValue.self, capacity: count) { jsPtr in
                        try vm.invokeNativeFunction(
                            JSValue(raw: calleeRaw),
                            thisVal: JSValue(raw: thisRaw),
                            args: UnsafeBufferPointer(start: jsPtr, count: count)
                        )
                    }
                } else {
                    ret = try vm.invokeNativeFunction(
                        JSValue(raw: calleeRaw),
                        thisVal: JSValue(raw: thisRaw),
                        args: UnsafeBufferPointer(start: nil, count: 0)
                    )
                }
                state!.pointee.exceptionPauseReported = 0
                vm.syncToC()
                outRet!.pointee = ret.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.construct = { state, calleeRaw, argsPtr, argc, outRet in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let count = Int(argc)
            do {
                let ret: JSValue
                if count > 0, let base = argsPtr {
                    ret = try base.withMemoryRebound(to: JSValue.self, capacity: count) { jsPtr in
                        try vm.constructValue(
                            JSValue(raw: calleeRaw),
                            args: UnsafeBufferPointer(start: jsPtr, count: count)
                        )
                    }
                } else {
                    ret = try vm.constructValue(
                        JSValue(raw: calleeRaw),
                        args: UnsafeBufferPointer(start: nil, count: 0)
                    )
                }
                state!.pointee.exceptionPauseReported = 0
                vm.syncToC()
                outRet!.pointee = ret.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.typeOf = { state, valRaw, outVal in
            outVal!.pointee = ch_typeof_fast(state, state!.pointee.cageBase, valRaw)
            return CH_DISPATCH_OK
        }

        ops.callNativeId = { state, fnId, thisRaw, argsPtr, argc, outRet in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let count = Int(argc)
            do {
                let ret: JSValue
                if count > 0, let base = argsPtr {
                    ret = try base.withMemoryRebound(to: JSValue.self, capacity: count) { jsPtr in
                        try vm.invokeNativeId(
                            fnId,
                            thisVal: JSValue(raw: thisRaw),
                            args: UnsafeBufferPointer(start: jsPtr, count: count)
                        )
                    }
                } else {
                    ret = try vm.invokeNativeId(
                        fnId,
                        thisVal: JSValue(raw: thisRaw),
                        args: UnsafeBufferPointer(start: nil, count: 0)
                    )
                }
                vm.syncToC()
                outRet!.pointee = ret.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.instanceOf = { state, lhsRaw, rhsRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                let res = try vm.instanceOfThrowing(JSValue(raw: lhsRaw), JSValue(raw: rhsRaw))
                vm.syncToC()
                return res ? 1 : 0
            } catch {
                _ = handleSlowError(error, vm: vm, state: state)
                return -1
            }
        } }

        ops.setProto = { state, objRaw, protoRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.setProto(JSValue(raw: objRaw), JSValue(raw: protoRaw))
            return CH_DISPATCH_OK
        } }

        ops.newArguments = { state, fp, restStart, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            defer { vm.syncToC() }
            guard let fp else {
                outVal!.pointee = CH_ETAG_UNDEFINED
                return CH_DISPATCH_OK
            }
            let argc = Int(fp.pointee.argc)
            let argPtr = fp.pointee.argPtr
            let mark = vm.tempRoots.count
            defer { vm.popTempRoots(to: mark) }
            // Root all incoming arguments BEFORE any allocation (safe under gcStress)
            if let argPtr, argc > 0 {
                for i in 0..<argc {
                    _ = vm.pushTempRoot(JSValue(raw: argPtr[i]))
                }
            }
            do {
                if restStart == 0xFFFF,
                   let argsObj = try vm.makeArgumentsObject(
                       argc: argc,
                       argRootBase: mark,
                       fp: fp,
                       unmapped: vm.closureIsUnmappedArguments(fnId: Int(fp.pointee.fnId))
                   ) {
                    outVal!.pointee = argsObj.raw
                } else if restStart == 0xFFFF {
                    let cap = UInt16(min(max(argc + 2, 4), 16))
                    let objPtr = try vm.allocObjectCell(inlineCap: cap)
                    let hdrPtr = vm.heap.rawPtr(objPtr).assumingMemoryBound(to: ChCellHeader.self)
                    hdrPtr.pointee.flags |= UInt8(CH_FLAG_ARGUMENTS)
                    let objIdx = vm.pushTempRoot(.object(objPtr))
                    for i in 0..<argc {
                        let atom = vm.internAtom(String(i))
                        try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: atom, value: vm.tempRoot(at: mark + i), attrs: .defaultData)
                    }
                    let lenAtom = vm.internAtom("length")
                    try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: lenAtom, value: .number(Double(argc)), attrs: .builtinMethod)
                    if vm.closureIsUnmappedArguments(fnId: Int(fp.pointee.fnId)) {
                        try vm.defineJSAccessor(
                            on: vm.tempRoot(at: objIdx),
                            name: "callee",
                            getter: vm.throwTypeErrorFn,
                            setter: vm.throwTypeErrorFn,
                            mergeExisting: false,
                            attrs: []
                        )
                    } else {
                        let calleeVal = JSValue.closure(HeapPtr32(unchecked: fp.pointee.closure))
                        let calleeAtom = vm.internAtom("callee")
                        try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: calleeAtom, value: calleeVal, attrs: .builtinMethod)
                    }
                    let symIterAtom = vm.internAtom(JSVM.symIterator)
                    let arrIterVal = vm.getProperty(.object(vm.arrayProto), atomId: symIterAtom)
                    if !arrIterVal.isUndefined {
                        try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: symIterAtom, value: arrIterVal, attrs: .builtinMethod)
                    }
                    outVal!.pointee = vm.tempRoot(at: objIdx).raw
                } else {
                    let start = Int(restStart)
                    let count = max(argc - start, 0)
                    let arr = try vm.allocArray(capacity: count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let arrIdx = vm.pushTempRoot(arr)
                    if start < argc {
                        for i in start..<argc {
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: mark + i))
                        }
                    }
                    outVal!.pointee = vm.tempRoot(at: arrIdx).raw
                }
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        } }

        ops.dispatchInterpreted = { state, entryFp, outRet in
            chamois_dispatch_run(state, entryFp, outRet)
        }

        ops.binaryOp = { state, op, lhsRaw, rhsRaw, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                if op == UInt32(CH_OP_LOAD_CELL.rawValue) {
                    throw VMError.jsException("ReferenceError: Cannot access variable before initialization")
                }
                if op == UInt32(CH_OP_GT.rawValue) {
                    let res = try vm.compareLessThanThrowing(JSValue(raw: rhsRaw), JSValue(raw: lhsRaw), leftFirst: false)
                    vm.syncToC()
                    outVal!.pointee = JSValue.bool(res == true).raw
                    return CH_DISPATCH_OK
                }
                if op == UInt32(CH_OP_GE.rawValue) {
                    let res = try vm.compareLessThanThrowing(JSValue(raw: lhsRaw), JSValue(raw: rhsRaw), leftFirst: true)
                    vm.syncToC()
                    outVal!.pointee = JSValue.bool(res == false).raw
                    return CH_DISPATCH_OK
                }
                let res = try vm.bigIntBinaryOp(op: op, lhs: JSValue(raw: lhsRaw), rhs: JSValue(raw: rhsRaw))
                vm.syncToC()
                outVal!.pointee = res.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.boxThis = { state, valRaw, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                let boxed = try vm.toObjectThrowing(JSValue(raw: valRaw))
                vm.syncToC()
                outVal!.pointee = boxed.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.derivedCtorReturn = { state, retRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let err: VMError = JSValue(raw: retRaw).isEmpty
                ? .jsException("ReferenceError: Must call super constructor in derived class before accessing 'this' or returning from derived constructor")
                : .jsException("TypeError: Derived constructors may only return object or undefined")
            return handleSlowError(err, vm: vm, state: state)
        } }

        ops.stackOverflow = { state in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            return handleSlowError(VMError.jsException("RangeError: Maximum call stack size exceeded"), vm: vm, state: state)
        } }

        ops.rawCodePc = { state, fnId, ip in
            guard let ip else { return 0 }
            return recoverVM(state)._withUnsafeGuaranteedRef { UInt32($0.rawCodePc(fnId: Int(fnId), ip: ip) ?? 0) }
        }

        ops.ctorNames = { state, fnId, names, count in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            guard let (mod, localId) = vm.resolveFunctionCode(fnId), localId >= 0, localId < mod.functionCount else { return count }
            let atomMap = vm.funcMetaPtr[Int(fnId)].atomMap
            switch mod.backing {
            case .mapped(let img):
                let d = img.funcDesc(at: localId)
                if !img.isCompactCode {
                    return ch_ctor_scan_names(img.codePointer(for: d), UInt32(d.codeLen), atomMap, names, count)
                }
                if let coldPtr = mod.coldDecodedCode[localId] {
                    return ch_ctor_scan_names(coldPtr, UInt32(d.codeLen), atomMap, names, count)
                }
                var tmp = [UInt32](repeating: 0, count: Int(d.codeLen))
                guard d.codeLen > 0, tmp.withUnsafeMutableBufferPointer({ img.decodeFunctionCode(for: d, into: $0.baseAddress!) }) else {
                    return count
                }
                return tmp.withUnsafeBufferPointer {
                    ch_ctor_scan_names($0.baseAddress, UInt32($0.count), atomMap, names, count)
                }
            case .bytecode:
                // Empty for a function that the compiler did not compile yet (lazy mode).
                return mod.pendingBytecodeCode[localId].withUnsafeBufferPointer {
                    ch_ctor_scan_names($0.baseAddress, UInt32($0.count), atomMap, names, count)
                }
            }
        } }

        ops.settleNursery = { state in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            guard vm.statePtr.pointee.nurserySettled == 0,
                  vm.statePtr.pointee.gcStress == 0 else {
                return
            }
            vm.statePtr.pointee.nurserySettled = 1
            vm.syncFromC()
            _ = try? vm.heap.collectMinor(roots: vm)
            vm.syncToC()
        } }

        ops.holdPrototypes = { state, protoOff in
            recoverVM(state)._withUnsafeGuaranteedRef { $0.markProtoChainInPIC(protoOff) }
        }

        ops.moduleAtom = { state, fnId, atomIdx in
            recoverVM(state)._withUnsafeGuaranteedRef { vm in
                guard let (module, _) = vm.resolveFunctionCode(fnId), Int(atomIdx) < module.atomCount else { return 0 }
                return vm.resolveModuleAtomLocked(module, localAtomId: Int(atomIdx))
            }
        }

        ops.prepareFunc = { state, fnId, warm in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            do {
                try vm.prepareFunctionLocked(fnId: fnId, warm: warm != 0)
                vm.syncToC()
                return CH_DISPATCH_OK
            } catch let err as BytecodeVerifyError {
                return handleSlowError(VMError.jsException("SyntaxError: \(err)"), vm: vm, state: state)
            } catch let err as BytecodeFileError {
                return handleSlowError(VMError.jsException("SyntaxError: \(err)"), vm: vm, state: state)
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.iterElement = { state, objRaw, index, checkHas, present, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let mark = vm.pushTempRoot(JSValue(raw: objRaw))
            defer { vm.popTempRoots(to: mark) }
            do {
                if checkHas != 0, !(try vm.hasIndexedElement(vm.tempRoot(at: mark), index: Int64(index))) {
                    vm.syncToC()
                    present!.pointee = 0
                    return CH_DISPATCH_OK
                }
                let val = try vm.getIndexedElementThrowing(vm.tempRoot(at: mark), index: Int64(index))
                vm.syncToC()
                present!.pointee = 1
                outVal!.pointee = val.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.flatMapAppend = { state, outArrRaw, mappedRaw in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            let outIdx = vm.pushTempRoot(JSValue(raw: outArrRaw))
            let mIdx = vm.pushTempRoot(JSValue(raw: mappedRaw))
            defer { vm.popTempRoots(to: outIdx) }
            do {
                if try vm.isArrayThrowing(vm.tempRoot(at: mIdx)) {
                    let mLen = try vm.getArrayLikeLengthThrowing(vm.tempRoot(at: mIdx))
                    for j in 0..<mLen {
                        if !(try vm.hasIndexedElement(vm.tempRoot(at: mIdx), index: Int64(j))) { continue }
                        let sub = try vm.getIndexedElementThrowing(vm.tempRoot(at: mIdx), index: Int64(j))
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: sub)
                    }
                } else {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: mIdx))
                }
                vm.syncToC()
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.newObjBuf = { state, tplIdx, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            guard let fp = state!.pointee.fp,
                  let (mod, _) = vm.resolveFunctionCode(fp.pointee.fnId) else {
                return CH_DISPATCH_THROW
            }
            do {
                let obj = try vm.newObjBufSlowLocked(mod: mod, tplIdx: tplIdx)
                vm.syncToC()
                outVal!.pointee = obj.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        ops.newArrBuf = { state, tplIdx, outVal in recoverVM(state)._withUnsafeGuaranteedRef { vm in
            vm.syncFromC()
            vm.hasPendingJSException = false
            guard let fp = state!.pointee.fp,
                  let (mod, _) = vm.resolveFunctionCode(fp.pointee.fnId) else {
                return CH_DISPATCH_THROW
            }
            do {
                let arr = try vm.newArrBufSlowLocked(mod: mod, tplIdx: tplIdx)
                vm.syncToC()
                outVal!.pointee = arr.raw
                return CH_DISPATCH_OK
            } catch {
                return handleSlowError(error, vm: vm, state: state)
            }
        } }

        return ops
    }

    func newObjBufSlowLocked(mod: LoadedModule, tplIdx: UInt32) throws -> JSValue {
        guard let tblPtr = mod.litBufPtr,
              Int(tplIdx) < Int(tblPtr.pointee.objCount),
              let objs = tblPtr.pointee.objs,
              let entries = tblPtr.pointee.objEntries,
              let cache = tblPtr.pointee.objCache else {
            throw VMError.runtimeError("Literal object template \(tplIdx) out of range")
        }
        let desc = objs[Int(tplIdx)]
        let count = Int(desc.count)
        let cap = UInt16(desc.inlineCap)
        let entryBase = Int(desc.entryOffset)
        guard count >= 2, cap >= desc.count || cap == 255,
              UInt64(desc.entryOffset) + UInt64(desc.count) <= UInt64(tblPtr.pointee.objEntryCount) else {
            throw VMError.runtimeError("Invalid literal object template \(tplIdx)")
        }

        // Materialize all string literals in the template before allocating the object.
        for i in 0..<count {
            let packed = entries[entryBase + i].packed
            if (packed & 7) == UInt32(CH_LIT_STR_IDX) {
                let sIdx = Int(packed >> 3)
                guard sIdx >= 0 && sIdx < mod.stringCount else {
                    throw VMError.runtimeError("Literal object string index \(sIdx) out of range")
                }
                if mod.strPoolBuf[sIdx] == 0 {
                    _ = try materializeModuleStringLocked(mod, index: sIdx)
                }
            }
        }

        // Lazily build and cache the shared ShapeId with the exact inlineCap of the object.
        var shapeId = cache[Int(tplIdx)].shapeId
        if shapeId == 0 {
            let atoms = try (0..<count).map { i in
                let localAtom = Int(entries[entryBase + i].atomIdx)
                guard localAtom < mod.atomCount else {
                    throw VMError.runtimeError("Literal object atom index \(localAtom) out of range")
                }
                return resolveModuleAtomLocked(mod, localAtomId: localAtom)
            }
            if count > Int(cap) {
                guard let shape = shapes.shapeOfLiteral(atoms, inlineCap: cap) else {
                    throw VMError.runtimeError("Invalid literal object template \(tplIdx)")
                }
                shapeId = shape
            } else {
                for atom in atoms {
                    shapeId = shapes.transitionAdd(from: shapeId, atomId: atom, inlineCap: cap).nextShape
                }
            }
            if !ShapeTable.isDictionary(shapeId) {
                cache[Int(tplIdx)].shapeId = shapeId
            }
        }

        let objPtr = try allocObjectCell(inlineCap: cap, shapeId: shapeId)
        let mark = tempRoots.count
        let objRootIdx = pushTempRoot(.object(objPtr))
        defer { popTempRoots(to: mark) }
        // All slots have a value (undefined) before the next allocation.
        try preallocateOverflowIfNeededNoSyncLocked(objIdx: objRootIdx, neededTotalSlots: count)

        for i in 0..<count {
            let packed = entries[entryBase + i].packed
            let sv: SmallValue
            switch packed & 7 {
            case UInt32(CH_LIT_NULL):
                sv = .null
            case UInt32(CH_LIT_FALSE):
                sv = .false
            case UInt32(CH_LIT_TRUE):
                sv = .true
            case UInt32(CH_LIT_SMI):
                sv = SmallValue(raw: packed)
            case UInt32(CH_LIT_STR_IDX):
                let sIdx = Int(packed >> 3)
                let sRaw = mod.strPoolBuf[sIdx]
                guard sRaw != 0, let sPtr = JSValue(raw: sRaw).asPtr else {
                    throw VMError.runtimeError("Unmaterialized literal string \(sIdx)")
                }
                sv = .string(sPtr)
            case UInt32(CH_LIT_DOUBLE):
                let dIdx = Int(packed >> 3)
                guard let doubles = tblPtr.pointee.doubles, dIdx < Int(tblPtr.pointee.doubleCount) else {
                    throw VMError.runtimeError("Literal double index \(dIdx) out of range")
                }
                sv = try heap.packSmallValue(.number(doubles[dIdx]), roots: self)
            default:
                sv = .undefined
            }
            writePreallocatedSlot(objPtr: tempRoot(at: objRootIdx).asPtr!, inlineCap: cap, slot: UInt32(i), sv: sv)
        }
        return tempRoot(at: objRootIdx)
    }

    func newArrBufSlowLocked(mod: LoadedModule, tplIdx: UInt32) throws -> JSValue {
        guard let tblPtr = mod.litBufPtr,
              Int(tplIdx) < Int(tblPtr.pointee.arrCount),
              let arrs = tblPtr.pointee.arrs else {
            throw VMError.runtimeError("Literal array template \(tplIdx) out of range")
        }
        let desc = arrs[Int(tplIdx)]
        let count = Int(desc.count)
        guard count <= 4096 else {
            throw VMError.runtimeError("Invalid literal array template \(tplIdx)")
        }

        if UInt32(desc.elemKind) == CH_ELEM_PACKED_DOUBLE {
            guard let doubles = tblPtr.pointee.doubles,
                  UInt64(desc.entryOffset) + UInt64(desc.count) <= UInt64(tblPtr.pointee.doubleCount) else {
                throw VMError.runtimeError("Invalid literal double array template \(tplIdx)")
            }
            let arrVal = try allocArray(capacity: max(count, 4), elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
            let arrPtr = arrVal.asPtr!
            let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            arrCell.pointee.header.extra = UInt32(desc.count)
            let storPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            let da = heap.rawPtr(storPtr).assumingMemoryBound(to: ChDoubleArrayCell.self)
            da.pointee.len = UInt32(desc.count)
            if count > 0 {
                _ = memcpy(
                    heap.rawPtr(storPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride),
                    doubles.advanced(by: Int(desc.entryOffset)),
                    count * MemoryLayout<Double>.stride
                )
            }
            return arrVal
        }

        guard UInt32(desc.elemKind) == CH_ELEM_PACKED_SV,
              let entries = tblPtr.pointee.arrEntries,
              UInt64(desc.entryOffset) + UInt64(desc.count) <= UInt64(tblPtr.pointee.arrEntryCount) else {
            throw VMError.runtimeError("Invalid literal array template \(tplIdx)")
        }
        let entryBase = Int(desc.entryOffset)
        for i in 0..<count {
            let packed = entries[entryBase + i]
            if (packed & 7) == UInt32(CH_LIT_STR_IDX) {
                let sIdx = Int(packed >> 3)
                guard sIdx >= 0 && sIdx < mod.stringCount else {
                    throw VMError.runtimeError("Literal array string index \(sIdx) out of range")
                }
                if mod.strPoolBuf[sIdx] == 0 {
                    _ = try materializeModuleStringLocked(mod, index: sIdx)
                }
            }
        }

        let arrVal = try allocArray(capacity: max(count, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let mark = tempRoots.count
        let arrRootIdx = pushTempRoot(arrVal)
        defer { popTempRoots(to: mark) }

        do {
            let arrPtr = tempRoot(at: arrRootIdx).asPtr!
            let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            arrCell.pointee.header.extra = UInt32(desc.count)
            let storPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            let sa = heap.rawPtr(storPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            sa.pointee.len = UInt32(desc.count)
            let elemsPtr = heap.rawPtr(storPtr)
                .advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
                .assumingMemoryBound(to: UInt32.self)
            for i in 0..<count { elemsPtr[i] = CH_SV_UNDEFINED }
        }

        for i in 0..<count {
            let packed = entries[entryBase + i]
            let sv: SmallValue
            switch packed & 7 {
            case UInt32(CH_LIT_UNDEFINED):
                continue
            case UInt32(CH_LIT_NULL):
                sv = .null
            case UInt32(CH_LIT_FALSE):
                sv = .false
            case UInt32(CH_LIT_TRUE):
                sv = .true
            case UInt32(CH_LIT_SMI):
                sv = SmallValue(raw: packed)
            case UInt32(CH_LIT_STR_IDX):
                let sIdx = Int(packed >> 3)
                let sRaw = mod.strPoolBuf[sIdx]
                guard sRaw != 0, let sPtr = JSValue(raw: sRaw).asPtr else {
                    throw VMError.runtimeError("Unmaterialized literal string \(sIdx)")
                }
                sv = .string(sPtr)
            case UInt32(CH_LIT_DOUBLE):
                let dIdx = Int(packed >> 3)
                guard let doubles = tblPtr.pointee.doubles, dIdx < Int(tblPtr.pointee.doubleCount) else {
                    throw VMError.runtimeError("Literal double index \(dIdx) out of range")
                }
                sv = try heap.packSmallValue(.number(doubles[dIdx]), roots: self)
            default:
                sv = .undefined
            }
            let curArr = tempRoot(at: arrRootIdx).asPtr!
            let curStor = HeapPtr32(unchecked: heap.rawPtr(curArr).load(as: ChArrayCell.self).storage)
            heap.rawPtr(curStor)
                .advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + i * 4)
                .storeBytes(of: sv.raw, as: UInt32.self)
            heap.writeBarrier(container: curStor.raw, stored: sv)
        }
        return tempRoot(at: arrRootIdx)
    }
}

private func withUnsafeBufferPointer<T, R>(to value: inout T, _ body: (UnsafeBufferPointer<T>) throws -> R) rethrows -> R {
    try withUnsafePointer(to: &value) { ptr in
        try body(UnsafeBufferPointer(start: ptr, count: 1))
    }
}
