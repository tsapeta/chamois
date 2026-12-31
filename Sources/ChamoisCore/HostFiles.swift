// @ref LLP 0006#program-start -- The runtime does not use Foundation, because Foundation takes a third of the start time
import CChamoisABI
#if os(Windows)
import Foundation
#endif

/// The error of a file function, with the text that Node.js gives it: `ENOENT: no such file or directory, open 'a.js'`.
@_spi(ChamoisInternal)
public struct HostFileError: Error, CustomStringConvertible {
    public let errno: Int32
    public let operation: String
    public let path: String

    public init(errno: Int32, operation: String, path: String) {
        self.errno = errno
        self.operation = operation
        self.path = path
    }

    /// The name of the error number and its text.
    public var reason: (code: String, text: String) { Self.reason(errno) }

    public var description: String { "\(reason.code): \(reason.text), \(operation) '\(path)'" }

    public static func reason(_ errno: Int32) -> (code: String, text: String) {
        // The C functions use some numbers of Linux on all platforms, so 39 and 66 are both ENOTEMPTY, and so on.
        switch errno {
        case 1: return ("EPERM", "operation not permitted")
        case 2: return ("ENOENT", "no such file or directory")
        case 9: return ("EBADF", "bad file descriptor")
        case 13: return ("EACCES", "permission denied")
        case 16: return ("EBUSY", "resource busy or locked")
        case 17: return ("EEXIST", "file already exists")
        case 18: return ("EXDEV", "cross-device link not permitted")
        case 20: return ("ENOTDIR", "not a directory")
        case 21: return ("EISDIR", "illegal operation on a directory")
        case 22: return ("EINVAL", "invalid argument")
        case 23: return ("ENFILE", "file table overflow")
        case 24: return ("EMFILE", "too many open files")
        case 27: return ("EFBIG", "file too large")
        case 28: return ("ENOSPC", "no space left on device")
        case 30: return ("EROFS", "read-only file system")
        case 32: return ("EPIPE", "broken pipe")
        case 36, 63: return ("ENAMETOOLONG", "name too long")
        case 39, 66: return ("ENOTEMPTY", "directory not empty")
        case 40, 62: return ("ELOOP", "too many symbolic links encountered")
        default: return ("EIO", "i/o error")
        }
    }
}

/// Files and directories of the host.
@_spi(ChamoisInternal)
public enum HostFiles {
    public enum WriteMode: Sendable {
        case replace, append, new
        /// A reader sees the old or the new bytes, never a part.
        case atomic

        fileprivate var raw: Int32 {
            switch self {
            case .replace: return Int32(CH_FS_WRITE_REPLACE)
            case .append: return Int32(CH_FS_WRITE_APPEND)
            case .new: return Int32(CH_FS_WRITE_NEW)
            case .atomic: return Int32(CH_FS_WRITE_ATOMIC)
            }
        }
    }

    /// The bytes of a file in memory that C allocated.
    public final class Contents: @unchecked Sendable {
        public let bytes: UnsafeRawBufferPointer
        private let memory: UnsafeMutablePointer<UInt8>

        public init(path: String) throws {
            var length = 0
            var errno: Int32 = 0
            guard let memory = ch_fs_read_file(path, &length, &errno) else {
                throw HostFileError(errno: errno, operation: "open", path: path)
            }
            self.memory = memory
            bytes = UnsafeRawBufferPointer(start: memory, count: length)
        }

        deinit { free(memory) }
    }

    public static func read(_ path: String) throws -> [UInt8] {
        let contents = try Contents(path: path)
        return withExtendedLifetime(contents) { [UInt8](contents.bytes) }
    }

    /// The text of a UTF-8 file, without a byte order mark. It throws EINVAL when the bytes are not valid UTF-8.
    public static func readText(_ path: String) throws -> String {
        let contents = try Contents(path: path)
        return try withExtendedLifetime(contents) {
            guard let text = text(of: contents.bytes) else { throw HostFileError(errno: 22, operation: "read", path: path) }
            return text
        }
    }

