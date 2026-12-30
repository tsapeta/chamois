import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import Security
#endif

/// Configuration for opt-in Web / WinterCG host globals installed via `JSVM.installWebGlobals(options:)`.
public struct WebGlobalsOptions: @unchecked Sendable {
    /// Install `setTimeout`, `clearTimeout`, `setInterval`, and `clearInterval` (default: `true`).
    public var installTimers: Bool

    /// Install `Headers`, `Request`, `Response`, and `fetch` backed by `URLSession` (default: `true`).
    /// Set to `false` for sandboxed VMs that should not have network access.
    public var enableFetch: Bool

    /// Optional custom `URLSession` used by `fetch`. Defaults to `URLSession.shared`.
    public var urlSession: URLSession?

    public init(
        installTimers: Bool = true,
        enableFetch: Bool = true,
        urlSession: URLSession? = nil
    ) {
        self.installTimers = installTimers
        self.enableFetch = enableFetch
        self.urlSession = urlSession
    }

    public static let `default` = WebGlobalsOptions()
    public static let sandboxed = WebGlobalsOptions(installTimers: true, enableFetch: false)
}

// MARK: - Backing Host Boxes for Web Globals

final class JSURLSearchParamsBox {
    var pairs: [(String, String)]
    weak var ownerURL: JSURLBox?

    init(pairs: [(String, String)] = [], ownerURL: JSURLBox? = nil) {
        self.pairs = pairs
        self.ownerURL = ownerURL
    }

    func notifyOwner() {
        ownerURL?.syncQueryFromParams(self)
    }

    func serialized() -> String {
        pairs.map { (k, v) in
            "\(Self.formUrlEncode(k))=\(Self.formUrlEncode(v))"
        }.joined(separator: "&")
    }

    static func parseQuery(_ raw: String) -> [(String, String)] {
        var s = raw
        if s.hasPrefix("?") { s.removeFirst() }
        guard !s.isEmpty else { return [] }
        var result: [(String, String)] = []
        for part in s.split(separator: "&", omittingEmptySubsequences: true) {
            if let eq = part.firstIndex(of: "=") {
                let k = formUrlDecode(String(part[..<eq]))
                let v = formUrlDecode(String(part[part.index(after: eq)...]))
                result.append((k, v))
            } else {
                result.append((formUrlDecode(String(part)), ""))
            }
        }
        return result
    }

