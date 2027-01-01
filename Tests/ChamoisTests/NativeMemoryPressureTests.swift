import CChamoisABI
import Chamois
import ChamoisCore
@testable @_spi(ChamoisInternal) import ChamoisVM
import Foundation
import Testing

private final class TrackedPressureHost {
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

private final class NativeStateCounterBox {
    var releasedCount = 0
}

private let releaseCounterNativeState: JsiNativeStateReleaseFn = { ctx in
    let box = Unmanaged<NativeStateCounterBox>.fromOpaque(ctx).takeRetainedValue()
    box.releasedCount += 1
}

@Suite("Native Memory Pressure, Pacing, and Nursery Cap")
struct NativeMemoryPressureTests {
    private static let mib = 1024 * 1024

    @Test("Unweighted NativeState churn triggers incremental major GC without floating-garbage ratcheting")
    func testUnweightedNativeStateChurnTriggersIncrementalGC() throws {
        let vm = JSVM(
            nurseryBytes: 2 * Self.mib,
            oldSemiSpaceBytes: 16 * Self.mib,
            maxOldSemiSpaceBytes: 256 * Self.mib,
            maxNurseryBytes: 2 * Self.mib
        )
        let counter = NativeStateCounterBox()

        // Factory attaching an unweighted NativeState to a fresh JS object (mirrors React Native
        // Fabric createNode without explicit setExternalMemoryPressure).
        let makeNode = try vm.registerNativeFunction({ vm, _, args in
            let obj = try vm.allocObjectCell(inlineCap: 4)
            let objVal = JSValue.object(obj)
            let mark = vm.pushTempRoot(objVal)
            defer { vm.popTempRoots(to: mark) }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("id"), value: args.first ?? .number(0))
            let ctx = Unmanaged.passRetained(counter).toOpaque()
            try vm.setNativeState(vm.tempRoot(at: mark), context: ctx, release: releaseCounterNativeState)
            return vm.tempRoot(at: mark)
        }, name: "__makeNode", length: 1)
        try vm.setGlobal("__makeNode", makeNode)

        var peakFinalizers = 0
        var peakTrigger = 0
        _ = try vm.evaluate("globalThis.__window = new Array(1000).fill(null);")
        // Create 20,000 NativeState wrappers in batches while keeping a 1,000-row sliding viewport
        // alive across minor GCs (so rows promote into old gen before scrolling off-screen, just
        // like React Native FlatList ShadowNodes).
        for batch in 0..<40 {
            let base = batch * 500
            _ = try vm.evaluate("""
                (() => {
                    const w = globalThis.__window;
                    for (let i = 0; i < 500; i++) {
                        const id = \(base) + i;
                        const node = __makeNode(id);
                        node.label = "row-" + id;
                        w[id % 1000] = node;
                    }
                    // Transient render allocations (~1.5 MiB) so each batch crosses minor GCs.
                    let acc = 0;
                    for (let g = 0; g < 6000; g++) {
                        const tmp = { row: g, title: "tmp-" + g, style: [g, g + 1, g + 2, g + 3] };
                        acc += tmp.style[0];
                    }
                    return acc;
                })();
                """)
            peakFinalizers = max(peakFinalizers, vm.heap.oldFinalizerCount)
            peakTrigger = max(peakTrigger, vm.heap.nextNativeMarkTriggerBytes)
        }

        // Incremental major GC must have fired automatically (live JS heap stays well below the
        // JS-byte trigger, so collection is driven by unweighted NativeState pressure).
        #expect(vm.heap.incrementalMajorGCs >= 2)
        #expect(counter.releasedCount > 12_000)
        // Peak old finalizers and trigger must stay tightly bounded (no runaway ratchet).
        #expect(peakFinalizers < 10_000)
        #expect(peakTrigger <= 20 * Self.mib)

        // All 1,000 live window rows must remain intact with their NativeState still attached.
        let liveCheck = try vm.evaluate("""
            (() => {
                let ok = 0;
                for (let i = 0; i < 1000; i++) {
                    const n = globalThis.__window[i];
                    if (n && n.id >= 19000 && n.label === "row-" + n.id) ok++;
                }
                return ok;
            })();
            """)
        #expect(liveCheck.asNumber == 1000.0)
        let firstLive = try vm.evaluate("globalThis.__window[0]")
        #expect(vm.hasNativeState(firstLive))
        #expect(vm.getNativeStateContext(firstLive) != nil)

        // Drop all references and collectMajor: every single NativeState must be finalized.
        _ = try vm.evaluate("globalThis.__window = null;")
        try vm.collectMajorGC()
        #expect(counter.releasedCount == 20_000)
        #expect(vm.heap.oldNativePressureBytes == 0)
        #expect(vm.heap.explicitExternalPressureBytes == 0)
    }

