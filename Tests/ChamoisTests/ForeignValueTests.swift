import Chamois
@testable import ChamoisCore
@testable import ChamoisVM
import Testing

// Serialized, because all live VMs of the process share the offset ranges.
@Suite("Foreign value check (validateForeignValues)", .serialized)
struct ForeignValueTests {
    private static let checked = JSVMConfiguration(threadSafety: .locked, validateForeignValues: true)

    private func makeVM(_ configuration: JSVMConfiguration = checked) -> JSVM {
        JSVM(maxOldSemiSpaceBytes: 16 * 1024 * 1024, configuration: configuration)
    }

    /// New cells in the nursery, cells that a GC moved, and built-in objects of the old generation.
    private func sampleValues(of vm: JSVM) throws -> [(String, HostRoot)] {
        var out: [(String, HostRoot)] = []
        for (when, collect) in [("promoted", true), ("new", false)] {
            for source in ["'from-' + String(7)", "({ a: 1, b: 'hello' })", "[1, 2, 3]", "(function (x) { return x + 1; })",
                           "123456789012345678901234567890n", "Symbol('s')", "new Map([[1, 2]])"] {
                out.append(("\(when) \(source)", vm.pinRoot(try vm.evaluate(source))))
            }
            if collect { try vm.collectMajorGC() }
        }
        for source in ["Array.prototype", "Object", "Math.max", "globalThis", "Symbol.iterator"] {
            out.append((source, vm.pinRoot(try vm.evaluate(source))))
        }
        return out
    }

    @Test("A VM accepts its own values and rejects all heap values of other VMs")
    func testRejectsValuesOfOtherVMs() throws {
        // The last VM has no check, so its cage starts at offset 0.
        let vms = (0..<8).map { _ in makeVM() } + [makeVM(JSVMConfiguration())]
        let values = try vms.map { try sampleValues(of: $0) }
        for (i, owner) in vms.enumerated() {
            for (name, root) in values[i] {
                let value = owner.getRoot(root)
                #expect(owner.isValidValue(value), "own value: \(name)")
                for (j, other) in vms.enumerated() where i != j && other.validateForeignValues {
                    #expect(!other.isValidValue(value), "value of VM \(i) in VM \(j): \(name)")
                }
            }
        }
        #expect(throws: VMError.self) {
            try vms[0].setGlobal("foreign", vms[1].evaluate("Array.prototype"))
        }
    }

    @Test("A VM accepts the closures of a .chbc file before and after their functions run")
    func testAcceptsClosuresOfMappedModules() throws {
        let bytes = try JSCompiler.compile("globalThis.f = (x) => x + 1; globalThis.f", moduleName: "closure.js").serialized()
        func load(on vm: JSVM) throws -> JSValue {
            let image = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
            return try vm.run(vm.loadMappedModule(image, sourceURL: "closure.js"))
        }
        let vm = makeVM(), other = makeVM()
        let closure = vm.pinRoot(try load(on: vm)), foreign = try load(on: other)
        #expect(!vm.isValidValue(foreign))
        for _ in 0..<3 {
            #expect(vm.isValidValue(vm.getRoot(closure)))
            try vm.setGlobal("g", vm.getRoot(closure))
            #expect(try vm.call(vm.getRoot(closure), args: [.number(4)]).asNumber == 5)
            #expect(try vm.evaluate("g(6)").asNumber == 7)
            try vm.collectMinorGC()
        }
    }

    @Test("The offset range of a VM is free again after the VM ends")
    func testOffsetRangesAreReused() throws {
        // Far more VMs than ranges: without the release, the later VMs start at offset 0.
        for _ in 0..<40 {
            let cage = HeapCage(maxOldSemiSpaceBytes: 256 * 1024 * 1024, separateOffsets: true)
            #expect(cage.nurseryStart > 256 * 1024 * 1024)
        }
    }

    /// Objects, strings, closures, collections and typed arrays that live through many GCs.
    private static let workload = """
        (() => {
            const keep = [], map = new Map(); let text = "", sum = 0;
            for (let i = 0; i < 4000; i++) {
                const o = { i, s: "k" + i, f: () => i, a: [i, i / 2, { deep: i }] };
                if (i % 5 === 0) { keep.push(o); map.set(o.s, o); }
                text += i % 10; sum += o.f() + o.a[2].deep;
            }
            const f64 = new Float64Array(keep.length);
            keep.forEach((o, n) => { f64[n] = o.a[1] + map.get("k" + o.i).i; });
            const back = JSON.parse(JSON.stringify(keep.slice(-3)));
            return [sum, text.length, text.slice(-4), f64[799], keep.length, back[2].a[2].deep, back[0].s].join("|");
        })()
        """
    // From Node.js.
    private static let expected = "15996000|4000|6789|5992.5|800|3995|k3985"

    @Test("A VM with a high offset range runs code, collects, trims, rolls back and forks", arguments: [false, true])
    func testHighOffsetRange(jit: Bool) throws {
        let spacers = (0..<5).map { _ in makeVM() }
        let vm = JSVM(nurseryBytes: 64 * 1024, maxOldSemiSpaceBytes: 256 * 1024 * 1024, configuration: Self.checked)
        vm.jitEnabled = jit
        #expect(vm.heap.nurseryStart > spacers[4].heap.nurseryStart)
        for _ in 0..<3 {
            #expect(vm.readString(try vm.evaluate(Self.workload)) == Self.expected)
            try vm.collectMajorGC()
            vm.heap.trimUnusedPages()
        }
        try vm.setGlobal("saved", try vm.evaluate("({ list: [1, 2, 3] })"))
        let checkpoint = try vm.checkpoint()
        _ = try vm.evaluate("saved.list.push(4); saved = null;")
        try vm.rollback(to: checkpoint)
        let child = try checkpoint.fork()
        for each in [vm, child] {
            #expect(each.readString(try each.evaluate("saved.list.join()")) == "1,2,3")
            #expect(each.readString(try each.evaluate(Self.workload)) == Self.expected)
        }
        let (aotResult, library) = try vm.evaluateAOT(Self.workload, ubsan: true)
        defer { withExtendedLifetime(library) {} }
        #expect(vm.readString(aotResult) == Self.expected)
        // A new VM must not get the offsets of the fork.
        let other = makeVM()
        #expect(!other.isValidValue(try child.evaluate("Array.prototype")))
        #expect(!child.isValidValue(try other.evaluate("Array.prototype")))
        vm.heap.gcStress = true
        #expect(vm.readString(try vm.evaluate("[1, 2, 3].map((x) => ({ x }).x + '!').join()")) == "1!,2!,3!")
        withExtendedLifetime(spacers) {}
    }
}
