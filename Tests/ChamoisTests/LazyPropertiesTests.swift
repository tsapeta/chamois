import CChamoisABI
import Chamois
import Foundation
import Testing

@Suite("Native Lazy Properties & Lazy Built-ins")
struct LazyPropertiesTests {
    @Test("defineLazyProperty and defineLazyProperties semantics, non-materializing inspection, write/delete/freeze, and resolver retry")
    func coreLazyPropertySemantics() throws {
        let vm = JSVM()
        var resolveCounts: [String: Int] = [:]
        var shouldFailOnce = true

        let target = try vm.evaluate("({})")
        let targetRoot = vm.pinRoot(target)
        defer { vm.unpinRoot(targetRoot) }

        try vm.defineLazyProperties(
            on: vm.getRoot(targetRoot),
            descriptors: [
                LazyPropertyDescriptor(name: "a", attrs: .defaultData),
                LazyPropertyDescriptor(name: "hidden", attrs: [.writable, .configurable]),
                LazyPropertyDescriptor(name: "ro", attrs: [.enumerable, .configurable]),
                LazyPropertyDescriptor(name: "locked", attrs: [.enumerable]),
                LazyPropertyDescriptor(name: "toOverwrite", attrs: [.writable, .configurable]),
                LazyPropertyDescriptor(name: "toDelete", attrs: .defaultData),
                LazyPropertyDescriptor(name: "flaky", attrs: .defaultData),
                LazyPropertyDescriptor(name: "untouched", attrs: .defaultData),
            ]
        ) { vm, _, atomId in
            let name = vm.atomName(atomId)
            resolveCounts[name, default: 0] += 1
            switch name {
            case "a":
                return .number(42)
            case "hidden":
                return try vm.allocString("secret")
            case "ro":
                return .number(7)
            case "locked":
                return .number(99)
            case "flaky":
                if shouldFailOnce {
                    shouldFailOnce = false
                    throw VMError.jsException("Error: transient lazy failure")
                }
                return .number(1234)
            default:
                return try vm.allocString("val:\(name)")
            }
        }
        try vm.setGlobal("obj", vm.getRoot(targetRoot))

        // 1. Inspection operations must see pending keys WITHOUT materializing them.
        let inspect = try vm.evaluate("""
            [
                "a" in obj,
                "hidden" in obj,
                "missing" in obj,
                obj.hasOwnProperty("a"),
                obj.hasOwnProperty("hidden"),
                obj.hasOwnProperty("missing"),
                Object.keys(obj).join(","),
                Object.getOwnPropertyNames(obj).join(","),
                Reflect.ownKeys(obj).join(","),
                (() => { const ks = []; for (const k in obj) ks.push(k); return ks.join(","); })(),
                Object.isSealed(obj),
                Object.isFrozen(obj),
            ].join("|")
            """)
        #expect(vm.readString(inspect) == "true|true|false|true|true|false|a,ro,locked,toDelete,flaky,untouched|a,hidden,ro,locked,toOverwrite,toDelete,flaky,untouched|a,hidden,ro,locked,toOverwrite,toDelete,flaky,untouched|a,ro,locked,toDelete,flaky,untouched|false|false")
        #expect(resolveCounts.isEmpty)

        // 2. Writing a writable pending property consumes it without resolving, preserving attrs.
        let overwriteRes = try vm.evaluate("""
            obj.toOverwrite = "custom";
            const d = Object.getOwnPropertyDescriptor(obj, "toOverwrite");
            [obj.toOverwrite, d.writable, d.enumerable, d.configurable].join("|")
            """)
        #expect(vm.readString(overwriteRes) == "custom|true|false|true")
        #expect(resolveCounts["toOverwrite"] == nil)

        // 3. Deleting a configurable pending property removes it without resolving;
        //    deleting a non-configurable pending property fails without resolving.
        let deleteRes = try vm.evaluate("""
            const d1 = delete obj.toDelete;
            const d2 = delete obj.locked;
            let strictErr = "";
            try { (() => { "use strict"; delete obj.locked; })(); } catch (e) { strictErr = e.name; }
            [d1, "toDelete" in obj, d2, "locked" in obj, strictErr].join("|")
            """)
        #expect(vm.readString(deleteRes) == "true|false|false|true|TypeError")
        #expect(resolveCounts["toDelete"] == nil)
        #expect(resolveCounts["locked"] == nil)

        // 4. Writing a read-only pending property fails without resolving.
        let roWriteRes = try vm.evaluate("""
            obj.ro = 999;
            let roStrictErr = "";
            try { (() => { "use strict"; obj.ro = 999; })(); } catch (e) { roStrictErr = e.name; }
            roStrictErr
            """)
        #expect(vm.readString(roWriteRes) == "TypeError")
        #expect(resolveCounts["ro"] == nil)

        // 5. Resolver throwing leaves the key pending so a retry succeeds.
        let flakyRes = try vm.evaluate("""
            let firstErr = "";
            try { void obj.flaky; } catch (e) { firstErr = e.message; }
            const secondVal = obj.flaky;
            const thirdVal = obj.flaky;
            [firstErr, secondVal, thirdVal].join("|")
            """)
        #expect(vm.readString(flakyRes) == "transient lazy failure|1234|1234")
        #expect(resolveCounts["flaky"] == 2)

        // 6. Hot loop reads materialize once and hit regular own-slot PICs thereafter.
        let loopSum = try vm.evaluate("""
            let s = 0;
            for (let i = 0; i < 5000; i++) s += obj.a + obj.ro;
            s
            """)
        #expect(loopSum.asNumber == Double(5000 * (42 + 7)))
        #expect(resolveCounts["a"] == 1)
        #expect(resolveCounts["ro"] == 1)
        #expect(resolveCounts["hidden"] == nil)
        #expect(resolveCounts["untouched"] == nil)

        // 7. Descriptor lookup, Object.assign, and JSON.stringify respect attributes & materialize.
        let descAndJson = try vm.evaluate("""
            const dh = Object.getOwnPropertyDescriptor(obj, "hidden");
            const js = JSON.stringify(obj);
            [dh.value, dh.enumerable, dh.writable, js.includes('"a":42'), js.includes('"hidden"'), js.includes('"untouched":"val:untouched"')].join("|")
            """)
        #expect(vm.readString(descAndJson) == "secret|false|true|true|false|true")
        #expect(resolveCounts["hidden"] == 1)
        #expect(resolveCounts["untouched"] == 1)
        #expect(resolveCounts["locked"] == 1)

        // 8. Freezing an object with pending lazy properties materializes and freezes all of them.
        let fObj = try vm.evaluate("({})")
        try vm.defineLazyProperty(on: fObj, name: "k", attrs: .defaultData) { _, _, _ in .number(55) }
        try vm.setGlobal("fObj", fObj)
        let frozenRes = try vm.evaluate("""
            Object.freeze(fObj);
            let err = "";
            try { (() => { "use strict"; fObj.k = 1; })(); } catch (e) { err = e.name; }
            [Object.isFrozen(fObj), fObj.k, err].join("|")
            """)
        #expect(vm.readString(frozenRes) == "true|55|TypeError")
    }

