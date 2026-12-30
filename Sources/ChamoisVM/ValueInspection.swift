import CChamoisABI
import ChamoisCore

// What a value is, for `util.inspect` and `console` (`LLP 0007#text-of-values`). These functions run no script code, except
// where the comment says so. They take the index of a temp root, because a GC can move the value.

/// The kind of an object, from its internal state. The prototype and the properties of the object do not change it.
@_spi(ChamoisInternal)
public enum InspectedKind: Equatable {
    case plain, arguments, function, array, regExp, date, error, promise, moduleNamespace, proxy
    case map, set, weakMap, weakSet, mapIterator, setIterator
    case typedArray(name: String), arrayBuffer, sharedArrayBuffer, dataView
    /// An object with a primitive value: `new Number(1)`, `Object(1n)`.
    case boxed(name: String)
    /// An object of the host.
    case host
}

/// An object of the Web globals. The other properties are getters of its prototype.
@_spi(ChamoisInternal)
public enum InspectedHostObject {
    case url, response, request, textDecoder, textEncoder
    case searchParams([(name: String, value: String)])
    case headers([(name: String, value: String)])
}

/// A Swift object behind a JavaScript object with a text of its own. The class does not need to be in this module.
@_spi(ChamoisInternal)
public protocol InspectableHostObject: AnyObject {
    var inspectedHostObject: InspectedHostObject { get }
}

@_spi(ChamoisInternal)
public struct InspectedKey {
    public let atom: UInt32
    /// The name, or the description of a symbol, as WTF-8.
    public let text: [UInt8]
    public let isSymbol: Bool

    public init(atom: UInt32, text: [UInt8], isSymbol: Bool) {
        (self.atom, self.text, self.isSymbol) = (atom, text, isSymbol)
    }
}

@_spi(ChamoisInternal)
public enum InspectedProperty {
    case data(JSValue, isEnumerable: Bool)
    case accessor(get: JSValue, set: JSValue, isEnumerable: Bool)

    public var isEnumerable: Bool {
        switch self {
        case .data(_, let isEnumerable), .accessor(_, _, let isEnumerable): return isEnumerable
        }
    }
}

extension JSVM {
    // The internal properties of the iterators of Map and Set
    static let collectionIteratorTargetAtomName = "\(JSVM.internalPrefix)collIterTgt"
    static let collectionIteratorOrderAtomName = "\(JSVM.internalPrefix)collIterIdx"
    static let collectionIteratorOrderHighAtomName = "\(JSVM.internalPrefix)collIterIdxHigh"
    static let mapIteratorKindAtomName = "\(JSVM.internalPrefix)collMapIterKind"
    static let setIteratorKindAtomName = "\(JSVM.internalPrefix)collSetIterKind"
}

@_spi(ChamoisInternal)
extension JSVM {
    // MARK: Kinds

