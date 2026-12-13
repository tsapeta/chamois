import Chamois
import CryptoKit
import Darwin
import Foundation

// MARK: - Chrome DevTools Protocol (CDP) Inspector Server (`--inspect` / `--inspect-brk`)

struct CDPTargetConfig {
    let host: String
    let port: UInt16
    let breakOnStart: Bool
}

final class CDPInspectorServer: @unchecked Sendable {
    private struct QueuedCommand {
        let id: Int
        let method: String
        let params: [String: Any]
        let clientFd: Int32
    }

    private struct BreakpointRecord {
        let id: String
        let url: String
        let lineNumber: Int
    }

    private enum StepMode {
        case none
        case into
        case over(depth: Int)
        case out(depth: Int)
    }

    let host: String
    private(set) var boundPort: UInt16
    let targetId: String
    let title: String
    let scriptURL: String
    let breakOnStart: Bool

    private var listenFd: Int32 = -1
    private var serverThread: Thread?
    private let cond = NSCondition()
    private var stopped = false
    private var clientFds: [Int32] = []
    private var pendingCommands: [QueuedCommand] = []
    private var hasClientConnected = false
    private var waitingForInitialResume = false
    private var isPaused = false
    private var pauseRequested = false
    private var stepMode: StepMode = .none

    // Owned strictly by the VM thread
    private weak var attachedVM: JSVM?
    private var scriptSources: [String: (url: String, source: String)] = [:]
    private var runtimeEnabled = false
    private var debuggerEnabled = false
    private var profilerEnabled = false
    private var samplingIntervalUs = 250
    private var breakpoints: [String: BreakpointRecord] = [:]
    private var nextBreakpointNum = 1
    private var pinnedObjects: [String: HostRoot] = [:]
    private var nextObjectId = 1
    private var hitBreakpointLines: Set<String> = []

    init(host: String = "127.0.0.1", port: UInt16 = 9229, title: String, scriptURL: String, breakOnStart: Bool) {
        self.host = host
        self.boundPort = port
        self.targetId = UUID().uuidString.lowercased()
        self.title = title
        self.scriptURL = scriptURL
        self.breakOnStart = breakOnStart
    }

    deinit {
        stop()
    }

    var webSocketURL: String {
        "ws://\(host):\(boundPort)/\(targetId)"
    }

    func registerScript(scriptId: String, url: String, source: String) {
        scriptSources[scriptId] = (url: url, source: source)
        if debuggerEnabled {
            emitScriptParsed(scriptId: scriptId, url: url, source: source)
        }
    }

    func attach(to vm: JSVM) {
        attachedVM = vm

        let prevLog = vm.onConsoleLog
        let prevWarn = vm.onConsoleWarn
        let prevError = vm.onConsoleError

        vm.onConsoleLog = { [weak self] line in
            prevLog?(line)
            self?.emitConsoleEvent(type: "log", text: line)
        }
        vm.onConsoleWarn = { [weak self] line in
            prevWarn?(line)
            self?.emitConsoleEvent(type: "warning", text: line)
        }
        vm.onConsoleError = { [weak self] line in
            prevError?(line)
            self?.emitConsoleEvent(type: "error", text: line)
        }

        vm.onDebugEvent = { [weak self] vm, kind, fnId, pc in
            guard let self else { return true }
            return self.handleDebugEvent(vm: vm, kind: kind, fnId: fnId, pc: pc)
        }

        if breakOnStart {
            vm.setDebuggerEnabled(true)
        }
    }

