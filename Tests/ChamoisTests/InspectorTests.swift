import CChamoisABI
import Chamois
import ChamoisInspector
import Foundation
import Testing

/// A CDP client for tests. It records each message of the session. When the session reports
/// `Debugger.paused`, it sends the next commands of its script from inside the callback: the
/// session only queues them, and the paused VM thread runs them next.
private final class ScriptedCDPClient: @unchecked Sendable {
    struct Pause: Equatable {
        let reason: String
        let line: Int
        let function: String
    }

    let session: CDPSession
    private let lock = NSLock()
    private var nextId = 1
    private var received: [[String: Any]] = []
    private var pauseList: [Pause] = []
    /// The commands to send at each pause, in order. Each entry is a list of (method, params).
    var onPause: [[(String, [String: Any])]] = []

    init(session: CDPSession, clientId: Int64 = 1) {
        self.session = session
        session.sendMessage = { [weak self] _, data in
            self?.handle(data)
        }
        session.clientConnected(clientId)
    }

    var messages: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    var pauses: [Pause] {
        lock.lock()
        defer { lock.unlock() }
        return pauseList
    }

    func events(_ method: String) -> [[String: Any]] {
        messages.filter { ($0["method"] as? String) == method }.compactMap { $0["params"] as? [String: Any] }
    }

    func result(of id: Int) -> [String: Any]? {
        messages.first { ($0["id"] as? Int) == id }?["result"] as? [String: Any]
    }

    @discardableResult
    func send(_ method: String, _ params: [String: Any] = [:]) -> Int {
        lock.lock()
        let id = nextId
        nextId += 1
        lock.unlock()
        let data = try! JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        session.receive(data, from: 1)
        return id
    }

    private func handle(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        lock.lock()
        received.append(obj)
        var commands: [(String, [String: Any])] = []
        if (obj["method"] as? String) == "Debugger.paused", let params = obj["params"] as? [String: Any] {
            let frames = params["callFrames"] as? [[String: Any]] ?? []
            let top = frames.first ?? [:]
            let location = top["location"] as? [String: Any] ?? [:]
            let index = pauseList.count
            pauseList.append(Pause(
                reason: params["reason"] as? String ?? "",
                line: location["lineNumber"] as? Int ?? -1,
                function: top["functionName"] as? String ?? ""
            ))
            // A pause that the script does not expect must not block the test.
            commands = index < onPause.count ? onPause[index] : [("Debugger.resume", [:])]
        }
        lock.unlock()
        for (method, params) in commands {
            send(method, params)
        }
    }
}

@Suite("CDP Inspector Session Tests")
struct InspectorTests {
    static let scriptURL = "file:///app/main.js"
    static let modulePath = "/app/main.js"
    // Line numbers below are 0-based, as in the Chrome DevTools Protocol.
    static let script = """
        function add(a, b) {
          const s = a + b;
          return s;
        }
        var total = 0;
        for (let i = 0; i < 3; i++) {
          total = add(total, i);
        }
        debugger;
        globalThis.result = total;
        """

    private func makeSession(vm: JSVM) -> (CDPSession, ScriptedCDPClient) {
        let session = CDPSession(title: "main.js", scriptURL: Self.scriptURL)
        session.attach(to: vm)
        let client = ScriptedCDPClient(session: session)
        session.registerScript(scriptId: "1", url: Self.scriptURL, source: Self.script)
        return (session, client)
    }

