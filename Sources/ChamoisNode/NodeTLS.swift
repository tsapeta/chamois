import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Dispatch

/// Implements `node:tls` (`TLSSocket`, `Server`, `createServer`, `connect`, `createSecureContext`,
/// `DEFAULT_MIN_VERSION`, `DEFAULT_MAX_VERSION`, `rootCertificates`) backed by `ChamoisCore/ChamoisTLS.swift`
/// (Apple `Network.framework` + `Security.framework`, Linux runtime-loaded OpenSSL, Windows Schannel + CNG)
/// and `node:stream`'s `Duplex`.
/// Gated by `NodeBuiltinsOptions.enableNet` (disabled in `.sandboxed`) and 100% snapshot-safe.
enum NodeTLS {
    private static let cacheKey = "__ch_node_tls_mod"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        try ensureTLSModule(on: vm)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.tls.serverListen"] = serverListenFn
        map["chamois.node.tls.serverClose"] = serverCloseFn
        map["chamois.node.tls.serverSetRef"] = serverSetRefFn
        map["chamois.node.tls.socketConnect"] = socketConnectFn
        map["chamois.node.tls.socketAttach"] = socketAttachFn
        map["chamois.node.tls.socketWrite"] = socketWriteFn
        map["chamois.node.tls.socketShutdownWrite"] = socketShutdownWriteFn
        map["chamois.node.tls.socketDestroy"] = socketDestroyFn
        map["chamois.node.tls.socketSetPaused"] = socketSetPausedFn
        map["chamois.node.tls.socketSetNoDelay"] = socketSetNoDelayFn
        map["chamois.node.tls.socketSetKeepAlive"] = socketSetKeepAliveFn
        map["chamois.node.tls.socketSetTimeout"] = socketSetTimeoutFn
        map["chamois.node.tls.socketSetRef"] = socketSetRefFn
    }

    // MARK: - Native Server & Socket Registries

    private final class TLSServerBox: @unchecked Sendable {
        struct State {
            var server: ChamoisTLSServer?
            var closed: Bool = false
            var refed: Bool = true
            var finalized: Bool = false
        }
        let id: Int64
        let loop: JSEventLoop
        let onEventPin: HostRoot
        let state: ChamoisLock<State>

        init(id: Int64, server: ChamoisTLSServer, loop: JSEventLoop, onEventPin: HostRoot) {
            self.id = id
            self.loop = loop
            self.onEventPin = onEventPin
            self.state = ChamoisLock(initialState: State(server: server))
        }
    }

    private final class TLSSocketBox: @unchecked Sendable {
        struct State {
            var conn: ChamoisTLSConnection?
            var destroyed: Bool = false
            var writeShutdown: Bool = false
            var paused: Bool = false
            var refed: Bool = true
            var activeOps: Int = 1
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

        init(id: Int64, conn: ChamoisTLSConnection?, loop: JSEventLoop, onEventPin: HostRoot?) {
            self.id = id
            self.loop = loop
            self.writeQueue = DispatchQueue(label: "chamois.tls.sock.write.\(id)")
            var initState = State(conn: conn)
            initState.onEventPin = onEventPin
            self.state = ChamoisLock(initialState: initState)
        }
    }

    private struct RegistryState {
        var nextServerId: Int64 = 1
        var nextSocketId: Int64 = 1
        var servers: [Int64: TLSServerBox] = [:]
        var sockets: [Int64: TLSSocketBox] = [:]
    }

    private static let registry = ChamoisLock<RegistryState>(initialState: RegistryState())

    // MARK: - PEM / Option Extraction Helpers

    private static func extractPEMData(_ val: JSValue, vm: JSVM) throws -> [UInt8]? {
        if val.isUndefined || val.isNull { return nil }
        let vIdx = vm.pushTempRoot(val)
        defer { vm.popTempRoots(to: vIdx) }
        let v = vm.tempRoot(at: vIdx)
        if v.isString {
            let s = try vm.toJSString(v)
            return s.isEmpty ? nil : Array(s.utf8)
        }
        if let bytes = try NodeHelper.extractBytes(from: v, vm: vm) {
            return bytes.isEmpty ? nil : bytes
        }
        if v.isObject, let ptr = v.asPtr, !ptr.isNull {
            vm.syncFromC()
            if UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_ARRAY {
                let len = Int((try vm.getPropertyThrowing(vm.tempRoot(at: vIdx), atomId: vm.internAtom("length"))).asNumber ?? 0)
                var combined: [UInt8] = []
                for i in 0..<len {
                    let elem = try vm.getPropertyThrowing(vm.tempRoot(at: vIdx), atomId: vm.internAtom(String(i)))
                    if let part = try extractPEMData(elem, vm: vm) {
                        if !combined.isEmpty { combined.append(0x0A) }
                        combined.append(contentsOf: part)
                    }
                }
                return combined.isEmpty ? nil : combined
            }
        }
        return nil
    }

    private static func extractStringArray(_ val: JSValue, vm: JSVM) throws -> [String] {
        guard val.isObject else { return [] }
        let vIdx = vm.pushTempRoot(val)
        defer { vm.popTempRoots(to: vIdx) }
        let len = Int((try vm.getPropertyThrowing(vm.tempRoot(at: vIdx), atomId: vm.internAtom("length"))).asNumber ?? 0)
        var out: [String] = []
        for i in 0..<len {
            let elem = try vm.getPropertyThrowing(vm.tempRoot(at: vIdx), atomId: vm.internAtom(String(i)))
            let s = try vm.toJSString(elem)
            if !s.isEmpty { out.append(s) }
        }
        return out
    }

    private static func buildMetaObject(_ info: ChamoisTLSConnectionInfo, vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 12))
        let oIdx = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: oIdx) }
        try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "protocol", value: info.protocolVersion, vm: vm)
        if let alpn = info.alpnProtocol {
            try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "alpnProtocol", value: alpn, vm: vm)
        } else {
            try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "alpnProtocol", value: .bool(false), vm: vm)
        }
        try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "authorized", value: .bool(info.authorized), vm: vm)
        if let authErr = info.authorizationError {
            try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "authorizationError", value: authErr, vm: vm)
        } else {
            try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "authorizationError", value: .null, vm: vm)
        }
        if let subj = info.peerSubject {
            try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "peerSubject", value: subj, vm: vm)
        }
        if let iss = info.peerIssuer {
            try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "peerIssuer", value: iss, vm: vm)
        }
        try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "localAddress", value: info.localAddress.address, vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "localPort", value: .number(Double(info.localAddress.port)), vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "localFamily", value: info.localAddress.family, vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "remoteAddress", value: info.peerAddress.address, vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "remotePort", value: .number(Double(info.peerAddress.port)), vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: oIdx), name: "remoteFamily", value: info.peerAddress.family, vm: vm)
        return vm.tempRoot(at: oIdx)
    }

    // MARK: - Socket Event Dispatch & Read Loop

    private static func postSocketEvent(
        _ box: TLSSocketBox,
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

    private static func finalizeSocketIfReady(_ box: TLSSocketBox, hadError: Bool) {
        let finalizedInfo: (conn: ChamoisTLSConnection?, pin: HostRoot?, wasRefed: Bool)? = box.state.withLock { s in
            guard s.destroyed && s.activeOps == 0 && !s.finalized else { return nil }
            s.finalized = true
            let conn = s.conn
            s.conn = nil
            let pin = s.onEventPin
            s.onEventPin = nil
            let wasRefed = s.refed
            s.refed = false
            return (conn, pin, wasRefed)
        }
        guard let info = finalizedInfo else { return }
        info.conn?.close()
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

    private static func runSocketReadLoop(_ box: TLSSocketBox) {
        var readHadError = false
        while true {
            let snap: (conn: ChamoisTLSConnection?, destroyed: Bool, paused: Bool, idleTimeoutMs: Int32, lastActivityNs: UInt64, timeoutFired: Bool) =
                box.state.withLock { s in
                    (s.conn, s.destroyed, s.paused, s.idleTimeoutMs, s.lastActivityNs, s.timeoutFired)
                }
            guard !snap.destroyed, let conn = snap.conn else { break }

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

            let ready = conn.waitReadable(timeoutMs: 40)
            if ready == 0 { continue }
            if ready < 0 {
                let isDestroyed = box.state.withLock { $0.destroyed }
                if !isDestroyed {
                    readHadError = true
                    postSocketEvent(box, kind: "error") { vm in
                        let cVal = try vm.allocString("ECONNRESET")
                        let cIdx = vm.pushTempRoot(cVal)
                        let mVal = try vm.allocString("TLS read ECONNRESET")
                        let mIdx = vm.pushTempRoot(mVal)
                        defer { vm.popTempRoots(to: cIdx) }
                        return [vm.tempRoot(at: cIdx), vm.tempRoot(at: mIdx)]
                    }
                }
                break
            }

            do {
                let chunk = try conn.read(maxBytes: 65536)
                if chunk.isEmpty {
                    postSocketEvent(box, kind: "end") { _ in [] }
                    break
                }
                box.state.withLock { s in
                    s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
                    s.timeoutFired = false
                }
                postSocketEvent(box, kind: "data") { vm in
                    let b = try NodeBuffer.makeBuffer(copying: chunk, vm: vm)
                    return [b]
                }
            } catch let tlsErr as ChamoisTLSError {
                let isDestroyed = box.state.withLock { $0.destroyed }
                if !isDestroyed {
                    readHadError = true
                    let codeName = tlsErr.code
                    let errMsg = tlsErr.message
                    postSocketEvent(box, kind: "error") { vm in
                        let cVal = try vm.allocString(codeName)
                        let cIdx = vm.pushTempRoot(cVal)
                        let mVal = try vm.allocString(errMsg)
                        let mIdx = vm.pushTempRoot(mVal)
                        defer { vm.popTempRoots(to: cIdx) }
                        return [vm.tempRoot(at: cIdx), vm.tempRoot(at: mIdx)]
                    }
                }
                break
            } catch {
                let isDestroyed = box.state.withLock { $0.destroyed }
                if !isDestroyed {
                    readHadError = true
                    postSocketEvent(box, kind: "error") { vm in
                        let cVal = try vm.allocString("ECONNRESET")
                        let cIdx = vm.pushTempRoot(cVal)
                        let mVal = try vm.allocString("TLS read error")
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
        // args: (host, port, backlog, tlsOptsObj, onEventCb)
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let portIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        let backIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        let optsIdx = vm.pushTempRoot(args.count >= 4 ? args[3] : .undefined)
        let cbIdx = vm.pushTempRoot(args.count >= 5 ? args[4] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let hostVal = vm.tempRoot(at: mark)
        let hostStr: String? = (hostVal.isString && !(vm.readString(hostVal) ?? "").isEmpty) ? vm.readString(hostVal) : nil
        let port = UInt16(clamping: max(0, Int(vm.tempRoot(at: portIdx).asNumber ?? 0)))
        let backlog = Int32(vm.tempRoot(at: backIdx).asNumber ?? 511)

        var tlsOpts = ChamoisTLSServerOptions(
            host: hostStr, port: port, backlog: backlog, certBytes: nil, keyBytes: nil, pfxBytes: nil, passphrase: nil, caBytes: nil,
            requestCert: false, rejectUnauthorized: true, alpnProtocols: [])
        let oVal = vm.tempRoot(at: optsIdx)
        if oVal.isObject {
            let scVal = try vm.getPropertyThrowing(oVal, atomId: vm.internAtom("secureContext"))
            let srcIdx: Int = scVal.isObject ? vm.pushTempRoot(scVal) : optsIdx
            let certVal = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("cert"))
            tlsOpts.certBytes = try extractPEMData(certVal, vm: vm)
            let keyVal = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("key"))
            tlsOpts.keyBytes = try extractPEMData(keyVal, vm: vm)
            let pfxVal = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("pfx"))
            tlsOpts.pfxBytes = try extractPEMData(pfxVal, vm: vm)
            let passVal = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("passphrase"))
            if passVal.isString { tlsOpts.passphrase = try vm.toJSString(passVal) }
            let caVal = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("ca"))
            tlsOpts.caBytes = try extractPEMData(caVal, vm: vm)
            let rcVal = try vm.getPropertyThrowing(vm.tempRoot(at: optsIdx), atomId: vm.internAtom("requestCert"))
            if !rcVal.isUndefined { tlsOpts.requestCert = vm.isTruthy(rcVal) }
            let ruVal = try vm.getPropertyThrowing(vm.tempRoot(at: optsIdx), atomId: vm.internAtom("rejectUnauthorized"))
            if !ruVal.isUndefined { tlsOpts.rejectUnauthorized = vm.isTruthy(ruVal) }
            let alpnVal = try vm.getPropertyThrowing(vm.tempRoot(at: optsIdx), atomId: vm.internAtom("ALPNProtocols"))
            tlsOpts.alpnProtocols = try extractStringArray(alpnVal, vm: vm)
        }

        let resObj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
        let rIdx = vm.pushTempRoot(resObj)

        let tlsServer: ChamoisTLSServer
        do {
            tlsServer = try ChamoisTLSServer.listen(options: tlsOpts)
        } catch let tlsErr as ChamoisTLSError {
            try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "ok", value: .bool(false), vm: vm)
            try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "code", value: tlsErr.code, vm: vm)
            try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "message", value: tlsErr.message, vm: vm)
            return vm.tempRoot(at: rIdx)
        } catch {
            try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "ok", value: .bool(false), vm: vm)
            try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "code", value: "ERR_TLS_LISTEN", vm: vm)
            try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "message", value: "\(error)", vm: vm)
            return vm.tempRoot(at: rIdx)
        }

        let loop = vm.ensureEventLoop()
        loop.beginAsyncOp()
        let onEventPin = vm.pinRoot(vm.tempRoot(at: cbIdx))
        let box = registry.withLock { reg -> TLSServerBox in
            let id = reg.nextServerId
            reg.nextServerId += 1
            let b = TLSServerBox(id: id, server: tlsServer, loop: loop, onEventPin: onEventPin)
            reg.servers[id] = b
            return b
        }

        HostThread.start(name: "chamois.tls.server.\(box.id)") {
            while true {
                let srv = box.state.withLock { $0.closed ? nil : $0.server }
                guard let srv else { break }
                guard let result = srv.acceptNext() else { break }
                switch result {
                case .success(let conn):
                    box.loop.beginAsyncOp()
                    let sockId = registry.withLock { reg -> Int64 in
                        let sid = reg.nextSocketId
                        reg.nextSocketId += 1
                        let sbox = TLSSocketBox(id: sid, conn: conn, loop: box.loop, onEventPin: nil)
                        reg.sockets[sid] = sbox
                        return sid
                    }
                    let meta = conn.info
                    box.state.withLock { s in
                        guard !s.finalized else { return }
                        box.loop.post { vm in
                            let cb = vm.getRoot(box.onEventPin)
                            let cbMark = vm.pushTempRoot(cb)
                            defer { vm.popTempRoots(to: cbMark) }
                            let ev = try vm.allocString("secureConnection")
                            let evIdx = vm.pushTempRoot(ev)
                            let metaVal = try buildMetaObject(meta, vm: vm)
                            let mIdx = vm.pushTempRoot(metaVal)
                            _ = try vm.call(
                                vm.tempRoot(at: cbMark),
                                thisVal: .undefined,
                                args: [vm.tempRoot(at: evIdx), .number(Double(sockId)), vm.tempRoot(at: mIdx)]
                            )
                        }
                    }
                case .failure(let tlsErr):
                    let isClosed = box.state.withLock { $0.closed }
                    if isClosed { break }
                    let errCode = tlsErr.code
                    let errMsg = tlsErr.message
                    box.state.withLock { s in
                        guard !s.finalized else { return }
                        box.loop.post { vm in
                            let cb = vm.getRoot(box.onEventPin)
                            let cbMark = vm.pushTempRoot(cb)
                            defer { vm.popTempRoots(to: cbMark) }
                            let ev = try vm.allocString("tlsClientError")
                            let evIdx = vm.pushTempRoot(ev)
                            let cVal = try vm.allocString(errCode)
                            let cIdx = vm.pushTempRoot(cVal)
                            let mVal = try vm.allocString(errMsg)
                            let mIdx = vm.pushTempRoot(mVal)
                            _ = try vm.call(
                                vm.tempRoot(at: cbMark),
                                thisVal: .undefined,
                                args: [vm.tempRoot(at: evIdx), vm.tempRoot(at: cIdx), vm.tempRoot(at: mIdx)]
                            )
                        }
                    }
                }
            }

            let closeInfo: (server: ChamoisTLSServer?, wasRefed: Bool)? = box.state.withLock { s in
                guard !s.finalized else { return nil }
                s.finalized = true
                let srv = s.server
                s.server = nil
                let wasRefed = s.refed
                s.refed = false
                return (srv, wasRefed)
            }
            if let info = closeInfo {
                info.server?.close()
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

        let loc = tlsServer.localAddress
        try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "ok", value: .bool(true), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "id", value: .number(Double(box.id)), vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "address", value: loc.address, vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: rIdx), name: "port", value: .number(Double(loc.port)), vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: rIdx), name: "family", value: loc.family, vm: vm)
        return vm.tempRoot(at: rIdx)
    }

    private nonisolated(unsafe) static let serverCloseFn: NativeFunction = { _, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        guard let box = registry.withLock({ $0.servers[Int64(idNum)] }) else { return .undefined }
        let srvToClose = box.state.withLock { s -> ChamoisTLSServer? in
            if s.closed { return nil }
            s.closed = true
            return s.server
        }
        srvToClose?.close()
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
        // args: (optsObj, onEventCb)
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let cbIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let optsObj = vm.tempRoot(at: mark)
        let hostVal = try vm.getPropertyThrowing(optsObj, atomId: vm.internAtom("host"))
        let hostStr = (hostVal.isString && !(vm.readString(hostVal) ?? "").isEmpty) ? (vm.readString(hostVal) ?? "localhost") : "localhost"
        let portVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("port"))
        let port = UInt16(clamping: max(0, Int(portVal.asNumber ?? 443)))
        let sniVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("servername"))
        let sniStr: String? = (sniVal.isString && !(vm.readString(sniVal) ?? "").isEmpty) ? vm.readString(sniVal) : nil
        let ruVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("rejectUnauthorized"))
        let rejectUnauthorized = ruVal.isUndefined ? true : vm.isTruthy(ruVal)
        let toVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("timeout"))
        let timeoutMs = Int32(max(0, Int(toVal.asNumber ?? 0)))

        let scVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("secureContext"))
        let srcIdx: Int = scVal.isObject ? vm.pushTempRoot(scVal) : mark
        let caPEM = try extractPEMData(try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("ca")), vm: vm)
        let certPEM = try extractPEMData(try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("cert")), vm: vm)
        let keyPEM = try extractPEMData(try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("key")), vm: vm)
        let pfx = try extractPEMData(try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("pfx")), vm: vm)
        let passVal = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: vm.internAtom("passphrase"))
        let passphrase: String? = passVal.isString ? try vm.toJSString(passVal) : nil
        let alpnVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("ALPNProtocols"))
        let alpnProtocols = try extractStringArray(alpnVal, vm: vm)

        let clientOpts = ChamoisTLSClientOptions(
            host: hostStr,
            port: port,
            serverName: sniStr ?? hostStr,
            rejectUnauthorized: rejectUnauthorized,
            caBytes: caPEM,
            certBytes: certPEM,
            keyBytes: keyPEM,
            pfxBytes: pfx,
            passphrase: passphrase,
            alpnProtocols: alpnProtocols,
            timeoutMs: timeoutMs
        )

        let loop = vm.ensureEventLoop()
        loop.beginAsyncOp()
        let onEventPin = vm.pinRoot(vm.tempRoot(at: cbIdx))
        let box = registry.withLock { reg -> TLSSocketBox in
            let id = reg.nextSocketId
            reg.nextSocketId += 1
            let b = TLSSocketBox(id: id, conn: nil, loop: loop, onEventPin: onEventPin)
            reg.sockets[id] = b
            return b
        }

        HostThread.start(name: "chamois.tls.client.\(box.id)") {
            let conn: ChamoisTLSConnection
            do {
                conn = try ChamoisTLSConnection.connect(options: clientOpts)
            } catch let tlsErr as ChamoisTLSError {
                let alreadyDestroyed = box.state.withLock { s -> Bool in
                    let d = s.destroyed
                    s.destroyed = true
                    if s.activeOps > 0 { s.activeOps -= 1 }
                    return d
                }
                if !alreadyDestroyed {
                    let codeName = tlsErr.code
                    let errMsg = tlsErr.message
                    postSocketEvent(box, kind: "connectError") { vm in
                        let cVal = try vm.allocString(codeName)
                        let cIdx = vm.pushTempRoot(cVal)
                        let mVal = try vm.allocString(errMsg)
                        let mIdx = vm.pushTempRoot(mVal)
                        defer { vm.popTempRoots(to: cIdx) }
                        return [vm.tempRoot(at: cIdx), vm.tempRoot(at: mIdx)]
                    }
                }
                finalizeSocketIfReady(box, hadError: !alreadyDestroyed)
                return
            } catch {
                let alreadyDestroyed = box.state.withLock { s -> Bool in
                    let d = s.destroyed
                    s.destroyed = true
                    if s.activeOps > 0 { s.activeOps -= 1 }
                    return d
                }
                if !alreadyDestroyed {
                    let msg = "\(error)"
                    postSocketEvent(box, kind: "connectError") { vm in
                        let cVal = try vm.allocString("ERR_TLS_HANDSHAKE")
                        let cIdx = vm.pushTempRoot(cVal)
                        let mVal = try vm.allocString(msg)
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
                s.conn = conn
                s.readLoopStarted = true
                s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
                return false
            }
            if destroyedBeforeReady {
                conn.close()
                finalizeSocketIfReady(box, hadError: false)
                return
            }

            let meta = conn.info
            postSocketEvent(box, kind: "secureConnect") { vm in
                [try buildMetaObject(meta, vm: vm)]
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
            if s.finalized || s.destroyed || s.readLoopStarted { return false }
            s.onEventPin = pin
            s.readLoopStarted = true
            s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
            return true
        }
        if !shouldStart {
            vm.unpinRoot(pin)
            return .undefined
        }

        HostThread.start(name: "chamois.tls.accepted.\(box.id)") { runSocketReadLoop(box) }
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
                vm.ensureEventLoop().post { vm in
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
            let connToUse: ChamoisTLSConnection? = box.state.withLock { s in
                if s.destroyed || s.writeShutdown || s.conn == nil { return nil }
                s.activeOps += 1
                return s.conn
            }
            guard let conn = connToUse else {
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

            var errName: String? = nil
            do {
                try conn.writeAll(bytes)
            } catch let tlsErr as ChamoisTLSError {
                errName = tlsErr.code
            } catch {
                errName = "EPIPE"
            }
            let writeFailed = (errName != nil)

            box.state.withLock { s in
                if s.activeOps > 0 { s.activeOps -= 1 }
                if !writeFailed {
                    s.lastActivityNs = ChamoisPlatform.monotonicNanoseconds()
                    s.timeoutFired = false
                }
            }
            finalizeSocketIfReady(box, hadError: writeFailed)

            if let cbPin {
                let finalErr = errName
                box.loop.post { vm in
                    defer { vm.unpinRoot(cbPin) }
                    let fn = vm.getRoot(cbPin)
                    let fIdx = vm.pushTempRoot(fn)
                    defer { vm.popTempRoots(to: fIdx) }
                    if let finalErr {
                        let code = try vm.allocString(finalErr)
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
        let cbMark = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: cbMark) }
        let cbPin: HostRoot? = vm.isCallable(vm.tempRoot(at: cbMark)) ? vm.pinRoot(vm.tempRoot(at: cbMark)) : nil

        guard let box = registry.withLock({ $0.sockets[Int64(idNum)] }) else {
            if let cbPin {
                vm.ensureEventLoop().post { vm in
                    defer { vm.unpinRoot(cbPin) }
                    _ = try vm.call(vm.getRoot(cbPin), thisVal: .undefined, args: [])
                }
            }
            return .undefined
        }

        box.writeQueue.async {
            let connToShut = box.state.withLock { s -> ChamoisTLSConnection? in
                if s.destroyed || s.writeShutdown { return nil }
                s.writeShutdown = true
                return s.conn
            }
            connToShut?.shutdownWrite()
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

        let connToClose = box.state.withLock { s -> ChamoisTLSConnection? in
            let wasDestroyed = s.destroyed
            s.destroyed = true
            if !wasDestroyed && !s.readLoopStarted && s.conn != nil && s.activeOps > 0 {
                s.activeOps -= 1
            }
            return s.conn
        }
        connToClose?.close()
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
        let enable = vm.isTruthy(args[1])
        if let box = registry.withLock({ $0.sockets[Int64(idNum)] }) {
            let conn = box.state.withLock { $0.destroyed ? nil : $0.conn }
            conn?.setNoDelay(enable)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let socketSetKeepAliveFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let enable = vm.isTruthy(args[1])
        if let box = registry.withLock({ $0.sockets[Int64(idNum)] }) {
            let conn = box.state.withLock { $0.destroyed ? nil : $0.conn }
            conn?.setKeepAlive(enable)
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
    static func ensureTLSModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject { return existing }

        let eeCtor = try NodeEvents.ensureEventEmitter(on: vm)
        let eeMark = vm.pushTempRoot(eeCtor)
        let streamMod = try NodeStream.ensureStreamModule(on: vm)
        let smIdx = vm.pushTempRoot(streamMod)
        let bufCtor = try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
        let bufIdx = vm.pushTempRoot(bufCtor)
        defer { vm.popTempRoots(to: eeMark) }

        let bindings = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
        let bIdx = vm.pushTempRoot(bindings)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "serverListen", length: 5, snapshotKey: "chamois.node.tls.serverListen", vm: vm, serverListenFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "serverClose", length: 1, snapshotKey: "chamois.node.tls.serverClose", vm: vm, serverCloseFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "serverSetRef", length: 2, snapshotKey: "chamois.node.tls.serverSetRef", vm: vm, serverSetRefFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketConnect", length: 2, snapshotKey: "chamois.node.tls.socketConnect", vm: vm, socketConnectFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketAttach", length: 2, snapshotKey: "chamois.node.tls.socketAttach", vm: vm, socketAttachFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketWrite", length: 3, snapshotKey: "chamois.node.tls.socketWrite", vm: vm, socketWriteFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketShutdownWrite", length: 2, snapshotKey: "chamois.node.tls.socketShutdownWrite", vm: vm, socketShutdownWriteFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketDestroy", length: 2, snapshotKey: "chamois.node.tls.socketDestroy", vm: vm, socketDestroyFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketSetPaused", length: 2, snapshotKey: "chamois.node.tls.socketSetPaused", vm: vm, socketSetPausedFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketSetNoDelay", length: 2, snapshotKey: "chamois.node.tls.socketSetNoDelay", vm: vm, socketSetNoDelayFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketSetKeepAlive", length: 2, snapshotKey: "chamois.node.tls.socketSetKeepAlive", vm: vm, socketSetKeepAliveFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketSetTimeout", length: 2, snapshotKey: "chamois.node.tls.socketSetTimeout", vm: vm, socketSetTimeoutFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: bIdx), name: "socketSetRef", length: 2, snapshotKey: "chamois.node.tls.socketSetRef", vm: vm, socketSetRefFn)

        let factory = try vm.evaluate("""
        (function buildTLSModule(EventEmitter, streamMod, BufferCtor, native) {
            var Duplex = streamMod.Duplex;

            function makeTLSError(code, message) {
                var err = new Error(message || code);
                err.code = code || "ERR_TLS_ERROR";
                return err;
            }

            function scheduleTick(fn) {
                if (typeof queueMicrotask === "function") queueMicrotask(fn);
                else Promise.resolve().then(fn);
            }

            function createSecureContext(opts) {
                var o = opts || {};
                return {
                    cert: o.cert,
                    key: o.key,
                    pfx: o.pfx,
                    passphrase: o.passphrase,
                    ca: o.ca,
                    ALPNProtocols: o.ALPNProtocols,
                    minVersion: o.minVersion || "TLSv1.2",
                    maxVersion: o.maxVersion || "TLSv1.3"
                };
            }

            class TLSSocket extends Duplex {
                constructor(options) {
                    var opts = options || {};
                    super({
                        allowHalfOpen: Boolean(opts.allowHalfOpen),
                        emitClose: false,
                        autoDestroy: false
                    });
                    this.encrypted = true;
                    this.authorized = false;
                    this.authorizationError = null;
                    this.alpnProtocol = false;
                    this._tlsProtocol = null;
                    this._peerSubject = null;
                    this._peerIssuer = null;
                    this.connecting = false;
                    this.localAddress = undefined;
                    this.localPort = undefined;
                    this.localFamily = undefined;
                    this.remoteAddress = undefined;
                    this.remotePort = undefined;
                    this.remoteFamily = undefined;
                    this.bytesRead = 0;
                    this.bytesWritten = 0;
                    this._nativeId = -1;
                    this._pendingWrites = [];
                    this._pendingFinal = null;
                    this._closeEmitted = false;
                    this._hadError = false;
                    this._readEnded = false;
                    this._writeEnded = false;
                    this._allowHalfOpen = Boolean(opts.allowHalfOpen);
                }

                _applyMeta(meta) {
                    if (!meta) return;
                    this._tlsProtocol = meta.protocol || null;
                    this.alpnProtocol = meta.alpnProtocol !== undefined ? meta.alpnProtocol : false;
                    this.authorized = Boolean(meta.authorized);
                    this.authorizationError = meta.authorizationError || null;
                    this._peerSubject = meta.peerSubject || null;
                    this._peerIssuer = meta.peerIssuer || null;
                    if (meta.localAddress) this.localAddress = meta.localAddress;
                    if (typeof meta.localPort === "number") this.localPort = meta.localPort;
                    if (meta.localFamily) this.localFamily = meta.localFamily;
                    if (meta.remoteAddress) this.remoteAddress = meta.remoteAddress;
                    if (typeof meta.remotePort === "number") this.remotePort = meta.remotePort;
                    if (meta.remoteFamily) this.remoteFamily = meta.remoteFamily;
                }

                getProtocol() {
                    return this._tlsProtocol;
                }

                getPeerCertificate() {
                    if (!this._peerSubject && !this._peerIssuer) return {};
                    return {
                        subject: this._peerSubject ? { CN: this._peerSubject } : {},
                        issuer: this._peerIssuer ? { CN: this._peerIssuer } : {}
                    };
                }

                address() {
                    if (!this.localAddress) return {};
                    return { address: this.localAddress, family: this.localFamily || "IPv4", port: this.localPort || 0 };
                }

                _attachAccepted(id, meta) {
                    this._nativeId = id;
                    this._applyMeta(meta);
                    var self = this;
                    native.socketAttach(id, function(kind, a, b) {
                        self._handleNativeEvent(kind, a, b);
                    });
                }

                _startClientConnect(opts, cb) {
                    if (typeof cb === "function") {
                        this.once("secureConnect", cb);
                    }
                    this.connecting = true;
                    var self = this;
                    this._nativeId = native.socketConnect(opts, function(kind, a, b) {
                        self._handleNativeEvent(kind, a, b);
                    });
                    return this;
                }

                _handleNativeEvent(kind, a, b) {
                    if (kind === "secureConnect") {
                        this.connecting = false;
                        this._applyMeta(a);
                        this._flushPendingWrites();
                        this.emit("connect");
                        this.emit("secureConnect");
                    } else if (kind === "connectError") {
                        this.connecting = false;
                        this._hadError = true;
                        var err = makeTLSError(a, b);
                        this._failPendingWrites(err);
                        this.destroy(err);
                    } else if (kind === "data") {
                        if (this.destroyed) return;
                        this.bytesRead += a.length;
                        var keepGoing = this.push(a);
                        if (!keepGoing && this._nativeId >= 0) {
                            native.socketSetPaused(this._nativeId, true);
                        }
                    } else if (kind === "end") {
                        this._readEnded = true;
                        this.push(null);
                        if (!this._allowHalfOpen && !this._writeEnded && !this.destroyed) {
                            this.end();
                        } else if (this._writeEnded && !this.destroyed) {
                            this.destroy();
                        }
                    } else if (kind === "timeout") {
                        this.emit("timeout");
                    } else if (kind === "error") {
                        if (!this.destroyed) {
                            this._hadError = true;
                            this.destroy(makeTLSError(a, b));
                        }
                    } else if (kind === "closed") {
                        this._nativeId = -1;
                        if (!this._closeEmitted) {
                            this._closeEmitted = true;
                            this.emit("close", Boolean(a || this._hadError));
                        }
                    }
                }

                _flushPendingWrites() {
                    var queue = this._pendingWrites;
                    this._pendingWrites = [];
                    for (var i = 0; i < queue.length; i++) {
                        this._doNativeWrite(queue[i].buf, queue[i].cb);
                    }
                    if (this._pendingFinal) {
                        var finCb = this._pendingFinal;
                        this._pendingFinal = null;
                        this._doNativeFinal(finCb);
                    }
                }

                _failPendingWrites(err) {
                    var queue = this._pendingWrites;
                    this._pendingWrites = [];
                    for (var i = 0; i < queue.length; i++) {
                        queue[i].cb(err);
                    }
                    if (this._pendingFinal) {
                        var finCb = this._pendingFinal;
                        this._pendingFinal = null;
                        finCb(err);
                    }
                }

                _doNativeWrite(buf, cb) {
                    if (this.destroyed || this._nativeId < 0) {
                        cb(makeTLSError("ERR_SOCKET_CLOSED", "Socket is closed"));
                        return;
                    }
                    var self = this;
                    native.socketWrite(this._nativeId, buf, function(errCode, written) {
                        if (errCode) {
                            cb(makeTLSError(errCode, "write " + errCode));
                        } else {
                            self.bytesWritten += written || buf.length;
                            cb(null);
                        }
                    });
                }

                _doNativeFinal(cb) {
                    this._writeEnded = true;
                    if (this.destroyed || this._nativeId < 0) {
                        cb(null);
                        return;
                    }
                    var self = this;
                    native.socketShutdownWrite(this._nativeId, function() {
                        cb(null);
                        if (self._readEnded && !self.destroyed) {
                            self.destroy();
                        }
                    });
                }

                _read() {
                    if (this._nativeId >= 0 && !this.destroyed) {
                        native.socketSetPaused(this._nativeId, false);
                    }
                }

                _write(chunk, encoding, cb) {
                    var buf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk, encoding || "utf8");
                    if (this.connecting) {
                        this._pendingWrites.push({ buf: buf, cb: cb });
                        return;
                    }
                    this._doNativeWrite(buf, cb);
                }

                _final(cb) {
                    if (this.connecting) {
                        this._pendingFinal = cb;
                        return;
                    }
                    this._doNativeFinal(cb);
                }

                _destroy(err, cb) {
                    if (err) this._hadError = true;
                    this._failPendingWrites(err || makeTLSError("ERR_SOCKET_CLOSED", "Socket destroyed"));
                    if (this._nativeId >= 0) {
                        native.socketDestroy(this._nativeId, this._hadError);
                    } else if (!this._closeEmitted) {
                        this._closeEmitted = true;
                        var self = this;
                        var hadErr = this._hadError;
                        scheduleTick(function() { self.emit("close", hadErr); });
                    }
                    cb(err || null);
                }

                destroySoon() {
                    if (this.writable) this.end();
                    if (this.writableFinished) this.destroy();
                    else this.once("finish", () => this.destroy());
                }

                setNoDelay(enable) {
                    if (this._nativeId >= 0) native.socketSetNoDelay(this._nativeId, enable !== false);
                    return this;
                }

                setKeepAlive(enable) {
                    if (this._nativeId >= 0) native.socketSetKeepAlive(this._nativeId, Boolean(enable));
                    return this;
                }

                setTimeout(ms, cb) {
                    if (typeof cb === "function") this.once("timeout", cb);
                    if (this._nativeId >= 0) native.socketSetTimeout(this._nativeId, typeof ms === "number" ? ms : 0);
                    return this;
                }

                ref() {
                    if (this._nativeId >= 0) native.socketSetRef(this._nativeId, true);
                    return this;
                }

                unref() {
                    if (this._nativeId >= 0) native.socketSetRef(this._nativeId, false);
                    return this;
                }
            }

            class Server extends EventEmitter {
                constructor(options, secureConnectionListener) {
                    super();
                    if (typeof options === "function") {
                        secureConnectionListener = options;
                        options = {};
                    }
                    this._tlsOptions = options || {};
                    this._nativeId = -1;
                    this._address = null;
                    this.listening = false;
                    this._closing = false;
                    this._listenClosed = false;
                    this._connections = new Set();
                    if (typeof secureConnectionListener === "function") {
                        this.on("secureConnection", secureConnectionListener);
                    }
                }

                listen() {
                    var port = 0;
                    var host = "";
                    var backlog = 511;
                    var cb = null;
                    var a0 = arguments[0];
                    if (a0 && typeof a0 === "object") {
                        port = typeof a0.port === "number" ? a0.port : 0;
                        host = typeof a0.host === "string" ? a0.host : "";
                        backlog = typeof a0.backlog === "number" ? a0.backlog : 511;
                        if (typeof arguments[1] === "function") cb = arguments[1];
                    } else {
                        if (typeof a0 === "number") port = a0;
                        var idx = 1;
                        if (typeof arguments[idx] === "string") { host = arguments[idx]; idx++; }
                        if (typeof arguments[idx] === "number") { backlog = arguments[idx]; idx++; }
                        if (typeof arguments[idx] === "function") cb = arguments[idx];
                    }
                    if (cb) this.once("listening", cb);

                    var self = this;
                    var res = native.serverListen(host, port, backlog, this._tlsOptions, function(ev, a, b) {
                        if (ev === "secureConnection") {
                            var sock = new TLSSocket({ allowHalfOpen: Boolean(self._tlsOptions.allowHalfOpen) });
                            self._connections.add(sock);
                            sock.once("close", function() {
                                self._connections.delete(sock);
                                self._maybeEmitClose();
                            });
                            sock._attachAccepted(a, b);
                            self.emit("connection", sock);
                            self.emit("secureConnection", sock);
                        } else if (ev === "tlsClientError") {
                            self.emit("tlsClientError", makeTLSError(a, b), null);
                        } else if (ev === "listenClosed") {
                            self._listenClosed = true;
                            self.listening = false;
                            self._nativeId = -1;
                            self._maybeEmitClose();
                        }
                    });

                    if (!res.ok) {
                        var err = makeTLSError(res.code, res.message);
                        scheduleTick(function() { self.emit("error", err); });
                        return this;
                    }
                    this._nativeId = res.id;
                    this._address = { address: res.address, family: res.family, port: res.port };
                    this.listening = true;
                    scheduleTick(function() { self.emit("listening"); });
                    return this;
                }

                address() {
                    return this._address;
                }

                getConnections(cb) {
                    var count = this._connections.size;
                    if (typeof cb === "function") scheduleTick(function() { cb(null, count); });
                    return this;
                }

                _maybeEmitClose() {
                    if (this._closing && this._listenClosed && this._connections.size === 0) {
                        this._closing = false;
                        this.emit("close");
                    }
                }

                close(cb) {
                    if (typeof cb === "function") this.once("close", cb);
                    if (this._closing) return this;
                    this._closing = true;
                    if (this._nativeId >= 0) {
                        native.serverClose(this._nativeId);
                    } else {
                        this._listenClosed = true;
                        var self = this;
                        scheduleTick(function() { self._maybeEmitClose(); });
                    }
                    return this;
                }

                ref() {
                    if (this._nativeId >= 0) native.serverSetRef(this._nativeId, true);
                    return this;
                }

                unref() {
                    if (this._nativeId >= 0) native.serverSetRef(this._nativeId, false);
                    return this;
                }
            }

            function createServer(options, listener) {
                return new Server(options, listener);
            }

            function connect(portOrOpts, hostOrOpts, optsOrCb, cbArg) {
                var opts = {};
                var cb = null;
                if (typeof portOrOpts === "object" && portOrOpts !== null) {
                    opts = Object.assign({}, portOrOpts);
                    if (typeof hostOrOpts === "function") cb = hostOrOpts;
                } else {
                    opts.port = Number(portOrOpts) || 443;
                    if (typeof hostOrOpts === "string") {
                        opts.host = hostOrOpts;
                        if (typeof optsOrCb === "function") cb = optsOrCb;
                        else if (optsOrCb && typeof optsOrCb === "object") {
                            opts = Object.assign({}, optsOrCb, opts);
                            if (typeof cbArg === "function") cb = cbArg;
                        }
                    } else if (typeof hostOrOpts === "function") {
                        cb = hostOrOpts;
                    } else if (hostOrOpts && typeof hostOrOpts === "object") {
                        opts = Object.assign({}, hostOrOpts, opts);
                        if (typeof optsOrCb === "function") cb = optsOrCb;
                    }
                }
                if (!opts.host) opts.host = opts.hostname || "localhost";
                var sock = new TLSSocket(opts);
                return sock._startClientConnect(opts, cb);
            }

            return {
                TLSSocket: TLSSocket,
                Server: Server,
                createServer: createServer,
                connect: connect,
                createSecureContext: createSecureContext,
                DEFAULT_MIN_VERSION: "TLSv1.2",
                DEFAULT_MAX_VERSION: "TLSv1.3",
                rootCertificates: []
            };
        })
        """, moduleName: "<node:tls>")

        let fIdx = vm.pushTempRoot(factory)
        let mod = try vm.call(
            vm.tempRoot(at: fIdx),
            thisVal: .undefined,
            args: [vm.tempRoot(at: eeMark), vm.tempRoot(at: smIdx), vm.tempRoot(at: bufIdx), vm.tempRoot(at: bIdx)]
        )
        let mIdx = vm.pushTempRoot(mod)
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }
}
