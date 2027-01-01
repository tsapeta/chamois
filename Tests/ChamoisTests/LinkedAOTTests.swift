@testable import Chamois
@testable import ChamoisAOT
@testable import ChamoisCore
@testable import ChamoisVM
import CChamoisABI
import Foundation
import Testing

// Each line of the output starts with the name of its part, so that an update can replace single lines.
private let linkedScript = #"""
    (function () {
    const out = [];
    const show = (...values) => out.push(values.map((v) => typeof v === "object" || typeof v === "string" ? JSON.stringify(v) : String(v)).join(" "));
    const repeat = (n, f) => { let last; for (let i = 0; i < n; i++) last = f(i); return last; };

    // Small functions that native code puts into their callers.
    const twice = (x) => x * 2;
    const tag = (s) => "<" + s + ">";
    const same = (x) => x;
    const first = (list) => list[0];
    function twiceSum(list) { let sum = 0; for (let i = 0; i < list.length; i++) sum += twice(list[i]); return sum; }
    show("inlined", repeat(300, (i) => twice(i) + twice(same(i))), repeat(300, (i) => tag("t" + i)), repeat(300, () => twiceSum([1, 2.5, 3])), first([7]));

    // Numbers without boxes, and recursion.
    function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
    function gcd(a, b) { return b === 0 ? a : gcd(b, a % b); }
    const mix = (n) => { let h = 7; for (let i = 0; i < n; i++) h = (h * 31 + i) | 0; return h; };
    show("numbers", fib(14), gcd(1071, 462), mix(1000), fib("4"), gcd(12.5, 5));

    // Closures: captured variables, a closure that is its own variable, and closures made in loops.
    function counter(start) { let n = start; return { up: (by) => (n += by), get: () => n, reset() { n = start; } }; }
    function self() { const f = (n) => n === 0 ? typeof f : f(n - 1); return f; }
    function nested(a) { const list = [a]; return () => () => [a, list.length, typeof nested, typeof self]; }
    const made = (n) => { const l = []; for (let i = 0; i < n; i++) l.push({ i, f: () => i + n }); return l; };
    const c = counter(5); c.up(2); c.up(3);
    show("closures", c.get(), (c.reset(), c.get()), self()(3), nested(4)()(), made(40)[39].f(), made(40).map((o) => o.f()).join());

    // Classes, getters, methods, and constructors.
    class Shape { constructor(name) { this.name = name; } get label() { return tag(this.name); } area() { return 0; } toString() { return this.label + this.area(); } static of(...a) { return new this(...a); } }
    class Square extends Shape { #side; constructor(side) { super("square"); this.#side = side; } area() { return this.#side * this.#side; } get label() { return super.label + "!"; } }
    function Vec(x, y) { this.x = x; this.y = y; }
    Vec.prototype.plus = function (o) { return new Vec(this.x + o.x, this.y + o.y); };
    show("classes", repeat(300, (i) => String(new Square(i))), String(Shape.of("s")), repeat(300, () => new Vec(1, 2).plus(new Vec(3, 4))), Square.of(3) instanceof Shape);

    // Names, strings, literals, and switches use the tables of the module.
    function kind(s) { switch (s) { case "alpha": return "first"; case "beta": return 2; case "gamma": return null; case "delta": return [4]; case "epsilon": return { e: 5 }; default: return "none"; } }
    const literal = (i) => ({ id: i, tags: ["x", 1, null, true], more: { "a b": 1.5, list: [0.5, 1.5, 2.5] }, "ż": "ó" });
    show("tables", ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", 1].map(kind), repeat(50, literal), literal(1).tags === literal(1).tags, `${kind("alpha")}-${typeof missing}`);

    // Result objects, spread, patterns, and default values.
    const check = (v) => v > 2 ? { ok: true, value: v } : { ok: false, value: null };
    const sumOk = (list) => { let s = 0; for (const v of list) { const r = check(v); if (r.ok) s += r.value; } return s; };
    const join = (a, b = a + 1, ...rest) => [a, b, ...rest].join("/");
    const swap = ([a, b], { c, ...d }) => ({ b, a, c, ...d });
    show("objects", repeat(300, () => sumOk([1, 2, 3, 4.5])), join(1), join(1, 2, ...[3, 4]), swap([1, 2], { c: 3, e: 4, f: 5 }));

    // Exceptions, generators, and strings that grow.
    function thrower(n) { if (n === 0) throw new RangeError("end"); try { thrower(n - 1); } finally { out.length; } }
    function* walk(n) { for (let i = 0; i < n; i++) { const got = yield i * 2; if (got) return "got " + got; } return "all"; }
    const build = (n) => { let s = ""; for (let i = 0; i < n; i++) s += i % 10; return s.length + s.slice(-3); };
    let trace = ""; try { thrower(3); } catch (e) { trace = e.name + e.message + e.stack.split("\n").filter((l) => l.includes("thrower")).length; }
    const it = walk(5);
    show("control", trace, [...walk(4)].join(), it.next().value, it.next("x").value, build(500), twiceSum.name, thrower.length);

    // Functions with equal code: each one is a different function with its own properties.
    const equal = [(a) => a + 0.125, (a) => a + 0.125, (a) => a + 0.125]; equal[1].mark = "second";
    show("equal", equal.map((f, i) => f(i)).join(), equal.map((f) => String(f.mark)).join(), new Set(equal).size);
    return out.join("\n");
    })()
    """#

// From Node.js.
private let linkedExpected = #"""
    "inlined" 1196 "<t299>" 13 7
    "numbers" 377 21 1855627003 3 2.5
    "closures" 10 5 "function" [4,1,"function","function"] 79 "40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79"
    "classes" "<square>!89401" "<s>0" {"x":4,"y":6} true
    "tables" ["first",2,null,[4],{"e":5},"none","none"] {"id":49,"tags":["x",1,null,true],"more":{"a b":1.5,"list":[0.5,1.5,2.5]},"ż":"ó"} false "first-undefined"
    "objects" 7.5 "1/2" "1/2/3/4" {"b":2,"a":1,"c":3,"e":4,"f":5}
    "control" "RangeErrorend4" "0,2,4,6" 0 "got x" "500789" "twiceSum" 1
    "equal" "0.125,1.125,2.125" "undefined,second,undefined" 3
    """#

/// A new version of `linkedScript`, as from an over-the-air update.
private struct Update: CustomTestStringConvertible {
    let name: String
    let edits: [(old: String, new: String)]
    /// The number of functions that are new or have different code, so that they get no native code.
    let interpreted: Int
    /// The lines of the output that are not in `linkedExpected`. From Node.js.
    let output: [String]

    init(_ name: String, edits: [(String, String)], interpreted: Int, output: [String]) {
        self.name = name
        self.edits = edits
        self.interpreted = interpreted
        self.output = output
    }

    var testDescription: String { name }

    var script: String {
        edits.reduce(linkedScript) { $0.replacingOccurrences(of: $1.old, with: $1.new) }
    }

    var expected: String {
        func part(_ line: String) -> String { String(line.prefix { $0 != " " }) }
        var lines = linkedExpected.split(separator: "\n").map(String.init)
        for line in output {
            if let i = lines.firstIndex(where: { part($0) == part(line) }) {
                lines[i] = line
            } else {
                lines.insert(line, at: lines.firstIndex { part($0) == "\"control\"" }!)
            }
        }
        return lines.joined(separator: "\n")
    }

    static let all = [
        Update(
            "the text of a function that others inline",
            edits: [
                (#""<" + s + ">""#,
                 #""[" + s + "]""#),
            ],
            interpreted: 1,
            output: [
                #""inlined" 1196 "[t299]" 13 7"#,
                #""classes" "[square]!89401" "[s]0" {"x":4,"y":6} true"#,
            ]
        ),
        Update(
            "the code of a function that others inline",
            edits: [
                (#"const twice = (x) => x * 2;"#,
                 #"const twice = (x) => x * 3;"#),
            ],
            interpreted: 1,
            output: [
                #""inlined" 1794 "<t299>" 19.5 7"#,
            ]
        ),
        Update(
            "new functions, names, and strings first",
            edits: [
                (#"const out = [];"#,
                 #"""
            const out = []; const plus = (q) => q + "new text"; function extra(z) { return [z, "more", { zeta: z }]; }
            queueMicrotask(() => {}); const early = [extra(1), plus(2), plus.name];
            """#),
            ],
            interpreted: 4,
            output: [
            ]
        ),
        Update(
            "functions removed",
            edits: [
                (#"show("numbers", fib(14), gcd(1071, 462), mix(1000), fib("4"), gcd(12.5, 5));"#,
                 #"show("numbers", mix(1000));"#),
                (#"""
            function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
            function gcd(a, b) { return b === 0 ? a : gcd(b, a % b); }
            
            """#,
                 #""#),
            ],
            interpreted: 1,
            output: [
                #""numbers" 1855627003"#,
            ]
        ),
        Update(
            "a new captured variable",
            edits: [
                (#"typeof nested, typeof self]"#,
                 #"typeof nested, typeof self, typeof made]"#),
            ],
            interpreted: 4,
            output: [
                #""closures" 10 5 "function" [4,1,"function","function","function"] 79 "40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79""#,
            ]
        ),
        Update(
            "a different order",
            edits: [
                (#"""
            const twice = (x) => x * 2;
            const tag = (s) => "<" + s + ">";
            const same = (x) => x;
            """#,
                 #"""
            const same = (x) => x;
            const tag = (s) => "<" + s + ">";
            const twice = (x) => x * 2;
            """#),
            ],
            interpreted: 1,
            output: [
            ]
        ),
        Update(
            "one more function with equal code",
            edits: [
                (#"const equal = ["#,
                 #"const before = (a) => a + 0.125; before.mark = before(9); const equal = [before, "#),
            ],
            interpreted: 2,
            output: [
                #""equal" "0.125,1.125,2.125,3.125" "9.125,second,undefined,undefined" 4"#,
            ]
        ),
        Update(
            "a new parameter",
            edits: [
                (#"function gcd(a, b)"#,
                 #"function gcd(a, b, unused)"#),
            ],
            interpreted: 2,
            output: [
            ]
        ),
        Update(
            "a call of a function that did not run before",
            edits: [
                (#"const it = walk(5);"#,
                 #"""
            const it = walk(5); class Late extends Square { area() { return super.area() + 1; } }
            show("late", String(new Late(4)), made(3).map((o) => o.f()), [kind].map((f) => f("delta")));
            """#),
            ],
            interpreted: 5,
            output: [
                #""late" "<square>!17" [3,4,5] [[4]]"#,
            ]
        ),
    ]
}

private let nurseries = [(2 * 1024 * 1024, false), (4096, false), (32_768, true)]

nonisolated(unsafe) private var closureCalls = 0
nonisolated(unsafe) private var swiftCallNative: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UInt64, UInt64, UnsafePointer<UInt64>?, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)!

@Suite("Linked AOT Code")
struct LinkedAOTTests {
    /// The library for `linkedScript`, which all tests of the updates share.
    private static let library = Result { try compile(JSCompiler.compile(linkedScript, moduleName: "linked.js")) }

    private static func compile(_ module: BytecodeModule, mask: [Bool]? = nil) throws -> CompiledAOTLibrary {
        try ClangAOTDriver.compileAndLoad(module, options: AOTEmitOptions(compileMask: mask, linked: true), ubsan: true)
    }

    private func image(_ module: BytecodeModule) throws -> MappedBytecodeImage {
        try module.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
    }

    private func makeVM(_ nurseryBytes: Int = 2 * 1024 * 1024, gcStress: Bool = false, trustsBytecode: Bool = false) -> JSVM {
        let vm = JSVM(
            nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024,
            configuration: JSVMConfiguration(skipBytecodeChecksum: trustsBytecode)
        )
        vm.heap.gcStress = gcStress
        return vm
    }

    @Test("native code of an old version runs in a new version of a script", arguments: Update.all)
    fileprivate func updatedScript(update: Update) throws {
        for edit in update.edits { #expect(linkedScript.components(separatedBy: edit.old).count == 2) }
        let library = try Self.library.get()
        let module = try JSCompiler.compile(update.script, moduleName: "linked.js")
        for (nurseryBytes, gcStress) in nurseries {
            for trustsBytecode in [false, true] {
                let vm = makeVM(nurseryBytes, gcStress: gcStress, trustsBytecode: trustsBytecode)
                let loaded = try vm.loadMappedModule(image(module), sourceURL: "linked.js")
                try vm.registerAOTModule(library.modulePointer, for: loaded)
                #expect(vm.aotFunctionCount(for: loaded) == module.functions.count - update.interpreted)
                let difference = textDifference(vm.readString(try vm.run(loaded)), update.expected)
                #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress), trusted: \(trustsBytecode)")
            }
        }
        withExtendedLifetime(library) {}
    }

    @Test("a selection of functions with native code gives the same results", arguments: 0..<6)
    func selectedFunctions(seed: Int) throws {
        let module = try JSCompiler.compile(linkedScript, moduleName: "linked.js")
        var state = UInt32(seed + 1) &* 2_654_435_769
        let mask = module.functions.map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (state >> 16) % 8 < seed + 1
        }
        let library = try Self.compile(module, mask: mask)
        // The same module, and a version in which each table and function has a different index.
        for (update, interpreted) in [(nil, 0), (Update.all[2], nil)] as [(Update?, Int?)] {
            let other = try JSCompiler.compile(update?.script ?? linkedScript, moduleName: "linked.js")
            for (nurseryBytes, gcStress) in nurseries {
                let vm = makeVM(nurseryBytes, gcStress: gcStress)
                let loaded = try vm.loadMappedModule(image(other), sourceURL: "linked.js")
                try vm.registerAOTModule(library.modulePointer, for: loaded)
                let selected = mask.count { $0 }
                if interpreted != nil {
                    #expect(vm.aotFunctionCount(for: loaded) == selected)
                } else {
                    #expect((selected - 1...selected).contains(vm.aotFunctionCount(for: loaded)))
                }
                let difference = textDifference(vm.readString(try vm.run(loaded)), linkedExpected)
                #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress), update: \(update?.name ?? "none")")
            }
        }
        withExtendedLifetime(library) {}
    }

    /// The code compares function ids with constants. The id of a function without native code could be the
    /// id of a different function of the VM.
    @Test("generated code has only the ids and indexes of its own image", arguments: 0..<9)
    func generatedConstants(share: Int) throws {
        let module = try JSCompiler.compile(linkedScript, moduleName: "linked.js")
        let mask = module.functions.indices.map { $0 * 5 % 8 < share }
        let link = try LinkedModule(module, compiled: mask)
        #expect(link.compiledCount == mask.count { $0 })
        let code = try AOTEmitter.emitCModule(module, options: AOTEmitOptions(compileMask: mask, linked: true))
        func check(_ pattern: String, below limit: Int) throws {
            let regex = try NSRegularExpression(pattern: pattern)
            for match in regex.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                let value = Int(code[Range(match.range(at: 1), in: code)!])!
                #expect(value < limit, "\(code[Range(match.range, in: code)!])")
            }
        }
        try check(#"(?:\b_?(?:base|baseFn|sBase|ubBase|fnBase|curFnId)|_localId|_cLocal|_wLocal) (?:\+|-|==|!=) (\d+)u"#, below: max(link.compiledCount, 1))
        try check(#"strPool\[(\d+)u?\]"#, below: link.stringCount)
        // The ids of closures come from the module that runs.
        #expect(!code.contains(try Regex(#"_gfn = \(_curFnId"#)))
    }

    @Test("names and source text come from the module that runs")
    func descriptions() throws {
        let old = """
            (() => {
                const list = [], fail = (n) => { if (n > 0) return 1 + fail(n - 1); throw new Error("failed"); };
                const native = (n) => fail(n) + 1;
                try { native(2); } catch (e) { list.push(e.stack); }
                list.push(fail.name, native.name, native.length, String(fail), String(native));
                return list.join("|");
            })()
            """
        // The functions have new names and different source text, and the same code.
        let new = "// A new first line.\n\n" + old.replacingOccurrences(of: "native", with: "renamed").replacingOccurrences(of: "fail(", with: "fail ( ")
        let library = try Self.compile(JSCompiler.compile(old, moduleName: "old.js"))
        let module = try JSCompiler.compile(new, moduleName: "new.js")
        let interpreter = makeVM()
        // Stack traces have no positions for native code.
        let expected = try #require(interpreter.readString(try interpreter.run(interpreter.loadModule(module, sourceURL: "new.js"))))
            .replacing(try Regex(#":\d+:\d+"#), with: "")
        #expect(expected.contains("at renamed (new.js)"))
        let vm = makeVM()
        let loaded = try vm.loadMappedModule(image(module), sourceURL: "new.js")
        try vm.registerAOTModule(library.modulePointer, for: loaded)
        #expect(vm.aotFunctionCount(for: loaded) == module.functions.count)
        #expect(textDifference(vm.readString(try vm.run(loaded)), expected) == nil)
        withExtendedLifetime(library) {}
    }

    @Test("rollback, forks, checkpoints, and snapshots keep linked native code correct")
    func checkpoints() throws {
        let library = try Self.library.get()
        let update = Update.all[2]
        let module = try JSCompiler.compile(linkedScript, moduleName: "linked.js")
        let updated = try JSCompiler.compile(update.script, moduleName: "linked.js")
        let kept = try JSCompiler.compile("""
            const names = ["first text", "second text"]; names.push("third text");
            globalThis.other = (o) => o.unused + "other text" + names.length;
            globalThis.make = (k) => { const l = []; for (let i = 0; i < 9; i++) l.push({ i, f: () => i * k + 0.5 }); return l; };
            globalThis.kept = make(3); globalThis.use = (l) => l.map((o) => o.f()).join() + "kept text" + names[1];
            use(kept);
            """, moduleName: "kept.js")
        // Only `make`, `use`, and the closures in them, so that their strings and names have different indexes.
        let keptLibrary = try Self.compile(kept, mask: kept.functions.indices.map { $0 > 1 })
        let keptResult = "0.5,3.5,6.5,9.5,12.5,15.5,18.5,21.5,24.5kept textsecond text"
        func run(_ module: BytecodeModule, _ library: CompiledAOTLibrary, on vm: JSVM) throws -> String? {
            let loaded = try vm.loadMappedModule(image(module), sourceURL: "linked.js")
            try vm.registerAOTModule(library.modulePointer, for: loaded)
            #expect(vm.aotFunctionCount(for: loaded) > 0)
            return vm.readString(try vm.run(loaded))
        }
        func useKept(on vm: JSVM) throws -> String? { vm.readString(try vm.evaluate("use(kept) + use(make(3)) === use(kept).repeat(2) ? use(make(3)) : 'different'")) }

        for (nurseryBytes, gcStress) in nurseries {
            let vm = makeVM(nurseryBytes, gcStress: gcStress)
            let empty = try vm.checkpoint()
            #expect(try run(kept, keptLibrary, on: vm) == keptResult)
            let checkpoint = try vm.checkpoint()
            for round in 0..<3 {
                #expect(textDifference(try run(module, library, on: vm), linkedExpected) == nil)
                #expect(textDifference(try run(updated, library, on: vm), update.expected) == nil)
                #expect(try useKept(on: vm) == keptResult)
                let fork = try vm.fork()
                try vm.rollback(to: round == 1 ? empty : checkpoint)
                if round == 1 { #expect(try run(kept, keptLibrary, on: vm) == keptResult) }
                #expect(try useKept(on: vm) == keptResult)
                #expect(try useKept(on: fork) == keptResult)
                #expect(textDifference(try run(module, library, on: fork), linkedExpected) == nil)
            }
            #expect(textDifference(try run(updated, library, on: vm), update.expected) == nil)
            guard !gcStress else { continue }
            let restored = try JSVM(snapshotData: vm.serializeSnapshot())
            #expect(try useKept(on: restored) == keptResult)
            #expect(textDifference(try run(module, library, on: restored), linkedExpected) == nil)
        }
        withExtendedLifetime((library, keptLibrary)) {}
    }

    @Test("a static AOT module attaches to a new version of its bundle")
    func staticRegistry() throws {
        // Other tests of this process also load modules, so each function here has code that no other test has.
        let old = """
            const area = (r) => r * r * 3.140625 + 0.0009765625;
            const text = (s) => "static-registry-" + s;
            const list = []; for (let i = 0; i < 40; i++) list.push(area(i));
            text(list[39]) + text("a");
            """
        let new = old.replacingOccurrences(of: "text(\"a\")", with: "text(\"b\") + [\"static-registry\", 1].length")
        let oldModule = try JSCompiler.compile(old, moduleName: "bundle.js"), newModule = try JSCompiler.compile(new, moduleName: "bundle.js")
        let library = try Self.compile(oldModule)
        // The process keeps the library, because VMs of other tests could get its code.
        _ = Unmanaged.passRetained(library)
        JSVM.registerStaticAOTModule(library.modulePointer)
        defer { JSVM.unregisterStaticAOTModule(library.modulePointer) }
        #expect(JSVM.findStaticAOTModule(contentHash: oldModule.contentHash, functionCount: oldModule.functions.count) != nil)
        #expect(JSVM.findStaticAOTModule(contentHash: newModule.contentHash, functionCount: newModule.functions.count) == nil)

        for (module, expected, count) in [(oldModule, "static-registry-4776.8916015625static-registry-a", 3),
                                          (newModule, "static-registry-4776.8916015625static-registry-b2", 2)] {
            let vm = makeVM()
            let mapped = try vm.loadMappedModule(image(module), sourceURL: "bundle.js")
            #expect(vm.aotFunctionCount(for: mapped) == count)
            #expect(vm.readString(try vm.run(mapped)) == expected)
            // Linked code needs a .chbc file. An in-memory module runs in the interpreter.
            let other = makeVM()
            let loaded = try other.loadModule(module, sourceURL: "bundle.js")
            #expect(other.aotFunctionCount(for: loaded) == 0)
            #expect(other.readString(try other.run(loaded)) == expected)
        }
    }

    @Test("a VM has the table of C functions for compiled code only when it has such code")
    func helperTable() throws {
        let module = try JSCompiler.compile("""
            const sum = (n) => { let s = 0; for (let i = 0; i < n; i++) s += i; return s; };
            globalThis.use = (n) => [sum(n), new Map([[n, String(n)]]).get(n)].join(); use(10);
            """, moduleName: "bundle.js")
        let library = try Self.compile(module), image = try self.image(module)
        for gcStress in [false, true] {
            func plainVM() -> JSVM { makeVM(gcStress ? 32_768 : 2 * 1024 * 1024, gcStress: gcStress) }
            func hasTable(_ vm: JSVM) -> Bool { vm.statePtr.pointee.aotHelpers != nil }
            func use(_ vm: JSVM) throws -> String? { vm.readString(try vm.evaluate("use(20)")) }
            let interpreted = plainVM()
            #expect(interpreted.readString(try interpreted.run(interpreted.loadMappedModule(image, sourceURL: "bundle.js"))) == "45,10")
            #expect(try use(interpreted.fork()) == "190,20")
            #expect(!hasTable(interpreted))

            let vm = plainVM(), empty = try vm.checkpoint()
            let loaded = try vm.loadMappedModule(image, sourceURL: "bundle.js")
            try vm.registerAOTModule(library.modulePointer, for: loaded)
            #expect(hasTable(vm))
            #expect(vm.readString(try vm.run(loaded)) == "45,10")
            let fork = try vm.fork(), checkpoint = try vm.checkpoint()
            #expect(hasTable(fork) && fork.aotFunctionCount(for: loaded) == 3)
            #expect(try use(fork) == "190,20")
            try vm.rollback(to: empty)
            try vm.rollback(to: checkpoint)
            #expect(try use(vm) == "190,20")
            guard !gcStress else { continue }
            let restored = try JSVM(snapshotData: interpreted.serializeSnapshot())
            #expect(try use(restored) == "190,20")
            #expect(!hasTable(restored))
        }

        let jit = makeVM()
        jit.jitEnabled = true
        #expect((jit.statePtr.pointee.aotHelpers != nil) == jit.jitEnabled)
        withExtendedLifetime(library) {}
    }

    @Test("a file without function hashes gets only the native code of exactly this module")
    func withoutFunctionHashes() throws {
        let old = "const f = (x) => x * 3 + 1, g = (x) => [f(x), f(x + 1)]; JSON.stringify(g(4));"
        let oldModule = try JSCompiler.compile(old, moduleName: "bundle.js")
        let newModule = try JSCompiler.compile(old + " JSON.stringify(g(5));", moduleName: "bundle.js")
        let library = try Self.compile(oldModule)
        for (module, hasHashes, expected, count) in [(oldModule, true, "[13,16]", 3), (oldModule, false, "[13,16]", 3),
                                                     (newModule, true, "[16,19]", 2), (newModule, false, "[16,19]", 0)] {
            for gcStress in [false, true] {
                let bytes = hasHashes ? module.serialized() : module.serialized(functionHashes: [])
                let vm = makeVM(gcStress ? 32_768 : 2 * 1024 * 1024, gcStress: gcStress)
                let loaded = try vm.loadMappedModule(bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0) }, sourceURL: "bundle.js")
                try vm.registerAOTModule(library.modulePointer, for: loaded)
                #expect(vm.aotFunctionCount(for: loaded) == count, "hashes: \(hasHashes)")
                #expect(vm.readString(try vm.run(loaded)) == expected)
            }
        }
        withExtendedLifetime(library) {}
    }

    @Test("functions that ran before keep their entries, and an in-memory module gives an error")
    func attachment() throws {
        let module = try JSCompiler.compile("""
            globalThis.a = (x) => x + 1; globalThis.b = (x) => a(x) * 2; globalThis.c = (x) => [a(x), b(x)];
            a(1);
            """, moduleName: "attach.js")
        let library = try Self.compile(module)
        let vm = makeVM()
        let loaded = try vm.loadMappedModule(image(module), sourceURL: "attach.js")
        #expect(try vm.run(loaded).asNumber == 2)
        // The main function and `a` ran.
        try vm.registerAOTModule(library.modulePointer, for: loaded)
        #expect(vm.aotFunctionCount(for: loaded) == 2)
        #expect(vm.readString(try vm.evaluate("JSON.stringify([c(4), b(5), a(6)])")) == "[[5,10],12,7]")
        // A second attachment has no functions left.
        try vm.registerAOTModule(library.modulePointer, for: loaded)
        #expect(vm.aotFunctionCount(for: loaded) == 2)
        #expect(vm.readString(try vm.evaluate("JSON.stringify([c(4), b(5), a(6)])")) == "[[5,10],12,7]")

        #expect(throws: VMError.self) {
            try vm.registerAOTModule(library.modulePointer, for: vm.loadModule(module, sourceURL: "attach.js"))
        }
        // No function of this module has native code in the library. That is not an error.
        let other = try JSCompiler.compile("const q = (x) => x - 77; q(80);", moduleName: "other.js")
        let otherLoaded = try vm.loadMappedModule(image(other), sourceURL: "other.js")
        try vm.registerAOTModule(library.modulePointer, for: otherLoaded)
        #expect(vm.aotFunctionCount(for: otherLoaded) == 0)
        #expect(try vm.run(otherLoaded).asNumber == 3)
        withExtendedLifetime(library) {}
    }

    @Test("native code calls functions that did not run before without Swift")
    func callsOfColdFunctions() throws {
        let module = try JSCompiler.compile(#"""
            const log = [];
            const add = (a, b) => a + b, first = function (a) { return a + arguments.length; }, rest = (...r) => r.length;
            const self = { v: 7, get(x) { return this.v + x; } }, fails = (x) => { throw new RangeError("no " + x); };
            const late = (x) => { const o = { x }; return [o, x].length + o.x; };
            class K { constructor(x) { this.x = x; } }
            function run(i, f, ...more) {
              let r = add(i, 1) + first(i, 2, 3, 4, 5, 6, 7, 8) + rest(i, i, i) + self.get(i) + late(i);
              if (f) r += f(i, ...more) + f(i);
              try { fails(i); } catch (e) { r += e.message; }
              try { K(i); } catch (e) { r += e.name; }
              return r;
            }
            for (let i = 0; i < 7; i++) log.push(run(i, i % 2 ? (a, b, c) => a + (b ?? 1) + (c ?? 2) : undefined, i, i));
            log.join("|");
            """#, moduleName: "cold.js")
        let mask = module.functions.map { $0.name == "run" || $0.isTopLevel }
        let library = try Self.compile(module, mask: mask)
        defer { withExtendedLifetime(library) {} }
        for (nurseryBytes, gcStress) in nurseries {
            for trustsBytecode in [false, true] {
                let vm = makeVM(nurseryBytes, gcStress: gcStress, trustsBytecode: trustsBytecode)
                let loaded = try vm.loadMappedModule(image(module), sourceURL: "cold.js")
                try vm.registerAOTModule(library.modulePointer, for: loaded)
                #expect(vm.aotFunctionCount(for: loaded) == 2)
                closureCalls = 0
                swiftCallNative = vm.statePtr.pointee.ops.callNative
                vm.statePtr.pointee.ops.callNative = { state, callee, this, args, count, out in
                    closureCalls += JSValue(raw: callee).isClosure ? 1 : 0
                    return swiftCallNative(state, callee, this, args, count, out)
                }
                #expect(vm.readString(try vm.run(loaded)) == "21no 0TypeError|32no 1TypeError|29no 2TypeError|48no 3TypeError|37no 4TypeError|64no 5TypeError|45no 6TypeError")
                // Only the 7 calls of a class without `new` need Swift, for the error.
                #expect(closureCalls == 7)
            }
        }
    }

    @Test("a profile selects functions by their positions, and by name for a different version of the script")
    func profileSelection() throws {
        let cold = (0..<200).map { "a[\($0)]=()=>\($0);" }.joined()
        let script = "const a=[];\(cold)a.hot=(n)=>{let s=0;for(let i=0;i<n;i++)s+=i;return s};function t(n){return a.hot(n)}function u(){return t(9)}u();"
        let module = try JSCompiler.compile(script, moduleName: "app.js")
        let hot = try #require(module.functions.firstIndex { $0.formalLength == 1 && $0.name != "t" })
        let caller = try #require(module.functions.firstIndex { $0.name == "t" })
        func frame(_ i: Int, url: String = "https://host/app.js", shift: Int = 0) throws -> CPUProfileCallFrame {
            let position = try #require(module.functions[i].positions.withUnsafeBytes { SourcePositionTable.first($0) })
            let name = module.functions[i].name
            return CPUProfileCallFrame(
                functionName: name.isEmpty ? "(anonymous)" : name, scriptId: "1", url: url,
                lineNumber: position.line - 1, columnNumber: position.column - 1 + shift
            )
        }
        func selected(shift: Int = 0, url: String = "https://host/app.js", module: BytecodeModule) throws -> Set<Int> {
            let root = CPUProfileCallFrame(functionName: "(root)", scriptId: "0", url: "", lineNumber: -1, columnNumber: -1)
            let profile = try CPUProfile(nodes: [
                CPUProfileNode(id: 1, callFrame: root, hitCount: 0, children: [2, 4]),
                CPUProfileNode(id: 2, callFrame: frame(caller, url: url, shift: shift), hitCount: 1, children: [3]),
                CPUProfileNode(id: 3, callFrame: frame(hot, url: url, shift: shift), hitCount: 98, children: []),
                CPUProfileNode(id: 4, callFrame: frame(hot, url: "other.js", shift: shift), hitCount: 1, children: []),
            ], startTime: 0, endTime: 1, samples: [], timeDeltas: [])
            let mask = profile.buildPGOCompileMask(for: module, sourceURL: "/build/app.js")
            #expect(mask.count == module.functions.count)
            return Set(mask.indices.filter { mask[$0] })
        }
        #expect(try selected(module: module) == [hot, caller])
        // Positions of a different version: 201 functions without a name share the hits of one of them.
        #expect(try selected(shift: 50, module: module) == [caller])
        // The frames of a different script do not count as positions of this one.
        #expect(try selected(url: "https://host/lib.js", module: module) == [caller])
    }
}
