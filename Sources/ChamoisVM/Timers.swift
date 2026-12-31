import ChamoisCore
import Dispatch

/// A reference to a VM that does not keep it alive and that is nil after the VM ends. Use it and not a
/// `weak` reference: the first `weak` reference to an object gives the object a side table, and then
/// each retain and release of it is slow. The VM is retained and released in all calls of builtins.
final class JSVMReference {
    fileprivate(set) unowned(unsafe) var vm: JSVM?

    init(_ vm: JSVM) { self.vm = vm }

    /// Called at the start of `JSVM.deinit`.
    func clear() { vm = nil }
}

/// Opt-in host timer scheduler providing standard `setTimeout`, `clearTimeout`, `setInterval`,
/// and `clearInterval` globals for a `JSVM`.
///
/// `JSVM` itself intentionally stays free of wall-clock timer I/O (matching V8, JSC, and Hermes
/// so embedders such as React Native can provide their own timing module). CLI hosts, standalone
/// binaries, and Swift apps opt in with `let timers = try vm.installTimers()` and drive pending
/// work via `fireDueTimers(on:)` or `drain(on:)`.
public final class JSTimerScheduler {
    private struct Entry {
        let id: Int
        var deadlineNs: UInt64
        let intervalNs: UInt64
        let repeating: Bool
        let fnRoot: HostRoot
        let argRoots: [HostRoot]
        /// False for timers that do not keep the event loop running, like `timer.unref()` in Node.js.
        var keepsLoopRunning = true
    }

    private static let maxDelayMs: Double = 2_147_483_647.0

    private var owner: JSVMReference?
    private var nextId: Int = 1
    private var entries: [Entry] = []

    public init() {}

    deinit {
        if !entries.isEmpty { clearAll() }
    }

    /// True while at least one timeout or interval is scheduled that keeps the event loop running.
    public var hasPending: Bool { entries.contains { $0.keepsLoopRunning } }

    /// Number of currently scheduled timers.
    public var pendingCount: Int { entries.count }

    /// Earliest scheduled monotonic uptime deadline (nanoseconds), or `nil` when idle.
    public var nextDeadlineNanoseconds: UInt64? {
        var earliest: UInt64?
        for e in entries {
            if let cur = earliest {
                if e.deadlineNs < cur { earliest = e.deadlineNs }
            } else {
                earliest = e.deadlineNs
            }
        }
        return earliest
    }

    /// Installs `setTimeout`, `clearTimeout`, `setInterval`, and `clearInterval` on `vm.globalObject`.
    public func install(on vm: JSVM) throws {
        owner = vm.reference
        if vm._eventLoop == nil {
            vm._eventLoop = JSEventLoop(timers: self)
        }

        let setTimeoutFn = try vm.registerNativeFunction({ vm, _, args in
            guard let timers = vm._eventLoop?.timers else { return .number(0) }
            return try timers.schedule(on: vm, args: args, repeating: false)
        }, name: "setTimeout", length: 1, snapshotKey: "chamois.timer.setTimeout")
        let stPin = vm.pinRoot(setTimeoutFn)
        defer { vm.unpinRoot(stPin) }
        try vm.defineBuiltin(.object(vm.globalObject), name: "setTimeout", value: vm.getRoot(stPin), attrs: .builtinMethod)

        let clearTimeoutFn = try vm.registerNativeFunction({ vm, _, args in
            guard let timers = vm._eventLoop?.timers else { return .undefined }
            try timers.cancel(on: vm, args: args)
            return .undefined
        }, name: "clearTimeout", length: 0, snapshotKey: "chamois.timer.clearTimeout")
        let ctPin = vm.pinRoot(clearTimeoutFn)
        defer { vm.unpinRoot(ctPin) }
        try vm.defineBuiltin(.object(vm.globalObject), name: "clearTimeout", value: vm.getRoot(ctPin), attrs: .builtinMethod)

        let setIntervalFn = try vm.registerNativeFunction({ vm, _, args in
            guard let timers = vm._eventLoop?.timers else { return .number(0) }
            return try timers.schedule(on: vm, args: args, repeating: true)
        }, name: "setInterval", length: 1, snapshotKey: "chamois.timer.setInterval")
        let siPin = vm.pinRoot(setIntervalFn)
        defer { vm.unpinRoot(siPin) }
        try vm.defineBuiltin(.object(vm.globalObject), name: "setInterval", value: vm.getRoot(siPin), attrs: .builtinMethod)

        let clearIntervalFn = try vm.registerNativeFunction({ vm, _, args in
            guard let timers = vm._eventLoop?.timers else { return .undefined }
            try timers.cancel(on: vm, args: args)
            return .undefined
        }, name: "clearInterval", length: 0, snapshotKey: "chamois.timer.clearInterval")
        let ciPin = vm.pinRoot(clearIntervalFn)
        defer { vm.unpinRoot(ciPin) }
        try vm.defineBuiltin(.object(vm.globalObject), name: "clearInterval", value: vm.getRoot(ciPin), attrs: .builtinMethod)
    }

