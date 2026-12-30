import CChamoisABI
import Chamois
@_spi(ChamoisInternal) @testable import ChamoisVM
import Testing

// Promises that are rejected without a handler (`LLP 0007#promise-rejections`). The functions of the
// host log each event with the name of the promise, between the lines of the program.
private let rejectionScript = #"""
    var log = [], names = new Map(), count = 0;
    function L(x) { log.push(x); }
    function N(name, p) { names.set(p, name); return p; }
    function nameOf(p) { return names.get(p) || (names.set(p, "#" + ++count), names.get(p)); }
    function show(e) { return e instanceof Error ? e.name : String(e); }
    function onReject(p, reason) { L("reject " + nameOf(p) + " " + show(reason)); }
    function onHandle(p) { L("handle " + nameOf(p)); }
    function garbage(n) { var a = []; for (var i = 0; i < n; i++) a.push({ i: i, s: "g" + i }); return a.length; }
    function noop() {}
    function deferred() { var d = {}; d.p = new Promise(function (r, j) { d.res = r; d.rej = j; }); return d; }
    var tests = {
      // The promise has no name yet when `onReject` runs in the call that makes it.
      made: function () {
        Promise.reject(1);
        Promise.reject(2).catch(function (e) { L("caught " + e); });
        new Promise(function (r, j) { j(3); j(4); r(5); });
        new Promise(function () { throw new TypeError("six"); }).then(noop, function (e) { L("caught " + show(e)); });
        Promise.resolve(7); new Promise(function (r) { r(8); });
      },
      handledFirst: function () {
        var d = deferred(); N("d", d.p); d.p.catch(function (e) { L("caught " + e); }); d.rej(1); d.p.catch(noop); d.p.then(noop, noop);
        var e = deferred(); N("e", e.p); (async function () { try { await e.p; } catch (x) { L("await " + x); } })(); e.rej(2);
      },
      firstHandlerOnly: function () {
        var d = deferred(); N("d", d.p); d.rej(1); L("rejected");
        d.p.catch(noop); L("one"); d.p.catch(noop); d.p.then(noop, noop); d.p.finally(noop).catch(noop); L("end");
      },
      chain: function () {
        var d = deferred(), a = N("a", d.p.then(noop)), b = N("b", a.then(noop)), c = N("c", b.finally(noop));
        d.rej("x"); L("sync");
        Promise.resolve().then(noop).then(noop).then(noop).then(noop).then(noop).then(noop).then(noop).then(function () { L("late"); c.catch(function (e) { L("caught " + e); }); });
      },
      thrown: function () {
        N("t", Promise.resolve().then(function () { throw new RangeError("r"); }));
        N("u", Promise.resolve().then(function () { garbage(50); return Promise.reject("inner"); }));
        N("v", Promise.reject("w").finally(function () { garbage(50); }));
        N("w", Promise.reject("w").finally(function () { throw "f"; }));
      },
      async: function () {
        N("f", (async function () { throw 1; })());
        N("g", (async function () { await null; garbage(50); throw 2; })());
        N("h", (async function () { try { await Promise.reject(3); } catch (e) { L("caught " + e); } })());
        N("i", (async function () { return Promise.reject(4); })());
        N("j", (async function () { try { await (async function () { throw 5; })(); } finally { L("finally"); } })());
        N("k", (async function () { var p = Promise.reject(6); await null; try { await p; } catch (e) { L("caught " + e); } })());
      },
      adopt: function () {
        var r = N("r", Promise.reject("in"));
        N("o", new Promise(function (f) { f(r); }));
        N("q", Promise.resolve({ then: function (f, j) { j("thenable"); } }));
        var self = N("self", new Promise(function (f) { Promise.resolve().then(function () { f(self); }); }));
      },
      combinators: function () {
        N("all", Promise.all([N("a1", Promise.reject(1)), N("a2", Promise.reject(2)), 3]));
        N("race", Promise.race([N("r1", Promise.reject(1)), N("r2", Promise.reject(2))])).catch(noop);
        N("settled", Promise.allSettled([N("s1", Promise.reject(1))]));
        N("any", Promise.any([N("y1", Promise.reject(1)), N("y2", Promise.reject(2))]));
        N("anyOk", Promise.any([N("z1", Promise.reject(1)), 2]));
        N("empty", Promise.any([]));
      },
      combinatorsPending: function () {
        ["all", "allSettled", "any", "race"].forEach(function (k) {
          var a = deferred(), b = deferred(), c = deferred(); N(k + "A", a.p); N(k + "B", b.p); N(k + "C", c.p);
          N(k, Promise[k]([a.p, b.p, a.p, c.p])).catch(noop);
          N(k + "2", Promise[k]([b.p, 1, c.p]));
          N(k + "3", Promise[k](new Set([N(k + "R", Promise.reject("r")), a.p, c.p])));
          a.rej("a"); queueMicrotask(function () { b.rej("b"); queueMicrotask(function () { c.rej("c"); L("end " + k); }); });
        });
      },
      forOf: function () {
        N("loop", (async function () { for await (var x of [1, N("l1", Promise.reject("l"))]) L("item " + x); })());
        N("sync", (async function () { for await (var x of [Promise.resolve(1), 2]) L("item " + x); })());
      },
      generators: function () {
        async function* g() { try { yield 1; await N("ga", Promise.reject("g")); } finally { L("cleanup"); } }
        N("gen", (async function () { for await (var x of g()) L("g " + x); })());
        var it = g(); N("n1", it.next()); N("n2", it.throw("t")); N("n3", it.next());
        async function* bad() { throw "bad"; }
        N("b1", bad().next()); bad().next().catch(function (e) { L("caught " + e); });
        N("ret", g().return(N("rr", Promise.reject("ret"))));
      },
      subclass: function () {
        class P extends Promise {}
        N("p1", P.reject(1)); var p2 = N("p2", P.reject(2)); p2.x = 1; p2.catch(noop); L(p2 instanceof P);
        var p3 = N("p3", new P(function (r, j) { L("run"); j(3); })); N("p4", p3.then(noop));
      },
      withProperties: function () {
        var d = deferred(); N("d", d.p); d.p.extra = 1; d.rej("own"); d.p.other = 2; d.p.catch(noop); d.p.catch(noop);
        L(JSON.stringify(d.p) + Object.keys(d.p) + Object.getOwnPropertyNames(d.p) + Reflect.ownKeys(d.p).length);
        var e = deferred(); N("e", e.p); Object.freeze(e.p); e.rej("frozen"); L("rejected"); e.p.catch(function (x) { L("caught " + x); });
        var f = N("f", Promise.reject("sealed")); Object.freeze(f); f.catch(function (x) { L("caught " + x); });
      },
      old: function () {
        var list = []; for (var i = 0; i < 40; i++) list.push(N("p" + i, deferred().p)); 
        var ds = []; for (var i = 0; i < 20; i++) { var d = deferred(); N("o" + i, d.p); ds.push(d); }
        garbage(3000);
        for (var i = 0; i < 20; i++) ds[i].rej({ toString: function () { return "young"; } });
        garbage(3000);
        for (var i = 0; i < 20; i += 2) ds[i].p.catch(function (e) { if (String(e) !== "young") L("wrong"); });
      },
      nested: function () {
        // The functions of the host use promises too.
        var depth = 0, saved = onReject;
        onReject = function (p, reason) { saved(p, reason); garbage(30); if (depth++ < 2) { Promise.reject("nested " + depth); p.catch(function (e) { L("caught " + e); }); } };
        Promise.reject("outer"); onReject = saved; L("depth " + depth);
      },
      throwing: function () {
        var savedReject = onReject, savedHandle = onHandle;
        onReject = function (p, reason) { savedReject(p, reason); throw new Error("ignored"); };
        onHandle = function (p) { savedHandle(p); null.x; };
        var p = N("p", Promise.reject(1)); p.catch(function (e) { L("caught " + e); });
        (async function () { try { await Promise.reject(2); } catch (e) { L("caught " + e); } })();
        try { new Promise(function () { throw 3; }); L("fine"); } catch (e) { L("wrong " + e); }
        onReject = savedReject; onHandle = savedHandle;
      },
      loop: function () {
        var handled = 0, rejected = 0, savedReject = onReject, savedHandle = onHandle;
        onReject = function () { rejected++; }; onHandle = function () { handled++; };
        for (var i = 0; i < 400; i++) { var p = Promise.reject(i); if (i % 2) p.catch(noop); if (i % 4 === 1) p.catch(noop); }
        var run = (async function () {
          var sum = 0;
          for (var i = 0; i < 400; i++) try { await Promise.reject(i); } catch (e) { sum += e; }
          for (var i = 0; i < 400; i++) try { await (async function () { throw i; })(); } catch (e) { sum += e; }
          for (var i = 0; i < 400; i++) await Promise.resolve(i).then(function (v) { if (v % 3 === 0) throw v; return 0; }).catch(function (v) { sum += v; });
          return sum;
        })();
        run.then(function (sum) { L("sum " + sum + " rejected " + rejected + " handled " + handled); onReject = savedReject; onHandle = savedHandle; });
      }
    };
    var result = "";
    async function main() {
      for (var round = 0; round < 3; round++) {
        for (var name of Object.keys(tests)) {
          log = []; names.clear(); count = 0;
          tests[name]();
          for (var i = 0; i < (name === "loop" ? 6000 : 40); i++) await null;
          var line = name + ": " + log.join("|") + "\n";
          if (round === 0) result += line; else if (!result.includes(line)) result += "round " + round + " " + line;
        }
      }
    }
    function start() { main(); }
    """#

private let rejectionExpected = #"""
    made: reject #1 1|reject #2 2|handle #2|reject #3 3|reject #4 TypeError|handle #4|caught 2|caught TypeError
    handledFirst: caught 1|await 2
    firstHandlerOnly: reject d 1|rejected|handle d|one|end|reject #1 1|handle #1
    chain: sync|reject #1 x|handle #1|reject c x|late|handle c|caught x
    thrown: reject #1 w|handle #1|reject #2 w|handle #2|reject t RangeError|reject #3 inner|reject w f|handle #3|reject #4 w|handle #4|reject u inner|reject v w
    async: reject #1 1|reject #2 3|handle #2|reject #3 4|reject #4 5|handle #4|reject #5 6|reject g 2|caught 3|handle #3|finally|reject j 5|handle #5|reject i 4|caught 6
    adopt: reject #1 in|handle r|reject q thenable|reject self TypeError|reject o in
    combinators: reject #1 1|reject #2 2|handle a1|handle a2|reject #3 1|reject #4 2|handle r1|handle r2|reject #5 1|handle s1|reject #6 1|reject #7 2|handle y1|handle y2|reject #8 1|handle z1|reject #9 AggregateError|reject all 1|reject any AggregateError
    combinatorsPending: reject #1 r|handle allR|reject #2 r|handle allSettledR|reject #3 r|handle anyR|reject #4 r|handle raceR|reject all3 r|reject race3 r|reject all2 b|end all|end allSettled|end any|end race|reject any3 AggregateError
    forOf: reject #1 l|item 1|handle l1|item 1|reject loop l|item 2
    generators: reject #1 bad|reject #2 bad|handle #2|reject #3 ret|handle rr|cleanup|reject n2 t|caught bad|reject ret ret|g 1|reject #4 g|handle ga|cleanup|reject gen g
    subclass: reject #1 1|reject #2 2|handle p2|true|run|reject #3 3|handle p3|reject p4 3
    withProperties: reject d own|handle d|{"extra":1,"other":2}extra,otherextra,other2|reject e frozen|rejected|handle e|reject #1 sealed|handle f|caught frozen|caught sealed
    old: reject o0 young|reject o1 young|reject o2 young|reject o3 young|reject o4 young|reject o5 young|reject o6 young|reject o7 young|reject o8 young|reject o9 young|reject o10 young|reject o11 young|reject o12 young|reject o13 young|reject o14 young|reject o15 young|reject o16 young|reject o17 young|reject o18 young|reject o19 young|handle o0|handle o2|handle o4|handle o6|handle o8|handle o10|handle o12|handle o14|handle o16|handle o18
    nested: reject #1 outer|reject #2 nested 1|reject #3 nested 2|handle #2|handle #1|depth 3|caught nested 1|caught outer
    throwing: reject #1 1|handle p|reject #2 2|handle #2|reject #3 3|fine|caught 1|caught 2
    loop: sum 186333 rejected 1200 handled 1000

    """#

private nonisolated(unsafe) var rejectionOps = ChSlowOps()
private nonisolated(unsafe) var rejectionSwiftCalls = 0

private func install(_ vm: JSVM) throws {
    let mark = vm.pushTempRoot(try vm.evaluate("(function (p, reason) { onReject(p, reason); })"))
    defer { vm.popTempRoots(to: mark) }
    let onHandle = try vm.evaluate("(function (p) { onHandle(p); })")
    try vm.setPromiseRejectionHooks(onReject: vm.tempRoot(at: mark), onHandle: onHandle)
}

@Suite("Promise rejections without a handler")
struct PromiseRejectionTests {
    @Test("the host gets the same events as in Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)", arguments: ["interpreter", "mapped image", "JIT", "AOT"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(rejectionScript, moduleName: "rejections.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "rejections.js")
                : try vm.loadModule(bytecode, sourceURL: "rejections.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            _ = try vm.run(loaded)
            try install(vm)
            _ = try vm.evaluate("start()")
            #expect(try vm.drainMicrotasks())
            let difference = textDifference(vm.readString(try vm.evaluate("result")) ?? "", rejectionExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress): \(difference ?? "")")
        }
    }

    private static let smallScript = """
        var log = [], open = Promise.reject("before");
        function onReject(p, reason) { log.push("reject " + reason); }
        function onHandle(p) { log.push("handle " + (p === open)); }
        function take() { var s = log.join("|"); log = []; return s; }
        """

    private func take(_ vm: JSVM) throws -> String? {
        #expect(try vm.drainMicrotasks())
        return vm.readString(try vm.evaluate("take()"))
    }

    @Test("checkpoints, forks, and snapshots keep the functions and the promises without a handler")
    func savedState() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            _ = try vm.evaluate(Self.smallScript)
            vm.heap.gcStress = gcStress
            let withoutHooks = try vm.checkpoint()
            try install(vm)
            // The tracker does not know the promises from the time before it.
            _ = try vm.evaluate("open.catch(function () {}); open = Promise.reject('after');")
            #expect(try take(vm) == "reject after")
            let checkpoint = try vm.checkpoint()
            let restored = try JSVM(snapshotData: try vm.serializeSnapshot())
            for (label, other) in [("VM", vm), ("fork", try checkpoint.fork()), ("snapshot", restored)] {
                other.heap.gcStress = gcStress
                _ = try other.evaluate("open.catch(function () {}); open.catch(function () {}); Promise.reject(2); (async function () { throw 3; })();")
                #expect(try take(other) == "handle true|reject 2|reject 3", "\(label), GC stress: \(gcStress)")
            }
            try vm.rollback(to: checkpoint)
            _ = try vm.evaluate("open.then(function () {}); Promise.reject(4)")
            #expect(try take(vm) == "handle true|reject 4|reject after")
            try vm.rollback(to: withoutHooks)
            #expect(vm.statePtr.pointee.promiseRejectionHooks == 0)
            _ = try vm.evaluate("open.catch(function () {}); Promise.reject(5)")
            #expect(try take(vm) == "")
        }
    }

    @Test("other realms, functions that are removed, and promises that the host makes")
    func hosts() throws {
        let vm = JSVM()
        _ = try vm.evaluate(Self.smallScript)
        try install(vm)
        let (realmId, otherGlobal) = try vm.createRealm()
        try vm.setProperty(.object(vm.globalObject), atomId: vm.internAtom("other"), value: otherGlobal)
        for _ in 0..<2 {
            _ = try vm.evaluate("open = other.Promise.reject('other'); (async function () { try { await open; } catch (e) { log.push('caught ' + e); } })();")
            #expect(try take(vm) == "reject other|handle true|caught other")
        }
        try vm.withRealm(realmId) { _ = try vm.evaluate("(async function () { throw 'realm'; })(); Promise.reject('caught').catch(function () {});") }
        #expect(try take(vm) == "reject realm|reject caught|handle false")

        let promise = try vm.createIntrinsicPromise()
        let root = vm.pinRoot(promise)
        try vm.settleIntrinsicPromise(promise, fulfilled: false, value: .number(7))
        #expect(try take(vm) == "reject 7")
        try vm.performPromiseThen(vm.getRoot(root))
        #expect(try take(vm) == "handle false|reject 7")
        vm.unpinRoot(root)

        try vm.setPromiseRejectionHooks(onReject: .undefined, onHandle: .undefined)
        _ = try vm.evaluate("open = Promise.reject(1); open.catch(function () {}); (async function () { throw 2; })();")
        #expect(try take(vm) == "")
        try install(vm)
        _ = try vm.evaluate("open = Promise.reject(1);")
        #expect(try take(vm) == "reject 1")
    }

    @Test("a function of the host that uses up the fuel stops the program")
    func fuel() throws {
        let vm = JSVM()
        _ = try vm.evaluate(Self.smallScript)
        try install(vm)
        vm.setFuelBudget(200_000)
        #expect(throws: VMError.self) { _ = try vm.evaluate("onReject = function () { for (;;) {} }; try { Promise.reject(1); } catch (e) { log.push('wrong'); }") }
        vm.setFuelBudget(nil)
        _ = try vm.evaluate("onReject = function (p, reason) { log.push('reject ' + reason); }; Promise.reject(2)")
        #expect(try take(vm) == "reject 2")
    }

    @Test("only rejections without a handler call Swift, and only when the host has functions")
    func swiftCallsOfRejections() throws {
        let vm = JSVM()
        let loaded = try vm.loadModule(try JSCompiler.compile("""
            var n = 0, events = 0, start = Promise.resolve();
            function onReject() { events++; }
            function onHandle() { events++; }
            function add() { n++; }
            function fulfilled() { for (var i = 0; i < 300; i++) Promise.resolve(i).then(add); }
            function handled() { for (var i = 0; i < 300; i++) start.then(function () { throw 1; }).catch(add); }
            function unhandled() { for (var i = 0; i < 300; i++) new Promise(function (r, j) { j(i); }).catch(add); }
            for (var i = 0; i < 3; i++) { fulfilled(); handled(); unhandled(); }
            """, moduleName: "calls.js"), sourceURL: "calls.js")
        _ = try vm.run(loaded)
        #expect(try vm.drainMicrotasks())
        rejectionOps = vm.statePtr.pointee.ops
        vm.statePtr.pointee.ops.callNativeId = { state, id, receiver, arguments, count, result in
            rejectionSwiftCalls += 1
            return rejectionOps.callNativeId(state, id, receiver, arguments, count, result)
        }
        vm.statePtr.pointee.ops.callNative = { state, callee, receiver, arguments, count, result in
            rejectionSwiftCalls += 1
            return rejectionOps.callNative(state, callee, receiver, arguments, count, result)
        }
        func calls(_ name: String) throws -> Int {
            rejectionSwiftCalls = 0
            _ = try vm.call(vm.getGlobal(name))
            #expect(try vm.drainMicrotasks())
            return rejectionSwiftCalls
        }
        for name in ["fulfilled", "handled", "unhandled"] {
            let count = try calls(name)
            #expect(count < 20, "\(name) without functions: \(count) calls")
        }
        try install(vm)
        for name in ["fulfilled", "handled"] {
            let count = try calls(name)
            #expect(count < 20, "\(name) with functions: \(count) calls")
        }
        #expect(try vm.evaluate("events").asNumber == 0)
        #expect(try calls("unhandled") >= 600)
        #expect(try vm.evaluate("events").asNumber == 600)
    }
}
