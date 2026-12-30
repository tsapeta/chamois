import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// The common parts of the Web classes whose objects are plain JavaScript objects: events, signals, blobs, forms.
// @ref LLP 0007#web-classes -- the state is one hidden object, so forks, rollbacks, and snapshots need no code for it

/// The classes that an object belongs to. An object of a subclass has the bits of all its parent classes.
struct WebBrand: OptionSet {
    let rawValue: Int32

    static let event = WebBrand(rawValue: 1 << 0)
    static let customEvent = WebBrand(rawValue: 1 << 1)
    static let messageEvent = WebBrand(rawValue: 1 << 2)
    static let closeEvent = WebBrand(rawValue: 1 << 3)
    static let errorEvent = WebBrand(rawValue: 1 << 4)
    static let eventTarget = WebBrand(rawValue: 1 << 5)
    static let abortSignal = WebBrand(rawValue: 1 << 6)
    static let abortController = WebBrand(rawValue: 1 << 7)
    static let domException = WebBrand(rawValue: 1 << 8)
    static let blob = WebBrand(rawValue: 1 << 9)
    static let file = WebBrand(rawValue: 1 << 10)
    static let formData = WebBrand(rawValue: 1 << 11)
    static let compression = WebBrand(rawValue: 1 << 12)
    static let decompression = WebBrand(rawValue: 1 << 13)
    static let webSocket = WebBrand(rawValue: 1 << 14)
}

/// An object of a Web class for `util.inspect`.
@_spi(ChamoisInternal)
public enum InspectedWebObject {
    case event, eventTarget, abortController, abortSignal, blob, file, formData, compressionStream, searchParamsIterator
    case readableStream(isLocked: Bool, state: String)
    case writableStream(isLocked: Bool, state: String)
}

/// One call of a function of a Web class. All values are temp roots, so they stay correct after a GC.
struct WebCall {
    let vm: JSVM
    /// The temp root of `this`. The next roots are the state of `this` and the arguments.
    let object: Int
    let count: Int

    var state: Int { object + 1 }
    var this: JSValue { vm.tempRoot(at: object) }

    /// The temp root of an argument that the call has.
    func root(_ index: Int) -> Int { object + 2 + index }
    func argument(_ index: Int) -> JSValue { index < count ? vm.tempRoot(at: root(index)) : .undefined }

    func requireArguments(_ names: String...) throws {
        guard count < names.count else { return }
        let list = names.map { "\"\($0)\"" }
        let text = names.count == 1 ? "\(list[0]) argument" : "\(list.dropLast().joined(separator: ", ")) and \(list.last!) arguments"
        throw try vm.webError("TypeError", code: "ERR_MISSING_ARGS", "The \(text) must be specified")
    }
}

/// A class with a prototype, in one VM. The closures of its functions can keep it: it has only indexes of roots, which are
/// the same in forks and in VMs from snapshots.
struct WebClass {
    let name: String
    let brand: WebBrand
    let constructorRoot: Int

    func constructor(_ vm: JSVM) -> JSValue { vm.getOldIntrinsicRoot(constructorRoot) }
    func prototype(_ vm: JSVM) -> HeapPtr32 { vm.prototype(ofNativeConstructor: constructor(vm)) }
}

extension JSVM {
    /// An error of a Web function with the `code` of Node.js.
    func webError(_ constructor: String, code: String?, _ message: String) throws -> VMError {
        let error = pushTempRoot(try makeError(name: constructor, message: message))
        defer { popTempRoots(to: error) }
        if let code {
            let text = try allocString(code)
            try defineOwnProperty(tempRoot(at: error), atomId: internAtom("code"), value: text, attrs: .defaultData)
        }
        return throwJSValue(tempRoot(at: error))
    }

    // MARK: State

    /// The state object of `value`, when `value` belongs to all classes of `brand`.
    func webState(_ value: JSValue, _ brand: WebBrand) -> JSValue? {
        guard let state = internalProperty(value, atom: internAtom(JSVM.webStateAtomName)), state.isObject,
              let bits = internalProperty(state, atom: internAtom("brand"))?.asNumber,
              WebBrand(rawValue: Int32(bits)).isSuperset(of: brand) else { return nil }
        return state
    }

    func isWebObject(_ value: JSValue, _ brand: WebBrand) -> Bool { webState(value, brand) != nil }

    /// Gives the object at the temp root a new state, and returns the temp root of the state.
    func addWebState(at object: Int, _ brand: WebBrand, fields: UInt16) throws -> Int {
        let state = pushTempRoot(.object(try allocObjectCell(inlineCap: fields + 1, proto: .null)))
        try setProperty(tempRoot(at: state), atomId: internAtom("brand"), value: .number(Double(brand.rawValue)))
        try defineOwnProperty(tempRoot(at: object), atomId: internAtom(JSVM.webStateAtomName), value: tempRoot(at: state), attrs: [])
        return state
    }