    /// The text of UTF-8 bytes, without a byte order mark, or nil when the bytes are not valid UTF-8.
    public static func text<Bytes: ContiguousHostBytes>(of bytes: Bytes) -> String? {
        bytes.withHostBytes { bytes in
            let text = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? bytes.dropFirst(3) : bytes[...]
            guard ch_utf8_is_valid(UnsafeRawBufferPointer(rebasing: text).bindMemory(to: UInt8.self).baseAddress, text.count) != 0 else {
                return nil
            }
            return String(decoding: text, as: UTF8.self)
        }
    }

    public static func write<Bytes: ContiguousHostBytes>(_ bytes: Bytes, to path: String, mode: WriteMode = .replace, permissions: UInt32 = 0o666) throws {
        var errno: Int32 = 0
        let written = bytes.withHostBytes { ch_fs_write_file(path, $0.baseAddress, $0.count, mode.raw, permissions, &errno) }
        if written == 0 { throw HostFileError(errno: errno, operation: "open", path: path) }
    }

    /// The information of a file, or nil when it does not exist.
    public static func status(_ path: String, followsLinks: Bool = true) -> ChFsStat? {
        var status = ChFsStat()
        return ch_fs_stat(path, followsLinks ? 1 : 0, &status, nil) != 0 ? status : nil
    }

    public static func exists(_ path: String) -> Bool { status(path) != nil }
    public static func isDirectory(_ path: String) -> Bool { status(path)?.kind == 2 }
    public static func isFile(_ path: String) -> Bool { status(path)?.kind == 1 }
    public static func isExecutable(_ path: String) -> Bool { isFile(path) && ch_fs_access(path, 1, nil) != 0 }

    /// The names of the files in a directory, sorted.
    public static func list(_ path: String) throws -> [String] {
        var names: [String] = []
        var errno: Int32 = 0
        let result = withUnsafeMutablePointer(to: &names) { names in
            ch_fs_read_dir(path, { context, name in
                context!.assumingMemoryBound(to: [String].self).pointee.append(String(cString: name!))
            }, names, &errno)
        }
        if result == 0 { throw HostFileError(errno: errno, operation: "scandir", path: path) }
        return names.sorted()
    }

    /// Makes a directory. With `parents` it also makes the directories above it, and it is not an error when it exists.
    /// Returns the first directory that it made.
    @discardableResult
    public static func makeDirectory(_ path: String, parents: Bool = false, permissions: UInt32 = 0o777) throws -> String? {
        var errno: Int32 = 0
        if ch_fs_mkdir(path, permissions, &errno) != 0 { return path }
        if parents {
            if errno == 17, isDirectory(path) { return nil }
            let parent = HostPath.directory(of: path)
            if errno == 2, parent != path {
                let first = try makeDirectory(parent, parents: true, permissions: permissions)
                if ch_fs_mkdir(path, permissions, &errno) != 0 { return first ?? path }
                if errno == 17, isDirectory(path) { return first }
            }
        }
        throw HostFileError(errno: errno, operation: "mkdir", path: path)
    }

    /// Removes a file, a symbolic link, or a directory with all files in it.
    public static func remove(_ path: String) throws {
        var errno: Int32 = 0
        var status = ChFsStat()
        guard ch_fs_stat(path, 0, &status, &errno) != 0 else { throw HostFileError(errno: errno, operation: "unlink", path: path) }
        if status.kind == 2 {
            for name in try list(path) { try remove(HostPath.join(path, name)) }
            if ch_fs_rmdir(path, &errno) == 0 { throw HostFileError(errno: errno, operation: "rmdir", path: path) }
        } else if ch_fs_unlink(path, &errno) == 0 {
            throw HostFileError(errno: errno, operation: "unlink", path: path)
        }
    }

    public static func rename(_ from: String, to: String) throws {
        var errno: Int32 = 0
        if ch_fs_rename(from, to, &errno) == 0 { throw HostFileError(errno: errno, operation: "rename", path: from) }
    }

