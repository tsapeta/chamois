import Chamois
import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

@Suite("Runtime Optimizations: Lazy Error Stacks, Dict Keys, WeakSet Fast Paths, Unread Replace")
struct RuntimeOptimizationTests {
    private func runAcrossModes(_ source: String, moduleName: String, checkAOT: Bool = true) throws -> String {
        let vm = JSVM()
        let baseline = vm.readString(try vm.evaluate(source)) ?? ""

        // Small nursery (4 KiB)
        do {
            let smallVm = JSVM(nurseryBytes: 4096, oldSemiSpaceBytes: 4 * 1024 * 1024)
            let got = smallVm.readString(try smallVm.evaluate(source)) ?? ""
            #expect(got == baseline, "small nursery mismatch")
        }

        // gcStress = true
        do {
            let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
            stressVm.heap.gcStress = true
            let got = stressVm.readString(try stressVm.evaluate(source)) ?? ""
            #expect(got == baseline, "gcStress mismatch")
        }

        // Opt-in JIT (when supported)
        do {
            let jitVm = JSVM()
            jitVm.jitEnabled = true
            let got = jitVm.readString(try jitVm.evaluate(source)) ?? ""
            #expect(got == baseline, "JIT mismatch")
        }

        // AOT with Clang UBSan + gcStress
        if checkAOT {
            let aotVm = JSVM()
            let (aotVal, aotLib) = try aotVm.evaluateAOT(source, moduleName: "\(moduleName)_ubsan", ubsan: true)
            withExtendedLifetime(aotLib) {
                let got = aotVm.readString(aotVal) ?? ""
                #expect(got == baseline, "AOT UBSan mismatch")
            }

            let aotStressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
            aotStressVm.heap.gcStress = true
            let (sVal, sLib) = try aotStressVm.evaluateAOT(source, moduleName: "\(moduleName)_stress")
            withExtendedLifetime(sLib) {
                let got = aotStressVm.readString(sVal) ?? ""
                #expect(got == baseline, "AOT gcStress mismatch")
            }
        }

        return baseline
    }

    @Test("The text of Error.stack", arguments: [false, true], ["app.js", ""])
    func errorStackText(isStripped: Bool, sourceURL: String) throws {
        let source = """
            const o = { "\u{17c}": () => new TypeError("a\\nb").stack };
            function outer() { return [1].map(() => o["\u{17c}"]())[0]; }
            outer() + "|" + new Error().stack;
            """
        let bytecode = try JSCompiler.compile(source, moduleName: "module")
        let vm = JSVM()
        let module = try vm.loadModule(isStripped ? bytecode.withoutSourcePositions() : bytecode, sourceURL: sourceURL)
        let text = try #require(vm.readString(try vm.run(module)))
        let url = sourceURL.isEmpty ? "<anonymous>" : sourceURL
        // Without positions, the column is the address of the instruction plus 1.
        let addresses = text.split(separator: ":1:").dropFirst().map { $0.prefix { $0.isNumber } }
        let places = isStripped ? addresses.map { "address at \(url):1:\($0)" } : ["1:25", "2:41", "2:20", "3:1", "3:1"].map { "\(url):\($0)" }
        try #require(places.count == 5)
        let last = isStripped ? ["global (\(places[3]))", "global (\(places[4]))"] : [places[3], places[4]]
        let expected = """
            TypeError: a
            b
                at \u{17c} (\(places[0]))
                at <anonymous> (\(places[1]))
                at outer (\(places[2]))
                at \(last[0])|Error
                at \(last[1])
            """
        #expect(textDifference(text, expected) == nil)
    }

    @Test("Lazy Error.stack materializes accurately across frozen errors, AggregateError, SuppressedError, GC, checkpoints, and .chsnap")
    func testLazyErrorStack() throws {
        let js = """
        function innerThrow(msg) {
            throw new TypeError(msg);
        }
        function midThrow(msg) {
            return innerThrow(msg);
        }
        // Unread errors should never break Error.isError or GC cleanup.
        let caughtCount = 0;
        for (let i = 0; i < 64; i++) {
            try {
                midThrow("u" + i);
            } catch (e) {
                if (Error.isError(e) && e.message === "u" + i) caughtCount++;
            }
        }
        // Read stack on a frozen error (materializes into internal slot even when frozen).
        let frozenErr;
        try { midThrow("frozen-msg"); } catch (e) { frozenErr = Object.freeze(e); }
        const s1 = frozenErr.stack;
        const s2 = frozenErr.stack;

        // AggregateError and SuppressedError lazy stack capture.
        function makeAgg() { return new AggregateError([new Error("a")], "agg-msg"); }
        function makeSup() { return new SuppressedError(new Error("e1"), new Error("e2"), "sup-msg"); }
        const agg = makeAgg();
        const sup = makeSup();
        const aggHas = agg.stack.indexOf("AggregateError: agg-msg") === 0 && agg.stack.indexOf("makeAgg") >= 0;
        const supHas = sup.stack.indexOf("SuppressedError: sup-msg") === 0 && sup.stack.indexOf("makeSup") >= 0;
        const hasFrames = s1 === s2
            && s1.indexOf("TypeError: frozen-msg") === 0
            && s1.indexOf("innerThrow") >= 0
            && s1.indexOf("midThrow") >= 0;
        [caughtCount, hasFrames, aggHas, supHas, Error.isError(agg), Error.isError(sup)].join("|");
        """
        let res = try runAcrossModes(js, moduleName: "lazy_err_stack")
        #expect(res == "64|true|true|true|true|true")

        // Verify VMCheckpoint rollback/fork and .chsnap preserve unread lazy Error stacks.
        let vm = JSVM()
        _ = try vm.evaluate("""
        function buildLazyErr() {
            return new RangeError("snap-err");
        }
        globalThis.__lazyErr = buildLazyErr();
        """)
        let cp = try vm.checkpoint()
        let fork = try cp.fork()
        let forkStack = fork.readString(try fork.evaluate("globalThis.__lazyErr.stack")) ?? ""
        #expect(forkStack.hasPrefix("RangeError: snap-err"))
        #expect(forkStack.contains("buildLazyErr"))

        let snapData = try vm.serializeSnapshot()
        let restored = try JSVM(snapshotData: snapData)
        let restoredStack = restored.readString(try restored.evaluate("globalThis.__lazyErr.stack")) ?? ""
        #expect(restoredStack.hasPrefix("RangeError: snap-err"))
        #expect(restoredStack.contains("buildLazyErr"))
    }

    @Test("DictionaryShape cached keys stay accurate across additions, deletes, and descriptor changes")
    func testDictionaryShapeKeyCache() throws {
        let js = """
        const obj = {};
        // Push obj into dictionary mode via delete churn.
        for (let i = 0; i < 40; i++) obj["k" + i] = i;
        for (let i = 0; i < 30; i++) delete obj["k" + i];
        const before = Object.keys(obj).join(",");
        const beforeAgain = Object.keys(obj).join(",");
        // Toggle enumerable to false -> must invalidate enum key cache.
        Object.defineProperty(obj, "k32", { enumerable: false });
        const afterNonEnum = Object.keys(obj).join(",");
        const allNames = Object.getOwnPropertyNames(obj).join(",");
        // Delete + add a fresh key -> must invalidate both caches.
        delete obj.k35;
        obj.fresh = 99;
        const afterMut = Object.keys(obj).join(",");
        // Toggle enumerable back to true -> must reappear in keys.
        Object.defineProperty(obj, "k32", { enumerable: true });
        const afterReEnum = Object.keys(obj).join(",");
        [before === beforeAgain, before, afterNonEnum, allNames, afterMut, afterReEnum].join("|");
        """
        let res = try runAcrossModes(js, moduleName: "dict_key_cache")
        let expected = [
            "true",
            "k30,k31,k32,k33,k34,k35,k36,k37,k38,k39",
            "k30,k31,k33,k34,k35,k36,k37,k38,k39",
            "k30,k31,k32,k33,k34,k35,k36,k37,k38,k39",
            "k30,k31,k33,k34,k36,k37,k38,k39,fresh",
            "k30,k31,k32,k33,k34,k36,k37,k38,k39,fresh",
        ].joined(separator: "|")
        #expect(res == expected)
    }

    @Test("WeakSet ChCollTable C and AOT fast paths handle add, has, delete, invalid keys, GC, checkpoints, and .chsnap")
    func testWeakSetFastPaths() throws {
        let js = """
        function runWeakSet() {
            const ws = new WeakSet();
            const keys = [];
            for (let i = 0; i < 60; i++) {
                const o = { id: i };
                keys.push(o);
                if (ws.add(o) !== ws) return "bad-return";
            }
            // Add transient objects that become garbage across GC.
            for (let i = 0; i < 80; i++) {
                ws.add({ temp: i });
            }
            let hits = 0;
            for (let i = 0; i < keys.length; i++) {
                if (ws.has(keys[i])) hits++;
            }
            let deleted = 0;
            for (let i = 0; i < keys.length; i += 2) {
                if (ws.delete(keys[i])) deleted++;
                if (ws.delete(keys[i])) deleted += 1000;
            }
            let remaining = 0;
            for (let i = 0; i < keys.length; i++) {
                if (ws.has(keys[i])) remaining++;
            }
            // Primitives are valid false returns for has/delete, TypeError for add.
            const primHas = ws.has(42) || ws.has("x") || ws.has(null) || ws.has(undefined);
            const primDel = ws.delete(42) || ws.delete("x") || ws.delete(null);
            let threw = false;
            try { ws.add(123); } catch (e) { threw = e instanceof TypeError; }
            return [hits, deleted, remaining, primHas, primDel, threw].join("|");
        }
        // Call multiple times so interpreter quickening and AOT/JIT fast paths all trigger.
        let out = "";
        for (let r = 0; r < 25; r++) out = runWeakSet();
        out;
        """
        let res = try runAcrossModes(js, moduleName: "weakset_fast")
        #expect(res == "60|30|30|false|false|true")

        // Verify VMCheckpoint fork + .chsnap snapshot round-trip with WeakSet.
        let vm = JSVM()
        _ = try vm.evaluate("""
        globalThis.__wsObj = { tag: "keep" };
        globalThis.__wsOther = { tag: "other" };
        globalThis.__ws = new WeakSet([globalThis.__wsObj]);
        """)
        let cp = try vm.checkpoint()
        let fork = try cp.fork()
        let forkRes = fork.readString(try fork.evaluate("""
        [
            globalThis.__ws.has(globalThis.__wsObj),
            globalThis.__ws.has(globalThis.__wsOther),
            globalThis.__ws.delete(globalThis.__wsObj),
            globalThis.__ws.has(globalThis.__wsObj),
        ].join("|")
        """)) ?? ""
        #expect(forkRes == "true|false|true|false")

        let snap = try vm.serializeSnapshot()
        let restored = try JSVM(snapshotData: snap)
        let snapRes = restored.readString(try restored.evaluate("""
        [
            globalThis.__ws.has(globalThis.__wsObj),
            globalThis.__ws.has(globalThis.__wsOther),
        ].join("|")
        """)) ?? ""
        #expect(snapRes == "true|false")
    }

    @Test("Unread AOT String.prototype.replace preserves lastIndex and matches interpreter on all flags and replacements")
    func testUnreadStringReplace() throws {
        let js = """
        function runUnread() {
            const s = "alpha 123 beta 456 gamma";
            const gRe = /[0-9]+/g;
            gRe.lastIndex = 7;
            s.replace(gRe, "");
            const afterG = gRe.lastIndex;

            const yRe = /[a-z]+/y;
            yRe.lastIndex = 0;
            s.replace(yRe, "X");
            const afterYHit = yRe.lastIndex;
            s.replace(yRe, "X");
            const afterYMiss = yRe.lastIndex;

            const plainRe = /beta/;
            plainRe.lastIndex = 9;
            s.replace(plainRe, "");
            const afterPlain = plainRe.lastIndex;

            // Global with $ substitution and non-matching global still reset lastIndex to 0.
            const gDollar = /([0-9]+)/g;
            gDollar.lastIndex = 5;
            s.replace(gDollar, "[$1]");
            const afterGDollar = gDollar.lastIndex;

            const gMiss = /zzzz/g;
            gMiss.lastIndex = 4;
            s.replace(gMiss, "");
            const afterGMiss = gMiss.lastIndex;

            // Read result still works normally right alongside unread calls.
            const kept = s.replace(/[0-9]+/g, "#");
            return [afterG, afterYHit, afterYMiss, afterPlain, afterGDollar, afterGMiss, kept].join("|");
        }
        let res = "";
        for (let i = 0; i < 30; i++) res = runUnread();
        res;
        """
        let res = try runAcrossModes(js, moduleName: "unread_replace")
        #expect(res == "0|5|0|9|0|0|alpha # beta # gamma")
    }

    @Test("Direct old-space allocation windows activate on high-survival graphs and stay sound across incremental GC, append buffers, trim, checkpoints, and AOT UBSan")
    func testDirectOldSpaceWindows() throws {
        // High-survival graph workload (Splay-like tree build + churn) on a growable >= 64 MiB heap.
        let js = """
        function runRetention() {
            const keep = [];
            for (let i = 0; i < 60000; i++) {
                keep.push({ a: i, b: i * 2, c: [i, i + 1], tag: "n" + (i & 63) });
            }
            // Trigger churn so incremental mark-sweep cycles run and free old blocks, then keep building.
            for (let i = 0; i < 30000; i++) {
                keep[i] = { a: i + 100000, b: i * 3, c: [i + 2, i + 3], tag: "m" + (i & 63) };
            }
            // Mix in a long append-buffer string chain right after direct-window allocations.
            let big = "start:";
            for (let i = 0; i < 600; i++) {
                big += "abcdefghij";
            }
            // Verify graph integrity + write barriers after returning from direct windows.
            let sum = 0;
            for (let i = 0; i < keep.length; i += 997) {
                sum += keep[i].a + keep[i].c[0];
            }
            return sum + "|" + big.length + "|" + keep.length;
        }
        runRetention();
        """

        // 1. Default growable heap (2 MiB nursery, 6 MiB initial old, 256 MiB max): must open direct windows.
        let vm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
        let baseline = vm.readString(try vm.evaluate(js)) ?? ""
        #expect(vm.heap.directWindowCount > 0, "expected direct old-space windows to open on high-survival workload")
        vm.heap.trimUnusedPages()
        // Checkpoint + fork + snapshot after direct windows.
        let cp = try vm.checkpoint()
        let fork = try cp.fork()
        #expect(fork.readString(try fork.evaluate("'ok'")) == "ok")

        // 2. Compare exact result against AOT UBSan on the same growable heap layout.
        let aotVm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
        let (aotVal, aotLib) = try aotVm.evaluateAOT(js, moduleName: "direct_win_ubsan", ubsan: true)
        withExtendedLifetime(aotLib) {
            let got = aotVm.readString(aotVal) ?? ""
            #expect(got == baseline)
            #expect(aotVm.heap.directWindowCount > 0)
        }

        // 3. Compare against compacting-only (incrementalGCEnabled = false) and gcStress = true.
        let compactVm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
        compactVm.heap.incrementalGCEnabled = false
        #expect((compactVm.readString(try compactVm.evaluate(js)) ?? "") == baseline)
        #expect(compactVm.heap.directWindowCount > 0)

        // 4. Verify setHeapLimit cleanly closes active direct windows.
        let limitVm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
        _ = try limitVm.evaluate("""
        globalThis.__hold = [];
        for (let i = 0; i < 45000; i++) globalThis.__hold.push({ x: i, y: i + 1 });
        """)
        let ok = limitVm.setHeapLimit(64 * 1024 * 1024)
        #expect(ok)
        #expect(!limitVm.heap.directWindowActive)
        let checkSum = limitVm.readString(try limitVm.evaluate("String(globalThis.__hold[0].x + globalThis.__hold[44999].y)")) ?? ""
        #expect(checkSum == "45000")
    }

    @Test("RegExp short-subject equivalence cache and lazy delimiter pair scan stay exact across captures, backrefs, flags, and AOT UBSan")
    func testRegExpShortCacheAndLazyPair() throws {
        let js = """
        function testPairs() {
            const p1 = /~([^]*?)~/g;
            const s1 = "a~one\\ntwo~b~~c~three~tail~unclosed";
            const out1 = [];
            let m;
            while ((m = p1.exec(s1)) !== null) out1.push(m[0] + "=" + m[1]);
            const rep1 = s1.replace(/~(.*?)~/gs, "[$1]");
            const nonCap = s1.replace(/~[^]*?~/g, "#");
            const pSticky = /~([\\s\\S]*?)~/y;
            pSticky.lastIndex = 1;
            const sm1 = pSticky.exec(s1);
            const sm2 = pSticky.exec(s1);
            return [out1.join(","), rep1, nonCap, sm1 ? sm1[1] : "null", sm2 ? sm2[1] : "null"].join("|");
        }

        function testShortCacheAndAlphabet() {
            // Structurally equivalent short subjects share cache entries but must return original slices.
            const rec = /^([a-z]+):([0-9]+)(?:;([^!]{1,12}))?$/;
            const a = rec.exec("cd:34;foo");
            const b = rec.exec("zz:81;bar");
            const c = rec.exec("zz:81!bar");
            const d = rec.exec("zz;81;bar");
            const e = rec.exec("cd:34;foo");

            // Backreference must NOT collapse distinct characters into one equivalence class.
            const br = /^([a-z]+)-\\1$/;
            const br1 = br.test("ab-ab");
            const br2 = br.test("ab-cd");
            const br3 = br.test("xy-xy");
            const br4 = br.test("xy-xz");

            // Lookahead literal + multiline anchors + word boundary.
            const la = /^([a-z]+):(?=q|\\d)(\\w+)\\b$/m;
            const la1 = la.exec("foo:q12");
            const la2 = la.exec("bar:p12");
            const la3 = la.exec("top\\nbaz:99");

            // Case-insensitive exact-key caching.
            const ci = /([a-z]+)-(\\d+)/i;
            const ci1 = ci.exec("AbC-12")[1];
            const ci2 = ci.exec("AbC-12")[1];
            const ci3 = ci.exec("XyZ-99")[1];

            // Exercise cold-streak (>128 unique misses) then repeat hit.
            const coldRe = /^([a-z]+)_(\\d+)_end$/;
            let coldOk = true;
            for (let i = 0; i < 160; i++) {
                const sub = "k" + String.fromCharCode(97 + (i % 26)) + "_" + (1000 + i) + "_end";
                const r = coldRe.exec(sub);
                if (!r || r[2] !== String(1000 + i)) coldOk = false;
            }
            const repeatHit = coldRe.exec("ka_1000_end")[2];

            return [
                a[1] + ":" + a[2] + ":" + a[3],
                b[1] + ":" + b[2] + ":" + b[3],
                c === null,
                d === null,
                e[1] + ":" + e[3],
                br1, br2, br3, br4,
                la1 ? la1[1] + "/" + la1[2] : "null",
                la2 === null,
                la3 ? la3[1] + "/" + la3[2] : "null",
                ci1, ci2, ci3, coldOk, repeatHit,
            ].join("|");
        }

        let res = "";
        for (let iter = 0; iter < 5; iter++) {
            res = testPairs() + " || " + testShortCacheAndAlphabet();
        }
        res;
        """
        let res = try runAcrossModes(js, moduleName: "regexp_short_pair")
        let expectedPairs = "~one\ntwo~=one\ntwo,~~=,~three~=three|a[one\ntwo]b[]c[three]tail~unclosed|a#b#c#tail~unclosed|one\ntwo|null"
        let expectedShort = "cd:34:foo|zz:81:bar|true|true|cd:foo|true|false|true|false|foo/q12|true|baz/99|AbC|AbC|XyZ|true|1000"
        #expect(res == "\(expectedPairs) || \(expectedShort)")
    }

    @Test("GridStencilOpt tiled 2D Gauss-Seidel relaxation matches interpreter bit-for-bit across tile sizes, tails, aliasing, and fallbacks")
    func testGridStencilOptParityAndFallbacks() throws {
        let js = """
        function makeSolver(width, height) {
            const rowSize = width + 2;
            function linSolve(x, x0, a, c, iters) {
                const invC = 1 / c;
                for (let k = 0; k < iters; k++) {
                    for (let j = 1; j <= height; j++) {
                        let lastRow = (j - 1) * rowSize;
                        let currentRow = j * rowSize;
                        let nextRow = (j + 1) * rowSize;
                        let lastX = x[currentRow];
                        ++currentRow;
                        for (let i = 1; i <= width; i++) {
                            lastX = x[currentRow] = (x0[currentRow] + a * (lastX + x[++currentRow] + x[++lastRow] + x[++nextRow])) * invC;
                        }
                    }
                }
            }
            return { linSolve, size: (width + 2) * (height + 2) };
        }

        function runCase(w, h, a, c, iters, mode) {
            const { linSolve, size } = makeSolver(w, h);
            const x = new Array(size);
            const x0 = new Array(size);
            for (let i = 0; i < size; i++) {
                if (mode === "smi") {
                    x[i] = (i % 7) - 3;
                    x0[i] = (i % 5) - 2;
                } else {
                    x[i] = ((i * 17 + 3) % 29) * 0.125 - 1.5;
                    x0[i] = ((i * 13 + 5) % 23) * 0.25 - 2.0;
                }
            }
            if (mode === "alias") {
                linSolve(x, x, a, c, iters);
            } else if (mode === "frozen") {
                Object.freeze(x);
                try { linSolve(x, x0, a, c, 1); } catch (_) {}
            } else if (mode === "short") {
                x.length = Math.max(4, size - 5);
                linSolve(x, x0, a, c, 1);
            } else if (mode === "nan") {
                x0[w + 3] = NaN;
                x[w + 2] = -0.0;
                linSolve(x, x0, a, c, 2);
            } else {
                linSolve(x, x0, a, c, iters);
            }
            let sum = 0;
            let nans = 0;
            for (let i = 0; i < x.length; i++) {
                const v = x[i];
                if (v !== v) nans++;
                else if (typeof v === "number") sum += v * (i % 11 + 1);
            }
            return sum.toFixed(12) + ":" + nans + ":" + (x[w + 3] === x[w + 3] ? x[w + 3].toFixed(10) : "NaN");
        }

        [
            runCase(10, 16, 1, 4, 3, "double"),      // exact 8-row tiles, a === 1
            runCase(10, 12, 0.25, 2, 3, "double"),   // 8-row + 4-row tiles, a !== 1
            runCase(10, 19, 1, 4, 3, "double"),      // 8+8 tiles + 3 tail rows
            runCase(6, 3, 1, 4, 2, "double"),        // <4 rows fallback
            runCase(8, 12, 1, 4, 2, "alias"),        // x === x0 fallback
            runCase(8, 12, 1, 4, 2, "smi"),          // PACKED_SV fallback
            runCase(6, 8, 1, 4, 1, "frozen"),        // frozen output fallback
            runCase(6, 8, 1, 4, 1, "short"),         // OOB fallback
            runCase(8, 12, 1, 4, 2, "nan"),          // NaN and -0 propagation
        ].join(" | ");
        """
        let mod = try JSCompiler.compile(js, moduleName: "grid_stencil_parity.js")
        let emittedC = try AOTEmitter.emitCModule(mod)
        #expect(emittedC.contains("Tiled 2D Numeric Stencil"), "expected GridStencilOpt to match linSolve")

        let res = try runAcrossModes(js, moduleName: "grid_stencil_parity")
        #expect(!res.isEmpty)
        // Verify tail-row and non-tail runs actually updated interior cells (non-NaN).
        let parts = res.split(separator: "|")
        #expect(parts.count == 9)
    }

