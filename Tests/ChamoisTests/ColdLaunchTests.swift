import CChamoisABI
import Chamois
import Foundation
import Testing

@Suite("Cold Launch: Constant Literal Buffers and Lazy Dev Compilation")
struct ColdLaunchTests {
    private func countOpcode(_ bc: BytecodeModule, _ targetOp: UInt32) -> Int {
        var total = 0
        for fn in bc.functions {
            var pc = 0
            while pc < fn.code.count {
                let w = fn.code[pc]
                if (w & 0xFF) == targetOp { total += 1 }
                pc += Int(ch_insn_word_count(w))
            }
        }
        return total
    }

    @Test("Constant literal buffers (.chbc v2 CHBCLIT) match across interpreter, AOT UBSan, JIT, mmap, gcStress, checkpoints, and .chsnap")
    func testConstantLiteralBuffersEndToEnd() throws {
        let source = #"""
            function makeConfig(tag) {
                return {
                    id: 42,
                    pi: 3.141592653589793,
                    negZero: -0,
                    nanVal: NaN,
                    flag: true,
                    off: false,
                    empty: null,
                    undef: undefined,
                    label: "chamois-config",
                    dynamic: tag + "!"
                };
            }
            function makeDoubleArr() {
                return [1.5, -2.25, 0, -0, 3.5, 4.75, 100.125];
            }
            function makeMixedArr() {
                return [1, "two", true, false, null, 3.5, "eight"];
            }
            function checkAliasing() {
                const a = { x: 1.5, y: 2.5, s: "ok" };
                const b = { x: 1.5, y: 2.5, s: "ok" };
                a.x = 99.25;
                a.y = -42.5;
                if (b.x !== 1.5 || b.y !== 2.5) throw new Error("boxed double aliased across literal instances");
                const d1 = makeDoubleArr();
                const d2 = makeDoubleArr();
                d1[0] = 777.5;
                if (d2[0] !== 1.5) throw new Error("double array aliased across literal instances");
                const m1 = makeMixedArr();
                const m2 = makeMixedArr();
                m1[5] = 888.5;
                if (m2[5] !== 3.5) throw new Error("mixed array boxed double aliased");
                return a.x + b.x + d1[0] + d2[0] + m1[5] + m2[5];
            }
            function checkFallbacks() {
                const dup = { a: 1, b: 2, a: 3 };
                const customProto = { inherited: 77 };
                const withProto = { __proto__: customProto, a: 1, b: 2 };
                return dup.a + dup.b + withProto.inherited + withProto.a + withProto.b;
            }
            function runAll() {
                const c = makeConfig("v2");
                const d = makeDoubleArr();
                const m = makeMixedArr();
                const isNegZeroObj = Object.is(c.negZero, -0) ? 1 : 0;
                const isNegZeroArr = Object.is(d[3], -0) ? 1 : 0;
                const isNanObj = Number.isNaN(c.nanVal) ? 1 : 0;
                return [
                    c.id,
                    c.pi,
                    isNegZeroObj,
                    isNegZeroArr,
                    isNanObj,
                    c.flag,
                    c.off,
                    c.empty === null,
                    c.undef === undefined,
                    c.label,
                    c.dynamic,
                    d.length,
                    d[1],
                    m.length,
                    m[1],
                    m[4] === null,
                    checkAliasing(),
                    checkFallbacks()
                ].join("|");
            }
            runAll();
            """#

        let bc = try JSCompiler.compile(source, moduleName: "lit_buf_test.js")
        #expect(countOpcode(bc, CH_OP_NEW_OBJ_BUF.rawValue) >= 2)
        #expect(countOpcode(bc, CH_OP_NEW_ARR_BUF.rawValue) >= 2)
        #expect(!bc.literalObjects.isEmpty)
        #expect(!bc.literalArrays.isEmpty)

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.run(try interpVm.loadModule(bc))
        let expected = interpVm.readString(interpVal) ?? ""
        #expect(expected == "42|3.141592653589793|1|1|1|true|false|true|true|chamois-config|v2!|7|-2.25|7|two|true|1771.75|85")

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(source, moduleName: "lit_buf_aot", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == expected)

        // 3. ARM64 JIT (warmed across multiple calls)
        let jitVm = JSVM()
        jitVm.jitEnabled = true
        jitVm.jitThreshold = 2
        _ = try jitVm.evaluate(source)
        for _ in 0..<5 {
            let v = try jitVm.evaluate("runAll()")
            #expect(jitVm.readString(v) == expected)
        }

        // 4. gcStress = true (minor GC on every allocation)
        let stressVm = JSVM(nurseryBytes: 32 * 1024, oldSemiSpaceBytes: 256 * 1024, maxOldSemiSpaceBytes: 16 * 1024 * 1024)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.run(try stressVm.loadModule(bc))
        #expect(stressVm.readString(stressVal) == expected)

        // 5. .chbc v2 mmap round-trip (verified, unchecked, stripped debug, and materialized)
        let bytes = bc.serialized()
        let verifiedImg = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
        #expect(verifiedImg.litObjCount == bc.literalObjects.count)
        #expect(verifiedImg.litArrCount == bc.literalArrays.count)
        let mappedVm = JSVM()
        let mappedMod = try mappedVm.loadMappedModule(verifiedImg)
        #expect(mappedVm.readString(try mappedVm.run(mappedMod)) == expected)
        // Re-run after cold->warm promotion and after major GC
        try mappedVm.collectMajorGC()
        #expect(mappedVm.readString(try mappedVm.evaluate("runAll()")) == expected)

        let uncheckedImg = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }
        let uncheckedVm = JSVM()
        #expect(uncheckedVm.readString(try uncheckedVm.run(try uncheckedVm.loadMappedModule(uncheckedImg))) == expected)

        let strippedBytes = bc.withoutSourcePositions().serialized()
        let strippedImg = try strippedBytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
        let materialized = try strippedImg.materializeBytecodeModule()
        #expect(materialized.literalObjects.count == bc.literalObjects.count)
        #expect(materialized.literalArrays.count == bc.literalArrays.count)
        let matVm = JSVM()
        #expect(matVm.readString(try matVm.run(try matVm.loadModule(materialized))) == expected)

        // 6. VMCheckpoint rollback/fork + .chsnap v1 disk snapshot
        let snapVm = JSVM()
        _ = try snapVm.run(try snapVm.loadModule(bc))
        let cp = try snapVm.checkpoint()
        let forked = try cp.fork()
        #expect(forked.readString(try forked.evaluate("runAll()")) == expected)
        try snapVm.rollback(to: cp)
        #expect(snapVm.readString(try snapVm.evaluate("runAll()")) == expected)

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("chamois-litbuf-\(UUID().uuidString).chsnap")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        try snapVm.saveSnapshot(to: tmpURL)
        let restored = try JSVM(snapshotURL: tmpURL)
        #expect(restored.readString(try restored.evaluate("runAll()")) == expected)
    }

    @Test("Lazy dev function compilation defers uncalled bodies, matches eager semantics and stack traces, and survives checkpoints and .chsnap")
    func testLazyDevCompilation() throws {
        let source = #"""
            const registry = {};
            function __d(factory, id) { registry[id] = factory; }
            let sharedTop = 10;

            // Never-called module with tricky lexical constructs (regexes, templates, comments, strings)
            __d(function neverCalled(a, b, c) {
                const re = /foo\}bar\/baz/g;
                const div = a / b / c;
                const tpl = `outer ${ { k: "inner } brace", n: `deep ${ 1 + 2 }` }.k } end`;
                /* block comment with } and " and ` */
                // line comment with }
                return [re.source, div, tpl];
            }, 0);