    @Test("Prototype inheritance, subclassing, instanceof, shadowing, and PIC invalidation on lazy prototypes")
    func lazyPrototypeInheritance() throws {
        let vm = JSVM()
        var resolved: [String: Int] = [:]

        _ = try vm.evaluate("""
            function Base(id) { this.id = id; }
            class Sub extends Base {
                constructor(id) { super(id); }
                callCompute(x) { return this.compute(x) + this.id; }
            }
            globalThis.Base = Base;
            globalThis.Sub = Sub;
            """)
        let baseProto = try vm.evaluate("Base.prototype")
        try vm.defineLazyProperties(
            on: baseProto,
            descriptors: [
                LazyPropertyDescriptor(name: "compute", attrs: [.writable, .configurable]),
                LazyPropertyDescriptor(name: "tag", attrs: [.enumerable, .configurable]),
                LazyPropertyDescriptor(name: "shadowable", attrs: .defaultData),
                LazyPropertyDescriptor(name: "unusedMethod", attrs: [.writable, .configurable]),
            ]
        ) { vm, _, atomId in
            let name = vm.atomName(atomId)
            resolved[name, default: 0] += 1
            switch name {
            case "compute":
                return try vm.registerNativeFunction({ _, _, args in
                    let x = args.first?.asNumber ?? 0
                    return .number(x * 3)
                }, name: "compute", length: 1)
            case "tag":
                return try vm.allocString("BaseTag")
            case "shadowable":
                return .number(100)
            default:
                return .undefined
            }
        }

        let res = try vm.evaluate("""
            const s1 = new Sub(1);
            const s2 = new Sub(2);
            const isInst = (s1 instanceof Base) && (s1 instanceof Sub);

            // Shadowing a writable lazy property on prototype does NOT materialize prototype.
            s1.shadowable = 7;

            // Assigning to a non-writable lazy property on prototype throws in strict mode.
            let roErr = "";
            try { (() => { "use strict"; s1.tag = "nope"; })(); } catch (e) { roErr = e.name; }

            // Hot polymorphic/inherited loop materializes `compute` once on Base.prototype.
            let total = 0;
            for (let i = 0; i < 2000; i++) {
                total += s1.callCompute(i) + s2.callCompute(i);
            }
            [isInst, s1.shadowable, s1.tag, s2.tag, roErr, total, "unusedMethod" in s1].join("|")
            """)
        let expectedTotal = (0..<2000).reduce(0) { acc, i in acc + (i * 3 + 1) + (i * 3 + 2) }
        #expect(vm.readString(res) == "true|7|BaseTag|BaseTag|TypeError|\(expectedTotal)|true")
        #expect(resolved["compute"] == 1)
        #expect(resolved["tag"] == 1)
        #expect(resolved["shadowable"] == nil)
        #expect(resolved["unusedMethod"] == nil)

        // Adding a new lazy property on an intermediate prototype invalidates a warm grandparent PIC.
        let grandRes = try vm.evaluate("""
            const gp = { v: "grandparent" };
            const mid = Object.create(gp);
            const leaf = Object.create(mid);
            function readV(o) { return o.v; }
            let before = "";
            for (let i = 0; i < 200; i++) before = readV(leaf);
            globalThis.__mid = mid;
            globalThis.__leaf = leaf;
            globalThis.__readV = readV;
            before
            """)
        #expect(vm.readString(grandRes) == "grandparent")
        let midObj = try vm.evaluate("__mid")
        try vm.defineLazyProperty(on: midObj, name: "v", attrs: .defaultData) { vm, _, _ in
            try vm.allocString("mid-lazy")
        }
        let afterRes = try vm.evaluate("__readV(__leaf)")
        #expect(vm.readString(afterRes) == "mid-lazy")
    }

