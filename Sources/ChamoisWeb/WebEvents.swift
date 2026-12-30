import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// `DOMException`, `Event` and its subclasses, `EventTarget`, `AbortSignal`, and `AbortController`.
// @ref LLP 0007#web-classes -- the order of listeners and abort steps, and what keeps a signal alive

/// The bits of the field `flags` of an event.
private enum EventFlag {
    static let bubbles = 1
    static let cancelable = 2
    static let composed = 4
    static let canceled = 8
    static let stopped = 16
    static let stoppedNow = 32
    static let dispatching = 64
    static let inPassiveListener = 128
    static let trusted = 256
}

/// The bits of the field `flags` of a listener.
private enum ListenerFlag {
    static let capture = 1
    static let once = 2
    static let passive = 4
    static let removed = 8
    /// The function of an attribute like `onabort`
    static let handler = 16
}

/// The names of the fields of events, targets, listeners, and signals.
struct WebEventAtoms {
    let type, flags, target, timeStamp, listeners, callback, signal, step: UInt32
    let aborted, reason, steps, sources, followers, order: UInt32

    init(_ vm: JSVM) {
        type = vm.internAtom("type")
        flags = vm.internAtom("flags")
        target = vm.internAtom("target")
        timeStamp = vm.internAtom("timeStamp")
        listeners = vm.internAtom("listeners")
        callback = vm.internAtom("callback")
        signal = vm.internAtom("signal")
        step = vm.internAtom("step")
        aborted = vm.internAtom("aborted")
        reason = vm.internAtom("reason")
        steps = vm.internAtom("steps")
        sources = vm.internAtom("sources")
        followers = vm.internAtom("followers")
        order = vm.internAtom("order")
    }
}

extension JSVM {
    static let webEventsGroupKey = "chamois.lazy.web.events"
    /// The global with the classes of this file, for Swift code and for the classes of workers. Script code cannot see it.
    static let webEventClassesGlobalName = "\(internalPrefix)web_events"
    private static let webEventClassNames = [
        "DOMException", "Event", "CustomEvent", "MessageEvent", "CloseEvent", "ErrorEvent", "EventTarget", "AbortSignal", "AbortController",
    ]

    /// Makes the classes of this file lazy globals. The first use of one of them defines all of them.
    @_spi(ChamoisInternal)
    public func installWebEventGlobals() throws {
        let hidden = [JSVM.webEventClassesGlobalName, JSVM.domExceptionGlobalName, JSVM.throwGlobalName, JSVM.webCloneGlobalName("DOMException")]
        try defineLazyGlobals(JSVM.webEventClassNames + hidden, key: JSVM.webEventsGroupKey) { try $0.defineWebEventClasses() }
    }

    /// The original class with this name, also when script code changed the global.
    @_spi(ChamoisInternal)
    public func webEventClass(_ name: String) -> JSValue {
        getProperty(getGlobal(JSVM.webEventClassesGlobalName), atomId: internAtom(name))
    }

    private func defineWebEventClasses() throws {
        let atoms = WebEventAtoms(self)
        let exception = try defineDOMException()
        let event = try defineEventClass(atoms)
        let target = try defineEventTargetClass(atoms, event)
        let signal = try defineAbortSignalClass(atoms, target)
        var classes = [exception, event, target, signal, try defineAbortControllerClass(atoms, signal)]
        classes.append(try defineEventSubclass("CustomEvent", .customEvent, of: event, [("detail", .any(.null))]))
        classes.append(try defineEventSubclass("MessageEvent", .messageEvent, of: event, [
            ("data", .any(.null)), ("origin", .string), ("lastEventId", .string), ("source", .any(.null)), ("ports", .list),
        ]))
        classes.append(try defineEventSubclass("CloseEvent", .closeEvent, of: event, [("wasClean", .bool), ("code", .uint16), ("reason", .string)]))
        classes.append(try defineEventSubclass("ErrorEvent", .errorEvent, of: event, [
            ("message", .string), ("filename", .string), ("lineno", .uint32), ("colno", .uint32), ("error", .any(.undefined)),
        ]))

        let list = pushTempRoot(.object(try allocObjectCell(inlineCap: UInt16(classes.count + 1), proto: .null, oldGen: true)))
        defer { popTempRoots(to: list) }
        for webClass in classes {
            try defineWebGlobal(webClass)
            try setProperty(tempRoot(at: list), atomId: internAtom(webClass.name), value: webClass.constructor(self))
        }
        // The signals of requests: a function that gets the signal to follow.
        let follow = try registerNativeFunction({ vm, _, arguments in
            guard let source = arguments.first, source.isObject else { return try vm.makeWebObject(signal) { _, _ in } }
            let mark = vm.pushTempRoot(source)
            defer { vm.popTempRoots(to: mark) }
            let sources = vm.pushTempRoot(try vm.allocSVArray(capacity: 1))
            try vm.arrayPush(arrayVal: vm.tempRoot(at: sources), element: vm.tempRoot(at: mark))
            return try vm.anySignal(signal, of: sources, atoms)
        }, name: "", length: 1)
        try setProperty(tempRoot(at: list), atomId: internAtom("follow"), value: follow)
        try defineBuiltin(.object(globalObject), name: JSVM.webEventClassesGlobalName, value: tempRoot(at: list), attrs: .builtinMeta)
        let makeException = try registerNativeFunction({ vm, _, arguments in
            let mark = vm.pushTempRoot(arguments[0])
            defer { vm.popTempRoots(to: mark) }
            let message = vm.pushTempRoot(arguments[1])
            return try vm.makeDOMException(exception, name: mark, message: message)
        }, name: "", length: 2)
        try defineBuiltin(.object(globalObject), name: JSVM.domExceptionGlobalName, value: makeException, attrs: .builtinMeta)
        try defineWebClone(exception, "name", "message", "code") { vm, object, state in try vm.addDOMExceptionStack(at: object, state: state) }
        let throwFunction = try registerNativeFunction({ vm, _, arguments in
            throw vm.throwJSValue(arguments.first ?? .undefined)
        }, name: "", length: 1)
        try defineBuiltin(.object(globalObject), name: JSVM.throwGlobalName, value: throwFunction, attrs: .builtinMeta)
    }

