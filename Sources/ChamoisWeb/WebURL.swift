// @ref LLP 0007#urls -- The parser and the setters of the URL standard, which RFC 3986 parsers such as URLComponents do not follow
import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
#if !canImport(Darwin) && !os(Android)
import Foundation
#endif

/// A URL as the URL standard of the WHATWG defines it. The names of the states and the steps are from the standard.
@_spi(ChamoisInternal)
public struct WebURL: Equatable, Sendable {
    enum Path: Equatable, Sendable {
        /// The text after the scheme of a URL such as `mailto:a@b.c`.
        case opaque([UInt8])
        case list([[UInt8]])
    }

    public private(set) var scheme = ""
    public private(set) var username = ""
    public private(set) var password = ""
    /// The host as the URL shows it. An IPv6 address has brackets.
    public private(set) var host: String?
    public private(set) var port: UInt16?
    private var path = Path.list([])
    public private(set) var query: String?
    public private(set) var fragment: String?

    /// Returns nil when the text is not a valid URL. A relative URL needs a base.
    public init?(_ text: String, base: WebURL? = nil) {
        self.init()
        guard parse(Self.trimmed(Array(text.utf8)), base: base, override: nil) else { return nil }
    }

    private init() {}

    // MARK: - Parts

    public static func isSpecial(scheme: String) -> Bool { scheme == "file" || defaultPort(scheme: scheme) != nil }

    public static func defaultPort(scheme: String) -> UInt16? {
        switch scheme {
        case "http", "ws": 80
        case "https", "wss": 443
        case "ftp": 21
        default: nil
        }
    }

    public var isSpecial: Bool { Self.isSpecial(scheme: scheme) }

    public var hasOpaquePath: Bool {
        if case .opaque = path { return true }
        return false
    }

    /// The host and the port, when it is not the default port of the scheme.
    public var hostAndPort: String { (host ?? "") + (port.map { ":\($0)" } ?? "") }

    public var pathname: String {
        switch path {
        case .opaque(let bytes): String(decoding: bytes, as: UTF8.self)
        case .list(let segments): segments.map { "/" + String(decoding: $0, as: UTF8.self) }.joined()
        }
    }

    public var href: String {
        var text = scheme + ":"
        if host != nil {
            text += "//"
            if !username.isEmpty || !password.isEmpty {
                text += username
                if !password.isEmpty { text += ":" + password }
                text += "@"
            }
            text += hostAndPort
        } else if case .list(let segments) = path, segments.count > 1, segments[0].isEmpty {
            text += "/."
        }
        text += pathname
        if let query { text += "?" + query }
        if let fragment { text += "#" + fragment }
        return text
    }

    public var origin: String {
        switch scheme {
        case "http", "https", "ws", "wss", "ftp": return scheme + "://" + hostAndPort
        case "blob":
            guard let url = WebURL(pathname), url.scheme == "http" || url.scheme == "https" else { return "null" }
            return url.origin
        default: return "null"
        }
    }

    // MARK: - Setters

    private var cannotHaveCredentialsOrPort: Bool { host == nil || host == "" || scheme == "file" }

    /// The setters keep the URL as it is when the new text is not valid.
    private mutating func set(_ text: String, _ state: State, prepare: (inout WebURL) -> Void = { _ in }) {
        var url = self
        prepare(&url)
        if url.parse(Array(text.utf8), base: nil, override: state) { self = url }
    }

    public mutating func setProtocol(_ text: String) { set(text + ":", .schemeStart) }

    public mutating func setUsername(_ text: String) {
        if !cannotHaveCredentialsOrPort { username = Self.encoded(text.utf8, .userinfo) }
    }

    public mutating func setPassword(_ text: String) {
        if !cannotHaveCredentialsOrPort { password = Self.encoded(text.utf8, .userinfo) }
    }

    public mutating func setHost(_ text: String) {
        guard !hasOpaquePath else { return }
        // The standard keeps a new host when only the port after it is not valid.
        var url = self
        let isValid = url.parse(Array(text.utf8), base: nil, override: .host)
        if isValid || url.host != host { self = url }
    }