    @Test("GC stress, moving objects during resolution, onRelease cleanup, and AOT UBSan parity")
    func gcStressAndAotParity() throws {
        let vm = JSVM()
        vm.heap.gcStress = true

        var releaseCount = 0
        for i in 0..<25 {
            let tmp = try vm.evaluate("({})")
            try vm.defineLazyProperties(
                on: tmp,
                descriptors: [
                    LazyPropertyDescriptor(name: "x"),
                    LazyPropertyDescriptor(name: "y"),
                ],
                onRelease: { releaseCount += 1 }
            ) { vm, _, atomId in
                // Allocate inside resolver under gcStress so the owner moves mid-resolution.
                var acc = 0
                for j in 0..<10 {
                    _ = try vm.allocString("alloc_\(i)_\(j)_\(vm.atomName(atomId))")
                    acc += j
                }
                return .number(Double(acc + i))
            }
            if i % 2 == 0 {
                try vm.setGlobal("__tmp", tmp)
                let v = try vm.evaluate("__tmp.x + __tmp.x")
                #expect(v.asNumber == Double((45 + i) * 2))
                try vm.setGlobal("__tmp", .undefined)
            }
        }
        try vm.collectMajorGC()
        #expect(releaseCount == 25)

        // AOT UBSan parity on an object with lazy properties.
        let aotVm = JSVM()
        let obj = try aotVm.evaluate("({})")
        var aotCalls = 0
        try aotVm.defineLazyProperties(
            on: obj,
            descriptors: [
                LazyPropertyDescriptor(name: "base"),
                LazyPropertyDescriptor(name: "mult"),
            ]
        ) { _, _, atomId in
            aotCalls += 1
            return aotVm.atomName(atomId) == "base" ? .number(10) : .number(3)
        }
        try aotVm.setGlobal("cfg", obj)

        let script = """
            function run(o) {
                let s = 0;
                for (let i = 0; i < 500; i++) {
                    s += o.base + o.mult * i;
                }
                return s;
            }
            run(cfg);
            """
        let expected = (0..<500).reduce(0) { $0 + 10 + 3 * $1 }
        let (aotResult, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        _ = aotLib
        #expect(aotResult.asNumber == Double(expected))
        #expect(aotCalls == 2)
    }

    @Test("Lazy built-ins stay deferred on fresh JSVM, handle delete/overwrite, and survive VMCheckpoint and .chsnap")
    func lazyBuiltinsLifecycleAndSnapshots() throws {
        // 1. Delete / overwrite before materialization across multi-target groups.
        do {
            let vm = JSVM()
            let res = try vm.evaluate("""
                delete globalThis.BigInt;
                const s = (12345n).toString(16);
                const bigIntStillGone = !("BigInt" in globalThis);

                globalThis.Intl = 777;
                const intlDesc = Object.getOwnPropertyDescriptor(globalThis, "Intl");

                delete globalThis.Int8Array;
                const u8 = new Uint8Array([1, 2, 3]);
                const int8StillGone = !("Int8Array" in globalThis);

                const nf = Reflect.construct(Function, ["return 42"])();
                [s, bigIntStillGone, globalThis.Intl, intlDesc.enumerable, u8[2], int8StillGone, nf, typeof Reflect.get].join("|")
                """)
            #expect(vm.readString(res) == "3039|true|777|false|3|true|42|function")
        }

        // 2. Per-constructor laziness on Intl (touching NumberFormat does not break DateTimeFormat / Segmenter).
        do {
            let vm = JSVM()
            let res = try vm.evaluate("""
                const keys = Object.getOwnPropertyNames(Intl);
                const hasAll = keys.includes("NumberFormat") && keys.includes("DateTimeFormat") && keys.includes("Segmenter");
                const formatted = new Intl.NumberFormat("en-US").format(1234);
                delete Intl.Segmenter;
                const segGone = !("Segmenter" in Intl);
                const dtOk = typeof new Intl.DateTimeFormat("en-US").format(new Date(0)) === "string";
                [hasAll, formatted, segGone, dtOk].join("|")
                """)
            #expect(vm.readString(res) == "true|1,234|true|true")
        }

        // 3. Direct host ArrayBuffer allocation works before JS touches TypedArrays.
        do {
            let vm = JSVM()
            let ab = try vm.allocArrayBuffer(byteLength: 16)
            try vm.setGlobal("hostBuf", ab)
            let res = try vm.evaluate("hostBuf instanceof ArrayBuffer && hostBuf.byteLength === 16")
            #expect(res.asBool == true)
        }

        // 4. VMCheckpoint rollback & fork isolate lazy property state (both host & built-ins).
        do {
            let vm = JSVM()
            var hostCount = 0
            let box = try vm.evaluate("({})")
            try vm.defineLazyProperty(on: box, name: "v") { _, _, _ in
                hostCount += 1
                return .number(Double(hostCount * 10))
            }
            try vm.setGlobal("box", box)

            let cp = try vm.checkpoint()
            let first = try vm.evaluate("box.v + box.v")
            #expect(first.asNumber == 20)
            #expect(hostCount == 1)

            try vm.rollback(to: cp)
            let afterRollback = try vm.evaluate("box.v")
            #expect(afterRollback.asNumber == 20)
            #expect(hostCount == 2)

            let fork1 = try cp.fork()
            let fork2 = try cp.fork()
            let f1 = try fork1.evaluate("new Uint8Array([9])[0] + Number(10n)")
            let f2 = try fork2.evaluate("delete globalThis.BigInt; ('BigInt' in globalThis) ? 1 : 0")
            #expect(f1.asNumber == 19)
            #expect(f2.asNumber == 0)
        }

        // 5. .chsnap v1 save/restore with mixed lazy built-in materialization order,
        //    and rejection of unserializable host lazy resolvers.
        do {
            let vm1 = JSVM()
            // Materialize only TypedArrays and Intl.NumberFormat before snapshot; leave BigInt, Reflect, Iterator pending.
            _ = try vm1.evaluate("""
                globalThis.savedU8 = new Uint8Array([5, 6, 7]);
                globalThis.savedFmt = new Intl.NumberFormat("en-US").format(4200);
                """)
            let snapData = try vm1.serializeSnapshot()
            let restored = try JSVM(snapshotData: snapData)
            let check = try restored.evaluate("""
                [
                    savedU8[1],
                    savedFmt,
                    (2n ** 10n).toString(),
                    Reflect.has({ a: 1 }, "a"),
                    Iterator.from([1, 2, 3]).map(x => x * 2).toArray().join(","),
                    typeof Atomics.load,
                    typeof WeakRef,
                    typeof DisposableStack,
                    typeof new Intl.DateTimeFormat("en-US").format(new Date(0)),
                ].join("|")
                """)
            #expect(restored.readString(check) == "6|4,200|1024|true|2,4,6|function|function|function|string")

            let vmWithHostLazy = JSVM()
            let h = try vmWithHostLazy.evaluate("({})")
            try vmWithHostLazy.defineLazyProperty(on: h, name: "k") { _, _, _ in .number(1) }
            try vmWithHostLazy.setGlobal("h", h)
            #expect(throws: Error.self) {
                _ = try vmWithHostLazy.serializeSnapshot()
            }
        }
    }

    @Test("Object.keys roots target across minor GC under 4 KiB nursery and gcStress")
    func objectKeysRootsTargetAcrossSmallNurseryGC() throws {
        let vm = JSVM(nurseryBytes: 4096, oldSemiSpaceBytes: 262_144)
        vm.heap.gcStress = true
        let res = try vm.evaluate(#"""
            let total = 0;
            for (let i = 0; i < 60; i++) {
                const obj = { a: i, b: i + 1, c: i + 2, d: i + 3, e: i + 4 };
                total += Object.keys(obj).length;
            }
            total;
            """#)
        #expect(res.asNumber == 300)
        #expect(vm.heap.minorGCs > 100)
    }
}
