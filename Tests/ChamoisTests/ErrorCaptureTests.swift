import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// `Error.captureStackTrace` (LLP 0001, Error Stacks), and the errors of microtasks that reach the host. The expected
// string comes from Node.js.
private let captureStackScript = #"""
    const out = [];
    const known = new Set(["outer", "middle", "inner", "Problem", "Child", "make", "helper", "later", "method", "recurse"]);
    const names = (text) => text.split("\n").slice(1).map((l) => l.trim().split(" ").filter((w) => w !== "at" && w !== "new")[0].split(".").pop()).filter((n) => known.has(n)).join(">");
    const head = (text) => text.split("\n    at")[0];
    const show = (f) => { try { const r = f(); return typeof r === "string" ? r : JSON.stringify(r); } catch (e) { return e.name; } };
    let hide;
    function inner(o, f) { Error.captureStackTrace(o, f); return [head(o.stack), names(o.stack)].join(" "); }
    function middle(o, f) { const r = inner(o, f); return r; }
    function outer(o, f) { const r = middle(o, f); return r; }
    for (const [k, make] of Object.entries({ plain: () => ({}), named: () => ({ name: "N", message: "M" }), noName: () => ({ name: "", message: "M" }), noMessage: () => ({ name: "N", message: "" }), error: () => new TypeError("t"), array: () => [1], fn: () => function f() {}, nullProto: () => Object.create(null), inherited: () => Object.create({ message: "up" }), numbers: () => ({ name: 5, message: null }) })) {
      out.push(k + ": " + [undefined, inner, middle, outer, function other() {}, 5, null, Math.max].map((f) => show(() => outer(make(), f))).join(" | "));
    }
    class Problem extends Error { constructor(m) { super(m); this.name = "Problem"; Error.captureStackTrace(this, this.constructor); } }
    class Child extends Problem { constructor(m) { super(m); this.extra = 1; } }
    function make(C) { const e = new C("boom"); return e; }
    for (const C of [Problem, Child]) { const e = make(C); out.push([head(e.stack), names(e.stack), Object.keys(e), Object.prototype.hasOwnProperty.call(e, "stack"), e instanceof Problem].join(" ")); }
    { const o = {}; Error.captureStackTrace(o); const d = Object.getOwnPropertyDescriptor(o, "stack"); o.stack = 5; out.push([d.enumerable, d.configurable, o.stack, delete o.stack, "stack" in o].join()); }
    for (const v of [undefined, null, 1, "s", true, Symbol("s"), 1n]) out.push(show(() => Error.captureStackTrace(v)));
    out.push(show(() => Error.captureStackTrace(Object.freeze({}))));
    { const o = Object.defineProperty({}, "stack", { value: 1 }); out.push(show(() => Error.captureStackTrace(o)) + o.stack); }
    function recurse(n, f) { if (n) { const r = recurse(n - 1, f); return r; } const o = {}; Error.captureStackTrace(o, f); return names(o.stack); }
    // AOT code can run the inner calls without frames.
    out.push([...new Set(recurse(3).split(">"))].join());
    { const a = [1, 2, 3].map(function helper(x) { const o = {}; Error.captureStackTrace(o); return names(o.stack); }); out.push(a.join()); }
    { const o = { method() { const r = {}; Error.captureStackTrace(r); return names(r.stack); } }; out.push(o.method()); }
    { const d = Object.getOwnPropertyDescriptor(Error, "captureStackTrace"); out.push([d.writable, d.enumerable, d.configurable, d.value.name, d.value.length, "captureStackTrace" in TypeError, Object.hasOwn(TypeError, "captureStackTrace")].join()); }
    for (let i = 0; i < 300; i++) { const e = make(Child); if (names(e.stack) !== "make" || head(e.stack) !== "Error: boom" && head(e.stack) !== "Problem: boom") { out.push("wrong " + i + e.stack); break; } }
    out.join("\n")
    """#

private let captureStackExpected = #"""
    plain: Error inner>middle>outer | Error middle>outer | Error outer | Error  | Error  | Error inner>middle>outer | Error inner>middle>outer | Error 
    named: N: M inner>middle>outer | N: M middle>outer | N: M outer | N: M  | N: M  | N: M inner>middle>outer | N: M inner>middle>outer | N: M 
    noName: M inner>middle>outer | M middle>outer | M outer | M  | M  | M inner>middle>outer | M inner>middle>outer | M 
    noMessage: N inner>middle>outer | N middle>outer | N outer | N  | N  | N inner>middle>outer | N inner>middle>outer | N 
    error: TypeError: t inner>middle>outer | TypeError: t middle>outer | TypeError: t outer | TypeError: t  | TypeError: t  | TypeError: t inner>middle>outer | TypeError: t inner>middle>outer | TypeError: t 
    array: Error inner>middle>outer | Error middle>outer | Error outer | Error  | Error  | Error inner>middle>outer | Error inner>middle>outer | Error 
    fn: f inner>middle>outer | f middle>outer | f outer | f  | f  | f inner>middle>outer | f inner>middle>outer | f 
    nullProto: Error inner>middle>outer | Error middle>outer | Error outer | Error  | Error  | Error inner>middle>outer | Error inner>middle>outer | Error 
    inherited: Error: up inner>middle>outer | Error: up middle>outer | Error: up outer | Error: up  | Error: up  | Error: up inner>middle>outer | Error: up inner>middle>outer | Error: up 
    numbers: 5: null inner>middle>outer | 5: null middle>outer | 5: null outer | 5: null  | 5: null  | 5: null inner>middle>outer | 5: null inner>middle>outer | 5: null 
    Problem: boom make name true true
    Problem: boom make name,extra true true
    false,true,5,true,false
    TypeError
    TypeError
    TypeError
    TypeError
    TypeError
    TypeError
    TypeError
    TypeError
    TypeError1
    recurse
    helper,helper,helper
    method
    true,false,true,captureStackTrace,2,true,false
    """#

@Suite("Error Capture")
struct ErrorCaptureTests {
    @Test("Error.captureStackTrace matches Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func captureStackTrace(mode: String) throws {
        let bytecode = try JSCompiler.compile(captureStackScript, moduleName: "captureStack.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "captureStack.js")
                : try vm.loadModule(bytecode, sourceURL: "captureStack.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let result = vm.readString(try vm.run(loaded))
            let difference = textDifference(result, captureStackExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("the host gets the value that a microtask throws, and the other microtasks stay in the queue", arguments: [false, true])
    func microtaskErrors(fuel: Bool) throws {
        let vm = JSVM()
        if fuel { vm.setFuelBudget(1_000_000) }
        _ = try vm.evaluate("""
            var log = [];
            queueMicrotask(() => { log.push("a"); });
            queueMicrotask(() => { throw new RangeError("first"); });
            queueMicrotask(() => { log.push("b"); throw { code: 7 }; });
            Promise.resolve().then(() => { log.push("c"); });
            """)
        var thrown: [String] = []
        for _ in 0..<5 {
            do {
                if try vm.drainMicrotasks() { break }
            } catch VMError.jsException(let message) {
                let value = try #require(vm.peekPendingExceptionValue())
                try vm.setGlobal("thrown", value)
                thrown.append(message)
                _ = try vm.evaluate("log.push(thrown instanceof RangeError ? thrown.message : thrown.code)")
            }
        }
        #expect(thrown.count == 2)
        #expect(vm.readString(try vm.evaluate("log.join()")) == "a,first,b,7,c")
    }
}