    @inline(__always)
    func webField(_ state: Int, _ atom: UInt32) -> JSValue { getProperty(tempRoot(at: state), atomId: atom) }

    @inline(__always)
    func setWebField(_ state: Int, _ atom: UInt32, _ value: JSValue) throws {
        try setProperty(tempRoot(at: state), atomId: atom, value: value)
    }

    // MARK: Classes

    /// Defines a class. `construct` gets the new object with an empty state that has `brand`. Without `construct`, script
    /// code cannot make objects of the class.
    func defineWebClass(
        _ name: String, length: Int = 0, _ brand: WebBrand, extends parent: WebClass? = nil, fields: UInt16 = 8,
        construct: ((WebCall) throws -> Void)?
    ) throws -> WebClass {
        let brands = parent.map { $0.brand.union(brand) } ?? brand
        let constructor = try createClass(name: name, length: length, superClass: parent?.constructor(self)) { vm, object, arguments in
            guard let construct else { throw try vm.webError("TypeError", code: "ERR_ILLEGAL_CONSTRUCTOR", "Illegal constructor") }
            let root = vm.pushTempRoot(object)
            defer { vm.popTempRoots(to: root) }
            // The state is allocated last, but its root is the second one.
            _ = vm.pushTempRoot(.undefined)
            for argument in arguments { _ = vm.pushTempRoot(argument) }
            let state = try vm.addWebState(at: root, brands, fields: fields)
            vm.setTempRoot(at: root + 1, to: vm.tempRoot(at: state))
            try construct(WebCall(vm: vm, object: root, count: arguments.count))
            return vm.tempRoot(at: root)
        }
        let webClass = WebClass(name: name, brand: brands, constructorRoot: pinOldIntrinsicRoot(constructor))
        try defineWebTag(name, on: .object(webClass.prototype(self)))
        return webClass
    }

    /// Runs `body` with `this` and the arguments as roots. A `this` that is not of the class throws.
    private func callWebFunction(
        _ webClass: WebClass?, this: JSValue, _ arguments: UnsafeBufferPointer<JSValue>, _ body: (WebCall) throws -> JSValue
    ) throws -> JSValue {
        let object = pushTempRoot(this)
        defer { popTempRoots(to: object) }
        _ = pushTempRoot(.undefined)
        for argument in arguments { _ = pushTempRoot(argument) }
        if let webClass {
            guard let state = webState(tempRoot(at: object), webClass.brand) else {
                throw try webError("TypeError", code: "ERR_INVALID_THIS", "Value of \"this\" must be of type \(webClass.name)")
            }
            setTempRoot(at: object + 1, to: state)
        }
        return try body(WebCall(vm: self, object: object, count: arguments.count))
    }

    func defineWebMethod(
        _ webClass: WebClass, _ name: String, length: Int = 0, attrs: PropAttrs = .defaultData, _ body: @escaping (WebCall) throws -> JSValue
    ) throws {
        let function = try registerNativeFunction({ vm, this, arguments in
            try vm.callWebFunction(webClass, this: this, arguments, body)
        }, name: name.hasPrefix(JSVM.symPrefix) ? "[Symbol.\(name.dropFirst(JSVM.symPrefix.count))]" : name, length: length)
        try defineBuiltin(.object(webClass.prototype(self)), name: name, value: function, attrs: attrs)
    }

    /// A method that returns a promise. An exception of `body` rejects the promise.
    func defineWebPromiseMethod(_ webClass: WebClass, _ name: String, length: Int = 0, _ body: @escaping (WebCall) throws -> JSValue) throws {
        let function = try registerNativeFunction({ vm, this, arguments in
            // The new promise can move the values of the call.
            let object = vm.pushTempRoot(this)
            defer { vm.popTempRoots(to: object) }
            let roots = arguments.map { vm.pushTempRoot($0) }
            let mark = vm.pushTempRoot(try vm.createIntrinsicPromise())
            do {
                let value = try roots.map { vm.tempRoot(at: $0) }.withUnsafeBufferPointer {
                    try vm.callWebFunction(webClass, this: vm.tempRoot(at: object), $0, body)
                }
                try vm.settleIntrinsicPromise(vm.tempRoot(at: mark), fulfilled: true, value: value)
            } catch VMError.jsException(let message) {
                let error = try vm.takePendingExceptionValue() ?? vm.makeErrorFromExceptionMessage(message)
                try vm.settleIntrinsicPromise(vm.tempRoot(at: mark), fulfilled: false, value: error)
            }
            return vm.tempRoot(at: mark)
        }, name: name, length: length)
        try defineBuiltin(.object(webClass.prototype(self)), name: name, value: function, attrs: .defaultData)
    }