    // MARK: - DOMException

    private static let domExceptionCodes = [
        "IndexSizeError": 1, "HierarchyRequestError": 3, "WrongDocumentError": 4, "InvalidCharacterError": 5, "NoModificationAllowedError": 7,
        "NotFoundError": 8, "NotSupportedError": 9, "InUseAttributeError": 10, "InvalidStateError": 11, "SyntaxError": 12,
        "InvalidModificationError": 13, "NamespaceError": 14, "InvalidAccessError": 15, "TypeMismatchError": 17, "SecurityError": 18,
        "NetworkError": 19, "AbortError": 20, "URLMismatchError": 21, "QuotaExceededError": 22, "TimeoutError": 23, "InvalidNodeTypeError": 24,
        "DataCloneError": 25,
    ]

    private static let domExceptionConstants = [
        "INDEX_SIZE_ERR", "DOMSTRING_SIZE_ERR", "HIERARCHY_REQUEST_ERR", "WRONG_DOCUMENT_ERR", "INVALID_CHARACTER_ERR", "NO_DATA_ALLOWED_ERR",
        "NO_MODIFICATION_ALLOWED_ERR", "NOT_FOUND_ERR", "NOT_SUPPORTED_ERR", "INUSE_ATTRIBUTE_ERR", "INVALID_STATE_ERR", "SYNTAX_ERR",
        "INVALID_MODIFICATION_ERR", "NAMESPACE_ERR", "INVALID_ACCESS_ERR", "VALIDATION_ERR", "TYPE_MISMATCH_ERR", "SECURITY_ERR",
        "NETWORK_ERR", "ABORT_ERR", "URL_MISMATCH_ERR", "QUOTA_EXCEEDED_ERR", "TIMEOUT_ERR", "INVALID_NODE_TYPE_ERR", "DATA_CLONE_ERR",
    ]

    private func defineDOMException() throws -> WebClass {
        let exception = try defineWebClass("DOMException", .domException, fields: 3) { call in
            let vm = call.vm
            let message = vm.pushTempRoot(call.argument(0).isUndefined ? try vm.allocString("") : try vm.toStringValue(call.argument(0)))
            let options = call.argument(1)
            var name = vm.pushTempRoot(.undefined)
            if options.isUndefined {
                vm.setTempRoot(at: name, to: try vm.allocString("Error"))
            } else if options.isObject || options.isClosure {
                let value = try vm.getPropertyThrowing(options, atomId: vm.internAtom("name"))
                vm.setTempRoot(at: name, to: try vm.toStringValue(value))
                if vm.hasPropertyIn(call.argument(1), key: "cause") {
                    let cause = try vm.getPropertyThrowing(call.argument(1), atomId: vm.internAtom("cause"))
                    try vm.defineOwnProperty(call.this, atomId: vm.internAtom("cause"), value: cause, attrs: .builtinMethod)
                }
            } else {
                name = vm.pushTempRoot(try vm.toStringValue(options))
            }
            try vm.fillDOMException(at: call.object, state: call.state, name: name, message: message)
        }
        _ = try setPrototypeOfThrowing(.object(exception.prototype(self)), .object(errorPrototype))
        try defineWebFields(exception, "name", "message", "code")
        try defineWebConstants(exception, JSVM.domExceptionConstants.enumerated().map { ($1, $0 + 1) })
        return exception
    }

    private func fillDOMException(at object: Int, state: Int, name: Int, message: Int) throws {
        try setWebField(state, internAtom("name"), tempRoot(at: name))
        try setWebField(state, internAtom("message"), tempRoot(at: message))
        try setWebField(state, internAtom("code"), .number(Double(JSVM.domExceptionCodes[readString(tempRoot(at: name)) ?? ""] ?? 0)))
        try addDOMExceptionStack(at: object, state: state)
    }

    private func addDOMExceptionStack(at object: Int, state: Int) throws {
        let name = readString(webField(state, internAtom("name"))) ?? "", message = readString(webField(state, internAtom("message"))) ?? ""
        try addErrorData(at: object, header: message.isEmpty ? name : "\(name): \(message)")
    }

    private func makeDOMException(_ exception: WebClass, name: Int, message: Int) throws -> JSValue {
        try makeWebObject(exception, fields: 3) { object, state in
            try fillDOMException(at: object, state: state, name: name, message: message)
        }
    }

    /// A new `DOMException`. The Web classes must be installed.
    func makeDOMException(name: String, message: String) throws -> JSValue {
        let mark = pushTempRoot(getGlobal(JSVM.domExceptionGlobalName))
        defer { popTempRoots(to: mark) }
        let nameRoot = pushTempRoot(try allocString(name))
        let text = try allocString(message)
        return try call(tempRoot(at: mark), args: [tempRoot(at: nameRoot), text])
    }

    // MARK: - Event

    private func eventFlags(_ state: Int, _ atoms: WebEventAtoms) -> Int { Int(webField(state, atoms.flags).asNumber ?? 0) }

    private func setEventFlags(_ state: Int, _ atoms: WebEventAtoms, add: Int = 0, remove: Int = 0) throws {
        try setWebField(state, atoms.flags, .number(Double((eventFlags(state, atoms) | add) & ~remove)))
    }