    public func inspectedKind(of value: JSValue) -> InspectedKind {
        syncFromC()
        if value.isClosure { return .function }
        guard value.isObject, let ptr = value.asPtr, !ptr.isNull else { return .plain }
        // These are plain objects of the VM, but script code sees a function and an array.
        if ptr == functionProto { return .function }
        if ptr == arrayProto { return .array }
        let header = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        switch UInt32(header.kind) {
        case CH_CELL_ARRAY: return .array
        case CH_CELL_NATIVE_FN: return .function
        case CH_CELL_PROXY: return .proxy
        case CH_CELL_TYPED_ARRAY: return .typedArray(name: typedArrayTypeName(UInt32(header.aux)))
        case CH_CELL_ARRAY_BUFFER: return (header.aux & UInt16(CH_AB_AUX_SHARED)) != 0 ? .sharedArrayBuffer : .arrayBuffer
        case CH_CELL_DATA_VIEW: return .dataView
        case CH_CELL_OBJECT: break
        default: return .host
        }
        if (header.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 { return .arguments }
        func has(_ atom: UInt32) -> Bool { shapes.lookupSlot(shapeId: header.extra, atomId: atom) != nil }
        if let id = collectionIdOf(value) {
            for (kind, result) in [
                (CH_COLL_KIND_MAP, InspectedKind.map), (CH_COLL_KIND_SET, .set), (CH_COLL_KIND_WEAKMAP, .weakMap), (CH_COLL_KIND_WEAKSET, .weakSet),
            ] where collectionTable(id, kind: kind) != nil {
                return result
            }
            return .plain
        }
        if isRegExpObject(value) { return .regExp }
        if has(atom(.dateValue)) { return .date }
        if has(atom(.errorData)), hasErrorDataSlot(value) { return .error }
        if has(internAtom(JSVM.promiseStateAtomName)) { return .promise }
        if has(internAtom(JSVM.collectionIteratorTargetAtomName)) {
            return has(internAtom(JSVM.mapIteratorKindAtomName)) ? .mapIterator : .setIterator
        }
        if has(atom(.primitiveValue)), let primitive = readOwnInternalSlot(value, atomId: atom(.primitiveValue)) {
            if primitive.isNumber { return .boxed(name: "Number") }
            if primitive.isBool { return .boxed(name: "Boolean") }
            if isSymbolValue(primitive) { return .boxed(name: "Symbol") }
            if isBigIntValue(primitive) { return .boxed(name: "BigInt") }
            if primitive.isString { return .boxed(name: "String") }
        }
        if heap.rawPtr(ptr).load(as: ChObjectCell.self).proto == 0, has(atom(.toStringTag)),
           shapes.attrs(of: header.extra, atomId: atom(.toStringTag)).isEmpty, (header.flags & UInt8(CH_FLAG_NON_EXTENSIBLE)) != 0 {
            return .moduleNamespace
        }
        return .plain
    }

    private func typedArrayTypeName(_ type: UInt32) -> String {
        switch type {
        case CH_TA_INT8: return "Int8Array"
        case CH_TA_UINT8: return "Uint8Array"
        case CH_TA_UINT8_CLAMPED: return "Uint8ClampedArray"
        case CH_TA_INT16: return "Int16Array"
        case CH_TA_UINT16: return "Uint16Array"
        case CH_TA_INT32: return "Int32Array"
        case CH_TA_UINT32: return "Uint32Array"
        case CH_TA_FLOAT32: return "Float32Array"
        case CH_TA_FLOAT64: return "Float64Array"
        case CH_TA_BIGINT64: return "BigInt64Array"
        default: return "BigUint64Array"
        }
    }

    public func inspectedHostObject(_ value: JSValue) -> InspectedHostObject? {
        (unwrapHostObject(value, as: AnyObject.self) as? any InspectableHostObject)?.inspectedHostObject
    }

    /// The kind of a function of script code. Functions of the host are normal functions.
    public func inspectedFunctionKind(of value: JSValue) -> (isClass: Bool, isGenerator: Bool, isAsync: Bool) {
        syncFromC()
        guard value.isClosure, let ptr = value.asPtr, !ptr.isNull else { return (false, false, false) }
        let header = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        let isClass = (header.flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0
        guard let (module, localId) = resolveFunctionOrigin(header.extra), localId >= 0, localId < module.functionCount else {
            return (isClass, false, false)
        }
        let kind = module.functionGeneratorKind(localId: localId)
        return (isClass, kind == 1 || kind == 2, kind == 2 || kind == 3)
    }

    /// The target and the handler of a proxy. Both are null when the proxy is revoked.
    public func inspectedProxy(_ value: JSValue) -> (target: JSValue, handler: JSValue)? {
        syncFromC()
        guard isProxyValue(value), let ptr = value.asPtr else { return nil }
        let proxy = heap.rawPtr(ptr).load(as: ChProxyCell.self)
        guard proxy.target != 0, proxy.handler != 0 else { return (.null, .null) }
        func wrap(_ offset: UInt32) -> JSValue {
            let ptr = HeapPtr32(unchecked: offset)
            return UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_CLOSURE ? .closure(ptr) : .object(ptr)
        }
        return (wrap(proxy.target), wrap(proxy.handler))
    }

    /// The name of the constructor of a prototype object that this VM made at its start.
    public func builtinPrototypeName(_ value: JSValue) -> String? {
        guard value.isObject || value.isClosure, let ptr = value.asPtr else { return nil }
        if ptr == objectProto { return "Object" }
        if ptr == arrayProto { return "Array" }
        if ptr == functionProto { return "Function" }
        if ptr == errorProto { return "Error" }
        if ptr == mapProto { return "Map" }
        if ptr == setProto { return "Set" }
        if ptr == promiseProto { return "Promise" }
        for (name, proto) in errorProtos where proto == ptr { return name }
        return nil
    }

    /// Is the prototype of `Error` on the prototype chain of the value?
    public func inheritsFromError(_ value: JSValue) -> Bool {
        var current = getPrototypeOfValue(value)
        for _ in 0..<1000 {
            guard let ptr = current.asPtr, current.isObject || current.isClosure else { return false }
            if ptr == errorProto { return true }
            if isProxyValue(current) { return false }
            current = getPrototypeOfValue(current)
        }
        return false
    }

    // MARK: Properties

    /// The keys of the own properties: the names, then the symbols. For arrays and typed arrays, the indexes are not in the
    /// list. Without `showHidden`, only the keys of enumerable properties.
    public func inspectedKeys(at root: Int, showHidden: Bool) throws -> [InspectedKey] {
        syncFromC()
        defer { syncToC() }
        let mark = pushTempRoot(namedPropertyHolder(of: tempRoot(at: root)) ?? .undefined)
        defer { popTempRoots(to: mark) }
        let isIndexed = isArrayValue(tempRoot(at: root)) || isTypedArrayCell(tempRoot(at: root))
        var keys: [InspectedKey] = []
        if isIndexed, showHidden, isArrayValue(tempRoot(at: root)) {
            keys.append(InspectedKey(atom: atom(.length), text: Array("length".utf8), isSymbol: false))
        }
        if !isIndexed || !tempRoot(at: mark).isUndefined {
            let names = pushTempRoot(try ownPropertyNamesArray(tempRoot(at: isIndexed ? mark : root), onlyEnumerable: !showHidden))
            for i in 0..<getArrayLikeLength(tempRoot(at: names)) {
                let name = getIndexedElement(tempRoot(at: names), index: i)
                let text = readStringBytes(name).map(Array.init) ?? []
                let atom = internAtom(try toPropertyKey(name))
                if isIndexed, Self.isCanonicalArrayIndex(atomName(atom)) || atom == self.atom(.length) { continue }
                keys.append(InspectedKey(atom: atom, text: text, isSymbol: false))
            }
        }
        let symbols = pushTempRoot(try ownPropertySymbolsArray(tempRoot(at: root)))
        for i in 0..<getArrayLikeLength(tempRoot(at: symbols)) {
            let symbol = getIndexedElement(tempRoot(at: symbols), index: i)
            guard let atom = symbolAtomId(symbol) else { continue }
            let text = Array((symbolDescription(symbol) ?? "").utf8)
            if showHidden || getOwnPropertyAttrs(tempRoot(at: root), key: atomName(atom))?.contains(.enumerable) == true {
                keys.append(InspectedKey(atom: atom, text: text, isSymbol: true))
            }
        }
        return keys
    }

    private func isTypedArrayCell(_ value: JSValue) -> Bool {
        guard value.isObject, let ptr = value.asPtr, !ptr.isNull else { return false }
        return UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_TYPED_ARRAY
    }

    /// The object that has the named properties of an array or a typed array.
    private func namedPropertyHolder(of value: JSValue) -> JSValue? {
        guard value.isObject, let ptr = value.asPtr, !ptr.isNull else { return nil }
        if isArrayValue(value) { return readArrayExpando(ptr) }
        return isTypedArrayCell(value) ? arrayExpandos[ptr.raw] : nil
    }

    /// An own property. This does not call getters and makes no proxy traps run.
    public func inspectedProperty(at root: Int, atom: UInt32) throws -> InspectedProperty? {
        syncFromC()
        defer { syncToC() }
        return try getOwnPropertyDescriptorInfo(tempRoot(at: root), key: atomName(atom)).map(Self.inspected)
    }

    private static func inspected(_ info: OwnPropertyInfo) -> InspectedProperty {
        switch info {
        case .data(let value, let attrs): return .data(value, isEnumerable: attrs.contains(.enumerable))
        case .accessor(let get, let set, let attrs): return .accessor(get: get, set: set, isEnumerable: attrs.contains(.enumerable))
        }
    }

    public func arrayLength(at root: Int) -> Int {
        guard isArrayValue(tempRoot(at: root)), let ptr = tempRoot(at: root).asPtr else { return 0 }
        return Int(heap.rawPtr(ptr).load(as: ChCellHeader.self).extra)
    }

    public func inspectedElement(at root: Int, index: Int) throws -> InspectedProperty? {
        syncFromC()
        defer { syncToC() }
        return try getOwnPropertyDescriptorInfo(tempRoot(at: root), key: String(index)).map(Self.inspected)
    }

    /// The first index from `start` at which the array has an element, or its length.
    public func nextElementIndex(at root: Int, from start: Int) throws -> Int {
        let length = arrayLength(at: root)
        syncFromC()
        guard start < length, let ptr = tempRoot(at: root).asPtr else { return length }
        let array = heap.rawPtr(ptr).load(as: ChArrayCell.self)
        var best = length
        if array.storage != 0 {
            let storage = heap.rawPtr(HeapPtr32(unchecked: array.storage))
            if array.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                if start < Int(storage.load(as: ChDoubleArrayCell.self).len) { return start }
            } else {
                let slots = storage.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                let count = min(length, Int(storage.load(as: ChSmallValueArrayCell.self).len))
                if start < count { best = (start..<count).first { slots[$0] != CH_SV_EMPTY } ?? length }
            }
        }
        if let expando = readArrayExpando(ptr)?.asPtr {
            for (atom, _) in shapes.orderedEntries(of: heap.rawPtr(expando).load(as: ChCellHeader.self).extra, enumerableOnly: true) {
                if let index = atomTable.parseCanonicalArrayIndex(atom), Int(index) >= start { best = min(best, Int(index)) }
            }
        }
        return best
    }

    /// `Object.keys(value)`, also with the indexes of arrays. This can run proxy traps.
    public func inspectedObjectKeys(at root: Int) throws -> [InspectedKey] {
        syncFromC()
        defer { syncToC() }
        let names = pushTempRoot(try ownPropertyNamesArray(tempRoot(at: root), onlyEnumerable: true))
        defer { popTempRoots(to: names) }
        return try (0..<getArrayLikeLength(tempRoot(at: names))).map { i in
            let name = getIndexedElement(tempRoot(at: names), index: i)
            let text = readStringBytes(name).map(Array.init) ?? []
            return InspectedKey(atom: internAtom(try toPropertyKey(name)), text: text, isSymbol: false)
        }
    }

    public var toStringTagAtom: UInt32 { atom(.toStringTag) }
    public var toPrimitiveAtom: UInt32 { internAtom(JSVM.symToPrimitive) }

    /// The atom of `Symbol.for(key)`, or nil when no code has made this symbol. Then no object has a property with it.
    public func registeredSymbolAtom(_ key: String) -> UInt32? {
        globalSymbolRegistry[UTF8Key(key)].flatMap { symbolAtomId($0) }
    }

    // MARK: Contents

    /// `String(value)` as WTF-8. This can run script code.
    public func stringText(at root: Int) throws -> [UInt8] {
        let value = tempRoot(at: root)
        if isSymbolValue(value) { return Array("Symbol(\(symbolDescription(value) ?? ""))".utf8) }
        return stringBytes(try toJSStringValue(value))
    }

    /// A string with these WTF-8 bytes.
    public func allocString(bytes: [UInt8]) throws -> JSValue {
        try bytes.withUnsafeBufferPointer { try allocStringInline(bytes: $0) }
    }

    /// The text of `Error.stack` for the running functions, with `header` as the first line.
    public func currentStackText(header: String) throws -> [UInt8] {
        let stack = LazyErrorStack(ownerPtr: HeapPtr32(unchecked: 0), header: header, frames: captureErrorStackFrames(below: nil))
        return formatLazyErrorStack(stack).bytes
    }

    /// Too little stack for a nested call.
    public var isNativeStackLow: Bool { nativeStackIsLow() }

    /// The bytes of a string as WTF-8.
    public func stringBytes(_ value: JSValue) -> [UInt8] {
        readStringBytes(value).map(Array.init) ?? []
    }

    /// The text of a RegExp, also when it has no prototype with `source` and `flags`.
    public func regExpText(at root: Int) throws -> [UInt8] {
        syncFromC()
        defer { syncToC() }
        guard case .accessor(let source, _, _)? = try getOwnPropertyDescriptorInfo(.object(regexpProto), key: "source") else { return [] }
        let text = stringBytes(try call(source, thisVal: tempRoot(at: root)))
        let flags = readOwnInternalSlot(tempRoot(at: root), atomId: internAtom(JSVM.reFlagsAtomName)) ?? .undefined
        return [0x2F] + text + [0x2F] + stringBytes(flags)
    }

    /// The value of the first data property with this key on the prototype chain, without calls of script code.
    public func inspectedDataProperty(at root: Int, atom: UInt32) throws -> JSValue? {
        let mark = pushTempRoot(tempRoot(at: root))
        defer { popTempRoots(to: mark) }
        var object = mark
        for _ in 0..<1000 {
            guard tempRoot(at: object).isObject || tempRoot(at: object).isClosure, !isProxyValue(tempRoot(at: object)) else { return nil }
            if let property = try inspectedProperty(at: object, atom: atom) {
                guard case .data(let value, _) = property else { return nil }
                return value
            }
            object = pushTempRoot(getPrototypeOfValue(tempRoot(at: object)))
        }
        return nil
    }

    /// The value in a boxed object or a Date.
    public func inspectedPrimitive(_ value: JSValue) -> JSValue {
        syncFromC()
        return readOwnInternalSlot(value, atomId: atom(.primitiveValue)) ?? readOwnInternalSlot(value, atomId: atom(.dateValue)) ?? .undefined
    }

    public func typedArrayLength(_ value: JSValue) -> Int {
        guard isTypedArrayCell(value), let ptr = value.asPtr else { return 0 }
        return Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
    }

    public func typedArrayElement(at root: Int, index: Int) -> JSValue {
        syncFromC()
        defer { syncToC() }
        return getIndexedElement(tempRoot(at: root), index: index)
    }

    /// Pushes at most `limit` entries of a Map, Set, WeakMap, WeakSet, or an iterator of a Map or Set as temp roots: the key
    /// and, when `isKeyValue` is true, the value of each. `count` is the number of all entries.
    public func pushInspectedEntries(at root: Int, limit: Int) -> (count: Int, pushed: Int, isKeyValue: Bool) {
        syncFromC()
        let value = tempRoot(at: root)
        var target = value, start: UInt64 = 0, iteratorKind: Int?
        let kind = inspectedKind(of: value)
        if kind == .mapIterator || kind == .setIterator {
            func slot(_ name: String) -> JSValue { readOwnInternalSlot(value, atomId: internAtom(name)) ?? .undefined }
            target = slot(JSVM.collectionIteratorTargetAtomName)
            start = UInt64(slot(JSVM.collectionIteratorOrderAtomName).asNumber ?? 0) + UInt64(slot(JSVM.collectionIteratorOrderHighAtomName).asNumber ?? 0) << 28
            iteratorKind = Int(slot(kind == .mapIterator ? JSVM.mapIteratorKindAtomName : JSVM.setIteratorKindAtomName).asNumber ?? 1)
        }
        guard let id = collectionIdOf(target), let table = [CH_COLL_KIND_MAP, CH_COLL_KIND_SET, CH_COLL_KIND_WEAKMAP, CH_COLL_KIND_WEAKSET]
            .lazy.compactMap({ self.collectionTable(id, kind: $0) }).first else { return (0, 0, iteratorKind == 2) }
        let hasValues = table.pointee.isSet == CH_COLL_KIND_MAP || table.pointee.isSet == CH_COLL_KIND_WEAKMAP
        let isKeyValue = iteratorKind == nil ? hasValues : iteratorKind == 2
        var count = 0, pushed = 0
        var position = iteratorKind == nil ? 0 : ch_coll_seek(table, start)
        while position < table.pointee.count, let entry = table.pointee.entries?[Int(position)] {
            position += 1
            if entry.alive == 0 { continue }
            count += 1
            if pushed == limit { continue }
            pushed += 1
            let key = JSValue(raw: entry.key), second = hasValues ? JSValue(raw: entry.value) : key
            _ = pushTempRoot(iteratorKind == 1 ? second : key)
            if isKeyValue { _ = pushTempRoot(second) }
        }
        return (count, pushed, isKeyValue)
    }

    /// The bytes of an ArrayBuffer, or nil when it is detached.
    public func arrayBufferBytes(_ value: JSValue, limit: Int) -> (bytes: [UInt8], count: Int)? {
        syncFromC()
        guard value.isObject, let ptr = value.asPtr, !ptr.isNull else { return nil }
        let buffer = heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
        guard UInt32(buffer.header.kind) == CH_CELL_ARRAY_BUFFER, (buffer.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else { return nil }
        let count = Int(buffer.header.extra)
        return (Array(UnsafeBufferPointer(start: buffer.data, count: buffer.data == nil ? 0 : min(limit, count))), count)
    }

    /// `parseInt(text)` and `parseFloat(text)`.
    public func parseNumberPrefix(_ text: String, isInteger: Bool) -> Double {
        isInteger ? jsParseInt(text, radixArg: 0) : jsParseFloat(text)
    }
}

/// The functions of the host that get a line of `console`.
@_spi(ChamoisInternal)
public enum ConsoleLevel {
    case log, warn, error
}

@_spi(ChamoisInternal)
extension JSVM {
    public func writeConsoleLine(_ line: String, level: ConsoleLevel) {
        if keepsConsoleOutput { consoleOutput.append(line) }
        switch level {
        case .log: onConsoleLog?(line)
        case .warn: (onConsoleWarn ?? onConsoleLog)?(line)
        case .error: (onConsoleError ?? onConsoleLog)?(line)
        }
    }
}