    func defineWebStatic(_ webClass: WebClass, _ name: String, length: Int = 0, _ body: @escaping (WebCall) throws -> JSValue) throws {
        let function = try registerNativeFunction({ vm, this, arguments in
            try vm.callWebFunction(nil, this: this, arguments, body)
        }, name: name, length: length)
        try defineOwnProperty(webClass.constructor(self), atomId: internAtom(name), value: function, attrs: .defaultData)
    }

    func defineWebAccessor(
        _ webClass: WebClass, _ name: String, get: @escaping (WebCall) throws -> JSValue, set: ((WebCall) throws -> Void)? = nil
    ) throws {
        let setter: NativeFunction? = set.map { set in
            { vm, this, arguments in
                try vm.callWebFunction(webClass, this: this, arguments) { call in
                    try set(call)
                    return .undefined
                }
            }
        }
        try defineAccessor(on: webClass.prototype(self), name: name, getter: { vm, this, _ in
            try vm.callWebFunction(webClass, this: this, UnsafeBufferPointer(start: nil, count: 0), get)
        }, setter: setter, attrs: [.enumerable, .configurable])
    }

    /// Read-only attributes with the value of the field with the same name.
    func defineWebFields(_ webClass: WebClass, _ names: String...) throws {
        for name in names {
            let atom = internAtom(name)
            try defineWebAccessor(webClass, name, get: { $0.vm.webField($0.state, atom) })
        }
    }

    /// Number constants of the constructor and of the prototype.
    func defineWebConstants(_ webClass: WebClass, _ constants: [(String, Int)]) throws {
        for (name, value) in constants {
            try defineOwnProperty(webClass.constructor(self), atomId: internAtom(name), value: .number(Double(value)), attrs: .enumerable)
            try defineBuiltin(.object(webClass.prototype(self)), name: name, value: .number(Double(value)), attrs: .enumerable)
        }
    }

    /// Lets the structured clone algorithm copy the objects of a class. `finish` gets the temp roots of the new object and its state.
    func defineWebClone(_ webClass: WebClass, _ fields: String..., finish: @escaping (JSVM, Int, Int) throws -> Void = { _, _, _ in }) throws {
        let atoms = fields.map { internAtom($0) }
        let function = try registerNativeFunction({ vm, _, arguments in
            let source = vm.pushTempRoot(arguments[0])
            defer { vm.popTempRoots(to: source) }
            return try vm.makeWebObject(webClass, fields: UInt16(atoms.count)) { object, state in
                for atom in atoms { try vm.setWebField(state, atom, vm.webField(source, atom)) }
                try finish(vm, object, state)
            }
        }, name: "", length: 1)
        try defineBuiltin(.object(globalObject), name: JSVM.webCloneGlobalName(webClass.name), value: function, attrs: .builtinMeta)
    }

    func defineWebGlobal(_ webClass: WebClass) throws {
        try defineBuiltin(.object(globalObject), name: webClass.name, value: webClass.constructor(self), attrs: .builtinMethod)
    }

    /// A new object of the class with an empty state. `body` gets the temp roots of the object and the state.
    func makeWebObject(_ webClass: WebClass, fields: UInt16 = 8, _ body: (_ object: Int, _ state: Int) throws -> Void) throws -> JSValue {
        let object = pushTempRoot(.object(try allocObjectCell(inlineCap: 4, proto: webClass.prototype(self))))
        defer { popTempRoots(to: object) }
        let state = try addWebState(at: object, webClass.brand, fields: fields)
        try body(object, state)
        return tempRoot(at: object)
    }

    // MARK: Text of the objects

    @_spi(ChamoisInternal)
    public func inspectedWebObject(_ value: JSValue) -> InspectedWebObject? {
        guard let state = webState(value, []), let brand = internalProperty(state, atom: internAtom("brand"))?.asNumber.map({ WebBrand(rawValue: Int32($0)) }) else {
            return inspectedStream(value) ?? (isPairIterator(value, of: "URLSearchParams") ? .searchParamsIterator : nil)
        }
        if brand.contains(.event) { return .event }
        if brand.contains(.abortSignal) { return .abortSignal }
        if brand.contains(.eventTarget) { return .eventTarget }
        if brand.contains(.abortController) { return .abortController }
        if brand.contains(.file) { return .file }
        if brand.contains(.blob) { return .blob }
        if brand.contains(.formData) { return .formData }
        return brand.contains(.compression) || brand.contains(.decompression) ? .compressionStream : nil
    }

    // MARK: Conversions of Web IDL

    /// The property `name` of the dictionary at the temp root, or undefined when there is no dictionary.
    func dictionaryMember(_ dictionary: Int, _ name: String) throws -> JSValue {
        let value = tempRoot(at: dictionary)
        return value.isUndefined || value.isNull ? .undefined : try getPropertyThrowing(value, atomId: internAtom(name))
    }

    func requireDictionary(_ value: JSValue, _ name: String) throws {
        guard value.isUndefined || value.isNull || value.isObject || value.isClosure else {
            throw try webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"\(name)\" argument must be of type object.")
        }
    }
}
