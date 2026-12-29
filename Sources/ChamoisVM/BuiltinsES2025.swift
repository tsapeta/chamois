import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - ES2025 Built-ins & Runtime Helpers
// (`with` env, Explicit Resource Management, SuppressedError, DisposableStack, AsyncDisposableStack,
//  encodeURI/decodeURI/encodeURIComponent/decodeURIComponent, WeakRef, FinalizationRegistry, dynamic import)

/// Snapshot-safe binding kind for `JSVM.buildStaticModuleNamespace`.
/// All references stay inside the JS heap cage with zero per-module Swift closures.
public enum ModuleNamespaceBinding {
    /// Constant JS value (such as JSON `default` export or re-exported namespace object).
    case value(JSValue)
    /// Live ESM export: calls `container[key]()` or throws a TDZ `ReferenceError` if uninitialized.
    case liveGetter(container: JSValue, key: String)
    /// Live CommonJS binding: reads `moduleObject.exports` (or `moduleObject.exports[propertyName]` if set).
    case commonJSExport(moduleObject: JSValue, propertyName: String?)
    /// Indirect slot read: returns `container[key]` (used for circular `export * as ns` bindings).
    case slot(container: JSValue, key: String)
}

extension JSVM {
    static let nsNamesAtomName = "\(internalPrefix)nsN"
    static let nsLookupAtomName = "\(internalPrefix)nsL"
    static let nsDeferredAtomName = "\(internalPrefix)nsD"