    public static func copyFile(_ from: String, to: String, exclusive: Bool = false) throws {
        var errno: Int32 = 0
        if ch_fs_copy_file(from, to, exclusive ? 1 : 0, &errno) == 0 { throw HostFileError(errno: errno, operation: "copyfile", path: from) }
    }

    /// The directory for temporary files, without a separator at its end.
    public static var temporaryDirectory: String {
        #if os(Windows)
        return HostPath.resolve(NSTemporaryDirectory())
        #else
        return HostPath.resolve(HostPath.withPathBuffer(ch_fs_temporary_directory) ?? "/tmp")
        #endif
    }

    /// Makes a new directory for temporary files, with a name that starts with `prefix`.
    public static func makeTemporaryDirectory(prefix: String) throws -> String {
        let path = HostPath.join(temporaryDirectory, prefix + randomHexText(bytes: 16))
        try makeDirectory(path, parents: true, permissions: 0o700)
        return path
    }

    /// The home directory of the user.
    public static var homeDirectory: String {
        #if os(Windows)
        return NSHomeDirectory()
        #else
        return HostPath.withPathBuffer(ch_fs_home_directory) ?? "/"
        #endif
    }
}

/// The standard streams of the process.
@_spi(ChamoisInternal)
public enum HostOutput {
    public static func write<Bytes: ContiguousHostBytes>(_ bytes: Bytes, toDescriptor descriptor: Int32) {
        bytes.withHostBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = ch_fd_write(descriptor, bytes.baseAddress! + written, bytes.count - written, nil)
                if count <= 0 { return }
                written += Int(count)
            }
        }
    }

    public static func writeToStandardError(_ text: String) { write(text, toDescriptor: 2) }
}

/// A collection whose bytes C functions can read.
@_spi(ChamoisInternal)
public protocol ContiguousHostBytes {
    func withHostBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result
}

@_spi(ChamoisInternal)
extension Array: ContiguousHostBytes where Element == UInt8 {
    public func withHostBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result { try withUnsafeBytes(body) }
}

@_spi(ChamoisInternal)
extension UnsafeRawBufferPointer: ContiguousHostBytes {
    public func withHostBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result { try body(self) }
}

@_spi(ChamoisInternal)
extension String: ContiguousHostBytes {
    public func withHostBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        var text = self
        return try text.withUTF8 { try body(UnsafeRawBufferPointer($0)) }
    }
}

/// The environment variables of the process.
@_spi(ChamoisInternal)
public enum HostEnvironment {
    public static subscript(_ name: String) -> String? {
        #if os(Windows)
        return ProcessInfo.processInfo.environment[name]
        #else
        return getenv(name).map { String(cString: $0) }
        #endif
    }

    public static var all: [String: String] {
        #if os(Windows)
        return ProcessInfo.processInfo.environment
        #else
        var variables: [String: String] = [:]
        guard var entry = ch_environment() else { return variables }
        while let text = entry.pointee {
            let pair = String(cString: text)
            if let equals = pair.utf8.firstIndex(of: UInt8(ascii: "=")) {
                variables[String(pair[..<equals])] = String(pair[pair.utf8.index(after: equals)...])
            }
            entry += 1
        }
        return variables
        #endif
    }
}

@_spi(ChamoisInternal)
public func randomBytes(_ count: Int) -> [UInt8] {
    [UInt8](unsafeUninitializedCapacity: count) { buffer, initialized in
        if count > 0, ch_random_bytes(buffer.baseAddress, count) == 0 { fatalError("no random bytes from the system") }
        initialized = count
    }
}

@_spi(ChamoisInternal)
public func randomHexText(bytes: Int) -> String {
    randomBytes(bytes).map { hexText($0, digits: 2) }.joined()
}

/// A random UUID (version 4) with small letters.
@_spi(ChamoisInternal)
public func randomUUIDText() -> String {
    var bytes = randomBytes(16)
    bytes[6] = bytes[6] & 0x0F | 0x40
    bytes[8] = bytes[8] & 0x3F | 0x80
    let digits = Array(bytes.map { hexText($0, digits: 2) }.joined().utf8)
    return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(decoding: digits[$0], as: UTF8.self) }.joined(separator: "-")
}