    /// The constructor steps of all event classes: `(type, options)`.
    private func initializeEvent(_ call: WebCall, _ atoms: WebEventAtoms) throws {
        try call.requireArguments("type")
        let type = pushTempRoot(try toStringValue(call.argument(0)))
        defer { popTempRoots(to: type) }
        try requireDictionary(call.argument(1), "options")
        var flags = 0
        if call.count > 1 {
            if isTruthy(try dictionaryMember(call.root(1), "bubbles")) { flags |= EventFlag.bubbles }
            if isTruthy(try dictionaryMember(call.root(1), "cancelable")) { flags |= EventFlag.cancelable }
            if isTruthy(try dictionaryMember(call.root(1), "composed")) { flags |= EventFlag.composed }
        }
        try setNewEventFields(call.state, atoms, type: type, flags: flags)
    }

    private func setNewEventFields(_ state: Int, _ atoms: WebEventAtoms, type: Int, flags: Int) throws {
        try setWebField(state, atoms.type, tempRoot(at: type))
        try setWebField(state, atoms.flags, .number(Double(flags)))
        try setWebField(state, atoms.target, .null)
        try setWebField(state, atoms.timeStamp, .number(millisecondsSinceStart))
    }

    private func defineEventClass(_ atoms: WebEventAtoms) throws -> WebClass {
        let event = try defineWebClass("Event", length: 1, .event) { try $0.vm.initializeEvent($0, atoms) }

        func flag(_ name: String, _ body: @escaping (Int) -> Bool, set: ((WebCall) throws -> Void)? = nil) throws {
            try defineWebAccessor(event, name, get: { .bool(body($0.vm.eventFlags($0.state, atoms))) }, set: set)
        }
        func cancel(_ call: WebCall) throws {
            let flags = call.vm.eventFlags(call.state, atoms)
            if flags & EventFlag.cancelable == 0 || flags & EventFlag.inPassiveListener != 0 { return }
            try call.vm.setEventFlags(call.state, atoms, add: EventFlag.canceled)
        }

        try defineWebMethod(event, "initEvent", length: 1) { call in
            let vm = call.vm
            try call.requireArguments("type")
            let type = vm.pushTempRoot(try vm.toStringValue(call.argument(0)))
            if vm.eventFlags(call.state, atoms) & EventFlag.dispatching != 0 { return .undefined }
            try vm.setWebField(call.state, atoms.type, vm.tempRoot(at: type))
            let flags = (vm.isTruthy(call.argument(1)) ? EventFlag.bubbles : 0) | (vm.isTruthy(call.argument(2)) ? EventFlag.cancelable : 0)
            let old = EventFlag.bubbles | EventFlag.cancelable | EventFlag.canceled | EventFlag.stopped | EventFlag.stoppedNow
            try vm.setEventFlags(call.state, atoms, remove: old)
            try vm.setEventFlags(call.state, atoms, add: flags)
            return .undefined
        }
        try defineWebMethod(event, "stopImmediatePropagation") { call in
            try call.vm.setEventFlags(call.state, atoms, add: EventFlag.stopped | EventFlag.stoppedNow)
            return .undefined
        }
        try defineWebMethod(event, "preventDefault") { call in
            try cancel(call)
            return .undefined
        }
        try defineWebFields(event, "target")
        try defineWebAccessor(event, "currentTarget", get: { call in
            call.vm.eventFlags(call.state, atoms) & EventFlag.dispatching != 0 ? call.vm.webField(call.state, atoms.target) : .null
        })
        try defineWebAccessor(event, "srcElement", get: { $0.vm.webField($0.state, atoms.target) })
        try defineWebFields(event, "type")
        try flag("cancelable", { $0 & EventFlag.cancelable != 0 })
        try flag("defaultPrevented", { $0 & EventFlag.canceled != 0 })
        try defineWebFields(event, "timeStamp")
        try defineWebMethod(event, "composedPath") { call in
            let vm = call.vm
            let path = vm.pushTempRoot(try vm.allocSVArray(capacity: 1))
            if vm.eventFlags(call.state, atoms) & EventFlag.dispatching != 0 {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: path), element: vm.webField(call.state, atoms.target))
            }
            return vm.tempRoot(at: path)
        }
        try flag("returnValue", { $0 & EventFlag.canceled == 0 }, set: { if !$0.vm.isTruthy($0.argument(0)) { try cancel($0) } })
        try flag("bubbles", { $0 & EventFlag.bubbles != 0 })
        try flag("composed", { $0 & EventFlag.composed != 0 })
        try defineWebAccessor(event, "eventPhase", get: { .number($0.vm.eventFlags($0.state, atoms) & EventFlag.dispatching != 0 ? 2 : 0) })
        try flag("cancelBubble", { $0 & EventFlag.stopped != 0 }, set: { call in
            if call.vm.isTruthy(call.argument(0)) { try call.vm.setEventFlags(call.state, atoms, add: EventFlag.stopped) }
        })
        try defineWebMethod(event, "stopPropagation") { call in
            try call.vm.setEventFlags(call.state, atoms, add: EventFlag.stopped)
            return .undefined
        }
        try flag("isTrusted", { $0 & EventFlag.trusted != 0 })
        try defineWebConstants(event, [("NONE", 0), ("CAPTURING_PHASE", 1), ("AT_TARGET", 2), ("BUBBLING_PHASE", 3)])
        return event
    }

    /// The type and the default value of a member of the options of an event class.
    private enum EventMember {
        case any(JSValue), string, bool, uint16, uint32
        /// A frozen array
        case list
    }

    private func defineEventSubclass(_ name: String, _ brand: WebBrand, of event: WebClass, _ members: [(name: String, type: EventMember)]) throws -> WebClass {
        let atoms = WebEventAtoms(self)
        let subclass = try defineWebClass(name, length: 1, brand, extends: event, fields: UInt16(4 + members.count)) { call in
            let vm = call.vm
            try vm.initializeEvent(call, atoms)
            for member in members {
                let value = call.count > 1 ? try vm.dictionaryMember(call.root(1), member.name) : .undefined
                try vm.setWebField(call.state, vm.internAtom(member.name), try vm.convertEventMember(value, member.type))
            }
        }
        for member in members { try defineWebFields(subclass, member.name) }
        return subclass
    }

    private func convertEventMember(_ value: JSValue, _ type: EventMember) throws -> JSValue {
        switch type {
        case .any(let initial): return value.isUndefined ? initial : value
        case .string: return value.isUndefined ? try allocString("") : try toStringValue(value)
        case .bool: return .bool(isTruthy(value))
        case .uint16, .uint32:
            let number = value.isUndefined ? 0 : try toNumberThrowing(value)
            guard number.isFinite else { return .number(0) }
            let modulus = if case .uint16 = type { 65_536.0 } else { 4_294_967_296.0 }
            let rest = number.rounded(.towardZero).truncatingRemainder(dividingBy: modulus)
            return .number(rest < 0 ? rest + modulus : rest + 0)
        case .list:
            let mark = pushTempRoot(value)
            defer { popTempRoots(to: mark) }
            let list = value.isUndefined ? try allocSVArray(capacity: 0) : try listFromIterable(at: mark)
            guard let list else { throw try webError("TypeError", code: nil, "The value is not iterable") }
            let freeze = getProperty(getGlobal("Object"), atomId: internAtom("freeze"))
            return try call(freeze, args: [list])
        }
    }

    /// A trusted event of the class `name`. `members` has temp roots with the values of its attributes.
    func makeTrustedEvent(_ name: String, type: String, _ members: [(name: String, root: Int)] = []) throws -> JSValue {
        let atoms = WebEventAtoms(self)
        let options = pushTempRoot(.object(try allocObjectCell(inlineCap: UInt16(max(members.count, 2)), proto: .null)))
        defer { popTempRoots(to: options) }
        for member in members {
            try setProperty(tempRoot(at: options), atomId: internAtom(member.name), value: tempRoot(at: member.root))
        }
        let constructor = pushTempRoot(webEventClass(name))
        let typeText = try allocString(type)
        let event = pushTempRoot(try [typeText, tempRoot(at: options)].withUnsafeBufferPointer {
            try constructValue(tempRoot(at: constructor), args: $0)
        })
        guard let state = webState(tempRoot(at: event), .event) else { return tempRoot(at: event) }
        try setEventFlags(pushTempRoot(state), atoms, add: EventFlag.trusted)
        return tempRoot(at: event)
    }

    // MARK: - EventTarget

    private func defineEventTargetClass(_ atoms: WebEventAtoms, _ event: WebClass) throws -> WebClass {
        // A field with listeners exists after the first call of addEventListener.
        let target = try defineWebClass("EventTarget", .eventTarget, fields: 1) { _ in }
        try defineWebMethod(target, "addEventListener", length: 2) { call in
            try call.requireArguments("type", "listener")
            try call.vm.addListener(call, atoms)
            return .undefined
        }
        try defineWebMethod(target, "removeEventListener", length: 2) { call in
            let vm = call.vm
            try call.requireArguments("type", "listener")
            let type = vm.pushTempRoot(try vm.toStringValue(call.argument(0)))
            let options = call.argument(2)
            let isCapture = options.isObject || options.isClosure
                ? vm.isTruthy(try vm.getPropertyThrowing(options, atomId: vm.internAtom("capture"))) : vm.isTruthy(options)
            if let listener = vm.findListener(call.state, atoms, type: type, callback: call.root(1), isCapture: isCapture) {
                try vm.removeListener(at: vm.pushTempRoot(listener), target: call.object, atoms)
            }
            return .undefined
        }
        try defineWebMethod(target, "dispatchEvent", length: 1) { call in
            let vm = call.vm
            try call.requireArguments("event")
            guard let state = vm.webState(call.argument(0), .event) else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"event\" argument must be an instance of Event.")
            }
            let event = vm.pushTempRoot(state)
            if vm.eventFlags(event, atoms) & EventFlag.dispatching != 0 {
                throw VMError.jsException("InvalidStateError: The event is already being dispatched")
            }
            try vm.setEventFlags(event, atoms, remove: EventFlag.trusted)
            return .bool(try vm.dispatchWebEvent(at: call.root(0), to: call.object))
        }
        return target
    }

    private func listenerFlags(_ listener: Int, _ atoms: WebEventAtoms) -> Int { Int(webField(listener, atoms.flags).asNumber ?? 0) }

    /// `addEventListener(type, callback, options)`
    private func addListener(_ call: WebCall, _ atoms: WebEventAtoms) throws {
        let type = pushTempRoot(try toStringValue(call.argument(0)))
        let options = call.argument(2)
        var flags = 0
        let signal = pushTempRoot(.undefined)
        if options.isObject || options.isClosure {
            for (name, flag) in [("capture", ListenerFlag.capture), ("once", ListenerFlag.once), ("passive", ListenerFlag.passive)]
            where isTruthy(try dictionaryMember(call.root(2), name)) {
                flags |= flag
            }
            setTempRoot(at: signal, to: try dictionaryMember(call.root(2), "signal"))
            if !tempRoot(at: signal).isUndefined {
                try requireSignal(at: signal, "options.signal")
                if try refreshSignal(at: signal, atoms) { return }
            }
        } else if isTruthy(options) {
            flags = ListenerFlag.capture
        }
        let callback = call.argument(1)
        if callback.isUndefined || callback.isNull { return }
        guard callback.isObject || callback.isClosure else {
            throw try webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"listener\" argument must be an instance of EventListener.")
        }
        if findListener(call.state, atoms, type: type, callback: call.root(1), isCapture: flags & ListenerFlag.capture != 0) != nil { return }
        _ = try appendListener(to: call.object, atoms, type: type, callback: call.root(1), flags: flags, signal: signal)
    }

    /// Adds a listener at the end of the list, and returns the temp root of it.
    private func appendListener(to target: Int, _ atoms: WebEventAtoms, type: Int, callback: Int, flags: Int, signal: Int?) throws -> Int {
        guard let state = webState(tempRoot(at: target), .eventTarget) else { return pushTempRoot(.undefined) }
        let stateRoot = pushTempRoot(state)
        let listener = pushTempRoot(.object(try allocObjectCell(inlineCap: 5, proto: .null)))
        try setWebField(listener, atoms.type, tempRoot(at: type))
        try setWebField(listener, atoms.callback, tempRoot(at: callback))
        try setWebField(listener, atoms.flags, .number(Double(flags)))
        if !webField(stateRoot, atoms.listeners).isObject {
            try setWebField(stateRoot, atoms.listeners, try allocSVArray(capacity: 2))
        }
        try arrayPush(arrayVal: webField(stateRoot, atoms.listeners), element: tempRoot(at: listener))
        if let signal, !tempRoot(at: signal).isUndefined {
            // The abort step of this signal removes the listener.
            let step = pushTempRoot(.object(try allocObjectCell(inlineCap: 2, proto: .null)))
            try setWebField(step, atoms.target, tempRoot(at: target))
            try setWebField(step, atoms.callback, tempRoot(at: listener))
            try addAbortStep(tempRoot(at: step), toSignalAt: signal)
            try setWebField(listener, atoms.signal, tempRoot(at: signal))
            try setWebField(listener, atoms.step, tempRoot(at: step))
        }
        if isWebObject(tempRoot(at: target), .abortSignal) { try updateFollowing(at: target, atoms) }
        return listener
    }

    private func findListener(_ state: Int, _ atoms: WebEventAtoms, type: Int, callback: Int, isCapture: Bool) -> JSValue? {
        let list = webField(state, atoms.listeners)
        guard list.isObject else { return nil }
        for i in 0..<getArrayLikeLength(list) {
            let listener = getIndexedElement(list, index: i)
            guard getProperty(listener, atomId: atoms.callback).raw == tempRoot(at: callback).raw,
                  isSameString(getProperty(listener, atomId: atoms.type), tempRoot(at: type)) else { continue }
            let flags = Int(getProperty(listener, atomId: atoms.flags).asNumber ?? 0)
            if (flags & ListenerFlag.capture != 0) == isCapture, flags & ListenerFlag.handler == 0 { return listener }
        }
        return nil
    }

    /// Removes the listener at the temp root. The target gets a new list, because a dispatch can use the old one.
    private func removeListener(at listener: Int, target: Int, _ atoms: WebEventAtoms) throws {
        let flags = listenerFlags(listener, atoms)
        guard flags & ListenerFlag.removed == 0, let state = webState(tempRoot(at: target), .eventTarget) else { return }
        let mark = pushTempRoot(state)
        defer { popTempRoots(to: mark) }
        try setWebField(listener, atoms.flags, .number(Double(flags | ListenerFlag.removed)))
        try removeElement(tempRoot(at: listener), fromField: atoms.listeners, of: mark)
        let signal = webField(listener, atoms.signal)
        if signal.isObject {
            let signalRoot = pushTempRoot(signal)
            try removeAbortStep(webField(listener, atoms.step), fromSignalAt: signalRoot)
        }
        if isWebObject(tempRoot(at: target), .abortSignal) { try updateFollowing(at: target, atoms) }
    }

    /// Replaces the array in the field with a copy that does not have `element`. An empty array becomes undefined.
    private func removeElement(_ element: JSValue, fromField field: UInt32, of state: Int) throws {
        let list = pushTempRoot(webField(state, field))
        defer { popTempRoots(to: list) }
        guard tempRoot(at: list).isObject else { return }
        let elementRoot = pushTempRoot(element)
        let count = getArrayLikeLength(tempRoot(at: list))
        let copy = pushTempRoot(try allocSVArray(capacity: max(count - 1, 1)))
        for i in 0..<count {
            let value = getIndexedElement(tempRoot(at: list), index: i)
            if value.raw != tempRoot(at: elementRoot).raw { try arrayPush(arrayVal: tempRoot(at: copy), element: value) }
        }
        try setWebField(state, field, getArrayLikeLength(tempRoot(at: copy)) == 0 ? .undefined : tempRoot(at: copy))
    }

    /// Calls the listeners of the target at the temp root `target` for the event at the temp root `event`. The result is
    /// false when a listener canceled the event. A listener that throws does not stop the other listeners.
    @discardableResult
    func dispatchWebEvent(at event: Int, to target: Int) throws -> Bool {
        let atoms = WebEventAtoms(self)
        guard let eventState = webState(tempRoot(at: event), .event), let targetState = webState(tempRoot(at: target), .eventTarget) else { return true }
        let state = pushTempRoot(eventState)
        defer { popTempRoots(to: state) }
        let list = pushTempRoot(getProperty(targetState, atomId: atoms.listeners))
        try setWebField(state, atoms.target, tempRoot(at: target))
        try setEventFlags(state, atoms, add: EventFlag.dispatching)
        if tempRoot(at: list).isObject {
            // Listeners that are added during the dispatch come after the first `count` ones.
            let count = getArrayLikeLength(tempRoot(at: list))
            let type = pushTempRoot(webField(state, atoms.type))
            for phase in [ListenerFlag.capture, 0] where eventFlags(state, atoms) & EventFlag.stopped == 0 {
                for i in 0..<count {
                    let listener = pushTempRoot(getIndexedElement(tempRoot(at: list), index: i))
                    defer { popTempRoots(to: listener) }
                    let flags = listenerFlags(listener, atoms)
                    guard flags & ListenerFlag.capture == phase, flags & ListenerFlag.removed == 0,
                          isSameString(webField(listener, atoms.type), tempRoot(at: type)) else { continue }
                    if flags & ListenerFlag.once != 0 { try removeListener(at: listener, target: target, atoms) }
                    try callListener(at: listener, flags, event: event, state: state, target: target, atoms)
                    if eventFlags(state, atoms) & EventFlag.stoppedNow != 0 { break }
                }
            }
        }
        try setEventFlags(state, atoms, remove: EventFlag.dispatching | EventFlag.stopped | EventFlag.stoppedNow)
        return eventFlags(state, atoms) & EventFlag.canceled == 0
    }

    private func callListener(at listener: Int, _ flags: Int, event: Int, state: Int, target: Int, _ atoms: WebEventAtoms) throws {
        if flags & ListenerFlag.passive != 0 { try setEventFlags(state, atoms, add: EventFlag.inPassiveListener) }
        do {
            let callback = webField(listener, atoms.callback)
            if isCallable(callback) || flags & ListenerFlag.handler != 0 {
                if isCallable(callback) { _ = try call(callback, thisVal: tempRoot(at: target), args: [tempRoot(at: event)]) }
            } else {
                let method = try getPropertyThrowing(callback, atomId: internAtom("handleEvent"))
                guard isCallable(method) else { throw VMError.jsException("TypeError: The property \"handleEvent\" of the listener is not a function") }
                _ = try call(method, thisVal: webField(listener, atoms.callback), args: [tempRoot(at: event)])
            }
        } catch VMError.jsException(let message) {
            let error = pushTempRoot(try takePendingExceptionValue() ?? makeErrorFromExceptionMessage(message))
            try reportUncaughtValue(at: error)
        }
        if flags & ListenerFlag.passive != 0 { try setEventFlags(state, atoms, remove: EventFlag.inPassiveListener) }
    }

    /// Defines the attribute `on<type>` (an event handler). Its function is a listener with a place in the list.
    func defineEventHandler(_ type: String, on webClass: WebClass) throws {
        try defineEventHandler(type, on: webClass.prototype(self), brand: webClass.brand, className: webClass.name)
    }

    func defineEventHandler(_ type: String, on prototype: HeapPtr32, brand: WebBrand, className: String) throws {
        let atoms = WebEventAtoms(self), field = internAtom("on\(type)")
        func state(_ vm: JSVM, _ this: JSValue) throws -> JSValue {
            guard let state = vm.webState(this, brand) else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_THIS", "Value of \"this\" must be of type \(className)")
            }
            return state
        }
        try defineAccessor(on: prototype, name: "on\(type)", getter: { vm, this, _ in
            let listener = vm.getProperty(try state(vm, this), atomId: field)
            return listener.isObject ? vm.getProperty(listener, atomId: atoms.callback) : .null
        }, setter: { vm, this, arguments in
            let target = vm.pushTempRoot(this)
            defer { vm.popTempRoots(to: target) }
            let callback = vm.pushTempRoot(arguments.first ?? .undefined)
            let stateRoot = vm.pushTempRoot(try state(vm, this))
            let old = vm.pushTempRoot(vm.webField(stateRoot, field))
            let isHandler = vm.tempRoot(at: callback).isObject || vm.tempRoot(at: callback).isClosure
            if vm.tempRoot(at: old).isObject {
                if isHandler {
                    try vm.setWebField(old, atoms.callback, vm.tempRoot(at: callback))
                } else {
                    try vm.removeListener(at: old, target: target, atoms)
                    try vm.setWebField(stateRoot, field, .undefined)
                }
            } else if isHandler {
                let typeRoot = vm.pushTempRoot(try vm.allocString(type))
                let listener = try vm.appendListener(to: target, atoms, type: typeRoot, callback: callback, flags: ListenerFlag.handler, signal: nil)
                try vm.setWebField(stateRoot, field, vm.tempRoot(at: listener))
            }
            return .undefined
        }, attrs: [.enumerable, .configurable])
    }

    // MARK: - AbortSignal

    private func requireSignal(at root: Int, _ name: String) throws {
        guard isWebObject(tempRoot(at: root), .abortSignal) else {
            throw try webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"\(name)\" property must be an instance of AbortSignal.")
        }
    }

    private func defineAbortSignalClass(_ atoms: WebEventAtoms, _ target: WebClass) throws -> WebClass {
        let signal = try defineWebClass("AbortSignal", .abortSignal, extends: target, construct: nil)
        try defineWebAccessor(signal, "aborted", get: { .bool(try $0.vm.refreshSignal(at: $0.object, atoms)) })
        try defineWebAccessor(signal, "reason", get: { call in
            _ = try call.vm.refreshSignal(at: call.object, atoms)
            return call.vm.webField(call.state, atoms.reason)
        })
        try defineWebMethod(signal, "throwIfAborted") { call in
            if try call.vm.refreshSignal(at: call.object, atoms) { throw call.vm.throwJSValue(call.vm.webField(call.state, atoms.reason)) }
            return .undefined
        }
        try defineEventHandler("abort", on: signal)

        try defineWebStatic(signal, "abort") { call in
            let vm = call.vm
            let reason = try vm.abortReason(call)
            return try vm.makeWebObject(signal) { _, state in
                try vm.setWebField(state, atoms.aborted, .bool(true))
                try vm.setWebField(state, atoms.reason, vm.tempRoot(at: reason))
            }
        }
        let timeoutStep = pinOldIntrinsicRoot(try registerNativeFunction({ vm, _, arguments in
            let signal = vm.pushTempRoot(arguments.first ?? .undefined)
            defer { vm.popTempRoots(to: signal) }
            let reason = vm.pushTempRoot(try vm.makeDOMException(name: "TimeoutError", message: "The operation was aborted due to timeout"))
            try vm.abortSignal(at: signal, reason: reason)
            return .undefined
        }, name: "", length: 1))
        try defineWebStatic(signal, "timeout", length: 1) { call in
            let vm = call.vm
            try call.requireArguments("delay")
            let delay = try vm.toNumberThrowing(call.argument(0))
            guard delay >= 0, delay <= 9_007_199_254_740_991 else {
                throw try vm.webError("RangeError", code: "ERR_OUT_OF_RANGE", "The value of \"delay\" is out of range.")
            }
            let object = vm.pushTempRoot(try vm.makeWebObject(signal) { _, _ in })
            vm.ensureEventLoop().timers.scheduleInBackground(
                on: vm, milliseconds: delay.rounded(.down), function: vm.getOldIntrinsicRoot(timeoutStep), argument: vm.tempRoot(at: object))
            return vm.tempRoot(at: object)
        }
        try defineWebStatic(signal, "any", length: 1) { call in
            let vm = call.vm
            try call.requireArguments("signals")
            guard let list = try vm.listFromIterable(at: call.root(0)) else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"signals\" argument must be an instance of Array.")
            }
            return try vm.anySignal(signal, of: vm.pushTempRoot(list), atoms)
        }
        return signal
    }

    /// The temp root of the reason of a call `abort(reason)`.
    private func abortReason(_ call: WebCall) throws -> Int {
        pushTempRoot(call.argument(0).isUndefined
            ? try makeDOMException(name: "AbortError", message: "This operation was aborted") : call.argument(0))
    }

    /// `AbortSignal.any(list)`. The new signal keeps its sources, and it looks at them when script code reads it. A source
    /// keeps the new signal only while that has listeners or abort steps.
    private func anySignal(_ signalClass: WebClass, of list: Int, _ atoms: WebEventAtoms) throws -> JSValue {
        let count = getArrayLikeLength(tempRoot(at: list))
        for i in 0..<count where !isWebObject(getIndexedElement(tempRoot(at: list), index: i), .abortSignal) {
            throw try webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"signals[\(i)]\" argument must be an instance of AbortSignal.")
        }
        return try makeWebObject(signalClass) { _, state in
            let sources = pushTempRoot(try allocSVArray(capacity: count))
            for i in 0..<count {
                let source = pushTempRoot(getIndexedElement(tempRoot(at: list), index: i))
                defer { popTempRoots(to: source) }
                let sourceState = pushTempRoot(webState(tempRoot(at: source), .abortSignal)!)
                if try refreshSignal(at: source, atoms) {
                    try setWebField(state, atoms.aborted, .bool(true))
                    try setWebField(state, atoms.reason, webField(sourceState, atoms.reason))
                    return
                }
                let inner = pushTempRoot(webField(sourceState, atoms.sources))
                if tempRoot(at: inner).isObject {
                    for j in 0..<getArrayLikeLength(tempRoot(at: inner)) {
                        try pushIfMissing(getIndexedElement(tempRoot(at: inner), index: j), to: sources)
                    }
                } else {
                    try pushIfMissing(tempRoot(at: source), to: sources)
                }
            }
            try setWebField(state, atoms.sources, tempRoot(at: sources))
        }
    }

    private func pushIfMissing(_ value: JSValue, to array: Int) throws {
        let list = tempRoot(at: array)
        for i in 0..<getArrayLikeLength(list) where getIndexedElement(list, index: i).raw == value.raw { return }
        try arrayPush(arrayVal: list, element: value)
    }

    /// True when the signal at the temp root is aborted. A signal of `AbortSignal.any` takes the reason of the source that
    /// was aborted first.
    private func refreshSignal(at signal: Int, _ atoms: WebEventAtoms) throws -> Bool {
        guard let value = webState(tempRoot(at: signal), .abortSignal) else { return false }
        let state = pushTempRoot(value)
        defer { popTempRoots(to: state) }
        if webField(state, atoms.aborted).asBool == true { return true }
        let sources = webField(state, atoms.sources)
        guard sources.isObject else { return false }
        var first: (order: Double, reason: JSValue)?
        for i in 0..<getArrayLikeLength(sources) {
            guard let source = webState(getIndexedElement(sources, index: i), .abortSignal), getProperty(source, atomId: atoms.aborted).asBool == true else { continue }
            let order = getProperty(source, atomId: atoms.order).asNumber ?? 0
            if first == nil || order < first!.order { first = (order, getProperty(source, atomId: atoms.reason)) }
        }
        guard let first else { return false }
        try setWebField(state, atoms.reason, first.reason)
        try setWebField(state, atoms.aborted, .bool(true))
        return true
    }

    /// Aborts the signal at the temp root, and then the signals of `AbortSignal.any` that wait for it.
    func abortSignal(at signal: Int, reason: Int) throws {
        let atoms = WebEventAtoms(self)
        guard try !refreshSignal(at: signal, atoms), let value = webState(tempRoot(at: signal), .abortSignal) else { return }
        let state = pushTempRoot(value)
        defer { popTempRoots(to: state) }
        // The number of aborted signals is in the class, so forks and rollbacks have their own number.
        let counter = pushTempRoot(getGlobal(JSVM.webEventClassesGlobalName))
        let order = (webField(counter, atoms.order).asNumber ?? 0) + 1
        try setWebField(counter, atoms.order, .number(order))
        try setWebField(state, atoms.order, .number(order))
        try setWebField(state, atoms.reason, tempRoot(at: reason))
        try setWebField(state, atoms.aborted, .bool(true))
        let followers = pushTempRoot(webField(state, atoms.followers))
        try setWebField(state, atoms.followers, .undefined)
        try runAbortSteps(at: signal, state: state, atoms)
        guard tempRoot(at: followers).isObject else { return }
        for i in 0..<getArrayLikeLength(tempRoot(at: followers)) {
            let follower = pushTempRoot(getIndexedElement(tempRoot(at: followers), index: i))
            defer { popTempRoots(to: follower) }
            if try refreshSignal(at: follower, atoms), let followerState = webState(tempRoot(at: follower), .abortSignal) {
                try runAbortSteps(at: follower, state: pushTempRoot(followerState), atoms)
            }
        }
    }

    /// Runs the abort steps of an aborted signal, and then dispatches `abort`. A second call finds no steps and no listeners.
    private func runAbortSteps(at signal: Int, state: Int, _ atoms: WebEventAtoms) throws {
        let steps = pushTempRoot(webField(state, atoms.steps))
        defer { popTempRoots(to: steps) }
        // The sources are not necessary any more. Without them, this signal does not wait again.
        let isFirstRun = webField(state, atoms.sources).isObject || webField(state, atoms.order).isNumber
        guard isFirstRun else { return }
        try setWebField(state, atoms.steps, .undefined)
        if tempRoot(at: steps).isObject {
            for i in 0..<getArrayLikeLength(tempRoot(at: steps)) {
                let step = pushTempRoot(getIndexedElement(tempRoot(at: steps), index: i))
                defer { popTempRoots(to: step) }
                if isCallable(tempRoot(at: step)) {
                    _ = try call(tempRoot(at: step), args: [webField(state, atoms.reason)])
                } else {
                    let target = pushTempRoot(webField(step, atoms.target))
                    let listener = pushTempRoot(webField(step, atoms.callback))
                    try removeListener(at: listener, target: target, atoms)
                }
            }
        }
        let listeners = webField(state, atoms.listeners)
        if webField(state, atoms.sources).isObject { try setWebField(state, atoms.sources, .null) }
        guard listeners.isObject else { return }
        let event = pushTempRoot(try makeTrustedEvent("Event", type: "abort"))
        try dispatchWebEvent(at: event, to: signal)
    }

    /// A signal of `AbortSignal.any` with listeners or steps is in the list `followers` of its sources.
    private func updateFollowing(at signal: Int, _ atoms: WebEventAtoms) throws {
        guard let value = webState(tempRoot(at: signal), .abortSignal) else { return }
        let state = pushTempRoot(value)
        defer { popTempRoots(to: state) }
        let sources = pushTempRoot(webField(state, atoms.sources))
        guard tempRoot(at: sources).isObject else { return }
        let isAborted = try refreshSignal(at: signal, atoms)
        let isWaiting = !isAborted && (webField(state, atoms.listeners).isObject || webField(state, atoms.steps).isObject)
        for i in 0..<getArrayLikeLength(tempRoot(at: sources)) {
            guard let sourceValue = webState(getIndexedElement(tempRoot(at: sources), index: i), .abortSignal) else { continue }
            let source = pushTempRoot(sourceValue)
            defer { popTempRoots(to: source) }
            if isWaiting {
                if !webField(source, atoms.followers).isObject { try setWebField(source, atoms.followers, try allocSVArray(capacity: 1)) }
                try pushIfMissing(tempRoot(at: signal), to: pushTempRoot(webField(source, atoms.followers)))
            } else {
                try removeElement(tempRoot(at: signal), fromField: atoms.followers, of: source)
            }
        }
    }

    // MARK: Signals in other functions

    /// Adds a step for the abort of a signal that is not aborted: a function that gets the reason, or an object with a target
    /// and a listener to remove.
    func addAbortStep(_ step: JSValue, toSignalAt signal: Int) throws {
        let atoms = WebEventAtoms(self)
        guard let value = webState(tempRoot(at: signal), .abortSignal) else { return }
        let stepRoot = pushTempRoot(step)
        defer { popTempRoots(to: stepRoot) }
        let state = pushTempRoot(value)
        if !webField(state, atoms.steps).isObject { try setWebField(state, atoms.steps, try allocSVArray(capacity: 1)) }
        try arrayPush(arrayVal: webField(state, atoms.steps), element: tempRoot(at: stepRoot))
        try updateFollowing(at: signal, atoms)
    }

    func removeAbortStep(_ step: JSValue, fromSignalAt signal: Int) throws {
        let atoms = WebEventAtoms(self)
        let stepRoot = pushTempRoot(step)
        defer { popTempRoots(to: stepRoot) }
        guard let value = webState(tempRoot(at: signal), .abortSignal) else { return }
        try removeElement(tempRoot(at: stepRoot), fromField: atoms.steps, of: pushTempRoot(value))
        try updateFollowing(at: signal, atoms)
    }

    /// The reason of an aborted signal, or nil for a signal that is not aborted.
    func abortReason(ofSignalAt signal: Int) throws -> JSValue? {
        let atoms = WebEventAtoms(self)
        guard try refreshSignal(at: signal, atoms), let state = webState(tempRoot(at: signal), .abortSignal) else { return nil }
        return getProperty(state, atomId: atoms.reason)
    }

    /// A new signal that is aborted when the signal at the temp root is aborted.
    func makeAbortSignal(following source: Int?) throws -> JSValue {
        try call(webEventClass("follow"), args: [source.map { tempRoot(at: $0) } ?? .undefined])
    }

    // MARK: - AbortController

    private func defineAbortControllerClass(_ atoms: WebEventAtoms, _ signalClass: WebClass) throws -> WebClass {
        let controller = try defineWebClass("AbortController", .abortController, fields: 1) { call in
            let signal = try call.vm.makeWebObject(signalClass) { _, _ in }
            try call.vm.setWebField(call.state, atoms.signal, signal)
        }
        try defineWebFields(controller, "signal")
        try defineWebMethod(controller, "abort") { call in
            let vm = call.vm
            let signal = vm.pushTempRoot(vm.webField(call.state, atoms.signal))
            if try vm.abortReason(ofSignalAt: signal) == nil { try vm.abortSignal(at: signal, reason: try vm.abortReason(call)) }
            return .undefined
        }
        return controller
    }
}
