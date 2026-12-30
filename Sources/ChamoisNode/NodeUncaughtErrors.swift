import Chamois
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// Handles the errors that no script code handles like Node.js: the listeners of `process` get them
/// (`unhandledRejection`, `rejectionHandled`, `uncaughtExceptionMonitor`, `uncaughtException`). When no listener handles
/// an error, the event `exit` runs, and the functions throw an `UncaughtScriptError`.
// @ref LLP 0007#uncaught-errors -- the order of the events is the order of Node.js
@_spi(ChamoisInternal)
public final class NodeUncaughtErrorHandler: UncaughtErrorHandler {
    /// The text for a value that is not an error.
    private let describe: (JSVM, JSValue) -> String
    /// The promise of the main module. Node.js ends the program when it is rejected, without the event
    /// `unhandledRejection`.
    private var mainPromise: HostRoot?

    public init(describe: @escaping (JSVM, JSValue) -> String) {
        self.describe = describe
    }

    public func setMainPromise(_ promise: JSValue, on vm: JSVM) {
        if let mainPromise { vm.unpinRoot(mainPromise) }
        mainPromise = vm.pinRoot(promise)
    }

    public func unhandledRejection(_ vm: JSVM, promise: JSValue, reason: JSValue) throws {
        let promiseIdx = vm.pushTempRoot(promise)
        defer { vm.popTempRoots(to: promiseIdx) }
        let reasonIdx = vm.pushTempRoot(reason)
        let isMain = mainPromise.map { vm.getRoot($0) == promise } ?? false
        if !isMain, try NodeProcess.emit("unhandledRejection", [reasonIdx, promiseIdx], on: vm) { return }
        try report(vm, valueIdx: reasonIdx, isRejection: true)
    }

    public func rejectionHandled(_ vm: JSVM, promise: JSValue) throws {
        let promiseIdx = vm.pushTempRoot(promise)
        defer { vm.popTempRoots(to: promiseIdx) }
        _ = try NodeProcess.emit("rejectionHandled", [promiseIdx], on: vm)
    }

    public func uncaughtException(_ vm: JSVM, error: JSValue) throws {
        let errorIdx = vm.pushTempRoot(error)
        defer { vm.popTempRoots(to: errorIdx) }
        do {
            try report(vm, valueIdx: errorIdx, isRejection: false)
        } catch VMError.jsException(let message) {
            // A listener threw an error. Node.js then ends the program with this error.
            let error = vm.pushTempRoot(try vm.takePendingExceptionValue() ?? vm.makeError(name: "Error", message: message))
            try end(vm, valueIdx: error, errorIdx: error, isRejection: false)
        }
    }

    private func report(_ vm: JSVM, valueIdx: Int, isRejection: Bool) throws {
        // The listeners get an error, also for `reject("text")`.
        let errorIdx = isRejection && stack(of: vm.tempRoot(at: valueIdx), vm) == nil
            ? vm.pushTempRoot(try rejectionError(vm, reason: vm.tempRoot(at: valueIdx))) : valueIdx
        if NodeProcess.isRead(on: vm) {
            let originIdx = vm.pushTempRoot(try vm.allocString(isRejection ? "unhandledRejection" : "uncaughtException"))
            _ = try NodeProcess.emit("uncaughtExceptionMonitor", [errorIdx, originIdx], on: vm)
            if try NodeProcess.emit("uncaughtException", [errorIdx, originIdx], on: vm) { return }
        }
        try end(vm, valueIdx: valueIdx, errorIdx: errorIdx, isRejection: isRejection)
    }

    private func end(_ vm: JSVM, valueIdx: Int, errorIdx: Int, isRejection: Bool) throws -> Never {
        func text(_ property: String) -> String? {
            guard vm.tempRoot(at: errorIdx).isObject else { return nil }
            return vm.readString(vm.getProperty(vm.tempRoot(at: errorIdx), atomId: vm.internAtom(property)))
        }
        let display = vm.toDisplayString(vm.tempRoot(at: errorIdx))
        let (name, message, errorStack) = (text("name") ?? "Error", text("message") ?? display, text("stack") ?? display)
        var description = "Uncaught " + (isRejection ? "(in promise) " : "") + (stack(of: vm.tempRoot(at: valueIdx), vm) ?? describe(vm, vm.tempRoot(at: valueIdx)))
        var cause = vm.pushTempRoot(vm.tempRoot(at: valueIdx))
        for _ in 0..<8 {
            guard vm.tempRoot(at: cause).isObject else { break }
            cause = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: cause), atomId: vm.internAtom("cause")))
            guard let next = stack(of: vm.tempRoot(at: cause), vm) else { break }
            description += "\n[cause]: " + next
        }
        NodeProcess.emitExit(code: 1, on: vm)
        throw UncaughtScriptError(description: description, name: name, message: message, stack: errorStack)
    }

    /// The property `stack` of an error, or `nil` for all other values.
    private func stack(of value: JSValue, _ vm: JSVM) -> String? {
        guard value.isObject else { return nil }
        let stack = vm.getProperty(value, atomId: vm.internAtom("stack"))
        return stack.isString ? vm.readString(stack) : nil
    }

    /// The error that Node.js makes for a reason that is not an error.
    private func rejectionError(_ vm: JSVM, reason: JSValue) throws -> JSValue {
        var text = vm.toDisplayString(reason)
        if reason.isObject || reason.isClosure {
            let constructor = vm.getProperty(reason, atomId: vm.internAtom("constructor"))
            let name = constructor.isObject || constructor.isClosure ? vm.readString(vm.getProperty(constructor, atomId: vm.internAtom("name"))) : nil
            text = "#<\(name ?? "Object")>"
        }
        let error = try vm.makeError(name: "Error", message: "This error originated either by throwing inside of an async function "
            + "without a catch block, or by rejecting a promise which was not handled with .catch(). "
            + "The promise rejected with the reason \"\(text)\".")
        let mark = vm.pushTempRoot(error)
        defer { vm.popTempRoots(to: mark) }
        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "name", value: "UnhandledPromiseRejection", vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "code", value: "ERR_UNHANDLED_REJECTION", vm: vm)
        return vm.tempRoot(at: mark)
    }
}

extension NodeProcess {
    /// Calls `process.emit(event, ...)` with the temp roots at `args`. Returns false when no listener got the event.
    static func emit(_ event: String, _ args: [Int], on vm: JSVM) throws -> Bool {
        guard isRead(on: vm) else { return false }
        let mark = vm.pushTempRoot(vm.getGlobal(internalObjName))
        defer { vm.popTempRoots(to: mark) }
        let emitIdx = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("emit")))
        guard vm.isCallable(vm.tempRoot(at: emitIdx)) else { return false }
        let name = try vm.allocString(event)
        return vm.isTruthy(try vm.call(vm.tempRoot(at: emitIdx), thisVal: vm.tempRoot(at: mark), args: [name] + args.map { vm.tempRoot(at: $0) }))
    }

    /// False while nobody has read the lazy global `process`. Then it has no listeners.
    static func isRead(on vm: JSVM) -> Bool {
        vm.getGlobal(internalObjName).isObject
    }

    /// Runs the event `exit`, if it did not run before.
    static func emitExit(code: Int32, on vm: JSVM) {
        if isRead(on: vm) {
            _ = resolveAndEmitExit(vm: vm, thisVal: vm.getGlobal(internalObjName), arg: .number(Double(code)))
        }
        ChamoisPlatform.flushStdout()
    }
}
