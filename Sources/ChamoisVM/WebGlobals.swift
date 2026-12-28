import CChamoisABI
import ChamoisCore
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

final class JSTextEncoderBox {}

final class JSTextDecoderBox {
    enum EncodingKind {
        case utf8
        case latin1
        case utf16le
        case utf16be
    }
    let encodingName: String
    let kind: EncodingKind
    let fatal: Bool
    let ignoreBOM: Bool

    init(encodingName: String, kind: EncodingKind, fatal: Bool, ignoreBOM: Bool) {
        self.encodingName = encodingName
        self.kind = kind
        self.fatal = fatal
        self.ignoreBOM = ignoreBOM
    }
}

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

final class JSHeadersBox {
    // Preserve lowercase normalized key and comma-combined order
    var entries: [(name: String, value: String)] = []

    init(entries: [(String, String)] = []) {
        for (k, v) in entries {
            append(k, v)
        }
    }

    func append(_ name: String, _ value: String) {
        let lower = name.lowercased()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = entries.firstIndex(where: { $0.name == lower }) {
            entries[idx].value = "\(entries[idx].value), \(trimmed)"
        } else {
            entries.append((lower, trimmed))
        }
    }

    func set(_ name: String, _ value: String) {
        let lower = name.lowercased()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = entries.firstIndex(where: { $0.name == lower }) {
            entries[idx].value = trimmed
        } else {
            entries.append((lower, trimmed))
        }
    }

    func get(_ name: String) -> String? {
        let lower = name.lowercased()
        return entries.first(where: { $0.name == lower })?.value
    }

    func has(_ name: String) -> Bool {
        let lower = name.lowercased()
        return entries.contains(where: { $0.name == lower })
    }

    func delete(_ name: String) {
        let lower = name.lowercased()
        entries.removeAll(where: { $0.name == lower })
    }

    func sortedEntries() -> [(String, String)] {
        entries.sorted { $0.name < $1.name }.map { ($0.name, $0.value) }
    }

    func clone() -> JSHeadersBox {
        let copy = JSHeadersBox()
        copy.entries = entries
        return copy
    }
}

private final class JSResponseBox {
    let status: Int
    let statusText: String
    let url: String
    let redirected: Bool
    let type: String
    let headers: JSHeadersBox
    var body: Data
    var hasBody: Bool
    var bodyUsed: Bool = false

    init(
        body: Data = Data(),
        hasBody: Bool = true,
        status: Int = 200,
        statusText: String = "",
        url: String = "",
        redirected: Bool = false,
        type: String = "default",
        headers: JSHeadersBox = JSHeadersBox()
    ) {
        self.body = body
        self.hasBody = hasBody
        self.status = status
        self.statusText = statusText
        self.url = url
        self.redirected = redirected
        self.type = type
        self.headers = headers
    }

    var ok: Bool { status >= 200 && status <= 299 }
}

private final class JSRequestBox {
    let url: String
    let method: String
    let headers: JSHeadersBox
    var body: Data?
    var hasBody: Bool
    var bodyUsed: Bool = false

    init(url: String, method: String, headers: JSHeadersBox, body: Data?, hasBody: Bool? = nil) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.hasBody = hasBody ?? (body != nil)
    }
}

private final class PendingFetchUploadBox {
    let reqBox: JSRequestBox
    let handle: JSAsyncPromiseHandle
    let startNetwork: (JSVM, JSRequestBox, Data?, JSAsyncPromiseHandle) throws -> Void

    init(
        reqBox: JSRequestBox,
        handle: JSAsyncPromiseHandle,
        startNetwork: @escaping (JSVM, JSRequestBox, Data?, JSAsyncPromiseHandle) throws -> Void
    ) {
        self.reqBox = reqBox
        self.handle = handle
        self.startNetwork = startNetwork
    }
}

private enum PendingFetchUploads {
    struct State {
        var nextId: Int = 1
        var map: [Int: PendingFetchUploadBox] = [:]
    }
    static let lock = ChamoisLock<State>(initialState: State())

    static func insert(_ box: PendingFetchUploadBox) -> Int {
        lock.withLock { s in
            let id = s.nextId
            s.nextId += 1
            s.map[id] = box
            return id
        }
    }

    static func take(_ id: Int) -> PendingFetchUploadBox? {
        lock.withLock { $0.map.removeValue(forKey: id) }
    }
}

private final class StreamingFetchEntry: @unchecked Sendable {
    let lock = ChamoisLock<State>(initialState: State())
    let eventLoop: JSEventLoop
    let origURLStr: String
    let headersHandle: JSAsyncPromiseHandle
    let respProtoRoot: Int
    let respShapeId: UInt32
    let hdrProtoRoot: Int
    let hdrShapeId: UInt32
    var task: URLSessionDataTask?

    struct State {
        var headersReceived: Bool = false
        var rootsReady: Bool = false
        var rootsUnpinned: Bool = false
        var completed: Bool = false
        var completionErrorMessage: String? = nil
        var cancelledByJS: Bool = false
        var pendingChunks: [Data] = []
        var enqueueRoot: HostRoot? = nil
        var closeRoot: HostRoot? = nil
        var errorRoot: HostRoot? = nil
    }

    init(
        eventLoop: JSEventLoop,
        origURLStr: String,
        headersHandle: JSAsyncPromiseHandle,
        respProtoRoot: Int,
        respShapeId: UInt32,
        hdrProtoRoot: Int,
        hdrShapeId: UInt32
    ) {
        self.eventLoop = eventLoop
        self.origURLStr = origURLStr
        self.headersHandle = headersHandle
        self.respProtoRoot = respProtoRoot
        self.respShapeId = respShapeId
        self.hdrProtoRoot = hdrProtoRoot
        self.hdrShapeId = hdrShapeId
    }

    func unpinRootsOnVMThread(_ vm: JSVM) {
        let roots: (HostRoot?, HostRoot?, HostRoot?) = lock.withLock { s in
            guard s.rootsReady && !s.rootsUnpinned else { return (nil, nil, nil) }
            s.rootsUnpinned = true
            let r = (s.enqueueRoot, s.closeRoot, s.errorRoot)
            s.enqueueRoot = nil
            s.closeRoot = nil
            s.errorRoot = nil
            return r
        }
        if let r = roots.0 { vm.unpinRoot(r) }
        if let r = roots.1 { vm.unpinRoot(r) }
        if let r = roots.2 { vm.unpinRoot(r) }
    }
}

