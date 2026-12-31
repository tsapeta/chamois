import CChamoisABI
import ChamoisCompile
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// MARK: - Chrome DevTools Protocol (CDP) session

/// A Chrome DevTools Protocol session for one `JSVM`, without a transport.
///
/// The host gives the session each CDP message that a client sends (`receive`), and the session
/// gives the host each message for a client (`sendMessage`). `CDPInspectorServer` connects a
/// session to a TCP WebSocket. The React Native runtime target connects one to the React Native
/// inspector (see `ChamoisJSIBridge`).
///
/// Threads: `receive`, `clientConnected`, `clientDisconnected`, and `stop` are safe on any
/// thread. All other methods must run on the thread that runs the VM. The session runs each
/// command on the VM thread: in `drainPendingCommands`, at each debug event of the interpreter,
/// and while the VM is paused. `onCommandQueued` tells the host that a command waits, so that a
/// host with an idle VM can schedule `drainPendingCommands`.
///
/// Supported domains: `Runtime` (evaluate, getProperties, globalLexicalScopeNames, console
/// events, heap usage), `Debugger` (scripts, line breakpoints, pause, resume, step into / over /
/// out, `debugger` statements, local and closure scopes, `evaluateOnCallFrame` with live
/// write-back, `setPauseOnExceptions`), `Profiler` (sampling CPU profile), and
/// `HeapProfiler.collectGarbage`.
///
/// Line breakpoints, statement steps, and local variable inspection need code compiled with debug
/// statements (`JSCompiler.compile(..., debugStatements: true)`), and they apply to interpreted
/// code. Code without the markers reports only function calls, loop back-edges, `debugger`
/// statements, and thrown exceptions.
public final class CDPSession: @unchecked Sendable {
    private struct QueuedCommand {
        let id: Int
        let method: String
        let params: [String: Any]
        let clientId: Int64
        /// A command of the host, not of a client: it gets no response message.
        var silent = false
    }

    private struct BreakpointRecord {
        let id: String
        /// The script URL of the breakpoint. Not used when `urlRegex` is set.
        let url: String
        /// The breakpoint applies to each script whose URL matches this pattern.
        let urlRegex: (pattern: String, expression: ICURegExp)?
        let lineNumber: Int
        var locations: [BreakpointLocation]
    }

    private enum StepMode: Equatable {
        case none
        case into
        case over(depth: Int)
        case out(depth: Int)
    }

    /// Location key of a statement marker: function id in the high half, pc in the low half.
    private static func locationKey(fnId: Int, pc: Int) -> UInt64 {
        (UInt64(UInt32(truncatingIfNeeded: fnId)) << 32) | UInt64(UInt32(truncatingIfNeeded: pc))
    }

