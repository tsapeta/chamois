import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
import ChamoisVM

/// The error of `CDPInspectorServer.start`.
struct InspectorServerError: Error, CustomStringConvertible {
    let description: String
}

// MARK: - TCP / WebSocket transport for a CDP session (`chamois --inspect`)

/// Serves one `CDPSession` on a TCP port: the HTTP discovery endpoints (`/json`, `/json/list`,
/// `/json/version`) and an RFC 6455 WebSocket for the CDP messages. No dependencies: sockets and
/// SHA-1 come from `CChamoisABI`.
///
/// `start`, `stop`, and the socket threads are independent of the VM thread. `attach`,
/// `registerScript`, `waitForInitialBreakIfNeeded`, `drainPendingCommands`, and
/// `waitForDisconnectIfAttached` must run on the VM thread (see `CDPSession`).
public final class CDPInspectorServer: @unchecked Sendable {
    public let session: CDPSession
    public let host: String
    public private(set) var boundPort: UInt16
    /// The version text of `/json/version` (for example "0.4.0").
    public let productVersion: String

    private var listenFd: Int64 = -1
    private let lock = HostCondition()
    private var stopped = false
    private var clientFds: [Int64] = []
    /// One lock for each client socket: a WebSocket frame must go out in one piece, and frames
    /// come from the VM thread and from the thread that reads the socket.
    private var sendLocks: [Int64: HostCondition] = [:]

    public init(
        host: String = "127.0.0.1",
        port: UInt16 = 9229,
        title: String,
        scriptURL: String,
        breakOnStart: Bool,
        productVersion: String = ""
    ) {
        self.host = host
        self.boundPort = port
        self.productVersion = productVersion
        self.session = CDPSession(title: title, scriptURL: scriptURL, breakOnStart: breakOnStart)
        self.session.sendBytes = { [weak self] clientId, json in
            self?.sendWebSocketFrame(fd: clientId, opcode: 0x1, payload: json)
        }
        self.session.log = { HostOutput.writeToStandardError($0) }
    }

    deinit {
        stop()
    }

    public var targetId: String { session.targetId }
    public var title: String { session.title }
    public var scriptURL: String { session.scriptURL }
    public var breakOnStart: Bool { session.breakOnStart }

    public var webSocketURL: String {
        "ws://\(host):\(boundPort)/\(targetId)"
    }

    public func registerScript(scriptId: String, url: String, source: String) {
        session.registerScript(scriptId: scriptId, url: url, source: source)
    }

    public func attach(to vm: JSVM) {
        session.attach(to: vm)
    }

    public func waitForInitialBreakIfNeeded(vm: JSVM) {
        session.waitForInitialBreakIfNeeded(vm: vm)
    }

    public func drainPendingCommands(vm: JSVM) {
        session.drainPendingCommands(vm: vm)
    }

    public func waitForDisconnectIfAttached(vm: JSVM) {
        session.waitForDisconnectIfAttached(vm: vm)
    }

    public func start() throws {
        var actualPort: UInt16 = boundPort
        var errBuf = [CChar](repeating: 0, count: 256)
        let fd = errBuf.withUnsafeMutableBufferPointer { errPtr in
            ch_sock_listen_tcp(host, boundPort, &actualPort, errPtr.baseAddress, errPtr.count)
        }
        guard fd >= 0 else {
            let msg = errBuf.withUnsafeBufferPointer { ptr -> String in
                ptr.baseAddress.map { String(cString: $0) } ?? "socket error"
            }
            throw InspectorServerError(description: "Failed to bind inspector on \(host):\(boundPort): \(msg)")
        }
        self.boundPort = actualPort
        self.listenFd = fd
        HostThread.start(name: "chamois.cdp.inspector") { [weak self] in
            self?.acceptLoop()
        }

        session.log?("Debugger listening on \(webSocketURL)\n")
        session.log?("Open chrome://inspect or connect DevTools to http://\(host):\(boundPort)/json\n")
    }

    /// Closes the sockets and ends the session. Call it on the VM thread, or after the VM stopped.
    public func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let fds = clientFds
        clientFds.removeAll()
        let lfd = listenFd
        listenFd = -1
        lock.unlock()

