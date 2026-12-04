import CChamoisABI
import ChamoisCore
import Foundation

@inline(__always)
private func recoverVM(_ state: UnsafeMutablePointer<ChVmState>?) -> JSVM {
    Unmanaged<JSVM>.fromOpaque(state!.pointee.swiftVm!).takeUnretainedValue()
}

extension JSVM {
    static func makeSlowOps() -> ChSlowOps {
        var ops = ChSlowOps()

        ops.writeBarrier = { state, objOff, sv in
            let vm = recoverVM(state)
            vm.heap.writeBarrier(container: objOff, stored: SmallValue(raw: sv))
            return CH_DISPATCH_OK
        }

        ops.loadStr = { state, strIdx, outVal in
            let vm = recoverVM(state)
            vm.syncFromC()
            guard let fp = state!.pointee.fp else { return CH_DISPATCH_THROW }
            let mod = vm.loadedModules.first { mod in
                let base = mod.baseFnId
                return fp.pointee.fnId >= base && fp.pointee.fnId < base + UInt32(mod.bytecode.functions.count)
            }
            guard let mod else { return CH_DISPATCH_THROW }
            let i = Int(strIdx)
            if !mod.cachedStrings[i].isEmpty {
                outVal!.pointee = mod.cachedStrings[i].raw
                return CH_DISPATCH_OK
            }
            do {
                let s = try vm.allocString(mod.bytecode.strings[i], oldGen: true)
                mod.cachedStrings[i] = s
                outVal!.pointee = s.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.add = { state, lhsRaw, rhsRaw, outVal in
            let vm = recoverVM(state)
            let lhs = JSValue(raw: lhsRaw)
            let rhs = JSValue(raw: rhsRaw)
            if lhs.isString || rhs.isString {
                let combined = vm.toDisplayString(lhs) + vm.toDisplayString(rhs)
                do {
                    let s = try vm.allocString(combined)
                    outVal!.pointee = s.raw
                    return CH_DISPATCH_OK
                } catch {
                    return CH_DISPATCH_OOM
                }
            }
            let sum = vm.toNumber(lhs) + vm.toNumber(rhs)
            outVal!.pointee = JSValue.number(sum).raw
            return CH_DISPATCH_OK
        }

        ops.toNumber = { state, valRaw, outNum in
            let vm = recoverVM(state)
            outNum!.pointee = vm.toNumber(JSValue(raw: valRaw))
            return CH_DISPATCH_OK
        }

        ops.abstractEq = { state, lhsRaw, rhsRaw in
            let vm = recoverVM(state)
            let a = JSValue(raw: lhsRaw)
            let b = JSValue(raw: rhsRaw)
            if a == b {
                if let n = a.asNumber { return n == n ? 1 : 0 }
                return 1
            }
            if (a.isNull && b.isUndefined) || (a.isUndefined && b.isNull) { return 1 }
            if a.isString && b.isString { return vm.stringsEqual(a, b) ? 1 : 0 }
            if (a.isNumber && b.isString) || (a.isString && b.isNumber) || a.isBool || b.isBool {
                return vm.toNumber(a) == vm.toNumber(b) ? 1 : 0
            }
            return 0
        }

        ops.strictEq = { state, lhsRaw, rhsRaw in
            let vm = recoverVM(state)
            let a = JSValue(raw: lhsRaw)
            let b = JSValue(raw: rhsRaw)
            if a.isString && b.isString {
                return vm.stringsEqual(a, b) ? 1 : 0
            }
            if let na = a.asNumber, let nb = b.asNumber {
                return na == nb ? 1 : 0
            }
            return a == b ? 1 : 0
        }

        ops.compareLt = { state, lhsRaw, rhsRaw in
            let vm = recoverVM(state)
            let a = JSValue(raw: lhsRaw)
            let b = JSValue(raw: rhsRaw)
            if a.isString && b.isString {
                return (vm.readString(a) ?? "") < (vm.readString(b) ?? "") ? 1 : 0
            }
            return vm.toNumber(a) < vm.toNumber(b) ? 1 : 0
        }

        ops.compareLe = { state, lhsRaw, rhsRaw in
            let vm = recoverVM(state)
            let a = JSValue(raw: lhsRaw)
            let b = JSValue(raw: rhsRaw)
            if a.isString && b.isString {
                return (vm.readString(a) ?? "") <= (vm.readString(b) ?? "") ? 1 : 0
            }
            return vm.toNumber(a) <= vm.toNumber(b) ? 1 : 0
        }

        ops.newObject = { state, inlineCap, outVal in
            let vm = recoverVM(state)
            do {
                let ptr = try vm.allocObjectCell(inlineCap: UInt16(inlineCap))
                outVal!.pointee = JSValue.object(ptr).raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.newArray = { state, len, elemKind, outVal in
            let vm = recoverVM(state)
            do {
                let arr = try vm.allocArray(capacity: max(Int(len), 4), elementsKind: UInt16(elemKind))
                outVal!.pointee = arr.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.getProp = { state, objRaw, localAtomId, ic, outVal in
            let vm = recoverVM(state)
            let atomId = vm.resolveCurrentModuleAtom(localAtomId)
            vm.hasPendingJSException = false
            do {
                let val = try vm.getPropertyThrowing(JSValue(raw: objRaw), atomId: atomId, ic: ic)
                outVal!.pointee = val.raw
                return CH_DISPATCH_OK
            } catch VMError.jsException(let msg) {
                if vm.hasPendingJSException {
                    vm.hasPendingJSException = false
                } else if let errVal = try? vm.makeErrorFromExceptionMessage(msg) {
                    state!.pointee.exception = errVal.raw
                }
                vm.syncToC()
                return CH_DISPATCH_THROW
            } catch VMError.outOfMemory, HeapError.outOfMemory {
                return CH_DISPATCH_OOM
            } catch {
                if let s = try? vm.allocString(String(describing: error)) { state!.pointee.exception = s.raw }
                vm.syncToC()
                return CH_DISPATCH_THROW
            }
        }

        ops.setProp = { state, objRaw, localAtomId, valRaw, ic in
            let vm = recoverVM(state)
            let atomId = vm.resolveCurrentModuleAtom(localAtomId)
            do {
                try vm.setProperty(JSValue(raw: objRaw), atomId: atomId, value: JSValue(raw: valRaw), ic: ic)
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.getElem = { state, objRaw, keyRaw, outVal in
            let vm = recoverVM(state)
            let obj = JSValue(raw: objRaw)
            let key = JSValue(raw: keyRaw)
            if let keyStr = vm.readString(key) {
                let atom = vm.internAtom(keyStr)
                vm.recordByValGet(obj: obj, key: key, atomId: atom)
                outVal!.pointee = vm.getProperty(obj, atomId: atom).raw
                return CH_DISPATCH_OK
            }
            if obj.isString, let n = key.asNumber, n.isFinite, n >= 0, trunc(n) == n, let buf = vm.readStringBytes(obj), n < Double(buf.count) {
                let i = Int(n)
                do {
                    var byte = buf[i]
                    let ch = try withUnsafeBufferPointer(to: &byte) { try vm.allocStringInline(bytes: $0) }
                    outVal!.pointee = ch.raw
                    return CH_DISPATCH_OK
                } catch {
                    return CH_DISPATCH_OOM
                }
            }
            if obj.isObject || obj.isClosure {
                let keyStr = vm.toDisplayString(key)
                let atom = vm.internAtom(keyStr)
                outVal!.pointee = vm.getProperty(obj, atomId: atom).raw
                return CH_DISPATCH_OK
            }
            outVal!.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_OK
        }

        ops.setElem = { state, objRaw, keyRaw, valRaw in
            let vm = recoverVM(state)
            let obj = JSValue(raw: objRaw)
            let key = JSValue(raw: keyRaw)
            let val = JSValue(raw: valRaw)
            if let keyStr = vm.readString(key) {
                let atom = vm.internAtom(keyStr)
                let oldShape: UInt32? = {
                    guard obj.isObject, let p = obj.asPtr, !p.isNull else { return nil }
                    let h = vm.heap.rawPtr(p).load(as: ChCellHeader.self)
                    return UInt32(h.kind) == CH_CELL_OBJECT ? h.extra : nil
                }()
                let mark = vm.tempRoots.count
                let objIdx = vm.pushTempRoot(obj)
                let keyIdx = vm.pushTempRoot(key)
                defer { vm.popTempRoots(to: mark) }
                do {
                    try vm.setProperty(obj, atomId: atom, value: val)
                    if let oldShape {
                        let curObj = vm.tempRoot(at: objIdx)
                        let curKey = vm.tempRoot(at: keyIdx)
                        if let p = curObj.asPtr, !p.isNull {
                            let newShape = vm.heap.rawPtr(p).load(as: ChCellHeader.self).extra
                            vm.recordByValSet(oldShape: oldShape, newShape: newShape, obj: curObj, key: curKey, atomId: atom)
                        }
                    }
                    return CH_DISPATCH_OK
                } catch {
                    return CH_DISPATCH_OOM
                }
            }
            // Handle Array growth / PackedDouble -> PackedSV transition on indexed write
            if obj.isObject, let ptr = obj.asPtr, !ptr.isNull, let kd = key.asNumber, kd.isFinite, kd >= 0, kd < Double(1 << 22), trunc(kd) == kd {
                let idx = Int(kd)
                let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_ARRAY {
                    do {
                        let rootMark = vm.tempRoots.count
                        let arrIdx = vm.pushTempRoot(obj)
                        let valIdx = vm.pushTempRoot(val)
                        defer { vm.popTempRoots(to: rootMark) }
                        if vm.heap.rawPtr(vm.tempRoot(at: arrIdx).asPtr!).load(as: ChArrayCell.self).storage == 0 {
                            return CH_DISPATCH_OOM
                        }
                        while Int(vm.heap.rawPtr(vm.tempRoot(at: arrIdx).asPtr!).load(as: ChCellHeader.self).extra) <= idx {
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: .undefined)
                        }
                        let curArr = vm.tempRoot(at: arrIdx)
                        let curVal = vm.tempRoot(at: valIdx)
                        if ch_set_elem_fast(state, curArr.raw, key.raw, curVal.raw) != 0 {
                            return CH_DISPATCH_OK
                        }
                        // Fallback if PackedDouble needs transition to PackedSV
                        if !curVal.isNumber {
                            // Push and pop forces transition
                            try vm.arrayPush(arrayVal: curArr, element: curVal)
                            let p = vm.tempRoot(at: arrIdx).asPtr!
                            let ac = vm.heap.rawPtr(p).assumingMemoryBound(to: ChArrayCell.self)
                            ac.pointee.header.extra &-= 1
                            let st = vm.heap.rawPtr(HeapPtr32(unchecked: ac.pointee.storage)).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                            st.pointee.len &-= 1
                            _ = ch_set_elem_fast(state, vm.tempRoot(at: arrIdx).raw, key.raw, vm.tempRoot(at: valIdx).raw)
                        }
                        return CH_DISPATCH_OK
                    } catch {
                        return CH_DISPATCH_OOM
                    }
                }
            }
            if obj.isObject || obj.isClosure {
                let keyStr = vm.toDisplayString(key)
                let atom = vm.internAtom(keyStr)
                do {
                    try vm.setProperty(obj, atomId: atom, value: val)
                    return CH_DISPATCH_OK
                } catch {
                    return CH_DISPATCH_OOM
                }
            }
            return CH_DISPATCH_OK
        }

        ops.getLength = { state, objRaw, outVal in
            let vm = recoverVM(state)
            let obj = JSValue(raw: objRaw)
            if obj.isString, let ptr = obj.asPtr, !ptr.isNull {
                let len = ch_string_utf16_len(vm.statePtr.pointee.cageBase, ptr.raw)
                outVal!.pointee = JSValue.number(Double(len)).raw
                return CH_DISPATCH_OK
            }
            let atom = vm.internAtom("length")
            outVal!.pointee = vm.getProperty(obj, atomId: atom).raw
            return CH_DISPATCH_OK
        }

        ops.arrayPush = { state, arrRaw, valRaw in
            let vm = recoverVM(state)
            do {
                try vm.arrayPush(arrayVal: JSValue(raw: arrRaw), element: JSValue(raw: valRaw))
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.newClosure = { state, fnId, outVal in
            let vm = recoverVM(state)
            do {
                let cl = try vm.allocClosure(fnId: fnId)
                outVal!.pointee = cl.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.newCell = { state, initRaw, outVal in
            let vm = recoverVM(state)
            do {
                let cell = try vm.allocUpvalCell(initial: JSValue(raw: initRaw))
                outVal!.pointee = cell.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.boxDouble = { state, num, outSv in
            let vm = recoverVM(state)
            vm.syncFromC()
            do {
                let sv = try vm.heap.packSmallValue(.number(num), roots: vm)
                vm.syncToC()
                outSv!.pointee = sv.raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.getGlobal = { state, localAtomId, ic, outVal in
            let vm = recoverVM(state)
            let atomId = vm.resolveCurrentModuleAtom(localAtomId)
            outVal!.pointee = vm.getProperty(.object(vm.globalObject), atomId: atomId, ic: ic).raw
            return CH_DISPATCH_OK
        }

        ops.setGlobal = { state, localAtomId, valRaw, ic in
            let vm = recoverVM(state)
            let atomId = vm.resolveCurrentModuleAtom(localAtomId)
            do {
                try vm.setProperty(.object(vm.globalObject), atomId: atomId, value: JSValue(raw: valRaw), ic: ic)
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.callNative = { state, calleeRaw, thisRaw, argsPtr, argc, outRet in
            let vm = recoverVM(state)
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
                vm.syncToC()
                outRet!.pointee = ret.raw
                return CH_DISPATCH_OK
            } catch VMError.jsException(let msg) {
                if vm.hasPendingJSException {
                    vm.hasPendingJSException = false
                } else if let errVal = try? vm.makeErrorFromExceptionMessage(msg) {
                    state!.pointee.exception = errVal.raw
                }
                vm.syncToC()
                return CH_DISPATCH_THROW
            } catch VMError.outOfMemory, HeapError.outOfMemory {
                return CH_DISPATCH_OOM
            } catch {
                if let s = try? vm.allocString(String(describing: error)) {
                    state!.pointee.exception = s.raw
                }
                vm.syncToC()
                return CH_DISPATCH_THROW
            }
        }

        ops.construct = { state, calleeRaw, argsPtr, argc, outRet in
            let vm = recoverVM(state)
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
                vm.syncToC()
                outRet!.pointee = ret.raw
                return CH_DISPATCH_OK
            } catch VMError.jsException(let msg) {
                if vm.hasPendingJSException {
                    vm.hasPendingJSException = false
                } else if let errVal = try? vm.makeErrorFromExceptionMessage(msg) {
                    state!.pointee.exception = errVal.raw
                }
                vm.syncToC()
                return CH_DISPATCH_THROW
            } catch VMError.outOfMemory, HeapError.outOfMemory {
                return CH_DISPATCH_OOM
            } catch {
                if let s = try? vm.allocString(String(describing: error)) {
                    state!.pointee.exception = s.raw
                }
                vm.syncToC()
                return CH_DISPATCH_THROW
            }
        }

        ops.typeOf = { state, valRaw, outVal in
            let vm = recoverVM(state)
            let v = JSValue(raw: valRaw)
            let name: String
            if v.isUndefined { name = "undefined" }
            else if v.isBool { name = "boolean" }
            else if v.isNumber { name = "number" }
            else if v.isString { name = "string" }
            else if v.isClosure { name = "function" }
            else if v.isObject, let p = v.asPtr, !p.isNull,
                    UInt32(vm.heap.rawPtr(p).load(as: ChCellHeader.self).kind) == CH_CELL_NATIVE_FN {
                name = "function"
            } else {
                name = "object"
            }
            do {
                outVal!.pointee = try vm.allocString(name).raw
                return CH_DISPATCH_OK
            } catch {
                return CH_DISPATCH_OOM
            }
        }

        ops.callNativeId = { state, fnId, thisRaw, argsPtr, argc, outRet in
            let vm = recoverVM(state)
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
            } catch VMError.jsException(let msg) {
                if vm.hasPendingJSException {
                    vm.hasPendingJSException = false
                } else if let errVal = try? vm.makeErrorFromExceptionMessage(msg) {
                    state!.pointee.exception = errVal.raw
                }
                vm.syncToC()
                return CH_DISPATCH_THROW
            } catch VMError.outOfMemory, HeapError.outOfMemory {
                return CH_DISPATCH_OOM
            } catch {
                if let s = try? vm.allocString(String(describing: error)) { state!.pointee.exception = s.raw }
                vm.syncToC()
                return CH_DISPATCH_THROW
            }
        }

        ops.instanceOf = { state, lhsRaw, rhsRaw in
            let vm = recoverVM(state)
            return vm.instanceOf(JSValue(raw: lhsRaw), JSValue(raw: rhsRaw)) ? 1 : 0
        }

        ops.setProto = { state, objRaw, protoRaw in
            let vm = recoverVM(state)
            vm.setProto(JSValue(raw: objRaw), JSValue(raw: protoRaw))
            return CH_DISPATCH_OK
        }

        ops.superInit = { state, instRaw, ctorRaw, outVal in
            let vm = recoverVM(state)
            outVal!.pointee = vm.superInit(instance: JSValue(raw: instRaw), targetCtor: JSValue(raw: ctorRaw)).raw
            return CH_DISPATCH_OK
        }

        ops.newArguments = { state, fp, restStart, outVal in
            let vm = recoverVM(state)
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
                if restStart == 0xFFFF {
                    let cap = UInt16(min(max(argc + 2, 4), 16))
                    let objPtr = try vm.allocObjectCell(inlineCap: cap)
                    let hdrPtr = vm.heap.rawPtr(objPtr).assumingMemoryBound(to: ChCellHeader.self)
                    hdrPtr.pointee.flags |= UInt8(CH_FLAG_ARGUMENTS)
                    let objIdx = vm.pushTempRoot(.object(objPtr))
                    for i in 0..<argc {
                        let atom = vm.internAtom(String(i))
                        try vm.setProperty(vm.tempRoot(at: objIdx), atomId: atom, value: vm.tempRoot(at: mark + i))
                    }
                    let lenAtom = vm.internAtom("length")
                    try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: lenAtom, value: .number(Double(argc)), attrs: .builtinMethod)
                    let calleeVal = JSValue.closure(HeapPtr32(unchecked: fp.pointee.closure))
                    let calleeAtom = vm.internAtom("callee")
                    try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: calleeAtom, value: calleeVal, attrs: .builtinMethod)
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
        }

        ops.dispatchInterpreted = { state, entryFp, outRet in
            chamois_dispatch_run(state, entryFp, outRet)
        }

        return ops
    }
}

private func withUnsafeBufferPointer<T, R>(to value: inout T, _ body: (UnsafeBufferPointer<T>) throws -> R) rethrows -> R {
    try withUnsafePointer(to: &value) { ptr in
        try body(UnsafeBufferPointer(start: ptr, count: 1))
    }
}
