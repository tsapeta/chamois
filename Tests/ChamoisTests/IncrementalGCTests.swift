import CChamoisABI
import Chamois
import Foundation
import Testing

private final class TrackedHostBox {
    let id: Int
    let onDeinit: (Int) -> Void
    init(id: Int, onDeinit: @escaping (Int) -> Void) {
        self.id = id
        self.onDeinit = onDeinit
    }
    deinit {
        onDeinit(id)
    }
}

@Suite("Incremental Tri-Color Mark-Sweep Old-Gen GC")
struct IncrementalGCTests {
    @Test("Multi-slice incremental marking and old->old write barriers stay sound across interpreter, AOT UBSan, JIT, and gcStress")
    func testWriteBarrierSoundnessDuringMultiSliceMarking() throws {
        // Builds a large old-gen graph, triggers multi-slice incremental marking, then mutates
        // already-marked (black) old-gen containers (objects, arrays, closures/upvalues) to hold
        // white old-gen objects while severing all other references to those white objects.
        let source = #"""
            function runBarrierStress() {
                const N = 8000;
                const blackHolder = [];
                const whiteBank = [];
                for (let i = 0; i < N; i++) {
                    blackHolder.push({ id: i, link: null, box: [i, i + 1] });
                    whiteBank.push({ secret: "w-" + i, payload: { v: i * 3 + 1, arr: [i, i * 2] } });
                }
                let captured = { secret: "cap-init", payload: { v: 7, arr: [7] } };
                const readCaptured = () => captured.secret + ":" + captured.payload.v;
                const writeCaptured = (v) => { captured = v; };

                // Churn nursery allocations to drive multiple incremental mark-sweep cycles while
                // moving objects from whiteBank into blackHolder (object slot, array element, upvalue)
                // and immediately clearing whiteBank[i] so the ONLY remaining edge is black -> white.
                let moved = 0;
                for (let round = 0; round < 20; round++) {
                    const start = (round * 400) % N;
                    for (let j = 0; j < 400; j++) {
                        const idx = (start + j) % N;
                        const w = whiteBank[idx];
                        if (w !== null) {
                            blackHolder[idx].link = w;
                            blackHolder[idx].box[0] = w.payload;
                            if (idx === N - 1) writeCaptured(w);
                            whiteBank[idx] = null;
                            moved++;
                        }
                    }
                    // Allocate short-lived garbage to advance nursery/minor GCs and mark slices
                    let tmp = null;
                    for (let g = 0; g < 1200; g++) {
                        tmp = { a: g, b: "g" + g, c: [g, g + 1, g + 2] };
                    }
                    if (!tmp) throw new Error("unreachable");
                }

                // Verify every single moved white object survived intact!
                let sum = 0;
                for (let i = 0; i < N; i++) {
                    const h = blackHolder[i];
                    if (h.link === null || h.link.secret !== "w-" + i) {
                        throw new Error("corrupt link at " + i);
                    }
                    if (h.box[0].v !== i * 3 + 1 || h.box[0].arr[1] !== i * 2) {
                        throw new Error("corrupt array elem at " + i);
                    }
                    sum += h.box[0].v;
                }
                return moved + "|" + sum + "|" + readCaptured();
            }
            runBarrierStress();
            """#

        let expected = "8000|95996000|w-7999:23998"

        // 1. Interpreter with tiny mark slices (4 KiB per slice -> dozens of incremental slices)
        let vm = JSVM(nurseryBytes: 32 * 1024, oldSemiSpaceBytes: 256 * 1024, maxOldSemiSpaceBytes: 32 * 1024 * 1024)
        vm.heap.debugMarkSliceBudgetOverride = 4096
        let r1 = try vm.evaluate(source)
        #expect(vm.readString(r1) == expected)
        #expect(vm.heap.incrementalMajorGCs >= 1)

        // 2. Full C11 AOT with Clang UBSan and multi-slice incremental marking
        let aotVm = JSVM(nurseryBytes: 32 * 1024, oldSemiSpaceBytes: 256 * 1024, maxOldSemiSpaceBytes: 32 * 1024 * 1024)
        aotVm.heap.debugMarkSliceBudgetOverride = 4096
        let (aotVal, aotLib) = try aotVm.evaluateAOT(source, moduleName: "inc_gc_barrier_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == expected)
        #expect(aotVm.heap.incrementalMajorGCs >= 1)

        // 3. ARM64 JIT with multi-slice incremental marking
        let jitVm = JSVM(nurseryBytes: 32 * 1024, oldSemiSpaceBytes: 256 * 1024, maxOldSemiSpaceBytes: 32 * 1024 * 1024)
        jitVm.jitEnabled = true
        jitVm.jitThreshold = 2
        jitVm.heap.debugMarkSliceBudgetOverride = 4096
        let jitVal = try jitVm.evaluate(source)
        #expect(jitVm.readString(jitVal) == expected)
        #expect(jitVm.heap.incrementalMajorGCs >= 1)

        // 4. gcStress = true
        let stressVm = JSVM(nurseryBytes: 32 * 1024, oldSemiSpaceBytes: 256 * 1024, maxOldSemiSpaceBytes: 32 * 1024 * 1024)
        stressVm.heap.gcStress = true
        let smallStressSource = source.replacingOccurrences(of: "const N = 8000;", with: "const N = 400;")
            .replacingOccurrences(of: "round * 400", with: "round * 20")
            .replacingOccurrences(of: "j < 400", with: "j < 20")
            .replacingOccurrences(of: "g < 1200", with: "g < 40")
        let stressVal = try stressVm.evaluate(smallStressSource)
        #expect(stressVm.readString(stressVal) == "400|239800|w-399:1198")
    }

    @Test("Ephemeron chains (WeakMap), WeakRef, FinalizationRegistry, ArrayBuffer, and HostObject finalization work across incremental Final Remark")
    func testWeakRefsEphemeronsAndFinalizersIncremental() throws {
        var releasedHostIds: Set<Int> = []
        let vm = JSVM(nurseryBytes: 32 * 1024, oldSemiSpaceBytes: 128 * 1024, maxOldSemiSpaceBytes: 32 * 1024 * 1024)
        vm.heap.debugMarkSliceBudgetOverride = 8192

        // Register a Swift HostObject factory so we can observe deterministic finalization during incremental GC
        let makeHostFn = try vm.registerNativeFunction({ vm, _, args in
            let id = Int(args.first?.asNumber ?? 0)
            let box = TrackedHostBox(id: id) { released in
                releasedHostIds.insert(released)
            }
            return try vm.allocHostObject(box)
        }, name: "__makeHost")
        try vm.setGlobal("__makeHost", makeHostFn)

        let script = #"""
            const wm = new WeakMap();
            const k1 = { name: "k1" };
            const k2 = { name: "k2" };
            const k3 = { name: "k3" };
            wm.set(k1, k2);
            wm.set(k2, k3);
            wm.set(k3, { answer: 4242 });

            let deadKey = { name: "dead" };
            const wrLive = new WeakRef(k1);
            const wrDead = new WeakRef(deadKey);
            const finalized = [];
            const fr = new FinalizationRegistry((held) => finalized.push(held));
            fr.register(deadKey, "dead-token");
            wm.set(deadKey, { deadVal: 99 });

            let liveHost = __makeHost(1);
            let deadHost = __makeHost(2);
            let deadBuf = new Uint8Array(64 * 1024);
            deadBuf[0] = 7;

            // Promote everything into old gen first
            for (let i = 0; i < 4000; i++) { const g = { i, s: "p" + i }; }

            // Drop references to dead objects, then end the current job (ES2021 KeepDuringJob keeps
            // new WeakRef(deadKey) alive until end of job) before driving incremental GC cycles.
            deadKey = null;
            deadHost = null;
            deadBuf = null;
            globalThis.__keep = { wm, k1, wrLive, wrDead, fr, liveHost, finalized };
            0;
            """#

        _ = try vm.evaluate(script)
        vm.clearKeptObjects()

        // Drive multiple incremental mark-sweep cycles in a fresh turn after KeepDuringJob clears
        let afterScript = #"""
            (() => {
                const ring = new Array(200).fill(null);
                for (let i = 0; i < 40000; i++) {
                    ring[i % 200] = { id: i, s: "churn-" + i, pair: [i, i + 1] };
                }
                const { wm, k1, wrLive, wrDead } = globalThis.__keep;
                const chainVal = wm.get(wm.get(wm.get(k1))).answer;
                const liveRefOk = wrLive.deref() === k1;
                const deadRefCleared = wrDead.deref() === undefined;
                return [chainVal, liveRefOk, deadRefCleared].join("|");
            })();
            """#
        let res = try vm.evaluate(afterScript)
        try vm.drainFinalizerJobs()
        let finalizedCount = try vm.evaluate("globalThis.__keep.finalized.length").asNumber
        let finalizedToken = vm.readString(try vm.evaluate("globalThis.__keep.finalized[0] || ''")) ?? ""

        #expect(vm.readString(res) == "4242|true|true")
        #expect(vm.heap.incrementalMajorGCs >= 1)
        #expect(finalizedCount == 1.0)
        #expect(finalizedToken == "dead-token")
        #expect(releasedHostIds.contains(2))
        #expect(!releasedHostIds.contains(1))
        #expect(vm.heap.externalBytes == 0)
    }

    @Test("Dictionary shapes created before and mid-incremental-marking stay valid while dead ones are swept")
    func testDictionaryShapesIncrementalSweep() throws {
        let vm = JSVM(nurseryBytes: 32 * 1024, oldSemiSpaceBytes: 128 * 1024, maxOldSemiSpaceBytes: 32 * 1024 * 1024)
        vm.heap.debugMarkSliceBudgetOverride = 8192
        vm.shapes.dictionarySweepMinimum = 64

        let script = #"""
            function makeDictObj(seed) {
                const o = {};
                for (let i = 0; i < 24; i++) o["k" + i] = seed + i;
                for (let i = 0; i < 18; i++) delete o["k" + i];
                return o;
            }
            const survivors = [];
            for (let i = 0; i < 40; i++) survivors.push(makeDictObj(i * 100));

            // Create and discard hundreds of dictionary-shape objects across incremental cycles
            // while also mutating survivors (creating/renewing dictionary shapes mid-marking!).
            for (let round = 0; round < 800; round++) {
                const dead = makeDictObj(round);
                if (dead.k20 !== round + 20) throw new Error("bad dead");
                const s = survivors[round % survivors.length];
                s["dyn_" + (round % 5)] = round;
                if (round % 3 === 0) delete s["dyn_" + ((round + 2) % 5)];
            }

            let sum = 0;
            for (let i = 0; i < survivors.length; i++) {
                if (survivors[i].k23 !== i * 100 + 23) throw new Error("corrupt survivor " + i);
                sum += survivors[i].k23;
            }
            sum;
            """#

        let res = try vm.evaluate(script)
        #expect(res.asNumber == Double((0..<40).reduce(0) { $0 + $1 * 100 + 23 }))
        #expect(vm.heap.incrementalMajorGCs >= 2)
        #expect(vm.shapes.dictionaryCount < 450)
    }

    @Test("Zero-copy old-gen growth completes without semi-space compaction and checkpoints/rollback work mid-incremental-phase")
    func testZeroCopyGrowthAndMidCycleCheckpoints() throws {
        let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 256 * 1024, maxOldSemiSpaceBytes: 32 * 1024 * 1024)
        let growScript = #"""
            globalThis.keep = [];
            for (let i = 0; i < 25000; i++) {
                globalThis.keep.push({ id: i, s: "node-" + i, pair: [i, i * 2] });
            }
            globalThis.keep.length;
            """#
        let count = try vm.evaluate(growScript)
        #expect(count.asNumber == 25_000.0)
        #expect(vm.heap.oldGrowths > 0)
        #expect(vm.heap.incrementalMajorGCs >= 1)
        #expect(vm.heap.compactingMajorGCs == 0)

        // Drive the VM into active incremental marking or sweeping, then checkpoint + fork + rollback!
        vm.heap.debugMarkSliceBudgetOverride = 2048
        _ = try vm.evaluate("""
            globalThis.scratch = [];
            for (let i = 0; i < 6000; i++) globalThis.scratch.push({ a: i, b: "x" + i });
            globalThis.scratch.length;
            """)
        let cp = try vm.checkpoint()
        #expect(vm.heap.incrementalPhase == .idle)
        #expect(vm.heap.oldFreeListBytes == 0)

        // Mutate post-checkpoint, force another incremental cycle, then rollback and verify exact state
        _ = try vm.evaluate("""
            globalThis.keep[0].id = -999;
            globalThis.extra = [];
            for (let i = 0; i < 8000; i++) globalThis.extra.push({ a: i, b: "y" + i });
            0;
            """)
        try vm.rollback(to: cp)
        #expect(try vm.evaluate("globalThis.keep[0].id").asNumber == 0.0)
        #expect(try vm.evaluate("globalThis.keep[24999].pair[1]").asNumber == 49_998.0)
        #expect(vm.readString(try vm.evaluate("typeof globalThis.extra")) == "undefined")

        let child = try cp.fork()
        #expect(try child.evaluate("globalThis.keep[12345].id").asNumber == 12_345.0)
    }

    @Test("Small nurseries (4/8/16 KiB) and fragmentation fallback stay sound without poisoning")
    func testSmallNurseriesAndFragmentationFallback() throws {
        let script = #"""
            const keep = [];
            for (let i = 0; i < 200; i++) keep.push({ id: i, arr: [i, i + 1, i + 2] });
            for (let r = 0; r < 60; r++) {
                // Mix small dead objects and medium arrays to exercise free-list reuse & compaction fallback
                const temp = [];
                for (let k = 0; k < 150; k++) temp.push({ k, label: "t" + k });
                keep[r % 200] = { id: r, arr: [r, r + 1, r + 2] };
            }
            let sum = 0;
            for (let i = 0; i < 200; i++) sum += keep[i].arr[2];
            sum;
            """#

        let expected = try JSVM().evaluate(script).asNumber

        for nurseryKB in [4, 8, 16] {
            // Fixed tight old gen forces compaction fallback cleanly without OOM
            let vm = JSVM(
                nurseryBytes: nurseryKB * 1024,
                oldSemiSpaceBytes: 256 * 1024,
                maxOldSemiSpaceBytes: 256 * 1024
            )
            let v = try vm.evaluate(script)
            #expect(v.asNumber == expected)
            #expect(!vm.heap.isPoisoned)
        }
    }

    @Test("Adaptive nursery grows on low survival, shrinks on high survival, and stays compatible with checkpoints and setHeapLimit")
    func testAdaptiveNurseryGrowthShrinkAndCheckpoints() throws {
        // 1. Low-survival churn grows 4 MiB nursery to 8 MiB and syncs vm->nurseryEnd & barrierLimit.
        let lowVm = JSVM(
            nurseryBytes: 4 * 1024 * 1024,
            oldSemiSpaceBytes: 16 * 1024 * 1024,
            maxOldSemiSpaceBytes: 128 * 1024 * 1024
        )
        let cpBeforeGrow = try lowVm.checkpoint()
        let initialCap = lowVm.heap.nurseryCapacityBytes
        #expect(initialCap == 4 * 1024 * 1024)
        let churnSum = try lowVm.evaluate("""
            (() => {
                let sum = 0;
                for (let i = 0; i < 400000; i++) {
                    const o = { a: i, b: i + 1, c: [i, i + 2] };
                    sum += o.c[1] - o.a;
                }
                return sum;
            })();
            """)
        #expect(churnSum.asNumber == 800_000.0)
        #expect(lowVm.heap.nurseryCapacityBytes > initialCap)
        #expect(lowVm.statePtr.pointee.nurseryEnd == lowVm.heap.nurseryEnd)
        #expect(lowVm.statePtr.pointee.barrierLimit == lowVm.heap.barrierLimit)

        // Rollback to pre-growth checkpoint restores initial nurseryEnd cleanly (never throws incompatibleSnapshotLayout).
        try lowVm.rollback(to: cpBeforeGrow)
        #expect(lowVm.heap.nurseryCapacityBytes == initialCap)
        #expect(lowVm.statePtr.pointee.nurseryEnd == lowVm.heap.nurseryEnd)
        let forked = try cpBeforeGrow.fork()
        #expect(forked.heap.nurseryCapacityBytes == initialCap)
        #expect(try forked.evaluate("1 + 2").asNumber == 3.0)

        // 2. High-survival retention shrinks 16 MiB nursery down toward 4 MiB.
        let highVm = JSVM(
            nurseryBytes: 16 * 1024 * 1024,
            oldSemiSpaceBytes: 64 * 1024 * 1024,
            maxOldSemiSpaceBytes: 256 * 1024 * 1024
        )
        #expect(highVm.heap.nurseryCapacityBytes == 16 * 1024 * 1024)
        let keptCount = try highVm.evaluate("""
            globalThis.retained = [];
            for (let i = 0; i < 450000; i++) {
                globalThis.retained.push({ id: i, tag: "k" + i, pair: [i, i + 1] });
            }
            globalThis.retained.length;
            """)
        #expect(keptCount.asNumber == 450_000.0)
        #expect(highVm.heap.nurseryCapacityBytes < 16 * 1024 * 1024)
        #expect(highVm.heap.nurseryCapacityBytes >= 4 * 1024 * 1024)
        #expect(highVm.statePtr.pointee.nurseryEnd == highVm.heap.nurseryEnd)

        // Explicit collectMajorGC resets nursery back to initial capacity and keeps data intact.
        try highVm.collectMajorGC()
        #expect(highVm.heap.nurseryCapacityBytes == 16 * 1024 * 1024)
        #expect(try highVm.evaluate("globalThis.retained[449999].pair[1]").asNumber == 450_000.0)

        // 3. setHeapLimit below 64 MiB disables growth cleanly after emptying nursery.
        #expect(lowVm.setHeapLimit(32 * 1024 * 1024))
        #expect(try lowVm.evaluate("(() => { let s = 0; for (let i = 0; i < 50000; i++) s += ({ v: i }).v; return s; })()").asNumber == 1_249_975_000.0)
    }
}
