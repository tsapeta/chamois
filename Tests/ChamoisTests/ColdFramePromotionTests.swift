import CChamoisABI
import Chamois
import Foundation
import Testing

/// A function of a file-mapped `.chbc` module starts in the cold tier: its frames run the raw,
/// read-only code of the file. On its 4th call the function becomes warm and gets a writable
/// copy of its code, but the frames that are already active keep their ip in the raw code
/// (`ch_ip_in_code` in `Dispatch.c`). These tests run code in such frames: sites that the
/// interpreter quickens, `try` blocks, `catch` blocks, and stack traces.
///
/// The expected strings come from Node.js.
@Suite("Cold Tier: Frames That Stay in Raw Code After Their Function Becomes Warm")
struct ColdFramePromotionTests {
    /// Runs `script` from a mapped image in each mode and returns the results. Each run also
    /// checks that the interpreter did not write to the image.
    private func runMapped(_ script: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> [String] {
        let bytes = try JSCompiler.compile(script, moduleName: "cold.js").serialized()
        var results: [String] = []

        // An image in memory: a write to the code does not stop the process, so compare the bytes.
        for trusted in [false, true] {
            for gcStress in [false, true] {
                let img = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: !trusted) }
                let vm = JSVM(
                    nurseryBytes: 32 * 1024,
                    oldSemiSpaceBytes: 256 * 1024,
                    maxOldSemiSpaceBytes: 16 * 1024 * 1024,
                    configuration: JSVMConfiguration(skipBytecodeChecksum: trusted)
                )
                vm.heap.gcStress = gcStress
                let out = try vm.run(try vm.loadMappedModule(img, sourceURL: "cold.js"))
                results.append(vm.readString(out) ?? "<not a string>")
                #expect(Array(img.rawBytes) == bytes, "the interpreter wrote to the mapped image", sourceLocation: sourceLocation)
            }
        }