    public mutating func setHostname(_ text: String) {
        if !hasOpaquePath { set(text, .hostname) }
    }

    public mutating func setPort(_ text: String) {
        guard !cannotHaveCredentialsOrPort else { return }
        if text.isEmpty { port = nil } else { set(text, .port) }
    }

    public mutating func setPathname(_ text: String) {
        if !hasOpaquePath { set(text, .pathStart) { $0.path = .list([]) } }
    }

    /// `text` can start with `?`.
    public mutating func setSearch(_ text: String) {
        if text.isEmpty { query = nil } else { set(String(text.first == "?" ? text.dropFirst() : text[...]), .query) { $0.query = "" } }
    }

    /// `text` can start with `#`.
    public mutating func setHash(_ text: String) {
        if text.isEmpty { fragment = nil } else { set(String(text.first == "#" ? text.dropFirst() : text[...]), .fragment) { $0.fragment = "" } }
    }

    /// The serialized `URLSearchParams` of the URL.
    mutating func setQuery(serialized text: String) { query = text.isEmpty ? nil : text }

    // MARK: - Percent encoding

    private enum EncodeSet { case control, fragment, query, specialQuery, path, userinfo }

    private static func isEncoded(_ byte: UInt8, _ set: EncodeSet) -> Bool {
        if byte <= 0x1F || byte > 0x7E { return true }
        switch set {
        case .control: return false
        case .fragment: return " \"<>`".utf8.contains(byte)
        case .query: return " \"#<>".utf8.contains(byte)
        case .specialQuery: return " \"#<>'".utf8.contains(byte)
        case .path: return " \"#<>?^`{}".utf8.contains(byte)
        case .userinfo: return " \"#<>?^`{}/:;=@[\\]|".utf8.contains(byte)
        }
    }

    private static func append(_ byte: UInt8, to bytes: inout [UInt8], _ set: EncodeSet) {
        guard isEncoded(byte, set) else { bytes.append(byte); return }
        func digit(_ value: UInt8) -> UInt8 { value < 10 ? 0x30 + value : 0x37 + value }
        bytes.append(contentsOf: [UInt8(ascii: "%"), digit(byte >> 4), digit(byte & 15)])
    }

    private static func encoded<Bytes: Sequence>(_ bytes: Bytes, _ set: EncodeSet) -> String where Bytes.Element == UInt8 {
        var result: [UInt8] = []
        for byte in bytes { append(byte, to: &result, set) }
        return String(decoding: result, as: UTF8.self)
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    /// The bytes with the values of all valid `%XX` parts.
    @_spi(ChamoisInternal)
    public static func percentDecoded<Bytes: Collection>(_ text: Bytes) -> [UInt8] where Bytes.Element == UInt8 {
        let bytes = Array(text)
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count, let high = hexDigit(bytes[i + 1]), let low = hexDigit(bytes[i + 2]) {
                result.append(high << 4 | low)
                i += 3
            } else {
                result.append(bytes[i])
                i += 1
            }
        }
        return result
    }

    // MARK: - Parser

    private enum State {
        case schemeStart, scheme, noScheme, specialRelativeOrAuthority, pathOrAuthority, relative, relativeSlash
        case specialAuthoritySlashes, specialAuthorityIgnoreSlashes, authority, host, hostname, port
        case file, fileSlash, fileHost, pathStart, path, opaquePath, query, fragment
    }

