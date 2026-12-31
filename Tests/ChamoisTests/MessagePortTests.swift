@_spi(ChamoisInternal) import Chamois
import ChamoisAOT
import ChamoisCompile
@_spi(ChamoisInternal) import ChamoisNode
@testable @_spi(ChamoisInternal) import ChamoisVM
import Testing

// When message ports and the programs with them end (LLP 0007, Message Ports): ports that one side closes, listeners that
// come and go, ports in messages, and the ports of workers. Each program runs in its own VM until its event loop ends. The
// expected strings come from Node.js.

private let script = #"""
    var log = [];
    var L = (...a) => { log.push(a.map((x) => typeof x === "object" ? JSON.stringify(x) : String(x)).join(" ")); };
    var garbage = () => { const a = []; for (let i = 0; i < 500; i++) a.push({ i, s: "g" + i }); return a.length; };
    var channel = () => { const c = new MessageChannel(); return [c.port1, c.port2]; };
    // A worker with the code `body`, and all of its events in the log.
    var worker = (body, workerData, transferList) => {
      const w = new wt.Worker("const { parentPort, workerData } = require('node:worker_threads'); " + body, { eval: true, workerData, transferList });
      w.on("message", (m) => L("message", m)); w.on("error", (e) => L("error", e.name, e.message)); w.on("exit", (c) => L("exit", c));
      return w;
    };
    var programs = {
      closes() { const [a, b] = channel(); b.on("message", (m) => { garbage(); L("message", m); }); b.on("close", () => L("b closed")); a.on("close", () => L("a closed")); a.postMessage("1"); a.postMessage({ v: [2] }); a.close(); a.postMessage("late"); L("end"); },
      closesItself() { const [a, b] = channel(); a.on("message", (m) => L("message", m)); a.on("close", () => L("closed")); b.postMessage("lost"); a.close(); a.close(); L("end"); },
      events() { const [a, b] = channel(); b.onmessage = (e) => L(e.type, e.data, e.target === b); b.addEventListener("close", (e) => L(e.type, e.target === b, e instanceof Event)); a.addEventListener("close", function (e) { L("own", e.type, this === a); }); a.postMessage(1); a.close(); },
      closesInMessage() { const [a, b] = channel(); b.on("message", (m) => { L("message", m); if (m === 1) a.close(); }); b.on("close", () => L("b closed")); a.on("close", () => L("a closed")); for (let i = 1; i < 4; i++) a.postMessage(i); },
      closedPeer() { const [a, b] = channel(); a.on("message", (m) => L("message", m)); a.on("close", () => L("a closed")); b.close(); a.postMessage("x"); },
      replies() { const [a, b] = channel(); a.on("message", (m) => { L("a", m); m === 5 ? a.close() : a.postMessage(m + 1); }); b.on("message", (m) => { L("b", m); b.postMessage(m + 1); }); a.on("close", () => L("a closed")); b.on("close", () => L("b closed")); a.postMessage(0); },
      callback() { const [a] = channel(); a.close(() => L("callback")); a.on("close", () => L("closed")); },
      unref() { const [a, b] = channel(); b.on("message", (m) => L("message", m)); b.unref(); b.on("close", () => L("closed")); a.postMessage(5); a.close(); setTimeout(() => L("timer"), 30); },
      receive() { const [a, b] = channel(); a.postMessage("kept"); a.close(); L(wt.receiveMessageOnPort(b), wt.receiveMessageOnPort(b)); setTimeout(() => { b.on("message", () => L("no")); b.on("close", () => L("no")); L(wt.receiveMessageOnPort(b)); }, 10); },
      lateStart() { const [a, b] = channel(); a.postMessage("first"); a.close(); setTimeout(() => { b.on("close", () => L("closed")); b.on("message", (m) => L("message", m)); }, 10); },
      transfer() { const [a, b] = channel(), [c, d] = channel(); b.on("message", ({ p }) => { p.on("message", (m) => L("p", m)); p.on("close", () => { L("p closed"); b.close(); }); }); b.on("close", () => L("b closed")); a.postMessage({ p: d }, [d]); c.postMessage("hi"); c.close(); },
      transferClosed() { const [a, b] = channel(), [c] = channel(); c.close(); try { a.postMessage(c, [c]); } catch (e) { L(e.name, e.code); } a.close(); },
      orderInTimer() { const [a, b] = channel(); b.on("message", (m) => { L("message", m); b.close(); }); setTimeout(() => { L("timer"); queueMicrotask(() => L("microtask")); a.postMessage(1); }, 1); },
      order() { const [a, b] = channel(); b.on("message", (m) => { L("message", m); Promise.resolve().then(() => L("then", m)); }); queueMicrotask(() => L("microtask")); a.postMessage(1); a.postMessage(2); a.close(); L("end"); },
      once() { const [a, b] = channel(); b.once("message", (m) => L("message", m, b.listenerCount("message"))); a.postMessage(1); },
      onceAgain() { const [a, b] = channel(); b.once("message", (m) => { L("first", m); setTimeout(() => b.once("message", (m) => L("second", m)), 10); }); a.postMessage(1); a.postMessage(2); },
      off() { const [a, b] = channel(), f = (m) => { L("message", m); b.off("message", f); }; b.on("message", f); a.postMessage(1); },
      handlerNull() { const [a, b] = channel(); b.onmessage = () => {}; L(typeof b.onmessage); setTimeout(() => { b.onmessage = null; L(b.onmessage); }, 5); },
      start() { const [a, b] = channel(); b.start(); L("started"); },
      listener() { const [a, b] = channel(); b.addEventListener("message", (e) => { L("event", e.data); b.close(); }); a.postMessage(1); },
      listenerOnce() { const [a, b] = channel(); b.addEventListener("message", function (e) { L("event", e.data, this === b); }, { once: true }); a.postMessage(1); },
      listenerTwice() { const [a, b] = channel(), f = (e) => { L("event", e.data); b.removeEventListener("message", f); }; b.addEventListener("message", f); b.addEventListener("message", f); a.postMessage(1); },
      signal() { const [a, b] = channel(), c = new AbortController(); b.addEventListener("message", (e) => { L("event", e.data); c.abort(); }, { signal: c.signal }); b.addEventListener("message", () => L("no"), { signal: AbortSignal.abort() }); a.postMessage(1); },
      unrefStays() { const [a, b] = channel(); b.on("message", () => {}); b.unref(); b.on("message", () => {}); L(b.hasRef()); },
      hasRef() { const [a, b] = channel(), r = [a.hasRef()]; a.ref(); r.push(a.hasRef()); a.unref(); r.push(a.hasRef()); a.on("message", () => {}); r.push(a.hasRef()); L(r); a.close(); },
      object() { const [a, b] = channel(), o = { handleEvent(e) { L("object", e.data, this === o); a.close(); } }; b.addEventListener("message", o); a.postMessage(1); },
      bothSides() { const [a, b] = channel(); a.onmessage = (e) => { L("a", e.data); a.close(); }; b.onmessage = (e) => { L("b", e.data); b.postMessage("pong"); }; b.on("close", () => L("b closed")); a.on("close", () => L("a closed")); a.postMessage("ping"); },
      mixed() { const [a, b] = channel(); b.on("message", (m) => L("on", m)); b.addEventListener("message", (e) => L("event", e.data)); b.onmessage = (e) => { L("handler", e.data); b.close(); }; a.postMessage(1); },
      emit() { const [a] = channel(); a.on("extra", (x) => L("extra", x)); L(a.emit("extra", 5), a.emit("other", 6), a.eventNames().includes("extra")); },
      wrong() { const [a] = channel(); for (const f of [() => a.addEventListener("message"), () => a.addEventListener("message", 5), () => a.removeEventListener("message")]) { try { f(); L("no error"); } catch (e) { L(e.name, e.code); } } a.close(); },
      throws() { process.on("uncaughtException", (e) => L("uncaught", e.message)); const [a, b] = channel(); b.on("message", (m) => { L("message", m); if (m < 3) throw new Error("e" + m); a.close(); }); b.on("close", () => { throw new Error("close"); }); for (let i = 1; i < 4; i++) a.postMessage(i); },
      many() { const [a, b] = channel(); let sum = 0; b.on("message", (m) => { sum += m.v; }); b.on("close", () => L("sum", sum)); for (let i = 0; i < 500; i++) a.postMessage({ v: i, s: "x" + i }); a.close(); },
      workerThrows() { worker("parentPort.on('message', () => { throw new RangeError('in worker'); });").postMessage(1); },
      workerOnce() { const w = worker("parentPort.once('message', (m) => parentPort.postMessage('got ' + m));"); w.postMessage(1); w.postMessage(2); },
      workerCloses() { worker("parentPort.on('message', (m) => { parentPort.postMessage('bye ' + m); parentPort.close(); });").postMessage(5); },
      workerWaits() { const w = worker("parentPort.on('message', () => {}); parentPort.postMessage('ready');"); w.on("message", async () => L("terminated", await w.terminate())); },
      workerIdle() { worker("").postMessage(1); },
      workerPort() { const [a, b] = channel(); a.on("message", (m) => L("a", m)); a.on("close", () => L("a closed")); worker("workerData.on('message', (m) => { workerData.postMessage('echo ' + m); if (m === 2) workerData.close(); });", b, [b]).on("exit", () => {}); a.postMessage(1); a.postMessage(2); },
      workerPortEnds() { const [a, b] = channel(); worker("const got = []; workerData.on('message', (m) => got.push(m)); workerData.on('close', () => parentPort.postMessage(got));", b, [b]); a.postMessage(1); a.postMessage(2); a.close(); },
    };
    """#

private let expected = #"""
    closes: end|message 1|message {"v":[2]}|a closed|b closed
    closesItself: end|closed
    events: message 1 true|own close true|close true true
    closesInMessage: message 1|message 2|message 3|a closed|b closed
    closedPeer: a closed
    replies: b 0|a 1|b 2|a 3|b 4|a 5|a closed|b closed
    callback: callback|closed
    unref: message 5|closed|timer
    receive: {"message":"kept"} undefined|undefined
    lateStart: message first|closed
    transfer: p hi|p closed|b closed
    transferClosed: DataCloneError 25
    orderInTimer: timer|microtask|message 1
    order: end|microtask|message 1|then 1|message 2|then 2
    once: message 1 0
    onceAgain: first 1|second 2
    off: message 1
    handlerNull: function|null
    start: started
    listener: event 1
    listenerOnce: event 1 true
    listenerTwice: event 1
    signal: event 1
    unrefStays: false
    hasRef: [false,true,false,true]
    object: object 1 true
    bothSides: b ping|a pong|a closed|b closed
    mixed: on 1|event 1|handler 1
    emit: extra 5|true false true
    wrong: TypeError ERR_MISSING_ARGS|TypeError ERR_INVALID_ARG_TYPE|TypeError ERR_MISSING_ARGS
    throws: message 1|uncaught e1|message 2|uncaught e2|message 3|uncaught close
    many: sum 124750
    workerThrows: error RangeError in worker|exit 1
    workerOnce: message got 1|exit 0
    workerCloses: message bye 5|exit 0
    workerWaits: message ready|exit 1|terminated 1
    workerIdle: exit 0
    workerPort: a echo 1|a echo 2|a closed|exit 0
    workerPortEnds: message [1,2]|exit 0
    """#

@Suite("Message ports")
struct MessagePortTests {
    private func makeVM(nurseryBytes: Int, gcStress: Bool) throws -> (vm: JSVM, loop: JSEventLoop) {
        let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
        let loop = try vm.installWebGlobals()
        try vm.installWebWorkers()
        try vm.installNodeBuiltins()
        vm.uncaughtErrorHandler = NodeUncaughtErrorHandler()
        vm.heap.gcStress = gcStress
        _ = try vm.evaluateModule("import * as wt from 'node:worker_threads'; globalThis.wt = wt;")
        try loop.drain(on: vm)
        return (vm, loop)
    }

    /// Runs the event loop until it ends. False when it still runs after the time limit.
    private func finish(_ vm: JSVM, _ loop: JSEventLoop, seconds: Double = 60) throws -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        var isLate = false
        try loop.drain(on: vm, shouldStop: {
            isLate = ContinuousClock.now > end
            return isLate
        })
        return !isLate
    }

    @Test("ports, listeners, and workers end as in Node.js", arguments: ["interpreter", "JIT", "AOT"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(script, moduleName: "ports.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            for line in expected.split(separator: "\n").map(String.init) {
                let name = String(line.prefix { $0 != ":" })
                let (vm, loop) = try makeVM(nurseryBytes: nurseryBytes, gcStress: gcStress)
                vm.jitEnabled = mode == "JIT"
                let loaded = try vm.loadModule(bytecode, sourceURL: "ports.js")
                if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                _ = try vm.run(loaded)
                _ = try vm.evaluate("programs.\(name)()")
                let hasEnded = try finish(vm, loop)
                #expect(hasEnded, "\(name) does not end")
                let result = name + ": " + vm.toDisplayString(try vm.evaluate("log.join('|')"))
                #expect(result == line, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
                #expect(loop.inFlightHostOpCount == 0)
            }
        }
    }

    @Test("ports in messages that nobody reads are closed")
    func unreadPorts() throws {
        for gcStress in [false, true] {
            let (vm, loop) = try makeVM(nurseryBytes: 16_384, gcStress: gcStress)
            _ = try vm.evaluate("""
                var log = [];
                function lost(name, send) {
                    const { port1, port2 } = new MessageChannel();
                    port1.on("message", () => {}); port1.on("close", () => log.push(name));
                    send(port2);
                }
                lost("unread", (p) => { const c = new MessageChannel(); c.port1.postMessage(p, [p]); c.port2.close(); });
                lost("nested", (p) => { const c = new MessageChannel(), d = new MessageChannel(); d.port1.postMessage({ p }, [p]); c.port1.postMessage(d.port2, [d.port2]); c.port2.close(); });
                lost("no receiver", (p) => { const c = new MessageChannel(); c.port2.close(); c.port1.postMessage(p, [p]); });
                lost("not in the message", (p) => { const c = new MessageChannel(); c.port1.postMessage(1, [p]); });
                """)
            #expect(try finish(vm, loop))
            #expect(vm.toDisplayString(try vm.evaluate("log.sort().join('|')")) == "nested|no receiver|not in the message|unread")
        }
    }

    @Test("a callback of the host without a function for the end of the port")
    func hostCallback() throws {
        let vm = JSVM()
        let loop = vm.ensureEventLoop()
        let registry = JSMessagePortRegistry.shared
        let (first, second) = registry.createChannel()
        _ = try vm.evaluate("var got = []; function deliver(value, isError) { got.push(value, isError); }")
        registry.attach(portId: second, on: vm, onDeliver: vm.getGlobal("deliver"), startImmediately: true, refEventLoop: true)
        registry.postMessage(fromPortId: first, wire: try JSStructuredWireValue.serialize(.number(4), from: vm))
        registry.close(portId: first)
        #expect(try finish(vm, loop))
        #expect(vm.toDisplayString(try vm.evaluate("got.join()")) == "4,false")
        #expect(loop.inFlightHostOpCount == 0)
    }
}