    /// An integer JSON value.
    private static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double, d == d.rounded(), abs(d) < 9.0e15 { return Int(d) }
        return nil
    }

    /// The pattern of `urlRegex`, or nil when it is not valid.
    private static func makeURLRegex(_ pattern: String) -> (pattern: String, expression: ICURegExp)? {
        (try? JSRegExpCompiler.compile(pattern: pattern, flags: "").resolvedICURegex()).map { (pattern, $0) }
    }

    public let targetId: String
    public let title: String
    public let scriptURL: String
    public let breakOnStart: Bool

    /// Sends one CDP message (UTF-8 JSON) to one client. Set it before the first client connects.
    /// `sendMessage` (FoundationAPI.swift) has the same function with a `Data` value.
    @_spi(ChamoisInternal)
    public var sendBytes: ((_ clientId: Int64, _ json: [UInt8]) -> Void)?
    /// Called on the thread of `receive` after a command was queued.
    public var onCommandQueued: (() -> Void)?
    /// Receives the text that the session writes for the user (for example to stderr).
    public var log: ((String) -> Void)?
    /// Compile the expressions of `Runtime.evaluate` as TypeScript (a superset of JavaScript).
    public var evaluatesTypeScript = true
    /// Gives the source text of a module that the VM loaded but the host did not register with
    /// `registerScript`. The argument is the source URL of the module. Runs on the VM thread.
    public var scriptSourceProvider: ((_ url: String) -> String?)?
    /// The execution context that `Runtime.executionContextCreated` and console events report.
    /// A host that has its own context description (React Native) sets these before the first
    /// client enables the `Runtime` domain.
    public var executionContextId = 1
    public var executionContextName: String?
    public var executionContextOrigin: String?

    private let cond = HostCondition()
    private var stopped = false
    private var clients: [Int64] = []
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
    /// The statement marker at which the VM paused last, when no other debug event came since.
    private var lastStatementPause: (fnId: UInt32, pc: UInt32)?
    private var profilerEnabled = false
    private var samplingIntervalUs = 250
    private var breakpoints: [String: BreakpointRecord] = [:]
    /// Statement markers that have a breakpoint (see `locationKey`).
    private var markerBreakpoints: Set<UInt64> = []
    /// Functions that have a breakpoint in code without statement markers.
    private var coarseBreakpointFns: Set<Int> = []
    /// By the function id of debug events: does the function have statement markers.
    private var statementMarkerCache: [UInt32: Bool] = [:]
    private var breakpointsActive = true
    private var pauseOnExceptions: DebugExceptionPauseMode = .none
    /// Monotonic counter incremented when entering and leaving a pause so scope `objectId`s from
    /// an earlier pause expire cleanly once the VM resumes.
    private var pauseGeneration: UInt64 = 0
    /// The number of VM modules that `syncScripts` has seen.
    private var knownModuleCount = 0
    /// The CDP script id for each VM script id (`LoadedScriptInfo.scriptId`).
    private var scriptIdForVMScript: [String: String] = [:]
    private var nextBreakpointNum = 1
    private var pinnedObjects: [String: HostRoot] = [:]
    private var nextObjectId = 1
    /// True while the session runs a command, so that the code of `Runtime.evaluate` does not
    /// stop at breakpoints or steps.
    private var isRunningCommand = false
    /// True while a host command runs (see `QueuedCommand.silent`).
    private var suppressResponse = false
    /// The breakpoints as JSON, for `exportedState`. Guarded by `cond`.
    private var exportedStateBytes = Array("{}".utf8)
    /// Console messages that came before a client enabled the `Runtime` domain (as text).
    private var bufferedConsoleMessages: [[String: Any]] = []
    private static let maxBufferedConsoleMessages = 100
    /// The object ids that console events gave to clients, oldest first.
    private var consoleObjectIds: [String] = []
    private static let maxConsoleObjects = 2000

    public init(title: String, scriptURL: String, breakOnStart: Bool = false) {
        self.targetId = randomUUIDText()
        self.title = title
        self.scriptURL = scriptURL
        self.breakOnStart = breakOnStart
    }

    // MARK: Any-thread API

    public func clientConnected(_ clientId: Int64) {
        cond.lock()
        if !clients.contains(clientId) { clients.append(clientId) }
        hasClientConnected = true
        cond.broadcast()
        cond.unlock()
    }

    public func clientDisconnected(_ clientId: Int64) {
        cond.lock()
        clients.removeAll { $0 == clientId }
        if clients.isEmpty && !waitingForInitialResume {
            // No client can resume the VM: do not keep it paused. The break on start stays,
            // because it waits for the first client that resumes.
            isPaused = false
            pauseRequested = false
            stepMode = .none
        }
        cond.broadcast()
        cond.unlock()
    }

    public var hasClients: Bool {
        cond.lock()
        defer { cond.unlock() }
        return !clients.isEmpty
    }

    /// Queues one CDP message from a client. Returns false when the text is not a CDP request.
    @_spi(ChamoisInternal)
    @discardableResult
    public func receive(bytes json: [UInt8], from clientId: Int64) -> Bool {
        guard let obj = try? JSONTree.parse(json) as? [String: Any],
              let id = Self.intValue(obj["id"]),
              let method = obj["method"] as? String else {
            return false
        }
        let params = obj["params"] as? [String: Any] ?? [:]

        cond.lock()
        let accept = !stopped
        if accept {
            // Debugger.pause must reach a VM that runs JS: set the flag now, on this thread. The
            // flag and the command change together, so the VM thread sees both or none.
            if method == "Debugger.pause" && !isPaused { pauseRequested = true }
            pendingCommands.append(QueuedCommand(id: id, method: method, params: params, clientId: clientId))
            cond.broadcast()
            wakeVMLocked()
        }
        cond.unlock()
        if accept {
            onCommandQueued?()
        }
        return accept
    }

    @discardableResult
    public func receive(_ json: String, from clientId: Int64) -> Bool {
        receive(bytes: Array(json.utf8), from: clientId)
    }

    /// Queues a command of the host for a client. It runs like a command of the client, but the
    /// client gets no response (it gets the events of the command). A host uses it to enable
    /// the domains that a client had enabled on the VM before this one (after a reload).
    public func queueHostCommand(_ method: String, params: [String: Any] = [:], for clientId: Int64) {
        cond.lock()
        let accept = !stopped
        if accept {
            pendingCommands.append(
                QueuedCommand(id: 0, method: method, params: params, clientId: clientId, silent: true))
            cond.broadcast()
            wakeVMLocked()
        }
        cond.unlock()
        if accept { onCommandQueued?() }
    }

    /// Asks a VM that runs JS to report its next debug event, so that it runs the queued commands
    /// there. The VM turns its debugger events off again when no client needs them
    /// (`stopDebugEventsIfIdle`). Call with `cond` locked: `attach` and `detach` change
    /// `attachedVM` with the same lock.
    private func wakeVMLocked() {
        attachedVM?.requestDebuggerPauseAsync()
    }

    /// The state that a host can give to the session of the next VM (`importState`), so that the
    /// breakpoints of the clients stay after a reload. UTF-8 JSON.
    @_spi(ChamoisInternal)
    public var exportedStateJSON: [UInt8] { cond.withLock { exportedStateBytes } }

    /// Queues the state of an earlier session (`exportedState`). The breakpoints keep their ids
    /// and get their locations when the scripts are loaded.
    @_spi(ChamoisInternal)
    public func importState(json: [UInt8], for clientId: Int64) {
        guard let obj = try? JSONTree.parse(json) as? [String: Any] else { return }
        queueHostCommand(Self.importStateMethod, params: obj, for: clientId)
    }

    private static let importStateMethod = "Chamois.importState"
    private static let configureMethod = "Chamois.configure"

    /// Queues new values for the execution context description. Safe on all threads: the VM
    /// thread applies them before the commands that are queued after this call.
    public func queueExecutionContext(id: Int?, name: String?, origin: String?, for clientId: Int64) {
        var params: [String: Any] = [:]
        if let id { params["id"] = id }
        if let name { params["name"] = name }
        if let origin { params["origin"] = origin }
        guard !params.isEmpty else { return }
        queueHostCommand(Self.configureMethod, params: params, for: clientId)
    }

    /// True when the session answers the CDP method. A host with more agents (React Native)
    /// gives the other methods to them.
    public static func handles(method: String) -> Bool {
        method.hasPrefix("Runtime.") || method.hasPrefix("Debugger.")
            || method.hasPrefix("Profiler.") || method.hasPrefix("HeapProfiler.")
    }

    /// Ends the session: wakes a paused VM and refuses more commands. Call `detach` on the VM
    /// thread to release the objects that the session keeps alive for the clients.
    public func stop() {
        cond.lock()
        stopped = true
        isPaused = false
        waitingForInitialResume = false
        clients.removeAll()
        pendingCommands.removeAll()
        cond.broadcast()
        cond.unlock()
    }

    // MARK: VM-thread API

    public func registerScript(scriptId: String, url: String, source: String) {
        scriptSources[scriptId] = (url: url, source: source)
        if debuggerEnabled {
            emitScriptParsed(scriptId: scriptId, url: url, source: source)
        }
        // A module that is loaded already can have this URL.
        scriptIdForVMScript.removeAll()
        knownModuleCount = 0
        if let vm = attachedVM {
            syncScripts(vm: vm)
        }
    }

    /// Connects the modules that the VM loaded since the last call to CDP scripts, and gives a
    /// location to each breakpoint that was set before its script was loaded.
    private func syncScripts(vm: JSVM) {
        let count = vm.loadedModuleCount
        guard count != knownModuleCount else { return }
        knownModuleCount = count
        for info in vm.loadedScriptsSummary() where scriptIdForVMScript[info.scriptId] == nil {
            if let match = scriptSources.first(where: { JSVM.scriptURLMatches($0.value.url, info.url) }) {
                scriptIdForVMScript[info.scriptId] = match.key
            } else if info.url == Self.devtoolsModuleName || info.url.isEmpty || info.url.hasPrefix("<chamois:") {
                // The code of Runtime.evaluate, helper modules of the engine, and code without a
                // URL: not scripts of the client.
                scriptIdForVMScript[info.scriptId] = "vm:\(info.scriptId)"
            } else {
                // A module that the host did not register. The client needs the size of the
                // script, so the source comes from the provider now, when there is one.
                let sid = "vm:\(info.scriptId)"
                let source = scriptSourceProvider?(info.url) ?? ""
                scriptSources[sid] = (url: info.url, source: source)
                scriptIdForVMScript[info.scriptId] = sid
                if debuggerEnabled {
                    emitScriptParsed(scriptId: sid, url: info.url, source: source)
                }
            }
        }
        var changed = false
        for (bpId, record) in breakpoints.sorted(by: { $0.key < $1.key }) {
            let found = resolveLocations(of: record, vm: vm)
            let added = found.filter { !record.locations.contains($0) }
            guard !added.isEmpty else { continue }
            breakpoints[bpId]?.locations = found
            changed = true
            if debuggerEnabled {
                for loc in added {
                    broadcastEvent(method: "Debugger.breakpointResolved", params: [
                        "breakpointId": bpId,
                        "location": cdpLocation(loc),
                    ])
                }
            }
        }
        if changed { rebuildBreakpointIndex() }
    }

    private static let devtoolsModuleName = "<devtools>"

    /// The script id and URL that the client knows for a VM script.
    private func clientScript(vmScriptId: String, vmURL: String) -> (id: String, url: String) {
        if let sid = scriptIdForVMScript[vmScriptId] {
            return (sid, scriptSources[sid]?.url ?? vmURL)
        }
        if !vmURL.isEmpty, let match = scriptSources.first(where: { JSVM.scriptURLMatches($0.value.url, vmURL) }) {
            scriptIdForVMScript[vmScriptId] = match.key
            return (match.key, match.value.url)
        }
        return (vmScriptId == "0" ? "1" : vmScriptId, vmURL)
    }

    /// Connects the session to a VM. With `hookConsole`, the `console` functions of the VM
    /// report to the clients. A host that has its own `console` (React Native) passes false and
    /// calls `addConsoleMessage`.
    public func attach(to vm: JSVM, hookConsole: Bool = true) {
        cond.lock()
        attachedVM = vm
        let haveCommands = !pendingCommands.isEmpty || pauseRequested
        cond.unlock()

        if hookConsole {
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
        }

        vm.onDebugEvent = { [weak self] vm, kind, fnId, pc in
            guard let self else { return true }
            return self.handleDebugEvent(vm: vm, kind: kind, fnId: fnId, pc: pc)
        }

        if breakOnStart || haveCommands {
            vm.setDebuggerEnabled(true)
        }
    }

    /// Releases the objects that the session keeps alive for the clients and turns the debugger
    /// events of the VM off.
    public func detach() {
        guard let vm = attachedVM else { return }
        for (_, root) in pinnedObjects {
            vm.unpinRoot(root)
        }
        pinnedObjects.removeAll()
        consoleObjectIds.removeAll()
        cond.lock()
        attachedVM = nil
        cond.unlock()
        pauseOnExceptions = .none
        pauseGeneration &+= 1
        vm.setExceptionPauseMode(.none)
        vm.setDebuggerEnabled(false)
        vm.onDebugEvent = nil
    }

    /// Reports one call of a `console` function to the clients, with its values as remote
    /// objects. `type` is a CDP console type ("log", "warning", "error", "info", "debug", ...).
    /// VM thread. Messages that come before a client enables the `Runtime` domain are kept as
    /// text (at most 100) and sent when a client enables it.
    public func addConsoleMessage(type: String, args: [JSValue], timestampMs: Double? = nil) {
        guard let vm = attachedVM else { return }
        let timestamp = timestampMs ?? ChamoisPlatform.millisecondsSince1970()
        guard runtimeEnabled else {
            if bufferedConsoleMessages.count >= Self.maxBufferedConsoleMessages {
                bufferedConsoleMessages.removeFirst()
            }
            bufferedConsoleMessages.append([
                "type": type,
                "args": args.map { arg -> [String: Any] in
                    ["type": "string", "value": vm.readString(arg) ?? vm.toDisplayString(arg)]
                },
                "executionContextId": executionContextId,
                "timestamp": timestamp,
            ])
            return
        }
        var remoteArgs: [[String: Any]] = []
        remoteArgs.reserveCapacity(args.count)
        for arg in args {
            let remote = makeRemoteObject(arg, vm: vm)
            if let oid = remote["objectId"] as? String { consoleObjectIds.append(oid) }
            remoteArgs.append(remote)
        }
        // Old console objects are released, so that a long session does not keep all of them.
        while consoleObjectIds.count > Self.maxConsoleObjects {
            let oid = consoleObjectIds.removeFirst()
            if let root = pinnedObjects.removeValue(forKey: oid) { vm.unpinRoot(root) }
        }
        var params: [String: Any] = [
            "type": type,
            "args": remoteArgs,
            "executionContextId": executionContextId,
            "timestamp": timestamp,
        ]
        let frames = vm.captureCallFrames()
        if !frames.isEmpty {
            syncScripts(vm: vm)
            params["stackTrace"] = ["callFrames": frames.map { f -> [String: Any] in
                let script = clientScript(vmScriptId: f.scriptId, vmURL: f.sourceURL)
                return [
                    "functionName": f.functionName,
                    "scriptId": script.id,
                    "url": script.url,
                    "lineNumber": f.lineNumber,
                    "columnNumber": f.columnNumber,
                ]
            }]
        }
        broadcastEvent(method: "Runtime.consoleAPICalled", params: params)
    }

    /// Block the VM thread at startup when `breakOnStart` is set, until a client attaches and resumes.
    public func waitForInitialBreakIfNeeded(vm: JSVM) {
        guard breakOnStart else { return }
        cond.lock()
        waitingForInitialResume = true
        isPaused = true
        cond.unlock()

        log?("Waiting for debugger to attach (--inspect-brk)...\n")
        pumpPausedLoop(vm: vm, reason: "Break on start", isInitialBreak: true)
    }

    /// Run the queued CDP commands on the VM thread. Does not block.
    public func drainPendingCommands(vm: JSVM) {
        while true {
            cond.lock()
            let cmd = pendingCommands.isEmpty ? nil : pendingCommands.removeFirst()
            cond.unlock()
            guard let cmd else { break }
            executeCommandOnVMThread(cmd, vm: vm)
        }
    }

    /// Keep the VM thread alive while a client is still connected (for `breakOnStart`).
    public func waitForDisconnectIfAttached(vm: JSVM) {
        cond.lock()
        let shouldWait = breakOnStart && hasClientConnected && !stopped
        cond.unlock()
        guard shouldWait else { return }

        log?("Execution completed. Waiting for debugger to disconnect...\n")
        while true {
            cond.lock()
            while pendingCommands.isEmpty && !clients.isEmpty && !stopped {
                cond.wait()
            }
            if stopped || clients.isEmpty {
                cond.unlock()
                break
            }
            let cmd = pendingCommands.removeFirst()
            cond.unlock()
            executeCommandOnVMThread(cmd, vm: vm)
        }
    }

    // MARK: VM-Thread Debug Event & Pause Pump

    /// Turns the debugger events of the VM off, so that code with statement markers has no
    /// per-statement cost while no client needs the events. A command or a pause request that
    /// came from a second thread after the last drain turns them on again: without this check
    /// the VM could clear the request of that thread and not see the command.
    private func stopDebugEventsIfIdle(vm: JSVM) {
        vm.setDebuggerEnabled(false)
        cond.lock()
        let wake = !stopped && (pauseRequested || !pendingCommands.isEmpty)
        cond.unlock()
        if wake { vm.requestDebuggerPauseAsync() }
    }

    private func handleDebugEvent(vm: JSVM, kind: DebugEventKind, fnId: UInt32, pc: UInt32) -> Bool {
        // The code of a command (Runtime.evaluate) runs to its end.
        if isRunningCommand { return true }

        // Always drain any non-blocking commands queued by the client.
        drainPendingCommands(vm: vm)
        syncScripts(vm: vm)

        cond.lock()
        let wantPause = pauseRequested
        let curStep = stepMode
        let isStopped = stopped
        let haveClients = !clients.isEmpty
        let hadClient = hasClientConnected
        cond.unlock()

        if isStopped {
            vm.setExceptionPauseMode(.none)
            vm.setDebuggerEnabled(false)
            return true
        }
        if !haveClients {
            if hadClient {
                // The last client left. Its breakpoints go with it (the exported state keeps
                // them for the next session), and the VM stops its debugger events.
                debuggerEnabled = false
                pauseOnExceptions = .none
                vm.setExceptionPauseMode(.none)
                if !breakpoints.isEmpty {
                    breakpoints.removeAll()
                    rebuildBreakpointIndex(exportState: false)
                }
                stopDebugEventsIfIdle(vm: vm)
            }
            return true
        }
        if !debuggerEnabled && breakpoints.isEmpty && !wantPause && curStep == .none && pauseOnExceptions == .none {
            // The event came only to run the queued commands (`wakeVMLocked`).
            stopDebugEventsIfIdle(vm: vm)
            return true
        }

        var shouldBreak = false
        var reason = "other"
        var pauseData: [String: Any]? = nil
        let pausedBefore = lastStatementPause
        lastStatementPause = nil

        if kind == .exceptionCaught || kind == .exceptionUncaught {
            let wantsThis = (pauseOnExceptions == .all)
                || (pauseOnExceptions == .uncaught && kind == .exceptionUncaught)
            if wantsThis {
                shouldBreak = true
                reason = "exception"
                pauseData = makeRemoteObject(vm.currentDebugException(), vm: vm)
            }
        } else if wantPause {
            shouldBreak = true
            reason = "other"
        } else if kind == .debuggerStmt {
            // The marker of a `debugger` statement comes directly after the marker of its
            // statement. A VM that paused at the statement does not pause again for it.
            let pausedHere = pausedBefore.map { $0.fnId == fnId && $0.pc &+ 1 == pc } ?? false
            shouldBreak = debuggerEnabled && breakpointsActive && !pausedHere
            reason = "debuggerStatement"
        } else {
            // A step stops at the start of a statement. Code without statement markers reports
            // only calls and loop iterations, so a step stops there.
            let isStepStop = curStep != .none
                && (kind == .statement || !functionHasStatementMarkers(vm: vm, fnId: fnId))
            if isStepStop {
                switch curStep {
                case .into:
                    shouldBreak = true
                case .over(let targetDepth):
                    shouldBreak = vm.debugFrameDepth <= targetDepth
                case .out(let targetDepth):
                    shouldBreak = vm.debugFrameDepth < targetDepth
                case .none:
                    break
                }
                if shouldBreak { reason = "step" }
            }

            if !shouldBreak && breakpointsActive && !(markerBreakpoints.isEmpty && coarseBreakpointFns.isEmpty) {
                // Breakpoint locations have the function id of the module.
                let canonFn = Int(vm.debugCanonicalFunctionId(fnId))
                if kind == .statement {
                    if markerBreakpoints.contains(Self.locationKey(fnId: canonFn, pc: Int(pc))) {
                        shouldBreak = true
                        reason = "breakpoint"
                    }
                } else if coarseBreakpointFns.contains(canonFn),
                          let line = vm.captureCallFrames().first?.lineNumber {
                    // Code without statement markers: stop at a call or a loop iteration that is
                    // on the line of the breakpoint.
                    for (_, bp) in breakpoints {
                        if bp.locations.contains(where: {
                            !$0.hasStatementMarker && $0.fnId == canonFn && $0.lineNumber == line
                        }) {
                            shouldBreak = true
                            reason = "breakpoint"
                            break
                        }
                    }
                }
            }
        }

        if shouldBreak {
            var hitIds: [String] = []
            if reason == "breakpoint" {
                let canonFn = Int(vm.debugCanonicalFunctionId(fnId))
                for (bpId, bp) in breakpoints where bp.locations.contains(where: { $0.fnId == canonFn }) {
                    if kind != .statement || bp.locations.contains(where: { $0.fnId == canonFn && $0.pc == Int(pc) }) {
                        hitIds.append(bpId)
                    }
                }
            }
            cond.lock()
            pauseRequested = false
            stepMode = .none
            isPaused = true
            cond.unlock()
            if kind == .statement { lastStatementPause = (fnId, pc) }
            pumpPausedLoop(vm: vm, reason: reason, isInitialBreak: false, hitBreakpoints: hitIds.sorted(), data: pauseData)
        }
        return true
    }

    /// True when the code of the function has a marker at each statement (the module was
    /// compiled with debug statements). The answer does not change, so it is kept by function id.
    private func functionHasStatementMarkers(vm: JSVM, fnId: UInt32) -> Bool {
        if let known = statementMarkerCache[fnId] { return known }
        let has = vm.debugFunctionHasStatementMarkers(fnId: fnId)
        statementMarkerCache[fnId] = has
        return has
    }

    private func pumpPausedLoop(
        vm: JSVM,
        reason: String,
        isInitialBreak: Bool,
        hitBreakpoints: [String] = [],
        data: [String: Any]? = nil
    ) {
        pauseGeneration &+= 1
        if !isInitialBreak {
            emitDebuggerPaused(vm: vm, reason: reason, hitBreakpoints: hitBreakpoints, data: data)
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
        pauseGeneration &+= 1
        if debuggerEnabled && !isInitialBreak {
            broadcastEvent(method: "Debugger.resumed", params: [:])
        }
    }

    // MARK: Breakpoints

    private func cdpLocation(_ loc: BreakpointLocation) -> [String: Any] {
        [
            "scriptId": clientScript(vmScriptId: loc.scriptId, vmURL: loc.url).id,
            "lineNumber": loc.lineNumber,
            "columnNumber": loc.columnNumber,
        ]
    }

    /// The script URL of `Debugger.setBreakpointByUrl`: `url`, or the first known script that
    /// `urlRegex` matches.
    /// Makes the record of a breakpoint from the parameters of `Debugger.setBreakpointByUrl`.
    private func makeBreakpointRecord(params: [String: Any], vm: JSVM) -> BreakpointRecord {
        let line = Self.intValue(params["lineNumber"]) ?? 0
        var url = params["url"] as? String ?? ""
        let pattern = params["urlRegex"] as? String ?? ""
        let regex = url.isEmpty && !pattern.isEmpty ? Self.makeURLRegex(pattern) : nil
        if url.isEmpty && regex == nil { url = scriptURL }
        let bpId = "bp:\(nextBreakpointNum):\(regex?.pattern ?? url):\(line)"
        nextBreakpointNum += 1
        var record = BreakpointRecord(id: bpId, url: url, urlRegex: regex, lineNumber: line, locations: [])
        record.locations = resolveLocations(of: record, vm: vm)
        return record
    }

    /// The places where a breakpoint stops, in the modules that the VM has now. A breakpoint
    /// with a URL pattern applies to each known script whose URL matches the pattern.
    private func resolveLocations(of record: BreakpointRecord, vm: JSVM) -> [BreakpointLocation] {
        guard let regex = record.urlRegex else {
            return vm.resolveBreakpointLocations(url: record.url, lineNumber: record.lineNumber)
        }
        var out: [BreakpointLocation] = []
        var seenURLs = Set<String>()
        for (_, info) in scriptSources.sorted(by: { $0.key < $1.key }) where seenURLs.insert(info.url).inserted {
            guard regex.expression.firstMatch(in: ICUText(Array(info.url.utf16)), from: 0, sticky: false) != nil else { continue }
            for loc in vm.resolveBreakpointLocations(url: info.url, lineNumber: record.lineNumber) where !out.contains(loc) {
                out.append(loc)
            }
        }
        return out
    }

    /// `exportState: false` keeps the exported state as it is: the breakpoints of a client that
    /// left stay there for the session of the next VM.
    private func rebuildBreakpointIndex(exportState: Bool = true) {
        if exportState { updateExportedState() }
        markerBreakpoints.removeAll(keepingCapacity: true)
        coarseBreakpointFns.removeAll(keepingCapacity: true)
        for (_, bp) in breakpoints {
            for loc in bp.locations {
                if loc.hasStatementMarker {
                    markerBreakpoints.insert(Self.locationKey(fnId: loc.fnId, pc: loc.pc))
                } else {
                    coarseBreakpointFns.insert(loc.fnId)
                }
            }
        }
    }

    private static func exceptionPauseStateString(_ mode: DebugExceptionPauseMode) -> String {
        switch mode {
        case .none: return "none"
        case .uncaught: return "uncaught"
        case .all: return "all"
        }
    }

    private static func parseExceptionPauseState(_ state: String) -> DebugExceptionPauseMode {
        switch state {
        case "uncaught": return .uncaught
        case "all": return .all
        default: return .none
        }
    }

    /// Writes the breakpoints to `exportedStateBytes`, which other threads can read.
    private func updateExportedState() {
        let list: [[String: Any]] = breakpoints.values.sorted(by: { $0.id < $1.id }).map { bp in
            var entry: [String: Any] = ["id": bp.id, "url": bp.url, "lineNumber": bp.lineNumber]
            if let regex = bp.urlRegex { entry["urlRegex"] = regex.pattern }
            return entry
        }
        var obj: [String: Any] = ["breakpoints": list, "breakpointsActive": breakpointsActive]
        if pauseOnExceptions != .none {
            obj["pauseOnExceptions"] = Self.exceptionPauseStateString(pauseOnExceptions)
        }
        let json = JSONTree.bytes(obj)
        cond.withLock { exportedStateBytes = json }
    }

    // MARK: CDP Command Dispatcher (strictly on VM thread)

    private func executeCommandOnVMThread(_ cmd: QueuedCommand, vm: JSVM) {
        let wasRunning = isRunningCommand
        let wasSilent = suppressResponse
        isRunningCommand = true
        suppressResponse = cmd.silent
        // Suppress pause-on-exception while executing DevTools commands so throwing expressions in
        // `Runtime.evaluate` or `Debugger.evaluateOnCallFrame` do not trigger recursive pauses.
        if !wasRunning {
            vm.setExceptionPauseMode(.none)
        }
        defer {
            isRunningCommand = wasRunning
            suppressResponse = wasSilent
            if !wasRunning {
                vm.setExceptionPauseMode(pauseOnExceptions)
            }
        }

        let result: [String: Any]
        switch cmd.method {
        case "Runtime.enable":
            runtimeEnabled = true
            sendResponse(id: cmd.id, result: [:], to: cmd.clientId)
            sendEvent(method: "Runtime.executionContextCreated", params: [
                "context": [
                    "id": executionContextId,
                    "origin": executionContextOrigin ?? "chamois://\(title)",
                    "name": executionContextName ?? title,
                ]
            ], to: cmd.clientId)
            // The console messages that came before a client listened.
            for params in bufferedConsoleMessages {
                sendEvent(method: "Runtime.consoleAPICalled", params: params, to: cmd.clientId)
            }
            bufferedConsoleMessages.removeAll()
            return

        case "Runtime.discardConsoleEntries":
            for oid in consoleObjectIds {
                if let root = pinnedObjects.removeValue(forKey: oid) { vm.unpinRoot(root) }
            }
            consoleObjectIds.removeAll()
            bufferedConsoleMessages.removeAll()
            result = [:]

        case Self.configureMethod:
            if let id = Self.intValue(cmd.params["id"]) { executionContextId = id }
            if let name = cmd.params["name"] as? String { executionContextName = name }
            if let origin = cmd.params["origin"] as? String { executionContextOrigin = origin }
            return

        case Self.importStateMethod:
            // The breakpoints of an earlier session of the client (see `importState`).
            for entry in cmd.params["breakpoints"] as? [[String: Any]] ?? [] {
                guard let bpId = entry["id"] as? String, breakpoints[bpId] == nil else { continue }
                let line = Self.intValue(entry["lineNumber"]) ?? 0
                let regex = (entry["urlRegex"] as? String).flatMap { Self.makeURLRegex($0) }
                var record = BreakpointRecord(
                    id: bpId, url: entry["url"] as? String ?? "", urlRegex: regex, lineNumber: line, locations: [])
                record.locations = resolveLocations(of: record, vm: vm)
                breakpoints[bpId] = record
                // New ids must not be equal to an id that came from the earlier session.
                let parts = bpId.split(separator: ":")
                if parts.count > 1, let n = Int(parts[1]) { nextBreakpointNum = max(nextBreakpointNum, n + 1) }
            }
            if let active = cmd.params["breakpointsActive"] as? Bool { breakpointsActive = active }
            if let excState = cmd.params["pauseOnExceptions"] as? String {
                pauseOnExceptions = Self.parseExceptionPauseState(excState)
                vm.setExceptionPauseMode(pauseOnExceptions)
            }
            if !breakpoints.isEmpty || pauseOnExceptions != .none { vm.setDebuggerEnabled(true) }
            rebuildBreakpointIndex()
            return

        case "Runtime.disable":
            runtimeEnabled = false
            result = [:]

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
                "totalSize": vm.heap.nurseryCapacityBytes + vm.heap.oldCapacityBytes,
            ]

        case "Debugger.enable":
            debuggerEnabled = true
            vm.setDebuggerEnabled(true)
            sendResponse(id: cmd.id, result: ["debuggerId": targetId], to: cmd.clientId)
            for (sid, info) in scriptSources.sorted(by: { $0.key < $1.key }) {
                emitScriptParsed(scriptId: sid, url: info.url, source: info.source, onlyTo: cmd.clientId)
            }
            // The modules that the VM loaded since then. An idle VM sends no debug event that would find them.
            syncScripts(vm: vm)
            if waitingForInitialResume {
                emitDebuggerPaused(vm: vm, reason: "Break on start", hitBreakpoints: [], onlyTo: cmd.clientId)
            }
            return

        case "Debugger.disable":
            debuggerEnabled = false
            pauseOnExceptions = .none
            vm.setExceptionPauseMode(.none)
            breakpoints.removeAll()
            rebuildBreakpointIndex()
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
            var src = scriptSources[scriptId]?.source ?? ""
            if src.isEmpty, let info = scriptSources[scriptId], let loaded = scriptSourceProvider?(info.url) {
                // A module that the host did not register: get its source one time.
                src = loaded
                scriptSources[scriptId] = (url: info.url, source: loaded)
            }
            result = ["scriptSource": src]

        case "Debugger.setBreakpointByUrl":
            syncScripts(vm: vm)
            let record = makeBreakpointRecord(params: cmd.params, vm: vm)
            breakpoints[record.id] = record
            rebuildBreakpointIndex()
            vm.setDebuggerEnabled(true)
            result = [
                "breakpointId": record.id,
                "locations": record.locations.map(cdpLocation),
            ]

        case "Debugger.setBreakpoint":
            syncScripts(vm: vm)
            let location = cmd.params["location"] as? [String: Any] ?? [:]
            let scriptId = location["scriptId"] as? String ?? "1"
            let line = Self.intValue(location["lineNumber"]) ?? 0
            let url = scriptSources[scriptId]?.url ?? scriptURL
            let record = makeBreakpointRecord(params: ["url": url, "lineNumber": line], vm: vm)
            let locations = record.locations
            breakpoints[record.id] = record
            rebuildBreakpointIndex()
            vm.setDebuggerEnabled(true)
            var out: [String: Any] = ["breakpointId": record.id]
            if let first = locations.first {
                out["actualLocation"] = cdpLocation(first)
            } else {
                out["actualLocation"] = ["scriptId": scriptId, "lineNumber": line, "columnNumber": 0]
            }
            result = out

        case "Debugger.removeBreakpoint":
            if let bpId = cmd.params["breakpointId"] as? String {
                breakpoints.removeValue(forKey: bpId)
                rebuildBreakpointIndex()
            }
            result = [:]

        case "Debugger.setBreakpointsActive":
            breakpointsActive = (cmd.params["active"] as? Bool) ?? true
            updateExportedState()
            result = [:]

        case "Debugger.setPauseOnExceptions":
            let stateStr = cmd.params["state"] as? String ?? "none"
            let mode = Self.parseExceptionPauseState(stateStr)
            pauseOnExceptions = mode
            vm.setExceptionPauseMode(mode)
            if mode != .none {
                vm.setDebuggerEnabled(true)
            }
            updateExportedState()
            result = [:]

        case "Debugger.pause":
            // `receive` set the pause request. A VM that is paused already has nothing to do.
            cond.lock()
            pauseRequested = !isPaused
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
            let curDepth = max(1, vm.debugFrameDepth)
            cond.lock()
            waitingForInitialResume = false
            isPaused = false
            stepMode = .over(depth: curDepth)
            cond.broadcast()
            cond.unlock()
            result = [:]

        case "Debugger.stepOut":
            let curDepth = max(1, vm.debugFrameDepth)
            cond.lock()
            waitingForInitialResume = false
            isPaused = false
            stepMode = .out(depth: curDepth)
            cond.broadcast()
            cond.unlock()
            result = [:]

        case "Debugger.evaluateOnCallFrame":
            let callFrameId = cmd.params["callFrameId"] as? String ?? ""
            let expr = cmd.params["expression"] as? String ?? ""
            result = evaluateOnCallFrameForCDP(callFrameId: callFrameId, expression: expr, vm: vm)

        case "Profiler.enable":
            profilerEnabled = true
            result = [:]

        case "Profiler.disable":
            profilerEnabled = false
            result = [:]

        case "Profiler.setSamplingInterval":
            if let interval = Self.intValue(cmd.params["interval"]), interval >= 50 {
                samplingIntervalUs = interval
            }
            result = [:]

        case "Profiler.start":
            vm.startCPUProfile(samplingIntervalUs: samplingIntervalUs)
            result = [:]

        case "Profiler.stop":
            let report = vm.stopCPUProfile()
            result = ["profile": (try? JSONTree.parse(report.profile.jsonBytes())) ?? [String: Any]()]

        case "HeapProfiler.enable", "HeapProfiler.disable":
            result = [:]

        case "HeapProfiler.collectGarbage":
            try? vm.collectMajorGC()
            result = [:]

        case "Runtime.globalLexicalScopeNames":
            result = ["names": vm.globalLexicalNames()]

        default:
            // Settings that this session does not have get an empty result, so that a client
            // can continue. All other methods get the "method not found" error of JSON-RPC.
            guard Self.acceptedNoOpMethods.contains(cmd.method) else {
                sendError(
                    id: cmd.id, code: -32601, message: "'\(cmd.method)' wasn't found", to: cmd.clientId)
                return
            }
            result = [:]
        }

        sendResponse(id: cmd.id, result: result, to: cmd.clientId)
    }

    private func evaluateOnCallFrameForCDP(callFrameId: String, expression: String, vm: JSVM) -> [String: Any] {
        guard callFrameId.hasPrefix("cf:"),
              let frameIndex = Int(callFrameId.dropFirst(3)),
              let initialScope = vm.captureFrameScope(frameIndex: frameIndex) else {
            return evaluateForCDP(expression, vm: vm)
        }

        // Collect unique, initialized, in-scope local and closure bindings (locals shadow closures).
        var orderedNames: [String] = []
        var constNames = Set<String>()
        var seen = Set<String>()
        let maxBindings = 180

        func addCandidates(_ vars: [DebugScopeVariable]) {
            for v in vars {
                guard orderedNames.count < maxBindings else { break }
                guard !v.isUninitialized, !v.name.isEmpty,
                      !v.name.hasPrefix("__ch_"), !v.name.hasPrefix("$ch_") else { continue }
                if seen.insert(v.name).inserted {
                    orderedNames.append(v.name)
                    if v.isConst { constNames.insert(v.name) }
                }
            }
        }
        addCandidates(initialScope.locals)
        addCandidates(initialScope.closureVars)

        do {
            let bytecode = try JSCompiler.compileDebugEval(
                expression,
                paramNames: orderedNames,
                constParams: constNames,
                isStrict: initialScope.isStrict,
                moduleName: Self.devtoolsModuleName,
                language: evaluatesTypeScript ? .typeScript : .javaScript
            )
            let remoteResult: [String: Any] = try vm.withBoundary {
                // Load module first so any string-pool allocation/GC completes before reading
                // live frame values.
                let loaded = try vm.loadModule(bytecode, sourceURL: Self.devtoolsModuleName)
                guard let freshScope = vm.captureFrameScope(frameIndex: frameIndex) else {
                    throw VMError.runtimeError("Call frame is no longer active")
                }

                var freshByName: [String: DebugScopeVariable] = [:]
                for v in freshScope.closureVars where !v.isUninitialized {
                    freshByName[v.name] = v
                }
                for v in freshScope.locals where !v.isUninitialized {
                    freshByName[v.name] = v
                }

                var bindings: [DebugScopeVariable?] = []
                var argVals: [JSValue] = []
                var origPins: [HostRoot] = []
                bindings.reserveCapacity(orderedNames.count)
                argVals.reserveCapacity(orderedNames.count)
                origPins.reserveCapacity(orderedNames.count)
                defer {
                    for p in origPins { vm.unpinRoot(p) }
                }

                for name in orderedNames {
                    let binding = freshByName[name]
                    let val = binding?.value ?? .undefined
                    bindings.append(binding)
                    argVals.append(val)
                    origPins.append(vm.pinRoot(val))
                }

                let outArr = try vm.runWithArgs(loaded, thisVal: freshScope.thisValue, args: argVals)
                let outPin = vm.pinRoot(outArr)
                defer { vm.unpinRoot(outPin) }

                let resultVal = try vm.getPropertyThrowing(vm.getRoot(outPin), atomId: vm.internAtom("0"))
                let resPin = vm.pinRoot(resultVal)
                defer { vm.unpinRoot(resPin) }

                for i in 0..<bindings.count {
                    guard let binding = bindings[i], !binding.isConst else { continue }
                    let newVal = try vm.getPropertyThrowing(vm.getRoot(outPin), atomId: vm.internAtom(String(1 + i)))
                    let origVal = vm.getRoot(origPins[i])
                    if newVal.raw != origVal.raw {
                        try vm.writeFrameVariable(frameIndex: frameIndex, variable: binding, value: newVal)
                    }
                }
                return makeRemoteObject(vm.getRoot(resPin), vm: vm)
            }
            return ["result": remoteResult]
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

    private func evaluateForCDP(_ expression: String, vm: JSVM) -> [String: Any] {
        do {
            let bytecode = try JSCompiler.compile(
                expression,
                moduleName: Self.devtoolsModuleName,
                language: evaluatesTypeScript ? .typeScript : .javaScript
            )
            let val = try vm.withBoundary {
                let loaded = try vm.loadModule(bytecode, sourceURL: Self.devtoolsModuleName)
                return try vm.run(loaded)
            }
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
            return ["type": "object", "subtype": "null", "value": JSONTree.Null()]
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
        if objectId.hasPrefix("chamois-scope:") {
            return getScopePropertiesForCDP(objectId: objectId, vm: vm)
        }
        guard let root = pinnedObjects[objectId] else {
            return ["result": []]
        }
        return getObjectPropertiesForCDP(root: root, vm: vm)
    }

    private func getScopePropertiesForCDP(objectId: String, vm: JSVM) -> [String: Any] {
        let parts = objectId.split(separator: ":")
        guard parts.count >= 3, let gen = UInt64(parts[1]), gen == pauseGeneration else {
            return ["result": []]
        }
        cond.lock()
        let pausedNow = isPaused
        cond.unlock()
        guard pausedNow else { return ["result": []] }

        let kind = parts[2]
        if kind == "global" {
            let gRoot = vm.pinRoot(.object(vm.globalObject))
            defer { vm.unpinRoot(gRoot) }
            return getObjectPropertiesForCDP(root: gRoot, vm: vm)
        }
        guard parts.count >= 4, let frameIndex = Int(parts[3]),
              let scope = vm.captureFrameScope(frameIndex: frameIndex) else {
            return ["result": []]
        }
        let vars: [DebugScopeVariable]
        if kind == "local" {
            vars = scope.locals
        } else if kind == "closure" {
            vars = scope.closureVars
        } else {
            return ["result": []]
        }

        var propList: [[String: Any]] = []
        propList.reserveCapacity(vars.count)
        for v in vars {
            let remoteVal: [String: Any]
            if v.isUninitialized {
                remoteVal = ["type": "undefined", "description": "<uninitialized>"]
            } else {
                remoteVal = makeRemoteObject(v.value, vm: vm)
            }
            propList.append([
                "name": v.name,
                "value": remoteVal,
                "writable": !v.isConst,
                "configurable": false,
                "enumerable": true,
                "isOwn": true,
            ])
        }
        return ["result": propList]
    }

    private func getObjectPropertiesForCDP(root: HostRoot, vm: JSVM) -> [String: Any] {
        var propList: [[String: Any]] = []
        do {
            let keysFn = try JSCompiler.compile("Object.keys", moduleName: Self.devtoolsModuleName)
            try vm.withBoundary {
                let target = vm.getRoot(root)
                let keysObj = try vm.run(try vm.loadModule(keysFn, sourceURL: Self.devtoolsModuleName))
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

    private func emitScriptParsed(scriptId: String, url: String, source: String, onlyTo clientId: Int64? = nil) {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        var params: [String: Any] = [
            "scriptId": scriptId,
            "url": url,
            "startLine": 0,
            "startColumn": 0,
            "endLine": max(0, lines.count - 1),
            "endColumn": lines.last?.count ?? 0,
            "executionContextId": executionContextId,
            "hash": hexText(Self.scriptHash(source), digits: 8),
            "length": source.utf16.count,
        ]
        if let sourceMapURL = Self.sourceMapURL(lines) { params["sourceMapURL"] = sourceMapURL }
        if let clientId {
            sendEvent(method: "Debugger.scriptParsed", params: params, to: clientId)
        } else {
            broadcastEvent(method: "Debugger.scriptParsed", params: params)
        }
    }

    /// The URL in the comment `//# sourceMappingURL=<url>` at the end of a script. DevTools shows the
    /// original files with it. Only comments and empty lines can come after it.
    private static func sourceMapURL(_ lines: [Substring]) -> String? {
        for line in lines.reversed() {
            let text = line.trimmingPrefix(while: \.isWhitespace)
            if text.isEmpty { continue }
            guard text.hasPrefix("//") else { return nil }
            for mark in ["//# sourceMappingURL=", "//@ sourceMappingURL="] where text.hasPrefix(mark) {
                let url = text.dropFirst(mark.count).prefix { !$0.isWhitespace }
                return url.isEmpty ? nil : String(url)
            }
        }
        return nil
    }

    private static func scriptHash(_ text: String) -> UInt32 {
        var h: UInt32 = 2_166_136_261
        for b in text.utf8 {
            h ^= UInt32(b)
            h = h &* 16_777_619
        }
        return h
    }

    private func emitDebuggerPaused(
        vm: JSVM,
        reason: String,
        hitBreakpoints: [String],
        data: [String: Any]? = nil,
        onlyTo clientId: Int64? = nil
    ) {
        let rawFrames = vm.captureCallFrames()
        var cdpFrames: [[String: Any]] = []
        let globalScopeObj: [String: Any] = [
            "type": "object",
            "className": "global",
            "description": "global",
            "objectId": "chamois-scope:\(pauseGeneration):global",
        ]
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
                    "object": globalScopeObj,
                ]],
                "this": ["type": "object", "className": "global", "description": "global"],
            ])
        } else {
            syncScripts(vm: vm)
            for f in rawFrames {
                let script = clientScript(vmScriptId: f.scriptId, vmURL: f.sourceURL)
                let scope = vm.captureFrameScope(frameIndex: f.frameIndex)
                var scopeChain: [[String: Any]] = []
                if let scope, !scope.locals.isEmpty {
                    scopeChain.append([
                        "type": "local",
                        "object": [
                            "type": "object",
                            "className": "Object",
                            "description": "Object",
                            "objectId": "chamois-scope:\(pauseGeneration):local:\(f.frameIndex)",
                        ],
                    ])
                }
                if let scope, !scope.closureVars.isEmpty {
                    scopeChain.append([
                        "type": "closure",
                        "object": [
                            "type": "object",
                            "className": "Object",
                            "description": "Object",
                            "objectId": "chamois-scope:\(pauseGeneration):closure:\(f.frameIndex)",
                        ],
                    ])
                }
                scopeChain.append([
                    "type": "global",
                    "object": globalScopeObj,
                ])
                let thisRemote: [String: Any]
                if let scope {
                    thisRemote = makeRemoteObject(scope.thisValue, vm: vm)
                } else {
                    thisRemote = ["type": "undefined"]
                }
                cdpFrames.append([
                    "callFrameId": "cf:\(f.frameIndex)",
                    "functionName": f.functionName,
                    "location": [
                        "scriptId": script.id,
                        "lineNumber": f.lineNumber,
                        "columnNumber": f.columnNumber,
                    ],
                    "url": script.url,
                    "scopeChain": scopeChain,
                    "this": thisRemote,
                ])
            }
        }
        var params: [String: Any] = [
            "callFrames": cdpFrames,
            "reason": reason,
        ]
        if !hitBreakpoints.isEmpty {
            params["hitBreakpoints"] = hitBreakpoints
        }
        if let data {
            params["data"] = data
        }
        if let clientId {
            sendEvent(method: "Debugger.paused", params: params, to: clientId)
        } else {
            broadcastEvent(method: "Debugger.paused", params: params)
        }
    }

    /// The text without the sequences `ESC [ numbers m`.
    private static func withoutColors(_ text: String) -> String {
        guard text.utf8.contains(0x1B) else { return text }
        let bytes = Array(text.utf8)
        var result: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x1B, i + 1 < bytes.count, bytes[i + 1] == UInt8(ascii: "[") {
                let end = bytes[(i + 2)...].firstIndex { !(0x30...0x39).contains($0) && $0 != UInt8(ascii: ";") }
                if let end, bytes[end] == UInt8(ascii: "m") {
                    i = end + 1
                    continue
                }
            }
            result.append(bytes[i])
            i += 1
        }
        return String(decoding: result, as: UTF8.self)
    }

    private func emitConsoleEvent(type: String, text: String) {
        guard runtimeEnabled else { return }
        // The CLI writes values with colors when it runs in a terminal.
        let plainText = Self.withoutColors(text)
        broadcastEvent(method: "Runtime.consoleAPICalled", params: [
            "type": type,
            "args": [["type": "string", "value": plainText]],
            "executionContextId": executionContextId,
            "timestamp": ChamoisPlatform.millisecondsSince1970(),
        ])
    }

    // MARK: Outgoing messages

    private func sendResponse(id: Int, result: [String: Any], to clientId: Int64) {
        if suppressResponse { return }
        let obj: [String: Any] = ["id": id, "result": result]
        sendBytes?(clientId, JSONTree.bytes(obj))
    }

    private func sendError(id: Int, code: Int, message: String, to clientId: Int64) {
        if suppressResponse { return }
        let obj: [String: Any] = ["id": id, "error": ["code": code, "message": message]]
        sendBytes?(clientId, JSONTree.bytes(obj))
    }

    /// Methods that change a setting which this session does not have. They get an empty result.
    private static let acceptedNoOpMethods: Set<String> = [
        "Debugger.setAsyncCallStackDepth",
        "Debugger.setBlackboxPatterns",
        "Debugger.setBlackboxExecutionContexts",
        "Debugger.setBlackboxedRanges",
        "Debugger.setSkipAllPauses",
        "Debugger.setInstrumentationBreakpoint",
        "Runtime.setAsyncCallStackDepth",
        "Runtime.setCustomObjectFormatterEnabled",
        "Runtime.setMaxCallStackSizeToCapture",
    ]

    private func sendEvent(method: String, params: [String: Any], to clientId: Int64) {
        let obj: [String: Any] = ["method": method, "params": params]
        sendBytes?(clientId, JSONTree.bytes(obj))
    }

    private func broadcastEvent(method: String, params: [String: Any]) {
        cond.lock()
        let ids = clients
        cond.unlock()
        guard !ids.isEmpty else { return }
        let obj: [String: Any] = ["method": method, "params": params]
        let json = JSONTree.bytes(obj)
        for id in ids {
            sendBytes?(id, json)
        }
    }
}