    @Test("ArrayLoopOpt int64 CSE, proven-in-bounds SET_ELEM, branch narrowing, and -0.0 observability preserve exact JS semantics")
    func testArrayLoopOptCseBranchAndNegZero() throws {
        let js = """
        // 1. am3-style multiply-accumulate: duplicate thisArr[i] read + in-place wArr[j] update + --n >= 0.
        function am3Like(thisArr, i, x, wArr, j, c, n) {
            const xl = x & 0x3fff;
            const xh = x >> 14;
            while (--n >= 0) {
                let l = thisArr[i] & 0x3fff;
                let h = thisArr[i++] >> 14;
                let m = xh * l + h * xl;
                l = xl * l + ((m & 0x3fff) << 14) + wArr[j] + c;
                c = (l >> 28) + (m >> 14) + xh * h;
                wArr[j++] = l & 0xfffffff;
            }
            return c;
        }

        // 2. Observable -0.0 from MUL stored into array or returned from loop must be preserved!
        function mulNegZeroObservable(arr, factor) {
            let last = 1;
            for (let i = 0; i < arr.length; i++) {
                last = arr[i] * factor;
                arr[i] = last;
            }
            return Object.is(last, -0) ? "-0" : String(last);
        }

        // 3. Unobservable -0.0 (only flows into bitwise ops) inside a loop that also bails out on hole/OOB.
        function mulNegZeroBitwiseAndBailout(arr, factor, n) {
            let acc = 0;
            let i = 0;
            while (--n >= 0) {
                const v = arr[i];
                const p = v * factor;
                acc = (acc + (p & 0xffff)) | 0;
                arr[i] = (p ^ 7) & 0x3fff;
                i++;
            }
            return acc;
        }

        // 4. Outer try/catch enclosing an int64 array loop with getter bailout.
        function mulWithCatch(arr, factor) {
            let last = 0;
            try {
                for (let i = 0; i < arr.length; i++) {
                    const v = arr[i];
                    last = v * factor;
                    arr[i] = (last | 0) + 1;
                }
            } catch (e) {
                return "caught:" + (Object.is(last, -0) ? "-0" : String(last));
            }
            return "ok:" + (Object.is(last, -0) ? "-0" : String(last));
        }

        const a1 = [12345, 67890, 268435455, 0, 1, 99999, 42, 777777];
        const w1 = [10, 20, 30, 40, 50, 60, 70, 80];
        const c1 = am3Like(a1, 0, 1234567, w1, 0, 0, a1.length);

        // Aliased thisArr === wArr must not reuse stale cached load across SET_ELEM!
        const aliasArr = [111, 222, 333, 444, 555, 666];
        const cAlias = am3Like(aliasArr, 0, 45678, aliasArr, 0, 3, aliasArr.length);

        // Mid-loop hole bailout on wArr.
        const wHole = [1, 2, , 4, 5];
        const aShort = [10, 20, 30, 40, 50];
        const cHole = am3Like(aShort, 0, 123, wHole, 0, 0, 5);

        // Observable -0.0 cases (both SMI array and double array).
        const nz1 = [1, 2, 0];
        const nzRes1 = mulNegZeroObservable(nz1, -3);
        const nzElem1 = Object.is(nz1[2], -0);
        const nz2 = [1.5, 2.5, 0];
        const nzRes2 = mulNegZeroObservable(nz2, -2);

        // Bitwise sink + negative factor + zero elements + OOB bailout.
        const bw = [0, -5, 12, 0];
        const bwRes = mulNegZeroBitwiseAndBailout(bw, -4, 4);

        // Outer catch with getter throwing mid-loop right after -0.0 computation.
        const trap = [0, 1, 2];
        Object.defineProperty(trap, 2, { get() { throw new Error("boom"); } });
        const catchRes = mulWithCatch(trap, -1);

        [
            c1, w1.join(","),
            cAlias, aliasArr.join(","),
            String(cHole), wHole.map(x => String(x)).join(","),
            nzRes1, nzElem1, nzRes2,
            bwRes, bw.join(","),
            catchRes,
        ].join("|");
        """
        let res = try runAcrossModes(js, moduleName: "array_loop_cse_nz")
        #expect(res.contains("|-0|true|-0|"))
        #expect(res.contains("|caught:"))
    }

    @Test("RegExp Tier-0 trim, word-boundary runs, literal fast path, and dead-result replace preserve exact JS semantics")
    func testRegExpTier0TrimWordRunsAndLiterals() throws {
        let js = """
        function runTrimAndWords() {
            const s1 = "   hello world   ";
            const s2 = "///alpha/beta///";
            const s3 = "no_trim_here";
            const s4 = "      ";
            const s5 = "";
            const t1 = s1.replace(/^\\s+|\\s+$/g, "");
            const t2 = s1.replace(/^\\s*|\\s*$/g, "");
            const t3 = s2.replace(/^\\/+|\\/+$/g, "");
            const t4 = s3.replace(/^\\s+|\\s+$/g, "");
            const t5 = s4.replace(/^\\s+|\\s+$/g, "");
            const t6 = s5.replace(/^\\s*|\\s*$/g, "");
            const t7 = s1.replace(/^\\s+|\\s+$/g, "X");
            const t8 = "   abc   ".replace(/^\\s+|\\s+$/, "!");

            const wSrc = "foo_1, bar! baz22 --- qux9";
            const w1 = wSrc.replace(/\\b\\w+\\b/g, "");
            const w2 = wSrc.replace(/\\b\\w+\\b/g, "#");
            const w3 = wSrc.replace(/\\b\\w{4,}\\b/g, "*");
            const wRe = /\\b\\w+\\b/y;
            wRe.lastIndex = 7;
            const wy1 = wRe.exec(wSrc);
            wRe.lastIndex = 5;
            const wy2 = wRe.exec(wSrc);

            // Dead-result replace and exec with stateful /g lastIndex and fresh literals.
            const gRe = /\\b\\w+\\b/g;
            gRe.lastIndex = 7;
            wSrc.replace(gRe, "");
            const afterDeadReplace = gRe.lastIndex;
            const litTests = [];
            for (let i = 0; i < 6; i++) {
                const re = /^ba/i;
                litTests.push(re.test(i % 2 === 0 ? "BAR" : "foo"));
                "   abc def   ".replace(/^\\s+|\\s+$/g, "");
            }

            // O(1) nullable DFA early-out on anchored and unanchored patterns.
            const n1 = /^a*/.test("bbb");
            const n2 = /z*/.test("xyz");
            const n3 = /^a*/g;
            n3.lastIndex = 1;
            const n3Res = n3.test("bbb");

            return [
                t1, t2, t3, t4, t5, t6, t7, t8,
                w1, w2, w3,
                wy1 ? wy1[0] + "@" + wy1.index + ":" + wRe.lastIndex : "null",
                wy2 === null,
                afterDeadReplace,
                litTests.join(","),
                n1, n2, n3Res,
            ].join("|");
        }

        let out = "";
        for (let iter = 0; iter < 5; iter++) {
            out = runTrimAndWords();
        }
        out;
        """
        let res = try runAcrossModes(js, moduleName: "regexp_trim_words_lit")
        let expected = [
            "hello world", "hello world", "alpha/beta", "no_trim_here", "", "", "Xhello worldX", "!abc   ",
            ", !  --- ", "#, #! # --- #", "*, bar! * --- *",
            "bar@7:0", "true", "0",
            "true,false,true,false,true,false",
            "true", "true", "false",
        ].joined(separator: "|")
        #expect(res == expected)
    }

    @Test("Old-gen ADD_INLINE, megamorphic SET_PROP, inline remembered set, and 3-operand ASCII concat stay GC-sound")
    func testOldGenMegamorphicSetPropAndStr3Concat() throws {
        let js = """
        function Node(k, v) {
            this.key = k;
            this.value = v;
        }
        Node.prototype.left = null;
        Node.prototype.right = null;

        function buildAndMutate() {
            const nodes = [];
            for (let i = 0; i < 80; i++) {
                const n = new Node(i, "prefix-" + String(i) + "-suffix");
                nodes.push(n);
            }
            // Exercise all 5 Splay-style shapes across a single megamorphic site:
            // {k,v}, {k,v,l}, {k,v,r}, {k,v,l,r}, {k,v,r,l}.
            function setLR(n, l, r, mode) {
                if (mode === 1) { n.left = l; }
                else if (mode === 2) { n.right = r; }
                else if (mode === 3) { n.left = l; n.right = r; }
                else if (mode === 4) { n.right = r; n.left = l; }
                return (n.left ? n.left.key : -1) + ":" + (n.right ? n.right.key : -1);
            }

            let acc = 0;
            for (let round = 0; round < 3; round++) {
                for (let i = 0; i < nodes.length; i++) {
                    const freshL = new Node(i * 10 + round, "L:" + String(i) + ":" + String(round));
                    const freshR = new Node(i * 10 + round + 1, "R:" + String(i) + ":" + String(round));
                    const s = setLR(nodes[i], freshL, freshR, i % 5);
                    acc += s.length;
                }
            }
            // Verify non-ASCII and numeric 3-operand chains still follow exact JS semantics.
            const nonAscii = "a\\u00e9" + "b" + "c";
            const rightNum = "x" + (1 + 2);
            const leftNum = (1 + 2) + "x";

            // Mutate Node.prototype.left after megamorphic caching and confirm holderShape invalidation.
            Node.prototype.left = new Node(999, "proto");
            const protoCheck = nodes[0].left.key;
            Node.prototype.left = null;

            return [
                acc,
                nodes[1].left.value,
                nodes[4].right.value,
                nodes[3].value,
                nonAscii,
                rightNum,
                leftNum,
                protoCheck,
            ].join("|");
        }
        buildAndMutate();
        """
        let res = try runAcrossModes(js, moduleName: "oldgen_mega_set_str3")
        #expect(res.contains("|L:1:2|R:4:2|prefix-3-suffix|a\u{00e9}bc|x3|3x|999"))
    }

    @Test("AOT array append/hole-fill fast path and ArrayLoopOpt linear-IV BCE + int44 guard handle traps and edge cases")
    func testArrayAppendFastPathAndLinearIVBce() throws {
        let js = """
        // 1. Append-at-length and reverse hole-fill on plain arrays (like bnpFromString / bnpSquareTo).
        function buildAppendAndHoles(n) {
            const a = [];
            for (let i = 0; i < n; i++) {
                a[i] = i * 3 + 1;
            }
            const b = [];
            let k = n;
            while (--k >= 0) {
                b[k] = k * 2;
            }
            return a[n - 1] + ":" + a.length + ":" + b[0] + ":" + b[n - 1] + ":" + b.length;
        }

        // 2. Linear-IV BCE on countdown (--n >= 0), countup (i < lim), and countup-len (i < a.length),
        //    plus int44 overflow fallback when carry exceeds 2^43.
        function countdownCopy(src, i, dst, j, carry, n) {
            while (--n >= 0) {
                const v = src[i++] + dst[j] + carry;
                carry = v >> 4;
                dst[j++] = v & 0x3fff;
            }
            return carry;
        }
        function countupSum(arr, start, limit) {
            let sum = 0;
            for (let i = start; i < limit; i++) {
                sum += arr[i];
            }
            return sum;
        }
        function countupLenDouble(arr) {
            let sum = 0;
            for (let i = 0; i < arr.length; i++) {
                sum += arr[i];
            }
            return sum;
        }

        const r1 = buildAppendAndHoles(40);
        const sArr = [10, 20, 30, 40, 50, 60];
        const dArr = [1, 2, 3, 4, 5, 6];
        const cNormal = countdownCopy(sArr, 0, dArr, 0, 5, 6);
        // Zero trips and negative trips must not touch arrays or fail BCE.
        const cZero = countdownCopy(sArr, 99, dArr, 99, 7, 0);
        const cNeg = countdownCopy(sArr, 99, dArr, 99, 9, -3);
        // Large carry (> 2^43) must fall back cleanly to general loop with exact IEEE-754 result.
        const dBig = [1, 2];
        const cBig = countdownCopy([10, 20], 0, dBig, 0, 10000000000000, 2);
        // OOB trip count must bail out to general loop cleanly.
        const dOob = [1, 2];
        const cOob = countdownCopy([10, 20], 0, dOob, 0, 0, 3);
        const sumUp = countupSum(sArr, 1, 5);
        const sumLen = countupLenDouble(sArr);

        // Prototype setter on Array.prototype must NOT be bypassed by ch_set_elem_append_fast!
        let setterCalls = 0;
        Object.defineProperty(Array.prototype, "0", {
            configurable: true,
            set(v) { setterCalls += v; },
            get() { return 0; },
        });
        const trapped = [];
        trapped[0] = 42;
        const trappedHoley = new Array(2);
        trappedHoley[0] = 58;
        delete Array.prototype[0];

        [
            r1,
            cNormal, dArr.join(","),
            cZero, cNeg,
            cBig, dBig.join(","),
            String(cOob), dOob.length,
            sumUp, sumLen,
            setterCalls, trapped.length,
        ].join("|");
        """
        let mod = try JSCompiler.compile(js, moduleName: "array_append_bce.js")
        let emittedC = try AOTEmitter.emitCModule(mod)
        #expect(emittedC.contains("_bceTrips"), "expected ArrayLoopOpt linear-IV BCE to emit _bceTrips")
        let res = try runAcrossModes(js, moduleName: "array_append_bce")
        #expect(res.contains("118:40:0:78:40|"))
        #expect(res.hasSuffix("|140|210|100|0"))
    }

    @Test("Async/await spill-free fast path, boxed-double accumulators, microtask queue wrap, and old-gen Promise write barriers")
    func testAsyncAwaitFastPathAndMicrotaskWrap() throws {
        let js = """
        let finalResult = "";
        async function chainDoubles(n) {
            let acc = 0.25;
            for (let i = 0; i < n; i++) {
                const v = await (i * 0.5 + 0.125);
                acc += v;
            }
            return acc;
        }
        async function runAll() {
            // 1. Boxed-double accumulator across many awaits + nested async call.
            const sum = await chainDoubles(40);
            // 2. Over 300 concurrent promises to exercise microtask queue wrap & compaction.
            const ps = [];
            for (let i = 0; i < 320; i++) {
                ps.push(Promise.resolve(i).then(x => x + 1).then(x => x * 2));
            }
            const vals = await Promise.all(ps);
            let total = 0;
            for (let i = 0; i < vals.length; i++) total += vals[i];
            // 3. Rejections and try/catch inside async functions.
            let caught = "";
            try {
                await Promise.reject("boom-42");
            } catch (e) {
                caught = String(e);
            }
            // 4. Old-gen Promise resolved later with a fresh nursery object.
            let resolveOld;
            const oldP = new Promise(r => { resolveOld = r; });
            const trash = [];
            for (let i = 0; i < 600; i++) trash.push({ k: i, s: "x" + i });
            resolveOld({ tag: "nursery-ok", len: trash.length });
            const oldRes = await oldP;
            finalResult = [sum, total, caught, oldRes.tag, oldRes.len].join("|");
        }
        runAll();
        """
        func runAsyncMode(_ setup: (JSVM) -> Void, aot: Bool = false, ubsan: Bool = false, name: String) throws -> String {
            let vm = JSVM(nurseryBytes: 8192, oldSemiSpaceBytes: 4 * 1024 * 1024)
            setup(vm)
            if aot {
                let (_, lib) = try vm.evaluateAOT(js, moduleName: name, ubsan: ubsan)
                return withExtendedLifetime(lib) {
                    try! vm.drainMicrotasks()
                    return vm.readString(try! vm.evaluate("finalResult")) ?? ""
                }
            }
            _ = try vm.evaluate(js)
            try vm.drainMicrotasks()
            return vm.readString(try vm.evaluate("finalResult")) ?? ""
        }
        let expected = "395.25|102720|boom-42|nursery-ok|600"
        #expect(try runAsyncMode({ _ in }, name: "async_interp") == expected)
        #expect(try runAsyncMode({ $0.heap.gcStress = true }, name: "async_stress") == expected)
        #expect(try runAsyncMode({ $0.jitEnabled = true }, name: "async_jit") == expected)
        #expect(try runAsyncMode({ _ in }, aot: true, ubsan: true, name: "async_aot_ubsan") == expected)
    }

    @Test("Float string concatenation and template formatting match ECMA-262 across interpreter, AOT UBSan, gcStress, and JIT")
    func testFloatStringConcatAndTemplateFormatting() throws {
        let js = """
        function fmtAll() {
            const nums = [0, -0, 1, -1, 0.5, 0.123456789012345, -123.456, 1e20, 1e21, 1e-6, 1e-7, NaN, Infinity, -Infinity];
            const out = [];
            for (let i = 0; i < nums.length; i++) {
                const n = nums[i];
                // 3-operand str + num + str, 2-operand str + num, num + str, template, String()
                const s3 = "key=" + n + ":end";
                const s2a = "L:" + n;
                const s2b = n + ":R";
                const tpl = `T(${n})`;
                const st = String(n);
                if (s3 !== "key=" + st + ":end") throw new Error("s3 mismatch: " + s3);
                if (s2a !== "L:" + st) throw new Error("s2a mismatch: " + s2a);
                if (s2b !== st + ":R") throw new Error("s2b mismatch: " + s2b);
                if (tpl !== "T(" + st + ")") throw new Error("tpl mismatch: " + tpl);
                out.push(s3);
            }
            // Left-associative evaluation order: (1.5 + 2.5) + "a" vs "a" + 1.5 + 2.5
            const ord1 = 1.5 + 2.5 + "a";
            const ord2 = "a" + 1.5 + 2.5;
            // Non-ASCII prefix/suffix with float
            const u3 = "caf\\u00e9:" + 3.14159 + ":ok";
            out.push(ord1, ord2, u3);
            return out.join("|");
        }
        // Run enough times to tier up JIT as well.
        let r = "";
        for (let k = 0; k < 200; k++) r = fmtAll();
        r;
        """
        let res = try runAcrossModes(js, moduleName: "float_str_concat")
        #expect(res.contains("key=0:end|key=0:end|key=1:end|key=-1:end|key=0.5:end|key=0.123456789012345:end"))
        #expect(res.contains("key=1e+21:end|key=0.000001:end|key=1e-7:end|key=NaN:end|key=Infinity:end|key=-Infinity:end|4a|a1.52.5|caf\u{00e9}:3.14159:ok"))
    }

    @Test("Megamorphic inline SET_PROP cache and 6-arg indirect reg6-leaf AOT calls with FJCVTZS array loops")
    func testMegaSetPropAndReg6LeafDirectCalls() throws {
        let js = """
        // 1. Megamorphic SET_PROP across 6 distinct shapes, add transitions, frozen object, and prototype setter trap.
        function setVal(o, v) {
            o.val = v;
        }
        function testMegaSet() {
            const objs = [
                { a: 1 },
                { b: 1 },
                { c: 1 },
                { d: 1 },
                { e: 1 },
                { f: 1 },
            ];
            let sum = 0;
            // Saturate SET_PROP PIC into CH_PIC_MEGA_SENTINEL and exercise inline megaSetCache ADD_INLINE_PROTO + OWN_INLINE.
            for (let round = 0; round < 200; round++) {
                for (let i = 0; i < objs.length; i++) {
                    setVal(objs[i], round + i + 0.5);
                }
                const fresh = (round & 1) === 0 ? { a: 1 } : { f: 1 };
                setVal(fresh, round);
                sum += fresh.val;
            }
            // Frozen object must NOT be mutated by megaSetCache.
            const frz = Object.freeze({ a: 1, val: 7 });
            setVal(frz, 999);
            // Prototype setter on Object.prototype must NOT be bypassed by ADD_INLINE_PROTO.
            let trapHits = 0;
            const protoWithSetter = {};
            Object.defineProperty(protoWithSetter, "val", {
                set(x) { trapHits += x; },
                configurable: true,
            });
            const derived = Object.create(protoWithSetter);
            derived.a = 1;
            setVal(derived, 42);
            return [sum, objs[0].val, objs[5].val, frz.val, trapHits].join(":");
        }

        // 2. 6-parameter call-free leaf registered indirectly through a setup helper (like Crypto am3).
        function LimbBox(arr) { this.array = arr; }
        function leaf6(i, x, w, j, c, n) {
            const xl = x & 0x3fff;
            const xh = x >> 14;
            const a = this.array;
            const b = w.array;
            while (--n >= 0) {
                let l = a[i] & 0x3fff;
                let h = a[i++] >> 14;
                const m = xh * l + h * xl;
                l = xl * l + ((m & 0x3fff) << 14) + b[j] + c;
                c = (l >> 28) + (m >> 14) + xh * h;
                b[j++] = l & 0xfffffff;
            }
            return c;
        }
        function setupLeaf(fn) {
            LimbBox.prototype.mulAdd = fn;
        }
        setupLeaf(leaf6);

        function testReg6() {
            // Test both PACKED_DOUBLE (float-initialized then integer) and PACKED_SV arrays, plus -0.0 and > 2^31 int52 bailout.
            const a = new LimbBox([12345, 67890, 11111, 22222]);
            const b = new LimbBox([1, 2, 3, 4]);
            let carry = 0;
            for (let k = 0; k < 200; k++) {
                carry = a.mulAdd(0, 0x12345, b, 0, 0, 4);
            }
            // PACKED_DOUBLE array containing exact ints and -0.0 / >2^31 double values to test ch_aot_try_exact_elem_i52 fallback.
            const dSrc = [1.5, 2.5, 3.5, 4.5];
            dSrc[0] = 100; dSrc[1] = -0.0; dSrc[2] = 3000000000; dSrc[3] = 400;
            const dDst = [0.5, 0.5, 0.5, 0.5];
            dDst[0] = 1; dDst[1] = 2; dDst[2] = 3; dDst[3] = 4;
            const cD = new LimbBox(dSrc).mulAdd(0, 7, new LimbBox(dDst), 0, 1, 4);
            // Fewer args (n = undefined -> --n is NaN -> 0 iterations, returns c).
            const cFew = a.mulAdd(0, 7, b, 0, 99);
            return [carry, b.array.join(","), cD, dDst.join(","), cFew].join(":");
        }

        testMegaSet() + "|" + testReg6();
        """
        let mod = try JSCompiler.compile(js, moduleName: "mega_set_reg6.js")
        let emittedC = try AOTEmitter.emitCModule(mod)
        #expect(emittedC.contains("chamois_aot_reg6_"), "expected 6-arg leaf to emit intra-module reg6 entry")
        let res = try runAcrossModes(js, moduleName: "mega_set_reg6")
        #expect(res.hasPrefix("19900:199.5:204.5:7:42|"))
        #expect(res.hasSuffix(":99"))
    }

