// @ref LLP 0006#program-start -- The runtime does not use Foundation, because Foundation takes a third of the start time
import CChamoisABI
#if os(Windows)
import Foundation
#endif

/// Paths of files as text. No function here looks at the file system, except `realPath`.
@_spi(ChamoisInternal)
public enum HostPath {
    /// The directory in which relative paths start.
    public static var currentDirectory: String {
        #if os(Windows)
        return FileManager.default.currentDirectoryPath
        #else
        return withPathBuffer(ch_fs_current_directory) ?? "/"
        #endif
    }

    /// The path with all symbolic links replaced, or nil when there is no such file.
    public static func realPath(_ path: String) -> String? {
        #if os(Windows)
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path).resolvingSymlinksInPath().path : nil
        #else
        return withPathBuffer { ch_fs_realpath(path, $0, $1, nil) }
        #endif
    }

    /// Runs a C function that writes a path and returns its length (0: error), with a larger buffer when the path is long.
    static func withPathBuffer(_ body: (UnsafeMutablePointer<CChar>, Int) -> Int) -> String? {
        var capacity = 1024
        while capacity <= 1 << 16 {
            let text: String? = withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) { buffer in
                let length = body(buffer.baseAddress!, capacity)
                guard length > 0, length < capacity else { return nil }
                return String(decoding: UnsafeRawBufferPointer(start: buffer.baseAddress, count: length), as: UTF8.self)
            }
            if let text { return text }
            capacity *= 8
        }
        return nil
    }

    #if !os(Windows)
    private static let slash = UInt8(ascii: "/")
    private static let dot = UInt8(ascii: ".")

    public static func isAbsolute(_ path: String) -> Bool { path.utf8.first == slash }

    /// The absolute path without `.`, `..`, and without separators that are not necessary. A relative path starts in
    /// `directory`, or in the current directory.
    public static func resolve(_ path: String, in directory: String? = nil) -> String {
        if isAbsolute(path) { return normalized(path) }
        let base = directory.map { resolve($0) } ?? currentDirectory
        return path.isEmpty ? normalized(base) : normalized(base + "/" + path)
    }

    private static func normalized(_ path: String) -> String {
        var path = path
        return path.withUTF8 { bytes -> String? in
            if isNormalized(bytes) { return nil }
            var result: [UInt8] = []
            result.reserveCapacity(bytes.count)
            for part in bytes.split(separator: slash) {
                if part.count == 1, part.first == dot { continue }
                if part.count == 2, part.allSatisfy({ $0 == dot }) {
                    result.removeLast(result.count - (result.lastIndex(of: slash) ?? 0))
                    continue
                }
                result.append(slash)
                result.append(contentsOf: part)
            }
            return result.isEmpty ? "/" : String(decoding: result, as: UTF8.self)
        } ?? path
    }

    private static func isNormalized(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        if bytes.count == 1 { return bytes[0] == slash }
        guard let last = bytes.last, last != slash else { return false }
        var start = 1
        while start < bytes.count {
            let end = bytes[start...].firstIndex(of: slash) ?? bytes.count
            let length = end - start
            if length == 0 || length <= 2 && bytes[start] == dot && bytes[end - 1] == dot { return false }
            start = end + 1
        }
        return true
    }

    /// The absolute path of the directory that contains the file. The directory of `/` is `/`.
    public static func directory(of path: String) -> String {
        let path = resolve(path)
        guard let end = path.utf8.lastIndex(of: slash), end != path.utf8.startIndex else { return "/" }
        return String(path[..<end])
    }

    /// The name of the file. The name of `/` is `/`.
    public static func lastComponent(of path: String) -> String {
        path.utf8.split(separator: slash).last.map { String($0)! } ?? (path.isEmpty ? "" : "/")
    }

    /// The path of a file in a directory.
    public static func join(_ directory: String, _ name: String) -> String {
        directory.utf8.last == slash ? directory + name : directory + "/" + name
    }

    /// The path in a `file:` URL, or nil when the URL is not valid.
    public static func path(ofFileURL url: String) -> String? {
        let prefix = "file://"
        guard url.utf8.count > prefix.utf8.count, url.prefix(prefix.count).lowercased() == prefix else { return nil }
        let rest = url.dropFirst(prefix.count).prefix { $0 != "?" && $0 != "#" }
        guard let pathStart = rest.firstIndex(of: "/") else { return nil }
        let host = rest[..<pathStart]
        guard host.isEmpty || host.lowercased() == "localhost" else { return nil }
        return percentDecoded(rest[pathStart...])
    }

    /// The `file:` URL for an absolute path, with the same escapes as `pathToFileURL` of Node.js.
    public static func fileURL(ofPath path: String) -> String {
        var url = "file://"
        for scalar in path.unicodeScalars {
            switch scalar {
            case "!", "$", "&"..."'", "("..."." , "/"..."9", ":", ";", "=", "@", "A"..."Z", "_", "a"..."z": url.unicodeScalars.append(scalar)
            default: for byte in UTF8.encode(scalar)! { url += "%" + hexText(byte, digits: 2, uppercase: true) }
            }
        }
        return url
    }
    #else
    public static func isAbsolute(_ path: String) -> Bool {
        let bytes = Array(path.utf8.prefix(2))
        guard let first = bytes.first else { return false }
        if first == UInt8(ascii: "/") || first == UInt8(ascii: "\\") { return true }
        return bytes.count == 2 && bytes[1] == UInt8(ascii: ":") && (first | 0x20) >= UInt8(ascii: "a") && (first | 0x20) <= UInt8(ascii: "z")
    }

    public static func resolve(_ path: String, in directory: String? = nil) -> String {
        guard let directory, !isAbsolute(path) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
        return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true)).standardizedFileURL.path
    }

    public static func directory(of path: String) -> String { URL(fileURLWithPath: path).deletingLastPathComponent().path }
    public static func lastComponent(of path: String) -> String { URL(fileURLWithPath: path).lastPathComponent }
    public static func join(_ directory: String, _ name: String) -> String { URL(fileURLWithPath: directory).appendingPathComponent(name).path }

    public static func path(ofFileURL url: String) -> String? {
        guard let url = URL(string: url), url.isFileURL else { return nil }
        return url.path
    }

    /// The `file:` URL for an absolute path.
    public static func fileURL(ofPath path: String) -> String { URL(fileURLWithPath: path).absoluteString }
    #endif

    /// The part of the name after its last point, without the point. `.name` and `name.` have no extension.
    public static func fileExtension(of path: String) -> String {
        let name = lastComponent(of: path)
        guard let point = name.utf8.lastIndex(of: UInt8(ascii: ".")), point != name.utf8.startIndex else { return "" }
        return String(name[name.utf8.index(after: point)...])
    }

    /// The path without the point and the extension of its name.
    public static func removingExtension(_ path: String) -> String {
        let count = fileExtension(of: path).utf8.count
        guard count > 0 else { return path }
        var path = path
        while path.utf8.last == UInt8(ascii: "/") { path.removeLast() }
        return String(path.utf8.dropLast(count + 1))!
    }

    /// The text with the bytes of its `%XX` parts, or nil when a part or the result is not valid.
    public static func percentDecoded<Text: StringProtocol>(_ text: Text) -> String? {
        guard text.utf8.contains(UInt8(ascii: "%")) else { return String(text) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        var iterator = text.utf8.makeIterator()
        while let byte = iterator.next() {
            guard byte == UInt8(ascii: "%") else {
                bytes.append(byte)
                continue
            }
            guard let high = iterator.next().flatMap(hexDigit), let low = iterator.next().flatMap(hexDigit) else { return nil }
            bytes.append(high << 4 | low)
        }
        return ch_utf8_is_valid(bytes, bytes.count) != 0 ? String(decoding: bytes, as: UTF8.self) : nil
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}
