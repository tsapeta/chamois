import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Dispatch

// MARK: - RFC 6455 WebSocket Transport (ws:// via ch_tcp_* and wss:// via ChamoisTLSConnection)

private enum WSTransport {
    case plain(Int64)
    case tls(ChamoisTLSConnection)

    func waitReadable(timeoutMs: Int32) -> Int32 {
        switch self {
        case .plain(let fd): return ch_tcp_wait_readable(fd, timeoutMs)
        case .tls(let conn): return conn.waitReadable(timeoutMs: timeoutMs)
        }
    }

    func read(maxBytes: Int = 65536) throws -> [UInt8] {
        switch self {
        case .plain(let fd):
            var buf = [UInt8](repeating: 0, count: maxBytes)
            var errCode: Int32 = 0
            let n = buf.withUnsafeMutableBytes { raw in
                ch_tcp_recv(fd, raw.baseAddress, raw.count, &errCode)
            }
            if n > 0 { return Array(buf[0..<Int(n)]) }
            if n == 0 { return [] }
            throw ChamoisTLSError(code: "ECONNRESET", message: "WebSocket read failed (\(errCode))")
        case .tls(let conn):
            return try conn.read(maxBytes: maxBytes)
        }
    }

    func writeAll(_ bytes: [UInt8]) throws {
        if bytes.isEmpty { return }
        switch self {
        case .plain(let fd):
            var errCode: Int32 = 0
            let n = bytes.withUnsafeBytes { raw in
                ch_tcp_send_all(fd, raw.baseAddress, raw.count, &errCode)
            }
            if n < 0 {
                throw ChamoisTLSError(code: "EPIPE", message: "WebSocket write failed (\(errCode))")
            }
        case .tls(let conn):
            try conn.writeAll(bytes)
        }
    }

    func shutdownBoth() {
        switch self {
        case .plain(let fd): ch_tcp_shutdown_both(fd)
        case .tls(let conn): conn.close()
        }
    }

    func close() {
        switch self {
        case .plain(let fd): ch_tcp_close(fd)
        case .tls(let conn): conn.close()
        }
    }
}

private final class JSWebSocketBox: @unchecked Sendable {
    static let CONNECTING: Int = 0
    static let OPEN: Int = 1
    static let CLOSING: Int = 2
    static let CLOSED: Int = 3

    struct State {
        /// The state of the connection. The thread of the connection changes it.
        var connectionState: Int = JSWebSocketBox.CONNECTING
        /// The attribute `readyState`. Only the VM thread changes it, so it does not change while script code runs.
        var readyState: Int = JSWebSocketBox.CONNECTING
        var bufferedAmount: Int = 0
        var selectedProtocol: String = ""
        var extensions: String = ""
        var binaryType: String = "blob"
        var transport: WSTransport? = nil
        var wsObjRoot: HostRoot? = nil
        var closeSent: Bool = false
        var closedNotified: Bool = false
        var pendingCloseCode: Int = 1005
        var pendingCloseReason: String = ""
    }

    let url: String
    let loop: JSEventLoop
    let writeQueue: DispatchQueue
    let state: ChamoisLock<State>

    init(url: String, loop: JSEventLoop, wsObjRoot: HostRoot) {
        self.url = url
        self.loop = loop
        self.writeQueue = DispatchQueue(label: "chamois.ws.write")
        var st = State()
        st.wsObjRoot = wsObjRoot
        self.state = ChamoisLock(initialState: st)
    }

    func sendMaskedFrame(opcode: UInt8, payload: [UInt8], fin: Bool = true) throws {
        let transport: WSTransport? = state.withLock { $0.transport }
        guard let transport else {
            throw ChamoisTLSError(code: "EPIPE", message: "WebSocket is not open")
        }
        var mask = [UInt8](repeating: 0, count: 4)
        _ = ch_random_bytes(&mask, 4)

        var frame: [UInt8] = []
        frame.reserveCapacity(14 + payload.count)
        frame.append((fin ? 0x80 : 0x00) | (opcode & 0x0F))
        let len = payload.count
        if len < 126 {
            frame.append(0x80 | UInt8(len))
        } else if len <= 0xFFFF {
            frame.append(0x80 | 126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(0x80 | 127)
            let u64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((u64 >> shift) & 0xFF))
            }
        }
        frame.append(contentsOf: mask)
        for i in 0..<payload.count {
            frame.append(payload[i] ^ mask[i & 3])
        }
        try transport.writeAll(frame)
    }
}

