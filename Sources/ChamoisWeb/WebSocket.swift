import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Dispatch
import Foundation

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
        var readyState: Int = JSWebSocketBox.CONNECTING
        var bufferedAmount: Int = 0
        var selectedProtocol: String = ""
        var extensions: String = ""
        var binaryType: String = "arraybuffer"
        var transport: WSTransport? = nil
        var wsObjRoot: HostRoot? = nil
        var listenersRoot: HostRoot? = nil
        var closeSent: Bool = false
        var closedNotified: Bool = false
        var pendingCloseCode: Int = 1005
        var pendingCloseReason: String = ""
    }

    let url: String
    let loop: JSEventLoop
    let writeQueue: DispatchQueue
    let state: ChamoisLock<State>

    init(url: String, loop: JSEventLoop, wsObjRoot: HostRoot, listenersRoot: HostRoot) {
        self.url = url
        self.loop = loop
        self.writeQueue = DispatchQueue(label: "chamois.ws.write.\(UUID().uuidString)")
        var st = State()
        st.wsObjRoot = wsObjRoot
        st.listenersRoot = listenersRoot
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
        Data(bytes).base64EncodedString()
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

// MARK: - Event Dispatch Helper on VM Thread

private extension JSVM {
    func dispatchWSEvent(on wsObjIdx: Int, type: String, buildEvent: (JSVM, Int) throws -> Void) throws {
        let evPtr = try allocObjectCell(inlineCap: 8, proto: objectProto)
        let evIdx = pushTempRoot(.object(evPtr))
        defer { popTempRoots(to: evIdx) }

        let typeStr = try allocString(type)
        let tsIdx = pushTempRoot(typeStr)
        try defineOwnProperty(tempRoot(at: evIdx), atomId: internAtom("type"), value: tempRoot(at: tsIdx), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: evIdx), atomId: internAtom("target"), value: tempRoot(at: wsObjIdx), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: evIdx), atomId: internAtom("currentTarget"), value: tempRoot(at: wsObjIdx), attrs: .defaultData)
        try buildEvent(self, evIdx)

        // 1. Invoke `on<type>` handler property if callable.
        let handlerVal = try getPropertyThrowing(tempRoot(at: wsObjIdx), atomId: internAtom("on\(type)"))
        if isCallable(handlerVal) {
            let hIdx = pushTempRoot(handlerVal)
            _ = try? call(tempRoot(at: hIdx), thisVal: tempRoot(at: wsObjIdx), args: [tempRoot(at: evIdx)])
            popTempRoots(to: hIdx)
        }

        // 2. Invoke registered EventTarget listeners for `type`.
        let listMap: JSValue
        if let box = unwrapHostObject(tempRoot(at: wsObjIdx), as: JSWebSocketBox.self),
           let lRoot = box.state.withLock({ $0.listenersRoot }) {
            listMap = getRoot(lRoot)
        } else {
            listMap = .undefined
        }
        if listMap.isObject {
            let lmIdx = pushTempRoot(listMap)
            let arr = getProperty(tempRoot(at: lmIdx), atomId: internAtom(type))
            if arr.isObject {
                let aIdx = pushTempRoot(arr)
                let len = getArrayLikeLength(tempRoot(at: aIdx))
                // Snapshot entries so listeners removing themselves during dispatch stay safe.
                var entryRoots: [Int] = []
                entryRoots.reserveCapacity(len)
                for i in 0..<len {
                    entryRoots.append(pushTempRoot(getIndexedElement(tempRoot(at: aIdx), index: i)))
                }
                let aFn = internAtom("fn")
                let aOnce = internAtom("once")
                let aRemoved = internAtom("removed")
                for eIdx in entryRoots {
                    let eVal = tempRoot(at: eIdx)
                    if !eVal.isObject { continue }
                    if isTruthy(getProperty(eVal, atomId: aRemoved)) { continue }
                    let fn = getProperty(eVal, atomId: aFn)
                    let once = isTruthy(getProperty(eVal, atomId: aOnce))
                    if once {
                        try? defineOwnProperty(eVal, atomId: aRemoved, value: .bool(true), attrs: .defaultData)
                    }
                    if isCallable(fn) {
                        let fIdx = pushTempRoot(fn)
                        _ = try? call(tempRoot(at: fIdx), thisVal: tempRoot(at: wsObjIdx), args: [tempRoot(at: evIdx)])
                        popTempRoots(to: fIdx)
                    }
                }
            }
            popTempRoots(to: lmIdx)
        }
    }
}

