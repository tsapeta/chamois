import CChamoisABI
import ChamoisCore
import Foundation

/// Identifies a standard ECMAScript intrinsic prototype for cross-realm
/// `GetPrototypeFromConstructor` (ES 10.1.14) fallback lookups.
public enum RealmProtoKind: UInt8, Sendable {
    case object = 1
    case function
    case array
    case string
    case number
    case boolean
    case symbol
    case bigint
    case regexp
    case date
    case promise
    case map
    case set
    case weakMap
    case weakSet
    case weakRef
    case finalizationRegistry
    case disposableStack
    case asyncDisposableStack
    case shadowRealm
    case arrayBuffer
    case sharedArrayBuffer
    case dataView
    case uint8Array
    case int8Array
    case uint8ClampedArray
    case int16Array
    case uint16Array
    case int32Array
    case uint32Array
    case float32Array
    case float64Array
    case bigInt64Array
    case bigUint64Array
    case error
    case typeError
    case rangeError
    case syntaxError
    case referenceError
    case uriError
    case evalError
    case aggregateError
    case suppressedError
    case iterator
    case generatorFunction
    case asyncFunction
    case asyncGeneratorFunction
}

/// Complete intrinsic table for a single ECMAScript Realm living inside a `JSVM`'s shared `HeapCage`.
struct JSRealmState {
    var realmId: UInt32
    var globalObject: HeapPtr32 = .null
    var globalLexEnv: HeapPtr32 = .null
    var globalLexAtoms: Set<UInt32> = []
    var globalLexConsts: Set<UInt32> = []
    var globalLexTDZ: Set<UInt32> = []
    var globalVarAtoms: Set<UInt32> = []
    var objectProto: HeapPtr32 = .null
    var arrayProto: HeapPtr32 = .null
    var stringProto: HeapPtr32 = .null
    var arrayBufferProto: HeapPtr32 = .null
    var sharedArrayBufferProto: HeapPtr32 = .null
    var typedArrayProto: HeapPtr32 = .null
    var typedArraySuperCtor: JSValue = .undefined
    var uint8ArrayProto: HeapPtr32 = .null
    var int8ArrayProto: HeapPtr32 = .null
    var uint8ClampedArrayProto: HeapPtr32 = .null
    var int16ArrayProto: HeapPtr32 = .null
    var uint16ArrayProto: HeapPtr32 = .null
    var int32ArrayProto: HeapPtr32 = .null
    var uint32ArrayProto: HeapPtr32 = .null
    var float32ArrayProto: HeapPtr32 = .null
    var float64ArrayProto: HeapPtr32 = .null
    var bigInt64ArrayProto: HeapPtr32 = .null
    var bigUint64ArrayProto: HeapPtr32 = .null
    var dataViewProto: HeapPtr32 = .null
    var functionProto: HeapPtr32 = .null
    var numberProto: HeapPtr32 = .null
    var booleanProto: HeapPtr32 = .null
    var symbolProto: HeapPtr32 = .null
    var bigintProto: HeapPtr32 = .null
    var promiseProto: HeapPtr32 = .null
    var mapProto: HeapPtr32 = .null
    var setProto: HeapPtr32 = .null
    var weakMapProto: HeapPtr32 = .null
    var weakSetProto: HeapPtr32 = .null
    var weakRefProto: HeapPtr32 = .null
    var finalizationRegistryProto: HeapPtr32 = .null
    var disposableStackProto: HeapPtr32 = .null
    var asyncDisposableStackProto: HeapPtr32 = .null
    var shadowRealmProto: HeapPtr32 = .null
    var intlLocaleProto: HeapPtr32 = .null
    var intlNumberFormatProto: HeapPtr32 = .null
    var intlDateTimeFormatProto: HeapPtr32 = .null
    var intlCollatorProto: HeapPtr32 = .null
    var intlPluralRulesProto: HeapPtr32 = .null
    var intlSegmenterProto: HeapPtr32 = .null
    var intlSegmentsProto: HeapPtr32 = .null
    var intlSegmentIterProto: HeapPtr32 = .null
    var intlListFormatProto: HeapPtr32 = .null
    var intlRelativeTimeFormatProto: HeapPtr32 = .null
    var intlDisplayNamesProto: HeapPtr32 = .null
    var errorProto: HeapPtr32 = .null
    var dateProto: HeapPtr32 = .null
    var regexpProto: HeapPtr32 = .null
    var iteratorProto: HeapPtr32 = .null
    var arrayIterProto: HeapPtr32 = .null
    var iteratorHelperProto: HeapPtr32 = .null
    var wrapForValidIteratorProto: HeapPtr32 = .null
    var stringIterProto: HeapPtr32 = .null
    var regexpStringIterProto: HeapPtr32 = .null
    var mapIterProto: HeapPtr32 = .null
    var setIterProto: HeapPtr32 = .null
    var generatorProto: HeapPtr32 = .null
    var generatorFunctionProto: HeapPtr32 = .null
    var asyncFunctionProto: HeapPtr32 = .null
    var asyncIteratorProto: HeapPtr32 = .null
    var asyncGeneratorProto: HeapPtr32 = .null
    var asyncGeneratorFunctionProto: HeapPtr32 = .null
    var throwTypeErrorFn: JSValue = .undefined
    var abstractModuleSourceCtor: JSValue = .undefined
    var defaultIteratorCtor: JSValue = .undefined
    var defaultSetValuesFn: JSValue = .undefined
    var arrayValuesFn: JSValue = .undefined
    var argumentsCalleeAccessor: HeapPtr32 = .null
    var defaultSetIterNextFn: JSValue = .undefined
    var defaultStringIterFn: JSValue = .undefined
    var defaultStringIterNextFn: JSValue = .undefined
    var defaultRegExpCtor: JSValue = .undefined
    var defaultDateCtor: JSValue = .undefined
    var defaultSetIterProtoShape: UInt32 = 0
    var defaultStringIterProtoShape: UInt32 = 0
    var errorCtors: [String: JSValue] = [:]
    var errorProtos: [String: HeapPtr32] = [:]
    var typedArraysLazyGroup: LazyPropertyGroup? = nil

