import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// `Headers`, `Request`, `Response`, and `fetch`.

// MARK: - Swift state of the objects

final class JSHeadersBox {
    /// The names are in lower case. Only `set-cookie` can be in the list more than one time.
    var entries: [(name: String, value: String)] = [] {
        didSet { sorted = nil }
    }
    private var sorted: [(String, String)]?

    init(entries: [(String, String)] = []) {
        for (k, v) in entries {
            append(k, v)
        }
    }

    private static func normalized(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    func append(_ name: String, _ value: String) {
        let lower = name.lowercased()
        if lower != "set-cookie", let idx = entries.firstIndex(where: { $0.name == lower }) {
            entries[idx].value += ", \(Self.normalized(value))"
        } else {
            entries.append((lower, Self.normalized(value)))
        }
    }

    func set(_ name: String, _ value: String) {
        let lower = name.lowercased()
        guard let idx = entries.firstIndex(where: { $0.name == lower }) else {
            entries.append((lower, Self.normalized(value)))
            return
        }
        entries[idx].value = Self.normalized(value)
        if lower == "set-cookie" {
            let rest = entries[(idx + 1)...].filter { $0.name != lower }
            entries.replaceSubrange((idx + 1)..., with: rest)
        }
    }

    func get(_ name: String) -> String? {
        let lower = name.lowercased()
        let values = entries.filter { $0.name == lower }.map(\.value)
        return values.isEmpty ? nil : values.joined(separator: ", ")
    }

    func has(_ name: String) -> Bool {
        let lower = name.lowercased()
        return entries.contains(where: { $0.name == lower })
    }

    func delete(_ name: String) {
        let lower = name.lowercased()
        entries.removeAll(where: { $0.name == lower })
    }

    /// The entries in the order of their names, for the iterators.
    func sortedEntries() -> [(String, String)] {
        if let sorted { return sorted }
        let list = entries.enumerated().sorted { ($0.element.name, $0.offset) < ($1.element.name, $1.offset) }.map { ($0.element.name, $0.element.value) }
        sorted = list
        return list
    }

    func clone() -> JSHeadersBox {
        let copy = JSHeadersBox()
        copy.entries = entries
        return copy
    }
}

/// The common part of `Request` and `Response`.
private protocol EntityBox: AnyObject {
    static var className: String { get }
    var headers: JSHeadersBox { get }
    var bodyBytes: Data { get }
    var hasBody: Bool { get }
    var bodyUsed: Bool { get set }
    func clone() -> Self
}

private final class JSResponseBox: EntityBox {
    static let className = "Response"
    let status: Int
    let statusText: String
    let url: String
    let redirected: Bool
    let type: String
    let headers: JSHeadersBox
    let bodyBytes: Data
    let hasBody: Bool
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
        self.bodyBytes = body
        self.hasBody = hasBody
        self.status = status
        self.statusText = statusText
        self.url = url
        self.redirected = redirected
        self.type = type
        self.headers = headers
    }

    /// The response of the network, without its body.
    init(_ response: URLResponse?, body: Data, requestURL: String) {
        let http = response as? HTTPURLResponse
        status = http?.statusCode ?? 200
        statusText = http.map { HTTPURLResponse.localizedString(forStatusCode: $0.statusCode) } ?? "OK"
        url = response?.url?.absoluteString ?? requestURL
        redirected = url != requestURL
        type = "basic"
        headers = JSHeadersBox(entries: http?.allHeaderFields.map { ("\($0.key)", "\($0.value)") } ?? [])
        bodyBytes = body
        hasBody = ![204, 205, 304].contains(status)
    }

    var ok: Bool { status >= 200 && status <= 299 }

    func clone() -> JSResponseBox {
        JSResponseBox(
            body: bodyBytes, hasBody: hasBody, status: status, statusText: statusText, url: url, redirected: redirected, type: type,
            headers: headers.clone())
    }
}

private final class JSRequestBox: EntityBox {
    static let className = "Request"
    let url: String
    let method: String
    let headers: JSHeadersBox
    let body: Data?
    let hasBody: Bool
    var bodyUsed: Bool = false

    init(url: String, method: String, headers: JSHeadersBox, body: Data?, hasBody: Bool) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.hasBody = hasBody
    }

    var bodyBytes: Data { body ?? Data() }

    func clone() -> JSRequestBox { JSRequestBox(url: url, method: method, headers: headers.clone(), body: body, hasBody: hasBody) }
}

// MARK: - Calls of fetch

/// Values that a bound native function finds by a number.
private final class PendingTable<Value>: Sendable {
    private struct State {
        var nextId = 1
        var values: [Int: Value] = [:]
    }
    private let lock = ChamoisLock<State>(initialState: State())

    func insert(_ value: Value) -> Int {
        lock.withLock { s in
            defer { s.nextId += 1 }
            s.values[s.nextId] = value
            return s.nextId
        }
    }

    func take(_ id: Int) -> Value? { lock.withLock { $0.values.removeValue(forKey: id) } }
}

/// One call of `fetch`. Only the VM thread uses it, except for `handle`.
private final class FetchOperation: @unchecked Sendable {
    /// The calls that an abort can stop. The abort step of the signal is a function with the number of its call.
    static let waiting = PendingTable<FetchOperation>()
    /// The calls that read a stream for the body of the request.
    static let uploads = PendingTable<(operation: FetchOperation, request: JSRequestBox)>()

    let handle: JSAsyncPromiseHandle
    private let vmID: ObjectIdentifier
    private var signal: (id: Int, object: HostRoot, step: HostRoot)?
    /// The reason of an abort, for a response that is on its way to the promise.
    private var lateReason: HostRoot?
    private var hasResponse = false
    private(set) var isAborted = false
    var task: URLSessionTask?
    var entry: StreamingFetchEntry?

