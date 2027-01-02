import CChamoisABI
@_spi(ChamoisInternal) import Chamois
@_spi(ChamoisInternal) @testable import ChamoisNode
@_spi(ChamoisInternal) @testable import ChamoisVM
import Testing

// Errors that no script code handles in a program with the Node.js modules (`LLP 0007#uncaught-errors`). Each program
// runs in its own VM. The log has the events of `process`, and `fatal` with the error that ended the program.
private let uncaughtScript = #"""
    var log = [];
    function L(x) { log.push(String(x)); }
    function show(e) { return e instanceof Error ? e.name + ":" + e.message.slice(0, 12) + "~" + e.message.slice(-12) : String(e); }
    function garbage(n) { var a = []; for (var i = 0; i < n; i++) a.push({ i: i, s: "g" + i }); return a.length; }
    function on(names) { names.forEach(function (n) { process.on(n, function (a, b) { L(n + " " + (n === "rejectionHandled" ? a instanceof Promise : show(a)) + (n === "unhandledRejection" ? " " + (b instanceof Promise) : n[0] === "u" ? " " + b : "")); }); }); }
    async function fail(x) { throw x; }
    async function failLater(x) { await null; throw x; }
    var programs = {
      rejected: function () { L("a"); Promise.reject(new TypeError("boom")); queueMicrotask(function () { L("micro"); }); setTimeout(function () { L("no"); }, 1); },
      text: function () { on(["uncaughtExceptionMonitor"]); Promise.reject("text"); },
      listener: function () { on(["unhandledRejection"]); Promise.reject(new Error("one")); fail(2); setTimeout(function () { L("timer"); fail("three"); setTimeout(function () { L("end"); }, 1); }, 1); },
      late: function () { on(["unhandledRejection", "rejectionHandled"]); var p = fail(1), q = fail(2); setTimeout(function () { garbage(2000); p.catch(function (e) { L("caught " + e); }); setTimeout(function () { q.then(null, function (e) { L("caught " + e); }); q.catch(L); }, 1); }, 1); },
      lateAwait: function () { on(["unhandledRejection", "rejectionHandled"]); var p = fail(1), q = fail(2), r = fail(3); setTimeout(async function () { try { await p; } catch (e) { L("await " + e); } L((await Promise.allSettled([q])).length); try { await Promise.all([1, r]); } catch (e) { L("all " + e); } }, 1); },
      inTime: function () { on(["unhandledRejection", "rejectionHandled"]); var p = fail(1); (function wait(n) { n ? queueMicrotask(function () { wait(n - 1); }) : p.catch(function (e) { L("caught " + e); }); })(200); },
      chain: function () { on(["unhandledRejection"]); fail(1).then(function () { L("no"); }).finally(function () { L("finally"); }); new Promise(function (r) { r(fail(2)); }); (async function () { return fail(3); })(); },
      uncaught: function () { on(["uncaughtException", "unhandledRejection"]); setTimeout(function () { L("t1"); throw new RangeError("timer"); }, 1); setTimeout(function () { L("t2"); queueMicrotask(function () { throw 5; }); queueMicrotask(function () { L("after"); }); fail(new Error("both")); }, 2); throw new Error("main"); },
      uncaughtRejection: function () { on(["uncaughtException"]); fail(new Error("x")); fail({}); fail(undefined); fail(Symbol("s")); class A {} fail(new A()); fail(1.5); setTimeout(function () { L("go on"); }, 1); },
      listenerThrows: function () { process.on("unhandledRejection", function (e) { L("got " + e); throw new Error("from listener"); }); on(["uncaughtException"]); fail(1); setTimeout(function () { L("timer"); fail(2); setTimeout(function () { L("end"); }, 1); }, 1); },
      listenerRejects: function () { process.on("unhandledRejection", function (e) { L("got " + e); if (e < 4) { fail(e + 1); fail(9).catch(function () {}); } }); fail(1); },
      once: function () { process.once("unhandledRejection", function (e) { L("once " + e); }); fail(1); fail(2); fail(3); },
      main: function () { process.exitCode = 3; setTimeout(function () { L("no"); }, 1); throw new SyntaxError("main program"); },
      interval: function () { var n = 0, t = setInterval(function () { L("i" + n); if (++n === 3) clearInterval(t); throw new Error("i" + n); }, 1); on(["uncaughtException"]); },
      intervalEnds: function () { setInterval(function () { L("once"); throw new Error("interval"); }, 1); },
      combinators: function () { on(["unhandledRejection"]); var bad = [fail(1), fail(2), failLater(3)]; Promise.allSettled(bad).then(function (r) { L(r.length); }); Promise.race([fail(4), fail(5)]).catch(L); Promise.all([fail(6), failLater(7)]); Promise.any([fail(8)]).catch(function (e) { L(e.errors); }); Promise.any([fail(10), 11]).then(L); },
      handledSoon: async function () { on(["unhandledRejection"]); var n = 0; for (var i = 0; i < 1500; i++) { try { await fail(i); } catch (e) { n += e; } try { await failLater(i); } catch (e) { n += e; } await fail(i).catch(function (e) { n += e; }); } L(n); fail("last"); },
      many: function () { var n = 0, sum = 0, ps = []; process.on("unhandledRejection", function (e) { n++; sum += e.v; }); process.on("rejectionHandled", function () { n += 10000; }); for (var i = 0; i < 1200; i++) { ps.push(fail({ v: i })); if (i % 3 === 0) ps[i].catch(function () {}); if (i % 100 === 0) garbage(500); } setTimeout(function () { L(n + " " + sum); ps.forEach(function (p, i) { if (i % 6 === 1) p.catch(function () {}); }); setTimeout(function () { L(n + " " + sum); }, 1); }, 1); },
      withProperties: function () { on(["unhandledRejection", "rejectionHandled"]); var p = new Promise(function (r, j) { setTimeout(j, 1, "own"); }); p.extra = 1; var q = fail("frozen"); Object.freeze(q); class S extends Promise {} S.reject("sub"); setTimeout(function () { L(Object.keys(p) + JSON.stringify(q)); p.catch(function (e) { L("caught " + e); }); q.catch(function (e) { L("caught " + e); }); }, 5); },
      generators: function () { on(["unhandledRejection"]); (async function* () { throw "g1"; })().next(); (async function () { for await (var x of [fail("l1"), 1]) L("no"); })(); var it = (async function* () { yield fail("y"); })(); it.next().catch(function (e) { L("caught " + e); }); },
      exitCode: function () { process.exitCode = 4; on(["unhandledRejection"]); fail(1); process.on("beforeExit", function () { L("beforeExit"); }); },
      atBeforeExit: function () { process.once("beforeExit", function (c) { L("beforeExit " + c); fail(new Error("late one")); }); },
      beforeExitThrows: function () { on(["uncaughtException"]); var n = 0; process.on("beforeExit", function () { L("beforeExit " + n); if (n++ < 2) { setTimeout(function () { L("timer"); fail(n); }, 1); throw new Error("before " + n); } }); },
      beforeExitEnds: function () { process.on("beforeExit", function () { throw new Error("before"); }); }
    };
    function start(name) { process.on("exit", function (c) { L("exit " + c); }); programs[name](); }
    """#

private let uncaughtExpected = #"""
    rejected: a|micro|exit 1|fatal TypeError:boom~boom
    text: uncaughtExceptionMonitor UnhandledPromiseRejection:This error o~ason "text". unhandledRejection|exit 1|fatal UnhandledPromiseRejection:This error o~ason "text".
    listener: unhandledRejection Error:one~one true|unhandledRejection 2 true|timer|unhandledRejection three true|end|exit 0
    late: unhandledRejection 1 true|unhandledRejection 2 true|caught 1|rejectionHandled true|caught 2|2|rejectionHandled true|exit 0
    lateAwait: unhandledRejection 1 true|unhandledRejection 2 true|unhandledRejection 3 true|await 1|1|all 3|rejectionHandled true|rejectionHandled true|rejectionHandled true|exit 0
    inTime: caught 1|exit 0
    chain: finally|unhandledRejection 2 true|unhandledRejection 3 true|unhandledRejection 1 true|exit 0
    uncaught: uncaughtException Error:main~main uncaughtException|t1|uncaughtException RangeError:timer~timer uncaughtException|t2|uncaughtException 5 uncaughtException|after|unhandledRejection Error:both~both true|exit 0
    uncaughtRejection: uncaughtException Error:x~x unhandledRejection|uncaughtException UnhandledPromiseRejection:This error o~"#<Object>". unhandledRejection|uncaughtException UnhandledPromiseRejection:This error o~"undefined". unhandledRejection|uncaughtException UnhandledPromiseRejection:This error o~"Symbol(s)". unhandledRejection|uncaughtException UnhandledPromiseRejection:This error o~ason "#<A>". unhandledRejection|uncaughtException UnhandledPromiseRejection:This error o~eason "1.5". unhandledRejection|go on|exit 0
    listenerThrows: got 1|uncaughtException Error:from listene~rom listener uncaughtException|timer|got 2|uncaughtException Error:from listene~rom listener uncaughtException|end|exit 0
    listenerRejects: got 1|got 2|got 3|got 4|exit 0
    once: once 1|exit 1|fatal UnhandledPromiseRejection:This error o~ reason "2".
    main: exit 1|fatal SyntaxError:main program~main program
    interval: i0|uncaughtException Error:i1~i1 uncaughtException|i1|uncaughtException Error:i2~i2 uncaughtException|i2|uncaughtException Error:i3~i3 uncaughtException|exit 0
    intervalEnds: once|exit 1|fatal Error:interval~interval
    combinators: 4|8|11|3|unhandledRejection 6 true|exit 0
    handledSoon: 3372750|unhandledRejection last true|exit 0
    many: 800 480000|2000800 480000|exit 0
    withProperties: unhandledRejection frozen true|unhandledRejection sub true|unhandledRejection own true|extra{}|caught own|caught frozen|rejectionHandled true|rejectionHandled true|exit 0
    generators: caught y|unhandledRejection g1 true|unhandledRejection l1 true|exit 0
    exitCode: unhandledRejection 1 true|beforeExit|exit 4
    atBeforeExit: beforeExit 0|exit 1|fatal Error:late one~late one
    beforeExitThrows: beforeExit 0|uncaughtException Error:before 1~before 1 uncaughtException|timer|uncaughtException UnhandledPromiseRejection:This error o~ reason "1". unhandledRejection|beforeExit 1|uncaughtException Error:before 2~before 2 uncaughtException|timer|uncaughtException UnhandledPromiseRejection:This error o~ reason "2". unhandledRejection|beforeExit 2|exit 0
    beforeExitEnds: exit 1|fatal Error:before~before

    """#

private nonisolated(unsafe) var uncaughtOps = ChSlowOps()
private nonisolated(unsafe) var uncaughtSwiftCalls = 0

/// Writes the calls to a list. `throwing` is the reason for which `unhandledRejection` throws an error of the host.
private final class LoggingHandler: UncaughtErrorHandler {
    struct Stop: Error {}
    var events: [String] = []
    var onRejection: (JSVM) throws -> Void = { _ in }

    func unhandledRejection(_ vm: JSVM, promise: JSValue, reason: JSValue) throws {
        events.append("rejected " + vm.toDisplayString(reason))
        if vm.toDisplayString(reason) == "stop" { throw Stop() }
        try onRejection(vm)
    }

    func rejectionHandled(_ vm: JSVM, promise: JSValue) throws { events.append("handled") }

    func uncaughtException(_ vm: JSVM, error: JSValue) throws { events.append("exception " + vm.toDisplayString(error)) }

    func take() -> String {
        defer { events = [] }
        return events.joined(separator: "|")
    }
}

@Suite("Uncaught errors")
struct UncaughtErrorTests {
    /// Runs `start` as the main program, the event loop, and the events for the end of the process, like the CLI.
    private func finish(_ vm: JSVM, _ loop: JSEventLoop, start: () throws -> Void) throws -> UncaughtScriptError? {
        do {
            try vm.withBoundary {
                try vm.runHostTask(start)
                try loop.drain(on: vm)
            }
            _ = try NodeBuiltins.finishProcess(on: vm, timers: loop.timers)
            return nil
        } catch let error as UncaughtScriptError {
            return error
        }
    }

    private func makeVM(nurseryBytes: Int = 2 * 1024 * 1024, lazy: Bool = true) throws -> (vm: JSVM, loop: JSEventLoop) {
        let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
        let loop = try vm.installWebGlobals()
        if lazy { try NodeBuiltins.installLazily(on: vm) } else { try NodeBuiltins.install(on: vm) }
        vm.uncaughtErrorHandler = NodeUncaughtErrorHandler()
        return (vm, loop)
    }

    @Test("the events and the end of a program are those of Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)", arguments: ["interpreter", "mapped image", "JIT", "AOT"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(uncaughtScript, moduleName: "uncaught.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let names = uncaughtExpected.split(separator: "\n").map { String($0.prefix { $0 != ":" }) }
        #expect(names.count == 24)
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            var result = ""
            for name in names {
                let (vm, loop) = try makeVM(nurseryBytes: nurseryBytes, lazy: mode != "mapped image")
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "uncaught.js")
                    : try vm.loadModule(bytecode, sourceURL: "uncaught.js")
                if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                _ = try vm.run(loaded)
                let error = try finish(vm, loop) {
                    let arg = try vm.allocString(name)
                    _ = try vm.call(vm.getGlobal("start"), args: [arg])
                }
                result += name + ": " + vm.toDisplayString(try vm.evaluate("log.join('|')"))
                if let error { result += "|fatal \(error.name):\(error.message.prefix(12))~\(error.message.suffix(12))" }
                result += "\n"
            }
            let difference = textDifference(result, uncaughtExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress): \(difference ?? "")")
        }
    }

    @Test("the text of the error that ends a program")
    func descriptions() throws {
        for (program, lines) in [
            ("throw new TypeError('one')", ["Uncaught TypeError: one", "    at main.js:1:1"]),
            ("throw 5", ["Uncaught 5"]),
            ("throw 'text'", ["Uncaught 'text'"]),
            ("Promise.reject({ a: [1] })", ["Uncaught (in promise) { a: [ 1 ] }"]),
            ("throw Object.assign(new Error('five'), { code: 'E5' })", ["Uncaught Error: five", "    at main.js:1:1 {", "  code: 'E5'", "}"]),
            ("throw { [Symbol.for('nodejs.util.inspect.custom')]() { throw 1; } }", ["Uncaught [object Object]"]),
            ("(async function f() { throw new Error('two', { cause: new RangeError('three', { cause: 4 }) }); })()",
             ["Uncaught (in promise) Error: two", "  [cause]: RangeError: three", "    [cause]: 4"]),
        ] {
            let (vm, loop) = try makeVM()
            let error = try finish(vm, loop) { _ = try vm.evaluate(program, moduleName: "main.js") }
            let text = try #require(error).description.split(separator: "\n").map(String.init)
            #expect(lines.allSatisfy(text.contains) && text.first == lines[0], "\(program): \(text)")
            // The end of a program makes no `process` object.
            #expect(!NodeProcess.isRead(on: vm))
        }
    }

    @Test("errors in listeners of the event exit, and the end of a program that ends already")
    func exitListeners() throws {
        let listener = "var log = []; process.on('exit', function (c) { log.push('exit ' + c); throw new Error('in exit'); });"
        for (program, message, log) in [
            ("", "in exit" as String?, "exit 0"),
            ("process.on('uncaughtException', function (e) { log.push(e.message); });", nil, "exit 0|in exit"),
            ("Promise.reject(new Error('first'));", "first", "exit 1"),
        ] {
            let (vm, loop) = try makeVM()
            let error = try finish(vm, loop) { _ = try vm.evaluate(listener + program) }
            #expect(error?.message == message, "\(program)")
            #expect(vm.toDisplayString(try vm.evaluate("log.join('|')")) == log, "\(program)")
        }
    }

    @Test("a main module that is rejected ends the program without the event unhandledRejection")
    func mainModule() throws {
        for (source, message) in [("await null; throw new Error('main');", "main" as String?), ("Promise.reject(1); await new Promise(r => setTimeout(r, 1));", nil)] {
            let (vm, loop) = try makeVM()
            let error = try finish(vm, loop) {
                let promise = try vm.evaluateModule("globalThis.log = []; process.on('unhandledRejection', (e) => log.push(e)); " + source)
                (vm.uncaughtErrorHandler as? NodeUncaughtErrorHandler)?.setMainPromise(promise, on: vm)
            }
            #expect(error?.message == message)
            #expect(vm.toDisplayString(try vm.evaluate("log.join('|')")) == (message == nil ? "1" : ""))
        }
    }

    private static let smallScript = """
        var log = [], open = Promise.reject("old");
        async function fail(x) { throw x; }
        async function use(p) { try { await p; } catch (e) { log.push(e); } }
        function take() { var s = log.join("|"); log = []; return s; }
        """

    @Test("the handler of a host gets the errors in the order of the event loop, and its errors end the loop")
    func hostHandler() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            let loop = try vm.installWebGlobals()
            let handler = LoggingHandler()
            vm.uncaughtErrorHandler = handler
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate(Self.smallScript)
            _ = try vm.evaluate("use(fail(1)); fail(2); queueMicrotask(function () { fail(3); throw 'micro'; }); setTimeout(function () { use(open); throw 'timer'; }, 1);")
            try loop.drain(on: vm)
            #expect(handler.take() == "exception micro|rejected old|rejected 2|rejected 3|exception timer|handled")
            #expect(vm.toDisplayString(try vm.evaluate("take()")) == "1|old")
            // The promises after the error stay in the list.
            _ = try vm.evaluate("fail('a'); fail('stop'); fail('b'); setTimeout(function () { log.push('timer'); }, 1);")
            #expect(throws: LoggingHandler.Stop.self) { try loop.drain(on: vm) }
            #expect(handler.take() == "rejected a|rejected stop")
            try loop.drain(on: vm)
            #expect(vm.toDisplayString(try vm.evaluate("take()")) == "timer")
            handler.events = []
            // Without a handler, the first exception ends the loop, and rejections have no effect.
            _ = try vm.evaluate("fail('waits');")
            vm.uncaughtErrorHandler = nil
            _ = try vm.evaluate("fail(4); queueMicrotask(function () { throw new Error('out'); });")
            #expect(throws: VMError.self) { try loop.drain(on: vm) }
            try loop.drain(on: vm)
            #expect(handler.take() == "")
            #expect(vm.statePtr.pointee.rejectedCount == 0)
        }
    }

    @Test("rollbacks, forks, and snapshots keep the promises, and forget the rejections that wait for a report")
    func savedState() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            let handler = LoggingHandler()
            vm.uncaughtErrorHandler = handler
            _ = try vm.evaluate(Self.smallScript)
            vm.heap.gcStress = gcStress
            try vm.drainHostMicrotasks()
            #expect(handler.take() == "rejected old")
            _ = try vm.evaluate("var waiting = fail('waiting');")
            let checkpoint = try vm.checkpoint()
            let restored = try JSVM(snapshotData: try vm.serializeSnapshot())
            try vm.drainHostMicrotasks()
            #expect(handler.take() == "rejected waiting")
            try vm.rollback(to: checkpoint)
            for (label, other) in [("VM", vm), ("fork", try checkpoint.fork()), ("snapshot", restored)] {
                other.heap.gcStress = gcStress
                other.uncaughtErrorHandler = handler
                try other.drainHostMicrotasks()
                #expect(handler.take() == "", "\(label), GC stress: \(gcStress)")
                // The host got `open` before the copy, and it never got `waiting`.
                _ = try other.evaluate("use(open); use(waiting); fail(5); use(fail(6));")
                try other.drainHostMicrotasks()
                #expect(handler.take() == "handled|rejected 5", "\(label), GC stress: \(gcStress)")
                #expect(other.toDisplayString(try other.evaluate("take()")) == "old|waiting|6", "\(label), GC stress: \(gcStress)")
            }
        }
    }

    @Test("a handler that removes itself or rejects promises during a report")
    func changesDuringReport() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            _ = try vm.evaluate(Self.smallScript + "function many(n) { for (var i = 0; i < n; i++) fail(i); }")
            let handler = LoggingHandler()
            vm.heap.gcStress = gcStress
            for (label, change, events) in [
                ("removed", { $0.uncaughtErrorHandler = nil }, "rejected 0"),
                ("rejects", { if handler.events.count == 1 { _ = try $0.evaluate("many(600)") } }, (["0", "1", "2"] + (0..<600).map(String.init)).map { "rejected " + $0 }.joined(separator: "|")),
            ] as [(String, (JSVM) throws -> Void, String)] {
                vm.uncaughtErrorHandler = handler
                handler.onRejection = change
                _ = try vm.evaluate("many(3)")
                try vm.drainHostMicrotasks()
                #expect(handler.take() == events, "\(label), GC stress: \(gcStress)")
                #expect(vm.statePtr.pointee.rejectedCount == 0)
                handler.onRejection = { _ in }
                vm.uncaughtErrorHandler = handler
                _ = try vm.evaluate("fail(7)")
                try vm.drainHostMicrotasks()
                #expect(handler.take() == "rejected 7", "\(label), GC stress: \(gcStress)")
            }
        }
    }

    @Test("the handler adds no Swift calls for rejections that get a handler soon, and the list of rejected promises stays small")
    func swiftCallsOfRejections() throws {
        let vm = JSVM()
        let handler = LoggingHandler()
        vm.uncaughtErrorHandler = handler
        _ = try vm.evaluate(Self.smallScript + """
            var n = 0;
            function add() { n++; }
            async function awaited() { for (var i = 0; i < 2000; i++) { try { await fail(i); } catch (e) { n++; } } }
            function caught() { for (var i = 0; i < 300; i++) new Promise(function (r, j) { j(i); }).catch(add); }
            function settled() { for (var i = 0; i < 100; i++) Promise.allSettled([fail(1), fail(2)]).then(add); }
            awaited(); caught(); settled();
            """)
        try vm.drainHostMicrotasks()
        uncaughtOps = vm.statePtr.pointee.ops
        vm.statePtr.pointee.ops.callNativeId = { state, id, receiver, arguments, count, result in
            uncaughtSwiftCalls += 1
            return uncaughtOps.callNativeId(state, id, receiver, arguments, count, result)
        }
        vm.statePtr.pointee.ops.callNative = { state, callee, receiver, arguments, count, result in
            uncaughtSwiftCalls += 1
            return uncaughtOps.callNative(state, callee, receiver, arguments, count, result)
        }
        func calls(_ name: String, _ handler: LoggingHandler?) throws -> Int {
            vm.uncaughtErrorHandler = handler
            uncaughtSwiftCalls = 0
            _ = try vm.call(vm.getGlobal(name))
            try vm.drainHostMicrotasks()
            return uncaughtSwiftCalls
        }
        for name in ["awaited", "caught", "settled"] {
            let without = try calls(name, nil)
            let count = try calls(name, handler)
            #expect(count <= without + 20, "\(name): \(count) calls, and \(without) without a handler")
        }
        #expect(handler.take() == "rejected old")
        #expect(vm.toDisplayString(vm.getGlobal("n")) == "7200")
        #expect(vm.statePtr.pointee.rejectedCap <= 1024)
    }

    @Test("a listener that uses up the fuel ends the event loop")
    func fuel() throws {
        let (vm, loop) = try makeVM()
        _ = try vm.evaluate("process.on('unhandledRejection', function () { for (;;) {} }); Promise.reject(1);")
        vm.setFuelBudget(200_000)
        #expect(throws: VMError.self) { try loop.drain(on: vm) }
        vm.setFuelBudget(nil)
        try loop.drain(on: vm)
        #expect(vm.toDisplayString(try vm.evaluate("1 + 1")) == "2")
    }

    @Test("a worker of Node.js reports its errors to the parent")
    func workers() throws {
        let worker = """
            const { parentPort, workerData: mode } = require('worker_threads');
            if (mode === 'main') throw new TypeError('main');
            if (mode === 'timer') setTimeout(() => { throw new RangeError('timer'); }, 1);
            if (mode === 'rejected') Promise.reject(new Error('rejected'));
            if (mode === 'text') Promise.reject('text');
            if (mode === 'listener') { process.on('unhandledRejection', (e) => parentPort.postMessage('got ' + e)); Promise.reject(8); }
            if (mode === 'caught') Promise.reject(9).catch((e) => parentPort.postMessage('caught ' + e));
            """
        // The expected text comes from Node.js.
        let program = """
            import { Worker } from 'node:worker_threads';
            const run = (mode) => new Promise((resolve) => {
              const log = [mode], w = new Worker(CODE, { eval: true, workerData: mode });
              w.on('message', (m) => log.push(m)); w.on('error', (e) => log.push(e.name + ':' + e.message.slice(0, 12) + e.message.slice(-8)));
              w.on('exit', (c) => { log.push(c); resolve(log.join(' ')); });
            });
            globalThis.result = (await Promise.all(['main', 'timer', 'rejected', 'text', 'listener', 'caught'].map(run))).join('|');
            """
        for gcStress in [false, true] {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            let loop = try vm.installWebGlobals()
            try vm.installWebWorkers()
            try NodeBuiltins.install(on: vm)
            try vm.setProperty(.object(vm.globalObject), atomId: vm.internAtom("CODE"), value: try vm.allocString(worker))
            _ = try vm.evaluateModule(program)
            try loop.drain(on: vm)
            #expect(vm.toDisplayString(vm.getGlobal("result")) == #"""
                main TypeError:mainmain 1|timer RangeError:timertimer 1|rejected Error:rejectedrejected 1|text UnhandledPromiseRejection:This error o "text". 1|listener got 8 0|caught caught 9 0
                """#)
        }
    }
}
