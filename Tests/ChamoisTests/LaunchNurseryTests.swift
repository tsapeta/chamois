import CChamoisABI
import Chamois
import Foundation
import Testing

/// The larger nursery of a new VM (`launchNurseryBytes`, LLP 0002#launch-nursery).
@Suite("Launch nursery")
struct LaunchNurseryTests {
    private static let mib = 1024 * 1024

    /// Makes data of all common kinds, with garbage between them, and reads it again.
    /// `fill(n)` allocates about 120 bytes in each round.
    private static let source = """
        var kept = [];
        var map = new Map();
        function fill(n) {
            for (var i = 0; i < n; i++) {
                var o = { id: kept.length, name: 'n' + i, pair: [i, i + 0.5], next: null };
                if (i % 8 === 0) {
                    if (kept.length) kept[kept.length - 1].next = o;
                    kept.push(o);
                    if (i % 64 === 0) map.set(o, () => o.name + o.pair[1]);
                }
            }
        }
        function check() {
            var sum = 0, bad = 0, names = 0;
            for (var i = 0; i < kept.length; i++) {
                var o = kept[i];
                if (o.id !== i || o.next !== (kept[i + 1] || null)) bad++;
                sum += o.pair[0] + o.pair[1];
                names += o.name.length;
            }
            for (var [k, f] of map) if (f() !== k.name + k.pair[1]) bad++;
            return [kept.length, map.size, sum, names, bad].join();
        }
        """

    private func makeVM(
        nursery: Int = 2 * mib, launch: Int, old: Int = 32 * mib, maxOld: Int = 256 * mib,
        configuration: JSVMConfiguration = .init()
    ) -> JSVM {
        JSVM(
            nurseryBytes: nursery, oldSemiSpaceBytes: old, maxOldSemiSpaceBytes: maxOld,
            launchNurseryBytes: launch, configuration: configuration)
    }

    private func currentNurseryBytes(_ vm: JSVM) -> Int {
        Int(vm.heap.nurseryEnd &- vm.heap.nurseryStart)
    }

    private func text(_ vm: JSVM, _ code: String) throws -> String {
        vm.readString(try vm.evaluate(code)) ?? "no string"
    }

    @Test("The first GC comes later, and then the nursery has its normal size")
    func firstGC() throws {
        let plain = makeVM(launch: 0)
        #expect(currentNurseryBytes(plain) == 2 * Self.mib)
        _ = try plain.evaluate(Self.source + "fill(40000);")
        #expect(plain.heap.minorGCs > 0)

        let vm = makeVM(launch: 16 * Self.mib)
        #expect(currentNurseryBytes(vm) == 16 * Self.mib)
        #expect(vm.heap.nurseryCapacityBytes == 2 * Self.mib)
        #expect(vm.statePtr.pointee.nurseryEnd == vm.heap.nurseryEnd)
        #expect(vm.statePtr.pointee.barrierLimit == vm.heap.nurseryEnd)
        _ = try vm.evaluate(Self.source + "fill(40000);")
        #expect(vm.heap.minorGCs == 0)
        #expect(vm.heap.majorGCs == 0)
        #expect(vm.heap.nurseryUsedBytes > 4 * Self.mib)
        #expect(try text(vm, "check()") == text(plain, "check()"))

        try vm.collectMinorGC()
        #expect(currentNurseryBytes(vm) == 2 * Self.mib)
        #expect(vm.statePtr.pointee.nurseryEnd == vm.heap.nurseryEnd)
        #expect(vm.statePtr.pointee.barrierLimit == vm.heap.barrierLimit)
        #expect(try text(vm, "check()") == text(plain, "check()"))
        for _ in 0..<4 {
            _ = try vm.evaluate("fill(20000);")
            _ = try plain.evaluate("fill(20000);")
            #expect(try text(vm, "check()") == text(plain, "check()"))
        }
        #expect(vm.heap.minorGCs + vm.heap.majorGCs > 2)
    }

    @Test("Heaps that cannot grow ignore the value, and there is an upper limit")
    func limits() throws {
        // A fixed or small old generation.
        #expect(currentNurseryBytes(makeVM(launch: 16 * Self.mib, old: 32 * Self.mib, maxOld: 32 * Self.mib)) == 2 * Self.mib)
        #expect(currentNurseryBytes(makeVM(launch: 1 * Self.mib)) == 2 * Self.mib)
        #expect(currentNurseryBytes(makeVM(launch: -5)) == 2 * Self.mib)
        #expect(currentNurseryBytes(makeVM(launch: 16 * Self.mib, maxOld: 64 * Self.mib)) == 8 * Self.mib)
        #expect(currentNurseryBytes(makeVM(launch: 1024 * Self.mib)) == 32 * Self.mib)
        // A small nursery, and the default sizes of the old generation.
        let small = makeVM(nursery: 64 * 1024, launch: 3 * Self.mib)
        #expect(currentNurseryBytes(small) == 3 * Self.mib)
        let defaults = JSVM(launchNurseryBytes: 12 * Self.mib)
        #expect(currentNurseryBytes(defaults) == 12 * Self.mib)
        let locked = LockedJSVM(launchNurseryBytes: 12 * Self.mib)
        let expected = try text(makeVM(launch: 0), Self.source + "fill(120000); check()")
        for vm in [small, defaults] {
            #expect(try text(vm, Self.source + "fill(120000); check()") == expected)
            #expect(currentNurseryBytes(vm) < 12 * Self.mib || vm.heap.directWindowActive)
        }
        let lockedText = try locked.withVM { vm in vm.readString(try vm.evaluate(Self.source + "fill(120000); check()")) }
        #expect(lockedText == expected)
    }