// MARK: - RFC 6455 Helpers

private enum WSProtocol {
    static let magicGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    static func base64Encode(_ bytes: [UInt8]) -> String {
        Base64.encode(bytes)
    }

    static func computeAcceptKey(for secKey: String) -> String {
        let combined = Array((secKey + magicGUID).utf8)
        var digest = [UInt8](repeating: 0, count: 20)
        combined.withUnsafeBufferPointer { buf in
            ch_sha1(buf.baseAddress, buf.count, &digest)
        }
        return base64Encode(digest)
    }

    static func makeHandshakeKey() -> String {
        var nonce = [UInt8](repeating: 0, count: 16)
        _ = ch_random_bytes(&nonce, nonce.count)
        return base64Encode(nonce)
    }

    static func findHeaderEnd(_ buf: [UInt8]) -> Int? {
        guard buf.count >= 4 else { return nil }
        for i in 0...(buf.count - 4) {
            if buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10 {
                return i
            }
        }
        return nil
    }
}

// MARK: - Events

private extension JSWebSocketBox {
    /// Runs `body` with the temp root of the socket object, when `readyState` is `expected`. The connection can be closed
    /// already: the socket gets all events that came before that.
    func withSocket(on vm: JSVM, in expected: Int, _ body: (Int) throws -> Void) throws {
        guard let root = state.withLock({ $0.readyState == expected ? $0.wsObjRoot : nil }) else { return }
        let socket = vm.pushTempRoot(vm.getRoot(root))
        defer { vm.popTempRoots(to: socket) }
        try body(socket)
    }

    func dispatchMessage(_ payload: [UInt8], isText: Bool, origin: String, on vm: JSVM) throws {
        try withSocket(on: vm, in: JSWebSocketBox.OPEN) { socket in
            let data: JSValue = if isText {
                try vm.allocStringFromUTF8(payload)
            } else if state.withLock({ $0.binaryType }) == "blob" {
                try payload.withUnsafeBufferPointer { try vm.makeBlob($0, type: "") }
            } else {
                try payload.withUnsafeBufferPointer { try vm.allocArrayBuffer(copying: $0) }
            }
            let dataRoot = vm.pushTempRoot(data)
            let originRoot = vm.pushTempRoot(try vm.allocString(origin))
            let event = vm.pushTempRoot(try vm.makeTrustedEvent("MessageEvent", type: "message", [("data", dataRoot), ("origin", originRoot)]))
            _ = try vm.dispatchWebEvent(at: event, to: socket)
        }
    }
}

// MARK: - Opt-in WebSocket Global Installation

extension JSVM {
    /// Makes `WebSocket` a lazy global.
    func installWebSocketGlobal() throws {
        try defineLazyGlobals(["WebSocket"], key: "chamois.lazy.web.socket") { try $0.defineWebSocketClass() }
    }