    static func formUrlEncode(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        let hex: [UInt8] = Array("0123456789ABCDEF".utf8)
        for b in s.utf8 {
            if b == 0x20 {
                out.append("+")
            } else if (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || (b >= 0x30 && b <= 0x39)
                || b == 0x2A || b == 0x2D || b == 0x2E || b == 0x5F
            {
                out.append(Character(UnicodeScalar(b)))
            } else {
                out.append("%")
                out.append(Character(UnicodeScalar(hex[Int(b >> 4)])))
                out.append(Character(UnicodeScalar(hex[Int(b & 0x0F)])))
            }
        }
        return out
    }

    static func formUrlDecode(_ s: String) -> String {
        let bytes = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x2B { // '+'
                out.append(0x20)
                i += 1
            } else if b == 0x25, i + 2 < bytes.count,
                      let hi = hexVal(bytes[i + 1]),
                      let lo = hexVal(bytes[i + 2])
            {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(b)
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexVal(_ b: UInt8) -> UInt8? {
        if b >= 0x30 && b <= 0x39 { return b - 0x30 }
        if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
        if b >= 0x61 && b <= 0x66 { return b - 0x61 + 10 }
        return nil
    }
}

final class JSURLBox {
    var components: URLComponents
    var searchParamsBox: JSURLSearchParamsBox?

    init?(input: String, base: String?) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedURL: URL?
        if let base {
            let baseTrimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let baseURL = URL(string: baseTrimmed), baseURL.scheme != nil else {
                return nil
            }
            resolvedURL = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
        } else {
            resolvedURL = URL(string: trimmed)
        }
        guard let url = resolvedURL,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = comps.scheme, !scheme.isEmpty
        else {
            return nil
        }
        var normalized = comps
        normalized.scheme = scheme.lowercased()
        if let h = normalized.host {
            normalized.host = h.lowercased()
        }
        let defaultPort = Self.defaultPort(for: normalized.scheme ?? "")
        if let p = normalized.port, let dp = defaultPort, p == dp {
            normalized.port = nil
        }
        if Self.isSpecialScheme(normalized.scheme ?? "") {
            if normalized.host == nil { return nil }
            if normalized.path.isEmpty {
                normalized.path = "/"
            }
        }
        self.components = normalized
    }

    static func isSpecialScheme(_ scheme: String) -> Bool {
        switch scheme {
        case "http", "https", "ws", "wss", "ftp", "file": return true
        default: return false
        }
    }

    static func defaultPort(for scheme: String) -> Int? {
        switch scheme {
        case "http", "ws": return 80
        case "https", "wss": return 443
        case "ftp": return 21
        default: return nil
        }
    }

    var protocolString: String {
        "\(components.scheme ?? ""):"
    }

    var hostname: String {
        components.host ?? ""
    }

    var portString: String {
        if let p = components.port {
            if let dp = Self.defaultPort(for: components.scheme ?? ""), p == dp {
                return ""
            }
            return String(p)
        }
        return ""
    }

    var host: String {
        let h = hostname
        let p = portString
        return p.isEmpty ? h : "\(h):\(p)"
    }

    var origin: String {
        let scheme = components.scheme ?? ""
        switch scheme {
        case "http", "https", "ws", "wss", "ftp":
            return "\(scheme)://\(host)"
        default:
            return "null"
        }
    }

    var pathname: String {
        let p = components.percentEncodedPath
        if p.isEmpty && Self.isSpecialScheme(components.scheme ?? "") {
            return "/"
        }
        return p
    }

    var search: String {
        if let q = components.percentEncodedQuery, !q.isEmpty {
            return "?\(q)"
        }
        return ""
    }

    var hash: String {
        if let f = components.percentEncodedFragment, !f.isEmpty {
            return "#\(f)"
        }
        return ""
    }

    var href: String {
        components.url?.absoluteString ?? ""
    }

    func syncQueryFromParams(_ params: JSURLSearchParamsBox) {
        let ser = params.serialized()
        components.percentEncodedQuery = ser.isEmpty ? nil : ser
    }

    func setSearch(_ raw: String) {
        var s = raw
        if s.hasPrefix("?") { s.removeFirst() }
        components.percentEncodedQuery = s.isEmpty ? nil : s
        if let sp = searchParamsBox {
            sp.pairs = JSURLSearchParamsBox.parseQuery(s)
        }
    }
}

// MARK: - Opt-in Web Globals Installation

public extension JSVM {
    /// Installs standard opt-in Web / WinterCG globals on `globalThis`:
    /// `atob`, `btoa`, `TextEncoder`, `TextDecoder`, `structuredClone`, `crypto`
    /// (`getRandomValues`, `randomUUID`, `subtle.digest`), `URL`, `URLSearchParams`,
    /// optional timers (`setTimeout`/`setInterval`), and optional `Headers`/`Request`/`Response`/`fetch`.
    ///
    /// Returns the VM's `JSEventLoop` so callers can drive pending timers and async operations
    /// via `drain(on:)` or `drainAsync(on:)`.
    /// Registers `ChamoisWeb` host-box and builtin-binding snapshot hooks on `JSVM`.
    /// Called automatically by `installWebGlobals(options:)`; call explicitly at process startup
    /// when restoring a `.chsnap` snapshot created with Web globals before calling `installWebGlobals`.
    static func registerWebGlobalsSnapshotSupport() {
        if webSnapshotHooks != nil { return }
        webSnapshotHooks = WebGlobalsSnapshotHooks(
            install: { vm, enableFetch in
                try vm.installWebGlobals(options: enableFetch ? .default : .sandboxed)
            },
            isSupportedHostBox: { obj in
                obj is JSURLBox || obj is JSURLSearchParamsBox || obj is JSHeadersBox
            },
            isURLBox: { obj in
                obj is JSURLBox
            },
            encodeHostBox: { obj, lookupURLId in
                if let u = obj as? JSURLBox {
                    return .url(href: u.href)
                }
                if let sp = obj as? JSURLSearchParamsBox {
                    let ownerId = sp.ownerURL.flatMap { lookupURLId($0) } ?? UInt32.max
                    return .urlSearchParams(pairs: sp.pairs, ownerHostId: ownerId)
                }
                if let hdrs = obj as? JSHeadersBox {
                    return .headers(entries: hdrs.entries)
                }
                return nil
            },
            decodeHostBox: { payload in
                switch payload {
                case .url(let href):
                    guard let urlBox = JSURLBox(input: href, base: nil) else {
                        throw SnapshotError.corruptHeader("invalid serialized URL '\(href)'")
                    }
                    return urlBox
                case .urlSearchParams(let pairs, _):
                    return JSURLSearchParamsBox(pairs: pairs, ownerURL: nil)
                case .headers(let entries):
                    let hdrs = JSHeadersBox()
                    hdrs.entries = entries
                    return hdrs
                }
            },
            linkSearchParamsOwner: { paramsObj, urlObj in
                if let sp = paramsObj as? JSURLSearchParamsBox, let urlBox = urlObj as? JSURLBox {
                    sp.ownerURL = urlBox
                    urlBox.searchParamsBox = sp
                }
            }
        )
    }

    @discardableResult
    func installWebGlobals(options: WebGlobalsOptions = .default) throws -> JSEventLoop {
        Self.registerWebGlobalsSnapshotSupport()
        return try withBoundary {
            let loop = ensureEventLoop()
            recordBuiltinInstall(options.enableFetch ? BuiltinInstallRun.web : BuiltinInstallRun.webWithoutFetch)
            if options.installTimers {
                try loop.timers.install(on: self)
            }
            let webStartId = nativeFunctions.count
            try installBase64Globals()
            try installTextEncoderDecoderGlobals()
            try installWebEventGlobals()
            try installWebBlobGlobals()
            try installWebCompressionGlobals()
            try installWebStreamsGlobals()
            try installStructuredCloneGlobal()
            try installCryptoGlobal()
            try installPerformanceClass()
            try installURLGlobals()
            if options.enableFetch {
                try installFetchGlobals(session: options.urlSession)
                try installWebSocketGlobal()
            }
            for id in webStartId..<nativeFunctions.count {
                let uid = UInt32(id)
                if nativeFnSnapshotKeys[uid] == nil {
                    nativeFnSnapshotKeys[uid] = "chamois.web.\(id - webStartId):\(nativeFnMeta[id].name)"
                }
            }
            webGlobalsInstalled = true
            return loop
        }
    }
}

// MARK: - Buffer Source Helper

extension JSVM {
    /// Defines `Symbol.toStringTag` of a Web object, so that `Object.prototype.toString` gives `[object URL]`.
    /// `object` must be in the old generation or pinned: it is read again after the allocation of the string.
    func defineWebTag(_ name: String, on object: @autoclosure () -> JSValue) throws {
        let tag = try allocString(name, oldGen: true)
        try defineBuiltin(object(), name: JSVM.symToStringTag, value: tag, attrs: .configurable)
    }
}

// MARK: - 1. atob / btoa

private extension JSVM {
    func installBase64Globals() throws {
        let b64Table: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)

        let btoaFn = try registerNativeFunction({ vm, _, args in
            guard let first = args.first else {
                throw VMError.jsException("TypeError: btoa requires 1 argument")
            }
            let units = try vm.toJSStringUTF16(first)
            var bytes = [UInt8]()
            bytes.reserveCapacity(units.count)
            for u in units {
                if u > 0xFF {
                    throw VMError.jsException("InvalidCharacterError: String contains characters outside the Latin1 range")
                }
                bytes.append(UInt8(u))
            }
            if bytes.isEmpty { return try vm.allocString("") }
            var out = [UInt8]()
            out.reserveCapacity(((bytes.count + 2) / 3) * 4)
            var i = 0
            while i < bytes.count {
                let b0 = UInt32(bytes[i])
                let has1 = i + 1 < bytes.count
                let has2 = i + 2 < bytes.count
                let b1 = has1 ? UInt32(bytes[i + 1]) : 0
                let b2 = has2 ? UInt32(bytes[i + 2]) : 0
                let triple = (b0 << 16) | (b1 << 8) | b2
                out.append(b64Table[Int((triple >> 18) & 0x3F)])
                out.append(b64Table[Int((triple >> 12) & 0x3F)])
                out.append(has1 ? b64Table[Int((triple >> 6) & 0x3F)] : UInt8(ascii: "="))
                out.append(has2 ? b64Table[Int(triple & 0x3F)] : UInt8(ascii: "="))
                i += 3
            }
            return try vm.allocString(String(decoding: out, as: UTF8.self))
        }, name: "btoa", length: 1)
        let btoaPin = pinRoot(btoaFn)
        defer { unpinRoot(btoaPin) }
        try defineBuiltin(.object(globalObject), name: "btoa", value: getRoot(btoaPin), attrs: .builtinMethod)

        let atobFn = try registerNativeFunction({ vm, _, args in
            guard let first = args.first else {
                throw VMError.jsException("TypeError: atob requires 1 argument")
            }
            let units = try vm.toJSStringUTF16(first)
            var cleaned = [UInt8]()
            cleaned.reserveCapacity(units.count)
            for u in units {
                // Strip WHATWG ASCII whitespace: \t \n \f \r space
                if u == 0x09 || u == 0x0A || u == 0x0C || u == 0x0D || u == 0x20 { continue }
                if u > 0x7F {
                    throw VMError.jsException("InvalidCharacterError: The string to be decoded is not correctly encoded")
                }
                cleaned.append(UInt8(u))
            }
            if cleaned.count % 4 == 0 {
                if cleaned.last == UInt8(ascii: "=") {
                    cleaned.removeLast()
                    if cleaned.last == UInt8(ascii: "=") {
                        cleaned.removeLast()
                    }
                }
            }
            if cleaned.count % 4 == 1 {
                throw VMError.jsException("InvalidCharacterError: The string to be decoded is not correctly encoded")
            }
            func decodeChar(_ b: UInt8) -> UInt32? {
                if b >= 0x41 && b <= 0x5A { return UInt32(b - 0x41) }
                if b >= 0x61 && b <= 0x7A { return UInt32(b - 0x61 + 26) }
                if b >= 0x30 && b <= 0x39 { return UInt32(b - 0x30 + 52) }
                if b == 0x2B { return 62 }
                if b == 0x2F { return 63 }
                return nil
            }
            var outUnits = [UInt16]()
            outUnits.reserveCapacity((cleaned.count * 3) / 4)
            var buffer: UInt32 = 0
            var bits: Int = 0
            for b in cleaned {
                guard let v = decodeChar(b) else {
                    throw VMError.jsException("InvalidCharacterError: The string to be decoded is not correctly encoded")
                }
                buffer = (buffer << 6) | v
                bits += 6
                if bits >= 8 {
                    bits -= 8
                    outUnits.append(UInt16((buffer >> bits) & 0xFF))
                }
            }
            if outUnits.isEmpty { return try vm.allocString("") }
            return try outUnits.withUnsafeBufferPointer { buf in
                try vm.allocStringFromUTF16(buf.baseAddress, count: buf.count)
            }
        }, name: "atob", length: 1)
        let atobPin = pinRoot(atobFn)
        defer { unpinRoot(atobPin) }
        try defineBuiltin(.object(globalObject), name: "atob", value: getRoot(atobPin), attrs: .builtinMethod)
    }
}

// MARK: - 2. structuredClone

private extension JSVM {
    func installStructuredCloneGlobal() throws {
        let scFn = try registerNativeFunction({ vm, _, args in
            let rootVal = args.first ?? .undefined
            let optVal = args.count > 1 ? args[1] : .undefined
            return try vm.structuredCloneValue(rootVal, options: optVal)
        }, name: "structuredClone", length: 1)
        let scPin = pinRoot(scFn)
        defer { unpinRoot(scPin) }
        try defineBuiltin(.object(globalObject), name: "structuredClone", value: getRoot(scPin), attrs: .builtinMethod)
    }

