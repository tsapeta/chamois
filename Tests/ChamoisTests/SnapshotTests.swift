import CChamoisABI
import Chamois
import Dispatch
import Foundation
import Testing

@Suite("VM Checkpoint, Rollback, and Fork Tests")
struct SnapshotTests {
    @Test("checkpoint and repeated rollback unwind globals, closures, shapes, JSON, and prototypes")
    func checkpointAndRepeatedRollback() throws {
        let vm = JSVM()
        try vm.evaluate("""
            let counter = 10;
            const cfg = { mode: "safe", nested: { score: 42 } };
            function bump(n) { counter += n; return counter; }
            const makeAdder = (k) => (x) => { k += x; return k; };
            const add1 = makeAdder(100);
            JSON.stringify(cfg);
            """)

        let cp = try vm.checkpoint()
        #expect(cp.heapUsedBytes > 0)

        for round in 1...4 {
            // Mutate globals, lexical bindings, closures, shapes, JSON caches, and Array.prototype.
            try vm.evaluate("""
                counter = 9999;
                cfg.mode = "corrupted_\(round)";
                cfg.extraProp_\(round) = [1, 2, 3];
                cfg.nested.score = -1;
                add1(500);
                Array.prototype.polluted_\(round) = 123;
                globalThis.leaked_\(round) = { a: 1, b: 2 };
                JSON.stringify(cfg);
                """)
            #expect(try vm.evaluate("counter").asNumber == 9999)
            #expect(vm.readString(try vm.evaluate("cfg.mode")) == "corrupted_\(round)")

            try vm.rollback(to: cp)

            #expect(try vm.evaluate("counter").asNumber == 10)
            #expect(vm.readString(try vm.evaluate("cfg.mode")) == "safe")
            #expect(try vm.evaluate("cfg.nested.score").asNumber == 42)
            #expect(try vm.evaluate("Object.keys(cfg).join(',')").isString)
            #expect(vm.readString(try vm.evaluate("Object.keys(cfg).join(',')")) == "mode,nested")
            #expect(try vm.evaluate("bump(5)").asNumber == 15)
            #expect(try vm.evaluate("add1(7)").asNumber == 107)
            #expect(vm.readString(try vm.evaluate("typeof Array.prototype.polluted_\(round)")) == "undefined")
            #expect(vm.readString(try vm.evaluate("typeof globalThis.leaked_\(round)")) == "undefined")
            #expect(vm.readString(try vm.evaluate("JSON.stringify(cfg)")) == "{\"mode\":\"safe\",\"nested\":{\"score\":42}}")

            // Rewind again so the next round sees the exact initial state.
            try vm.rollback(to: cp)
        }
    }

    @Test("rollback recovers atomically after outOfFuel, outOfMemory, and uncaught JS exceptions")
    func transactionalRecoveryAfterErrors() throws {
        let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 512 * 1024)
        try vm.evaluate("""
            let ledger = { balance: 1000, ops: ["init"] };
            function debit(amt, label) {
                ledger.balance -= amt;
                ledger.ops.push(label);
            }
            """)
        let cp = try vm.checkpoint()

        // 1. Out of fuel during infinite loop after partial mutation
        vm.setFuelBudget(50_000)
        var hitFuel = false
        do {
            try vm.evaluate("""
                debit(900, "runaway");
                while (true) {}
                """)
        } catch VMError.outOfFuel {
            hitFuel = true
        }
        #expect(hitFuel)
        try vm.rollback(to: cp)
        #expect(try vm.evaluate("ledger.balance").asNumber == 1000)
        #expect(try vm.evaluate("ledger.ops.length").asNumber == 1)

        // 2. Out of memory (cage poisoning) after partial mutation
        var hitOOM = false
        do {
            try vm.evaluate("""
                debit(500, "oom");
                const junk = [];
                for (let i = 0; i < 1000000; i++) {
                    junk.push({ a: i, b: i + 1, c: "payload_" + i });
                }
                """)
        } catch VMError.outOfMemory {
            hitOOM = true
        } catch HeapError.outOfMemory {
            hitOOM = true
        }
        #expect(hitOOM)
        #expect(vm.heap.isPoisoned)

        // Rollback heals the poisoned cage and restores exact pre-OOM state.
        try vm.rollback(to: cp)
        #expect(!vm.heap.isPoisoned)
        #expect(try vm.evaluate("ledger.balance").asNumber == 1000)
        #expect(vm.readString(try vm.evaluate("ledger.ops.join(',')")) == "init")

