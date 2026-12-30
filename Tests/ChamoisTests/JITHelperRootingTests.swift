import Testing
@testable import Chamois

// JIT code gives JS values to its C helpers as copies, which a moving GC does not update
// (LLP 0002#jit-helper-arguments). These tests make a GC run inside such helpers.
// A small nursery is necessary. With `gcStress`, the fast paths still put a boxed double in the
// nursery without a GC, and thus the slow path of a store does not run.
// The last checks of the script are for faults that are not in the JIT. Builtins kept a value
// across an allocation without a root (the typed array constructor and `from` with an iterable,
// `Object.getOwnPropertyNames` of a function), and a minor GC did not update the cache of
// template objects.
// The expected strings come from Node.js.

private let rootingChecksScript = #"""
    function rootingChecks() {
        const out = [];

        // STORE_CELL: a nested function writes a captured variable, and the value needs a boxed double.
        function lcg(n) {
            let seed = 12345;
            function rnd() { seed = (seed * 16807) % 2147483647; return seed; }
            for (let i = 0; i < n; i++) rnd();
            return seed;
        }
        out.push("lcg: " + [1, 10, 300, 5000, 20000].map(lcg).join(" "));

        function drift(n) {
            let x = 0.5;
            function step() { x = x * 1.5 + 0.25; if (x > 1000) x = x / 1024; return x; }
            for (let i = 0; i < n; i++) step();
            return x;
        }
        out.push("drift: " + [3, 200, 5000, 20000].map(drift).join(" "));

        // STORE_CELL with the check for an uninitialized variable (the variable is declared after the function).
        function late(n) {
            function bump() { total = total * 1.0000001 + 0.5; }
            let total = 0.25;
            for (let i = 0; i < n; i++) bump();
            return total;
        }
        out.push("late: " + [5, 6000].map(late).join(" "));

        // Two captured variables that two closures write.
        function pair(n) {
            let a = 0.5, b = 1.5;
            const fa = () => { a = a + b * 0.001; };
            const fb = () => { b = b * 0.999 + a * 0.01; };
            for (let i = 0; i < n; i++) { fa(); fb(); }
            return a + ":" + b;
        }
        out.push("pair: " + pair(8000));

        // SET_CL_UPVAL: a new closure captures constants that need boxed doubles.
        function mk(x) { const d = x * 1.5 + 0.25; const e = x / 3; return function () { return d + ":" + e; }; }
        let acc = 0;
        for (let i = 0; i < 12000; i++) {
            const r = mk(i)();
            acc = (acc * 31 + r.length + r.charCodeAt(r.length - 1)) % 1000003;
        }
        out.push("capture: " + mk(7)() + " " + acc);

        // A method call where a getter that allocates gives the method.
        class K {
            constructor(v) { this.v = v; }
            get m() { const box = [this.v + 0.5]; return function (k) { return this.v + box[0] + k; }; }
        }
        function callM(v) { const k = new K(v); return k.m(1); }
        let sum = 0;
        for (let i = 0; i < 300; i++) sum += callM(i);
        out.push("getter method: " + callM(4) + " " + sum);

        // The same with a proxy as the receiver.
        function callP(v) {
            const p = new Proxy({ v: v }, { get(t, key) { return key === "m" ? function () { return [this.v, t.v].join("/"); } : t[key]; } });
            return p.m();
        }
        let last = "";
        for (let i = 0; i < 50; i++) last = callP(i + 0.5);
        out.push("proxy method: " + last);

        // A typed array from an iterable whose iterator method is a new closure.
        function fromIterable(TA, n) {
            const src = [];
            for (let i = 0; i < n; i++) src.push(i + 0.5);
            const it = {};
            it[Symbol.iterator] = function () { return src[Symbol.iterator](); };
            return Array.prototype.join.call(new TA(it), "|");
        }
        function fromIterable2(TA, n) {
            const src = [];
            for (let i = 0; i < n; i++) src.push(i + 0.25);
            const it = {};
            it[Symbol.iterator] = function () { return src[Symbol.iterator](); };
            return Array.prototype.join.call(TA.from(it), "|");
        }
        const parts = [];
        for (const TA of [Float64Array, Int8Array, Float32Array]) for (let n = 0; n < 4; n++) parts.push(fromIterable(TA, n));
        out.push("typed array from iterable: " + parts.join(","));
        const parts2 = [];
        for (const TA of [Float64Array, Uint16Array]) for (let n = 0; n < 4; n++) parts2.push(fromIterable2(TA, n));
        out.push("typed array from: " + parts2.join(","));

        // The own property names of a new function that has more properties.
        function names(i) {
            const f = function () {};
            f["k" + i] = i;
            f.extra = i + 0.5;
            return Object.getOwnPropertyNames(f).join("|") + "/" + Object.keys(f).join("|");
        }
        let lastNames = "";
        for (let i = 0; i < 40; i++) lastNames = names(i);
        out.push("function property names: " + lastNames);

        // A tagged template gives the same template object for one site, also after a GC.
        function tag(strings) { return strings; }
        function site() { return tag`a${1}b`; }
        const firstSite = site();
        const junk = [];
        for (let i = 0; i < 20000; i++) junk.push({ i: i + 0.5 });
        const secondSite = site();
        out.push("template site: " + [firstSite === secondSite, secondSite[0], secondSite.raw[1], Object.isFrozen(secondSite), junk.length].join(" "));

        return out.join("\n");
    }
    rootingChecks();
    """#

private let rootingChecksExpected = """
    lcg: 207482415 1683198519 930587003 464267265 1557253087
    drift: 2.875 8.28734323427948 61.499228032293544 38.81471553764263
    late: 2.7500006250000752 3001.150179982516
    pair: 1278349805.161751:3458939804.19683
    capture: 10.75:2.3333333333333335 161589
    getter method: 9.5 90150
    proxy method: 49.5/49.5
    typed array from iterable: ,0.5,0.5|1.5,0.5|1.5|2.5,,0,0|1,0|1|2,,0.5,0.5|1.5,0.5|1.5|2.5
    typed array from: ,0.25,0.25|1.25,0.25|1.25|2.25,,0,0|1,0|1|2
    function property names: length|name|prototype|k39|extra/k39|extra
    template site: true a b true 20000
    """

@Suite("JIT Helper Rooting")
struct JITHelperRootingTests {
    private func run(nurseryBytes: Int? = nil, gcStress: Bool = false, jit: Bool) throws -> (output: String, minorGCs: Int) {
        let vm = nurseryBytes.map { JSVM(nurseryBytes: $0, oldSemiSpaceBytes: 4 * 1024 * 1024) } ?? JSVM()
        vm.heap.gcStress = gcStress
        if jit {
            vm.jitEnabled = true
            vm.jitThreshold = 2
        }
        let output = vm.readString(try vm.evaluate(rootingChecksScript)) ?? "<not a string>"
        return (output, vm.heap.minorGCs)
    }

    @Test func interpreterMatchesNode() throws {
        #expect(try run(jit: false).output == rootingChecksExpected)
        #expect(try run(nurseryBytes: 4096, jit: false).output == rootingChecksExpected)
        #expect(try run(nurseryBytes: 32_768, gcStress: true, jit: false).output == rootingChecksExpected)
    }

    @Test(arguments: [4096, 8192, 12_288, 32_768, 65_536, 262_144])
    func jitWithSmallNursery(nurseryBytes: Int) throws {
        let result = try run(nurseryBytes: nurseryBytes, jit: true)
        #expect(result.output == rootingChecksExpected)
        #expect(result.minorGCs > 0)
    }

    @Test func jitWithDefaultNursery() throws {
        #expect(try run(jit: true).output == rootingChecksExpected)
    }

    @Test func jitUnderGCStress() throws {
        #expect(try run(nurseryBytes: 32_768, gcStress: true, jit: true).output == rootingChecksExpected)
    }

    // A small function that pushes to an old array, and that the JIT puts into its callers. The first push
    // after a GC adds the storage of the array to the list of remembered cells and sets a flag in its header.
    @Test(arguments: [(4096, false), (8192, false), (12_288, false), (32_768, false), (32_768, true)])
    func inlinePushKeepsTheHeaderOfOldStorage(nurseryBytes: Int, gcStress: Bool) throws {
        let script = #"""
            var log = [], kept = [], n = 0;
            function add(x) { log.push(x); }
            function fill(i) { add("a" + i); var o = {}; add("b" + i); o.x = i; o.y = {}; add({ i: i }); add("c" + i); add([i]); add(i); return o; }
            function check(rounds, size) {
                var wrong = 0;
                for (var r = 0; r < rounds; r++) {
                    log = [];
                    for (var i = 0; i < size; i++) { var o = fill(i); if (o.x !== i) wrong++; }
                    for (var i = 0; i < size; i++) {
                        var k = i * 6;
                        if (log[k] !== "a" + i || log[k + 1] !== "b" + i || log[k + 2].i !== i || log[k + 3] !== "c" + i || log[k + 4][0] !== i || log[k + 5] !== i) wrong++;
                    }
                }
                return wrong + " " + log.length;
            }
            [check(400, 3), check(20, 60), check(3, 400)].join();
            """#
        for jit in [true, false] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
            vm.jitEnabled = jit
            vm.heap.gcStress = gcStress
            #expect(vm.readString(try vm.evaluate(script)) == "0 18,0 360,0 2400", "JIT: \(jit)")
        }
    }

    // `map` in the C interpreter puts a number that needs a heap double in its result array.
    // The allocation of the heap double can run a GC, and the GC can move the result array.
    // A nursery of 4 KiB holds 256 heap doubles, so each run has a GC in a store.
    @Test(arguments: [4096, 8192, 12_288])
    func mapKeepsEachResultWhenTheStoreRunsAGC(nurseryBytes: Int) throws {
        let script = #"""
            function mapChecks() {
                const out = [];
                for (const n of [3, 100, 255, 256, 257, 600, 900]) {
                    const src = [];
                    for (let i = 0; i < n; i++) src.push(i + 0.5);
                    const r = src.map(function (x) { return x * 1.5; });
                    let bad = 0;
                    for (let i = 0; i < n; i++) if (r[i] !== (i + 0.5) * 1.5) bad++;
                    out.push(n + ":" + r.length + ":" + bad);
                }
                return out.join(" ");
            }
            mapChecks();
            """#
        let expected = "3:3:0 100:100:0 255:255:0 256:256:0 257:257:0 600:600:0 900:900:0"
        for jit in [false, true] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
            if jit {
                vm.jitEnabled = true
                vm.jitThreshold = 2
            }
            #expect(vm.readString(try vm.evaluate(script)) == expected)
            #expect(vm.heap.minorGCs > 0)
        }
        let stress = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
        stress.heap.gcStress = true
        #expect(stress.readString(try stress.evaluate(script)) == expected)
        let aot = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
        let (value, lib) = try aot.evaluateAOT(script, ubsan: true)
        _ = lib
        #expect(aot.readString(value) == expected)
    }

    /// AOT code makes the `arguments` object at the start of the function when the arguments are not in
    /// the register stack (calls from Swift). A GC at that point moves the closure, and then the code
    /// must read the captured variables from the new address.
    @Test func aotReadsTheClosureAgainAfterArgumentsObject() throws {
        let script = #"""
            (function () {
                const make = (log) => function () { return typeof log + arguments.length; };
                const out = [];
                for (let i = 0; i < 20; i++) {
                    out.push(...Object.keys(Object.groupBy([1.5], make([i]))), [1, 2].reduceRight(make([i])));
                    out.push(Reflect.apply(make([i]), null, ["x", { i }]));
                }
                return [...new Set(out)].join();
            })()
            """#
        let bytecode = try JSCompiler.compile(script, moduleName: "aot_arguments")
        let lib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        try withExtendedLifetime(lib) {
            for (nurseryBytes, gcStress) in [(4 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
                vm.heap.gcStress = gcStress
                let loaded = try vm.loadModule(bytecode)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                #expect(vm.readString(try vm.run(loaded)) == "object2,object4")
            }
        }
    }

    /// In a function with a catch block, a direct call must not write its result register to the frame
    /// before the call: `a` is dead at that point, and a GC in `text` does not update it. The bytes of
    /// the strings look like headers of very large cells, so a GC that follows the old pointer fails.
    @Test func aotDoesNotSpillTheResultRegisterOfACall() throws {
        let script = #"""
            (function () {
                const fill = (n) => { const a = []; for (let i = 0; i <= n % 7; i++) a[i] = { n }; return a; };
                const text = (n) => {
                    let size = 0;
                    for (let i = 0; i < 40; i++) size += "\x06\0\0\0kkkk".repeat(12 + (n + i) % 5).length;
                    return size;
                };
                function caught(n) {
                    let sum = 0;
                    try {
                        for (let i = 0; i < n; i++) {
                            const m = i * 2, k = m + 1, a = fill(i);
                            sum += k - m + a[0].n + a.length + text(i);
                        }
                    } catch (e) { return String(e); }
                    return sum;
                }
                function iterated(list) {
                    let sum = 0;
                    for (const x of list) {
                        const m = x * 2, k = m + 1, a = fill(x);
                        sum += k - m + a[0].n + a.length + text(x);
                    }
                    return sum;
                }
                const list = Array.from({ length: 200 }, (_, i) => i);
                return [caught(200), iterated(list), iterated(new Set(list))].join();
            })()
            """#
        let bytecode = try JSCompiler.compile(script, moduleName: "aot_result_register")
        let lib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        try withExtendedLifetime(lib) {
            for (nurseryBytes, gcStress) in [(4 * 1024 * 1024, false), (4096, false), (8192, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
                vm.heap.gcStress = gcStress
                let loaded = try vm.loadModule(bytecode)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                #expect(vm.readString(try vm.run(loaded)) == "916894,916894,916894", "\(nurseryBytes) \(gcStress)")
            }
        }
    }

    @Test func aotMatchesNode() throws {
        let bytecode = try JSCompiler.compile(rootingChecksScript, moduleName: "rooting_checks")
        let lib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        try withExtendedLifetime(lib) {
            for (nurseryBytes, gcStress) in [(4 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
                vm.heap.gcStress = gcStress
                let loaded = try vm.loadModule(bytecode)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                let value = try vm.run(loaded)
                #expect(vm.readString(value) == rootingChecksExpected)
            }
        }
    }
}
