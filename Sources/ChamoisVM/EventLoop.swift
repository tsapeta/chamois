import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore

/// Same-VM handle for a newly created ES `Promise` and its `resolve` / `reject` callbacks.
///
/// All three values are pinned as `HostRoot`s until settled or released via `release(in:)`.
/// Use `JSAsyncPromiseHandle` (via `JSEventLoop.makeAsyncPromise(on:)`) when settling a
/// Promise from a background thread or Swift concurrency `Task`.
// @ref LLP 0005#async-promise-bridge -- Bridges Swift async/await to JS Promise without blocking Swift cooperative threads
public struct JSPromiseCapability {
    public let promiseRoot: HostRoot
    public let resolveRoot: HostRoot
    public let rejectRoot: HostRoot

    public func promise(in vm: JSVM) -> JSValue {
        vm.getRoot(promiseRoot)
    }

    public func resolve(_ value: JSValue, in vm: JSVM) throws {
        defer { release(in: vm) }
        let mark = vm.pushTempRoot(value)
        defer { vm.popTempRoots(to: mark) }
        _ = try vm.call(vm.getRoot(resolveRoot), thisVal: .undefined, args: [vm.tempRoot(at: mark)])
    }

    public func reject(_ reason: JSValue, in vm: JSVM) throws {
        defer { release(in: vm) }
        let mark = vm.pushTempRoot(reason)
        defer { vm.popTempRoots(to: mark) }
        _ = try vm.call(vm.getRoot(rejectRoot), thisVal: .undefined, args: [vm.tempRoot(at: mark)])
    }

    public func reject(error: Error, in vm: JSVM) throws {
        let errVal = try vm.errorValue(from: error)
        try reject(errVal, in: vm)
    }

    public func release(in vm: JSVM) {
        vm.unpinRoot(promiseRoot)
        vm.unpinRoot(resolveRoot)
        vm.unpinRoot(rejectRoot)
    }
}

/// Thread-safe (`Sendable`) handle for settling a JS `Promise` from any Swift `Task` or background thread.
///
/// Created on the VM thread via `JSEventLoop.makeAsyncPromise(on:)`. Calling `resolve` or `reject`
/// posts a completion callback to the owning `JSEventLoop` and wakes it immediately so the VM
/// thread allocates any JS result values, settles the Promise, drains microtasks, and unpins roots.
/// If dropped without settling, `deinit` automatically posts a cleanup rejection so no `HostRoot`
/// leaks and the event loop never hangs.
public final class JSAsyncPromiseHandle: @unchecked Sendable {
    private let eventLoop: JSEventLoop
    private let resolveRoot: HostRoot
    private let rejectRoot: HostRoot
    private let settled = ChamoisLock<Bool>(initialState: false)

    init(eventLoop: JSEventLoop, resolveRoot: HostRoot, rejectRoot: HostRoot) {
        self.eventLoop = eventLoop
        self.resolveRoot = resolveRoot
        self.rejectRoot = rejectRoot
    }

    deinit {
        guard claimSettle() else { return }
        let resRoot = resolveRoot
        let rejRoot = rejectRoot
        eventLoop.postCompletion(
            work: { vm in
                defer {
                    vm.unpinRoot(resRoot)
                    vm.unpinRoot(rejRoot)
                }
                let errVal = try vm.makeError(name: "Error", message: "Async operation was cancelled before settling")
                let mark = vm.pushTempRoot(errVal)
                defer { vm.popTempRoots(to: mark) }
                _ = try vm.call(vm.getRoot(rejRoot), thisVal: .undefined, args: [vm.tempRoot(at: mark)])
            },
            cleanup: { vm in
                vm.unpinRoot(resRoot)
                vm.unpinRoot(rejRoot)
            }
        )
    }

    private func claimSettle() -> Bool {
        settled.withLock { isSettled in
            if isSettled { return false }
            isSettled = true
            return true
        }
    }

    /// Resolve the JS Promise by building its result value on the VM thread.
    /// If `makeValue` throws, the Promise is automatically rejected with the thrown error.
    public func resolve(_ makeValue: @escaping @Sendable (JSVM) throws -> JSValue) {
        guard claimSettle() else { return }
        let resRoot = resolveRoot
        let rejRoot = rejectRoot
        eventLoop.postCompletion(
            work: { vm in
                defer {
                    vm.unpinRoot(resRoot)
                    vm.unpinRoot(rejRoot)
                }
                do {
                    let val = try makeValue(vm)
                    let mark = vm.pushTempRoot(val)
                    defer { vm.popTempRoots(to: mark) }
                    _ = try vm.call(vm.getRoot(resRoot), thisVal: .undefined, args: [vm.tempRoot(at: mark)])
                } catch {
                    // A value that script code or `throwJSValue` threw stays the same value.
                    var thrown: JSValue?
                    if case VMError.jsException = error { thrown = vm.takePendingExceptionValue() }
                    let mark = vm.pushTempRoot(try thrown ?? vm.errorValue(from: error))
                    defer { vm.popTempRoots(to: mark) }
                    _ = try vm.call(vm.getRoot(rejRoot), thisVal: .undefined, args: [vm.tempRoot(at: mark)])
                }
            },
            cleanup: { vm in
                vm.unpinRoot(resRoot)
                vm.unpinRoot(rejRoot)
            }
        )
    }