        // 3. Uncaught JS exception after partial mutation
        var hitThrow = false
        do {
            try vm.evaluate("""
                debit(250, "throw");
                throw new Error("boom");
                """)
        } catch VMError.jsException {
            hitThrow = true
        }
        #expect(hitThrow)
        try vm.rollback(to: cp)
        #expect(try vm.evaluate("ledger.balance").asNumber == 1000)
        try vm.evaluate("debit(100, 'ok')")
        #expect(try vm.evaluate("ledger.balance").asNumber == 900)
    }

    @Test("collections, ArrayBuffer, SharedArrayBuffer, Symbol, RegExp, Date, Intl, and bind stay isolated across rollback and fork")
    func richTypesIsolationAcrossRollbackAndFork() throws {
        let vm = JSVM()
        try vm.evaluate("""
            const keyObj = { id: 7 };
            const map = new Map([["a", 1], [keyObj, 99]]);
            const set = new Set(["x", keyObj]);
            const wm = new WeakMap([[keyObj, "secret"]]);
            const ab = new ArrayBuffer(16);
            const u8 = new Uint8Array(ab);
            u8[0] = 11; u8[1] = 22;
            const bigAb = new ArrayBuffer(1024);
            const bigU8 = new Uint8Array(bigAb);
            bigU8[0] = 33; bigU8[1023] = 44;
            const sab = new SharedArrayBuffer(8);
            const s32 = new Int32Array(sab);
            s32[0] = 5;
            const sym = Symbol.for("shared.key");
            const objWithSym = { [sym]: "hello" };
            const re = /foo(\\d+)/g;
            const dt = new Date(Date.UTC(2026, 0, 15, 12, 0, 0));
            const nf = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" });
            function greet(prefix, name) { return prefix + ":" + name; }
            const hi = greet.bind(null, "hi");
            """)

        let cp = try vm.checkpoint()

        // Fork two independent sandboxes from the same checkpoint.
        let forkA = try cp.fork()
        let forkB = try cp.fork()

        // Mutate forkA heavily (including forcing major GC).
        try forkA.evaluate("""
            map.set("a", 100);
            map.set("onlyA", 1);
            set.add("onlyA");
            wm.set(keyObj, "mutatedA");
            u8[0] = 77;
            bigU8[0] = 88; bigU8[1023] = 99;
            s32[0] = 42;
            objWithSym[Symbol.for("shared.key")] = "forkA";
            re.exec("foo123 foo456");
            dt.setUTCFullYear(2030);
            """)
        try forkA.collectMajorGC()

        // forkB and parent vm must NOT see any non-SAB mutation from forkA.
        #expect(try forkB.evaluate("map.get('a')").asNumber == 1)
        #expect(try forkB.evaluate("map.get(keyObj)").asNumber == 99)
        #expect(try forkB.evaluate("map.has('onlyA')").asBool == false)
        #expect(try forkB.evaluate("set.has(keyObj)").asBool == true)
        #expect(try forkB.evaluate("set.has('onlyA')").asBool == false)
        #expect(forkB.readString(try forkB.evaluate("wm.get(keyObj)")) == "secret")
        #expect(try forkB.evaluate("u8[0]").asNumber == 11)
        #expect(try forkB.evaluate("u8[1]").asNumber == 22)
        #expect(try forkB.evaluate("bigU8[0]").asNumber == 33)
        #expect(try forkB.evaluate("bigU8[1023]").asNumber == 44)
        // SharedArrayBuffer intentionally shares backing memory across forks.
        #expect(try forkB.evaluate("s32[0]").asNumber == 42)
        #expect(forkB.readString(try forkB.evaluate("objWithSym[Symbol.for('shared.key')]")) == "hello")
        #expect(try forkB.evaluate("re.lastIndex").asNumber == 0)
        #expect(forkB.readString(try forkB.evaluate("re.exec('foo99')[1]")) == "99")
        #expect(try forkB.evaluate("dt.getUTCFullYear()").asNumber == 2026)
        #expect(forkB.readString(try forkB.evaluate("nf.format(1234.5)")) == "$1,234.50")
        #expect(forkB.readString(try forkB.evaluate("hi('chamois')")) == "hi:chamois")

        // Verify rollback on forkA restores forkA's own Map, Set, ArrayBuffer, RegExp, Date, Symbol.
        // (forkA is a separate VM, so rolling back the original vm tests same-VM rollback.)
        try vm.evaluate("""
            map.set("a", 555);
            set.clear();
            u8[0] = 250;
            bigU8[0] = 251;
            re.exec("foo1");
            """)
        try vm.rollback(to: cp)
        #expect(try vm.evaluate("map.get('a')").asNumber == 1)
        #expect(try vm.evaluate("map.get(keyObj)").asNumber == 99)
        #expect(try vm.evaluate("set.size").asNumber == 2)
        #expect(try vm.evaluate("u8[0]").asNumber == 11)
        #expect(try vm.evaluate("bigU8[0]").asNumber == 33)
        #expect(try vm.evaluate("bigU8[1023]").asNumber == 44)
        #expect(try vm.evaluate("re.lastIndex").asNumber == 0)
    }

    @Test("large heap (> 512 KiB CoW remap) survives checkpoint deallocation and major GC")
    func largeHeapCoWRemapAndCheckpointDealloc() throws {
        var forkedVM: JSVM? = nil
        do {
            let parent = JSVM(nurseryBytes: 512 * 1024, oldSemiSpaceBytes: 4 * 1024 * 1024)
            try parent.evaluate("""
                const records = [];
                for (let i = 0; i < 8000; i++) {
                    records.push({ id: i, tag: "item_" + i, score: i * 3 });
                }
                function totalScore() {
                    let s = 0;
                    for (let i = 0; i < records.length; i++) s += records[i].score;
                    return s;
                }
                """)
            let cp = try parent.checkpoint()
            #expect(cp.heapUsedBytes > 512 * 1024)
            forkedVM = try cp.fork()
            // Mutate parent before parent and cp both go out of scope.
            try parent.evaluate("records[0].score = -999999; records.length = 1;")
        }

        // Both parent and VMCheckpoint are now deallocated; CoW pages in forkedVM must remain valid.
        let child = try #require(forkedVM)
        #expect(try child.evaluate("records.length").asNumber == 8000)
        #expect(try child.evaluate("totalScore()").asNumber == Double(7999 * 8000 / 2 * 3))

        // Trigger major GC and mutations on child.
        child.heap.gcStress = false
        try child.evaluate("records[100].score += 10; records.push({ id: 8000, tag: 'new', score: 1 });")
        try child.collectMajorGC()
        #expect(try child.evaluate("records.length").asNumber == 8001)
        #expect(try child.evaluate("records[100].score").asNumber == 310)
    }

    @Test("parallel multi-threaded forks from a single shared VMCheckpoint and LockedJSVM")
    func parallelMultiThreadedForks() throws {
        let locked = LockedJSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 2 * 1024 * 1024)
        _ = try locked.withVM { vm in
            try vm.evaluate("""
                function fib(n) {
                    let a = 0, b = 1;
                    for (let i = 0; i < n; i++) { const t = a + b; a = b; b = t; }
                    return a;
                }
                const sharedBase = { multiplier: 3 };
                """)
        }
        let template = try locked.checkpoint()

        let workerCount = 8
        let results = ChamoisLock<[Int]>(initialState: [Int](repeating: -1, count: workerCount))
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "chamois.snapshot.parallel", attributes: .concurrent)

        for idx in 0..<workerCount {
            group.enter()
            queue.async {
                defer { group.leave() }
                do {
                    let worker = try template.fork(configuration: JSVMConfiguration(threadSafety: .unchecked))
                    try worker.evaluate("sharedBase.multiplier += \(idx);")
                    let res = try worker.evaluate("fib(10 + \(idx)) * sharedBase.multiplier").asNumber ?? -1
                    results.withLock { $0[idx] = Int(res) }
                } catch {
                    results.withLock { $0[idx] = -999 }
                }
            }
        }
        group.wait()

        let fibs = [55, 89, 144, 233, 377, 610, 987, 1597]
        let observed = results.withLock { $0 }
        for idx in 0..<workerCount {
            #expect(observed[idx] == fibs[idx] * (3 + idx))
        }

        // LockedJSVM.fork() also returns an isolated LockedJSVM.
        let forkedLocked = try locked.fork()
        let check = try forkedLocked.withVM { vm in
            try vm.evaluate("sharedBase.multiplier").asNumber
        }
        #expect(check == 3)
    }

    @Test("C11 AOT (ubsan), .chbc v2 mapped bytecode, and gcStress work across rollback and fork")
    func aotMappedBytecodeAndGcStressParity() throws {
        let source = """
            let state = 1;
            function compute(n) {
                let acc = state;
                for (let i = 1; i <= n; i++) {
                    acc = (acc + i * 3) | 0;
                }
                return acc;
            }
            compute(20);
            """

        // 1. C11 AOT with UBSan across checkpoint, rollback, and fork
        let vm = JSVM()
        let (_, aotLib) = try vm.evaluateAOT(source, ubsan: true)
        _ = aotLib // keep dylib alive while forked VMs call AOT functions
        let cp = try vm.checkpoint()

        try vm.evaluate("state = 500;")
        #expect(try vm.evaluate("compute(20)").asNumber == 1130)
        try vm.rollback(to: cp)
        #expect(try vm.evaluate("compute(20)").asNumber == 631)

        let child = try cp.fork()
        child.heap.gcStress = true
        #expect(try child.evaluate("compute(20)").asNumber == 631)
        try child.evaluate("state = 10;")
        #expect(try child.evaluate("compute(20)").asNumber == 640)

        // 2. .chbc v2 zero-copy MappedBytecodeImage across checkpoint + fork
        let bc = try JSCompiler.compile(source, moduleName: "snap_mapped.js")
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("chamois-snap-\(UUID().uuidString).chbc")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try Data(bc.serialized()).write(to: tmpFile)
        let img = try MappedBytecodeImage(contentsOfFile: tmpFile.path)

        let mappedVM = JSVM()
        let loaded = try mappedVM.loadMappedModule(img, sourceURL: "snap_mapped.js")
        #expect(try mappedVM.run(loaded).asNumber == 631)
        let mappedCP = try mappedVM.checkpoint()
        let mappedFork = try mappedCP.fork()
        try mappedFork.evaluate("state = 2;")
        #expect(try mappedFork.evaluate("compute(20)").asNumber == 632)
        #expect(try mappedVM.evaluate("compute(20)").asNumber == 631)
    }

    @Test("timers stay isolated across forked VMs")
    func timersIsolationAcrossFork() throws {
        let vm = JSVM()
        try vm.installTimers()
        try vm.evaluate("""
            var fired = [];
            function scheduleTag(tag) {
                setTimeout(() => fired.push(tag), 1);
            }
            """)
        let cp = try vm.checkpoint()
        let forkA = try cp.fork()
        let forkB = try cp.fork()

        try forkA.evaluate("scheduleTag('A')")
        try forkB.evaluate("scheduleTag('B')")

        try forkA.drainEventLoop()
        try forkB.drainEventLoop()

        #expect(forkA.readString(try forkA.evaluate("fired.join(',')")) == "A")
        #expect(forkB.readString(try forkB.evaluate("fired.join(',')")) == "B")
        #expect(vm.readString(try vm.evaluate("fired.join(',')")) == "")
    }

    @Test("checkpoint and rollback reject active JS frames and mismatched vmId")
    func negativeGuards() throws {
        let vmA = JSVM()
        let vmB = JSVM()
        let cpA = try vmA.checkpoint()

        // Mismatched vmId rollback must fail cleanly.
        var mismatchRejected = false
        do {
            try vmB.rollback(to: cpA)
        } catch VMError.runtimeError {
            mismatchRejected = true
        }
        #expect(mismatchRejected)

        // Calling checkpoint from inside active JS frame must fail cleanly.
        let tryCheckpointFn = try vmA.registerNativeFunction({ vm, _, _ in
            _ = try vm.checkpoint()
            return .true
        }, name: "tryCheckpoint", length: 0)
        try vmA.setGlobal("tryCheckpoint", tryCheckpointFn)

        var activeFrameRejected = false
        do {
            _ = try vmA.evaluate("tryCheckpoint()")
        } catch VMError.runtimeError {
            activeFrameRejected = true
        } catch VMError.jsException {
            activeFrameRejected = true
        }
        #expect(activeFrameRejected)
    }

    @Test("Swift ergonomic helpers: evaluate(as:), callFunction, setGlobal(value:), withTransaction, and JSValue.description")
    func swiftErgonomicHelpers() throws {
        let vm = JSVM()
        #expect(String(describing: JSValue.number(42)) == "42")
        #expect(String(describing: JSValue.number(-0.0)) == "-0")
        #expect(String(describing: JSValue.true) == "true")
        #expect(String(describing: JSValue.null) == "null")
        #expect(String(describing: JSValue.undefined) == "undefined")

        try vm.setGlobal("multiplier", value: 3)
        let doubled: Int = try vm.evaluate(
            "const base: number = 14; base * multiplier",
            as: Int.self,
            language: .typeScript
        )
        #expect(doubled == 42)

        try vm.evaluate("""
            let state = "clean";
            function greet(who: string, count: number): string {
                return `${who}:${count}:${state}`;
            }
            """, language: .typeScript)
        let greeting: String = try vm.callFunction("greet", args: ["chamois", 7])
        #expect(greeting == "chamois:7:clean")

        // withTransaction rolls back automatically on fuel exhaustion or throw
        var failed = false
        do {
            let _: Int = try vm.withTransaction { tx in
                tx.setFuelBudget(20_000)
                return try tx.evaluate("state = 'dirty'; while (true) {} 1", as: Int.self)
            }
        } catch VMError.outOfFuel {
            failed = true
        }
        #expect(failed)
        let afterRollback: String = try vm.evaluate("state")
        #expect(afterRollback == "clean")
    }
}
