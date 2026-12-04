import CChamoisABI
import ChamoisCore
import Foundation

extension JSVM {
    func installShadowRealmBuiltin() throws {
        let protoPtr = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        let protoVal = JSValue.object(protoPtr)
        let protoIdx = pushTempRoot(protoVal)
        defer { popTempRoots(to: protoIdx) }
        self.shadowRealmProto = protoPtr

        let srIdAtom = internAtom("\(JSVM.internalPrefix)sr_id")
        let ownerRealmId = activeRealmId

        func isPrimitive(_ vm: JSVM, _ v: JSValue) -> Bool {
            if v.isUndefined || v.isNull || v.isBool || v.isNumber || v.isString { return true }
            if v.isCell {
                return vm.isSymbolValue(v) || vm.isBigIntValue(v)
            }
            return false
        }

        func createWrappedFunction(
            _ vm: JSVM,
            callerRealmId: UInt32,
            targetRealmId: UInt32,
            targetFn: JSValue
        ) throws -> JSValue {
            let tPin = vm.pinRoot(targetFn)
            // CopyNameAndLength(wrapped, targetFn) per ShadowRealm spec
            var fnLen: Double = 0.0
            var fnName: String = ""
            do {
                try vm.withRealm(targetRealmId) {
                    let tf = vm.getRoot(tPin)
                    let hasLen: Bool
                    if vm.isProxyValue(tf) {
                        let d = try vm.proxyGetOwnPropertyDescriptor(proxy: tf, key: "length")
                        hasLen = (d != nil)
                    } else {
                        hasLen = vm.hasOwnProperty(tf, key: "length")
                    }
                    if hasLen {
                        let lv = try vm.getPropertyThrowing(tf, atomId: vm.internAtom("length"))
                        if let d = lv.asNumber {
                            if d.isInfinite {
                                fnLen = d > 0 ? Double.infinity : 0.0
                            } else if !d.isNaN {
                                fnLen = max(0.0, d.rounded(.towardZero))
                            }
                        }
                    }
                    let nv = try vm.getPropertyThrowing(tf, atomId: vm.internAtom("name"))
                    if nv.isString, let s = vm.readString(nv) {
                        fnName = s
                    }
                }
            } catch {
                vm.unpinRoot(tPin)
                vm.hasPendingJSException = false
                throw VMError.jsException("TypeError: Failed to wrap callable across ShadowRealm boundary")
            }

            let wrapped: JSValue = try vm.withRealm(callerRealmId) {
                let w = try vm.registerNativeFunction({ vm2, _, args in
                    let invokeCallerRealm = vm2.activeRealmId
                    var wrappedArgs: [JSValue] = []
                    wrappedArgs.reserveCapacity(args.count)
                    let mark = vm2.tempRoots.count
                    defer { vm2.popTempRoots(to: mark) }
                    var argIndices: [Int] = []
                    for a in args {
                        argIndices.append(vm2.pushTempRoot(a))
                    }
                    var targetArgIndices: [Int] = []
                    for aIdx in argIndices {
                        let a = vm2.tempRoot(at: aIdx)
                        let wArg = try getWrappedValue(vm2, callerRealmId: targetRealmId, targetRealmId: invokeCallerRealm, value: a, errorRealmId: callerRealmId)
                        targetArgIndices.append(vm2.pushTempRoot(wArg))
                    }
                    let resultVal: JSValue
                    do {
                        resultVal = try vm2.withRealm(targetRealmId) {
                            let callArgs = targetArgIndices.map { vm2.tempRoot(at: $0) }
                            return try vm2.call(vm2.getRoot(tPin), thisVal: .undefined, args: callArgs)
                        }
                    } catch {
                        vm2.hasPendingJSException = false
                        throw VMError.jsException("TypeError: WrappedFunction call threw across ShadowRealm boundary")
                    }
                    return try getWrappedValue(vm2, callerRealmId: callerRealmId, targetRealmId: targetRealmId, value: resultVal, errorRealmId: callerRealmId)
                }, name: fnName, length: fnLen.isFinite ? Int(min(fnLen, Double(Int.max))) : 0, isConstructor: false)
                if !fnLen.isFinite {
                    let wIdx = vm.pushTempRoot(w)
                    defer { vm.popTempRoots(to: wIdx) }
                    try vm.defineOwnProperty(vm.tempRoot(at: wIdx), atomId: vm.internAtom("length"), value: .number(fnLen), attrs: [.configurable])
                    return vm.tempRoot(at: wIdx)
                }
                return w
            }
            return wrapped
        }

        func getWrappedValue(
            _ vm: JSVM,
            callerRealmId: UInt32,
            targetRealmId: UInt32,
            value: JSValue,
            errorRealmId: UInt32
        ) throws -> JSValue {
            if isPrimitive(vm, value) {
                return value
            }
            if vm.isCallable(value) {
                return try createWrappedFunction(vm, callerRealmId: callerRealmId, targetRealmId: targetRealmId, targetFn: value)
            }
            return try vm.withRealm(errorRealmId) { () throws -> JSValue in
                throw VMError.jsException("TypeError: ShadowRealm boundary only allows primitives and callables")
            }
        }

        func requireShadowRealmId(_ vm: JSVM, _ thisVal: JSValue) throws -> UInt32 {
            guard thisVal.isObject else {
                throw VMError.jsException("TypeError: Receiver is not a ShadowRealm")
            }
            let idVal = vm.getProperty(thisVal, atomId: srIdAtom)
            guard let d = idVal.asNumber else {
                throw VMError.jsException("TypeError: Receiver is not a ShadowRealm")
            }
            return UInt32(d)
        }

        // ShadowRealm() constructor
        let ctor = try registerNativeFunction({ vm, _, _ in
            guard !vm.currentNewTarget.isUndefined else {
                throw VMError.jsException("TypeError: Constructor ShadowRealm requires 'new'")
            }
            let proto = (try vm.resolveNewTargetPrototype(defaultProtoKind: .shadowRealm)) ?? vm.shadowRealmProto
            let pIdx = vm.pushTempRoot(.object(proto))
            defer { vm.popTempRoots(to: pIdx) }
            let (childRealmId, _) = try vm.createRealm()
            try vm.withRealm(childRealmId) {
                if !vm.hasOwnProperty(.object(vm.globalObject), key: "eval") {
                    let realmEvalFn = try vm.registerNativeFunction({ vm2, _, args in
                        let a0 = args.isEmpty ? .undefined : args[0]
                        guard a0.isString, let s = vm2.readString(a0) else { return a0 }
                        guard let h = vm2.evalSourceHandler else {
                            throw VMError.jsException("EvalError: Dynamic eval is not configured")
                        }
                        return try h(vm2, s)
                    }, name: "eval", length: 1)
                    try vm.defineBuiltin(.object(vm.globalObject), name: "eval", value: realmEvalFn, attrs: .builtinMethod)
                }
            }
            let curProto = vm.tempRoot(at: pIdx).asPtr ?? vm.shadowRealmProto
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: curProto)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: srIdAtom, value: .number(Double(childRealmId)), attrs: [])
            return vm.tempRoot(at: objIdx)
        }, name: "ShadowRealm", length: 0, isConstructor: true, prototype: tempRoot(at: protoIdx).asPtr!)
        let ctorIdx = pushTempRoot(ctor)
        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)

        // ShadowRealm.prototype.evaluate(sourceText)
        let evalMethod = try registerNativeFunction({ vm, thisVal, args in
            let targetRealmId = try requireShadowRealmId(vm, thisVal)
            let srcArg = args.isEmpty ? .undefined : args[0]
            guard srcArg.isString, let src = vm.readString(srcArg) else {
                throw VMError.jsException("TypeError: ShadowRealm.prototype.evaluate requires a string")
            }
            guard let evalHandler = vm.evalSourceHandler else {
                throw VMError.jsException("TypeError: ShadowRealm evaluation is not configured on this VM")
            }
            let evalRes: JSValue
            do {
                evalRes = try vm.withRealm(targetRealmId) {
                    try evalHandler(vm, src)
                }
            } catch let err {
                if !vm.hasPendingJSException,
                   case VMError.jsException(let msg) = err,
                   msg.hasPrefix("SyntaxError:") {
                    throw VMError.jsException(msg)
                }
                vm.hasPendingJSException = false
                throw VMError.jsException("TypeError: Evaluation threw an error inside ShadowRealm")
            }
            return try getWrappedValue(vm, callerRealmId: ownerRealmId, targetRealmId: targetRealmId, value: evalRes, errorRealmId: ownerRealmId)
        }, name: "evaluate", length: 1)
        try defineBuiltin(tempRoot(at: protoIdx), name: "evaluate", value: evalMethod, attrs: .builtinMethod)

        // ShadowRealm.prototype.importValue(specifier, exportName)
        let promiseCtor = getProperty(.object(globalObject), atomId: internAtom("Promise"))
        let promiseCtorRoot = pinOldIntrinsicRoot(promiseCtor)
        let importValueMethod = try registerNativeFunction({ vm, thisVal, args in
            let targetRealmId = try requireShadowRealmId(vm, thisVal)
            let specArg = args.count > 0 ? args[0] : .undefined
            let expArg = args.count > 1 ? args[1] : .undefined
            let mark = vm.pushTempRoot(specArg)
            let eIdx = vm.pushTempRoot(expArg)
            defer { vm.popTempRoots(to: mark) }
            let specStr = try vm.toJSString(vm.tempRoot(at: mark))
            guard vm.tempRoot(at: eIdx).isString, let expName = vm.readString(vm.tempRoot(at: eIdx)) else {
                throw VMError.jsException("TypeError: ShadowRealm.prototype.importValue requires a string exportName")
            }
            let referrer = vm.currentCallReferrer()
            let execFn = try vm.registerNativeFunction({ vm2, _, pArgs in
                let resFn = pArgs.count > 0 ? pArgs[0] : .undefined
                let rejFn = pArgs.count > 1 ? pArgs[1] : .undefined
                let pMark = vm2.pushTempRoot(resFn)
                let pRejIdx = vm2.pushTempRoot(rejFn)
                defer { vm2.popTempRoots(to: pMark) }
                do {
                    guard let dynHandler = vm2.dynamicImportHandler else {
                        throw VMError.jsException("TypeError: Dynamic import is not configured on this VM")
                    }
                    let nsVal = try vm2.withRealm(targetRealmId) {
                        try dynHandler(vm2, referrer, specStr, .undefined, "eval")
                    }
                    let nsIdx = vm2.pushTempRoot(nsVal)
                    let exported: JSValue = try vm2.withRealm(targetRealmId) {
                        let ns = vm2.tempRoot(at: nsIdx)
                        guard try vm2.hasPropertyInThrowing(ns, key: expName) else {
                            throw VMError.jsException("TypeError: Export '\(expName)' not found")
                        }
                        return try vm2.getPropertyThrowing(ns, atomId: vm2.internAtom(expName))
                    }
                    let wrapped = try getWrappedValue(vm2, callerRealmId: ownerRealmId, targetRealmId: targetRealmId, value: exported, errorRealmId: ownerRealmId)
                    let wIdx = vm2.pushTempRoot(wrapped)
                    _ = try vm2.call(vm2.tempRoot(at: pMark), thisVal: .undefined, args: [vm2.tempRoot(at: wIdx)])
                } catch {
                    vm2.hasPendingJSException = false
                    let errObj = try vm2.makeErrorFromExceptionMessage("TypeError: ShadowRealm.prototype.importValue failed")
                    let errIdx = vm2.pushTempRoot(errObj)
                    _ = try vm2.call(vm2.tempRoot(at: pRejIdx), thisVal: .undefined, args: [vm2.tempRoot(at: errIdx)])
                }
                return .undefined
            }, name: "", length: 2)
            let exIdx = vm.pushTempRoot(execFn)
            let pArgs = [vm.tempRoot(at: exIdx)]
            return try pArgs.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.getOldIntrinsicRoot(promiseCtorRoot), args: buf)
            }
        }, name: "importValue", length: 2)
        try defineBuiltin(tempRoot(at: protoIdx), name: "importValue", value: importValueMethod, attrs: .builtinMethod)

        let tagStr = try allocString("ShadowRealm", oldGen: true)
        try defineBuiltin(tempRoot(at: protoIdx), name: "\(JSVM.symPrefix)toStringTag", value: tagStr, attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "ShadowRealm", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
    }
}