    init(vm: JSVM, handle: JSAsyncPromiseHandle) {
        self.handle = handle
        vmID = ObjectIdentifier(vm)
    }

    /// Stops the call at the abort of the signal at the temp root. `function` gets the number of the call and the reason.
    func follow(signalAt root: Int, on vm: JSVM, function: JSValue) throws {
        let id = Self.waiting.insert(self)
        let step = vm.pushTempRoot(try [.undefined, .number(Double(id))].withUnsafeBufferPointer { try vm.bindFunction(function, args: $0) })
        defer { vm.popTempRoots(to: step) }
        try vm.addAbortStep(vm.tempRoot(at: step), toSignalAt: root)
        signal = (id, vm.pinRoot(vm.tempRoot(at: root)), vm.pinRoot(vm.tempRoot(at: step)))
    }

    /// The end of the call: the signal does not keep it any more.
    func finish(on vm: JSVM) throws {
        guard let signal else { return }
        self.signal = nil
        _ = Self.waiting.take(signal.id)
        let object = vm.pushTempRoot(vm.getRoot(signal.object))
        defer { vm.popTempRoots(to: object) }
        let step = vm.getRoot(signal.step)
        vm.unpinRoot(signal.object)
        vm.unpinRoot(signal.step)
        try vm.removeAbortStep(step, fromSignalAt: object)
    }

    /// Call this before the promise gets its response. After an abort, it throws the reason.
    func willRespond(on vm: JSVM) throws {
        hasResponse = true
        guard let lateReason else { return }
        self.lateReason = nil
        let reason = vm.getRoot(lateReason)
        vm.unpinRoot(lateReason)
        throw vm.throwJSValue(reason)
    }

    func abort(on vm: JSVM, reasonAt reason: Int) throws {
        guard vmID == ObjectIdentifier(vm), !isAborted else { return }
        isAborted = true
        try finish(on: vm)
        if try !handle.reject(on: vm, with: vm.tempRoot(at: reason)), !hasResponse { lateReason = vm.pinRoot(vm.tempRoot(at: reason)) }
        try entry?.abort(on: vm, reasonAt: reason)
        task?.cancel()
    }
}

private final class StreamingFetchEntry: @unchecked Sendable {
    let lock = ChamoisLock<State>(initialState: State())
    let eventLoop: JSEventLoop
    let origURLStr: String
    let operation: FetchOperation
    let respProtoRoot: Int
    let respShapeId: UInt32
    let task: URLSessionDataTask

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
        eventLoop: JSEventLoop, origURLStr: String, operation: FetchOperation, respProtoRoot: Int, respShapeId: UInt32, task: URLSessionDataTask
    ) {
        self.eventLoop = eventLoop
        self.origURLStr = origURLStr
        self.operation = operation
        self.respProtoRoot = respProtoRoot
        self.respShapeId = respShapeId
        self.task = task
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

    /// Gives the reason of an abort to the stream of the response, when there is one. The stream gets no more data.
    func abort(on vm: JSVM, reasonAt reason: Int) throws {
        let errorRoot: HostRoot? = lock.withLock { s in
            s.cancelledByJS = true
            s.pendingChunks.removeAll()
            return s.rootsReady && !s.rootsUnpinned ? s.errorRoot : nil
        }
        if let errorRoot { _ = try vm.call(vm.getRoot(errorRoot), args: [vm.tempRoot(at: reason)]) }
    }
}