    mutating func visitRoots(_ visitValue: (inout JSValue) -> Void, _ visitPtr: (inout HeapPtr32) -> Void) {
        visitPtr(&globalObject)
        if !globalLexEnv.isNull {
            visitPtr(&globalLexEnv)
        }
        visitPtr(&objectProto)
        visitPtr(&arrayProto)
        visitPtr(&stringProto)
        visitPtr(&arrayBufferProto)
        visitPtr(&sharedArrayBufferProto)
        visitPtr(&typedArrayProto)
        visitValue(&typedArraySuperCtor)
        visitPtr(&uint8ArrayProto)
        visitPtr(&int8ArrayProto)
        visitPtr(&uint8ClampedArrayProto)
        visitPtr(&int16ArrayProto)
        visitPtr(&uint16ArrayProto)
        visitPtr(&int32ArrayProto)
        visitPtr(&uint32ArrayProto)
        visitPtr(&float32ArrayProto)
        visitPtr(&float64ArrayProto)
        visitPtr(&bigInt64ArrayProto)
        visitPtr(&bigUint64ArrayProto)
        visitPtr(&dataViewProto)
        visitPtr(&functionProto)
        visitPtr(&numberProto)
        visitPtr(&booleanProto)
        visitPtr(&symbolProto)
        visitPtr(&bigintProto)
        visitPtr(&promiseProto)
        visitPtr(&mapProto)
        visitPtr(&setProto)
        visitPtr(&weakMapProto)
        visitPtr(&weakSetProto)
        visitPtr(&weakRefProto)
        visitPtr(&finalizationRegistryProto)
        visitPtr(&disposableStackProto)
        visitPtr(&asyncDisposableStackProto)
        visitPtr(&shadowRealmProto)
        visitPtr(&intlLocaleProto)
        visitPtr(&intlNumberFormatProto)
        visitPtr(&intlDateTimeFormatProto)
        visitPtr(&intlCollatorProto)
        visitPtr(&intlPluralRulesProto)
        visitPtr(&intlSegmenterProto)
        visitPtr(&intlSegmentsProto)
        visitPtr(&intlSegmentIterProto)
        visitPtr(&intlListFormatProto)
        visitPtr(&intlRelativeTimeFormatProto)
        visitPtr(&intlDisplayNamesProto)
        visitPtr(&errorProto)
        visitPtr(&dateProto)
        visitPtr(&regexpProto)
        visitPtr(&iteratorProto)
        visitPtr(&arrayIterProto)
        visitPtr(&iteratorHelperProto)
        visitPtr(&wrapForValidIteratorProto)
        visitPtr(&stringIterProto)
        visitPtr(&regexpStringIterProto)
        visitPtr(&mapIterProto)
        visitPtr(&setIterProto)
        visitPtr(&generatorProto)
        visitPtr(&generatorFunctionProto)
        visitPtr(&asyncFunctionProto)
        visitPtr(&asyncIteratorProto)
        visitPtr(&asyncGeneratorProto)
        visitPtr(&asyncGeneratorFunctionProto)
        visitValue(&throwTypeErrorFn)
        visitValue(&abstractModuleSourceCtor)
        visitValue(&defaultIteratorCtor)
        visitValue(&defaultSetValuesFn)
        visitValue(&arrayValuesFn)
        if !argumentsCalleeAccessor.isNull {
            visitPtr(&argumentsCalleeAccessor)
        }
        visitValue(&defaultSetIterNextFn)
        visitValue(&defaultStringIterFn)
        visitValue(&defaultStringIterNextFn)
        visitValue(&defaultRegExpCtor)
        visitValue(&defaultDateCtor)
        for key in errorCtors.keys {
            if var v = errorCtors[key] {
                visitValue(&v)
                errorCtors[key] = v
            }
        }
        for key in errorProtos.keys {
            if var p = errorProtos[key] {
                visitPtr(&p)
                errorProtos[key] = p
            }
        }
    }

