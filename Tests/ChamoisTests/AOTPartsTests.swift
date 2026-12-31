@testable import Chamois
@testable import ChamoisAOT
@testable import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

// Functions of all kinds that call each other (`LLP 0004#parts-of-large-modules`). In the tests, the C compiler gets them
// in about 25 parts.
private let partsScript = #"""
    (function () {
    "use strict";
    var out = [], N = 400;
    function show(name, v) { out.push(name + ": " + JSON.stringify(v)); }
    function repeat(n, f) { var last; for (var i = 0; i < n; i++) last = f(i); return last; }
    // Small functions, which native code calls in registers or puts into their callers
    function add(a, b) { return a + b; }
    function first(list) { return list[0]; }
    function pick(o, k) { return o[k]; }
    function clamp(v, lo, hi) { return v < lo ? lo : v > hi ? hi : v; }
    function six(a, b, c, d, e, f) { return a + b * 2 + c * 3 + d * 4 + e * 5 + f * 6; }
    function result(ok, value) { return { ok: ok, value: value }; }
    function check(v) { return typeof v === "number" ? result(true, v * 2) : result(false, String(v)); }
    show("small", repeat(N, function (i) { return [add(i, 1), add("s", i), first([i]), pick({ x: i }, "x"), clamp(i, 10, 300), six(i, 1, 2, 3, 4, 5)]; }));
    show("results", repeat(N, function (i) { var r = check(i), s = check("t" + i); return [r.ok, r.value, s.ok, s.value]; }));
    // Functions that only work with numbers, and recursion
    function square(x) { return x * x; }
    function norm(x, y) { return Math.sqrt(square(x) + square(y)); }
    function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
    function isEven(n) { return n === 0 ? true : isOdd(n - 1); }
    function isOdd(n) { return n === 0 ? false : isEven(n - 1); }
    function ack(m, n) { return m === 0 ? n + 1 : n === 0 ? ack(m - 1, 1) : ack(m - 1, ack(m, n - 1)); }
    show("numbers", repeat(N, function (i) { return [square(i), norm(i, 4), -0 * square(1), fib(12), isEven(i), ack(2, 3)]; }));
    show("deep", [isEven(2000), isOdd(7)]);
    // Classes: constructors that other constructors call, getters, methods of all depths, private names
    class Point { #n = 0; constructor(x, y) { this.x = x; this.y = y; } get sum() { return this.x + this.y; } plus(o) { this.#n++; return new Point(this.x + o.x, this.y + o.y); } get count() { return this.#n; } static of(v) { return new Point(v, v); } }
    class Named extends Point { constructor(name, x) { super(x, x + 1); this.name = name; this.origin = new Point(0, 0); } get label() { return this.name + this.sum; } plus(o) { var p = super.plus(o); p.name = this.name; return p; } }
    class Loud extends Named { get label() { return super.label.toUpperCase(); } }
    show("classes", repeat(N, function (i) { var p = Point.of(i), n = new Named("n", i), l = new Loud("loud", i); var q = n.plus(p).plus(l.origin); return [p.sum, n.label, l.label, q.sum, q.name, n.count, l instanceof Point]; }));
    // Closures and callbacks that are in other parts than their users
    function counter(start) { var n = start; return { next: function () { return n++; }, reset: function (v) { n = v; } }; }
    function compose(f, g) { return function (x) { return f(g(x)); }; }
    var c = counter(5), both = compose(square, function (x) { return add(x, 1); });
    show("closures", repeat(N, function (i) { if (i % 100 === 0) c.reset(i); return [c.next(), both(i), [3, 1, 2].map(square), [1, 2, 3, 4].filter(function (v) { return v % 2; }).reduce(add, i)]; }));
    // Loops that call functions, allocate, and use typed arrays
    function total(list) { var t = 0; for (var i = 0; i < list.length; i++) t += square(list[i]); return t; }
    function make(n) { var list = []; for (var i = 0; i < n; i++) list.push({ id: i, name: "n" + i, at: Point.of(i) }); return list; }
    function bytes(n) { var u = new Uint8Array(n), t = 0; for (var i = 0; i < n; i++) u[i] = i * 7; for (var j = 0; j < n; j++) t += u[j]; return t; }
    show("loops", repeat(60, function (i) { var l = make(i + 3); return [total([1, 2.5, i]), l.length, l[i].at.sum, l[2].name, bytes(300 + i)]; }));
    // Exceptions that go through functions of other parts
    function fail(kind, v) { if (kind === 1) throw new RangeError("range " + v); if (kind === 2) return null.x; if (kind === 3) throw v; return v; }
    function guard(kind, v) { try { return fail(kind, v); } catch (e) { return e instanceof Error ? e.name : "value " + e; } finally { guard.runs = (guard.runs || 0) + 1; } }
    show("errors", repeat(N, function (i) { return [guard(0, i), guard(1, i), guard(2, i), guard(3, i), guard.runs]; }));
    function endless(n) { return 1 + endless(n + 1); }
    show("too deep", guard2(function () { return endless(0); }));
    function guard2(f) { try { return f(); } catch (e) { return e.name; } }
    // A function that is replaced, generators, spread, and arguments
    var hook = add;
    function callHook(a, b) { return hook(a, b); }
    show("replaced", [repeat(N, function (i) { return callHook(i, 2); }), (hook = Math.max, callHook(3, 9)), (hook = function (a, b) { return a + "|" + b; }, callHook(1, 2))]);
    function* range(a, b) { for (var i = a; i < b; i++) yield square(i); }
    function count() { return arguments.length + (arguments.length ? arguments[0] : 0); }
    function rest(a, ...others) { return a + others.length; }
    show("others", repeat(50, function (i) { return [[...range(0, 5)], count(i, 2, 3), count(), rest(1, 2, 3), Math.max(...range(1, 4)), count.apply(null, [i, i])]; }));
    globalThis.result = out.join("\n");
    })();
    """#

private let partsExpected = #"""
    small: [400,"s399",399,399,300,469]
    results: [true,798,false,"t399"]
    numbers: [159201,399.02004962156974,0,144,false,9]
    deep: [true,true]
    classes: [798,"n799","LOUD799",1597,null,1,true]
    closures: [399,160000,[9,1,4],403]
    loops: [3488.25,62,118,"n2",45091]
    errors: [399,"RangeError","TypeError","value 399",1600]
    too deep: "RangeError"
    replaced: [401,9,"1|2"]
    others: [[0,1,4,9,16],52,0,3,9,51]
    """#

@Suite("AOT code in parts")
struct AOTPartsTests {
    /// The number of parts of the generated file for functions of this size: about 25.
    private static let partSize = 40_000

    private func run(_ bytecode: BytecodeModule, _ library: CompiledAOTLibrary?, nurseryBytes: Int = 2 * 1024 * 1024, gcStress: Bool = false, linked: Bool = false) throws -> String {
        let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.heap.gcStress = gcStress
        let loaded = linked
            ? try vm.loadMappedModule(bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "parts.js")
            : try vm.loadModule(bytecode, sourceURL: "parts.js")
        if let library {
            try vm.registerAOTModule(library.modulePointer, for: loaded)
            #expect(vm.aotFunctionCount(for: loaded) > 50)
        }
        _ = try vm.run(loaded)
        return vm.readString(vm.getGlobal("result")) ?? ""
    }

    @Test("functions of different parts call each other (UBSan, GC stress, linked)", arguments: [false, true])
    func calls(linked: Bool) throws {
        let bytecode = try JSCompiler.compile(partsScript, moduleName: "parts.js")
        let options = AOTEmitOptions(symbolPrefix: "parts_\(linked)", linked: linked)
        let emitted = try AOTEmitter.emitCModuleInParts(bytecode, options: options, partSize: Self.partSize)
        #expect(emitted.partCount > 10)
        let library = try ClangAOTDriver.compileAndLoad(bytecode, options: options, ubsan: true, partSize: Self.partSize)
        defer { withExtendedLifetime(library) {} }
        #expect(library.cSource == emitted.source)
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let result = try run(bytecode, library, nurseryBytes: nurseryBytes, gcStress: gcStress, linked: linked)
            let difference = textDifference(result, partsExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress): \(difference ?? "")")
        }
        #expect(try run(bytecode, nil) == partsExpected)
    }

    @Test("each function is in one part, and the file without a part number has all of them")
    func text() throws {
        let bytecode = try JSCompiler.compile(partsScript, moduleName: "parts.js")
        let whole = try AOTEmitter.emitCModuleInParts(bytecode)
        #expect(whole.partCount == 1 && !whole.source.contains("CH_AOT_IN_PART"))
        #expect(try AOTEmitter.emitCModule(bytecode) == whole.source)
        let split = try AOTEmitter.emitCModuleInParts(bytecode, partSize: Self.partSize)
        // Only the lines of the preprocessor and one comment are new.
        let lines = split.source.split(separator: "\n", omittingEmptySubsequences: false)
        let marks = lines.filter { $0.hasPrefix("#if CH_AOT_IN_PART(") }
        #expect(marks == (0..<split.partCount).map { "#if CH_AOT_IN_PART(\($0))" } + ["#if CH_AOT_IN_PART(0)"])
        func code(_ text: String) -> [Substring] {
            text.split(separator: "\n").filter { !$0.hasPrefix("#if CH_AOT_IN_PART(") && $0 != "#endif" && !$0.contains("-DCH_AOT_PART=") }
        }
        #expect(code(split.source) == code(whole.source))
    }

    @Test("a chain of tail calls through two parts does not use the stack")
    func tailCalls() throws {
        let bytecode = try JSCompiler.compile("""
            "use strict";
            function isEven(n) { return n === 0 ? true : isOdd(n - 1); }
            function isOdd(n) { return n === 0 ? false : isEven(n - 1); }
            isEven(1000);
            isEven(100001) + "|" + isOdd(100001);
            """, moduleName: "tail.js")
        let library = try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(symbolPrefix: "parts_tail"), ubsan: false, partSize: 1)
        defer { withExtendedLifetime(library) {} }
        #expect(library.cSource.contains("#if CH_AOT_IN_PART(2)"))
        let vm = JSVM()
        let loaded = try vm.loadModule(bytecode, sourceURL: "tail.js")
        try vm.registerAOTModule(library.modulePointer, for: loaded)
        #expect(vm.toDisplayString(try vm.run(loaded)) == "false|true")
    }

    @Test("an object file from parts has only the module as a public symbol, and its code runs")
    func staticObject() throws {
        let bytecode = try JSCompiler.compile(partsScript, moduleName: "parts.js")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chamois-parts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let object = directory.appendingPathComponent("parts.o")
        try ClangAOTDriver.emitStaticObject(bytecode, outputObjectPath: object.path, options: AOTEmitOptions(symbolPrefix: "parts_static"), partSize: Self.partSize)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["parts.c", "parts.h", "parts.o"])
        #if !os(Windows)
        func tool(_ arguments: [String]) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = arguments
            process.standardOutput = pipe
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "\(arguments)")
            return output
        }
        // The functions of the parts are not visible for other libraries: two modules with one prefix fail to link otherwise.
        let library = directory.appendingPathComponent("parts.\(ClangAOTDriver.sharedLibraryExtension)")
        _ = try tool([ProcessInfo.processInfo.environment["CHAMOIS_CLANG"] ?? "clang", "-shared", object.path, "-o", library.path, "-lm"])
        #if os(macOS)
        let names = try tool(["nm", "-gU", library.path])
        #else
        let names = try tool(["nm", "-D", "--defined-only", library.path])
        #endif
        #expect(names.contains("parts_static_module"))
        #expect(!names.contains("parts_static_fn_"))
        let loaded = try ClangAOTDriver.loadDylib(at: library, symbolPrefix: "parts_static")
        #expect(try run(bytecode, loaded) == partsExpected)
        #endif
    }

    @Test("an error of the compiler in a part is an error of the driver")
    func compilerError() throws {
        let bytecode = try JSCompiler.compile(partsScript, moduleName: "parts.js")
        #expect(throws: AOTDriverError.self) {
            _ = try ClangAOTDriver.compileAndLoad(
                bytecode, options: AOTEmitOptions(symbolPrefix: "parts_error"), includePath: "/no/such/directory", ubsan: false, partSize: Self.partSize)
        }
    }
}