    private func defineWebSocketClass() throws {
        let target = WebClass(name: "EventTarget", brand: .eventTarget, constructorRoot: pinOldIntrinsicRoot(webEventClass("EventTarget")))
        // The state of a socket has a host object with its box.
        let boxAtom = internAtom("box"), boxShapeId = makeUniqueWebShape(tag: "WebSocket")
        let socketClass = try defineWebClass("WebSocket", length: 1, .webSocket, extends: target, fields: 6) { call in
            try call.vm.openWebSocket(call, boxAtom: boxAtom, boxShapeId: boxShapeId)
        }
        try defineWebConstants(socketClass, [("CONNECTING", 0), ("OPEN", 1), ("CLOSING", 2), ("CLOSED", 3)])

        func box(_ call: WebCall) throws -> JSWebSocketBox {
            guard let box = call.vm.unwrapHostObject(call.vm.webField(call.state, boxAtom), as: JSWebSocketBox.self) else {
                throw try call.vm.webError("TypeError", code: "ERR_INVALID_THIS", "Value of \"this\" must be of type WebSocket")
            }
            return box
        }
        func getter(_ name: String, _ get: @escaping (JSVM, JSWebSocketBox) throws -> JSValue) throws {
            try defineWebAccessor(socketClass, name, get: { try get($0.vm, box($0)) })
        }
        try getter("url") { vm, box in try vm.allocString(box.url) }
        try getter("readyState") { _, box in .number(Double(box.state.withLock { $0.readyState })) }
        try getter("bufferedAmount") { _, box in .number(Double(box.state.withLock { $0.bufferedAmount })) }
        try getter("protocol") { vm, box in try vm.allocString(box.state.withLock { $0.selectedProtocol }) }
        try getter("extensions") { vm, box in try vm.allocString(box.state.withLock { $0.extensions }) }
        for type in ["open", "error", "close", "message"] { try defineEventHandler(type, on: socketClass) }
        try defineWebAccessor(socketClass, "binaryType", get: { call in
            try call.vm.allocString(try box(call).state.withLock { $0.binaryType })
        }, set: { call in
            let type = try call.vm.toJSString(call.argument(0))
            if type == "arraybuffer" || type == "blob" { try box(call).state.withLock { $0.binaryType = type } }
        })

        // WebSocket.prototype.send(data)
        try defineWebMethod(socketClass, "send", length: 1) { call in
            let vm = call.vm, box = try box(call)
            try call.requireArguments("data")
            let curState = box.state.withLock { $0.readyState }
            if curState == JSWebSocketBox.CONNECTING {
                throw VMError.jsException("InvalidStateError: WebSocket is still in CONNECTING state")
            }
            if curState != JSWebSocketBox.OPEN {
                return .undefined
            }
            let opcode: UInt8, payload: [UInt8]
            if vm.isBufferSource(call.argument(0)) {
                (opcode, payload) = (0x2, try vm.extractBufferSourceBytes(call.argument(0)))
            } else if let blob = vm.blobContents(call.argument(0)) {
                (opcode, payload) = (0x2, [UInt8](blob.bytes))
            } else {
                (opcode, payload) = (0x1, Array(try vm.toJSString(call.argument(0)).utf8))
            }

            let byteLen = payload.count
            box.state.withLock { $0.bufferedAmount += byteLen }
            box.writeQueue.async {
                defer {
                    box.state.withLock { s in
                        s.bufferedAmount = max(0, s.bufferedAmount - byteLen)
                    }
                }
                do {
                    try box.sendMaskedFrame(opcode: opcode, payload: payload)
                } catch {
                    // Read thread will observe connection closure and fire error/close.
                }
            }
            return .undefined
        }

        // WebSocket.prototype.close(code, reason)
        try defineWebMethod(socketClass, "close") { call in
            let vm = call.vm, box = try box(call)
            var code: Int?, reason = ""
            if !call.argument(0).isUndefined {
                let number = try vm.toNumberThrowing(call.argument(0))
                guard number == 1000 || (number >= 3000 && number < 5000) else {
                    throw VMError.jsException("InvalidAccessError: WebSocket close code must be 1000 or 3000-4999")
                }
                code = Int(number)
            }
            if !call.argument(1).isUndefined {
                reason = try vm.toJSString(call.argument(1))
                if reason.utf8.count > 123 {
                    throw vm.throwJSValue(try vm.makeDOMException(name: "SyntaxError", message: "WebSocket close reason exceeds 123 UTF-8 bytes"))
                }
            }

            let action: Int = box.state.withLock { s in
                if s.readyState == JSWebSocketBox.CLOSING || s.readyState == JSWebSocketBox.CLOSED {
                    return 0
                }
                let prev = s.readyState
                s.readyState = JSWebSocketBox.CLOSING
                s.connectionState = max(s.connectionState, JSWebSocketBox.CLOSING)
                s.pendingCloseCode = code ?? 1005
                s.pendingCloseReason = reason
                if prev == JSWebSocketBox.CONNECTING {
                    s.transport?.shutdownBoth()
                    return 1
                }
                if s.closeSent { return 0 }
                s.closeSent = true
                return 2
            }
            if action == 2 {
                var payload: [UInt8] = []
                if let c = code {
                    payload.append(UInt8((c >> 8) & 0xFF))
                    payload.append(UInt8(c & 0xFF))
                    payload.append(contentsOf: reason.utf8)
                }
                let finalPayload = payload
                box.writeQueue.async {
                    try? box.sendMaskedFrame(opcode: 0x8, payload: finalPayload)
                }
            }
            return .undefined
        }
        try defineWebGlobal(socketClass)
    }