    /// Resolve the JS Promise with `undefined`.
    public func resolveUndefined() {
        resolve { _ in .undefined }
    }

    /// Reject the JS Promise by building its rejection value on the VM thread.
    public func reject(_ makeReason: @escaping @Sendable (JSVM) throws -> JSValue) {
        guard claimSettle() else { return }
        let resRoot = resolveRoot
        let rejRoot = rejectRoot
        eventLoop.postCompletion(
            work: { vm in
                defer {
                    vm.unpinRoot(resRoot)
                    vm.unpinRoot(rejRoot)
                }
                let reason = try makeReason(vm)
                let mark = vm.pushTempRoot(reason)
                defer { vm.popTempRoots(to: mark) }
                _ = try vm.call(vm.getRoot(rejRoot), thisVal: .undefined, args: [vm.tempRoot(at: mark)])
            },
            cleanup: { vm in
                vm.unpinRoot(resRoot)
                vm.unpinRoot(rejRoot)
            }
        )
    }

    /// Rejects the promise now. Only the VM thread can call this. The result is false when the promise has or gets a result already.
    @_spi(ChamoisInternal)
    @discardableResult
    public func reject(on vm: JSVM, with reason: JSValue) throws -> Bool {
        guard claimSettle() else { return false }
        eventLoop.postCompletion(work: { _ in }, cleanup: nil)
        defer {
            vm.unpinRoot(resolveRoot)
            vm.unpinRoot(rejectRoot)
        }
        _ = try vm.call(vm.getRoot(rejectRoot), args: [reason])
        return true
    }

    /// Reject the JS Promise with a Swift `Error` (converted to a JS `Error` on the VM thread).
    public func reject(error: Error) {
        let message: String
        if let vmErr = error as? VMError {
            switch vmErr {
            case .jsException(let msg): message = msg
            default: message = "\(vmErr)"
            }
        } else {
            message = errorText(error)
        }
        reject { vm in
            try vm.makeErrorFromExceptionMessage(message)
        }
    }
}

/// Unified host event loop coordinating async Swift callbacks, `JSTimerScheduler` timers,
/// `Atomics.waitAsync` waiters, and ES Promise microtasks for a `JSVM`.
///
/// Thread-safe (`Sendable`): background threads and Swift `Task`s may call `post(_:)` or settle
/// `JSAsyncPromiseHandle`s at any time; callbacks always run on the VM thread inside `drain(on:)`
/// or `drainAsync(on:)`.
public final class JSEventLoop: @unchecked Sendable {
    private struct QueuedItem {
        let work: @Sendable (JSVM) throws -> Void
        let cleanup: (@Sendable (JSVM) -> Void)?
        let isOpCompletion: Bool
    }

    private struct AsyncWaiter {
        let id: UInt64
        let resume: @Sendable () -> Void
    }

    private struct State {
        var callbacks: [QueuedItem] = []
        var inFlightOps: Int = 0
        var wakeGeneration: UInt64 = 0
        var nextWaiterId: UInt64 = 1
        var asyncWaiters: [AsyncWaiter] = []
        var stopped: Bool = false
    }

    public let timers: JSTimerScheduler
    private let state = ChamoisLock<State>(initialState: State())
    private let wakeCondition = HostCondition()
    private var wakePending: Bool = false

    private func signalWake() {
        wakeCondition.withLock {
            wakePending = true
            wakeCondition.signal()
        }
    }

    public init(timers: JSTimerScheduler = JSTimerScheduler()) {
        self.timers = timers
    }

    /// True when at least one host callback is queued for execution on the VM thread.
    public var hasPendingCallbacks: Bool {
        state.withLock { !$0.callbacks.isEmpty }
    }

    /// True when any async host operation is in flight or has a queued completion callback.
    public var hasPendingHostOps: Bool {
        state.withLock { $0.inFlightOps > 0 || !$0.callbacks.isEmpty }
    }

    /// Number of currently in-flight async host operations (for diagnostics and tests).
    public var inFlightHostOpCount: Int {
        state.withLock { $0.inFlightOps }
    }

    /// True while timers or host async operations remain pending.
    public var hasPendingWork: Bool {
        hasPendingHostOps || timers.hasPending
    }

    var currentWakeGeneration: UInt64 {
        state.withLock { $0.wakeGeneration }
    }

    /// Record the start of a background async host operation so `drain` keeps waiting until it posts.
    public func beginAsyncOp() {
        state.withLock { s in
            s.inFlightOps += 1
        }
    }