    func prototype(for kind: RealmProtoKind) -> HeapPtr32 {
        switch kind {
        case .object: return objectProto
        case .function: return functionProto
        case .array: return arrayProto
        case .string: return stringProto
        case .number: return numberProto
        case .boolean: return booleanProto
        case .symbol: return symbolProto
        case .bigint: return bigintProto
        case .regexp: return regexpProto
        case .date: return dateProto
        case .promise: return promiseProto
        case .map: return mapProto
        case .set: return setProto
        case .weakMap: return weakMapProto
        case .weakSet: return weakSetProto
        case .weakRef: return weakRefProto
        case .finalizationRegistry: return finalizationRegistryProto
        case .disposableStack: return disposableStackProto
        case .asyncDisposableStack: return asyncDisposableStackProto
        case .shadowRealm: return shadowRealmProto
        case .arrayBuffer: return arrayBufferProto
        case .sharedArrayBuffer: return sharedArrayBufferProto
        case .dataView: return dataViewProto
        case .uint8Array: return uint8ArrayProto
        case .int8Array: return int8ArrayProto
        case .uint8ClampedArray: return uint8ClampedArrayProto
        case .int16Array: return int16ArrayProto
        case .uint16Array: return uint16ArrayProto
        case .int32Array: return int32ArrayProto
        case .uint32Array: return uint32ArrayProto
        case .float32Array: return float32ArrayProto
        case .float64Array: return float64ArrayProto
        case .bigInt64Array: return bigInt64ArrayProto
        case .bigUint64Array: return bigUint64ArrayProto
        case .error: return errorProto
        case .typeError: return errorProtos["TypeError"] ?? errorProto
        case .rangeError: return errorProtos["RangeError"] ?? errorProto
        case .syntaxError: return errorProtos["SyntaxError"] ?? errorProto
        case .referenceError: return errorProtos["ReferenceError"] ?? errorProto
        case .uriError: return errorProtos["URIError"] ?? errorProto
        case .evalError: return errorProtos["EvalError"] ?? errorProto
        case .aggregateError: return errorProtos["AggregateError"] ?? errorProto
        case .suppressedError: return errorProtos["SuppressedError"] ?? errorProto
        case .iterator: return iteratorProto
        case .generatorFunction: return generatorFunctionProto
        case .asyncFunction: return asyncFunctionProto
        case .asyncGeneratorFunction: return asyncGeneratorFunctionProto
        }
    }
}

extension JSVM {
    /// Snapshot the currently active realm's intrinsic fields into a `JSRealmState`.
    func captureActiveRealmState() -> JSRealmState {
        var r = JSRealmState(realmId: activeRealmId)
        r.globalObject = globalObject
        r.globalLexEnv = globalLexEnv
        r.globalLexAtoms = globalLexAtoms
        r.globalLexConsts = globalLexConsts
        r.globalLexTDZ = globalLexTDZ
        r.globalVarAtoms = globalVarAtoms
        r.objectProto = objectProto
        r.arrayProto = arrayProto
        r.stringProto = stringProto
        r.arrayBufferProto = arrayBufferProto
        r.sharedArrayBufferProto = sharedArrayBufferProto
        r.typedArrayProto = typedArrayProto
        r.typedArraySuperCtor = typedArraySuperCtor
        r.uint8ArrayProto = uint8ArrayProto
        r.int8ArrayProto = int8ArrayProto
        r.uint8ClampedArrayProto = uint8ClampedArrayProto
        r.int16ArrayProto = int16ArrayProto
        r.uint16ArrayProto = uint16ArrayProto
        r.int32ArrayProto = int32ArrayProto
        r.uint32ArrayProto = uint32ArrayProto
        r.float32ArrayProto = float32ArrayProto
        r.float64ArrayProto = float64ArrayProto
        r.bigInt64ArrayProto = bigInt64ArrayProto
        r.bigUint64ArrayProto = bigUint64ArrayProto
        r.dataViewProto = dataViewProto
        r.functionProto = functionProto
        r.numberProto = numberProto
        r.booleanProto = booleanProto
        r.symbolProto = symbolProto
        r.bigintProto = bigintProto
        r.promiseProto = promiseProto
        r.mapProto = mapProto
        r.setProto = setProto
        r.weakMapProto = weakMapProto
        r.weakSetProto = weakSetProto
        r.weakRefProto = weakRefProto
        r.finalizationRegistryProto = finalizationRegistryProto
        r.disposableStackProto = disposableStackProto
        r.asyncDisposableStackProto = asyncDisposableStackProto
        r.shadowRealmProto = shadowRealmProto
        r.intlLocaleProto = intlLocaleProto
        r.intlNumberFormatProto = intlNumberFormatProto
        r.intlDateTimeFormatProto = intlDateTimeFormatProto
        r.intlCollatorProto = intlCollatorProto
        r.intlPluralRulesProto = intlPluralRulesProto
        r.intlSegmenterProto = intlSegmenterProto
        r.intlSegmentsProto = intlSegmentsProto
        r.intlSegmentIterProto = intlSegmentIterProto
        r.intlListFormatProto = intlListFormatProto
        r.intlRelativeTimeFormatProto = intlRelativeTimeFormatProto
        r.intlDisplayNamesProto = intlDisplayNamesProto
        r.errorProto = errorProto
        r.dateProto = dateProto
        r.regexpProto = regexpProto
        r.iteratorProto = iteratorProto
        r.arrayIterProto = arrayIterProto
        r.iteratorHelperProto = iteratorHelperProto
        r.wrapForValidIteratorProto = wrapForValidIteratorProto
        r.stringIterProto = stringIterProto
        r.regexpStringIterProto = regexpStringIterProto
        r.mapIterProto = mapIterProto
        r.setIterProto = setIterProto
        r.generatorProto = generatorProto
        r.generatorFunctionProto = generatorFunctionProto
        r.asyncFunctionProto = asyncFunctionProto
        r.asyncIteratorProto = asyncIteratorProto
        r.asyncGeneratorProto = asyncGeneratorProto
        r.asyncGeneratorFunctionProto = asyncGeneratorFunctionProto
        r.throwTypeErrorFn = throwTypeErrorFn
        r.abstractModuleSourceCtor = abstractModuleSourceCtor
        r.defaultIteratorCtor = defaultIteratorCtor
        r.defaultSetValuesFn = defaultSetValuesFn
        r.arrayValuesFn = arrayValuesFn
        r.argumentsCalleeAccessor = argumentsCalleeAccessor
        r.defaultSetIterNextFn = defaultSetIterNextFn
        r.defaultStringIterFn = defaultStringIterFn
        r.defaultStringIterNextFn = defaultStringIterNextFn
        r.defaultRegExpCtor = defaultRegExpCtor
        r.defaultDateCtor = defaultDateCtor
        r.defaultSetIterProtoShape = defaultSetIterProtoShape
        r.defaultStringIterProtoShape = defaultStringIterProtoShape
        r.errorCtors = errorCtors
        r.errorProtos = errorProtos
        r.typedArraysLazyGroup = activeRealmTypedArraysGroup
        return r
    }