    @Test("Per-object setExternalMemoryPressure tracks plain objects, NativeState, TypedArray, ArrayBuffer, and rejects Proxy")
    func testPerObjectExternalMemoryPressureAccountingAndLifecycle() throws {
        let vm = JSVM(
            nurseryBytes: 2 * Self.mib,
            oldSemiSpaceBytes: 16 * Self.mib,
            maxOldSemiSpaceBytes: 64 * Self.mib
        )
        let counter = NativeStateCounterBox()

        // 1. Plain object: invisible to JS, hasNativeState stays false, updates in place, debits on GC.
        // Re-fetch from globalThis.__plain after each call because setExternalMemoryPressure may GC.
        _ = try vm.evaluate("globalThis.__plain = { a: 1 };")
        try vm.setExternalMemoryPressure(on: try vm.evaluate("globalThis.__plain"), bytes: 1_000_000)
        #expect(!vm.hasNativeState(try vm.evaluate("globalThis.__plain")))
        #expect(vm.heap.explicitExternalPressureBytes == 1_000_000)
        #expect(vm.jsiHeapInfo().externalBytes >= 1_000_000)
        #expect(vm.readString(try vm.evaluate("Reflect.ownKeys(globalThis.__plain).join(',')")) == "a")

        try vm.setExternalMemoryPressure(on: try vm.evaluate("globalThis.__plain"), bytes: 2_500_000)
        #expect(vm.heap.explicitExternalPressureBytes == 2_500_000)
        try vm.setExternalMemoryPressure(on: try vm.evaluate("globalThis.__plain"), bytes: 500_000)
        #expect(vm.heap.explicitExternalPressureBytes == 500_000)

        // Calling setNativeState AFTER setExternalMemoryPressure reuses the single cell (no double counting).
        let ctx1 = Unmanaged.passRetained(counter).toOpaque()
        try vm.setNativeState(try vm.evaluate("globalThis.__plain"), context: ctx1, release: releaseCounterNativeState)
        #expect(vm.hasNativeState(try vm.evaluate("globalThis.__plain")))
        #expect(vm.heap.explicitExternalPressureBytes == 500_000)
        try vm.collectMinorGC()
        #expect(vm.heap.oldNativePressureBytes == 500_000)

        // Overwriting NativeState releases the previous one immediately and keeps explicit pressure.
        let ctx2 = Unmanaged.passRetained(counter).toOpaque()
        try vm.setNativeState(try vm.evaluate("globalThis.__plain"), context: ctx2, release: releaseCounterNativeState)
        #expect(counter.releasedCount == 1)
        #expect(vm.heap.explicitExternalPressureBytes == 500_000)
        #expect(vm.heap.oldNativePressureBytes == 500_000)

        // Clearing NativeState(nil) releases ctx2, preserves hasNativeState == true and explicit pressure.
        try vm.setNativeState(try vm.evaluate("globalThis.__plain"), context: nil, release: nil)
        #expect(counter.releasedCount == 2)
        #expect(vm.hasNativeState(try vm.evaluate("globalThis.__plain")))
        #expect(vm.getNativeStateContext(try vm.evaluate("globalThis.__plain")) == nil)
        #expect(vm.heap.explicitExternalPressureBytes == 500_000)
        #expect(vm.heap.oldNativePressureBytes == 500_000)

        // Dropping plain object + major GC debits explicit pressure back to 0.
        _ = try vm.evaluate("globalThis.__plain = null;")
        try vm.collectMajorGC()
        #expect(vm.heap.explicitExternalPressureBytes == 0)
        #expect(vm.heap.oldNativePressureBytes == 0)

        // 2. setNativeState BEFORE setExternalMemoryPressure overrides implicit weight without double counting.
        let obj2 = try vm.evaluate("globalThis.__obj2 = {}; globalThis.__obj2")
        let ctx3 = Unmanaged.passRetained(counter).toOpaque()
        try vm.setNativeState(obj2, context: ctx3, release: releaseCounterNativeState)
        try vm.collectMinorGC()
        #expect(vm.heap.oldNativePressureBytes == HeapCage.implicitNativeObjectBytes)
        #expect(vm.heap.explicitExternalPressureBytes == 0)

        try vm.setExternalMemoryPressure(on: try vm.evaluate("globalThis.__obj2"), bytes: 123_456)
        #expect(vm.heap.explicitExternalPressureBytes == 123_456)
        #expect(vm.heap.oldNativePressureBytes == 123_456)

        _ = try vm.evaluate("globalThis.__obj2 = null;")
        try vm.collectMajorGC()
        #expect(counter.releasedCount == 3)
        #expect(vm.heap.explicitExternalPressureBytes == 0)
        #expect(vm.heap.oldNativePressureBytes == 0)

        // 3. Clearing an unweighted NativeState(nil) debits implicitNativeObjectBytes immediately.
        let obj3 = try vm.evaluate("globalThis.__obj3 = {}; globalThis.__obj3")
        let ctx4 = Unmanaged.passRetained(counter).toOpaque()
        try vm.setNativeState(obj3, context: ctx4, release: releaseCounterNativeState)
        try vm.collectMinorGC()
        #expect(vm.heap.oldNativePressureBytes == HeapCage.implicitNativeObjectBytes)
        try vm.setNativeState(try vm.evaluate("globalThis.__obj3"), context: nil, release: nil)
        #expect(counter.releasedCount == 4)
        #expect(vm.heap.oldNativePressureBytes == 0)
        _ = try vm.evaluate("globalThis.__obj3 = null;")
        try vm.collectMajorGC()

        // 4. ArrayBuffer and Uint8Array accept external pressure, are not pinned, and debit on GC.
        _ = try vm.evaluate("globalThis.__ta = new Uint8Array(64);")
        try vm.setExternalMemoryPressure(on: try vm.evaluate("globalThis.__ta"), bytes: 300_000)
        try vm.setExternalMemoryPressure(on: try vm.evaluate("globalThis.__ta.buffer"), bytes: 400_000)
        #expect(vm.heap.explicitExternalPressureBytes == 700_000)
        _ = try vm.evaluate("globalThis.__ta = null;")
        try vm.collectMajorGC()
        #expect(vm.heap.explicitExternalPressureBytes == 0)
        #expect(vm.heap.oldNativePressureBytes == 0)

        // 5. Proxy must throw.
        let proxy = try vm.evaluate("new Proxy({}, {})")
        #expect(throws: Error.self) {
            try vm.setExternalMemoryPressure(on: proxy, bytes: 1024)
        }