    /// Mark an async host operation complete without posting a VM callback (for example, on early abort).
    public func endAsyncOp() {
        let waiters: [AsyncWaiter] = state.withLock { s in
            if s.inFlightOps > 0 { s.inFlightOps -= 1 }
            s.wakeGeneration &+= 1
            let w = s.asyncWaiters
            s.asyncWaiters.removeAll(keepingCapacity: true)
            return w
        }
        signalWake()
        for w in waiters { w.resume() }
    }

    /// Post a closure from any thread to execute on the VM thread on the next event loop turn.
    public func post(_ work: @escaping @Sendable (JSVM) throws -> Void) {
        let waiters: [AsyncWaiter] = state.withLock { s in
            guard !s.stopped else { return [] }
            s.callbacks.append(QueuedItem(work: work, cleanup: nil, isOpCompletion: false))
            s.wakeGeneration &+= 1
            let w = s.asyncWaiters
            s.asyncWaiters.removeAll(keepingCapacity: true)
            return w
        }
        signalWake()
        for w in waiters { w.resume() }
    }

    @_spi(ChamoisInternal)
    public func postCompletion(
        work: @escaping @Sendable (JSVM) throws -> Void,
        cleanup: (@Sendable (JSVM) -> Void)?
    ) {
        let waiters: [AsyncWaiter] = state.withLock { s in
            if s.stopped {
                if s.inFlightOps > 0 { s.inFlightOps -= 1 }
                return []
            }
            s.callbacks.append(QueuedItem(work: work, cleanup: cleanup, isOpCompletion: true))
            s.wakeGeneration &+= 1
            let w = s.asyncWaiters
            s.asyncWaiters.removeAll(keepingCapacity: true)
            return w
        }
        signalWake()
        for w in waiters { w.resume() }
    }

    /// Create a JS `Promise` paired with a `Sendable` `JSAsyncPromiseHandle` tracked by this loop.
    public func makeAsyncPromise(on vm: JSVM) throws -> (promise: JSValue, handle: JSAsyncPromiseHandle) {
        let cap = try vm.createPromiseCapability()
        let mark = vm.pushTempRoot(vm.getRoot(cap.promiseRoot))
        defer { vm.popTempRoots(to: mark) }
        vm.unpinRoot(cap.promiseRoot)
        beginAsyncOp()
        let handle = JSAsyncPromiseHandle(
            eventLoop: self,
            resolveRoot: cap.resolveRoot,
            rejectRoot: cap.rejectRoot
        )
        return (vm.tempRoot(at: mark), handle)
    }

    /// Run all currently queued host callbacks on `vm`, draining microtasks after each callback.
    @discardableResult
    public func drainHostCallbacks(on vm: JSVM) throws -> Int {
        var executed = 0
        while true {
            let items: [QueuedItem] = state.withLock { s in
                guard !s.callbacks.isEmpty else { return [] }
                let batch = s.callbacks
                s.callbacks.removeAll(keepingCapacity: true)
                return batch
            }
            if items.isEmpty { break }
            for (index, item) in items.enumerated() {
                if item.isOpCompletion {
                    state.withLock { s in
                        if s.inFlightOps > 0 { s.inFlightOps -= 1 }
                    }
                }
                do {
                    try item.work(vm)
                    executed += 1
                    _ = try vm.pollAtomicAsyncWaiters()
                    _ = try vm.drainMicrotasks()
                } catch {
                    // Re-queue any remaining items in this batch so nothing is lost on error.
                    if index + 1 < items.count {
                        let remaining = Array(items[(index + 1)...])
                        state.withLock { s in
                            s.callbacks.insert(contentsOf: remaining, at: 0)
                        }
                    }
                    throw error
                }
            }
        }
        return executed
    }

    /// Block synchronously up to `timeoutNs` nanoseconds, returning early as soon as `post` fires.
    func waitSynchronously(timeoutNs: UInt64) {
        guard timeoutNs > 0 else { return }
        let start = ChamoisPlatform.monotonicNanoseconds()
        wakeCondition.withLock {
            while !wakePending {
                let elapsed = ChamoisPlatform.monotonicNanoseconds() &- start
                if elapsed >= timeoutNs { return }
                _ = wakeCondition.wait(nanoseconds: timeoutNs &- elapsed)
            }
            wakePending = false
        }
    }

    #if !CHAMOIS_ENGINE_NO_CONCURRENCY
    /// Suspend asynchronously (without blocking cooperative pool threads) until `wakeGeneration`
    /// changes, a callback arrives, or `timeoutNs` elapses.
    func waitAsync(since generation: UInt64, timeoutNs: UInt64?) async {
        let shouldSkip = state.withLock { s in
            s.stopped || s.wakeGeneration != generation || !s.callbacks.isEmpty
        }
        if shouldSkip { return }

        let waiterId: UInt64 = state.withLock { s in
            let id = s.nextWaiterId
            s.nextWaiterId &+= 1
            return id
        }

        let timeoutTask: Task<Void, Never>?
        if let timeoutNs {
            if timeoutNs == 0 { return }
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                self?.resumeAsyncWaiter(id: waiterId)
            }
        } else {
            timeoutTask = nil
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeImmediately = state.withLock { s -> Bool in
                    if s.stopped || s.wakeGeneration != generation || !s.callbacks.isEmpty {
                        return true
                    }
                    s.asyncWaiters.append(AsyncWaiter(id: waiterId, resume: { continuation.resume() }))
                    return false
                }
                if resumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: {
            self.resumeAsyncWaiter(id: waiterId)
        }
        timeoutTask?.cancel()
    }

