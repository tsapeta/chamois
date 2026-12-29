import CChamoisABI
import Chamois
import Foundation
import Testing

/// Makes three values from each literal, and changes the first one.
private let literalProgram = #"""
    (function () {
      const makers = [
        () => ({ a: 1, b: "text" }),
        () => ({ b: "text", a: 1 }),
        () => ({ a: 1.5, b: -0, c: null, d: undefined, e: true, f: false }),
        () => ({ type: "undefined", kind: "number", of: "string", is: "object", or: "function" }),
        () => ({ one: "x", empty: "", space: " ", digit: "7" }),
        () => ({ long: "0123456789012345678901234567890123456789012345678901234567890123456789", after: "end" }),
        () => ({ city: "\u017b\u00f3\u0142w", b: 1 }),
        () => ({ "\u017c": 1, b: "after a name that is not ASCII" }),
        () => ({ a: "first", b: "second", c: { a: "inner", b: "inner 2" }, d: ["x", 1.25] }),
        () => ({ a1: "p", a2: "q", a3: "r", a4: "s", a5: "t", a6: "u", a7: "v", a8: "w", a9: "x", a10: "y" }),
        () => ({ a: "own", b: "own", __proto__: { c: "inherited" } }),
        () => ({ a: "start", b: 2, ...{ c: "spread" }, d: "tail" }),
        () => ({ a: "x", b: "y", get c() { return this.a + this.b; } }),
        () => ({ a: "same", b: "same", a: "again" }),
        () => ({ toString: "own", valueOf: "own", constructor: "own" }),
        () => ({ 1: "index", 0: "zero", b: "name" }),
        () => ["a", "b", "c"],
        () => ["only strings that no other code uses", "number", "", "\u00e9"],
        () => [1, "two", 3.5, null, undefined, true, false, -0, "long 0123456789012345678901234567890123456789012345678901234567890123456789"],
        () => [1.5, 2.5, -0, 1e300],
        () => [1, 2, 3, 4, 5],
        () => [["x", "y", "z"], ["u", "v", { p: "q", r: "s" }]],
      ];
      const text = (v) => typeof v === "string" ? JSON.stringify(v) : Object.is(v, -0) ? "-0"
        : Array.isArray(v) ? "[" + v.map(text).join() + "]"
        : v !== null && typeof v === "object" ? "{" + Object.entries(v).map(([k, x]) => k + ":" + text(x)).join() + "}" + (v.c ?? "")
        : String(v);
      const out = [];
      for (let i = 0; i < makers.length; i++) {
        const first = makers[i](), second = makers[i]();
        if (Array.isArray(first)) { first[0] = "changed"; first.push(i); } else { first.b = "changed"; first.added = i; }
        out.push(text(first), text(second), text(makers[i]()));
      }
      // The shape of a literal is the shape of an object that gets the same properties one after the other.
      const slow = {}; slow.a = 1; slow.b = "text"; slow.z = 1;
      const fast = makers[0](); fast.z = 2;
      out.push(text(slow), text(fast));
      return out.join("\n");
    })()
    """#

private let literalExpected = #"""
    {a:1,b:"changed",added:0}
    {a:1,b:"text"}
    {a:1,b:"text"}
    {b:"changed",a:1,added:1}
    {b:"text",a:1}
    {b:"text",a:1}
    {a:1.5,b:"changed",c:null,d:undefined,e:true,f:false,added:2}
    {a:1.5,b:-0,c:null,d:undefined,e:true,f:false}
    {a:1.5,b:-0,c:null,d:undefined,e:true,f:false}
    {type:"undefined",kind:"number",of:"string",is:"object",or:"function",b:"changed",added:3}
    {type:"undefined",kind:"number",of:"string",is:"object",or:"function"}
    {type:"undefined",kind:"number",of:"string",is:"object",or:"function"}
    {one:"x",empty:"",space:" ",digit:"7",b:"changed",added:4}
    {one:"x",empty:"",space:" ",digit:"7"}
    {one:"x",empty:"",space:" ",digit:"7"}
    {long:"0123456789012345678901234567890123456789012345678901234567890123456789",after:"end",b:"changed",added:5}
    {long:"0123456789012345678901234567890123456789012345678901234567890123456789",after:"end"}
    {long:"0123456789012345678901234567890123456789012345678901234567890123456789",after:"end"}
    {city:"Żółw",b:"changed",added:6}
    {city:"Żółw",b:1}
    {city:"Żółw",b:1}
    {ż:1,b:"changed",added:7}
    {ż:1,b:"after a name that is not ASCII"}
    {ż:1,b:"after a name that is not ASCII"}
    {a:"first",b:"changed",c:{a:"inner",b:"inner 2"},d:["x",1.25],added:8}[object Object]
    {a:"first",b:"second",c:{a:"inner",b:"inner 2"},d:["x",1.25]}[object Object]
    {a:"first",b:"second",c:{a:"inner",b:"inner 2"},d:["x",1.25]}[object Object]
    {a1:"p",a2:"q",a3:"r",a4:"s",a5:"t",a6:"u",a7:"v",a8:"w",a9:"x",a10:"y",b:"changed",added:9}
    {a1:"p",a2:"q",a3:"r",a4:"s",a5:"t",a6:"u",a7:"v",a8:"w",a9:"x",a10:"y"}
    {a1:"p",a2:"q",a3:"r",a4:"s",a5:"t",a6:"u",a7:"v",a8:"w",a9:"x",a10:"y"}
    {a:"own",b:"changed",added:10}inherited
    {a:"own",b:"own"}inherited
    {a:"own",b:"own"}inherited
    {a:"start",b:"changed",c:"spread",d:"tail",added:11}spread
    {a:"start",b:2,c:"spread",d:"tail"}spread
    {a:"start",b:2,c:"spread",d:"tail"}spread
    {a:"x",b:"changed",c:"xchanged",added:12}xchanged
    {a:"x",b:"y",c:"xy"}xy
    {a:"x",b:"y",c:"xy"}xy
    {a:"again",b:"changed",added:13}
    {a:"again",b:"same"}
    {a:"again",b:"same"}
    {toString:"own",valueOf:"own",constructor:"own",b:"changed",added:14}
    {toString:"own",valueOf:"own",constructor:"own"}
    {toString:"own",valueOf:"own",constructor:"own"}
    {0:"zero",1:"index",b:"changed",added:15}
    {0:"zero",1:"index",b:"name"}
    {0:"zero",1:"index",b:"name"}
    ["changed","b","c",16]
    ["a","b","c"]
    ["a","b","c"]
    ["changed","number","","é",17]
    ["only strings that no other code uses","number","","é"]
    ["only strings that no other code uses","number","","é"]
    ["changed","two",3.5,null,undefined,true,false,-0,"long 0123456789012345678901234567890123456789012345678901234567890123456789",18]
    [1,"two",3.5,null,undefined,true,false,-0,"long 0123456789012345678901234567890123456789012345678901234567890123456789"]
    [1,"two",3.5,null,undefined,true,false,-0,"long 0123456789012345678901234567890123456789012345678901234567890123456789"]
    ["changed",2.5,-0,1e+300,19]
    [1.5,2.5,-0,1e+300]
    [1.5,2.5,-0,1e+300]
    ["changed",2,3,4,5,20]
    [1,2,3,4,5]
    [1,2,3,4,5]
    ["changed",["u","v",{p:"q",r:"s"}],21]
    [["x","y","z"],["u","v",{p:"q",r:"s"}]]
    [["x","y","z"],["u","v",{p:"q",r:"s"}]]
    {a:1,b:"text",z:1}
    {a:1,b:"text",z:2}
    """#

nonisolated(unsafe) private var swiftLiterals = 0
nonisolated(unsafe) private var swiftNewObject: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)!
nonisolated(unsafe) private var swiftNewArray: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)!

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
        #expect(countOpcode(bc, UInt32(CH_OP_NEW_OBJ_BUF.rawValue)) >= 2)
        #expect(countOpcode(bc, UInt32(CH_OP_NEW_ARR_BUF.rawValue)) >= 2)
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

    @Test(
        "The first object or array of each literal matches Node.js",
        arguments: ["interpreter", "mapped image", "trusted mapped image", "JIT", "AOT with UBSan"]
    )
    func firstUseOfLiterals(mode: String) throws {
        let bytecode = try JSCompiler.compile(literalProgram, moduleName: "literals.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized(), trusted = mode == "trusted mapped image"
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (8192, false), (32_768, true)] {
            let vm = JSVM(
                nurseryBytes: nurseryBytes,
                oldSemiSpaceBytes: 8 * 1024 * 1024,
                configuration: JSVMConfiguration(skipBytecodeChecksum: trusted)
            )
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode.hasSuffix("mapped image")
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: !trusted) }, sourceURL: "literals.js")
                : try vm.loadModule(bytecode, sourceURL: "literals.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(try #require(vm.readString(try vm.run(loaded))), literalExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("The first object or array of a literal in a mapped image does not call Swift")
    func firstUseOfLiteralsStaysInC() throws {
        let image = try JSCompiler.compile(literalProgram, moduleName: "literals.js").serialized()
        let vm = JSVM(configuration: JSVMConfiguration(skipBytecodeChecksum: true))
        let loaded = try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }, sourceURL: "literals.js")
        swiftNewObject = vm.statePtr.pointee.ops.newObjBuf
        swiftNewArray = vm.statePtr.pointee.ops.newArrBuf
        vm.statePtr.pointee.ops.newObjBuf = { state, index, out in
            swiftLiterals += 1
            return swiftNewObject(state, index, out)
        }
        vm.statePtr.pointee.ops.newArrBuf = { state, index, out in
            swiftLiterals += 1
            return swiftNewArray(state, index, out)
        }
        #expect(vm.readString(try vm.run(loaded)) == literalExpected)
        // Only the object and the array with a string that is not ASCII need Swift, one time each.
        #expect(swiftLiterals == 2, "\(swiftLiterals) literals")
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

    @Test("Lazy dev compilation works with debugStatements and resolves breakpoints inside deferred functions")
    func testLazyWithDebugStatementsAndBreakpoints() throws {
        let source = """
            function untouched() {
                const a = 1;
                return a + 2;
            }
            function target(n) {
                const x = n * 2;
                const y = x + 3;
                return y;
            }
            function caller() {
                return target(10);
            }
            """
        let bc = try JSCompiler.compile(source, moduleName: "app.js", debugStatements: true, lazy: true)
        #expect(bc.lazySource != nil)
        #expect(bc.functions.contains { $0.name == "untouched" && $0.lazyDesc?.debugStatements == true })
        #expect(bc.functions.contains { $0.name == "target" && $0.lazyDesc?.debugStatements == true })

        let vm = JSVM()
        vm.dynamicCodeCompiler = .javaScript
        let loaded = try vm.loadModule(bc, sourceURL: "app.js")
        let appScriptId = String(vm.loadedModuleCount)
        _ = try vm.run(loaded)
        // Only the top-level script has run; none of the 3 deferred functions were compiled yet.
        #expect(loaded.preparedFunctionCount == 1)

        // Setting a breakpoint on line 7 (0-based 6: `const y = x + 3;`) materializes `target` only.
        let locs = vm.resolveBreakpointLocations(url: "app.js", lineNumber: 6)
        #expect(locs.count == 1)
        #expect(locs[0].lineNumber == 6)
        #expect(locs[0].hasStatementMarker)
        #expect(locs[0].scriptId == appScriptId)
        // `target` was materialized, `untouched` and `caller` remain deferred.
        #expect(loaded.preparedFunctionCount == 2)

        // Install a debug hook and verify the statement marker fires at the exact resolved (fnId, pc).
        var hitLines: [Int] = []
        vm.onDebugEvent = { vm, kind, fnId, pc in
            if kind == .statement {
                let canon = Int(vm.debugCanonicalFunctionId(fnId))
                if canon == locs[0].fnId && Int(pc) == locs[0].pc {
                    if let pos = vm.currentSourcePosition() {
                        hitLines.append(pos.line)
                    }
                }
            }
            return true
        }
        vm.setDebuggerEnabled(true)
        defer {
            vm.setDebuggerEnabled(false)
            vm.onDebugEvent = nil
        }

        let res = try vm.evaluate("caller()")
        #expect(res.asNumber == 23)
        #expect(hitLines == [7])
        // `untouched` was still never compiled!
        #expect(loaded.preparedFunctionCount == 3)
    }

    @Test("Compact .chbc v3 SmallFuncDesc, overflow LargeFuncDesc, unified UTF-8, and trusted C materialization")
    func testCompactChbcV3SmallAndOverflowDescriptors() throws {
        // Exercise both compact SmallFuncDesc (plain functions, closures with upvalues, generators)
        // and overflow LargeFuncDesc (default parameter -> formalLength != numParams, plus sourceText).
        let script = """
            function plainAdd(a, b) {
                return a + b;
            }
            function withDefault(a, b = 10, c = 20) {
                return a + b + c;
            }
            function makeClosure(seed) {
                let acc = seed;
                return function step(delta) {
                    acc += delta;
                    return acc;
                };
            }
            function* genNums() {
                yield 1;
                yield 2;
            }
            const step = makeClosure(5);
            const g = genNums();
            const obj = { alpha: 1, beta: 2.5, gamma: "plainAdd" };
            const arr = [1, 2, "plainAdd", 3.5];
            [
                plainAdd(3, 4),
                plainAdd.name,
                withDefault(1),
                withDefault.length,
                withDefault.name,
                step(4),
                step(6),
                g.next().value + g.next().value,
                obj.beta,
                arr[2] + ":" + arr[3]
            ].join("|");
            """
        let bc = try JSCompiler.compile(script, moduleName: "compact.js")
        let bytes = bc.serialized()

        // Verify both verified and trusted (skipBytecodeChecksum = true) mapped execution match.
        let expected = "7|plainAdd|31|1|withDefault|9|15|3|2.5|plainAdd:3.5"
        for trusted in [false, true] {
            let img = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: !trusted) }
            #expect(img.funcOverflowCount >= 1) // withDefault has formalLength != numParams
            let cfg = JSVMConfiguration(skipBytecodeChecksum: trusted)
            let vm = JSVM(configuration: cfg)
            let loaded = try vm.loadMappedModule(img, sourceURL: "compact.js")
            let out = try vm.run(loaded)
            #expect(vm.readString(out) == expected)
        }

        // Verify full materializeBytecodeModule round-trip preserves everything identically.
        let roundTripped = try bytes.withUnsafeBytes { try BytecodeModule(serialized: $0, verify: true) }
        let rtVm = JSVM()
        let rtOut = try rtVm.run(try rtVm.loadModule(roundTripped, sourceURL: "compact.js"))
        #expect(rtVm.readString(rtOut) == expected)
    }

    @Test("Object literal with >32 static prefix keys followed by spread emits valid .chbc v3 CHBCLIT descriptor")
    func testLargeObjectLiteralPrefixWithSpreadChbc() throws {
        var props: [String] = []
        for i in 0..<40 {
            props.append("k\(i): \(i)")
        }
        let script = """
        const extra = { k5: 500, tail: 999 };
        const obj = { \(props.joined(separator: ", ")), ...extra, after: 42 };
        [Object.keys(obj).length, obj.k0, obj.k5, obj.k39, obj.tail, obj.after].join("|");
        """
        let bc = try JSCompiler.compile(script, moduleName: "big_spread_obj.js")
        let bytes = bc.serialized()
        let expected = "42|0|500|39|999|42"

        // Must pass strict .chbc checksum & CHBCLIT descriptor validation (inlineCap >= count).
        let img = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
        for gcStress in [false, true] {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            let loaded = try vm.loadMappedModule(img, sourceURL: "big_spread_obj.js")
            let out = try vm.run(loaded)
            #expect(vm.readString(out) == expected)
        }
        let roundTripped = try bytes.withUnsafeBytes { try BytecodeModule(serialized: $0, verify: true) }
        let rtVm = JSVM()
        let rtOut = try rtVm.run(try rtVm.loadModule(roundTripped, sourceURL: "big_spread_obj.js"))
        #expect(rtVm.readString(rtOut) == expected)
    }
}