    /// Registers the 8 shared builtin Proxy trap functions for snapshot-safe module namespaces once in main realm.
    func installModuleNamespaceTraps() throws {
        guard activeRealmId == 0 && modNsTrapsBaseIdx < 0 else { return }

        func keyFromArg(_ vm: JSVM, _ arg: JSValue) -> (name: String, isSym: Bool) {
            if let atom = vm.symbolAtomId(arg) {
                return (vm.atomName(atom), true)
            }
            return (vm.readString(arg) ?? "", false)
        }

        func isDeferredHandler(_ vm: JSVM, _ handler: JSValue) -> Bool {
            vm.getProperty(handler, atomId: vm.internAtom(JSVM.nsDeferredAtomName)).asBool == true
        }

        func lookupEntry(_ vm: JSVM, _ handler: JSValue, _ name: String) -> JSValue? {
            let lookup = vm.getProperty(handler, atomId: vm.internAtom(JSVM.nsLookupAtomName))
            guard lookup.isObject else { return nil }
            let entry = vm.getProperty(lookup, atomId: vm.internAtom(name))
            return entry.isObject ? entry : nil
        }

        func evalEntry(_ vm: JSVM, _ entry: JSValue, exportName: String) throws -> JSValue {
            let kVal = vm.getProperty(entry, atomId: vm.internAtom("k"))
            let tVal = vm.getProperty(entry, atomId: vm.internAtom("t"))
            let pVal = vm.getProperty(entry, atomId: vm.internAtom("p"))
            switch Int(kVal.asNumber ?? -1) {
            case 0:
                return tVal
            case 1:
                let keyName = vm.readString(pVal) ?? exportName
                let fn = vm.getProperty(tVal, atomId: vm.internAtom(keyName))
                guard vm.isCallable(fn) else {
                    throw VMError.jsException("ReferenceError: Cannot access '\(exportName)' before initialization")
                }
                return try vm.call(fn, thisVal: .undefined, args: [])
            case 2:
                return try vm.getPropertyThrowing(tVal, atomId: vm.internAtom("exports"))
            case 3:
                let propName = vm.readString(pVal) ?? exportName
                let exp = try vm.getPropertyThrowing(tVal, atomId: vm.internAtom("exports"))
                return try vm.getPropertyThrowing(exp, atomId: vm.internAtom(propName))
            case 4:
                let slotKey = vm.readString(pVal) ?? exportName
                return vm.getProperty(tVal, atomId: vm.internAtom(slotKey))
            default:
                return .undefined
            }
        }

        let getTrap = try registerNativeFunction({ vm, thisVal, args in
            let isDeferred = isDeferredHandler(vm, thisVal)
            let tagKeyName = "\(JSVM.symPrefix)toStringTag"
            let keyArg = args.count > 1 ? args[1] : .undefined
            let (kName, isSym) = keyFromArg(vm, keyArg)
            if isSym || (isDeferred && kName == "then") {
                if isSym && kName == tagKeyName {
                    return try vm.allocString(isDeferred ? "Deferred Module" : "Module")
                }
                return .undefined
            }
            guard let entry = lookupEntry(vm, thisVal, kName) else { return .undefined }
            return try evalEntry(vm, entry, exportName: kName)
        }, name: "get", length: 3)

        let hasTrap = try registerNativeFunction({ vm, thisVal, args in
            let isDeferred = isDeferredHandler(vm, thisVal)
            let tagKeyName = "\(JSVM.symPrefix)toStringTag"
            let keyArg = args.count > 1 ? args[1] : .undefined
            let (kName, isSym) = keyFromArg(vm, keyArg)
            if isSym || (isDeferred && kName == "then") {
                return .bool(isSym && kName == tagKeyName)
            }
            return .bool(lookupEntry(vm, thisVal, kName) != nil)
        }, name: "has", length: 2)

        let gopdTrap = try registerNativeFunction({ vm, thisVal, args in
            let isDeferred = isDeferredHandler(vm, thisVal)
            let tagKeyName = "\(JSVM.symPrefix)toStringTag"
            let keyArg = args.count > 1 ? args[1] : .undefined
            let (kName, isSym) = keyFromArg(vm, keyArg)
            if isSym || (isDeferred && kName == "then") {
                if isSym && kName == tagKeyName {
                    let dPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                    let dIdx = vm.pushTempRoot(.object(dPtr))
                    defer { vm.popTempRoots(to: dIdx) }
                    let vStr = try vm.allocString(isDeferred ? "Deferred Module" : "Module")
                    try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("value"), value: vStr, attrs: .defaultData)
                    try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("writable"), value: .bool(false), attrs: .defaultData)
                    try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("enumerable"), value: .bool(false), attrs: .defaultData)
                    try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("configurable"), value: .bool(false), attrs: .defaultData)
                    return vm.tempRoot(at: dIdx)
                }
                return .undefined
            }
            guard let entry = lookupEntry(vm, thisVal, kName) else { return .undefined }
            let val = try evalEntry(vm, entry, exportName: kName)
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: vIdx) }
            let dPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let dIdx = vm.pushTempRoot(.object(dPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("value"), value: vm.tempRoot(at: vIdx), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("writable"), value: .bool(true), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("enumerable"), value: .bool(true), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("configurable"), value: .bool(false), attrs: .defaultData)
            return vm.tempRoot(at: dIdx)
        }, name: "getOwnPropertyDescriptor", length: 2)

        let ownKeysTrap = try registerNativeFunction({ vm, thisVal, _ in
            let isDeferred = isDeferredHandler(vm, thisVal)
            let namesArr = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.nsNamesAtomName))
            let namesIdx = vm.pushTempRoot(namesArr)
            defer { vm.popTempRoots(to: namesIdx) }
            let count = vm.isArrayValue(namesArr) ? Int(vm.getProperty(namesArr, atomId: vm.internAtom("length")).asNumber ?? 0) : 0
            let arr = try vm.allocArray(capacity: count + 1, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let aIdx = vm.pushTempRoot(arr)
            for i in 0..<count {
                let nameVal = vm.getIndexedElement(vm.tempRoot(at: namesIdx), index: i)
                if isDeferred, vm.readString(nameVal) == "then" { continue }
                try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: nameVal)
            }
            let tagAtom = vm.internAtom("\(JSVM.symPrefix)toStringTag")
            let tagSym = try vm.atomToJSPropertyKey(tagAtom)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: tagSym)
            return vm.tempRoot(at: aIdx)
        }, name: "ownKeys", length: 1)

        let setTrap = try registerNativeFunction({ _, _, _ in
            return .bool(false)
        }, name: "set", length: 4)

        let defPropTrap = try registerNativeFunction({ vm, thisVal, args in
            let isDeferred = isDeferredHandler(vm, thisVal)
            let tagKeyName = "\(JSVM.symPrefix)toStringTag"
            let keyArg = args.count > 1 ? args[1] : .undefined
            let descArg = args.count > 2 ? args[2] : .undefined
            let (kName, isSym) = keyFromArg(vm, keyArg)
            if isSym || (isDeferred && kName == "then") {
                if isSym && kName == tagKeyName {
                    let dIdx = vm.pushTempRoot(descArg)
                    defer { vm.popTempRoots(to: dIdx) }
                    let descObj = vm.tempRoot(at: dIdx)
                    if try vm.hasPropertyInThrowing(descObj, key: "get") || vm.hasPropertyInThrowing(descObj, key: "set") {
                        return .bool(false)
                    }
                    if try vm.hasPropertyInThrowing(descObj, key: "configurable") {
                        if vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("configurable"))) { return .bool(false) }
                    }
                    if try vm.hasPropertyInThrowing(descObj, key: "enumerable") {
                        if vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("enumerable"))) { return .bool(false) }
                    }
                    if try vm.hasPropertyInThrowing(descObj, key: "writable") {
                        if vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("writable"))) { return .bool(false) }
                    }
                    if try vm.hasPropertyInThrowing(descObj, key: "value") {
                        let reqVal = try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("value"))
                        let expected = isDeferred ? "Deferred Module" : "Module"
                        return .bool(reqVal.isString && vm.readString(reqVal) == expected)
                    }
                    return .bool(true)
                }
                return .bool(false)
            }
            guard let entry = lookupEntry(vm, thisVal, kName) else { return .bool(false) }
            let dIdx = vm.pushTempRoot(descArg)
            defer { vm.popTempRoots(to: dIdx) }
            let curVal = try evalEntry(vm, entry, exportName: kName)
            let vIdx = vm.pushTempRoot(curVal)
            let descObj = vm.tempRoot(at: dIdx)
            if try vm.hasPropertyInThrowing(descObj, key: "get") || vm.hasPropertyInThrowing(descObj, key: "set") {
                return .bool(false)
            }
            if try vm.hasPropertyInThrowing(descObj, key: "configurable") {
                if vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("configurable"))) { return .bool(false) }
            }
            if try vm.hasPropertyInThrowing(descObj, key: "enumerable") {
                if !vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("enumerable"))) { return .bool(false) }
            }
            if try vm.hasPropertyInThrowing(descObj, key: "writable") {
                if !vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("writable"))) { return .bool(false) }
            }
            if try vm.hasPropertyInThrowing(descObj, key: "value") {
                let reqVal = try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("value"))
                return .bool(vm.sameValue(reqVal, vm.tempRoot(at: vIdx)))
            }
            return .bool(true)
        }, name: "defineProperty", length: 3)

        let delTrap = try registerNativeFunction({ vm, thisVal, args in
            let isDeferred = isDeferredHandler(vm, thisVal)
            let tagKeyName = "\(JSVM.symPrefix)toStringTag"
            let keyArg = args.count > 1 ? args[1] : .undefined
            let (kName, isSym) = keyFromArg(vm, keyArg)
            if isSym || (isDeferred && kName == "then") {
                return .bool(!(isSym && kName == tagKeyName))
            }
            return .bool(lookupEntry(vm, thisVal, kName) == nil)
        }, name: "deleteProperty", length: 2)

        let setProtoTrap = try registerNativeFunction({ _, _, args in
            let p = args.count > 1 ? args[1] : .undefined
            return .bool(p.isNull)
        }, name: "setPrototypeOf", length: 2)

        let base = pinOldIntrinsicRoot(getTrap)
        _ = pinOldIntrinsicRoot(hasTrap)
        _ = pinOldIntrinsicRoot(gopdTrap)
        _ = pinOldIntrinsicRoot(ownKeysTrap)
        _ = pinOldIntrinsicRoot(setTrap)
        _ = pinOldIntrinsicRoot(defPropTrap)
        _ = pinOldIntrinsicRoot(delTrap)
        _ = pinOldIntrinsicRoot(setProtoTrap)
        modNsTrapsBaseIdx = base
    }

    /// Build a snapshot-safe Module Namespace Exotic Object backed entirely by heap-allocated
    /// descriptor objects and the 8 shared builtin Proxy trap functions (zero per-module Swift closures).
    public func buildStaticModuleNamespace(
        exports: [(name: String, binding: ModuleNamespaceBinding)],
        isDeferred: Bool = false
    ) throws -> JSValue {
        return try withBoundary {
            guard modNsTrapsBaseIdx >= 0 else {
                throw VMError.runtimeError("Module namespace traps not initialized")
            }
            let sorted = exports.sorted { a, b in
                let au = Array(a.name.utf16)
                let bu = Array(b.name.utf16)
                let n = min(au.count, bu.count)
                for i in 0..<n {
                    if au[i] != bu[i] { return au[i] < bu[i] }
                }
                return au.count < bu.count
            }

            let baseMark = tempRoots.count
            defer { popTempRoots(to: baseMark) }
            var bindingTargetRoots: [Int] = []
            bindingTargetRoots.reserveCapacity(sorted.count)
            for item in sorted {
                switch item.binding {
                case .value(let v):
                    bindingTargetRoots.append(pushTempRoot(v))
                case .liveGetter(let container, _):
                    bindingTargetRoots.append(pushTempRoot(container))
                case .commonJSExport(let moduleObject, _):
                    bindingTargetRoots.append(pushTempRoot(moduleObject))
                case .slot(let container, _):
                    bindingTargetRoots.append(pushTempRoot(container))
                }
            }

            var dedupedIndices: [Int] = []
            var seen: Set<UTF8Key> = []
            for i in 0..<sorted.count {
                if seen.insert(UTF8Key(sorted[i].name)).inserted {
                    dedupedIndices.append(i)
                }
            }

            let targetPtr = try allocObjectCell(inlineCap: UInt16(min(64, max(4, dedupedIndices.count + 2))), proto: .null)
            let targetIdx = pushTempRoot(.object(targetPtr))
            let namesArr = try allocArray(capacity: dedupedIndices.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let namesArrIdx = pushTempRoot(namesArr)
            let lookupPtr = try allocObjectCell(inlineCap: UInt16(min(64, max(4, dedupedIndices.count))), proto: .null)
            let lookupIdx = pushTempRoot(.object(lookupPtr))

            let kAtom = internAtom("k")
            let tAtom = internAtom("t")
            let pAtom = internAtom("p")

            for i in dedupedIndices {
                let item = sorted[i]
                let name = item.name
                let nameStr = try allocString(name)
                let nameStrIdx = pushTempRoot(nameStr)
                try arrayPush(arrayVal: tempRoot(at: namesArrIdx), element: tempRoot(at: nameStrIdx))
                if !(isDeferred && name == "then") {
                    try defineOwnProperty(tempRoot(at: targetIdx), atomId: internAtom(name), value: .undefined, attrs: [.writable, .enumerable])
                }

                let entryPtr = try allocObjectCell(inlineCap: 4, proto: .null)
                let entryIdx = pushTempRoot(.object(entryPtr))
                let tVal = tempRoot(at: bindingTargetRoots[i])
                switch item.binding {
                case .value:
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: kAtom, value: .number(0), attrs: .defaultData)
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: tAtom, value: tVal, attrs: .defaultData)
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: pAtom, value: .undefined, attrs: .defaultData)
                case .liveGetter(_, let key):
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: kAtom, value: .number(1), attrs: .defaultData)
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: tAtom, value: tVal, attrs: .defaultData)
                    let keyStr = try allocString(key)
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: pAtom, value: keyStr, attrs: .defaultData)
                case .commonJSExport(_, let propName):
                    if let propName {
                        try defineOwnProperty(tempRoot(at: entryIdx), atomId: kAtom, value: .number(3), attrs: .defaultData)
                        try defineOwnProperty(tempRoot(at: entryIdx), atomId: tAtom, value: tVal, attrs: .defaultData)
                        let propStr = try allocString(propName)
                        try defineOwnProperty(tempRoot(at: entryIdx), atomId: pAtom, value: propStr, attrs: .defaultData)
                    } else {
                        try defineOwnProperty(tempRoot(at: entryIdx), atomId: kAtom, value: .number(2), attrs: .defaultData)
                        try defineOwnProperty(tempRoot(at: entryIdx), atomId: tAtom, value: tVal, attrs: .defaultData)
                        try defineOwnProperty(tempRoot(at: entryIdx), atomId: pAtom, value: .undefined, attrs: .defaultData)
                    }
                case .slot(_, let key):
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: kAtom, value: .number(4), attrs: .defaultData)
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: tAtom, value: tVal, attrs: .defaultData)
                    let keyStr = try allocString(key)
                    try defineOwnProperty(tempRoot(at: entryIdx), atomId: pAtom, value: keyStr, attrs: .defaultData)
                }
                try defineOwnProperty(tempRoot(at: lookupIdx), atomId: internAtom(name), value: tempRoot(at: entryIdx), attrs: .defaultData)
                popTempRoots(to: nameStrIdx)
            }

            let tagAtom = internAtom("\(JSVM.symPrefix)toStringTag")
            let modStr = try allocString(isDeferred ? "Deferred Module" : "Module", oldGen: true)
            try defineOwnProperty(tempRoot(at: targetIdx), atomId: tagAtom, value: modStr, attrs: [])
            if let p = tempRoot(at: targetIdx).asPtr {
                heap.rawPtr(p).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_NON_EXTENSIBLE)
            }

            let handlerPtr = try allocObjectCell(inlineCap: 16, proto: objectProto)
            let handlerIdx = pushTempRoot(.object(handlerPtr))
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom(JSVM.nsNamesAtomName), value: tempRoot(at: namesArrIdx), attrs: .defaultData)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom(JSVM.nsLookupAtomName), value: tempRoot(at: lookupIdx), attrs: .defaultData)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom(JSVM.nsDeferredAtomName), value: .bool(isDeferred), attrs: .defaultData)

            let trapNames = [
                "get",
                "has",
                "getOwnPropertyDescriptor",
                "ownKeys",
                "set",
                "defineProperty",
                "deleteProperty",
                "setPrototypeOf",
            ]
            for (offset, trapName) in trapNames.enumerated() {
                let fnVal = getOldIntrinsicRoot(modNsTrapsBaseIdx + offset)
                try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom(trapName), value: fnVal, attrs: .defaultData)
            }

            return try allocProxy(target: tempRoot(at: targetIdx), handler: tempRoot(at: handlerIdx))
        }
    }

    /// Clears objects kept alive by `WeakRef.prototype.deref()` for the current turn (called on explicit GC / turn end).
    public func clearKeptObjects() {
        withBoundary {
            keptAliveValues.removeAll(keepingCapacity: true)
        }
    }

    /// Runs any pending `FinalizationRegistry` cleanup jobs queued by GC.
    public func drainFinalizerJobs() throws {
        try withBoundary {
            while !pendingFinalizerJobs.isEmpty {
                let job = pendingFinalizerJobs.removeFirst()
                let mark = pushTempRoot(job.callback)
                let hIdx = pushTempRoot(job.heldValue)
                defer { popTempRoots(to: mark) }
                _ = try call(tempRoot(at: mark), thisVal: .undefined, args: [tempRoot(at: hIdx)])
            }
        }
    }

    /// Build a spec-compliant Module Namespace Exotic Object (`Object.create(null)`, `[Symbol.toStringTag] = "Module"` or `"Deferred Module"`,
    /// sorted export names, live data-descriptor bindings, immutable, non-extensible).
    public func buildModuleNamespace(
        exports: [(name: String, getter: JSValue)],
        isDeferred: Bool = false,
        ensureEvaluated: ((JSVM) throws -> Void)? = nil
    ) throws -> JSValue {
        return try withBoundary {
            let sorted = exports.sorted { a, b in
                let au = Array(a.name.utf16)
                let bu = Array(b.name.utf16)
                let n = min(au.count, bu.count)
                for i in 0..<n {
                    if au[i] != bu[i] { return au[i] < bu[i] }
                }
                return au.count < bu.count
            }
            var getterPins: [String: HostRoot] = [:]
            var exportNames: [String] = []
            var exportSet: Set<String> = []
            let baseMark = tempRoots.count
            var tempIndices: [Int] = []
            tempIndices.reserveCapacity(sorted.count)
            for item in sorted {
                tempIndices.append(pushTempRoot(item.getter))
            }
            defer { popTempRoots(to: baseMark) }

            for (i, item) in sorted.enumerated() {
                if exportSet.insert(item.name).inserted {
                    exportNames.append(item.name)
                    getterPins[item.name] = pinRoot(tempRoot(at: tempIndices[i]))
                }
            }

            // Target object: Object.create(null) with non-configurable writable data props for each export
            // and non-writable/non-enumerable/non-configurable Symbol.toStringTag, then marked non-extensible.
            let targetPtr = try allocObjectCell(inlineCap: UInt16(min(64, max(4, exportNames.count + 2))), proto: .null)
            let targetIdx = pushTempRoot(.object(targetPtr))
            for name in exportNames {
                if isDeferred && name == "then" { continue }
                try defineOwnProperty(tempRoot(at: targetIdx), atomId: internAtom(name), value: .undefined, attrs: [.writable, .enumerable])
            }
            let tagAtom = internAtom("\(JSVM.symPrefix)toStringTag")
            let tagKeyName = atomName(tagAtom)
            let modStr = try allocString(isDeferred ? "Deferred Module" : "Module", oldGen: true)
            try defineOwnProperty(tempRoot(at: targetIdx), atomId: tagAtom, value: modStr, attrs: [])
            if let p = tempRoot(at: targetIdx).asPtr {
                heap.rawPtr(p).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_NON_EXTENSIBLE)
            }

            func keyFromArg(_ vm: JSVM, _ arg: JSValue) -> (name: String, isSym: Bool) {
                if let atom = vm.symbolAtomId(arg) {
                    return (vm.atomName(atom), true)
                }
                return (vm.readString(arg) ?? "", false)
            }

            func isSymLike(_ isSym: Bool, _ name: String) -> Bool {
                isSym || (isDeferred && name == "then")
            }

            func evalExport(_ vm: JSVM, _ name: String) throws -> JSValue {
                if let ensure = ensureEvaluated {
                    try ensure(vm)
                }
                guard let pin = getterPins[name] else { return .undefined }
                return try vm.call(vm.getRoot(pin), thisVal: .undefined, args: [])
            }

            let handlerPtr = try allocObjectCell(inlineCap: 16, proto: objectProto)
            let handlerIdx = pushTempRoot(.object(handlerPtr))

            let getTrap = try registerNativeFunction({ vm, _, args in
                let keyArg = args.count > 1 ? args[1] : .undefined
                let (kName, isSym) = keyFromArg(vm, keyArg)
                if isSymLike(isSym, kName) {
                    if isSym && kName == tagKeyName {
                        return try vm.allocString(isDeferred ? "Deferred Module" : "Module")
                    }
                    return .undefined
                }
                if let ensure = ensureEvaluated { try ensure(vm) }
                guard exportSet.contains(kName) else { return .undefined }
                return try evalExport(vm, kName)
            }, name: "get", length: 3)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom("get"), value: getTrap, attrs: .defaultData)

            let hasTrap = try registerNativeFunction({ vm, _, args in
                let keyArg = args.count > 1 ? args[1] : .undefined
                let (kName, isSym) = keyFromArg(vm, keyArg)
                if isSymLike(isSym, kName) {
                    return .bool(isSym && kName == tagKeyName)
                }
                if let ensure = ensureEvaluated { try ensure(vm) }
                return .bool(exportSet.contains(kName))
            }, name: "has", length: 2)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom("has"), value: hasTrap, attrs: .defaultData)

            let gopdTrap = try registerNativeFunction({ vm, _, args in
                let keyArg = args.count > 1 ? args[1] : .undefined
                let (kName, isSym) = keyFromArg(vm, keyArg)
                if isSymLike(isSym, kName) {
                    if isSym && kName == tagKeyName {
                        let dPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                        let dIdx = vm.pushTempRoot(.object(dPtr))
                        defer { vm.popTempRoots(to: dIdx) }
                        let vStr = try vm.allocString(isDeferred ? "Deferred Module" : "Module")
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("value"), value: vStr, attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("writable"), value: .bool(false), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("enumerable"), value: .bool(false), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("configurable"), value: .bool(false), attrs: .defaultData)
                        return vm.tempRoot(at: dIdx)
                    }
                    return .undefined
                }
                if let ensure = ensureEvaluated { try ensure(vm) }
                guard exportSet.contains(kName) else { return .undefined }
                let val = try evalExport(vm, kName)
                let vIdx = vm.pushTempRoot(val)
                defer { vm.popTempRoots(to: vIdx) }
                let dPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                let dIdx = vm.pushTempRoot(.object(dPtr))
                try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("value"), value: vm.tempRoot(at: vIdx), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("writable"), value: .bool(true), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("enumerable"), value: .bool(true), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("configurable"), value: .bool(false), attrs: .defaultData)
                return vm.tempRoot(at: dIdx)
            }, name: "getOwnPropertyDescriptor", length: 2)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom("getOwnPropertyDescriptor"), value: gopdTrap, attrs: .defaultData)

            let ownKeysTrap = try registerNativeFunction({ vm, _, _ in
                if let ensure = ensureEvaluated { try ensure(vm) }
                let arr = try vm.allocArray(capacity: exportNames.count + 1, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let aIdx = vm.pushTempRoot(arr)
                defer { vm.popTempRoots(to: aIdx) }
                for name in exportNames {
                    if isDeferred && name == "then" { continue }
                    let s = try vm.allocString(name)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: s)
                }
                let tagSym = try vm.atomToJSPropertyKey(tagAtom)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: tagSym)
                return vm.tempRoot(at: aIdx)
            }, name: "ownKeys", length: 1)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom("ownKeys"), value: ownKeysTrap, attrs: .defaultData)

            let setTrap = try registerNativeFunction({ _, _, _ in
                return .bool(false)
            }, name: "set", length: 4)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom("set"), value: setTrap, attrs: .defaultData)

            let defPropTrap = try registerNativeFunction({ vm, _, args in
                let keyArg = args.count > 1 ? args[1] : .undefined
                let descArg = args.count > 2 ? args[2] : .undefined
                let (kName, isSym) = keyFromArg(vm, keyArg)
                if isSymLike(isSym, kName) {
                    if isSym && kName == tagKeyName {
                        // Allow no-op redefinition with identical attributes/value
                        let dIdx = vm.pushTempRoot(descArg)
                        defer { vm.popTempRoots(to: dIdx) }
                        let descObj = vm.tempRoot(at: dIdx)
                        if try vm.hasPropertyInThrowing(descObj, key: "get") || vm.hasPropertyInThrowing(descObj, key: "set") {
                            return .bool(false)
                        }
                        if try vm.hasPropertyInThrowing(descObj, key: "configurable") {
                            if vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("configurable"))) { return .bool(false) }
                        }
                        if try vm.hasPropertyInThrowing(descObj, key: "enumerable") {
                            if vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("enumerable"))) { return .bool(false) }
                        }
                        if try vm.hasPropertyInThrowing(descObj, key: "writable") {
                            if vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("writable"))) { return .bool(false) }
                        }
                        if try vm.hasPropertyInThrowing(descObj, key: "value") {
                            let reqVal = try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("value"))
                            let expected = isDeferred ? "Deferred Module" : "Module"
                            return .bool(reqVal.isString && vm.readString(reqVal) == expected)
                        }
                        return .bool(true)
                    }
                    return .bool(false)
                }
                // The module evaluation and the export getter can run a GC, so the descriptor is a root first.
                let dIdx = vm.pushTempRoot(descArg)
                defer { vm.popTempRoots(to: dIdx) }
                if let ensure = ensureEvaluated { try ensure(vm) }
                guard exportSet.contains(kName) else { return .bool(false) }
                let curVal = try evalExport(vm, kName)
                let vIdx = vm.pushTempRoot(curVal)
                let descObj = vm.tempRoot(at: dIdx)
                if try vm.hasPropertyInThrowing(descObj, key: "get") || vm.hasPropertyInThrowing(descObj, key: "set") {
                    return .bool(false)
                }
                if try vm.hasPropertyInThrowing(descObj, key: "configurable") {
                    if vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("configurable"))) { return .bool(false) }
                }
                if try vm.hasPropertyInThrowing(descObj, key: "enumerable") {
                    if !vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("enumerable"))) { return .bool(false) }
                }
                if try vm.hasPropertyInThrowing(descObj, key: "writable") {
                    if !vm.isTruthy(try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("writable"))) { return .bool(false) }
                }
                if try vm.hasPropertyInThrowing(descObj, key: "value") {
                    let reqVal = try vm.getPropertyThrowing(descObj, atomId: vm.internAtom("value"))
                    return .bool(vm.sameValue(reqVal, vm.tempRoot(at: vIdx)))
                }
                return .bool(true)
            }, name: "defineProperty", length: 3)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom("defineProperty"), value: defPropTrap, attrs: .defaultData)

            let delTrap = try registerNativeFunction({ vm, _, args in
                let keyArg = args.count > 1 ? args[1] : .undefined
                let (kName, isSym) = keyFromArg(vm, keyArg)
                if isSymLike(isSym, kName) {
                    return .bool(!(isSym && kName == tagKeyName))
                }
                if let ensure = ensureEvaluated { try ensure(vm) }
                return .bool(!exportSet.contains(kName))
            }, name: "deleteProperty", length: 2)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom("deleteProperty"), value: delTrap, attrs: .defaultData)

            let setProtoTrap = try registerNativeFunction({ _, _, args in
                let p = args.count > 1 ? args[1] : .undefined
                return .bool(p.isNull)
            }, name: "setPrototypeOf", length: 2)
            try defineOwnProperty(tempRoot(at: handlerIdx), atomId: internAtom("setPrototypeOf"), value: setProtoTrap, attrs: .defaultData)

            return try allocProxy(target: tempRoot(at: targetIdx), handler: tempRoot(at: handlerIdx))
        }
    }

    func installES2025AndRuntimeBuiltins() throws {
        try installModuleNamespaceTraps()
        try installWithRuntimeHelpers()
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [
                ("SuppressedError", .builtinMethod),
                ("__ch_add_disposable", .builtinMethod),
                ("__ch_dispose_sync", .builtinMethod),
                ("DisposableStack", .builtinMethod),
                ("AsyncDisposableStack", .builtinMethod),
            ],
            keyPrefix: "chamois.lazy.disposable"
        ) { vm, _ in
            try vm.installSuppressedErrorAndDisposableStacks()
        }
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [
                ("encodeURI", .builtinMethod),
                ("encodeURIComponent", .builtinMethod),
                ("decodeURI", .builtinMethod),
                ("decodeURIComponent", .builtinMethod),
            ],
            keyPrefix: "chamois.lazy.uri"
        ) { vm, _ in
            try vm.installURIFunctions()
        }
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [
                ("btoa", .builtinMethod),
                ("atob", .builtinMethod),
                ("escape", .builtinMethod),
                ("unescape", .builtinMethod),
            ],
            keyPrefix: "chamois.lazy.base64escape"
        ) { vm, _ in
            try vm.installBase64AndEscapeFunctions()
        }
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [
                ("WeakRef", .builtinMethod),
                ("FinalizationRegistry", .builtinMethod),
            ],
            keyPrefix: "chamois.lazy.weakref"
        ) { vm, _ in
            try vm.installWeakRefAndFinalizationRegistry()
        }
        try installDynamicImportHelpers()
        try installAbstractModuleSource()
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [("Atomics", .builtinMethod)],
            keyPrefix: "chamois.lazy.atomics"
        ) { vm, _ in
            try vm.installAtomicsBuiltin()
        }
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [("ShadowRealm", .builtinMethod)],
            keyPrefix: "chamois.lazy.shadowrealm"
        ) { vm, _ in
            try vm.installShadowRealmBuiltin()
        }
        try defineLazyGroup(
            on: .object(globalObject),
            keys: [
                ("__ch_dec_member", .builtinMethod),
                ("__ch_dec_init", .builtinMethod),
                ("__ch_dec_apply", .builtinMethod),
                ("__ch_dec_field", .builtinMethod),
                ("__ch_dec_inst_inits", .builtinMethod),
                ("__ch_dec_finish", .builtinMethod),
                ("__ch_dec_class", .builtinMethod),
            ],
            keyPrefix: "chamois.lazy.decorators"
        ) { vm, _ in
            try vm.installDecoratorHelpers()
        }
    }

    private func installAbstractModuleSource() throws {
        let protoPtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let protoVal = JSValue.object(protoPtr)
        let protoIdx = pushTempRoot(protoVal)
        defer { popTempRoots(to: protoIdx) }

        let ctor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: AbstractModuleSource cannot be constructed directly")
        }, name: "AbstractModuleSource", length: 0, isConstructor: true, prototype: tempRoot(at: protoIdx).asPtr!)
        let ctorIdx = pushTempRoot(ctor)
        self.abstractModuleSourceCtor = tempRoot(at: ctorIdx)

        try defineBuiltin(tempRoot(at: protoIdx), name: "constructor", value: tempRoot(at: ctorIdx), attrs: .builtinMethod)
        let tagGetter = try registerNativeFunction({ _, _, _ in
            return .undefined
        }, name: "get [Symbol.toStringTag]", length: 0)
        try defineJSAccessor(on: tempRoot(at: protoIdx), name: "\(JSVM.symPrefix)toStringTag", getter: tagGetter, setter: .undefined, mergeExisting: false, attrs: [.configurable])
    }

    // MARK: - 1. `with (obj)` Runtime Helpers

    private func installWithRuntimeHelpers() throws {
        let objAtom = internAtom("obj")
        let prevAtom = internAtom("prev")
        let depthAtom = internAtom("depth")
        let unscopablesAtom = internAtom("\(JSVM.symPrefix)unscopables")

        let constErrFn = try registerNativeFunction({ _, _, args in
            let n = args.first.flatMap { _ in "constant variable" } ?? "constant variable"
            throw VMError.jsException("TypeError: Assignment to \(n).")
        }, name: "__ch_const_err", length: 1)
        try defineBuiltin(.object(globalObject), name: "__ch_const_err", value: constErrFn, attrs: .builtinMethod)

        // TDZ sentinel in the code of async functions and generators from earlier compilers (.chbc files)
        let tdzSentinelPtr = try allocObjectCell(inlineCap: 1, proto: .null, oldGen: true)
        let tdzSentinelRoot = pinOldIntrinsicRoot(.object(tdzSentinelPtr))
        try defineBuiltin(.object(globalObject), name: "__ch_tdz_sentinel", value: .object(tdzSentinelPtr), attrs: .builtinMethod)
        let tdzGetFn = try registerNativeFunction({ vm, _, args in
            let val = args.count > 0 ? args[0] : .undefined
            if val == vm.getOldIntrinsicRoot(tdzSentinelRoot) {
                let n = args.count > 1 ? (vm.readString(args[1]) ?? "variable") : "variable"
                throw VMError.jsException("ReferenceError: Cannot access '\(n)' before initialization")
            }
            return val
        }, name: "__ch_tdz_get", length: 2)
        setNativeFastKind(tdzGetFn, CH_NATIVE_FAST_TDZ_GET)
        try defineBuiltin(.object(globalObject), name: "__ch_tdz_get", value: tdzGetFn, attrs: .builtinMethod)

        // ES 9.1.1.2.6 ObjectEnvironmentRecord.GetBindingValue(N, S)
        let withGetFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let obj = args[0]
            let nameStr = try vm.toJSString(args[1])
            let isStrict = vm.isTruthy(args[2])
            let oIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: oIdx) }
            let stillHas = try vm.hasPropertyInThrowing(vm.tempRoot(at: oIdx), key: nameStr)
            if !stillHas {
                if isStrict {
                    throw VMError.jsException("ReferenceError: \(nameStr) is not defined")
                }
                return .undefined
            }
            return try vm.getPropertyThrowing(vm.tempRoot(at: oIdx), atomId: vm.internAtom(nameStr))
        }, name: "__ch_with_get", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_with_get", value: withGetFn, attrs: .builtinMethod)

        // ES 9.1.1.2.5 ObjectEnvironmentRecord.SetMutableBinding(N, V, S)
        let withSetFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let obj = args[0]
            let nameStr = try vm.toJSString(args[1])
            let val = args[2]
            let isStrict = vm.isTruthy(args[3])
            let oIdx = vm.pushTempRoot(obj)
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: oIdx) }
            let stillHas = try vm.hasPropertyInThrowing(vm.tempRoot(at: oIdx), key: nameStr)
            if !stillHas && isStrict {
                throw VMError.jsException("ReferenceError: \(nameStr) is not defined")
            }
            try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom(nameStr), value: vm.tempRoot(at: vIdx), strict: isStrict)
            return .undefined
        }, name: "__ch_with_set", length: 4)
        try defineBuiltin(.object(globalObject), name: "__ch_with_set", value: withSetFn, attrs: .builtinMethod)

        // Plain-call forms of the direct eval helpers. installDynamicCodeBuiltins replaces them.
        let directEvalFallback = try registerNativeFunction({ vm, _, args in
            guard !args.isEmpty else { return .undefined }
            let fn = args[0]
            let thisArg = args.count > 1 ? args[1] : .undefined
            let callArgs = args.count > 3 ? Array(args[3...]) : []
            return try vm.call(fn, thisVal: thisArg, args: callArgs)
        }, name: "__ch_direct_eval", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_direct_eval", value: directEvalFallback, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "__ch_orig_eval", value: .undefined, attrs: .builtinMethod)

        let directEvalSpreadFallback = try registerNativeFunction({ vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let thisIdx = vm.pushTempRoot(args[1])
            let arrIdx = vm.pushTempRoot(args[3])
            defer { vm.popTempRoots(to: mark) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: arrIdx))
            var callArgs: [JSValue] = []
            callArgs.reserveCapacity(len)
            for i in 0..<len {
                callArgs.append(vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i))
            }
            return try vm.call(vm.tempRoot(at: mark), thisVal: vm.tempRoot(at: thisIdx), args: callArgs)
        }, name: "__ch_direct_eval_spread", length: 4)
        try defineBuiltin(.object(globalObject), name: "__ch_direct_eval_spread", value: directEvalSpreadFallback, attrs: .builtinMethod)

        let newNullObjFn = try registerNativeFunction({ vm, _, _ in
            let ptr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            return .object(ptr)
        }, name: "__ch_new_null_obj", length: 0)
        try defineBuiltin(.object(globalObject), name: "__ch_new_null_obj", value: newNullObjFn, attrs: .builtinMethod)

        let withDepthAtom = internAtom("withDepth")
        let evarPushFn = try registerNativeFunction({ vm, _, args in
            let prev = args.count > 0 ? args[0] : .undefined
            let obj = args.count > 1 ? args[1] : .undefined
            let depth = args.count > 2 ? args[2] : .number(1)
            let wDepth = args.count > 3 ? args[3] : .number(0)
            let mark = vm.pushTempRoot(prev)
            let objIdx = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let nodePtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let nodeIdx = vm.pushTempRoot(.object(nodePtr))
            try vm.defineOwnProperty(vm.tempRoot(at: nodeIdx), atomId: objAtom, value: vm.tempRoot(at: objIdx), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: nodeIdx), atomId: prevAtom, value: vm.tempRoot(at: mark), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: nodeIdx), atomId: depthAtom, value: depth, attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: nodeIdx), atomId: withDepthAtom, value: wDepth, attrs: .defaultData)
            return vm.tempRoot(at: nodeIdx)
        }, name: "__ch_evar_push", length: 4)
        try defineBuiltin(.object(globalObject), name: "__ch_evar_push", value: evarPushFn, attrs: .builtinMethod)

        let evarFindFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let curEnv = args[0]
            let minDepth = Int(args[1].asNumber ?? 0)
            guard let nameStr = vm.readString(args[2]) else { return .undefined }
            var cur = curEnv
            while cur.isObject {
                let d = Int(vm.getProperty(cur, atomId: depthAtom).asNumber ?? 0)
                if d <= minDepth { break }
                let evObj = vm.getProperty(cur, atomId: objAtom)
                if evObj.isObject && vm.hasOwnProperty(evObj, key: nameStr) {
                    return evObj
                }
                cur = vm.getProperty(cur, atomId: prevAtom)
            }
            return .undefined
        }, name: "__ch_evar_find", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_evar_find", value: evarFindFn, attrs: .builtinMethod)

        let cellsAtom = internAtom("__cells")
        let metaAtom = internAtom("__meta")
        let withFieldAtom = internAtom("__with")
        let evarEnvFieldAtom = internAtom("__evarEnv")
        let evarsFieldAtom = internAtom("__evars")
        let ownVarsFieldAtom = internAtom("__ownVars")
        let parentFieldAtom = internAtom("__parent")
        let thisFieldAtom = internAtom("__this")
        let thisCellFieldAtom = internAtom("__thisCell")
        let superCtorFieldAtom = internAtom("__superCtor")
        let ntFieldAtom = internAtom("__nt")
        let fieldInitFieldAtom = internAtom("__fieldInit")

        enum EvalBindOp {
            case get
            case set(valIdx: Int, isStrict: Bool)
            case typeOf
            case delete
            case assertExists
        }

        func execEvalBindOp(vm: JSVM, envIdx: Int, name: String, op: EvalBindOp) throws -> JSValue {
            let atom = vm.internAtom(name)
            var curEnvIdx = envIdx
            while vm.tempRoot(at: curEnvIdx).isObject {
                let envVal = vm.tempRoot(at: curEnvIdx)
                let cellsVal = vm.getProperty(envVal, atomId: cellsAtom)
                let metaVal = vm.getProperty(envVal, atomId: metaAtom)
                var hasCell = false
                var cellIdx = -1
                var metaBits = 0
                var cellWithDepth = 0
                var cellEvarDepth = 0
                if cellsVal.isObject && vm.hasOwnProperty(cellsVal, key: name) {
                    let c = vm.getProperty(cellsVal, atomId: atom)
                    if c.asPtr != nil {
                        hasCell = true
                        cellIdx = vm.pushTempRoot(c)
                        if metaVal.isObject {
                            metaBits = Int(vm.getProperty(metaVal, atomId: atom).asNumber ?? 0)
                        }
                        cellWithDepth = metaBits & 0xFF
                        cellEvarDepth = (metaBits >> 8) & 0xFF
                    }
                }

                var curWithIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: curEnvIdx), atomId: withFieldAtom))
                var curEvarIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: curEnvIdx), atomId: evarEnvFieldAtom))

                while true {
                    let wNode = vm.tempRoot(at: curWithIdx)
                    let eNode = vm.tempRoot(at: curEvarIdx)
                    let wDepth = wNode.isObject ? Int(vm.getProperty(wNode, atomId: depthAtom).asNumber ?? 0) : 0
                    let eDepth = eNode.isObject ? Int(vm.getProperty(eNode, atomId: depthAtom).asNumber ?? 0) : 0
                    let wActive = wNode.isObject && wDepth > cellWithDepth
                    let eActive = eNode.isObject && eDepth > cellEvarDepth
                    if !wActive && !eActive { break }

                    let eWithDepth = eActive ? Int(vm.getProperty(eNode, atomId: withDepthAtom).asNumber ?? 0) : 0
                    if wActive && (!eActive || wDepth > eWithDepth) {
                        let targetObj = vm.getProperty(wNode, atomId: objAtom)
                        let prevWith = vm.getProperty(wNode, atomId: prevAtom)
                        let targetIdx = vm.pushTempRoot(targetObj)
                        let prevWIdx = vm.pushTempRoot(prevWith)
                        let found = try vm.hasPropertyInThrowing(vm.tempRoot(at: targetIdx), key: name)
                        if found {
                            let unscopables = try vm.getPropertyThrowing(vm.tempRoot(at: targetIdx), atomId: unscopablesAtom)
                            var blocked = false
                            if unscopables.isObject || unscopables.isClosure {
                                let uIdx = vm.pushTempRoot(unscopables)
                                let flag = try vm.getPropertyThrowing(vm.tempRoot(at: uIdx), atomId: atom)
                                blocked = vm.isTruthy(flag)
                            }
                            if !blocked {
                                switch op {
                                case .get:
                                    return try vm.getPropertyThrowing(vm.tempRoot(at: targetIdx), atomId: atom)
                                case .set(let valIdx, let isStrict):
                                    try vm.setProperty(vm.tempRoot(at: targetIdx), atomId: atom, value: vm.tempRoot(at: valIdx), strict: isStrict)
                                    return .undefined
                                case .typeOf:
                                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: targetIdx), atomId: atom)
                                    return JSValue(raw: ch_typeof_fast(vm.statePtr, vm.statePtr.pointee.cageBase, v.raw))
                                case .delete:
                                    return .bool(try vm.deletePropertyThrowing(vm.tempRoot(at: targetIdx), atomId: atom))
                                case .assertExists:
                                    return .undefined
                                }
                            }
                        }
                        curWithIdx = prevWIdx
                    } else {
                        let evObj = vm.getProperty(eNode, atomId: objAtom)
                        let prevE = vm.getProperty(eNode, atomId: prevAtom)
                        let evObjIdx = vm.pushTempRoot(evObj)
                        let prevEIdx = vm.pushTempRoot(prevE)
                        if evObj.isObject && vm.hasOwnProperty(evObj, key: name) {
                            switch op {
                            case .get:
                                return try vm.getPropertyThrowing(vm.tempRoot(at: evObjIdx), atomId: atom)
                            case .set(let valIdx, _):
                                try vm.defineOwnProperty(vm.tempRoot(at: evObjIdx), atomId: atom, value: vm.tempRoot(at: valIdx), attrs: .defaultData)
                                return .undefined
                            case .typeOf:
                                let v = try vm.getPropertyThrowing(vm.tempRoot(at: evObjIdx), atomId: atom)
                                return JSValue(raw: ch_typeof_fast(vm.statePtr, vm.statePtr.pointee.cageBase, v.raw))
                            case .delete:
                                return .bool(try vm.deletePropertyThrowing(vm.tempRoot(at: evObjIdx), atomId: atom))
                            case .assertExists:
                                return .undefined
                            }
                        }
                        curEvarIdx = prevEIdx
                    }
                }

                if hasCell {
                    let curVal = vm.readUpvalCellValue(vm.tempRoot(at: cellIdx))
                    if curVal.isEmpty {
                        switch op {
                        case .delete:
                            return .bool(false)
                        default:
                            throw VMError.jsException("ReferenceError: Cannot access '\(name)' before initialization")
                        }
                    }
                    switch op {
                    case .get:
                        return curVal
                    case .set(let valIdx, let isStrict):
                        if (metaBits & 0x10000) != 0 {
                            if (metaBits & 0x20000) != 0 && !isStrict {
                                return .undefined
                            }
                            throw VMError.jsException("TypeError: Assignment to constant variable.")
                        }
                        try vm.writeUpvalCellValue(vm.tempRoot(at: cellIdx), value: vm.tempRoot(at: valIdx))
                        return .undefined
                    case .typeOf:
                        return JSValue(raw: ch_typeof_fast(vm.statePtr, vm.statePtr.pointee.cageBase, curVal.raw))
                    case .delete:
                        return .bool(false)
                    case .assertExists:
                        return .undefined
                    }
                }

                let parentEnv = vm.getProperty(vm.tempRoot(at: curEnvIdx), atomId: parentFieldAtom)
                if parentEnv.isObject {
                    curEnvIdx = vm.pushTempRoot(parentEnv)
                } else {
                    break
                }
            }

            // Global Environment fallback (globalLexEnv -> globalObject)
            if !vm.globalLexAtoms.isEmpty && vm.globalLexAtoms.contains(atom) {
                if vm.globalLexTDZ.contains(atom) {
                    if case .delete = op { return .bool(false) }
                    throw VMError.jsException("ReferenceError: Cannot access '\(name)' before initialization")
                }
                switch op {
                case .get:
                    return try vm.getPropertyThrowing(.object(vm.globalLexEnv), atomId: atom)
                case .set(let valIdx, _):
                    if vm.globalLexConsts.contains(atom) {
                        throw VMError.jsException("TypeError: Assignment to constant variable.")
                    }
                    try vm.defineOwnProperty(.object(vm.globalLexEnv), atomId: atom, value: vm.tempRoot(at: valIdx), attrs: .defaultData)
                    return .undefined
                case .typeOf:
                    let v = try vm.getPropertyThrowing(.object(vm.globalLexEnv), atomId: atom)
                    return JSValue(raw: ch_typeof_fast(vm.statePtr, vm.statePtr.pointee.cageBase, v.raw))
                case .delete:
                    return .bool(false)
                case .assertExists:
                    return .undefined
                }
            }
            let globalVal = JSValue.object(vm.globalObject)
            switch op {
            case .get:
                if !vm.hasPropertyAtom(globalVal, atomId: atom) {
                    throw VMError.jsException("ReferenceError: \(name) is not defined")
                }
                return try vm.getPropertyThrowing(globalVal, atomId: atom)
            case .set(let valIdx, let isStrict):
                if isStrict && !vm.hasPropertyAtom(globalVal, atomId: atom) {
                    throw VMError.jsException("ReferenceError: \(name) is not defined")
                }
                try vm.setProperty(globalVal, atomId: atom, value: vm.tempRoot(at: valIdx), strict: isStrict)
                return .undefined
            case .typeOf:
                if !vm.hasPropertyAtom(globalVal, atomId: atom) {
                    return JSValue(raw: vm.statePtr.pointee.typeofUndefined)
                }
                let v = try vm.getPropertyThrowing(globalVal, atomId: atom)
                return JSValue(raw: ch_typeof_fast(vm.statePtr, vm.statePtr.pointee.cageBase, v.raw))
            case .delete:
                let ok = try vm.deletePropertyThrowing(globalVal, atomId: atom)
                if ok { vm.globalVarAtoms.remove(atom) }
                return .bool(ok)
            case .assertExists:
                if !vm.hasPropertyAtom(globalVal, atomId: atom) {
                    throw VMError.jsException("ReferenceError: \(name) is not defined")
                }
                return .undefined
            }
        }

        let evalGetFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[1]) else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            return try execEvalBindOp(vm: vm, envIdx: mark, name: name, op: .get)
        }, name: "__ch_eval_get", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_get", value: evalGetFn, attrs: .builtinMethod)

        let evalSetFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 4, let name = vm.readString(args[1]) else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let valIdx = vm.pushTempRoot(args[2])
            let isStrict = vm.isTruthy(args[3])
            defer { vm.popTempRoots(to: mark) }
            return try execEvalBindOp(vm: vm, envIdx: mark, name: name, op: .set(valIdx: valIdx, isStrict: isStrict))
        }, name: "__ch_eval_set", length: 4)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_set", value: evalSetFn, attrs: .builtinMethod)

        let evalTypeofFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[1]) else {
                return JSValue(raw: vm.statePtr.pointee.typeofUndefined)
            }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            return try execEvalBindOp(vm: vm, envIdx: mark, name: name, op: .typeOf)
        }, name: "__ch_eval_typeof", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_typeof", value: evalTypeofFn, attrs: .builtinMethod)

        let evalDeleteFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[1]) else { return .bool(true) }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            return try execEvalBindOp(vm: vm, envIdx: mark, name: name, op: .delete)
        }, name: "__ch_eval_delete", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_delete", value: evalDeleteFn, attrs: .builtinMethod)

        let evalAssertFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[1]) else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            return try execEvalBindOp(vm: vm, envIdx: mark, name: name, op: .assertExists)
        }, name: "__ch_eval_assert", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_assert", value: evalAssertFn, attrs: .builtinMethod)

        let evalGlobalInitFn = try registerNativeFunction({ vm, _, args in
            func splitNames(_ idx: Int) -> [String] {
                guard idx < args.count, let s = vm.readString(args[idx]), !s.isEmpty else { return [] }
                return s.split(separator: ",").map(String.init)
            }
            let varNames = splitNames(0)
            let funcNames = splitNames(1)
            let funcSet = Set(funcNames)
            let globalVal = JSValue.object(vm.globalObject)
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
            for name in varNames where !funcSet.contains(name) {
                if !vm.hasOwnProperty(globalVal, key: name) && !vm.isObjectExtensible(globalVal) {
                    throw VMError.jsException("TypeError: Cannot declare global variable '\(name)' on non-extensible global object")
                }
            }
            for name in varNames where !funcSet.contains(name) {
                if !vm.hasOwnProperty(.object(vm.globalObject), key: name) {
                    try vm.defineOwnProperty(.object(vm.globalObject), atomId: vm.internAtom(name), value: .undefined, attrs: .defaultData)
                }
            }
            return .undefined
        }, name: "__ch_eval_global_init", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_global_init", value: evalGlobalInitFn, attrs: .builtinMethod)

        let evalLocalInitFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let envMark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: envMark) }
            let varStr = vm.readString(args[1]) ?? ""
            let funcStr = vm.readString(args[2]) ?? ""
            let varNames = varStr.isEmpty ? [] : varStr.split(separator: ",").map(String.init)
            let funcSet = Set(funcStr.isEmpty ? [] : funcStr.split(separator: ",").map(String.init))
            let envVal = vm.tempRoot(at: envMark)
            let ownStr = vm.readString(vm.getProperty(envVal, atomId: ownVarsFieldAtom)) ?? ""
            let ownVars = Set(ownStr.isEmpty ? [] : ownStr.split(separator: ",").map(String.init))
            let evars = vm.getProperty(envVal, atomId: evarsFieldAtom)
            guard evars.isObject else { return .undefined }
            let evIdx = vm.pushTempRoot(evars)
            for name in varNames where !funcSet.contains(name) {
                if !ownVars.contains(name) && !vm.hasOwnProperty(vm.tempRoot(at: evIdx), key: name) {
                    try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom(name), value: .undefined, attrs: .defaultData)
                }
            }
            return .undefined
        }, name: "__ch_eval_local_init", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_local_init", value: evalLocalInitFn, attrs: .builtinMethod)

        let evalDeclFuncFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 3, let name = vm.readString(args[1]) else { return .undefined }
            let envMark = vm.pushTempRoot(args[0])
            let fnIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: envMark) }
            let envVal = vm.tempRoot(at: envMark)
            let ownStr = vm.readString(vm.getProperty(envVal, atomId: ownVarsFieldAtom)) ?? ""
            let ownVars = Set(ownStr.isEmpty ? [] : ownStr.split(separator: ",").map(String.init))
            let atom = vm.internAtom(name)
            if ownVars.contains(name) {
                let cellsVal = vm.getProperty(envVal, atomId: cellsAtom)
                if cellsVal.isObject && vm.hasOwnProperty(cellsVal, key: name) {
                    let cellVal = vm.getProperty(cellsVal, atomId: atom)
                    try vm.writeUpvalCellValue(cellVal, value: vm.tempRoot(at: fnIdx))
                    return .undefined
                }
            }
            let evars = vm.getProperty(vm.tempRoot(at: envMark), atomId: evarsFieldAtom)
            if evars.isObject {
                let evIdx = vm.pushTempRoot(evars)
                try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: atom, value: vm.tempRoot(at: fnIdx), attrs: .defaultData)
            }
            return .undefined
        }, name: "__ch_eval_decl_func", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_decl_func", value: evalDeclFuncFn, attrs: .builtinMethod)

        let evalGetThisFn = try registerNativeFunction({ vm, _, args in
            guard let envVal = args.first, envVal.isObject else { return .undefined }
            let cellVal = vm.getProperty(envVal, atomId: thisCellFieldAtom)
            if cellVal.asPtr != nil {
                let v = vm.readUpvalCellValue(cellVal)
                if v.isEmpty {
                    throw VMError.jsException("ReferenceError: Must call super constructor in derived class before accessing 'this' or returning from derived constructor")
                }
                return v
            }
            return vm.getProperty(envVal, atomId: thisFieldAtom)
        }, name: "__ch_eval_get_this", length: 1)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_get_this", value: evalGetThisFn, attrs: .builtinMethod)

        let evalSuperCallFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2 else {
                throw VMError.jsException("ReferenceError: 'super()' is not allowed here")
            }
            let envMark = vm.pushTempRoot(args[0])
            let arrIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: envMark) }
            let envVal = vm.tempRoot(at: envMark)
            let superCtor = vm.getProperty(envVal, atomId: superCtorFieldAtom)
            let ntVal = vm.getProperty(envVal, atomId: ntFieldAtom)
            let scIdx = vm.pushTempRoot(superCtor)
            let ntIdx = vm.pushTempRoot(ntVal)
            let arr = vm.tempRoot(at: arrIdx)
            let len = vm.getArrayLikeLength(arr)
            var callArgs: [JSValue] = []
            callArgs.reserveCapacity(len)
            for i in 0..<len {
                callArgs.append(vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i))
            }
            let inst = try callArgs.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.tempRoot(at: scIdx), args: buf, newTarget: vm.tempRoot(at: ntIdx))
            }
            let instIdx = vm.pushTempRoot(inst)
            let thisCell = vm.getProperty(vm.tempRoot(at: envMark), atomId: thisCellFieldAtom)
            if thisCell.asPtr != nil {
                let cur = vm.readUpvalCellValue(thisCell)
                if !cur.isEmpty {
                    throw VMError.jsException("ReferenceError: Super constructor may only be called once")
                }
                try vm.writeUpvalCellValue(thisCell, value: vm.tempRoot(at: instIdx))
            }
            let fieldInit = vm.getProperty(vm.tempRoot(at: envMark), atomId: fieldInitFieldAtom)
            if vm.isCallable(fieldInit) {
                _ = try vm.call(fieldInit, thisVal: vm.tempRoot(at: instIdx), args: [])
            }
            return vm.tempRoot(at: instIdx)
        }, name: "__ch_eval_super_call", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_eval_super_call", value: evalSuperCallFn, attrs: .builtinMethod)

        let toObjFn = try registerNativeFunction({ vm, _, args in
            let v = args.first ?? .undefined
            return try vm.toObjectThrowing(v)
        }, name: "__ch_to_object", length: 1)
        try defineBuiltin(.object(globalObject), name: "__ch_to_object", value: toObjFn, attrs: .builtinMethod)

        let withPushFn = try registerNativeFunction({ vm, _, args in
            let prev = args.count > 0 ? args[0] : .undefined
            let rawObj = args.count > 1 ? args[1] : .undefined
            let depth = args.count > 2 ? args[2] : .number(1)
            let mark = vm.pushTempRoot(prev)
            let objIdx = vm.pushTempRoot(rawObj)
            defer { vm.popTempRoots(to: mark) }
            let boxed = try vm.toObjectThrowing(vm.tempRoot(at: objIdx))
            let boxedIdx = vm.pushTempRoot(boxed)
            let nodePtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let nodeIdx = vm.pushTempRoot(.object(nodePtr))
            try vm.defineOwnProperty(vm.tempRoot(at: nodeIdx), atomId: objAtom, value: vm.tempRoot(at: boxedIdx), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: nodeIdx), atomId: prevAtom, value: vm.tempRoot(at: mark), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: nodeIdx), atomId: depthAtom, value: depth, attrs: .defaultData)
            return vm.tempRoot(at: nodeIdx)
        }, name: "__ch_with_push", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_with_push", value: withPushFn, attrs: .builtinMethod)

        let withFindFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let curEnv = args[0]
            let minDepth = Int(args[1].asNumber ?? 0)
            let nameStr = try vm.toJSString(args[2])
            let mark = vm.pushTempRoot(curEnv)
            defer { vm.popTempRoots(to: mark) }

            var curIdx = mark
            while vm.tempRoot(at: curIdx).isObject {
                let node = vm.tempRoot(at: curIdx)
                let d = Int(vm.getProperty(node, atomId: depthAtom).asNumber ?? 0)
                if d <= minDepth { break }
                let targetObj = vm.getProperty(node, atomId: objAtom)
                let prevNode = vm.getProperty(node, atomId: prevAtom)
                let targetIdx = vm.pushTempRoot(targetObj)
                let prevIdx = vm.pushTempRoot(prevNode)

                let found = try vm.hasPropertyInThrowing(vm.tempRoot(at: targetIdx), key: nameStr)
                if found {
                    let unscopables = try vm.getPropertyThrowing(vm.tempRoot(at: targetIdx), atomId: unscopablesAtom)
                    var blocked = false
                    if unscopables.isObject || unscopables.isClosure {
                        let uIdx = vm.pushTempRoot(unscopables)
                        let flag = try vm.getPropertyThrowing(vm.tempRoot(at: uIdx), atomId: vm.internAtom(nameStr))
                        blocked = vm.isTruthy(flag)
                    }
                    if !blocked {
                        return vm.tempRoot(at: targetIdx)
                    }
                }
                curIdx = prevIdx
            }
            return .undefined
        }, name: "__ch_with_find", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_with_find", value: withFindFn, attrs: .builtinMethod)

        let callWithThisFn = try registerNativeFunction({ vm, _, args in
            let fn = args.count > 0 ? args[0] : .undefined
            let thisArg = args.count > 1 ? args[1] : .undefined
            let argsArr = args.count > 2 ? args[2] : .undefined
            guard vm.isCallable(fn) else {
                throw VMError.jsException("TypeError: \(vm.toDisplayString(fn)) is not a function")
            }
            let mark = vm.pushTempRoot(fn)
            let thisIdx = vm.pushTempRoot(thisArg)
            let arrIdx = vm.pushTempRoot(argsArr)
            defer { vm.popTempRoots(to: mark) }
            var callArgs: [JSValue] = []
            if vm.isArrayValue(vm.tempRoot(at: arrIdx)) {
                let len = vm.getArrayLikeLength(vm.tempRoot(at: arrIdx))
                callArgs.reserveCapacity(len)
                for i in 0..<len {
                    let elem = vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i)
                    callArgs.append(elem)
                }
            }
            return try vm.call(vm.tempRoot(at: mark), thisVal: vm.tempRoot(at: thisIdx), args: callArgs)
        }, name: "__ch_call_with_this", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_call_with_this", value: callWithThisFn, attrs: .builtinMethod)
        // The same steps as Reflect.apply for closure targets and array argument lists.
        setNativeFastKind(callWithThisFn, CH_NATIVE_FAST_REFLECT_APPLY)
    }

    // MARK: - 2. Explicit Resource Management (SuppressedError, DisposableStack, AsyncDisposableStack, using)

    private func installSuppressedErrorAndDisposableStacks() throws {
        let baseErrorCtor = errorCtors["Error"]!
        let symDisposeAtom = internAtom("\(JSVM.symPrefix)dispose")
        let symAsyncDisposeAtom = internAtom("\(JSVM.symPrefix)asyncDispose")
        let symToStringTagAtom = internAtom("\(JSVM.symPrefix)toStringTag")
        let errorAtom = internAtom("error")
        let suppressedAtom = internAtom("suppressed")

        // SuppressedError(error, suppressed, message)
        let supProto = try allocObjectCell(inlineCap: 6, proto: errorProto, oldGen: true)
        let supProtoVal = JSValue.object(supProto)
        let supCtor = try registerNativeFunction({ vm, _, args in
            let errArg = args.count > 0 ? args[0] : .undefined
            let supArg = args.count > 1 ? args[1] : .undefined
            let msgArg = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(errArg)
            let supIdx = vm.pushTempRoot(supArg)
            let msgIdx = vm.pushTempRoot(msgArg)
            defer { vm.popTempRoots(to: mark) }
            let protoPtr = vm.errorProtos["SuppressedError"] ?? vm.errorProto
            let errPtr = try vm.allocObjectCell(inlineCap: 6, proto: protoPtr)
            let errIdx = vm.pushTempRoot(.object(errPtr))
            var msgStr = ""
            if !vm.tempRoot(at: msgIdx).isUndefined {
                msgStr = try vm.toJSString(vm.tempRoot(at: msgIdx))
                let msgVal = try vm.allocString(msgStr)
                try vm.defineOwnProperty(vm.tempRoot(at: errIdx), atomId: vm.internAtom("message"), value: msgVal, attrs: .builtinMethod)
            }
            let stackHeader = msgStr.isEmpty ? "SuppressedError" : "SuppressedError: \(msgStr)"
            let stackToken = vm.captureLazyErrorStack(owner: vm.tempRoot(at: errIdx).asPtr!, header: stackHeader)
            try vm.defineOwnProperty(vm.tempRoot(at: errIdx), atomId: vm.internAtom(JSVM.errorDataAtomName), value: stackToken, attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: errIdx), atomId: errorAtom, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
            try vm.defineOwnProperty(vm.tempRoot(at: errIdx), atomId: suppressedAtom, value: vm.tempRoot(at: supIdx), attrs: .builtinMethod)
            return vm.tempRoot(at: errIdx)
        }, name: "SuppressedError", length: 3, isConstructor: true, prototype: supProto)
        if let sp = supCtor.asPtr {
            let fid = heap.rawPtr(sp).load(as: ChCellHeader.self).extra
            setNativeFnCustomProto(fid, baseErrorCtor)
        }
        try defineBuiltin(supProtoVal, name: "name", value: try allocString("SuppressedError", oldGen: true), attrs: .builtinMethod)
        try defineBuiltin(supProtoVal, name: "message", value: try allocString("", oldGen: true), attrs: .builtinMethod)
        try defineBuiltin(supProtoVal, name: "constructor", value: supCtor, attrs: .builtinMethod)
        errorCtors["SuppressedError"] = supCtor
        errorProtos["SuppressedError"] = supProto
        try defineBuiltin(.object(globalObject), name: "SuppressedError", value: supCtor, attrs: .builtinMethod)

        let supCtorRoot = pinOldIntrinsicRoot(supCtor)

        func constructArr(_ vm: JSVM, _ ctor: JSValue, _ args: [JSValue]) throws -> JSValue {
            try args.withUnsafeBufferPointer { buf in
                try vm.constructValue(ctor, args: buf)
            }
        }

        func makeSuppressedError(_ vm: JSVM, error newErr: JSValue, suppressed prevErr: JSValue) throws -> JSValue {
            let mark = vm.pushTempRoot(newErr)
            let pIdx = vm.pushTempRoot(prevErr)
            defer { vm.popTempRoots(to: mark) }
            let msg = try vm.allocString("An error was suppressed during disposal.")
            let mIdx = vm.pushTempRoot(msg)
            return try constructArr(
                vm,
                vm.getOldIntrinsicRoot(supCtorRoot),
                [vm.tempRoot(at: mark), vm.tempRoot(at: pIdx), vm.tempRoot(at: mIdx)]
            )
        }

        func extractThrownValue(_ vm: JSVM, _ err: Error) throws -> JSValue {
            if vm.hasPendingJSException {
                vm.hasPendingJSException = false
                return JSValue(raw: vm.statePtr.pointee.exception)
            }
            if case VMError.jsException(let msg) = err {
                return try vm.makeErrorFromExceptionMessage(msg)
            }
            return try vm.makeErrorFromExceptionMessage("Error: \(err)")
        }

        func pushDisposableEntry(_ vm: JSVM, stackIdx: Int, valIdx: Int, methodIdx: Int, mode: Double) throws {
            let entryArr = try vm.allocArray(capacity: 3, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let eIdx = vm.pushTempRoot(entryArr)
            defer { vm.popTempRoots(to: eIdx) }
            try vm.arrayPush(arrayVal: vm.tempRoot(at: eIdx), element: vm.tempRoot(at: valIdx))
            try vm.arrayPush(arrayVal: vm.tempRoot(at: eIdx), element: vm.tempRoot(at: methodIdx))
            try vm.arrayPush(arrayVal: vm.tempRoot(at: eIdx), element: .number(mode))
            try vm.arrayPush(arrayVal: vm.tempRoot(at: stackIdx), element: vm.tempRoot(at: eIdx))
        }

        // __ch_add_disposable(stack, val, isAsync) -> val
        let addDispFn = try registerNativeFunction({ vm, _, args in
            let stack = args.count > 0 ? args[0] : .undefined
            let val = args.count > 1 ? args[1] : .undefined
            let isAsync = args.count > 2 ? vm.isTruthy(args[2]) : false
            let mark = vm.pushTempRoot(stack)
            let valIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: mark) }

            let curVal = vm.tempRoot(at: valIdx)
            if curVal.isNull || curVal.isUndefined {
                if isAsync {
                    let uIdx = vm.pushTempRoot(.undefined)
                    try pushDisposableEntry(vm, stackIdx: mark, valIdx: uIdx, methodIdx: uIdx, mode: 2.0)
                }
                return vm.tempRoot(at: valIdx)
            }
            guard curVal.isObject || curVal.isClosure else {
                throw VMError.jsException("TypeError: Disposable resource must be an object")
            }

            if !isAsync {
                let method = try vm.getPropertyThrowing(vm.tempRoot(at: valIdx), atomId: symDisposeAtom)
                guard vm.isCallable(method) else {
                    throw VMError.jsException("TypeError: Object is not disposable")
                }
                let mIdx = vm.pushTempRoot(method)
                try pushDisposableEntry(vm, stackIdx: mark, valIdx: valIdx, methodIdx: mIdx, mode: 0.0)
            } else {
                let asyncMethod = try vm.getPropertyThrowing(vm.tempRoot(at: valIdx), atomId: symAsyncDisposeAtom)
                if !asyncMethod.isNull && !asyncMethod.isUndefined {
                    guard vm.isCallable(asyncMethod) else {
                        throw VMError.jsException("TypeError: Symbol.asyncDispose is not callable")
                    }
                    let mIdx = vm.pushTempRoot(asyncMethod)
                    try pushDisposableEntry(vm, stackIdx: mark, valIdx: valIdx, methodIdx: mIdx, mode: 1.0)
                } else {
                    let syncMethod = try vm.getPropertyThrowing(vm.tempRoot(at: valIdx), atomId: symDisposeAtom)
                    guard vm.isCallable(syncMethod) else {
                        throw VMError.jsException("TypeError: Object is not async disposable")
                    }
                    let mIdx = vm.pushTempRoot(syncMethod)
                    try pushDisposableEntry(vm, stackIdx: mark, valIdx: valIdx, methodIdx: mIdx, mode: 2.0)
                }
            }
            return vm.tempRoot(at: valIdx)
        }, name: "__ch_add_disposable", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_add_disposable", value: addDispFn, attrs: .builtinMethod)
        let addDispRoot = pinOldIntrinsicRoot(addDispFn)

        // __ch_dispose_sync(stack, hasErr, err)
        let disposeSyncFn = try registerNativeFunction({ vm, _, args in
            let stack = args.count > 0 ? args[0] : .undefined
            var hasErr = args.count > 1 ? vm.isTruthy(args[1]) : false
            let initErr = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(stack)
            let errIdx = vm.pushTempRoot(initErr)
            defer { vm.popTempRoots(to: mark) }

            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            for i in stride(from: len - 1, through: 0, by: -1) {
                let entry = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let eIdx = vm.pushTempRoot(entry)
                let val = vm.getIndexedElement(vm.tempRoot(at: eIdx), index: 0)
                let method = vm.getIndexedElement(vm.tempRoot(at: eIdx), index: 1)
                let vIdx = vm.pushTempRoot(val)
                let mIdx = vm.pushTempRoot(method)
                do {
                    _ = try vm.call(vm.tempRoot(at: mIdx), thisVal: vm.tempRoot(at: vIdx), args: [])
                } catch {
                    let newErr = try extractThrownValue(vm, error)
                    if hasErr {
                        let combined = try makeSuppressedError(vm, error: newErr, suppressed: vm.tempRoot(at: errIdx))
                        vm.tempRoots[errIdx] = combined
                    } else {
                        hasErr = true
                        vm.tempRoots[errIdx] = newErr
                    }
                }
                vm.popTempRoots(to: eIdx)
            }
            // Clear stack
            if vm.isArrayValue(vm.tempRoot(at: mark)) {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("length"), value: .number(0))
            }
            if hasErr {
                let finalErr = vm.tempRoot(at: errIdx)
                vm.statePtr.pointee.exception = finalErr.raw
                vm.hasPendingJSException = true
                let msg = (try? vm.toJSString(finalErr)) ?? "Error"
                throw VMError.jsException(msg)
            }
            return .undefined
        }, name: "__ch_dispose_sync", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_dispose_sync", value: disposeSyncFn, attrs: .builtinMethod)
        let disposeSyncRoot = pinOldIntrinsicRoot(disposeSyncFn)

        // DisposableStack & AsyncDisposableStack
        let dsStackAtom = internAtom("\u{E002}@@ds_stack")
        let dsStateAtom = internAtom("\u{E002}@@ds_state") // 0 = pending, 1 = disposed
        let dsKindAtom = internAtom("\u{E002}@@ds_kind")   // 0 = sync, 1 = async

        func requireDS(_ vm: JSVM, _ thisVal: JSValue, isAsync: Bool) throws {
            guard thisVal.isObject,
                  let k = vm.getProperty(thisVal, atomId: dsKindAtom).asNumber,
                  Int(k) == (isAsync ? 1 : 0) else {
                throw VMError.jsException("TypeError: Incompatible receiver for \(isAsync ? "AsyncDisposableStack" : "DisposableStack")")
            }
        }

        // DisposableStack
        let dsProto = try allocObjectCell(inlineCap: 12, proto: objectProto, oldGen: true)
        self.disposableStackProto = dsProto
        let dsProtoVal = JSValue.object(dsProto)
        let dsCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor DisposableStack requires 'new'")
        }, name: "DisposableStack", length: 0, isConstructor: true, constructor: { vm, _, _ in
            let obj = try vm.allocObjectCell(inlineCap: 4, proto: vm.disposableStackProto)
            let oIdx = vm.pushTempRoot(.object(obj))
            defer { vm.popTempRoots(to: oIdx) }
            let arr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: dsStackAtom, value: arr, attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: dsStateAtom, value: .number(0), attrs: [.writable])
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: dsKindAtom, value: .number(0), attrs: [])
            return vm.tempRoot(at: oIdx)
        }, prototype: dsProto)

        let dsDisposedGetterImpl: NativeFunction = { vm, thisVal, _ in
            try requireDS(vm, thisVal, isAsync: false)
            return .bool((vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0)
        }
        let dsDisposedGetterFn = try registerNativeFunction(dsDisposedGetterImpl, name: "get disposed", length: 0)
        try defineAccessorValue(on: dsProtoVal, name: "disposed", getter: dsDisposedGetterImpl, setter: nil, getterValue: dsDisposedGetterFn, attrs: [.configurable])

        let dsDisposeFn = try registerNativeFunction({ vm, thisVal, _ in
            try requireDS(vm, thisVal, isAsync: false)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 { return .undefined }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: dsStateAtom, value: .number(1), attrs: [.writable])
            let stack = vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom)
            _ = try vm.call(vm.getOldIntrinsicRoot(disposeSyncRoot), thisVal: .undefined, args: [stack, .bool(false), .undefined])
            return .undefined
        }, name: "dispose", length: 0)
        try defineBuiltin(dsProtoVal, name: "dispose", value: dsDisposeFn, attrs: .builtinMethod)
        try defineOwnProperty(dsProtoVal, atomId: symDisposeAtom, value: dsDisposeFn, attrs: .builtinMethod)

        try defineBuiltin(dsProtoVal, name: "use", value: try registerNativeFunction({ vm, thisVal, args in
            try requireDS(vm, thisVal, isAsync: false)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                throw VMError.jsException("ReferenceError: DisposableStack is already disposed")
            }
            let val = args.first ?? .undefined
            let mark = vm.pushTempRoot(thisVal)
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: mark) }
            let stack = vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom)
            return try vm.call(vm.getOldIntrinsicRoot(addDispRoot), thisVal: .undefined, args: [stack, vm.tempRoot(at: vIdx), .bool(false)])
        }, name: "use", length: 1), attrs: .builtinMethod)

        try defineBuiltin(dsProtoVal, name: "adopt", value: try registerNativeFunction({ vm, thisVal, args in
            try requireDS(vm, thisVal, isAsync: false)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                throw VMError.jsException("ReferenceError: DisposableStack is already disposed")
            }
            let val = args.count > 0 ? args[0] : .undefined
            let onDispose = args.count > 1 ? args[1] : .undefined
            guard vm.isCallable(onDispose) else {
                throw VMError.jsException("TypeError: onDispose must be callable")
            }
            let mark = vm.pushTempRoot(thisVal)
            let vIdx = vm.pushTempRoot(val)
            let cbIdx = vm.pushTempRoot(onDispose)
            defer { vm.popTempRoots(to: mark) }
            let capturedVal = vm.pinRoot(vm.tempRoot(at: vIdx))
            let capturedCb = vm.pinRoot(vm.tempRoot(at: cbIdx))
            let wrapper = try vm.registerNativeFunction({ vm, _, _ in
                _ = try vm.call(vm.getRoot(capturedCb), thisVal: .undefined, args: [vm.getRoot(capturedVal)])
                return .undefined
            }, name: "", length: 0)
            let wIdx = vm.pushTempRoot(wrapper)
            let sIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom))
            let uIdx = vm.pushTempRoot(.undefined)
            try pushDisposableEntry(vm, stackIdx: sIdx, valIdx: uIdx, methodIdx: wIdx, mode: 0.0)
            return vm.tempRoot(at: vIdx)
        }, name: "adopt", length: 2), attrs: .builtinMethod)

        try defineBuiltin(dsProtoVal, name: "defer", value: try registerNativeFunction({ vm, thisVal, args in
            try requireDS(vm, thisVal, isAsync: false)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                throw VMError.jsException("ReferenceError: DisposableStack is already disposed")
            }
            let onDispose = args.first ?? .undefined
            guard vm.isCallable(onDispose) else {
                throw VMError.jsException("TypeError: onDispose must be callable")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(onDispose)
            defer { vm.popTempRoots(to: mark) }
            let sIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom))
            let uIdx = vm.pushTempRoot(.undefined)
            try pushDisposableEntry(vm, stackIdx: sIdx, valIdx: uIdx, methodIdx: cbIdx, mode: 0.0)
            return .undefined
        }, name: "defer", length: 1), attrs: .builtinMethod)

        try defineBuiltin(dsProtoVal, name: "move", value: try registerNativeFunction({ vm, thisVal, _ in
            try requireDS(vm, thisVal, isAsync: false)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                throw VMError.jsException("ReferenceError: DisposableStack is already disposed")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let oldStack = vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom)
            let osIdx = vm.pushTempRoot(oldStack)
            let newObj = try vm.allocObjectCell(inlineCap: 4, proto: vm.disposableStackProto)
            let noIdx = vm.pushTempRoot(.object(newObj))
            let emptyArr = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let eaIdx = vm.pushTempRoot(emptyArr)
            try vm.defineOwnProperty(vm.tempRoot(at: noIdx), atomId: dsStackAtom, value: vm.tempRoot(at: osIdx), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: noIdx), atomId: dsStateAtom, value: .number(0), attrs: [.writable])
            try vm.defineOwnProperty(vm.tempRoot(at: noIdx), atomId: dsKindAtom, value: .number(0), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: dsStackAtom, value: vm.tempRoot(at: eaIdx), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: dsStateAtom, value: .number(1), attrs: [.writable])
            return vm.tempRoot(at: noIdx)
        }, name: "move", length: 0), attrs: .builtinMethod)

        try defineBuiltin(dsProtoVal, name: "constructor", value: dsCtor, attrs: .builtinMethod)
        try defineOwnProperty(dsProtoVal, atomId: symToStringTagAtom, value: try allocString("DisposableStack", oldGen: true), attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "DisposableStack", value: dsCtor, attrs: .builtinMethod)

        // AsyncDisposableStack
        let adsProto = try allocObjectCell(inlineCap: 12, proto: objectProto, oldGen: true)
        self.asyncDisposableStackProto = adsProto
        let adsProtoVal = JSValue.object(adsProto)
        let promiseCtor = getProperty(.object(globalObject), atomId: internAtom("Promise"))
        let promiseCtorRoot = pinOldIntrinsicRoot(promiseCtor)
        let promiseResolveFn = getProperty(promiseCtor, atomId: internAtom("resolve"))
        let promiseResolveRoot = pinOldIntrinsicRoot(promiseResolveFn)
        let promiseRejectFn = getProperty(promiseCtor, atomId: internAtom("reject"))
        let promiseRejectRoot = pinOldIntrinsicRoot(promiseRejectFn)

        let adsCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor AsyncDisposableStack requires 'new'")
        }, name: "AsyncDisposableStack", length: 0, isConstructor: true, constructor: { vm, _, _ in
            let obj = try vm.allocObjectCell(inlineCap: 4, proto: vm.asyncDisposableStackProto)
            let oIdx = vm.pushTempRoot(.object(obj))
            defer { vm.popTempRoots(to: oIdx) }
            let arr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: dsStackAtom, value: arr, attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: dsStateAtom, value: .number(0), attrs: [.writable])
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: dsKindAtom, value: .number(1), attrs: [])
            return vm.tempRoot(at: oIdx)
        }, prototype: adsProto)

        let adsDisposedGetterImpl: NativeFunction = { vm, thisVal, _ in
            try requireDS(vm, thisVal, isAsync: true)
            return .bool((vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0)
        }
        let adsDisposedGetterFn = try registerNativeFunction(adsDisposedGetterImpl, name: "get disposed", length: 0)
        try defineAccessorValue(on: adsProtoVal, name: "disposed", getter: adsDisposedGetterImpl, setter: nil, getterValue: adsDisposedGetterFn, attrs: [.configurable])

        let adsDisposeAsyncFn = try registerNativeFunction({ vm, thisVal, _ in
            do {
                try requireDS(vm, thisVal, isAsync: true)
            } catch {
                let errVal = try extractThrownValue(vm, error)
                return try vm.call(vm.getOldIntrinsicRoot(promiseRejectRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [errVal])
            }
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                return try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [.undefined])
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: dsStateAtom, value: .number(1), attrs: [.writable])
            let stack = vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom)
            let sIdx = vm.pushTempRoot(stack)
            // Chain async disposals sequentially in LIFO order via Promise.then
            let len = vm.getArrayLikeLength(vm.tempRoot(at: sIdx))
            var entries: [(val: HostRoot, method: HostRoot, mode: Int)] = []
            for i in stride(from: len - 1, through: 0, by: -1) {
                let entry = vm.getIndexedElement(vm.tempRoot(at: sIdx), index: i)
                let eIdx = vm.pushTempRoot(entry)
                let v = vm.getIndexedElement(vm.tempRoot(at: eIdx), index: 0)
                let m = vm.getIndexedElement(vm.tempRoot(at: eIdx), index: 1)
                let md = Int(vm.getIndexedElement(vm.tempRoot(at: eIdx), index: 2).asNumber ?? 0)
                entries.append((vm.pinRoot(v), vm.pinRoot(m), md))
                vm.popTempRoots(to: eIdx)
            }
            if let sp = vm.tempRoot(at: sIdx).asPtr, vm.isArrayValue(vm.tempRoot(at: sIdx)) {
                _ = sp
                try vm.setProperty(vm.tempRoot(at: sIdx), atomId: vm.internAtom("length"), value: .number(0))
            }
            if entries.isEmpty {
                return try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [.undefined])
            }

            final class AsyncDispRunner {
                var idx = 0
                var hasErr = false
                var errRoot: HostRoot? = nil
                let entries: [(val: HostRoot, method: HostRoot, mode: Int)]
                var resolveRoot: HostRoot? = nil
                var rejectRoot: HostRoot? = nil
                init(_ entries: [(val: HostRoot, method: HostRoot, mode: Int)]) { self.entries = entries }
            }
            let runner = AsyncDispRunner(entries)
            let execFn = try vm.registerNativeFunction({ vm, _, pArgs in
                let resFn = pArgs.count > 0 ? pArgs[0] : .undefined
                let rejFn = pArgs.count > 1 ? pArgs[1] : .undefined
                runner.resolveRoot = vm.pinRoot(resFn)
                runner.rejectRoot = vm.pinRoot(rejFn)

                func step(_ vm: JSVM) throws {
                    if runner.idx >= runner.entries.count {
                        for e in runner.entries {
                            vm.unpinRoot(e.val)
                            vm.unpinRoot(e.method)
                        }
                        let res = runner.resolveRoot.map { vm.getRoot($0) } ?? .undefined
                        let rej = runner.rejectRoot.map { vm.getRoot($0) } ?? .undefined
                        if let rr = runner.resolveRoot { vm.unpinRoot(rr); runner.resolveRoot = nil }
                        if let rj = runner.rejectRoot { vm.unpinRoot(rj); runner.rejectRoot = nil }
                        if runner.hasErr, let er = runner.errRoot {
                            let ev = vm.getRoot(er)
                            vm.unpinRoot(er); runner.errRoot = nil
                            _ = try vm.call(rej, thisVal: .undefined, args: [ev])
                        } else {
                            _ = try vm.call(res, thisVal: .undefined, args: [.undefined])
                        }
                        return
                    }
                    let e = runner.entries[runner.idx]
                    runner.idx += 1
                    func recordError(_ vm: JSVM, _ newErr: JSValue) throws {
                        if runner.hasErr, let prevRoot = runner.errRoot {
                            let prev = vm.getRoot(prevRoot)
                            let combined = try makeSuppressedError(vm, error: newErr, suppressed: prev)
                            vm.unpinRoot(prevRoot)
                            runner.errRoot = vm.pinRoot(combined)
                        } else {
                            runner.hasErr = true
                            runner.errRoot = vm.pinRoot(newErr)
                        }
                    }
                    var awaitedVal: JSValue = .undefined
                    do {
                        let m = vm.getRoot(e.method)
                        let v = vm.getRoot(e.val)
                        if !m.isUndefined {
                            let r = try vm.call(m, thisVal: v, args: [])
                            if e.mode == 1 { awaitedVal = r }
                        }
                    } catch {
                        let ev = try extractThrownValue(vm, error)
                        try recordError(vm, ev)
                        try step(vm)
                        return
                    }
                    let avIdx = vm.pushTempRoot(awaitedVal)
                    defer { vm.popTempRoots(to: avIdx) }
                    let p = try vm.call(vm.getOldIntrinsicRoot(promiseResolveRoot), thisVal: vm.getOldIntrinsicRoot(promiseCtorRoot), args: [vm.tempRoot(at: avIdx)])
                    let pIdx = vm.pushTempRoot(p)
                    let onOk = try vm.registerNativeFunction({ vm, _, _ in
                        try step(vm)
                        return .undefined
                    }, name: "", length: 1)
                    let okIdx = vm.pushTempRoot(onOk)
                    let onErr = try vm.registerNativeFunction({ vm, _, rArgs in
                        let reason = rArgs.first ?? .undefined
                        try recordError(vm, reason)
                        try step(vm)
                        return .undefined
                    }, name: "", length: 1)
                    let erIdx = vm.pushTempRoot(onErr)
                    let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("then"))
                    _ = try vm.call(thenFn, thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: okIdx), vm.tempRoot(at: erIdx)])
                }

                try step(vm)
                return .undefined
            }, name: "", length: 2)
            let exIdx = vm.pushTempRoot(execFn)
            return try constructArr(vm, vm.getOldIntrinsicRoot(promiseCtorRoot), [vm.tempRoot(at: exIdx)])
        }, name: "disposeAsync", length: 0)
        try defineBuiltin(adsProtoVal, name: "disposeAsync", value: adsDisposeAsyncFn, attrs: .builtinMethod)
        try defineOwnProperty(adsProtoVal, atomId: symAsyncDisposeAtom, value: adsDisposeAsyncFn, attrs: .builtinMethod)

        try defineBuiltin(adsProtoVal, name: "use", value: try registerNativeFunction({ vm, thisVal, args in
            try requireDS(vm, thisVal, isAsync: true)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                throw VMError.jsException("ReferenceError: AsyncDisposableStack is already disposed")
            }
            let val = args.first ?? .undefined
            let mark = vm.pushTempRoot(thisVal)
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: mark) }
            let stack = vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom)
            return try vm.call(vm.getOldIntrinsicRoot(addDispRoot), thisVal: .undefined, args: [stack, vm.tempRoot(at: vIdx), .bool(true)])
        }, name: "use", length: 1), attrs: .builtinMethod)

        try defineBuiltin(adsProtoVal, name: "adopt", value: try registerNativeFunction({ vm, thisVal, args in
            try requireDS(vm, thisVal, isAsync: true)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                throw VMError.jsException("ReferenceError: AsyncDisposableStack is already disposed")
            }
            let val = args.count > 0 ? args[0] : .undefined
            let onDispose = args.count > 1 ? args[1] : .undefined
            guard vm.isCallable(onDispose) else {
                throw VMError.jsException("TypeError: onDisposeAsync must be callable")
            }
            let mark = vm.pushTempRoot(thisVal)
            let vIdx = vm.pushTempRoot(val)
            let cbIdx = vm.pushTempRoot(onDispose)
            defer { vm.popTempRoots(to: mark) }
            let capturedVal = vm.pinRoot(vm.tempRoot(at: vIdx))
            let capturedCb = vm.pinRoot(vm.tempRoot(at: cbIdx))
            let wrapper = try vm.registerNativeFunction({ vm, _, _ in
                return try vm.call(vm.getRoot(capturedCb), thisVal: .undefined, args: [vm.getRoot(capturedVal)])
            }, name: "", length: 0)
            let wIdx = vm.pushTempRoot(wrapper)
            let sIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom))
            let uIdx = vm.pushTempRoot(.undefined)
            try pushDisposableEntry(vm, stackIdx: sIdx, valIdx: uIdx, methodIdx: wIdx, mode: 1.0)
            return vm.tempRoot(at: vIdx)
        }, name: "adopt", length: 2), attrs: .builtinMethod)

        try defineBuiltin(adsProtoVal, name: "defer", value: try registerNativeFunction({ vm, thisVal, args in
            try requireDS(vm, thisVal, isAsync: true)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                throw VMError.jsException("ReferenceError: AsyncDisposableStack is already disposed")
            }
            let onDispose = args.first ?? .undefined
            guard vm.isCallable(onDispose) else {
                throw VMError.jsException("TypeError: onDisposeAsync must be callable")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(onDispose)
            defer { vm.popTempRoots(to: mark) }
            let sIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom))
            let uIdx = vm.pushTempRoot(.undefined)
            try pushDisposableEntry(vm, stackIdx: sIdx, valIdx: uIdx, methodIdx: cbIdx, mode: 1.0)
            return .undefined
        }, name: "defer", length: 1), attrs: .builtinMethod)

        try defineBuiltin(adsProtoVal, name: "move", value: try registerNativeFunction({ vm, thisVal, _ in
            try requireDS(vm, thisVal, isAsync: true)
            if (vm.getProperty(thisVal, atomId: dsStateAtom).asNumber ?? 0) != 0 {
                throw VMError.jsException("ReferenceError: AsyncDisposableStack is already disposed")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let oldStack = vm.getProperty(vm.tempRoot(at: mark), atomId: dsStackAtom)
            let osIdx = vm.pushTempRoot(oldStack)
            let newObj = try vm.allocObjectCell(inlineCap: 4, proto: vm.asyncDisposableStackProto)
            let noIdx = vm.pushTempRoot(.object(newObj))
            let emptyArr = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let eaIdx = vm.pushTempRoot(emptyArr)
            try vm.defineOwnProperty(vm.tempRoot(at: noIdx), atomId: dsStackAtom, value: vm.tempRoot(at: osIdx), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: noIdx), atomId: dsStateAtom, value: .number(0), attrs: [.writable])
            try vm.defineOwnProperty(vm.tempRoot(at: noIdx), atomId: dsKindAtom, value: .number(1), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: dsStackAtom, value: vm.tempRoot(at: eaIdx), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: dsStateAtom, value: .number(1), attrs: [.writable])
            return vm.tempRoot(at: noIdx)
        }, name: "move", length: 0), attrs: .builtinMethod)

        try defineBuiltin(adsProtoVal, name: "constructor", value: adsCtor, attrs: .builtinMethod)
        try defineOwnProperty(adsProtoVal, atomId: symToStringTagAtom, value: try allocString("AsyncDisposableStack", oldGen: true), attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "AsyncDisposableStack", value: adsCtor, attrs: .builtinMethod)
    }

    // MARK: - 3. URI Encoding & Decoding (ECMA-262 19.2.6)

    private func installURIFunctions() throws {
        func isURIUnescaped(_ c: UInt16, keepReserved: Bool) -> Bool {
            if (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) {
                return true
            }
            switch c {
            case 0x2D, 0x5F, 0x2E, 0x21, 0x7E, 0x2A, 0x27, 0x28, 0x29: // - _ . ! ~ * ' ( )
                return true
            case 0x3B, 0x2F, 0x3F, 0x3A, 0x40, 0x26, 0x3D, 0x2B, 0x24, 0x2C, 0x23: // ; / ? : @ & = + $ , #
                return keepReserved
            default:
                return false
            }
        }

        let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

        func encodeURIStr(_ units: [UInt16], keepReserved: Bool) throws -> String {
            var out: [UInt8] = []
            out.reserveCapacity(units.count)
            var k = 0
            let len = units.count
            while k < len {
                let c = units[k]
                if isURIUnescaped(c, keepReserved: keepReserved) {
                    out.append(UInt8(c))
                    k += 1
                    continue
                }
                if c >= 0xDC00 && c <= 0xDFFF {
                    throw VMError.jsException("URIError: URI malformed")
                }
                var cp: UInt32 = UInt32(c)
                if c >= 0xD800 && c <= 0xDBFF {
                    k += 1
                    if k >= len { throw VMError.jsException("URIError: URI malformed") }
                    let lo = units[k]
                    if lo < 0xDC00 || lo > 0xDFFF {
                        throw VMError.jsException("URIError: URI malformed")
                    }
                    cp = 0x10000 + ((UInt32(c) - 0xD800) << 10) + (UInt32(lo) - 0xDC00)
                }
                // Encode cp to UTF-8 bytes and percent-escape each byte
                var utf8Bytes: [UInt8] = []
                if cp < 0x80 {
                    utf8Bytes.append(UInt8(cp))
                } else if cp < 0x800 {
                    utf8Bytes.append(UInt8(0xC0 | (cp >> 6)))
                    utf8Bytes.append(UInt8(0x80 | (cp & 0x3F)))
                } else if cp < 0x10000 {
                    utf8Bytes.append(UInt8(0xE0 | (cp >> 12)))
                    utf8Bytes.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
                    utf8Bytes.append(UInt8(0x80 | (cp & 0x3F)))
                } else {
                    utf8Bytes.append(UInt8(0xF0 | (cp >> 18)))
                    utf8Bytes.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
                    utf8Bytes.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
                    utf8Bytes.append(UInt8(0x80 | (cp & 0x3F)))
                }
                for b in utf8Bytes {
                    out.append(0x25) // '%'
                    out.append(hexDigits[Int(b >> 4)])
                    out.append(hexDigits[Int(b & 0xF)])
                }
                k += 1
            }
            return String(decoding: out, as: UTF8.self)
        }

        func hexVal(_ u: UInt16) -> UInt8? {
            if u >= 0x30 && u <= 0x39 { return UInt8(u - 0x30) }
            if u >= 0x41 && u <= 0x46 { return UInt8(u - 0x41 + 10) }
            if u >= 0x61 && u <= 0x66 { return UInt8(u - 0x61 + 10) }
            return nil
        }

        func isURIReservedOrHash(_ c: UInt8) -> Bool {
            switch c {
            case 0x3B, 0x2F, 0x3F, 0x3A, 0x40, 0x26, 0x3D, 0x2B, 0x24, 0x2C, 0x23:
                return true
            default:
                return false
            }
        }

        func decodeURIStr(_ units: [UInt16], preserveReserved: Bool) throws -> [UInt16] {
            var out: [UInt16] = []
            out.reserveCapacity(units.count)
            var k = 0
            let len = units.count
            while k < len {
                let c = units[k]
                if c != 0x25 { // '%'
                    out.append(c)
                    k += 1
                    continue
                }
                let start = k
                if k + 2 >= len { throw VMError.jsException("URIError: URI malformed") }
                guard let h1 = hexVal(units[k + 1]), let h2 = hexVal(units[k + 2]) else {
                    throw VMError.jsException("URIError: URI malformed")
                }
                let b0 = (h1 << 4) | h2
                k += 3
                if (b0 & 0x80) == 0 {
                    if preserveReserved && isURIReservedOrHash(b0) {
                        for j in start..<k { out.append(units[j]) }
                    } else {
                        out.append(UInt16(b0))
                    }
                    continue
                }
                let n: Int
                var cp: UInt32
                if (b0 & 0xE0) == 0xC0 {
                    n = 2; cp = UInt32(b0 & 0x1F)
                } else if (b0 & 0xF0) == 0xE0 {
                    n = 3; cp = UInt32(b0 & 0x0F)
                } else if (b0 & 0xF8) == 0xF0 {
                    n = 4; cp = UInt32(b0 & 0x07)
                } else {
                    throw VMError.jsException("URIError: URI malformed")
                }
                if k + 3 * (n - 1) > len { throw VMError.jsException("URIError: URI malformed") }
                for _ in 1..<n {
                    if units[k] != 0x25 { throw VMError.jsException("URIError: URI malformed") }
                    guard let ch1 = hexVal(units[k + 1]), let ch2 = hexVal(units[k + 2]) else {
                        throw VMError.jsException("URIError: URI malformed")
                    }
                    let bx = (ch1 << 4) | ch2
                    if (bx & 0xC0) != 0x80 { throw VMError.jsException("URIError: URI malformed") }
                    cp = (cp << 6) | UInt32(bx & 0x3F)
                    k += 3
                }
                // Reject overlong encodings, UTF-16 surrogates, and > U+10FFFF
                if (n == 2 && cp < 0x80) || (n == 3 && cp < 0x800) || (n == 4 && cp < 0x10000) ||
                   (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x10FFFF {
                    throw VMError.jsException("URIError: URI malformed")
                }
                if cp < 0x10000 {
                    out.append(UInt16(cp))
                } else {
                    let u = cp - 0x10000
                    out.append(UInt16(0xD800 + (u >> 10)))
                    out.append(UInt16(0xDC00 + (u & 0x3FF)))
                }
            }
            return out
        }

        try defineBuiltin(.object(globalObject), name: "encodeURI", value: try registerNativeFunction({ vm, _, args in
            let units = try vm.toJSStringUTF16(args.first ?? .undefined)
            let encoded = try encodeURIStr(units, keepReserved: true)
            return try vm.allocString(encoded)
        }, name: "encodeURI", length: 1), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "encodeURIComponent", value: try registerNativeFunction({ vm, _, args in
            let units = try vm.toJSStringUTF16(args.first ?? .undefined)
            let encoded = try encodeURIStr(units, keepReserved: false)
            return try vm.allocString(encoded)
        }, name: "encodeURIComponent", length: 1), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "decodeURI", value: try registerNativeFunction({ vm, _, args in
            let units = try vm.toJSStringUTF16(args.first ?? .undefined)
            let decoded = try decodeURIStr(units, preserveReserved: true)
            return try vm.allocStringFromUTF16Slice(decoded, start: 0, end: decoded.count)
        }, name: "decodeURI", length: 1), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "decodeURIComponent", value: try registerNativeFunction({ vm, _, args in
            let units = try vm.toJSStringUTF16(args.first ?? .undefined)
            let decoded = try decodeURIStr(units, preserveReserved: false)
            return try vm.allocStringFromUTF16Slice(decoded, start: 0, end: decoded.count)
        }, name: "decodeURIComponent", length: 1), attrs: .builtinMethod)
    }

    // MARK: - atob, btoa, escape, unescape

    /// Globals that React Native code expects from the engine, because Hermes has them: `atob`
    /// and `btoa` (HTML, forgiving-base64) and `escape` and `unescape` (ECMA-262 Annex B). The
    /// errors are plain `Error`s with the Hermes messages, as Hermes has no `DOMException`.
    private func installBase64AndEscapeFunctions() throws {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var decodeTable = [Int8](repeating: -1, count: 128)
        for (i, c) in alphabet.enumerated() { decodeTable[Int(c)] = Int8(i) }
        let base64Value = decodeTable

        try defineBuiltin(.object(globalObject), name: "btoa", value: try registerNativeFunction({ vm, _, args in
            let units = try vm.toJSStringUTF16(args.first ?? .undefined)
            var out: [UInt8] = []
            out.reserveCapacity((units.count + 2) / 3 * 4)
            var i = 0
            while i < units.count {
                let n = min(3, units.count - i)
                var chunk: UInt32 = 0
                for k in 0..<3 {
                    let u = k < n ? units[i + k] : 0
                    if u > 0xFF { throw VMError.jsException("Error: Found invalid character when converting to base64") }
                    chunk = (chunk << 8) | UInt32(u)
                }
                for k in 0..<4 {
                    out.append(k <= n ? alphabet[Int((chunk >> (18 - 6 * UInt32(k))) & 0x3F)] : UInt8(ascii: "="))
                }
                i += 3
            }
            return try vm.allocString(String(decoding: out, as: UTF8.self))
        }, name: "btoa", length: 1), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "atob", value: try registerNativeFunction({ vm, _, args in
            let invalid = VMError.jsException("Error: Found invalid character when decoding base64 string")
            let units = try vm.toJSStringUTF16(args.first ?? .undefined)
            // Remove ASCII whitespace, then up to two `=` when the length is a multiple of 4.
            var data: [UInt8] = []
            data.reserveCapacity(units.count)
            for u in units {
                switch u {
                case 0x09, 0x0A, 0x0C, 0x0D, 0x20: continue
                default:
                    if u > 0x7F { throw invalid }
                    data.append(UInt8(u))
                }
            }
            if data.count % 4 == 0 {
                if data.last == UInt8(ascii: "=") { data.removeLast() }
                if data.last == UInt8(ascii: "=") { data.removeLast() }
            }
            if data.count % 4 == 1 { throw invalid }
            var out: [UInt16] = []
            out.reserveCapacity(data.count * 3 / 4)
            var buffer: UInt32 = 0
            var bits = 0
            for c in data {
                let v = base64Value[Int(c)]
                if v < 0 { throw invalid }
                buffer = (buffer << 6) | UInt32(v)
                bits += 6
                if bits >= 8 {
                    bits -= 8
                    out.append(UInt16((buffer >> UInt32(bits)) & 0xFF))
                }
            }
            return try vm.allocStringFromUTF16Slice(out, start: 0, end: out.count)
        }, name: "atob", length: 1), attrs: .builtinMethod)

        func hexDigit(_ v: UInt16) -> UInt16 { v < 10 ? 0x30 + v : 0x41 + v - 10 }
        func hexValue(_ u: UInt16) -> UInt16? {
            switch u {
            case 0x30...0x39: return u - 0x30
            case 0x41...0x46: return u - 0x41 + 10
            case 0x61...0x66: return u - 0x61 + 10
            default: return nil
            }
        }

        try defineBuiltin(.object(globalObject), name: "escape", value: try registerNativeFunction({ vm, _, args in
            let units = try vm.toJSStringUTF16(args.first ?? .undefined)
            var out: [UInt16] = []
            out.reserveCapacity(units.count)
            for u in units {
                switch u {
                case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x40, 0x2A, 0x5F, 0x2B, 0x2D, 0x2E, 0x2F:
                    out.append(u)
                case 0..<0x100:
                    out.append(contentsOf: [0x25, hexDigit(u >> 4), hexDigit(u & 0xF)])
                default:
                    out.append(contentsOf: [0x25, 0x75, hexDigit(u >> 12), hexDigit((u >> 8) & 0xF),
                                            hexDigit((u >> 4) & 0xF), hexDigit(u & 0xF)])
                }
            }
            return try vm.allocStringFromUTF16Slice(out, start: 0, end: out.count)
        }, name: "escape", length: 1), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "unescape", value: try registerNativeFunction({ vm, _, args in
            let units = try vm.toJSStringUTF16(args.first ?? .undefined)
            var out: [UInt16] = []
            out.reserveCapacity(units.count)
            var k = 0
            while k < units.count {
                var c = units[k]
                if c == 0x25 {
                    if k + 6 <= units.count, units[k + 1] == 0x75,
                       let a = hexValue(units[k + 2]), let b = hexValue(units[k + 3]),
                       let d = hexValue(units[k + 4]), let e = hexValue(units[k + 5]) {
                        c = (a << 12) | (b << 8) | (d << 4) | e
                        k += 5
                    } else if k + 3 <= units.count, let a = hexValue(units[k + 1]), let b = hexValue(units[k + 2]) {
                        c = (a << 4) | b
                        k += 2
                    }
                }
                out.append(c)
                k += 1
            }
            return try vm.allocStringFromUTF16Slice(out, start: 0, end: out.count)
        }, name: "unescape", length: 1), attrs: .builtinMethod)
    }

    // MARK: - 4. WeakRef & FinalizationRegistry (GC-Integrated)

    private func installWeakRefAndFinalizationRegistry() throws {
        let cidAtom = internAtom(JSVM.collectionIdAtomName)
        let symToStringTagAtom = internAtom("\(JSVM.symPrefix)toStringTag")

        func canBeHeldWeakly(_ vm: JSVM, _ val: JSValue) -> (HeapPtr32, UInt64)? {
            if val.isObject, let p = val.asPtr, !p.isNull { return (p, CH_PTAG_OBJECT) }
            if val.isClosure, let p = val.asPtr, !p.isNull { return (p, CH_PTAG_CLOSURE) }
            if val.isCell, vm.isSymbolValue(val), vm.symbolKeyFor(val) == nil, let p = val.asPtr, !p.isNull {
                return (p, CH_PTAG_CELL)
            }
            return nil
        }

        // WeakRef
        let wrProto = try allocObjectCell(inlineCap: 6, proto: objectProto, oldGen: true)
        self.weakRefProto = wrProto
        let wrProtoVal = JSValue.object(wrProto)
        let wrCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor WeakRef requires 'new'")
        }, name: "WeakRef", length: 1, isConstructor: true, constructor: { vm, _, args in
            let target = args.first ?? .undefined
            guard canBeHeldWeakly(vm, target) != nil else {
                throw VMError.jsException("TypeError: Invalid value used as WeakRef target")
            }
            let tIdx = vm.pushTempRoot(target)
            defer { vm.popTempRoots(to: tIdx) }
            let obj = try vm.allocObjectCell(inlineCap: 2, proto: vm.weakRefProto)
            let oIdx = vm.pushTempRoot(.object(obj))
            let id = vm.nextWeakBackingId
            vm.nextWeakBackingId &+= 1
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: cidAtom, value: .number(Double(id)), attrs: [])
            guard let (tp, tt) = canBeHeldWeakly(vm, vm.tempRoot(at: tIdx)),
                  let op = vm.tempRoot(at: oIdx).asPtr else {
                throw VMError.jsException("TypeError: Invalid WeakRef target")
            }
            vm.weakRefBackings[id] = JSWeakRefBacking(ownerPtr: op, targetPtr: tp, targetTag: tt, isCleared: false)
            vm.keptAliveValues.append(vm.tempRoot(at: tIdx))
            return vm.tempRoot(at: oIdx)
        }, prototype: wrProto)

        try defineBuiltin(wrProtoVal, name: "deref", value: try registerNativeFunction({ vm, thisVal, _ in
            guard thisVal.isObject,
                  let idNum = vm.getProperty(thisVal, atomId: cidAtom).asNumber,
                  let b = vm.weakRefBackings[UInt32(idNum)] else {
                throw VMError.jsException("TypeError: WeakRef.prototype.deref called on incompatible receiver")
            }
            if b.isCleared || b.targetPtr.isNull { return .undefined }
            let v = JSValue(raw: b.targetTag | UInt64(b.targetPtr.raw))
            vm.keptAliveValues.append(v)
            return v
        }, name: "deref", length: 0), attrs: .builtinMethod)

        try defineBuiltin(wrProtoVal, name: "constructor", value: wrCtor, attrs: .builtinMethod)
        try defineOwnProperty(wrProtoVal, atomId: symToStringTagAtom, value: try allocString("WeakRef", oldGen: true), attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "WeakRef", value: wrCtor, attrs: .builtinMethod)

        // FinalizationRegistry
        let frProto = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        self.finalizationRegistryProto = frProto
        let frProtoVal = JSValue.object(frProto)
        let frCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Constructor FinalizationRegistry requires 'new'")
        }, name: "FinalizationRegistry", length: 1, isConstructor: true, constructor: { vm, _, args in
            let cb = args.first ?? .undefined
            guard vm.isCallable(cb) else {
                throw VMError.jsException("TypeError: FinalizationRegistry cleanup callback must be callable")
            }
            let cbIdx = vm.pushTempRoot(cb)
            defer { vm.popTempRoots(to: cbIdx) }
            let obj = try vm.allocObjectCell(inlineCap: 2, proto: vm.finalizationRegistryProto)
            let oIdx = vm.pushTempRoot(.object(obj))
            let id = vm.nextWeakBackingId
            vm.nextWeakBackingId &+= 1
            try vm.defineOwnProperty(vm.tempRoot(at: oIdx), atomId: cidAtom, value: .number(Double(id)), attrs: [])
            guard let op = vm.tempRoot(at: oIdx).asPtr else { return vm.tempRoot(at: oIdx) }
            vm.finalizationRegistryBackings[id] = JSFinalizationRegistryBacking(
                ownerPtr: op,
                cleanupCallback: vm.tempRoot(at: cbIdx),
                cells: []
            )
            return vm.tempRoot(at: oIdx)
        }, prototype: frProto)

        try defineBuiltin(frProtoVal, name: "register", value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject,
                  let idNum = vm.getProperty(thisVal, atomId: cidAtom).asNumber,
                  var b = vm.finalizationRegistryBackings[UInt32(idNum)] else {
                throw VMError.jsException("TypeError: FinalizationRegistry.prototype.register called on incompatible receiver")
            }
            let target = args.count > 0 ? args[0] : .undefined
            let heldValue = args.count > 1 ? args[1] : .undefined
            let unregToken = args.count > 2 ? args[2] : .undefined
            guard let (tp, tt) = canBeHeldWeakly(vm, target) else {
                throw VMError.jsException("TypeError: Invalid target for FinalizationRegistry.prototype.register")
            }
            if vm.sameValue(target, heldValue) {
                throw VMError.jsException("TypeError: target and holdings must not be the same")
            }
            var up: HeapPtr32? = nil
            var ut: UInt64 = 0
            if !unregToken.isUndefined {
                guard let (p, t) = canBeHeldWeakly(vm, unregToken) else {
                    throw VMError.jsException("TypeError: Invalid unregisterToken for FinalizationRegistry.prototype.register")
                }
                up = p; ut = t
            }
            b.cells.append(JSFinalizationCell(targetPtr: tp, targetTag: tt, heldValue: heldValue, unregisterPtr: up, unregisterTag: ut))
            vm.finalizationRegistryBackings[UInt32(idNum)] = b
            return .undefined
        }, name: "register", length: 2), attrs: .builtinMethod)

        try defineBuiltin(frProtoVal, name: "unregister", value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject,
                  let idNum = vm.getProperty(thisVal, atomId: cidAtom).asNumber,
                  var b = vm.finalizationRegistryBackings[UInt32(idNum)] else {
                throw VMError.jsException("TypeError: FinalizationRegistry.prototype.unregister called on incompatible receiver")
            }
            let token = args.first ?? .undefined
            guard let (up, ut) = canBeHeldWeakly(vm, token) else {
                throw VMError.jsException("TypeError: Invalid unregisterToken for FinalizationRegistry.prototype.unregister")
            }
            var removed = false
            b.cells.removeAll { c in
                if c.unregisterPtr == up && c.unregisterTag == ut {
                    removed = true
                    return true
                }
                return false
            }
            vm.finalizationRegistryBackings[UInt32(idNum)] = b
            return .bool(removed)
        }, name: "unregister", length: 1), attrs: .builtinMethod)

        try defineBuiltin(frProtoVal, name: "constructor", value: frCtor, attrs: .builtinMethod)
        try defineOwnProperty(frProtoVal, atomId: symToStringTagAtom, value: try allocString("FinalizationRegistry", oldGen: true), attrs: [.configurable])
        try defineBuiltin(.object(globalObject), name: "FinalizationRegistry", value: frCtor, attrs: .builtinMethod)
    }

    // MARK: - 5. Dynamic `import()` & `import.meta`

    private func installDynamicImportHelpers() throws {
        let promiseCtor = getProperty(.object(globalObject), atomId: internAtom("Promise"))
        let promiseCtorRoot = pinOldIntrinsicRoot(promiseCtor)
        let withAtom = internAtom("with")

        func extractThrown(_ vm: JSVM, _ err: Error) throws -> JSValue {
            if vm.hasPendingJSException {
                vm.hasPendingJSException = false
                return JSValue(raw: vm.statePtr.pointee.exception)
            }
            if case VMError.jsException(let msg) = err {
                return try vm.makeErrorFromExceptionMessage(msg)
            }
            return try vm.makeErrorFromExceptionMessage("Error: \(err)")
        }

        // @ref LLP 0007#es-module-graph-and-top-level-await -- import.meta has null prototype; dynamic import() snapshots options.with once and defers handler to a microtask
        // __ch_import_meta(moduleName) -> ordinary null-prototype object distinct per module,
        // populated with standard Node/WHATWG `url` (and `filename`/`dirname` for filesystem modules).
        let importMetaFn = try registerNativeFunction({ vm, _, args in
            let modName = args.first.flatMap { vm.readString($0) } ?? "<module>"
            if let existing = vm.moduleImportMetas[modName] {
                return existing
            }
            let metaPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let metaIdx = vm.pushTempRoot(.object(metaPtr))
            defer { vm.popTempRoots(to: metaIdx) }

            let isWinAbs = modName.count >= 3 && {
                let u = Array(modName.utf8)
                return ((u[0] >= 65 && u[0] <= 90) || (u[0] >= 97 && u[0] <= 122))
                    && u[1] == 58 && (u[2] == 47 || u[2] == 92)
            }()
            if modName.hasPrefix("/") || isWinAbs {
                let fileURL = URL(fileURLWithPath: modName)
                let urlVal = try vm.allocString(fileURL.absoluteString)
                try vm.defineOwnProperty(vm.tempRoot(at: metaIdx), atomId: vm.internAtom("url"), value: urlVal, attrs: .defaultData)
                let fnVal = try vm.allocString(fileURL.path)
                try vm.defineOwnProperty(vm.tempRoot(at: metaIdx), atomId: vm.internAtom("filename"), value: fnVal, attrs: .defaultData)
                let dnVal = try vm.allocString(fileURL.deletingLastPathComponent().path)
                try vm.defineOwnProperty(vm.tempRoot(at: metaIdx), atomId: vm.internAtom("dirname"), value: dnVal, attrs: .defaultData)
            } else if modName.hasPrefix("file://") {
                let urlVal = try vm.allocString(modName)
                try vm.defineOwnProperty(vm.tempRoot(at: metaIdx), atomId: vm.internAtom("url"), value: urlVal, attrs: .defaultData)
                if let fileURL = URL(string: modName) {
                    let fnVal = try vm.allocString(fileURL.path)
                    try vm.defineOwnProperty(vm.tempRoot(at: metaIdx), atomId: vm.internAtom("filename"), value: fnVal, attrs: .defaultData)
                    let dnVal = try vm.allocString(fileURL.deletingLastPathComponent().path)
                    try vm.defineOwnProperty(vm.tempRoot(at: metaIdx), atomId: vm.internAtom("dirname"), value: dnVal, attrs: .defaultData)
                }
            } else if modName.contains("://") {
                let urlVal = try vm.allocString(modName)
                try vm.defineOwnProperty(vm.tempRoot(at: metaIdx), atomId: vm.internAtom("url"), value: urlVal, attrs: .defaultData)
            }

            let finalMeta = vm.tempRoot(at: metaIdx)
            vm.moduleImportMetas[modName] = finalMeta
            return finalMeta
        }, name: "__ch_import_meta", length: 1)
        try defineBuiltin(.object(globalObject), name: "__ch_import_meta", value: importMetaFn, attrs: .builtinMethod)

        // __ch_dynamic_import(specifier, options, hasOptions, phase, referrer) -> new Promise
        let dynImportFn = try registerNativeFunction({ vm, _, args in
            let specVal = args.count > 0 ? args[0] : .undefined
            let optVal = args.count > 1 ? args[1] : .undefined
            let hasOptions = args.count > 2 ? vm.isTruthy(args[2]) : false
            let phase = (args.count > 3 ? vm.readString(args[3]) : nil) ?? "eval"
            let referrer = (args.count > 4 ? vm.readString(args[4]) : nil) ?? "<main>"

            let mark = vm.pushTempRoot(specVal)
            let optIdx = vm.pushTempRoot(optVal)
            defer { vm.popTempRoots(to: mark) }

            let specPin = vm.pinRoot(vm.tempRoot(at: mark))
            let optPin = vm.pinRoot(vm.tempRoot(at: optIdx))

            let execFn = try vm.registerNativeFunction({ vm, _, pArgs in
                defer {
                    vm.unpinRoot(specPin)
                    vm.unpinRoot(optPin)
                }
                let resolveFn = pArgs.count > 0 ? pArgs[0] : .undefined
                let rejectFn = pArgs.count > 1 ? pArgs[1] : .undefined
                let rMark = vm.pushTempRoot(resolveFn)
                let rejIdx = vm.pushTempRoot(rejectFn)
                defer { vm.popTempRoots(to: rMark) }

                do {
                    let specStr = try vm.toJSString(vm.getRoot(specPin))
                    let curOpt = vm.getRoot(optPin)
                    var cleanOptVal: JSValue = .undefined
                    if hasOptions && !curOpt.isUndefined {
                        guard curOpt.isObject || curOpt.isClosure else {
                            throw VMError.jsException("TypeError: import() options must be an object")
                        }
                        let withVal = try vm.getPropertyThrowing(curOpt, atomId: withAtom)
                        if !withVal.isUndefined {
                            guard withVal.isObject || withVal.isClosure else {
                                throw VMError.jsException("TypeError: import() options.with must be an object")
                            }
                            let wIdx = vm.pushTempRoot(withVal)
                            let keysArr = try vm.ownPropertyNamesArray(vm.tempRoot(at: wIdx), onlyEnumerable: true)
                            let kIdx = vm.pushTempRoot(keysArr)
                            let cleanWith = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
                            let cwIdx = vm.pushTempRoot(cleanWith)
                            let kLen = vm.getArrayLikeLength(vm.tempRoot(at: kIdx))
                            for i in 0..<kLen {
                                let kVal = vm.getIndexedElement(vm.tempRoot(at: kIdx), index: i)
                                if let k = vm.readString(kVal) {
                                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: wIdx), atomId: vm.internAtom(k))
                                    guard v.isString else {
                                        throw VMError.jsException("TypeError: import attribute value must be a string")
                                    }
                                    let vIdx = vm.pushTempRoot(v)
                                    try vm.setProperty(vm.tempRoot(at: cwIdx), atomId: vm.internAtom(k), value: vm.tempRoot(at: vIdx))
                                    vm.popTempRoots(to: vIdx)
                                }
                            }
                            let cleanOptObj = JSValue.object(try vm.allocObjectCell(inlineCap: 2, proto: .null))
                            let coIdx = vm.pushTempRoot(cleanOptObj)
                            try vm.setProperty(vm.tempRoot(at: coIdx), atomId: withAtom, value: vm.tempRoot(at: cwIdx))
                            cleanOptVal = vm.tempRoot(at: coIdx)
                        }
                    }
                    let coFinalIdx = vm.pushTempRoot(cleanOptVal)
                    guard let handler = vm.dynamicImportHandler else {
                        throw VMError.jsException("TypeError: Dynamic import is not configured on this VM")
                    }
                    let resPin = vm.pinRoot(vm.tempRoot(at: rMark))
                    let rejPin = vm.pinRoot(vm.tempRoot(at: rejIdx))
                    let cleanOptPin = vm.pinRoot(vm.tempRoot(at: coFinalIdx))
                    let jobFn = try vm.registerNativeFunction({ vm, _, _ in
                        defer {
                            vm.unpinRoot(resPin)
                            vm.unpinRoot(rejPin)
                            vm.unpinRoot(cleanOptPin)
                        }
                        do {
                            let nsOrPromise = try handler(vm, referrer, specStr, vm.getRoot(cleanOptPin), phase)
                            let nsIdx = vm.pushTempRoot(nsOrPromise)
                            defer { vm.popTempRoots(to: nsIdx) }
                            let curVal = vm.tempRoot(at: nsIdx)
                            if vm.inspectPromiseState(curVal) != nil {
                                _ = try vm.performPromiseThen(
                                    curVal,
                                    onFulfilled: vm.getRoot(resPin),
                                    onRejected: vm.getRoot(rejPin)
                                )
                            } else {
                                _ = try vm.call(vm.getRoot(resPin), thisVal: .undefined, args: [curVal])
                            }
                        } catch {
                            let errVal = try extractThrown(vm, error)
                            let eIdx = vm.pushTempRoot(errVal)
                            defer { vm.popTempRoots(to: eIdx) }
                            _ = try vm.call(vm.getRoot(rejPin), thisVal: .undefined, args: [vm.tempRoot(at: eIdx)])
                        }
                        return .undefined
                    }, name: "", length: 0)
                    vm.queueMicrotask(jobFn)
                } catch {
                    let errVal = try extractThrown(vm, error)
                    let eIdx = vm.pushTempRoot(errVal)
                    _ = try vm.call(vm.tempRoot(at: rejIdx), thisVal: .undefined, args: [vm.tempRoot(at: eIdx)])
                }
                return .undefined
            }, name: "", length: 2)
            let exIdx = vm.pushTempRoot(execFn)
            let pArgs = [vm.tempRoot(at: exIdx)]
            return try pArgs.withUnsafeBufferPointer { buf in
                try vm.constructValue(vm.getOldIntrinsicRoot(promiseCtorRoot), args: buf)
            }
        }, name: "__ch_dynamic_import", length: 5)
        try defineBuiltin(.object(globalObject), name: "__ch_dynamic_import", value: dynImportFn, attrs: .builtinMethod)
    }

    // MARK: - 6. Stage 3 ES Decorator Runtime Helpers

    private func installDecoratorHelpers() throws {
        let atomClassDecs = internAtom("classDecs")
        let atomElemSpecs = internAtom("elemSpecs")
        let atomName = internAtom("name")
        let atomMetadata = internAtom("metadata")
        let atomFieldInits = internAtom("fieldInits")
        let atomInstInits = internAtom("instInits")
        let atomStaticInits = internAtom("staticInits")
        let atomClassInits = internAtom("classInits")
        let atomKind = internAtom("kind")
        let atomStatic = internAtom("static")
        let atomPrivate = internAtom("private")
        let atomAccess = internAtom("access")
        let atomAddInit = internAtom("addInitializer")
        let atomGet = internAtom("get")
        let atomSet = internAtom("set")
        let atomInit = internAtom("init")
        let atomHas = internAtom("has")
        let atomValue = internAtom("value")
        let atomWritable = internAtom("writable")
        let atomEnumerable = internAtom("enumerable")
        let atomConfigurable = internAtom("configurable")
        let atomPrototype = internAtom("prototype")

        func makeAddInitializer(_ vm: JSVM, targetArr: JSValue) throws -> JSValue {
            let arrPin = vm.pinRoot(targetArr)
            return try vm.registerNativeFunction({ vm, _, args in
                let fn = args.first ?? .undefined
                guard vm.isCallable(fn) else {
                    throw VMError.jsException("TypeError: Decorator initializer must be a function")
                }
                try vm.arrayPush(arrayVal: vm.getRoot(arrPin), element: fn)
                return .undefined
            }, name: "addInitializer", length: 1)
        }

        func applyClassDecs(_ vm: JSVM, className: JSValue, decsArr: JSValue, clsVal: JSValue, metaVal: JSValue) throws -> JSValue {
            let mark = vm.pushTempRoot(className)
            let decsIdx = vm.pushTempRoot(decsArr)
            let clsIdx = vm.pushTempRoot(clsVal)
            let metaIdx = vm.pushTempRoot(metaVal)
            defer { vm.popTempRoots(to: mark) }

            let classInits = try vm.allocSVArray(capacity: 2)
            let ciIdx = vm.pushTempRoot(classInits)
            let count = vm.getArrayLikeLength(vm.tempRoot(at: decsIdx))
            var curCls = vm.tempRoot(at: clsIdx)
            let curClsIdx = vm.pushTempRoot(curCls)

            for i in stride(from: count - 1, through: 0, by: -1) {
                let pair = vm.getIndexedElement(vm.tempRoot(at: decsIdx), index: i)
                let pairIdx = vm.pushTempRoot(pair)
                let thisArg = vm.getIndexedElement(vm.tempRoot(at: pairIdx), index: 0)
                let decFn = vm.getIndexedElement(vm.tempRoot(at: pairIdx), index: 1)
                let thisIdx = vm.pushTempRoot(thisArg)
                let fnIdx = vm.pushTempRoot(decFn)
                guard vm.isCallable(vm.tempRoot(at: fnIdx)) else {
                    throw VMError.jsException("TypeError: Decorator is not a function")
                }

                let ctxPtr = try vm.allocObjectCell(inlineCap: 6)
                let ctxIdx = vm.pushTempRoot(.object(ctxPtr))
                let kindStr = try vm.allocString("class")
                let ksIdx = vm.pushTempRoot(kindStr)
                try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomKind, value: vm.tempRoot(at: ksIdx), attrs: .defaultData)
                vm.popTempRoots(to: ksIdx)
                try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomName, value: vm.tempRoot(at: mark), attrs: .defaultData)
                let addInitFn = try makeAddInitializer(vm, targetArr: vm.tempRoot(at: ciIdx))
                let aiIdx = vm.pushTempRoot(addInitFn)
                try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomAddInit, value: vm.tempRoot(at: aiIdx), attrs: .defaultData)
                vm.popTempRoots(to: aiIdx)
                try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomMetadata, value: vm.tempRoot(at: metaIdx), attrs: .defaultData)

                let ret = try vm.call(
                    vm.tempRoot(at: fnIdx),
                    thisVal: vm.tempRoot(at: thisIdx),
                    args: [vm.tempRoot(at: curClsIdx), vm.tempRoot(at: ctxIdx)]
                )
                if !ret.isUndefined {
                    guard vm.isCallable(ret) else {
                        throw VMError.jsException("TypeError: Class decorator must return undefined or a function")
                    }
                    vm.tempRoots[curClsIdx] = ret
                }
                vm.popTempRoots(to: pairIdx)
            }

            let initCount = vm.getArrayLikeLength(vm.tempRoot(at: ciIdx))
            for i in 0..<initCount {
                let fn = vm.getIndexedElement(vm.tempRoot(at: ciIdx), index: i)
                let fnIdx = vm.pushTempRoot(fn)
                _ = try vm.call(vm.tempRoot(at: fnIdx), thisVal: vm.tempRoot(at: curClsIdx), args: [])
                vm.popTempRoots(to: fnIdx)
            }
            curCls = vm.tempRoot(at: curClsIdx)
            return curCls
        }

        // __ch_dec_member(base, prop) -> [base, base[prop]]
        let memberFn = try registerNativeFunction({ vm, _, args in
            let base = args.count > 0 ? args[0] : .undefined
            let prop = args.count > 1 ? args[1] : .undefined
            let mark = vm.pushTempRoot(base)
            let pIdx = vm.pushTempRoot(prop)
            defer { vm.popTempRoots(to: mark) }
            let key = try vm.toPropertyKey(vm.tempRoot(at: pIdx))
            let val = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(key))
            let vIdx = vm.pushTempRoot(val)
            let pair = try vm.allocSVArray(capacity: 2)
            let pairIdx = vm.pushTempRoot(pair)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: pairIdx), element: vm.tempRoot(at: mark))
            try vm.arrayPush(arrayVal: vm.tempRoot(at: pairIdx), element: vm.tempRoot(at: vIdx))
            return vm.tempRoot(at: pairIdx)
        }, name: "__ch_dec_member", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_dec_member", value: memberFn, attrs: .builtinMethod)

        // __ch_dec_class(className, classDecs, cls) -> decoratedClass (fast path for class-only decorators)
        let classOnlyFn = try registerNativeFunction({ vm, _, args in
            let nameVal = args.count > 0 ? args[0] : .undefined
            let decsVal = args.count > 1 ? args[1] : .undefined
            let clsVal = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(nameVal)
            let dIdx = vm.pushTempRoot(decsVal)
            let cIdx = vm.pushTempRoot(clsVal)
            defer { vm.popTempRoots(to: mark) }
            let metaPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let metaIdx = vm.pushTempRoot(.object(metaPtr))
            return try applyClassDecs(
                vm,
                className: vm.tempRoot(at: mark),
                decsArr: vm.tempRoot(at: dIdx),
                clsVal: vm.tempRoot(at: cIdx),
                metaVal: vm.tempRoot(at: metaIdx)
            )
        }, name: "__ch_dec_class", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_dec_class", value: classOnlyFn, attrs: .builtinMethod)

        // __ch_dec_init(className, classDecs, elemSpecs) -> stateObj
        let initFn = try registerNativeFunction({ vm, _, args in
            let nameVal = args.count > 0 ? args[0] : .undefined
            let classDecs = args.count > 1 ? args[1] : .undefined
            let elemSpecs = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(nameVal)
            let cdIdx = vm.pushTempRoot(classDecs)
            let esIdx = vm.pushTempRoot(elemSpecs)
            defer { vm.popTempRoots(to: mark) }

            let stPtr = try vm.allocObjectCell(inlineCap: 8, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: stIdx), atomId: atomName, value: vm.tempRoot(at: mark), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: stIdx), atomId: atomClassDecs, value: vm.tempRoot(at: cdIdx), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: stIdx), atomId: atomElemSpecs, value: vm.tempRoot(at: esIdx), attrs: .defaultData)
            let metaPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let tmpIdx = vm.pushTempRoot(.object(metaPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: stIdx), atomId: atomMetadata, value: vm.tempRoot(at: tmpIdx), attrs: .defaultData)
            let fiArr = try vm.allocSVArray(capacity: 4)
            vm.tempRoots[tmpIdx] = fiArr
            try vm.defineOwnProperty(vm.tempRoot(at: stIdx), atomId: atomFieldInits, value: vm.tempRoot(at: tmpIdx), attrs: .defaultData)
            let iiArr = try vm.allocSVArray(capacity: 2)
            vm.tempRoots[tmpIdx] = iiArr
            try vm.defineOwnProperty(vm.tempRoot(at: stIdx), atomId: atomInstInits, value: vm.tempRoot(at: tmpIdx), attrs: .defaultData)
            let siArr = try vm.allocSVArray(capacity: 2)
            vm.tempRoots[tmpIdx] = siArr
            try vm.defineOwnProperty(vm.tempRoot(at: stIdx), atomId: atomStaticInits, value: vm.tempRoot(at: tmpIdx), attrs: .defaultData)
            let ciArr = try vm.allocSVArray(capacity: 2)
            vm.tempRoots[tmpIdx] = ciArr
            try vm.defineOwnProperty(vm.tempRoot(at: stIdx), atomId: atomClassInits, value: vm.tempRoot(at: tmpIdx), attrs: .defaultData)
            vm.popTempRoots(to: tmpIdx)
            return vm.tempRoot(at: stIdx)
        }, name: "__ch_dec_init", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_dec_init", value: initFn, attrs: .builtinMethod)

        // __ch_dec_apply(stateObj, cls) -> applies element decorators and runs static addInitializer callbacks
        // Each elemSpec is [kind, keyVal, isStatic, isPrivate, fieldIdx, decPairsArr]
        let applyFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let clsIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }

            let elemSpecs = vm.getProperty(vm.tempRoot(at: mark), atomId: atomElemSpecs)
            let esIdx = vm.pushTempRoot(elemSpecs)
            let metaVal = vm.getProperty(vm.tempRoot(at: mark), atomId: atomMetadata)
            let metaIdx = vm.pushTempRoot(metaVal)
            let fieldInits = vm.getProperty(vm.tempRoot(at: mark), atomId: atomFieldInits)
            let fiIdx = vm.pushTempRoot(fieldInits)
            let instInits = vm.getProperty(vm.tempRoot(at: mark), atomId: atomInstInits)
            let iiIdx = vm.pushTempRoot(instInits)
            let staticInits = vm.getProperty(vm.tempRoot(at: mark), atomId: atomStaticInits)
            let siIdx = vm.pushTempRoot(staticInits)

            let clsProto = try vm.getPropertyThrowing(vm.tempRoot(at: clsIdx), atomId: atomPrototype)
            let protoIdx = vm.pushTempRoot(clsProto)

            let objGlobal = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Object"))
            let objIdx = vm.pushTempRoot(objGlobal)
            let getOwnDescFn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: vm.internAtom("getOwnPropertyDescriptor"))
            let godIdx = vm.pushTempRoot(getOwnDescFn)
            let defPropFn = try vm.getPropertyThrowing(vm.tempRoot(at: objIdx), atomId: vm.internAtom("defineProperty"))
            let dpIdx = vm.pushTempRoot(defPropFn)

            let specCount = vm.getArrayLikeLength(vm.tempRoot(at: esIdx))
            for i in 0..<specCount {
                let spec = vm.getIndexedElement(vm.tempRoot(at: esIdx), index: i)
                let spIdx = vm.pushTempRoot(spec)

                let kindVal = vm.getIndexedElement(vm.tempRoot(at: spIdx), index: 0)
                let kindStr = vm.readString(kindVal) ?? "method"
                let keyVal = vm.getIndexedElement(vm.tempRoot(at: spIdx), index: 1)
                let isStatic = vm.isTruthy(vm.getIndexedElement(vm.tempRoot(at: spIdx), index: 2))
                let isPrivate = vm.isTruthy(vm.getIndexedElement(vm.tempRoot(at: spIdx), index: 3))
                let fieldIdxVal = vm.getIndexedElement(vm.tempRoot(at: spIdx), index: 4)
                let decsArr = vm.getIndexedElement(vm.tempRoot(at: spIdx), index: 5)

                let keyIdx = vm.pushTempRoot(keyVal)
                let decsIdx = vm.pushTempRoot(decsArr)
                let targetIdx = isStatic ? clsIdx : protoIdx

                // Prepare current decorated value (track accessor get/set separately so each decorator
                // receives a fresh { get, set } target object without mutating objects captured by earlier wrappers)
                var curVal: JSValue = .undefined
                var curGet: JSValue = .undefined
                var curSet: JSValue = .undefined
                var origDesc: JSValue = .undefined
                if !isPrivate && (kindStr == "method" || kindStr == "getter" || kindStr == "setter" || kindStr == "accessor") {
                    origDesc = try vm.call(
                        vm.tempRoot(at: godIdx),
                        thisVal: vm.tempRoot(at: objIdx),
                        args: [vm.tempRoot(at: targetIdx), vm.tempRoot(at: keyIdx)]
                    )
                    if origDesc.isObject {
                        if kindStr == "method" {
                            curVal = vm.getProperty(origDesc, atomId: atomValue)
                        } else if kindStr == "getter" {
                            curVal = vm.getProperty(origDesc, atomId: atomGet)
                        } else if kindStr == "setter" {
                            curVal = vm.getProperty(origDesc, atomId: atomSet)
                        } else if kindStr == "accessor" {
                            curGet = vm.getProperty(origDesc, atomId: atomGet)
                            curSet = vm.getProperty(origDesc, atomId: atomSet)
                        }
                    }
                }
                let curValIdx = vm.pushTempRoot(curVal)
                let curGetIdx = vm.pushTempRoot(curGet)
                let curSetIdx = vm.pushTempRoot(curSet)
                let origDescIdx = vm.pushTempRoot(origDesc)

                let fieldInitFns = try vm.allocSVArray(capacity: 2)
                let fInitIdx = vm.pushTempRoot(fieldInitFns)
                let decCount = vm.getArrayLikeLength(vm.tempRoot(at: decsIdx))

                for j in stride(from: decCount - 1, through: 0, by: -1) {
                    let pair = vm.getIndexedElement(vm.tempRoot(at: decsIdx), index: j)
                    let pairIdx = vm.pushTempRoot(pair)
                    let thisArg = vm.getIndexedElement(vm.tempRoot(at: pairIdx), index: 0)
                    let decFn = vm.getIndexedElement(vm.tempRoot(at: pairIdx), index: 1)
                    let tIdx = vm.pushTempRoot(thisArg)
                    let fIdx = vm.pushTempRoot(decFn)
                    guard vm.isCallable(vm.tempRoot(at: fIdx)) else {
                        throw VMError.jsException("TypeError: Decorator is not a function")
                    }

                    let ctxPtr = try vm.allocObjectCell(inlineCap: 8)
                    let ctxIdx = vm.pushTempRoot(.object(ctxPtr))
                    let kStr = try vm.allocString(kindStr)
                    let ksIdx = vm.pushTempRoot(kStr)
                    try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomKind, value: vm.tempRoot(at: ksIdx), attrs: .defaultData)
                    vm.popTempRoots(to: ksIdx)
                    try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomName, value: vm.tempRoot(at: keyIdx), attrs: .defaultData)
                    try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomStatic, value: .bool(isStatic), attrs: .defaultData)
                    try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomPrivate, value: .bool(isPrivate), attrs: .defaultData)
                    let accPtr = try vm.allocObjectCell(inlineCap: 4)
                    let accIdx = vm.pushTempRoot(.object(accPtr))
                    if !isPrivate {
                        let keyPin = vm.pinRoot(vm.tempRoot(at: keyIdx))
                        let hasFn = try vm.registerNativeFunction({ vm, _, a in
                            guard let obj = a.first, obj.isObject || obj.isClosure else { return .bool(false) }
                            let oIdx = vm.pushTempRoot(obj)
                            defer { vm.popTempRoots(to: oIdx) }
                            let k = try vm.toPropertyKey(vm.getRoot(keyPin))
                            return .bool(try vm.hasPropertyInThrowing(vm.tempRoot(at: oIdx), key: k))
                        }, name: "has", length: 1)
                        let hfIdx = vm.pushTempRoot(hasFn)
                        try vm.defineOwnProperty(vm.tempRoot(at: accIdx), atomId: atomHas, value: vm.tempRoot(at: hfIdx), attrs: .defaultData)
                        vm.popTempRoots(to: hfIdx)
                        if kindStr != "setter" {
                            let getFn = try vm.registerNativeFunction({ vm, _, a in
                                let obj = a.first ?? .undefined
                                let oIdx = vm.pushTempRoot(obj)
                                defer { vm.popTempRoots(to: oIdx) }
                                let k = try vm.toPropertyKey(vm.getRoot(keyPin))
                                return try vm.getPropertyThrowing(vm.tempRoot(at: oIdx), atomId: vm.internAtom(k))
                            }, name: "get", length: 1)
                            let gfIdx = vm.pushTempRoot(getFn)
                            try vm.defineOwnProperty(vm.tempRoot(at: accIdx), atomId: atomGet, value: vm.tempRoot(at: gfIdx), attrs: .defaultData)
                            vm.popTempRoots(to: gfIdx)
                        }
                        if kindStr == "field" || kindStr == "setter" || kindStr == "accessor" {
                            let setFn = try vm.registerNativeFunction({ vm, _, a in
                                let obj = a.count > 0 ? a[0] : .undefined
                                let v = a.count > 1 ? a[1] : .undefined
                                let oIdx = vm.pushTempRoot(obj)
                                let vIdx = vm.pushTempRoot(v)
                                defer { vm.popTempRoots(to: oIdx) }
                                let k = try vm.toPropertyKey(vm.getRoot(keyPin))
                                try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom(k), value: vm.tempRoot(at: vIdx), strict: true)
                                return .undefined
                            }, name: "set", length: 2)
                            let sfIdx = vm.pushTempRoot(setFn)
                            try vm.defineOwnProperty(vm.tempRoot(at: accIdx), atomId: atomSet, value: vm.tempRoot(at: sfIdx), attrs: .defaultData)
                            vm.popTempRoots(to: sfIdx)
                        }
                    }
                    try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomAccess, value: vm.tempRoot(at: accIdx), attrs: .defaultData)
                    let addInit = try makeAddInitializer(vm, targetArr: vm.tempRoot(at: isStatic ? siIdx : iiIdx))
                    let aiIdx = vm.pushTempRoot(addInit)
                    try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomAddInit, value: vm.tempRoot(at: aiIdx), attrs: .defaultData)
                    vm.popTempRoots(to: aiIdx)
                    try vm.defineOwnProperty(vm.tempRoot(at: ctxIdx), atomId: atomMetadata, value: vm.tempRoot(at: metaIdx), attrs: .defaultData)

                    let argValIdx: Int
                    if kindStr == "accessor" && !isPrivate {
                        let accTarget = try vm.allocObjectCell(inlineCap: 4)
                        argValIdx = vm.pushTempRoot(.object(accTarget))
                        try vm.defineOwnProperty(vm.tempRoot(at: argValIdx), atomId: atomGet, value: vm.tempRoot(at: curGetIdx), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: argValIdx), atomId: atomSet, value: vm.tempRoot(at: curSetIdx), attrs: .defaultData)
                    } else {
                        argValIdx = curValIdx
                    }

                    let ret = try vm.call(
                        vm.tempRoot(at: fIdx),
                        thisVal: vm.tempRoot(at: tIdx),
                        args: [vm.tempRoot(at: argValIdx), vm.tempRoot(at: ctxIdx)]
                    )
                    if !ret.isUndefined {
                        let rIdx = vm.pushTempRoot(ret)
                        if kindStr == "field" {
                            guard vm.isCallable(vm.tempRoot(at: rIdx)) else {
                                throw VMError.jsException("TypeError: Field decorator must return undefined or a function")
                            }
                            try vm.arrayPush(arrayVal: vm.tempRoot(at: fInitIdx), element: vm.tempRoot(at: rIdx))
                        } else if kindStr == "accessor" {
                            guard vm.tempRoot(at: rIdx).isObject else {
                                throw VMError.jsException("TypeError: Accessor decorator must return undefined or an object")
                            }
                            let newGet = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: atomGet)
                            if !newGet.isUndefined {
                                guard vm.isCallable(newGet) else {
                                    throw VMError.jsException("TypeError: Accessor decorator 'get' must be a function")
                                }
                                vm.tempRoots[curGetIdx] = newGet
                            }
                            let newSet = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: atomSet)
                            if !newSet.isUndefined {
                                guard vm.isCallable(newSet) else {
                                    throw VMError.jsException("TypeError: Accessor decorator 'set' must be a function")
                                }
                                vm.tempRoots[curSetIdx] = newSet
                            }
                            let newInit = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: atomInit)
                            if !newInit.isUndefined {
                                guard vm.isCallable(newInit) else {
                                    throw VMError.jsException("TypeError: Accessor decorator 'init' must be a function")
                                }
                                let niIdx = vm.pushTempRoot(newInit)
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: fInitIdx), element: vm.tempRoot(at: niIdx))
                                vm.popTempRoots(to: niIdx)
                            }
                        } else {
                            guard vm.isCallable(vm.tempRoot(at: rIdx)) else {
                                throw VMError.jsException("TypeError: Method/accessor decorator must return undefined or a function")
                            }
                            vm.tempRoots[curValIdx] = vm.tempRoot(at: rIdx)
                        }
                        vm.popTempRoots(to: rIdx)
                    }
                    vm.popTempRoots(to: pairIdx)
                }

                // Store field initializers if this element has a field slot
                if let fNum = fieldIdxVal.asNumber {
                    let fSlot = Int(fNum)
                    while vm.getArrayLikeLength(vm.tempRoot(at: fiIdx)) <= fSlot {
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: fiIdx), element: .undefined)
                    }
                    try vm.setProperty(vm.tempRoot(at: fiIdx), atomId: vm.internAtom("\(fSlot)"), value: vm.tempRoot(at: fInitIdx))
                }

                // Install updated public method / getter / setter / accessor descriptor
                if !isPrivate && vm.tempRoot(at: origDescIdx).isObject {
                    let descPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
                    let dIdx = vm.pushTempRoot(.object(descPtr))
                    if kindStr == "method" {
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomValue, value: vm.tempRoot(at: curValIdx), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomWritable, value: .bool(true), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomEnumerable, value: .bool(false), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomConfigurable, value: .bool(true), attrs: .defaultData)
                    } else if kindStr == "getter" {
                        let existingSet = vm.getProperty(vm.tempRoot(at: origDescIdx), atomId: atomSet)
                        let esValIdx = vm.pushTempRoot(existingSet)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomGet, value: vm.tempRoot(at: curValIdx), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomSet, value: vm.tempRoot(at: esValIdx), attrs: .defaultData)
                        vm.popTempRoots(to: esValIdx)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomEnumerable, value: .bool(false), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomConfigurable, value: .bool(true), attrs: .defaultData)
                    } else if kindStr == "setter" {
                        let existingGet = vm.getProperty(vm.tempRoot(at: origDescIdx), atomId: atomGet)
                        let egValIdx = vm.pushTempRoot(existingGet)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomGet, value: vm.tempRoot(at: egValIdx), attrs: .defaultData)
                        vm.popTempRoots(to: egValIdx)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomSet, value: vm.tempRoot(at: curValIdx), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomEnumerable, value: .bool(false), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomConfigurable, value: .bool(true), attrs: .defaultData)
                    } else if kindStr == "accessor" {
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomGet, value: vm.tempRoot(at: curGetIdx), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomSet, value: vm.tempRoot(at: curSetIdx), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomEnumerable, value: .bool(false), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: dIdx), atomId: atomConfigurable, value: .bool(true), attrs: .defaultData)
                    }
                    _ = try vm.call(
                        vm.tempRoot(at: dpIdx),
                        thisVal: vm.tempRoot(at: objIdx),
                        args: [vm.tempRoot(at: targetIdx), vm.tempRoot(at: keyIdx), vm.tempRoot(at: dIdx)]
                    )
                    vm.popTempRoots(to: dIdx)
                }

                vm.popTempRoots(to: spIdx)
            }

            // Run static extra initializers (`addInitializer`)
            let sCount = vm.getArrayLikeLength(vm.tempRoot(at: siIdx))
            for i in 0..<sCount {
                let fn = vm.getIndexedElement(vm.tempRoot(at: siIdx), index: i)
                let fIdx = vm.pushTempRoot(fn)
                _ = try vm.call(vm.tempRoot(at: fIdx), thisVal: vm.tempRoot(at: clsIdx), args: [])
                vm.popTempRoots(to: fIdx)
            }
            return .undefined
        }, name: "__ch_dec_apply", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_dec_apply", value: applyFn, attrs: .builtinMethod)

        // __ch_dec_field(stateObj, fieldIdx, receiver, initialValue) -> transformedValue
        let fieldFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 4 else { return args.count > 3 ? args[3] : .undefined }
            let mark = vm.pushTempRoot(args[0])
            let recvIdx = vm.pushTempRoot(args[2])
            let valIdx = vm.pushTempRoot(args[3])
            defer { vm.popTempRoots(to: mark) }
            let slot = Int(args[1].asNumber ?? 0)
            let fieldInits = vm.getProperty(vm.tempRoot(at: mark), atomId: atomFieldInits)
            let fiIdx = vm.pushTempRoot(fieldInits)
            let fns = vm.getIndexedElement(vm.tempRoot(at: fiIdx), index: slot)
            if !fns.isObject { return vm.tempRoot(at: valIdx) }
            let fnsIdx = vm.pushTempRoot(fns)
            let count = vm.getArrayLikeLength(vm.tempRoot(at: fnsIdx))
            for i in 0..<count {
                let fn = vm.getIndexedElement(vm.tempRoot(at: fnsIdx), index: i)
                let fIdx = vm.pushTempRoot(fn)
                let nextVal = try vm.call(vm.tempRoot(at: fIdx), thisVal: vm.tempRoot(at: recvIdx), args: [vm.tempRoot(at: valIdx)])
                vm.tempRoots[valIdx] = nextVal
                vm.popTempRoots(to: fIdx)
            }
            return vm.tempRoot(at: valIdx)
        }, name: "__ch_dec_field", length: 4)
        try defineBuiltin(.object(globalObject), name: "__ch_dec_field", value: fieldFn, attrs: .builtinMethod)

        // __ch_dec_inst_inits(stateObj, receiver) -> runs instance addInitializer callbacks
        let instInitsFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let recvIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            let arr = vm.getProperty(vm.tempRoot(at: mark), atomId: atomInstInits)
            let aIdx = vm.pushTempRoot(arr)
            let count = vm.getArrayLikeLength(vm.tempRoot(at: aIdx))
            for i in 0..<count {
                let fn = vm.getIndexedElement(vm.tempRoot(at: aIdx), index: i)
                let fIdx = vm.pushTempRoot(fn)
                _ = try vm.call(vm.tempRoot(at: fIdx), thisVal: vm.tempRoot(at: recvIdx), args: [])
                vm.popTempRoots(to: fIdx)
            }
            return .undefined
        }, name: "__ch_dec_inst_inits", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_dec_inst_inits", value: instInitsFn, attrs: .builtinMethod)

        // __ch_dec_finish(stateObj, cls) -> runs class decorators + class addInitializer callbacks
        let finishFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2 else { return args.count > 1 ? args[1] : .undefined }
            let mark = vm.pushTempRoot(args[0])
            let clsIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            let nameVal = vm.getProperty(vm.tempRoot(at: mark), atomId: atomName)
            let classDecs = vm.getProperty(vm.tempRoot(at: mark), atomId: atomClassDecs)
            let metaVal = vm.getProperty(vm.tempRoot(at: mark), atomId: atomMetadata)
            return try applyClassDecs(vm, className: nameVal, decsArr: classDecs, clsVal: vm.tempRoot(at: clsIdx), metaVal: metaVal)
        }, name: "__ch_dec_finish", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_dec_finish", value: finishFn, attrs: .builtinMethod)
    }

    public func allocSVArray(capacity: Int = 4) throws -> JSValue {
        try allocArray(capacity: capacity, elementsKind: UInt16(CH_ELEM_PACKED_SV))
    }

    public func ownEnumerableKeys(_ obj: JSValue) throws -> [String] {
        let keysArr = try ownPropertyNamesArray(obj, onlyEnumerable: true)
        let kIdx = pushTempRoot(keysArr)
        defer { popTempRoots(to: kIdx) }
        let kLen = getArrayLikeLength(tempRoot(at: kIdx))
        var out: [String] = []
        out.reserveCapacity(kLen)
        for i in 0..<kLen {
            let kv = getIndexedElement(tempRoot(at: kIdx), index: i)
            if let s = readString(kv) {
                out.append(s)
            }
        }
        return out
    }
}