    private func resumeAsyncWaiter(id: UInt64) {
        let resume: (@Sendable () -> Void)? = state.withLock { s in
            guard let idx = s.asyncWaiters.firstIndex(where: { $0.id == id }) else { return nil }
            return s.asyncWaiters.remove(at: idx).resume
        }
        resume?()
    }
    #endif

    /// Run the unified event loop synchronously on the current thread until no host callbacks,
    /// in-flight async ops, timers, microtasks, or `Atomics.waitAsync` waiters remain.
    public func drain(
        on vm: JSVM,
        onIdle: (() -> Void)? = nil,
        shouldStop: (() -> Bool)? = nil
    ) throws {
        while true {
            // The microtasks of the main program or of a timer come before the callbacks of the host.
            try vm.drainHostMicrotasks()
            try vm.runHostTask { try drainHostCallbacks(on: vm) }
            try vm.runHostTask { try vm.pollAtomicAsyncWaiters() }
            try vm.drainHostMicrotasks()

            if shouldStop?() == true { return }

            let now = ChamoisPlatform.monotonicNanoseconds()
            var fired = true
            try vm.runHostTask { fired = try timers.fireNextDueTimer(on: vm, now: now) }
            if fired { continue }

            if vm.hasPendingMicrotasks || hasPendingCallbacks {
                continue
            }

            let nextDl = timers.nextDeadlineNanoseconds
            let hasAsyncWaiters = vm.hasPendingAtomicAsyncWaiters
            let hasHostOps = hasPendingHostOps
            if !timers.hasPending && !hasAsyncWaiters && !hasHostOps {
                return
            }

            onIdle?()

            let maxSliceNs: UInt64
            if hasAsyncWaiters {
                maxSliceNs = 1_000_000
            } else if onIdle != nil {
                maxSliceNs = 10_000_000
            } else {
                maxSliceNs = 100_000_000
            }

            let curNow = ChamoisPlatform.monotonicNanoseconds()
            let sleepNs: UInt64
            if let dl = nextDl {
                sleepNs = dl > curNow ? min(dl - curNow, maxSliceNs) : 0
            } else {
                sleepNs = maxSliceNs
            }
            if hasPendingCallbacks {
                continue
            }
            waitSynchronously(timeoutNs: sleepNs)
        }
    }

    #if !CHAMOIS_ENGINE_NO_CONCURRENCY
    /// Run the unified event loop asynchronously on a `LockedJSVM` without blocking Swift's
    /// cooperative thread pool.
    public func drainAsync(
        on lockedVM: LockedJSVM,
        shouldStop: (@Sendable () -> Bool)? = nil
    ) async throws {
        try lockedVM.withVM { vm in _ = try vm.drainMicrotasks() }
        while true {
            try Task.checkCancellation()
            if shouldStop?() == true { return }

            let stepResult: (done: Bool, generation: UInt64, timeoutNs: UInt64?) = try lockedVM.withVM { vm in
                _ = try self.drainHostCallbacks(on: vm)
                _ = try vm.pollAtomicAsyncWaiters()
                _ = try vm.drainMicrotasks()

                if shouldStop?() == true {
                    return (true, 0, nil)
                }

                let now = ChamoisPlatform.monotonicNanoseconds()
                if try self.timers.fireNextDueTimer(on: vm, now: now) {
                    _ = try vm.pollAtomicAsyncWaiters()
                    _ = try vm.drainMicrotasks()
                    return (false, 0, 0)
                }

                if vm.hasPendingMicrotasks || self.hasPendingCallbacks {
                    return (false, 0, 0)
                }

                let gen = self.currentWakeGeneration
                let nextDl = self.timers.nextDeadlineNanoseconds
                let hasAsyncWaiters = vm.hasPendingAtomicAsyncWaiters
                let hasHostOps = self.hasPendingHostOps
                if !self.timers.hasPending && !hasAsyncWaiters && !hasHostOps {
                    return (true, gen, nil)
                }

                let curNow = ChamoisPlatform.monotonicNanoseconds()
                var waitNs: UInt64? = nil
                if let dl = nextDl {
                    waitNs = dl > curNow ? (dl - curNow) : 0
                }
                if hasAsyncWaiters {
                    let pollCap: UInt64 = 1_000_000
                    waitNs = waitNs.map { min($0, pollCap) } ?? pollCap
                }
                return (false, gen, waitNs)
            }

            if stepResult.done { return }
            if stepResult.timeoutNs == 0 {
                await Task.yield()
                continue
            }
            await waitAsync(since: stepResult.generation, timeoutNs: stepResult.timeoutNs)
        }
    }
    #endif