    func structuredCloneValue(_ value: JSValue, options: JSValue) throws -> JSValue {
        let topMark = pushTempRoot(value)
        let optIdx = pushTempRoot(options)
        defer { popTempRoots(to: topMark) }

        // Parse optional `{ transfer: [...] }` list (ArrayBuffers to transfer & detach)
        var transferRoots: [HostRoot] = []
        defer {
            for r in transferRoots { unpinRoot(r) }
        }
        let opt = tempRoot(at: optIdx)
        if !opt.isUndefined && !opt.isNull {
            guard opt.isObject || opt.isClosure else {
                throw VMError.jsException("TypeError: structuredClone options must be an object")
            }
            let transferProp = try getPropertyThrowing(opt, atomId: internAtom("transfer"))
            if !transferProp.isUndefined && !transferProp.isNull {
                let tMark = pushTempRoot(transferProp)
                defer { popTempRoots(to: tMark) }
                let lenVal = try getPropertyThrowing(tempRoot(at: tMark), atomId: internAtom("length"))
                let len = Int(max(0.0, try toNumberThrowing(lenVal)))
                for i in 0..<len {
                    let elem = try getPropertyThrowing(tempRoot(at: tMark), atomId: internAtom(String(i)))
                    syncFromC()
                    guard elem.isObject, let ep = elem.asPtr, !ep.isNull,
                          UInt32(heap.rawPtr(ep).load(as: ChCellHeader.self).kind) == CH_CELL_ARRAY_BUFFER
                    else {
                        throw VMError.jsException("DataCloneError: Transfer list item is not an ArrayBuffer")
                    }
                    let ab = heap.rawPtr(ep).load(as: ChArrayBufferCell.self)
                    if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                        throw VMError.jsException("DataCloneError: Cannot transfer a detached ArrayBuffer")
                    }
                    if (ab.header.aux & UInt16(CH_AB_AUX_SHARED)) != 0 {
                        throw VMError.jsException("DataCloneError: SharedArrayBuffer cannot be transferred")
                    }
                    // Reject duplicates in transfer list
                    if transferRoots.contains(where: { getRoot($0).raw == elem.raw }) {
                        throw VMError.jsException("DataCloneError: Duplicate ArrayBuffer in transfer list")
                    }
                    transferRoots.append(pinRoot(elem))
                }
            }
        }

        // GC-safe memoization table supporting circular references and shared ArrayBuffers.
        // Uses pinned HostRoots + lazy raw-offset cache invalidated on any GC epoch change.
        var pairs: [(src: HostRoot, dst: HostRoot)] = []
        var rawIndex: [UInt32: Int] = [:]
        var cachedGCs: Int = heap.minorGCs &+ heap.majorGCs
        defer {
            for p in pairs {
                unpinRoot(p.src)
                unpinRoot(p.dst)
            }
        }

        func refreshIndexIfNeeded() {
            let curGCs = heap.minorGCs &+ heap.majorGCs
            if curGCs != cachedGCs {
                rawIndex.removeAll(keepingCapacity: true)
                for i in pairs.indices {
                    if let sp = getRoot(pairs[i].src).asPtr {
                        rawIndex[sp.raw] = i
                    }
                }
                cachedGCs = curGCs
            }
        }

        func lookupMemo(_ srcPtr: HeapPtr32) -> JSValue? {
            refreshIndexIfNeeded()
            guard let idx = rawIndex[srcPtr.raw] else { return nil }
            return getRoot(pairs[idx].dst)
        }

        func recordMemo(src: JSValue, dst: JSValue) {
            refreshIndexIfNeeded()
            let idx = pairs.count
            pairs.append((pinRoot(src), pinRoot(dst)))
            if let sp = src.asPtr {
                rawIndex[sp.raw] = idx
            }
        }

        let dateAtom = internAtom(JSVM.dateValueAtomName)
        let reSrcAtom = internAtom(JSVM.reSourceAtomName)
        let reFlgAtom = internAtom(JSVM.reFlagsAtomName)
        let errDataAtom = internAtom(JSVM.errorDataAtomName)
        let mapCtor = getGlobal("Map")
        let setCtor = getGlobal("Set")
        let mapCtorRoot = pinRoot(mapCtor)
        let setCtorRoot = pinRoot(setCtor)
        defer {
            unpinRoot(mapCtorRoot)
            unpinRoot(setCtorRoot)
        }