private final class StreamingFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let sharedDelegate = StreamingFetchDelegate()
    static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        return URLSession(configuration: cfg, delegate: sharedDelegate, delegateQueue: nil)
    }()

    private let entries = ChamoisLock<[Int: StreamingFetchEntry]>(initialState: [:])

    func register(task: URLSessionDataTask, entry: StreamingFetchEntry) {
        entry.task = task
        entries.withLock { $0[task.taskIdentifier] = entry }
    }

    func cancel(taskId: Int) {
        if let entry = entries.withLock({ $0[taskId] }) {
            entry.lock.withLock { $0.cancelledByJS = true }
            entry.task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let entry = entries.withLock({ $0[dataTask.taskIdentifier] }) else {
            completionHandler(.cancel)
            return
        }
        entry.lock.withLock { $0.headersReceived = true }

        let status: Int
        let statusText: String
        let finalURL: String
        var hdrPairs: [(String, String)] = []
        if let http = response as? HTTPURLResponse {
            status = http.statusCode
            statusText = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            finalURL = http.url?.absoluteString ?? entry.origURLStr
            for (k, v) in http.allHeaderFields {
                hdrPairs.append(("\(k)", "\(v)"))
            }
        } else {
            status = 200
            statusText = "OK"
            finalURL = response.url?.absoluteString ?? entry.origURLStr
        }
        let redirected = finalURL != entry.origURLStr
        let finalPairs = hdrPairs
        let isNullBodyStatus = (status == 204 || status == 205 || status == 304)

        entry.headersHandle.resolve { vm in
            let respHeaders = JSHeadersBox(entries: finalPairs)
            let box = JSResponseBox(
                body: Data(),
                hasBody: !isNullBodyStatus,
                status: status,
                statusText: statusText,
                url: finalURL,
                redirected: redirected,
                type: "basic",
                headers: respHeaders
            )
            let proto = vm.getOldIntrinsicRoot(entry.respProtoRoot).asPtr!
            let respVal = try vm.allocHostObject(box, shapeId: entry.respShapeId, proto: proto)
            let respIdx = vm.pushTempRoot(respVal)
            defer { vm.popTempRoots(to: respIdx) }

            if !isNullBodyStatus {
                let taskId = dataTask.taskIdentifier
                let cancelFn = vm.getGlobal("__ch_fetch_cancel_task")
                let createPush = vm.getGlobal("__ch_stream_create_push_task")
                let pushObj = try vm.call(createPush, thisVal: .undefined, args: [cancelFn, .number(Double(taskId))])
                let pushIdx = vm.pushTempRoot(pushObj)
                let streamVal = try vm.getPropertyThrowing(vm.tempRoot(at: pushIdx), atomId: vm.internAtom("stream"))
                let streamIdx = vm.pushTempRoot(streamVal)
                let enqVal = try vm.getPropertyThrowing(vm.tempRoot(at: pushIdx), atomId: vm.internAtom("enqueue"))
                let enqRoot = vm.pinRoot(enqVal)
                let clsVal = try vm.getPropertyThrowing(vm.tempRoot(at: pushIdx), atomId: vm.internAtom("close"))
                let clsRoot = vm.pinRoot(clsVal)
                let errVal = try vm.getPropertyThrowing(vm.tempRoot(at: pushIdx), atomId: vm.internAtom("error"))
                let errRoot = vm.pinRoot(errVal)

                try vm.attachBodyStream(for: vm.tempRoot(at: respIdx), stream: vm.tempRoot(at: streamIdx))

                let (buffered, alreadyDone, errMsg): ([Data], Bool, String?) = entry.lock.withLock { s in
                    s.enqueueRoot = enqRoot
                    s.closeRoot = clsRoot
                    s.errorRoot = errRoot
                    s.rootsReady = true
                    let chunks = s.pendingChunks
                    s.pendingChunks.removeAll(keepingCapacity: false)
                    return (chunks, s.completed, s.completionErrorMessage)
                }

                for chunk in buffered {
                    if !chunk.isEmpty {
                        let u8 = try chunk.withUnsafeBytes { rawBuf in
                            try vm.allocTypedArray(copying: rawBuf.bindMemory(to: UInt8.self)).typedArray
                        }
                        let u8Idx = vm.pushTempRoot(u8)
                        _ = try vm.call(vm.getRoot(enqRoot), thisVal: .undefined, args: [vm.tempRoot(at: u8Idx)])
                        vm.popTempRoots(to: u8Idx)
                    }
                }
                if alreadyDone {
                    if let msg = errMsg {
                        let jsErr = try vm.makeError(name: "TypeError", message: msg)
                        let eIdx = vm.pushTempRoot(jsErr)
                        _ = try vm.call(vm.getRoot(errRoot), thisVal: .undefined, args: [vm.tempRoot(at: eIdx)])
                        vm.popTempRoots(to: eIdx)
                    } else {
                        _ = try vm.call(vm.getRoot(clsRoot), thisVal: .undefined, args: [])
                    }
                    entry.unpinRootsOnVMThread(vm)
                }
            }
            return vm.tempRoot(at: respIdx)
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty, let entry = entries.withLock({ $0[dataTask.taskIdentifier] }) else { return }
        let shouldPost: Bool = entry.lock.withLock { s in
            if s.cancelledByJS || s.rootsUnpinned { return false }
            if s.rootsReady {
                return true
            }
            s.pendingChunks.append(data)
            return false
        }
        guard shouldPost else { return }
        entry.eventLoop.post { vm in
            let enqRoot: HostRoot? = entry.lock.withLock { s in
                (s.rootsReady && !s.rootsUnpinned && !s.cancelledByJS) ? s.enqueueRoot : nil
            }
            guard let enqRoot else { return }
            let u8 = try data.withUnsafeBytes { rawBuf in
                try vm.allocTypedArray(copying: rawBuf.bindMemory(to: UInt8.self)).typedArray
            }
            let u8Idx = vm.pushTempRoot(u8)
            defer { vm.popTempRoots(to: u8Idx) }
            _ = try vm.call(vm.getRoot(enqRoot), thisVal: .undefined, args: [vm.tempRoot(at: u8Idx)])
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = entries.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
        let headersReceived: Bool = entry.lock.withLock { s in
            s.completed = true
            if let error, !s.cancelledByJS {
                s.completionErrorMessage = "fetch failed: \(error.localizedDescription)"
            }
            return s.headersReceived
        }
        if !headersReceived {
            let msg = error.map { "fetch failed: \($0.localizedDescription)" } ?? "fetch failed"
            entry.headersHandle.reject { vm in
                try vm.makeError(name: "TypeError", message: msg)
            }
            entry.eventLoop.postCompletion(work: { _ in }, cleanup: nil)
            return
        }
        entry.eventLoop.postCompletion(
            work: { vm in
                let (clsRoot, errRoot, errMsg, cancelled): (HostRoot?, HostRoot?, String?, Bool) = entry.lock.withLock { s in
                    guard s.rootsReady && !s.rootsUnpinned else { return (nil, nil, nil, s.cancelledByJS) }
                    return (s.closeRoot, s.errorRoot, s.completionErrorMessage, s.cancelledByJS)
                }
                if !cancelled {
                    if let msg = errMsg, let errRoot {
                        let jsErr = try vm.makeError(name: "TypeError", message: msg)
                        let eIdx = vm.pushTempRoot(jsErr)
                        _ = try vm.call(vm.getRoot(errRoot), thisVal: .undefined, args: [vm.tempRoot(at: eIdx)])
                        vm.popTempRoots(to: eIdx)
                    } else if let clsRoot {
                        _ = try vm.call(vm.getRoot(clsRoot), thisVal: .undefined, args: [])
                    }
                }
                entry.unpinRootsOnVMThread(vm)
            },
            cleanup: { vm in
                entry.unpinRootsOnVMThread(vm)
            }
        )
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
    @discardableResult
    func installWebGlobals(options: WebGlobalsOptions = .default) throws -> JSEventLoop {
        try withBoundary {
            let loop = ensureEventLoop()
            recordBuiltinInstall(options.enableFetch ? BuiltinInstallRun.web : BuiltinInstallRun.webWithoutFetch)
            if options.installTimers {
                try loop.timers.install(on: self)
            }
            let webStartId = nativeFunctions.count
            try installBase64Globals()
            try installTextEncoderDecoderGlobals()
            try installWebStreamsGlobals()
            try installStructuredCloneGlobal()
            try installCryptoGlobal()
            let (urlParamsProtoRoot, urlParamsShapeId) = try installURLGlobals()
            if options.enableFetch {
                try installFetchGlobals(
                    session: options.urlSession,
                    urlParamsProtoRoot: urlParamsProtoRoot,
                    urlParamsShapeId: urlParamsShapeId
                )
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
    /// Extracts raw bytes from an `ArrayBuffer`, `SharedArrayBuffer`, `TypedArray`, or `DataView`.
    func extractBufferSourceBytes(_ val: JSValue) throws -> [UInt8] {
        syncFromC()
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else {
            throw VMError.jsException("TypeError: Argument must be an ArrayBuffer or ArrayBufferView")
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_ARRAY_BUFFER:
            let ab = raw.load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: ArrayBuffer is detached")
            }
            let len = Int(ab.header.extra)
            guard len > 0, let data = ab.data else { return [] }
            let buf = UnsafeBufferPointer<UInt8>(start: data, count: len)
            return Array(buf)

        case CH_CELL_TYPED_ARRAY:
            let ta = raw.load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else {
                throw VMError.jsException("TypeError: TypedArray has a detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: ta.buffer)
            let ab = heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: TypedArray has a detached ArrayBuffer")
            }
            let elemSize = Int(ch_typed_array_elem_size(ta.header.aux))
            let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
            let byteLen = liveLen * elemSize
            let byteOff = Int(ta.byteOffset)
            guard byteLen > 0, let data = ab.data, byteOff + byteLen <= Int(ab.header.extra) else {
                return []
            }
            let buf = UnsafeBufferPointer<UInt8>(start: data.advanced(by: byteOff), count: byteLen)
            return Array(buf)

        case CH_CELL_DATA_VIEW:
            let dv = raw.load(as: ChDataViewCell.self)
            guard dv.buffer != 0 else {
                throw VMError.jsException("TypeError: DataView has a detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: dv.buffer)
            let ab = heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: DataView has a detached ArrayBuffer")
            }
            let byteOff = Int(dv.byteOffset)
            let abLen = Int(ab.header.extra)
            let byteLen: Int
            if (dv.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) != 0 {
                guard byteOff <= abLen else {
                    throw VMError.jsException("TypeError: DataView is out of bounds")
                }
                byteLen = abLen - byteOff
            } else {
                byteLen = Int(dv.header.extra)
                guard byteOff + byteLen <= abLen else {
                    throw VMError.jsException("TypeError: DataView is out of bounds")
                }
            }
            guard byteLen > 0, let data = ab.data else { return [] }
            let buf = UnsafeBufferPointer<UInt8>(start: data.advanced(by: byteOff), count: byteLen)
            return Array(buf)

        default:
            throw VMError.jsException("TypeError: Argument must be an ArrayBuffer or ArrayBufferView")
        }
    }

    func makePairIterator(items: [(String, String)], mode: Int) throws -> JSValue {
        // mode: 0 = entries [k, v], 1 = keys k, 2 = values v
        final class PairIterState {
            let items: [(String, String)]
            var index: Int = 0
            let mode: Int
            init(items: [(String, String)], mode: Int) {
                self.items = items
                self.mode = mode
            }
        }
        let stateBox = PairIterState(items: items, mode: mode)
        let iterObj = JSValue.object(try allocObjectCell(inlineCap: 4))
        let mark = pushTempRoot(iterObj)
        defer { popTempRoots(to: mark) }

        let nextFn = try registerNativeFunction({ vm, _, _ in
            let resObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let rMark = vm.pushTempRoot(resObj)
            defer { vm.popTempRoots(to: rMark) }
            if stateBox.index >= stateBox.items.count {
                try vm.setProperty(vm.tempRoot(at: rMark), atomId: vm.internAtom("value"), value: .undefined)
                try vm.setProperty(vm.tempRoot(at: rMark), atomId: vm.internAtom("done"), value: .bool(true))
                return vm.tempRoot(at: rMark)
            }
            let (k, v) = stateBox.items[stateBox.index]
            stateBox.index += 1
            let elemVal: JSValue
            switch stateBox.mode {
            case 1:
                elemVal = try vm.allocString(k)
            case 2:
                elemVal = try vm.allocString(v)
            default:
                let arr = try vm.allocSVArray(capacity: 2)
                let aMark = vm.pushTempRoot(arr)
                defer { vm.popTempRoots(to: aMark) }
                let ks = try vm.allocString(k)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: aMark), element: ks)
                let vs = try vm.allocString(v)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: aMark), element: vs)
                elemVal = vm.tempRoot(at: aMark)
            }
            let vIdx = vm.pushTempRoot(elemVal)
            try vm.setProperty(vm.tempRoot(at: rMark), atomId: vm.internAtom("value"), value: vm.tempRoot(at: vIdx))
            try vm.setProperty(vm.tempRoot(at: rMark), atomId: vm.internAtom("done"), value: .bool(false))
            return vm.tempRoot(at: rMark)
        }, name: "next", length: 0)
        let nextIdx = pushTempRoot(nextFn)
        try defineBuiltin(tempRoot(at: mark), name: "next", value: tempRoot(at: nextIdx), attrs: .builtinMethod)

        let selfIterFn = try registerNativeFunction({ _, thisVal, _ in thisVal }, name: "[Symbol.iterator]", length: 0)
        let siIdx = pushTempRoot(selfIterFn)
        try defineBuiltin(tempRoot(at: mark), name: JSVM.symIterator, value: tempRoot(at: siIdx), attrs: .builtinMethod)
        return tempRoot(at: mark)
    }

    func makeUniqueWebShape(tag: String) -> UInt32 {
        if let known = webShapeIds[tag] { return known }
        let markerAtom = internAtom("\(JSVM.internalPrefix)web_\(tag)")
        let shape = shapes.transitionAdd(
            from: shapes.rootShapeId,
            atomId: markerAtom,
            inlineCap: ShapeTable.allInline,
            unique: true
        ).nextShape
        webShapeIds[tag] = shape
        return shape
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

// MARK: - 2. TextEncoder & TextDecoder

private extension JSVM {
    func installTextEncoderDecoderGlobals() throws {
        // --- TextEncoder ---
        let teProtoPtr = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        let teProtoRoot = pinOldIntrinsicRoot(.object(teProtoPtr))
        let teShapeId = makeUniqueWebShape(tag: "TextEncoder")

        try defineAccessor(
            on: teProtoPtr,
            name: "encoding",
            getter: { vm, thisVal, _ in
                guard vm.unwrapHostObject(thisVal, as: JSTextEncoderBox.self) != nil else {
                    throw VMError.jsException("TypeError: TextEncoder.prototype.encoding called on incompatible receiver")
                }
                return try vm.allocString("utf-8")
            },
            setter: nil
        )

        func encodeUTF16ToUTF8(_ units: [UInt16]) -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(units.count)
            var i = 0
            while i < units.count {
                let u = units[i]
                let scalar: UInt32
                if u >= 0xD800 && u <= 0xDBFF {
                    if i + 1 < units.count {
                        let lo = units[i + 1]
                        if lo >= 0xDC00 && lo <= 0xDFFF {
                            scalar = 0x10000 + ((UInt32(u - 0xD800) << 10) | UInt32(lo - 0xDC00))
                            i += 2
                        } else {
                            scalar = 0xFFFD
                            i += 1
                        }
                    } else {
                        scalar = 0xFFFD
                        i += 1
                    }
                } else if u >= 0xDC00 && u <= 0xDFFF {
                    scalar = 0xFFFD
                    i += 1
                } else {
                    scalar = UInt32(u)
                    i += 1
                }
                if scalar < 0x80 {
                    out.append(UInt8(scalar))
                } else if scalar < 0x800 {
                    out.append(UInt8(0xC0 | (scalar >> 6)))
                    out.append(UInt8(0x80 | (scalar & 0x3F)))
                } else if scalar < 0x10000 {
                    out.append(UInt8(0xE0 | (scalar >> 12)))
                    out.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
                    out.append(UInt8(0x80 | (scalar & 0x3F)))
                } else {
                    out.append(UInt8(0xF0 | (scalar >> 18)))
                    out.append(UInt8(0x80 | ((scalar >> 12) & 0x3F)))
                    out.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
                    out.append(UInt8(0x80 | (scalar & 0x3F)))
                }
            }
            return out
        }

        let teEncodeFn = try registerNativeFunction({ vm, thisVal, args in
            guard vm.unwrapHostObject(thisVal, as: JSTextEncoderBox.self) != nil else {
                throw VMError.jsException("TypeError: TextEncoder.prototype.encode called on incompatible receiver")
            }
            let inputArg = args.first ?? .undefined
            let bytes: [UInt8]
            if inputArg.isUndefined {
                bytes = []
            } else if vm.isAsciiString(inputArg), let rawBytes = vm.readStringBytes(inputArg) {
                bytes = Array(rawBytes)
            } else {
                let units = try vm.toJSStringUTF16(inputArg)
                bytes = encodeUTF16ToUTF8(units)
            }
            return try bytes.withUnsafeBufferPointer { buf in
                try vm.allocTypedArray(copying: buf).typedArray
            }
        }, name: "encode", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(teProtoRoot), name: "encode", value: teEncodeFn, attrs: .builtinMethod)

        let teEncodeIntoFn = try registerNativeFunction({ vm, thisVal, args in
            guard vm.unwrapHostObject(thisVal, as: JSTextEncoderBox.self) != nil else {
                throw VMError.jsException("TypeError: TextEncoder.prototype.encodeInto called on incompatible receiver")
            }
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: TextEncoder.prototype.encodeInto requires 2 arguments")
            }
            let mark = vm.pushTempRoot(args[0])
            let dstIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }

            let units = try vm.toJSStringUTF16(vm.tempRoot(at: mark))
            let dstVal = vm.tempRoot(at: dstIdx)
            vm.syncFromC()
            guard dstVal.isObject, let ptr = dstVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: destination must be a Uint8Array")
            }
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard UInt32(ta.header.kind) == CH_CELL_TYPED_ARRAY && UInt32(ta.header.aux) == CH_TA_UINT8 else {
                throw VMError.jsException("TypeError: destination must be a Uint8Array")
            }
            guard ta.buffer != 0 else {
                throw VMError.jsException("TypeError: destination Uint8Array is detached")
            }
            let abPtr = HeapPtr32(unchecked: ta.buffer)
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.jsException("TypeError: destination Uint8Array is detached")
            }
            let cap = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            let dstBase = ab.data?.advanced(by: Int(ta.byteOffset))

            var read = 0
            var written = 0
            var i = 0
            while i < units.count {
                let u = units[i]
                let scalar: UInt32
                let step: Int
                if u >= 0xD800 && u <= 0xDBFF, i + 1 < units.count, units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF {
                    scalar = 0x10000 + ((UInt32(u - 0xD800) << 10) | UInt32(units[i + 1] - 0xDC00))
                    step = 2
                } else if u >= 0xD800 && u <= 0xDFFF {
                    scalar = 0xFFFD
                    step = 1
                } else {
                    scalar = UInt32(u)
                    step = 1
                }
                let needed = scalar < 0x80 ? 1 : (scalar < 0x800 ? 2 : (scalar < 0x10000 ? 3 : 4))
                if written + needed > cap { break }
                if let out = dstBase {
                    switch needed {
                    case 1:
                        out[written] = UInt8(scalar)
                    case 2:
                        out[written] = UInt8(0xC0 | (scalar >> 6))
                        out[written + 1] = UInt8(0x80 | (scalar & 0x3F))
                    case 3:
                        out[written] = UInt8(0xE0 | (scalar >> 12))
                        out[written + 1] = UInt8(0x80 | ((scalar >> 6) & 0x3F))
                        out[written + 2] = UInt8(0x80 | (scalar & 0x3F))
                    default:
                        out[written] = UInt8(0xF0 | (scalar >> 18))
                        out[written + 1] = UInt8(0x80 | ((scalar >> 12) & 0x3F))
                        out[written + 2] = UInt8(0x80 | ((scalar >> 6) & 0x3F))
                        out[written + 3] = UInt8(0x80 | (scalar & 0x3F))
                    }
                }
                written += needed
                read += step
                i += step
            }

            let resObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let rIdx = vm.pushTempRoot(resObj)
            try vm.setProperty(vm.tempRoot(at: rIdx), atomId: vm.internAtom("read"), value: .number(Double(read)))
            try vm.setProperty(vm.tempRoot(at: rIdx), atomId: vm.internAtom("written"), value: .number(Double(written)))
            return vm.tempRoot(at: rIdx)
        }, name: "encodeInto", length: 2)
        try defineBuiltin(getOldIntrinsicRoot(teProtoRoot), name: "encodeInto", value: teEncodeIntoFn, attrs: .builtinMethod)

        let teCtor = try registerNativeFunction({ vm, _, _ in
            let proto = vm.getOldIntrinsicRoot(teProtoRoot).asPtr!
            return try vm.allocHostObject(JSTextEncoderBox(), shapeId: teShapeId, proto: proto)
        }, name: "TextEncoder", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(teProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(teProtoRoot), name: "constructor", value: teCtor, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "TextEncoder", value: teCtor, attrs: .builtinMethod)

        // --- TextDecoder ---
        let tdProtoPtr = try allocObjectCell(inlineCap: 12, proto: objectProto, oldGen: true)
        let tdProtoRoot = pinOldIntrinsicRoot(.object(tdProtoPtr))
        let tdShapeId = makeUniqueWebShape(tag: "TextDecoder")

        try defineAccessor(on: tdProtoPtr, name: "encoding", getter: { vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSTextDecoderBox.self) else {
                throw VMError.jsException("TypeError: TextDecoder.prototype.encoding called on incompatible receiver")
            }
            return try vm.allocString(box.encodingName)
        }, setter: nil)
        try defineAccessor(on: tdProtoPtr, name: "fatal", getter: { vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSTextDecoderBox.self) else {
                throw VMError.jsException("TypeError: TextDecoder.prototype.fatal called on incompatible receiver")
            }
            return .bool(box.fatal)
        }, setter: nil)
        try defineAccessor(on: tdProtoPtr, name: "ignoreBOM", getter: { vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSTextDecoderBox.self) else {
                throw VMError.jsException("TypeError: TextDecoder.prototype.ignoreBOM called on incompatible receiver")
            }
            return .bool(box.ignoreBOM)
        }, setter: nil)

        func decodeUTF8Bytes(_ bytes: ArraySlice<UInt8>, fatal: Bool, ignoreBOM: Bool) throws -> String {
            var slice = bytes
            if !ignoreBOM && slice.count >= 3 {
                let s0 = slice.startIndex
                if slice[s0] == 0xEF && slice[slice.index(after: s0)] == 0xBB && slice[slice.index(s0, offsetBy: 2)] == 0xBF {
                    slice = slice[slice.index(s0, offsetBy: 3)...]
                }
            }
            if fatal {
                // Validate strict UTF-8
                var decoder = UTF8()
                var iter = slice.makeIterator()
                var out = ""
                out.reserveCapacity(slice.count)
                while true {
                    switch decoder.decode(&iter) {
                    case .scalarValue(let scalar):
                        out.unicodeScalars.append(scalar)
                    case .emptyInput:
                        return out
                    case .error:
                        throw VMError.jsException("TypeError: The encoded data was not valid for encoding utf-8")
                    }
                }
            } else {
                return String(decoding: slice, as: UTF8.self)
            }
        }

        let tdDecodeFn = try registerNativeFunction({ vm, thisVal, args in
            guard let box = vm.unwrapHostObject(thisVal, as: JSTextDecoderBox.self) else {
                throw VMError.jsException("TypeError: TextDecoder.prototype.decode called on incompatible receiver")
            }
            guard let first = args.first, !first.isUndefined else {
                return try vm.allocString("")
            }
            let bytes = try vm.extractBufferSourceBytes(first)
            if bytes.isEmpty { return try vm.allocString("") }

            switch box.kind {
            case .utf8:
                let str = try decodeUTF8Bytes(bytes[...], fatal: box.fatal, ignoreBOM: box.ignoreBOM)
                return try vm.allocString(str)

            case .latin1:
                var units = [UInt16]()
                units.reserveCapacity(bytes.count)
                for b in bytes { units.append(UInt16(b)) }
                return try units.withUnsafeBufferPointer { buf in
                    try vm.allocStringFromUTF16(buf.baseAddress, count: buf.count)
                }

            case .utf16le, .utf16be:
                let isLE = box.kind == .utf16le
                var start = 0
                if !box.ignoreBOM && bytes.count >= 2 {
                    if isLE && bytes[0] == 0xFF && bytes[1] == 0xFE { start = 2 }
                    else if !isLE && bytes[0] == 0xFE && bytes[1] == 0xFF { start = 2 }
                }
                let rem = bytes.count - start
                if box.fatal && (rem % 2 != 0) {
                    throw VMError.jsException("TypeError: The encoded data was not valid for encoding \(box.encodingName)")
                }
                var units = [UInt16]()
                units.reserveCapacity(rem / 2 + 1)
                var i = start
                while i + 1 < bytes.count {
                    let u: UInt16 = isLE
                        ? (UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8))
                        : ((UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1]))
                    units.append(u)
                    i += 2
                }
                if i < bytes.count { units.append(0xFFFD) }
                if box.fatal {
                    var j = 0
                    while j < units.count {
                        let u = units[j]
                        if u >= 0xD800 && u <= 0xDBFF {
                            if j + 1 < units.count && units[j + 1] >= 0xDC00 && units[j + 1] <= 0xDFFF {
                                j += 2
                            } else {
                                throw VMError.jsException("TypeError: The encoded data was not valid for encoding \(box.encodingName)")
                            }
                        } else if u >= 0xDC00 && u <= 0xDFFF {
                            throw VMError.jsException("TypeError: The encoded data was not valid for encoding \(box.encodingName)")
                        } else {
                            j += 1
                        }
                    }
                }
                if units.isEmpty { return try vm.allocString("") }
                return try units.withUnsafeBufferPointer { buf in
                    try vm.allocStringFromUTF16(buf.baseAddress, count: buf.count)
                }
            }
        }, name: "decode", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(tdProtoRoot), name: "decode", value: tdDecodeFn, attrs: .builtinMethod)

        let tdCtor = try registerNativeFunction({ vm, _, args in
            let labelArg = args.first ?? .undefined
            let optArg = args.count > 1 ? args[1] : .undefined
            let mark = vm.pushTempRoot(optArg)
            defer { vm.popTempRoots(to: mark) }

            let rawLabel: String
            if labelArg.isUndefined {
                rawLabel = "utf-8"
            } else {
                rawLabel = try vm.toJSString(labelArg).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }

            let encName: String
            let kind: JSTextDecoderBox.EncodingKind
            switch rawLabel {
            case "utf-8", "utf8", "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "x-unicode20utf8":
                encName = "utf-8"; kind = .utf8
            case "latin1", "iso-8859-1", "iso8859-1", "iso88591", "ascii", "us-ascii", "windows-1252", "cp1252", "x-cp1252":
                encName = "windows-1252"; kind = .latin1
            case "utf-16", "utf-16le", "ucs-2", "unicode", "csunicode":
                encName = "utf-16le"; kind = .utf16le
            case "utf-16be":
                encName = "utf-16be"; kind = .utf16be
            default:
                throw VMError.jsException("RangeError: The encoding label provided ('\(rawLabel)') is invalid")
            }

            var fatal = false
            var ignoreBOM = false
            let opt = vm.tempRoot(at: mark)
            if !opt.isUndefined && !opt.isNull {
                guard opt.isObject || opt.isClosure else {
                    throw VMError.jsException("TypeError: TextDecoder options must be an object")
                }
                let fVal = try vm.getPropertyThrowing(opt, atomId: vm.internAtom("fatal"))
                fatal = vm.isTruthy(fVal)
                let bVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("ignoreBOM"))
                ignoreBOM = vm.isTruthy(bVal)
            }

            let box = JSTextDecoderBox(encodingName: encName, kind: kind, fatal: fatal, ignoreBOM: ignoreBOM)
            let proto = vm.getOldIntrinsicRoot(tdProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: tdShapeId, proto: proto)
        }, name: "TextDecoder", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(tdProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(tdProtoRoot), name: "constructor", value: tdCtor, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "TextDecoder", value: tdCtor, attrs: .builtinMethod)
    }
}