    private static func trimmed(_ bytes: [UInt8]) -> [UInt8] {
        guard let first = bytes.firstIndex(where: { $0 > 0x20 }), let last = bytes.lastIndex(where: { $0 > 0x20 }) else { return [] }
        return Array(bytes[first...last])
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte | 0x20) }
    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func lowercased(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte | 0x20 : byte }

    /// Two characters such as `C:` or `C|`.
    private static func isDriveLetter(_ bytes: [UInt8]) -> Bool {
        bytes.count == 2 && isLetter(bytes[0]) && (bytes[1] == UInt8(ascii: ":") || bytes[1] == UInt8(ascii: "|"))
    }

    private static func isNormalizedDriveLetter(_ bytes: [UInt8]) -> Bool { isDriveLetter(bytes) && bytes[1] == UInt8(ascii: ":") }

    private static func startsWithDriveLetter(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.count >= 2, isDriveLetter(Array(bytes.prefix(2))) else { return false }
        return bytes.count == 2 || "/\\?#".utf8.contains(bytes[bytes.startIndex + 2])
    }

    private static func dotCount(_ segment: [UInt8]) -> Int {
        guard segment.count <= 6, let first = segment.first, first == UInt8(ascii: ".") || first == UInt8(ascii: "%") else { return 0 }
        switch String(decoding: segment, as: UTF8.self).lowercased() {
        case ".", "%2e": return 1
        case "..", ".%2e", "%2e.", "%2e%2e": return 2
        default: return 0
        }
    }

    private var segments: [[UInt8]] {
        if case .list(let segments) = path { return segments }
        return []
    }

    private mutating func appendSegment(_ segment: [UInt8]) { path = .list(segments + [segment]) }

    private mutating func shortenPath() {
        var segments = segments
        if scheme == "file", segments.count == 1, Self.isNormalizedDriveLetter(segments[0]) { return }
        _ = segments.popLast()
        path = .list(segments)
    }

    private mutating func copyAuthority(of base: WebURL) {
        (username, password, host, port) = (base.username, base.password, base.host, base.port)
    }

    /// The basic URL parser. `override` is the first state for a setter. Returns false for a failure.
    private mutating func parse(_ text: [UInt8], base: WebURL?, override: State?) -> Bool {
        // The parser ignores tabs and ends of lines at all places.
        let input = text.contains { $0 == 0x09 || $0 == 0x0A || $0 == 0x0D } ? text.filter { $0 != 0x09 && $0 != 0x0A && $0 != 0x0D } : text
        let slash = UInt8(ascii: "/"), backslash = UInt8(ascii: "\\"), questionMark = UInt8(ascii: "?"), hash = UInt8(ascii: "#")
        let colon = UInt8(ascii: ":")
        var state = override ?? .schemeStart
        var buffer: [UInt8] = []
        var newSegments: [[UInt8]] = [] // The path state adds its segments here, because `path` is slower.
        var hasAtSign = false, isInBrackets = false, hasPasswordToken = false
        var position = 0

        func at(_ index: Int) -> UInt8? { index < input.count ? input[index] : nil }
        func startQuery(_ url: inout WebURL) { url.query = ""; state = .query }
        func startFragment(_ url: inout WebURL) { url.fragment = ""; state = .fragment }

        while position <= input.count {
            let c = at(position)
            switch state {
            case .schemeStart:
                if let c, Self.isLetter(c) {
                    buffer.append(Self.lowercased(c))
                    state = .scheme
                } else if override == nil {
                    state = .noScheme
                    position -= 1
                } else {
                    return false
                }

            case .scheme:
                if let c, Self.isLetter(c) || Self.isDigit(c) || c == UInt8(ascii: "+") || c == UInt8(ascii: "-") || c == UInt8(ascii: ".") {
                    buffer.append(Self.lowercased(c))
                } else if c == colon {
                    let new = String(decoding: buffer, as: UTF8.self)
                    if override != nil {
                        if isSpecial != Self.isSpecial(scheme: new) { return true }
                        if new == "file", !username.isEmpty || !password.isEmpty || port != nil { return true }
                        if scheme == "file", host == "" { return true }
                        scheme = new
                        if port == Self.defaultPort(scheme: scheme) { port = nil }
                        return true
                    }
                    scheme = new
                    buffer = []
                    if scheme == "file" {
                        state = .file
                    } else if isSpecial {
                        state = base?.scheme == scheme ? .specialRelativeOrAuthority : .specialAuthoritySlashes
                    } else if at(position + 1) == slash {
                        state = .pathOrAuthority
                        position += 1
                    } else {
                        path = .opaque([])
                        state = .opaquePath
                    }
                } else if override == nil {
                    buffer = []
                    state = .noScheme
                    position = -1
                } else {
                    return false
                }

            case .noScheme:
                guard let base, !base.hasOpaquePath || c == hash else { return false }
                if base.hasOpaquePath {
                    (scheme, path, query) = (base.scheme, base.path, base.query)
                    startFragment(&self)
                } else {
                    state = base.scheme == "file" ? .file : .relative
                    position -= 1
                }

            case .specialRelativeOrAuthority:
                if c == slash, at(position + 1) == slash {
                    state = .specialAuthorityIgnoreSlashes
                    position += 1
                } else {
                    state = .relative
                    position -= 1
                }

            case .pathOrAuthority:
                if c == slash {
                    state = .authority
                } else {
                    state = .path
                    position -= 1
                }

            case .relative:
                let base = base!
                scheme = base.scheme
                if c == slash || isSpecial && c == backslash {
                    state = .relativeSlash
                } else {
                    copyAuthority(of: base)
                    (path, query) = (base.path, base.query)
                    if c == questionMark {
                        startQuery(&self)
                    } else if c == hash {
                        startFragment(&self)
                    } else if c != nil {
                        query = nil
                        shortenPath()
                        state = .path
                        position -= 1
                    }
                }

            case .relativeSlash:
                if c == slash || isSpecial && c == backslash {
                    state = isSpecial ? .specialAuthorityIgnoreSlashes : .authority
                } else {
                    copyAuthority(of: base!)
                    state = .path
                    position -= 1
                }

            case .specialAuthoritySlashes:
                state = .specialAuthorityIgnoreSlashes
                if c == slash, at(position + 1) == slash { position += 1 } else { position -= 1 }

            case .specialAuthorityIgnoreSlashes:
                if c != slash && c != backslash {
                    state = .authority
                    position -= 1
                }

            case .authority:
                if c == UInt8(ascii: "@") {
                    if hasAtSign { buffer = Array("%40".utf8) + buffer }
                    hasAtSign = true
                    if hasPasswordToken {
                        password += Self.encoded(buffer, .userinfo)
                    } else if let end = buffer.firstIndex(of: colon) {
                        hasPasswordToken = true
                        username += Self.encoded(buffer[..<end], .userinfo)
                        password += Self.encoded(buffer[(end + 1)...], .userinfo)
                    } else {
                        username += Self.encoded(buffer, .userinfo)
                    }
                    buffer = []
                } else if c == nil || c == slash || c == questionMark || c == hash || isSpecial && c == backslash {
                    if hasAtSign && buffer.isEmpty { return false }
                    position -= buffer.count + 1
                    buffer = []
                    state = .host
                } else {
                    buffer.append(c!)
                }

            case .host, .hostname:
                if override != nil && scheme == "file" {
                    position -= 1
                    state = .fileHost
                } else if c == colon && !isInBrackets {
                    if buffer.isEmpty || override == .hostname { return false }
                    guard let parsed = Self.parseHost(buffer, isOpaque: !isSpecial) else { return false }
                    host = parsed
                    buffer = []
                    state = .port
                } else if c == nil || c == slash || c == questionMark || c == hash || isSpecial && c == backslash {
                    position -= 1
                    if buffer.isEmpty, isSpecial || override != nil && (!username.isEmpty || !password.isEmpty || port != nil) { return false }
                    guard let parsed = Self.parseHost(buffer, isOpaque: !isSpecial) else { return false }
                    host = parsed
                    buffer = []
                    state = .pathStart
                    if override != nil { return true }
                } else {
                    if c == UInt8(ascii: "[") { isInBrackets = true }
                    if c == UInt8(ascii: "]") { isInBrackets = false }
                    buffer.append(c!)
                }

            case .port:
                if let c, Self.isDigit(c) {
                    buffer.append(c)
                } else if c == nil || c == slash || c == questionMark || c == hash || isSpecial && c == backslash || override != nil {
                    if !buffer.isEmpty {
                        var number = 0
                        for digit in buffer where number <= 65535 { number = number * 10 + Int(digit - 0x30) }
                        guard let value = UInt16(exactly: number) else { return false }
                        port = value == Self.defaultPort(scheme: scheme) ? nil : value
                        buffer = []
                        if override != nil { return true }
                    }
                    if override != nil { return false }
                    state = .pathStart
                    position -= 1
                } else {
                    return false
                }

            case .file:
                scheme = "file"
                host = ""
                if c == slash || c == backslash {
                    state = .fileSlash
                } else if let base, base.scheme == "file" {
                    (host, path, query) = (base.host, base.path, base.query)
                    if c == questionMark {
                        startQuery(&self)
                    } else if c == hash {
                        startFragment(&self)
                    } else if c != nil {
                        query = nil
                        if Self.startsWithDriveLetter(input[position...]) { path = .list([]) } else { shortenPath() }
                        state = .path
                        position -= 1
                    }
                } else {
                    state = .path
                    position -= 1
                }

            case .fileSlash:
                if c == slash || c == backslash {
                    state = .fileHost
                } else {
                    if let base, base.scheme == "file" {
                        host = base.host
                        if !Self.startsWithDriveLetter(input[min(position, input.count)...]), let first = base.segments.first, Self.isNormalizedDriveLetter(first) {
                            appendSegment(first)
                        }
                    }
                    state = .path
                    position -= 1
                }

            case .fileHost:
                if c == nil || c == slash || c == backslash || c == questionMark || c == hash {
                    position -= 1
                    if override == nil && Self.isDriveLetter(buffer) {
                        state = .path // The path state uses the buffer.
                    } else if buffer.isEmpty {
                        host = ""
                        if override != nil { return true }
                        state = .pathStart
                    } else {
                        guard let parsed = Self.parseHost(buffer, isOpaque: !isSpecial) else { return false }
                        host = parsed == "localhost" ? "" : parsed
                        if override != nil { return true }
                        buffer = []
                        state = .pathStart
                    }
                } else {
                    buffer.append(c!)
                }

            case .pathStart:
                if isSpecial {
                    state = .path
                    if c != slash && c != backslash { position -= 1 }
                } else if override == nil && c == questionMark {
                    startQuery(&self)
                } else if override == nil && c == hash {
                    startFragment(&self)
                } else if c != nil {
                    state = .path
                    if c != slash { position -= 1 }
                } else if override != nil && host == nil {
                    appendSegment([])
                }

            case .path:
                // Reads all segments, because each step of the loop above is slower.
                newSegments = segments
                func shorten() {
                    if scheme == "file", newSegments.count == 1, Self.isNormalizedDriveLetter(newSegments[0]) { return }
                    _ = newSegments.popLast()
                }
                let isSpecial = isSpecial, isFile = scheme == "file"
                while true {
                    let c = at(position)
                    let isSeparator = c == slash || isSpecial && c == backslash
                    if c == nil || isSeparator || override == nil && (c == questionMark || c == hash) {
                        switch Self.dotCount(buffer) {
                        case 2:
                            shorten()
                            if !isSeparator { newSegments.append([]) }
                        case 1:
                            if !isSeparator { newSegments.append([]) }
                        default:
                            if isFile && newSegments.isEmpty && Self.isDriveLetter(buffer) { buffer[1] = colon }
                            newSegments.append(buffer)
                        }
                        buffer = []
                        if !isSeparator { break }
                    } else {
                        Self.append(c!, to: &buffer, .path)
                    }
                    position += 1
                }
                path = .list(newSegments)
                if at(position) == questionMark { startQuery(&self) }
                if at(position) == hash { startFragment(&self) }

            case .opaquePath:
                guard case .opaque(var bytes) = path else { return false }
                path = .opaque([])
                while let c = at(position), c != questionMark, c != hash {
                    if c == 0x20 {
                        // A space before the query or the fragment would be at the end of the URL without them.
                        let next = at(position + 1)
                        if next == questionMark || next == hash { bytes.append(contentsOf: "%20".utf8) } else { bytes.append(c) }
                    } else {
                        Self.append(c, to: &bytes, .control)
                    }
                    position += 1
                }
                path = .opaque(bytes)
                if at(position) == questionMark { startQuery(&self) }
                if at(position) == hash { startFragment(&self) }

            case .query:
                let end = override == nil ? input[position...].firstIndex(of: hash) ?? input.count : input.count
                query! += Self.encoded(input[position..<end], isSpecial ? .specialQuery : .query)
                position = end
                if at(position) == hash { startFragment(&self) }

            case .fragment:
                fragment! += Self.encoded(input[min(position, input.count)...], .fragment)
                position = input.count
            }
            position += 1
        }
        return true
    }

    // MARK: - Hosts

    private static func parseHost(_ input: [UInt8], isOpaque: Bool) -> String? {
        if input.first == UInt8(ascii: "[") {
            guard input.last == UInt8(ascii: "]"), let address = parseIPv6(Array(input[1..<(input.count - 1)])) else { return nil }
            return "[" + serializeIPv6(address) + "]"
        }
        if isOpaque {
            return input.contains(where: isForbiddenInHost) ? nil : encoded(input, .control)
        }
        guard let domain = domainToASCII(String(decoding: percentDecoded(input), as: UTF8.self)), !domain.isEmpty else { return nil }
        let bytes = Array(domain.utf8)
        guard !bytes.contains(where: { isForbiddenInHost($0) || $0 <= 0x1F || $0 == UInt8(ascii: "%") || $0 == 0x7F }) else { return nil }
        let parts = domainParts(bytes)
        guard let last = parts.last, isNumber(last) else { return domain }
        return parseIPv4(parts)
    }

    private static func isForbiddenInHost(_ byte: UInt8) -> Bool {
        byte == 0 || byte == 0x09 || byte == 0x0A || byte == 0x0D || " #/:<>?@[\\]^|".utf8.contains(byte)
    }

    private static func domainToASCII(_ domain: String) -> String? {
        var domain = domain
        let isSimple = domain.withUTF8 { $0.allSatisfy { $0 < 0x80 } }
            && !domain.utf8.split(separator: UInt8(ascii: ".")).contains { $0.prefix(4).map(lowercased) == Array("xn--".utf8) }
        if isSimple { return String(decoding: domain.utf8.map(lowercased), as: UTF8.self) }
        #if canImport(Darwin) || os(Android)
        var capacity = 256
        while true {
            var length = 0
            var errors: Int32 = 0
            let text = String(unsafeUninitializedCapacity: capacity) { buffer in
                length = domain.withUTF8 { bytes in
                    buffer.withMemoryRebound(to: CChar.self) { out in
                        bytes.withMemoryRebound(to: CChar.self) {
                            #if canImport(Darwin)
                            ch_icu_domain_to_ascii($0.baseAddress, $0.count, out.baseAddress, capacity, &errors)
                            #else
                            ch_android_domain_to_ascii($0.baseAddress, $0.count, out.baseAddress, capacity, &errors)
                            #endif
                        }
                    }
                }
                return min(length, capacity)
            }
            if errors != 0 || length == 0 { return nil }
            if length <= capacity { return text }
            capacity = length
        }
        #else
        var components = URLComponents()
        components.scheme = "http"
        components.host = domain
        return components.encodedHost?.lowercased()
        #endif
    }

    /// The parts between the points, without an empty last part.
    private static func domainParts(_ domain: [UInt8]) -> [[UInt8]] {
        var parts = domain.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false).map { Array($0) }
        if parts.count > 1, parts.last!.isEmpty { parts.removeLast() }
        return parts
    }

    /// If a domain that ends with this part must be an IPv4 address.
    private static func isNumber(_ part: [UInt8]) -> Bool {
        !part.isEmpty && part.allSatisfy(isDigit) || parseIPv4Number(part) != nil
    }

    /// A number in decimal, hexadecimal (`0x`), or octal (`0`) form. A number that is too large is `UInt64.max`.
    private static func parseIPv4Number(_ part: [UInt8]) -> UInt64? {
        var digits = part[...]
        guard !digits.isEmpty else { return nil }
        var radix: UInt64 = 10
        if digits.count >= 2, digits.first == UInt8(ascii: "0") {
            let isHex = digits[digits.startIndex + 1] | 0x20 == UInt8(ascii: "x")
            radix = isHex ? 16 : 8
            digits = digits.dropFirst(isHex ? 2 : 1)
        }
        var number: UInt64 = 0
        for byte in digits {
            guard let digit = hexDigit(byte), digit < radix else { return nil }
            let (product, isLarge) = number.multipliedReportingOverflow(by: radix)
            let (sum, isLarger) = product.addingReportingOverflow(UInt64(digit))
            number = isLarge || isLarger || number == .max ? .max : sum
        }
        return number
    }

    private static func parseIPv4(_ parts: [[UInt8]]) -> String? {
        guard parts.count <= 4 else { return nil }
        var address: UInt64 = 0
        for (index, part) in parts.enumerated() {
            guard let number = parseIPv4Number(part) else { return nil }
            if index == parts.count - 1 {
                guard number < 1 << (8 * UInt64(5 - parts.count)) else { return nil }
                address += number
            } else {
                guard number <= 255 else { return nil }
                address += number << (8 * UInt64(3 - index))
            }
        }
        return [24, 16, 8, 0].map { String(address >> UInt64($0) & 255) }.joined(separator: ".")
    }

    private static func parseIPv6(_ input: [UInt8]) -> [UInt16]? {
        let colon = UInt8(ascii: ":")
        var address = [UInt16](repeating: 0, count: 8)
        var piece = 0
        var compress: Int?
        var position = 0
        func at(_ index: Int) -> UInt8? { index < input.count ? input[index] : nil }
        if at(0) == colon {
            guard at(1) == colon else { return nil }
            position = 2
            piece = 1
            compress = 1
        }
        while let c = at(position) {
            if piece == 8 { return nil }
            if c == colon {
                if compress != nil { return nil }
                position += 1
                piece += 1
                compress = piece
                continue
            }
            var value: UInt32 = 0
            var length = 0
            while length < 4, let digit = at(position).flatMap(hexDigit) {
                value = value << 4 | UInt32(digit)
                position += 1
                length += 1
            }
            if at(position) == UInt8(ascii: ".") {
                // The last four bytes can be an IPv4 address.
                if length == 0 || piece > 6 { return nil }
                position -= length
                let parts = input[position...].split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
                guard parts.count == 4 else { return nil }
                for (index, part) in parts.enumerated() {
                    guard (1...3).contains(part.count), part.allSatisfy(isDigit), part.count == 1 || part.first != UInt8(ascii: "0"),
                          let number = UInt16(String(decoding: part, as: UTF8.self)), number <= 255 else { return nil }
                    address[piece + index / 2] = address[piece + index / 2] << 8 | number
                }
                piece += 2
                break
            } else if at(position) == colon {
                position += 1
                if at(position) == nil { return nil }
            } else if at(position) != nil {
                return nil
            }
            address[piece] = UInt16(value)
            piece += 1
        }
        if let compress {
            let count = piece - compress
            address = Array(address[..<compress]) + [UInt16](repeating: 0, count: 8 - piece) + Array(address[compress..<(compress + count)])
        } else if piece != 8 {
            return nil
        }
        return address
    }

    private static func serializeIPv6(_ address: [UInt16]) -> String {
        // The first of the longest runs of zeros gets the short form, when it has more than one piece.
        var best = 0..<0
        var start = 0
        while start < 8 {
            var end = start
            while end < 8, address[end] == 0 { end += 1 }
            if end - start > max(best.count, 1) { best = start..<end }
            start = max(end, start + 1)
        }
        func text(_ pieces: ArraySlice<UInt16>) -> String { pieces.map { String($0, radix: 16) }.joined(separator: ":") }
        return best.isEmpty ? text(address[...]) : text(address[..<best.lowerBound]) + "::" + text(address[best.upperBound...])
    }
}