    func start() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = boundPort.bigEndian
        if host == "localhost" || host == "127.0.0.1" {
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        } else if host == "0.0.0.0" {
            addr.sin_addr.s_addr = INADDR_ANY
        } else {
            addr.sin_addr.s_addr = inet_addr(host)
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "Failed to bind inspector on \(host):\(boundPort): \(String(cString: strerror(err)))"
            ])
        }

        // Read back actual assigned port (supports port 0 ephemeral binding in tests!)
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gnRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &boundLen)
            }
        }
        if gnRes == 0 {
            self.boundPort = UInt16(bigEndian: boundAddr.sin_port)
        }

        guard Darwin.listen(fd, 8) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        self.listenFd = fd
        let t = Thread { [weak self] in
            self?.acceptLoop()
        }
        t.name = "chamois.cdp.inspector"
        t.start()
        self.serverThread = t

        writeStderr("Debugger listening on \(webSocketURL)\n")
        writeStderr("Open chrome://inspect or connect DevTools to http://\(host):\(boundPort)/json\n")
    }

    func stop() {
        cond.lock()
        if stopped {
            cond.unlock()
            return
        }
        stopped = true
        isPaused = false
        waitingForInitialResume = false
        let fds = clientFds
        clientFds.removeAll()
        let lfd = listenFd
        listenFd = -1
        cond.broadcast()
        cond.unlock()

        for cfd in fds {
            Darwin.shutdown(cfd, SHUT_RDWR)
            Darwin.close(cfd)
        }
        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        if let vm = attachedVM {
            for (_, root) in pinnedObjects {
                vm.unpinRoot(root)
            }
            pinnedObjects.removeAll()
        }
    }

    /// Block the VM thread at startup when `--inspect-brk` is enabled until DevTools attaches and resumes.
    func waitForInitialBreakIfNeeded(vm: JSVM) {
        guard breakOnStart else { return }
        cond.lock()
        waitingForInitialResume = true
        isPaused = true
        cond.unlock()

        writeStderr("Waiting for debugger to attach (--inspect-brk)...\n")
        pumpPausedLoop(vm: vm, reason: "Break on start", isInitialBreak: true)
    }

    /// Drain any queued CDP commands synchronously on the VM thread (non-blocking).
    func drainPendingCommands(vm: JSVM) {
        while true {
            cond.lock()
            let cmd = pendingCommands.isEmpty ? nil : pendingCommands.removeFirst()
            cond.unlock()
            guard let cmd else { break }
            executeCommandOnVMThread(cmd, vm: vm)
        }
    }

    /// Keep the process alive briefly while an active debugger client is still connected (for `--inspect-brk`).
    func waitForDisconnectIfAttached(vm: JSVM) {
        cond.lock()
        let shouldWait = breakOnStart && hasClientConnected && !stopped
        cond.unlock()
        guard shouldWait else { return }

        writeStderr("Execution completed. Waiting for debugger to disconnect...\n")
        while true {
            cond.lock()
            while pendingCommands.isEmpty && !clientFds.isEmpty && !stopped {
                cond.wait()
            }
            if stopped || clientFds.isEmpty {
                cond.unlock()
                break
            }
            let cmd = pendingCommands.removeFirst()
            cond.unlock()
            executeCommandOnVMThread(cmd, vm: vm)
        }
    }

    // MARK: VM-Thread Debug Event & Pause Pump

    private func handleDebugEvent(vm: JSVM, kind: DebugEventKind, fnId: UInt32, pc: UInt32) -> Bool {
        // Always drain any non-blocking commands queued by DevTools.
        drainPendingCommands(vm: vm)

        cond.lock()
        let wantPause = pauseRequested
        let curStep = stepMode
        let isStopped = stopped
        cond.unlock()

        if isStopped { return true }

        var shouldBreak = false
        var reason = "other"

        if wantPause {
            shouldBreak = true
            reason = "debugCommand"
        } else {
            let frames = vm.captureCallFrames()
            let depth = frames.count
            switch curStep {
            case .into:
                shouldBreak = true
                reason = "step"
            case .over(let targetDepth):
                if depth <= targetDepth {
                    shouldBreak = true
                    reason = "step"
                }
            case .out(let targetDepth):
                if depth < targetDepth {
                    shouldBreak = true
                    reason = "step"
                }
            case .none:
                break
            }

            if !shouldBreak && !breakpoints.isEmpty, let top = frames.first {
                for (_, bp) in breakpoints {
                    if (bp.url == top.sourceURL || top.sourceURL.hasSuffix(bp.url)) &&
                       (bp.lineNumber == top.lineNumber || kind == .call) {
                        let key = "\(bp.id):\(fnId):\(pc)"
                        if hitBreakpointLines.insert(key).inserted || kind == .call {
                            shouldBreak = true
                            reason = "breakpoint"
                            break
                        }
                    }
                }
            }
        }

        if shouldBreak {
            cond.lock()
            pauseRequested = false
            stepMode = .none
            isPaused = true
            cond.unlock()
            pumpPausedLoop(vm: vm, reason: reason, isInitialBreak: false)
        }
        return true
    }

    private func pumpPausedLoop(vm: JSVM, reason: String, isInitialBreak: Bool) {
        if !isInitialBreak {
            emitDebuggerPaused(vm: vm, reason: reason)
        }
        while true {
            cond.lock()
            while pendingCommands.isEmpty && isPaused && !stopped {
                cond.wait()
            }
            if stopped || !isPaused {
                cond.unlock()
                break
            }
            let cmd = pendingCommands.removeFirst()
            cond.unlock()
            executeCommandOnVMThread(cmd, vm: vm)
        }
        if debuggerEnabled && !isInitialBreak {
            broadcastEvent(method: "Debugger.resumed", params: [:])
        }
    }

    // MARK: CDP Command Dispatcher (strictly on VM thread)

    private func executeCommandOnVMThread(_ cmd: QueuedCommand, vm: JSVM) {
        let result: [String: Any]
        switch cmd.method {
        case "Runtime.enable":
            runtimeEnabled = true
            sendResponse(id: cmd.id, result: [:], to: cmd.clientFd)
            sendEvent(method: "Runtime.executionContextCreated", params: [
                "context": [
                    "id": 1,
                    "origin": "chamois://\(title)",
                    "name": title,
                ]
            ], to: cmd.clientFd)
            return

        case "Runtime.runIfWaitingForDebugger":
            cond.lock()
            if waitingForInitialResume {
                waitingForInitialResume = false
                isPaused = false
                cond.broadcast()
            }
            cond.unlock()
            result = [:]

        case "Runtime.evaluate":
            let expr = cmd.params["expression"] as? String ?? ""
            result = evaluateForCDP(expr, vm: vm)

        case "Runtime.getProperties":
            let objectId = cmd.params["objectId"] as? String ?? ""
            result = getPropertiesForCDP(objectId: objectId, vm: vm)

        case "Runtime.releaseObject":
            if let oid = cmd.params["objectId"] as? String, let root = pinnedObjects.removeValue(forKey: oid) {
                vm.unpinRoot(root)
            }
            result = [:]

        case "Runtime.releaseObjectGroup":
            for (_, root) in pinnedObjects { vm.unpinRoot(root) }
            pinnedObjects.removeAll()
            result = [:]

        case "Runtime.getHeapUsage":
            result = [
                "usedSize": vm.heap.nurseryUsedBytes + vm.heap.oldUsedBytes,
                "totalSize": vm.heap.nurseryUsedBytes + vm.heap.oldUsedBytes,
            ]

        case "Debugger.enable":
            debuggerEnabled = true
            vm.setDebuggerEnabled(true)
            sendResponse(id: cmd.id, result: ["debuggerId": targetId], to: cmd.clientFd)
            for (sid, info) in scriptSources.sorted(by: { $0.key < $1.key }) {
                emitScriptParsed(scriptId: sid, url: info.url, source: info.source, onlyTo: cmd.clientFd)
            }
            if waitingForInitialResume {
                emitDebuggerPaused(vm: vm, reason: "Break on start", onlyTo: cmd.clientFd)
            }
            return

        case "Debugger.disable":
            debuggerEnabled = false
            breakpoints.removeAll()
            vm.setDebuggerEnabled(false)
            cond.lock()
            isPaused = false
            waitingForInitialResume = false
            stepMode = .none
            cond.broadcast()
            cond.unlock()
            result = [:]

        case "Debugger.getScriptSource":
            let scriptId = cmd.params["scriptId"] as? String ?? "1"
            let src = scriptSources[scriptId]?.source ?? ""
            result = ["scriptSource": src]

        case "Debugger.setBreakpointByUrl":
            let url = cmd.params["url"] as? String ?? scriptURL
            let line = cmd.params["lineNumber"] as? Int ?? 0
            let bpId = "bp:\(nextBreakpointNum):\(url):\(line)"
            nextBreakpointNum += 1
            breakpoints[bpId] = BreakpointRecord(id: bpId, url: url, lineNumber: line)
            vm.setDebuggerEnabled(true)
            let scriptId = scriptSources.first(where: { $0.value.url == url || $0.value.url.hasSuffix(url) })?.key ?? "1"
            result = [
                "breakpointId": bpId,
                "locations": [[
                    "scriptId": scriptId,
                    "lineNumber": line,
                    "columnNumber": 0,
                ]],
            ]

        case "Debugger.removeBreakpoint":
            if let bpId = cmd.params["breakpointId"] as? String {
                breakpoints.removeValue(forKey: bpId)
            }
            result = [:]

        case "Debugger.pause":
            cond.lock()
            pauseRequested = true
            cond.unlock()
            vm.setDebuggerEnabled(true)
            result = [:]

        case "Debugger.resume":
            cond.lock()
            waitingForInitialResume = false
            isPaused = false
            stepMode = .none
            cond.broadcast()
            cond.unlock()
            result = [:]

        case "Debugger.stepInto":
            cond.lock()
            waitingForInitialResume = false
            isPaused = false
            stepMode = .into
            cond.broadcast()
            cond.unlock()
            result = [:]

        case "Debugger.stepOver":
            let curDepth = max(1, vm.captureCallFrames().count)
            cond.lock()
            waitingForInitialResume = false
            isPaused = false
            stepMode = .over(depth: curDepth)
            cond.broadcast()
            cond.unlock()
            result = [:]

        case "Debugger.stepOut":
            let curDepth = max(1, vm.captureCallFrames().count)
            cond.lock()
            waitingForInitialResume = false
            isPaused = false
            stepMode = .out(depth: curDepth)
            cond.broadcast()
            cond.unlock()
            result = [:]

        case "Debugger.evaluateOnCallFrame":
            let expr = cmd.params["expression"] as? String ?? ""
            result = evaluateForCDP(expr, vm: vm)

        case "Profiler.enable":
            profilerEnabled = true
            result = [:]

        case "Profiler.disable":
            profilerEnabled = false
            result = [:]

        case "Profiler.setSamplingInterval":
            if let interval = cmd.params["interval"] as? Int, interval >= 50 {
                samplingIntervalUs = interval
            }
            result = [:]

        case "Profiler.start":
            vm.startCPUProfile(samplingIntervalUs: samplingIntervalUs)
            result = [:]

        case "Profiler.stop":
            let report = vm.stopCPUProfile()
            if let data = try? report.profile.toJSONData(),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = ["profile": obj]
            } else {
                result = ["profile": [:]]
            }

        case "HeapProfiler.enable", "HeapProfiler.disable":
            result = [:]

        case "HeapProfiler.collectGarbage":
            try? vm.collectMajorGC()
            result = [:]

        default:
            // Return empty result for benign DevTools probe commands (e.g. Debugger.setAsyncCallStackDepth,
            // Debugger.setBlackboxPatterns, Debugger.setPauseOnExceptions, Schema.getDomains).
            result = [:]
        }

        sendResponse(id: cmd.id, result: result, to: cmd.clientFd)
    }

    private func evaluateForCDP(_ expression: String, vm: JSVM) -> [String: Any] {
        do {
            let val = try vm.evaluate(expression, moduleName: "<devtools>", language: .typeScript)
            return ["result": makeRemoteObject(val, vm: vm)]
        } catch {
            let desc = "\(error)"
            return [
                "result": [
                    "type": "object",
                    "subtype": "error",
                    "className": "Error",
                    "description": desc,
                ],
                "exceptionDetails": [
                    "exceptionId": 1,
                    "text": desc,
                    "lineNumber": 0,
                    "columnNumber": 0,
                ],
            ]
        }
    }

    private func makeRemoteObject(_ val: JSValue, vm: JSVM) -> [String: Any] {
        if val.isUndefined {
            return ["type": "undefined"]
        }
        if val.isNull {
            return ["type": "object", "subtype": "null", "value": NSNull()]
        }
        if let b = val.asBool {
            return ["type": "boolean", "value": b]
        }
        if let n = val.asNumber {
            if n.isNaN { return ["type": "number", "unserializableValue": "NaN", "description": "NaN"] }
            if n.isInfinite {
                let s = n > 0 ? "Infinity" : "-Infinity"
                return ["type": "number", "unserializableValue": s, "description": s]
            }
            return ["type": "number", "value": n, "description": vm.toDisplayString(val)]
        }
        if val.isString && !vm.isSymbolValue(val) {
            return ["type": "string", "value": vm.readString(val) ?? ""]
        }
        if vm.isSymbolValue(val) {
            return ["type": "symbol", "description": vm.toDisplayString(val)]
        }
        if vm.isBigIntValue(val) {
            let s = vm.bigIntToString(val, radix: 10) + "n"
            return ["type": "bigint", "unserializableValue": s, "description": s]
        }
        let oid = "chamois-obj-\(nextObjectId)"
        nextObjectId += 1
        pinnedObjects[oid] = vm.pinRoot(val)
        if vm.isCallable(val) {
            return [
                "type": "function",
                "className": "Function",
                "description": vm.toDisplayString(val),
                "objectId": oid,
            ]
        }
        return [
            "type": "object",
            "className": "Object",
            "description": vm.toDisplayString(val),
            "objectId": oid,
        ]
    }

    private func getPropertiesForCDP(objectId: String, vm: JSVM) -> [String: Any] {
        guard let root = pinnedObjects[objectId] else {
            return ["result": []]
        }
        var propList: [[String: Any]] = []
        do {
            try vm.withBoundary {
                let target = vm.getRoot(root)
                let keysObj = try vm.evaluate("Object.keys", moduleName: "<devtools>")
                let keysVal = try vm.call(keysObj, thisVal: .undefined, args: [target])
                let kPin = vm.pinRoot(keysVal)
                defer { vm.unpinRoot(kPin) }
                let lenVal = try vm.getPropertyThrowing(vm.getRoot(kPin), atomId: vm.internAtom("length"))
                let len = Int(lenVal.asNumber ?? 0)
                for i in 0..<min(len, 256) {
                    let k = try vm.getPropertyThrowing(vm.getRoot(kPin), atomId: vm.internAtom(String(i)))
                    guard let kName = vm.readString(k) else { continue }
                    let v = try vm.getPropertyThrowing(vm.getRoot(root), atomId: vm.internAtom(kName))
                    propList.append([
                        "name": kName,
                        "value": makeRemoteObject(v, vm: vm),
                        "writable": true,
                        "configurable": true,
                        "enumerable": true,
                        "isOwn": true,
                    ])
                }
            }
        } catch {}
        return ["result": propList]
    }

    private func emitScriptParsed(scriptId: String, url: String, source: String, onlyTo fd: Int32? = nil) {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        let params: [String: Any] = [
            "scriptId": scriptId,
            "url": url,
            "startLine": 0,
            "startColumn": 0,
            "endLine": max(0, lines.count - 1),
            "endColumn": lines.last?.count ?? 0,
            "executionContextId": 1,
            "hash": String(format: "%08x", source.hashValue),
            "length": source.utf16.count,
        ]
        if let fd {
            sendEvent(method: "Debugger.scriptParsed", params: params, to: fd)
        } else {
            broadcastEvent(method: "Debugger.scriptParsed", params: params)
        }
    }

    private func emitDebuggerPaused(vm: JSVM, reason: String, onlyTo fd: Int32? = nil) {
        let rawFrames = vm.captureCallFrames()
        var cdpFrames: [[String: Any]] = []
        if rawFrames.isEmpty {
            let sid = scriptSources.keys.sorted().first ?? "1"
            let url = scriptSources[sid]?.url ?? scriptURL
            cdpFrames.append([
                "callFrameId": "cf:0",
                "functionName": "(program)",
                "location": ["scriptId": sid, "lineNumber": 0, "columnNumber": 0],
                "url": url,
                "scopeChain": [[
                    "type": "global",
                    "object": ["type": "object", "className": "global", "description": "global"],
                ]],
                "this": ["type": "object", "className": "global", "description": "global"],
            ])
        } else {
            for f in rawFrames {
                cdpFrames.append([
                    "callFrameId": "cf:\(f.frameIndex)",
                    "functionName": f.functionName,
                    "location": [
                        "scriptId": f.scriptId == "0" ? "1" : f.scriptId,
                        "lineNumber": f.lineNumber,
                        "columnNumber": f.columnNumber,
                    ],
                    "url": f.sourceURL,
                    "scopeChain": [[
                        "type": "global",
                        "object": ["type": "object", "className": "global", "description": "global"],
                    ]],
                    "this": ["type": "undefined"],
                ])
            }
        }
        let params: [String: Any] = [
            "callFrames": cdpFrames,
            "reason": reason,
        ]
        if let fd {
            sendEvent(method: "Debugger.paused", params: params, to: fd)
        } else {
            broadcastEvent(method: "Debugger.paused", params: params)
        }
    }

    private func emitConsoleEvent(type: String, text: String) {
        guard runtimeEnabled else { return }
        broadcastEvent(method: "Runtime.consoleAPICalled", params: [
            "type": type,
            "args": [["type": "string", "value": text]],
            "executionContextId": 1,
            "timestamp": Date().timeIntervalSince1970 * 1000.0,
        ])
    }

    // MARK: Network Accept Loop + HTTP / RFC 6455 WebSocket Transport

    private func acceptLoop() {
        while true {
            let lfd = listenFd
            if lfd < 0 { break }
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(lfd, sa, &clientLen)
                }
            }
            if cfd < 0 {
                cond.lock()
                let isStopped = stopped
                cond.unlock()
                if isStopped { break }
                continue
            }
            var noSigPipe: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            let clientThread = Thread { [weak self] in
                self?.handleClient(fd: cfd)
            }
            clientThread.name = "chamois.cdp.client"
            clientThread.start()
        }
    }

    private func handleClient(fd: Int32) {
        defer {
            cond.lock()
            clientFds.removeAll { $0 == fd }
            cond.broadcast()
            cond.unlock()
            Darwin.close(fd)
        }

        // Read HTTP request header up to \r\n\r\n
        var headerData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let delim = Data([13, 10, 13, 10])
        var leftover = Data()

        while headerData.count < 32_768 {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return }
            headerData.append(chunk, count: n)
            if let range = headerData.range(of: delim) {
                leftover = headerData.subdata(in: range.upperBound..<headerData.count)
                headerData = headerData.subdata(in: 0..<range.lowerBound)
                break
            }
        }

        guard let headerText = String(data: headerData, encoding: .utf8) else { return }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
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
            sendAll(fd: fd, data: Data(resp.utf8))

            cond.lock()
            clientFds.append(fd)
            hasClientConnected = true
            cond.broadcast()
            cond.unlock()

            readWebSocketLoop(fd: fd, initialBuffer: leftover)
            return
        }

        // Serve standard CDP HTTP discovery endpoints
        let jsonBody: Data
        if path == "/json/version" {
            let obj: [String: Any] = [
                "Browser": "Chamois/\(chamoisVersion)",
                "Protocol-Version": "1.3",
                "V8-Version": "chamois-\(chamoisVersion)",
            ]
            jsonBody = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])) ?? Data("{}".utf8)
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
            jsonBody = (try? JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted])) ?? Data("[]".utf8)
        } else {
            let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAll(fd: fd, data: Data(notFound.utf8))
            return
        }

        let httpResp =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: application/json; charset=UTF-8\r\n" +
            "Cache-Control: no-cache\r\n" +
            "Content-Length: \(jsonBody.count)\r\n" +
            "Connection: close\r\n\r\n"
        var full = Data(httpResp.utf8)
        full.append(jsonBody)
        sendAll(fd: fd, data: full)
    }

    private func computeWebSocketAccept(_ key: String) -> String {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        return Data(digest).base64EncodedString()
    }

    private func readWebSocketLoop(fd: Int32, initialBuffer: Data) {
        var buf = initialBuffer
        var tmp = [UInt8](repeating: 0, count: 4096)

        func ensureBytes(_ count: Int) -> Bool {
            while buf.count < count {
                let n = Darwin.recv(fd, &tmp, tmp.count, 0)
                if n <= 0 { return false }
                buf.append(tmp, count: n)
            }
            return true
        }

        while true {
            if !ensureBytes(2) { break }
            let b0 = buf[0]
            let b1 = buf[1]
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

            var payload = [UInt8](buf.subdata(in: (headerLen + maskLen)..<frameLen))
            if masked {
                let m0 = buf[headerLen]
                let m1 = buf[headerLen + 1]
                let m2 = buf[headerLen + 2]
                let m3 = buf[headerLen + 3]
                let mask = [m0, m1, m2, m3]
                for i in 0..<payload.count {
                    payload[i] ^= mask[i & 3]
                }
            }
            buf.removeSubrange(0..<frameLen)

            if opcode == 0x8 { // Close
                sendWebSocketFrame(fd: fd, opcode: 0x8, payload: Data())
                break
            } else if opcode == 0x9 { // Ping -> Pong
                sendWebSocketFrame(fd: fd, opcode: 0xA, payload: Data(payload))
                continue
            } else if opcode == 0x1 { // Text frame
                let data = Data(payload)
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = obj["id"] as? Int,
                      let method = obj["method"] as? String else {
                    continue
                }
                let params = obj["params"] as? [String: Any] ?? [:]

                // Fast-path async interrupt for Debugger.pause while JS is running
                if method == "Debugger.pause" {
                    cond.lock()
                    pauseRequested = true
                    cond.unlock()
                    attachedVM?.requestDebuggerPauseAsync()
                }

                cond.lock()
                pendingCommands.append(QueuedCommand(id: id, method: method, params: params, clientFd: fd))
                cond.broadcast()
                cond.unlock()
            }
        }
    }

    private func sendResponse(id: Int, result: [String: Any], to fd: Int32) {
        let obj: [String: Any] = ["id": id, "result": result]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        sendWebSocketFrame(fd: fd, opcode: 0x1, payload: data)
    }

    private func sendEvent(method: String, params: [String: Any], to fd: Int32) {
        let obj: [String: Any] = ["method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        sendWebSocketFrame(fd: fd, opcode: 0x1, payload: data)
    }

    private func broadcastEvent(method: String, params: [String: Any]) {
        cond.lock()
        let fds = clientFds
        cond.unlock()
        guard !fds.isEmpty else { return }
        let obj: [String: Any] = ["method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        for fd in fds {
            sendWebSocketFrame(fd: fd, opcode: 0x1, payload: data)
        }
    }

    private func sendWebSocketFrame(fd: Int32, opcode: UInt8, payload: Data) {
        var header = Data()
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
        var frame = header
        frame.append(payload)
        sendAll(fd: fd, data: frame)
    }

    private func sendAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
