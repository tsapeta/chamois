// @ref LLP 0006#program-start -- The runtime does not use Foundation, because Foundation takes a third of the start time
import CChamoisABI

/// One end of a pipe, or a different file descriptor that this object closes.
@_spi(ChamoisInternal)
public final class HostPipeEnd: @unchecked Sendable {
    private let descriptor: ChamoisLock<Int32>

    init(_ descriptor: Int32) { self.descriptor = ChamoisLock(initialState: descriptor) }

    deinit { close() }

    /// The next bytes, or an empty array at the end. It waits until there are bytes.
    public func read(upTo count: Int = 1 << 16) -> [UInt8] {
        let descriptor = descriptor.withLock { $0 }
        guard descriptor >= 0 else { return [] }
        return [UInt8](unsafeUninitializedCapacity: count) { buffer, initialized in
            initialized = max(0, Int(ch_fd_read(descriptor, buffer.baseAddress, count, nil)))
        }
    }

    public func readToEnd() -> [UInt8] {
        var bytes: [UInt8] = []
        while true {
            let part = read()
            if part.isEmpty { return bytes }
            bytes.append(contentsOf: part)
        }
    }

    /// Returns false when the other end is closed.
    @discardableResult
    public func write(_ bytes: [UInt8]) -> Bool {
        let descriptor = descriptor.withLock { $0 }
        guard descriptor >= 0 else { return false }
        return bytes.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = ch_fd_write(descriptor, bytes.baseAddress! + written, bytes.count - written, nil)
                if count <= 0 { return false }
                written += Int(count)
            }
            return true
        }
    }

    /// Call it only when no other thread reads or writes.
    public func close() {
        let old = descriptor.withLock { descriptor in
            defer { descriptor = -1 }
            return descriptor
        }
        ch_fd_close(old)
    }
}

/// A child process.
@_spi(ChamoisInternal)
public final class HostProcess: @unchecked Sendable {
    public enum Stream: Int32, Sendable {
        /// The stream of this process.
        case inherit = 0
        case null = 1
        case pipe = 2
    }

    /// How a process ended.
    public enum End: Sendable, Equatable {
        case code(Int32)
        case signal(Int32)
    }

    public let id: Int32
    public let input: HostPipeEnd?
    public let output: HostPipeEnd?
    public let error: HostPipeEnd?
    private var child: ChChildProcess
    private let end = HostCondition()
    private var result: End?
    private var isWaiting = false

    /// Starts the program at `path`. `environment` nil gives the child the variables of this process.
    public init(
        path: String, arguments: [String], environment: [String: String]? = nil, directory: String? = nil,
        input: Stream = .inherit, output: Stream = .inherit, error: Stream = .inherit
    ) throws {
        var child = ChChildProcess()
        var errno: Int32 = 0
        let variables = environment.map { $0.map { "\($0.key)=\($0.value)" }.sorted() }
        let started = Self.withCStrings([path] + arguments) { arguments in
            Self.withCStrings(variables ?? []) { variables in
                ch_process_spawn(
                    path, arguments, environment == nil ? nil : variables, directory,
                    [input.rawValue, output.rawValue, error.rawValue], &child, &errno)
            }
        }
        guard started != 0 else { throw HostFileError(errno: errno, operation: "spawn", path: path) }
        self.child = child
        id = child.pid
        self.input = child.stdinFd >= 0 ? HostPipeEnd(child.stdinFd) : nil
        self.output = child.stdoutFd >= 0 ? HostPipeEnd(child.stdoutFd) : nil
        self.error = child.stderrFd >= 0 ? HostPipeEnd(child.stderrFd) : nil
    }

    private static func withCStrings<Result>(_ strings: [String], _ body: (UnsafePointer<UnsafePointer<CChar>?>) -> Result) -> Result {
        var bytes: [CChar] = []
        var starts: [Int] = []
        for string in strings {
            starts.append(bytes.count)
            bytes.append(contentsOf: string.utf8.map { CChar(bitPattern: $0) })
            bytes.append(0)
        }
        return bytes.withUnsafeBufferPointer { bytes in
            var pointers: [UnsafePointer<CChar>?] = starts.map { bytes.baseAddress! + $0 }
            pointers.append(nil)
            return body(pointers)
        }
    }

    /// Waits for the end of the process. More than one thread can call it.
    @discardableResult
    public func wait() -> End {
        end.lock()
        if isWaiting {
            while result == nil { end.wait() }
            defer { end.unlock() }
            return result!
        }
        isWaiting = true
        end.unlock()
        var code: Int32 = 0
        var signal: Int32 = 0
        ch_process_wait(&child, &code, &signal)
        return end.withLock {
            let ended: End = signal != 0 ? .signal(signal) : .code(code)
            result = ended
            end.broadcast()
            return ended
        }
    }

    /// The end of the process, or nil when no call of `wait` has returned.
    public var ended: End? { end.withLock { result } }

    /// Runs a program to its end. Returns how it ended and the text that it wrote to its error stream.
    public static func run(_ path: String, _ arguments: [String], capturesOutput: Bool = false) throws -> (end: End, output: String, errors: String) {
        let process = try HostProcess(path: path, arguments: arguments, output: capturesOutput ? .pipe : .null, error: .pipe)
        let output = ChamoisLock<[UInt8]>(initialState: [])
        let done = HostCondition()
        nonisolated(unsafe) var isDone = !capturesOutput
        if capturesOutput {
            HostThread.start(name: "chamois.process.output") {
                let bytes = process.output!.readToEnd()
                output.withLock { $0 = bytes }
                done.withLock { isDone = true; done.broadcast() }
            }
        }
        let errors = process.error!.readToEnd()
        done.withLock { while !isDone { done.wait() } }
        let end = process.wait()
        return (end, String(decoding: output.withLock { $0 }, as: UTF8.self), String(decoding: errors, as: UTF8.self))
    }
}
