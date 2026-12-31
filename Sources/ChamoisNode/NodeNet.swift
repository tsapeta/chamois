import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Dispatch

/// Implements `node:net` (`Socket`, `Server`, `createServer`, `connect`, `createConnection`,
/// `isIP`, `isIPv4`, `isIPv6`) backed by portable C11 TCP sockets in `CChamoisABI/Platform.c`
/// and `node:stream`'s `Duplex`.
/// Gated by `NodeBuiltinsOptions.enableNet` (disabled in `.sandboxed`) and 100% snapshot-safe.
enum NodeNet {
    private static let cacheKey = "__ch_node_net_mod"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        try ensureNetModule(on: vm)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.net.serverListen"] = serverListenFn
        map["chamois.node.net.serverClose"] = serverCloseFn
        map["chamois.node.net.serverSetRef"] = serverSetRefFn
        map["chamois.node.net.socketConnect"] = socketConnectFn
        map["chamois.node.net.socketAttach"] = socketAttachFn
        map["chamois.node.net.socketWrite"] = socketWriteFn
        map["chamois.node.net.socketShutdownWrite"] = socketShutdownWriteFn
        map["chamois.node.net.socketDestroy"] = socketDestroyFn
        map["chamois.node.net.socketSetPaused"] = socketSetPausedFn
        map["chamois.node.net.socketSetNoDelay"] = socketSetNoDelayFn
        map["chamois.node.net.socketSetKeepAlive"] = socketSetKeepAliveFn
        map["chamois.node.net.socketSetTimeout"] = socketSetTimeoutFn
        map["chamois.node.net.socketSetRef"] = socketSetRefFn
    }

    // MARK: - Error Code Mapping

    private static func netErrorName(_ code: Int32) -> String {
        switch code {
        case Int32(CH_NET_ERR_EADDRINUSE): return "EADDRINUSE"
        case Int32(CH_NET_ERR_ECONNREFUSED): return "ECONNREFUSED"
        case Int32(CH_NET_ERR_ECONNRESET): return "ECONNRESET"
        case Int32(CH_NET_ERR_EPIPE): return "EPIPE"
        case Int32(CH_NET_ERR_ETIMEDOUT): return "ETIMEDOUT"
        case Int32(CH_NET_ERR_EACCES): return "EACCES"
        case Int32(CH_NET_ERR_EADDRNOTAVAIL): return "EADDRNOTAVAIL"
        case Int32(CH_NET_ERR_ENOTFOUND): return "ENOTFOUND"
        case Int32(CH_NET_ERR_EHOSTUNREACH): return "EHOSTUNREACH"
        case Int32(CH_NET_ERR_ENETUNREACH): return "ENETUNREACH"
        case Int32(CH_NET_ERR_EINVAL): return "EINVAL"
        case Int32(CH_NET_ERR_ECONNABORTED): return "ECONNABORTED"
        default: return "EIO"
        }
    }

    private static func cAddrToStrings(_ info: ChTcpAddrInfo) -> (address: String, port: Int, family: String) {
        var copy = info
        let addr = withUnsafePointer(to: &copy.address) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
        }
        let fam = info.family == 6 ? "IPv6" : "IPv4"
        return (addr, Int(info.port), fam)
    }

    // MARK: - Native Server & Socket Registries

    private final class ServerBox: @unchecked Sendable {
        struct State {
            var fd: Int64
            var closed: Bool = false
            var refed: Bool = true
            var finalized: Bool = false
        }
        let id: Int64
        let loop: JSEventLoop
        let onEventPin: HostRoot
        let state: ChamoisLock<State>
        /// Ends the wait of the thread that accepts connections. The descriptors are open until `finalized`.
        let wakeup: [Int32]

        init(id: Int64, fd: Int64, loop: JSEventLoop, onEventPin: HostRoot) {
            self.id = id
            self.loop = loop
            self.onEventPin = onEventPin
            self.state = ChamoisLock(initialState: State(fd: fd))
            var ends: [Int32] = [-1, -1]
            _ = ch_wakeup_open(&ends)
            wakeup = ends
        }
    }

    private final class SocketBox: @unchecked Sendable {
        struct State {
            var fd: Int64
            var destroyed: Bool = false
            var writeShutdown: Bool = false
            var paused: Bool = false
            var refed: Bool = true
            var activeOps: Int = 1 // Initial op held by connect/accept until read loop completes or destroy runs
            var readLoopStarted: Bool = false
            var finalized: Bool = false
            var onEventPin: HostRoot? = nil
            var idleTimeoutMs: Int32 = 0
            var lastActivityNs: UInt64 = ChamoisPlatform.monotonicNanoseconds()
            var timeoutFired: Bool = false
        }
        let id: Int64
        let loop: JSEventLoop
        let writeQueue: DispatchQueue
        let state: ChamoisLock<State>

        init(id: Int64, fd: Int64, loop: JSEventLoop, onEventPin: HostRoot?) {
            self.id = id
            self.loop = loop
            self.writeQueue = DispatchQueue(label: "chamois.net.sock.write.\(id)")
            var initState = State(fd: fd)
            initState.onEventPin = onEventPin
            self.state = ChamoisLock(initialState: initState)
        }
    }

    private struct RegistryState {
        var nextServerId: Int64 = 1
        var nextSocketId: Int64 = 1
        var servers: [Int64: ServerBox] = [:]
        var sockets: [Int64: SocketBox] = [:]
    }

    private static let registry = ChamoisLock<RegistryState>(initialState: RegistryState())

    private static func postSocketEvent(
        _ box: SocketBox,
        kind: String,
        buildArgs: @escaping @Sendable (JSVM) throws -> [JSValue]
    ) {
        box.state.withLock { s in
            guard !s.finalized, let pin = s.onEventPin else { return }
            box.loop.post { vm in
                let cb = vm.getRoot(pin)
                let cbMark = vm.pushTempRoot(cb)
                defer { vm.popTempRoots(to: cbMark) }
                let kVal = try vm.allocString(kind)
                let kIdx = vm.pushTempRoot(kVal)
                let extra = try buildArgs(vm)
                var allIndices: [Int] = [kIdx]
                for v in extra { allIndices.append(vm.pushTempRoot(v)) }
                let callArgs = allIndices.map { vm.tempRoot(at: $0) }
                _ = try vm.call(vm.tempRoot(at: cbMark), thisVal: .undefined, args: callArgs)
            }
        }
    }

    private static func finalizeSocketIfReady(_ box: SocketBox, hadError: Bool) {
        let finalizedInfo: (fd: Int64, pin: HostRoot?, wasRefed: Bool)? = box.state.withLock { s in
            guard s.destroyed && s.activeOps == 0 && !s.finalized else { return nil }
            s.finalized = true
            let fd = s.fd
            s.fd = -1
            let pin = s.onEventPin
            s.onEventPin = nil
            let wasRefed = s.refed
            s.refed = false
            return (fd, pin, wasRefed)
        }
        guard let info = finalizedInfo else { return }
        // Close the OS socket BEFORE notifying JS so port reuse / ECONNREFUSED checks never race closesocket().
        if info.fd >= 0 {
            ch_tcp_close(info.fd)
        }
        registry.withLock { _ = $0.sockets.removeValue(forKey: box.id) }
        let pin = info.pin
        let wasRefed = info.wasRefed
        box.loop.post { vm in
            defer {
                if let pin { vm.unpinRoot(pin) }
                if wasRefed { box.loop.endAsyncOp() }
            }
            if let pin {
                let cb = vm.getRoot(pin)
                let mark = vm.pushTempRoot(cb)
                defer { vm.popTempRoots(to: mark) }
                let kVal = try vm.allocString("closed")
                let kIdx = vm.pushTempRoot(kVal)
                _ = try vm.call(vm.tempRoot(at: mark), thisVal: .undefined, args: [vm.tempRoot(at: kIdx), .bool(hadError)])
            }
        }
    }

    private static func runSocketReadLoop(_ box: SocketBox) {
        var buf = [UInt8](repeating: 0, count: 65536)
        var readHadError = false
        while true {
            let snap: (fd: Int64, destroyed: Bool, paused: Bool, idleTimeoutMs: Int32, lastActivityNs: UInt64, timeoutFired: Bool) =
                box.state.withLock { s in
                    (s.fd, s.destroyed, s.paused, s.idleTimeoutMs, s.lastActivityNs, s.timeoutFired)
                }
            if snap.destroyed || snap.fd < 0 { break }

            if snap.idleTimeoutMs > 0 && !snap.timeoutFired {
                let now = ChamoisPlatform.monotonicNanoseconds()
                let elapsedNs = now >= snap.lastActivityNs ? (now - snap.lastActivityNs) : 0
                if elapsedNs >= UInt64(snap.idleTimeoutMs) * 1_000_000 {
                    let shouldFire = box.state.withLock { s -> Bool in
                        if s.destroyed || s.timeoutFired { return false }
                        s.timeoutFired = true
                        return true
                    }
                    if shouldFire {
                        postSocketEvent(box, kind: "timeout") { _ in [] }
                    }
                }
            }

            if snap.paused {
                ChamoisPlatform.sleepMicroseconds(10_000)
                continue
            }

            let ready = ch_tcp_wait_readable(snap.fd, 40)
            if ready == 0 {
                continue
            }
            if ready < 0 {
                let isDestroyed = box.state.withLock { $0.destroyed }
                if !isDestroyed {
                    readHadError = true
                    postSocketEvent(box, kind: "error") { vm in
                        let cVal = try vm.allocString("ECONNRESET")
                        let cIdx = vm.pushTempRoot(cVal)
                        let mVal = try vm.allocString("read ECONNRESET")
                        let mIdx = vm.pushTempRoot(mVal)
                        defer { vm.popTempRoots(to: cIdx) }
                        return [vm.tempRoot(at: cIdx), vm.tempRoot(at: mIdx)]
                    }
                }
                break
            }

            var errCode: Int32 = 0
            let n = buf.withUnsafeMutableBytes { raw in
                ch_tcp_recv(snap.fd, raw.baseAddress, raw.count, &errCode)
            }
            if n > 0 {
                box.state.withLock { s in
                    s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
                    s.timeoutFired = false
                }
                let chunk = Array(buf[0..<Int(n)])
                postSocketEvent(box, kind: "data") { vm in
                    let b = try NodeBuffer.makeBuffer(copying: chunk, vm: vm)
                    return [b]
                }
            } else if n == 0 {
                postSocketEvent(box, kind: "end") { _ in [] }
                break
            } else {
                let isDestroyed = box.state.withLock { $0.destroyed }
                if !isDestroyed {
                    readHadError = true
                    let codeName = netErrorName(errCode)
                    postSocketEvent(box, kind: "error") { vm in
                        let cVal = try vm.allocString(codeName)
                        let cIdx = vm.pushTempRoot(cVal)
                        let mVal = try vm.allocString("read \(codeName)")
                        let mIdx = vm.pushTempRoot(mVal)
                        defer { vm.popTempRoots(to: cIdx) }
                        return [vm.tempRoot(at: cIdx), vm.tempRoot(at: mIdx)]
                    }
                }
                break
            }
        }

        box.state.withLock { s in
            if s.activeOps > 0 { s.activeOps -= 1 }
        }
        finalizeSocketIfReady(box, hadError: readHadError)
    }

    // MARK: - Native Server Callbacks

    private nonisolated(unsafe) static let serverListenFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let portIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        let backIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        let cbIdx = vm.pushTempRoot(args.count >= 4 ? args[3] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let hostVal = vm.tempRoot(at: mark)
        let hostStr: String? = (hostVal.isString && !(vm.readString(hostVal) ?? "").isEmpty) ? vm.readString(hostVal) : nil
        let portNum = Int(vm.tempRoot(at: portIdx).asNumber ?? 0)
        let port = UInt16(clamping: max(0, portNum))
        let backlog = Int32(vm.tempRoot(at: backIdx).asNumber ?? 511)

        var localInfo = ChTcpAddrInfo()
        var errCode: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        let fd: Int64 = errBuf.withUnsafeMutableBufferPointer { ep in
            if let hostStr {
                return hostStr.withCString { ch_tcp_listen($0, port, backlog, &localInfo, &errCode, ep.baseAddress, ep.count) }
            } else {
                return ch_tcp_listen(nil, port, backlog, &localInfo, &errCode, ep.baseAddress, ep.count)
            }
        }

        let resObj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
        let rIdx = vm.pushTempRoot(resObj)

        if fd < 0 {
            let codeName = netErrorName(errCode)
            let msg = errBuf.withUnsafeBufferPointer { ptr -> String in
                ptr.baseAddress.map { String(cString: $0) } ?? codeName
            }
            try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "ok", value: .bool(false), vm: vm)
            try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "code", value: codeName, vm: vm)
            try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "message", value: "listen \(codeName): \(msg)", vm: vm)
            return vm.tempRoot(at: rIdx)
        }

        let loop = vm.ensureEventLoop()
        loop.beginAsyncOp()
        let onEventPin = vm.pinRoot(vm.tempRoot(at: cbIdx))
        let box = registry.withLock { reg -> ServerBox in
            let id = reg.nextServerId
            reg.nextServerId += 1
            let b = ServerBox(id: id, fd: fd, loop: loop, onEventPin: onEventPin)
            reg.servers[id] = b
            return b
        }

        HostThread.start(name: "chamois.net.server.\(box.id)") {
            while true {
                let snap = box.state.withLock { ($0.fd, $0.closed) }
                if snap.1 || snap.0 < 0 { break }
                let ready = ch_tcp_wait_readable_or_wakeup(snap.0, box.wakeup[0], box.wakeup[0] >= 0 ? -1 : 50)
                if ready == 0 { continue }
                if ready < 0 { break }

                var cLocal = ChTcpAddrInfo()
                var cPeer = ChTcpAddrInfo()
                var accErr: Int32 = 0
                let cfd = ch_tcp_accept(snap.0, &cLocal, &cPeer, &accErr)
                if cfd < 0 {
                    let isClosed = box.state.withLock { $0.closed }
                    if isClosed { break }
                    continue
                }

                // Register accepted socket before posting to JS (read loop starts on socketAttach).
                box.loop.beginAsyncOp()
                let sockId = registry.withLock { reg -> Int64 in
                    let sid = reg.nextSocketId
                    reg.nextSocketId += 1
                    let sbox = SocketBox(id: sid, fd: cfd, loop: box.loop, onEventPin: nil)
                    reg.sockets[sid] = sbox
                    return sid
                }
                let loc = cAddrToStrings(cLocal)
                let peer = cAddrToStrings(cPeer)
                box.state.withLock { s in
                    guard !s.finalized else { return }
                    box.loop.post { vm in
                        let cb = vm.getRoot(box.onEventPin)
                        let cbMark = vm.pushTempRoot(cb)
                        defer { vm.popTempRoots(to: cbMark) }
                        let ev = try vm.allocString("connection")
                        let evIdx = vm.pushTempRoot(ev)
                        let la = try vm.allocString(loc.address); let laIdx = vm.pushTempRoot(la)
                        let lf = try vm.allocString(loc.family); let lfIdx = vm.pushTempRoot(lf)
                        let pa = try vm.allocString(peer.address); let paIdx = vm.pushTempRoot(pa)
                        let pf = try vm.allocString(peer.family); let pfIdx = vm.pushTempRoot(pf)
                        _ = try vm.call(
                            vm.tempRoot(at: cbMark),
                            thisVal: .undefined,
                            args: [
                                vm.tempRoot(at: evIdx),
                                .number(Double(sockId)),
                                vm.tempRoot(at: laIdx),
                                .number(Double(loc.port)),
                                vm.tempRoot(at: lfIdx),
                                vm.tempRoot(at: paIdx),
                                .number(Double(peer.port)),
                                vm.tempRoot(at: pfIdx),
                            ]
                        )
                    }
                }
            }

            let closeInfo: (fd: Int64, wasRefed: Bool)? = box.state.withLock { s in
                guard !s.finalized else { return nil }
                s.finalized = true
                let fd = s.fd
                s.fd = -1
                let wasRefed = s.refed
                s.refed = false
                return (fd, wasRefed)
            }
            if let info = closeInfo {
                // Close the listening socket BEFORE posting "listenClosed" so server.close(cb)
                // sees the port fully closed in the kernel (no Winsock backlog RST race).
                if info.fd >= 0 { ch_tcp_close_listener(info.fd) }
                for end in box.wakeup { ch_fd_close(end) }
                registry.withLock { _ = $0.servers.removeValue(forKey: box.id) }
                let wasRefed = info.wasRefed
                box.loop.post { vm in
                    defer {
                        vm.unpinRoot(box.onEventPin)
                        if wasRefed { box.loop.endAsyncOp() }
                    }
                    let cb = vm.getRoot(box.onEventPin)
                    let cbMark = vm.pushTempRoot(cb)
                    defer { vm.popTempRoots(to: cbMark) }
                    let ev = try vm.allocString("listenClosed")
                    let evIdx = vm.pushTempRoot(ev)
                    _ = try vm.call(vm.tempRoot(at: cbMark), thisVal: .undefined, args: [vm.tempRoot(at: evIdx)])
                }
            } else {
                registry.withLock { _ = $0.servers.removeValue(forKey: box.id) }
            }
        }

        let loc = cAddrToStrings(localInfo)
        try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "ok", value: .bool(true), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "id", value: .number(Double(box.id)), vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "address", value: loc.address, vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "port", value: .number(Double(loc.port)), vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "family", value: loc.family, vm: vm)
        return vm.tempRoot(at: rIdx)
    }

    private nonisolated(unsafe) static let serverCloseFn: NativeFunction = { _, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        let id = Int64(idNum)
        guard let box = registry.withLock({ $0.servers[id] }) else { return .undefined }
        box.state.withLock { s in
            if s.closed { return }
            s.closed = true
            if !s.finalized { ch_wakeup_signal(box.wakeup[1]) }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let serverSetRefFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let wantRef = vm.isTruthy(args[1])
        guard let box = registry.withLock({ $0.servers[Int64(idNum)] }) else { return .undefined }
        box.state.withLock { s in
            guard !s.finalized else { return }
            if wantRef && !s.refed {
                s.refed = true
                box.loop.beginAsyncOp()
            } else if !wantRef && s.refed {
                s.refed = false
                box.loop.endAsyncOp()
            }
        }
        return .undefined
    }

    // MARK: - Native Socket Callbacks

    private nonisolated(unsafe) static let socketConnectFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let portIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        let timeoutIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        let cbIdx = vm.pushTempRoot(args.count >= 4 ? args[3] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let hostVal = vm.tempRoot(at: mark)
        let hostStr = (hostVal.isString ? vm.readString(hostVal) : nil) ?? "127.0.0.1"
        let port = UInt16(clamping: max(0, Int(vm.tempRoot(at: portIdx).asNumber ?? 0)))
        let timeoutMs = Int32(max(0, Int(vm.tempRoot(at: timeoutIdx).asNumber ?? 0)))

        let loop = vm.ensureEventLoop()
        loop.beginAsyncOp()
        let onEventPin = vm.pinRoot(vm.tempRoot(at: cbIdx))
        let box = registry.withLock { reg -> SocketBox in
            let id = reg.nextSocketId
            reg.nextSocketId += 1
            let b = SocketBox(id: id, fd: -1, loop: loop, onEventPin: onEventPin)
            reg.sockets[id] = b
            return b
        }

        HostThread.start(name: "chamois.net.client.\(box.id)") {
            var localInfo = ChTcpAddrInfo()
            var peerInfo = ChTcpAddrInfo()
            var errCode: Int32 = 0
            var errBuf = [CChar](repeating: 0, count: 256)
            let fd: Int64 = errBuf.withUnsafeMutableBufferPointer { ep in
                hostStr.withCString { ch_tcp_connect($0, port, timeoutMs, &localInfo, &peerInfo, &errCode, ep.baseAddress, ep.count) }
            }

            if fd < 0 {
                let codeName = netErrorName(errCode)
                let msg = errBuf.withUnsafeBufferPointer { ptr -> String in
                    ptr.baseAddress.map { String(cString: $0) } ?? codeName
                }
                let alreadyDestroyed = box.state.withLock { s -> Bool in
                    let d = s.destroyed
                    s.destroyed = true
                    if s.activeOps > 0 { s.activeOps -= 1 }
                    return d
                }
                if !alreadyDestroyed {
                    postSocketEvent(box, kind: "connectError") { vm in
                        let cVal = try vm.allocString(codeName)
                        let cIdx = vm.pushTempRoot(cVal)
                        let mVal = try vm.allocString("connect \(codeName) \(hostStr):\(port) (\(msg))")
                        let mIdx = vm.pushTempRoot(mVal)
                        defer { vm.popTempRoots(to: cIdx) }
                        return [vm.tempRoot(at: cIdx), vm.tempRoot(at: mIdx)]
                    }
                }
                finalizeSocketIfReady(box, hadError: !alreadyDestroyed)
                return
            }

            let destroyedBeforeReady = box.state.withLock { s -> Bool in
                if s.destroyed {
                    if s.activeOps > 0 { s.activeOps -= 1 }
                    return true
                }
                s.fd = fd
                s.readLoopStarted = true
                s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
                return false
            }
            if destroyedBeforeReady {
                ch_tcp_close(fd)
                finalizeSocketIfReady(box, hadError: false)
                return
            }

            let loc = cAddrToStrings(localInfo)
            let peer = cAddrToStrings(peerInfo)
            postSocketEvent(box, kind: "connect") { vm in
                let la = try vm.allocString(loc.address); let laIdx = vm.pushTempRoot(la)
                let lf = try vm.allocString(loc.family); let lfIdx = vm.pushTempRoot(lf)
                let pa = try vm.allocString(peer.address); let paIdx = vm.pushTempRoot(pa)
                let pf = try vm.allocString(peer.family); let pfIdx = vm.pushTempRoot(pf)
                defer { vm.popTempRoots(to: laIdx) }
                return [
                    vm.tempRoot(at: laIdx),
                    .number(Double(loc.port)),
                    vm.tempRoot(at: lfIdx),
                    vm.tempRoot(at: paIdx),
                    .number(Double(peer.port)),
                    vm.tempRoot(at: pfIdx),
                ]
            }

            runSocketReadLoop(box)
        }

        return .number(Double(box.id))
    }

    private nonisolated(unsafe) static let socketAttachFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let sockId = Int64(idNum)
        let cbMark = vm.pushTempRoot(args[1])
        defer { vm.popTempRoots(to: cbMark) }
        guard let box = registry.withLock({ $0.sockets[sockId] }) else { return .undefined }

        let pin = vm.pinRoot(vm.tempRoot(at: cbMark))
        let shouldStart = box.state.withLock { s -> Bool in
            if s.finalized || s.destroyed || s.readLoopStarted {
                return false
            }
            s.onEventPin = pin
            s.readLoopStarted = true
            s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
            return true
        }
        if !shouldStart {
            vm.unpinRoot(pin)
            return .undefined
        }

        HostThread.start(name: "chamois.net.accepted.\(box.id)") {
            runSocketReadLoop(box)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let socketWriteFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let sockId = Int64(idNum)
        let dataMark = vm.pushTempRoot(args[1])
        let cbIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        defer { vm.popTempRoots(to: dataMark) }

        let bytes: [UInt8]
        if let raw = try NodeHelper.extractBytes(from: vm.tempRoot(at: dataMark), vm: vm) {
            bytes = raw
        } else {
            let s = try vm.toJSString(vm.tempRoot(at: dataMark))
            bytes = Array(s.utf8)
        }

        let cbPin: HostRoot? = vm.isCallable(vm.tempRoot(at: cbIdx)) ? vm.pinRoot(vm.tempRoot(at: cbIdx)) : nil

        guard let box = registry.withLock({ $0.sockets[sockId] }) else {
            if let cbPin {
                let loop = vm.ensureEventLoop()
                loop.post { vm in
                    defer { vm.unpinRoot(cbPin) }
                    let fn = vm.getRoot(cbPin)
                    let fIdx = vm.pushTempRoot(fn)
                    let code = try vm.allocString("ERR_SOCKET_CLOSED")
                    let cIdx = vm.pushTempRoot(code)
                    defer { vm.popTempRoots(to: fIdx) }
                    _ = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [vm.tempRoot(at: cIdx)])
                }
            }
            return .undefined
        }

        box.writeQueue.async {
            let fdToUse = box.state.withLock { s -> Int64 in
                if s.destroyed || s.writeShutdown || s.fd < 0 { return -1 }
                s.activeOps += 1
                return s.fd
            }
            if fdToUse < 0 {
                if let cbPin {
                    box.loop.post { vm in
                        defer { vm.unpinRoot(cbPin) }
                        let fn = vm.getRoot(cbPin)
                        let fIdx = vm.pushTempRoot(fn)
                        let code = try vm.allocString("EPIPE")
                        let cIdx = vm.pushTempRoot(code)
                        defer { vm.popTempRoots(to: fIdx) }
                        _ = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [vm.tempRoot(at: cIdx)])
                    }
                }
                return
            }

            var errCode: Int32 = 0
            let sent: Int64 = bytes.withUnsafeBytes { raw in
                ch_tcp_send_all(fdToUse, raw.baseAddress, raw.count, &errCode)
            }
            let writeFailed = sent < 0
            let errName = writeFailed ? netErrorName(errCode) : nil

            box.state.withLock { s in
                if s.activeOps > 0 { s.activeOps -= 1 }
                if !writeFailed {
                    s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
                    s.timeoutFired = false
                }
            }
            finalizeSocketIfReady(box, hadError: writeFailed)

            if let cbPin {
                box.loop.post { vm in
                    defer { vm.unpinRoot(cbPin) }
                    let fn = vm.getRoot(cbPin)
                    let fIdx = vm.pushTempRoot(fn)
                    defer { vm.popTempRoots(to: fIdx) }
                    if let errName {
                        let code = try vm.allocString(errName)
                        let cIdx = vm.pushTempRoot(code)
                        _ = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [vm.tempRoot(at: cIdx)])
                    } else {
                        _ = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [.null, .number(Double(bytes.count))])
                    }
                }
            }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let socketShutdownWriteFn: NativeFunction = { vm, _, args in
        guard args.count >= 1, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let sockId = Int64(idNum)
        let cbMark = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: cbMark) }
        let cbPin: HostRoot? = vm.isCallable(vm.tempRoot(at: cbMark)) ? vm.pinRoot(vm.tempRoot(at: cbMark)) : nil

        guard let box = registry.withLock({ $0.sockets[sockId] }) else {
            if let cbPin {
                let loop = vm.ensureEventLoop()
                loop.post { vm in
                    defer { vm.unpinRoot(cbPin) }
                    _ = try vm.call(vm.getRoot(cbPin), thisVal: .undefined, args: [])
                }
            }
            return .undefined
        }

        box.writeQueue.async {
            let fdToShut = box.state.withLock { s -> Int64 in
                if s.destroyed || s.writeShutdown || s.fd < 0 { return -1 }
                s.writeShutdown = true
                return s.fd
            }
            if fdToShut >= 0 {
                ch_tcp_shutdown_write(fdToShut)
            }
            if let cbPin {
                box.loop.post { vm in
                    defer { vm.unpinRoot(cbPin) }
                    _ = try vm.call(vm.getRoot(cbPin), thisVal: .undefined, args: [])
                }
            }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let socketDestroyFn: NativeFunction = { vm, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        let hadError = args.count >= 2 ? vm.isTruthy(args[1]) : false
        guard let box = registry.withLock({ $0.sockets[Int64(idNum)] }) else { return .undefined }

        let fdToWake = box.state.withLock { s -> Int64 in
            let wasDestroyed = s.destroyed
            s.destroyed = true
            // If read loop was never started (destroyed before attach), release initial activeOps slot.
            if !wasDestroyed && !s.readLoopStarted && s.fd >= 0 && s.activeOps > 0 {
                s.activeOps -= 1
            }
            return s.fd
        }
        if fdToWake >= 0 {
            ch_tcp_shutdown_both(fdToWake)
        }
        finalizeSocketIfReady(box, hadError: hadError)
        return .undefined
    }

    private nonisolated(unsafe) static let socketSetPausedFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let paused = vm.isTruthy(args[1])
        if let box = registry.withLock({ $0.sockets[Int64(idNum)] }) {
            box.state.withLock { $0.paused = paused }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let socketSetNoDelayFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let enable: Int32 = vm.isTruthy(args[1]) ? 1 : 0
        if let box = registry.withLock({ $0.sockets[Int64(idNum)] }) {
            let fd = box.state.withLock { $0.destroyed ? -1 : $0.fd }
            if fd >= 0 { _ = ch_tcp_set_nodelay(fd, enable) }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let socketSetKeepAliveFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let enable: Int32 = vm.isTruthy(args[1]) ? 1 : 0
        if let box = registry.withLock({ $0.sockets[Int64(idNum)] }) {
            let fd = box.state.withLock { $0.destroyed ? -1 : $0.fd }
            if fd >= 0 { _ = ch_tcp_set_keepalive(fd, enable) }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let socketSetTimeoutFn: NativeFunction = { _, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let ms = Int32(max(0, Int(args[1].asNumber ?? 0)))
        if let box = registry.withLock({ $0.sockets[Int64(idNum)] }) {
            box.state.withLock { s in
                s.idleTimeoutMs = ms
                s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
                s.timeoutFired = false
            }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let socketSetRefFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let wantRef = vm.isTruthy(args[1])
        guard let box = registry.withLock({ $0.sockets[Int64(idNum)] }) else { return .undefined }
        box.state.withLock { s in
            guard !s.finalized else { return }
            if wantRef && !s.refed {
                s.refed = true
                box.loop.beginAsyncOp()
            } else if !wantRef && s.refed {
                s.refed = false
                box.loop.endAsyncOp()
            }
        }
        return .undefined
    }

    // MARK: - JS Module Assembly

    @discardableResult
    static func ensureNetModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject { return existing }

        let eeCtor = try NodeEvents.ensureEventEmitter(on: vm)
        let eeMark = vm.pushTempRoot(eeCtor)
        let streamMod = try NodeStream.ensureStreamModule(on: vm)
        let smIdx = vm.pushTempRoot(streamMod)
        let duplexCtor = try vm.getPropertyThrowing(vm.tempRoot(at: smIdx), atomId: vm.internAtom("Duplex"))
        let dupIdx = vm.pushTempRoot(duplexCtor)
        let bufCtor = try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
        let bufIdx = vm.pushTempRoot(bufCtor)
        defer { vm.popTempRoots(to: eeMark) }

        let bridge = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
        let bIdx = vm.pushTempRoot(bridge)
        let b = { vm.tempRoot(at: bIdx) }
        try NodeHelper.defineMethod(on: b(), name: "serverListen", length: 4, snapshotKey: "chamois.node.net.serverListen", vm: vm, serverListenFn)
        try NodeHelper.defineMethod(on: b(), name: "serverClose", length: 1, snapshotKey: "chamois.node.net.serverClose", vm: vm, serverCloseFn)
        try NodeHelper.defineMethod(on: b(), name: "serverSetRef", length: 2, snapshotKey: "chamois.node.net.serverSetRef", vm: vm, serverSetRefFn)
        try NodeHelper.defineMethod(on: b(), name: "socketConnect", length: 4, snapshotKey: "chamois.node.net.socketConnect", vm: vm, socketConnectFn)
        try NodeHelper.defineMethod(on: b(), name: "socketAttach", length: 2, snapshotKey: "chamois.node.net.socketAttach", vm: vm, socketAttachFn)
        try NodeHelper.defineMethod(on: b(), name: "socketWrite", length: 3, snapshotKey: "chamois.node.net.socketWrite", vm: vm, socketWriteFn)
        try NodeHelper.defineMethod(on: b(), name: "socketShutdownWrite", length: 2, snapshotKey: "chamois.node.net.socketShutdownWrite", vm: vm, socketShutdownWriteFn)
        try NodeHelper.defineMethod(on: b(), name: "socketDestroy", length: 2, snapshotKey: "chamois.node.net.socketDestroy", vm: vm, socketDestroyFn)
        try NodeHelper.defineMethod(on: b(), name: "socketSetPaused", length: 2, snapshotKey: "chamois.node.net.socketSetPaused", vm: vm, socketSetPausedFn)
        try NodeHelper.defineMethod(on: b(), name: "socketSetNoDelay", length: 2, snapshotKey: "chamois.node.net.socketSetNoDelay", vm: vm, socketSetNoDelayFn)
        try NodeHelper.defineMethod(on: b(), name: "socketSetKeepAlive", length: 2, snapshotKey: "chamois.node.net.socketSetKeepAlive", vm: vm, socketSetKeepAliveFn)
        try NodeHelper.defineMethod(on: b(), name: "socketSetTimeout", length: 2, snapshotKey: "chamois.node.net.socketSetTimeout", vm: vm, socketSetTimeoutFn)
        try NodeHelper.defineMethod(on: b(), name: "socketSetRef", length: 2, snapshotKey: "chamois.node.net.socketSetRef", vm: vm, socketSetRefFn)

        let factory = try vm.evaluate("""
        (function buildNetModule(EventEmitter, Duplex, BufferCtor, native) {
            function scheduleTick(fn) {
                if (typeof queueMicrotask === "function") queueMicrotask(fn);
                else Promise.resolve().then(fn);
            }

            function makeNetError(code, message, syscall) {
                var err = new Error(message || code);
                err.code = code;
                if (syscall) err.syscall = syscall;
                return err;
            }

            // ---------------------------------------------------------------
            // IPv4 / IPv6 validators
            // ---------------------------------------------------------------
            function isIPv4(input) {
                if (typeof input !== "string") return false;
                var parts = input.split(".");
                if (parts.length !== 4) return false;
                for (var i = 0; i < 4; i++) {
                    var p = parts[i];
                    if (p.length === 0 || p.length > 3) return false;
                    if (p.length > 1 && p[0] === "0") return false;
                    var n = 0;
                    for (var j = 0; j < p.length; j++) {
                        var c = p.charCodeAt(j);
                        if (c < 48 || c > 57) return false;
                        n = n * 10 + (c - 48);
                    }
                    if (n > 255) return false;
                }
                return true;
            }

            function isIPv6(input) {
                if (typeof input !== "string" || input.length < 2) return false;
                var s = input;
                var zoneIdx = s.indexOf("%");
                if (zoneIdx >= 0) s = s.slice(0, zoneIdx);
                var doubleIdx = s.indexOf("::");
                if (doubleIdx >= 0 && s.indexOf("::", doubleIdx + 2) >= 0) return false;
                var groups;
                if (doubleIdx >= 0) {
                    var left = doubleIdx === 0 ? [] : s.slice(0, doubleIdx).split(":");
                    var right = doubleIdx + 2 === s.length ? [] : s.slice(doubleIdx + 2).split(":");
                    groups = left.concat(right);
                    var hasV4Tail = right.length > 0 && right[right.length - 1].indexOf(".") >= 0;
                    var count = groups.length + (hasV4Tail ? 1 : 0);
                    if (count >= 8) return false;
                } else {
                    groups = s.split(":");
                    var hasV4 = groups.length > 0 && groups[groups.length - 1].indexOf(".") >= 0;
                    if (hasV4) {
                        if (groups.length !== 7) return false;
                    } else if (groups.length !== 8) {
                        return false;
                    }
                }
                for (var i = 0; i < groups.length; i++) {
                    var g = groups[i];
                    if (i === groups.length - 1 && g.indexOf(".") >= 0) {
                        if (!isIPv4(g)) return false;
                        continue;
                    }
                    if (g.length === 0 || g.length > 4) return false;
                    for (var j = 0; j < g.length; j++) {
                        var ch = g.charCodeAt(j);
                        var isHex = (ch >= 48 && ch <= 57) || (ch >= 65 && ch <= 70) || (ch >= 97 && ch <= 102);
                        if (!isHex) return false;
                    }
                }
                return true;
            }

            function isIP(input) {
                if (isIPv4(input)) return 4;
                if (isIPv6(input)) return 6;
                return 0;
            }

            // ---------------------------------------------------------------
            // Socket (extends Duplex)
            // ---------------------------------------------------------------
            class Socket extends Duplex {
                constructor(opts) {
                    var o = opts || {};
                    super(Object.assign({ allowHalfOpen: false, emitClose: false, autoDestroy: false }, o));
                    this.allowHalfOpen = Boolean(o.allowHalfOpen);
                    this._sockId = 0;
                    this._nativeClosed = false;
                    this._eofReceived = false;
                    this._hadError = false;
                    this._pendingNoDelay = null;
                    this._pendingKeepAlive = null;
                    this._pendingTimeoutMs = 0;
                    this._preConnectQueue = [];
                    this._refed = true;
                    this.connecting = false;
                    this.pending = true;
                    this.bytesRead = 0;
                    this.bytesWritten = 0;
                    this.localAddress = undefined;
                    this.localPort = undefined;
                    this.localFamily = undefined;
                    this.remoteAddress = undefined;
                    this.remotePort = undefined;
                    this.remoteFamily = undefined;
                    this.timeout = undefined;
                    this._server = null;
                }

                get readyState() {
                    if (this.connecting) return "opening";
                    if (this.destroyed || this._nativeClosed) return "closed";
                    if (this.readable && this.writable) return "open";
                    if (this.readable) return "readOnly";
                    if (this.writable) return "writeOnly";
                    return "closed";
                }

                address() {
                    if (!this.localAddress && this.localPort === undefined) return {};
                    return {
                        port: this.localPort,
                        family: this.localFamily || "IPv4",
                        address: this.localAddress || "127.0.0.1"
                    };
                }

                _applyPendingOptions() {
                    if (!this._sockId) return;
                    if (this._pendingNoDelay !== null) native.socketSetNoDelay(this._sockId, this._pendingNoDelay);
                    if (this._pendingKeepAlive !== null) native.socketSetKeepAlive(this._sockId, this._pendingKeepAlive);
                    if (this._pendingTimeoutMs > 0) native.socketSetTimeout(this._sockId, this._pendingTimeoutMs);
                    if (!this._refed) native.socketSetRef(this._sockId, false);
                }

                _handleNativeEvent(kind, a, b, c, d, e, f) {
                    if (kind === "connect") {
                        this.connecting = false;
                        this.pending = false;
                        this.localAddress = a;
                        this.localPort = b;
                        this.localFamily = c;
                        this.remoteAddress = d;
                        this.remotePort = e;
                        this.remoteFamily = f;
                        this._applyPendingOptions();
                        this.emit("connect");
                        this.emit("ready");
                        if (this._preConnectQueue.length > 0 && !this.destroyed) {
                            var queued = this._preConnectQueue;
                            this._preConnectQueue = [];
                            for (var qi = 0; qi < queued.length; qi++) {
                                var q = queued[qi];
                                if (q.kind === "write") {
                                    this._write(q.chunk, q.encoding, q.cb);
                                } else if (q.kind === "final") {
                                    this._final(q.cb);
                                }
                            }
                        }
                    } else if (kind === "connectError") {
                        this.connecting = false;
                        this._hadError = true;
                        var cerr = makeNetError(a, b, "connect");
                        var failedQ = this._preConnectQueue;
                        this._preConnectQueue = [];
                        this._readableState.errored = cerr;
                        this._writableState.errored = cerr;
                        this._readableState.destroyed = true;
                        this._writableState.destroyed = true;
                        for (var fi = 0; fi < failedQ.length; fi++) {
                            if (typeof failedQ[fi].cb === "function") failedQ[fi].cb(cerr);
                        }
                        this.emit("error", cerr);
                    } else if (kind === "data") {
                        if (this.destroyed) return;
                        this.bytesRead += a.length;
                        var keepFlow = this.push(a);
                        if (!keepFlow && this._sockId) {
                            native.socketSetPaused(this._sockId, true);
                        }
                    } else if (kind === "end") {
                        this._eofReceived = true;
                        this.push(null);
                        if (!this.allowHalfOpen && !this.writableEnded && !this.destroyed) {
                            this.end();
                        } else if (this.writableFinished && !this.destroyed) {
                            this.destroy();
                        }
                    } else if (kind === "timeout") {
                        if (!this.destroyed) this.emit("timeout");
                    } else if (kind === "error") {
                        if (!this.destroyed) {
                            this._hadError = true;
                            this.destroy(makeNetError(a, b, "read"));
                        }
                    } else if (kind === "closed") {
                        if (!this._nativeClosed) {
                            this._nativeClosed = true;
                            this._sockId = 0;
                            this._readableState.destroyed = true;
                            this._writableState.destroyed = true;
                            this._readableState.closed = true;
                            this._writableState.closed = true;
                            var hadErr = Boolean(a || this._hadError);
                            if (this._server) {
                                this._server._onSocketClosed(this);
                            }
                            this.emit("close", hadErr);
                        }
                    }
                }

                _attachAccepted(sockId, localAddr, localPort, localFam, peerAddr, peerPort, peerFam, server) {
                    this._sockId = sockId;
                    this._server = server;
                    this.connecting = false;
                    this.pending = false;
                    this.localAddress = localAddr;
                    this.localPort = localPort;
                    this.localFamily = localFam;
                    this.remoteAddress = peerAddr;
                    this.remotePort = peerPort;
                    this.remoteFamily = peerFam;
                    var self = this;
                    native.socketAttach(sockId, function(kind, a, b, c, d, e, f) {
                        self._handleNativeEvent(kind, a, b, c, d, e, f);
                    });
                }

                connect() {
                    var args = Array.prototype.slice.call(arguments);
                    var opts = {};
                    var cb = null;
                    if (args.length > 0 && typeof args[args.length - 1] === "function") {
                        cb = args.pop();
                    }
                    if (args.length > 0 && typeof args[0] === "object" && args[0] !== null) {
                        opts = args[0];
                    } else {
                        opts.port = Number(args[0]);
                        if (args.length >= 2 && typeof args[1] === "string") opts.host = args[1];
                    }
                    var port = Number(opts.port);
                    if (!Number.isFinite(port) || port < 0 || port > 65535) {
                        throw makeNetError("ERR_SOCKET_BAD_PORT", "Port should be >= 0 and < 65536", "connect");
                    }
                    var host = opts.host || "127.0.0.1";
                    var connectTimeout = typeof opts.timeout === "number" ? opts.timeout : 0;
                    if (opts.noDelay !== undefined) this._pendingNoDelay = Boolean(opts.noDelay);
                    if (opts.keepAlive !== undefined) this._pendingKeepAlive = Boolean(opts.keepAlive);
                    if (cb) this.once("connect", cb);

                    this.connecting = true;
                    this.pending = true;

                    var self = this;
                    this._sockId = native.socketConnect(host, port, connectTimeout, function(kind, a, b, c, d, e, f) {
                        self._handleNativeEvent(kind, a, b, c, d, e, f);
                    });
                    return this;
                }

                _read(size) {
                    if (this._sockId) {
                        native.socketSetPaused(this._sockId, false);
                    }
                }

                pause() {
                    if (this._sockId) native.socketSetPaused(this._sockId, true);
                    return super.pause();
                }

                resume() {
                    if (this._sockId) native.socketSetPaused(this._sockId, false);
                    return super.resume();
                }

                _write(chunk, encoding, cb) {
                    var buf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk, encoding || "utf8");
                    if (this.connecting) {
                        this._preConnectQueue.push({ kind: "write", chunk: buf, encoding: "buffer", cb: cb });
                        return;
                    }
                    if (!this._sockId) {
                        cb(makeNetError("ERR_SOCKET_CLOSED", "Socket is closed", "write"));
                        return;
                    }
                    var self = this;
                    native.socketWrite(this._sockId, buf, function(errCode, written) {
                        if (errCode) {
                            self._hadError = true;
                            cb(makeNetError(errCode, "write " + errCode, "write"));
                        } else {
                            self.bytesWritten += (written || buf.length);
                            cb(null);
                        }
                    });
                }

                _final(cb) {
                    if (this.connecting) {
                        this._preConnectQueue.push({ kind: "final", cb: cb });
                        return;
                    }
                    var self = this;
                    if (!this._sockId) {
                        cb(null);
                        return;
                    }
                    native.socketShutdownWrite(this._sockId, function() {
                        cb(null);
                        if (self._eofReceived && !self.destroyed) {
                            self.destroy();
                        }
                    });
                }

                _destroy(err, cb) {
                    if (err) this._hadError = true;
                    this._preConnectQueue = [];
                    var sid = this._sockId;
                    if (sid) {
                        native.socketDestroy(sid, Boolean(err || this._hadError));
                    } else if (!this._nativeClosed) {
                        this._nativeClosed = true;
                        if (this._server) this._server._onSocketClosed(this);
                        var self = this;
                        scheduleTick(function() {
                            if (err) self.emit("error", err);
                            self.emit("close", Boolean(err || self._hadError));
                        });
                        return;
                    }
                    // Emit error synchronously-next-tick via Duplex.destroy; native "closed" emits 'close'.
                    if (err) {
                        var self2 = this;
                        scheduleTick(function() { self2.emit("error", err); });
                    }
                }

                destroySoon() {
                    if (this.writable) this.end();
                    if (this.writableFinished) this.destroy();
                    else this.once("finish", () => this.destroy());
                }

                setNoDelay(enable) {
                    var val = enable === undefined ? true : Boolean(enable);
                    this._pendingNoDelay = val;
                    if (this._sockId) native.socketSetNoDelay(this._sockId, val);
                    return this;
                }

                setKeepAlive(enable, initialDelay) {
                    var val = Boolean(enable);
                    this._pendingKeepAlive = val;
                    if (this._sockId) native.socketSetKeepAlive(this._sockId, val);
                    return this;
                }

                setTimeout(timeoutMs, cb) {
                    var ms = Number(timeoutMs) || 0;
                    if (ms < 0) ms = 0;
                    this.timeout = ms > 0 ? ms : undefined;
                    this._pendingTimeoutMs = ms;
                    if (typeof cb === "function") this.once("timeout", cb);
                    if (this._sockId) native.socketSetTimeout(this._sockId, ms);
                    return this;
                }

                ref() {
                    this._refed = true;
                    if (this._sockId) native.socketSetRef(this._sockId, true);
                    return this;
                }

                unref() {
                    this._refed = false;
                    if (this._sockId) native.socketSetRef(this._sockId, false);
                    return this;
                }
            }

            // ---------------------------------------------------------------
            // Server (extends EventEmitter)
            // ---------------------------------------------------------------
            class Server extends EventEmitter {
                constructor(options, connectionListener) {
                    super();
                    if (typeof options === "function") {
                        connectionListener = options;
                        options = {};
                    }
                    options = options || {};
                    this._allowHalfOpen = Boolean(options.allowHalfOpen);
                    this._pauseOnConnect = Boolean(options.pauseOnConnect);
                    this._serverId = 0;
                    this._addr = null;
                    this._connections = new Set();
                    this._closing = false;
                    this._listenClosed = true;
                    this._closeEmitted = false;
                    this._refed = true;
                    this.listening = false;
                    this.maxConnections = undefined;
                    if (typeof connectionListener === "function") {
                        this.on("connection", connectionListener);
                    }
                }

                listen() {
                    var args = Array.prototype.slice.call(arguments);
                    var cb = null;
                    if (args.length > 0 && typeof args[args.length - 1] === "function") {
                        cb = args.pop();
                    }
                    var port = 0;
                    var host = "";
                    var backlog = 511;
                    if (args.length > 0 && typeof args[0] === "object" && args[0] !== null) {
                        var o = args[0];
                        if (o.port !== undefined) port = Number(o.port);
                        if (typeof o.host === "string") host = o.host;
                        if (typeof o.backlog === "number") backlog = o.backlog;
                    } else {
                        if (args.length >= 1 && args[0] !== undefined) port = Number(args[0]);
                        if (args.length >= 2) {
                            if (typeof args[1] === "string") {
                                host = args[1];
                                if (args.length >= 3 && typeof args[2] === "number") backlog = args[2];
                            } else if (typeof args[1] === "number") {
                                backlog = args[1];
                            }
                        }
                    }
                    if (!Number.isFinite(port) || port < 0 || port > 65535) {
                        throw makeNetError("ERR_SOCKET_BAD_PORT", "Port should be >= 0 and < 65536", "listen");
                    }
                    if (cb) this.once("listening", cb);

                    var self = this;
                    this._closing = false;
                    this._closeEmitted = false;
                    var res = native.serverListen(host, port, backlog, function(kind, sockId, la, lp, lf, pa, pp, pf) {
                        if (kind === "connection") {
                            var sock = new Socket({ allowHalfOpen: self._allowHalfOpen });
                            if (self._pauseOnConnect) sock.pause();
                            if (self.maxConnections !== undefined && self._connections.size >= self.maxConnections) {
                                native.socketDestroy(sockId, false);
                                return;
                            }
                            self._connections.add(sock);
                            sock._attachAccepted(sockId, la, lp, lf, pa, pp, pf, self);
                            self.emit("connection", sock);
                        } else if (kind === "listenClosed") {
                            self._listenClosed = true;
                            self._serverId = 0;
                            self._maybeEmitClose();
                        }
                    });

                    if (!res || !res.ok) {
                        var err = makeNetError(res ? res.code : "EIO", res ? res.message : "listen failed", "listen");
                        scheduleTick(function() { self.emit("error", err); });
                        return this;
                    }

                    this._serverId = res.id;
                    this._listenClosed = false;
                    this.listening = true;
                    this._addr = { address: res.address, family: res.family, port: res.port };
                    if (!this._refed) native.serverSetRef(this._serverId, false);
                    scheduleTick(function() {
                        if (self.listening) self.emit("listening");
                    });
                    return this;
                }

                address() {
                    if (!this.listening && !this._addr) return null;
                    return this._addr ? { address: this._addr.address, family: this._addr.family, port: this._addr.port } : null;
                }

                getConnections(cb) {
                    var count = this._connections.size;
                    if (typeof cb === "function") {
                        scheduleTick(function() { cb(null, count); });
                    }
                    return this;
                }

                _onSocketClosed(sock) {
                    this._connections.delete(sock);
                    if (this._closing) {
                        this._maybeEmitClose();
                    }
                }

                _maybeEmitClose() {
                    if (!this._closing || !this._listenClosed || this._connections.size > 0 || this._closeEmitted) return;
                    this._closeEmitted = true;
                    this.listening = false;
                    this._addr = null;
                    this.emit("close");
                }

                close(cb) {
                    if (typeof cb === "function") {
                        if (this._closeEmitted) {
                            scheduleTick(cb);
                        } else {
                            this.once("close", cb);
                        }
                    }
                    if (!this.listening && !this._serverId) {
                        if (!this._closeEmitted) {
                            this._closing = true;
                            this._listenClosed = true;
                            var self = this;
                            scheduleTick(function() { self._maybeEmitClose(); });
                        }
                        return this;
                    }
                    this._closing = true;
                    this.listening = false;
                    if (this._serverId) {
                        native.serverClose(this._serverId);
                    } else {
                        this._maybeEmitClose();
                    }
                    return this;
                }

                closeAllConnections() {
                    var list = Array.from(this._connections);
                    for (var i = 0; i < list.length; i++) {
                        list[i].destroy();
                    }
                }

                ref() {
                    this._refed = true;
                    if (this._serverId) native.serverSetRef(this._serverId, true);
                    return this;
                }

                unref() {
                    this._refed = false;
                    if (this._serverId) native.serverSetRef(this._serverId, false);
                    return this;
                }
            }

            function createServer(options, connectionListener) {
                return new Server(options, connectionListener);
            }

            function connect() {
                var sock = new Socket();
                return sock.connect.apply(sock, arguments);
            }

            return {
                Server: Server,
                Socket: Socket,
                Stream: Socket,
                createServer: createServer,
                connect: connect,
                createConnection: connect,
                isIP: isIP,
                isIPv4: isIPv4,
                isIPv6: isIPv6
            };
        })
        """, moduleName: "<node:net>")

        let fIdx = vm.pushTempRoot(factory)
        let mod = try vm.call(
            vm.tempRoot(at: fIdx),
            thisVal: .undefined,
            args: [vm.tempRoot(at: eeMark), vm.tempRoot(at: dupIdx), vm.tempRoot(at: bufIdx), vm.tempRoot(at: bIdx)]
        )
        let mIdx = vm.pushTempRoot(mod)
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }
}