        func cloneInner(_ cur: JSValue, depth: Int) throws -> JSValue {
            guard depth < 256 else {
                throw VMError.jsException("RangeError: Maximum structuredClone call depth exceeded")
            }
            if !cur.isHeapPtr {
                if cur.isHostCap {
                    throw VMError.jsException("DataCloneError: Host handle cannot be cloned")
                }
                return cur
            }
            if cur.isString { return cur }
            if cur.isCell {
                if isSymbolValue(cur) {
                    throw VMError.jsException("DataCloneError: Symbol could not be cloned")
                }
                if isBigIntValue(cur) { return cur }
                throw VMError.jsException("DataCloneError: Value could not be cloned")
            }
            if cur.isClosure {
                throw VMError.jsException("DataCloneError: Function could not be cloned")
            }
            guard cur.isObject, let ptr = cur.asPtr, !ptr.isNull else {
                throw VMError.jsException("DataCloneError: Value could not be cloned")
            }

            if let existing = lookupMemo(ptr) {
                return existing
            }

            let srcMark = pushTempRoot(cur)
            defer { popTempRoots(to: srcMark) }

            syncFromC()
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            switch UInt32(hdr.kind) {
            case CH_CELL_NATIVE_FN, CH_CELL_ACCESSOR, CH_CELL_HOST_OBJECT, CH_CELL_JSI_HOST_OBJ:
                throw VMError.jsException("DataCloneError: Object could not be cloned")

            case CH_CELL_ARRAY_BUFFER:
                let ab = heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
                if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                    throw VMError.jsException("DataCloneError: ArrayBuffer is detached")
                }
                if (ab.header.aux & UInt16(CH_AB_AUX_SHARED)) != 0 {
                    // SharedArrayBuffer shares underlying storage
                    recordMemo(src: tempRoot(at: srcMark), dst: tempRoot(at: srcMark))
                    return tempRoot(at: srcMark)
                }
                let byteLen = Int(ab.header.extra)
                var copiedBytes: [UInt8] = []
                if byteLen > 0, let data = ab.data {
                    copiedBytes = Array(UnsafeBufferPointer<UInt8>(start: data, count: byteLen))
                }
                let newAB = try copiedBytes.withUnsafeBufferPointer { buf in
                    try allocArrayBuffer(copying: buf)
                }
                recordMemo(src: tempRoot(at: srcMark), dst: newAB)
                return newAB

            case CH_CELL_TYPED_ARRAY:
                let ta = heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
                guard ta.buffer != 0 else {
                    throw VMError.jsException("DataCloneError: TypedArray has a detached ArrayBuffer")
                }
                let srcABVal = JSValue.object(HeapPtr32(unchecked: ta.buffer))
                let kind = ta.header.aux
                let byteOff = ta.byteOffset
                let length = ta.header.extra
                let flags = ta.header.flags
                let dstAB = try cloneInner(srcABVal, depth: depth + 1)
                let abIdx = pushTempRoot(dstAB)

                syncFromC()
                let newTaPtr = try heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: self)
                syncToC()
                let movedAB = tempRoot(at: abIdx).asPtr!
                let isOld = !heap.isInNursery(newTaPtr.raw)
                let newTa = heap.rawPtr(newTaPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
                let cleanFlags = (flags & ~UInt8(CH_FLAG_OLD_GEN)) | (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0)
                newTa.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_TYPED_ARRAY),
                    flags: cleanFlags,
                    aux: kind,
                    extra: length
                )
                newTa.pointee.buffer = movedAB.raw
                newTa.pointee.byteOffset = byteOff
                heap.writeBarrier(container: newTaPtr.raw, stored: .object(movedAB))
                let res = JSValue.object(newTaPtr)
                recordMemo(src: tempRoot(at: srcMark), dst: res)
                return res

            case CH_CELL_DATA_VIEW:
                let dv = heap.rawPtr(ptr).load(as: ChDataViewCell.self)
                guard dv.buffer != 0 else {
                    throw VMError.jsException("DataCloneError: DataView has a detached ArrayBuffer")
                }
                let srcABVal = JSValue.object(HeapPtr32(unchecked: dv.buffer))
                let byteOff = dv.byteOffset
                let byteLen = dv.header.extra
                let flags = dv.header.flags
                let dstAB = try cloneInner(srcABVal, depth: depth + 1)
                let abIdx = pushTempRoot(dstAB)