    @Test("A heap limit, a trim, and a compaction before the first GC")
    func limitTrimCompaction() throws {
        let expected = try text(makeVM(launch: 0), Self.source + "fill(20000); fill(140000); check()")

        // The limit makes the nursery smaller, but not below the cells that it has.
        let limited = makeVM(launch: 16 * Self.mib)
        _ = try limited.evaluate(Self.source + "fill(20000);")
        let used = limited.heap.nurseryUsedBytes
        #expect(used > 2 * Self.mib)
        #expect(limited.setHeapLimit(48 * Self.mib))
        #expect(currentNurseryBytes(limited) == used)
        #expect(limited.statePtr.pointee.nurseryEnd == limited.heap.nurseryEnd)
        #expect(limited.statePtr.pointee.barrierLimit == limited.heap.barrierLimit)
        #expect(try text(limited, "fill(140000); check()") == expected)

        let early = makeVM(launch: 16 * Self.mib)
        #expect(early.setHeapLimit(48 * Self.mib))
        #expect(currentNurseryBytes(early) < 3 * Self.mib)
        #expect(try text(early, Self.source + "fill(20000); fill(140000); check()") == expected)

        let large = makeVM(launch: 16 * Self.mib)
        #expect(large.setHeapLimit(128 * Self.mib))
        #expect(currentNurseryBytes(large) == 16 * Self.mib)
        #expect(try text(large, Self.source + "fill(20000); fill(140000); check()") == expected)

        let trimmed = makeVM(launch: 16 * Self.mib)
        _ = try trimmed.evaluate(Self.source + "fill(20000);")
        trimmed.syncFromC()
        trimmed.heap.trimUnusedPages()
        #expect(try text(trimmed, "fill(140000); check()") == expected)

        let compacted = makeVM(launch: 16 * Self.mib)
        _ = try compacted.evaluate(Self.source + "fill(20000);")
        try compacted.collectMajorGC()
        #expect(currentNurseryBytes(compacted) == 2 * Self.mib)
        #expect(try text(compacted, "fill(140000); check()") == expected)
    }

    @Test("Checkpoints, forks, and snapshots before the first GC")
    func checkpoints() throws {
        let expected = try text(makeVM(launch: 0), Self.source + "fill(20000); fill(140000); check()")
        let vm = makeVM(launch: 16 * Self.mib)
        let empty = try vm.checkpoint()
        #expect(currentNurseryBytes(vm) == 2 * Self.mib)
        #expect(try text(vm, Self.source + "fill(20000); fill(140000); check()") == expected)
        try vm.rollback(to: empty)
        #expect(currentNurseryBytes(vm) == 2 * Self.mib)
        #expect(try text(vm, Self.source + "fill(20000); fill(140000); check()") == expected)

        let second = makeVM(launch: 40 * Self.mib, maxOld: 512 * Self.mib)
        #expect(currentNurseryBytes(second) == 40 * Self.mib)
        _ = try second.evaluate(Self.source + "fill(20000);")
        let filled = try second.checkpoint()
        let fork = try filled.fork()
        #expect(currentNurseryBytes(fork) == 2 * Self.mib)
        #expect(try text(fork, "fill(140000); check()") == expected)
        #expect(try text(second, "fill(140000); check()") == expected)
        try second.rollback(to: filled)
        #expect(try text(second, "fill(140000); check()") == expected)

        let third = makeVM(launch: 16 * Self.mib)
        _ = try third.evaluate(Self.source + "fill(20000);")
        let restored = try JSVM(snapshotData: third.serializeSnapshot())
        #expect(try text(restored, "fill(140000); check()") == expected)
    }

    @Test("Mapped images, the JIT, AOT code, foreign value checks, and GC stress")
    func modes() throws {
        let program = Self.source + "fill(20000); fill(140000); check()"
        let expected = try text(makeVM(launch: 0), program)

        let jit = makeVM(launch: 12 * Self.mib)
        jit.jitEnabled = true
        #expect(try text(jit, program) == expected)

        let checked = makeVM(launch: 12 * Self.mib, configuration: JSVMConfiguration(validateForeignValues: true))
        #expect(try text(checked, program) == expected)

        let aot = makeVM(launch: 12 * Self.mib)
        let (value, library) = try aot.evaluateAOT(program, moduleName: "launch_nursery", ubsan: true)
        #expect(aot.readString(value) == expected)
        withExtendedLifetime(library) {}

        let small = Self.source + "fill(300); fill(200); check()"
        let stressed = makeVM(launch: 12 * Self.mib)
        stressed.heap.gcStress = true
        #expect(try text(stressed, small) == text(makeVM(launch: 0), small))
        #expect(currentNurseryBytes(stressed) == 2 * Self.mib)

        // GC stress that starts after the launch nursery has cells above the normal end.
        let late = makeVM(launch: 12 * Self.mib)
        _ = try late.evaluate(Self.source + "fill(20000);")
        late.heap.gcStress = true
        _ = try late.evaluate("fill(8);")
        late.heap.gcStress = false
        let plain = makeVM(launch: 0)
        _ = try plain.evaluate(Self.source + "fill(20000); fill(8);")
        #expect(try text(late, "check()") == text(plain, "check()"))
    }
}