    /// Restore a saved `JSRealmState` as the active realm on this `JSVM`.
    func applyRealmState(_ r: JSRealmState) {
        activeRealmId = r.realmId
        globalObject = r.globalObject
        globalLexEnv = r.globalLexEnv
        globalLexAtoms = r.globalLexAtoms
        globalLexConsts = r.globalLexConsts
        globalLexTDZ = r.globalLexTDZ
        globalVarAtoms = r.globalVarAtoms
        objectProto = r.objectProto
        arrayProto = r.arrayProto
        stringProto = r.stringProto
        arrayBufferProto = r.arrayBufferProto
        sharedArrayBufferProto = r.sharedArrayBufferProto
        typedArrayProto = r.typedArrayProto
        typedArraySuperCtor = r.typedArraySuperCtor
        uint8ArrayProto = r.uint8ArrayProto
        int8ArrayProto = r.int8ArrayProto
        uint8ClampedArrayProto = r.uint8ClampedArrayProto
        int16ArrayProto = r.int16ArrayProto
        uint16ArrayProto = r.uint16ArrayProto
        int32ArrayProto = r.int32ArrayProto
        uint32ArrayProto = r.uint32ArrayProto
        float32ArrayProto = r.float32ArrayProto
        float64ArrayProto = r.float64ArrayProto
        bigInt64ArrayProto = r.bigInt64ArrayProto
        bigUint64ArrayProto = r.bigUint64ArrayProto
        dataViewProto = r.dataViewProto
        functionProto = r.functionProto
        numberProto = r.numberProto
        booleanProto = r.booleanProto
        symbolProto = r.symbolProto
        bigintProto = r.bigintProto
        promiseProto = r.promiseProto
        mapProto = r.mapProto
        setProto = r.setProto
        weakMapProto = r.weakMapProto
        weakSetProto = r.weakSetProto
        weakRefProto = r.weakRefProto
        finalizationRegistryProto = r.finalizationRegistryProto
        disposableStackProto = r.disposableStackProto
        asyncDisposableStackProto = r.asyncDisposableStackProto
        shadowRealmProto = r.shadowRealmProto
        intlLocaleProto = r.intlLocaleProto
        intlNumberFormatProto = r.intlNumberFormatProto
        intlDateTimeFormatProto = r.intlDateTimeFormatProto
        intlCollatorProto = r.intlCollatorProto
        intlPluralRulesProto = r.intlPluralRulesProto
        intlSegmenterProto = r.intlSegmenterProto
        intlSegmentsProto = r.intlSegmentsProto
        intlSegmentIterProto = r.intlSegmentIterProto
        intlListFormatProto = r.intlListFormatProto
        intlRelativeTimeFormatProto = r.intlRelativeTimeFormatProto
        intlDisplayNamesProto = r.intlDisplayNamesProto
        errorProto = r.errorProto
        dateProto = r.dateProto
        regexpProto = r.regexpProto
        iteratorProto = r.iteratorProto
        arrayIterProto = r.arrayIterProto
        iteratorHelperProto = r.iteratorHelperProto
        wrapForValidIteratorProto = r.wrapForValidIteratorProto
        stringIterProto = r.stringIterProto
        regexpStringIterProto = r.regexpStringIterProto
        mapIterProto = r.mapIterProto
        setIterProto = r.setIterProto
        generatorProto = r.generatorProto
        generatorFunctionProto = r.generatorFunctionProto
        asyncFunctionProto = r.asyncFunctionProto
        asyncIteratorProto = r.asyncIteratorProto
        asyncGeneratorProto = r.asyncGeneratorProto
        asyncGeneratorFunctionProto = r.asyncGeneratorFunctionProto
        throwTypeErrorFn = r.throwTypeErrorFn
        abstractModuleSourceCtor = r.abstractModuleSourceCtor
        defaultIteratorCtor = r.defaultIteratorCtor
        defaultSetValuesFn = r.defaultSetValuesFn
        arrayValuesFn = r.arrayValuesFn
        argumentsCalleeAccessor = r.argumentsCalleeAccessor
        defaultSetIterNextFn = r.defaultSetIterNextFn
        defaultStringIterFn = r.defaultStringIterFn
        defaultStringIterNextFn = r.defaultStringIterNextFn
        defaultRegExpCtor = r.defaultRegExpCtor
        defaultDateCtor = r.defaultDateCtor
        defaultSetIterProtoShape = r.defaultSetIterProtoShape
        defaultStringIterProtoShape = r.defaultStringIterProtoShape
        errorCtors = r.errorCtors
        errorProtos = r.errorProtos
        activeRealmTypedArraysGroup = r.typedArraysLazyGroup
        statePtr.pointee.globalObj = globalObject.raw
        statePtr.pointee.objectProto = objectProto.raw
        statePtr.pointee.arrayProto = arrayProto.raw
        statePtr.pointee.functionProto = functionProto.raw
        statePtr.pointee.stringProto = stringProto.raw
        statePtr.pointee.numberProto = numberProto.raw
        statePtr.pointee.dataViewProto = dataViewProto.raw
        statePtr.pointee.arrayBufferProto = arrayBufferProto.raw
        statePtr.pointee.sharedArrayBufferProto = sharedArrayBufferProto.raw
        cStateDirty = true
        statePtr.pointee.dateProto = dateProto.raw
        statePtr.pointee.dateCtor = defaultDateCtor.raw
        statePtr.pointee.promiseProto = promiseProto.raw
        statePtr.pointee.promiseCtor = (activeRealmId == 0 && !defaultPromiseCtor.isUndefined) ? defaultPromiseCtor.raw : 0
        statePtr.pointee.regexpProto = regexpProto.raw
        statePtr.pointee.regExpShapeId = regExpShapeId
        statePtr.pointee.arrayIterProto = arrayIterProto.raw
        statePtr.pointee.padFast = activeRealmId + 1
        statePtr.pointee.picEpoch &+= 1
        syncArgumentsStateToC()
        syncRealmFunctionProtosToC()
    }