        // A file mapping: the pages are read-only, as in the `chamois` CLI and in an app.
        let path = NSTemporaryDirectory() + "chamois-cold-frame-\(UUID().uuidString).chbc"
        try Data(bytes).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        for trusted in [false, true] {
            let img = try MappedBytecodeImage(contentsOfFile: path, verifyChecksum: !trusted)
            let vm = JSVM(configuration: JSVMConfiguration(skipBytecodeChecksum: trusted))
            let out = try vm.run(try vm.loadMappedModule(img, sourceURL: "cold.js"))
            results.append(vm.readString(out) ?? "<not a string>")
        }
        return results
    }

    private func expectMapped(_ script: String, _ expected: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let results = try runMapped(script, sourceLocation: sourceLocation)
        #expect(results == Array(repeating: expected, count: results.count), sourceLocation: sourceLocation)
    }

    @Test("A call of a builtin in a frame that stays in raw code does not rewrite the mapped code")
    func testCallBuiltinAfterRecursivePromotion() throws {
        // The 4th nested call makes `f` warm. The 3 outer frames then run `abs(-n)`, a CALL of a
        // native builtin, which the interpreter quickens to CH_XOP_CALL_BUILTIN in writable code.
        try expectMapped(
            """
            var abs = Math.abs;
            function f(n) {
                if (n === 0) return 0;
                var r = f(n - 1);
                return r + abs(-n);
            }
            String(f(6));
            """,
            "21"
        )
    }

    @Test("Property, element, and method sites in frames that stay in raw code")
    func testQuickenedSitesAfterRecursivePromotion() throws {
        // The loop runs in the outer frames after the recursion returns. Its sites are the ones
        // that the interpreter quickens: string-keyed GET_ELEM / SET_ELEM, Map.prototype.get,
        // Array.prototype.push, a builtin call, and a method of a primitive.
        try expectMapped(
            """
            var abs = Math.abs;
            var m = new Map([[1, 10], [2, 20], [3, 30], [4, 40], [5, 50], [6, 60]]);
            var keys = ["a", "b"];
            function f(n, o) {
                if (n === 0) return 0;
                var r = f(n - 1, o);
                var k = keys[n & 1];
                o[k] = (o[k] | 0) + 1;
                for (var i = 0; i < 4; i++) {
                    r += o[k] + o.a + m.get(n) + abs(-n) + [n].push(i) + String(n).length;
                }
                return r;
            }
            var out = [];
            for (var round = 0; round < 3; round++) out.push(f(6, { a: 0, b: 0 }));
            out.join("|");
            """,
            "1080|1080|1080"
        )
    }

    @Test("A try block that starts in a frame that stays in raw code catches at the correct pc")
    func testTryInFrameThatStaysInRawCode() throws {
        // The outer frames run ENTER_TRY after `f` became warm. The pc of the catch block is an
        // index in the code of the function, not an offset from the warm copy.
        try expectMapped(
            """
            function thrower(n) { if (n & 1) throw new Error("e" + n); return n; }
            function f(n) {
                if (n === 0) return "";
                var r = f(n - 1);
                try {
                    try { r += thrower(n); } finally { r += "f"; }
                } catch (e) { r += "[" + e.message + "]"; }
                return r;
            }
            f(6) + "|" + f(3);
            """,
            "f[e1]2ff[e3]4ff[e5]6f|f[e1]2ff[e3]"
        )
    }

    @Test("A catch block of a function that became warm inside the try block has inline caches")
    func testCatchAfterPromotionInsideTry() throws {
        // The first frame of `f` starts its try block in the cold tier (no inline caches). The
        // 3rd call in the block makes `f` warm and then throws, so the catch block runs in the
        // warm copy directly after the frame of that call is gone.
        try expectMapped(
            """
            function f(n, o) {
                if (n > 0) {
                    if (n > 1) throw new Error("boom");
                    return o.a;
                }
                try {
                    f(1, o); f(1, o); f(2, o);
                } catch (e) {
                    var s = 0;
                    for (var i = 0; i < 3; i++) s += o.a + o.b + Math.abs(-i);
                    return s + ":" + e.message;
                }
            }
            f(0, { a: 1, b: 2 }) + "|" + f(0, { a: 3, b: 4 });
            """,
            "12:boom|24:boom"
        )
    }

    @Test("Error.stack has the line of each frame that stays in raw code")
    func testStackTraceOfFramesThatStayInRawCode() throws {
        let script = """
            function g(n) {
                if (n === 0) return new Error("deep").stack;
                var r = g(n - 1);
                return r;
            }
            g(6);
            """
        // The same module without a mapped image: all its frames run writable code.
        let bc = try JSCompiler.compile(script, moduleName: "cold.js")
        let vm = JSVM()
        let expected = try #require(vm.readString(try vm.run(try vm.loadModule(bc, sourceURL: "cold.js"))))
        let lines = expected.split(separator: "\n")
        #expect(lines.count == 9)
        #expect(lines.dropFirst().prefix(7).allSatisfy { $0.contains("at g (cold.js:") })

        try expectMapped(script, expected)
    }

    @Test("A statement event of a frame that stays in raw code has the pc of the statement")
    func testDebuggerEventPcOfFramesThatStayInRawCode() throws {
        // The frames of g(6), g(5), and g(4) start in the cold tier, and the call of g(3) makes
        // `g` warm. Line 4 then runs in 3 frames that stay in raw code and in 3 warm frames. A
        // debugger finds a breakpoint by the pc of the statement event, so each one must have it.
        let script = """
            function g(n) {
                if (n === 0) return 0;
                var r = g(n - 1);
                r += n;
                return r;
            }
            String(g(6));
            """
        let bc = try JSCompiler.compile(script, moduleName: "cold.js", debugStatements: true)

        // Returns the result, the pc of each statement event, and the number of the events at
        // the breakpoint location of line 4.
        func runWithDebugger(_ vm: JSVM, _ loaded: LoadedModule) throws -> (result: String, pcs: [UInt32], hits: Int) {
            let locs = vm.resolveBreakpointLocations(url: "cold.js", lineNumber: 3)
            try #require(locs.count == 1)
            #expect(locs[0].hasStatementMarker)
            var pcs: [UInt32] = []
            var hits = 0
            vm.onDebugEvent = { vm, kind, fnId, pc in
                if kind == .statement {
                    pcs.append(pc)
                    if Int(vm.debugCanonicalFunctionId(fnId)) == locs[0].fnId && Int(pc) == locs[0].pc {
                        hits += 1
                    }
                }
                return true
            }
            vm.setDebuggerEnabled(true)
            defer {
                vm.setDebuggerEnabled(false)
                vm.onDebugEvent = nil
            }
            let out = try vm.run(loaded)
            return (vm.readString(out) ?? "<not a string>", pcs, hits)
        }

        // The same module without a mapped image: all its frames run writable code.
        let plainVm = JSVM()
        let expected = try runWithDebugger(plainVm, try plainVm.loadModule(bc, sourceURL: "cold.js"))
        #expect(expected.result == "21")
        #expect(expected.hits == 6)

        let bytes = bc.serialized()
        for trusted in [false, true] {
            let img = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: !trusted) }
            let vm = JSVM(configuration: JSVMConfiguration(skipBytecodeChecksum: trusted))
            let mapped = try runWithDebugger(vm, try vm.loadMappedModule(img, sourceURL: "cold.js"))
            #expect(mapped.result == expected.result)
            #expect(mapped.hits == expected.hits)
            #expect(mapped.pcs == expected.pcs)
            #expect(Array(img.rawBytes) == bytes, "the interpreter wrote to the mapped image")
        }
    }

    @Test("A large function runs a number of backward jumps cold before it becomes warm")
    func largeFunctionWithLoops() throws {
        // About 6,000 words of code, so the function runs about 47 backward jumps cold.
        func large(_ name: String, _ loop: String) -> String {
            let lines = (0..<600).map { "o.p\($0 % 7) = x + \($0); t += o.p\($0 % 7) & 3;" }.joined(separator: "\n")
            return "function \(name)(n, x) { var o = {}, t = 0;\n\(lines)\nfor (var i = 0; i < n; i++) { \(loop) } return t; }\n"
        }
        func warmFunctions(_ script: String, _ expected: Double, sourceLocation: SourceLocation = #_sourceLocation) throws -> Int {
            let bytes = try JSCompiler.compile(script, moduleName: "large.js").serialized()
            var counts: Set<Int> = []
            for gcStress in [false, true] {
                let vm = JSVM(nurseryBytes: 32 * 1024)
                vm.heap.gcStress = gcStress
                let img = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
                let loaded = try vm.loadMappedModule(img, sourceURL: "large.js")
                #expect(try vm.run(loaded).asNumber == expected, sourceLocation: sourceLocation)
                #expect(Array(img.rawBytes) == bytes, sourceLocation: sourceLocation)
                counts.insert(loaded.warmFunctionCount)
            }
            #expect(counts.count == 1, sourceLocation: sourceLocation)
            return counts.first ?? -1
        }
        let a = large("a", "t += i;")
        #expect(try warmFunctions(a + "a(10, 1);", 945) == 0)
        #expect(try warmFunctions(a + "a(500, 1);", 125_650) == 1)
        // Two loops in one call share the count.
        #expect(try warmFunctions(a.replacingOccurrences(of: "return t;", with: "for (i = 0; i < 40; i++) t++; return t;") + "a(40, 1);", 1720) == 1)
        // A loop that calls another large function with a loop: both become warm.
        let b = large("b", "t += a(3, i);")
        #expect(try warmFunctions(a + b + "b(200, 1);", 181_500) == 2)
        // A call of itself, a try block, and a loop that ends with a throw.
        let c = large("c", "try { if (i % 9 == 5) throw i; t += n > 90 ? c(2, i) : i; } catch (e) { t -= e; }")
        #expect(try warmFunctions(c + "c(100, 1);", 80_539) == 1)
    }
}
