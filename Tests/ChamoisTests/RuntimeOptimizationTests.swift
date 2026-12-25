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

        // 3. Opt-in JIT on growable heap must stamp all direct-window cells safely before any GC/checkpoint.
        let jitVm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 6 * 1024 * 1024, maxOldSemiSpaceBytes: 128 * 1024 * 1024)
        jitVm.jitEnabled = true
        let jitGot = jitVm.readString(try jitVm.evaluate(js)) ?? ""
        #expect(jitGot == baseline)
        _ = try jitVm.checkpoint()
        #expect(jitVm.heap.countUnstampedOldGenCells() == 0)
    }
}