    func syncRealmFunctionProtosToC() {
        let count = realms.count
        guard count > 0 else {
            statePtr.pointee.allFunctionProtoCount = 0
            return
        }
        if count > allFunctionProtosCap {
            allFunctionProtosBuf?.deallocate()
            let newCap = max(count, 8)
            allFunctionProtosBuf = .allocate(capacity: newCap)
            allFunctionProtosCap = newCap
        }
        if let buf = allFunctionProtosBuf {
            for i in 0..<count {
                buf[i] = (UInt32(i) == activeRealmId) ? functionProto.raw : realms[i].functionProto.raw
            }
            statePtr.pointee.allFunctionProtos = buf
            statePtr.pointee.allFunctionProtoCount = UInt32(count)
        }
    }

    func switchActiveRealm(to realmId: UInt32) {
        guard realmId != activeRealmId else { return }
        let curIdx = Int(activeRealmId)
        let dstIdx = Int(realmId)
        guard dstIdx >= 0 && dstIdx < realms.count else { return }
        if curIdx >= 0 && curIdx < realms.count {
            realms[curIdx] = captureActiveRealmState()
        }
        applyRealmState(realms[dstIdx])
    }

    /// Execute `body` with `realmId` temporarily set as the active realm, restoring the previous realm on exit.
    public func withRealm<T>(_ realmId: UInt32, _ body: () throws -> T) throws -> T {
        try withBoundary {
            let prev = activeRealmId
            if realmId != prev {
                switchActiveRealm(to: realmId)
            }
            defer {
                if realmId != prev {
                    switchActiveRealm(to: prev)
                }
            }
            return try body()
        }
    }