private final class StreamingFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let sharedDelegate = StreamingFetchDelegate()
    static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        return URLSession(configuration: cfg, delegate: sharedDelegate, delegateQueue: nil)
    }()

    private let entries = ChamoisLock<[Int: StreamingFetchEntry]>(initialState: [:])

    func register(_ entry: StreamingFetchEntry) {
        entries.withLock { $0[entry.task.taskIdentifier] = entry }
    }

    func cancel(taskId: Int) {
        if let entry = entries.withLock({ $0[taskId] }) {
            entry.lock.withLock { $0.cancelledByJS = true }
            entry.task.cancel()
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
        entry.operation.handle.resolve { vm in
            try entry.operation.willRespond(on: vm)
            let box = JSResponseBox(response, body: Data(), requestURL: entry.origURLStr)
            let proto = vm.getOldIntrinsicRoot(entry.respProtoRoot).asPtr!
            let respVal = try vm.allocHostObject(box, shapeId: entry.respShapeId, proto: proto)
            let respIdx = vm.pushTempRoot(respVal)
            defer { vm.popTempRoots(to: respIdx) }

            if box.hasBody {
                let taskId = dataTask.taskIdentifier
                // The first read of this global defines the classes of the streams.
                let createPush = vm.getGlobal("__ch_stream_create_push_task")
                let cancelFn = vm.getGlobal("__ch_fetch_cancel_task")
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
            entry.operation.handle.reject { vm in
                try vm.makeError(name: "TypeError", message: msg)
            }
            entry.eventLoop.postCompletion(work: { vm in try entry.operation.finish(on: vm) }, cleanup: nil)
            return
        }
        entry.eventLoop.postCompletion(
            work: { vm in
                try entry.operation.finish(on: vm)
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

// MARK: - Bodies

/// What a function of a body makes from the bytes.
private enum BodyResult: Int, CaseIterable {
    case text, json, arrayBuffer, bytes, blob, formData

    var name: String { "\(self)" }
}

extension JSVM {
    /// The names and values of `HeadersInit` or of the argument of `URLSearchParams`: an iterable of pairs, or an object.
    func webPairs(at root: Int, _ className: String) throws -> [(String, String)] {
        let mark = tempRootCount
        defer { popTempRoots(to: mark) }
        if let value = try listFromIterable(at: root) {
            let list = pushTempRoot(value)
            return try (0..<getArrayLikeLength(value)).map { i in
                let item = pushTempRoot(getIndexedElement(tempRoot(at: list), index: i))
                defer { popTempRoots(to: item) }
                guard let value = try listFromIterable(at: item), getArrayLikeLength(value) == 2 else {
                    throw try webError("TypeError", code: "ERR_INVALID_TUPLE", "\(className): Each pair must be an iterable [name, value] tuple")
                }
                let pair = pushTempRoot(value)
                let name = try toJSString(getIndexedElement(tempRoot(at: pair), index: 0))
                return (name, try toJSString(getIndexedElement(tempRoot(at: pair), index: 1)))
            }
        }
        guard let ptr = tempRoot(at: root).asPtr, !ptr.isNull else { return [] }
        syncFromC()
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return [] }
        return try shapes.orderedEntries(of: hdr.extra, enumerableOnly: true).compactMap { atomId, _ in
            let name = atomName(atomId)
            if name.hasPrefix(JSVM.symPrefix) || name.hasPrefix(JSVM.privPrefix) || name.hasPrefix(JSVM.internalPrefix) { return nil }
            return (name, try toJSString(try getPropertyThrowing(tempRoot(at: root), atomId: atomId)))
        }
    }

    func parseHeadersInit(_ initVal: JSValue) throws -> JSHeadersBox {
        if initVal.isUndefined || initVal.isNull { return JSHeadersBox() }
        if let existing = unwrapHostObject(initVal, as: JSHeadersBox.self) { return existing.clone() }
        guard initVal.isObject || initVal.isClosure else {
            throw VMError.jsException("TypeError: Headers init must be an object or array")
        }
        let mark = pushTempRoot(initVal)
        defer { popTempRoots(to: mark) }
        return JSHeadersBox(entries: try webPairs(at: mark, "Headers constructor"))
    }

    /// The bytes and the default content type of a value for a body. A stream is not a value for this function.
    fileprivate func extractBodyData(_ val: JSValue) throws -> (data: Data, defaultContentType: String?) {
        if let blob = blobContents(val) { return (blob.bytes, blob.type.isEmpty ? nil : blob.type) }
        if let entries = formDataEntries(val) {
            let boundary = MultipartFormData.makeBoundary()
            return (MultipartFormData.encode(entries, boundary: boundary), "multipart/form-data; boundary=\(boundary)")
        }
        if let sp = unwrapHostObject(val, as: JSURLSearchParamsBox.self) {
            return (Data(sp.serialized().utf8), "application/x-www-form-urlencoded;charset=UTF-8")
        }
        if isBufferSource(val) { return (Data(try extractBufferSourceBytes(val)), nil) }
        return (Data((try toJSString(val)).utf8), "text/plain;charset=UTF-8")
    }

    fileprivate func bodyValue(_ result: BodyResult, _ data: Data, contentType: String) throws -> JSValue {
        switch result {
        case .text: return try allocStringDecodingUTF8(data)
        case .json:
            let text = pushTempRoot(try allocStringDecodingUTF8(data))
            defer { popTempRoots(to: text) }
            let json = getGlobal("JSON")
            return try call(getProperty(json, atomId: internAtom("parse")), thisVal: json, args: [tempRoot(at: text)])
        case .arrayBuffer: return try data.withUnsafeBytes { try allocArrayBuffer(copying: $0.bindMemory(to: UInt8.self)) }
        case .bytes: return try data.withUnsafeBytes { try allocTypedArray(copying: $0.bindMemory(to: UInt8.self)).typedArray }
        case .blob: return try data.withUnsafeBytes { try makeBlob($0.bindMemory(to: UInt8.self), type: contentType) }
        case .formData:
            switch contentType.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces).lowercased() {
            case "multipart/form-data":
                guard let boundary = MultipartFormData.boundary(ofContentType: contentType),
                      let entries = MultipartFormData.decode(data, boundary: boundary) else {
                    throw VMError.jsException("TypeError: Failed to parse body as FormData.")
                }
                return try makeFormData(entries)
            case "application/x-www-form-urlencoded":
                return try makeFormData(JSURLSearchParamsBox.parseQuery(String(decoding: data, as: UTF8.self)).map {
                    FormDataEntry(name: $0.0, value: Data($0.1.utf8), file: nil)
                })
            default:
                throw VMError.jsException(
                    "TypeError: Content-Type was not one of \"multipart/form-data\" or \"application/x-www-form-urlencoded\".")
            }
        }
    }

    /// The text of UTF-8 bytes without a byte order mark.
    func allocStringDecodingUTF8(_ data: Data) throws -> JSValue {
        let bytes = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        return try allocStringFromUTF8([UInt8](bytes))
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

    // MARK: - Classes

    /// A class whose objects have a Swift object. The closures of its functions can keep it.
    private struct HostClass<Box: AnyObject> {
        let name: String
        let prototypeRoot: Int
        let shapeId: UInt32

        /// The Swift object of the object at the temp root. A wrong object throws.
        func box(_ vm: JSVM, _ object: Int, _ member: String) throws -> Box {
            guard let box = vm.unwrapHostObject(vm.tempRoot(at: object), as: Box.self) else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_THIS", "\(name).prototype.\(member) called on incompatible receiver")
            }
            return box
        }

        func make(_ vm: JSVM, _ box: Box) throws -> JSValue {
            try vm.allocHostObject(box, shapeId: shapeId, proto: vm.getOldIntrinsicRoot(prototypeRoot).asPtr!)
        }

        func define(_ vm: JSVM, method: String, length: Int = 0, _ body: @escaping (JSVM, Int, Box, UnsafeBufferPointer<JSValue>) throws -> JSValue) throws {
            let function = try vm.registerNativeFunction({ vm, this, arguments in
                let object = vm.pushTempRoot(this)
                defer { vm.popTempRoots(to: object) }
                return try body(vm, object, box(vm, object, method), arguments)
            }, name: method, length: length)
            try vm.defineBuiltin(vm.getOldIntrinsicRoot(prototypeRoot), name: method, value: function, attrs: .builtinMethod)
        }

        func define(_ vm: JSVM, getter: String, _ body: @escaping (JSVM, Int, Box) throws -> JSValue) throws {
            try vm.defineAccessor(on: vm.getOldIntrinsicRoot(prototypeRoot).asPtr!, name: getter, getter: { vm, this, _ in
                let object = vm.pushTempRoot(this)
                defer { vm.popTempRoots(to: object) }
                return try body(vm, object, box(vm, object, getter))
            }, setter: nil)
        }

        /// Defines the constructor, its global, and the tag. Returns the root of the constructor.
        func defineConstructor(_ vm: JSVM, length: Int, _ body: @escaping NativeFunction) throws -> HostRoot {
            let function = try vm.registerNativeFunction(
                body, name: name, length: length, isConstructor: true, prototype: vm.getOldIntrinsicRoot(prototypeRoot).asPtr!)
            let root = vm.pinRoot(function)
            try vm.defineBuiltin(vm.getOldIntrinsicRoot(prototypeRoot), name: "constructor", value: function, attrs: .builtinMethod)
            try vm.defineWebTag(name, on: vm.getOldIntrinsicRoot(prototypeRoot))
            try vm.defineBuiltin(.object(vm.globalObject), name: name, value: vm.getRoot(root), attrs: .builtinMethod)
            return root
        }
    }

    private func makeHostClass<Box: AnyObject>(_ name: String, _ box: Box.Type) throws -> HostClass<Box> {
        let prototype = try allocObjectCell(inlineCap: 20, proto: objectProto, oldGen: true)
        return HostClass(name: name, prototypeRoot: pinOldIntrinsicRoot(.object(prototype)), shapeId: makeUniqueWebShape(tag: name))
    }

    private func defineHeadersClass() throws -> HostClass<JSHeadersBox> {
        let headers = try makeHostClass("Headers", JSHeadersBox.self)

        /// The name and the value of a call. Each conversion can run script code.
        func strings(_ vm: JSVM, _ arguments: UnsafeBufferPointer<JSValue>, _ count: Int, _ method: String) throws -> [String] {
            guard arguments.count >= count else {
                throw VMError.jsException("TypeError: Headers.\(method) requires \(count) argument\(count == 1 ? "" : "s")")
            }
            let roots = arguments.prefix(count).map { vm.pushTempRoot($0) }
            defer { vm.popTempRoots(to: roots[0]) }
            return try roots.map { try vm.toJSString(vm.tempRoot(at: $0)) }
        }
        try headers.define(self, method: "append", length: 2) { vm, _, box, arguments in
            let values = try strings(vm, arguments, 2, "append")
            box.append(values[0], values[1])
            return .undefined
        }
        try headers.define(self, method: "set", length: 2) { vm, _, box, arguments in
            let values = try strings(vm, arguments, 2, "set")
            box.set(values[0], values[1])
            return .undefined
        }
        try headers.define(self, method: "get", length: 1) { vm, _, box, arguments in
            try box.get(strings(vm, arguments, 1, "get")[0]).map { try vm.allocString($0) } ?? .null
        }
        try headers.define(self, method: "has", length: 1) { vm, _, box, arguments in
            .bool(box.has(try strings(vm, arguments, 1, "has")[0]))
        }
        try headers.define(self, method: "delete", length: 1) { vm, _, box, arguments in
            box.delete(try strings(vm, arguments, 1, "delete")[0])
            return .undefined
        }
        try headers.define(self, method: "getSetCookie") { vm, _, box, _ in
            let list = vm.pushTempRoot(try vm.allocSVArray(capacity: 0))
            defer { vm.popTempRoots(to: list) }
            for entry in box.entries where entry.name == "set-cookie" {
                let value = try vm.allocString(entry.value)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: list), element: value)
            }
            return vm.tempRoot(at: list)
        }
        try definePairIteration(on: getOldIntrinsicRoot(headers.prototypeRoot).asPtr!, name: "Headers") { vm, source, index, key, value in
            let entries = try headers.box(vm, source, "entries").sortedEntries()
            guard index < entries.count else { return false }
            vm.setTempRoot(at: key, to: try vm.allocString(entries[index].0))
            vm.setTempRoot(at: value, to: try vm.allocString(entries[index].1))
            return true
        }
        unpinRoot(try headers.defineConstructor(self, length: 0) { vm, _, args in
            try headers.make(vm, vm.parseHeadersInit(args.first ?? .undefined))
        })
        return headers
    }

    /// Defines the members that `Request` and `Response` have in common: `headers`, the body, and `clone`.
    private func defineBodyMembers<Box: EntityBox>(_ entity: HostClass<Box>, _ headers: HostClass<JSHeadersBox>, copy: @escaping (JSVM, _ from: Int, _ to: Int) throws -> Void) throws {
        // One Swift object has one JavaScript object, so each read gives the same headers.
        try entity.define(self, getter: "headers") { vm, _, box in try headers.make(vm, box.headers) }
        func isUsed(_ vm: JSVM, _ object: Int, _ box: Box) throws -> Bool {
            if box.bodyUsed { return true }
            guard let stream = try vm.getBodyStream(for: vm.tempRoot(at: object)) else { return false }
            return try vm.isBodyStreamUsed(stream)
        }
        try entity.define(self, getter: "bodyUsed") { vm, object, box in .bool(try isUsed(vm, object, box)) }
        try entity.define(self, getter: "body") { vm, object, box in
            if !box.hasBody { return .null }
            if let existing = try vm.getBodyStream(for: vm.tempRoot(at: object)) { return existing }
            let stream = vm.pushTempRoot(try vm.makeStreamFromData(box.bodyBytes))
            defer { vm.popTempRoots(to: stream) }
            try vm.attachBodyStream(for: vm.tempRoot(at: object), stream: vm.tempRoot(at: stream))
            return vm.tempRoot(at: stream)
        }

        // The last step for a body from a stream: a result, the content type, and the bytes.
        let convert = pinOldIntrinsicRoot(try registerNativeFunction({ vm, _, arguments in
            let bytes = Data(try vm.extractBufferSourceBytes(arguments[2]))
            return try vm.bodyValue(BodyResult(rawValue: Int(arguments[0].asNumber!))!, bytes, contentType: vm.readString(arguments[1]) ?? "")
        }, name: "", length: 3))
        for result in BodyResult.allCases {
            let function = try registerNativeFunction({ vm, this, _ in
                let object = vm.pushTempRoot(this)
                defer { vm.popTempRoots(to: object) }
                let promise = vm.pushTempRoot(try vm.createIntrinsicPromise())
                do {
                    let box = try entity.box(vm, object, result.name)
                    guard try !isUsed(vm, object, box) else { throw VMError.jsException("TypeError: Body has already been consumed") }
                    let type = box.headers.get("content-type") ?? ""
                    box.bodyUsed = box.hasBody
                    if let stream = try vm.getBodyStream(for: vm.tempRoot(at: object)).map({ vm.pushTempRoot($0) }) {
                        let bytes = vm.pushTempRoot(try vm.call(vm.getGlobal("__ch_stream_collect_bytes"), args: [vm.tempRoot(at: stream)]))
                        let typeText = vm.pushTempRoot(try vm.allocString(type))
                        let step = try [.undefined, .number(Double(result.rawValue)), vm.tempRoot(at: typeText)].withUnsafeBufferPointer {
                            try vm.bindFunction(vm.getOldIntrinsicRoot(convert), args: $0)
                        }
                        let stepRoot = vm.pushTempRoot(step)
                        let then = try vm.getPropertyThrowing(vm.tempRoot(at: bytes), atomId: vm.internAtom("then"))
                        return try vm.call(then, thisVal: vm.tempRoot(at: bytes), args: [vm.tempRoot(at: stepRoot)])
                    }
                    let value = try vm.bodyValue(result, box.hasBody ? box.bodyBytes : Data(), contentType: type)
                    try vm.settleIntrinsicPromise(vm.tempRoot(at: promise), fulfilled: true, value: value)
                } catch VMError.jsException(let message) {
                    let error = try vm.takePendingExceptionValue() ?? vm.makeErrorFromExceptionMessage(message)
                    try vm.settleIntrinsicPromise(vm.tempRoot(at: promise), fulfilled: false, value: error)
                }
                return vm.tempRoot(at: promise)
            }, name: result.name, length: 0)
            try defineBuiltin(getOldIntrinsicRoot(entity.prototypeRoot), name: result.name, value: function, attrs: .builtinMethod)
        }

        try entity.define(self, method: "clone") { vm, object, box, _ in
            guard try !isUsed(vm, object, box) else { throw VMError.jsException("TypeError: \(Box.className) body is already used") }
            let result = vm.pushTempRoot(try entity.make(vm, box.clone()))
            defer { vm.popTempRoots(to: result) }
            try copy(vm, object, result)
            if let value = try vm.getBodyStream(for: vm.tempRoot(at: object)) {
                let stream = vm.pushTempRoot(value)
                let tee = try vm.getPropertyThrowing(vm.tempRoot(at: stream), atomId: vm.internAtom("tee"))
                let pair = vm.pushTempRoot(try vm.call(tee, thisVal: vm.tempRoot(at: stream), args: []))
                try vm.attachBodyStream(for: vm.tempRoot(at: object), stream: vm.getIndexedElement(vm.tempRoot(at: pair), index: 0))
                try vm.attachBodyStream(for: vm.tempRoot(at: result), stream: vm.getIndexedElement(vm.tempRoot(at: pair), index: 1))
            }
            return vm.tempRoot(at: result)
        }
    }

    /// The members `status`, `statusText`, and `headers` of the options of a response.
    private func responseOptions(_ options: Int) throws -> (status: Int, statusText: String, headers: JSHeadersBox) {
        var status = 200
        let statusValue = try dictionaryMember(options, "status")
        if !statusValue.isUndefined {
            let number = try toNumberThrowing(statusValue)
            guard number >= 200, number < 600 else {
                throw VMError.jsException("RangeError: Response status (\(toDisplayString(.number(number)))) is outside the [200, 599] range")
            }
            status = Int(number)
        }
        let text = try dictionaryMember(options, "statusText")
        let statusText = text.isUndefined ? "" : try toJSString(text)
        return (status, statusText, try parseHeadersInit(try dictionaryMember(options, "headers")))
    }

    private func defineResponseClass(_ headers: HostClass<JSHeadersBox>) throws -> HostClass<JSResponseBox> {
        let response = try makeHostClass("Response", JSResponseBox.self)
        try response.define(self, getter: "status") { _, _, box in .number(Double(box.status)) }
        try response.define(self, getter: "statusText") { vm, _, box in try vm.allocString(box.statusText) }
        try response.define(self, getter: "ok") { _, _, box in .bool(box.ok) }
        try response.define(self, getter: "url") { vm, _, box in try vm.allocString(box.url) }
        try response.define(self, getter: "redirected") { _, _, box in .bool(box.redirected) }
        try response.define(self, getter: "type") { vm, _, box in try vm.allocString(box.type) }
        try defineBodyMembers(response, headers) { _, _, _ in }

        let constructor = try response.defineConstructor(self, length: 0) { vm, _, args in
            let body = vm.pushTempRoot(args.first ?? .undefined)
            let options = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: body) }
            let isStream = try vm.isReadableStreamValue(vm.tempRoot(at: body))
            let hasBody = !vm.tempRoot(at: body).isUndefined && !vm.tempRoot(at: body).isNull
            let (data, type) = isStream || !hasBody ? (Data(), nil) : try vm.extractBodyData(vm.tempRoot(at: body))
            let (status, statusText, headers) = try vm.responseOptions(options)
            if let type, !headers.has("content-type") { headers.set("content-type", type) }
            let box = JSResponseBox(body: data, hasBody: hasBody, status: status, statusText: statusText, headers: headers)
            let object = vm.pushTempRoot(try response.make(vm, box))
            if isStream { try vm.attachBodyStream(for: vm.tempRoot(at: object), stream: vm.tempRoot(at: body)) }
            return vm.tempRoot(at: object)
        }
        defer { unpinRoot(constructor) }
        func defineStatic(_ name: String, length: Int, _ body: @escaping (JSVM, Int, Int) throws -> JSValue) throws {
            let function = try registerNativeFunction({ vm, _, args in
                let first = vm.pushTempRoot(args.first ?? .undefined)
                defer { vm.popTempRoots(to: first) }
                return try body(vm, first, vm.pushTempRoot(args.count > 1 ? args[1] : .undefined))
            }, name: name, length: length)
            try defineBuiltin(getRoot(constructor), name: name, value: function, attrs: .builtinMethod)
        }
        try defineStatic("json", length: 1) { vm, data, options in
            let json = vm.getGlobal("JSON")
            let text = try vm.call(vm.getProperty(json, atomId: vm.internAtom("stringify")), thisVal: json, args: [vm.tempRoot(at: data)])
            guard text.isString else { throw VMError.jsException("TypeError: Value is not JSON serializable") }
            let bytes = Data((try vm.toJSString(text)).utf8)
            let (status, statusText, headers) = try vm.responseOptions(options)
            if !headers.has("content-type") { headers.set("content-type", "application/json") }
            return try response.make(vm, JSResponseBox(body: bytes, status: status, statusText: statusText, headers: headers))
        }
        try defineStatic("redirect", length: 1) { vm, url, statusArgument in
            guard !vm.tempRoot(at: url).isUndefined else { throw VMError.jsException("TypeError: Response.redirect requires a URL argument") }
            let text = try vm.toJSString(vm.tempRoot(at: url))
            let status = vm.tempRoot(at: statusArgument).isUndefined ? 302 : try vm.toNumberThrowing(vm.tempRoot(at: statusArgument))
            guard [301, 302, 303, 307, 308].contains(status) else {
                throw VMError.jsException("RangeError: Invalid redirect status code: \(vm.toDisplayString(.number(status)))")
            }
            return try response.make(vm, JSResponseBox(hasBody: false, status: Int(status), headers: JSHeadersBox(entries: [("location", text)])))
        }
        try defineStatic("error", length: 0) { vm, _, _ in try response.make(vm, JSResponseBox(hasBody: false, status: 0, type: "error")) }
        return response
    }

    // MARK: - Request

    /// The hidden property of a request with the signal of its options
    private static let requestSignalName = "\(internalPrefix)web_request_signal"

    /// The parts of a request: the first argument of `new Request` and `fetch`, and the options. The values must be roots
    /// before the next allocation.
    private func parseRequest(_ input: Int, _ options: Int) throws -> (box: JSRequestBox, stream: JSValue?, signal: JSValue?) {
        let mark = tempRootCount
        defer { popTempRoots(to: mark) }
        let stream = pushTempRoot(.undefined), signal = pushTempRoot(.undefined)
        var url = "", method = "GET", headers = JSHeadersBox(), body: Data?, hasBody = false
        if let request = unwrapHostObject(tempRoot(at: input), as: JSRequestBox.self) {
            (url, method, headers, body, hasBody) = (request.url, request.method, request.headers.clone(), request.body, request.hasBody)
            setTempRoot(at: stream, to: try getBodyStream(for: tempRoot(at: input)) ?? .undefined)
            setTempRoot(at: signal, to: internalProperty(tempRoot(at: input), atom: internAtom(JSVM.requestSignalName)) ?? .undefined)
        } else if let object = unwrapHostObject(tempRoot(at: input), as: JSURLBox.self) {
            url = object.href
        } else {
            url = try toJSString(tempRoot(at: input))
        }

        let methodValue = try dictionaryMember(options, "method")
        if !methodValue.isUndefined { method = try toJSString(methodValue).uppercased() }
        let headersValue = try dictionaryMember(options, "headers")
        if !headersValue.isUndefined, !headersValue.isNull { headers = try parseHeadersInit(headersValue) }
        let bodyValue = try dictionaryMember(options, "body")
        if !bodyValue.isUndefined, !bodyValue.isNull {
            let value = pushTempRoot(bodyValue)
            let isStream = try isReadableStreamValue(tempRoot(at: value))
            setTempRoot(at: stream, to: isStream ? tempRoot(at: value) : .undefined)
            hasBody = true
            body = nil
            if !isStream {
                let (data, type) = try extractBodyData(tempRoot(at: value))
                body = data
                if let type, !headers.has("content-type") { headers.set("content-type", type) }
            }
        }
        let signalValue = try dictionaryMember(options, "signal")
        if !signalValue.isUndefined {
            guard signalValue.isNull || isWebObject(signalValue, .abortSignal) else {
                throw VMError.jsException("TypeError: RequestInit: Expected signal to be an instance of AbortSignal.")
            }
            setTempRoot(at: signal, to: signalValue.isNull ? .undefined : signalValue)
        }
        func value(_ root: Int) -> JSValue? { tempRoot(at: root).isUndefined ? nil : tempRoot(at: root) }
        return (JSRequestBox(url: url, method: method, headers: headers, body: body, hasBody: hasBody), value(stream), value(signal))
    }

    private func defineRequestClass(_ headers: HostClass<JSHeadersBox>) throws {
        let request = try makeHostClass("Request", JSRequestBox.self)
        let signalAtom = internAtom(JSVM.requestSignalName), ownSignalAtom = internAtom("\(JSVM.internalPrefix)web_signal")
        try request.define(self, getter: "url") { vm, _, box in try vm.allocString(box.url) }
        try request.define(self, getter: "method") { vm, _, box in try vm.allocString(box.method) }
        // The signal of a request is an object of its own, which follows the signal of the options.
        try request.define(self, getter: "signal") { vm, object, _ in
            if let signal = vm.internalProperty(vm.tempRoot(at: object), atom: ownSignalAtom) { return signal }
            let source = vm.internalProperty(vm.tempRoot(at: object), atom: signalAtom).map { vm.pushTempRoot($0) }
            let signal = vm.pushTempRoot(try vm.makeAbortSignal(following: source))
            defer { vm.popTempRoots(to: source ?? signal) }
            try vm.setProperty(vm.tempRoot(at: object), atomId: ownSignalAtom, value: vm.tempRoot(at: signal))
            return vm.tempRoot(at: signal)
        }
        try defineBodyMembers(request, headers) { vm, from, to in
            guard let signal = vm.internalProperty(vm.tempRoot(at: from), atom: signalAtom) else { return }
            try vm.setProperty(vm.tempRoot(at: to), atomId: signalAtom, value: signal)
        }
        unpinRoot(try request.defineConstructor(self, length: 1) { vm, _, args in
            guard let first = args.first else { throw VMError.jsException("TypeError: Request constructor requires at least 1 argument") }
            let input = vm.pushTempRoot(first)
            defer { vm.popTempRoots(to: input) }
            let parsed = try vm.parseRequest(input, vm.pushTempRoot(args.count > 1 ? args[1] : .undefined))
            let stream = parsed.stream.map { vm.pushTempRoot($0) }, signal = parsed.signal.map { vm.pushTempRoot($0) }
            let object = vm.pushTempRoot(try request.make(vm, parsed.box))
            if let stream { try vm.attachBodyStream(for: vm.tempRoot(at: object), stream: vm.tempRoot(at: stream)) }
            if let signal { try vm.setProperty(vm.tempRoot(at: object), atomId: signalAtom, value: vm.tempRoot(at: signal)) }
            return vm.tempRoot(at: object)
        })
    }

    // MARK: - fetch

    /// Starts the task of `fetch`. The body of the request is complete.
    private func startFetch(
        _ request: JSRequestBox, body: Data?, _ operation: FetchOperation, _ response: HostClass<JSResponseBox>
    ) throws {
        guard let nsURL = URL(string: request.url), nsURL.scheme != nil else {
            throw VMError.jsException("TypeError: Failed to parse URL from \(request.url)")
        }
        var urlReq = URLRequest(url: nsURL)
        urlReq.httpMethod = request.method
        for (k, v) in request.headers.entries {
            urlReq.setValue(v, forHTTPHeaderField: k)
        }
        urlReq.httpBody = body
        let origURLStr = nsURL.absoluteString
        // On Apple platforms, use StreamingFetchDelegate (URLSessionDataDelegate) for live
        // incremental body streaming. On swift-corelibs-foundation (FoundationNetworking),
        // URLSessionDataDelegate's response completionHandler pauses/resumes libcurl's
        // multi-handle and can deadlock on chunked/keep-alive reuse, so use URLSession.shared's
        // completion-handler dataTask and expose Response.body as a ReadableStream over the data.
        #if canImport(FoundationNetworking)
        let completionSession: URLSession? = webFetchSession as? URLSession ?? URLSession.shared
        #else
        let completionSession = webFetchSession as? URLSession
        #endif
        if let completionSession {
            let task = completionSession.dataTask(with: urlReq) { data, urlResponse, error in
                if let error {
                    operation.handle.reject { vm in
                        try operation.finish(on: vm)
                        return try vm.makeError(name: "TypeError", message: "fetch failed: \(error.localizedDescription)")
                    }
                    return
                }
                operation.handle.resolve { vm in
                    try operation.finish(on: vm)
                    try operation.willRespond(on: vm)
                    return try response.make(vm, JSResponseBox(urlResponse, body: data ?? Data(), requestURL: origURLStr))
                }
            }
            operation.task = task
            task.resume()
        } else {
            // The loop of the VM that calls `fetch`: a forked VM uses this function too.
            let eventLoop = ensureEventLoop()
            eventLoop.beginAsyncOp()
            let entry = StreamingFetchEntry(
                eventLoop: eventLoop, origURLStr: origURLStr, operation: operation, respProtoRoot: response.prototypeRoot,
                respShapeId: response.shapeId, task: StreamingFetchDelegate.sharedSession.dataTask(with: urlReq))
            StreamingFetchDelegate.sharedDelegate.register(entry)
            operation.entry = entry
            operation.task = entry.task
            entry.task.resume()
        }
    }

    private func defineFetchFunction(_ response: HostClass<JSResponseBox>) throws {
        func helper(_ body: @escaping (JSVM, Int, Int) throws -> Void) throws -> Int {
            pinOldIntrinsicRoot(try registerNativeFunction({ vm, _, args in
                guard let id = args.first?.asNumber else { return .undefined }
                let value = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
                defer { vm.popTempRoots(to: value) }
                try body(vm, Int(id), value)
                return .undefined
            }, name: "", length: 2))
        }
        let abort = try helper { vm, id, reason in try FetchOperation.waiting.take(id)?.abort(on: vm, reasonAt: reason) }
        let uploadDone = try helper { vm, id, bytes in
            guard let (operation, request) = FetchOperation.uploads.take(id), !operation.isAborted else { return }
            do {
                try vm.startFetch(request, body: Data(try vm.extractBufferSourceBytes(vm.tempRoot(at: bytes))), operation, response)
            } catch {
                operation.handle.reject(error: error)
                try operation.finish(on: vm)
            }
        }
        let uploadFailed = try helper { vm, id, reason in
            guard let (operation, _) = FetchOperation.uploads.take(id), !operation.isAborted else { return }
            let message = vm.toDisplayString(vm.tempRoot(at: reason))
            operation.handle.reject { try $0.makeError(name: "TypeError", message: message) }
            try operation.finish(on: vm)
        }

        let fetch = try registerNativeFunction({ vm, _, args in
            let input = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: input) }
            let options = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let (promiseValue, handle) = try vm.ensureEventLoop().makeAsyncPromise(on: vm)
            let promise = vm.pushTempRoot(promiseValue)
            let operation = FetchOperation(vm: vm, handle: handle)
            do {
                guard !args.isEmpty else { throw VMError.jsException("TypeError: fetch requires at least 1 argument") }
                let parsed = try vm.parseRequest(input, options)
                let stream = parsed.stream.map { vm.pushTempRoot($0) }
                if let signal = parsed.signal.map({ vm.pushTempRoot($0) }) {
                    if let reason = try vm.abortReason(ofSignalAt: signal) {
                        try handle.reject(on: vm, with: reason)
                        return vm.tempRoot(at: promise)
                    }
                    try operation.follow(signalAt: signal, on: vm, function: vm.getOldIntrinsicRoot(abort))
                }
                guard let stream else {
                    try vm.startFetch(parsed.box, body: parsed.box.body, operation, response)
                    return vm.tempRoot(at: promise)
                }
                let bytes = vm.pushTempRoot(try vm.call(vm.getGlobal("__ch_stream_collect_bytes"), args: [vm.tempRoot(at: stream)]))
                let bound = [JSValue.undefined, .number(Double(FetchOperation.uploads.insert((operation, parsed.box))))]
                let done = vm.pushTempRoot(try bound.withUnsafeBufferPointer { try vm.bindFunction(vm.getOldIntrinsicRoot(uploadDone), args: $0) })
                let failed = vm.pushTempRoot(try bound.withUnsafeBufferPointer { try vm.bindFunction(vm.getOldIntrinsicRoot(uploadFailed), args: $0) })
                let then = try vm.getPropertyThrowing(vm.tempRoot(at: bytes), atomId: vm.internAtom("then"))
                _ = try vm.call(then, thisVal: vm.tempRoot(at: bytes), args: [vm.tempRoot(at: done), vm.tempRoot(at: failed)])
            } catch {
                handle.reject(error: error)
                try operation.finish(on: vm)
            }
            return vm.tempRoot(at: promise)
        }, name: "fetch", length: 1)
        try defineBuiltin(.object(globalObject), name: "fetch", value: fetch, attrs: .builtinMethod)
    }

    func installFetchGlobals(session: URLSession?) throws {
        if let session { webFetchSession = session }
        try defineLazyGlobals(["fetch", "Headers", "Request", "Response", "__ch_fetch_cancel_task"], key: "chamois.lazy.web.fetch") {
            try $0.defineFetchClasses()
        }
    }

    private func defineFetchClasses() throws {
        // Internal streaming fetch cancel trampoline (registered once per VM; snapshot-safe).
        let cancelTaskFn = try registerNativeFunction({ _, _, args in
            if let first = args.first, let id = first.asNumber {
                StreamingFetchDelegate.sharedDelegate.cancel(taskId: Int(id))
            }
            return .undefined
        }, name: "__ch_fetch_cancel_task", length: 1)
        try defineBuiltin(.object(globalObject), name: "__ch_fetch_cancel_task", value: cancelTaskFn, attrs: .builtinMethod)
        let headers = try defineHeadersClass()
        let response = try defineResponseClass(headers)
        try defineRequestClass(headers)
        try defineFetchFunction(response)
    }
}

// MARK: - Text of the objects

// @ref LLP 0007#text-of-values -- the VM does not know these classes
extension JSHeadersBox: InspectableHostObject {
    var inspectedHostObject: InspectedHostObject { .headers(entries) }
}

extension JSResponseBox: InspectableHostObject {
    var inspectedHostObject: InspectedHostObject { .response }
}

extension JSRequestBox: InspectableHostObject {
    var inspectedHostObject: InspectedHostObject { .request }
}
