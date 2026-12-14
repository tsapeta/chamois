import CChamoisABI

/// Portable, allocation-free lock protecting a `State` value across macOS, iOS, Linux, and Windows.
/// Backed by `os_unfair_lock` on Apple, `SRWLOCK` on Windows, and `pthread_mutex_t` on Linux.
public final class ChamoisLock<State>: @unchecked Sendable {
    private let lock: OpaquePointer
    private var state: State

    public init(initialState: State) {
        guard let raw = ch_reentrant_lock_create() else {
            fatalError("ch_reentrant_lock_create failed")
        }
        self.lock = raw
        self.state = initialState
    }

    deinit {
        ch_reentrant_lock_destroy(lock)
    }

    @inline(__always)
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        ch_reentrant_lock(lock)
        defer { ch_reentrant_unlock(lock) }
        return try body(&state)
    }
}

/// Portable OS helpers re-exported by `ChamoisCore` for modules that do not import `CChamoisABI` directly.
public enum ChamoisPlatform {
    @inline(__always)
    public static func monotonicNanoseconds() -> UInt64 {
        ch_monotonic_ns()
    }

    @inline(__always)
    public static func sleepMicroseconds(_ us: UInt32) {
        ch_sleep_us(us)
    }

    @inline(__always)
    public static func pageSize() -> Int {
        Int(ch_page_size())
    }

    /// Returns `(lowAddress, byteSize)` of the calling thread's stack, or `nil` if unavailable.
    public static func currentThreadStackBounds() -> (low: UInt, size: UInt)? {
        var low: UInt = 0
        var size: Int = 0
        guard ch_thread_stack_bounds(&low, &size) != 0, size > 0 else {
            return nil
        }
        return (low, UInt(size))
    }

    private final class StackWorkBox: @unchecked Sendable {
        let body: () -> Void
        init(_ body: @escaping () -> Void) { self.body = body }
    }

    /// Runs `body` synchronously on a fresh OS thread with a reserved stack of `stackBytes`.
    public static func runOnLargeStack(stackBytes: Int, _ body: @escaping @Sendable () -> Void) -> Bool {
        let box = StackWorkBox(body)
        let opaque = Unmanaged.passRetained(box).toOpaque()
        let ok = ch_run_on_large_stack(stackBytes, { raw in
            guard let raw else { return }
            let box = Unmanaged<StackWorkBox>.fromOpaque(raw).takeRetainedValue()
            box.body()
        }, opaque)
        if ok == 0 {
            Unmanaged<StackWorkBox>.fromOpaque(opaque).release()
            return false
        }
        return true
    }

    /// Returns the resolved path of the current executable, or `nil` if unavailable.
    public static func currentExecutablePath() -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return Int(ch_executable_path(base, ptr.count))
        }
        guard n > 0 else { return nil }
        return buf.withUnsafeBufferPointer { ptr -> String in
            ptr.baseAddress.map { String(cString: $0) } ?? ""
        }
    }

    @inline(__always)
    public static func flushStdout() {
        ch_flush_stdout()
    }

    @inline(__always)
    public static func flushStderr() {
        ch_flush_stderr()
    }

    @inline(__always)
    public static func exitProcess(_ code: Int32) -> Never {
        ch_exit_process(code)
    }
}