    /// Create a fresh lightweight ECMAScript Realm sharing this VM's `HeapCage` and GC.
    /// Returns `(realmId, globalObject)` while leaving the caller's active realm unchanged.
    public func createRealm() throws -> (realmId: UInt32, global: JSValue) {
        try withBoundary {
            if realms.isEmpty {
                realms.append(captureActiveRealmState())
            } else {
                realms[Int(activeRealmId)] = captureActiveRealmState()
            }
            let prevRealm = activeRealmId
            let newId = UInt32(realms.count)
            // Append placeholder slot so activeRealmId is valid during installBuiltins()
            realms.append(JSRealmState(realmId: newId))
            activeRealmId = newId
            statePtr.pointee.padFast = newId + 1

            do {
                // Allocate fresh intrinsic prototypes & global object in old gen
                self.objectProto = try allocObjectCell(inlineCap: 12, proto: .null, oldGen: true)
                self.arrayProto = try allocObjectCell(inlineCap: 24, proto: self.objectProto, oldGen: true)
                self.stringProto = try allocObjectCell(inlineCap: 24, proto: self.objectProto, oldGen: true)
                self.arrayBufferProto = try allocObjectCell(inlineCap: 16, proto: self.objectProto, oldGen: true)
                self.sharedArrayBufferProto = try allocObjectCell(inlineCap: 12, proto: self.objectProto, oldGen: true)
                self.typedArrayProto = try allocObjectCell(inlineCap: 40, proto: self.objectProto, oldGen: true)
                self.uint8ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.int8ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.uint8ClampedArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.int16ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.uint16ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.int32ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.uint32ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.float32ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.float64ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.bigInt64ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.bigUint64ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
                self.dataViewProto = try allocObjectCell(inlineCap: 24, proto: self.objectProto, oldGen: true)
                self.functionProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.numberProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.booleanProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.symbolProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.bigintProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.promiseProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.mapProto = try allocObjectCell(inlineCap: 12, proto: self.objectProto, oldGen: true)
                self.setProto = try allocObjectCell(inlineCap: 12, proto: self.objectProto, oldGen: true)
                self.weakMapProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.weakSetProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.errorProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
                self.dateProto = try allocObjectCell(inlineCap: 16, proto: self.objectProto, oldGen: true)
                self.regexpProto = try allocObjectCell(inlineCap: 24, proto: self.objectProto, oldGen: true)
                heap.rawPtr(self.regexpProto).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_PROTO_HOLDER)
                self.iteratorProto = try allocObjectCell(inlineCap: 24, proto: self.objectProto, oldGen: true)
                self.arrayIterProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
                self.iteratorHelperProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
                self.wrapForValidIteratorProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
                self.stringIterProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
                self.regexpStringIterProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
                self.generatorProto = try allocObjectCell(inlineCap: 8, proto: self.iteratorProto, oldGen: true)
                self.generatorFunctionProto = try allocObjectCell(inlineCap: 4, proto: self.functionProto, oldGen: true)
                self.asyncFunctionProto = try allocObjectCell(inlineCap: 4, proto: self.functionProto, oldGen: true)
                self.asyncIteratorProto = try allocObjectCell(inlineCap: 4, proto: self.objectProto, oldGen: true)
                self.asyncGeneratorProto = try allocObjectCell(inlineCap: 8, proto: self.asyncIteratorProto, oldGen: true)
                self.asyncGeneratorFunctionProto = try allocObjectCell(inlineCap: 4, proto: self.functionProto, oldGen: true)
                self.globalObject = try allocObjectCell(inlineCap: 96, proto: self.objectProto, oldGen: true)
                self.globalLexEnv = .null
                self.globalLexAtoms = []
                self.globalLexConsts = []
                self.globalLexTDZ = []
                self.globalVarAtoms = []
                self.errorCtors = [:]
                self.errorProtos = [:]
                self.throwTypeErrorFn = .undefined
                self.abstractModuleSourceCtor = .undefined
                self.typedArraySuperCtor = .undefined
                self.defaultIteratorCtor = .undefined
                self.defaultSetValuesFn = .undefined
                self.arrayValuesFn = .undefined
                self.argumentsCalleeAccessor = .null
                self.defaultSetIterNextFn = .undefined
                self.defaultStringIterFn = .undefined
                self.defaultStringIterNextFn = .undefined
                self.defaultRegExpCtor = .undefined
                self.defaultSetIterProtoShape = 0
                self.defaultStringIterProtoShape = 0
                self.weakRefProto = .null
                self.finalizationRegistryProto = .null
                self.disposableStackProto = .null
                self.asyncDisposableStackProto = .null
                self.shadowRealmProto = .null
                self.intlLocaleProto = .null
                self.intlNumberFormatProto = .null
                self.intlDateTimeFormatProto = .null
                self.intlCollatorProto = .null
                self.intlPluralRulesProto = .null
                self.intlSegmenterProto = .null
                self.intlSegmentsProto = .null
                self.intlSegmentIterProto = .null
                self.intlListFormatProto = .null
                self.intlRelativeTimeFormatProto = .null
                self.intlDisplayNamesProto = .null
                self.mapIterProto = .null
                self.setIterProto = .null
                self.activeRealmTypedArraysGroup = nil

                self.statePtr.pointee.globalObj = self.globalObject.raw
                self.statePtr.pointee.objectProto = self.objectProto.raw
                self.statePtr.pointee.arrayProto = self.arrayProto.raw
                self.statePtr.pointee.stringProto = self.stringProto.raw
                self.statePtr.pointee.numberProto = self.numberProto.raw
                self.statePtr.pointee.arrayIterProto = self.arrayIterProto.raw
                self.statePtr.pointee.picEpoch &+= 1
                self.syncArgumentsStateToC()

                try installBuiltins()
                if let hook = self.onRealmCreated {
                    try hook(self)
                }
            } catch {
                realms.removeLast()
                applyRealmState(realms[Int(prevRealm)])
                throw error
            }

            let newGlobal = JSValue.object(self.globalObject)
            let gIdx = pushTempRoot(newGlobal)
            defer { popTempRoots(to: gIdx) }
            realms[Int(newId)] = captureActiveRealmState()
            applyRealmState(realms[Int(prevRealm)])
            return (newId, tempRoot(at: gIdx))
        }
    }

    /// Tag a native constructor with its intrinsic `RealmProtoKind` for cross-realm `GetPrototypeFromConstructor`.
    public func registerCtorProtoKind(_ ctorVal: JSValue, kind: RealmProtoKind) {
        if ctorVal.isObject, let ptr = ctorVal.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
                nativeCtorProtoKind[hdr.extra] = kind
            }
        }
    }

    /// Set a native function's internal `[[Prototype]]` (e.g. `AsyncFunction -> Function`).
    public func setNativeFunctionProto(_ fnVal: JSValue, proto: JSValue) {
        if fnVal.isObject, let ptr = fnVal.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
                setNativeFnCustomProto(hdr.extra, proto)
            }
        }
    }

    static let standardCtorProtoKinds: [String: RealmProtoKind] = [
        "Object": .object,
        "Function": .function,
        "Array": .array,
        "String": .string,
        "Number": .number,
        "Boolean": .boolean,
        "Symbol": .symbol,
        "BigInt": .bigint,
        "RegExp": .regexp,
        "Date": .date,
        "Promise": .promise,
        "Map": .map,
        "Set": .set,
        "WeakMap": .weakMap,
        "WeakSet": .weakSet,
        "WeakRef": .weakRef,
        "FinalizationRegistry": .finalizationRegistry,
        "DisposableStack": .disposableStack,
        "AsyncDisposableStack": .asyncDisposableStack,
        "ShadowRealm": .shadowRealm,
        "ArrayBuffer": .arrayBuffer,
        "SharedArrayBuffer": .sharedArrayBuffer,
        "DataView": .dataView,
        "Uint8Array": .uint8Array,
        "Int8Array": .int8Array,
        "Uint8ClampedArray": .uint8ClampedArray,
        "Int16Array": .int16Array,
        "Uint16Array": .uint16Array,
        "Int32Array": .int32Array,
        "Uint32Array": .uint32Array,
        "Float32Array": .float32Array,
        "Float64Array": .float64Array,
        "BigInt64Array": .bigInt64Array,
        "BigUint64Array": .bigUint64Array,
        "Error": .error,
        "TypeError": .typeError,
        "RangeError": .rangeError,
        "SyntaxError": .syntaxError,
        "ReferenceError": .referenceError,
        "URIError": .uriError,
        "EvalError": .evalError,
        "AggregateError": .aggregateError,
        "SuppressedError": .suppressedError,
        "Iterator": .iterator,
    ]

    /// Record `RealmProtoKind` for every eager standard constructor on the currently active realm's `globalObject`.
    /// Lazy constructors are tagged automatically inside `defineBuiltin` when their group materializes.
    func registerActiveRealmCtorProtoKinds() {
        let g = JSValue.object(globalObject)
        let gShape = heap.rawPtr(globalObject).load(as: ChCellHeader.self).extra
        for (name, kind) in Self.standardCtorProtoKinds {
            let atom = internAtom(name)
            if shapes.lookupSlot(shapeId: gShape, atomId: atom) != nil {
                let v = getProperty(g, atomId: atom)
                registerCtorProtoKind(v, kind: kind)
            }
        }
    }

    /// ES 7.3.25 GetFunctionRealm(obj)
    func getFunctionRealm(_ fnVal: JSValue) throws -> UInt32 {
        var cur = fnVal
        var depth = 0
        while depth < 64 {
            depth += 1
            if cur.isClosure, let ptr = cur.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                return funcRealmId(Int(hdr.extra))
            }
            if cur.isObject, let ptr = cur.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                let kind = UInt32(hdr.kind)
                if kind == CH_CELL_PROXY {
                    let cell = heap.rawPtr(ptr).load(as: ChProxyCell.self)
                    if cell.handler == 0 {
                        throw VMError.jsException("TypeError: Cannot perform 'GetFunctionRealm' on a proxy that has been revoked")
                    }
                    let tPtr = HeapPtr32(unchecked: cell.target)
                    let tHdr = heap.rawPtr(tPtr).load(as: ChCellHeader.self)
                    cur = UInt32(tHdr.kind) == CH_CELL_CLOSURE ? .closure(tPtr) : .object(tPtr)
                    continue
                }
                if kind == CH_CELL_NATIVE_FN {
                    if let target = boundTargetFunction(ptr) {
                        cur = target
                        continue
                    }
                    return nativeFnRealm[hdr.extra] ?? 0
                }
            }
            return activeRealmId
        }
        return activeRealmId
    }

    func realmPrototype(realmId: UInt32, kind: RealmProtoKind) -> HeapPtr32 {
        if realmId == activeRealmId || realms.isEmpty {
            return captureActiveRealmState().prototype(for: kind)
        }
        let idx = Int(realmId)
        guard idx >= 0 && idx < realms.count else {
            return captureActiveRealmState().prototype(for: kind)
        }
        return realms[idx].prototype(for: kind)
    }

    /// Returns the intrinsic prototype for `kind` in `realmId`, materializing its lazy built-in
    /// group first if that realm has not touched it yet (e.g. cross-realm `Reflect.construct`).
    func ensureRealmPrototype(realmId: UInt32, kind: RealmProtoKind) throws -> HeapPtr32 {
        func hasRealProto() -> HeapPtr32? {
            if kind == .suppressedError {
                let ptr = (realmId == activeRealmId || realms.isEmpty)
                    ? errorProtos["SuppressedError"]
                    : (Int(realmId) < realms.count ? realms[Int(realmId)].errorProtos["SuppressedError"] : nil)
                if let ptr, !ptr.isNull { return ptr }
                return nil
            }
            let p = realmPrototype(realmId: realmId, kind: kind)
            return p.isNull ? nil : p
        }
        if let existing = hasRealProto() { return existing }

        let targetGlobalPtr: HeapPtr32
        if realmId == activeRealmId || realms.isEmpty {
            targetGlobalPtr = globalObject
        } else {
            let idx = Int(realmId)
            guard idx >= 0 && idx < realms.count else { return realmPrototype(realmId: realmId, kind: kind) }
            targetGlobalPtr = realms[idx].globalObject
        }
        guard !targetGlobalPtr.isNull else { return realmPrototype(realmId: realmId, kind: kind) }

        let targetGlobalIdx = pushTempRoot(.object(targetGlobalPtr))
        defer { popTempRoots(to: targetGlobalIdx) }

        let lazyGlobalKey: String? = switch kind {
        case .bigint: "BigInt"
        case .weakRef: "WeakRef"
        case .finalizationRegistry: "FinalizationRegistry"
        case .disposableStack: "DisposableStack"
        case .asyncDisposableStack: "AsyncDisposableStack"
        case .suppressedError: "SuppressedError"
        case .shadowRealm: "ShadowRealm"
        case .iterator: "Iterator"
        case .arrayBuffer, .sharedArrayBuffer, .dataView,
             .uint8Array, .int8Array, .uint8ClampedArray,
             .int16Array, .uint16Array, .int32Array, .uint32Array,
             .float32Array, .float64Array, .bigInt64Array, .bigUint64Array:
            "ArrayBuffer"
        default: nil
        }

        if let key = lazyGlobalKey {
            _ = try resolveLazyPropertyIfPresent(tempRoot(at: targetGlobalIdx), atomId: internAtom(key))
        }
        if let resolved = hasRealProto() { return resolved }

        // Fallback if the triggering global property was deleted before cross-realm construct:
        // materialize any remaining lazy built-in groups in `realmId`.
        let prevRealm = activeRealmId
        if realmId != prevRealm && !realms.isEmpty && Int(realmId) < realms.count {
            switchActiveRealm(to: realmId)
        }
        defer {
            if realmId != prevRealm && !realms.isEmpty && Int(prevRealm) < realms.count {
                switchActiveRealm(to: prevRealm)
            }
        }
        try materializeAllLazyBuiltinsInActiveRealm()
        return realmPrototype(realmId: realmId, kind: kind)
    }

    func isAnyRealmObjectProto(_ ptr: HeapPtr32) -> Bool {
        if ptr == objectProto { return true }
        for r in realms {
            if r.objectProto == ptr { return true }
        }
        return false
    }

    func isAnyRealmArrayProto(_ ptr: HeapPtr32) -> Bool {
        if ptr == arrayProto { return true }
        if realms.isEmpty { return false }
        for r in realms {
            if r.arrayProto == ptr { return true }
        }
        return false
    }

    func isAnyRealmFunctionProto(_ ptr: HeapPtr32) -> Bool {
        if ptr == functionProto { return true }
        for r in realms {
            if r.functionProto == ptr { return true }
        }
        return false
    }

    /// ES 10.1.14 GetPrototypeFromConstructor(newTarget, defaultProto) for native constructors
    /// that must resolve `newTarget.prototype` BEFORE allocating backing storage or validating views.
    /// Returns `nil` when the resolved prototype equals the active realm's default prototype.
    func resolveNewTargetPrototype(defaultProtoKind: RealmProtoKind) throws -> HeapPtr32? {
        ctorResolvedNewTargetProto = true
        let curNT = currentNewTarget
        guard !curNT.isUndefined else { return nil }
        let mark = pushTempRoot(curNT)
        defer { popTempRoots(to: mark) }
        let ntProto = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom("prototype"))
        if (ntProto.isObject || ntProto.isClosure), let np = ntProto.asPtr, !np.isNull {
            let npIdx = pushTempRoot(ntProto)
            let defaultProto = try ensureRealmPrototype(realmId: activeRealmId, kind: defaultProtoKind)
            let curNp = tempRoot(at: npIdx).asPtr!
            popTempRoots(to: npIdx)
            return curNp == defaultProto ? nil : curNp
        }
        let ntRealm = try getFunctionRealm(tempRoot(at: mark))
        let fallback = try ensureRealmPrototype(realmId: ntRealm, kind: defaultProtoKind)
        let fbIdx = pushTempRoot(.object(fallback))
        let defaultProto = try ensureRealmPrototype(realmId: activeRealmId, kind: defaultProtoKind)
        let curFb = tempRoot(at: fbIdx).asPtr!
        popTempRoots(to: fbIdx)
        return curFb == defaultProto ? nil : curFb
    }

    /// Materialize a Swift `VMError.jsException` into the currently active realm's Error object
    /// BEFORE restoring the caller's realm on cross-realm unwind.
    func materializeCrossRealmException(_ error: Error) {
        guard !hasPendingJSException else { return }
        if case VMError.jsException(let msg) = error {
            if let errVal = try? makeErrorFromExceptionMessage(msg) {
                statePtr.pointee.exception = errVal.raw
                hasPendingJSException = true
            }
        }
    }

    func nativeFnFunctionProto(id: UInt32) -> HeapPtr32 {
        guard !realms.isEmpty else { return functionProto }
        let r = nativeFnRealm[id] ?? 0
        if r == activeRealmId { return functionProto }
        let idx = Int(r)
        return (idx >= 0 && idx < realms.count) ? realms[idx].functionProto : functionProto
    }
}
