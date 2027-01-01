// @ref LLP 0006#program-start -- Apple loads Foundation lazily via AppleFetch.m; Android uses java.net.HttpURLConnection via JNI
import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
#if !canImport(Darwin) && !os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#endif

struct HTTPRequest: Sendable {
    /// The URL as `WebURL.href` writes it.
    let url: String
    let method: String
    let headers: [(String, String)]
    let body: [UInt8]?
}

/// The start of a response.
struct HTTPResponseHead: Sendable {
    /// 0 for a response that is not from an HTTP server.
    let status: Int
    /// The URL after all redirects.
    let url: String?
    let headers: [(String, String)]

    /// The text that HTTP defines for a status. The platform does not give the text of the server.
    static func reason(_ status: Int) -> String {
        let reasons = [
            100: "Continue", 101: "Switching Protocols", 102: "Processing", 103: "Early Hints",
            200: "OK", 201: "Created", 202: "Accepted", 203: "Non-Authoritative Information", 204: "No Content", 205: "Reset Content",
            206: "Partial Content", 207: "Multi-Status", 208: "Already Reported", 226: "IM Used",
            300: "Multiple Choices", 301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified", 305: "Use Proxy",
            307: "Temporary Redirect", 308: "Permanent Redirect",
            400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
            406: "Not Acceptable", 407: "Proxy Authentication Required", 408: "Request Timeout", 409: "Conflict", 410: "Gone",
            411: "Length Required", 412: "Precondition Failed", 413: "Payload Too Large", 414: "URI Too Long", 415: "Unsupported Media Type",
            416: "Range Not Satisfiable", 417: "Expectation Failed", 418: "I'm a Teapot", 421: "Misdirected Request",
            422: "Unprocessable Entity", 423: "Locked", 424: "Failed Dependency", 425: "Too Early", 426: "Upgrade Required",
            428: "Precondition Required", 429: "Too Many Requests", 431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
            500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable", 504: "Gateway Timeout",
            505: "HTTP Version Not Supported", 506: "Variant Also Negotiates", 507: "Insufficient Storage", 508: "Loop Detected",
            509: "Bandwidth Limit Exceeded", 510: "Not Extended", 511: "Network Authentication Required",
        ]
        return reasons[status] ?? ""
    }
}

/// A request that runs.
final class HTTPTask: Sendable {
    #if canImport(Darwin)
    private nonisolated(unsafe) let handle: UnsafeMutableRawPointer
    fileprivate init(_ handle: UnsafeMutableRawPointer) { self.handle = handle }
    deinit { ch_apple_release(handle) }

    func cancel() { ch_http_cancel(handle) }
    #elseif os(Android)
    private nonisolated(unsafe) let handle: UnsafeMutableRawPointer
    fileprivate init(_ handle: UnsafeMutableRawPointer) { self.handle = handle }
    deinit { ch_android_release(handle) }

    func cancel() { ch_android_http_cancel(handle) }

    private final class AndroidHTTPHandlers: @unchecked Sendable {
        let onResponse: @Sendable (HTTPResponseHead) -> Void
        let onData: @Sendable ([UInt8]) -> Void
        let onEnd: @Sendable (String?) -> Void
        init(
            onResponse: @escaping @Sendable (HTTPResponseHead) -> Void,
            onData: @escaping @Sendable ([UInt8]) -> Void,
            onEnd: @escaping @Sendable (String?) -> Void
        ) {
            self.onResponse = onResponse
            self.onData = onData
            self.onEnd = onEnd
        }
    }
    #else
    private let task: URLSessionTask
    fileprivate init(_ task: URLSessionTask) { self.task = task }

    func cancel() { task.cancel() }

    private static let defaultSession = withoutCache(.shared)