    /// Cancel all pending timers and release all queued callbacks and roots.
    public func clearAll(on vm: JSVM? = nil, markStopped: Bool = false) {
        let (oldCallbacks, waiters): ([QueuedItem], [AsyncWaiter]) = state.withLock { s in
            let cb = s.callbacks
            s.callbacks.removeAll(keepingCapacity: false)
            s.inFlightOps = 0
            s.wakeGeneration &+= 1
            if markStopped { s.stopped = true }
            let w = s.asyncWaiters
            s.asyncWaiters.removeAll(keepingCapacity: false)
            return (cb, w)
        }
        if let vm {
            timers.clearAll(on: vm)
            for item in oldCallbacks {
                item.cleanup?(vm)
            }
        }
        signalWake()
        for w in waiters { w.resume() }
    }
}

// MARK: - JSVM Promise & Event Loop Helpers

public extension JSVM {
    /// Returns the `JSEventLoop` currently attached to this VM, if any.
    var attachedEventLoop: JSEventLoop? { _eventLoop }

    /// Returns the attached `JSEventLoop`, creating and attaching one on demand without modifying `globalThis`.
    @discardableResult
    func ensureEventLoop() -> JSEventLoop {
        if let existing = _eventLoop {
            return existing
        }
        let loop = JSEventLoop()
        _eventLoop = loop
        return loop
    }

    /// Attaches a `JSEventLoop` and installs `setTimeout`, `clearTimeout`, `setInterval`, and `clearInterval`.
    @discardableResult
    func installEventLoop() throws -> JSEventLoop {
        let loop = ensureEventLoop()
        try loop.timers.install(on: self)
        return loop
    }

    /// Drains the attached `JSEventLoop` (or microtasks + `Atomics.waitAsync` if none is attached).
    func drainEventLoop(
        onIdle: (() -> Void)? = nil,
        shouldStop: (() -> Bool)? = nil
    ) throws {
        if let loop = _eventLoop {
            try loop.drain(on: self, onIdle: onIdle, shouldStop: shouldStop)
        } else {
            _ = try pollAtomicAsyncWaiters()
            _ = try drainMicrotasks()
        }
    }

    /// Creates a new intrinsic ES `Promise` without touching user-modifiable `Promise` globals or `Promise.prototype.then`.
    func createIntrinsicPromise() throws -> JSValue {
        try withBoundary {
            let fn = getGlobal("__ch_async_promise")
            return try call(fn, thisVal: .undefined, args: [])
        }
    }

    /// Settles an intrinsic ES `Promise` directly without looking up user-modifiable `Promise` properties.
    func settleIntrinsicPromise(_ promise: JSValue, fulfilled: Bool, value: JSValue) throws {
        try withBoundary {
            let pMark = pushTempRoot(promise)
            let vIdx = pushTempRoot(value)
            defer { popTempRoots(to: pMark) }
            if let hook = settlePromiseHook {
                try hook(self, tempRoot(at: pMark), fulfilled ? 1 : 2, tempRoot(at: vIdx))
            } else {
                let fn = getGlobal(fulfilled ? "__ch_async_resolve" : "__ch_async_reject")
                _ = try call(fn, thisVal: .undefined, args: [tempRoot(at: pMark), tempRoot(at: vIdx)])
            }
        }
    }

    /// ES spec `PerformPromiseThen` on an intrinsic `Promise`: attaches handlers without calling `Promise.prototype.then`
    /// or `SpeciesConstructor`.
    @discardableResult
    func performPromiseThen(
        _ promise: JSValue,
        onFulfilled: JSValue = .undefined,
        onRejected: JSValue = .undefined
    ) throws -> JSValue {
        try withBoundary {
            let pMark = pushTempRoot(promise)
            let fIdx = pushTempRoot(onFulfilled)
            let rIdx = pushTempRoot(onRejected)
            defer { popTempRoots(to: pMark) }
            let fn = getGlobal("__ch_perform_promise_then")
            return try call(fn, thisVal: .undefined, args: [
                tempRoot(at: pMark),
                tempRoot(at: fIdx),
                tempRoot(at: rIdx)
            ])
        }
    }