// MARK: - Opt-in WebSocket Global Installation

extension JSVM {
    func installWebSocketGlobal() throws {
        if isCallable(getGlobal("WebSocket")) { return }

        let wsProtoPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let wsProtoRoot = pinOldIntrinsicRoot(.object(wsProtoPtr))
        let wsShapeId = makeUniqueWebShape(tag: "WebSocket")

        let aFn = internAtom("fn")
        let aOnce = internAtom("once")
        let aRemoved = internAtom("removed")
        let aType = internAtom("type")

        // Constants on prototype
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "CONNECTING", value: .number(0), attrs: .enumerable)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "OPEN", value: .number(1), attrs: .enumerable)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "CLOSING", value: .number(2), attrs: .enumerable)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "CLOSED", value: .number(3), attrs: .enumerable)

        // Read-only getters on prototype
        func addWSGetter(_ name: String, _ getter: @escaping (JSVM, JSWebSocketBox) throws -> JSValue) throws {
            try defineAccessor(on: getOldIntrinsicRoot(wsProtoRoot).asPtr!, name: name, getter: { vm, thisVal, _ in
                guard let box = vm.unwrapHostObject(thisVal, as: JSWebSocketBox.self) else {
                    throw VMError.jsException("TypeError: WebSocket.prototype.\(name) called on incompatible receiver")
                }
                return try getter(vm, box)
            }, setter: nil)
        }

        try addWSGetter("url") { vm, box in try vm.allocString(box.url) }
        try addWSGetter("readyState") { _, box in .number(Double(box.state.withLock { $0.readyState })) }
        try addWSGetter("bufferedAmount") { _, box in .number(Double(box.state.withLock { $0.bufferedAmount })) }
        try addWSGetter("protocol") { vm, box in try vm.allocString(box.state.withLock { $0.selectedProtocol }) }
        try addWSGetter("extensions") { vm, box in try vm.allocString(box.state.withLock { $0.extensions }) }

        try defineAccessor(
            on: getOldIntrinsicRoot(wsProtoRoot).asPtr!,
            name: "binaryType",
            getter: { vm, thisVal, _ in
                guard let box = vm.unwrapHostObject(thisVal, as: JSWebSocketBox.self) else {
                    throw VMError.jsException("TypeError: WebSocket.prototype.binaryType called on incompatible receiver")
                }
                return try vm.allocString(box.state.withLock { $0.binaryType })
            },
            setter: { vm, thisVal, args in
                guard let box = vm.unwrapHostObject(thisVal, as: JSWebSocketBox.self) else {
                    throw VMError.jsException("TypeError: WebSocket.prototype.binaryType called on incompatible receiver")
                }
                let s = try vm.toJSString(args.first ?? .undefined)
                if s == "arraybuffer" || s == "blob" {
                    box.state.withLock { $0.binaryType = s }
                }
                return .undefined
            }
        )

        // EventTarget methods
        let addListenerFn = try registerNativeFunction({ vm, thisVal, args in
            guard args.count >= 2 else { return .undefined }
            let thisIdx = vm.pushTempRoot(thisVal)
            let tIdx = vm.pushTempRoot(args[0])
            let fnIdx = vm.pushTempRoot(args[1])
            let optIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: thisIdx) }

            guard vm.isCallable(vm.tempRoot(at: fnIdx)) else { return .undefined }
            let typeName = try vm.toJSString(vm.tempRoot(at: tIdx))
            var isOnce = false
            let optVal = vm.tempRoot(at: optIdx)
            if optVal.isObject {
                isOnce = vm.isTruthy(try vm.getPropertyThrowing(optVal, atomId: aOnce))
            }

            guard let box = vm.unwrapHostObject(vm.tempRoot(at: thisIdx), as: JSWebSocketBox.self),
                  let lRoot = box.state.withLock({ $0.listenersRoot })
            else { return .undefined }
            let mIdx = vm.pushTempRoot(vm.getRoot(lRoot))
            let typeAtom = vm.internAtom(typeName)
            var arrVal = vm.getProperty(vm.tempRoot(at: mIdx), atomId: typeAtom)
            if !arrVal.isObject {
                arrVal = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let aIdx = vm.pushTempRoot(arrVal)
                try vm.defineOwnProperty(vm.tempRoot(at: mIdx), atomId: typeAtom, value: vm.tempRoot(at: aIdx), attrs: .defaultData)
            }
            let aIdx = vm.pushTempRoot(vm.getProperty(vm.tempRoot(at: mIdx), atomId: typeAtom))
            let entryPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let eIdx = vm.pushTempRoot(.object(entryPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: eIdx), atomId: aFn, value: vm.tempRoot(at: fnIdx), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: eIdx), atomId: aOnce, value: .bool(isOnce), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: eIdx), atomId: aRemoved, value: .bool(false), attrs: .defaultData)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "addEventListener", length: 2)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "addEventListener", value: addListenerFn, attrs: .builtinMethod)

        let removeListenerFn = try registerNativeFunction({ vm, thisVal, args in
            guard args.count >= 2 else { return .undefined }
            let thisIdx = vm.pushTempRoot(thisVal)
            let tIdx = vm.pushTempRoot(args[0])
            let fnIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: thisIdx) }
            let typeName = try vm.toJSString(vm.tempRoot(at: tIdx))
            guard let box = vm.unwrapHostObject(vm.tempRoot(at: thisIdx), as: JSWebSocketBox.self),
                  let lRoot = box.state.withLock({ $0.listenersRoot })
            else { return .undefined }
            let mapVal = vm.getRoot(lRoot)
            guard mapVal.isObject else { return .undefined }
            let arrVal = vm.getProperty(mapVal, atomId: vm.internAtom(typeName))
            guard arrVal.isObject else { return .undefined }
            let aIdx = vm.pushTempRoot(arrVal)
            let len = vm.getArrayLikeLength(vm.tempRoot(at: aIdx))
            let targetRaw = vm.tempRoot(at: fnIdx).raw
            for i in 0..<len {
                let entry = vm.getIndexedElement(vm.tempRoot(at: aIdx), index: i)
                if entry.isObject && vm.getProperty(entry, atomId: aFn).raw == targetRaw {
                    let eIdx = vm.pushTempRoot(entry)
                    try vm.defineOwnProperty(vm.tempRoot(at: eIdx), atomId: aRemoved, value: .bool(true), attrs: .defaultData)
                    vm.popTempRoots(to: eIdx)
                }
            }
            return .undefined
        }, name: "removeEventListener", length: 2)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "removeEventListener", value: removeListenerFn, attrs: .builtinMethod)

        let dispatchEventFn = try registerNativeFunction({ vm, thisVal, args in
            guard let ev = args.first, ev.isObject else {
                throw VMError.jsException("TypeError: dispatchEvent requires an event object")
            }
            let thisIdx = vm.pushTempRoot(thisVal)
            let evIdx = vm.pushTempRoot(ev)
            defer { vm.popTempRoots(to: thisIdx) }
            let typeName = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: evIdx), atomId: aType))
            try vm.dispatchWSEvent(on: thisIdx, type: typeName) { _, _ in }
            return .bool(true)
        }, name: "dispatchEvent", length: 1)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "dispatchEvent", value: dispatchEventFn, attrs: .builtinMethod)

        // WebSocket.prototype.send(data)
        let sendFn = try registerNativeFunction({ vm, thisVal, args in
            guard let box = vm.unwrapHostObject(thisVal, as: JSWebSocketBox.self) else {
                throw VMError.jsException("TypeError: WebSocket.prototype.send called on incompatible receiver")
            }
            let curState = box.state.withLock { $0.readyState }
            if curState == JSWebSocketBox.CONNECTING {
                throw VMError.jsException("InvalidStateError: WebSocket is still in CONNECTING state")
            }
            if curState != JSWebSocketBox.OPEN {
                return .undefined
            }
            guard let dataVal = args.first else {
                throw VMError.jsException("TypeError: WebSocket.send requires 1 argument")
            }
            let dIdx = vm.pushTempRoot(dataVal)
            defer { vm.popTempRoots(to: dIdx) }
            let v = vm.tempRoot(at: dIdx)
            let opcode: UInt8
            let payload: [UInt8]
            if v.isObject, let ptr = v.asPtr, !ptr.isNull {
                vm.syncFromC()
                let k = UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
                if k == CH_CELL_ARRAY_BUFFER || k == CH_CELL_TYPED_ARRAY || k == CH_CELL_DATA_VIEW {
                    opcode = 0x2 // binary
                    payload = try vm.extractBufferSourceBytes(v)
                } else {
                    opcode = 0x1 // text
                    payload = Array((try vm.toJSString(v)).utf8)
                }
            } else {
                opcode = 0x1 // text
                payload = Array((try vm.toJSString(v)).utf8)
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
        }, name: "send", length: 1)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "send", value: sendFn, attrs: .builtinMethod)

        // WebSocket.prototype.close(code, reason)
        let closeFn = try registerNativeFunction({ vm, thisVal, args in
            guard let box = vm.unwrapHostObject(thisVal, as: JSWebSocketBox.self) else {
                throw VMError.jsException("TypeError: WebSocket.prototype.close called on incompatible receiver")
            }
            var code: Int? = nil
            var reason: String = ""
            if args.count >= 1 && !args[0].isUndefined {
                let c = Int(try vm.toNumberThrowing(args[0]))
                guard c == 1000 || (c >= 3000 && c <= 4999) else {
                    throw VMError.jsException("InvalidAccessError: WebSocket close code must be 1000 or 3000-4999")
                }
                code = c
            }
            if args.count >= 2 && !args[1].isUndefined {
                reason = try vm.toJSString(args[1])
                if reason.utf8.count > 123 {
                    throw VMError.jsException("SyntaxError: WebSocket close reason exceeds 123 UTF-8 bytes")
                }
            }

            let action: Int = box.state.withLock { s in
                if s.readyState == JSWebSocketBox.CLOSING || s.readyState == JSWebSocketBox.CLOSED {
                    return 0
                }
                let prev = s.readyState
                s.readyState = JSWebSocketBox.CLOSING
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
        }, name: "close", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "close", value: closeFn, attrs: .builtinMethod)

        // Helper to post final close event & unpin wsObjRoot + listenersRoot exactly once.
        @Sendable
        func finishWSConnection(_ box: JSWebSocketBox, code: Int, reason: String, wasClean: Bool, errorMessage: String? = nil) {
            let rootsToUnpin: (wsRoot: HostRoot, lRoot: HostRoot?)? = box.state.withLock { s in
                if s.closedNotified { return nil }
                s.closedNotified = true
                s.readyState = JSWebSocketBox.CLOSED
                let t = s.transport
                s.transport = nil
                t?.close()
                guard let r = s.wsObjRoot else { return nil }
                s.wsObjRoot = nil
                return (r, s.listenersRoot)
            }
            guard let roots = rootsToUnpin else { return }
            let clearListeners: @Sendable (JSVM) -> Void = { vm in
                let lr = box.state.withLock { s -> HostRoot? in
                    let r = s.listenersRoot
                    s.listenersRoot = nil
                    return r
                }
                if let lr { vm.unpinRoot(lr) }
            }
            box.loop.postCompletion(
                work: { vm in
                    defer {
                        clearListeners(vm)
                        vm.unpinRoot(roots.wsRoot)
                    }
                    let wsObj = vm.getRoot(roots.wsRoot)
                    let wsIdx = vm.pushTempRoot(wsObj)
                    defer { vm.popTempRoots(to: wsIdx) }
                    if let errMsg = errorMessage {
                        try vm.dispatchWSEvent(on: wsIdx, type: "error") { vm, evIdx in
                            let mStr = try vm.allocString(errMsg)
                            let mIdx = vm.pushTempRoot(mStr)
                            try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom("message"), value: vm.tempRoot(at: mIdx), attrs: .defaultData)
                        }
                    }
                    try vm.dispatchWSEvent(on: wsIdx, type: "close") { vm, evIdx in
                        try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom("code"), value: .number(Double(code)), attrs: .defaultData)
                        let rStr = try vm.allocString(reason)
                        let rIdx = vm.pushTempRoot(rStr)
                        try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom("reason"), value: vm.tempRoot(at: rIdx), attrs: .defaultData)
                        try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom("wasClean"), value: .bool(wasClean), attrs: .defaultData)
                    }
                },
                cleanup: { vm in
                    clearListeners(vm)
                    vm.unpinRoot(roots.wsRoot)
                }
            )
        }

        // Constructor: new WebSocket(url, protocolsOrOptions?)
        let wsCtor = try registerNativeFunction({ vm, _, args in
            guard let urlArg = args.first else {
                throw VMError.jsException("TypeError: WebSocket constructor requires at least 1 argument")
            }
            let uIdx = vm.pushTempRoot(urlArg)
            let pIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: uIdx) }

            let rawURLStr = try vm.toJSString(vm.tempRoot(at: uIdx))
            guard let urlBox = JSURLBox(input: rawURLStr, base: nil),
                  let scheme = urlBox.components.scheme,
                  (scheme == "ws" || scheme == "wss"),
                  let host = urlBox.components.host, !host.isEmpty
            else {
                throw VMError.jsException("SyntaxError: Invalid WebSocket URL: \(rawURLStr)")
            }
            let isTLS = (scheme == "wss")
            let port = UInt16(clamping: urlBox.components.port ?? (isTLS ? 443 : 80))
            let reqPath = (urlBox.pathname.isEmpty ? "/" : urlBox.pathname) + urlBox.search
            let hostHeader = urlBox.host
            let normalizedURL = urlBox.href
            let wsOrigin = urlBox.origin

            var requestedProtocols: [String] = []
            var extraHeaders: [(String, String)] = []
            var rejectUnauthorized = true
            var caPEM: Data? = nil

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
                        caPEM = Data((try vm.toJSString(caProp)).utf8)
                    } else if caProp.isObject {
                        if let bytes = try? vm.extractBufferSourceBytes(caProp) {
                            caPEM = Data(bytes)
                        }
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
                throw VMError.jsException("SyntaxError: Duplicate WebSocket subprotocol")
            }

            // Allocate host object first with a placeholder box? Allocate box after pinning the JS object!
            // Create temporary placeholder root, then replace immediately on the same VM thread before starting worker.
            let eventLoop = vm.ensureEventLoop()
            let placeholderRoot = vm.pinRoot(.undefined)
            let listenersObjPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let listenersRoot = vm.pinRoot(.object(listenersObjPtr))
            let box = JSWebSocketBox(url: normalizedURL, loop: eventLoop, wsObjRoot: placeholderRoot, listenersRoot: listenersRoot)
            let proto = vm.getOldIntrinsicRoot(wsProtoRoot).asPtr!
            let wsObj = try vm.allocHostObject(box, shapeId: wsShapeId, proto: proto)
            let wsIdx = vm.pushTempRoot(wsObj)
            try vm.setProperty(vm.tempRoot(at: wsIdx), atomId: vm.internAtom("onopen"), value: .null)
            try vm.setProperty(vm.tempRoot(at: wsIdx), atomId: vm.internAtom("onmessage"), value: .null)
            try vm.setProperty(vm.tempRoot(at: wsIdx), atomId: vm.internAtom("onerror"), value: .null)
            try vm.setProperty(vm.tempRoot(at: wsIdx), atomId: vm.internAtom("onclose"), value: .null)
            let liveRoot = vm.pinRoot(vm.tempRoot(at: wsIdx))
            vm.unpinRoot(placeholderRoot)
            box.state.withLock { $0.wsObjRoot = liveRoot }

            eventLoop.beginAsyncOp()
            let reqProtocolsCopy = requestedProtocols
            let extraHeadersCopy = extraHeaders
            let rejectUnauthCopy = rejectUnauthorized
            let caCopy = caPEM

            let worker = Thread {
                // 1. Connect TCP or TLS
                let transport: WSTransport
                do {
                    if isTLS {
                        let tlsConn = try ChamoisTLSConnection.connect(options: ChamoisTLSClientOptions(
                            host: host,
                            port: port,
                            serverName: host,
                            rejectUnauthorized: rejectUnauthCopy,
                            caPEM: caCopy,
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
                    finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket connect failed: \(error.localizedDescription)")
                    return
                }

                let cancelledEarly: Bool = box.state.withLock { s in
                    if s.readyState != JSWebSocketBox.CONNECTING { return true }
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
                    finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket handshake write failed: \(error.localizedDescription)")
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
                        finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket handshake read failed: \(error.localizedDescription)")
                        return
                    }
                }

                let hdrEndIdx = headerEnd!
                let headerText = String(decoding: rxBuf[0..<hdrEndIdx], as: UTF8.self)
                rxBuf.removeFirst(hdrEndIdx + 4)

                let lines = headerText.components(separatedBy: "\r\n")
                guard let statusLine = lines.first, statusLine.contains(" 101") else {
                    finishWSConnection(box, code: 1006, reason: "", wasClean: false, errorMessage: "WebSocket handshake failed: \(lines.first ?? "invalid response")")
                    return
                }
                var respHeaders: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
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
                let openRoot: HostRoot? = box.state.withLock { s in
                    if s.readyState != JSWebSocketBox.CONNECTING { return nil }
                    s.readyState = JSWebSocketBox.OPEN
                    s.selectedProtocol = selectedProto
                    s.extensions = selectedExt
                    return s.wsObjRoot
                }
                guard let openRoot else {
                    finishWSConnection(box, code: 1006, reason: "", wasClean: false)
                    return
                }
                box.loop.post { vm in
                    let isAlive = box.state.withLock { !$0.closedNotified && $0.wsObjRoot != nil }
                    guard isAlive else { return }
                    let wsObj = vm.getRoot(openRoot)
                    let wsIdx = vm.pushTempRoot(wsObj)
                    defer { vm.popTempRoots(to: wsIdx) }
                    try vm.dispatchWSEvent(on: wsIdx, type: "open") { _, _ in }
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
                            if box.state.withLock({ $0.readyState == JSWebSocketBox.CLOSED }) { return false }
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
                            s.readyState = JSWebSocketBox.CLOSING
                            return true
                        }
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
                            box.loop.post { vm in
                                let aliveRoot: HostRoot? = box.state.withLock { !$0.closedNotified ? $0.wsObjRoot : nil }
                                guard let aliveRoot else { return }
                                let wsObj = vm.getRoot(aliveRoot)
                                let wsIdx = vm.pushTempRoot(wsObj)
                                defer { vm.popTempRoots(to: wsIdx) }
                                try vm.dispatchWSEvent(on: wsIdx, type: "message") { vm, evIdx in
                                    let dataVal: JSValue
                                    if msgIsText {
                                        dataVal = try vm.allocString(String(decoding: msgPayload, as: UTF8.self))
                                    } else {
                                        dataVal = try msgPayload.withUnsafeBufferPointer { try vm.allocArrayBuffer(copying: $0) }
                                    }
                                    let dIdx = vm.pushTempRoot(dataVal)
                                    try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom("data"), value: vm.tempRoot(at: dIdx), attrs: .defaultData)
                                    let origStr = try vm.allocString(wsOrigin)
                                    let oIdx = vm.pushTempRoot(origStr)
                                    try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom("origin"), value: vm.tempRoot(at: oIdx), attrs: .defaultData)
                                }
                            }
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
                            box.loop.post { vm in
                                let aliveRoot: HostRoot? = box.state.withLock { !$0.closedNotified ? $0.wsObjRoot : nil }
                                guard let aliveRoot else { return }
                                let wsObj = vm.getRoot(aliveRoot)
                                let wsIdx = vm.pushTempRoot(wsObj)
                                defer { vm.popTempRoots(to: wsIdx) }
                                try vm.dispatchWSEvent(on: wsIdx, type: "message") { vm, evIdx in
                                    let dataVal: JSValue
                                    if msgIsText {
                                        dataVal = try vm.allocString(String(decoding: msgPayload, as: UTF8.self))
                                    } else {
                                        dataVal = try msgPayload.withUnsafeBufferPointer { try vm.allocArrayBuffer(copying: $0) }
                                    }
                                    let dIdx = vm.pushTempRoot(dataVal)
                                    try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom("data"), value: vm.tempRoot(at: dIdx), attrs: .defaultData)
                                    let origStr = try vm.allocString(wsOrigin)
                                    let oIdx = vm.pushTempRoot(origStr)
                                    try vm.defineOwnProperty(vm.tempRoot(at: evIdx), atomId: vm.internAtom("origin"), value: vm.tempRoot(at: oIdx), attrs: .defaultData)
                                }
                            }
                        }

                    default:
                        break frameLoop
                    }
                }

                // Wait for any in-flight close frame write before shutting down transport
                box.writeQueue.sync {}
                finishWSConnection(box, code: closeCode, reason: closeReason, wasClean: cleanClose)
            }
            worker.name = "chamois.ws.client"
            worker.start()

            return vm.tempRoot(at: wsIdx)
        }, name: "WebSocket", length: 1, isConstructor: true, prototype: getOldIntrinsicRoot(wsProtoRoot).asPtr!)
        let wsCtorPin = pinRoot(wsCtor)
        defer { unpinRoot(wsCtorPin) }

        try defineBuiltin(getRoot(wsCtorPin), name: "CONNECTING", value: .number(0), attrs: .enumerable)
        try defineBuiltin(getRoot(wsCtorPin), name: "OPEN", value: .number(1), attrs: .enumerable)
        try defineBuiltin(getRoot(wsCtorPin), name: "CLOSING", value: .number(2), attrs: .enumerable)
        try defineBuiltin(getRoot(wsCtorPin), name: "CLOSED", value: .number(3), attrs: .enumerable)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "constructor", value: getRoot(wsCtorPin), attrs: .builtinMethod)
        try defineWebTag("WebSocket", on: getOldIntrinsicRoot(wsProtoRoot))
        try defineBuiltin(.object(globalObject), name: "WebSocket", value: getRoot(wsCtorPin), attrs: .builtinMethod)
    }
}