    /// A session with the settings and the delegate of `session`, but without its cache.
    ///
    /// With a cache, `cancel()` can stop the process when it comes directly after the start of a task. The library stores no
    /// HTTP responses in the cache, so nothing else changes.
    /// @ref LLP 0007#web-classes -- Do not give a task a session with a cache (item 10)
    private static func withoutCache(_ session: URLSession) -> URLSession {
        guard session.configuration.urlCache != nil else { return session }
        // `configuration` is the object of the session and not a copy.
        let configuration = session.configuration.copy() as! URLSessionConfiguration
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: session.delegate, delegateQueue: session.delegateQueue)
    }
    #endif

    /// The session that `start` needs for a `URLSession` of the host.
    static func session(for session: AnyObject) -> AnyObject {
        #if canImport(Darwin) || os(Android)
        return session
        #else
        return (session as? URLSession).map(withoutCache) ?? session
        #endif
    }

    /// Starts a request, or returns nil when the platform does not know its URL. The functions run on other threads, one
    /// after the other: `onResponse` at the start of the response, `onData` for each part of its body, and at the end `onEnd`
    /// with the text of the error. `session` comes from `session(for:)`, or is nil for the default session.
    static func start(
        _ request: HTTPRequest, session: AnyObject?,
        onResponse: @escaping @Sendable (HTTPResponseHead) -> Void,
        onData: @escaping @Sendable ([UInt8]) -> Void,
        onEnd: @escaping @Sendable (String?) -> Void
    ) -> HTTPTask? {
        #if canImport(Darwin)
        // All strings stay in one buffer until the function returns.
        var bytes: [CChar] = []
        func add(_ text: String) -> Int {
            defer { bytes.append(0) }
            let start = bytes.count
            bytes.append(contentsOf: text.utf8.lazy.map { CChar(bitPattern: $0) })
            return start
        }
        let url = add(request.url), method = add(request.method)
        let headers = request.headers.flatMap { [add($0.0), add($0.1)] }
        let handle = bytes.withUnsafeBufferPointer { bytes in
            let headers = headers.map { UnsafePointer<CChar>?(bytes.baseAddress! + $0) }
            return headers.withUnsafeBufferPointer { headers in
                (request.body ?? []).withUnsafeBufferPointer { body in
                    var message = ChHttpRequest(
                        url: bytes.baseAddress! + url, method: bytes.baseAddress! + method, headers: headers.baseAddress,
                        headerCount: headers.count / 2, body: body.baseAddress, bodyLength: body.count, hasBody: request.body == nil ? 0 : 1)
                    return ch_http_start(session.map { Unmanaged.passUnretained($0).toOpaque() }, &message, { response in
                        let response = response!.pointee
                        let headers = (0..<response.headerCount).map { i in
                            (String(cString: response.headers[i * 2]!), String(cString: response.headers[i * 2 + 1]!))
                        }
                        onResponse(HTTPResponseHead(status: Int(response.status), url: response.url.map { String(cString: $0) }, headers: headers))
                    }, { part, count in
                        onData(Array(UnsafeBufferPointer(start: part, count: count)))
                    }, { error in
                        onEnd(error.map { String(cString: $0) })
                    })
                }
            }
        }
        return handle.map { HTTPTask($0) }
        #elseif os(Android)
        var bytes: [CChar] = []
        func add(_ text: String) -> Int {
            defer { bytes.append(0) }
            let start = bytes.count
            bytes.append(contentsOf: text.utf8.lazy.map { CChar(bitPattern: $0) })
            return start
        }
        let url = add(request.url), method = add(request.method)
        let headers = request.headers.flatMap { [add($0.0), add($0.1)] }
        let handlers = AndroidHTTPHandlers(onResponse: onResponse, onData: onData, onEnd: onEnd)
        let ctx = Unmanaged.passRetained(handlers).toOpaque()
        let handle = bytes.withUnsafeBufferPointer { bytes in
            let headers = headers.map { UnsafePointer<CChar>?(bytes.baseAddress! + $0) }
            return headers.withUnsafeBufferPointer { headers in
                (request.body ?? []).withUnsafeBufferPointer { body in
                    var message = ChAndroidHttpRequest(
                        url: bytes.baseAddress! + url, method: bytes.baseAddress! + method, headers: headers.baseAddress,
                        headerCount: headers.count / 2, body: body.baseAddress, bodyLength: body.count,
                        hasBody: request.body == nil ? 0 : 1)
                    return ch_android_http_start(&message, { response, raw in
                        guard let response, let raw else { return }
                        let h = Unmanaged<AndroidHTTPHandlers>.fromOpaque(raw).takeUnretainedValue()
                        let r = response.pointee
                        let pairs = (0..<r.headerCount).map { i in
                            (String(cString: r.headers[i * 2]!), String(cString: r.headers[i * 2 + 1]!))
                        }
                        h.onResponse(HTTPResponseHead(status: Int(r.status), url: r.url.map { String(cString: $0) }, headers: pairs))
                    }, { part, count, raw in
                        guard let part, let raw else { return }
                        let h = Unmanaged<AndroidHTTPHandlers>.fromOpaque(raw).takeUnretainedValue()
                        h.onData(Array(UnsafeBufferPointer(start: part, count: count)))
                    }, { error, raw in
                        guard let raw else { return }
                        let h = Unmanaged<AndroidHTTPHandlers>.fromOpaque(raw).takeUnretainedValue()
                        h.onEnd(error.map { String(cString: $0) })
                    }, { raw in
                        guard let raw else { return }
                        Unmanaged<AndroidHTTPHandlers>.fromOpaque(raw).release()
                    }, ctx)
                }
            }
        }
        guard let handle else {
            Unmanaged<AndroidHTTPHandlers>.fromOpaque(ctx).release()
            return nil
        }
        return HTTPTask(handle)
        #else
        guard let url = URL(string: request.url) else { return nil }
        var message = URLRequest(url: url)
        message.httpMethod = request.method
        for (name, value) in request.headers { message.setValue(value, forHTTPHeaderField: name) }
        message.httpBody = request.body.map { Data($0) }
        // The delegate of a task in swift-corelibs-foundation stops libcurl until it gets the answer to a response, which can
        // block connections that are used again. So the whole response comes at one time.
        let task = (session as? URLSession ?? defaultSession).dataTask(with: message) { data, response, error in
            if let error {
                onEnd(error.localizedDescription)
                return
            }
            let http = response as? HTTPURLResponse
            onResponse(HTTPResponseHead(
                status: http?.statusCode ?? 0, url: response?.url?.absoluteString,
                headers: http?.allHeaderFields.map { ("\($0.key)", "\($0.value)") } ?? []))
            if let data, !data.isEmpty { onData([UInt8](data)) }
            onEnd(nil)
        }
        task.resume()
        return HTTPTask(task)
        #endif
    }
}