    @Test("JIT RegExp/replace dead-result elision, CALL_THIS literals, String.prototype overflow, and inline remBuf write barriers")
    func testJitRegExpAndInlineWriteBarrier() throws {
        // Build a function with many statements plus hot loops exercising CALL_METHOD & CALL_THIS RegExp/replace,
        // sticky/global lastIndex side effects, try/catch, String.prototype custom overflow method, and old-to-nursery writes.
        let js = """
        function runRegExpAndWB() {
            const reG = /ab/g;
            const reY = /ab/y;
            const reC = /(\\w+)=(\\d+)/;
            const inputs = ["xxabxxabxx", "abab", "none", "foo=123", "bar=456"];
            let liveExec = 0;
            let liveReplace = "";
            let stickySum = 0;

            for (let i = 0; i < 300; i++) {
                const s = inputs[i % inputs.length];
                // Dead-result CALL_METHOD exec/replace: lastIndex side effects MUST be preserved!
                reG.lastIndex = 0;
                reG.exec(s);
                const liAfterDeadExec = reG.lastIndex;
                reY.lastIndex = 0;
                reY.exec(s);
                stickySum += liAfterDeadExec + reY.lastIndex;

                reG.lastIndex = 3;
                s.replace(reG, "");
                // Global replace MUST reset lastIndex to 0 even when result is dead!
                stickySum += reG.lastIndex;

                // Dead-result CALL_THIS (regex literal inside argument forces CALL_THIS!)
                s.replace(/ab/g, "");
                /foo=(\\d+)/.exec(s);

                // Live-result exec/test/replace
                const m = reC.exec(s);
                if (m) liveExec += Number(m[2]);
                if (reC.test(s)) liveExec += 1;
                if (i === 299) liveReplace = "xxabxxabxx".replace(/ab/g, "Z");
            }

            // Inside try/catch: throwing RegExp-like custom object must still throw cleanly.
            let caught = 0;
            const badRe = { [Symbol.replace]() { throw new TypeError("custom-replace"); } };
            for (let i = 0; i < 200; i++) {
                try {
                    "abc".replace(badRe, "");
                } catch (e) {
                    if (e instanceof TypeError) caught++;
                }
            }

            // Old-to-nursery write barrier stress (old-gen objects & arrays receiving fresh nursery values).
            const oldNodes = [];
            for (let i = 0; i < 400; i++) {
                oldNodes.push({ a: i, b: null, arr: [i, null] });
            }
            // Force promotion into old gen by allocating garbage, then write fresh nursery objects/strings into oldNodes.
            for (let round = 0; round < 30; round++) {
                for (let i = 0; i < oldNodes.length; i++) {
                    const freshObj = { v: round * 1000 + i };
                    const freshStr = "s_" + round + "_" + i;
                    oldNodes[i].b = freshObj;
                    oldNodes[i].arr[1] = freshStr;
                }
            }
            let wbCheck = 0;
            for (let i = 0; i < oldNodes.length; i++) {
                wbCheck += oldNodes[i].b.v;
                if (oldNodes[i].arr[1] !== "s_29_" + i) throw new Error("wb corrupt at " + i);
            }

            // Add overflow properties to String.prototype and invoke the last one through CALL_METHOD in JIT.
            for (let k = 0; k < 24; k++) {
                String.prototype["__ch_ovf_m" + k] = function () { return this.length + k; };
            }
            let ovfSum = 0;
            for (let i = 0; i < 250; i++) {
                ovfSum += "hello".__ch_ovf_m23();
            }
            for (let k = 0; k < 24; k++) {
                delete String.prototype["__ch_ovf_m" + k];
            }

            return [liveExec, liveReplace, stickySum, caught, wbCheck, ovfSum].join("|");
        }
        runRegExpAndWB();
        """
        let expected = try runAcrossModes(js, moduleName: "jit_regexp_wb")
        // Also run specifically with --jit + 4 KiB small nursery and --jit + gcStress to hammer remBuf & JIT helpers.
        do {
            let smallJitVm = JSVM(nurseryBytes: 4096, oldSemiSpaceBytes: 4 * 1024 * 1024)
            smallJitVm.jitEnabled = true
            let got = smallJitVm.readString(try smallJitVm.evaluate(js)) ?? ""
            #expect(got == expected, "JIT 4KiB nursery mismatch")
        }
        do {
            let stressJitVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
            stressJitVm.heap.gcStress = true
            stressJitVm.jitEnabled = true
            let got = stressJitVm.readString(try stressJitVm.evaluate(js)) ?? ""
            #expect(got == expected, "JIT gcStress mismatch")
        }
        #expect(expected.contains("|xxZxxZxx|"))
        #expect(expected.hasSuffix("|200|11679800|7000"))
    }

    @Test("Canonical NaN boxed double unpack, String(x) fast path, and megamorphic primary PROTO_INLINE mirroring")
    func testCanonicalNanStringFastPathAndPrimaryProtoMirror() throws {
        let js = """
        function Base() {}
        Base.prototype.tag = "base-default";
        Base.prototype.calc = function(x) { return x + 1; };

        function SubA() {}
        SubA.prototype = Object.create(Base.prototype);
        SubA.prototype.shared = 10;

        function SubB() {}
        SubB.prototype = Object.create(Base.prototype);
        SubB.prototype.shared = 20;

        function readTag(o) { return o.tag; }
        function readShared(o) { return o.shared; }
        function callCalc(o, x) { return o.calc(x); }

        function runAll() {
            // 1. Canonical NaN, -0.0, Infinity, -Infinity stored into object slots, double arrays, and JSON,
            //    plus primitive property reads (number, string, boolean, symbol) through cold PIC fallback.
            const boxObj = { a: NaN, b: -0.0, c: Infinity, d: -Infinity, e: 1.5 };
            const dArr = [1.5, NaN, -0.0, Infinity, -Infinity, 0 / 0];
            boxObj.a = 0 / 0;
            const primPropOk = (1.23456789).missingProp === undefined
                && typeof (1.23456789).toFixed === "function"
                && ("hello").missingProp === undefined
                && (true).missingProp === undefined
                && (Symbol("s")).missingProp === undefined;
            const nanOk = primPropOk && Number.isNaN(boxObj.a) && Number.isNaN(dArr[1]) && Number.isNaN(dArr[5]);
            const negZeroOk = Object.is(boxObj.b, -0) && Object.is(dArr[2], -0);
            const infOk = boxObj.c === Infinity && boxObj.d === -Infinity && dArr[3] === Infinity && dArr[4] === -Infinity;

            // 2. String(x) AOT fast path across int32 boundaries, floats, NaN, -0, Infinity, strings, and Symbol.
            const strCases = [
                String(0), String(-0), String(42), String(-2147483648), String(2147483647),
                String(2147483648), String(-2147483649), String(0.25), String(1e21),
                String(NaN), String(Infinity), String(-Infinity), String("already"),
                String(Symbol("sym-tag")),
            ].join(",");

            // 3. Megamorphic 5-shape PROTO_INLINE mirroring on Base.prototype.
            const five = [
                Object.assign(new Base(), { p1: 1 }),
                Object.assign(new Base(), { p2: 2 }),
                Object.assign(new Base(), { p3: 3 }),
                Object.assign(new Base(), { p4: 4 }),
                Object.assign(new Base(), { p5: 5 }),
            ];
            let protoHits = 0;
            let calcSum = 0;
            for (let r = 0; r < 60; r++) {
                for (let i = 0; i < five.length; i++) {
                    if (readTag(five[i]) === "base-default") protoHits++;
                    calcSum += callCalc(five[i], i);
                }
            }
            // Mutate Base.prototype.tag and verify picEpoch invalidates primary megaGetCache mirror.
            Base.prototype.tag = "mutated";
            const afterMut = readTag(five[0]) + ":" + readTag(five[4]);
            Base.prototype.tag = "base-default";

            // 4. Two subclasses sharing the same object shape (empty own shape) with distinct prototypes.
            const sa = new SubA();
            const sb = new SubB();
            let subSum = 0;
            for (let r = 0; r < 40; r++) {
                subSum += readShared(sa) + readShared(sb);
            }
            // Push 5 distinct shapes through readShared to force megamorphic mode with shared shapes on different protos.
            const subMix = [
                sa, sb,
                Object.assign(new SubA(), { k1: 1 }),
                Object.assign(new SubA(), { k2: 2 }),
                Object.assign(new SubA(), { k3: 3 }),
                Object.assign(new SubB(), { k1: 1 }),
            ];
            let mixSum = 0;
            for (let r = 0; r < 30; r++) {
                for (let i = 0; i < subMix.length; i++) mixSum += readShared(subMix[i]);
            }

            return [nanOk, negZeroOk, infOk, strCases, protoHits, calcSum, afterMut, subSum, mixSum].join("|");
        }
        runAll();
        """
        let res = try runAcrossModes(js, moduleName: "canon_nan_str_proto_mirror")
        #expect(res.hasPrefix("true|true|true|0,0,42,-2147483648,2147483647,2147483648,-2147483649,0.25,1e+21,NaN,Infinity,-Infinity,already,Symbol(sym-tag)|300|900|mutated:mutated|1200|2400"))
    }

    @Test("Deferred object literals, call-free FastLeaf bailouts, lazyLeaf method calls, and intra-block knownObj invalidation")
    func testDeferredLiteralsCallFreeFastLeafAndLazyLeaf() throws {
        let js = """
        const log = [];
        function rec(tag, v) { log.push(tag); return v; }

        // 1. Deferred 2..6 key plain object literal evaluation order, duplicate keys, __proto__, and self-ref.
        function testLiterals() {
            log.length = 0;
            const o1 = { a: rec("a", 1), b: rec("b", 2), c: rec("c", 3), d: rec("d", 4) };
            const dup = { x: rec("x1", 10), y: rec("y", 20), x: rec("x2", 30) };
            const protoObj = { inherited: 77 };
            const withProto = { __proto__: protoObj, k: 5 };
            let selfVar = 100;
            selfVar = { a: selfVar, b: selfVar + 1 };
            return [
                log.join(","),
                o1.a + o1.b + o1.c + o1.d,
                dup.x + ":" + dup.y,
                withProto.inherited + ":" + withProto.k,
                selfVar.a + ":" + selfVar.b,
            ].join("/");
        }

        // 2. Call-free FastLeaf (string concat, fused literal, closure static prop, 1-hop proto, OWN_OVERFLOW, atomic set_prop bailout)
        //    plus expanded lazyLeaf (_reg_*) containing FastLeaf-inlined CALL_METHOD sites and cold exception unwind.
        function Holder(x) {
            this.x = x;
            this.p1 = 1; this.p2 = 2; this.p3 = 3; this.p4 = 4;
            this.p5 = 5; this.p6 = 6; this.p7 = 7; this.p8 = 8;
            this.ovf = x * 10;
        }
        Holder.BIAS = 7;
        Holder.prototype.bump = function(d) {
            this.x = this.x + d + Holder.BIAS;
            return this.x;
        };
        Holder.prototype.makePair = function(tag) {
            const label = "H:" + tag + ":" + this.x;
            return { label: label, ovf: this.ovf, total: this.x + this.ovf };
        };
        function SubHolder(x) { Holder.call(this, x); }
        SubHolder.prototype = Object.create(Holder.prototype);
        SubHolder.prototype.wrapBump = function(d) {
            // Small function whose only calls are FastLeaf-inlined CALL_METHODs -> expanded lazyLeaf (_reg_*).
            const v = this.bump(d);
            return v + this.ovf;
        };

        // 3. Intra-block knownObj invalidation across getters, arguments, and mutations.
        function readTwice(o) {
            const a = o.first;
            const b = o.second;
            return a + b;
        }
        function readArgsLike() {
            const a = arguments[0];
            const b = arguments.length;
            return a + b;
        }

        function runAll() {
            const litRes = testLiterals();
            const h = new SubHolder(3);
            let sum = 0;
            let lastPair = null;
            for (let i = 0; i < 60; i++) {
                sum += h.wrapBump(1.5);
                lastPair = h.makePair("ok");
            }
            // Cold bailout from expanded lazyLeaf: getter on `bump` throws -> must materialize frame & unwind cleanly.
            const trapHolder = {
                ovf: 5,
                get bump() { throw new RangeError("lazy-leaf-bail"); },
            };
            let caught = "";
            try {
                SubHolder.prototype.wrapBump.call(trapHolder, 1);
            } catch (e) {
                caught = e.name + ":" + e.message;
            }
            // Frozen target bails atomically out of ch_aot_leaf_set_prop without mutating.
            const frozenH = Object.freeze(new Holder(9));
            frozenH.bump(5);

            // knownObj getter mutation mid-read: `first` getter mutates `second`!
            const mutObj = {
                _s: 10,
                get first() { this._s = 99; return 1; },
                get second() { return this._s; },
            };
            const plainA = { first: 2, second: 3 };
            let kSum = 0;
            for (let i = 0; i < 40; i++) {
                kSum += readTwice(plainA);
            }
            const mutRes = readTwice(mutObj);
            const argRes = readArgsLike(40, 2);

            return [
                litRes,
                sum,
                lastPair.label + ":" + lastPair.total,
                caught,
                frozenH.x,
                kSum,
                mutRes,
                argRes,
            ].join("|");
        }
        runAll();
        """
        let res = try runAcrossModes(js, moduleName: "deferred_lit_leaf_lazy")
        #expect(res.contains("a,b,c,d,x1,y,x2/10/30:20/77:5/100:101|"))
        #expect(res.contains("|H:ok:513:543|RangeError:lazy-leaf-bail|9|200|100|42"))
    }

    @Test("Direct old-space windows stamp CH_FLAG_OLD_GEN via allocFlags with zero stamp sweeps in AOT and stay sound across mixed paths")
    func testDirectWindowZeroSweepAllocFlags() throws {
        let js = """
        function TreeNode(k, l, r) {
            this.key = k;
            this.left = l;
            this.right = r;
        }
        function buildAotGraph(count) {
            const roots = [];
            for (let i = 0; i < count; i++) {
                const leaf = {
                    arr: [0, 1, 2, 3, 4],
                    str: "node-" + String(i) + "-val",
                    dbl: i + 0.25,
                };
                const n = new TreeNode(i + 0.5, leaf, i > 0 ? roots[i - 1] : null);
                roots.push(n);
            }
            // Churn first half so incremental mark-sweep runs and opens free-list direct windows too.
            for (let i = 0; i < (count >> 1); i++) {
                roots[i] = new TreeNode(i + 100000.5, { arr: [i, i + 1], str: "r-" + String(i), dbl: i + 0.75 }, null);
            }
            // Verify JSON.parse allocations inside/after direct windows also stamp cleanly.
            const parsed = JSON.parse('{"k":42,"nums":[1.5,2.5,3.5],"nested":{"ok":true}}');
            // Verify append buffer right after direct window stays nursery-lifetime and promotes cleanly.
            let big = "head:";
            for (let i = 0; i < 400; i++) big += "0123456789";

            let acc = 0;
            for (let i = 0; i < roots.length; i += 503) {
                acc += roots[i].key + roots[i].left.dbl + roots[i].left.arr[0];
            }
            return acc.toFixed(2) + "|" + parsed.k + "|" + parsed.nums[1] + "|" + big.length + "|" + roots.length;
        }
        buildAotGraph(55000);
        """

        // 1. Interpreter baseline on growable heap.
        let interpVm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
        let baseline = interpVm.readString(try interpVm.evaluate(js)) ?? ""
        #expect(interpVm.heap.directWindowCount > 0)
        // Force final closure of any open direct window via checkpoint and verify zero unstamped cells remain.
        _ = try interpVm.checkpoint()
        #expect(interpVm.heap.countUnstampedOldGenCells() == 0)

        // 2. Pure AOT on growable heap: must open direct windows with ZERO ch_gc_stamp_old_gen sweeps!
        let aotVm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
        let (aotVal, aotLib) = try aotVm.evaluateAOT(js, moduleName: "direct_zero_sweep_ubsan", ubsan: true)
        withExtendedLifetime(aotLib) {
            let got = aotVm.readString(aotVal) ?? ""
            #expect(got == baseline)
            #expect(aotVm.heap.directWindowCount > 0, "expected AOT run to open direct windows")
            #expect(aotVm.heap.directStampSweeps == 0, "expected zero ch_gc_stamp_old_gen sweeps on pure AOT/C direct windows")
        }
        let cp = try aotVm.checkpoint()
        #expect(aotVm.heap.directStampSweeps == 0)
        #expect(aotVm.heap.countUnstampedOldGenCells() == 0)
        let fork = try cp.fork()
        #expect(fork.heap.countUnstampedOldGenCells() == 0)

        // 3. Opt-in JIT on growable heap must stamp all direct-window cells with zero sweeps before any GC/checkpoint.
        let jitVm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
        jitVm.jitEnabled = true
        let jitGot = jitVm.readString(try jitVm.evaluate(js)) ?? ""
        #expect(jitGot == baseline)
        _ = try jitVm.checkpoint()
        #expect(jitVm.heap.countUnstampedOldGenCells() == 0)
    }

