import CChamoisABI
import Chamois
import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#endif

private final class DiscardSafeCounter: JSSharedObject {
    var value: Int
    init(_ value: Int) { self.value = value }
}

@Suite("Initial Memory Footprint, OS Page Discard, and Lazy Caches")
struct MemoryFootprintTests {
    @Test("Cold JSVM keeps all 12 C caches and regex/collection side tables unallocated until first use, then handles every fast path across rollback, fork, JIT, and gcStress")
    func testLazyVMCachesAndZeroSentinels() throws {
        let vm = JSVM()
        let st = vm.statePtr.pointee
        #expect(st.ownKeyCache == nil)
        #expect(st.absentCache == nil)
        #expect(st.globalCache == nil)
        #expect(st.megaGetCache == nil)
        #expect(st.megaSetCache == nil)
        #expect(st.byValGet == nil)
        #expect(st.byValSet == nil)
        #expect(st.byValDefine == nil)
        #expect(st.objRestCache == nil)
        #expect(st.assignMergeCache == nil)
        #expect(st.collCache == nil)
        #expect(st.regExpFastCache == nil)
        #expect(st.microtasks == nil)
        #expect(vm.oldGenRegExpCache.isEmpty)
        #expect(vm.collCacheOwners.isEmpty)

        // Atom 0 is reserved so every real atom has id >= 1 (0 is the empty sentinel).
        #expect(vm.internAtom("x") >= 1)
        #expect(vm.shapes.lookupSlot(shapeId: vm.shapes.rootShapeId, atomId: 0) == nil)

        // Checkpoint while caches are still cold.
        let coldCp = try vm.checkpoint()

        // Exercise every single lazy cache:
        // globalCache, megaGetCache, megaSetCache, absentCache, ownKeyCache,
        // byValGet, byValSet, byValDefine, objRestCache, collCache, regExpFastCache.
        let workload = #"""
            globalThis.gSeed = 10;
            function readGlobal() { return gSeed; }
            function getX(o) { return o.x; }
            function setX(o, v) { o.x = v; }
            function callM(o) { return o.m(); }
            function readMissing(o) { return o.neverHere; }
            function byKey(o, k, v) {
                const prev = o[k];
                o[k] = v;
                return (prev || 0) + (k in o ? 1 : 0) + (Object.hasOwn(o, k) ? 1 : 0);
            }
            function defineFast(o, k, v) {
                Object.defineProperty(o, k, { value: v, writable: true, enumerable: true, configurable: true });
                return o[k];
            }
            function restCopy(o) {
                const { drop, ...rest } = o;
                return rest.a + rest.b;
            }

            // Build 8 distinct shapes so getX/setX/callM saturate 4-entry PICs and hit megaGet/megaSet.
            const objs = [
                { a: 1, x: 1, m() { return 1; } },
                { b: 1, x: 2, m() { return 2; } },
                { c: 1, x: 3, m() { return 3; } },
                { d: 1, x: 4, m() { return 4; } },
                { e: 1, x: 5, m() { return 5; } },
                { f: 1, x: 6, m() { return 6; } },
                { g: 1, x: 7, m() { return 7; } },
                { h: 1, x: 8, m() { return 8; } },
            ];

            let sum = 0;
            for (let iter = 0; iter < 12; iter++) {
                sum += readGlobal();
                for (let i = 0; i < objs.length; i++) {
                    const o = objs[i];
                    sum += getX(o);
                    setX(o, getX(o) + 1);
                    sum += callM(o);
                    if (readMissing(o) !== undefined) throw new Error("unexpected absent");
                }
                const dyn = { k0: iter };
                sum += byKey(dyn, "k0", iter + 1);
                sum += byKey(dyn, "k1", iter + 2);
                sum += defineFast({}, "dk", iter);
                sum += restCopy({ drop: 99, a: iter, b: iter + 1 });
                const merged = Object.assign({}, { a: iter, b: 1 }, { b: iter + 2, c: 3 });
                sum += merged.a + merged.b + merged.c;
            }

            // Collections cache (Map / Set / WeakMap).
            const m = new Map();
            const s = new Set();
            const wm = new WeakMap();
            for (let i = 0; i < 20; i++) {
                m.set("k" + i, i * 2);
                s.add(i);
                const k = objs[i % objs.length];
                wm.set(k, i);
            }
            for (let i = 0; i < 20; i++) {
                const k = objs[i % objs.length];
                sum += m.get("k" + i) + (s.has(i) ? 1 : 0) + (wm.has(k) ? wm.get(k) : 0);
            }

            // Exercise regex literals (old-gen patterns) plus > 600 promoted old-gen patterns
            // to populate and overflow the 512-entry 2-way regExpFastCache cleanly.
            let rxHits = 0;
            if (/literal_(\d+)/.test("literal_42")) rxHits++;
            const pats = [];
            for (let i = 0; i < 620; i++) pats.push("tok_" + i + "_(\\d+)");
            // Trigger minor GC so pats strings promote into old gen.
            for (let g = 0; g < 8000; g++) { const t = { g, s: "g" + g }; }
            for (let i = 0; i < 620; i++) {
                const re = new RegExp(pats[i]);
                if (re.test("prefix tok_" + i + "_42 suffix")) rxHits++;
            }

            sum + "|" + rxHits;
            """#

        let expected = try vm.evaluate(workload)
        let expectedStr = vm.readString(expected)
        #expect(expectedStr?.hasSuffix("|621") == true)

        // Every lazy cache should now be populated.
        let warmSt = vm.statePtr.pointee
        #expect(warmSt.ownKeyCache != nil)
        #expect(warmSt.absentCache != nil)
        #expect(warmSt.globalCache != nil)
        #expect(warmSt.megaGetCache != nil)
        #expect(warmSt.megaSetCache != nil)
        #expect(warmSt.byValGet != nil)
        #expect(warmSt.byValSet != nil)
        #expect(warmSt.byValDefine != nil)
        #expect(warmSt.objRestCache != nil)
        #expect(warmSt.assignMergeCache != nil)
        #expect(warmSt.collCache != nil)
        #expect(warmSt.regExpFastCache != nil)
        #expect(vm.oldGenRegExpCache.count == Int(CH_REGEXP_FAST_CACHE_SIZE))
        #expect(vm.collCacheOwners.count == Int(CH_COLL_CACHE_SIZE))

        // Rollback to cold checkpoint, fork, and re-run on both.
        try vm.rollback(to: coldCp)
        #expect(vm.readString(try vm.evaluate(workload)) == expectedStr)

        let child = try coldCp.fork()
        #expect(vm.readString(try child.evaluate(workload)) == expectedStr)

        // Verify with JIT enabled and with gcStress enabled.
        let jitVm = JSVM()
        jitVm.jitEnabled = true
        jitVm.jitThreshold = 2
        #expect(jitVm.readString(try jitVm.evaluate(workload)) == expectedStr)

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        let smallWorkload = workload
            .replacingOccurrences(of: "i < 620", with: "i < 40")
            .replacingOccurrences(of: "g < 8000", with: "g < 10")
        let stressRes = stressVm.readString(try stressVm.evaluate(smallWorkload))
        #expect(stressRes?.hasSuffix("|41") == true)

        // Dictionary shape ID wrap resets ownKeyCache safely whether nil or allocated.
        let dictVm = JSVM()
        dictVm.shapes.dictionaryIdLimit = ShapeTable.dictionaryBase + 64
        for round in 0..<25 {
            let v = try dictVm.evaluate("""
                (() => {
                    const o = {};
                    for (let k = 0; k < 20; k++) o["p" + k] = k + \(round);
                    for (let k = 0; k < 18; k++) delete o["p" + k];
                    return "p19" in o ? o.p19 : -1;
                })();
                """)
            #expect(v.asNumber == Double(19 + round))
            try dictVm.collectMajorGC()
        }
        #expect(dictVm.shapes.dictionaryIdWraps >= 1)
    }

    @Test("JSON.c bounded 512-entry shape cache, lazy parse cache, and lazy parseRoots stay exact across >1000 shapes, collisions, toJSON, and gcStress")
    func testBoundedJSONCachesAndLazyParseRoots() throws {
        let script = #"""
            // 1. Over 1,000 distinct shared shapes (exceeds 512-entry ChJsonShapeSlot cache).
            const many = [];
            for (let i = 0; i < 1100; i++) {
                const o = {};
                o["k_" + i] = i;
                o["v_" + (i % 7)] = "str_" + i;
                many.push(o);
            }
            const bigJson = JSON.stringify(many);
            const reparsed = JSON.parse(bigJson);
            if (reparsed.length !== 1100) throw new Error("bad length " + reparsed.length);
            for (let i = 0; i < 1100; i++) {
                if (reparsed[i]["k_" + i] !== i || reparsed[i]["v_" + (i % 7)] !== "str_" + i) {
                    throw new Error("mismatch at " + i);
                }
            }

            // 2. Deeply nested object chain across 600 distinct shapes so inner/outer shapes collide
            //    in the 512-entry direct-mapped cache within a single JSON.stringify call.
            let nested = { leaf: 777 };
            for (let i = 0; i < 300; i++) {
                const wrapper = {};
                wrapper["lvl_" + i] = i;
                wrapper.next = nested;
                nested = wrapper;
            }
            const nestedStr = JSON.stringify(nested);
            const nestedParsed = JSON.parse(nestedStr);
            let cur = nestedParsed;
            for (let i = 299; i >= 0; i--) {
                if (cur["lvl_" + i] !== i) throw new Error("nested mismatch at " + i);
                cur = cur.next;
            }
            if (cur.leaf !== 777) throw new Error("leaf mismatch");

            // 3. Re-entrant toJSON + dictionary shape.
            const dict = {};
            for (let i = 0; i < 24; i++) dict["d" + i] = i;
            for (let i = 0; i < 18; i++) delete dict["d" + i];
            const reentrant = {
                a: 1,
                b: {
                    toJSON() {
                        return JSON.parse(JSON.stringify({ inner: many[512], dict }));
                    }
                }
            };
            const reOut = JSON.parse(JSON.stringify(reentrant));
            if (reOut.a !== 1 || reOut.b.inner.k_512 !== 512 || reOut.b.dict.d23 !== 23) {
                throw new Error("reentrant mismatch");
            }

            // 4. Small parse (stack inlineRoots) then > 1,000-root parse (lazy heap parseRoots) then small parse.
            const small1 = JSON.parse('{"x":1,"y":"ok"}');
            const rootStress = JSON.parse(bigJson);
            const small2 = JSON.parse('{"z":[1,2,3]}');
            small1.x + rootStress.length + small2.z[2];
            """#

        // Fresh VM that calls JSON.stringify BEFORE JSON.parse (parse cache stays nil until JSON.parse).
        let stringifyFirstVm = JSVM()
        #expect(stringifyFirstVm.readString(try stringifyFirstVm.evaluate("JSON.stringify({a:1,b:2})")) == #"{"a":1,"b":2}"#)
        #expect(try stringifyFirstVm.evaluate(script).asNumber == 1104.0)

        // Fresh VM that calls JSON.parse first (small payload, then big payload).
        let parseFirstVm = JSVM()
        #expect(try parseFirstVm.evaluate("JSON.parse('{\"k\":42}').k").asNumber == 42.0)
        #expect(try parseFirstVm.evaluate(script).asNumber == 1104.0)

        // GC stress verification (ensures parseRoots relocation works both on stack and heap).
        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        let stressScript = #"""
            const small = JSON.parse('{"a":[1,2,3],"b":{"c":"hello"}}');
            const arr = [];
            for (let i = 0; i < 650; i++) arr.push({ i, s: "v" + i });
            const roundTrip = JSON.parse(JSON.stringify(arr));
            small.a[2] + roundTrip.length + roundTrip[649].i;
            """#
        #expect(try stressVm.evaluate(stressScript).asNumber == 1302.0)
    }

    @Test("HeapCage.collectMajor and trimUnusedPages discard vacated OS pages safely for both fixed and growable old generations")
    func testOSPageDiscardFixedAndGrowable() throws {
        for fixedOld in [true, false] {
            let maxOld = fixedOld ? 2 * 1024 * 1024 : 16 * 1024 * 1024
            let vm = JSVM(
                nurseryBytes: 2 * 1024 * 1024,
                oldSemiSpaceBytes: 2 * 1024 * 1024,
                maxOldSemiSpaceBytes: maxOld
            )

            // Register a SharedObject and verify its prototype survives multiple compacting GCs with page discard.
            try vm.registerModule(named: "DiscardMod") { mod in
                try mod.sharedObject(DiscardSafeCounter.self, named: "Counter") { cls in
                    cls.constructor { (n: Int) in DiscardSafeCounter(n) }
                    try cls.method("add") { (c: DiscardSafeCounter, d: Int) -> Int in
                        c.value += d
                        return c.value
                    }
                }
            }

            // Dirty most of the 2 MiB nursery and ~1 MiB of old gen, then keep a small live set.
            _ = try vm.evaluate("""
                globalThis.kept = [];
                for (let i = 0; i < 400; i++) {
                    globalThis.kept.push({ id: i, text: "keep-" + i });
                }
                let trash = [];
                for (let i = 0; i < 6000; i++) {
                    trash.push({ id: i, pad: "payload-string-" + i });
                }
                trash = null;
                globalThis.c = new DiscardMod.Counter(10);
                """)

            // Compacting major GC should discard the vacated semi-space and nursery tail.
            let vacatedStart = vm.statePtr.pointee.oldEnd &- UInt32(vm.heap.oldCapacityBytes)
            try vm.collectMajorGC()
            #expect(vm.heap.compactingMajorGCs >= 1)
            let activeStart = vm.statePtr.pointee.oldEnd &- UInt32(vm.heap.oldCapacityBytes)
            #expect(activeStart != vacatedStart)

            #if canImport(Darwin)
            let ps = Int(ch_page_size())
            let vacatedLen = min(vm.heap.oldMaxCapacityBytes, 1024 * 1024)
            let pageCount = vacatedLen / ps
            if pageCount > 0 {
                var vec = [CChar](repeating: 1, count: pageCount)
                let rc = mincore(vm.heap.base.advanced(by: Int(vacatedStart)), vacatedLen, &vec)
                if rc == 0 {
                    let resident = vec.filter { ($0 & 1) != 0 }.count
                    #expect(resident == 0)
                }
            }
            #endif

            // Verify live JS objects and SharedObject methods survived intact.
            #expect(try vm.evaluate("globalThis.kept[399].id + globalThis.c.add(5)").asNumber == 414.0)
            #expect(vm.readString(try vm.evaluate("globalThis.kept[123].text")) == "keep-123")

            // Dirty nursery again, call trimUnusedPages(), and verify live state and subsequent allocations.
            _ = try vm.evaluate("""
                let burst = [];
                for (let i = 0; i < 3000; i++) burst.push({ a: i, b: "b" + i });
                burst = null;
                """)
            try vm.collectMinorGC()
            vm.heap.trimUnusedPages()

            #expect(try vm.evaluate("globalThis.c.add(7)").asNumber == 22.0)

            // Checkpoint, second major GC (swaps semi-spaces back), rollback, and fork.
            let cp = try vm.checkpoint()
            try vm.collectMajorGC()
            vm.heap.trimUnusedPages()
            #expect(try vm.evaluate("globalThis.kept.length").asNumber == 400.0)
            #expect(try vm.evaluate("globalThis.c.add(1)").asNumber == 23.0)

            try vm.rollback(to: cp)
            let forked = try cp.fork()
            #expect(try forked.evaluate("globalThis.kept[0].id + globalThis.kept[399].id").asNumber == 399.0)
        }
    }
}
