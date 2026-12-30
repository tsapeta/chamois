import CChamoisABI
import ChamoisCore
import Foundation

// Rejected promises that have no handler (HostPromiseRejectionTracker, ECMA-262 27.2.1.9).

extension JSVM {
    /// Calls `onReject(promise, reason)` when a promise without a handler is rejected, and `onHandle(promise)`
    /// when a promise that `onReject` got receives its first handler. The calls are synchronous, in the
    /// middle of the operation of the promise. The VM ignores the results and the exceptions of the functions.
    ///
    /// The functions stay with the heap: checkpoints, forks, and snapshots have them too. `undefined`
    /// removes a function.
    // @ref LLP 0007#promise-rejections -- the functions are properties of an intrinsic function
    @_spi(ChamoisInternal)
    public func setPromiseRejectionHooks(onReject: JSValue, onHandle: JSValue) throws {
        try withBoundary {
            guard promiseSettleFn.isObject else { return }
            let mark = pushTempRoot(onReject)
            let handleIdx = pushTempRoot(onHandle)
            defer { popTempRoots(to: mark) }
            try setProperty(promiseSettleFn, atomId: atom(.promiseRejectHook), value: tempRoot(at: mark))
            try setProperty(promiseSettleFn, atomId: atom(.promiseHandleHook), value: tempRoot(at: handleIdx))
            cStateDirty = true
            syncToC()
        }
    }

    /// `CH_REJECTIONS_HOOKS` after a call of `setPromiseRejectionHooks` (`ChVmState.promiseRejectionHooks`). The heap
    /// is the only place that knows it, so a rollback, a fork, and a snapshot need no code for it.
    var promiseRejectionHooksFlag: UInt32 {
        guard promiseSettleFn.isObject, let ptr = promiseSettleFn.asPtr, !ptr.isNull else { return 0 }
        let props = heap.rawPtr(ptr).load(as: ChNativeFnCell.self).hostId
        guard props != 0 else { return 0 }
        let shape = heap.rawPtr(HeapPtr32(unchecked: props)).load(as: ChCellHeader.self).extra
        return shapes.lookupSlot(shapeId: shape, atomId: atom(.promiseRejectHook)) != nil ? CH_REJECTIONS_HOOKS : 0
    }

    /// True when the host must know about a rejection without a handler.
    var tracksPromiseRejections: Bool {
        uncaughtErrorHandler != nil
            || statePtr.pointee.promiseRejectionHooks != 0 && isCallable(getProperty(promiseSettleFn, atomId: atom(.promiseRejectHook)))
    }

    /// Calls the function `hook` of `setPromiseRejectionHooks` with the roots at `args`. Only errors that
    /// stop the program (memory, fuel) leave this function.
    func callPromiseRejectionHook(_ hook: KnownAtom, args: Int...) throws {
        let function = getProperty(promiseSettleFn, atomId: atom(hook))
        guard isCallable(function) else { return }
        do {
            _ = try call(function, thisVal: .undefined, args: args.map { tempRoot(at: $0) })
        } catch VMError.jsException {
            _ = takePendingExceptionValue()
        }
    }
}

// MARK: - Errors that no script code handles

/// An error of a program that no script code handles. An `UncaughtErrorHandler` throws it to end the program.
@_spi(ChamoisInternal)
public struct UncaughtScriptError: Error, CustomStringConvertible {
    /// The text for the user: "Uncaught", and the stack of the error.
    public let description: String
    public let name: String
    public let message: String
    public let stack: String

    public init(description: String, name: String, message: String, stack: String) {
        self.description = description
        self.name = name
        self.message = message
        self.stack = stack
    }
}

/// What a host does with errors that no script code handles (`JSVM.uncaughtErrorHandler`). A function that throws a
/// `VMError.jsException` gives its error to `uncaughtException`. All other errors end the event loop.
// @ref LLP 0007#uncaught-errors -- the event loop calls these functions, and not the operation of the promise
@_spi(ChamoisInternal)
public protocol UncaughtErrorHandler: AnyObject {
    /// The promise was rejected, and it had no handler at the end of the microtasks.
    func unhandledRejection(_ vm: JSVM, promise: JSValue, reason: JSValue) throws
    /// A promise got a handler after the call of `unhandledRejection`.
    func rejectionHandled(_ vm: JSVM, promise: JSValue) throws
    /// A callback of the event loop threw `error`. The event loop continues when this function returns.
    func uncaughtException(_ vm: JSVM, error: JSValue) throws
}

