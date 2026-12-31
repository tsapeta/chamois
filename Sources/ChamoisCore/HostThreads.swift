// @ref LLP 0006#program-start -- The runtime does not use Foundation, because Foundation takes a third of the start time
import CChamoisABI

/// Threads of the host.
@_spi(ChamoisInternal)
public enum HostThread {
    private final class Work {
        let body: @Sendable () -> Void
        init(_ body: @escaping @Sendable () -> Void) { self.body = body }
    }

    /// Runs `body` on a new thread. `stackBytes` 0 is the default size of the system.
    public static func start(name: String, stackBytes: Int = 0, _ body: @escaping @Sendable () -> Void) {
        let work = Unmanaged.passRetained(Work(body)).toOpaque()
        let started = ch_thread_start(stackBytes, name, { Unmanaged<Work>.fromOpaque($0!).takeRetainedValue().body() }, work)
        if started == 0 { fatalError("the system cannot start the thread \(name)") }
    }
}

/// A lock with a condition: a thread that holds the lock can wait for a change that a different thread reports.
@_spi(ChamoisInternal)
public final class HostCondition: @unchecked Sendable {
    private let handle: OpaquePointer

    public init() {
        guard let handle = ch_condition_create() else { fatalError("ch_condition_create failed") }
        self.handle = handle
    }

    deinit { ch_condition_destroy(handle) }

    public func lock() { ch_condition_lock(handle) }
    public func unlock() { ch_condition_unlock(handle) }

    public func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock()
        defer { unlock() }
        return try body()
    }

    /// Waits without the lock, which the thread must hold. The state can be the same after it, so call it in a loop.
    public func wait() { _ = ch_condition_wait(handle, .max) }

    /// Returns false when the time is over.
    public func wait(nanoseconds: UInt64) -> Bool { ch_condition_wait(handle, nanoseconds) != 0 }

    public func signal() { ch_condition_signal(handle) }
    public func broadcast() { ch_condition_broadcast(handle) }
}

@_spi(ChamoisInternal)
public extension ChamoisPlatform {
    /// The time since 1970-01-01 in seconds.
    static func secondsSince1970() -> Double { ch_epoch_seconds() }
    /// The time since 1970-01-01 in milliseconds.
    static func millisecondsSince1970() -> Double { ch_epoch_seconds() * 1000 }
    /// The count of processors that threads can use.
    static var processorCount: Int { Int(ch_cpu_count()) }
}
