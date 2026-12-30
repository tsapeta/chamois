import CChamoisABI
import ChamoisCore

// The functions of the VM that the Web classes of `ChamoisWeb` need (`LLP 0007#web-classes`).

@_spi(ChamoisInternal)
extension JSVM {
    /// Names of `DOMException` objects that Swift code can throw as `VMError.jsException("AbortError: text")`.
    static let domExceptionNames: Set<String> = [
        "IndexSizeError", "HierarchyRequestError", "InvalidCharacterError", "NoModificationAllowedError", "NotFoundError", "NotSupportedError",
        "InvalidStateError", "InvalidAccessError", "NetworkError", "AbortError", "QuotaExceededError", "TimeoutError", "DataCloneError",
        "EncodingError", "NotReadableError", "OperationError", "NotAllowedError", "TypeMismatchError",
    ]

    /// The global with the function `(name, message)` that makes a `DOMException`. Script code cannot see it.
    public static let domExceptionGlobalName = "\(internalPrefix)web_exception"

    /// The `DOMException` for the message of a `VMError.jsException`, when the message starts with the name of one and
    /// the VM has the Web classes.
    func makeDOMException(fromExceptionMessage message: String) throws -> JSValue? {
        guard webGlobalsInstalled, let colon = message.firstIndex(of: ":"), Self.domExceptionNames.contains(String(message[..<colon])) else { return nil }
        let make = getGlobal(Self.domExceptionGlobalName)
        guard isCallable(make) else { return nil }
        let mark = pushTempRoot(make)
        defer { popTempRoots(to: mark) }
        let name = pushTempRoot(try allocString(String(message[..<colon])))
        let text = try allocString(String(message[message.index(after: colon)...].drop { $0 == " " }))
        return try call(tempRoot(at: mark), args: [tempRoot(at: name), text])
    }

    /// Lazy globals for one group of classes. The first read of one of `names` runs `install`, which defines all of them.
    /// The group is in checkpoints and snapshots. A second call with the same `key` does nothing, also after the first read.
    public func defineLazyGlobals(_ names: [String], key: String, install: @escaping (JSVM) throws -> Void) throws {
        try withBoundary {
            let marker = internAtom("\(JSVM.internalPrefix)\(key)")
            guard internalProperty(.object(globalObject), atom: marker) == nil else { return }
            try defineOwnProperty(.object(globalObject), atomId: marker, value: .bool(true), attrs: [])
            _ = try defineLazyGroup(on: .object(globalObject), keys: names.map { ($0, .builtinMethod) }, keyPrefix: key) { vm, _ in try install(vm) }
        }
    }

    /// The value of an own property with an internal name. This runs no script code.
    @inline(__always)
    public func internalProperty(_ value: JSValue, atom: UInt32) -> JSValue? {
        if let slot = readOwnInternalSlot(value, atomId: atom) { return slot }
        guard value.isObject, let ptr = value.asPtr, !ptr.isNull,
              UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_HOST_OBJECT else { return nil }
        let expando = heap.rawPtr(ptr).load(as: ChHostObjectCell.self).expando
        return expando == 0 ? nil : readOwnInternalSlot(.object(HeapPtr32(unchecked: expando)), atomId: atom)
    }

    public func setTempRoot(at index: Int, to value: JSValue) { tempRoots[index] = value }

    /// The object `prototype` of a native constructor.
    public func prototype(ofNativeConstructor constructor: JSValue) -> HeapPtr32 {
        HeapPtr32(unchecked: heap.rawPtr(constructor.asPtr!).load(as: ChNativeFnCell.self).proto)
    }

    /// Makes the object at the temp root an error with the stack of now. The stack starts with `header`.
    public func addErrorData(at root: Int, header: String) throws {
        let token = captureLazyErrorStack(owner: tempRoot(at: root).asPtr!, header: header)
        try defineOwnProperty(tempRoot(at: root), atomId: atom(.errorData), value: token, attrs: [])
    }

    public var errorPrototype: HeapPtr32 { errorProto }

    /// A new array with the values of the iterable at the temp root, or nil when the value is not an iterable object.
    public func listFromIterable(at root: Int) throws -> JSValue? {
        guard tempRoot(at: root).isObject || tempRoot(at: root).isClosure else { return nil }
        let method = try getPropertyThrowing(tempRoot(at: root), atomId: internAtom(JSVM.symIterator))
        if method.isUndefined || method.isNull { return nil }
        guard isCallable(method) else { throw VMError.jsException("TypeError: Symbol.iterator is not a function") }
        let mark = pushTempRoot(method)
        defer { popTempRoots(to: mark) }
        return try iterableToList(itemsIdx: root, methodIdx: mark)
    }

    /// `%IteratorPrototype%`
    public var iteratorPrototype: HeapPtr32 { iteratorProto }

    /// ToString(value) as a string value of the VM.
    public func toStringValue(_ value: JSValue) throws -> JSValue { try toJSStringValue(value) }