                syncFromC()
                let newDvPtr = try heap.alloc(bytes: MemoryLayout<ChDataViewCell>.stride, roots: self)
                syncToC()
                let movedAB = tempRoot(at: abIdx).asPtr!
                let isOld = !heap.isInNursery(newDvPtr.raw)
                let newDv = heap.rawPtr(newDvPtr).assumingMemoryBound(to: ChDataViewCell.self)
                let cleanFlags = (flags & ~UInt8(CH_FLAG_OLD_GEN)) | (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0)
                newDv.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_DATA_VIEW),
                    flags: cleanFlags,
                    aux: 0,
                    extra: byteLen
                )
                newDv.pointee.buffer = movedAB.raw
                newDv.pointee.byteOffset = byteOff
                heap.writeBarrier(container: newDvPtr.raw, stored: .object(movedAB))
                let res = JSValue.object(newDvPtr)
                recordMemo(src: tempRoot(at: srcMark), dst: res)
                return res

            case CH_CELL_ARRAY:
                let ac = heap.rawPtr(ptr).load(as: ChArrayCell.self)
                let len = Int(ac.header.extra)
                if ac.storage == 0 && len > 0 {
                    let sparse = try allocSparseArray(length: ac.header.extra)
                    recordMemo(src: tempRoot(at: srcMark), dst: sparse)
                    return sparse
                }
                if ac.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                    let dstArr = try allocArray(capacity: Swift.max(len, 4), elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
                    syncFromC()
                    let curSrcPtr = tempRoot(at: srcMark).asPtr!
                    let curAc = heap.rawPtr(curSrcPtr).load(as: ChArrayCell.self)
                    if len > 0, curAc.storage != 0, let dstPtr = dstArr.asPtr {
                        let srcSt = HeapPtr32(unchecked: curAc.storage)
                        let srcDa = heap.rawPtr(srcSt).load(as: ChDoubleArrayCell.self)
                        let copyCount = min(len, Int(srcDa.len))
                        let dstAc = heap.rawPtr(dstPtr).assumingMemoryBound(to: ChArrayCell.self)
                        let dstSt = HeapPtr32(unchecked: dstAc.pointee.storage)
                        let dstDa = heap.rawPtr(dstSt).assumingMemoryBound(to: ChDoubleArrayCell.self)
                        if copyCount > 0 {
                            memcpy(
                                heap.rawPtr(dstSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride),
                                heap.rawPtr(srcSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride),
                                copyCount * 8
                            )
                        }
                        dstDa.pointee.len = UInt32(copyCount)
                        dstAc.pointee.header.extra = UInt32(len)
                    }
                    recordMemo(src: tempRoot(at: srcMark), dst: dstArr)
                    return dstArr
                }

                let dstArr = try allocArray(capacity: Swift.max(len, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let dstIdx = pushTempRoot(dstArr)
                recordMemo(src: tempRoot(at: srcMark), dst: tempRoot(at: dstIdx))
                for i in 0..<len {
                    let curSrc = tempRoot(at: srcMark)
                    let elem = try getPropertyThrowing(curSrc, atomId: internAtom(String(i)))
                    let clonedElem = try cloneInner(elem, depth: depth + 1)
                    try arrayPush(arrayVal: tempRoot(at: dstIdx), element: clonedElem)
                }
                return tempRoot(at: dstIdx)

            case CH_CELL_OBJECT:
                if let (className, state) = try webStateToClone(tempRoot(at: srcMark)) {
                    let copy = try makeWebClone(className, state: state)
                    recordMemo(src: tempRoot(at: srcMark), dst: copy)
                    return copy
                }
                // 1. Date
                if shapes.lookupSlot(shapeId: hdr.extra, atomId: dateAtom) != nil {
                    let ms = getProperty(tempRoot(at: srcMark), atomId: dateAtom).asNumber ?? .nan
                    let dateCtor = getGlobal("Date")
                    let argsArr: [JSValue] = [.number(ms)]
                    let clonedDate = try argsArr.withUnsafeBufferPointer { buf in
                        try constructValue(dateCtor, args: buf)
                    }
                    recordMemo(src: tempRoot(at: srcMark), dst: clonedDate)
                    return clonedDate
                }
                // 2. RegExp
                if shapes.lookupSlot(shapeId: hdr.extra, atomId: reSrcAtom) != nil {
                    let srcStr = getProperty(tempRoot(at: srcMark), atomId: reSrcAtom)
                    let flgStr = getProperty(tempRoot(at: srcMark), atomId: reFlgAtom)
                    let sIdx = pushTempRoot(srcStr)
                    let fIdx = pushTempRoot(flgStr)
                    let reCtor = getGlobal("RegExp")
                    let argsArr: [JSValue] = [tempRoot(at: sIdx), tempRoot(at: fIdx)]
                    let clonedRe = try argsArr.withUnsafeBufferPointer { buf in
                        try constructValue(reCtor, args: buf)
                    }
                    recordMemo(src: tempRoot(at: srcMark), dst: clonedRe)
                    return clonedRe
                }
                // 3. Map
                if let cid = webCollectionId(of: tempRoot(at: srcMark)), isMapCollection(cid) {
                    let emptyArgs: [JSValue] = []
                    let dstMap = try emptyArgs.withUnsafeBufferPointer { buf in
                        try constructValue(getRoot(mapCtorRoot), args: buf)
                    }
                    let dstIdx = pushTempRoot(dstMap)
                    recordMemo(src: tempRoot(at: srcMark), dst: tempRoot(at: dstIdx))
                    // Snapshot keys & values as roots first (safe across allocations)
                    let entryRoots = pinMapEntryRoots(cid)
                    defer {
                        for (kr, vr) in entryRoots {
                            unpinRoot(kr)
                            unpinRoot(vr)
                        }
                    }
                    let setMethod = getProperty(tempRoot(at: dstIdx), atomId: internAtom("set"))
                    let setFnIdx = pushTempRoot(setMethod)
                    for (kr, vr) in entryRoots {
                        let ck = try cloneInner(getRoot(kr), depth: depth + 1)
                        let ckIdx = pushTempRoot(ck)
                        let cv = try cloneInner(getRoot(vr), depth: depth + 1)
                        let cvIdx = pushTempRoot(cv)
                        _ = try call(tempRoot(at: setFnIdx), thisVal: tempRoot(at: dstIdx), args: [tempRoot(at: ckIdx), tempRoot(at: cvIdx)])
                        popTempRoots(to: ckIdx)
                    }
                    return tempRoot(at: dstIdx)
                }
                // 4. Set
                if let cid = webCollectionId(of: tempRoot(at: srcMark)), isSetCollection(cid) {
                    let emptyArgs: [JSValue] = []
                    let dstSet = try emptyArgs.withUnsafeBufferPointer { buf in
                        try constructValue(getRoot(setCtorRoot), args: buf)
                    }
                    let dstIdx = pushTempRoot(dstSet)
                    recordMemo(src: tempRoot(at: srcMark), dst: tempRoot(at: dstIdx))
                    let itemRoots = pinSetItemRoots(cid)
                    defer {
                        for r in itemRoots { unpinRoot(r) }
                    }
                    let addMethod = getProperty(tempRoot(at: dstIdx), atomId: internAtom("add"))
                    let addFnIdx = pushTempRoot(addMethod)
                    for r in itemRoots {
                        let cv = try cloneInner(getRoot(r), depth: depth + 1)
                        let cvIdx = pushTempRoot(cv)
                        _ = try call(tempRoot(at: addFnIdx), thisVal: tempRoot(at: dstIdx), args: [tempRoot(at: cvIdx)])
                        popTempRoots(to: cvIdx)
                    }
                    return tempRoot(at: dstIdx)
                }
                // 5. Error
                if shapes.lookupSlot(shapeId: hdr.extra, atomId: errDataAtom) != nil {
                    let nameVal = getProperty(tempRoot(at: srcMark), atomId: internAtom("name"))
                    let msgVal = getProperty(tempRoot(at: srcMark), atomId: internAtom("message"))
                    let errName = (nameVal.isString ? readString(nameVal) : nil) ?? "Error"
                    let errMsg = (msgVal.isString ? readString(msgVal) : nil) ?? ""
                    let clonedErr = try makeError(name: errName, message: errMsg, hasMessage: !msgVal.isUndefined)
                    let dstIdx = pushTempRoot(clonedErr)
                    recordMemo(src: tempRoot(at: srcMark), dst: tempRoot(at: dstIdx))
                    let causeVal = getProperty(tempRoot(at: srcMark), atomId: internAtom("cause"))
                    if !causeVal.isUndefined {
                        let clonedCause = try cloneInner(causeVal, depth: depth + 1)
                        try defineOwnProperty(tempRoot(at: dstIdx), atomId: internAtom("cause"), value: clonedCause, attrs: .builtinMethod)
                    }
                    return tempRoot(at: dstIdx)
                }

                // 6. Plain object (own enumerable string properties)
                if shapes.hasLazyProps(hdr.extra) {
                    try materializeAllLazyProperties(tempRoot(at: srcMark))
                }
                let curSrcHdr = heap.rawPtr(tempRoot(at: srcMark).asPtr!).load(as: ChCellHeader.self)
                let ordered = shapes.orderedEntries(of: curSrcHdr.extra, enumerableOnly: true)
                let dstPtr = try allocObjectCell(inlineCap: UInt16(Swift.max(ordered.count, 4)))
                let dstIdx = pushTempRoot(.object(dstPtr))
                recordMemo(src: tempRoot(at: srcMark), dst: tempRoot(at: dstIdx))
                for (atomId, _) in ordered {
                    let key = atomName(atomId)
                    if key.hasPrefix(JSVM.symPrefix) || key.hasPrefix(JSVM.privPrefix) || key.hasPrefix(JSVM.internalPrefix) {
                        continue
                    }
                    let propVal = try getPropertyThrowing(tempRoot(at: srcMark), atomId: atomId)
                    let clonedVal = try cloneInner(propVal, depth: depth + 1)
                    try setProperty(tempRoot(at: dstIdx), atomId: atomId, value: clonedVal)
                }
                return tempRoot(at: dstIdx)

            default:
                throw VMError.jsException("DataCloneError: Value could not be cloned")
            }
        }

        let cloned = try cloneInner(tempRoot(at: topMark), depth: 0)
        // Detach all ArrayBuffers listed in `options.transfer`
        for tr in transferRoots {
            detachArrayBuffer(getRoot(tr))
        }
        return cloned
    }
}

// MARK: - 3. crypto (getRandomValues, randomUUID, subtle.digest)

private extension JSVM {
    func fillSecureRandomBytes(_ ptr: UnsafeMutableRawPointer, count: Int) throws {
        guard count > 0 else { return }
        #if canImport(Security)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, ptr)
        if status != errSecSuccess {
            throw VMError.jsException("OperationError: Failed to generate secure random bytes")
        }
        #else
        if ch_random_bytes(ptr, count) == 0 {
            throw VMError.jsException("OperationError: Failed to generate secure random bytes")
        }
        #endif
    }