    /// `new WebSocket(url, protocolsOrOptions)`: checks the arguments and starts the thread of the connection.
    private func openWebSocket(_ call: WebCall, boxAtom: UInt32, boxShapeId: UInt32) throws {
        // Posts the last events of the socket and unpins its object one time.
        @Sendable
        func finishWSConnection(_ box: JSWebSocketBox, code: Int, reason: String, wasClean: Bool, errorMessage: String? = nil) {
            let isFirst = box.state.withLock { s in
                if s.closedNotified { return false }
                s.closedNotified = true
                s.connectionState = JSWebSocketBox.CLOSED
                let t = s.transport
                s.transport = nil
                t?.close()
                return true
            }
            guard isFirst else { return }
            @Sendable func takeRoot() -> HostRoot? {
                box.state.withLock { s in
                    s.readyState = JSWebSocketBox.CLOSED
                    defer { s.wsObjRoot = nil }
                    return s.wsObjRoot
                }
            }
            box.loop.postCompletion(
                work: { vm in
                    guard let root = takeRoot() else { return }
                    let socket = vm.pushTempRoot(vm.getRoot(root))
                    vm.unpinRoot(root)
                    defer { vm.popTempRoots(to: socket) }
                    if let errorMessage {
                        let message = vm.pushTempRoot(try vm.allocString(errorMessage))
                        let event = vm.pushTempRoot(try vm.makeTrustedEvent("ErrorEvent", type: "error", [("message", message)]))
                        _ = try vm.dispatchWebEvent(at: event, to: socket)
                    }
                    let members = [
                        ("wasClean", vm.pushTempRoot(.bool(wasClean))), ("code", vm.pushTempRoot(.number(Double(code)))),
                        ("reason", vm.pushTempRoot(try vm.allocString(reason))),
                    ]
                    let event = vm.pushTempRoot(try vm.makeTrustedEvent("CloseEvent", type: "close", members))
                    _ = try vm.dispatchWebEvent(at: event, to: socket)
                },
                cleanup: { vm in if let root = takeRoot() { vm.unpinRoot(root) } }
            )
        }

        let vm = self
        try call.requireArguments("url")
        let uIdx = pushTempRoot(call.argument(0))
        defer { popTempRoots(to: uIdx) }
        let pIdx = pushTempRoot(call.argument(1))

        let rawURLStr = try vm.toJSString(vm.tempRoot(at: uIdx))
        var parsedURL = WebURL(rawURLStr)
        if parsedURL?.scheme == "http" { parsedURL?.setProtocol("ws") }
        if parsedURL?.scheme == "https" { parsedURL?.setProtocol("wss") }
        guard let url = parsedURL, url.scheme == "ws" || url.scheme == "wss", let hostText = url.host else {
            throw vm.throwJSValue(try vm.makeDOMException(name: "SyntaxError", message: "Invalid WebSocket URL: \(rawURLStr)"))
        }
        let host = hostText.first == "[" ? String(hostText.dropFirst().dropLast()) : hostText // an IPv6 address
        let isTLS = url.scheme == "wss"
        let port = url.port ?? (isTLS ? 443 : 80)
        let reqPath = url.pathname + (url.query.map { "?" + $0 } ?? "")
        let hostHeader = url.hostAndPort
        let normalizedURL = url.href
        let wsOrigin = url.origin

        var requestedProtocols: [String] = []
        var extraHeaders: [(String, String)] = []
        var rejectUnauthorized = true
        var caPEM: [UInt8]? = nil

        let secondArg = vm.tempRoot(at: pIdx)
        if secondArg.isString {
            let p = try vm.toJSString(secondArg)
            if !p.isEmpty { requestedProtocols.append(p) }
        } else if secondArg.isObject, let ptr = secondArg.asPtr, !ptr.isNull {
            vm.syncFromC()
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_ARRAY {
                let len = vm.getArrayLikeLength(secondArg)
                for i in 0..<len {
                    let p = try vm.toJSString(vm.getIndexedElement(vm.tempRoot(at: pIdx), index: i))
                    if !p.isEmpty { requestedProtocols.append(p) }
                }
            } else {
                // Optional extended options object: { protocols, headers, rejectUnauthorized, ca }
                let pProp = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("protocols"))
                if pProp.isString {
                    let ps = try vm.toJSString(pProp)
                    if !ps.isEmpty { requestedProtocols.append(ps) }
                } else if pProp.isObject {
                    let ppIdx = vm.pushTempRoot(pProp)
                    let len = vm.getArrayLikeLength(vm.tempRoot(at: ppIdx))
                    for i in 0..<len {
                        let ps = try vm.toJSString(vm.getIndexedElement(vm.tempRoot(at: ppIdx), index: i))
                        if !ps.isEmpty { requestedProtocols.append(ps) }
                    }
                    vm.popTempRoots(to: ppIdx)
                }
                let ruProp = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("rejectUnauthorized"))
                if !ruProp.isUndefined {
                    rejectUnauthorized = vm.isTruthy(ruProp)
                }
                let caProp = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("ca"))
                if caProp.isString {
                    caPEM = Array((try vm.toJSString(caProp)).utf8)
                } else if caProp.isObject {
                    caPEM = try? vm.extractBufferSourceBytes(caProp)
                }
                let hdrProp = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("headers"))
                if hdrProp.isObject {
                    let hBox = try vm.parseHeadersInit(hdrProp)
                    extraHeaders = hBox.entries
                }
            }
        }

        // Validate no duplicate protocols
        if Set(requestedProtocols).count != requestedProtocols.count {
            throw vm.throwJSValue(try vm.makeDOMException(name: "SyntaxError", message: "Duplicate WebSocket subprotocol"))
        }

        let eventLoop = vm.ensureEventLoop()
        let box = JSWebSocketBox(url: normalizedURL, loop: eventLoop, wsObjRoot: vm.pinRoot(call.this))
        try vm.setWebField(call.state, boxAtom, try vm.allocHostObject(box, shapeId: boxShapeId))

        eventLoop.beginAsyncOp()
        let reqProtocolsCopy = requestedProtocols
        let extraHeadersCopy = extraHeaders
        let rejectUnauthCopy = rejectUnauthorized
        let caCopy = caPEM

        HostThread.start(name: "chamois.ws.client") {
            // 1. Connect TCP or TLS
            let transport: WSTransport
            do {
                if isTLS {
                    let tlsConn = try ChamoisTLSConnection.connect(options: ChamoisTLSClientOptions(
                        host: host,
                        port: port,
                        serverName: host,
                        rejectUnauthorized: rejectUnauthCopy,
                        caBytes: caCopy,
                        certBytes: nil,
                        keyBytes: nil,
                        pfxBytes: nil,
                        passphrase: nil,
                        alpnProtocols: ["http/1.1"],
                        timeoutMs: 15000
                    ))
                    transport = .tls(tlsConn)
                } else {
                    var localInfo = ChTcpAddrInfo()
                    var peerInfo = ChTcpAddrInfo()
                    var errCode: Int32 = 0
                    var errBuf = [CChar](repeating: 0, count: 256)
                    let fd: Int64 = errBuf.withUnsafeMutableBufferPointer { ep in
                        host.withCString { ch_tcp_connect($0, port, 15000, &localInfo, &peerInfo, &errCode, ep.baseAddress, ep.count) }
                    }
                    if fd < 0 {
                        let msg = errBuf.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } ?? "connect failed" }
                        finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket connect failed: \(msg)")
                        return
                    }
                    _ = ch_tcp_set_nodelay(fd, 1)
                    transport = .plain(fd)
                }
            } catch {
                finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket connect failed: \(errorText(error))")
                return
            }

            let cancelledEarly: Bool = box.state.withLock { s in
                if s.connectionState != JSWebSocketBox.CONNECTING { return true }
                s.transport = transport
                return false
            }
            if cancelledEarly {
                transport.close()
                finishWSConnection(box, code: 1006, reason: "", wasClean: false)
                return
            }

            // 2. Send HTTP/1.1 Upgrade: websocket handshake
            let secKey = WSProtocol.makeHandshakeKey()
            let expectedAccept = WSProtocol.computeAcceptKey(for: secKey)
            var reqLines = [
                "GET \(reqPath) HTTP/1.1",
                "Host: \(hostHeader)",
                "Upgrade: websocket",
                "Connection: Upgrade",
                "Sec-WebSocket-Key: \(secKey)",
                "Sec-WebSocket-Version: 13",
            ]
            if !reqProtocolsCopy.isEmpty {
                reqLines.append("Sec-WebSocket-Protocol: \(reqProtocolsCopy.joined(separator: ", "))")
            }
            for (k, v) in extraHeadersCopy {
                let lk = k.lowercased()
                if lk == "host" || lk == "upgrade" || lk == "connection" || lk == "sec-websocket-key" || lk == "sec-websocket-version" {
                    continue
                }
                reqLines.append("\(k): \(v)")
            }
            let handshakeStr = reqLines.joined(separator: "\r\n") + "\r\n\r\n"
            do {
                try transport.writeAll(Array(handshakeStr.utf8))
            } catch {
                finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket handshake write failed: \(errorText(error))")
                return
            }

            // 3. Read HTTP/1.1 101 Switching Protocols response
            var rxBuf: [UInt8] = []
            var headerEnd: Int? = nil
            while headerEnd == nil {
                do {
                    let chunk = try transport.read(maxBytes: 4096)
                    if chunk.isEmpty {
                        finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket server closed connection during handshake")
                        return
                    }
                    rxBuf.append(contentsOf: chunk)
                    if rxBuf.count > 65536 {
                        finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket handshake response too large")
                        return
                    }
                    headerEnd = WSProtocol.findHeaderEnd(rxBuf)
                } catch {
                    finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket handshake read failed: \(errorText(error))")
                    return
                }
            }

            let hdrEndIdx = headerEnd!
            let headerText = String(decoding: rxBuf[0..<hdrEndIdx], as: UTF8.self)
            rxBuf.removeFirst(hdrEndIdx + 4)

            let lines = headerText.splitText("\r\n")
            guard let statusLine = lines.first, statusLine.contains(" 101") else {
                finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket handshake failed: \(lines.first ?? "invalid response")")
                return
            }
            var respHeaders: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let k = line[..<colon].trimmedSpaces().lowercased()
                    let v = line[line.index(after: colon)...].trimmedSpaces()
                    respHeaders[k] = v
                }
            }
            guard respHeaders["sec-websocket-accept"] == expectedAccept else {
                finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket Sec-WebSocket-Accept mismatch")
                return
            }
            let selectedProto = respHeaders["sec-websocket-protocol"] ?? ""
            if !selectedProto.isEmpty && !reqProtocolsCopy.contains(selectedProto) {
                finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket unexpected subprotocol: \(selectedProto)")
                return
            }
            let selectedExt = respHeaders["sec-websocket-extensions"] ?? ""

            // Transition to OPEN and dispatch `open` event
            let isOpen = box.state.withLock { s in
                if s.connectionState != JSWebSocketBox.CONNECTING { return false }
                s.connectionState = JSWebSocketBox.OPEN
                s.selectedProtocol = selectedProto
                s.extensions = selectedExt
                return true
            }
            guard isOpen else {
                finishWSConnection(box, code: 1006, reason: "", wasClean: false)
                return
            }
            box.loop.post { vm in
                try box.withSocket(on: vm, in: JSWebSocketBox.CONNECTING) { socket in
                    box.state.withLock { $0.readyState = JSWebSocketBox.OPEN }
                    let event = vm.pushTempRoot(try vm.makeTrustedEvent("Event", type: "open"))
                    _ = try vm.dispatchWebEvent(at: event, to: socket)
                }
            }

            // 4. RFC 6455 Frame Reader Loop
            var fragOpcode: UInt8 = 0
            var fragBuffer: [UInt8] = []
            var cleanClose = false
            var closeCode = 1006
            var closeReason = ""

            func ensureBytes(_ count: Int) -> Bool {
                while rxBuf.count < count {
                    let w = transport.waitReadable(timeoutMs: 100)
                    if w == 0 {
                        if box.state.withLock({ $0.connectionState == JSWebSocketBox.CLOSED }) { return false }
                        continue
                    }
                    if w < 0 { return false }
                    do {
                        let chunk = try transport.read(maxBytes: 65536)
                        if chunk.isEmpty { return false }
                        rxBuf.append(contentsOf: chunk)
                    } catch {
                        return false
                    }
                }
                return true
            }

            frameLoop: while true {
                if !ensureBytes(2) { break }
                let b0 = rxBuf[0]
                let b1 = rxBuf[1]
                let fin = (b0 & 0x80) != 0
                let opcode = b0 & 0x0F
                let masked = (b1 & 0x80) != 0
                var payloadLen = UInt64(b1 & 0x7F)
                var headerLen = 2
                if payloadLen == 126 {
                    if !ensureBytes(4) { break }
                    payloadLen = (UInt64(rxBuf[2]) << 8) | UInt64(rxBuf[3])
                    headerLen = 4
                } else if payloadLen == 127 {
                    if !ensureBytes(10) { break }
                    payloadLen = 0
                    for i in 2..<10 { payloadLen = (payloadLen << 8) | UInt64(rxBuf[i]) }
                    headerLen = 10
                }
                let maskOffset = headerLen
                if masked { headerLen += 4 }
                if payloadLen > 64 * 1024 * 1024 { break } // safety cap 64 MiB
                let totalLen = headerLen + Int(payloadLen)
                if !ensureBytes(totalLen) { break }

                var payload = Array(rxBuf[headerLen..<totalLen])
                if masked {
                    let m0 = rxBuf[maskOffset]
                    let m1 = rxBuf[maskOffset + 1]
                    let m2 = rxBuf[maskOffset + 2]
                    let m3 = rxBuf[maskOffset + 3]
                    let mask = [m0, m1, m2, m3]
                    for i in 0..<payload.count { payload[i] ^= mask[i & 3] }
                }
                rxBuf.removeFirst(totalLen)

                switch opcode {
                case 0x8: // Close frame
                    if payload.count >= 2 {
                        closeCode = (Int(payload[0]) << 8) | Int(payload[1])
                        if payload.count > 2 {
                            closeReason = String(decoding: payload[2...], as: UTF8.self)
                        }
                    } else {
                        closeCode = 1005
                    }
                    cleanClose = true
                    let needEcho: Bool = box.state.withLock { s in
                        if s.closeSent { return false }
                        s.closeSent = true
                        s.connectionState = JSWebSocketBox.CLOSING
                        return true
                    }
                    box.loop.post { _ in box.state.withLock { $0.readyState = max($0.readyState, JSWebSocketBox.CLOSING) } }
                    if needEcho {
                        let echoPayload = payload
                        box.writeQueue.sync {
                            try? box.sendMaskedFrame(opcode: 0x8, payload: echoPayload)
                        }
                    }
                    break frameLoop

                case 0x9: // Ping -> reply Pong with same payload
                    let pongData = payload
                    box.writeQueue.async {
                        try? box.sendMaskedFrame(opcode: 0xA, payload: pongData)
                    }

                case 0xA: // Pong -> ignore
                    break

                case 0x1, 0x2: // Text or Binary
                    if fin {
                        let msgIsText = (opcode == 0x1)
                        let msgPayload = payload
                        box.loop.post { vm in try box.dispatchMessage(msgPayload, isText: msgIsText, origin: wsOrigin, on: vm) }
                    } else {
                        fragOpcode = opcode
                        fragBuffer = payload
                    }

                case 0x0: // Continuation frame
                    guard fragOpcode == 0x1 || fragOpcode == 0x2 else { break frameLoop }
                    fragBuffer.append(contentsOf: payload)
                    if fin {
                        let msgIsText = (fragOpcode == 0x1)
                        let msgPayload = fragBuffer
                        fragOpcode = 0
                        fragBuffer.removeAll(keepingCapacity: false)
                        box.loop.post { vm in try box.dispatchMessage(msgPayload, isText: msgIsText, origin: wsOrigin, on: vm) }
                    }

                default:
                    break frameLoop
                }
            }

            // Wait for any in-flight close frame write before shutting down transport
            box.writeQueue.sync {}
            finishWSConnection(box, code: closeCode, reason: closeReason, wasClean: cleanClose)
        }
    }
}