        session.stop()
        for cfd in fds {
            ch_sock_shutdown_close(cfd)
        }
        if lfd >= 0 {
            ch_sock_shutdown_close(lfd)
        }
        session.detach()
    }

    // MARK: Network Accept Loop + HTTP / RFC 6455 WebSocket Transport

    private func acceptLoop() {
        while true {
            lock.lock()
            let lfd = listenFd
            lock.unlock()
            if lfd < 0 { break }
            let cfd = ch_sock_accept(lfd)
            if cfd < 0 {
                lock.lock()
                let isStopped = stopped
                lock.unlock()
                if isStopped { break }
                continue
            }

            HostThread.start(name: "chamois.cdp.client") { [weak self] in
                self?.handleClient(fd: cfd)
            }
        }
    }

    private func handleClient(fd: Int64) {
        var isWebSocketClient = false
        defer {
            if isWebSocketClient {
                session.clientDisconnected(fd)
            }
            lock.lock()
            let wasOpen = clientFds.contains(fd) || !isWebSocketClient
            clientFds.removeAll { $0 == fd }
            sendLocks.removeValue(forKey: fd)
            lock.unlock()
            // `stop` closes the sockets that are still in `clientFds`.
            if wasOpen {
                ch_sock_shutdown_close(fd)
            }
        }

        // Read HTTP request header up to \r\n\r\n
        var headerData: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        var leftover: [UInt8] = []

        while headerData.count < 32_768 {
            let n = chunk.withUnsafeMutableBytes { raw in
                ch_sock_recv(fd, raw.baseAddress, raw.count)
            }
            if n <= 0 { return }
            headerData.append(contentsOf: chunk[..<Int(n)])
            if let end = (0..<max(0, headerData.count - 3)).first(where: { headerData[$0..<($0 + 4)].elementsEqual([13, 10, 13, 10]) }) {
                leftover = Array(headerData[(end + 4)...])
                headerData.removeSubrange(end...)
                break
            }
        }

        let lines = String(decoding: headerData, as: UTF8.self).splitText("\r\n")
        guard let reqLine = lines.first else { return }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmedSpaces().lowercased()
                let v = line[line.index(after: colon)...].trimmedSpaces()
                headers[k] = v
            }
        }

        // Check for WebSocket upgrade
        if let upgrade = headers["upgrade"], upgrade.lowercased() == "websocket",
           let wsKey = headers["sec-websocket-key"] {
            let acceptKey = computeWebSocketAccept(wsKey)
            let resp =
                "HTTP/1.1 101 Switching Protocols\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: \(acceptKey)\r\n\r\n"
            sendAll(fd: fd, data: Array(resp.utf8))

            lock.lock()
            let accepted = !stopped
            if accepted {
                clientFds.append(fd)
                sendLocks[fd] = HostCondition()
            }
            lock.unlock()
            guard accepted else { return }
            isWebSocketClient = true
            session.clientConnected(fd)

            readWebSocketLoop(fd: fd, initialBuffer: leftover)
            return
        }

        // Serve standard CDP HTTP discovery endpoints
        let jsonBody: [UInt8]
        if path == "/json/version" {
            let obj: [String: Any] = [
                "Browser": "Chamois/\(productVersion)",
                "Protocol-Version": "1.3",
                "V8-Version": "chamois-\(productVersion)",
            ]
            jsonBody = JSONTree.bytes(obj, isPretty: true)
        } else if path == "/json" || path == "/json/list" {
            let list: [[String: Any]] = [[
                "description": "Chamois JS/TS Engine",
                "devtoolsFrontendUrl": "devtools://devtools/bundled/js_app.html?experiments=true&v8only=true&ws=\(host):\(boundPort)/\(targetId)",
                "id": targetId,
                "title": title,
                "type": "node",
                "url": scriptURL,
                "webSocketDebuggerUrl": webSocketURL,
            ]]
            jsonBody = JSONTree.bytes(list, isPretty: true)
        } else {
            let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAll(fd: fd, data: Array(notFound.utf8))
            return
        }

        let httpResp =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: application/json; charset=UTF-8\r\n" +
            "Cache-Control: no-cache\r\n" +
            "Content-Length: \(jsonBody.count)\r\n" +
            "Connection: close\r\n\r\n"
        sendAll(fd: fd, data: Array(httpResp.utf8) + jsonBody)
    }

    private func computeWebSocketAccept(_ key: String) -> String {
        let magic = Array((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        var digest = [UInt8](repeating: 0, count: 20)
        magic.withUnsafeBufferPointer { src in
            digest.withUnsafeMutableBufferPointer { dst in
                ch_sha1(src.baseAddress, src.count, dst.baseAddress)
            }
        }
        return Base64.encode(digest)
    }

    private func readWebSocketLoop(fd: Int64, initialBuffer: [UInt8]) {
        var buf = initialBuffer
        var tmp = [UInt8](repeating: 0, count: 4096)
        // A message can come in several frames (opcode 0 continues the first one).
        var fragments: [UInt8] = []
        var fragmentOpcode: UInt8 = 0

        func ensureBytes(_ count: Int) -> Bool {
            while buf.count < count {
                let n = tmp.withUnsafeMutableBytes { raw in
                    ch_sock_recv(fd, raw.baseAddress, raw.count)
                }
                if n <= 0 { return false }
                buf.append(contentsOf: tmp[..<Int(n)])
            }
            return true
        }

        while true {
            if !ensureBytes(2) { break }
            let b0 = buf[0]
            let b1 = buf[1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = UInt64(b1 & 0x7F)
            var headerLen = 2

            if payloadLen == 126 {
                if !ensureBytes(4) { break }
                payloadLen = (UInt64(buf[2]) << 8) | UInt64(buf[3])
                headerLen = 4
            } else if payloadLen == 127 {
                if !ensureBytes(10) { break }
                payloadLen = 0
                for i in 0..<8 {
                    payloadLen = (payloadLen << 8) | UInt64(buf[2 + i])
                }
                headerLen = 10
            }

            let maskLen = masked ? 4 : 0
            guard payloadLen <= 16 * 1024 * 1024 else { break }
            let frameLen = headerLen + maskLen + Int(payloadLen)
            if !ensureBytes(frameLen) { break }

            var payload = Array(buf[(headerLen + maskLen)..<frameLen])
            if masked {
                let mask = Array(buf[headerLen..<(headerLen + 4)])
                for i in 0..<payload.count {
                    payload[i] ^= mask[i & 3]
                }
            }
            buf.removeFirst(frameLen)

            if opcode == 0x8 { // Close
                sendWebSocketFrame(fd: fd, opcode: 0x8, payload: [])
                break
            } else if opcode == 0x9 { // Ping -> Pong
                sendWebSocketFrame(fd: fd, opcode: 0xA, payload: payload)
                continue
            } else if opcode == 0x1 || opcode == 0x2 || opcode == 0x0 {
                if opcode != 0x0 {
                    fragments.removeAll(keepingCapacity: true)
                    fragmentOpcode = opcode
                }
                guard fragments.count + payload.count <= 16 * 1024 * 1024 else { break }
                fragments.append(contentsOf: payload)
                if fin {
                    if fragmentOpcode == 0x1 {
                        session.receive(bytes: fragments, from: fd)
                    }
                    fragments.removeAll(keepingCapacity: true)
                    fragmentOpcode = 0
                }
            }
        }
    }

    private func sendWebSocketFrame(fd: Int64, opcode: UInt8, payload: [UInt8]) {
        var header: [UInt8] = []
        header.append(0x80 | (opcode & 0x0F))
        let len = payload.count
        if len < 126 {
            header.append(UInt8(len))
        } else if len <= 65535 {
            header.append(126)
            header.append(UInt8((len >> 8) & 0xFF))
            header.append(UInt8(len & 0xFF))
        } else {
            header.append(127)
            let u64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                header.append(UInt8((u64 >> shift) & 0xFF))
            }
        }
        let frame = header + payload

        lock.lock()
        let sendLock = sendLocks[fd]
        lock.unlock()
        guard let sendLock else { return }
        sendLock.lock()
        sendAll(fd: fd, data: frame)
        sendLock.unlock()
    }

    private func sendAll(fd: Int64, data: [UInt8]) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = ch_sock_send(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { break }
                sent += Int(n)
            }
        }
    }
}