    func installCryptoGlobal() throws {
        let cryptoObj = JSValue.object(try allocObjectCell(inlineCap: 8, oldGen: true))
        let cryptoPin = pinRoot(cryptoObj)
        defer { unpinRoot(cryptoPin) }

        let getRandomValuesFn = try registerNativeFunction({ vm, _, args in
            guard let first = args.first, first.isObject, let ptr = first.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: crypto.getRandomValues requires an integer TypedArray")
            }
            vm.syncFromC()
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard UInt32(ta.header.kind) == CH_CELL_TYPED_ARRAY else {
                throw VMError.jsException("TypeError: crypto.getRandomValues requires an integer TypedArray")
            }
            let kind = UInt32(ta.header.aux)
            if kind == CH_TA_FLOAT32 || kind == CH_TA_FLOAT64 {
                throw VMError.jsException("TypeMismatchError: crypto.getRandomValues does not support floating-point TypedArrays")
            }
            guard ta.buffer != 0 else {
                throw VMError.jsException("TypeError: TypedArray has a detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: ta.buffer)
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.jsException("TypeError: TypedArray has a detached ArrayBuffer")
            }
            let elemSize = Int(ch_typed_array_elem_size(ta.header.aux))
            let liveLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            let byteLen = liveLen * elemSize
            if byteLen > 65_536 {
                throw VMError.jsException("QuotaExceededError: The ArrayBufferView's byte length (\(byteLen)) exceeds the number of bytes of entropy available via this API (65536)")
            }
            if byteLen > 0, let data = ab.data {
                try vm.fillSecureRandomBytes(data.advanced(by: Int(ta.byteOffset)), count: byteLen)
            }
            return first
        }, name: "getRandomValues", length: 1)
        let grvPin = pinRoot(getRandomValuesFn)
        defer { unpinRoot(grvPin) }
        try defineBuiltin(getRoot(cryptoPin), name: "getRandomValues", value: getRoot(grvPin), attrs: .builtinMethod)

        let randomUUIDFn = try registerNativeFunction({ vm, _, _ in
            var bytes = [UInt8](repeating: 0, count: 16)
            try bytes.withUnsafeMutableBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    try vm.fillSecureRandomBytes(base, count: 16)
                }
            }
            // RFC 4122 version 4 & variant 10xx
            bytes[6] = (bytes[6] & 0x0F) | 0x40
            bytes[8] = (bytes[8] & 0x3F) | 0x80
            let hex: [UInt8] = Array("0123456789abcdef".utf8)
            var out = [UInt8]()
            out.reserveCapacity(36)
            for i in 0..<16 {
                if i == 4 || i == 6 || i == 8 || i == 10 {
                    out.append(UInt8(ascii: "-"))
                }
                out.append(hex[Int(bytes[i] >> 4)])
                out.append(hex[Int(bytes[i] & 0x0F)])
            }
            return try vm.allocString(String(decoding: out, as: UTF8.self))
        }, name: "randomUUID", length: 0)
        let uuidPin = pinRoot(randomUUIDFn)
        defer { unpinRoot(uuidPin) }
        try defineBuiltin(getRoot(cryptoPin), name: "randomUUID", value: getRoot(uuidPin), attrs: .builtinMethod)

        let subtleObj = JSValue.object(try allocObjectCell(inlineCap: 4, oldGen: true))
        let subtlePin = pinRoot(subtleObj)
        defer { unpinRoot(subtlePin) }

        let digestFn = try registerNativeFunction({ vm, _, args in
            let rootMark = vm.tempRootCount
            let aMark = args.count >= 1 ? vm.pushTempRoot(args[0]) : -1
            let dIdx = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: rootMark) }
            let cap = try vm.createPromiseCapability()
            let pMark = vm.pushTempRoot(cap.promise(in: vm))
            do {
                guard aMark >= 0 && dIdx >= 0 else {
                    throw VMError.jsException("TypeError: crypto.subtle.digest requires 2 arguments")
                }

                let algName: String
                let aVal = vm.tempRoot(at: aMark)
                if aVal.isString {
                    algName = (vm.readString(aVal) ?? "").uppercased()
                } else if aVal.isObject {
                    let n = try vm.getPropertyThrowing(aVal, atomId: vm.internAtom("name"))
                    algName = try vm.toJSString(n).uppercased()
                } else {
                    throw VMError.jsException("TypeError: Invalid digest algorithm")
                }

                let bytes = try vm.extractBufferSourceBytes(vm.tempRoot(at: dIdx))
                let digestBytes: [UInt8]
                switch algName {
                case "SHA-1":
                    var out = [UInt8](repeating: 0, count: 20)
                    bytes.withUnsafeBufferPointer { src in
                        out.withUnsafeMutableBufferPointer { dst in
                            ch_sha1(src.baseAddress, src.count, dst.baseAddress)
                        }
                    }
                    digestBytes = out
                case "SHA-256":
                    var out = [UInt8](repeating: 0, count: 32)
                    bytes.withUnsafeBufferPointer { src in
                        out.withUnsafeMutableBufferPointer { dst in
                            ch_sha256(src.baseAddress, src.count, dst.baseAddress)
                        }
                    }
                    digestBytes = out
                case "SHA-384":
                    var out = [UInt8](repeating: 0, count: 48)
                    bytes.withUnsafeBufferPointer { src in
                        out.withUnsafeMutableBufferPointer { dst in
                            ch_sha384(src.baseAddress, src.count, dst.baseAddress)
                        }
                    }
                    digestBytes = out
                case "SHA-512":
                    var out = [UInt8](repeating: 0, count: 64)
                    bytes.withUnsafeBufferPointer { src in
                        out.withUnsafeMutableBufferPointer { dst in
                            ch_sha512(src.baseAddress, src.count, dst.baseAddress)
                        }
                    }
                    digestBytes = out
                default:
                    throw VMError.jsException("NotSupportedError: Unsupported digest algorithm '\(algName)'")
                }
                let ab = try digestBytes.withUnsafeBufferPointer { buf in
                    try vm.allocArrayBuffer(copying: buf)
                }
                try cap.resolve(ab, in: vm)
            } catch {
                try cap.reject(error: error, in: vm)
            }
            return vm.tempRoot(at: pMark)
        }, name: "digest", length: 2)
        let digPin = pinRoot(digestFn)
        defer { unpinRoot(digPin) }
        try defineBuiltin(getRoot(subtlePin), name: "digest", value: getRoot(digPin), attrs: .builtinMethod)
        let subtle = try makeOnlyObject(of: "SubtleCrypto", prototype: subtlePin)
        try defineBuiltin(getRoot(cryptoPin), name: "subtle", value: subtle, attrs: .builtinMethod)
        let crypto = try makeOnlyObject(of: "Crypto", prototype: cryptoPin)
        try defineBuiltin(.object(globalObject), name: "crypto", value: crypto, attrs: .builtinMethod)
    }

    /// `performance` of the VM becomes the prototype of the class `Performance`.
    func installPerformanceClass() throws {
        let prototype = pinRoot(getGlobal("performance"))
        defer { unpinRoot(prototype) }
        guard getRoot(prototype).isObject else { return }
        let toJSON = try registerNativeFunction({ vm, _, _ in
            let result = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 1)))
            defer { vm.popTempRoots(to: result) }
            let origin = vm.getProperty(vm.getGlobal("performance"), atomId: vm.internAtom("timeOrigin"))
            try vm.setProperty(vm.tempRoot(at: result), atomId: vm.internAtom("timeOrigin"), value: origin)
            return vm.tempRoot(at: result)
        }, name: "toJSON", length: 0)
        try defineBuiltin(getRoot(prototype), name: "toJSON", value: toJSON, attrs: .builtinMethod)
        let performance = try makeOnlyObject(of: "Performance", prototype: prototype)
        try defineBuiltin(.object(globalObject), name: "performance", value: performance, attrs: .builtinMethod)
    }

    /// The only object of a class that script code cannot make. The object `prototype` has the members already.
    func makeOnlyObject(of className: String, prototype: HostRoot) throws -> JSValue {
        let constructor = try registerNativeFunction({ vm, _, _ in
            throw try vm.webError("TypeError", code: "ERR_ILLEGAL_CONSTRUCTOR", "Illegal constructor")
        }, name: className, length: 0, isConstructor: true, prototype: getRoot(prototype).asPtr!)
        try defineBuiltin(getRoot(prototype), name: "constructor", value: constructor, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: className, value: constructor, attrs: .builtinMethod)
        try defineWebTag(className, on: getRoot(prototype))
        return .object(try allocObjectCell(inlineCap: 1, proto: getRoot(prototype).asPtr!, oldGen: true))
    }
}

// MARK: - 4. URL & URLSearchParams

private extension JSVM {
    func installURLGlobals() throws {
        try defineLazyGlobals(["URL", "URLSearchParams"], key: "chamois.lazy.web.url") { try $0.defineURLClasses() }
    }