    /// ToString(value) without lone surrogates (`USVString` of Web IDL).
    public func toWellFormedStringValue(_ value: JSValue) throws -> JSValue {
        let string = try toJSStringValue(value)
        // Lone surrogates have three bytes that start with 0xED and 0xA0 to 0xBF.
        guard let bytes = readStringBytes(string), Self.hasLoneSurrogate(bytes) else { return string }
        var fixed = [UInt8](repeating: 0, count: bytes.count), units = 0
        let count = ch_wtf8_encode_into(bytes.baseAddress!, bytes.count, &fixed, fixed.count, &units)
        return try allocString(bytes: Array(fixed[..<count]))
    }

    private static func hasLoneSurrogate(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count >= 3 else { return false }
        for i in 0..<(bytes.count - 1) where bytes[i] == 0xED && bytes[i + 1] >= 0xA0 { return true }
        return false
    }

    /// The text of UTF-8 bytes, with U+FFFD for wrong bytes.
    public func allocStringFromUTF8(_ bytes: [UInt8]) throws -> JSValue {
        let isValid = bytes.withUnsafeBufferPointer { $0.isEmpty || ch_utf8_is_valid($0.baseAddress, $0.count) != 0 }
        return isValid ? try allocString(bytes: bytes) : try allocString(String(decoding: bytes, as: UTF8.self))
    }

    /// True for two strings with the same characters.
    public func isSameString(_ a: JSValue, _ b: JSValue) -> Bool {
        if a.raw == b.raw { return true }
        guard let x = readStringBytes(a), let y = readStringBytes(b), x.count == y.count else { return false }
        return x.isEmpty || memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0
    }

    /// The bytes that an `ArrayBuffer` cell has now. The pointer is valid until the buffer changes its size or dies.
    public func arrayBufferBytes(_ buffer: JSValue) -> UnsafeMutableBufferPointer<UInt8> {
        guard buffer.isObject, let ptr = buffer.asPtr, !ptr.isNull else { return UnsafeMutableBufferPointer(start: nil, count: 0) }
        let cell = heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
        guard UInt32(cell.header.kind) == CH_CELL_ARRAY_BUFFER, let data = cell.data else { return UnsafeMutableBufferPointer(start: nil, count: 0) }
        return UnsafeMutableBufferPointer(start: data, count: Int(cell.header.extra))
    }

    /// The milliseconds since the start of the VM, like `performance.now()`.
    public var millisecondsSinceStart: Double { Double(ChamoisPlatform.monotonicNanoseconds() &- vmStartUptimeNs) / 1_000_000 }

    /// Throws the value at the temp root as an exception that no script code handles, in a microtask of its own.
    public func reportUncaughtValue(at root: Int) throws {
        let thrower = getGlobal(Self.throwGlobalName)
        queueMicrotask(thrower, arg0: tempRoot(at: root))
    }

    public static let throwGlobalName = "\(internalPrefix)web_throw"

    // MARK: State and copies of Web objects

    /// The hidden property with the state of a Web object. The state is an object without a prototype, and its field
    /// `brand` has the bits of the classes (`WebBrand` in `ChamoisWeb`).
    public static let webStateAtomName = "\(internalPrefix)web_state"

    /// The classes whose objects the structured clone algorithm copies, with their bits. The first class that fits counts.
    private static let clonedWebClasses = [(name: "File", bit: 1 << 10), (name: "Blob", bit: 1 << 9), (name: "DOMException", bit: 1 << 8)]

    /// The global with the function that makes an object of a class with the fields of another state.
    public static func webCloneGlobalName(_ className: String) -> String { "\(internalPrefix)web_clone_\(className)" }

    /// The class and the state of a Web object, for a copy, or nil for other values. Most Web objects cannot be copied: they throw.
    // @ref LLP 0007#web-classes -- a File is a File in all realms, also when script code changed its global
    public func webStateToClone(_ value: JSValue) throws -> (className: String, state: JSValue)? {
        guard let state = internalProperty(value, atom: internAtom(JSVM.webStateAtomName)), state.isObject,
              let bits = internalProperty(state, atom: internAtom("brand"))?.asNumber else { return nil }
        guard let webClass = JSVM.clonedWebClasses.first(where: { Int(bits) & $0.bit != 0 }) else {
            throw VMError.jsException("DataCloneError: Object could not be cloned")
        }
        return (webClass.name, state)
    }

    /// A new object of a Web class with the fields of `state`.
    public func makeWebClone(_ className: String, state: JSValue) throws -> JSValue {
        let mark = pushTempRoot(state)
        defer { popTempRoots(to: mark) }
        let make = getGlobal(JSVM.webCloneGlobalName(className))
        guard isCallable(make) else { throw VMError.jsException("DataCloneError: The class \(className) is not installed in the target realm") }
        return try call(make, args: [tempRoot(at: mark)])
    }

    /// The names of the fields of a state.
    func webStateFields(_ state: JSValue) -> [UInt32] {
        syncFromC()
        let shape = heap.rawPtr(state.asPtr!).load(as: ChCellHeader.self).extra, brand = internAtom("brand")
        return shapes.orderedEntries(of: shape, enumerableOnly: false).map(\.0).filter { $0 != brand }
    }
}
