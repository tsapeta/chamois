import CChamoisABI
import Chamois
import ChamoisCore
@_spi(ChamoisInternal) @testable import ChamoisVM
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

    /// A `===` or `!==` of two different string cells and the jump after it are one instruction
    /// (`CH_TC_FUSED_STRICT_JUMP`). The expected string is the output of Node.js.
    @Test("=== and !== of strings with a jump match Node.js (all string kinds, backward jumps, debug statements, AOT with UBSan)")
    func testStrictStringCompareAndJump() throws {
        let js = #"""
            (function () {
              function join(a, b) { return [a, b].join(""); }
              function chain(text, n) { var s = ""; for (var i = 0; i < n; i++) s += text; return s; }
              // One function for each pair of compare and jump. Each has the four forms of the pair.
              function probe(a, b) {
                var r = "";
                if (a === b) r += "E"; else r += "e";
                if (a !== b) r += "N"; else r += "n";
                r += a === b || r === "" ? "T" : "F";
                r += a !== b || r === "" ? "U" : "G";
                // Backward jumps: the pair is the condition at the end of the loop.
                var i = 0;
                do { i++; } while (a !== b && i < 3);
                var j = 0;
                do { j++; if (j === 3) break; } while (a === b);
                // The value of the comparison stays in use after the jump.
                var kept = a === b;
                if (kept) r += "k";
                return r + i + j + (kept === (a === b));
              }
              // Scans that end when two strings with different cells have equal contents.
              function scan(list, key) {
                var i = 0;
                while (list[i] !== key) i++;
                return i;
              }
              function scanDo(list, key) {
                var i = -1;
                do { i++; } while (list[i] !== key);
                return i;
              }
              function countEqual(list, key) {
                var n = 0;
                for (var i = 0; i < list.length; i++) { if (list[i] === key) n++; }
                return n;
              }
              var eight = "abcdefgh", nine = "abcdefghi", long1 = "abcdefghijklmnopqrstuvwxyz0123456789";
              var view = chain("0123456789", 60), view2 = chain("0123456789", 60), accents = chain("é", 400), accents2 = chain("é", 400);
              var cases = [
                ["", ""], ["", "a"], ["a", "a"], ["a", "b"], ["ab", "a"], ["ab", join("a", "b")], ["ab", join("a", "c")],
                [eight, join("abcd", "efgh")], [eight, join("abcd", "efgx")], [nine, join("abcd", "efghi")], [nine, join("abcd", "efghx")], [nine, eight],
                [long1, join(long1.slice(0, 20), long1.slice(20))], [long1, join(long1.slice(0, 20), long1.slice(20, 35) + "x")],
                [view, view2], [view, view2 + "x"], [view + "x", view2 + "x"], [view, view2.slice(0, 600)], [view + "y", view2 + "x"], [view, long1],
                [accents, accents2], [accents + "x", accents2 + "y"], ["é", join("", "é")], ["é", "e"], ["é", "e\u0301"], ["\ud83d", "\ud83d\ude00"],
                [join("\ud83d", "\ude00"), "😀"], ["\ud800", join("", "\ud800")], ["\ud800", "\ud801"], ["a\u0000", "a"], ["a\u0000b", join("a\u0000", "b")],
                ["1", 1], [1, 1], [1, 1.5], [0, -0], [NaN, NaN], [null, undefined], [null, null], [true, "true"], [true, true],
                [10n, 10n], [10n, 11n], [2n ** 80n, 2n ** 80n], [10n, "10"], [Symbol.iterator, Symbol.iterator], [Symbol("a"), "a"],
                ["x", new String("x")], [cases, cases], [{}, {}], [[], ""],
              ];
              var out = [];
              for (var round = 0; round < 8; round++) {
                out.length = 0;
                for (var k = 0; k < cases.length; k++) out.push(probe(cases[k][0], cases[k][1]) + probe(cases[k][1], cases[k][0]));
              }
              var names = [];
              for (var i = 0; i < 60; i++) names.push(join("name-of-entry-", i), join("k", i), join("é", i));
              names.push(view + "z");
              var sums = [0, 0, 0];
              for (var i = 0; i < 60; i++) {
                sums[0] += scan(names, "name-of-entry-" + i) + scan(names, "k" + i) + scan(names, "é" + i);
                sums[1] += scanDo(names, "name-of-entry-" + i) + scanDo(names, "k" + i) + scanDo(names, "é" + i);
                sums[2] += countEqual(names, "k" + (i % 70)) + countEqual(names, "missing" + i);
              }
              sums.push(scan(names, view2 + "z"), scanDo(names, view2 + "z"), countEqual(names, view2 + "z"));
              return out.join(" ") + "|" + sums.join(",");
            })();
            """#
        let expected = #"""
            EnTGk13trueEnTGk13true eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true eNFU31trueeNFU31true EnTGk13trueEnTGk13true \#
            eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true eNFU31trueeNFU31true \#
            EnTGk13trueEnTGk13true eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true EnTGk13trueEnTGk13true EnTGk13trueEnTGk13true \#
            eNFU31trueeNFU31true eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true eNFU31trueeNFU31true \#
            eNFU31trueeNFU31true EnTGk13trueEnTGk13true EnTGk13trueEnTGk13true eNFU31trueeNFU31true eNFU31trueeNFU31true EnTGk13trueEnTGk13true \#
            eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true eNFU31trueeNFU31true \#
            EnTGk13trueEnTGk13true eNFU31trueeNFU31true EnTGk13trueEnTGk13true EnTGk13trueEnTGk13true eNFU31trueeNFU31true EnTGk13trueEnTGk13true \#
            eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true eNFU31trueeNFU31true EnTGk13trueEnTGk13true eNFU31trueeNFU31true \#
            eNFU31trueeNFU31true|16110,16110,60,180,180,1
            """#
        for (mode, result) in try runModes(js).enumerated() { #expect(result == expected, "mode \(mode)") }

        let aotVM = JSVM()
        let (value, library) = try aotVM.evaluateAOT(js, moduleName: "strict_string_jump", ubsan: true)
        withExtendedLifetime(library) { #expect(aotVM.readString(value) == expected) }

        // With a fuel limit or debug statements, a backward jump goes through the plain jump instruction.
        let fuelVM = JSVM()
        fuelVM.setFuelBudget(50_000_000)
        #expect(fuelVM.readString(try fuelVM.evaluate(js)) == expected)
        let debugVM = JSVM()
        let debugModule = try JSCompiler.compile(js, moduleName: "debug.js", debugStatements: true)
        #expect(debugVM.readString(try debugVM.run(debugVM.loadModule(debugModule, sourceURL: "debug.js"))) == expected)
    }

    @Test("A loop that is only a string comparison and a backward jump stops when the fuel ends")
    func testFuelLimitOfStringCompareLoop() throws {
        for loop in ["do {} while (a === b);", "do {} while (a !== c);", "while (a === b) {}", "while (a !== c) {}"] {
            let vm = JSVM()
            vm.setFuelBudget(20_000)
            var hitBudget = false
            do {
                _ = try vm.evaluate("(function () { var a = 'ab', b = ['a', 'b'].join(''), c = ['a', 'c'].join(''); \(loop) })();")
            } catch let error as VMError {
                if case .outOfFuel = error { hitBudget = true }
            }
            #expect(hitBudget, "\(loop)")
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

    @Test("Quickened CALL_METHOD_MAP_GET / MAP_SET: growth without rehash, GC refresh, string/number/object/special keys, monkey-patch, and receiver switch")
    func testQuickenedMapGetSetEdgeCases() throws {
        let js = """
        "use strict";
        function mset(m, k, v) { return m.set(k, v); }
        function mget(m, k) { return m.get(k); }

        // 1. Growth across multiple power-of-2 rebuilds with objects, closures, numbers (-0/+0/NaN),
        //    and fresh/long strings (> 64 bytes -> external string fallback + inline string hashing).
        const m = new Map();
        const objs = [];
        const fns = [];
        for (let i = 0; i < 120; i++) {
            const o = { id: i };
            const f = () => i;
            objs.push(o);
            fns.push(f);
            if (mset(m, o, i + 1) !== m) throw new Error("set return");
            mset(m, f, i * 10);
            mset(m, "k_" + i, i * 2);
            mset(m, i + 1000, i * 3);
        }
        // Long string (> 64 bytes) and external-like concat, plus -0 / +0 / NaN / Symbol / BigInt.
        const longKey = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_extra";
        const longKeyCopy = ("_" + longKey).slice(1);
        mset(m, longKey, 777);
        mset(m, +0, "firstZero");
        mset(m, -0, "zero");
        mset(m, NaN, "nanVal");
        const sym = Symbol("s");
        mset(m, sym, "symVal");
        mset(m, 123n, "biVal");

        // Trigger allocation churn to force minor GC relocation of nursery object/closure keys.
        const churn = [];
        for (let i = 0; i < 300; i++) churn.push({ a: i, s: "churn" + i });

        let objAcc = 0, fnAcc = 0, strAcc = 0, numAcc = 0;
        for (let i = 0; i < 120; i++) {
            objAcc += mget(m, objs[i]);
            fnAcc += mget(m, fns[i]);
            strAcc += mget(m, ("x" + "k_" + i).slice(1));
            numAcc += mget(m, i + 1000);
        }
        // Update existing keys & delete + reinsert tombstones through quickened sites.
        mset(m, objs[5], 9999);
        const updated = mget(m, objs[5]);
        m.delete(objs[6]);
        const afterDel = mget(m, objs[6]);
        mset(m, objs[6], 8888);
        const reinserted = mget(m, objs[6]);

        const specials = [
            mget(m, longKeyCopy),
            mget(m, +0),
            mget(m, -0),
            mget(m, NaN),
            mget(m, sym),
            mget(m, 123n),
            mget(m, "absent") === undefined
        ].join(",");

        // 2. Monkey-patch Map.prototype.get and Map.prototype.set after quickening.
        const origGet = Map.prototype.get;
        const origSet = Map.prototype.set;
        Map.prototype.get = function(k) { return "patched:" + origGet.call(this, k); };
        const patchedGet = mget(m, objs[0]);
        let setPatched = 0;
        Map.prototype.set = function(k, v) { setPatched++; return origSet.call(this, k, v); };
        mset(m, objs[0], 42);
        Map.prototype.get = origGet;
        Map.prototype.set = origSet;
        const restoredGet = mget(m, objs[0]);

        // 3. Receiver switch at quickened Map site (custom object with get/set methods).
        const fake = { d: {}, set(k, v) { this.d[k] = v; return this; }, get(k) { return this.d[k]; } };
        mset(fake, "z", 123);
        const fakeVal = mget(fake, "z");

        [objAcc, fnAcc, strAcc, numAcc, updated, afterDel === undefined, reinserted, specials, patchedGet, setPatched, restoredGet, fakeVal].join("|");
        """
        let expected = "7260|71400|14280|21420|9999|true|8888|777,zero,zero,nanVal,symVal,biVal,true|patched:1|1|42|123"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Inline 1-arg Math.* in CALL_METHOD_BUILTIN: -0, negative sqrt, NaN, coercion, and monkey-patch")
    func testInlineMathUnaryMethods() throws {
        let js = """
        "use strict";
        function runMath(x) {
            return Math.sqrt(x) + Math.floor(x) + Math.ceil(x) + Math.abs(x) + Math.trunc(x);
        }
        let acc = 0;
        for (let i = 0; i < 60; i++) acc += runMath(6.25);

        function sq(x) { return Math.sqrt(x); }
        function fl(x) { return Math.floor(x); }
        function ab(x) { return Math.abs(x); }
        for (let i = 0; i < 40; i++) { sq(9); fl(3.7); ab(-2.5); }

        const negZeroSqrt = Object.is(sq(-0), -0);
        const negSqrtNan = Number.isNaN(sq(-1));
        const nanSqrt = Number.isNaN(sq(NaN));
        const infSqrt = sq(Infinity) === Infinity;
        const coerced = sq({ valueOf() { return 16; } });
        const noArgNan = Number.isNaN(sq());
        const negZeroFloor = Object.is(fl(-0), -0);
        const posZeroAbs = Object.is(ab(-0), 0);

        const origSqrt = Math.sqrt;
        Math.sqrt = (x) => x * 2;
        const patched = sq(5);
        Math.sqrt = origSqrt;
        const restored = sq(25);

        [acc, negZeroSqrt, negSqrtNan, nanSqrt, infSqrt, coerced, noArgNan, negZeroFloor, posZeroAbs, patched, restored].join("|");
        """
        let expected = "1665|true|true|true|true|4|true|true|true|10|5"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("ASCII ChStringInlineCell.pad cached atomId: >32B keys, prototype setters, lazy props, non-ASCII UTF-16 length, and checkpoint rollback")
    func testCachedAsciiAtomDynamicElementPaths() throws {
        let js = """
        "use strict";
        function getE(o, k) { return o[k]; }
        function setE(o, k, v) { o[k] = v; }

        // Long ASCII keys (> 32 bytes, beyond ChByValEntry's 32-byte limit) across inline and overflow slots.
        const k1 = "very_long_property_key_name_exceeding_32_bytes_alpha_001";
        const k2 = "very_long_property_key_name_exceeding_32_bytes_beta_002";
        const k3 = "very_long_property_key_name_exceeding_32_bytes_gamma_003";
        const k4 = "very_long_property_key_name_exceeding_32_bytes_delta_004";
        const k5 = "very_long_property_key_name_exceeding_32_bytes_epsilon_005";
        const kMissing = "very_long_property_key_name_exceeding_32_bytes_missing_999";

        const obj = {};
        setE(obj, k1, 1); setE(obj, k2, 2); setE(obj, k3, 3); setE(obj, k4, 4); setE(obj, k5, 5);
        let sum = 0;
        for (let i = 0; i < 60; i++) {
            setE(obj, k5, i);
            sum += getE(obj, k1) + getE(obj, k5) + (getE(obj, kMissing) === undefined ? 1 : 0);
        }

        // Prototype data property read + prototype setter must NOT be bypassed by CH_PIC_ADD_INLINE_PROTO.
        const setterLog = [];
        const proto = {
            [k1]: 100,
            set [k2](v) { setterLog.push(v); }
        };
        function makeAndSet(p, k, v) {
            const o = Object.create(p);
            o[k] = v;
            return o;
        }
        // Warm add-property cache on plain Object.prototype first, then test proto with setter.
        for (let i = 0; i < 40; i++) makeAndSet(Object.prototype, k2, i);
        const withSetter = makeAndSet(proto, k2, 42);
        const protoRead = getE(Object.create(proto), k1);
        const ownAfterSetter = Object.prototype.hasOwnProperty.call(withSetter, k2);

        // Non-ASCII strings must still cache UTF-16 length in pad accurately (unrelated to ASCII atom cache).
        const nonAscii = "caf\\u00e9\\uD83D\\uDE80";
        const nonAsciiObj = { [nonAscii]: 88 };
        const nonAsciiLen1 = nonAscii.length;
        const nonAsciiVal = getE(nonAsciiObj, nonAscii);
        const nonAsciiLen2 = nonAscii.length;

        // Object.keys produces strings via allocStringFromAtom (pre-stamped pad) that must read accurately.
        const src = { alpha: 10, beta: 20, gamma: 30, delta: 40, epsilon: 50 };
        const ks = Object.keys(src);
        let keySum = 0;
        for (let i = 0; i < 40; i++) {
            for (let j = 0; j < ks.length; j++) keySum += getE(src, ks[j]);
        }

        [sum, setterLog.join(","), protoRead, ownAfterSetter, nonAsciiLen1, nonAsciiVal, nonAsciiLen2, keySum].join("|");
        """
        let expected = "1890|42|100|false|6|88|6|6000"
        for out in try runModes(js) {
            #expect(out == expected)
        }

        // Checkpoint / rollback coherence: an old-gen ASCII string stamped with a post-checkpoint atomId
        // must have its pad reverted alongside AtomTable rollback so a new post-rollback atom cannot collide.
        let vm = JSVM()
        _ = try vm.evaluate("""
        globalThis.preKey = "post_checkpoint_only_ascii_key_long_enough_for_test";
        globalThis.target = {};
        """)
        let cp = try vm.checkpoint()
        // Intern preKey after checkpoint (stamps pad on old-gen preKey cell).
        let afterFirst = try vm.evaluate("""
        target[preKey] = 111;
        target[preKey];
        """)
        #expect(afterFirst.asNumber == 111)

        try vm.rollback(to: cp)
        // After rollback, intern a DIFFERENT key first so it takes the atomId that preKey used to hold.
        let afterRollback = try vm.evaluate("""
        const other = "different_key_reusing_atom_id_slot_after_rollback";
        target[other] = 222;
        const vOther = target[other];
        const vPreBefore = target[preKey];
        target[preKey] = 333;
        [vOther, vPreBefore === undefined, target[preKey], target[other]].join("|");
        """)
        #expect(vm.readString(afterRollback) == "222|true|333|222")
    }

    @Test("Unboxing non-mutated hoisted function captures preserves recursion, mutation, destructuring, duplicates, and TDZ")
    func testHoistedFuncDeclCaptureUnboxing() throws {
        let js = """
        "use strict";
        // 1. Read-only leaf helper captured by later hoisted functions (unboxed).
        function caseReadOnly() {
            function leaf(x) { return x * 3; }
            function caller(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += leaf(i);
                return s;
            }
            return caller(10);
        }

        // 2. Mutual recursion (forward reference must keep second function boxed).
        function caseMutual() {
            function isEven(n) { return n === 0 ? true : isOdd(n - 1); }
            function isOdd(n) { return n === 0 ? false : isEven(n - 1); }
            return isEven(10) + ":" + isOdd(11);
        }

        // 3. Self recursion (must stay boxed).
        function caseSelf() {
            function fact(n) { return n <= 1 ? 1 : n * fact(n - 1); }
            return fact(6);
        }

        // 4. Reassignment via direct assignment and array/object destructuring (must stay boxed).
        function caseReassign() {
            function f() { return 1; }
            function g() { return 2; }
            function h() { return 3; }
            function callAll() { return f() + g() + h(); }
            const before = callAll();
            f = () => 10;
            [g] = [() => 20];
            ({ h } = { h: () => 30 });
            return before + ":" + callAll();
        }

        // 5. Duplicate function declaration and parameter shadowing (must stay boxed).
        function caseDupAndParam(p) {
            function d() { return 1; }
            function callD() { return d(); }
            function d() { return 2; }
            function p() { return 9; }
            function callP() { return p(); }
            return callD() + ":" + callP();
        }

        // 6. Hoisted function capturing later const/let preserves TDZ before initialization.
        function caseTdz() {
            function readC() { return laterConst; }
            let threw = false;
            try { readC(); } catch (e) { threw = e instanceof ReferenceError; }
            const laterConst = 77;
            return threw + ":" + readC();
        }

        [caseReadOnly(), caseMutual(), caseSelf(), caseReassign(), caseDupAndParam(0), caseTdz()].join("|");
        """
        let expected = "135|true:true|720|6:60|2:9|true:77"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Multi-key object rest, multi-source Object.assign, Object.values, Object.create, and hasOwnProperty.call fast paths")
    func testRealWorldObjectFastPaths() throws {
        let js = """
        "use strict";
        // 1. Multi-key object rest (4 excluded keys, >4 inline props with overflow + boxed doubles).
        function splitProps(p) {
            const { id, className, style, children, ...rest } = p;
            return { id, rest };
        }
        let restSum = 0;
        let boxedOk = true;
        for (let i = 0; i < 40; i++) {
            const src = {
                id: i, className: "row", style: null, children: "hi",
                a: i + 1, b: 300000000.25 + i, c: "v" + i, d: true, e: i * 2, f: i * 3
            };
            const out = splitProps(src);
            out.rest.b = 999.5; // Must not mutate src.b (boxed double unshared).
            if (src.b !== 300000000.25 + i) boxedOk = false;
            restSum += out.id + out.rest.a + out.rest.e + out.rest.f;
        }
        // Getter on source must still execute.
        let getterRan = 0;
        const withGetter = { id: 1, className: "c", style: 0, children: 0, get x() { getterRan++; return 42; } };
        const { id: _id, className: _cn, style: _st, children: _ch, ...fromGetter } = withGetter;

        // 2. Multi-source Object.assign (3+ sources, overwrites, overflow growth, null/undefined).
        let assignSum = 0;
        for (let i = 0; i < 40; i++) {
            const m = Object.assign(
                {},
                { a: i, b: 1, c: 2 },
                null,
                { b: i + 10, d: 300000000.5 + i, e: 4 },
                undefined,
                { e: 5, f: i + 20, g: 7 }
            );
            assignSum += m.a + m.b + m.c + m.e + m.f + m.g;
        }
        // Non-writable target property must still throw TypeError in strict mode.
        const roTarget = {};
        Object.defineProperty(roTarget, "k", { value: 1, writable: false, enumerable: true, configurable: true });
        let roThrew = false;
        try { Object.assign(roTarget, { a: 1 }, { k: 2 }); } catch (e) { roThrew = e instanceof TypeError; }

        // 3. Object.values, Object.create, and Object.prototype.hasOwnProperty.call forwarding.
        const hasOwn = Object.prototype.hasOwnProperty;
        const proto = { inherited: 77 };
        let ocSum = 0;
        let hasOwnCount = 0;
        for (let i = 0; i < 40; i++) {
            const nul = Object.create(null);
            nul.x = i;
            const sub = Object.create(proto);
            sub.own = i + 1;
            if (Object.getPrototypeOf(nul) !== null || sub.inherited !== 77) throw new Error("bad create");
            const vals = Object.values({ a: i, b: 2, c: 3, d: 4, e: 5 });
            ocSum += vals[0] + vals[4] + nul.x + sub.own;
            if (hasOwn.call(sub, "own") && !hasOwn.call(sub, "inherited") && hasOwn.call(nul, "x")) {
                hasOwnCount++;
            }
        }

        [restSum, boxedOk, getterRan, fromGetter.x, assignSum, roThrew, ocSum, hasOwnCount].join("|");
        """
        let expected = "5500|true|1|42|4100|true|2580|40"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Promise.resolve and async/await fast paths preserve spec semantics, multiple reactions, subclasses, and rejections")
    func testPromiseAndAsyncAwaitFastPaths() throws {
        let js = """
        "use strict";
        const log = [];

        // 1. Promise.resolve identity vs subclass vs mutated Promise.prototype.constructor.
        const p1 = Promise.resolve(42);
        const p1Same = Promise.resolve(p1) === p1;
        const pDouble = Promise.resolve(300000000.25);

        class SubPromise extends Promise {}
        const sp = SubPromise.resolve(7);
        const subOk = (sp instanceof SubPromise) && (Promise.resolve(sp) !== sp);

        const customCtorP = Promise.resolve(9);
        Object.defineProperty(customCtorP, "constructor", { value: SubPromise });
        const customCtorDiff = Promise.resolve(customCtorP) !== customCtorP;

        // 2. Multiple .then reactions on a single pending Promise (slot 2 single -> array promotion).
        let resolvePending;
        const pending = new Promise(r => { resolvePending = r; });
        let multiSum = 0;
        pending.then(v => { multiSum += v; });
        pending.then(v => { multiSum += v * 10; });
        pending.then(v => { multiSum += v * 100; });
        resolvePending(3);

        // 3. Hot async/await loop with primitive, resolved Promise, pending Promise, and rejection.
        async function step(n) {
            const a = await n;
            const b = await Promise.resolve(a + 1);
            return b;
        }
        async function runAll() {
            let sum = 0;
            for (let i = 0; i < 60; i++) {
                sum += await step(i);
            }
            const dVal = await pDouble;
            let caught = "";
            try {
                await Promise.reject(new Error("boom"));
            } catch (e) {
                caught = e.message;
            }
            const thenableVal = await { then(res) { res(55, true); } };
            // 4. Multiple concurrent awaits + .then() on the same pending Promise (both resolve & reject).
            let resShared;
            const sharedOk = new Promise(r => { resShared = r; });
            let sharedSum = 0;
            const w1 = (async () => { const v = await sharedOk; sharedSum += v; })();
            const w2 = (async () => { const v = await sharedOk; sharedSum += v * 10; })();
            sharedOk.then(v => { sharedSum += v * 100; });
            resShared(4);
            await w1;
            await w2;

            let rejShared;
            const sharedErr = new Promise((_, j) => { rejShared = j; });
            let rejLog = [];
            const r1 = (async () => { try { await sharedErr; } catch (e) { rejLog.push("a:" + e); } })();
            const r2 = (async () => { try { await sharedErr; } catch (e) { rejLog.push("b:" + e); } })();
            rejShared("E1");
            await r1;
            await r2;

            // 5. Async method capturing `this` plus single-state local inside a loop.
            const objThis = {
                base: 100,
                async compute(n) {
                    let total = 0;
                    for (let i = 0; i < n; i++) {
                        const tmp = await Promise.resolve(i + 1);
                        const doubled = tmp * 2;
                        total += doubled;
                    }
                    return this.base + total;
                }
            };
            const thisRes = await objThis.compute(5);

            log.push([p1Same, subOk, customCtorDiff, multiSum, sum, dVal, caught, thenableVal, sharedSum, rejLog.join(","), thisRes].join("|"));
        }
        runAll();
        globalThis.__done = log;
        """
        let expected = "true|true|true|333|1830|300000000.25|boom|55|444|a:E1,b:E1|130"
        for mode in 0..<4 {
            let vm: JSVM
            if mode == 0 {
                vm = JSVM()
            } else if mode == 1 {
                vm = JSVM(nurseryBytes: 4096, oldSemiSpaceBytes: 4 * 1024 * 1024)
            } else if mode == 2 {
                vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
                vm.heap.gcStress = true
            } else {
                vm = JSVM()
                vm.jitEnabled = true
            }
            _ = try vm.evaluate(js)
            try vm.drainMicrotasks()
            let res = try vm.evaluate("__done[0]")
            #expect(vm.readString(res) == expected)
        }

        // Verify MicrotaskJob.flags (CH_MICROTASK_FLAG_ARG1_TRUE) survives checkpoint(drainMicrotasks: false) + fork().
        let cpVm = JSVM()
        _ = try cpVm.evaluate("""
        globalThis.__cpCaught = "";
        (async () => {
            try { await Promise.reject("SNAP_ERR"); } catch (e) { globalThis.__cpCaught = e; }
        })();
        """)
        let cp = try cpVm.checkpoint(drainMicrotasks: false)
        let forked = try cp.fork()
        try forked.drainMicrotasks()
        #expect(forked.readString(try forked.evaluate("__cpCaught")) == "SNAP_ERR")
        try cpVm.drainMicrotasks()
        #expect(cpVm.readString(try cpVm.evaluate("__cpCaught")) == "SNAP_ERR")
    }

    @Test("Wave 3 C fast paths: trim, string replace, array shift/unshift/splice, parseInt/parseFloat/Number, Date.now, and WeakMap")
    func testWave3StringsArraysNumbersAndWeakMap() throws {
        let js = """
        "use strict";
        // 1. String.prototype.trim & string-search String.prototype.replace.
        let strRes = [];
        for (let i = 0; i < 30; i++) {
            const t1 = "  \\t\\nhello\\r\\v ".trim();
            const t2 = "already".trim();
            const t3 = "   ".trim();
            const t4 = " x ".trim();
            const t5 = "\\u00A0uni\\uFEFF".trim();
            const r1 = "foo-bar-baz".replace("bar", "QUX");
            const r2 = "foo-bar".replace("zzz", "NO");
            const r3 = "abc".replace("", "!");
            const r4 = "a-b".replace("b", "$&$&");
            const r5 = "cafe".replace("a", "A");
            if (i === 29) strRes = [t1, t2, t3.length, t4, t5, r1, r2, r3, r4, r5];
        }

        // 2. Array shift / unshift / splice (PACKED_SV, PACKED_DOUBLE, growth, boxed doubles, holes, species).
        const svArr = ["a", "b", "c", "d"];
        let arrLog = [];
        for (let i = 0; i < 30; i++) {
            const first = svArr.shift();
            svArr.unshift(first + "!");
            const rem = svArr.splice(1, 2, "x" + i, 300000000.25 + i);
            if (i === 29) arrLog.push(rem.length, svArr.length, svArr[2]);
        }
        const dblArr = [1.5, 2.5, 3.5];
        for (let i = 0; i < 20; i++) {
            const d0 = dblArr.shift();
            dblArr.unshift(d0 + 1.0, 0.5);
            const r = dblArr.splice(1, 1);
            if (i === 19) arrLog.push(r[0], dblArr.length, dblArr[0]);
        }
        // Prototype index setter must still be invoked on unshift.
        let setterHit = 0;
        const subArr = [1];
        const protoWithSetter = Object.create(Array.prototype);
        Object.defineProperty(protoWithSetter, "1", { set(v) { setterHit += v; }, configurable: true });
        Object.setPrototypeOf(subArr, protoWithSetter);
        subArr.unshift(9);
        // Custom Symbol.species must still be invoked on splice.
        class CustomArr extends Array {}
        const ca = new CustomArr(1, 2, 3);
        const caRem = ca.splice(1, 1);
        arrLog.push(setterHit, caRem instanceof CustomArr, ca.length);

        // 3. Date.now, Number predicates, Number(x), parseInt, parseFloat edge cases.
        let numLog = [];
        const t0 = Date.now();
        for (let i = 0; i < 30; i++) {
            const a = parseInt("  -128px", 10);
            const b = parseInt("0xff");
            const c = parseInt("0x10", 10);
            const d = Object.is(parseInt("-0"), -0);
            const e = Object.is(parseInt(-0), 0);
            const f = parseInt(1e-7, 10);
            const g = parseFloat("  3.14159px");
            const h = Object.is(parseFloat(-0), 0);
            const k = Object.is(parseFloat("-0"), -0);
            const l = parseFloat("1.5e2");
            const m = Number(" 42.25 ") + Number(true) + Number(null) + Number("");
            const p = Number.isNaN(NaN) && !Number.isNaN("NaN") && Number.isFinite(42) && !Number.isFinite("42") &&
                      Number.isInteger(5.0) && !Number.isInteger(5.5) &&
                      Number.isSafeInteger(9007199254740991) && !Number.isSafeInteger(9007199254740992);
            if (i === 29) numLog = [a, b, c, d, e, f, g, h, k, l, m, p, t0 > 1700000000000];
        }

        // 4. WeakMap C fast paths (get/has/set/delete, symbols, non-weak keys, growth, churn, GC).
        const wm = new WeakMap();
        const keys = [];
        for (let i = 0; i < 60; i++) {
            const k = { id: i };
            keys.push(k);
            wm.set(k, i * 3);
        }
        // Delete half, re-insert, verify compaction & non-weak keys.
        for (let i = 0; i < 30; i++) {
            if (!wm.delete(keys[i])) throw new Error("delete failed");
        }
        const symLocal = Symbol("local");
        const symReg = Symbol.for("reg_wm_test");
        wm.set(symLocal, 777);
        let regThrew = false;
        try { wm.set(symReg, 1); } catch (e) { regThrew = e instanceof TypeError; }
        let wmSum = 0;
        for (let i = 0; i < 60; i++) {
            const k = keys[i];
            if (wm.has(k)) wmSum += wm.get(k);
        }
        // Allocate garbage to force nursery promotion & GC refresh of WeakMap hash table.
        for (let g = 0; g < 500; g++) { const tmp = { g, s: "x" + g }; }
        let wmAfterGC = wm.get(symLocal) + (wm.get(keys[59]) || 0) + (wm.get(123) === undefined ? 1 : 0) + (wm.has("str") ? 10 : 0) + (wm.delete(null) ? 100 : 0);

        [strRes.join(","), arrLog.join(","), numLog.join(","), wmSum, wmAfterGC, regThrew].join(" | ");
        """
        let expected = "hello,already,0,x,uni,foo-QUX-baz,foo-bar,!abc,a-bb,cAfe | 2,4,300000029.25,0.5,3,21.5,1,true,2 | -128,255,0,true,true,1,3.14159,true,true,150,43.25,true,true | 4005 | 955 | true"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Wave 4: template literal concat, quickened call/apply/bound/CALL_THIS/GET_PROP_PRIM, and String/Array C builtins")
    func testWave4TemplateQuickeningAndBuiltins() throws {
        let js = """
        "use strict";
        // 1. Template literals: single-alloc ASCII concat, const primitive elision, strict ES6 evaluation order,
        //    Symbol TypeError, custom toString vs valueOf, non-ASCII, and >32 segments fallback.
        let tplOut = [];
        for (let i = 0; i < 30; i++) {
            const tab = (i & 1) ? "feed" : "profile";
            const u = `https://api.expo.dev/users/${i}?tab=${tab}&page=${i & 15}&ok=${true}&n=${null}&u=${undefined}&z=${-0}`;
            if (i === 29) tplOut.push(u);
        }
        // Evaluation order: obj.toString() MUST run BEFORE second expression's valueOf().
        const order = [];
        const objA = {
            toString() { order.push("A.toString"); return "A"; },
            valueOf() { order.push("A.valueOf"); return 1; }
        };
        const objB = {
            valueOf() { order.push("B.valueOf"); return 7; }
        };
        const ordStr = `p:${objA}:${objB & 15}`;
        // Symbol in template literal must throw TypeError before subsequent expression runs.
        let symOrder = [];
        let symThrew = false;
        try {
            const _ = `${Symbol("x")}${symOrder.push("late")}`;
        } catch (e) {
            symThrew = e instanceof TypeError;
        }
        const uniTpl = `hi ${"caf\\u00e9"} ${1.5}`;
        tplOut.push(ordStr, order.join(","), symThrew, symOrder.length, uniTpl);

        // 2. Quickened Function.prototype.call, apply, bound functions, CALL_THIS, and GET_PROP_PRIM.
        function addWithThis(a, b, c) {
            return this.base + a + b + (c || 0);
        }
        const ctx = { base: 100 };
        const bound1 = addWithThis.bind(ctx, 5);
        const bound0 = addWithThis.bind(ctx);
        const boundMany = addWithThis.bind(ctx, 1, 2, 3, 4);
        const hasOwn = Object.prototype.hasOwnProperty;
        let callSum = 0;
        for (let i = 0; i < 60; i++) {
            callSum += bound1(i, 1) + bound0(i, 2, 3) + boundMany();
            callSum += addWithThis.call(ctx, i, 1, 2);
            callSum += addWithThis.apply(ctx, [i, 2, 3]);
            callSum += Reflect.apply(addWithThis, ctx, [i, 1, 0]);
            if (hasOwn.call(ctx, "base") && !hasOwn.call(ctx, "missing")) callSum += 1;
            const merged = Object.assign({}, { x: i }, { y: 2 });
            callSum += merged.x + merged.y;
        }
        // Polymorphic GET_PROP_PRIM / CALL_THIS fallback when receiver switches to plain object.
        function callApplyProp(target, a) {
            return target.apply(ctx, a);
        }
        let polyRes = 0;
        for (let i = 0; i < 30; i++) {
            polyRes += callApplyProp(addWithThis, [1, 2, 0]);
        }
        polyRes += callApplyProp({ apply(_c, a) { return a[0] * 10; } }, [7]);

        // 3. String trimStart/trimEnd, repeat, lastIndexOf, at.
        let sLog = [];
        for (let i = 0; i < 30; i++) {
            const ts = "  \\tabc  ".trimStart();
            const te = "  abc\\n ".trimEnd();
            const rep1 = "x".repeat(5);
            const rep2 = "ab".repeat(4);
            const rep0 = "ab".repeat(0);
            const lio1 = "bananas".lastIndexOf("an");
            const lio2 = "bananas".lastIndexOf("an", 2);
            const lio3 = "bananas".lastIndexOf("an", NaN);
            const lio4 = "bananas".lastIndexOf("", 3);
            const sat1 = "hello".at(1);
            const sat2 = "hello".at(-1);
            const sat3 = "hello".at(-9);
            if (i === 29) sLog = [ts, te, rep1, rep2, rep0.length, lio1, lio2, lio3, lio4, sat1, sat2, sat3 === undefined];
        }
        let repNegThrew = false;
        try { "a".repeat(-1); } catch (e) { repNegThrew = e instanceof RangeError; }

        // 4. Array at, reverse, fill, lastIndexOf (PACKED_SV, PACKED_DOUBLE, write barriers, holes, proto setters).
        let aLog = [];
        for (let i = 0; i < 30; i++) {
            const d = [1.5, 2.5, 3.5, 4.5];
            d.reverse();
            const da = d.at(-1);
            d.fill(9.5, 1, 3);
            const dlio = d.lastIndexOf(9.5);
            const dlioUndef = d.lastIndexOf(9.5, undefined);
            const s = ["a", "b", "c", "b", "d"];
            s.reverse();
            const sa = s.at(0) + s.at(-2);
            const slio = s.lastIndexOf("b");
            const slioFrom = s.lastIndexOf("b", 2);
            s.fill("z", -2);
            if (i === 29) aLog = [da, d.join(","), dlio, dlioUndef, sa, slio, slioFrom, s.join(",")];
        }
        // Array fill with prototype setter must invoke setter.
        let fillSetterHit = 0;
        const subFill = [1, 2];
        const fillProto = Object.create(Array.prototype);
        Object.defineProperty(fillProto, "0", { set(v) { fillSetterHit += v; }, configurable: true });
        Object.setPrototypeOf(subFill, fillProto);
        delete subFill[0];
        subFill.fill(7, 0, 1);
        // Array reverse with hole must preserve hole.
        const holey = [1, , 3];
        holey.reverse();
        const holePreserved = !(1 in holey) && holey[0] === 3 && holey[2] === 1;

        [tplOut.join("~"), callSum, polyRes, sLog.join(","), repNegThrew, aLog.join("|"), fillSetterHit, holePreserved].join(" || ");
        """
        let expected = "https://api.expo.dev/users/29?tab=feed&page=13&ok=true&n=null&u=undefined&z=0~p:A:7~A.toString,B.valueOf~true~0~hi caf\u{00e9} 1.5 || 48360 || 3160 || abc  ,  abc,xxxxx,abababab,0,3,1,3,3,e,o,true || true || 1.5|4.5,9.5,9.5,1.5|2|-1|db|3|1|d,b,c,z,z || 7 || true"
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Real-world RN/app fast paths: Object.freeze/fromEntries, for..in, Map/Set iter, private fields, replaceAll/pad, and Promise.all")
    func testRealWorldRNAppFastPaths() throws {
        let js = """
        "use strict";
        // 1. Object.freeze & Object.isFrozen: plain, double-freeze, overflow, accessors, and prototype invalidation.
        let freezeSum = 0;
        let freezeReject = false;
        for (let i = 0; i < 40; i++) {
            const s = Object.freeze({ flex: 1, padding: i, color: "#111", opacity: 0.9 });
            const s2 = Object.freeze(s); // double-freeze no-op
            if (s !== s2 || !Object.isFrozen(s) || Object.isFrozen({ a: 1 }) || !Object.isFrozen(42)) {
                throw new Error("bad freeze");
            }
            freezeSum += s.padding;
            if (i === 39) {
                try { s.padding = 999; } catch (e) { freezeReject = e instanceof TypeError; }
            }
        }
        // Freezing an object with an own getter preserves the getter and makes it non-configurable.
        let accCount = 0;
        const accObj = Object.freeze({ get v() { accCount++; return 77; }, a: 1 });
        const accDesc = Object.getOwnPropertyDescriptor(accObj, "v");
        const accOk = accObj.v === 77 && accCount === 1 && accDesc.configurable === false && Object.isFrozen(accObj);
        // Freezing a prototype must invalidate prototype-chain add PICs so writes to child fail in strict mode.
        const fProto = { shared: 10 };
        function writeShared(o, v) { o.shared = v; }
        for (let i = 0; i < 10; i++) writeShared(Object.create(fProto), i);
        Object.freeze(fProto);
        let protoFreezeThrew = false;
        try { writeShared(Object.create(fProto), 99); } catch (e) { protoFreezeThrew = e instanceof TypeError; }

        // 2. Object.fromEntries + CH_PIC_ADD_OVERFLOW (>4 keys) + __proto__ own data property + duplicate keys.
        let feSum = 0;
        for (let i = 0; i < 40; i++) {
            const obj = Object.fromEntries([
                ["a", i], ["b", 2], ["c", 3], ["d", 4], ["e", 5.5], ["f", "ok"], ["a", i + 10]
            ]);
            feSum += obj.a + obj.e + obj.f.length;
        }
        const protoEntry = Object.fromEntries([["__proto__", { hacked: true }], ["k", 1]]);
        const protoEntryOk = Object.getPrototypeOf(protoEntry) === Object.prototype
            && Object.prototype.hasOwnProperty.call(protoEntry, "__proto__")
            && protoEntry.__proto__.hacked === true
            && protoEntry.k === 1;

        // 3. for..in (__ch_for_in_has C fast path) with inline, overflow, mid-loop delete, and non-enumerable change.
        const flatBase = { flex: 1, backgroundColor: "#fff", paddingHorizontal: 16 };
        const flatExtra = { borderRadius: 12, paddingVertical: 12, shadowOpacity: 0.25, borderWidth: 1, marginTop: 8 };
        let flatSum = 0;
        for (let i = 0; i < 40; i++) {
            const out = {};
            for (const k in flatBase) out[k] = flatBase[k];
            for (const k in flatExtra) out[k] = flatExtra[k];
            flatSum += out.flex + out.borderRadius + out.marginTop;
        }
        const mutIn = { a: 1, b: 2, c: 3, d: 4 };
        const seenMut = [];
        for (const k in mutIn) {
            seenMut.push(k);
            if (k === "a") {
                delete mutIn.b;
                Object.defineProperty(mutIn, "c", { enumerable: false });
            }
        }

        // 4. Map & Set C iteration (for..of, spread, mid-loop mutation, extra prop on iterator, cross-receiver guard).
        const m = new Map([["x", 1], ["y", 2], ["z", 3]]);
        const s = new Set(["a", "b", "a", "c"]);
        let collSum = 0;
        for (let i = 0; i < 40; i++) {
            const arr = [...s];
            for (const [k, v] of m) collSum += k.length + v;
            for (const v of s) collSum += v.length;
            collSum += arr.length;
        }
        const mutSet = new Set([1, 2, 3]);
        const mutSetSeen = [];
        for (const v of mutSet) {
            mutSetSeen.push(v);
            if (v === 1) { mutSet.delete(2); mutSet.add(4); }
        }
        const customIt = m.entries();
        customIt.extra = 99;
        const customFirst = customIt.next().value.join(":");
        let crossIterThrew = false;
        try {
            Object.getPrototypeOf(m.entries()).next.call(s.values());
        } catch (e) {
            crossIterThrew = e instanceof TypeError;
        }

        // 5. String replaceAll, padStart, padEnd.
        let strOut = "";
        for (let i = 0; i < 40; i++) {
            const r1 = "a b c d".replaceAll(" ", "-");
            const r2 = "foo$$bar".replaceAll("$$", "X");
            const r3 = "aba".replaceAll("a", "$&!");
            const p1 = String(i).padStart(4, "0");
            const p2 = "hi".padEnd(6, "ab");
            const p3 = "hello".padStart(3, "0");
            if (i === 39) strOut = [r1, r2, r3, p1, p2, p3].join(",");
        }

        // 6. ES6 private fields (#tag define/get/set/in, private method write rejection, Proxy, non-extensible target).
        class BaseP {
            #tag;
            #secret() { return 5; }
            constructor(t) { this.#tag = t; }
            getTag() { return this.#tag; }
            setTag(t) { this.#tag = t; }
            hasTag(o) { return #tag in o; }
            callSecret() { return this.#secret(); }
            tryOverwriteMethod() { this.#secret = 1; }
        }
        class SubP extends BaseP {
            constructor(t, n) { super(t); this.n = n; }
        }
        let privSum = 0;
        for (let i = 0; i < 40; i++) {
            const o = new SubP("v" + i, i);
            o.setTag("w" + i);
            privSum += o.getTag().length + (o.hasTag(o) ? o.n : 0) + o.callSecret();
        }
        const bp = new BaseP("ok");
        let privMethodWriteThrew = false;
        try { bp.tryOverwriteMethod(); } catch (e) { privMethodWriteThrew = e instanceof TypeError; }
        const privInOther = bp.hasTag({});
        class NonExtBase {
            constructor() { Object.preventExtensions(this); }
        }
        class NonExtSub extends NonExtBase {
            #x = 123;
            readX() { return this.#x; }
        }
        const nonExtPriv = new NonExtSub().readX();

        [
            freezeSum, freezeReject, accOk, protoFreezeThrew,
            feSum, protoEntryOk,
            flatSum, seenMut.join(","),
            collSum, mutSetSeen.join(","), customFirst, crossIterThrew,
            strOut,
            privSum, privMethodWriteThrew, privInOther, nonExtPriv
        ].join("|");
        """
        let expected = "780|true|true|true|1480|true|840|a,d|600|1,3,4|x:1|true|a-b-c-d,fooXbar,a!ba!,0039,hiabab,hello|1090|true|false|123"
        for out in try runModes(js) {
            #expect(out == expected)
        }

        // 7. Promise.all C fast path: exact microtask ordering, empty array, rejections, subclasses, monkey-patching.
        let asyncJs = """
        "use strict";
        const log = [];
        const pAll = Promise.all([Promise.resolve(1), Promise.resolve(2), 3]);
        pAll.then(v => log.push("all:" + v.join(",")));
        Promise.resolve().then(() => log.push("t1")).then(() => log.push("t2"));

        const pEmpty = Promise.all([]);
        pEmpty.then(v => log.push("empty:" + v.length));

        const pRej = Promise.all([Promise.resolve(1), Promise.reject("boom")]);
        pRej.catch(e => log.push("rej:" + e));

        class SubP extends Promise {}
        const pSub = SubP.all([Promise.resolve(9)]);
        const subIsSub = pSub instanceof SubP;
        pSub.then(v => log.push("sub:" + v[0]));

        async function hotAll() {
            let total = 0;
            for (let i = 0; i < 40; i++) {
                const res = await Promise.all([
                    Promise.resolve(i),
                    Promise.resolve(i + 1),
                    Promise.resolve(i + 2),
                    i + 3
                ]);
                total += res[0] + res[1] + res[2] + res[3];
            }
            return total;
        }
        hotAll().then(t => {
            // Also verify monkey-patched Promise.resolve bypasses C fast path.
            const origResolve = Promise.resolve;
            let customCalls = 0;
            Promise.resolve = function(x) { customCalls++; return origResolve.call(this, x * 2); };
            Promise.all([1, 2]).then(v => {
                Promise.resolve = origResolve;
                globalThis.__paResult = [subIsSub, t, customCalls, v.join(","), log.join(";")].join("|");
            });
        });
        """
        let expectedAsync = "true|3360|2|2,4|t1;empty:0;all:1,2,3;t2;rej:boom;sub:9"
        for gcStress in [false, true] {
            for jit in [false, true] {
                let vm = JSVM()
                vm.heap.gcStress = gcStress
                vm.jitEnabled = jit
                let mod = try JSCompiler.compile(asyncJs, moduleName: "promise_all_fast.js")
                _ = try vm.run(try vm.loadModule(mod))
                try vm.drainMicrotasks()
                let res = vm.readString(vm.getGlobal("__paResult"))
                #expect(res == expectedAsync)
            }
        }
    }

    @Test("Direct leaf method PIC polymorphism, invalidation, frozen objects, and own shadowing")
    func testDirectLeafMethodPICSoundness() throws {
        let js = """
        function Base() {}
        Base.prototype.isInput = function() { return false; };
        Base.prototype.getCode = function() { return 7; };
        Base.prototype.getVal = function() { return this.val; };
        Base.prototype.reset = function() { this.flag = false; };
        Base.prototype.size = function() { return this.elms.length; };
        Base.prototype.at = function(i) { return this.elms[i]; };
        Base.prototype.isMasked = function() {
            return (this.state & MASK_A) != 0 || (this.state == STATE_B);
        };

        var MASK_A = 4;
        var STATE_B = 2;

        // Two subclasses with identical own-property shapeId but distinct prototypes.
        function SubEdit(v) { this.val = v; this.flag = true; this.elms = [v, v + 1]; this.state = 0; }
        SubEdit.prototype = Object.create(Base.prototype);
        SubEdit.prototype.isInput = function() { return true; };

        function SubStay(v) { this.val = v; this.flag = true; this.elms = [v * 10, v * 10 + 1]; this.state = 2; }
        SubStay.prototype = Object.create(Base.prototype);

        // Non-leaf sibling at same polymorphic callsite.
        function SubComplex(v) { this.val = v; this.flag = true; this.elms = [v]; this.state = 4; }
        SubComplex.prototype = Object.create(Base.prototype);
        SubComplex.prototype.getVal = function() { var s = 0; for (var i = 0; i < 3; i++) s += this.val; return s; };

        function exercise(items) {
            var out = 0;
            for (var r = 0; r < 6; r++) {
                for (var i = 0; i < items.length; i++) {
                    var o = items[i];
                    out += (o.isInput() ? 1 : 0) + o.getCode() + o.getVal() + o.size() + o.at(0) + (o.isMasked() ? 1 : 0);
                    o.reset();
                }
            }
            return out;
        }

        var e = new SubEdit(3);
        var s = new SubStay(4);
        var c = new SubComplex(5);
        var r1 = exercise([e, s, c]);
        var flags1 = [e.flag, s.flag, c.flag].join(",");

        // Out-of-bounds at() must fall back and observe Array.prototype[99] if installed.
        Array.prototype[99] = 1234;
        var oobHit = e.at(99);
        delete Array.prototype[99];

        // Mutating prototype method invalidates CH_PIC_PROTO_METHOD / CH_PIC_PROTO_LEAF_*.
        SubEdit.prototype.isInput = function() { return false; };
        Base.prototype.getCode = function() { return 11; };
        var r2 = e.isInput() + ":" + e.getCode() + ":" + s.getCode();

        // Shadowing own property on receiver must take precedence over prototype leaf.
        e.getVal = function() { return 999; };
        var r3 = e.getVal() + ":" + s.getVal();

        // Freezing receiver must prevent CH_PIC_PROTO_LEAF_SET_IMM from mutating flag.
        var f = new SubStay(9);
        Object.freeze(f);
        f.reset();
        var frozenFlag = f.flag;

        // setPrototypeOf must invalidate cached prototype leaf PICs.
        var altProto = { getCode: function() { return 77; }, getVal: function() { return -1; } };
        Object.setPrototypeOf(s, altProto);
        var r4 = s.getCode() + ":" + s.getVal();

        // Redefining own property as accessor must invalidate CH_PIC_PROTO_LEAF_PROP.
        var gObj = new SubStay(2);
        var beforeAcc = gObj.getVal();
        Object.defineProperty(gObj, "val", { get: function() { return 555; }, configurable: true });
        var afterAcc = gObj.getVal();

        [r1, flags1, oobHit, r2, r3, frozenFlag, r4, beforeAcc, afterAcc].join("|");
        """
        let expected = "594|false,false,false|1234|false:11:11|999:4|true|77:-1|2|555"
        for gcStress in [false, true] {
            for jit in [false, true] {
                let vm = JSVM()
                vm.heap.gcStress = gcStress
                vm.jitEnabled = jit
                let got = vm.readString(try vm.evaluate(js))
                #expect(got == expected)
            }
        }
    }

    @Test("Lazy non-escaping arguments, apply forwarding, OOB prototype lookup, and monkey-patched apply")
    func testLazyArgumentsSoundness() throws {
        let js = """
        // Hoisted var alias pattern (var a = arguments)
        function listSum() {
            var a = arguments;
            var s = 0;
            for (var i = 0; i < a.length; i++) s += a[i];
            return s;
        }
        // Class.create apply forwarding pattern
        function makeClass(init) {
            return function() {
                this.initialize.apply(this, arguments);
            };
        }
        var Box = makeClass();
        Box.prototype.initialize = function(x, y, z) {
            this.x = x;
            this.y = y;
            this.z = z;
        };
        // Escaping arguments must materialize normally.
        function escapeArgs() { return arguments; }
        // Out-of-bounds read must check Object.prototype.
        function readIdx(i) { return arguments[i]; }

        var sum = 0;
        for (var i = 0; i < 40; i++) {
            sum += listSum(1, 2, 3, i);
            var b = new Box(i, i + 0.5, i * 2);
            sum += b.x + b.y + b.z;
        }
        var esc = escapeArgs(10, 20);
        Object.prototype[7] = "proto7";
        var oob = readIdx(7);
        delete Object.prototype[7];

        // Monkey-patching Function.prototype.apply must bypass lazy-args apply fast path.
        var origApply = Function.prototype.apply;
        var patched = 0;
        Function.prototype.apply = function(t, args) {
            patched++;
            return origApply.call(this, t, args);
        };
        var b2 = new Box(10, 20, 30);
        Function.prototype.apply = origApply;

        // Calling lazy-args function via .apply / .call (where fp->argPtr == fp->regs) must preserve args.
        var applySum = listSum.apply(null, [10, 20, 30, 40]);
        var callRecv = { initialize: Box.prototype.initialize, keep: 7 };
        Box.call(callRecv, 4, 5, 6);
        // Non-apply 2-arg method that mutates arguments must not use stale fp->argPtr.
        var mutator = { tweak: function(tag, a) { a[0] = tag; } };
        function mutAndRead() { mutator.tweak(88, arguments); return arguments[0]; }
        var mutRes = mutAndRead(1, 2);

        [sum, esc.length, esc[1], oob, patched, b2.x + b2.y + b2.z, applySum, callRecv.keep + callRecv.x + callRecv.y + callRecv.z, mutRes].join("|");
        """
        let expected = "4160|2|20|proto7|1|60|100|22|88"
        for gcStress in [false, true] {
            for jit in [false, true] {
                let vm = JSVM()
                vm.heap.gcStress = gcStress
                vm.jitEnabled = jit
                let got = vm.readString(try vm.evaluate(js))
                #expect(got == expected)
            }
        }
    }

    @Test("Superinstructions, IEEE-754 non-fused MUL_ADD, LHS local aliasing, closure upvals, and RegExp pristine invalidation")
    func testInterpreterWaveSuperinstructionsAndSoundness() throws {
        let js = """
        // 1. IEEE-754 non-fused MUL_ADD / MUL_ADD_MUL / MUL2_ADD rounding boundary (must NOT use FMA).
        function fmaCheck(a, b, c) {
            var p = a * b + c;
            var q = (a * b + c) * 1.0;
            var r = a * b + b * c;
            return [p, q, r].join(",");
        }
        var x = 1 + Math.pow(2, -27);
        var fmaOut = fmaCheck(x, x, -(x * x));
        // Exact IEEE-754: (x*x) rounds first, so (x*x) + (-(x*x)) MUST be 0 (FMA would produce 2^-54).
        var fmaZero = (fmaOut.split(",")[0] === "0") && (fmaOut.split(",")[1] === "0");

        // 2. LHS local variable modified inside RHS must not observe mutated LHS.
        function aliasCheck() {
            var a = 10;
            var r1 = a + (a = 20);
            var b = 5;
            var r2 = b * (++b);
            var c = 7;
            var d = 3;
            var r3 = c + (++d);
            return [r1, r2, r3, a, b, c, d].join(",");
        }
        var aliasOut = aliasCheck();

        // 3. Crypto-style split-word loop & NavierStokes-style stencil loop with upvalue bound.
        function cryptoAndStencil() {
            var width = 8;
            var arr = [0x1234567, 0x2345678, 0x3456789, 0x456789a, 0x56789ab, 0x6789abc, 0x789abcd, 0x1020304];
            var out = [1, 2, 3, 4, 5, 6, 7, 8];
            var xl = 0x1234, xh = 0x567, c = 0, i = 0, j = 0, n = 8;
            while (--n >= 0) {
                var l = arr[i] & 0x3fff;
                var h = arr[i++] >> 14;
                var m = xh * l + h * xl;
                l = xl * l + ((m & 0x3fff) << 14) + out[j] + c;
                c = (l >> 28) + (m >> 14) + xh * h;
                out[j++] = l & 0xfffffff;
            }
            var grid = [];
            var g0 = [];
            for (var k = 0; k < 20; k++) { grid.push(k * 0.25); g0.push(k * 0.125); }
            function step() {
                var cur = 1, prev = 0, next = 2, lastX = grid[0];
                for (var ii = 1; ii <= width; ii++) {
                    lastX = grid[cur] = (g0[cur] + 0.5 * (lastX + grid[++cur] + grid[++prev] + grid[++next])) * 0.25;
                }
                return lastX;
            }
            var s1 = step(), s2 = step();
            return c + "|" + out[7] + "|" + s2.toFixed(6);
        }
        var numOut = cryptoAndStencil();

        // 4. Nested closure upvalue forwarding including boxed doubles & mutable cells.
        function makeNested(dbl, obj) {
            var mut = 1;
            function mid() {
                mut += 1;
                return function inner() {
                    return mut + dbl + obj.k;
                };
            }
            return mid();
        }
        var fn1 = makeNested(1.5, { k: 10 });
        var fn2 = makeNested(2.25, { k: 20 });
        var clOut = fn1() + "," + fn2();

        // 5. Object literal superinstruction (CH_XOP_NEW_OBJECT_PROPS) + Object.prototype setter guard.
        function mkObj(a, b, c) {
            return { x: a, y: b, z: c };
        }
        var o1 = mkObj(1, 2.5, "hi");
        var setterHits = 0;
        Object.defineProperty(Object.prototype, "y", {
            set: function(v) { setterHits++; },
            configurable: true
        });
        var o2 = mkObj(3, 4.5, "ok");
        var o3 = {};
        o3.y = 9.5;
        delete Object.prototype.y;
        var objOut = o1.x + "," + o1.y + "," + o1.z + "," + o2.y + "," + setterHits + "," + ("y" in o3);

        // 6. Arg-only leaves (CH_LEAF_ARG0_STRICT_EQ_IMM, ARGS_STRICT_EQ, ARG0_SET_PROP_ARG1, ARG0_TYPEOF, NEW_GLOBAL_CTOR_2).
        function Pair(a, b) { this.car = a; this.cdr = b; }
        function makePair(a, b) { return new Pair(a, b); }
        function isNull(x) { return x === null; }
        function same(a, b) { return a === b; }
        function setCar(p, v) { p.car = v; }
        function kindOf(x) { return typeof x; }
        var p = makePair(1, 2, 999);
        setCar(p, 42);
        var leafOut = [p.car, p.cdr, isNull(null), isNull(0), same(3, 3), same("a", "b"), kindOf(p), kindOf(1)].join(",");

        // 7. RegExp pristine epoch invalidation when RegExp.prototype.exec / Symbol.replace are overridden.
        var re = /foo/g;
        var re1 = re.test("foo bar");
        var execCalls = 0;
        var origExec = RegExp.prototype.exec;
        RegExp.prototype.exec = function(s) { execCalls++; return origExec.call(this, s); };
        var re2 = /foo/.test("foo bar");
        RegExp.prototype.exec = origExec;

        var repCalls = 0;
        var origRep = RegExp.prototype[Symbol.replace];
        RegExp.prototype[Symbol.replace] = function(s, r) { repCalls++; return origRep.call(this, s, r); };
        var repStr = "a1b2".replace(/\\d/g, "X");
        RegExp.prototype[Symbol.replace] = origRep;

        // 8. Out-of-line tryStacks across deep recursion and nested try/catch/finally.
        function deepTry(n) {
            try {
                try {
                    if (n === 0) throw "boom";
                    return deepTry(n - 1) + 1;
                } catch (e) {
                    if (n > 2) throw e;
                    return 100 + n;
                }
            } finally {
                // Ensure finally unwinds out-of-line tryStack cleanly.
            }
        }
        var tryOut = deepTry(40);

        [fmaZero, aliasOut, numOut, clOut, objOut, leafOut, re1, re2, execCalls, repStr, repCalls, tryOut].join("#");
        """
        let expected = "true#30,30,11,20,6,7,4#1427614|199807079|1.106551#13.5,24.25#1,2.5,hi,4.5,1,false#42,2,true,false,true,false,object,number#true#true#1#aXbX#1#140"
        for gcStress in [false, true] {
            for jit in [false, true] {
                let vm = JSVM()
                vm.heap.gcStress = gcStress
                vm.jitEnabled = jit
                let got = vm.readString(try vm.evaluate(js))
                #expect(got == expected)
            }
        }
    }

    /// The second word of a method call holds the number of the property name (and the cache index).
    /// Its low byte can look like an opcode. The interpreter without tail calls (the default on
    /// Windows) took such a word for a CALL_THIS and wrote a new opcode into it, so the next call
    /// used the name of a different property. The names here have all possible low bytes, and the
    /// last call of each function has a receiver that the property caches do not know.
    @Test("Quickening keeps the property names of method calls")
    func testQuickeningKeepsMethodNames() throws {
        let count = 320
        var js = "const t = {\n"
        for i in 0..<count { js += "m\(i): String.fromCharCode, " }
        js += "};\nconst u = { first: 1, ...t };\nlet out = \"\";\n"
        for f in 0..<(count / 20) {
            let calls = (0..<20).map { "t.m\(f * 20 + $0)(\(65 + (f * 20 + $0) % 26))" }
            js += "function f\(f)(t) { return \(calls.joined(separator: " + ")); }\n"
            js += "for (let i = 0; i < 12; i++) { const r = f\(f)(i < 11 ? t : u); if (i === 11) out += r; }\n"
        }
        js += "out;"
        let expected = String(String.UnicodeScalarView((0..<count).map { UnicodeScalar(UInt8(65 + $0 % 26)) }))
        #expect(try runModes(js) == Array(repeating: expected, count: 4))
    }

    /// `fn.apply(this, arguments)` becomes one rewritten instruction of two words before the fusion
    /// pass. The second word holds the property atom and the cache index, and it can look like a
    /// jump: here atom 28 (the number of JMP_FALSE) and cache index 2. The fusion pass must not
    /// change it, also when the words after it are jumps that jump threading joins.
    @Test("The fusion pass keeps the property word of a lazy `arguments` call")
    func testFusionKeepsLazyArgumentsPropertyWord() {
        func word(_ op: Int, _ a: UInt32 = 0, _ b: UInt32 = 0, _ c: UInt32 = 0) -> UInt32 {
            UInt32(op) | (a << 8) | (b << 16) | (c << 24)
        }
        func jump(_ op: Int, _ a: UInt32, _ offset: UInt32) -> UInt32 { UInt32(op) | (a << 8) | (offset << 16) }
        let propertyWord = UInt32(CH_OP_JMP_FALSE.rawValue) | (2 << 16)
        let source: [UInt32] = [
            UInt32(CH_OP_LOAD_ARGUMENTS.rawValue) | (3 << 8) | (0xFFFF << 16),
            word(Int(CH_OP_CALL_METHOD.rawValue), 4, 1, 2), // r4 = r1.apply(r2, r3)
            propertyWord,
            jump(Int(CH_OP_JMP_FALSE.rawValue), 0, 1),
            word(Int(CH_OP_LOAD_IMM.rawValue), 5, 1),
            jump(Int(CH_OP_JMP_FALSE.rawValue), 0, 1),
            word(Int(CH_OP_LOAD_IMM.rawValue), 5, 1),
            word(Int(CH_OP_RET.rawValue), 4),
        ]
        var code = source + [0, 0]
        code.withUnsafeMutableBufferPointer { buf in
            var meta = ChFuncMeta()
            meta.code = UnsafePointer(buf.baseAddress!)
            meta.codeLen = UInt32(source.count)
            meta.numRegs = 8
            chamois_interp_classify_leaf(&meta)
            #expect(buf[1] & 0xFF >= UInt32(CH_OP_COUNT.rawValue), "the call must use the lazy arguments form")
            chamois_interp_fuse(buf.baseAddress!, UInt32(source.count), .max, .max)
        }
        #expect(code[2] == propertyWord)
        // The first of the two real jumps goes straight to the target of the second one.
        #expect(code[3] == jump(Int(CH_OP_JMP_FALSE.rawValue), 0, 3))
        // Without the jump offset, the canonical form is the source again.
        var canonical = [UInt32](repeating: 0, count: source.count)
        chamois_interp_unfuse_copy(code, &canonical, UInt32(source.count))
        canonical[3] = source[3]
        #expect(canonical == source)
    }

    @Test("Inline ternary/cmp-global/delegate leaf methods, polymorphic CALL_METHOD_POLY, and nursery CH_PIC_PROTO_METHOD")
    func testTernaryDelegateAndPolyMethodQuickening() throws {
        let js = #"""
        var Dir = { NONE: 0, FWD: 1, BWD: -1 };
        function Node(v1, v2, dir) {
            this.v1 = v1;
            this.v2 = v2;
            this.direction = dir;
        }
        Node.prototype.input = function() {
            return (this.direction == Dir.FWD) ? this.v1 : this.v2;
        };
        Node.prototype.output = function() {
            return (this.direction == Dir.FWD) ? this.v2 : this.v1;
        };
        Node.prototype.isSatisfied = function() {
            return this.direction != Dir.NONE;
        };
        Node.prototype.isForwardStrict = function() {
            return this.direction === Dir.FWD;
        };

        // Warm ternary with ONLY the true branch first (verifies untaken false branch slot lookup).
        var nFwd = new Node("in1", "out1", Dir.FWD);
        var nBwd = new Node("in2", "out2", Dir.BWD);
        var nNone = new Node("in3", "out3", Dir.NONE);
        function readPair(n) {
            return n.input() + ":" + n.output() + ":" + n.isSatisfied() + ":" + n.isForwardStrict();
        }
        var r1 = "";
        for (var i = 0; i < 40; i++) r1 = readPair(nFwd);
        var r2 = readPair(nBwd);
        var r3 = readPair(nNone);

        // Mutate Dir.FWD to a string (loose == true, strict === false) and then to a boxed float.
        Dir.FWD = "1";
        var r4 = readPair(nFwd);
        Dir.FWD = 1.5;
        nFwd.direction = 1.5;
        var r5 = readPair(nFwd);
        // Replace Dir global completely.
        Dir = { NONE: 0, FWD: 9, BWD: -1 };
        nFwd.direction = 9;
        var r6 = readPair(nFwd);

        // Define an accessor on a new instance (transitions shape, must bypass CH_PIC_PROTO_LEAF_TERNARY).
        var nAcc = new Node("a", "b", 9);
        Object.defineProperty(nAcc, "v1", { get: function() { return "getter-v1"; } });
        var r7 = readPair(nAcc);

        // 1-hop delegating container methods (0-arg, 1-arg, prop, const, and non-leaf fallback).
        function Bag(arr) { this.elms = arr; this.tag = "bag"; }
        Bag.prototype.size = function() { return this.elms.length; };
        Bag.prototype.at = function(idx) { return this.elms[idx]; };
        Bag.prototype.getTag = function() { return this.tag; };
        Bag.prototype.kind = function() { return 42; };
        Bag.prototype.heavy = function(x) { var s = x; for (var k = 0; k < 3; k++) s += k; return s; };

        function Wrapper(bag) { this.v = bag; }
        Wrapper.prototype.size = function() { return this.v.size(); };
        Wrapper.prototype.itemAt = function(i) { return this.v.at(i); };
        Wrapper.prototype.tag = function() { return this.v.getTag(); };
        Wrapper.prototype.kind = function() { return this.v.kind(); };
        Wrapper.prototype.wrongArgAt = function() { return this.v.at(); };
        Wrapper.prototype.heavy = function(x) { return this.v.heavy(x); };

        var w = new Wrapper(new Bag([10, 20, 30]));
        function runWrapper(wr, i) {
            return wr.size() + "," + wr.itemAt(i) + "," + wr.tag() + "," + wr.kind() + "," +
                   String(wr.wrongArgAt(0)) + "," + wr.heavy(i);
        }
        var d1 = "";
        for (var i = 0; i < 40; i++) d1 = runWrapper(w, i % 3);
        // Mutate inner prototype method after quickening.
        var origAt = Bag.prototype.at;
        Bag.prototype.at = function(i) { return this.elms[i] * 100; };
        var d2 = runWrapper(w, 1);
        Bag.prototype.at = origAt;
        // Replace inner object with a different prototype.
        var w2 = new Wrapper({ size: function() { return 99; }, at: function(i) { return i + 500; },
                               getTag: function() { return "custom"; }, kind: function() { return -1; },
                               heavy: function(x) { return x * 2; } });
        var d3 = runWrapper(w2, 2);

        // Polymorphic 4-way + 5th megamorphic promotion + mixed leaf/non-leaf site (nursery closures).
        function T1(a) { this.a = a; }
        T1.prototype.run = function(x) { return this.a + x; };
        function T2(a, b) { this.a = a; this.b = b; }
        T2.prototype.run = function(x) { return this.a * 2 + this.b + x; };
        function T3(a, b, c) { this.a = a; this.b = b; this.c = c; }
        T3.prototype.run = function(x) { return this.a + this.b + this.c + x; };
        function T4(a) { this.x = a; }
        T4.prototype.run = function(x) { return this.x - x; };
        function T5(a) { this.y = a; }
        T5.prototype.run = function(x) { return this.y * x; };

        var tasks = [new T1(1), new T2(2, 3), new T3(4, 5, 6), new T4(20)];
        function dispatchPoly(list) {
            var sum = 0;
            for (var i = 0; i < 40; i++) sum += list[i % list.length].run(i & 3);
            return sum;
        }
        var p1 = dispatchPoly(tasks);
        // 5th shape promotes CH_XOP_CALL_METHOD_POLY -> CH_XOP_CALL_METHOD_MEGA.
        tasks.push(new T5(7));
        var p2 = dispatchPoly(tasks);

        // Mixed leaf (empty void return undefined) + non-leaf polymorphic site.
        function MLeaf() { this.v = 1; }
        MLeaf.prototype.exec = function() {};
        function MWork(v) { this.v = v; }
        MWork.prototype.exec = function() { this.v += 2; return this.v; };
        var ml = new MLeaf(), mw = new MWork(10);
        function runMixed(o) { return o.exec(); }
        var mixSum = 0;
        for (var i = 0; i < 40; i++) {
            var r = runMixed((i & 1) === 0 ? ml : mw);
            if (r !== undefined) mixSum += r;
        }

        // CH_PIC_PROTO_LEAF_SET_GLOB must NOT alias a boxed double cell (CH_FLAG_BOXED_OWNED).
        var gBoxed = 1.5;
        function Holder() { this.val = 0; }
        Holder.prototype.copyGlobal = function() { this.val = gBoxed; };
        var h = new Holder();
        for (var i = 0; i < 40; i++) h.copyGlobal();
        h.val = 9.25;
        var boxedOk = (gBoxed === 1.5 && h.val === 9.25);

        [r1, r2, r3, r4, r5, r6, r7, d1, d2, d3, p1, p2, mixSum, boxedOk].join(" | ");
        """#
        let expected = [
            "in1:out1:true:true",
            "out2:in2:true:false",
            "out3:in3:false:false",
            "in1:out1:true:false",
            "in1:out1:true:true",
            "in1:out1:true:true",
            "getter-v1:b:true:true",
            "3,10,bag,42,undefined,3",
            "3,2000,bag,42,NaN,4",
            "99,502,custom,-1,NaN,4",
            "430",
            "452",
            "620",
            "true",
        ].joined(separator: " | ")
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Two-phase hoisted function unboxing, spilled unboxed locals, upval strict-jmp, leaf prop, and polymorphic builtins")
    func testUpvalUnboxingStrictJmpLeafPropAndPolyBuiltins() throws {
        // Generate >210 declarations in a single IIFE to exercise planSpill with both
        // unboxed spilled vars/consts/functions and boxed mutated/captured bindings.
        var decls: [String] = []
        for i in 0..<215 {
            decls.append("var padVar\(i) = \(i);")
        }
        let js = """
        (function() {
            \(decls.joined(separator: "\n"))
            const CONST_STR = "alpha_tag";
            const CONST_SYM = Symbol("sym_a");
            const OTHER_SYM = Symbol("sym_b");
            const CONST_BI = 1234567890123456789012345n;
            const CONST_ZERO = -0;
            const CONST_NAN = NaN;

            // Self-recursive and mutually recursive hoisted functions (unboxed via 2-phase hoisting).
            function fact(n) { return n <= 1 ? 1 : n * fact(n - 1); }
            function isEven(n) { return n === 0 ? true : isOdd(n - 1); }
            function isOdd(n) { return n === 0 ? false : isEven(n - 1); }

            // Reassigned hoisted function and duplicate hoisted function must remain boxed.
            function mutableFn() { return 1; }
            function readMutable() { return mutableFn(); }
            function dupFn() { return 10; }
            function dupFn() { return 20; }
            function readDup() { return dupFn(); }

            // Boxed module-level vars referenced by hoisted functions (triggers UPVAL_CELL_STRICT_JMP).
            var TAG_STR = "alpha_tag";
            var TAG_SAME_PREFIX = "alpha_tog";
            var TAG_SYM = Symbol("cell_sym");
            var TAG_SYM2 = Symbol("cell_sym2");
            var TAG_BI = 9876543210987654321098765n;
            var TAG_ZERO = 0;
            var TAG_NAN = NaN;
            var TAG_OBJ = {};
            var mutatedSpilled = 100;
            function bumpSpilled(d) { mutatedSpilled += d; return mutatedSpilled; }

            function classifyCell(v) {
                switch (v) {
                    case TAG_STR: return "str";
                    case TAG_SAME_PREFIX: return "pref";
                    case TAG_SYM: return "sym";
                    case TAG_SYM2: return "sym2";
                    case TAG_BI: return "bi";
                    case TAG_OBJ: return "obj";
                    default: break;
                }
                if (v === TAG_ZERO) return "zero";
                if (v !== TAG_NAN) return "other";
                return "impossible";
            }

            function classifyUnboxed(v) {
                if (v === CONST_STR) return "ustr";
                if (v === CONST_SYM) return "usym";
                if (v === OTHER_SYM) return "usym2";
                if (v === CONST_BI) return "ubi";
                if (v === CONST_ZERO) return "uzero";
                if (v === CONST_NAN) return "impossible";
                return "uother";
            }

            // Monomorphic CH_XOP_CALL_METHOD_LEAF_PROP -> polymorphic -> prototype mutation invalidation.
            function Box(v) { this.x = v; }
            Box.prototype.getX = function() { return this.x; };
            function Box2(a, v) { this.a = a; this.x = v; }
            Box2.prototype.getX = Box.prototype.getX;
            var b1 = new Box(42), b2 = new Box2("k", 99);
            function readBox(o) { return o.getX(); }
            var leafSum = 0;
            for (var i = 0; i < 30; i++) leafSum += readBox(b1);
            for (var i = 0; i < 30; i++) leafSum += readBox((i & 1) === 0 ? b1 : b2);
            Box.prototype.getX = function() { return this.x + 1; };
            var afterMut = readBox(b1);

            // Polymorphic builtin method (Array + String slice) and Function.prototype.call/apply on closure + native.
            function polySlice(x) { return x.slice(1, 3); }
            var ps = "";
            for (var i = 0; i < 20; i++) {
                var r = polySlice((i & 1) === 0 ? "abcdef" : [10, 20, 30, 40]);
                if (i === 18) ps += r + ",";
                if (i === 19) ps += r.join("-");
            }
            var hasOwn = Object.prototype.hasOwnProperty;
            function addTo(k) { return this.base + k; }
            var fnProtoOk = true;
            for (var i = 0; i < 25; i++) {
                if (!hasOwn.call({ a: 1 }, "a") || hasOwn.call({ a: 1 }, "b")) fnProtoOk = false;
                if (addTo.call({ base: 10 }, i) !== 10 + i) fnProtoOk = false;
                if (addTo.apply({ base: 20 }, [i]) !== 20 + i) fnProtoOk = false;
            }

            // Boxed TDZ read inside switch/if must still throw ReferenceError without corrupting local.
            var tdzCaught = false;
            var preserved = 777;
            (function() {
                function checkTdz(v) {
                    var localKeep = 777;
                    try {
                        if (v === lateConst) return 1;
                    } catch (e) {
                        if (e instanceof ReferenceError) { tdzCaught = true; preserved = localKeep; }
                    }
                    return 0;
                }
                checkTdz("x");
                const lateConst = "x";
                return lateConst;
            })();

            var m1 = readMutable();
            mutableFn = function() { return 2; };
            var m2 = readMutable();

            // Dynamic non-interned string with same contents + same-length same-prefix mismatch.
            var dynSame = ["alpha", "tag"].join("_");
            var dynDiff = ["alpha", "tug"].join("_");

            var cellRes = [
                classifyCell(dynSame),
                classifyCell(dynDiff),
                classifyCell(TAG_SAME_PREFIX),
                classifyCell(TAG_SYM),
                classifyCell(TAG_SYM2),
                classifyCell(9876543210987654321098765n),
                classifyCell(9876543210987654321098764n),
                classifyCell(TAG_OBJ),
                classifyCell(-0),
                classifyCell(NaN)
            ].join(",");

            var unboxedRes = [
                classifyUnboxed(dynSame),
                classifyUnboxed(dynDiff),
                classifyUnboxed(CONST_SYM),
                classifyUnboxed(OTHER_SYM),
                classifyUnboxed(1234567890123456789012345n),
                classifyUnboxed(0),
                classifyUnboxed(NaN)
            ].join(",");

            return [
                padVar0, padVar214,
                fact(6), isEven(12), isOdd(11),
                m1, m2, readDup(),
                bumpSpilled(5), bumpSpilled(7),
                leafSum, afterMut,
                ps, fnProtoOk,
                tdzCaught, preserved,
                cellRes, unboxedRes
            ].join(" | ");
        })();
        """
        let expected = [
            "0", "214",
            "720", "true", "true",
            "1", "2", "20",
            "105", "112",
            "3375", "43",
            "bc,20-30", "true",
            "true", "777",
            "str,other,pref,sym,sym2,bi,other,obj,zero,other",
            "ustr,uother,usym,usym2,ubi,uzero,uother",
        ].joined(separator: " | ")
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("C Date, Number formatting, DataView Float16/BigInt64, and Math.f16round/sumPrecise fast paths and fallbacks")
    func testCDateNumberDataViewAndMathBuiltins() throws {
        let js = """
        (function() {
            // 1. Date.parse, Date.UTC, toISOString fast path, getters, setters, legacy parser
            let iso = "";
            const d0 = new Date(Date.UTC(2024, 1, 29, 12, 34, 56, 789));
            for (let i = 0; i < 30; i++) iso = d0.toISOString();
            const parsedIso = Date.parse(iso);
            const parsedRfc = Date.parse("Thu, 29 Feb 2024 12:34:56 GMT");
            const parsedExt = new Date("+010000-01-01T00:00:00.000Z").toISOString();
            const parsedNeg = new Date("-000001-06-15T08:09:10.005Z").toISOString();
            let invalidIsoRange = false;
            try { new Date(NaN).toISOString(); } catch (e) { invalidIsoRange = e instanceof RangeError; }
            const dMut = new Date(0);
            dMut.setUTCFullYear(2026, 6, 4);
            dMut.setUTCHours(9, 8, 7, 6);
            const mutStr = dMut.toUTCString() + "|" + dMut.getUTCFullYear() + "-" + dMut.getUTCMonth() + "-" + dMut.getUTCDate() + "-" + dMut.getUTCDay();

            // 2. Number.prototype.toFixed / toExponential / toPrecision fast paths + ties + edge cases
            let nf = "", ne = "", np = "";
            for (let i = 0; i < 30; i++) {
                nf = (2.5).toFixed(0) + "," + (-2.5).toFixed(0) + "," + (1.125).toFixed(2) + "," + (1.005).toFixed(2) + "," + (-0).toFixed(2) + "," + (1e21).toFixed(0);
                ne = (25).toExponential(0) + "," + (1000).toExponential() + "," + (-0).toExponential(2) + "," + (Infinity).toExponential(999);
                np = (0).toPrecision(3) + "," + (123.456).toPrecision(4) + "," + (0.000000123).toPrecision(2) + "," + (NaN).toPrecision(5);
            }
            let rangeCount = 0;
            try { (1).toFixed(101); } catch (e) { if (e instanceof RangeError) rangeCount++; }
            try { (1).toExponential(101); } catch (e) { if (e instanceof RangeError) rangeCount++; }
            try { (1).toPrecision(0); } catch (e) { if (e instanceof RangeError) rangeCount++; }

            // 3. DataView Float16 / BigInt64 / BigUint64 fast paths (LE + BE)
            const ab = new ArrayBuffer(32);
            const dv = new DataView(ab);
            let f16Res = "", biRes = "";
            for (let i = 0; i < 30; i++) {
                dv.setFloat16(0, 1.5, true);
                dv.setFloat16(2, -0.0, false);
                dv.setFloat16(4, 65520, true);
                dv.setBigInt64(8, -0x123456789ABCDEF0n, true);
                dv.setBigUint64(16, 0xFEDCBA9876543210n, false);
                f16Res = dv.getFloat16(0, true) + "," + Object.is(dv.getFloat16(2, false), -0) + "," + dv.getFloat16(4, true);
                biRes = dv.getBigInt64(8, true).toString() + "," + dv.getBigUint64(16, false).toString();
            }

            // 4. Math unary table, Math.f16round, and Math.sumPrecise
            const f16r = Math.f16round(1.337) + "," + Math.f16round(65520) + "," + Object.is(Math.f16round(-0), -0) + "," + Math.clz32();
            const sumP = Math.sumPrecise([1e20, 0.1, -1e20]) + "," + Object.is(Math.sumPrecise([-0, -0]), -0) + "," + Object.is(Math.sumPrecise([-0, 0]), 0) + "," + Number.isNaN(Math.sumPrecise([Infinity, -Infinity]));

            return [
                iso, parsedIso === d0.getTime(), parsedRfc === Date.UTC(2024, 1, 29, 12, 34, 56),
                parsedExt, parsedNeg, invalidIsoRange, mutStr,
                nf, ne, np, rangeCount,
                f16Res, biRes,
                f16r, sumP
            ].join(" | ");
        })();
        """
        let expected = [
            "2024-02-29T12:34:56.789Z", "true", "true",
            "+010000-01-01T00:00:00.000Z", "-000001-06-15T08:09:10.005Z", "true",
            "Sat, 04 Jul 2026 09:08:07 GMT|2026-6-4-6",
            "3,-3,1.13,1.00,0.00,1e+21",
            "3e+1,1e+3,0.00e+0,Infinity",
            "0.00,123.5,1.2e-7,NaN",
            "3",
            "1.5,true,Infinity",
            "-1311768467463790320,18364758544493064720",
            "1.3369140625,Infinity,true,32",
            "0.1,true,true,true",
        ].joined(separator: " | ")
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Wave 5 C fast paths: Atomics, ES2025 Set ops, BigInt Map/Set keys, extended Math, and string codecs")
    func testWave5AtomicsSetOpsMathAndCodecs() throws {
        let js = """
        (function() {
            // 1. Atomics across all 8 integer TypedArray kinds + edge cases + errors
            const sab = new SharedArrayBuffer(64);
            const i8 = new Int8Array(sab, 0, 4);
            const u8 = new Uint8Array(sab, 4, 4);
            const i16 = new Int16Array(sab, 8, 4);
            const u16 = new Uint16Array(sab, 16, 4);
            const i32 = new Int32Array(sab, 24, 4);
            const u32 = new Uint32Array(sab, 40, 2);
            const bi64 = new BigInt64Array(sab, 48, 1);
            const bu64 = new BigUint64Array(sab, 56, 1);
            let aSum = 0;
            for (let k = 0; k < 30; k++) {
                Atomics.store(i8, 0, -5);
                aSum += Atomics.add(i8, 0, 3); // -5 -> -2
                aSum += Atomics.load(i8, 0);   // -2
                const stRet = Atomics.store(u8, 0, 300); // stores 44, returns 300
                const stZero = Object.is(Atomics.store(u8, 1, -0), 0) ? 1 : 0;
                const stInf = Atomics.store(u8, 2, Infinity) === Infinity && Atomics.load(u8, 2) === 0 ? 1 : 0;
                aSum += (stRet === 300 ? 1 : 0) + stZero + stInf + Atomics.load(u8, 0);
                Atomics.store(i16, 0, -100);
                aSum += Atomics.sub(i16, 0, 20); // -100 -> -120
                Atomics.store(u16, 0, 0xF0);
                aSum += Atomics.and(u16, 0, 0x3C); // 0xF0 -> 0x30
                aSum += Atomics.or(u16, 0, 0x05);  // 0x30 -> 0x35
                aSum += Atomics.xor(u16, 0, 0xFF); // 0x35 -> 0xCA
                aSum += Atomics.exchange(u16, 0, 7); // 0xCA -> 7
                Atomics.store(i32, 0, 10);
                const prevOk = Atomics.compareExchange(i32, 0, 10, 25);
                const prevNo = Atomics.compareExchange(i32, 0, 10, 99);
                aSum += prevOk + prevNo + Atomics.load(i32, 0);
                Atomics.store(u32, 0, 0xFFFFFFFE);
                aSum += Atomics.add(u32, 0, 3) === 4294967294 && Atomics.load(u32, 0) === 1 ? 1 : 0;
                Atomics.store(bi64, 0, -2n);
                const oldBi = Atomics.add(bi64, 0, 5n);
                const cmpBi = Atomics.compareExchange(bi64, 0, 3n, -10n);
                aSum += (oldBi === -2n && cmpBi === 3n && Atomics.load(bi64, 0) === -10n) ? 1 : 0;
                Atomics.store(bu64, 0, 0xFFFFFFFFFFFFFFFFn);
                const oldBu = Atomics.add(bu64, 0, 2n);
                aSum += (oldBu === 0xFFFFFFFFFFFFFFFFn && Atomics.load(bu64, 0) === 1n) ? 1 : 0;
            }
            const lf = [Atomics.isLockFree(1), Atomics.isLockFree(1.9), Atomics.isLockFree(3), Atomics.isLockFree("4"), Atomics.isLockFree(8), Atomics.isLockFree()].join(",");
            Atomics.pause();
            Atomics.pause(0);
            Atomics.pause(2);
            let atomicErrs = 0;
            try { Atomics.pause(1.5); } catch (e) { if (e instanceof TypeError) atomicErrs++; }
            try { Atomics.load(new Float32Array(4), 0); } catch (e) { if (e instanceof TypeError) atomicErrs++; }
            try { Atomics.load(new Uint8ClampedArray(4), 0); } catch (e) { if (e instanceof TypeError) atomicErrs++; }
            try { Atomics.load(i32, 99); } catch (e) { if (e instanceof RangeError) atomicErrs++; }
            try { Atomics.store(new Uint8Array(new ArrayBuffer(4).transferToImmutable()), 0, 1); } catch (e) { if (e instanceof TypeError) atomicErrs++; }

            // 2. ES2025 Set C fast paths + BigInt keys in Map/Set + aliasing + mutation fallback
            const obj1 = { a: 1 }, obj2 = { b: 2 };
            const big1 = (1n << 80n) + 7n;
            const big1Copy = (1n << 80n) + 3n + 4n;
            const big2 = -((1n << 80n) + 9n);
            const sA = new Set([1, "x", obj1, NaN, -0, big1]);
            const sB = new Set(["x", obj2, NaN, 0, big1Copy, big2, 99]);
            const sSub = new Set([1, big1Copy, NaN]);
            const sDisj = new Set(["z", 42, big2]);
            let setSummary = "";
            for (let k = 0; k < 30; k++) {
                // Allocate garbage inside loop to trigger GC epoch bumps for address-hashed keys
                const g = { k };
                void g;
                const u = sA.union(sB);
                const inter = sA.intersection(sB);
                const interRev = sB.intersection(sA);
                const diff = sA.difference(sB);
                const diffBig = sB.difference(sSub);
                const sym = sA.symmetricDifference(sB);
                const selfCheck = sA.union(sA).size === 6 && sA.intersection(sA).size === 6 &&
                    sA.difference(sA).size === 0 && sA.symmetricDifference(sA).size === 0 &&
                    sA.isSubsetOf(sA) && sA.isSupersetOf(sA) && !sA.isDisjointFrom(sA) &&
                    new Set().isDisjointFrom(new Set());
                if (k === 29) {
                    setSummary = [
                        u.size, inter.size, interRev.size,
                        [...inter].map(String).join(";"),
                        [...interRev].map(String).join(";"),
                        diff.size, diffBig.size, sym.size,
                        sSub.isSubsetOf(sA), sA.isSupersetOf(sSub), sA.isDisjointFrom(sDisj),
                        !sA.isDisjointFrom(sB), selfCheck
                    ].join(",");
                }
            }
            // Own-property override on Set argument MUST bypass C fast path
            const customOther = new Set([1, 2]);
            let customHasCalls = 0;
            customOther.has = function(v) { customHasCalls++; return v === 1; };
            const fallbackInter = new Set([1, 2]).intersection(customOther);
            // Mutating Set.prototype.has MUST also bypass C fast path
            let protoHasCalls = 0;
            const origHas = Set.prototype.has;
            let protoSubOk = false;
            try {
                Set.prototype.has = function(v) { protoHasCalls++; return origHas.call(this, v); };
                protoSubOk = new Set([1]).isSubsetOf(new Set([1, 2]));
            } finally {
                Set.prototype.has = origHas;
            }
            // BigInt keys in Map
            const bm = new Map();
            let bmOk = true;
            for (let k = 0; k < 30; k++) {
                bm.set(big1, 100 + k);
                bm.set(big2, -k);
                if (!bm.has(big1Copy) || bm.get(big1Copy) !== 100 + k || bm.get(big2) !== -k) bmOk = false;
            }
            const bmDel = bm.delete(big1Copy) && !bm.has(big1);

            // 3. Extended Math fast paths + hypot + fallback
            let mathOut = "";
            for (let k = 0; k < 30; k++) {
                const v = [
                    Math.cbrt(-27),
                    Object.is(Math.sign(-0), -0),
                    Math.sign(-42),
                    Math.log2(1024),
                    Math.log10(1000),
                    Math.fround(1.5),
                    Math.f16round(1.337),
                    Math.hypot(),
                    Math.hypot(-5),
                    Math.hypot(3, 4),
                    Math.hypot(Infinity, NaN) === Infinity,
                    Math.round(Math.hypot(1e300, 1e300) / 1e299)
                ].join(",");
                if (k === 29) mathOut = v;
            }
            const mathCoerce = Math.cbrt({ valueOf() { return 8; } }) + Math.hypot({ valueOf() { return 3; } }, "4");

            // 4. String codec C fast paths + Unicode + >512B heap path + errors
            let codecOut = "";
            const longAscii = "a b/c?".repeat(120);
            for (let k = 0; k < 30; k++) {
                const eu = encodeURI("https://a.b/c d?x=1");
                const euc = encodeURIComponent("a&b=caf\\u00e9 \\uD83D\\uDE00");
                const du = decodeURI(eu);
                const duc = decodeURIComponent(euc);
                const b = btoa("hello world!");
                const a = atob(b);
                const esc = escape("a+b \\u00e9");
                const unesc = unescape(esc);
                const longRound = decodeURIComponent(encodeURIComponent(longAscii)) === longAscii;
                const emptyOk = encodeURIComponent("") === "" && btoa("") === "" && atob("") === "";
                if (k === 29) codecOut = [eu, du, duc, b, a, esc, unesc, longRound, emptyOk].join(",");
            }
            let codecErrs = 0;
            try { decodeURIComponent("%E0%A4%A"); } catch (e) { if (e instanceof URIError) codecErrs++; }
            try { btoa("\\u0100"); } catch (e) { if (e instanceof Error) codecErrs++; }
            try { atob("!!!"); } catch (e) { if (e instanceof Error) codecErrs++; }
            const codecCoerce = encodeURIComponent(123) + "|" + btoa();

            return [
                aSum, lf, atomicErrs,
                setSummary, fallbackInter.size, customHasCalls, protoHasCalls, protoSubOk, bmOk, bmDel,
                mathOut, mathCoerce,
                codecOut, codecErrs, codecCoerce
            ].join(" | ");
        })();
        """
        let expected = [
            "16380", "true,true,false,true,true,false", "5",
            "9,4,4,x;NaN;0;1208925819614629174706183,x;NaN;0;1208925819614629174706183,2,5,5,true,true,true,true,true",
            "1", "2", "1", "true", "true", "true",
            "-3,true,-1,10,3,1.5,1.3369140625,0,5,5,true,14", "7",
            "https://a.b/c%20d?x=1,https://a.b/c d?x=1,a&b=caf\u{00E9} \u{1F600},aGVsbG8gd29ybGQh,hello world!,a+b%20%E9,a+b \u{00E9},true,true",
            "3", "123|dW5kZWZpbmVk",
        ].joined(separator: " | ")
        for out in try runModes(js) {
            #expect(out == expected)
        }
    }

    @Test("Priority 1 C paths: Promise.reject fast path, C WeakObject table, and JSI C support helpers")
    func testPriority1PromisesAndJsiSupport() throws {
        // 1. Promise.reject C fast path (warm loop), unhandled rejection tracking, and subclass fallback
        let js = """
        (async () => {
            const out = [];
            for (let i = 0; i < 40; i++) {
                const v = await Promise.reject(i * 2).catch(e => e + 1);
                if (i === 0 || i === 39) out.push(v);
            }
            const undefRej = await Promise.reject().catch(e => String(e));
            out.push(undefRej);
            const dblRej = await Promise.reject(3.25).catch(e => e * 4);
            out.push(dblRej);
            let subCalled = 0;
            class SubP extends Promise {
                constructor(exec) { subCalled++; super(exec); }
            }
            const subRej = await SubP.reject("sub").catch(e => e);
            out.push(subRej + ":" + subCalled);
            const wr = Promise.withResolvers();
            wr.resolve("wr-ok");
            out.push(await wr.promise);
            return out.join("|");
        })();
        """
        for withHooks in [false, true] {
            for gcStress in [false, true] {
                let vm = JSVM()
                vm.heap.gcStress = gcStress
                if withHooks {
                    let _ = try vm.evaluate("globalThis.__rejCount = 0; globalThis.__hdlCount = 0; globalThis.__onRej = () => { __rejCount++; }; globalThis.__onHdl = () => { __hdlCount++; };")
                    try vm.setPromiseRejectionHooks(onReject: vm.getGlobal("__onRej"), onHandle: vm.getGlobal("__onHdl"))
                }
                let p = try vm.evaluate(js)
                try vm.drainMicrotasks()
                let _ = try vm.evaluate("globalThis.__out = '';")
                try vm.setGlobal("__p", p)
                _ = try vm.evaluate("__p.then(v => { globalThis.__out = v; });")
                try vm.drainMicrotasks()
                let got = vm.readString(vm.getGlobal("__out")) ?? ""
                #expect(got == "1|79|undefined|13|sub:3|wr-ok")
                if withHooks {
                    #expect((vm.getGlobal("__rejCount").asNumber ?? 0) >= 40)
                    #expect((vm.getGlobal("__hdlCount").asNumber ?? 0) >= 40)
                }
            }
        }

        // 2. C WeakObject table (alloc, lock, minor+major GC survival & collection, release & generation bump)
        do {
            let vm = JSVM()
            let survivor = try vm.evaluate("globalThis.__keep = { a: 1, b: 2 }; globalThis.__keep")
            let dead = try vm.evaluate("({ temp: 99 })")
            let hKeep = vm.allocWeakObject(survivor)
            let hDead = vm.allocWeakObject(dead)
            #expect(!vm.lockWeakObject(hKeep).isUndefined)
            #expect(!vm.lockWeakObject(hDead).isUndefined)
            try vm.collectMinorGC()
            try vm.collectMajorGC()
            let lockedKeep = vm.lockWeakObject(hKeep)
            #expect(lockedKeep.isObject)
            #expect(vm.getProperty(lockedKeep, atomId: vm.internAtom("b")).asNumber == 2)
            #expect(vm.lockWeakObject(hDead).isUndefined)
            vm.releaseWeakObject(hDead)
            let hReuse = vm.allocWeakObject(lockedKeep)
            #expect(hReuse.slot == hDead.slot)
            #expect(hReuse.generation != hDead.generation)
            #expect(vm.lockWeakObject(hDead).isUndefined)
            #expect(!vm.lockWeakObject(hReuse).isUndefined)
            vm.releaseWeakObject(hKeep)
            vm.releaseWeakObject(hReuse)
        }

        // 3. JSI C support helpers: property names, array alloc/size/pushMany, shape lookup/keys, UTF-16/string atoms
        do {
            let vm = JSVM()
            let obj = try vm.evaluate("({ b: 1, 10: 'ten', 2: 'two', a: 3 })")
            let (stN, namesArr) = vm.jsiGetPropertyNames(obj)
            #expect(stN == CH_DISPATCH_OK)
            let (stS, len) = vm.jsiArraySize(namesArr)
            #expect(stS == CH_DISPATCH_OK && len == 4)
            try vm.setGlobal("__n", namesArr)
            let joined = try vm.evaluate("__n.join(',')")
            #expect(vm.readString(joined) == "2,10,b,a")

            let (stA, arr) = vm.jsiAllocArray(length: 2)
            #expect(stA == CH_DISPATCH_OK)
            #expect(vm.jsiIsArray(arr))
            let pushElems: [UInt64] = [JSValue.number(10).raw, JSValue.number(3.5).raw, JSValue.bool(true).raw]
            let (stP, newLen) = pushElems.withUnsafeBufferPointer { vm.jsiArrayPushMany(arr, elements: $0) }
            #expect(stP == CH_DISPATCH_OK && newLen == 5)
            try vm.setGlobal("__a", arr)
            let arrCheck = try vm.evaluate("__a.map(x => String(x)).join(',')")
            #expect(vm.readString(arrCheck) == "undefined,undefined,10,3.5,true")

            // UTF-16 + non-ASCII string atom interning (valid non-ASCII + lone surrogate UTF-16 replacement)
            let units: [UInt16] = [0x0063, 0x0061, 0x0066, 0x00E9, 0xD800] // "café" + lone surrogate
            let a16 = units.withUnsafeBufferPointer { vm.jsiInternAtom(utf16: $0) }
            #expect(vm.jsiReadAtomUTF8(a16) == "caf\u{00E9}\u{FFFD}")
            let jsStr = try vm.evaluate("'caf\\u00e9'")
            let aStr = vm.jsiInternAtom(fromString: jsStr)
            #expect(vm.jsiReadAtomUTF8(aStr) == "caf\u{00E9}")
        }
    }
}