    private func defineURLClasses() throws {
        // --- URLSearchParams ---
        let spProtoPtr = try allocObjectCell(inlineCap: 20, proto: objectProto, oldGen: true)
        let spProtoRoot = pinOldIntrinsicRoot(.object(spProtoPtr))
        let spShapeId = makeUniqueWebShape(tag: "URLSearchParams")

        try defineAccessor(on: spProtoPtr, name: "size", getter: { vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSURLSearchParamsBox.self) else {
                throw VMError.jsException("TypeError: URLSearchParams.prototype.size called on incompatible receiver")
            }
            return .number(Double(box.pairs.count))
        }, setter: nil)

        func addSPMethod(_ name: String, length: Int, _ body: @escaping (JSVM, JSURLSearchParamsBox, UnsafeBufferPointer<JSValue>) throws -> JSValue) throws {
            let fn = try registerNativeFunction({ vm, thisVal, args in
                guard let box = vm.unwrapHostObject(thisVal, as: JSURLSearchParamsBox.self) else {
                    throw VMError.jsException("TypeError: URLSearchParams.prototype.\(name) called on incompatible receiver")
                }
                return try body(vm, box, args)
            }, name: name, length: length)
            try defineBuiltin(getOldIntrinsicRoot(spProtoRoot), name: name, value: fn, attrs: .builtinMethod)
        }