    /// ES spec `SafePerformPromiseAll`: aggregates intrinsic `Promise`s using `PerformPromiseThen` directly,
    /// without invoking `Promise.all` or `Promise.prototype.then`.
    func safePerformPromiseAll(_ promiseRoots: [HostRoot]) throws -> JSValue {
        try withBoundary {
            let outP = try createIntrinsicPromise()
            let outPin = pinRoot(outP)
            if promiseRoots.isEmpty {
                defer { unpinRoot(outPin) }
                let arr = try allocSVArray(capacity: 0)
                let aIdx = pushTempRoot(arr)
                defer { popTempRoots(to: aIdx) }
                try settleIntrinsicPromise(getRoot(outPin), fulfilled: true, value: tempRoot(at: aIdx))
                return getRoot(outPin)
            }
            final class SafeAllState {
                var remaining: Int
                var settled = false
                var outPin: HostRoot?
                init(count: Int, outPin: HostRoot) {
                    self.remaining = count
                    self.outPin = outPin
                }
            }
            let state = SafeAllState(count: promiseRoots.count, outPin: outPin)
            let onFul = try registerNativeFunction({ vm, _, _ in
                if state.settled { return .undefined }
                state.remaining -= 1
                if state.remaining == 0, let pPin = state.outPin {
                    state.settled = true
                    state.outPin = nil
                    defer { vm.unpinRoot(pPin) }
                    try vm.settleIntrinsicPromise(vm.getRoot(pPin), fulfilled: true, value: .undefined)
                }
                return .undefined
            }, name: "", length: 1)
            let fulPin = pinRoot(onFul)
            defer { unpinRoot(fulPin) }
            let onRej = try registerNativeFunction({ vm, _, args in
                if state.settled { return .undefined }
                state.settled = true
                if let pPin = state.outPin {
                    state.outPin = nil
                    defer { vm.unpinRoot(pPin) }
                    let reason = args.first ?? .undefined
                    try vm.settleIntrinsicPromise(vm.getRoot(pPin), fulfilled: false, value: reason)
                }
                return .undefined
            }, name: "", length: 1)
            let rejPin = pinRoot(onRej)
            defer { unpinRoot(rejPin) }
            for pRoot in promiseRoots {
                _ = try performPromiseThen(
                    getRoot(pRoot),
                    onFulfilled: getRoot(fulPin),
                    onRejected: getRoot(rejPin)
                )
            }
            return getRoot(outPin)
        }
    }

    /// Creates a new ES `Promise` and returns its pinned capability (`promiseRoot`, `resolveRoot`, `rejectRoot`).
    func createPromiseCapability() throws -> JSPromiseCapability {
        try withBoundary {
            let promiseCtor = getGlobal("Promise")
            let withResolversFn = getProperty(promiseCtor, atomId: internAtom("withResolvers"))
            let cap = try call(withResolversFn, thisVal: promiseCtor, args: [])
            let mark = pushTempRoot(cap)
            defer { popTempRoots(to: mark) }
            let pVal = getProperty(tempRoot(at: mark), atomId: internAtom("promise"))
            let resVal = getProperty(tempRoot(at: mark), atomId: internAtom("resolve"))
            let rejVal = getProperty(tempRoot(at: mark), atomId: internAtom("reject"))
            return JSPromiseCapability(
                promiseRoot: pinRoot(pVal),
                resolveRoot: pinRoot(resVal),
                rejectRoot: pinRoot(rejVal)
            )
        }
    }

    /// Wraps any `JSValue` (including non-Promises and custom thenables) via `Promise.resolve(value)`.
    func wrapInPromise(_ value: JSValue) throws -> JSValue {
        try withBoundary {
            let mark = pushTempRoot(value)
            defer { popTempRoots(to: mark) }
            let promiseCtor = getGlobal("Promise")
            let resolveFn = getProperty(promiseCtor, atomId: internAtom("resolve"))
            return try call(resolveFn, thisVal: promiseCtor, args: [tempRoot(at: mark)])
        }
    }

    /// Converts a Swift `Error` into a JS `Error` object.
    func errorValue(from error: Error) throws -> JSValue {
        try withBoundary {
            if let vmErr = error as? VMError {
                switch vmErr {
                case .jsException(let msg):
                    return try makeErrorFromExceptionMessage(msg)
                default:
                    return try makeError(name: "Error", message: "\(vmErr)")
                }
            }
            let desc = errorText(error)
            return try makeErrorFromExceptionMessage(desc)
        }
    }

    /// Formats a JS rejection value into a readable exception string (`Name: message` for Error objects).
    func formatRejectedReason(_ value: JSValue) -> String {
        withBoundary {
            if value.isObject, let ptr = value.asPtr, !ptr.isNull {
                let nameVal = getProperty(value, atomId: internAtom("name"))
                let msgVal = getProperty(value, atomId: internAtom("message"))
                if nameVal.isString, let nameStr = readString(nameVal) {
                    if msgVal.isString, let msgStr = readString(msgVal), !msgStr.isEmpty {
                        return "\(nameStr): \(msgStr)"
                    }
                    return nameStr
                }
            }
            return toDisplayString(value)
        }
    }