    private static func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }

    private func schedule(on vm: JSVM, args: UnsafeBufferPointer<JSValue>, repeating: Bool) throws -> JSValue {
        guard let cb = args.first, vm.isCallable(cb) else {
            throw VMError.jsException("TypeError: Timer callback must be a function")
        }
        let hasDelay = args.count > 1
        let delayArg: JSValue = hasDelay ? args[1] : .undefined
        // Root callback and extra arguments across ToNumber(delay), which may invoke user valueOf/GC.
        let mark = vm.pushTempRoot(cb)
        var extraTempIndices: [Int] = []
        if args.count > 2 {
            extraTempIndices.reserveCapacity(args.count - 2)
            for i in 2..<args.count {
                extraTempIndices.append(vm.pushTempRoot(args[i]))
            }
        }
        defer { vm.popTempRoots(to: mark) }

        let rawDelay: Double = hasDelay ? try vm.toNumberThrowing(delayArg) : 0.0
        let clampedMs: Double
        if !rawDelay.isFinite || rawDelay <= 0.0 || rawDelay > Self.maxDelayMs {
            clampedMs = 0.0
        } else {
            clampedMs = rawDelay
        }
        let delayNs = UInt64((clampedMs * 1_000_000.0).rounded(.up))
        let now = ChamoisPlatform.monotonicNanoseconds()
        let deadlineNs = Self.saturatingAdd(now, delayNs)

        let id = nextId
        nextId += 1

        let fnRoot = vm.pinRoot(vm.tempRoot(at: mark))
        var argRoots: [HostRoot] = []
        if !extraTempIndices.isEmpty {
            argRoots.reserveCapacity(extraTempIndices.count)
            for idx in extraTempIndices {
                argRoots.append(vm.pinRoot(vm.tempRoot(at: idx)))
            }
        }

        entries.append(Entry(
            id: id,
            deadlineNs: deadlineNs,
            intervalNs: delayNs,
            repeating: repeating,
            fnRoot: fnRoot,
            argRoots: argRoots
        ))
        return .number(Double(id))
    }

    /// Calls `function(argument)` after the delay, if the event loop still runs then. The timer does not keep it running.
    // @ref LLP 0007#web-classes -- the timers of AbortSignal.timeout
    @_spi(ChamoisInternal)
    public func scheduleInBackground(on vm: JSVM, milliseconds: Double, function: JSValue, argument: JSValue) {
        let delay = UInt64((min(milliseconds, Double(UInt32.max)) * 1_000_000).rounded(.up))
        entries.append(Entry(
            id: nextId,
            deadlineNs: Self.saturatingAdd(ChamoisPlatform.monotonicNanoseconds(), delay),
            intervalNs: 0,
            repeating: false,
            fnRoot: vm.pinRoot(function),
            argRoots: [vm.pinRoot(argument)],
            keepsLoopRunning: false
        ))
        nextId += 1
    }

    private func cancel(on vm: JSVM, args: UnsafeBufferPointer<JSValue>) throws {
        guard let first = args.first, !first.isUndefined && !first.isNull else { return }
        let n = try vm.toNumberThrowing(first)
        guard n.isFinite, n >= 1.0, n < Double(nextId) else { return }
        let id = Int(n.rounded(.towardZero))
        guard id > 0, let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let removed = entries.remove(at: idx)
        vm.unpinRoot(removed.fnRoot)
        for r in removed.argRoots {
            vm.unpinRoot(r)
        }
    }

    /// Cancels all pending timers and releases their pinned `HostRoot`s.
    public func clearAll(on vm: JSVM? = nil) {
        let targetVm = vm ?? owner?.vm
        let old = entries
        entries.removeAll(keepingCapacity: false)
        if let targetVm {
            for e in old {
                targetVm.unpinRoot(e.fnRoot)
                for r in e.argRoots {
                    targetVm.unpinRoot(r)
                }
            }
        }
    }

    /// Fires the single earliest due timer (breaking deadline ties by creation order) and returns
    /// `true` if a timer fired. Does not drain microtasks; callers driving an event loop should
    /// drain microtasks after each fired timer.
    @discardableResult
    public func fireNextDueTimer(
        on vm: JSVM,
        now: UInt64 = ChamoisPlatform.monotonicNanoseconds()
    ) throws -> Bool {
        var bestIndex = -1
        for i in entries.indices {
            let e = entries[i]
            if e.deadlineNs <= now {
                if bestIndex == -1
                    || e.deadlineNs < entries[bestIndex].deadlineNs
                    || (e.deadlineNs == entries[bestIndex].deadlineNs && e.id < entries[bestIndex].id)
                {
                    bestIndex = i
                }
            }
        }
        guard bestIndex >= 0 else { return false }

        let entry = entries[bestIndex]
        let mark = vm.pushTempRoot(vm.getRoot(entry.fnRoot))
        var argTempIndices: [Int] = []
        if !entry.argRoots.isEmpty {
            argTempIndices.reserveCapacity(entry.argRoots.count)
            for r in entry.argRoots {
                argTempIndices.append(vm.pushTempRoot(vm.getRoot(r)))
            }
        }
        defer { vm.popTempRoots(to: mark) }

        if entry.repeating {
            let nextDl = Self.saturatingAdd(entry.deadlineNs, entry.intervalNs)
            entries[bestIndex].deadlineNs = nextDl > now ? nextDl : Self.saturatingAdd(now, entry.intervalNs)
        } else {
            entries.remove(at: bestIndex)
            vm.unpinRoot(entry.fnRoot)
            for r in entry.argRoots {
                vm.unpinRoot(r)
            }
        }

        var callArgs: [JSValue] = []
        if !argTempIndices.isEmpty {
            callArgs.reserveCapacity(argTempIndices.count)
            for idx in argTempIndices {
                callArgs.append(vm.tempRoot(at: idx))
            }
        }
        _ = try vm.call(vm.tempRoot(at: mark), thisVal: .object(vm.globalObject), args: callArgs)
        return true
    }

    /// Fires up to `maxFires` currently due timers, draining host callbacks, microtasks, and async waiters after each.
    @discardableResult
    public func fireDueTimers(on vm: JSVM, maxFires: Int = .max) throws -> Int {
        if let loop = vm.attachedEventLoop {
            _ = try loop.drainHostCallbacks(on: vm)
        }
        var fired = 0
        while fired < maxFires {
            let now = ChamoisPlatform.monotonicNanoseconds()
            guard try fireNextDueTimer(on: vm, now: now) else { break }
            fired += 1
            if let loop = vm.attachedEventLoop {
                _ = try loop.drainHostCallbacks(on: vm)
            }
            _ = try vm.pollAtomicAsyncWaiters()
            _ = try vm.drainMicrotasks()
        }
        return fired
    }

    /// Runs the full timer + async host callback + microtask + `Atomics.waitAsync` event loop until
    /// no pending timers, host ops, microtasks, or async waiters remain (or `shouldStop()` returns `true`).
    /// An exception ends the loop, unless the VM has an `uncaughtErrorHandler`.
    public func drain(
        on vm: JSVM,
        onIdle: (() -> Void)? = nil,
        shouldStop: (() -> Bool)? = nil
    ) throws {
        let loop = vm.attachedEventLoop
        while true {
            // The microtasks of the main program or of a timer come before the callbacks of the host.
            try vm.drainHostMicrotasks()
            if let loop {
                try vm.runHostTask { try loop.drainHostCallbacks(on: vm) }
            }
            try vm.runHostTask { try vm.pollAtomicAsyncWaiters() }
            try vm.drainHostMicrotasks()

            if shouldStop?() == true { return }

            let now = ChamoisPlatform.monotonicNanoseconds()
            var fired = true
            try vm.runHostTask { fired = try fireNextDueTimer(on: vm, now: now) }
            if fired { continue }

            if vm.hasPendingMicrotasks || (loop?.hasPendingCallbacks == true) {
                continue
            }

            let nextDl = nextDeadlineNanoseconds
            let hasAsyncWaiters = vm.hasPendingAtomicAsyncWaiters
            let hasHostOps = loop?.hasPendingHostOps ?? false
            if !hasPending && !hasAsyncWaiters && !hasHostOps {
                return
            }

            onIdle?()

            let maxSliceNs: UInt64
            if hasAsyncWaiters {
                maxSliceNs = 1_000_000 // 1 ms poll for cross-thread Atomics.waitAsync
            } else if onIdle != nil {
                maxSliceNs = 10_000_000 // 10 ms slice while inspector/idle hook is active
            } else {
                maxSliceNs = 100_000_000 // 100 ms max slice for responsive signal handling
            }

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
            } else {
                Self.sleepNanoseconds(sleepNs)
            }
        }
    }

    private static func sleepNanoseconds(_ ns: UInt64) {
        guard ns > 0 else { return }
        let us = UInt32(min((ns + 999) / 1_000, UInt64(UInt32.max)))
        ChamoisPlatform.sleepMicroseconds(us)
    }
}

extension JSVM {
    /// Installs `setTimeout`, `clearTimeout`, `setInterval`, and `clearInterval` on `globalThis`
    /// and returns the `JSTimerScheduler` driving them.
    @discardableResult
    public func installTimers() throws -> JSTimerScheduler {
        let scheduler = _eventLoop?.timers ?? JSTimerScheduler()
        try scheduler.install(on: self)
        return scheduler
    }
}
