import Chamois
import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

@Suite("Interpreter Quickening, ES6 Super, Static Props, and Collection Fast Paths")
struct InterpreterQuickeningTests {
    private func runModes(_ source: String, gcStress: Bool = true, jit: Bool = true) throws -> [String] {
        var results: [String] = []
        // 1. Default warm interpreter
        do {
            let vm = JSVM()
            let v = try vm.evaluate(source)
            results.append(vm.readString(v) ?? "")
        }
        // 2. Small nursery (4 KiB) to force frequent minor GCs across fast paths
        do {
            let vm = JSVM(nurseryBytes: 4096, oldSemiSpaceBytes: 4 * 1024 * 1024)
            let v = try vm.evaluate(source)
            results.append(vm.readString(v) ?? "")
        }
        // 3. gcStress = true
        if gcStress {
            let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
            vm.heap.gcStress = true
            let v = try vm.evaluate(source)
            results.append(vm.readString(v) ?? "")
        }
        // 4. Opt-in JIT (when supported)
        if jit {
            let vm = JSVM()
            vm.jitEnabled = true
            let v = try vm.evaluate(source)
            results.append(vm.readString(v) ?? "")
        }
        return results
    }

    @Test("Quickened CALL_METHOD_BUILTIN, mega-cache PIC backfill, monkey-patch invalidation, and receiver change")
    func testQuickenedBuiltinMethodsAndInvalidation() throws {
        let js = """
        function hotArrayOps(arr, s) {
            arr.push(s);
            arr.push(s.slice(1, 4));
            return arr.join("|") + ":" + Array.isArray(arr) + ":" + Object.entries({ a: 1, b: 2 }).length;
        }
        // Warm past cold-to-warm promotion (exercises mega-cache PIC backfill + CH_XOP_CALL_METHOD_BUILTIN).
        let last = "";
        for (let i = 0; i < 60; i++) {
            const a = [];
            last = hotArrayOps(a, "hello" + i);
        }

        // Polymorphic receiver switch at quickened builtin site.
        function pushOne(target, x) {
            return target.push(x);
        }
        let polyOut = [];
        for (let i = 0; i < 40; i++) {
            const a = [];
            pushOne(a, i);
            if (i === 39) polyOut.push(a[0]);
        }
        const custom = { log: [], push(x) { this.log.push(x * 10); return this.log.length; } };
        polyOut.push(pushOne(custom, 7), custom.log[0]);

        // Monkey-patch Array.prototype.join after quickening (must invalidate via picEpoch).
        const origJoin = Array.prototype.join;
        function joinSite(a) { return a.join(","); }
        let beforePatch = "";
        for (let i = 0; i < 40; i++) beforePatch = joinSite(["x", "y"]);
        Array.prototype.join = function(sep) { return "patched:" + origJoin.call(this, sep); };
        const afterPatch = joinSite(["x", "y"]);
        Array.prototype.join = origJoin;
        const restored = joinSite(["x", "y"]);

        [last, polyOut.join(","), beforePatch, afterPatch, restored].join(" / ");
        """
        let expected = "hello59|ell:true:2 / 39,1,70 / x,y / patched:x,y / x,y"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Quickened CALL_METHOD_STATIC and closure static properties across inline and overflow slots")
    func testStaticClassMethodsAndOverflowProperties() throws {
        let js = """
        "use strict";
        class Node {
            constructor(id, v) { this.id = id; this.v = v; }
            static m1(x) { return x + 1; }
            static m2(x) { return x + 2; }
            static m3(x) { return x + 3; }
            static m4(x) { return x + 4; }
            static m5(x) { return x + 5; }
            static m6(x) { return x + 6; }
            static create(v) {
                const id = Node.counter++;
                Node.bigCounter += 1.5;
                return new Node(id, Node.m6(v));
            }
        }
        Node.counter = 0;
        Node.p1 = 1; Node.p2 = 2; Node.p3 = 3; Node.p4 = 4;
        Node.p5 = 5; Node.p6 = 6; Node.p7 = 7; Node.p8 = 8;
        Node.bigCounter = 300000000.25; // non-SMI boxed double in overflow slot

        let sum = 0;
        for (let i = 0; i < 60; i++) {
            const n = Node.create(i);
            sum += n.id + n.v;
        }
        // Replace static method after quickening to CH_XOP_CALL_METHOD_STATIC.
        Node.m6 = function(x) { return x * 100; };
        const afterReplace = Node.create(5).v;

        // Frozen class constructor must reject static property write in strict mode.
        class FrozenCls {}
        FrozenCls.a = 1; FrozenCls.b = 2; FrozenCls.c = 3;
        FrozenCls.d = 4; FrozenCls.e = 5; FrozenCls.f = 6;
        function writeF(c, v) { c.f = v; }
        for (let i = 0; i < 40; i++) writeF(FrozenCls, i);
        Object.freeze(FrozenCls);
        let frozeThrew = false;
        try { writeF(FrozenCls, 999); } catch (e) { frozeThrew = e instanceof TypeError; }

        [sum, Node.counter, Node.bigCounter, afterReplace, frozeThrew, FrozenCls.f].join("|");
        """
        let expected = "3900|61|300000091.75|500|true|39"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Derived class super() C fast paths, double-super ReferenceError, TDZ, and dynamic prototype change")
    func testDerivedSuperFastPathsAndEdgeCases() throws {
        let js = """
        "use strict";
        class Base {
            constructor(a, b) {
                this.a = a;
                this.b = b;
            }
        }
        class Mid extends Base {
            tag = "mid";
            constructor(a, b, c) {
                super(a, b);
                this.c = c;
            }
        }
        class Leaf extends Mid {
            constructor(x) {
                super(x, x + 1, x + 2);
                const getter = () => this.a + this.b + this.c;
                this.total = getter();
            }
        }
        let acc = 0;
        for (let i = 0; i < 80; i++) {
            const o = new Leaf(i);
            acc += o.total + (o.tag === "mid" ? 1 : 0);
        }

        // Double super() must still throw ReferenceError even after warm quickening.
        class DoubleSuper extends Base {
            constructor(dup) {
                super(1, 2);
                if (dup) super(3, 4);
            }
        }
        for (let i = 0; i < 40; i++) new DoubleSuper(false);
        let doubleThrew = false;
        try { new DoubleSuper(true); } catch (e) { doubleThrew = e instanceof ReferenceError; }

        // Reading `this` before super() must throw ReferenceError.
        class TdzThis extends Base {
            constructor(bad) {
                if (bad) return this;
                super(1, 2);
            }
        }
        for (let i = 0; i < 40; i++) new TdzThis(false);
        let tdzThrew = false;
        try { new TdzThis(true); } catch (e) { tdzThrew = e instanceof ReferenceError; }

        // Dynamic Object.setPrototypeOf on derived constructor changes super target.
        class AltBase {
            constructor(x) { this.alt = x * 10; }
        }
        class Swappable extends Base {
            constructor(x) { super(x, 0); }
        }
        let beforeSwap = 0;
        for (let i = 0; i < 40; i++) beforeSwap = new Swappable(3).a;
        Object.setPrototypeOf(Swappable, AltBase);
        const afterSwap = new Swappable(3).alt;

        [acc, doubleThrew, tdzThrew, beforeSwap, afterSwap].join("|");
        """
        let expected = "9800|true|true|3|30"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Global lexical SET_GLOBAL handles SMI, owned boxed double overwrite, write barriers, const, and TDZ")
    func testGlobalLexSetFastPaths() throws {
        let js = """
        "use strict";
        let gNum = 0;
        let gObj = null;
        const gConst = 42;
        function bump(n) {
            for (let i = 0; i < n; i++) {
                gNum += 10000000.25;
            }
        }
        // Cross SMI -> owned boxed double -> repeated in-place double overwrites.
        bump(60);
        const afterDoubles = gNum;
        // Write nursery object into old-gen globalLexEnv (exercises write barrier) and allocate to trigger GC.
        function setObj(v) { gObj = v; }
        for (let i = 0; i < 60; i++) {
            setObj({ k: i, s: "item" + i });
        }
        // Force allocation churn to verify gObj survived GC via write barrier.
        let junk = [];
        for (let i = 0; i < 200; i++) junk.push({ a: i, b: "pad" + i });

        let constThrew = false;
        try { gConst = 99; } catch (e) { constThrew = e instanceof TypeError; }

        let tdzThrew = false;
        try { laterLet = 5; } catch (e) { tdzThrew = e instanceof ReferenceError; }
        let laterLet = 10;

        [afterDoubles, gObj.k, gObj.s, constThrew, tdzThrew, laterLet].join("|");
        """
        let expected = "600000015|59|item59|true|true|10"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Map and Set C fast paths: first-use collCache, tombstone reuse, delete, forEach mutations, and GC")
    func testMapAndSetFastPathsAndForEachMutations() throws {
        let js = """
        "use strict";
        // 1. Fresh Map/Set first-call C path + tombstone reuse + string lengths 0..34 + objects + -0/NaN
        const m = new Map();
        const objs = [];
        for (let i = 0; i < 50; i++) {
            const o = { idx: i };
            objs.push(o);
            m.set(o, i);
        }
        // Delete half, reinsert to exercise single-probe firstDeleted slot reuse.
        let delTrue = 0, delFalse = 0;
        for (let i = 0; i < 50; i += 2) {
            if (m.delete(objs[i])) delTrue++;
            if (!m.delete(objs[i])) delFalse++;
        }
        for (let i = 0; i < 50; i += 2) {
            m.set(objs[i], i * 2);
        }
        let objSum = 0;
        for (let i = 0; i < 50; i++) objSum += m.get(objs[i]);

        // String keys across lengths 0, 1, 7, 8, 9, 15, 16, 17, 33 (inline + memcmp paths)
        const sm = new Map();
        const strs = ["", "a", "1234567", "12345678", "123456789", "0123456789abcde", "0123456789abcdef", "0123456789abcdefX", "0123456789abcdef0123456789abcdefZ"];
        for (let i = 0; i < strs.length; i++) sm.set(strs[i], i + 1);
        let strSum = 0;
        for (let i = 0; i < strs.length; i++) {
            const fresh = ("_" + strs[i]).slice(1); // force distinct string cell
            strSum += sm.get(fresh);
        }

        // 2. Map.prototype.forEach mutations during iteration + custom thisArg + GC
        const mf = new Map([["a", 1], ["b", 2], ["c", 3]]);
        const visited = [];
        const ctx = { tag: "M" };
        function runMapForEach(target) {
            target.forEach(function(v, k, self) {
                visited.push(this.tag + ":" + k + "=" + v + ":" + (self === target));
                if (k === "a") {
                    target.delete("b"); // unvisited deleted entry must be skipped
                    target.set("d", 4); // newly added entry must be visited
                }
                if (k === "c") {
                    // Allocate inside callback to stress rooting
                    const tmp = { x: k, y: v };
                    if (tmp.y !== 3) throw new Error("bad");
                }
            }, ctx);
        }
        // Warm up forEach site first on small maps, then run mutation test.
        for (let i = 0; i < 40; i++) {
            const wm = new Map([["x", i]]);
            let s = 0;
            wm.forEach((v) => { s += v; });
        }
        runMapForEach(mf);

        // 3. Set.prototype.delete + Set.prototype.forEach with clear() during iteration
        const st = new Set([10, 20, 30, 40]);
        const sDel1 = st.delete(20);
        const sDel2 = st.delete(20);
        const setVisited = [];
        for (let i = 0; i < 40; i++) {
            const ws = new Set([1, 2]);
            let acc = 0;
            ws.forEach((v1, v2) => { acc += v1 + v2; });
        }
        st.forEach((v1, v2, self) => {
            setVisited.push(v1 + ":" + (v1 === v2) + ":" + (self === st));
            if (v1 === 30) st.clear(); // must stop immediately before 40
        });

        // 4. Exception propagation & non-callable TypeError in Map/Set forEach
        let errCaught = false;
        try {
            new Map([["k", 1]]).forEach(() => { throw new RangeError("boom"); });
        } catch (e) { errCaught = e instanceof RangeError; }
        let nonCallCaught = false;
        try {
            new Set([1]).forEach(123);
        } catch (e) { nonCallCaught = e instanceof TypeError; }

        [delTrue, delFalse, objSum, strSum, visited.join(","), sDel1, sDel2, setVisited.join(","), errCaught, nonCallCaught].join("|");
        """
        let expected = "25|25|1825|45|M:a=1:true,M:c=3:true,M:d=4:true|true|false|10:true:true,30:true:true|true|true"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Quickened GET_ELEM_BYVAL / SET_ELEM_BYVAL, numeric deopt, frozen reject, and small-string join/concat")
    func testByValQuickeningAndSmallStringCopy() throws {
        let js = """
        "use strict";
        function getK(o, k) { return o[k]; }
        function setK(o, k, v) { o[k] = v; }

        const dict = { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, longerPropKeyName: 7 };
        let sum = 0;
        const keys = ["a", "b", "c", "d", "e", "f", "longerPropKeyName", "missingKey"];
        for (let i = 0; i < 60; i++) {
            const k = keys[i % keys.length];
            const v = getK(dict, k);
            if (v !== undefined) sum += v;
            setK(dict, "f", i);
        }
        // Revert from BYVAL back to numeric array indexing at the same call sites.
        const arr = [10, 20, 30];
        setK(arr, 1, 200);
        const arrHit = getK(arr, 1);

        // Frozen object at quickened BYVAL set site must throw TypeError in strict mode.
        const fz = Object.freeze({ a: 1 });
        let fzThrew = false;
        try { setK(fz, "a", 2); } catch (e) { fzThrew = e instanceof TypeError; }

        // Exercise ch_copy_small_bytes across lengths 0..20 in both join and string concat.
        const parts = ["", "a", "bc", "def", "ghij", "klmno", "pqrstu", "vwxyz01", "23456789", "ABCDEFGHI", "0123456789abcdef", "0123456789abcdefXYZ"];
        const joined = parts.join("-");
        let cat = "";
        for (let i = 0; i < parts.length; i++) {
            cat = cat + parts[i];
        }
        const okJoin = joined === "-a-bc-def-ghij-klmno-pqrstu-vwxyz01-23456789-ABCDEFGHI-0123456789abcdef-0123456789abcdefXYZ";
        const okCat = cat === "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHI0123456789abcdef0123456789abcdefXYZ";

        [sum, dict.f, arrHit, fzThrew, okJoin, okCat].join("|");
        """
        let expected = "360|59|200|true|true|true"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Fuel budget enforcement across quickened CALL_METHOD_BUILTIN and CALL_BUILTIN")
    func testFuelEnforcementWithQuickenedCalls() throws {
        let vm = JSVM()
        // Warm up without fuel first so sites quicken to CH_XOP_CALL_METHOD_BUILTIN / CH_XOP_CALL_BUILTIN.
        _ = try vm.evaluate("""
        class P { constructor(x) { this.x = x; } }
        class C extends P { constructor(x) { super(x); } }
        function loop(n) {
            const a = [];
            for (let i = 0; i < n; i++) {
                a.push(i);
                new C(i);
            }
            return a.length;
        }
        loop(40);
        """)
        vm.setFuelBudget(200)
        var hitBudget = false
        do {
            _ = try vm.evaluate("loop(100000);")
        } catch let err as VMError {
            if case .outOfFuel = err { hitBudget = true }
        }
        #expect(hitBudget)
    }
}