// MARK: - 3. structuredClone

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
                if let cid = collectionIdOf(tempRoot(at: srcMark)), mapBacking(cid) != nil {
                    let emptyArgs: [JSValue] = []
                    let dstMap = try emptyArgs.withUnsafeBufferPointer { buf in
                        try constructValue(getRoot(mapCtorRoot), args: buf)
                    }
                    let dstIdx = pushTempRoot(dstMap)
                    recordMemo(src: tempRoot(at: srcMark), dst: tempRoot(at: dstIdx))
                    // Snapshot keys & values as roots first (safe across allocations)
                    var entryRoots: [(HostRoot, HostRoot)] = []
                    defer {
                        for (kr, vr) in entryRoots {
                            unpinRoot(kr)
                            unpinRoot(vr)
                        }
                    }
                    if let backing = mapBacking(cid) {
                        let ents = backing.entries
                        for i in 0..<ents.count {
                            let e = ents[i]
                            if e.alive {
                                entryRoots.append((pinRoot(e.key), pinRoot(e.value)))
                            }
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
                if let cid = collectionIdOf(tempRoot(at: srcMark)), setBacking(cid) != nil {
                    let emptyArgs: [JSValue] = []
                    let dstSet = try emptyArgs.withUnsafeBufferPointer { buf in
                        try constructValue(getRoot(setCtorRoot), args: buf)
                    }
                    let dstIdx = pushTempRoot(dstSet)
                    recordMemo(src: tempRoot(at: srcMark), dst: tempRoot(at: dstIdx))
                    var itemRoots: [HostRoot] = []
                    defer {
                        for r in itemRoots { unpinRoot(r) }
                    }
                    if let backing = setBacking(cid) {
                        let ents = backing.entries
                        for i in 0..<ents.count {
                            let e = ents[i]
                            if e.alive {
                                itemRoots.append(pinRoot(e.value))
                            }
                        }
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

// MARK: - 4. crypto (getRandomValues, randomUUID, subtle.digest)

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
            let rootMark = vm.tempRoots.count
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
        try defineBuiltin(getRoot(cryptoPin), name: "subtle", value: getRoot(subtlePin), attrs: .builtinMethod)

        try defineBuiltin(.object(globalObject), name: "crypto", value: getRoot(cryptoPin), attrs: .builtinMethod)
    }
}

// MARK: - 5. URL & URLSearchParams

private extension JSVM {
    func installURLGlobals() throws -> (urlParamsProtoRoot: Int, urlParamsShapeId: UInt32) {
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
            let mark = hasVal ? vm.pushTempRoot(args[1]) : vm.tempRoots.count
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
            let mark = hasVal ? vm.pushTempRoot(args[1]) : vm.tempRoots.count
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
        try addSPMethod("forEach", length: 1) { vm, box, args in
            guard let cb = args.first, vm.isCallable(cb) else {
                throw VMError.jsException("TypeError: URLSearchParams.forEach callback must be a function")
            }
            let cbIdx = vm.pushTempRoot(cb)
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: cbIdx) }
            let snapshot = box.pairs
            for (k, v) in snapshot {
                let vVal = try vm.allocString(v)
                let vIdx = vm.pushTempRoot(vVal)
                let kVal = try vm.allocString(k)
                let kIdx = vm.pushTempRoot(kVal)
                _ = try vm.call(vm.tempRoot(at: cbIdx), thisVal: vm.tempRoot(at: thisArgIdx), args: [vm.tempRoot(at: vIdx), vm.tempRoot(at: kIdx)])
                vm.popTempRoots(to: vIdx)
            }
            return .undefined
        }

        let spEntriesFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSURLSearchParamsBox.self) else {
                throw VMError.jsException("TypeError: URLSearchParams.prototype.entries called on incompatible receiver")
            }
            return try vm.makePairIterator(items: box.pairs, mode: 0)
        }, name: "entries", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(spProtoRoot), name: "entries", value: spEntriesFn, attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(spProtoRoot), name: JSVM.symIterator, value: spEntriesFn, attrs: .builtinMethod)

        try addSPMethod("keys", length: 0) { vm, box, _ in
            try vm.makePairIterator(items: box.pairs, mode: 1)
        }
        try addSPMethod("values", length: 0) { vm, box, _ in
            try vm.makePairIterator(items: box.pairs, mode: 2)
        }

        let spCtor = try registerNativeFunction({ vm, _, args in
            var pairs: [(String, String)] = []
            if let initVal = args.first, !initVal.isUndefined {
                if initVal.isString {
                    pairs = JSURLSearchParamsBox.parseQuery(try vm.toJSString(initVal))
                } else if let other = vm.unwrapHostObject(initVal, as: JSURLSearchParamsBox.self) {
                    pairs = other.pairs
                } else if initVal.isObject, let ptr = initVal.asPtr, !ptr.isNull {
                    let mark = vm.pushTempRoot(initVal)
                    defer { vm.popTempRoots(to: mark) }
                    vm.syncFromC()
                    let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                    if UInt32(hdr.kind) == CH_CELL_ARRAY {
                        let len = Int(hdr.extra)
                        for i in 0..<len {
                            let item = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i)))
                            let iMark = vm.pushTempRoot(item)
                            defer { vm.popTempRoots(to: iMark) }
                            let k = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: iMark), atomId: vm.internAtom("0")))
                            let v = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: iMark), atomId: vm.internAtom("1")))
                            pairs.append((k, v))
                        }
                    } else if UInt32(hdr.kind) == CH_CELL_OBJECT {
                        let ordered = vm.shapes.orderedEntries(of: hdr.extra, enumerableOnly: true)
                        for (atomId, _) in ordered {
                            let k = vm.atomName(atomId)
                            if k.hasPrefix(JSVM.symPrefix) || k.hasPrefix(JSVM.privPrefix) || k.hasPrefix(JSVM.internalPrefix) { continue }
                            let vVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: atomId)
                            let v = try vm.toJSString(vVal)
                            pairs.append((k, v))
                        }
                    } else {
                        pairs = JSURLSearchParamsBox.parseQuery(try vm.toJSString(vm.tempRoot(at: mark)))
                    }
                } else {
                    pairs = JSURLSearchParamsBox.parseQuery(try vm.toJSString(initVal))
                }
            }
            let box = JSURLSearchParamsBox(pairs: pairs)
            let proto = vm.getOldIntrinsicRoot(spProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: spShapeId, proto: proto)
        }, name: "URLSearchParams", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(spProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(spProtoRoot), name: "constructor", value: spCtor, attrs: .builtinMethod)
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
            let mark = hasBase ? vm.pushTempRoot(args[1]) : vm.tempRoots.count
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
            let mark = hasBase ? vm.pushTempRoot(args[1]) : vm.tempRoots.count
            defer { vm.popTempRoots(to: mark) }
            let inputStr = try vm.toJSString(first)
            let baseStr: String? = hasBase ? try vm.toJSString(vm.tempRoot(at: mark)) : nil
            return .bool(JSURLBox(input: inputStr, base: baseStr) != nil)
        }, name: "canParse", length: 1)
        try defineBuiltin(getRoot(urlCtorPin), name: "canParse", value: canParseFn, attrs: .builtinMethod)

        let parseFn = try registerNativeFunction({ vm, _, args in
            guard let first = args.first else { return .null }
            let hasBase = args.count > 1 && !args[1].isUndefined
            let mark = hasBase ? vm.pushTempRoot(args[1]) : vm.tempRoots.count
            defer { vm.popTempRoots(to: mark) }
            let inputStr = try vm.toJSString(first)
            let baseStr: String? = hasBase ? try vm.toJSString(vm.tempRoot(at: mark)) : nil
            guard let box = JSURLBox(input: inputStr, base: baseStr) else { return .null }
            let proto = vm.getOldIntrinsicRoot(urlProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: urlShapeId, proto: proto)
        }, name: "parse", length: 1)
        try defineBuiltin(getRoot(urlCtorPin), name: "parse", value: parseFn, attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(urlProtoRoot), name: "constructor", value: getRoot(urlCtorPin), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "URL", value: getRoot(urlCtorPin), attrs: .builtinMethod)

        return (spProtoRoot, spShapeId)
    }
}