extension JSVM {
    /// Adds the promise at the temp root to the list of rejected promises (`ChVmState.rejectedPromises`), like
    /// ch_interp_settle_promise.
    func addRejectedPromise(at rootIdx: Int) {
        guard uncaughtErrorHandler != nil else { return }
        let state = statePtr
        if state.pointee.rejectedCount == state.pointee.rejectedCap {
            // Most promises get a handler soon, for example from `await`.
            if !isReportingRejections {
                let list = state.pointee.rejectedPromises
                var kept: UInt32 = 0
                for i in 0..<Int(state.pointee.rejectedCount) where rejectionMark(JSValue(raw: list![i])) == true {
                    list![Int(kept)] = list![i]
                    kept += 1
                }
                state.pointee.rejectedCount = kept
            }
            if state.pointee.rejectedCount * 2 >= state.pointee.rejectedCap {
                let cap = max(state.pointee.rejectedCap * 2, 256)
                state.pointee.rejectedPromises = realloc(state.pointee.rejectedPromises, Int(cap) * MemoryLayout<UInt64>.stride)!
                    .assumingMemoryBound(to: UInt64.self)
                state.pointee.rejectedCap = cap
            }
        }
        state.pointee.rejectedPromises![Int(state.pointee.rejectedCount)] = tempRoot(at: rootIdx).raw
        state.pointee.rejectedCount += 1
    }

    /// The mark of a rejected promise without a handler: `true` before the report to the host, and `false` after it.
    /// `nil` for all other promises.
    func rejectionMark(_ promise: JSValue) -> Bool? {
        guard promise.isObject, let ptr = promise.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr), header = raw.load(as: ChCellHeader.self)
        if UInt32(header.kind) == CH_CELL_OBJECT, header.extra == promiseShapeId, header.aux > 2 {
            // The slot `reactions`
            let mark = raw.load(fromByteOffset: MemoryLayout<ChObjectCell>.stride + 8, as: UInt32.self)
            return mark == CH_SV_TRUE ? true : mark == CH_SV_FALSE ? false : nil
        }
        return getProperty(promise, atomId: internAtom(JSVM.promiseReactionsAtomName)).asBool
    }

    /// Runs `body`, a task of the event loop. The handler of the host gets an exception that leaves it.
    @_spi(ChamoisInternal)
    public func runHostTask(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch VMError.jsException(let message) {
            guard let handler = uncaughtErrorHandler else { throw VMError.jsException(message) }
            let error = try takePendingExceptionValue() ?? makeErrorFromExceptionMessage(message)
            let mark = pushTempRoot(error)
            defer { popTempRoots(to: mark) }
            try handler.uncaughtException(self, error: error)
        }
    }

    /// Runs all microtasks, and then gives the rejected promises without a handler to the host, until nothing is left.
    // @ref LLP 0007#uncaught-errors -- a handler that is added in a microtask is not too late
    @_spi(ChamoisInternal)
    public func drainHostMicrotasks() throws {
        guard let handler = uncaughtErrorHandler else {
            try drainMicrotasks()
            return
        }
        repeat {
            var isDone = false
            while !isDone {
                try runHostTask {
                    try drainMicrotasks()
                    isDone = true
                }
            }
        } while try reportRejections(to: handler)
    }

    /// Returns true when the handler got at least one promise.
    private func reportRejections(to handler: any UncaughtErrorHandler) throws -> Bool {
        var reported = false
        while !lateHandledPromises.isEmpty {
            let mark = pushTempRoot(lateHandledPromises.removeFirst())
            defer { popTempRoots(to: mark) }
            reported = true
            try runHostTask { try handler.rejectionHandled(self, promise: tempRoot(at: mark)) }
        }
        let count = Int(statePtr.pointee.rejectedCount)
        guard count > 0 else { return reported }
        isReportingRejections = true
        defer {
            isReportingRejections = false
            // Promises that the handler rejected are at the end of the list. The list is empty when the handler removed itself.
            let left = max(Int(statePtr.pointee.rejectedCount) - count, 0)
            let list = statePtr.pointee.rejectedPromises!
            memmove(list, list + count, left * MemoryLayout<UInt64>.stride)
            statePtr.pointee.rejectedCount = UInt32(left)
        }
        for i in 0..<count where i < Int(statePtr.pointee.rejectedCount) {
            let promise = JSValue(raw: statePtr.pointee.rejectedPromises![i])
            guard rejectionMark(promise) == true else { continue }
            let mark = pushTempRoot(promise)
            defer { popTempRoots(to: mark) }
            reported = true
            try defineOwnProperty(promise, atomId: internAtom(JSVM.promiseReactionsAtomName), value: .bool(false), attrs: [.writable])
            let reason = getProperty(tempRoot(at: mark), atomId: internAtom(JSVM.promiseResultAtomName))
            try runHostTask { try handler.unhandledRejection(self, promise: tempRoot(at: mark), reason: reason) }
        }
        return reported
    }
}