            // Called module using literal buffers, nested closures, strict directive, and Error.stack
            __d(function calledMod(x, y) {
                "use strict";
                const cfg = { a: 1, b: 2.5, c: "hi", d: x };
                const arr = [10, 20, 30, 40];
                const addTop = (z) => sharedTop + z + cfg.a + cfg.b + arr[2];
                return addTop(y);
            }, 1);

            // Recursive named function expression
            const fact = function f(n) {
                return n <= 1 ? 1 : n * f(n - 1);
            };

            // Stack line-number fidelity inside a lazily compiled function
            function throwWithStack() {
                const marker = 123;
                throw new Error("boom-" + marker);
            }

            // Unbraced for-let closure capture must stay eager and capture per-iteration binding
            const loopFns = [];
            for (let i = 0; i < 4; i++) loopFns.push(function() { return i; });

            function runChecks() {
                let errLine = -1;
                try { throwWithStack(); } catch (e) {
                    const m = /:(\d+):/.exec(String(e.stack || ""));
                    errLine = m ? Number(m[1]) : -2;
                }
                const uncalledLen = registry[0].length;
                const uncalledName = registry[0].name;
                return [
                    registry[1](5, 7),
                    fact(6),
                    loopFns.map(fn => fn()).join(","),
                    errLine,
                    uncalledLen,
                    uncalledName
                ].join("|");
            }
            runChecks();
            """#

        let eagerBC = try JSCompiler.compile(source, moduleName: "metro_dev.js", lazy: false)
        let lazyBC = try JSCompiler.compile(source, moduleName: "metro_dev.js", lazy: true)

        let lazyDeferredCount = lazyBC.functions.filter { $0.lazyDesc != nil }.count
        #expect(lazyDeferredCount >= 4)
        #expect(lazyBC.lazySource != nil)

        // Compare eager vs lazy results (including exact stack line number!)
        let eagerVm = JSVM()
        let eagerOut = eagerVm.readString(try eagerVm.run(try eagerVm.loadModule(eagerBC))) ?? ""

        let lazyVm = JSVM()
        lazyVm.dynamicCodeCompiler = .javaScript
        let lazyLoaded = try lazyVm.loadModule(lazyBC)
        let lazyOut = lazyVm.readString(try lazyVm.run(lazyLoaded)) ?? ""
        #expect(lazyOut == eagerOut)
        #expect(lazyOut.hasPrefix("50.5|720|0,1,2,3|"))
        #expect(lazyOut.hasSuffix("|3|neverCalled"))

        // Verify uncalled module's toString() slices lazySource accurately without compiling it
        let uncalledStr = lazyVm.readString(try lazyVm.evaluate("registry[0].toString()")) ?? ""
        #expect(uncalledStr.contains("neverCalled") && uncalledStr.contains("outer"))

        // Lazy syntax error is deferred until first call and throws a catchable SyntaxError
        let brokenVm = JSVM()
        let brokenOut = try brokenVm.evaluate("""
            function brokenLazy() { const x = (1 + ; return x; }
            let name = "none";
            try { brokenLazy(); } catch (e) { name = e.name; }
            name;
            """, lazy: true)
        #expect(brokenVm.readString(brokenOut) == "SyntaxError")

        // Verify uncalled module (registry[0]) was NEVER compiled by toString()/length/name!
        let neverCalledFnId = lazyBC.functions.firstIndex { $0.name == "neverCalled" }!
        #expect(lazyBC.functions[neverCalledFnId].lazyDesc != nil)
        // Checkpoint and .chsnap with uncompiled lazy function still deferred, then invoke it after restore!
        let cp = try lazyVm.checkpoint()
        let forked = try cp.fork()
        let forkedNever = try forked.evaluate("registry[0](12, 3, 2).join('|')")
        #expect(forked.readString(forkedNever) == "foo\\}bar\\/baz|2|outer inner } brace end")

        let tmpSnap = FileManager.default.temporaryDirectory
            .appendingPathComponent("chamois-lazy-\(UUID().uuidString).chsnap")
        defer { try? FileManager.default.removeItem(at: tmpSnap) }
        try lazyVm.saveSnapshot(to: tmpSnap)
        let restored = try JSVM(snapshotURL: tmpSnap)
        restored.dynamicCodeCompiler = .javaScript
        let restoredNever = try restored.evaluate("registry[0](20, 4, 2).join('|')")
        #expect(restored.readString(restoredNever) == "foo\\}bar\\/baz|2.5|outer inner } brace end")

        // Verify gcStress under lazy compilation
        let stressVm = JSVM(nurseryBytes: 32 * 1024, oldSemiSpaceBytes: 256 * 1024, maxOldSemiSpaceBytes: 16 * 1024 * 1024)
        stressVm.dynamicCodeCompiler = .javaScript
        stressVm.heap.gcStress = true
        let stressOut = stressVm.readString(try stressVm.run(try stressVm.loadModule(lazyBC))) ?? ""
        #expect(stressOut == eagerOut)
    }

    @Test("Lazy dev compilation handles enclosing strict mode, regex vs division, and function expressions")
    func testLazyLexicalEdgeCases() throws {
        let source = #"""
            "use strict";
            function strictAssignCheck() {
                try {
                    const o = Object.freeze({ x: 1 });
                    o.x = 2;
                    return "sloppy";
                } catch (e) {
                    return e.name;
                }
            }
            const regexAfterReturn = function() {
                return /a\}b/.test("a}b");
            };
            const divAfterIdent = function(x, y) {
                const a = x / y / 2;
                const b = (x + y) / 3;
                return a + b;
            };
            const nestedBracesInTemplate = function(v) {
                return `val=${ ((x) => { return { r: x + "}" }.r; })(v) }!`;
            };
            [strictAssignCheck(), regexAfterReturn(), divAfterIdent(12, 3), nestedBracesInTemplate("ok")].join("|");
            """#

        let vm = JSVM()
        let out = try vm.evaluate(source, lazy: true)
        #expect(vm.readString(out) == "TypeError|true|7|val=ok}!")
    }
}