    private func run(_ vm: JSVM, debugStatements: Bool, mapped: Bool = false) throws {
        let bytecode = try JSCompiler.compile(Self.script, moduleName: Self.modulePath, debugStatements: debugStatements)
        if mapped {
            // A `.chbc` image: the VM gives each function its table entry when it first runs.
            let image = try bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0) }
            try vm.withBoundary {
                _ = try vm.run(try vm.loadMappedModule(image, sourceURL: Self.modulePath))
            }
            return
        }
        try vm.withBoundary {
            let loaded = try vm.loadModule(bytecode, sourceURL: Self.modulePath)
            _ = try vm.run(loaded)
        }
    }

    @Test("Runtime domain: evaluate, getProperties, console events, and errors")
    func runtimeDomain() throws {
        let vm = JSVM()
        let (session, client) = makeSession(vm: vm)

        let enableId = client.send("Runtime.enable")
        let evalId = client.send("Runtime.evaluate", ["expression": "const n: number = 40; n + 2"])
        let objId = client.send("Runtime.evaluate", ["expression": "({ a: 1, b: 'two', c: [3] })"])
        let errId = client.send("Runtime.evaluate", ["expression": "throw new RangeError('bad')"])
        let syntaxId = client.send("Runtime.evaluate", ["expression": "let ="])
        session.drainPendingCommands(vm: vm)

        #expect(client.result(of: enableId) != nil)
        #expect(client.events("Runtime.executionContextCreated").count == 1)
        let evalResult = client.result(of: evalId)?["result"] as? [String: Any]
        #expect(evalResult?["type"] as? String == "number")
        #expect(evalResult?["value"] as? Double == 42)
        #expect(client.result(of: errId)?["exceptionDetails"] != nil)
        #expect(client.result(of: syntaxId)?["exceptionDetails"] != nil)

        let objResult = client.result(of: objId)?["result"] as? [String: Any]
        let objectId = try #require(objResult?["objectId"] as? String)
        let propsId = client.send("Runtime.getProperties", ["objectId": objectId])
        session.drainPendingCommands(vm: vm)
        let props = client.result(of: propsId)?["result"] as? [[String: Any]] ?? []
        #expect(props.map { $0["name"] as? String } == ["a", "b", "c"])
        #expect((props.first?["value"] as? [String: Any])?["value"] as? Double == 1)
        #expect((props.dropFirst().first?["value"] as? [String: Any])?["value"] as? String == "two")

        // The object stays alive across a GC while the client holds its id.
        try vm.collectMajorGC()
        let props2Id = client.send("Runtime.getProperties", ["objectId": objectId])
        client.send("Runtime.releaseObject", ["objectId": objectId])
        let props3Id = client.send("Runtime.getProperties", ["objectId": objectId])
        session.drainPendingCommands(vm: vm)
        #expect((client.result(of: props2Id)?["result"] as? [[String: Any]])?.count == 3)
        #expect((client.result(of: props3Id)?["result"] as? [[String: Any]])?.count == 0)

        try vm.evaluate("console.log('hello', 7)")
        let consoleEvents = client.events("Runtime.consoleAPICalled")
        #expect(consoleEvents.count == 1)
        #expect(((consoleEvents.first?["args"] as? [[String: Any]])?.first?["value"] as? String)?.contains("hello") == true)

        // A setting that the session does not have gets an empty result. A method that the
        // session does not have gets an error.
        let settingId = client.send("Debugger.setPauseOnExceptions", ["state": "none"])
        let unknownId = client.send("Runtime.compileScript", ["expression": "1"])
        session.drainPendingCommands(vm: vm)
        #expect(client.result(of: settingId)?.isEmpty == true)
        let unknownReply = client.messages.first { ($0["id"] as? Int) == unknownId }
        #expect(unknownReply?["result"] == nil)
        #expect((unknownReply?["error"] as? [String: Any])?["code"] as? Int == -32601)

        // A text that is not a CDP request is refused, and the session does not answer it.
        let before = client.messages.count
        #expect(!session.receive("not json", from: 1))
        #expect(!session.receive("{\"method\":\"Runtime.enable\"}", from: 1))
        session.drainPendingCommands(vm: vm)
        #expect(client.messages.count == before)

        session.stop()
        session.detach()
    }

    @Test("Line breakpoints, steps, and debugger statements stop on the correct lines (interpreter, GC stress, file-mapped module, JIT on)")
    func breakpointsAndSteps() throws {
        for (gcStress, mapped, jit) in [(false, false, false), (true, false, false), (false, true, false), (false, false, true)] {
            let vm = gcStress ? JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152) : JSVM()
            vm.heap.gcStress = gcStress
            if jit {
                // The JIT compiles no function while the debugger is on, so each statement
                // reports its event.
                vm.jitEnabled = true
                vm.jitThreshold = 1
            }
            let (session, client) = makeSession(vm: vm)

            client.send("Debugger.enable")
            // The script is not loaded yet: the breakpoint has no location now.
            let bpId = client.send("Debugger.setBreakpointByUrl", ["url": Self.scriptURL, "lineNumber": 1])
            session.drainPendingCommands(vm: vm)
            let bpResult = try #require(client.result(of: bpId))
            let breakpointId = try #require(bpResult["breakpointId"] as? String)
            #expect((bpResult["locations"] as? [[String: Any]])?.isEmpty == true)
            #expect(client.events("Debugger.scriptParsed").count == 1)

            client.onPause = [
                // 1. Breakpoint in add (first call): step over to the `return`.
                [("Debugger.stepOver", [:])],
                // 2. On `return s`: step out to the caller.
                [("Debugger.stepOut", [:])],
                // 3. In the loop of the caller: read a variable, then continue.
                [("Debugger.evaluateOnCallFrame", ["callFrameId": "cf:0", "expression": "total"]), ("Debugger.resume", [:])],
                // 4. Breakpoint in add (second call).
                [("Debugger.resume", [:])],
                // 5. Breakpoint in add (third call): remove the breakpoint.
                [("Debugger.removeBreakpoint", ["breakpointId": breakpointId]), ("Debugger.resume", [:])],
                // 6. The `debugger` statement: step to the next statement.
                [("Debugger.stepInto", [:])],
                // 7. The last statement.
                [("Debugger.resume", [:])],
            ]
            try run(vm, debugStatements: true, mapped: mapped)

            #expect(client.pauses.map { "\($0.reason):\($0.line)" } == [
                "breakpoint:1", "step:2", "step:6", "breakpoint:1", "breakpoint:1",
                "debuggerStatement:8", "step:9",
            ])
            #expect(client.pauses.map(\.function).filter { $0 == "add" }.count == 4)
            #expect(vm.getGlobal("result").asNumber == 3)

            // The breakpoint got its location when the script was loaded.
            let resolved = client.events("Debugger.breakpointResolved")
            #expect(resolved.count == 1)
            let location = resolved.first?["location"] as? [String: Any]
            #expect(location?["scriptId"] as? String == "1")
            #expect(location?["lineNumber"] as? Int == 1)

            // The first pause has both frames, with the script id and URL of the client.
            let firstPause = try #require(client.events("Debugger.paused").first)
            let frames = firstPause["callFrames"] as? [[String: Any]] ?? []
            #expect(frames.count == 2)
            #expect(frames.first?["url"] as? String == Self.scriptURL)
            #expect((frames.first?["location"] as? [String: Any])?["scriptId"] as? String == "1")
            #expect((frames.last?["location"] as? [String: Any])?["lineNumber"] as? Int == 6)
            #expect(firstPause["hitBreakpoints"] as? [String] == [breakpointId])
            #expect(client.events("Debugger.resumed").count == 7)

            // The evaluation at pause 3 read the script variable `total` (0 after the first call).
            let evalResult = client.messages
                .compactMap { ($0["result"] as? [String: Any])?["result"] as? [String: Any] }
                .first { $0["type"] as? String == "number" }
            #expect(evalResult?["value"] as? Double == 0)

            session.stop()
            session.detach()
        }
    }

    @Test("A breakpoint on a line without a statement moves to the next statement, and inactive breakpoints do not stop")
    func breakpointSlideAndActiveFlag() throws {
        let vm = JSVM()
        let (session, client) = makeSession(vm: vm)
        // Load the module first, with the debugger off.
        try run(vm, debugStatements: true)
        #expect(client.pauses.isEmpty)

        client.send("Debugger.enable")
        // Line 3 is the `}` of add. The next statement is `var total = 0` on line 4.
        let slideId = client.send("Debugger.setBreakpointByUrl", ["urlRegex": "main\\.js$", "lineNumber": 3])
        // No statement near line 400.
        let noneId = client.send("Debugger.setBreakpointByUrl", ["url": Self.scriptURL, "lineNumber": 400])
        // A script that the VM does not have, by URL and by URL pattern. A pattern that matches
        // no script must not bind to the main script.
        let otherId = client.send("Debugger.setBreakpointByUrl", ["url": "file:///app/other.js", "lineNumber": 1])
        let otherRegexId = client.send("Debugger.setBreakpointByUrl", ["urlRegex": "other\\.js$", "lineNumber": 1])
        session.drainPendingCommands(vm: vm)
        let slideLocations = client.result(of: slideId)?["locations"] as? [[String: Any]] ?? []
        #expect(slideLocations.count == 1)
        #expect(slideLocations.first?["lineNumber"] as? Int == 4)
        #expect(slideLocations.first?["scriptId"] as? String == "1")
        #expect((client.result(of: noneId)?["locations"] as? [[String: Any]])?.isEmpty == true)
        #expect((client.result(of: otherId)?["locations"] as? [[String: Any]])?.isEmpty == true)
        #expect((client.result(of: otherRegexId)?["locations"] as? [[String: Any]])?.isEmpty == true)

        // Inactive breakpoints and the `debugger` statement do not stop.
        client.send("Debugger.setBreakpointsActive", ["active": false])
        session.drainPendingCommands(vm: vm)
        try run(vm, debugStatements: true)
        #expect(client.pauses.isEmpty)

        client.send("Debugger.setBreakpointsActive", ["active": true])
        session.drainPendingCommands(vm: vm)
        client.onPause = [[("Debugger.resume", [:])], [("Debugger.resume", [:])]]
        try run(vm, debugStatements: true)
        // The third run is a new module with the same URL: the breakpoint gets a location in
        // it too. Then the `debugger` statement stops. No breakpoint of the unknown script stops.
        #expect(client.pauses.map { "\($0.reason):\($0.line)" } == ["breakpoint:4", "debuggerStatement:8"])

        // A module that is loaded later gets the breakpoints whose URL or pattern matches it.
        client.onPause.append([("Debugger.resume", [:])])
        let other = try JSCompiler.compile("let q = 1;\nglobalThis.other = q + 1;\n", moduleName: "/app/other.js", debugStatements: true)
        try vm.withBoundary {
            _ = try vm.run(try vm.loadModule(other, sourceURL: "/app/other.js"))
        }
        // The two breakpoints of other.js are on the same statement: one pause reports both.
        #expect(client.pauses.count == 3)
        #expect(client.pauses.last.map { "\($0.reason):\($0.line)" } == "breakpoint:1")
        let lastHit = client.events("Debugger.paused").last?["hitBreakpoints"] as? [String] ?? []
        #expect(lastHit.count == 2)
        #expect(vm.getGlobal("other").asNumber == 2)

        session.stop()
        session.detach()
    }

    @Test("Host API: silent commands, console messages with values, and breakpoints that go to the next session")
    func hostCommandsConsoleAndExportedState() throws {
        let vm = JSVM()
        let session = CDPSession(title: "app", scriptURL: Self.scriptURL)
        session.executionContextId = 7
        session.executionContextName = "main"
        session.executionContextOrigin = "app://origin"
        // The host has its own console: the console of the VM does not report.
        session.attach(to: vm, hookConsole: false)
        let client = ScriptedCDPClient(session: session)
        session.registerScript(scriptId: "1", url: Self.scriptURL, source: Self.script)
        #expect(CDPSession.handles(method: "Debugger.pause"))
        #expect(CDPSession.handles(method: "Runtime.evaluate"))
        #expect(!CDPSession.handles(method: "Page.reload"))
        #expect(!CDPSession.handles(method: "Network.enable"))

        // Before a client listens: the message is kept as text.
        let early = try vm.evaluate("({ early: true })")
        let earlyPin = vm.pinRoot(early)
        session.addConsoleMessage(type: "warning", args: [try vm.allocString("early"), vm.getRoot(earlyPin)], timestampMs: 5)
        vm.unpinRoot(earlyPin)
        try vm.evaluate("console.log('from the VM console')")
        #expect(client.messages.isEmpty)

        // The host enables the domains for the client: events, but no response.
        session.queueHostCommand("Runtime.enable", for: 1)
        session.queueHostCommand("Debugger.enable", for: 1)
        session.drainPendingCommands(vm: vm)
        #expect(client.messages.allSatisfy { $0["id"] == nil })
        let context = client.events("Runtime.executionContextCreated").first?["context"] as? [String: Any]
        #expect(context?["id"] as? Int == 7)
        #expect(context?["name"] as? String == "main")
        #expect(context?["origin"] as? String == "app://origin")
        #expect(client.events("Debugger.scriptParsed").count == 1)
        let buffered = client.events("Runtime.consoleAPICalled")
        #expect(buffered.count == 1)
        #expect(buffered.first?["type"] as? String == "warning")
        #expect(buffered.first?["timestamp"] as? Double == 5)
        #expect(((buffered.first?["args"] as? [[String: Any]])?.first?["value"] as? String) == "early")

        // After that: values are remote objects that the client can read.
        let obj = try vm.evaluate("({ answer: 42 })")
        let objPin = vm.pinRoot(obj)
        session.addConsoleMessage(type: "log", args: [try vm.allocString("text"), .number(1.5), vm.getRoot(objPin)])
        vm.unpinRoot(objPin)
        let live = try #require(client.events("Runtime.consoleAPICalled").last)
        #expect(live["executionContextId"] as? Int == 7)
        let liveArgs = live["args"] as? [[String: Any]] ?? []
        #expect(liveArgs.count == 3)
        #expect(liveArgs[0]["value"] as? String == "text")
        #expect(liveArgs[1]["value"] as? Double == 1.5)
        let objectId = try #require(liveArgs[2]["objectId"] as? String)
        try vm.collectMajorGC()
        let propsId = client.send("Runtime.getProperties", ["objectId": objectId])
        session.drainPendingCommands(vm: vm)
        let props = client.result(of: propsId)?["result"] as? [[String: Any]] ?? []
        #expect(props.first?["name"] as? String == "answer")
        #expect((props.first?["value"] as? [String: Any])?["value"] as? Double == 42)
        // Runtime.discardConsoleEntries releases the console objects.
        client.send("Runtime.discardConsoleEntries")
        let props2Id = client.send("Runtime.getProperties", ["objectId": objectId])
        session.drainPendingCommands(vm: vm)
        #expect((client.result(of: props2Id)?["result"] as? [[String: Any]])?.isEmpty == true)

        // Breakpoints go to the session of the next VM with the same ids.
        #expect(String(decoding: session.exportedState, as: UTF8.self) == "{}")
        let bpId = client.send("Debugger.setBreakpointByUrl", ["url": Self.scriptURL, "lineNumber": 1])
        let regexId = client.send("Debugger.setBreakpointByUrl", ["urlRegex": "main\\.js$", "lineNumber": 9])
        let removedId = client.send("Debugger.setBreakpointByUrl", ["url": Self.scriptURL, "lineNumber": 4])
        session.drainPendingCommands(vm: vm)
        let keptBreakpoint = try #require(client.result(of: bpId)?["breakpointId"] as? String)
        let regexBreakpoint = try #require(client.result(of: regexId)?["breakpointId"] as? String)
        let removedBreakpoint = try #require(client.result(of: removedId)?["breakpointId"] as? String)
        client.send("Debugger.removeBreakpoint", ["breakpointId": removedBreakpoint])
        session.drainPendingCommands(vm: vm)
        let state = session.exportedState
        session.stop()
        session.detach()

        let vm2 = JSVM()
        let session2 = CDPSession(title: "app", scriptURL: Self.scriptURL)
        session2.attach(to: vm2, hookConsole: false)
        let client2 = ScriptedCDPClient(session: session2)
        session2.registerScript(scriptId: "1", url: Self.scriptURL, source: Self.script)
        session2.queueHostCommand("Debugger.enable", for: 1)
        session2.importState(state, for: 1)
        session2.drainPendingCommands(vm: vm2)
        #expect(client2.messages.allSatisfy { $0["id"] == nil })
        try run(vm2, debugStatements: true)
        // add (3 calls), the `debugger` statement, and the last statement (URL pattern).
        #expect(client2.pauses.map { "\($0.reason):\($0.line)" } == [
            "breakpoint:1", "breakpoint:1", "breakpoint:1", "debuggerStatement:8", "breakpoint:9",
        ])
        let hits = client2.events("Debugger.paused").compactMap { ($0["hitBreakpoints"] as? [String])?.first }
        #expect(hits == [keptBreakpoint, keptBreakpoint, keptBreakpoint, regexBreakpoint])
        #expect(Set(client2.events("Debugger.breakpointResolved").compactMap { $0["breakpointId"] as? String })
            == [keptBreakpoint, regexBreakpoint])
        // A new breakpoint gets an id that the earlier session did not use.
        let newId = client2.send("Debugger.setBreakpointByUrl", ["url": Self.scriptURL, "lineNumber": 2])
        session2.drainPendingCommands(vm: vm2)
        let newBreakpoint = try #require(client2.result(of: newId)?["breakpointId"] as? String)
        #expect(![keptBreakpoint, regexBreakpoint, removedBreakpoint].contains(newBreakpoint))
        #expect(vm2.getGlobal("result").asNumber == 3)
        session2.stop()
        session2.detach()
    }

    @Test("Script URLs match across file URLs, absolute paths, and relative paths")
    func scriptURLMatching() {
        #expect(JSVM.scriptURLMatches("file:///app/src/main.js", "/app/src/main.js"))
        #expect(JSVM.scriptURLMatches("file:///app/src/main.js", "src/main.js"))
        #expect(JSVM.scriptURLMatches("file:///app/src/main.js", "./src/main.js"))
        #expect(JSVM.scriptURLMatches("file:///app/src/main.js", "../src/main.js"))
        #expect(JSVM.scriptURLMatches("/app/src/../src/main.js", "file:///app/src/main.js"))
        #expect(JSVM.scriptURLMatches("<eval>", "<eval>"))
        #expect(!JSVM.scriptURLMatches("file:///app/src/main.js", "ain.js"))
        #expect(!JSVM.scriptURLMatches("file:///app/src/main.js", "/app/src/other.js"))
        #expect(!JSVM.scriptURLMatches("", ""))
        #expect(!JSVM.scriptURLMatches("file:///app/main.js", ""))
    }

    @Test("Code without statement markers stops at calls on the breakpoint line, and at debugger statements")
    func coarseBreakpointsWithoutMarkers() throws {
        let vm = JSVM()
        let (session, client) = makeSession(vm: vm)
        client.send("Debugger.enable")
        client.send("Debugger.setBreakpointByUrl", ["url": Self.scriptURL, "lineNumber": 1])
        session.drainPendingCommands(vm: vm)

        try run(vm, debugStatements: false)
        typealias Pause = ScriptedCDPClient.Pause
        #expect(client.pauses.prefix(3) == [
            Pause(reason: "breakpoint", line: 1, function: "add"),
            Pause(reason: "breakpoint", line: 1, function: "add"),
            Pause(reason: "breakpoint", line: 1, function: "add"),
        ])
        #expect(client.pauses.count == 4)
        #expect(client.pauses.last?.reason == "debuggerStatement")
        #expect(client.pauses.last?.line == 8)
        #expect(vm.getGlobal("result").asNumber == 3)

        session.stop()
        session.detach()
    }

    @Test("Without a debugger, debug statements and debugger statements do not change the result (interpreter, AOT UBSan, JIT)")
    func markersAreInertWithoutDebugger() throws {
        var eventCount = 0
        let hookVm = JSVM()
        hookVm.onDebugEvent = { _, kind, _, _ in
            if kind == .statement || kind == .debuggerStmt { eventCount += 1 }
            return true
        }
        // Debugger off: no event, also with markers in the code.
        try run(hookVm, debugStatements: true)
        #expect(eventCount == 0)
        #expect(hookVm.getGlobal("result").asNumber == 3)
        // Debugger on: one event for each statement that runs, and one for `debugger`.
        hookVm.setDebuggerEnabled(true)
        try run(hookVm, debugStatements: true)
        // add: 2 statements x 3 calls. Top level: `var`, `for`, 3 loop bodies, `debugger`
        // (marker + statement event), and the last assignment. The declaration has no marker.
        #expect(eventCount >= 6 + 3 + 4)
        let withMarkers = eventCount
        eventCount = 0
        try run(hookVm, debugStatements: false)
        // Without markers only the `debugger` statement reports.
        #expect(eventCount == 1)
        #expect(withMarkers > 1)

        let bytecode = try JSCompiler.compile(Self.script, moduleName: Self.modulePath, debugStatements: true)
        let plain = try JSCompiler.compile(Self.script, moduleName: Self.modulePath)
        #expect(bytecode.functions.map(\.code.count).reduce(0, +) > plain.functions.map(\.code.count).reduce(0, +))

        // The verifier accepts the markers in a serialized module.
        let reloaded = try bytecode.serialized().withUnsafeBytes { try BytecodeModule(serialized: $0) }
        let reloadVm = JSVM()
        try reloadVm.withBoundary {
            _ = try reloadVm.run(try reloadVm.loadModule(reloaded, sourceURL: Self.modulePath))
        }
        #expect(reloadVm.getGlobal("result").asNumber == 3)

        // AOT code ignores the markers.
        let aotVm = JSVM()
        let lib = try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(), ubsan: true)
        try aotVm.withBoundary {
            let loaded = try aotVm.loadModule(bytecode, sourceURL: Self.modulePath)
            try aotVm.registerAOTModule(lib.modulePointer, for: loaded)
            _ = try aotVm.run(loaded)
        }
        #expect(aotVm.getGlobal("result").asNumber == 3)
        withExtendedLifetime(lib) {}

        // JIT code ignores the markers too.
        let jitVm = JSVM()
        jitVm.jitEnabled = true
        jitVm.jitThreshold = 1
        try run(jitVm, debugStatements: true)
        #expect(jitVm.getGlobal("result").asNumber == 3)
    }

    @Test("Debugger.pause from another thread stops a running loop, and a client that leaves resumes the VM")
    func pauseFromAnotherThread() throws {
        let vm = JSVM()
        let session = CDPSession(title: "loop.js", scriptURL: "file:///app/loop.js")
        session.attach(to: vm)
        let client = ScriptedCDPClient(session: session)
        client.send("Debugger.enable")
        session.drainPendingCommands(vm: vm)

        // At the pause: end the loop from the debugger, then continue.
        client.onPause = [[
            ("Runtime.evaluate", ["expression": "globalThis.stopLoop = true; 1"]),
            ("Debugger.resume", [:]),
        ]]
        let pauser = Thread {
            Thread.sleep(forTimeInterval: 0.05)
            client.send("Debugger.pause")
        }
        pauser.start()

        let source = """
            globalThis.stopLoop = false;
            let n = 0;
            while (!globalThis.stopLoop && n < 2000000000) { n++; }
            globalThis.loopCount = n;
            """
        let bytecode = try JSCompiler.compile(source, moduleName: "/app/loop.js", debugStatements: true)
        try vm.withBoundary {
            _ = try vm.run(try vm.loadModule(bytecode, sourceURL: "/app/loop.js"))
        }
        #expect(client.pauses.count == 1)
        #expect(client.pauses.first?.line == 2)
        let count = vm.getGlobal("loopCount").asNumber ?? 0
        #expect(count > 0 && count < 2_000_000_000)
        #expect(vm.getGlobal("stopLoop").asBool == true)

        // A client that disconnects while the VM is paused must not leave the VM paused.
        client.onPause.append([])
        let leaver = Thread {
            Thread.sleep(forTimeInterval: 0.05)
            client.send("Debugger.pause")
            Thread.sleep(forTimeInterval: 0.2)
            session.clientDisconnected(1)
        }
        leaver.start()
        let source2 = """
            let m = 0;
            const start = Date.now();
            while (Date.now() - start < 1500) { m++; }
            globalThis.loopCount2 = m;
            """
        let bytecode2 = try JSCompiler.compile(source2, moduleName: "/app/loop2.js", debugStatements: true)
        try vm.withBoundary {
            _ = try vm.run(try vm.loadModule(bytecode2, sourceURL: "/app/loop2.js"))
        }
        #expect((vm.getGlobal("loopCount2").asNumber ?? 0) > 0)
        #expect(!session.hasClients)

        session.stop()
        session.detach()
    }

    @Test("Steps do not stop at function declarations, and stop one time at a debugger statement")
    func stepsSkipDeclarationsAndStopOnceAtDebuggerStatement() throws {
        let vm = JSVM()
        let (session, client) = makeSession(vm: vm)
        client.send("Debugger.enable")
        // Line 0 is `function add(a, b) {`: the breakpoint moves to the first statement of add.
        let declId = client.send("Debugger.setBreakpointByUrl", ["url": Self.scriptURL, "lineNumber": 0])
        // Stop at the first statement that runs, then step over each statement to the end.
        client.send("Debugger.pause")
        client.onPause = Array(repeating: [("Debugger.stepOver", [:])], count: 40)
        try run(vm, debugStatements: true)
        // The commands ran at the first debug event of the run, when the script was loaded.
        let declLocations = client.result(of: declId)?["locations"] as? [[String: Any]] ?? []
        #expect(declLocations.map { $0["lineNumber"] as? Int } == [1])
        // No stop on line 0 (the declaration). One stop on line 8 (`debugger;`): the step
        // stops at the statement, and the `debugger` statement does not stop again.
        #expect(client.pauses.map { "\($0.reason):\($0.line)" } == [
            "other:4", "step:5", "step:6",
            "breakpoint:1", "step:2", "step:6",
            "breakpoint:1", "step:2", "step:6",
            "breakpoint:1", "step:2",
            "step:8", "step:9",
        ])
        #expect(vm.getGlobal("result").asNumber == 3)
        session.stop()
        session.detach()
    }

    @Test("With no client the VM reports no debugger events, and a command from a second thread reaches a VM that runs JS")
    func idleDebuggerAndCommandWakeUp() throws {
        func debuggerFlagIsOn(_ vm: JSVM) -> Bool {
            (vm.statePtr.pointee.debugFlags & UInt32(CH_DEBUG_FLAG_DEBUGGER)) != 0
        }

        // 1. The last client leaves: its breakpoints go, the exported state stays, events stop.
        let vm = JSVM()
        let (session, client) = makeSession(vm: vm)
        client.send("Debugger.enable")
        let bp = client.send("Debugger.setBreakpointByUrl", ["url": Self.scriptURL, "lineNumber": 1])
        session.drainPendingCommands(vm: vm)
        #expect(client.result(of: bp)?["breakpointId"] != nil)
        #expect(debuggerFlagIsOn(vm))
        session.clientDisconnected(1)
        try run(vm, debugStatements: true)
        #expect(client.pauses.isEmpty)
        #expect(vm.getGlobal("result").asNumber == 3)
        #expect(!debuggerFlagIsOn(vm))
        let exported = String(decoding: session.exportedState, as: UTF8.self)
        #expect(exported.contains("\"lineNumber\":1"))

        // A new client does not get the breakpoint of the client that left.
        let client2 = ScriptedCDPClient(session: session)
        client2.send("Debugger.enable")
        session.drainPendingCommands(vm: vm)
        try run(vm, debugStatements: true)
        #expect(client2.pauses.map { "\($0.reason):\($0.line)" } == ["debuggerStatement:8"])

        // The client disables the debugger: the next event turns the events off.
        client2.send("Debugger.disable")
        try run(vm, debugStatements: true)
        #expect(client2.pauses.count == 1)
        #expect(!debuggerFlagIsOn(vm))
        session.stop()
        session.detach()

        // 2. A client that uses only the Runtime domain sends a command while JS runs. The VM
        // runs the command at its next debug event and then turns the events off again.
        let loopVm = JSVM()
        let loopSession = CDPSession(title: "loop.js", scriptURL: "file:///app/loop.js")
        loopSession.attach(to: loopVm)
        let loopClient = ScriptedCDPClient(session: loopSession)
        #expect(!debuggerFlagIsOn(loopVm))
        let sender = Thread {
            Thread.sleep(forTimeInterval: 0.05)
            loopClient.send("Runtime.evaluate", ["expression": "globalThis.stopLoop = true; 1"])
        }
        sender.start()
        let source = """
            globalThis.stopLoop = false;
            var n = 0;
            while (!globalThis.stopLoop && n < 2000000000) { n++; }
            globalThis.loopCount = n;
            """
        // Markers on and off: code without markers reports its loop iterations.
        for debugStatements in [true, false] {
            if !debugStatements {
                let again = Thread {
                    Thread.sleep(forTimeInterval: 0.05)
                    loopClient.send("Runtime.evaluate", ["expression": "globalThis.stopLoop = true; 1"])
                }
                again.start()
            }
            let bytecode = try JSCompiler.compile(source, moduleName: "/app/loop.js", debugStatements: debugStatements)
            try loopVm.withBoundary {
                _ = try loopVm.run(try loopVm.loadModule(bytecode, sourceURL: "/app/loop.js"))
            }
            let count = loopVm.getGlobal("loopCount").asNumber ?? 0
            #expect(count > 0 && count < 2_000_000_000)
            #expect(loopClient.pauses.isEmpty)
            #expect(!debuggerFlagIsOn(loopVm))
        }
        loopSession.stop()
        loopSession.detach()
    }

    @Test("The WebSocket server answers the discovery endpoints and carries CDP messages")
    func webSocketServer() throws {
        let vm = JSVM()
        let server = CDPInspectorServer(
            port: 0, title: "main.js", scriptURL: Self.scriptURL, breakOnStart: false, productVersion: "test")
        server.registerScript(scriptId: "1", url: Self.scriptURL, source: Self.script)
        server.attach(to: vm)
        try server.start()
        defer { server.stop() }
        #expect(server.boundPort != 0)

        func connect() throws -> Int64 {
            var err = [CChar](repeating: 0, count: 256)
            let fd = ch_sock_connect_tcp("127.0.0.1", server.boundPort, &err, err.count)
            guard fd >= 0 else {
                Issue.record("connect failed")
                throw CancellationError()
            }
            return fd
        }
        func sendAll(_ fd: Int64, _ bytes: [UInt8]) {
            var sent = 0
            bytes.withUnsafeBytes { raw in
                while sent < bytes.count {
                    let n = ch_sock_send(fd, raw.baseAddress!.advanced(by: sent), bytes.count - sent)
                    if n <= 0 { break }
                    sent += Int(n)
                }
            }
        }
        func recvSome(_ fd: Int64) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = buf.withUnsafeMutableBytes { ch_sock_recv(fd, $0.baseAddress, $0.count) }
            return n > 0 ? Array(buf[0..<Int(n)]) : []
        }

        // 1. HTTP discovery.
        let http = try connect()
        sendAll(http, Array("GET /json HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        var body = [UInt8]()
        while true {
            let part = recvSome(http)
            if part.isEmpty { break }
            body += part
        }
        ch_sock_shutdown_close(http)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK"))
        // JSONSerialization writes "/" as "\/".
        #expect(text.replacingOccurrences(of: "\\/", with: "/").contains(server.webSocketURL))

        // 2. WebSocket upgrade and one command, sent as two fragments of a masked text message.
        let ws = try connect()
        sendAll(ws, Array("GET /\(server.targetId) HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n".utf8))
        let handshake = String(decoding: recvSome(ws), as: UTF8.self)
        #expect(handshake.hasPrefix("HTTP/1.1 101"))
        // The accept key of RFC 6455 section 1.3 for this request key.
        #expect(handshake.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))

        func frame(_ payload: [UInt8], opcode: UInt8, fin: Bool) -> [UInt8] {
            let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
            var out: [UInt8] = [(fin ? 0x80 : 0x00) | opcode]
            precondition(payload.count < 126)
            out.append(0x80 | UInt8(payload.count))
            out += mask
            for (i, b) in payload.enumerated() { out.append(b ^ mask[i & 3]) }
            return out
        }
        let message = Array("{\"id\":7,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"6*7\"}}".utf8)
        let half = message.count / 2
        sendAll(ws, frame(Array(message[0..<half]), opcode: 0x1, fin: false))
        sendAll(ws, frame(Array(message[half...]), opcode: 0x0, fin: true))

        // The VM thread runs the command when it drains the queue.
        final class ReplyBox: @unchecked Sendable { var bytes: [UInt8] = [] }
        let box = ReplyBox()
        let deadline = Date().addingTimeInterval(5)
        let reader = Thread {
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = buf.withUnsafeMutableBytes { ch_sock_recv(ws, $0.baseAddress, $0.count) }
            box.bytes = n > 0 ? Array(buf[0..<Int(n)]) : []
        }
        reader.start()
        while !reader.isFinished && Date() < deadline {
            server.drainPendingCommands(vm: vm)
            Thread.sleep(forTimeInterval: 0.01)
        }
        try #require(reader.isFinished, "no reply from the server")
        let reply = box.bytes
        // A server frame is not masked: 0x81, a 7-bit length, then the JSON text.
        try #require(reply.count > 2)
        #expect(reply[0] == 0x81)
        let json = try JSONSerialization.jsonObject(with: Data(reply[2...])) as? [String: Any]
        #expect(json?["id"] as? Int == 7)
        #expect(((json?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Double == 42)
        ch_sock_shutdown_close(ws)
    }
}