// MARK: - 6. Headers, Request, Response, and fetch

extension JSVM {
    func parseHeadersInit(_ initVal: JSValue) throws -> JSHeadersBox {
        let box = JSHeadersBox()
        if initVal.isUndefined || initVal.isNull { return box }
        if let existing = unwrapHostObject(initVal, as: JSHeadersBox.self) {
            return existing.clone()
        }
        guard initVal.isObject, let ptr = initVal.asPtr, !ptr.isNull else {
            throw VMError.jsException("TypeError: Headers init must be an object or array")
        }
        let mark = pushTempRoot(initVal)
        defer { popTempRoots(to: mark) }
        syncFromC()
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        if UInt32(hdr.kind) == CH_CELL_ARRAY {
            let len = Int(hdr.extra)
            for i in 0..<len {
                let pair = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom(String(i)))
                let pMark = pushTempRoot(pair)
                defer { popTempRoots(to: pMark) }
                let k = try toJSString(try getPropertyThrowing(tempRoot(at: pMark), atomId: internAtom("0")))
                let v = try toJSString(try getPropertyThrowing(tempRoot(at: pMark), atomId: internAtom("1")))
                box.append(k, v)
            }
        } else if UInt32(hdr.kind) == CH_CELL_OBJECT {
            let ordered = shapes.orderedEntries(of: hdr.extra, enumerableOnly: true)
            for (atomId, _) in ordered {
                let k = atomName(atomId)
                if k.hasPrefix(JSVM.symPrefix) || k.hasPrefix(JSVM.privPrefix) || k.hasPrefix(JSVM.internalPrefix) { continue }
                let vVal = try getPropertyThrowing(tempRoot(at: mark), atomId: atomId)
                let v = try toJSString(vVal)
                box.append(k, v)
            }
        }
        return box
    }

    func extractBodyData(_ val: JSValue) throws -> (data: Data, defaultContentType: String?) {
        if val.isUndefined || val.isNull {
            return (Data(), nil)
        }
        if val.isString {
            return (Data((try toJSString(val)).utf8), "text/plain;charset=UTF-8")
        }
        if let sp = unwrapHostObject(val, as: JSURLSearchParamsBox.self) {
            return (Data(sp.serialized().utf8), "application/x-www-form-urlencoded;charset=UTF-8")
        }
        if val.isObject, let ptr = val.asPtr, !ptr.isNull {
            syncFromC()
            let k = UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
            if k == CH_CELL_ARRAY_BUFFER || k == CH_CELL_TYPED_ARRAY || k == CH_CELL_DATA_VIEW {
                let bytes = try extractBufferSourceBytes(val)
                return (Data(bytes), nil)
            }
        }
        return (Data((try toJSString(val)).utf8), "text/plain;charset=UTF-8")
    }

    func attachBodyStream(for owner: JSValue, stream: JSValue) throws {
        let oIdx = pushTempRoot(owner)
        let sIdx = pushTempRoot(stream)
        defer { popTempRoots(to: oIdx) }
        let wm = getGlobal("__ch_body_streams")
        guard wm.isObject else { return }
        let wmIdx = pushTempRoot(wm)
        let setFn = try getPropertyThrowing(tempRoot(at: wmIdx), atomId: internAtom("set"))
        _ = try call(setFn, thisVal: tempRoot(at: wmIdx), args: [tempRoot(at: oIdx), tempRoot(at: sIdx)])
    }

    func getBodyStream(for owner: JSValue) throws -> JSValue? {
        let oIdx = pushTempRoot(owner)
        defer { popTempRoots(to: oIdx) }
        let wm = getGlobal("__ch_body_streams")
        guard wm.isObject else { return nil }
        let wmIdx = pushTempRoot(wm)
        let getFn = try getPropertyThrowing(tempRoot(at: wmIdx), atomId: internAtom("get"))
        let res = try call(getFn, thisVal: tempRoot(at: wmIdx), args: [tempRoot(at: oIdx)])
        return res.isObject ? res : nil
    }

    func isReadableStreamValue(_ val: JSValue) throws -> Bool {
        guard val.isObject else { return false }
        let vIdx = pushTempRoot(val)
        defer { popTempRoots(to: vIdx) }
        let fn = getGlobal("__ch_is_readable_stream")
        guard isCallable(fn) else { return false }
        return isTruthy(try call(fn, thisVal: .undefined, args: [tempRoot(at: vIdx)]))
    }

    func isBodyStreamUsed(_ stream: JSValue) throws -> Bool {
        let sIdx = pushTempRoot(stream)
        defer { popTempRoots(to: sIdx) }
        let fn = getGlobal("__ch_stream_is_used")
        guard isCallable(fn) else { return false }
        return isTruthy(try call(fn, thisVal: .undefined, args: [tempRoot(at: sIdx)]))
    }

    func makeStreamFromData(_ data: Data) throws -> JSValue {
        let u8 = try data.withUnsafeBytes { rawBuf in
            try allocTypedArray(copying: rawBuf.bindMemory(to: UInt8.self)).typedArray
        }
        let u8Idx = pushTempRoot(u8)
        defer { popTempRoots(to: u8Idx) }
        let fn = getGlobal("__ch_stream_from_bytes")
        return try call(fn, thisVal: .undefined, args: [tempRoot(at: u8Idx)])
    }

    func installFetchGlobals(
        session customSession: URLSession?,
        urlParamsProtoRoot: Int,
        urlParamsShapeId: UInt32
    ) throws {
        _ = (urlParamsProtoRoot, urlParamsShapeId)

        // Internal streaming fetch cancel trampoline (registered once per VM; snapshot-safe).
        let cancelTaskFn = try registerNativeFunction({ _, _, args in
            if let first = args.first, let id = first.asNumber {
                StreamingFetchDelegate.sharedDelegate.cancel(taskId: Int(id))
            }
            return .undefined
        }, name: "__ch_fetch_cancel_task", length: 1)
        try defineBuiltin(.object(globalObject), name: "__ch_fetch_cancel_task", value: cancelTaskFn, attrs: .builtinMethod)

        // --- Headers ---
        let hdrProtoPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let hdrProtoRoot = pinOldIntrinsicRoot(.object(hdrProtoPtr))
        let hdrShapeId = makeUniqueWebShape(tag: "Headers")

        func addHdrMethod(_ name: String, length: Int, _ body: @escaping (JSVM, JSHeadersBox, UnsafeBufferPointer<JSValue>) throws -> JSValue) throws {
            let fn = try registerNativeFunction({ vm, thisVal, args in
                guard let box = vm.unwrapHostObject(thisVal, as: JSHeadersBox.self) else {
                    throw VMError.jsException("TypeError: Headers.prototype.\(name) called on incompatible receiver")
                }
                return try body(vm, box, args)
            }, name: name, length: length)
            try defineBuiltin(getOldIntrinsicRoot(hdrProtoRoot), name: name, value: fn, attrs: .builtinMethod)
        }

        try addHdrMethod("append", length: 2) { vm, box, args in
            guard args.count >= 2 else { throw VMError.jsException("TypeError: Headers.append requires 2 arguments") }
            let mark = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            box.append(try vm.toJSString(args[0]), try vm.toJSString(vm.tempRoot(at: mark)))
            return .undefined
        }
        try addHdrMethod("set", length: 2) { vm, box, args in
            guard args.count >= 2 else { throw VMError.jsException("TypeError: Headers.set requires 2 arguments") }
            let mark = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            box.set(try vm.toJSString(args[0]), try vm.toJSString(vm.tempRoot(at: mark)))
            return .undefined
        }
        try addHdrMethod("get", length: 1) { vm, box, args in
            guard let first = args.first else { throw VMError.jsException("TypeError: Headers.get requires 1 argument") }
            guard let v = box.get(try vm.toJSString(first)) else { return .null }
            return try vm.allocString(v)
        }
        try addHdrMethod("has", length: 1) { vm, box, args in
            guard let first = args.first else { throw VMError.jsException("TypeError: Headers.has requires 1 argument") }
            return .bool(box.has(try vm.toJSString(first)))
        }
        try addHdrMethod("delete", length: 1) { vm, box, args in
            guard let first = args.first else { throw VMError.jsException("TypeError: Headers.delete requires 1 argument") }
            box.delete(try vm.toJSString(first))
            return .undefined
        }
        try addHdrMethod("getSetCookie", length: 0) { vm, box, _ in
            let arr = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let aIdx = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: aIdx) }
            for (k, v) in box.entries where k.lowercased() == "set-cookie" {
                let sVal = try vm.allocString(v)
                let sIdx = vm.pushTempRoot(sVal)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: vm.tempRoot(at: sIdx))
                vm.popTempRoots(to: sIdx)
            }
            return vm.tempRoot(at: aIdx)
        }
        let hdrForEachFn = try registerNativeFunction({ vm, thisVal, args in
            guard let box = vm.unwrapHostObject(thisVal, as: JSHeadersBox.self) else {
                throw VMError.jsException("TypeError: Headers.prototype.forEach called on incompatible receiver")
            }
            guard let cb = args.first, vm.isCallable(cb) else {
                throw VMError.jsException("TypeError: Headers.forEach callback must be a function")
            }
            let thisHdrIdx = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(cb)
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: thisHdrIdx) }
            for (k, v) in box.sortedEntries() {
                let vVal = try vm.allocString(v)
                let vIdx = vm.pushTempRoot(vVal)
                let kVal = try vm.allocString(k)
                let kIdx = vm.pushTempRoot(kVal)
                _ = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [vm.tempRoot(at: vIdx), vm.tempRoot(at: kIdx), vm.tempRoot(at: thisHdrIdx)]
                )
                vm.popTempRoots(to: vIdx)
            }
            return .undefined
        }, name: "forEach", length: 1)
        try defineBuiltin(getOldIntrinsicRoot(hdrProtoRoot), name: "forEach", value: hdrForEachFn, attrs: .builtinMethod)

        let hdrEntriesFn = try registerNativeFunction({ vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSHeadersBox.self) else {
                throw VMError.jsException("TypeError: Headers.prototype.entries called on incompatible receiver")
            }
            return try vm.makePairIterator(items: box.sortedEntries(), mode: 0)
        }, name: "entries", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(hdrProtoRoot), name: "entries", value: hdrEntriesFn, attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(hdrProtoRoot), name: JSVM.symIterator, value: hdrEntriesFn, attrs: .builtinMethod)
        try addHdrMethod("keys", length: 0) { vm, box, _ in try vm.makePairIterator(items: box.sortedEntries(), mode: 1) }
        try addHdrMethod("values", length: 0) { vm, box, _ in try vm.makePairIterator(items: box.sortedEntries(), mode: 2) }

        let hdrCtor = try registerNativeFunction({ vm, _, args in
            let box = try vm.parseHeadersInit(args.first ?? .undefined)
            let proto = vm.getOldIntrinsicRoot(hdrProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: hdrShapeId, proto: proto)
        }, name: "Headers", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(hdrProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(hdrProtoRoot), name: "constructor", value: hdrCtor, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "Headers", value: hdrCtor, attrs: .builtinMethod)

        // --- Shared body consumption helper (buffered Data or attached ReadableStream) ---
        func consumeEntityBody(
            _ vm: JSVM,
            thisVal: JSValue,
            streamReaderGlobal: String,
            isResponse: Bool,
            convertData: (JSVM, Data) throws -> JSValue
        ) throws -> JSValue {
            let thisMark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: thisMark) }

            let alreadyUsed: Bool
            let hasBody: Bool
            let bufferedData: Data
            if isResponse {
                guard let box = vm.unwrapHostObject(vm.tempRoot(at: thisMark), as: JSResponseBox.self) else {
                    let cap = try vm.createPromiseCapability()
                    let pMark = vm.pushTempRoot(cap.promise(in: vm))
                    try cap.reject(error: VMError.jsException("TypeError: Response body method called on incompatible receiver"), in: vm)
                    return vm.tempRoot(at: pMark)
                }
                alreadyUsed = box.bodyUsed
                hasBody = box.hasBody
                bufferedData = box.body
            } else {
                guard let box = vm.unwrapHostObject(vm.tempRoot(at: thisMark), as: JSRequestBox.self) else {
                    let cap = try vm.createPromiseCapability()
                    let pMark = vm.pushTempRoot(cap.promise(in: vm))
                    try cap.reject(error: VMError.jsException("TypeError: Request body method called on incompatible receiver"), in: vm)
                    return vm.tempRoot(at: pMark)
                }
                alreadyUsed = box.bodyUsed
                hasBody = box.hasBody
                bufferedData = box.body ?? Data()
            }

            let attachedStream = try vm.getBodyStream(for: vm.tempRoot(at: thisMark))
            let attachedIdx: Int = attachedStream.map { vm.pushTempRoot($0) } ?? -1
            let streamUsed: Bool = if attachedIdx >= 0 { try vm.isBodyStreamUsed(vm.tempRoot(at: attachedIdx)) } else { false }
            if alreadyUsed || streamUsed {
                let cap = try vm.createPromiseCapability()
                let pMark = vm.pushTempRoot(cap.promise(in: vm))
                try cap.reject(error: VMError.jsException("TypeError: Body has already been consumed"), in: vm)
                return vm.tempRoot(at: pMark)
            }

            if isResponse {
                vm.unwrapHostObject(vm.tempRoot(at: thisMark), as: JSResponseBox.self)?.bodyUsed = true
            } else {
                vm.unwrapHostObject(vm.tempRoot(at: thisMark), as: JSRequestBox.self)?.bodyUsed = true
            }

            if attachedIdx >= 0 {
                let readerFn = vm.getGlobal(streamReaderGlobal)
                return try vm.call(readerFn, thisVal: .undefined, args: [vm.tempRoot(at: attachedIdx)])
            }

            let cap = try vm.createPromiseCapability()
            let pMark = vm.pushTempRoot(cap.promise(in: vm))
            do {
                let val = try convertData(vm, hasBody ? bufferedData : Data())
                try cap.resolve(val, in: vm)
            } catch {
                try cap.reject(error: error, in: vm)
            }
            return vm.tempRoot(at: pMark)
        }

        // --- Response ---
        let respProtoPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let respProtoRoot = pinOldIntrinsicRoot(.object(respProtoPtr))
        let respShapeId = makeUniqueWebShape(tag: "Response")

        func addRespGetter(_ name: String, _ get: @escaping (JSVM, JSValue, JSResponseBox) throws -> JSValue) throws {
            try defineAccessor(on: getOldIntrinsicRoot(respProtoRoot).asPtr!, name: name, getter: { vm, thisVal, _ in
                guard let box = vm.unwrapHostObject(thisVal, as: JSResponseBox.self) else {
                    throw VMError.jsException("TypeError: Response.prototype.\(name) called on incompatible receiver")
                }
                return try get(vm, thisVal, box)
            }, setter: nil)
        }

        try addRespGetter("status") { _, _, box in .number(Double(box.status)) }
        try addRespGetter("statusText") { vm, _, box in try vm.allocString(box.statusText) }
        try addRespGetter("ok") { _, _, box in .bool(box.ok) }
        try addRespGetter("url") { vm, _, box in try vm.allocString(box.url) }
        try addRespGetter("redirected") { _, _, box in .bool(box.redirected) }
        try addRespGetter("type") { vm, _, box in try vm.allocString(box.type) }
        try addRespGetter("bodyUsed") { vm, thisVal, box in
            if box.bodyUsed { return .bool(true) }
            if let s = try vm.getBodyStream(for: thisVal), try vm.isBodyStreamUsed(s) {
                return .bool(true)
            }
            return .bool(false)
        }
        try addRespGetter("body") { vm, thisVal, box in
            if !box.hasBody { return .null }
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: thisIdx) }
            if let existing = try vm.getBodyStream(for: vm.tempRoot(at: thisIdx)) {
                return existing
            }
            let stream = try vm.makeStreamFromData(box.body)
            let sIdx = vm.pushTempRoot(stream)
            try vm.attachBodyStream(for: vm.tempRoot(at: thisIdx), stream: vm.tempRoot(at: sIdx))
            return vm.tempRoot(at: sIdx)
        }
        try addRespGetter("headers") { vm, _, box in
            let proto = vm.getOldIntrinsicRoot(hdrProtoRoot).asPtr!
            return try vm.allocHostObject(box.headers, shapeId: hdrShapeId, proto: proto)
        }

        let respTextFn = try registerNativeFunction({ vm, thisVal, _ in
            try consumeEntityBody(vm, thisVal: thisVal, streamReaderGlobal: "__ch_stream_read_text", isResponse: true) { vm, data in
                try vm.allocString(String(decoding: data, as: UTF8.self))
            }
        }, name: "text", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(respProtoRoot), name: "text", value: respTextFn, attrs: .builtinMethod)

        let respJsonFn = try registerNativeFunction({ vm, thisVal, _ in
            try consumeEntityBody(vm, thisVal: thisVal, streamReaderGlobal: "__ch_stream_read_json", isResponse: true) { vm, data in
                let text = String(decoding: data, as: UTF8.self)
                let strVal = try vm.allocString(text)
                let sIdx = vm.pushTempRoot(strVal)
                defer { vm.popTempRoots(to: sIdx) }
                let jsonObj = vm.getGlobal("JSON")
                let parseFn = vm.getProperty(jsonObj, atomId: vm.internAtom("parse"))
                return try vm.call(parseFn, thisVal: jsonObj, args: [vm.tempRoot(at: sIdx)])
            }
        }, name: "json", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(respProtoRoot), name: "json", value: respJsonFn, attrs: .builtinMethod)

        let respArrayBufferFn = try registerNativeFunction({ vm, thisVal, _ in
            try consumeEntityBody(vm, thisVal: thisVal, streamReaderGlobal: "__ch_stream_read_array_buffer", isResponse: true) { vm, data in
                try data.withUnsafeBytes { rawBuf in
                    let bytes = rawBuf.bindMemory(to: UInt8.self)
                    return try vm.allocArrayBuffer(copying: bytes)
                }
            }
        }, name: "arrayBuffer", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(respProtoRoot), name: "arrayBuffer", value: respArrayBufferFn, attrs: .builtinMethod)

        let respBytesFn = try registerNativeFunction({ vm, thisVal, _ in
            try consumeEntityBody(vm, thisVal: thisVal, streamReaderGlobal: "__ch_stream_collect_bytes", isResponse: true) { vm, data in
                try data.withUnsafeBytes { rawBuf in
                    let bytes = rawBuf.bindMemory(to: UInt8.self)
                    return try vm.allocTypedArray(copying: bytes).typedArray
                }
            }
        }, name: "bytes", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(respProtoRoot), name: "bytes", value: respBytesFn, attrs: .builtinMethod)

        let respCloneFn = try registerNativeFunction({ vm, thisVal, _ in
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: thisIdx) }
            guard let box = vm.unwrapHostObject(vm.tempRoot(at: thisIdx), as: JSResponseBox.self) else {
                throw VMError.jsException("TypeError: Response.prototype.clone called on incompatible receiver")
            }
            let existingStream = try vm.getBodyStream(for: vm.tempRoot(at: thisIdx))
            let existingStreamIdx: Int = existingStream.map { vm.pushTempRoot($0) } ?? -1
            let streamUsed: Bool = if existingStreamIdx >= 0 { try vm.isBodyStreamUsed(vm.tempRoot(at: existingStreamIdx)) } else { false }
            if box.bodyUsed || streamUsed {
                throw VMError.jsException("TypeError: Response body is already used")
            }
            let cloned = JSResponseBox(
                body: box.body,
                hasBody: box.hasBody,
                status: box.status,
                statusText: box.statusText,
                url: box.url,
                redirected: box.redirected,
                type: box.type,
                headers: box.headers.clone()
            )
            let proto = vm.getOldIntrinsicRoot(respProtoRoot).asPtr!
            let clonedVal = try vm.allocHostObject(cloned, shapeId: respShapeId, proto: proto)
            let cloneIdx = vm.pushTempRoot(clonedVal)
            if existingStreamIdx >= 0 {
                let teeFn = try vm.getPropertyThrowing(vm.tempRoot(at: existingStreamIdx), atomId: vm.internAtom("tee"))
                let pair = try vm.call(teeFn, thisVal: vm.tempRoot(at: existingStreamIdx), args: [])
                let pIdx = vm.pushTempRoot(pair)
                let b1 = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("0"))
                let b1Idx = vm.pushTempRoot(b1)
                let b2 = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("1"))
                let b2Idx = vm.pushTempRoot(b2)
                try vm.attachBodyStream(for: vm.tempRoot(at: thisIdx), stream: vm.tempRoot(at: b1Idx))
                try vm.attachBodyStream(for: vm.tempRoot(at: cloneIdx), stream: vm.tempRoot(at: b2Idx))
            }
            return vm.tempRoot(at: cloneIdx)
        }, name: "clone", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(respProtoRoot), name: "clone", value: respCloneFn, attrs: .builtinMethod)

        let respCtor = try registerNativeFunction({ vm, _, args in
            let bodyArg = args.first ?? .undefined
            let initArg = args.count > 1 ? args[1] : .undefined
            let bodyMark = vm.pushTempRoot(bodyArg)
            let initMark = vm.pushTempRoot(initArg)
            defer { vm.popTempRoots(to: bodyMark) }

            let bVal = vm.tempRoot(at: bodyMark)
            let isStream = try vm.isReadableStreamValue(bVal)
            let hasBody = !bVal.isUndefined && !bVal.isNull
            let bodyData: Data
            let defaultCT: String?
            if isStream || !hasBody {
                bodyData = Data()
                defaultCT = nil
            } else {
                (bodyData, defaultCT) = try vm.extractBodyData(bVal)
            }

            var status = 200
            var statusText = ""
            var headers = JSHeadersBox()

            let initObj = vm.tempRoot(at: initMark)
            if !initObj.isUndefined && !initObj.isNull {
                let sVal = try vm.getPropertyThrowing(initObj, atomId: vm.internAtom("status"))
                if !sVal.isUndefined {
                    status = Int(try vm.toNumberThrowing(sVal))
                    if status < 200 || status > 599 {
                        throw VMError.jsException("RangeError: Response status (\(status)) is outside the [200, 599] range")
                    }
                }
                let stVal = try vm.getPropertyThrowing(vm.tempRoot(at: initMark), atomId: vm.internAtom("statusText"))
                if !stVal.isUndefined {
                    statusText = try vm.toJSString(stVal)
                }
                let hVal = try vm.getPropertyThrowing(vm.tempRoot(at: initMark), atomId: vm.internAtom("headers"))
                if !hVal.isUndefined && !hVal.isNull {
                    headers = try vm.parseHeadersInit(hVal)
                }
            }
            if let ct = defaultCT, !headers.has("content-type") {
                headers.set("content-type", ct)
            }
            let box = JSResponseBox(body: bodyData, hasBody: hasBody, status: status, statusText: statusText, headers: headers)
            let proto = vm.getOldIntrinsicRoot(respProtoRoot).asPtr!
            let respVal = try vm.allocHostObject(box, shapeId: respShapeId, proto: proto)
            let respIdx = vm.pushTempRoot(respVal)
            if isStream {
                try vm.attachBodyStream(for: vm.tempRoot(at: respIdx), stream: vm.tempRoot(at: bodyMark))
            }
            return vm.tempRoot(at: respIdx)
        }, name: "Response", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(respProtoRoot).asPtr!)
        let respCtorPin = pinRoot(respCtor)
        defer { unpinRoot(respCtorPin) }

        let respJsonStatic = try registerNativeFunction({ vm, _, args in
            let dataArg = args.first ?? .undefined
            let initArg = args.count > 1 ? args[1] : .undefined
            let mark = vm.pushTempRoot(dataArg)
            let initIdx = vm.pushTempRoot(initArg)
            defer { vm.popTempRoots(to: mark) }

            let jsonObj = vm.getGlobal("JSON")
            let stringifyFn = vm.getProperty(jsonObj, atomId: vm.internAtom("stringify"))
            let jsonStrVal = try vm.call(stringifyFn, thisVal: jsonObj, args: [vm.tempRoot(at: mark)])
            guard jsonStrVal.isString else {
                throw VMError.jsException("TypeError: Value is not JSON serializable")
            }
            let jsonBytes = Data((try vm.toJSString(jsonStrVal)).utf8)
            var status = 200
            var statusText = ""
            var headers = JSHeadersBox()
            let initObj = vm.tempRoot(at: initIdx)
            if !initObj.isUndefined && !initObj.isNull {
                let sVal = try vm.getPropertyThrowing(initObj, atomId: vm.internAtom("status"))
                if !sVal.isUndefined { status = Int(try vm.toNumberThrowing(sVal)) }
                let stVal = try vm.getPropertyThrowing(vm.tempRoot(at: initIdx), atomId: vm.internAtom("statusText"))
                if !stVal.isUndefined { statusText = try vm.toJSString(stVal) }
                let hVal = try vm.getPropertyThrowing(vm.tempRoot(at: initIdx), atomId: vm.internAtom("headers"))
                if !hVal.isUndefined && !hVal.isNull { headers = try vm.parseHeadersInit(hVal) }
            }
            if !headers.has("content-type") {
                headers.set("content-type", "application/json")
            }
            let box = JSResponseBox(body: jsonBytes, hasBody: true, status: status, statusText: statusText, headers: headers)
            let proto = vm.getOldIntrinsicRoot(respProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: respShapeId, proto: proto)
        }, name: "json", length: 1)
        try defineBuiltin(getRoot(respCtorPin), name: "json", value: respJsonStatic, attrs: .builtinMethod)

        let respRedirectStatic = try registerNativeFunction({ vm, _, args in
            guard let urlArg = args.first else {
                throw VMError.jsException("TypeError: Response.redirect requires a URL argument")
            }
            let mark = vm.pushTempRoot(urlArg)
            let stArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let urlStr = try vm.toJSString(vm.tempRoot(at: mark))
            let status = stArgIdx >= 0 && !vm.tempRoot(at: stArgIdx).isUndefined
                ? Int(try vm.toNumberThrowing(vm.tempRoot(at: stArgIdx))) : 302
            guard [301, 302, 303, 307, 308].contains(status) else {
                throw VMError.jsException("RangeError: Invalid redirect status code: \(status)")
            }
            let headers = JSHeadersBox(entries: [("location", urlStr)])
            let box = JSResponseBox(body: Data(), hasBody: false, status: status, statusText: "", headers: headers)
            let proto = vm.getOldIntrinsicRoot(respProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: respShapeId, proto: proto)
        }, name: "redirect", length: 1)
        try defineBuiltin(getRoot(respCtorPin), name: "redirect", value: respRedirectStatic, attrs: .builtinMethod)

        let respErrorStatic = try registerNativeFunction({ vm, _, _ in
            let box = JSResponseBox(body: Data(), hasBody: false, status: 0, statusText: "", type: "error", headers: JSHeadersBox())
            let proto = vm.getOldIntrinsicRoot(respProtoRoot).asPtr!
            return try vm.allocHostObject(box, shapeId: respShapeId, proto: proto)
        }, name: "error", length: 0)
        try defineBuiltin(getRoot(respCtorPin), name: "error", value: respErrorStatic, attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(respProtoRoot), name: "constructor", value: getRoot(respCtorPin), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "Response", value: getRoot(respCtorPin), attrs: .builtinMethod)

        // --- Request ---
        let reqProtoPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let reqProtoRoot = pinOldIntrinsicRoot(.object(reqProtoPtr))
        let reqShapeId = makeUniqueWebShape(tag: "Request")

        try defineAccessor(on: reqProtoPtr, name: "url", getter: { vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSRequestBox.self) else {
                throw VMError.jsException("TypeError: Request.prototype.url called on incompatible receiver")
            }
            return try vm.allocString(box.url)
        }, setter: nil)
        try defineAccessor(on: reqProtoPtr, name: "method", getter: { vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSRequestBox.self) else {
                throw VMError.jsException("TypeError: Request.prototype.method called on incompatible receiver")
            }
            return try vm.allocString(box.method)
        }, setter: nil)
        try defineAccessor(on: reqProtoPtr, name: "headers", getter: { vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSRequestBox.self) else {
                throw VMError.jsException("TypeError: Request.prototype.headers called on incompatible receiver")
            }
            let proto = vm.getOldIntrinsicRoot(hdrProtoRoot).asPtr!
            return try vm.allocHostObject(box.headers, shapeId: hdrShapeId, proto: proto)
        }, setter: nil)
        try defineAccessor(on: reqProtoPtr, name: "bodyUsed", getter: { vm, thisVal, _ in
            guard let box = vm.unwrapHostObject(thisVal, as: JSRequestBox.self) else {
                throw VMError.jsException("TypeError: Request.prototype.bodyUsed called on incompatible receiver")
            }
            if box.bodyUsed { return .bool(true) }
            if let s = try vm.getBodyStream(for: thisVal), try vm.isBodyStreamUsed(s) {
                return .bool(true)
            }
            return .bool(false)
        }, setter: nil)
        try defineAccessor(on: reqProtoPtr, name: "body", getter: { vm, thisVal, _ in
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: thisIdx) }
            guard let box = vm.unwrapHostObject(vm.tempRoot(at: thisIdx), as: JSRequestBox.self) else {
                throw VMError.jsException("TypeError: Request.prototype.body called on incompatible receiver")
            }
            if !box.hasBody { return .null }
            if let existing = try vm.getBodyStream(for: vm.tempRoot(at: thisIdx)) {
                return existing
            }
            let stream = try vm.makeStreamFromData(box.body ?? Data())
            let sIdx = vm.pushTempRoot(stream)
            try vm.attachBodyStream(for: vm.tempRoot(at: thisIdx), stream: vm.tempRoot(at: sIdx))
            return vm.tempRoot(at: sIdx)
        }, setter: nil)

        let reqTextFn = try registerNativeFunction({ vm, thisVal, _ in
            try consumeEntityBody(vm, thisVal: thisVal, streamReaderGlobal: "__ch_stream_read_text", isResponse: false) { vm, data in
                try vm.allocString(String(decoding: data, as: UTF8.self))
            }
        }, name: "text", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(reqProtoRoot), name: "text", value: reqTextFn, attrs: .builtinMethod)

        let reqJsonFn = try registerNativeFunction({ vm, thisVal, _ in
            try consumeEntityBody(vm, thisVal: thisVal, streamReaderGlobal: "__ch_stream_read_json", isResponse: false) { vm, data in
                let text = String(decoding: data, as: UTF8.self)
                let strVal = try vm.allocString(text)
                let sIdx = vm.pushTempRoot(strVal)
                defer { vm.popTempRoots(to: sIdx) }
                let jsonObj = vm.getGlobal("JSON")
                let parseFn = vm.getProperty(jsonObj, atomId: vm.internAtom("parse"))
                return try vm.call(parseFn, thisVal: jsonObj, args: [vm.tempRoot(at: sIdx)])
            }
        }, name: "json", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(reqProtoRoot), name: "json", value: reqJsonFn, attrs: .builtinMethod)

        let reqArrayBufferFn = try registerNativeFunction({ vm, thisVal, _ in
            try consumeEntityBody(vm, thisVal: thisVal, streamReaderGlobal: "__ch_stream_read_array_buffer", isResponse: false) { vm, data in
                try data.withUnsafeBytes { rawBuf in
                    let bytes = rawBuf.bindMemory(to: UInt8.self)
                    return try vm.allocArrayBuffer(copying: bytes)
                }
            }
        }, name: "arrayBuffer", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(reqProtoRoot), name: "arrayBuffer", value: reqArrayBufferFn, attrs: .builtinMethod)

        let reqBytesFn = try registerNativeFunction({ vm, thisVal, _ in
            try consumeEntityBody(vm, thisVal: thisVal, streamReaderGlobal: "__ch_stream_collect_bytes", isResponse: false) { vm, data in
                try data.withUnsafeBytes { rawBuf in
                    let bytes = rawBuf.bindMemory(to: UInt8.self)
                    return try vm.allocTypedArray(copying: bytes).typedArray
                }
            }
        }, name: "bytes", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(reqProtoRoot), name: "bytes", value: reqBytesFn, attrs: .builtinMethod)

        let reqCloneFn = try registerNativeFunction({ vm, thisVal, _ in
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: thisIdx) }
            guard let box = vm.unwrapHostObject(vm.tempRoot(at: thisIdx), as: JSRequestBox.self) else {
                throw VMError.jsException("TypeError: Request.prototype.clone called on incompatible receiver")
            }
            let existingStream = try vm.getBodyStream(for: vm.tempRoot(at: thisIdx))
            let existingStreamIdx: Int = existingStream.map { vm.pushTempRoot($0) } ?? -1
            let streamUsed: Bool = if existingStreamIdx >= 0 { try vm.isBodyStreamUsed(vm.tempRoot(at: existingStreamIdx)) } else { false }
            if box.bodyUsed || streamUsed {
                throw VMError.jsException("TypeError: Request body is already used")
            }
            let cloned = JSRequestBox(
                url: box.url,
                method: box.method,
                headers: box.headers.clone(),
                body: box.body,
                hasBody: box.hasBody
            )
            let proto = vm.getOldIntrinsicRoot(reqProtoRoot).asPtr!
            let clonedVal = try vm.allocHostObject(cloned, shapeId: reqShapeId, proto: proto)
            let cloneIdx = vm.pushTempRoot(clonedVal)
            if existingStreamIdx >= 0 {
                let teeFn = try vm.getPropertyThrowing(vm.tempRoot(at: existingStreamIdx), atomId: vm.internAtom("tee"))
                let pair = try vm.call(teeFn, thisVal: vm.tempRoot(at: existingStreamIdx), args: [])
                let pIdx = vm.pushTempRoot(pair)
                let b1 = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("0"))
                let b1Idx = vm.pushTempRoot(b1)
                let b2 = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("1"))
                let b2Idx = vm.pushTempRoot(b2)
                try vm.attachBodyStream(for: vm.tempRoot(at: thisIdx), stream: vm.tempRoot(at: b1Idx))
                try vm.attachBodyStream(for: vm.tempRoot(at: cloneIdx), stream: vm.tempRoot(at: b2Idx))
            }
            return vm.tempRoot(at: cloneIdx)
        }, name: "clone", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(reqProtoRoot), name: "clone", value: reqCloneFn, attrs: .builtinMethod)

        func parseRequestArgs(_ vm: JSVM, input: JSValue, initVal: JSValue) throws -> (box: JSRequestBox, bodyStream: JSValue?) {
            let mark = vm.pushTempRoot(input)
            let initIdx = vm.pushTempRoot(initVal)
            defer { vm.popTempRoots(to: mark) }

            let urlStr: String
            var method = "GET"
            var headers = JSHeadersBox()
            var body: Data? = nil
            var hasBody = false
            var bodyStreamIdx: Int = -1

            let inVal = vm.tempRoot(at: mark)
            if let existingReq = vm.unwrapHostObject(inVal, as: JSRequestBox.self) {
                urlStr = existingReq.url
                method = existingReq.method
                headers = existingReq.headers.clone()
                body = existingReq.body
                hasBody = existingReq.hasBody
                if let existingStream = try vm.getBodyStream(for: inVal) {
                    bodyStreamIdx = vm.pushTempRoot(existingStream)
                }
            } else if let urlBox = vm.unwrapHostObject(inVal, as: JSURLBox.self) {
                urlStr = urlBox.href
            } else {
                urlStr = try vm.toJSString(inVal)
            }

            let initObj = vm.tempRoot(at: initIdx)
            if !initObj.isUndefined && !initObj.isNull {
                let mVal = try vm.getPropertyThrowing(initObj, atomId: vm.internAtom("method"))
                if !mVal.isUndefined {
                    method = try vm.toJSString(mVal).uppercased()
                }
                let hVal = try vm.getPropertyThrowing(vm.tempRoot(at: initIdx), atomId: vm.internAtom("headers"))
                if !hVal.isUndefined && !hVal.isNull {
                    headers = try vm.parseHeadersInit(hVal)
                }
                let bVal = try vm.getPropertyThrowing(vm.tempRoot(at: initIdx), atomId: vm.internAtom("body"))
                if !bVal.isUndefined && !bVal.isNull {
                    let bIdx = vm.pushTempRoot(bVal)
                    if try vm.isReadableStreamValue(vm.tempRoot(at: bIdx)) {
                        body = nil
                        hasBody = true
                        bodyStreamIdx = bIdx
                    } else {
                        let (data, defaultCT) = try vm.extractBodyData(vm.tempRoot(at: bIdx))
                        body = data
                        hasBody = true
                        bodyStreamIdx = -1
                        if let ct = defaultCT, !headers.has("content-type") {
                            headers.set("content-type", ct)
                        }
                    }
                }
            }
            let streamVal: JSValue? = bodyStreamIdx >= 0 ? vm.tempRoot(at: bodyStreamIdx) : nil
            return (JSRequestBox(url: urlStr, method: method, headers: headers, body: body, hasBody: hasBody), streamVal)
        }

        let reqCtor = try registerNativeFunction({ vm, _, args in
            guard let first = args.first else {
                throw VMError.jsException("TypeError: Request constructor requires at least 1 argument")
            }
            let parsed = try parseRequestArgs(vm, input: first, initVal: args.count > 1 ? args[1] : .undefined)
            let streamIdx = parsed.bodyStream.map { vm.pushTempRoot($0) } ?? -1
            defer { if streamIdx >= 0 { vm.popTempRoots(to: streamIdx) } }
            let proto = vm.getOldIntrinsicRoot(reqProtoRoot).asPtr!
            let reqVal = try vm.allocHostObject(parsed.box, shapeId: reqShapeId, proto: proto)
            let reqIdx = vm.pushTempRoot(reqVal)
            if streamIdx >= 0 {
                try vm.attachBodyStream(for: vm.tempRoot(at: reqIdx), stream: vm.tempRoot(at: streamIdx))
            }
            return vm.tempRoot(at: reqIdx)
        }, name: "Request", length: 1, isConstructor: true, prototype: getOldIntrinsicRoot(reqProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(reqProtoRoot), name: "constructor", value: reqCtor, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "Request", value: reqCtor, attrs: .builtinMethod)

        // --- fetch (live streaming via URLSessionDataDelegate when using default session) ---
        func startFetchNetwork(
            _ vm: JSVM,
            reqBox: JSRequestBox,
            bodyData: Data?,
            handle: JSAsyncPromiseHandle
        ) throws {
            guard let nsURL = URL(string: reqBox.url), nsURL.scheme != nil else {
                throw VMError.jsException("TypeError: Failed to parse URL from \(reqBox.url)")
            }
            var urlReq = URLRequest(url: nsURL)
            urlReq.httpMethod = reqBox.method
            for (k, v) in reqBox.headers.entries {
                urlReq.setValue(v, forHTTPHeaderField: k)
            }
            if let bodyData {
                urlReq.httpBody = bodyData
            }
            let origURLStr = nsURL.absoluteString
            // On Apple platforms, use StreamingFetchDelegate (URLSessionDataDelegate) for live
            // incremental body streaming. On swift-corelibs-foundation (FoundationNetworking),
            // URLSessionDataDelegate's response completionHandler pauses/resumes libcurl's
            // multi-handle and can deadlock on chunked/keep-alive reuse, so use URLSession.shared's
            // completion-handler dataTask and expose Response.body as a ReadableStream over the data.
            #if canImport(FoundationNetworking)
            let completionSession: URLSession? = customSession ?? URLSession.shared
            #else
            let completionSession: URLSession? = customSession
            #endif
            if let completionSession {
                let task = completionSession.dataTask(with: urlReq) { data, response, error in
                    if let error {
                        handle.reject { vm in
                            try vm.makeError(name: "TypeError", message: "fetch failed: \(error.localizedDescription)")
                        }
                        return
                    }
                    let respData = data ?? Data()
                    let status: Int
                    let statusText: String
                    let finalURL: String
                    var hdrPairs: [(String, String)] = []
                    if let http = response as? HTTPURLResponse {
                        status = http.statusCode
                        statusText = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                        finalURL = http.url?.absoluteString ?? origURLStr
                        for (k, v) in http.allHeaderFields {
                            hdrPairs.append(("\(k)", "\(v)"))
                        }
                    } else {
                        status = 200
                        statusText = "OK"
                        finalURL = response?.url?.absoluteString ?? origURLStr
                    }
                    let redirected = finalURL != origURLStr
                    let finalPairs = hdrPairs
                    let isNullBody = (status == 204 || status == 205 || status == 304)
                    handle.resolve { vm in
                        let respHeaders = JSHeadersBox(entries: finalPairs)
                        let box = JSResponseBox(
                            body: respData,
                            hasBody: !isNullBody,
                            status: status,
                            statusText: statusText,
                            url: finalURL,
                            redirected: redirected,
                            type: "basic",
                            headers: respHeaders
                        )
                        let proto = vm.getOldIntrinsicRoot(respProtoRoot).asPtr!
                        return try vm.allocHostObject(box, shapeId: respShapeId, proto: proto)
                    }
                }
                task.resume()
            } else {
                // The loop of the VM that calls `fetch`: a forked VM uses this function too.
                let eventLoop = vm.ensureEventLoop()
                eventLoop.beginAsyncOp()
                let entry = StreamingFetchEntry(
                    eventLoop: eventLoop,
                    origURLStr: origURLStr,
                    headersHandle: handle,
                    respProtoRoot: respProtoRoot,
                    respShapeId: respShapeId,
                    hdrProtoRoot: hdrProtoRoot,
                    hdrShapeId: hdrShapeId
                )
                let task = StreamingFetchDelegate.sharedSession.dataTask(with: urlReq)
                StreamingFetchDelegate.sharedDelegate.register(task: task, entry: entry)
                task.resume()
            }
        }

        let fetchUploadOkFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let idNum = args[0].asNumber, let pending = PendingFetchUploads.take(Int(idNum)) else {
                return .undefined
            }
            do {
                let bytes = try vm.extractBufferSourceBytes(args[1])
                try pending.startNetwork(vm, pending.reqBox, Data(bytes), pending.handle)
            } catch {
                pending.handle.reject(error: error)
            }
            return .undefined
        }, name: "__ch_fetch_upload_ok", length: 2)
        let fetchUploadOkRoot = pinOldIntrinsicRoot(fetchUploadOkFn)

        let fetchUploadErrFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 1, let idNum = args[0].asNumber, let pending = PendingFetchUploads.take(Int(idNum)) else {
                return .undefined
            }
            let msg = args.count > 1 ? vm.toDisplayString(args[1]) : "Failed to read request body stream"
            pending.handle.reject { vm in
                try vm.makeError(name: "TypeError", message: msg)
            }
            return .undefined
        }, name: "__ch_fetch_upload_err", length: 2)
        let fetchUploadErrRoot = pinOldIntrinsicRoot(fetchUploadErrFn)

        let fetchFn = try registerNativeFunction({ vm, _, args in
            let (promise, handle) = try vm.ensureEventLoop().makeAsyncPromise(on: vm)
            let pMark = vm.pushTempRoot(promise)
            defer { vm.popTempRoots(to: pMark) }

            do {
                guard let first = args.first else {
                    throw VMError.jsException("TypeError: fetch requires at least 1 argument")
                }
                let parsed = try parseRequestArgs(vm, input: first, initVal: args.count > 1 ? args[1] : .undefined)
                if let stream = parsed.bodyStream {
                    let sIdx = vm.pushTempRoot(stream)
                    let collectFn = vm.getGlobal("__ch_stream_collect_bytes")
                    let bytesPromise = try vm.call(collectFn, thisVal: .undefined, args: [vm.tempRoot(at: sIdx)])
                    let bpIdx = vm.pushTempRoot(bytesPromise)
                    let uploadId = PendingFetchUploads.insert(PendingFetchUploadBox(
                        reqBox: parsed.box,
                        handle: handle,
                        startNetwork: startFetchNetwork
                    ))
                    let okBindArgs: [JSValue] = [.undefined, .number(Double(uploadId))]
                    let onOk = try okBindArgs.withUnsafeBufferPointer { buf in
                        try vm.bindFunction(vm.getOldIntrinsicRoot(fetchUploadOkRoot), args: buf)
                    }
                    let okIdx = vm.pushTempRoot(onOk)
                    let onErr = try okBindArgs.withUnsafeBufferPointer { buf in
                        try vm.bindFunction(vm.getOldIntrinsicRoot(fetchUploadErrRoot), args: buf)
                    }
                    let errIdx = vm.pushTempRoot(onErr)
                    let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: bpIdx), atomId: vm.internAtom("then"))
                    _ = try vm.call(thenFn, thisVal: vm.tempRoot(at: bpIdx), args: [vm.tempRoot(at: okIdx), vm.tempRoot(at: errIdx)])
                } else {
                    try startFetchNetwork(vm, reqBox: parsed.box, bodyData: parsed.box.body, handle: handle)
                }
            } catch {
                handle.reject(error: error)
            }
            return vm.tempRoot(at: pMark)
        }, name: "fetch", length: 1)
        let fetchPin = pinRoot(fetchFn)
        defer { unpinRoot(fetchPin) }
        try defineBuiltin(.object(globalObject), name: "fetch", value: getRoot(fetchPin), attrs: .builtinMethod)
    }
}