        try addSPMethod("append", length: 2) { vm, box, args in
            guard args.count >= 2 else { throw VMError.jsException("TypeError: URLSearchParams.append requires 2 arguments") }
            let mark = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            let k = try vm.toJSString(args[0])
            let v = try vm.toJSString(vm.tempRoot(at: mark))
            box.pairs.append((k, v))
            box.notifyOwner()
            return .undefined
        }
        try addSPMethod("delete", length: 1) { vm, box, args in
            guard let first = args.first else { throw VMError.jsException("TypeError: URLSearchParams.delete requires at least 1 argument") }
            let hasVal = args.count > 1 && !args[1].isUndefined
            let mark = hasVal ? vm.pushTempRoot(args[1]) : vm.tempRootCount
            defer { vm.popTempRoots(to: mark) }
            let k = try vm.toJSString(first)
            if hasVal {
                let v = try vm.toJSString(vm.tempRoot(at: mark))
                box.pairs.removeAll { $0.0 == k && $0.1 == v }
            } else {
                box.pairs.removeAll { $0.0 == k }
            }
            box.notifyOwner()
            return .undefined
        }
        try addSPMethod("get", length: 1) { vm, box, args in
            guard let first = args.first else { throw VMError.jsException("TypeError: URLSearchParams.get requires 1 argument") }
            let k = try vm.toJSString(first)
            guard let found = box.pairs.first(where: { $0.0 == k }) else { return .null }
            return try vm.allocString(found.1)
        }
        try addSPMethod("getAll", length: 1) { vm, box, args in
            guard let first = args.first else { throw VMError.jsException("TypeError: URLSearchParams.getAll requires 1 argument") }
            let k = try vm.toJSString(first)
            let matches = box.pairs.filter { $0.0 == k }.map { $0.1 }
            let arr = try vm.allocSVArray(capacity: matches.count)
            let mark = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            for m in matches {
                let s = try vm.allocString(m)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: s)
            }
            return vm.tempRoot(at: mark)
        }
        try addSPMethod("has", length: 1) { vm, box, args in
            guard let first = args.first else { throw VMError.jsException("TypeError: URLSearchParams.has requires at least 1 argument") }
            let hasVal = args.count > 1 && !args[1].isUndefined
            let mark = hasVal ? vm.pushTempRoot(args[1]) : vm.tempRootCount
            defer { vm.popTempRoots(to: mark) }
            let k = try vm.toJSString(first)
            if hasVal {
                let v = try vm.toJSString(vm.tempRoot(at: mark))
                return .bool(box.pairs.contains { $0.0 == k && $0.1 == v })
            }
            return .bool(box.pairs.contains { $0.0 == k })
        }
        try addSPMethod("set", length: 2) { vm, box, args in
            guard args.count >= 2 else { throw VMError.jsException("TypeError: URLSearchParams.set requires 2 arguments") }
            let mark = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            let k = try vm.toJSString(args[0])
            let v = try vm.toJSString(vm.tempRoot(at: mark))
            var replaced = false
            var next: [(String, String)] = []
            next.reserveCapacity(box.pairs.count + 1)
            for pair in box.pairs {
                if pair.0 == k {
                    if !replaced {
                        next.append((k, v))
                        replaced = true
                    }
                } else {
                    next.append(pair)
                }
            }
            if !replaced { next.append((k, v)) }
            box.pairs = next
            box.notifyOwner()
            return .undefined
        }
        try addSPMethod("sort", length: 0) { _, box, _ in
            box.pairs.sort { $0.0.utf16.lexicographicallyPrecedes($1.0.utf16) }
            box.notifyOwner()
            return .undefined
        }
        try addSPMethod("toString", length: 0) { vm, box, _ in
            try vm.allocString(box.serialized())
        }
        try definePairIteration(on: getOldIntrinsicRoot(spProtoRoot).asPtr!, name: "URLSearchParams") { vm, source, index, key, value in
            guard let box = vm.unwrapHostObject(vm.tempRoot(at: source), as: JSURLSearchParamsBox.self) else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_THIS", "Value of \"this\" must be of type URLSearchParams")
            }
            guard index < box.pairs.count else { return false }
            let pair = box.pairs[index]
            vm.setTempRoot(at: key, to: try vm.allocString(pair.0))
            vm.setTempRoot(at: value, to: try vm.allocString(pair.1))
            return true
        }

        let spCtor = try registerNativeFunction({ vm, _, args in
            let source = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: source) }
            let value = vm.tempRoot(at: source)
            let pairs: [(String, String)] = if value.isUndefined {
                []
            } else if let other = vm.unwrapHostObject(value, as: JSURLSearchParamsBox.self) {
                other.pairs
            } else if value.isObject || value.isClosure {
                try vm.webPairs(at: source, "URLSearchParams constructor")
            } else {
                JSURLSearchParamsBox.parseQuery(try vm.toJSString(value))
            }
            let box = JSURLSearchParamsBox(pairs: pairs)
            let proto = vm.getOldIntrinsicRoot(spProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: spShapeId, proto: proto)
        }, name: "URLSearchParams", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(spProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(spProtoRoot), name: "constructor", value: spCtor, attrs: .builtinMethod)
        try defineWebTag("URLSearchParams", on: getOldIntrinsicRoot(spProtoRoot))
        try defineBuiltin(.object(globalObject), name: "URLSearchParams", value: spCtor, attrs: .builtinMethod)

        // --- URL ---
        let urlProtoPtr = try allocObjectCell(inlineCap: 20, proto: objectProto, oldGen: true)
        let urlProtoRoot = pinOldIntrinsicRoot(.object(urlProtoPtr))
        let urlShapeId = makeUniqueWebShape(tag: "URL")

        func addURLProp(
            _ name: String,
            get: @escaping (JSVM, JSURLBox) throws -> JSValue,
            set: ((JSVM, JSURLBox, String) throws -> Void)? = nil
        ) throws {
            let setterFn: NativeFunction? = set.map { setter in
                { vm, thisVal, args in
                    guard let box = vm.unwrapHostObject(thisVal, as: JSURLBox.self) else {
                        throw VMError.jsException("TypeError: URL.prototype.\(name) setter called on incompatible receiver")
                    }
                    let s = try vm.toJSString(args.first ?? .undefined)
                    try setter(vm, box, s)
                    return .undefined
                }
            }
            try defineAccessor(on: getOldIntrinsicRoot(urlProtoRoot).asPtr!, name: name, getter: { vm, thisVal, _ in
                guard let box = vm.unwrapHostObject(thisVal, as: JSURLBox.self) else {
                    throw VMError.jsException("TypeError: URL.prototype.\(name) getter called on incompatible receiver")
                }
                return try get(vm, box)
            }, setter: setterFn)
        }

        try addURLProp("href", get: { vm, box in try vm.allocString(box.href) }, set: { _, box, s in
            guard let updated = JSURLBox(input: s, base: nil) else {
                throw VMError.jsException("TypeError: Invalid URL: \(s)")
            }
            box.components = updated.components
            if let sp = box.searchParamsBox {
                sp.pairs = JSURLSearchParamsBox.parseQuery(box.search)
            }
        })
        try addURLProp("origin", get: { vm, box in try vm.allocString(box.origin) })
        try addURLProp("protocol", get: { vm, box in try vm.allocString(box.protocolString) }, set: { _, box, s in
            let cleaned = s.hasSuffix(":") ? String(s.dropLast()) : s
            if !cleaned.isEmpty { box.components.scheme = cleaned.lowercased() }
        })
        try addURLProp("username", get: { vm, box in try vm.allocString(box.components.user ?? "") }, set: { _, box, s in
            box.components.user = s.isEmpty ? nil : s
        })
        try addURLProp("password", get: { vm, box in try vm.allocString(box.components.password ?? "") }, set: { _, box, s in
            box.components.password = s.isEmpty ? nil : s
        })
        try addURLProp("host", get: { vm, box in try vm.allocString(box.host) }, set: { _, box, s in
            if let colon = s.lastIndex(of: ":"), let portNum = Int(s[s.index(after: colon)...]) {
                box.components.host = String(s[..<colon]).lowercased()
                box.components.port = portNum
            } else {
                box.components.host = s.lowercased()
                box.components.port = nil
            }
        })
        try addURLProp("hostname", get: { vm, box in try vm.allocString(box.hostname) }, set: { _, box, s in
            box.components.host = s.lowercased()
        })
        try addURLProp("port", get: { vm, box in try vm.allocString(box.portString) }, set: { _, box, s in
            if s.isEmpty {
                box.components.port = nil
            } else if let p = Int(s), p >= 0 && p <= 65535 {
                let dp = JSURLBox.defaultPort(for: box.components.scheme ?? "")
                box.components.port = (p == dp) ? nil : p
            }
        })
        try addURLProp("pathname", get: { vm, box in try vm.allocString(box.pathname) }, set: { _, box, s in
            let normalized = s.hasPrefix("/") ? s : "/\(s)"
            box.components.percentEncodedPath = normalized
        })
        try addURLProp("search", get: { vm, box in try vm.allocString(box.search) }, set: { _, box, s in
            box.setSearch(s)
        })
        try addURLProp("hash", get: { vm, box in try vm.allocString(box.hash) }, set: { _, box, s in
            var f = s
            if f.hasPrefix("#") { f.removeFirst() }
            box.components.percentEncodedFragment = f.isEmpty ? nil : f
        })
        try addURLProp("searchParams", get: { vm, box in
            let spBox: JSURLSearchParamsBox
            if let existing = box.searchParamsBox {
                spBox = existing
            } else {
                spBox = JSURLSearchParamsBox(pairs: JSURLSearchParamsBox.parseQuery(box.search), ownerURL: box)
                box.searchParamsBox = spBox
            }
            let proto = vm.getOldIntrinsicRoot(spProtoRoot).asPtr!
            return try vm.allocHostObject(spBox, shapeId: spShapeId, proto: proto)
        })

        let urlToStringFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSURLBox.self) else {
                throw VMError.jsException("TypeError: URL.prototype.toString called on incompatible receiver")
            }
            return try vm.allocString(box.href)
        }, name: "toString", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(urlProtoRoot), name: "toString", value: urlToStringFn, attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(urlProtoRoot), name: "toJSON", value: urlToStringFn, attrs: .builtinMethod)

        let urlCtor = try registerNativeFunction({ vm, _, args in
            guard let first = args.first else {
                throw VMError.jsException("TypeError: URL constructor requires at least 1 argument")
            }
            let hasBase = args.count > 1 && !args[1].isUndefined
            let mark = hasBase ? vm.pushTempRoot(args[1]) : vm.tempRootCount
            defer { vm.popTempRoots(to: mark) }
            let inputStr = try vm.toJSString(first)
            let baseStr: String? = hasBase ? try vm.toJSString(vm.tempRoot(at: mark)) : nil
            guard let box = JSURLBox(input: inputStr, base: baseStr) else {
                throw VMError.jsException("TypeError: Invalid URL: \(inputStr)")
            }
            let proto = vm.getOldIntrinsicRoot(urlProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: urlShapeId, proto: proto)
        }, name: "URL", length: 1, isConstructor: true, prototype: getOldIntrinsicRoot(urlProtoRoot).asPtr!)
        let urlCtorPin = pinRoot(urlCtor)
        defer { unpinRoot(urlCtorPin) }

        let canParseFn = try registerNativeFunction({ vm, _, args in
            guard let first = args.first else { return .bool(false) }
            let hasBase = args.count > 1 && !args[1].isUndefined
            let mark = hasBase ? vm.pushTempRoot(args[1]) : vm.tempRootCount
            defer { vm.popTempRoots(to: mark) }
            let inputStr = try vm.toJSString(first)
            let baseStr: String? = hasBase ? try vm.toJSString(vm.tempRoot(at: mark)) : nil
            return .bool(JSURLBox(input: inputStr, base: baseStr) != nil)
        }, name: "canParse", length: 1)
        try defineBuiltin(getRoot(urlCtorPin), name: "canParse", value: canParseFn, attrs: .builtinMethod)

        let parseFn = try registerNativeFunction({ vm, _, args in
            guard let first = args.first else { return .null }
            let hasBase = args.count > 1 && !args[1].isUndefined
            let mark = hasBase ? vm.pushTempRoot(args[1]) : vm.tempRootCount
            defer { vm.popTempRoots(to: mark) }
            let inputStr = try vm.toJSString(first)
            let baseStr: String? = hasBase ? try vm.toJSString(vm.tempRoot(at: mark)) : nil
            guard let box = JSURLBox(input: inputStr, base: baseStr) else { return .null }
            let proto = vm.getOldIntrinsicRoot(urlProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: urlShapeId, proto: proto)
        }, name: "parse", length: 1)
        try defineBuiltin(getRoot(urlCtorPin), name: "parse", value: parseFn, attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(urlProtoRoot), name: "constructor", value: getRoot(urlCtorPin), attrs: .builtinMethod)
        try defineWebTag("URL", on: getOldIntrinsicRoot(urlProtoRoot))
        try defineBuiltin(.object(globalObject), name: "URL", value: getRoot(urlCtorPin), attrs: .builtinMethod)
    }
}

// MARK: - Text of the objects

// @ref LLP 0007#text-of-values -- the VM does not know these classes
extension JSURLBox: InspectableHostObject {
    var inspectedHostObject: InspectedHostObject { .url }
}

extension JSURLSearchParamsBox: InspectableHostObject {
    var inspectedHostObject: InspectedHostObject { .searchParams(pairs.map { (name: $0.0, value: $0.1) }) }
}