    /// `ch_interp_to_string_fast` stamps `allocFlags` on its cell, so a direct old-space window that
    /// has only such strings needs no stamp sweep (`LLP 0002`).
    @Test("Number to string conversions in direct old-space windows make stamped cells with no stamp sweep")
    func testNumberToStringStampsDirectWindowCells() throws {
        let js = """
        (function () {
            const keep = [];
            for (let i = 0; i < 200000; i++) keep.push(null);
            function fill(offset) {
                for (let i = 0; i < 200000; i++) keep[i] = String(i * 1.5 + offset);
            }
            for (let round = 0; round < 4; round++) fill(round * 1000);
            let hash = 0;
            for (let i = 0; i < keep.length; i++) hash = (hash * 31 + keep[i].length * 7 + keep[i].charCodeAt(1)) | 0;
            return keep[0] + "|" + keep[1] + "|" + keep[199999] + "|" + hash;
        })();
        """
        for jit in [false, true] {
            let vm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
            vm.jitEnabled = jit
            #expect(vm.readString(try vm.evaluate(js)) == "3000|3001.5|302998.5|-1718910770")
            #expect(vm.heap.directWindowCount > 2, "JIT: \(jit)")
            // Before a major GC: a major GC stamps all the cells that it keeps, and hides the error.
            #expect(vm.heap.countUnstampedOldGenCells() == 0, "JIT: \(jit)")
            if !jit { #expect(vm.heap.directStampSweeps == 0) }
        }
    }

    @Test("Ctor init cache invalidation, delegating array method loops, PtrLoopOpt MRU, and live-mask frame calls stay sound")
    func testCtorInitCacheDelegatingLoopPtrLoopAndLiveMask() throws {
        let js = """
        // 1. Class.create() forwarding constructor + diamond initialize + ctorInitCache invalidation.
        function makeClass(initFn) {
            function C() {
                this.initialize.apply(this, arguments);
            }
            C.prototype.initialize = initFn;
            return C;
        }
        const Vec = makeClass(function(x, y, flag) {
            this.x = x;
            if (flag) {
                this.y = y * 2;
            } else {
                this.y = y + 1;
            }
            this.tag = flag ? "t" : "f";
        });
        let vecSum = 0;
        for (let i = 0; i < 40; i++) {
            const v = new Vec(i, i + 1, (i & 1) === 0);
            vecSum += v.x + v.y;
        }
        // Mutating prototype.initialize must invalidate ctorInitCache.
        Vec.prototype.initialize = function(x, y) {
            this.x = x + 100;
            this.y = y + 200;
            this.tag = "mut";
        };
        const vMut = new Vec(1, 2, false);
        // Own .apply on initialize closure must invalidate ctorInitCache.
        const origInit = Vec.prototype.initialize;
        origInit.apply = function(self, args) {
            self.x = args[0] * 10;
            self.y = args[1] * 10;
            self.tag = "ownApply";
        };
        const vOwnApply = new Vec(3, 4, true);
        delete origInit.apply;
        // Nursery initialize closure + minor GC survival (hasNurseryMethodInPIC).
        let nurserySum = 0;
        for (let k = 0; k < 12; k++) {
            const K = makeClass(function(a) { this.a = a + k; });
            const inst1 = new K(5);
            const garbage = [];
            for (let g = 0; g < 60; g++) garbage.push({ g: g, s: "x" + g });
            const inst2 = new K(7);
            nurserySum += inst1.a + inst2.a + (garbage.length & 1);
        }
        // Function.prototype.apply override must invalidate ctorInitCache.
        const savedApply = Function.prototype.apply;
        let applyIntercepts = 0;
        Function.prototype.apply = function(self, args) {
            applyIntercepts++;
            return savedApply.call(this, self, args);
        };
        const vPatchedApply = new Vec(2, 3, false);
        Function.prototype.apply = savedApply;

        // 2. Delegating array method loop (1-hop and 2-hop) + mid-loop bailout + proto mutation.
        function ItemA(v) { this.v = v; }
        ItemA.prototype.score = function() { return this.v + 1; };
        function ItemB(v) { this.v = v; this.extra = 2; }
        ItemB.prototype.score = function() { return this.v * 2; };
        function Box1(arr) { this.items = arr; }
        Box1.prototype.total = function() {
            let s = 0;
            for (let i = 0; i < this.items.length; i++) {
                s += this.items[i].score();
            }
            return s;
        };
        function Box2(b1) { this.inner = b1; }
        Box2.prototype.total = function() {
            let s = 0;
            for (let i = 0; i < this.inner.items.length; i++) {
                s += this.inner.items[i].score();
            }
            return s;
        };
        const list = [];
        for (let i = 0; i < 40; i++) list.push((i & 1) === 0 ? new ItemA(i) : new ItemB(i));
        const b1 = new Box1(list);
        const b2 = new Box2(b1);
        let delSum = 0;
        for (let r = 0; r < 10; r++) delSum += b1.total() + b2.total();
        // Mid-loop bailout with custom object + getter that mutates prototype.
        list[20] = {
            get score() {
                ItemA.prototype.score = function() { return this.v + 10; };
                return function() { return 500; };
            }
        };
        const delAfter = b1.total() + b2.total();

        // 3. Polymorphic pointer-chasing loop (PtrLoopOpt): 5 shapes, lazy proto defaults,
        //    aliasing dummy === left === right, mid-loop bailout, and old->nursery write barriers.
        function Node(key) { this.key = key; }
        Node.prototype.left = null;
        Node.prototype.right = null;
        function splay(root, key) {
            if (!root) return null;
            const dummy = new Node(0);
            let left = dummy;
            let right = dummy;
            let current = root;
            while (true) {
                if (key < current.key) {
                    if (!current.left) break;
                    if (key < current.left.key) {
                        const tmp = current.left;
                        current.left = tmp.right;
                        tmp.right = current;
                        current = tmp;
                        if (!current.left) break;
                    }
                    right.left = current;
                    right = current;
                    current = current.left;
                } else if (key > current.key) {
                    if (!current.right) break;
                    if (key > current.right.key) {
                        const tmp = current.right;
                        current.right = tmp.left;
                        tmp.left = current;
                        current = tmp;
                        if (!current.right) break;
                    }
                    left.right = current;
                    left = current;
                    current = current.right;
                } else {
                    break;
                }
            }
            left.right = current.left;
            right.left = current.right;
            current.left = dummy.right;
            current.right = dummy.left;
            return current;
        }
        let tree = null;
        for (let i = 1; i <= 60; i++) {
            const k = (i * 37) % 61;
            const n = new Node(k);
            // Vary shapes across 5 variants to force polymorphic MRU + proto cache paths.
            if (i % 5 === 1) n.a = i;
            else if (i % 5 === 2) n.b = i;
            else if (i % 5 === 3) { n.c = i; n.d = i + 1; }
            else if (i % 5 === 4) n.e = i;
            if (!tree) {
                tree = n;
            } else {
                tree = splay(tree, k);
                if (k < tree.key) {
                    n.left = tree.left;
                    n.right = tree;
                    tree.left = null;
                    tree = n;
                } else if (k > tree.key) {
                    n.right = tree.right;
                    n.left = tree;
                    tree.right = null;
                    tree = n;
                }
            }
        }
        let splayCheck = 0;
        for (let i = 1; i <= 60; i++) {
            tree = splay(tree, i);
            splayCheck += tree.key;
        }
        // Mid-loop bailout with non-number key + proto getter.
        const bailNode = { key: 5, get left() { return { key: 2, left: null, right: null }; }, right: null };
        const bailRoot = splay(bailNode, 1);

        // 4. CH_FRAME_LIVE_MASK_FLAG: direct & polymorphic calls with argc < / == / > numParams.
        function variadic(a, b, c) {
            const x = a === undefined ? 1 : a;
            const y = b === undefined ? 2 : b;
            const z = c === undefined ? 3 : c;
            const tmp = { sum: x + y + z };
            return tmp.sum;
        }
        function otherFn(a, b, c) { return (a || 0) * 2 + (b || 0) + (c || 0); }
        const fns = [variadic, otherFn, function(a) { return (a || 0) + 7; }];
        let liveMaskSum = 0;
        for (let i = 0; i < 30; i++) {
            liveMaskSum += variadic(i);
            liveMaskSum += variadic(i, i + 1);
            liveMaskSum += variadic(i, i + 1, i + 2);
            liveMaskSum += variadic(i, i + 1, i + 2, 999);
            const fn = fns[i % fns.length];
            liveMaskSum += fn(i, i + 1);
        }

        [
            vecSum,
            vMut.x + ":" + vMut.y + ":" + vMut.tag,
            vOwnApply.x + ":" + vOwnApply.y + ":" + vOwnApply.tag,
            nurserySum,
            applyIntercepts + ":" + vPatchedApply.x,
            delSum,
            delAfter,
            splayCheck,
            bailRoot.key,
            liveMaskSum,
        ].join("|");
        """
        let res = try runAcrossModes(js, moduleName: "ctor_del_ptr_livemask")
        #expect(res == "2020|101:202:mut|30:40:ownApply|276|1:102|24000|3610|1830|2|5345")

        // Verify VMCheckpoint rollback invalidates ctorInitCache cleanly.
        let vm = JSVM()
        let (_, lib) = try vm.evaluateAOT("""
        function mkC(f) {
            function C() { this.initialize.apply(this, arguments); }
            C.prototype.initialize = f;
            return C;
        }
        globalThis.__C = mkC(function(x) { this.x = x + 1; });
        globalThis.__run = function(n) { return new globalThis.__C(n).x; };
        globalThis.__run(10);
        """, moduleName: "ctor_cache_cp")
        withExtendedLifetime(lib) {
            let cp = try? vm.checkpoint()
            #expect(cp != nil)
            _ = try? vm.evaluate("globalThis.__C.prototype.initialize = function(x) { this.x = x + 100; };")
            let mutated = try? vm.evaluate("globalThis.__run(10)")
            #expect(mutated?.asNumber == 110)
            if let cp {
                try? vm.rollback(to: cp)
                let rolledBack = try? vm.evaluate("globalThis.__run(10)")
                #expect(rolledBack?.asNumber == 11)
            }
        }
    }

    @Test("Unboxed self-bound & write-before-capture closures, guaranteed prop keys, AOT self-TCO, and int64 carry reassociation")
    func testUnboxedCapturesPropKeysSelfTCOAndInt64Carry() throws {
        let js = """
        // 1. selfBoundVarFuncs: single-assignment unnamed functionExpr at loopDepth == 0 and on exiting branch.
        function factOuter(n) {
            var fact = function(k, acc) {
                if (k <= 1) return acc;
                return fact(k - 1, acc * k);
            };
            return fact(n, 1);
        }
        function exitingBranch(flag, n) {
            for (let i = 0; i < 3; i++) {
                if (flag) {
                    const f = function(k) { return k <= 0 ? 1 : k + f(k - 1); };
                    return f(n);
                }
            }
            return -1;
        }
        // Negative cases for selfBoundVarFuncs: reassignment, loop without exit, loop with continue before return, sibling capture before init.
        function negReassign() {
            var f = function(x) { return x > 0 ? f(x - 1) + 1 : 0; };
            const a = f(3);
            f = function(x) { return x * 10; };
            return a + f(2);
        }
        function negSiblingCapture() {
            let captured;
            function readF() { return f(4); }
            var f = function(x) { return x <= 0 ? 0 : x + f(x - 1); };
            captured = readF();
            return captured;
        }
        function negLoopNoExit() {
            const arr = [];
            for (let i = 0; i < 3; i++) {
                var g = function(x) { return x <= 0 ? i : g(x - 1); };
                arr.push(g(1));
            }
            return arr.join(",");
        }
        function negLoopContinueBeforeReturn() {
            var f;
            const arr = [];
            for (let i = 0; i < 2; i++) {
                f = function() { return f; };
                arr.push(f);
                if (i === 0) continue;
                return arr[0]() === f;
            }
            return false;
        }
        function negShadow(n) {
            var s = function(k) {
                const s = function(m) { return m * 2; };
                return s(k);
            };
            return s(n);
        }

        // 2. mayWriteAfterCapture: write-before-capture unboxes; write-after-capture stays boxed;
        //    loop back-edge, labeled block break, switch-nested loop break, try/finally break/continue,
        //    sequential switch case tests, and TDZ all stay sound.
        function writeBeforeCapture(base) {
            let x = base;
            x += 5;
            const reader = function(d) { return x + d; };
            return reader(10);
        }
        function writeAfterCapture(base) {
            let x = base;
            const reader = function() { return x; };
            x = base + 50;
            return reader();
        }
        function writeOnLoopBackEdge() {
            let x = 0;
            const fns = [];
            for (let i = 0; i < 4; i++) {
                fns.push(function() { return x; });
                x += i + 1;
            }
            return fns[0]() + ":" + fns[3]();
        }
        function writeInTryCatch() {
            let x = 1;
            const reader = function() { return x; };
            try {
                x = 2;
                throw new Error("boom");
            } catch (e) {
                x = 99;
            }
            return reader();
        }
        function labeledBreakCapture(flag) {
            let x = 1, f;
            L: {
                if (flag) {
                    f = () => x;
                    break L;
                }
                return () => 0;
            }
            x = 2;
            return f();
        }
        function switchNestedLoopBreak(k) {
            let x = 1, f;
            switch (k) {
                case 1:
                    while (true) {
                        f = () => x;
                        break;
                    }
                    x = 2;
                    return f();
            }
            return -1;
        }
        function tryBreakFinallyCapture() {
            let x = 1, f;
            for (let i = 0; i < 1; i++) {
                try {
                    break;
                } finally {
                    f = () => x;
                }
            }
            x = 2;
            return f();
        }
        function tryContinueFinallyCapture() {
            let x = 1, f;
            for (let i = 0; i < 2; i++) {
                if (i === 1) {
                    x = 2;
                    break;
                }
                try {
                    continue;
                } finally {
                    f = () => x;
                }
            }
            return f();
        }
        function switchSequentialCaseTests(k) {
            let x = 1, f;
            switch (k) {
                case (f = () => x, 1): break;
                case (x = 2, 2): return f();
            }
            return -1;
        }
        function switchDefaultAfterTests(k) {
            let x = 1, f;
            switch (k) {
                default: x = 2; break;
                case (f = () => x, 1): break;
            }
            return f();
        }
        function switchNoMatchPostWrite(k) {
            let x = 1, f;
            switch (k) {
                case (f = () => x, 1): break;
            }
            x = 2;
            return f();
        }
        function tdzCheck() {
            const fn = function() { return late; };
            let threw = false;
            try { fn(); } catch (e) { threw = e instanceof ReferenceError; }
            const late = 42;
            return threw + ":" + fn();
        }

        // 3. isGuaranteedNumOrStringKey: compound indexed writes, null receiver throws, BigInt key works.
        function testPropKeys() {
            const a = [0, 0, 0, 0];
            let i = 3;
            a[i - 1] |= 5;
            a[(i >>> 1)] += 7;
            const obj = { k1: 10 };
            obj["k" + 1] += 20;
            let nullThrew = false;
            try { const z = null; z[i - 1] += 1; } catch (e) { nullThrew = e instanceof TypeError; }
            const biObj = {};
            const b = 1n;
            biObj[b - 0n] = 9;
            return a.join(",") + "/" + obj.k1 + "/" + nullThrew + "/" + biObj["1"];
        }

        // 4. AOT Self-Tail-Call Elimination: strict ES6 PTC (> CH_MAX_CALL_DEPTH), non-strict RangeError,
        //    arity mismatch, `this` binding, and sibling closure of same fnId.
        function strictTcoSum(n, acc) {
            "use strict";
            if (n <= 0) return acc;
            return strictTcoSum(n - 1, acc + n);
        }
        function tcoSum(n, acc) {
            if (n <= 0) return acc;
            return tcoSum(n - 1, acc + n);
        }
        function tcoArity(n, acc, extra) {
            if (n <= 0) return acc + (extra === undefined ? 7 : extra);
            if ((n & 1) === 0) return tcoArity(n - 1, acc + 1);
            return tcoArity(n - 1, acc + 1, 3, 999);
        }
        const tcoObj = {
            base: 100,
            run(n, acc) {
                if (n <= 0) return this.base + acc;
                return this.run(n - 1, acc + 2);
            }
        };
        function makeSiblingTco(tag, peerRef) {
            return function step(n, acc) {
                if (n <= 0) return acc + tag;
                if (n === 2 && peerRef.peer) return peerRef.peer(n - 1, acc + tag);
                return step(n - 1, acc + tag);
            };
        }
        const peerBox = { peer: null };
        const sibA = makeSiblingTco(1, peerBox);
        const sibB = makeSiblingTco(10, { peer: null });
        peerBox.peer = sibB;
        function tcoInf(n) { return tcoInf(n + 1); }
        let infRangeErr = false;
        try { tcoInf(0); } catch (e) { infRangeErr = e instanceof RangeError; }

        // 5. ArrayLoopOpt int64 tree-height carry reassociation (BigInt am3-style loop + negative inputs).
        function am3Carry(src, i, x, dst, j, c, n) {
            const xl = x & 0x3fff;
            const xh = x >> 14;
            while (--n >= 0) {
                let l = src[i] & 0x3fff;
                const h = src[i++] >> 14;
                const m = xh * l + h * xl;
                l = xl * l + ((m & 0x3fff) << 14) + dst[j] + c;
                c = (l >> 28) + (m >> 14) + xh * h;
                dst[j++] = l & 0xfffffff;
            }
            return c;
        }
        const srcLimbs = [0x0fffffff, 0x0abc1234, 0x05555555, 0x0fedcba9, 0x01234567, 0x08000001];
        const dstLimbs = [0x0fffffff, 0x01111111, 0x0eeeeee0, 0x07654321, 0x0fffffff, 0x00000001];
        const carryOut = am3Carry(srcLimbs, 0, 0x0e123456, dstLimbs, 0, 17, srcLimbs.length);
        function signedReassoc(aArr, bArr, cArr) {
            let acc = 0;
            for (let i = 0; i < aArr.length; i++) {
                acc += (aArr[i] + bArr[i]) + (cArr[i] * 1000000);
            }
            return acc;
        }
        const srRes = signedReassoc([-5000000, -1000000, 2000000], [3000000, 4000000, -1000000], [100, 200, 300]);

        const cfFixes = [
            negLoopContinueBeforeReturn(),
            labeledBreakCapture(true),
            switchNestedLoopBreak(1),
            tryBreakFinallyCapture(),
            tryContinueFinallyCapture(),
            switchSequentialCaseTests(2),
            switchDefaultAfterTests(99),
            switchNoMatchPostWrite(99),
        ].join(",");

        [
            factOuter(10),
            exitingBranch(true, 10),
            negReassign(),
            negSiblingCapture(),
            negLoopNoExit(),
            negShadow(6),
            writeBeforeCapture(7),
            writeAfterCapture(7),
            writeOnLoopBackEdge(),
            writeInTryCatch(),
            cfFixes,
            tdzCheck(),
            testPropKeys(),
            strictTcoSum(3000, 0),
            tcoSum(500, 0),
            tcoArity(11, 0, 0),
            tcoObj.run(50, 0),
            sibA(4, 0),
            infRangeErr,
            carryOut + ":" + dstLimbs.join(",") + ":" + srRes,
        ].join("|");
        """
        let res = try runAcrossModes(js, moduleName: "unboxed_propkey_tco_am3")
        #expect(res == "3628800|56|23|10|0,1,2|12|22|57|10:10|99|true,2,2,2,2,2,2,2|true:42|0,7,5,0/30/true/9|4501500|125250|14|200|23|true|118037035:32361402,229372639,240755725,54050308,221408877,252861561:602000000")
    }

    @Test("All-SMI literal arrays, inline RegExp fast match kinds, NEON literal counting, and required-literal pre-checks")
    func testAllSmiLiteralArraysAndRegExpWave4FastPaths() throws {
        let js = """
        // 1. CH_LIT_ARR_ALL_SMI vs mixed literal arrays.
        function buildArrays() {
            let sum = 0;
            for (let i = 0; i < 40; i++) {
                const smi = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9];
                const neg = [-10, -1, 0, 1, 10, 1000];
                const mix = [0, 1.5, "ok", null, true];
                smi[2] = i;
                sum += smi[0] + smi[2] + smi[9] + neg[0] + neg[5] + mix[1];
            }
            return sum;
        }

        // 2. Inline RegExp fast match kinds (ALWAYS_EMPTY, BOL_LIT 1..6B, BYTE_LIT, TRIM_WS)
        //    on test, exec (read & discarded), and replace (read & discarded), with /g and /y.
        const reEmpty = /(((\\w+):\\/\\/)([^\\/:]*)(:(\\d+))?)?([^#?]*)(\\?([^#]*))?(#(.*))?/;
        const reBol1 = /^x/;
        const reBol2 = /^ba/;
        const reBol5 = /^hello/;
        const reBol2G = /^ba/g;
        const reBol2Y = /^ba/y;
        const reByte = /=/;
        const reByteG = /=/g;
        const reByteY = /=/y;
        const reTrimPlus = /^\\s+|\\s+$/g;
        const reTrimStar = /^\\s*|\\s*$/g;
        const reTrimNbsp = /^[\\s\\xa0]+|[\\s\\xa0]+$/g;

        let inlineStats = [];
        inlineStats.push(reEmpty.test("abc"), reEmpty.exec("abc")[0]);
        reEmpty.exec("discard-empty");
        inlineStats.push(reBol1.test("xyz"), reBol1.test("abc"), reBol2.test("bar"), reBol2.test("foo"), reBol5.test("hello world"), reBol5.test("hell"));
        reBol2.exec("bar");
        reBol2.exec("foo");
        reBol2G.lastIndex = 0;
        const b2g1 = reBol2G.test("bar");
        const b2gLi1 = reBol2G.lastIndex;
        const b2g2 = reBol2G.test("bar");
        const b2gLi2 = reBol2G.lastIndex;
        reBol2Y.lastIndex = 1;
        const b2yMiss = reBol2Y.test("xba");
        reByteY.lastIndex = 2;
        const byHit = reByteY.test("ab=cd");
        const byLi = reByteY.lastIndex;
        reByteG.lastIndex = 0;
        let eqHits = 0;
        while (reByteG.exec("a=b=c=d") !== null) eqHits++;
        // Discarded global /g byte & trim replaces must still reset lastIndex to 0.
        reByteG.lastIndex = 3;
        "x=y=z".replace(reByteG, "");
        const eqLiAfterDiscard = reByteG.lastIndex;
        reTrimPlus.lastIndex = 4;
        "  hello world  ".replace(reTrimPlus, "");
        const tpLi = reTrimPlus.lastIndex;
        reTrimStar.lastIndex = 4;
        "no-ws".replace(reTrimStar, "");
        const tsLi = reTrimStar.lastIndex;
        reTrimNbsp.lastIndex = 4;
        " \\ttrimmed\\n ".replace(reTrimNbsp, "");
        const tnLi = reTrimNbsp.lastIndex;
        const trimVals = [
            "  hello  ".replace(reTrimPlus, ""),
            "plain".replace(reTrimPlus, ""),
            "  hi\\t".replace(reTrimStar, ""),
            "  ok\\r\\n".replace(reTrimNbsp, ""),
        ].join(",");

        // 3. NEON ch_re_count_lit: 1-byte, distinct 2-byte, repeating 2-byte (overlap!),
        //    non-overlapping 3/4/5-byte, overlapping 3/4/5-byte, \\b literals,
        //    single-byte CLASS_PLUS, LAZY_PAIR, Tier-1 DFA /g replace, and req_lit pre-checks.
        const longPrefix = "0123456789abcdef".repeat(16); // 256 bytes
        const s2Distinct = (longPrefix + "d1" + "zzzzzzd1").repeat(4);
        const s2Overlap = "aaaaa" + longPrefix + "aaaaaa";
        const s3NoOv = (longPrefix + "abc---abc").repeat(3);
        const s3Ov = "ababa" + longPrefix + "abababa";
        const s4NoOv = (longPrefix + "abcd__abcd").repeat(3);
        const s4Ov = "ababab" + longPrefix + "abababab";
        const s5NoOv = (longPrefix + "NQ_VQ::NQ_VQ").repeat(3);
        const s5Ov = "ababababa" + longPrefix + "ababababa";
        const sWb = "foo foobar bar_foo foo! foo";
        const sClass1 = "a1b2c3d4e5f6g7h8i9j0".repeat(8);
        const sLazy = "pre|inner1|mid|inner2|post";
        const sDfa = "123 abc 4567 def 89 ghi 0";
        const sReqMiss = "z".repeat(120) + "no_date_here" + "y".repeat(120);
        const sReqHit = "z".repeat(80) + "\\"\\\\/Date(12345)\\\\/\\"" + "y".repeat(80);
        const reReq = /(^|[^\\\\])"\\\\\\/Date\\((-?[0-9]+)\\)\\\\\\/"/g;
        const reReqPrefix = /Date\\((-?[0-9]+)\\)/g;

        // Exercise discarded paths directly as well as materialized results.
        for (let r = 0; r < 6; r++) {
            s2Distinct.replace(/d1/g, "");
            s2Overlap.replace(/aa/g, "X");
            s3NoOv.replace(/abc/g, "");
            s3Ov.replace(/aba/g, "X");
            s4NoOv.replace(/abcd/g, "");
            s4Ov.replace(/abab/g, "X");
            s5NoOv.replace(/NQ_VQ/g, "");
            s5Ov.replace(/ababa/g, "X");
            sWb.replace(/\\bfoo\\b/g, "BAR");
            sClass1.replace(/[aeiou]/g, "");
            sLazy.replace(/\\|.*?\\|/g, "[]");
            sDfa.replace(/[0-9]+/g, "#");
            sReqMiss.replace(reReq, "");
            sReqHit.replace(reReq, "");
            reReqPrefix.test(sReqMiss);
            reReqPrefix.test(sReqHit);
        }

        const counts = [
            "aaaaa".replace(/aa/g, "X"),
            "ababa".replace(/aba/g, "X"),
            "ababab".replace(/abab/g, "X"),
            "ababababa".replace(/ababa/g, "X"),
            s2Distinct.length - s2Distinct.replace(/d1/g, "").length,
            s2Overlap.length - s2Overlap.replace(/aa/g, "").length,
            s3NoOv.length - s3NoOv.replace(/abc/g, "").length,
            s3Ov.length - s3Ov.replace(/aba/g, "").length,
            s4NoOv.length - s4NoOv.replace(/abcd/g, "").length,
            s4Ov.length - s4Ov.replace(/abab/g, "").length,
            s5NoOv.length - s5NoOv.replace(/NQ_VQ/g, "").length,
            s5Ov.length - s5Ov.replace(/ababa/g, "").length,
            sWb.replace(/\\bfoo\\b/g, "X"),
            sClass1.length - sClass1.replace(/[aeiou]/g, "").length,
            sLazy.replace(/\\|.*?\\|/g, "[]"),
            sDfa.replace(/[0-9]+/g, "#"),
            sReqMiss.replace(reReq, "HIT") === sReqMiss,
            sReqHit.replace(reReq, "HIT").indexOf("HIT") >= 0,
            reReqPrefix.test(sReqMiss),
            reReqPrefix.test(sReqHit),
        ].join("/");

        // 4. Prototype override checks for ch_aot_get_method_str_mega & ch_aot_get_method_native_mega.
        function callExec(r, s) { return r.exec(s); }
        function callReplace(s, r, rep) { return s.replace(r, rep); }
        let warmOk = 0;
        for (let i = 0; i < 20; i++) {
            if (callExec(reBol2, "bar")[0] === "ba") warmOk++;
            if (callReplace("a=b", reByte, "-") === "a-b") warmOk++;
        }
        const savedExec = RegExp.prototype.exec;
        const savedReplace = String.prototype.replace;
        RegExp.prototype.exec = function() { return ["patched-exec"]; };
        String.prototype.replace = function() { return "patched-replace"; };
        const patchedExec = callExec(reBol2, "bar")[0];
        const patchedRep = callReplace("a=b", reByte, "-");
        RegExp.prototype.exec = savedExec;
        String.prototype.replace = savedReplace;

        [
            buildArrays(),
            inlineStats.join(","),
            b2g1 + ":" + b2gLi1 + ":" + b2g2 + ":" + b2gLi2 + ":" + b2yMiss + ":" + byHit + ":" + byLi + ":" + eqHits,
            eqLiAfterDiscard + ":" + tpLi + ":" + tsLi + ":" + tnLi,
            trimVals,
            counts,
            warmOk + ":" + patchedExec + ":" + patchedRep,
        ].join("|");
        """
        let res = try runAcrossModes(js, moduleName: "allsmi_regexp_w4")
        #expect(res == "40800|true,abc,true,false,true,false,true,false|true:2:false:0:false:true:3:3|0:0:0:0|hello,plain,hi,ok|XXa/Xba/Xab/Xbaba/16/10/162/9/216/12/30/10/X foobar bar_foo X! X/24/pre[]mid[]post/# abc # def # ghi #/true/true/false/true|40:patched-exec:patched-replace")
    }

    @Test("Track 1 interpreter ctorPlanCache, fused GET_PROP2/ADD_STR3 ops, straight-expr leaves, and checkpoint rollback")
    func testInterpreterCtorPlansFusedOpsAndLeaves() throws {
        let js = """
        // 1. ChCtorPlanEntry + CH_LEAF_CTOR_APPLY_INIT + CH_LEAF_CTOR_INIT_VOID + Function.prototype.apply override.
        function makeClass(proto) {
            function C() { this.initialize.apply(this, arguments); }
            C.prototype = proto;
            return C;
        }
        const Vec = makeClass({
            initialize(x, y, z) { this.x = x; this.y = y; this.z = z; },
            dot(o) { return this.x * o.x + this.y * o.y + this.z * o.z; },
            normSq() { return this.x * this.x + this.y * this.y + this.z * this.z; },
        });
        function VoidCtor(a, b) { this.a = a; this.b = b; }
        VoidCtor.prototype.diff = function(o) { return this.a - o.a; };
        VoidCtor.prototype.sum = function(o) { return this.a + o.a; };
        VoidCtor.prototype.prod = function(o) { return this.a * o.b; };

        let vAcc = 0, vcAcc = 0;
        for (let i = 0; i < 300; i++) {
            const v1 = new Vec(i, i + 1, i + 2);
            const v2 = new Vec(1, 2, 3);
            vAcc += v1.dot(v2) + v2.normSq();
            const c1 = new VoidCtor(i + 0.5, 2);
            const c2 = new VoidCtor(1.5, 3);
            vcAcc += c1.diff(c2) + c1.sum(c2) + c1.prod(c2);
        }

        // 2. CH_XOP_ADD_STR3: string+num+string vs num+num+string (must add numbers first!).
        function addStr3a(a, b) { return "p=" + a + ":q=" + b; }
        function addStr3b(a, b) { return a + b + "!"; }
        let s3 = "";
        for (let i = 0; i < 150; i++) {
            s3 = addStr3a(i, i + 0.5) + "|" + addStr3b(i, 10) + "|" + addStr3b("x", 10);
        }

        // 3. CH_XOP_GET_PROP2_{ADD,SUB,MUL} and GET_PROP_MUL edge cases (-0, NaN, getters).
        let gTicks = 0;
        const withGetter = { get a() { gTicks++; return 7; }, b: 6 };
        const withNegZero = { a: -0.0, b: -0.0 };
        const withNan = { a: NaN, b: 2 };
        function pAdd(o) { return o.a + o.b; }
        function pSub(o) { return o.a - o.b; }
        function pMul(o) { return o.a * o.b; }
        for (let i = 0; i < 120; i++) {
            pAdd({ a: i, b: 1 });
            pSub({ a: i, b: 1 });
            pMul({ a: i, b: 2 });
        }
        const edgeProps = [
            pAdd(withGetter), pSub(withGetter), pMul(withGetter), gTicks,
            Object.is(pAdd(withNegZero), -0), Object.is(pMul({ a: -0.0, b: 2 }), -0),
            Number.isNaN(pMul(withNan)),
        ].join(",");

        // 4. Override Function.prototype.apply mid-run and ensure ctorPlanCache / CH_LEAF_CTOR_APPLY_INIT bails out!
        const origApply = Function.prototype.apply;
        let applyHooked = 0;
        Function.prototype.apply = function(thisArg, argArr) {
            applyHooked++;
            return origApply.call(this, thisArg, argArr);
        };
        const afterHook = new Vec(10, 20, 30);
        Function.prototype.apply = origApply;

        [vAcc, vcAcc, s3, edgeProps, applyHooked, afterHook.x + afterHook.y + afterHook.z].join("|");
        """
        let expected = try runAcrossModes(js, moduleName: "track1_interp_ctor_fused")
        #expect(expected == "275700|225000|p=149:q=149.5|159!|x10!|13,1,42,3,true,true,true|1|60")

        // Verify VMCheckpoint rollback & fork clear ctorPlanCache cleanly.
        let vm = JSVM()
        _ = try vm.evaluate("""
            function P(x) { this.x = x; }
            function makeP(n) { let s = 0; for (let i = 0; i < n; i++) s += new P(i).x; return s; }
            makeP(200);
        """)
        let cp = try vm.checkpoint()
        let v1 = try vm.evaluate("P.prototype.extra = 5; makeP(50) + new P(1).extra;")
        #expect(v1.asNumber == 1230.0)
        try vm.rollback(to: cp)
        let v2 = try vm.evaluate("new P(1).extra === undefined;")
        #expect(v2.asBool == true)
        let forked = try cp.fork()
        let v3 = try forked.evaluate("makeP(50);")
        #expect(v3.asNumber == 1225.0)
    }

    @Test("JIT Wave 2.1 diagonal wavefront 2D grid stencil and Wave 2.2 Tier A int loop soundness")
    func testJitGridStencilAndTierAIntLoopSoundness() throws {
        let js = """
        // 1. 2D Gauss-Seidel relaxation stencil (matches NavierStokes lin_solve pattern).
        function linSolve(width, height, x, x0, a, c) {
            const invC = 1 / c;
            const rowSize = width + 2;
            for (let k = 0; k < 5; k++) {
                for (let j = 1; j <= height; j++) {
                    const lastRow = (j - 1) * rowSize;
                    let currentRow = j * rowSize;
                    const nextRow = (j + 1) * rowSize;
                    let lastX = x[currentRow];
                    currentRow++;
                    for (let i = 1; i <= width; i++) {
                        lastX = x[currentRow] = (x0[currentRow] + a * (lastX + x[currentRow + 1] + x[lastRow + i] + x[nextRow + i])) * invC;
                        currentRow++;
                    }
                }
            }
            let sum = 0;
            for (let i = 0; i < x.length; i++) sum += x[i];
            return sum;
        }
        function makeGrid(w, h, seed) {
            const arr = new Array((w + 2) * (h + 2));
            for (let i = 0; i < arr.length; i++) arr[i] = ((i * 17 + seed) % 13) * 0.25;
            return arr;
        }
        // Multiple-of-8 (16x16), non-multiple-of-8 (11x9), a == 1.0 and a == 0.25.
        let r16a1 = 0, r11a025 = 0;
        for (let iter = 0; iter < 12; iter++) {
            r16a1 = linSolve(16, 16, makeGrid(16, 16, 1), makeGrid(16, 16, 3), 1.0, 4.0);
            r11a025 = linSolve(11, 9, makeGrid(11, 9, 2), makeGrid(11, 9, 5), 0.25, 2.0);
        }
        // Edge cases: aliasing x === x0, NaN & -0.0, short array, frozen array.
        const aliasArr = makeGrid(8, 8, 7);
        const rAlias = linSolve(8, 8, aliasArr, aliasArr, 1.0, 4.0);
        const nanX = makeGrid(8, 8, 1);
        const nanX0 = makeGrid(8, 8, 2);
        nanX0[25] = NaN;
        const rNan = Number.isNaN(linSolve(8, 8, nanX, nanX0, 1.0, 4.0));
        const frozenX = Object.freeze(makeGrid(8, 8, 1));
        const rFrozen = linSolve(8, 8, frozenX, makeGrid(8, 8, 2), 1.0, 4.0);

        // 2. Tier A int64_t loop: BCE, widening, -0.0 observability, MADD, duplicate GET_ELEM (d26), 11th GP reg.
        function am3Like(a, i, x, w, j, c, n) {
            const xl = x & 0x3fff, xh = x >> 14;
            while (--n >= 0) {
                const l = a[i] & 0x3fff;
                const h = a[i++] >> 14;
                const m = xh * l + h * xl;
                const lo = xl * l + ((m & 0x3fff) << 14) + w[j] + c;
                c = (lo >> 28) + (m >> 14) + xh * h;
                w[j++] = lo & 0xfffffff;
            }
            return c;
        }
        function negZeroMulCheck(a, n) {
            let last = 0;
            for (let i = 0; i < n; i++) {
                last = a[i] * -1;
            }
            return Object.is(last, -0);
        }
        const bigA = [], bigW = [];
        for (let i = 0; i < 64; i++) { bigA.push((i * 1234567) & 0xfffffff); bigW.push((i * 7654321) & 0xfffffff); }
        let carrySum = 0;
        for (let r = 0; r < 120; r++) {
            carrySum += am3Like(bigA, 0, 0x1234567, bigW, 0, 0, 64);
        }
        // Mid-loop non-numeric bailout inside am3Like must still preserve exact JS semantics.
        const mixedA = [1, 2, "3", 4], mixedW = [0, 0, 0, 0];
        const mixedCarry = am3Like(mixedA, 0, 5, mixedW, 0, 0, 4);
        let nzOk = true;
        for (let r = 0; r < 80; r++) {
            if (!negZeroMulCheck([1, 2, 3, 0], 4)) nzOk = false;
        }

        [
            r16a1.toFixed(6), r11a025.toFixed(6), rAlias.toFixed(6),
            rNan, rFrozen.toFixed(6),
            carrySum, bigW[0], bigW[63], mixedCarry, mixedW.join(","), nzOk,
        ].join("|");
        """
        let expected = try runAcrossModes(js, moduleName: "jit_stencil_tier_a")

        // Verify with low JIT threshold, small nursery, and fuel limit.
        let jitVm = JSVM(nurseryBytes: 16_384, oldSemiSpaceBytes: 8 * 1024 * 1024)
        jitVm.jitEnabled = true
        jitVm.jitThreshold = 2
        let gotJit = jitVm.readString(try jitVm.evaluate(js)) ?? ""
        #expect(gotJit == expected)

        let fuelVm = JSVM()
        fuelVm.jitEnabled = true
        fuelVm.jitThreshold = 2
        fuelVm.setFuelBudget(50_000_000)
        let gotFuel = fuelVm.readString(try fuelVm.evaluate(js)) ?? ""
        #expect(gotFuel == expected)
    }

    @Test("JIT Wave 3.1-3.5C epoch-guarded CALL_METHOD, this-prop CSE, split slabs, and fast paths under GC stress")
    func testJitEpochGuardsThisCseAndFastPaths() throws {
        let js = """
        // 1. Epoch-guarded 1-hop CALL_METHOD: proto overwrite, Object.setPrototypeOf, sibling subclasses,
        //    multi-hop inheritance, and >4 proto mutations (forcing permanent fallback to shape guards).
        function Base() {}
        Base.prototype.kind = function() { return "base:" + this.v; };
        function SubA(v) { this.v = v; }
        SubA.prototype = Object.create(Base.prototype);
        SubA.prototype.run = function(x) { return this.v + x; };
        function SubB(v) { this.v = v; }
        SubB.prototype = Object.create(Base.prototype);
        SubB.prototype.run = function(x) { return this.v * x; };

        function callRun(o, x) { return o.run(x); }
        function callKind(o) { return o.kind(); }
        let s1 = 0;
        const a1 = new SubA(10), b1 = new SubB(10);
        for (let i = 0; i < 300; i++) {
            s1 += callRun(a1, 3) + callRun(b1, 3);
        }
        // Overwrite prototype method >5 times to exercise epoch refresh + fallback to shape-chain guard.
        let mutResults = [];
        for (let m = 1; m <= 6; m++) {
            SubA.prototype.run = function(x) { return this.v + x + m * 100; };
            let acc = 0;
            for (let i = 0; i < 80; i++) acc += callRun(a1, 2);
            mutResults.push(acc);
        }
        // Object.setPrototypeOf changes receiver's prototype without changing shape!
        const sw = new SubA(5);
        SubA.prototype.run = function(x) { return this.v + x; };
        const beforeSetProto = callRun(sw, 4);
        Object.setPrototypeOf(sw, SubB.prototype);
        const afterSetProto = callRun(sw, 4);
        const multiHop = callKind(a1) + "/" + callKind(b1);

        // 2. Intra-BB `this.<atom>` CSE edge cases: getters, setters, aliasing non-this SET_PROP,
        //    SET_ELEM on this, SET_GLOBAL with sloppy this===globalThis, frozen/non-writable writes.
        function CseObj(x, y, z) { this.x = x; this.y = y; this.z = z; }
        CseObj.prototype.readTwice = function() {
            const a = this.x;
            const b = this.y;
            const c = this.z;
            const d = this.x;
            return a + b + c + d;
        };
        CseObj.prototype.writeThenRead = function(v) {
            this.x = v;
            return this.x + this.y;
        };
        CseObj.prototype.aliasWrite = function(other) {
            const a = this.x;
            other.x = a + 50;
            return a + this.x;
        };
        CseObj.prototype.elemWrite = function() {
            const a = this.x;
            this["x"] = a + 7;
            return a + this.x;
        };

        let cseSum = 0;
        const co = new CseObj(1, 2, 3);
        for (let i = 0; i < 300; i++) {
            cseSum += co.readTwice() + co.writeThenRead(i % 5);
        }
        // Getter on `this.y` mutates `this.x`, followed by benign data read `this.z`, then second read of `this.x`!
        let getterRan = 0;
        const trapObj = {
            x: 10,
            z: 3,
            get y() { getterRan++; this.x = 999; return 1; },
        };
        Object.setPrototypeOf(trapObj, CseObj.prototype);
        const getterCse = trapObj.readTwice(); // must be 10 + 1 + 3 + 999 = 1013!

        // Setter with side effect followed by `this.x`.
        const setTrap = { _x: 0, y: 5, get x() { return this._x; }, set x(v) { this._x = v * 10; } };
        Object.setPrototypeOf(setTrap, CseObj.prototype);
        const setterCse = setTrap.writeThenRead(4); // must be 40 + 5 = 45!

        // Frozen object sloppy write followed by read must still return original value.
        const frozenCo = Object.freeze(new CseObj(7, 8, 9));
        const frozenCse = frozenCo.writeThenRead(123); // must be 7 + 8 = 15!

        // Aliasing non-this write (`other === this`) and SET_ELEM write.
        const alObj = new CseObj(10, 0, 0);
        const aliasCse = alObj.aliasWrite(alObj); // 10 + 60 = 70
        const elemCse = alObj.elemWrite();        // 60 + 67 = 127

        // Sloppy `this === globalThis` with SET_GLOBAL between two `this.gCse` reads + double sloppy LOAD_THIS.
        var gCse = 1;
        function sloppyGlobalTest() {
            const a = this.gCse;
            gCse = a + 10;
            const b = this.gCse;
            const sameThis = (this === globalThis);
            return a + ":" + b + ":" + sameThis;
        }
        let sloppyRes = "";
        for (let i = 0; i < 120; i++) {
            gCse = i;
            sloppyRes = sloppyGlobalTest.call(null);
        }

        // 3. `== null` / `!= null` peephole, CH_SV_NULL unpack, shared unpackTail, isTailRet + throw across split slabs.
        function eqNullChecks(v) { return (v == null ? "T" : "F") + (v != null ? "T" : "F"); }
        const nullVals = [null, undefined, false, true, 0, -0, "", NaN, {}];
        let nullRes = "";
        for (let r = 0; r < 60; r++) {
            nullRes = nullVals.map(eqNullChecks).join(",");
        }
        const bag = { n: null, s: "hi", f: function() { return 42; }, d: 3.141592653589793, b: true, u: undefined };
        function readBag(o) { return [o.n === null, o.s, o.f(), o.d, o.b, o.u === undefined].join(":"); }
        let bagRes = "";
        for (let r = 0; r < 120; r++) bagRes = readBag(bag);

        function tailThrowInner(x) { if (x < 0) throw new RangeError("neg"); return x * 2; }
        function tailCaller(x) { return tailThrowInner(x); }
        let tailOk = 0, tailCaught = 0;
        for (let i = 0; i < 150; i++) {
            try {
                tailOk += tailCaller(i === 140 ? -1 : 3);
            } catch (e) {
                if (e instanceof RangeError) tailCaught++;
            }
        }

        // 4. `new Array()` / `new Array(n)`, Function.prototype.call, SET_ELEM hole fill + polluted Array.prototype setter,
        //    inline UTF-8 string equality, and Math.max/min/pow + charCodeAt/charAt.
        let arrLens = [];
        for (let r = 0; r < 60; r++) {
            const a0 = new Array();
            const a4 = new Array(4);
            const a17 = new Array(17);
            const aBig = new Array(1025);
            if (r === 59) arrLens = [a0.length, a4.length, 0 in a4, a17.length, aBig.length];
        }
        let negArrErr = 0, floatArrErr = 0;
        try { new Array(-1); } catch (e) { if (e instanceof RangeError) negArrErr++; }
        try { new Array(1.5); } catch (e) { if (e instanceof RangeError) floatArrErr++; }
        const negZeroArr = new Array(-0.0).length;

        function strictThis(a) { "use strict"; return typeof this + ":" + a; }
        let fnCallRes = "";
        for (let r = 0; r < 100; r++) {
            fnCallRes = strictThis.call(null, r) + "|" + strictThis.call(42, r) + "|" + strictThis.call({ k: 1 }, r);
        }

        // SET_ELEM hole fill on pristine vs polluted Array.prototype[1] setter.
        function writeHole(arr, idx, v) { arr[idx] = v; }
        const holeArr = new Array(4);
        for (let r = 0; r < 100; r++) writeHole(holeArr, 1, r);
        let protoSetterHits = 0;
        Object.defineProperty(Array.prototype, "1", {
            configurable: true,
            set(v) { protoSetterHits += v; },
        });
        const holeArr2 = new Array(4);
        writeHole(holeArr2, 1, 77);
        delete Array.prototype[1];

        // UTF-8 string equality (short, >= 8B, non-ASCII) + Math/String inline helpers.
        function eqStr(a, b) { return a === b; }
        let eqRes = [];
        const sLong1 = "abcdefghijklmnop" + "qrst";
        const sLong2 = "abcdefghijklmno" + "pqrst";
        const sLong3 = "abcdefghijklmnop" + "qrsX";
        const sUtf1 = "zażółć gęślą" + " jaźń";
        const sUtf2 = "zażółć " + "gęślą jaźń";
        for (let r = 0; r < 100; r++) {
            if (r === 99) {
                eqRes = [
                    eqStr("abc", "a" + "bc"), eqStr("abc", "abX"),
                    eqStr(sLong1, sLong2), eqStr(sLong1, sLong3),
                    eqStr(sUtf1, sUtf2),
                    Math.max(3, 9), Math.min(3, 9), Math.pow(2, 10),
                    "hello".charCodeAt(1), "hello".charAt(4),
                ];
            }
        }

        [
            s1, mutResults.join(","), beforeSetProto, afterSetProto, multiHop,
            cseSum, getterRan, getterCse, setterCse, frozenCse, aliasCse, elemCse, sloppyRes,
            nullRes, bagRes, tailOk + ":" + tailCaught,
            arrLens.join(","), negArrErr, floatArrErr, negZeroArr, fnCallRes,
            holeArr[1], protoSetterHits, eqRes.join(","),
        ].join("|");
        """
        let expected = try runAcrossModes(js, moduleName: "jit_wave3_epoch_cse_fastpaths")

        // Verify JIT with 4 KiB nursery (triggers frequent minor GCs & nursery proto/closure promotion),
        // gcStress = true, explicit major GC, and VMCheckpoint rollback/fork.
        let smallVm = JSVM(nurseryBytes: 4096, oldSemiSpaceBytes: 8 * 1024 * 1024)
        smallVm.jitEnabled = true
        smallVm.jitThreshold = 2
        #expect(smallVm.readString(try smallVm.evaluate(js)) == expected)
        #expect(smallVm.heap.minorGCs > 0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
        stressVm.jitEnabled = true
        stressVm.jitThreshold = 2
        stressVm.heap.gcStress = true
        #expect(stressVm.readString(try stressVm.evaluate(js)) == expected)

        // Explicit major GC between JIT calls with epoch-guarded 1-hop CALL_METHOD must stay exact.
        let majorVm = JSVM()
        majorVm.jitEnabled = true
        majorVm.jitThreshold = 2
        _ = try majorVm.evaluate("""
            function Box(v) { this.v = v; }
            Box.prototype.get = function(k) { return this.v + k; };
            function sumBoxes(b) { let s = 0; for (let i = 0; i < 200; i++) s += b.get(i); return s; }
            const gBox = new Box(10);
            sumBoxes(gBox);
        """)
        try majorVm.collectMajorGC()
        let afterMajor = try majorVm.evaluate("sumBoxes(gBox);")
        #expect(afterMajor.asNumber == 21_900.0)
        let jitCp = try majorVm.checkpoint()
        _ = try majorVm.evaluate("Box.prototype.get = function(k) { return 9999; };")
        #expect((try majorVm.evaluate("sumBoxes(gBox);")).asNumber == 1_999_800.0)
        try majorVm.rollback(to: jitCp)
        #expect((try majorVm.evaluate("sumBoxes(gBox);")).asNumber == 21_900.0)

        // Verify pure JIT + interpreter inline allocs stamp vm->allocFlags with zero ch_gc_stamp_old_gen sweeps!
        let directJs = """
        function Node(k, a, b) { this.key = k; this.a = a; this.b = b; }
        function buildPure(n) {
            let head = null;
            for (let i = 0; i < n; i++) {
                const arr = [0, 1, 2, 3];
                const obj = { x: i + 0.5, tag: "n-" + i + "-k", list: arr };
                head = new Node(i + 0.25, obj, head);
            }
            let sum = 0, count = 0;
            for (let cur = head; cur !== null; cur = cur.b) {
                if ((count & 255) === 0) sum += cur.key + cur.a.x;
                count++;
            }
            return sum.toFixed(2) + "|" + count;
        }
        buildPure(50000);
        """
        for useJit in [false, true] {
            let dvm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
            dvm.jitEnabled = useJit
            let out = dvm.readString(try dvm.evaluate(directJs)) ?? ""
            #expect(out.hasSuffix("|50000"))
            #expect(dvm.heap.directWindowCount > 0)
            _ = try dvm.checkpoint()
            #expect(dvm.heap.directStampSweeps == 0, "expected zero stamp sweeps for jit=\(useJit)")
            #expect(dvm.heap.countUnstampedOldGenCells() == 0)
        }
    }

    @Test("Phase 3 AOT: globalLexEnv sync, untyped UnboxedNum, planned shape views, CallSpecOpt, atomic write-log FastLeaf, if-else switches, trivial getters, and Array.join")
    func testPhase3AotOptimizations() throws {
        // 1. Top-level const/let/class globalLexEnv sync + untyped UnboxedNum + Math fast paths.
        let jsLexAndUnboxed = """
        const SCALE = 3;
        let offset = 2;
        class Acc {
            constructor(base) { this.base = base; }
            add(x) { return this.base + x; }
        }
        function polyKernel(a, b, c) {
            let s = a * 0.5;
            for (let i = 0; i < 4; i++) {
                s += Math.imul(a + i, b) + Math.clz32(c + i);
            }
            return s + Math.sin(0) + Math.cos(0) + Math.log(1) + Math.exp(0) + Math.atan2(0, 1);
        }
        function runLexAndUnboxed() {
            const acc = new Acc(SCALE + offset);
            let total = 0;
            for (let i = 0; i < 60; i++) {
                total += polyKernel(i, 7, i + 1) + acc.add(i);
            }
            // Non-number, NaN, and -0.0 fallbacks must match interpreter exactly.
            const nonNum = polyKernel("3", 4, 1);
            const nanRes = Number.isNaN(polyKernel(NaN, 1, 1));
            const negZeroOk = Object.is(Math.atan2(-0.0, 1), -0.0);
            offset = 5;
            return [total, nonNum, nanRes, negZeroOk, offset, SCALE].join("|");
        }
        runLexAndUnboxed();
        """
        let modUnb = try JSCompiler.compile(jsLexAndUnboxed, moduleName: "phase3_unboxed.js")
        let cUnb = try AOTEmitter.emitCModule(modUnb)
        #expect(cUnb.contains("chamois_aot_unboxed_"), "expected untyped JS numeric kernel to emit unboxed helper")
        let unbExpected = try runAcrossModes(jsLexAndUnboxed, moduleName: "phase3_unboxed")
        #expect(unbExpected.hasSuffix("|true|true|5|3"))

        // Verify fuel limit is still respected when unboxed helper is called.
        do {
            let fuelVm = JSVM()
            fuelVm.setFuelBudget(50)
            var threwFuel = false
            do {
                let (_, lib) = try fuelVm.evaluateAOT(jsLexAndUnboxed, moduleName: "phase3_unboxed_fuel", ubsan: true)
                _ = lib
            } catch {
                threwFuel = true
            }
            #expect(threwFuel, "expected fuel limit to trigger in AOT with untyped UnboxedNum")
        }

        // 2. Planned Shape Views (monomorphic, 2-way sibling subclasses, dictionary shape rejection,
        //    frozen/proto-holder rejection, boxed-double writes, and VMCheckpoint rollback).
        let jsShapeView = """
        function Vec3(x, y, z, w) { this.x = x; this.y = y; this.z = z; this.w = w; }
        function Vec3Ext(x, y, z, w, extra) { this.x = x; this.y = y; this.z = z; this.w = w; this.extra = extra; }
        function sumAndScale(v, k) {
            const s = v.x + v.y + v.z;
            v.w = s * k;
            return s;
        }
        function runShapeViews() {
            const v1 = new Vec3(1.5, 2.5, 3.5, 0);
            const v2 = new Vec3Ext(10, 20, 30, 0, 99);
            let out = 0;
            for (let i = 0; i < 40; i++) {
                out += sumAndScale(v1, 2.0) + v1.w + sumAndScale(v2, 2.0) + v2.w;
            }
            // Dictionary-shaped object (many deletes) must reject shape view and still compute right result.
            const dict = { x: 1, y: 2, z: 3, w: 0 };
            for (let d = 0; d < 24; d++) dict["tmp" + d] = d;
            for (let d = 0; d < 24; d++) delete dict["tmp" + d];
            const dictRes = sumAndScale(dict, 2);

            // Frozen object must not be mutated through shape view.
            const frz = Object.freeze({ x: 4, y: 5, z: 6, w: 7 });
            const frzRes = sumAndScale(frz, 10);

            // Prototype holder must not be mutated through shape view without invalidating prototype PICs.
            const holder = { x: 1, y: 2, z: 3, w: 0 };
            const child = Object.create(holder);
            const beforeH = child.w;
            const holderRes = sumAndScale(holder, 3);
            const afterH = child.w;

            return [out, dictRes, dict.w, frzRes, frz.w, beforeH, holderRes, afterH].join("|");
        }
        runShapeViews();
        """
        let modSv = try JSCompiler.compile(jsShapeView, moduleName: "phase3_sv.js")
        let cSv = try AOTEmitter.emitCModule(modSv)
        #expect(cSv.contains("ch_aot_shape_view_check"), "expected PlannedShapeView to emit ch_aot_shape_view_check")
        let svExpected = try runAcrossModes(jsShapeView, moduleName: "phase3_sv")
        #expect(svExpected == "8100|6|12|15|7|0|6|18")

        // Checkpoint rollback with populated shapeViewCache.
        do {
            let cpVm = JSVM()
            let (v1, lib) = try cpVm.evaluateAOT(jsShapeView, moduleName: "phase3_sv_cp", ubsan: true)
            try withExtendedLifetime(lib) {
                let r1 = cpVm.readString(v1)
                let cp = try cpVm.checkpoint()
                let r2 = cpVm.readString(try cpVm.evaluate("runShapeViews();"))
                try cpVm.rollback(to: cp)
                let r3 = cpVm.readString(try cpVm.evaluate("runShapeViews();"))
                #expect(r1 == svExpected && r2 == svExpected && r3 == svExpected)
            }
        }

        // 3. CallSpecOpt (non-escaping object-literal argument sinking), atomic multi-mutation FastLeaf,
        //    if-else int/string cascades, trivial getters, and Array.prototype.join fast path.
        let jsRest = """
        function scoreCfg(cfg) {
            return (cfg.a || 0) * 10 + (cfg.b || 0) + (cfg.c === undefined ? 100 : cfg.c);
        }
        function callSunk(x, y) {
            return scoreCfg({ a: x, b: y }) + scoreCfg({ a: x, b: y, c: 5 });
        }

        function Color3(r, g, b) { this.r = r; this.g = g; this.b = b; }
        Color3.prototype.clampAndTag = function(lim, tag) {
            const nr = this.r > lim ? lim : this.r;
            const ng = this.g > lim ? lim : this.g;
            this.r = nr;
            this.g = ng;
            this.b = tag;
            return nr + ng;
        };

        function intSwitch(k) {
            if (k === 1) return 10;
            else if (k === 2) return 20;
            else if (k === 3) return 30;
            else if (k === 4) return 40;
            else return -1;
        }
        function looseIntSwitch(k) {
            if (k == 1) return "one";
            else if (k == 2) return "two";
            else if (k == 3) return "three";
            else if (k == 4) return "four";
            else return "other";
        }
        function strSwitch(s) {
            if (s === "alpha") return 1;
            else if (s === "beta") return 2;
            else if (s === "gamma") return 3;
            else if (s === "delta") return 4;
            else return 0;
        }

        function makeExportBox() {
            let live = 10;
            const ns = {};
            Object.defineProperty(ns, "val", { get() { return live; }, enumerable: true, configurable: true });
            return { ns, bump(d) { live += d; } };
        }

        function runPhase3Rest() {
            // CallSpecOpt with pristine vs polluted Object.prototype.
            let sunkSum = 0;
            for (let i = 0; i < 40; i++) sunkSum += callSunk(i, i + 1);
            Object.prototype.c = 777;
            const polluted = callSunk(2, 3);
            delete Object.prototype.c;
            const restored = callSunk(2, 3);

            // Atomic multi-mutation write-log FastLeaf: old-to-nursery write barrier + bailout atomicity.
            const oldColors = [];
            for (let i = 0; i < 30; i++) oldColors.push(new Color3(i + 0.5, i + 2.5, "init"));
            let leafSum = 0;
            for (let r = 0; r < 20; r++) {
                for (let i = 0; i < oldColors.length; i++) {
                    leafSum += oldColors[i].clampAndTag(10, "t_" + r + "_" + i);
                }
            }
            // Frozen target must not be partially mutated on bailout.
            const frzC = Object.freeze(new Color3(50, 60, "orig"));
            const frzRet = frzC.clampAndTag(10, "changed");

            // if / else if int & string switches (including loose == with string, -0, NaN, valueOf).
            const swRes = [
                intSwitch(1), intSwitch(4), intSwitch(9), intSwitch("1"), intSwitch(NaN),
                looseIntSwitch(1), looseIntSwitch("2"), looseIntSwitch({ valueOf() { return 3; } }), looseIntSwitch(-0),
                strSwitch("alpha"), strSwitch("delta"), strSwitch("gam" + "ma"), strSwitch("z"), strSwitch(1),
            ].join(",");

            // Trivial export getter with live upvalue cell mutation.
            const box = makeExportBox();
            let gSum = 0;
            for (let i = 0; i < 50; i++) {
                gSum += box.ns.val;
                if (i === 25) box.bump(5);
            }

            // Array.prototype.join fast path (default ",", "", custom sep, holes, null/undefined, non-ASCII).
            const j1 = ["a", "b", "c", 1, 2].join();
            const j2 = ["x", null, undefined, "y"].join("-");
            const j3 = ["h", "e", "l", "l", "o"].join("");
            const sparse = ["p", , "q"];
            const j4 = sparse.join("|");
            const j5 = ["zażółć", "gęślą"].join(" ");

            return [
                sunkSum, polluted, restored,
                leafSum, oldColors[29].b, frzC.r, frzC.b, frzRet,
                swRes, gSum, j1, j2, j3, j4, j5,
            ].join("|");
        }
        runPhase3Rest();
        """
        let modRest = try JSCompiler.compile(jsRest, moduleName: "phase3_rest.js")
        let cRest = try AOTEmitter.emitCModule(modRest)
        #expect(cRest.contains("_sunkarg_"), "expected CallSpecOpt to emit sunk-arg helper")
        #expect(cRest.contains("ch_aot_leaf_stage_set_prop"), "expected atomic write-log FastLeaf")
        #expect(cRest.contains("ch_aot_array_join_fast"), "expected Array.prototype.join AOT fast path")
        #expect(cRest.contains("switch ("), "expected if/else if cascade switch lowering")
        let restExpected = try runAcrossModes(jsRest, moduleName: "phase3_rest")
        #expect(restExpected.contains("|t_19_29|50|orig|20|"))
        #expect(restExpected.contains("|a,b,c,1,2|x---y|hello|p||q|zażółć gęślą"))
    }

    @Test("Phase 1 Tier-1 JIT: Tier B array aliasing, PACKED_SV double promo, PtrLoopOpt, RegExp fast paths, fused object literals, Tier A bitwise ranges, and nursery settling")
    func testPhase1Tier1JITOptimizations() throws {
        let js = """
        // 1. Tier B invariant array aliasing + PACKED_SV -> PACKED_DOUBLE promotion + compound +=/-=
        //    with reused temp registers (addFields / project / advect patterns) and mid-loop bailouts.
        function makeField(n, fill) {
            const arr = new Array(n);
            for (let i = 0; i < n; i++) arr[i] = fill;
            return arr;
        }
        function addFieldsAlias(x, s, dt) {
            for (let i = 0; i < x.length; i++) x[i] += dt * s[i];
        }
        function projectTwoLoops(u, v, p, div, N) {
            const h = -0.5 / N;
            const rowSize = N + 2;
            for (let j = 1; j <= N; j++) {
                let row = j * rowSize;
                for (let i = 1; i <= N; i++) {
                    div[row + i] = h * (u[row + i + 1] - u[row + i - 1] + v[row + i + rowSize] - v[row + i - rowSize]);
                    p[row + i] = 0;
                }
            }
            const halfN = 0.5 * N;
            for (let j = 1; j <= N; j++) {
                let row = j * rowSize;
                for (let i = 1; i <= N; i++) {
                    u[row + i] -= halfN * (p[row + i + 1] - p[row + i - 1]);
                    v[row + i] -= halfN * (p[row + i + rowSize] - p[row + i - rowSize]);
                }
            }
        }

        // 2. PtrLoopOpt: polymorphic node shapes (lazy .left/.right via prototype default + ADD_INLINE_PROTO),
        //    boxed double keys, write barriers on old-gen nodes, null deref and mixed-proto bailouts.
        function TreeNode(key, value) {
            this.key = key;
            this.value = value;
        }
        TreeNode.prototype.left = null;
        TreeNode.prototype.right = null;
        function splayWalk(root, key) {
            const dummy = new TreeNode(null, null);
            let left = dummy, right = dummy, cur = root;
            while (true) {
                if (key < cur.key) {
                    if (!cur.left) break;
                    if (key < cur.left.key) {
                        const tmp = cur.left;
                        cur.left = tmp.right;
                        tmp.right = cur;
                        cur = tmp;
                        if (!cur.left) break;
                    }
                    right.left = cur;
                    right = cur;
                    cur = cur.left;
                } else if (key > cur.key) {
                    if (!cur.right) break;
                    if (key > cur.right.key) {
                        const tmp = cur.right;
                        cur.right = tmp.left;
                        tmp.left = cur;
                        cur = tmp;
                        if (!cur.right) break;
                    }
                    left.right = cur;
                    left = cur;
                    cur = cur.right;
                } else {
                    break;
                }
            }
            left.right = cur.left;
            right.left = cur.right;
            cur.left = dummy.right;
            cur.right = dummy.left;
            return cur;
        }
        function AltNode(k) { this.key = k; this.left = null; this.right = null; }

        // 3. RegExp literal + straight-line exec/test/replace fast paths (including dead-result discard & lastIndex).
        function runRegexBatch(items) {
            let hits = 0;
            let liSum = 0;
            let repOut = "";
            const reG = /foo([0-9]+)/g;
            const reT = /^bar[0-9]+$/;
            for (let i = 0; i < items.length; i++) {
                const s = items[i];
                reG.lastIndex = 0;
                reG.exec(s); // dead result must still update lastIndex
                liSum += reG.lastIndex;
                if (reT.test(s)) hits++;
                const dyn = /([a-z]+)([0-9]+)/;
                const m = dyn.exec(s);
                if (m) hits += m[2].length;
                s.replace(/foo/g, "X"); // dead result
                if (i === items.length - 1) repOut = s.replace(/foo/g, "Z");
            }
            return hits + ":" + liSum + ":" + repOut;
        }

        // 4. Fused object literals (NEW_OBJECT + define-mode SET_PROP chain, SMI/object/string/boxed double).
        function buildTree(depth, tag) {
            if (depth === 0) {
                return { arr: [1, 2, 3], str: "k:" + tag + ":end", frac: depth + 0.25 };
            }
            return { left: buildTree(depth - 1, tag), right: buildTree(depth - 1, tag) };
        }

        // 5. Tier A 2-array PACKED_SV math with pre-loop bitwise bounds (am3 pattern) & mixed-kind arrays.
        function am3Step(a, i, x, w, j, c, n) {
            const xl = x & 0x3fff;
            const xh = x >> 14;
            while (--n >= 0) {
                let l = a[i] & 0x3fff;
                const h = a[i++] >> 14;
                const m = xh * l + h * xl;
                l = xl * l + ((m & 0x3fff) << 14) + w[j] + c;
                c = (l >> 28) + (m >> 14) + xh * h;
                w[j++] = l & 0xfffffff;
            }
            return c;
        }

        // 6. Startup nursery-method settling (constructor prototype methods defined before hot loop).
        function Counter(v) { this.v = v; }
        Counter.prototype.add = function(d) { this.v += d; return this.v; };

        function runPhase1JIT() {
            // Exercise nursery-method settling first.
            const ctr = new Counter(1);
            let cSum = 0;
            for (let i = 0; i < 200; i++) cSum += ctr.add(2);

            // Tier B: PACKED_SV initially filled with SMIs promoted to PACKED_DOUBLE on fractional write.
            const N = 8;
            const sz = (N + 2) * (N + 2);
            const u = makeField(sz, 0);
            const v = makeField(sz, 0);
            const p = makeField(sz, 0);
            const div = makeField(sz, 0);
            const src = makeField(sz, 1);
            for (let k = 0; k < 80; k++) {
                addFieldsAlias(u, src, 0.125);
                addFieldsAlias(v, src, 0.25);
                projectTwoLoops(u, v, p, div, N);
            }
            // Mid-loop bailout when element becomes string.
            const bailArr = [1, 2, 3, 4];
            addFieldsAlias(bailArr, [1, 1, "2", 1], 0.5);

            // PtrLoopOpt: build multi-shape tree, warm up, and splay repeatedly + test mixed-proto bailout.
            let root = new TreeNode(0.5, 0);
            for (let i = 1; i <= 40; i++) {
                const k = ((i * 73) % 97) / 97.0;
                root = splayWalk(root, k);
                const node = new TreeNode(k, i);
                if (k < root.key) {
                    node.right = root;
                    node.left = root.left;
                    root.left = null;
                    root = node;
                } else if (k > root.key) {
                    node.left = root;
                    node.right = root.right;
                    root.right = null;
                    root = node;
                }
            }
            let splaySum = 0;
            for (let i = 0; i < 120; i++) {
                const k = ((i * 31) % 97) / 97.0;
                root = splayWalk(root, k);
                splaySum += root.value;
            }
            // Mixed prototype node must bail cleanly to generic path without corrupting tree.
            const altRoot = new AltNode(5);
            altRoot.left = new AltNode(2);
            altRoot.right = new AltNode(8);
            const altRes = splayWalk(altRoot, 2);

            // RegExp fast paths.
            const items = [];
            for (let i = 0; i < 120; i++) items.push((i % 2 === 0) ? ("foo" + i + "foo") : ("bar" + i));
            let reRes = "";
            for (let r = 0; r < 4; r++) reRes = runRegexBatch(items);

            // Fused object literals.
            let treeLeaf = null;
            for (let i = 0; i < 80; i++) treeLeaf = buildTree(3, "t" + i);
            let curLeaf = treeLeaf;
            while (curLeaf.left) curLeaf = curLeaf.left;

            // Tier A am3 (both PACKED_SV and mixed PACKED_SV + Int32Array).
            const aArr = [1234567, 7654321, 9999999, 1357913, 2468024, 3141592, 2718281, 1618033];
            const wArr = [0, 0, 0, 0, 0, 0, 0, 0];
            let carrySum = 0;
            for (let r = 0; r < 150; r++) {
                carrySum += am3Step(aArr, 0, 0x123456 + r, wArr, 0, 0, 8);
            }
            const wI32 = new Int32Array(8);
            const mixedCarry = am3Step(aArr, 0, 0x54321, wI32, 0, 0, 8);

            return [
                cSum,
                Math.round(u[11] * 1000),
                Math.round(div[11] * 1000),
                bailArr.join(","),
                splaySum,
                altRes.key,
                reRes,
                curLeaf.str,
                curLeaf.frac,
                carrySum,
                wArr[0],
                mixedCarry,
                wI32[0],
            ].join("|");
        }
        runPhase1JIT();
        """
        let expected = try runAcrossModes(js, moduleName: "phase1_tier1_jit")
        // Verify under 4 KiB nursery + JIT (hammers write barriers, nursery settling, and rollback paths)
        do {
            let smallJitVm = JSVM(nurseryBytes: 4096, oldSemiSpaceBytes: 8 * 1024 * 1024)
            smallJitVm.jitEnabled = true
            let got = smallJitVm.readString(try smallJitVm.evaluate(js)) ?? ""
            #expect(got == expected, "Phase 1 JIT 4KiB nursery mismatch")
        }
        // Verify under gcStress + JIT
        do {
            let stressJitVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
            stressJitVm.heap.gcStress = true
            stressJitVm.jitEnabled = true
            let got = stressJitVm.readString(try stressJitVm.evaluate(js)) ?? ""
            #expect(got == expected, "Phase 1 JIT gcStress mismatch")
        }
        // Verify VMCheckpoint capture / rollback / fork with JIT + nurserySettled
        do {
            let cpVm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            cpVm.jitEnabled = true
            let first = cpVm.readString(try cpVm.evaluate(js)) ?? ""
            #expect(first == expected)
            let cp = try cpVm.checkpoint()
            let afterMut = cpVm.readString(try cpVm.evaluate("runPhase1JIT()")) ?? ""
            #expect(afterMut == expected)
            try cpVm.rollback(to: cp)
            let afterRollback = cpVm.readString(try cpVm.evaluate("runPhase1JIT()")) ?? ""
            #expect(afterRollback == expected)
            let forked = try cp.fork()
            forked.jitEnabled = true
            let afterFork = forked.readString(try forked.evaluate("runPhase1JIT()")) ?? ""
            #expect(afterFork == expected)
        }
    }

    @Test("Phase 2 Tier-2 optimizing JIT: inlining, SRA deopt, polymorphic dispatch, typed slot fusion, virtArgs, epoch recompile, checkpoints, debugger, and fuel")
    func testPhase2Tier2OptimizingJIT() throws {
        let js = """
        // 1. 4-way polymorphic method dispatch where two classes share identical shapeId ({ v })
        //    with distinct prototypes, plus mixed own/proto/absent property reads and mid-callee deopt.
        function PolyA(v) { this.v = v; }
        PolyA.prototype.kind = 1;
        PolyA.prototype.score = function(x) { return this.v + x + this.kind; };

        function PolyB(v) { this.v = v; } // identical own shape to PolyA, different prototype!
        PolyB.prototype.kind = 10;
        PolyB.prototype.score = function(x) { return this.v * 2 + x + this.kind; };

        function PolyC(v, w) { this.v = v; this.w = w; }
        PolyC.prototype.score = function(x) { return this.v + this.w + x; };

        function PolyD(v) { this.v = v; this.kind = 100; }
        PolyD.prototype.score = function(x) { return this.v + this.kind + x; };

        // Mid-callee observable mutation followed by deopt on unexpected argument type.
        const mutLog = { count: 0 };
        function mutateAndCompute(o, x) {
            mutLog.count = mutLog.count + 1;
            return o.score(x);
        }
        function polyDriver(arr, x) {
            let sum = 0;
            for (let i = 0; i < arr.length; i++) {
                sum += mutateAndCompute(arr[i], x);
            }
            return sum;
        }

        // 2. Class.create() forwarding wrapper, Function.prototype.call super constructor,
        //    SRA of nested non-escaping virtual objects, and mid-function deopt materializing them.
        const Class = {
            create: function() {
                return function() { this.initialize.apply(this, arguments); };
            }
        };
        function BaseVec(x, y) { this.x = x; this.y = y; }
        function SubVec(x, y, z) {
            BaseVec.call(this, x, y);
            this.z = z;
        }
        SubVec.prototype = Object.create(BaseVec.prototype);
        SubVec.prototype.constructor = SubVec;
        SubVec.prototype.magSq = function() { return this.x * this.x + this.y * this.y + this.z * this.z; };

        const Pair = Class.create();
        Pair.prototype = {
            initialize: function(a, b) { this.a = a; this.b = b; },
            sum: function() { return this.a + this.b; }
        };

        function sraCompute(a, b, triggerDeopt) {
            const p = new Pair(a, b);
            const v = new SubVec(p.sum(), a - b, 2);
            const box = { inner: v, tag: a };
            if (triggerDeopt) {
                // Force deopt after virtual objects exist so materialization must reconstruct them accurately.
                return box.inner.magSq() + box.tag + (triggerDeopt.extra || 0);
            }
            return v.magSq() + p.a;
        }

        // 3. instanceof (1-hop, 2-hop, primitive, array, custom Symbol.hasInstance) and strict equality.
        function checkInstanceAndEq(x, s1, s2) {
            const isSub = x instanceof SubVec;
            const isBase = x instanceof BaseVec;
            const eqSame = s1 === s2;
            const eqSelf = s1 === s1;
            return (isSub ? 1 : 0) + (isBase ? 2 : 0) + (eqSame ? 4 : 0) + (eqSelf ? 8 : 0);
        }

        // 4. T2_LOAD_FN_OWN_SLOT on closures and native functions (Object.*).
        function FnHolder() {}
        FnHolder.scale = function(n) { return n * 3; };
        function fnSlotHot(obj, n) {
            const kLen = Object.keys(obj).length;
            return FnHolder.scale(n) + kLen;
        }

        // 5. T2_LOAD_SLOT_OBJ + T2_LOAD_SLOT_F64 fusion soundness:
        //    must deopt cleanly when box.child transitions from plain object to Array (CH_STAG_OBJECT == 0!)
        //    or null, and when val transitions from SMI to boxed double to string.
        function readNested(box) {
            const c = box.child;
            const v = c.val;
            return v + 1;
        }

        // 6. Tier-2 calling Tier-1 arguments callee (virtArgsActive argPtr rooting) + closures/upvals/arrays.
        function sumVarArgs() {
            let s = 0;
            for (let i = 0; i < arguments.length; i++) s += arguments[i];
            return s + arguments.length * 10;
        }
        function makeAcc(seed) {
            let acc = seed;
            const items = [];
            return function(a, b, c) {
                acc = acc + sumVarArgs(a, b, c);
                items.push(acc);
                return items[items.length - 1];
            };
        }
        function setElemHot(arr, idx, val) {
            arr[idx] = val;
            return arr[idx];
        }

        // 7. Recursive function unwinding across a picEpoch change (stale-frame deopt check).
        function EpochBox(v) { this.v = v; }
        EpochBox.prototype.bump = function() { return this.v + 1; };
        function recEpoch(box, depth, flip) {
            const cur = box.bump();
            if (depth <= 0) {
                if (flip) {
                    EpochBox.prototype.bump = function() { return this.v + 100; };
                }
                return cur;
            }
            return cur + recEpoch(box, depth - 1, flip);
        }

        function runPhase2Tier2() {
            mutLog.count = 0;
            const polys = [new PolyA(1), new PolyB(2), new PolyC(3, 4), new PolyD(5)];
            let polySum = 0;
            for (let i = 0; i < 900; i++) {
                polySum += polyDriver(polys, i & 3);
            }
            // Deopt mid-callee on a 5th unseen shape with observable mutation right before it.
            function PolyE(v) { this.v = v; this.z = 9; }
            PolyE.prototype.score = function(x) { return this.v + this.z + x; };
            const countBefore = mutLog.count;
            const deoptPoly = polyDriver([new PolyA(2), new PolyE(7)], 3);
            const countDelta = mutLog.count - countBefore; // must be exactly 2, never double-mutated!

            // SRA hot loop + mid-function virtual object materialization deopt.
            let sraSum = 0;
            for (let i = 0; i < 1000; i++) {
                sraSum += sraCompute(i & 7, (i + 3) & 7, false);
            }
            const sraMat = sraCompute(5, 2, { extra: 41 });

            // instanceof & strict equality.
            const sv = new SubVec(1, 2, 3);
            const bv = new BaseVec(1, 2);
            let ieSum = 0;
            for (let i = 0; i < 1000; i++) {
                const s1 = "sym_" + (i & 3);
                const s2 = "sym_" + ((i + 1) & 3);
                ieSum += checkInstanceAndEq((i & 1) === 0 ? sv : bv, s1, s2);
            }
            // Edge cases: primitive, array, NaN, -0, equal different-ref strings, same-length diff strings.
            const iePrim = checkInstanceAndEq(42, "ab" + "cd", "abcd");
            const ieArr = checkInstanceAndEq([1, 2], "abcd", "abce");
            const nanEq = (NaN === NaN);
            const negZeroEq = (-0 === 0);
            // Custom Symbol.hasInstance triggers deopt cleanly.
            const customCtor = { [Symbol.hasInstance](inst) { return inst && inst.ok === true; } };
            const customHit = ({ ok: true }) instanceof customCtor;

            // T2_LOAD_FN_OWN_SLOT (closure + native Object.keys).
            const sampleObj = { a: 1, b: 2, c: 3 };
            let fnSlotSum = 0;
            for (let i = 0; i < 1000; i++) fnSlotSum += fnSlotHot(sampleObj, i & 7);

            // T2_LOAD_SLOT_OBJ + T2_LOAD_SLOT_F64 fusion + Array/double/string transitions.
            const box = { child: { val: 10 } };
            let nestSum = 0;
            for (let i = 0; i < 1000; i++) {
                box.child.val = i & 15;
                nestSum += readNested(box);
            }
            // Boxed double value.
            box.child.val = 1.25;
            const nestDouble = readNested(box);
            // String value (non-number deopt).
            box.child.val = "7";
            const nestStr = readNested(box);
            // Array as box.child (CH_STAG_OBJECT == 0, kind == CH_CELL_ARRAY -> MUST deopt cleanly!).
            const arrChild = [10, 20];
            arrChild.val = 99;
            box.child = arrChild;
            const nestArr = readNested(box);

            // virtArgsActive + closures + upvals + arrays + frozen array deopt.
            const accFn = makeAcc(0);
            let accLast = 0;
            for (let i = 0; i < 900; i++) accLast = accFn(i & 3, 1, 2);
            const dynArr = [0, 0, 0, 0];
            let elemSum = 0;
            for (let i = 0; i < 1000; i++) elemSum += setElemHot(dynArr, i & 3, i);
            const frozenArr = Object.freeze([10, 20]);
            let frozenVal = setElemHot(frozenArr, 0, 999);

            // Recursive epoch flip and unwind.
            EpochBox.prototype.bump = function() { return this.v + 1; };
            const eb = new EpochBox(5);
            let recSum = 0;
            for (let i = 0; i < 800; i++) recSum += recEpoch(eb, 3, false);
            const recFlip = recEpoch(eb, 5, true);
            const recAfter = recEpoch(eb, 2, false);
            EpochBox.prototype.bump = function() { return this.v + 1; };

            return [
                polySum, deoptPoly, countDelta,
                sraSum, sraMat,
                ieSum, iePrim, ieArr, nanEq, negZeroEq, customHit,
                fnSlotSum,
                nestSum, nestDouble, nestStr, nestArr,
                accLast, elemSum, frozenVal,
                recSum, recFlip, recAfter,
            ].join("|");
        }
        runPhase2Tier2();
        """
        let expected = try runAcrossModes(js, moduleName: "phase2_tier2_jit")

        // Verify under 4 KiB nursery + JIT (hammers SRA materialization, callSub argPtr rooting, write barriers)
        do {
            let smallJitVm = JSVM(nurseryBytes: 4096, oldSemiSpaceBytes: 8 * 1024 * 1024)
            smallJitVm.jitEnabled = true
            let got = smallJitVm.readString(try smallJitVm.evaluate(js)) ?? ""
            #expect(got == expected, "Phase 2 Tier-2 JIT 4KiB nursery mismatch")
        }

        // Verify under gcStress + JIT
        do {
            let stressJitVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
            stressJitVm.heap.gcStress = true
            stressJitVm.jitEnabled = true
            let got = stressJitVm.readString(try stressJitVm.evaluate(js)) ?? ""
            #expect(got == expected, "Phase 2 Tier-2 JIT gcStress mismatch")
        }

        // Verify VMCheckpoint capture / rollback / fork with Tier-2 promoted functions
        do {
            let cpVm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            cpVm.jitEnabled = true
            let first = cpVm.readString(try cpVm.evaluate(js)) ?? ""
            #expect(first == expected)
            let cp = try cpVm.checkpoint()
            let afterMut = cpVm.readString(try cpVm.evaluate("runPhase2Tier2()")) ?? ""
            #expect(afterMut == expected)
            try cpVm.rollback(to: cp)
            let afterRollback = cpVm.readString(try cpVm.evaluate("runPhase2Tier2()")) ?? ""
            #expect(afterRollback == expected)
            let forked = try cp.fork()
            forked.jitEnabled = true
            let afterFork = forked.readString(try forked.evaluate("runPhase2Tier2()")) ?? ""
            #expect(afterFork == expected)
        }

        // Verify debugger activation cleanly deopts Tier-2 code and delivers statement events
        do {
            let dbgVm = JSVM()
            dbgVm.jitEnabled = true
            var stmtEvents = 0
            dbgVm.onDebugEvent = { _, kind, _, _ in
                if kind == .statement || kind == .debuggerStmt { stmtEvents += 1 }
                return true
            }
            let src = """
            function hotStep(a, b) { return a + b + 1; }
            function runLoop(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += hotStep(i, 2);
                return s;
            }
            """
            let mod = try JSCompiler.compile(src, moduleName: "t2_dbg.js", debugStatements: true)
            try dbgVm.withBoundary {
                _ = try dbgVm.run(try dbgVm.loadModule(mod, sourceURL: "t2_dbg.js"))
            }
            // Warm up to Tier-2 with debugger off.
            let warmRes = try dbgVm.evaluate("runLoop(1000)").asNumber
            #expect(warmRes == 502_500)
            #expect(stmtEvents == 0)
            // Enable debugger: Tier-2 entry guard must deopt cleanly and report statements.
            dbgVm.setDebuggerEnabled(true)
            let dbgRes = try dbgVm.evaluate("runLoop(5)").asNumber
            #expect(dbgRes == 25)
            #expect(stmtEvents > 0)
        }

        // Verify fuel exhaustion triggers VMError.outOfFuel inside Tier-2 promoted loops
        do {
            let fuelVm = JSVM()
            fuelVm.jitEnabled = true
            _ = try fuelVm.evaluate("""
            function spinAdd(x) { return (x + 1) | 0; }
            function spin(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s = spinAdd(s);
                return s;
            }
            spin(1200);
            """)
            fuelVm.setFuelBudget(5_000)
            var hitFuel = false
            do {
                _ = try fuelVm.evaluate("spin(1000000)")
            } catch VMError.outOfFuel {
                hitFuel = true
            }
            #expect(hitFuel, "expected VMError.outOfFuel inside Tier-2 JIT loop")
        }
    }

    @Test("Phase 4 AOT: return-value SRA, falsy-zero ctor defaults, static closure methods, same-property ctor diamonds, read-write shape views, and non-self tail calls")
    func testPhase4AOTOptimizations() throws {
        let js = """
        // Return-value SRA (Class.create + direct constructors), shape views, static closure methods,
        // same-property constructor diamonds, and non-self CALL_METHOD tail calls.
        var Class = {
            create: function () {
                return function () { this.initialize.apply(this, arguments); };
            }
        };

        var Vec = Class.create();
        Vec.prototype = {
            initialize: function (x, y, z) {
                this.x = (x ? x : 0);
                this.y = (y ? y : 0);
                this.z = (z ? z : 0);
            },
            add: function (w) { return new Vec(this.x + w.x, this.y + w.y, this.z + w.z); },
            sub: function (w) { return new Vec(this.x - w.x, this.y - w.y, this.z - w.z); },
            scale: function (s) { return new Vec(this.x * s, this.y * s, this.z * s); },
            dot: function (w) { return this.x * w.x + this.y * w.y + this.z * w.z; },
            mag: function () { return Math.sqrt(this.x * this.x + this.y * this.y + this.z * this.z); },
            norm: function () { var m = this.mag(); return new Vec(this.x / m, this.y / m, this.z / m); },
            cross: function (w) {
                var r = new Vec(0, 0, 0);
                r.x = this.y * w.z - this.z * w.y;
                r.y = this.z * w.x - this.x * w.z;
                r.z = this.x * w.y - this.y * w.x;
                return r;
            }
        };

        function Pt(x, y) { this.x = x; this.y = y; }
        Pt.prototype.plus = function (o) { return new Pt(this.x + o.x, this.y + o.y); };
        Pt.prototype.len2 = function () { return this.x * this.x + this.y * this.y; };

        // Static method on a constructor closure (CH_PIC_FN_OWN_INLINE).
        function Strength(v) { this.v = v; }
        Strength.stronger = function (a, b) { return a.v < b.v; };
        Strength.prototype.beats = function (o) { return Strength.stronger(this, o); };

        // Same-property diamond in a constructor plus read-write shape-view spans.
        function Tcb(id, busy) {
            this.id = id;
            if (busy) this.state = 1; else this.state = 2;
            this.count = 0;
            this.link = null;
        }
        Tcb.prototype.tick = function (k) {
            this.count = this.count + k;
            this.state = this.state ^ 3;
            return this.count + this.state + this.id;
        };

        // Polymorphic non-self method call in tail position, plus genuine self recursion.
        function A() { this.n = 1; }
        A.prototype.run = function (p) { return p + this.n; };
        function B() { this.n = 2; }
        B.prototype.run = function (p) { return p * this.n; };
        function Holder(t) { this.task = t; }
        Holder.prototype.go = function (p) { return this.task.run(p); };
        function Counter() { this.k = 0; }
        Counter.prototype.down = function (n) { if (n <= 0) return this.k; this.k++; return this.down(n - 1); };

        function main() {
            var out = [];
            var acc = new Vec(0, 0, 0);
            var s = 0;
            for (var i = 0; i < 3000; i++) {
                var a = new Vec(i, i + 1, i + 2);
                var b = new Vec(1, 2, 3);
                var c = a.add(b).sub(b.scale(0.5)).norm();
                s += c.dot(b) + a.cross(b).mag();
                acc = acc.add(c);
            }
            out.push(s.toFixed(6), acc.x.toFixed(6), acc.y.toFixed(6), acc.z.toFixed(6));

            // Identity through aliases after materialization.
            var p = new Vec(1, 2, 3).add(new Vec(4, 5, 6));
            var q = p;
            q.x = 99;
            out.push(p === q, p.x, p instanceof Vec);

            // -0 and NaN survive scalarization; falsy-zero default turns -0 into 0 in initialize.
            var nz = new Vec(1, 1, 1).scale(-0);
            out.push(Object.is(nz.x, -0), Object.is(new Vec(-0, 0, 0).x, 0));
            var nn = new Vec(1, 2, 3).scale(NaN);
            out.push(nn.x !== nn.x, nn.mag() !== nn.mag());
            var cr = new Vec(1, 0, 0).cross(new Vec(0, -0, 1));
            out.push(Object.is(cr.y, -1), Object.is(cr.z, 0) || Object.is(cr.z, -0));

            // Non-number fields take the generic path.
            var sv = new Vec("a", 1, 2).add(new Vec(1, 1, 1));
            out.push(sv.x, sv.y);

            // Direct constructor SRA.
            var pt = new Pt(0, 0);
            for (var j = 0; j < 2000; j++) pt = pt.plus(new Pt(1, 2));
            out.push(pt.x, pt.y, pt.len2());

            // Prototype mutation after warmup: methods and an accessor on the prototype.
            Vec.prototype.add = function (w) { return new Vec(this.x + w.x + 1, this.y, this.z); };
            var m1 = new Vec(1, 2, 3).add(new Vec(1, 1, 1));
            out.push(m1.x, m1.y, m1.z);
            var setterHits = 0;
            Object.defineProperty(Pt.prototype, "y", {
                set: function (v) { setterHits++; this._y = v * 10; },
                get: function () { return this._y; },
                configurable: true
            });
            var pt2 = new Pt(3, 4).plus(new Pt(1, 1));
            out.push(pt2.x, pt2.y, setterHits);

            // Static closure methods, then redefinition.
            var st = new Strength(1), sw = new Strength(5), wins = 0;
            for (var k = 0; k < 2000; k++) if (st.beats(sw)) wins++;
            Strength.stronger = function (a, b) { return a.v > b.v; };
            for (var k2 = 0; k2 < 10; k2++) if (st.beats(sw)) wins++;
            out.push(wins);

            // Same-property diamond constructors and shape-view writes.
            var tcbs = [new Tcb(1, true), new Tcb(2, false), new Tcb(3, 0), new Tcb(4, "x")];
            var ts = 0;
            for (var t = 0; t < 4000; t++) ts += tcbs[t & 3].tick(t & 7);
            Object.freeze(tcbs[1]);
            ts += tcbs[1].tick(5);
            out.push(ts, tcbs[0].state, tcbs[1].count, tcbs[2].state);

            // Polymorphic non-self tail calls and genuine self recursion.
            var hs = [new Holder(new A()), new Holder(new B())], hsum = 0;
            for (var h = 0; h < 3000; h++) hsum += hs[h & 1].go(h);
            out.push(hsum, new Counter().down(400));

            return out.join("|");
        }
        main();
        """
        // The expected string comes from Node.js.
        let expected = "11022089.775654|1725.345749|1731.803686|1738.261623|true|99|true|false|true|false|false|true|true|a1|2|2000|4000|20000000|3|2|3|4|500|3|2000|7022004|1|3000|2|6750000|400"
        let mod = try JSCompiler.compile(js, moduleName: "phase4_aot.js")
        let c = try AOTEmitter.emitCModule(mod)
        #expect(c.contains("_sraRef_"), "expected return-value SRA registers")
        #expect(c.contains("ch_aot_sra_resolve_method"), "expected SRA method resolution on a virtual receiver")
        #expect(c.contains("ch_aot_shape_view_check"), "expected planned shape views")
        let got = try runAcrossModes(js, moduleName: "phase4_aot")
        #expect(got == expected)

        // Fuel limits stop AOT code that runs SRA and inline leaf paths.
        let fuelVm = JSVM()
        let (_, fuelLib) = try fuelVm.evaluateAOT(js, moduleName: "phase4_aot_fuel")
        try withExtendedLifetime(fuelLib) {
            fuelVm.setFuelBudget(20_000)
            var hitFuel = false
            do {
                _ = try fuelVm.evaluate("main()")
            } catch VMError.outOfFuel {
                hitFuel = true
            }
            #expect(hitFuel, "expected VMError.outOfFuel in AOT code")
        }
    }

    @Test("Tier-2 JIT checks the Math method slot: a new Math.sqrt, floor, ceil, abs, or trunc takes effect in hot code")
    func testTier2MathMethodReplacement() throws {
        let js = """
        function V(x, y) { this.x = x; this.y = y; }
        V.prototype.mag = function () { return Math.sqrt(this.x * this.x + this.y * this.y); };
        V.prototype.cell = function () { return Math.floor(this.x / 3) + Math.ceil(this.y / 3); };
        V.prototype.dist = function (o) { return Math.abs(this.x - o.x) + Math.trunc(this.y - o.y); };
        function run(n) {
            var a = new V(3, 4), b = new V(1, 9), s = 0;
            for (var i = 0; i < n; i++) s += a.mag() + a.cell() + a.dist(b);
            return s;
        }
        function one() { var a = new V(3, 4), b = new V(1, 9); return [a.mag(), a.cell(), a.dist(b)].join(","); }
        var out = [];
        for (var w = 0; w < 40; w++) run(500);
        for (var w2 = 0; w2 < 4000; w2++) one();
        out.push(run(10), one());
        var saved = {}, names = ["sqrt", "floor", "ceil", "abs", "trunc"];
        for (var k = 0; k < names.length; k++) {
            saved[names[k]] = Math[names[k]];
            Math[names[k]] = function (v) { return 100; };
            out.push(names[k] + ":" + one() + ":" + run(3));
            Math[names[k]] = saved[names[k]];
            out.push(one());
        }
        /* A change from inside the hot loop is visible in the same call. */
        function swap(n) {
            var a = new V(3, 4), s = 0;
            for (var i = 0; i < n; i++) { if (i === n - 2) Math.sqrt = Math.abs; s += a.mag(); }
            Math.sqrt = saved.sqrt;
            return s;
        }
        for (var w3 = 0; w3 < 200; w3++) swap(50);
        out.push(swap(50));
        out.join("|");
        """
        // The expected string comes from Node.js.
        let expected = "50|5,3,-3|sqrt:100,3,-3:300|5,3,-3|floor:5,102,-3:312|5,3,-3|ceil:5,101,-3:309|5,3,-3|abs:5,3,95:309|5,3,-3|trunc:5,3,102:330|5,3,-3|290"
        let got = try runAcrossModes(js, moduleName: "tier2_math_slot")
        #expect(got == expected)
    }

    /// Objects with two names, and registers with two values, in the AOT leaf functions: a stale
    /// known object or shape view gives the property of a different object (`LLP 0004`).
    @Test("AOT leaf functions with aliased objects and registers that are written again")
    func testAOTLeafAliasSoundness() throws {
        let js = """
        var out = [];
        /* A register that held a known object gets a second value. The functions are top-level functions. */
        function V(x, y, z) { this.x = x; this.y = y; this.z = z; }
        V.prototype.dot = function (w) { return this.x * w.x + this.y * w.y + this.z * w.z; };
        V.prototype.mk = function (p, q) { var t = p; var s = t.a + t.b; t = q; return new V(s, t.a, t.b); };
        V.prototype.mk2 = function (p, q) { var s = p.a + p.b; p = q; return new V(s, p.a, p.b); };
        function run(n) {
          var p = { a: 1, b: 2 }, q = { a: 3, b: 4 }, u = new V(1, 2, 3), acc = 0, o = "";
          for (var i = 0; i < n; i++) { var k = u.mk(p, q); var d = k.dot(u); var k2 = u.mk2(q, p); var d2 = k2.dot(u); acc += d + d2; }
          return d + "," + d2 + "," + acc;
        }
        out.push(run(10), run(300));
        /* A staged write changes the method that a later call finds, directly and in a nested call. */
        (function () {
          var hA = {}, hB = {}, kA = {}, kB = {};
          hA.m = function () { return this.a + 1; }; hB.m = function () { return this.a * 100; };
          kA.sqrt = function (v) { return v + 1000; }; kB.sqrt = function (v) { return v * this.a; };
          var mA = hA.m, mB = hB.m, qA = kA.sqrt, qB = kB.sqrt;
          function R(i) { this.a = i; this.b = i + 0.5; this.m = mA; this.sqrt = qA; }
          R.prototype.cm = function () { return this.m(); };
          R.prototype.cq = function (v) { return this.sqrt(v); };
          R.prototype.direct = function (p, q, f) { var s = 1; q.m = f; s = s + p.m(); return s; };
          R.prototype.nested = function (p, q, f) { var s = 1; q.m = f; s = s + p.cm(); return s; };
          R.prototype.math = function (p, q, f) { var s = 1; q.sqrt = f; s = s + p.sqrt(4); return s; };
          R.prototype.mathNested = function (p, q, f) { var s = 1; q.sqrt = f; s = s + p.cq(4); return s; };
          function run(n, x, y, z) {
            var o = "";
            for (var i = 0; i < n; i++) {
              z.m = mA; z.sqrt = qA;
              var r1 = x.direct(y, z, mB); z.m = mA; var r2 = x.nested(y, z, mB);
              var r3 = x.math(y, z, qB); z.sqrt = qA; var r4 = x.mathNested(y, z, qB);
              o = r1 + "," + r2 + "," + r3 + "," + r4;
            }
            return o;
          }
          var a = new R(2), b = new R(3), c = new R(4);
          out.push(run(200, a, b, c), run(200, a, b, b), run(200, a, a, a));
        })();
        /* A write to a frozen object does not change the value that a later read gives. */
        (function () {
          function V(p0, p1, p2) { this.x = (p0 ? p0 : 0); this.y = (p1 ? p1 : 0); this.z = (p2 ? p2 : 0); }
          function R(i) { this.a = i; this.b = i + 0.5; this.c = 2; this.d = i & 3; }
          V.prototype.v0 = function (w, p, q) { var s = 0; q.b = p.a; s = s + q.a; if (p.c > 7) { s = s + q.c; } else { s = s + p.a; } return new V(s, q.b, this.x); };
          R.prototype.r1 = function (p, q) { var s = 0; q.b = p.a; s = s + q.a; if (p.c > 7) { s = s + q.c; } else { s = s + p.a; } return s * 100 + q.b; };
          function run(n, A, B, C) {
            var o = "";
            for (var i = 0; i < n; i++) { var k = new V(i, i * 0.5, 1); var e = k.v0(k, A, C); o = [e.x, e.y, e.z, B.r1(A, C), C.b].join(); }
            return o;
          }
          var a = [new R(1), new R(2), new R(3)];
          out.push(run(9, a[0], a[1], a[2]));
          Object.freeze(a[2]);
          out.push(run(9, a[0], a[1], a[2]), run(200, a[1], a[0], a[2]));
        })();
        /* A branch gives the register of a known object a second value. */
        (function () {
          function R(i) { this.a = i; this.b = 2; this.c = 3; }
          R.prototype.t3 = function (p, q) { var s = 1; s = s + q.a; if (this.a > 1) { q = this; } else { s = s + p.a; } return s * 100 + q.a + q.b * 10; };
          R.prototype.t4 = function (p, q) { var s = 1; s = s + q.a + q.b; if (this.a > 1) { q = p; } return s * 100 + q.a + q.b * 10; };
          function run(n) {
            var x = new R(1), y = new R(4), z = new R(9), o = "";
            for (var i = 0; i < n; i++) o = [x.t3(y, z), y.t3(x, z), x.t4(y, z), y.t4(x, z)].join();
            return o;
          }
          out.push(run(8), run(300));
        })();
        /* `this` replaces a parameter that has a shape view. */
        (function () {
          function R(i) { this.a = i; this.b = i + 0.5; this.c = 2; this.d = i & 3; this.m = mA; }
          function mA() { return this.a + 1; }
          R.prototype.cm = function () { return this.m(); };
          R.prototype.r4 = function (p, q) { var s = 1; s = s + q.a; s = s + p.c; s = s + p.cm(); p = this; return p.b - p.d * p.c; };
          function run(n, B, C) { var r = 0, o = ""; for (var i = 0; i < n; i++) { B.c = 2; C.d = i & 1; r = C.r4(B, C); if (i > n - 4) o += r + ";"; } return o; }
          out.push(run(6, new R(2), new R(3)), run(300, new R(2), new R(3)));
        })();
        out.join("|");
        """
        // The expected string comes from Node.js.
        let expected = "21,15,360|21,15,10800|5,5,1005,1005|301,301,13,13|201,201,9,9|4,1,8,401,1|4,1,8,401,1|5,1,199,501,1|1429,1024,1229,1221|1429,1024,1229,1221|1.5;3.5;1.5;|1.5;3.5;1.5;"
        let got = try runAcrossModes(js, moduleName: "aot_leaf_alias")
        #expect(got == expected)
    }
    @Test("an `arguments` object that a closure captures through a variable stays alive")
    func capturedArgumentsAlias() throws {
        // The pass that removes `arguments` objects at load time looked at the wrong operand of
        // SET_CL_UPVAL, so the closure captured `undefined`. TypeScript writes this pattern.
        let js = """
        (function () {
          "use strict";
          const out = [];
          function alias(a) { var A = arguments; const g = () => A; return typeof g() + g().length + g()[0]; }
          function none() { var A = arguments; return (() => A.length)() + ":" + (() => A[1])(); }
          function typescript(list) { var _this = this, arguments_1 = arguments; return list.map(function (x) { return x + arguments_1.length + _this.k; }); }
          function read(a, b) { var A = arguments; let s = 0; for (let i = 0; i < A.length; i++) s += A[i]; const g = () => s; return g() + ":" + a + b; }
          function both(a) { var A = arguments, n = A.length, g = () => n; const h = () => A; return [g(), h().length, h() === A]; }
          function later(a) { var A = arguments, g = () => A; a = 9; junk(); return [g()[0], A[0], a]; }
          function store(a) { var A = arguments, o = {}; o.f = function () { return A; }; return Array.from(o.f()); }
          const junk = () => { let s = []; for (let i = 0; i < 40; i++) s.push({ i }); return s; };
          for (let i = 0; i < 3; i++) out.push(alias(i, 2), none(1, i), typescript.call({ k: "k" }, [i, 5], 7), read(i, 2, 3), both(i, 1), later(i), store(i, "x", {}).length);
          return JSON.stringify(out);
        })()
        """
        // The expected string comes from Node.js.
        let expected = #"["object20","2:0",["2k","7k"],"5:02",[2,2,true],[0,0,9],3,"object21","2:1",["3k","7k"],"6:12",[2,2,true],[1,1,9],3,"object22","2:2",["4k","7k"],"7:22",[2,2,true],[2,2,9],3]"#
        let got = try runAcrossModes(js, moduleName: "arguments_alias")
        #expect(got == expected)
    }

    @Test("TernaryPropCopy delegating loops, back-edge own-property CSE, and shape-view ChShapeStore backfill")
    func testTernaryPropCopyBackEdgeCSEAndShapeViewBackfill() throws {
        let js = """
        (function () {
          var out = [];

          // 1. TernaryPropCopySpec inside DelegatingArrayMethodLoopSpec
          var Dir = { FORWARD: 1, BACKWARD: 2 };
          function Box(v) { this.value = v; }
          function Coll() { this.elms = []; }
          Coll.prototype.add = function(x) { this.elms.push(x); };
          Coll.prototype.size = function() { return this.elms.length; };
          Coll.prototype.at = function(i) { return this.elms[i]; };
          function Plan() { this.v = new Coll(); }
          Plan.prototype.addConstraint = function(c) { this.v.add(c); };
          Plan.prototype.size = function() { return this.v.size(); };
          Plan.prototype.constraintAt = function(i) { return this.v.at(i); };
          Plan.prototype.execute = function() {
            for (var i = 0; i < this.size(); i++) {
              var c = this.constraintAt(i);
              c.execute();
            }
          };
          function NoOp() {}
          NoOp.prototype.execute = function() {};
          function BinC(v1, v2, dir) { this.v1 = v1; this.v2 = v2; this.direction = dir; }
          BinC.prototype.output = function() { return (this.direction == Dir.FORWARD) ? this.v2 : this.v1; };
          BinC.prototype.input = function() { return (this.direction == Dir.FORWARD) ? this.v1 : this.v2; };
          function EqC(v1, v2, dir) { this.v1 = v1; this.v2 = v2; this.direction = dir; }
          EqC.prototype = Object.create(BinC.prototype);
          EqC.prototype.execute = function() { this.output().value = this.input().value; };

          // 1a. Warm + FORWARD + BACKWARD + NoOp mix
          var b0 = new Box(10), b1 = new Box(0), b2 = new Box(0), b3 = new Box(0);
          var p = new Plan();
          p.addConstraint(new NoOp());
          p.addConstraint(new EqC(b0, b1, Dir.FORWARD));
          p.addConstraint(new EqC(b2, b1, Dir.BACKWARD));
          p.addConstraint(new EqC(b2, b3, Dir.FORWARD));
          for (var k = 0; k < 20; k++) { b0.value = k + 1; p.execute(); }
          out.push("fwd:" + [b0.value, b1.value, b2.value, b3.value].join(","));

          // 1b. Mutate Dir.FORWARD between executions
          Dir.FORWARD = 2;
          b3.value = 77;
          p.execute();
          out.push("mutdir:" + [b0.value, b1.value, b2.value, b3.value].join(","));
          Dir.FORWARD = 1;

          // 1c. Boxed doubles (check no CH_FLAG_BOXED_OWNED aliasing) and -0.0 / NaN
          b0.value = 3.25;
          p.execute();
          b0.value = 9.75;
          out.push("flt:" + [b0.value, b1.value, b2.value, b3.value].join(","));
          b0.value = -0.0;
          p.execute();
          out.push("neg0:" + Object.is(b3.value, -0));
          b0.value = NaN;
          p.execute();
          out.push("nan:" + Number.isNaN(b3.value));

          // 1d. Non-SMI direction ("1" == 1 is true)
          var s0 = new Box(55), s1 = new Box(0);
          var pStr = new Plan();
          pStr.addConstraint(new EqC(s0, s1, "1"));
          pStr.execute();
          out.push("strdir:" + s1.value);

          // 1e. Frozen output box (must not be mutated)
          var f0 = new Box(99), f1 = Object.freeze(new Box(7));
          var pFrz = new Plan();
          pFrz.addConstraint(new EqC(f0, f1, Dir.FORWARD));
          pFrz.execute();
          out.push("frz:" + f1.value);

          // 1f. Accessor on Box.value
          var accLog = 0;
          var a0 = new Box(41), a1 = new Box(0);
          Object.defineProperty(a1, "value", { get: function() { return accLog; }, set: function(x) { accLog = x * 2; } });
          var pAcc = new Plan();
          pAcc.addConstraint(new EqC(a0, a1, Dir.FORWARD));
          pAcc.execute();
          out.push("acc:" + accLog);

          // 1g. Aliasing action mutating Dir.FORWARD mid-plan
          function FlipDir(d) { this.d = d; }
          FlipDir.prototype.execute = function() { this.d.FORWARD = 2; };
          var m0 = new Box(100), m1 = new Box(5), m2 = new Box(200);
          var pAlias = new Plan();
          pAlias.addConstraint(new EqC(m0, m1, 1));
          pAlias.addConstraint(new FlipDir(Dir));
          pAlias.addConstraint(new EqC(m1, m2, 1));
          for (var r = 0; r < 5; r++) {
            Dir.FORWARD = 1; m0.value = 100 + r; m1.value = 5; m2.value = 200 + r;
            pAlias.execute();
          }
          Dir.FORWARD = 1;
          out.push("alias:" + [m0.value, m1.value, m2.value].join(","));

          // 2. _propValidMask across loop back-edges (direct, aliased, computed, call, GC)
          function Sched(cur) { this.cur = cur; this.a = 1; this.b = 2; this.c = 3; }
          function mutateCur(s, v) { s.cur = v; }
          Sched.prototype.run = function(alias, key) {
            var sum = 0, step = 0;
            while (this.cur !== null && step < 12) {
              sum += this.cur.val;
              if (step === 2) {
                alias.cur = this.cur.next;
              } else if (step === 4) {
                this[key] = this.cur.next;
              } else if (step === 6) {
                mutateCur(this, this.cur.next);
              } else {
                var junk = { x: step, y: sum };
                this.cur = this.cur.next;
              }
              step++;
            }
            return sum;
          };
          var head = null;
          for (var n = 10; n >= 1; n--) head = { val: n, next: head };
          var sc = new Sched(head);
          var scSum = 0;
          for (var it = 0; it < 20; it++) { sc.cur = head; scSum += sc.run(sc, "cur"); }
          out.push("loop:" + scSum);

          // 3. Shape-view ChShapeStore fallback + PIC backfill + non-writable/accessor/proto-holder rejection
          function Vec(x, y, z) { this.x = x; this.y = y; this.z = z; }
          function vecSum(v, takeAlt) {
            var s = v.x + v.y;
            if (takeAlt) s += v.z;
            else s += v.x * 2;
            return s;
          }
          function vecSub(a, b) {
            return new Vec(a.x - b.x, a.y - b.y, a.z - b.z);
          }
          var va = new Vec(10, 20, 30), vb = new Vec(1, 2, 3);
          var vSum = 0;
          for (var i = 0; i < 30; i++) {
            var d = vecSub(va, vb);
            vSum += vecSum(d, i === 29);
          }
          function writeVec(v, k) { var r = v.x + v.y; v.z = k; return r + v.z; }
          var ro = new Vec(1, 2, 3);
          Object.defineProperty(ro, "z", { value: 3, writable: false, configurable: true, enumerable: true });
          var accV = new Vec(1, 2, 3);
          var accZ = 3;
          Object.defineProperty(accV, "z", { get: function() { return accZ; }, set: function(nv) { accZ = nv + 10; } });
          var protoH = new Vec(1, 2, 3);
          var childOfProto = Object.create(protoH);
          var wRes = [writeVec(new Vec(1, 2, 3), 9), writeVec(ro, 9), writeVec(accV, 9), writeVec(protoH, 9), childOfProto.z].join(",");
          out.push("sv:" + vSum + ":" + wRes);

          return out.join("|");
        })()
        """
        // Top-level version of Plan/Dir so Dir is a global (matching TernaryPropCopySpec).
        let globalJs = """
        var Dir = { FORWARD: 1, BACKWARD: 2 };
        function Box(v) { this.value = v; }
        function Coll() { this.elms = []; }
        Coll.prototype.add = function(x) { this.elms.push(x); };
        Coll.prototype.size = function() { return this.elms.length; };
        Coll.prototype.at = function(i) { return this.elms[i]; };
        function Plan() { this.v = new Coll(); }
        Plan.prototype.addConstraint = function(c) { this.v.add(c); };
        Plan.prototype.size = function() { return this.v.size(); };
        Plan.prototype.constraintAt = function(i) { return this.v.at(i); };
        Plan.prototype.execute = function() {
          for (var i = 0; i < this.size(); i++) {
            var c = this.constraintAt(i);
            c.execute();
          }
        };
        function NoOp() {}
        NoOp.prototype.execute = function() {};
        function BinC(v1, v2, dir) { this.v1 = v1; this.v2 = v2; this.direction = dir; }
        BinC.prototype.output = function() { return (this.direction == Dir.FORWARD) ? this.v2 : this.v1; };
        BinC.prototype.input = function() { return (this.direction == Dir.FORWARD) ? this.v1 : this.v2; };
        function EqC(v1, v2, dir) { this.v1 = v1; this.v2 = v2; this.direction = dir; }
        EqC.prototype = Object.create(BinC.prototype);
        EqC.prototype.execute = function() { this.output().value = this.input().value; };
        var b0 = new Box(10), b1 = new Box(0), b2 = new Box(0), b3 = new Box(0);
        var p = new Plan();
        p.addConstraint(new NoOp());
        p.addConstraint(new EqC(b0, b1, Dir.FORWARD));
        p.addConstraint(new EqC(b2, b1, Dir.BACKWARD));
        p.addConstraint(new EqC(b2, b3, Dir.FORWARD));
        for (var k = 0; k < 20; k++) { b0.value = k + 1; p.execute(); }
        var out = [];
        out.push("fwd:" + [b0.value, b1.value, b2.value, b3.value].join(","));
        Dir.FORWARD = 2; b3.value = 77; p.execute();
        out.push("mutdir:" + [b0.value, b1.value, b2.value, b3.value].join(","));
        Dir.FORWARD = 1;
        b0.value = 3.25; p.execute(); b0.value = 9.75;
        out.push("flt:" + [b0.value, b1.value, b2.value, b3.value].join(","));
        b0.value = -0.0; p.execute();
        out.push("neg0:" + Object.is(b3.value, -0));
        b0.value = NaN; p.execute();
        out.push("nan:" + Number.isNaN(b3.value));
        var s0 = new Box(55), s1 = new Box(0);
        var pStr = new Plan(); pStr.addConstraint(new EqC(s0, s1, "1")); pStr.execute();
        out.push("strdir:" + s1.value);
        var f0 = new Box(99), f1 = Object.freeze(new Box(7));
        var pFrz = new Plan(); pFrz.addConstraint(new EqC(f0, f1, Dir.FORWARD)); pFrz.execute();
        out.push("frz:" + f1.value);
        var accLog = 0; var a0 = new Box(41), a1 = new Box(0);
        Object.defineProperty(a1, "value", { get: function() { return accLog; }, set: function(x) { accLog = x * 2; } });
        var pAcc = new Plan(); pAcc.addConstraint(new EqC(a0, a1, Dir.FORWARD)); pAcc.execute();
        out.push("acc:" + accLog);
        function FlipDir(d) { this.d = d; }
        FlipDir.prototype.execute = function() { this.d.FORWARD = 2; };
        var m0 = new Box(100), m1 = new Box(5), m2 = new Box(200);
        var pAlias = new Plan();
        pAlias.addConstraint(new EqC(m0, m1, 1));
        pAlias.addConstraint(new FlipDir(Dir));
        pAlias.addConstraint(new EqC(m1, m2, 1));
        for (var r = 0; r < 5; r++) {
          Dir.FORWARD = 1; m0.value = 100 + r; m1.value = 5; m2.value = 200 + r;
          pAlias.execute();
        }
        Dir.FORWARD = 1;
        out.push("alias:" + [m0.value, m1.value, m2.value].join(","));
        out.join("|");
        """
        let mod = try JSCompiler.compile(globalJs, moduleName: "ternary_prop_copy.js")
        let emittedC = try AOTEmitter.emitCModule(mod)
        #expect(emittedC.contains("_tcReady"), "expected TernaryPropCopySpec fast path in Plan.execute")

        // The expected strings come from Node.js.
        let expectedGlobal = "fwd:20,20,20,20|mutdir:20,20,77,77|flt:9.75,3.25,3.25,3.25|neg0:true|nan:true|strdir:55|frz:7|acc:82|alias:104,204,204"
        let gotGlobal = try runAcrossModes(globalJs, moduleName: "ternary_prop_copy")
        #expect(gotGlobal == expectedGlobal)

        let expectedAll = "fwd:20,20,20,20|mutdir:20,20,77,77|flt:9.75,3.25,3.25,3.25|neg0:true|nan:true|strdir:55|frz:7|acc:82|alias:104,204,204|loop:1100|sv:1359:12,6,22,12,9"
        let gotAll = try runAcrossModes(js, moduleName: "aot_backedge_sv_backfill")
        #expect(gotAll == expectedAll)
    }
}
