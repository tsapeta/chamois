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
        // A fixed-size old generation, so that the test reaches the out-of-memory state fast.
        let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 512 * 1024, maxOldSemiSpaceBytes: 512 * 1024)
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

    @Test("disk .chsnap v1 full round-trip (CoW mmap, Data, external .chbc relocations, collections, buffers, Intl, WebGlobals, HostBinder, gcStress, AOT UBSan)")
    func diskSnapshotFullRoundTripAndGCStress() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("chamois_chsnap_\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let bigLiteral = String(repeating: "CHAMOIS_LONG_STR_", count: 400) // 6,800 bytes > 4 KiB
        let src = """
        const bigStr = "\(bigLiteral)";
        let secret = 100;
        function makeCounter(start) {
            let n = start;
            return (d) => { n += d; return n + secret; };
        }
        var counter = makeCounter(7);
        var keyObj = { tag: "obj-key" };
        var myMap = new Map([["a", 11], [keyObj, 99]]);
        var mySet = new Set(["x", keyObj, 42]);
        var myWM = new WeakMap();
        myWM.set(keyObj, "weak-secret");
        var myWS = new WeakSet();
        myWS.add(keyObj);
        var myWR = new WeakRef(keyObj);

        var inlineBuf = new ArrayBuffer(16);
        var inlineView = new Uint8Array(inlineBuf);
        for (let i = 0; i < 16; i++) inlineView[i] = i * 3;

        var extBuf = new ArrayBuffer(16384);
        var extView = new Float64Array(extBuf);
        extView[0] = 3.25;
        extView[2047] = -7.5;

        var sym = Symbol.for("chamois.disk.sym");
        var rx = /chamois-(\\d+)/gi;
        var dt = new Date(Date.UTC(2026, 5, 15, 12, 30, 0));
        var nf = new Intl.NumberFormat("en-US", { minimumFractionDigits: 2 });
        function addBase(a, b) { return this.base + a + b; }
        var boundAdd = addBase.bind({ base: 1000 }, 20);
        var te = new TextEncoder();
        var timerLog = [];
        function scheduleCheck(v) { setTimeout(() => timerLog.push(v), 1); }

        function snapshotReport(delta) {
            const c = counter(delta);
            const m1 = rx.exec("prefix chamois-777 suffix");
            rx.lastIndex = 0;
            const hostRes = hostDouble(21);
            const encLen = te.encode("hello").length;
            return [
                c,
                myMap.get("a"),
                myMap.get(keyObj),
                mySet.has(keyObj),
                myWM.get(keyObj),
                myWS.has(keyObj),
                myWR.deref() === keyObj,
                inlineView[5],
                extView[0],
                extView[2047],
                Symbol.keyFor(sym),
                m1 ? m1[1] : "none",
                dt.getUTCFullYear(),
                nf.format(1234.5),
                boundAdd(5),
                bigStr.length,
                bigStr.slice(0, 17),
                hostRes,
                encLen
            ].join("|");
        }
        """

        // Compile to .chbc v2 so we exercise MappedBytecodeImage + large CH_CELL_STRING_EXT relocation too
        let bc = try JSCompiler.compile(src, moduleName: "snap_full.js")
        let chbcURL = tmpDir.appendingPathComponent("snap_full.chbc")
        try Data(bc.serialized()).write(to: chbcURL)
        let img = try MappedBytecodeImage(contentsOfFile: chbcURL.path)

        let vm = JSVM(nurseryBytes: 512 * 1024, oldSemiSpaceBytes: 16 * 1024 * 1024)
        _ = try vm.installWebGlobals()
        let hostDoubleFn = try vm.registerNativeFunction({ _, _, args in
            let n = args.first?.asNumber ?? 0
            return .number(n * 2)
        }, name: "hostDouble", length: 1, snapshotKey: "test.hostDouble")
        try vm.setGlobal("hostDouble", hostDoubleFn)

        try vm.withBoundary {
            let loaded = try vm.loadMappedModule(img, sourceURL: "snap_full.js")
            _ = try vm.run(loaded)
        }

        let binder = DictionarySnapshotHostBinder(functions: [
            "test.hostDouble": { _, _, args in
                let n = args.first?.asNumber ?? 0
                return .number(n * 2)
            }
        ])

        // 1. Self-contained snapshot (embedded .chbc + default 4 KiB inline threshold -> 6.8 KiB string relocated!)
        let snapEmbeddedURL = tmpDir.appendingPathComponent("embedded.chsnap")
        try vm.saveSnapshot(to: snapEmbeddedURL, options: SnapshotSaveOptions(
            inlineExternalStringsUpToBytes: 4096,
            embedMappedBytecode: true
        ))

        let hdr = try JSVM.inspectSnapshot(at: snapEmbeddedURL)
        #expect(hdr.formatVersion == 1)
        #expect(hdr.abiFingerprint == JSVM.snapshotABIFingerprint)
        #expect(hdr.cageImageFileOffset % UInt64(hdr.pageSize) == 0)
        #expect(hdr.webGlobalsInstalled == true)
        #expect(hdr.hasEmbeddedBytecode == true)
        #expect(hdr.oldUsedBytes > 0)

        let expected1 = "110|11|99|true|weak-secret|true|true|15|3.25|-7.5|chamois.disk.sym|777|2026|1,234.50|1025|6800|CHAMOIS_LONG_STR_|42|5"
        let expected2 = "114|11|99|true|weak-secret|true|true|15|3.25|-7.5|chamois.disk.sym|777|2026|1,234.50|1025|6800|CHAMOIS_LONG_STR_|42|5"

        // Restore via CoW mmap from disk file, enable gcStress, mutate, major GC, timers, and AOT UBSan
        let restoredA = try JSVM(
            snapshotURL: snapEmbeddedURL,
            options: SnapshotLoadOptions(verifyChecksum: true, hostBinder: binder)
        )
        restoredA.heap.gcStress = true
        #expect(restoredA.readString(try restoredA.evaluate("snapshotReport(3)")) == expected1)
        try restoredA.collectMajorGC()
        #expect(restoredA.readString(try restoredA.evaluate("snapshotReport(4)")) == expected2)
        try restoredA.evaluate("scheduleCheck('from-disk-snap')")
        try restoredA.drainEventLoop()
        #expect(restoredA.readString(try restoredA.evaluate("timerLog.join(',')")) == "from-disk-snap")

        // Verify C11 AOT with UBSan running on the restored snapshot VM
        let (aotRes, aotLib) = try restoredA.evaluateAOT(
            "function sumTo(n) { let s = 0; for (let i = 1; i <= n; i++) s += i; return s + counter(0); } sumTo(10);",
            ubsan: true
        )
        _ = aotLib
        #expect(aotRes.asNumber == 169) // 55 + 114

        // 2. External-linked .chbc snapshot (`embedMappedBytecode: false`, `inlineExternalStringsUpToBytes: 0`)
        let snapExtURL = tmpDir.appendingPathComponent("linked.chsnap")
        try vm.saveSnapshot(to: snapExtURL, options: SnapshotSaveOptions(
            inlineExternalStringsUpToBytes: 0,
            embedMappedBytecode: false
        ))
        // Re-map fresh copy of .chbc at a different address to simulate fresh process ASLR
        let img2 = try MappedBytecodeImage(contentsOfFile: chbcURL.path)
        let restoredB = try JSVM(
            snapshotURL: snapExtURL,
            options: SnapshotLoadOptions(verifyChecksum: true, mappedModules: [img2], hostBinder: binder)
        )
        #expect(restoredB.readString(try restoredB.evaluate("snapshotReport(3)")) == expected1)
        withExtendedLifetime(img2) {}

        // 3. In-memory Data restore (used by standalone embedded bundles)
        let snapData = try Data(contentsOf: snapEmbeddedURL)
        let restoredC = try JSVM(
            snapshotData: snapData,
            options: SnapshotLoadOptions(verifyChecksum: false, hostBinder: binder)
        )
        #expect(restoredC.readString(try restoredC.evaluate("snapshotReport(3)")) == expected1)
    }

    @Test("disk .chsnap rejects corruption, truncation, bad magic, ABI mismatch, missing bindings, and unserializable host objects")
    func diskSnapshotCorruptionAndRejectionGuards() throws {
        let vm = JSVM()
        try vm.evaluate("globalThis.v = 123;")
        let validData = try vm.serializeSnapshot()

        // 1. Corrupt byte -> checksumMismatch
        var badChecksum = validData
        badChecksum[validData.count - 1] ^= 0xFF
        #expect(throws: SnapshotError.self) {
            _ = try JSVM(snapshotData: badChecksum, options: SnapshotLoadOptions(verifyChecksum: true))
        }
        do {
            _ = try JSVM(snapshotData: badChecksum, options: SnapshotLoadOptions(verifyChecksum: true))
            Issue.record("expected checksumMismatch")
        } catch SnapshotError.checksumMismatch {
            // ok
        }

        // 2. Truncated buffer -> truncated
        let truncated = validData.prefix(64)
        do {
            _ = try JSVM(snapshotData: Data(truncated))
            Issue.record("expected truncated")
        } catch SnapshotError.truncated {
            // ok
        }

        // 3. Bad magic -> corruptHeader
        var badMagic = validData
        badMagic[0] = 0x00
        do {
            _ = try JSVM(snapshotData: badMagic)
            Issue.record("expected corruptHeader")
        } catch SnapshotError.corruptHeader {
            // ok
        }

        // 4. ABI mismatch -> abiMismatch
        var badABI = validData
        badABI[16] ^= 0x01
        do {
            _ = try JSVM(snapshotData: badABI, options: SnapshotLoadOptions(verifyChecksum: false))
            Issue.record("expected abiMismatch")
        } catch SnapshotError.abiMismatch {
            // ok
        }

        // 5. Missing host binding -> missingHostBinding
        let keyedVM = JSVM()
        let keyedFn = try keyedVM.registerNativeFunction({ _, _, _ in .number(1) }, name: "k", snapshotKey: "app.only")
        try keyedVM.setGlobal("k", keyedFn)
        let keyedData = try keyedVM.serializeSnapshot()
        do {
            _ = try JSVM(snapshotData: keyedData)
            Issue.record("expected missingHostBinding")
        } catch SnapshotError.missingHostBinding(let key) {
            #expect(key == "app.only")
        }

        // 6. Unkeyed live dynamic native function -> unsupportedDynamicNativeFunction
        let unkeyedVM = JSVM()
        let dynFn = try unkeyedVM.registerNativeFunction({ _, _, _ in .number(1) }, name: "unkeyedFn")
        try unkeyedVM.setGlobal("dyn", dynFn)
        do {
            _ = try unkeyedVM.serializeSnapshot()
            Issue.record("expected unsupportedDynamicNativeFunction")
        } catch SnapshotError.unsupportedDynamicNativeFunction(_, let name) {
            #expect(name == "unkeyedFn")
        }

        // 7. Live Swift HostObject -> unserializableHostCell
        final class DummyHostObj {}
        let hostVM = JSVM()
        let hostVal = try hostVM.allocHostObject(DummyHostObj(), shapeId: 0)
        try hostVM.setGlobal("hostObj", hostVal)
        do {
            _ = try hostVM.serializeSnapshot()
            Issue.record("expected unserializableHostCell")
        } catch SnapshotError.unserializableHostCell {
            // ok
        }

        // 8. Missing external .chbc mapped module -> missingMappedModule
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois_miss_\(UUID().uuidString).chbc")
        defer { try? fm.removeItem(at: tmp) }
        let bc = try JSCompiler.compile("globalThis.x = 9;", moduleName: "m.js")
        try Data(bc.serialized()).write(to: tmp)
        let img = try MappedBytecodeImage(contentsOfFile: tmp.path)
        let mVM = JSVM()
        try mVM.withBoundary {
            let loaded = try mVM.loadMappedModule(img, sourceURL: "m.js")
            _ = try mVM.run(loaded)
        }
        let extSnap = try mVM.serializeSnapshot(options: SnapshotSaveOptions(embedMappedBytecode: false))
        do {
            _ = try JSVM(snapshotData: extSnap)
            Issue.record("expected missingMappedModule")
        } catch SnapshotError.missingMappedModule(let hash, _) {
            #expect(hash == img.contentHash)
        }
    }

    @Test("cross-process CLI chamois snapshot, --snapshot, external .chbc, and standalone chamois build --snapshot")
    func diskSnapshotCLIAndStandaloneBuild() throws {
        let chamoisBin = try #require(ChamoisTests.builtChamoisCLIURL())
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois_cli_snap_\(UUID().uuidString)")
        let proj = tmp.appendingPathComponent("proj")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        func write(_ rel: String, _ content: String) throws -> URL {
            let url = proj.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ChamoisTests.writeTextFile(content, to: url)
            return url
        }

        // Multi-file TSX + node_modules + CJS + JSON app with build-time warmed Map
        _ = try write("node_modules/mini-ui/package.json", """
        { "name": "mini-ui", "type": "module", "exports": { ".": "./index.js", "./jsx-runtime": "./jsx-runtime.js" } }
        """)
        _ = try write("node_modules/mini-ui/jsx-runtime.js", """
        export function jsx(type, props) {
            return typeof type === 'function' ? type(props) : { type, props };
        }
        export const jsxs = jsx;
        export const Fragment = ({ children }) => children;
        """)
        _ = try write("node_modules/mini-ui/index.js", """
        export function render(node) {
            if (Array.isArray(node)) return node.map(render).join('');
            if (node == null) return '';
            if (typeof node !== 'object') return String(node);
            const ch = node.props && node.props.children !== undefined ? render(node.props.children) : '';
            return `<${node.type}>${ch}</${node.type}>`;
        }
        """)
        _ = try write("node_modules/cjs-kv/package.json", """
        { "name": "cjs-kv", "main": "./index.js" }
        """)
        _ = try write("node_modules/cjs-kv/index.js", """
        const lut = new Map();
        for (let i = 0; i < 200; i++) lut.set("k" + i, i * i);
        exports.lookup = (k) => lut.get(k);
        """)
        _ = try write("src/meta.json", #"{"app":"warm-cli"}"#)
        let appTSX = try write("src/app.tsx", """
        /** @jsxImportSource mini-ui */
        import { render } from "mini-ui";
        import { lookup } from "cjs-kv";
        import meta from "./meta.json";

        let bootRuns = 0;
        bootRuns += 1;
        globalThis.warmLookup = lookup;

        export function main(args: string[]) {
            const key = args[0] ?? "k12";
            const html = render(<p>{meta.app}:{bootRuns}:{key}={lookup(key)}:{args.length}</p>);
            console.log(html);
        }
        """)

        // 1. Cross-process `chamois snapshot` -> `chamois --snapshot` (Process A saves, Process B & C run under fresh ASLR)
        let snapFile = tmp.appendingPathComponent("app.chsnap")
        let saveRes = try ChamoisTests.runCLI(chamoisBin, arguments: ["snapshot", appTSX.path, "-o", snapFile.path], cwd: proj)
        #expect(saveRes.exitCode == 0, "stderr: \(saveRes.stderr)")

        let runSnapMain = try ChamoisTests.runCLI(chamoisBin, arguments: ["--snapshot", snapFile.path, "--", "k15", "extra"], cwd: tmp)
        #expect(runSnapMain.exitCode == 0, "stderr: \(runSnapMain.stderr)")
        #expect(runSnapMain.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "<p>warm-cli:1:k15=225:2</p>")

        let runSnapEval = try ChamoisTests.runCLI(
            chamoisBin,
            arguments: ["--snapshot", snapFile.path, "-e", "console.log('eval:' + warmLookup('k9'))"],
            cwd: tmp
        )
        #expect(runSnapEval.exitCode == 0, "stderr: \(runSnapEval.stderr)")
        #expect(runSnapEval.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "eval:81")

        // 2. Cross-process `.chbc` external-linked snapshot with 10 KiB external string relocation
        let bigStr = String(repeating: "EXT_RELOC_", count: 1024) // 10,240 bytes
        let extScript = try write("ext.js", """
        globalThis.bigPayload = "\(bigStr)";
        globalThis.checkBig = () => bigPayload.length + ":" + bigPayload.slice(-10);
        """)
        let chbcFile = tmp.appendingPathComponent("ext.chbc")
        let compRes = try ChamoisTests.runCLI(chamoisBin, arguments: ["compile", extScript.path, "-o", chbcFile.path], cwd: proj)
        #expect(compRes.exitCode == 0, "stderr: \(compRes.stderr)")

        let extSnapFile = tmp.appendingPathComponent("ext.chsnap")
        let saveExtRes = try ChamoisTests.runCLI(
            chamoisBin,
            arguments: ["snapshot", chbcFile.path, "-o", extSnapFile.path, "--external-bytecode", "--no-inline-ext-strings"],
            cwd: proj
        )
        #expect(saveExtRes.exitCode == 0, "stderr: \(saveExtRes.stderr)")

        let runExtRes = try ChamoisTests.runCLI(
            chamoisBin,
            arguments: ["--snapshot", extSnapFile.path, "--bytecode", chbcFile.path, "-e", "console.log(checkBig())"],
            cwd: tmp
        )
        #expect(runExtRes.exitCode == 0, "stderr: \(runExtRes.stderr)")
        #expect(runExtRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "10240:EXT_RELOC_")

        // 3. Standalone `chamois build --snapshot`: delete entire project & node_modules, run standalone binary
        let outBin = tmp.appendingPathComponent("snap_standalone" + ChamoisTests.executableExtension)
        let buildRes = try ChamoisTests.runCLI(
            chamoisBin,
            arguments: ["build", "--snapshot", appTSX.path, "-o", outBin.path],
            cwd: proj
        )
        #expect(buildRes.exitCode == 0, "stderr: \(buildRes.stderr)")

        try ChamoisTests.removeTree(proj)
        let runStandalone = try ChamoisTests.runCLI(outBin, arguments: ["k19", "z"], cwd: tmp)
        #expect(runStandalone.exitCode == 0, "stderr: \(runStandalone.stderr)")
        #expect(runStandalone.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "<p>warm-cli:1:k19=361:2</p>")
    }

    @Test("disk .chsnap keeps dictionary shapes, source positions, eval, sort, append buffers, and a growing old generation")
    func diskSnapshotKeepsDictionaryShapesAndDebugInfo() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("chamois_chsnap_dict_\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let src = """
        var d = {}; for (var i = 0; i < 40; i++) d['k' + i] = i; for (var i = 0; i < 30; i++) delete d['k' + i];
        d.name = 'saved';
        var big = {}; for (var i = 0; i < 70000; i++) big['p' + i] = i;
        function thrower(n) {
          if (n === 0) throw new Error("deep");
          return thrower(n - 1);
        }
        function stackOf() { try { thrower(2); } catch (e) { return e.stack; } }
        var viaFunction = new Function("a", "b", "return a * b + 1;");
        var words = []; for (var i = 0; i < 300; i++) words.push("w" + i);
        var arr = []; for (var i = 0; i < 100; i++) arr.push((i * 7919) % 101);
        """
        // The probe changes `d` and `big`, but a second run gives the same text.
        func probe(_ vm: JSVM, steps: Int) throws -> String {
            vm.readString(try vm.evaluate("""
            (function () {
              var out = [];
              out.push(big.p69999 + ":" + Object.keys(big).length);
              d.z = 1; delete d.k30; out.push(Object.keys(d).join());
              delete big.p5; big.q = 2; out.push(Object.keys(big).length + ":" + big.q + ":" + big.p5);
              out.push(stackOf());
              out.push(String(viaFunction(6, 7)));
              out.push(String(eval("d.name + words.length")));
              var s = ""; for (var i = 0; i < \(steps); i++) s += words[i % 300] + ",";
              out.push(s.length + ":" + s.slice(-12));
              out.push(arr.slice().sort(function (a, b) { return a - b; }).slice(0, 5).join());
              return out.join("|");
            })()
            """, moduleName: "probe.js")) ?? "<not a string>"
        }

        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        _ = try vm.evaluate(src, moduleName: "snap_debug.js")
        let snapURL = tmpDir.appendingPathComponent("dict.chsnap")
        try vm.saveSnapshot(to: snapURL)
        let snapData = try vm.serializeSnapshot()

        let expected = try probe(vm, steps: 20000)
        let expectedShort = try probe(vm, steps: 300)
        #expect(expected.hasPrefix("69999:70000|k31,k32,k33,k34,k35,k36,k37,k38,k39,name,z|70000:2:undefined|"))
        // The frames of `thrower` have their lines: the snapshot keeps the source positions.
        #expect(expected.contains("snap_debug.js:5:"))
        #expect(expected.contains("snap_debug.js:6:"))
        #expect(expected.contains("|43|saved300|"))

        // 1. From the file (copy-on-write map) and from memory.
        let fromFile = try JSVM(snapshotURL: snapURL)
        #expect(fromFile.readString(try fromFile.evaluate("Object.keys(d).join();")) == "k30,k31,k32,k33,k34,k35,k36,k37,k38,k39,name")
        #expect(try probe(fromFile, steps: 20000) == expected)
        #expect(try probe(fromFile, steps: 20000) == expected)
        let fromData = try JSVM(snapshotData: snapData)
        #expect(try probe(fromData, steps: 20000) == expected)

        // The nursery of the restored VM has the size of the saved one (plus page alignment).
        #expect(fromFile.heap.nurseryCapacityBytes >= vm.heap.nurseryCapacityBytes)
        #expect(fromFile.heap.nurseryCapacityBytes < vm.heap.nurseryCapacityBytes + 65_536)

        // 2. GC stress, and a second snapshot of a restored VM.
        let stressed = try JSVM(snapshotURL: snapURL)
        stressed.heap.gcStress = true
        #expect(try probe(stressed, steps: 300) == expectedShort)
        stressed.heap.gcStress = false
        let second = try JSVM(snapshotData: try stressed.serializeSnapshot())
        #expect(try probe(second, steps: 300) == expectedShort)

        // 3. The old generation of a restored VM grows above its first limit.
        let growing = try JSVM(snapshotURL: snapURL, options: SnapshotLoadOptions(maxOldSemiSpaceBytes: 128 * 1024 * 1024))
        #expect(growing.heap.oldMaxCapacityBytes == 128 * 1024 * 1024)
        let firstLimit = growing.heap.oldCapacityBytes
        let kept = growing.readString(try growing.evaluate("""
            var keep = []; for (var i = 0; i < 400000; i++) keep.push({ a: i, b: "v" + i });
            keep.length + ":" + keep[399999].b + ":" + Object.keys(d).length + ":" + big.p69999;
            """))
        #expect(kept == "400000:v399999:11:69999")
        #expect(growing.heap.oldCapacityBytes > firstLimit)
        #expect(try probe(growing, steps: 300) == expectedShort)

        // A fixed size gives a catchable error, not a crash.
        let fixed = try JSVM(snapshotURL: snapURL, options: SnapshotLoadOptions(
            oldSemiSpaceBytes: 8 * 1024 * 1024, maxOldSemiSpaceBytes: 8 * 1024 * 1024))
        #expect(fixed.heap.oldMaxCapacityBytes == fixed.heap.oldCapacityBytes)
        #expect(throws: (any Error).self) {
            _ = try fixed.evaluate("var keep = []; for (var i = 0; i < 400000; i++) keep.push({ a: i, b: 'v' + i });")
        }

        // 4. The configuration of the restored VM controls eval and Function.
        let noEval = try JSVM(snapshotURL: snapURL, options: SnapshotLoadOptions(
            configuration: JSVMConfiguration(allowsDynamicCode: false)))
        let refused = noEval.readString(try noEval.evaluate("""
            var r = [];
            try { eval("1"); r.push("ran"); } catch (e) { r.push(e.name); }
            try { new Function("return 1"); r.push("ran"); } catch (e) { r.push(e.name); }
            r.push(String(viaFunction(2, 3)));
            r.join();
            """))
        #expect(refused == "EvalError,EvalError,7")
    }
}