    #if !CHAMOIS_ENGINE_NO_CONCURRENCY
    /// Creates a JS `Promise` resolved by running a Swift `async throws` closure returning `JSTransferValue`.
    func createPromise(
        eventLoop: JSEventLoop? = nil,
        resolving work: @escaping @Sendable () async throws -> JSTransferValue
    ) throws -> JSValue {
        let loop = eventLoop ?? ensureEventLoop()
        let (promise, handle) = try loop.makeAsyncPromise(on: self)
        Task.detached {
            do {
                let snapshot = try await work()
                handle.resolve { vm in
                    try vm.importTransferValue(snapshot)
                }
            } catch {
                handle.reject(error: error)
            }
        }
        return promise
    }
    #endif

    /// Synchronously drives microtasks, timers, and the event loop until `val` settles.
    ///
    /// The call blocks its thread. Do not call it in an `async` function: the Swift tasks that the promise waits for can need
    /// this thread. Use `LockedJSVM.awaitPromise` there.
    ///
    /// - If `val` is not a Promise (nor a thenable), returns `val` directly.
    /// - If `val` fulfills, returns the fulfilled `JSValue`.
    /// - If `val` rejects, throws `VMError.jsException(...)`.
    /// - If all event loop work drains while `val` is still pending, throws `VMError.runtimeError(...)`.
    func awaitPromise(
        _ val: JSValue,
        eventLoop: JSEventLoop? = nil,
        timers: JSTimerScheduler? = nil
    ) throws -> JSValue {
        // Fast path for non-Promise primitive values.
        if !val.isObject { return val }

        let targetVal: JSValue
        if inspectPromiseState(val) != nil {
            targetVal = val
        } else {
            let mark = pushTempRoot(val)
            defer { popTempRoots(to: mark) }
            let thenProp = getProperty(tempRoot(at: mark), atomId: internAtom("then"))
            guard isCallable(thenProp) else {
                return tempRoot(at: mark)
            }
            targetVal = try wrapInPromise(tempRoot(at: mark))
        }

        let promiseRoot = pinRoot(targetVal)
        defer { unpinRoot(promiseRoot) }

        let loop = eventLoop ?? _eventLoop
        let activeTimers = timers ?? loop?.timers

        while true {
            if let loop {
                _ = try loop.drainHostCallbacks(on: self)
            }
            _ = try pollAtomicAsyncWaiters()
            _ = try drainMicrotasks()

            if let info = inspectPromiseState(getRoot(promiseRoot)) {
                if info.state == 1 { return info.value }
                if info.state == 2 {
                    throw VMError.jsException(formatRejectedReason(info.value))
                }
            } else {
                return getRoot(promiseRoot)
            }

            let now = ChamoisPlatform.monotonicNanoseconds()
            if let activeTimers, try activeTimers.fireNextDueTimer(on: self, now: now) {
                continue
            }
            if hasPendingMicrotasks || (loop?.hasPendingCallbacks == true) {
                continue
            }

            let nextDl = activeTimers?.nextDeadlineNanoseconds
            let hasAsyncWaiters = hasPendingAtomicAsyncWaiters
            let hasHostOps = loop?.hasPendingHostOps ?? false
            if nextDl == nil && !hasAsyncWaiters && !hasHostOps {
                throw VMError.runtimeError("Promise remained pending with no remaining event loop work")
            }

            let maxSliceNs: UInt64 = hasAsyncWaiters ? 1_000_000 : 50_000_000
            let curNow = ChamoisPlatform.monotonicNanoseconds()
            let sleepNs: UInt64
            if let dl = nextDl {
                sleepNs = dl > curNow ? min(dl - curNow, maxSliceNs) : 0
            } else {
                sleepNs = maxSliceNs
            }
            if let loop {
                if !loop.hasPendingCallbacks {
                    loop.waitSynchronously(timeoutNs: sleepNs)
                }
            } else if sleepNs > 0 {
                let us = UInt32(min((sleepNs + 999) / 1_000, UInt64(UInt32.max)))
                ch_sleep_us(us)
            }
        }
    }
}

// MARK: - LockedJSVM Async Concurrency Support

private enum PromiseAwaitInitial<R> {
    case done(R)
    case pending(HostRoot, JSEventLoop)
}

private enum PromiseAwaitStep<R> {
    case settled(R)
    case wait(generation: UInt64, timeoutNs: UInt64?)
    case yieldNow
}

public extension LockedJSVM {
    /// Installs timers and attaches a unified `JSEventLoop` on the underlying locked VM.
    @discardableResult
    func installEventLoop() throws -> JSEventLoop {
        try withVM { vm in
            try vm.installEventLoop()
        }
    }

    /// Returns the attached `JSEventLoop`, creating one on demand without installing global timers.
    @discardableResult
    func ensureEventLoop() -> JSEventLoop {
        withVM { vm in
            vm.ensureEventLoop()
        }
    }

    #if !CHAMOIS_ENGINE_NO_CONCURRENCY
    /// Pumps the VM's event loop asynchronously until all timers, microtasks, and host ops finish.
    func drainEventLoopAsync(shouldStop: (@Sendable () -> Bool)? = nil) async throws {
        let loop = ensureEventLoop()
        try await loop.drainAsync(on: self, shouldStop: shouldStop)
    }