        // 6. High explicit pressure on dead objects triggers automatic GC without filling JS nursery.
        let minorsBefore = vm.heap.minorGCs
        for _ in 0..<24 {
            let dead = try vm.evaluate("({})")
            try vm.setExternalMemoryPressure(on: dead, bytes: 2 * Self.mib)
        }
        #expect(vm.heap.minorGCs > minorsBefore)
        #expect(vm.heap.explicitExternalPressureBytes < 16 * Self.mib)
    }

    @Test("maxNurseryBytes caps adaptive nursery growth independently of launchNurseryBytes")
    func testMaxNurseryBytesCapAndLaunchNurseryIndependence() throws {
        // Launch nursery of 16 MiB drops to 2 MiB after the first GC, and maxNurseryBytes == 2 MiB
        // prevents low-survival churn from growing it back up.
        let capped = JSVM(
            nurseryBytes: 2 * Self.mib,
            oldSemiSpaceBytes: 16 * Self.mib,
            maxOldSemiSpaceBytes: 256 * Self.mib,
            launchNurseryBytes: 16 * Self.mib,
            maxNurseryBytes: 2 * Self.mib
        )
        #expect(Int(capped.heap.nurseryEnd &- capped.heap.nurseryStart) == 16 * Self.mib)
        try capped.collectMinorGC()
        #expect(capped.heap.nurseryCapacityBytes == 2 * Self.mib)

        let sum = try capped.evaluate("""
            (() => {
                let s = 0;
                for (let i = 0; i < 300000; i++) {
                    const o = { a: i, b: i + 1, c: [i, i + 2] };
                    s += o.c[1] - o.a;
                }
                return s;
            })();
            """)
        #expect(sum.asNumber == 600_000.0)
        #expect(capped.heap.minorGCs >= 4)
        #expect(capped.heap.nurseryCapacityBytes == 2 * Self.mib)

        // maxNurseryBytes == 4 MiB allows growth to 4 MiB and stops there.
        let capped4 = JSVM(
            nurseryBytes: 2 * Self.mib,
            oldSemiSpaceBytes: 16 * Self.mib,
            maxOldSemiSpaceBytes: 256 * Self.mib,
            maxNurseryBytes: 4 * Self.mib
        )
        _ = try capped4.evaluate("""
            (() => {
                let s = 0;
                for (let i = 0; i < 500000; i++) {
                    const o = { a: i, b: i + 1, c: [i, i + 2] };
                    s += o.c[1] - o.a;
                }
                return s;
            })();
            """)
        #expect(capped4.heap.nurseryCapacityBytes == 4 * Self.mib)

        // LockedJSVM forwards maxNurseryBytes.
        let locked = LockedJSVM(
            nurseryBytes: 2 * Self.mib,
            oldSemiSpaceBytes: 16 * Self.mib,
            maxOldSemiSpaceBytes: 128 * Self.mib,
            maxNurseryBytes: 2 * Self.mib
        )
        let lockedCap = try locked.withVM { vm -> Int in
            _ = try vm.evaluate("(() => { let s = 0; for (let i = 0; i < 200000; i++) s += ({ a: i }).a; return s; })()")
            return vm.heap.nurseryCapacityBytes
        }
        #expect(lockedCap == 2 * Self.mib)
    }

    @Test("Batch finalizer hooks, checkpoints/snapshots, shrunk old tail discard, and gcStress stay consistent")
    func testBatchFinalizerHooksCheckpointsAndTailDiscard() throws {
        let vm = JSVM(
            nurseryBytes: 1 * Self.mib,
            oldSemiSpaceBytes: 8 * Self.mib,
            maxOldSemiSpaceBytes: 64 * Self.mib,
            maxNurseryBytes: 1 * Self.mib
        )
        var willCount = 0
        var didCount = 0
        var depth = 0
        var finalizedInsideBatch = 0
        var finalizedOutsideBatch = 0
        vm.heap.onWillFinalize = {
            willCount += 1
            depth += 1
        }
        vm.heap.onDidFinalize = {
            depth -= 1
            didCount += 1
        }

        let makeHost = try vm.registerNativeFunction({ vm, _, args in
            let id = Int(args.first?.asNumber ?? 0)
            let box = TrackedPressureHost(id: id) { _ in
                if depth > 0 {
                    finalizedInsideBatch += 1
                } else {
                    finalizedOutsideBatch += 1
                }
            }
            return try vm.allocHostObject(box)
        }, name: "__makeHost", length: 1)
        try vm.setGlobal("__makeHost", makeHost)

        // A minor GC with no dead finalizers must not invoke the hooks.
        _ = try vm.evaluate("globalThis.__keptHost = __makeHost(1);")
        try vm.collectMinorGC()
        #expect(willCount == 0)
        #expect(didCount == 0)

        // A minor GC with 50 dead nursery hosts invokes will/did exactly once as a single batch.
        _ = try vm.evaluate("for (let i = 0; i < 50; i++) __makeHost(100 + i);")
        try vm.collectMinorGC()
        #expect(willCount == 1)
        #expect(didCount == 1)
        #expect(depth == 0)
        #expect(finalizedInsideBatch == 50)
        #expect(finalizedOutsideBatch == 0)

        // Checkpoint, rollback, and fork preserve exact native pressure accounting.
        try vm.setExternalMemoryPressure(on: try vm.evaluate("globalThis.__keptHost"), bytes: 222_000)
        let cp = try vm.checkpoint()
        let extra = try vm.evaluate("globalThis.__extra = {}; globalThis.__extra")
        try vm.setExternalMemoryPressure(on: extra, bytes: 333_000)
        #expect(vm.heap.explicitExternalPressureBytes == 555_000)
        try vm.rollback(to: cp)
        #expect(vm.heap.explicitExternalPressureBytes == 222_000)
        let fork = try cp.fork()
        #expect(fork.heap.explicitExternalPressureBytes == 222_000)
        _ = try fork.evaluate("globalThis.__keptHost = null;")
        try fork.collectMajorGC()
        #expect(fork.heap.explicitExternalPressureBytes == 0)

        // Build a large old-gen tail, drop it, and drive incremental sweep so
        // discardShrunkOldTailIfSignificant() runs safely without corrupting surviving objects.
        let tailRes = try vm.evaluate("""
            (() => {
                const anchor = { ok: 42 };
                let big = [];
                for (let i = 0; i < 120000; i++) big.push({ i, s: "tail-" + i });
                big = null;
                // Allocate churn to drive mark + full incremental sweep.
                let acc = 0;
                for (let i = 0; i < 150000; i++) {
                    const t = { x: i, y: "c" + (i & 63) };
                    acc += t.x & 1;
                }
                return anchor.ok + acc;
            })();
            """)
        #expect(tailRes.asNumber == 75_042.0)

        // gcStress verification with explicit external pressure.
        let stressVm = JSVM(
            nurseryBytes: 64 * 1024,
            oldSemiSpaceBytes: 256 * 1024,
            maxOldSemiSpaceBytes: 8 * Self.mib
        )
        stressVm.heap.gcStress = true
        let sObj = try stressVm.evaluate("globalThis.o = { v: 9 }; globalThis.o")
        try stressVm.setExternalMemoryPressure(on: sObj, bytes: 50_000)
        #expect(stressVm.heap.explicitExternalPressureBytes == 50_000)
        _ = try stressVm.evaluate("globalThis.o = null;")
        try stressVm.collectMajorGC()
        #expect(stressVm.heap.explicitExternalPressureBytes == 0)
    }
}
