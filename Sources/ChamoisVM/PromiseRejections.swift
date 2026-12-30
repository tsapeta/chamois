import CChamoisABI
import ChamoisCore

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

    /// 1 after a call of `setPromiseRejectionHooks` (`ChVmState.promiseRejectionHooks`). The heap is the
    /// only place that knows it, so a rollback, a fork, and a snapshot need no code for it.
    var promiseRejectionHooksFlag: UInt32 {
        guard promiseSettleFn.isObject, let ptr = promiseSettleFn.asPtr, !ptr.isNull else { return 0 }
        let props = heap.rawPtr(ptr).load(as: ChNativeFnCell.self).hostId
        guard props != 0 else { return 0 }
        let shape = heap.rawPtr(HeapPtr32(unchecked: props)).load(as: ChCellHeader.self).extra
        return shapes.lookupSlot(shapeId: shape, atomId: atom(.promiseRejectHook)) != nil ? 1 : 0
    }

    /// True when a rejection without a handler must call a function now.
    var tracksPromiseRejections: Bool {
        statePtr.pointee.promiseRejectionHooks != 0 && isCallable(getProperty(promiseSettleFn, atomId: atom(.promiseRejectHook)))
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