    /// Evaluates `createPromise` under the VM lock and asynchronously awaits the resulting JS
    /// `Promise` (or plain value), converting the fulfilled result on the VM thread via `extract`.
    ///
    /// Does not block Swift's cooperative thread pool while waiting for timers or async host work.
    func awaitPromiseExtracting<R: Sendable>(
        eventLoop: JSEventLoop? = nil,
        _ createPromise: (borrowing JSVM) throws -> JSValue,
        extract: @escaping @Sendable (JSValue, borrowing JSVM) throws -> R
    ) async throws -> R {
        let initial: PromiseAwaitInitial<R> = try withVM { vm in
            let rawVal = try createPromise(vm)
            if !rawVal.isObject {
                return .done(try extract(rawVal, vm))
            }
            let promiseVal: JSValue
            if vm.inspectPromiseState(rawVal) != nil {
                promiseVal = rawVal
            } else {
                let mark = vm.pushTempRoot(rawVal)
                defer { vm.popTempRoots(to: mark) }
                let thenProp = vm.getProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("then"))
                guard vm.isCallable(thenProp) else {
                    return .done(try extract(vm.tempRoot(at: mark), vm))
                }
                promiseVal = try vm.wrapInPromise(vm.tempRoot(at: mark))
            }

            if let info = vm.inspectPromiseState(promiseVal) {
                if info.state == 1 {
                    return .done(try extract(info.value, vm))
                }
                if info.state == 2 {
                    throw VMError.jsException(vm.formatRejectedReason(info.value))
                }
            }
            let loop = eventLoop ?? vm.ensureEventLoop()
            let root = vm.pinRoot(promiseVal)
            return .pending(root, loop)
        }

        switch initial {
        case .done(let value):
            return value
        case .pending(let promiseRoot, let loop):
            defer {
                withVM { vm in
                    vm.unpinRoot(promiseRoot)
                }
            }

            while true {
                try Task.checkCancellation()

                let outcome: PromiseAwaitStep<R> = try withVM { vm in
                    _ = try loop.drainHostCallbacks(on: vm)
                    _ = try vm.pollAtomicAsyncWaiters()
                    _ = try vm.drainMicrotasks()

                    if let info = vm.inspectPromiseState(vm.getRoot(promiseRoot)) {
                        if info.state == 1 {
                            return .settled(try extract(info.value, vm))
                        }
                        if info.state == 2 {
                            throw VMError.jsException(vm.formatRejectedReason(info.value))
                        }
                    }

                    let now = ChamoisPlatform.monotonicNanoseconds()
                    if try loop.timers.fireNextDueTimer(on: vm, now: now) {
                        _ = try vm.pollAtomicAsyncWaiters()
                        _ = try vm.drainMicrotasks()
                        if let info = vm.inspectPromiseState(vm.getRoot(promiseRoot)) {
                            if info.state == 1 {
                                return .settled(try extract(info.value, vm))
                            }
                            if info.state == 2 {
                                throw VMError.jsException(vm.formatRejectedReason(info.value))
                            }
                        }
                        return .yieldNow
                    }

                    if vm.hasPendingMicrotasks || loop.hasPendingCallbacks {
                        return .yieldNow
                    }

                    let gen = loop.currentWakeGeneration
                    let nextDl = loop.timers.nextDeadlineNanoseconds
                    let hasAsyncWaiters = vm.hasPendingAtomicAsyncWaiters
                    let hasHostOps = loop.hasPendingHostOps
                    if nextDl == nil && !hasAsyncWaiters && !hasHostOps {
                        throw VMError.runtimeError("Promise remained pending with no remaining event loop work")
                    }

                    let curNow = ChamoisPlatform.monotonicNanoseconds()
                    var waitNs: UInt64? = nil
                    if let dl = nextDl {
                        waitNs = dl > curNow ? (dl - curNow) : 0
                    }
                    if hasAsyncWaiters {
                        let pollCap: UInt64 = 1_000_000
                        waitNs = waitNs.map { min($0, pollCap) } ?? pollCap
                    }
                    return .wait(generation: gen, timeoutNs: waitNs)
                }

                switch outcome {
                case .settled(let value):
                    return value
                case .yieldNow:
                    await Task.yield()
                case .wait(let gen, let timeoutNs):
                    await loop.waitAsync(since: gen, timeoutNs: timeoutNs)
                }
            }
        }
    }

    /// Asynchronously awaits a JS `Promise` (or plain value) and exports its result as a `Sendable` `JSTransferValue`.
    func awaitPromiseTransfer(
        eventLoop: JSEventLoop? = nil,
        _ createPromise: (borrowing JSVM) throws -> JSValue
    ) async throws -> JSTransferValue {
        try await awaitPromiseExtracting(eventLoop: eventLoop, createPromise) { val, vm in
            try vm.exportTransferValue(val)
        }
    }
    #endif
}
