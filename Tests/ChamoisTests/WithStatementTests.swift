import CChamoisABI
import Chamois
import Testing

// Writes of names inside `with` blocks: patterns, heads of loops, and declarations with `var`. The object of
// the `with` statement comes first, then the variables around it. The expected string comes from Node.js.
private let withStatementScript = #"""
    (function () {
    const out = [];
    const t = (n, f) => { let r; try { r = JSON.stringify(f()); } catch (e) { r = e.name; } out.push(n + " " + r); };
    t("swap", () => { const o = { a: 1, i: 4 }; with (o) { [a, i] = [i, a]; } return o; });
    t("swap fn", () => { const o = { a: 1, i: 4 }; with (o) (function () { [a, i] = [i, a]; })(); return o; });
    t("arr", () => { const o = { a: 1, i: 4 }; with (o) { [a, i] = [7, 8]; } return o; });
    t("arr list", () => { const o = { a: 1, i: 4 }, l = [7, 8]; with (o) { [a, i] = l; } return o; });
    t("obj", () => { const o = { a: 1, i: 4 }; with (o) { ({ a, x: i } = { a: 7, x: 8 }); } return o; });
    t("locals", () => { let a = 0, i = 0; const o = { a: 1, i: 4 }; with (o) { [a, i] = [i, a]; } return [o, a, i]; });
    t("locals 2", () => { let a = 0, i = 0; const o = { a: 1 }; with (o) { [a, i] = [i, a]; } return [o, a, i]; });
    t("for", () => { let a = 0; const o = { a: 1 }; with (o) { for ([a] of [[1], [2]]); } return [o, a]; });
    t("for 2", () => { let a = 0; const o = { a: 1 }; with (o) { for (a of [3, 4]); } return [o, a]; });
    t("var", () => { const o = { a: 1 }; with (o) { var a = 5; } return [o, a]; });
    t("var pat", () => { const o = { a: 1 }; with (o) { var [a] = [5]; } return [o, a]; });
    t("var obj pat", () => { const o = { a: 1 }; with (o) { var { a } = { a: 5 }; } return [o, a]; });
    t("var for", () => { const o = { a: 1 }; with (o) { for (var a of [5]); } return [o, a]; });
    t("var for pat", () => { const o = { a: 1 }; with (o) { for (var [a] of [[5]]); } return [o, a]; });
    t("default", () => { const o = { a: 1, d: 3 }; with (o) { [a = d] = []; } return [o]; });
    t("rest", () => { const o = { a: 1, d: 3 }; with (o) { [a, ...d] = [5, 6, 7]; } return [o]; });
    t("eval", () => { let a = 1, i = 2; (() => { eval("var a = 5"); [a, i] = [i, a]; })(); return [a, i]; });
    t("eval 2", () => { let a = 1, i = 2, r; (() => { eval("var a = 5"); [a, i] = [i, a]; r = a; })(); return [a, i, r]; });
    t("eval 3", () => { let i = 2, r; (() => { eval("var a = 5"); [a, i] = [i, a]; r = a; })(); return [i, r]; });
    t("block fn", () => { const o = { f: 1 }; with (o) { { function f() {} } } return [o.f, typeof f]; });
    t("nested with", () => { const o = { a: 1 }, p = { b: 2 }; let c = 0; with (o) with (p) { [a, b, c] = [7, 8, 9]; } return [o, p, c]; });
    t("let in with", () => { const o = { a: 1 }; let r; with (o) { let a = 3; [a] = [4]; for (let a of [6]) r = a; for (const [a] of [[6]]) r += a; r += a; } return [o, r]; });
    t("in", () => { const o = { a: 1 }; with (o) { for (a in { x: 1, y: 2 }); } return o; });
    t("var in", () => { const o = { a: 1 }; with (o) { for (var a in { x: 1, y: 2 }); } return [o, a]; });
    t("setter", () => { const log = []; const o = { set a(v) { log.push(v); } }; with (o) { [a, a] = [1, 2]; ({ a } = { a: 3 }); for (a of [4]); } return log; });
    t("unscopables", () => { let a = 0; const o = { a: 1, [Symbol.unscopables]: { a: true } }; with (o) { [a] = [5]; } return [o, a]; });
    t("const", () => { const c = 1, o = {}; with (o) { [c] = [5]; } return c; });
    t("const 2", () => { const c = 1, o = { c: 2 }; with (o) { [c] = [5]; } return [c, o]; });
    t("global", () => { const o = {}; with (o) { [zz1] = [5]; } const r = zz1; delete globalThis.zz1; return r; });
    t("catch", () => { const o = { a: 1 }; with (o) { try { throw [5]; } catch ([a]) { a++; } } return o; });
    t("closure", () => { let a = 1; const o = { a: 2 }; let f; with (o) { f = (v) => { [a] = [v]; return a; }; } const r = [f(5), a, o.a]; delete o.a; return [...r, f(6), a]; });
    t("params", () => { const o = { a: 1 }; with (o) { return [(({ a }) => { [a] = [a + 1]; return a; })({ a: 5 }), a]; } });
    t("eval in with", () => { let a = 0; const o = { a: 1 }; with (o) { eval("[a] = [6]"); } return [a, o]; });
    t("logical", () => { let a = 0; const o = { a: null }; with (o) { a ??= 6; [a] = [a + 1]; } return [a, o]; });
    return out.join("\n");
    })()
    """#

private let withStatementExpected = #"""
    swap {"a":4,"i":1}
    swap fn {"a":4,"i":1}
    arr {"a":7,"i":8}
    arr list {"a":7,"i":8}
    obj {"a":7,"i":8}
    locals [{"a":4,"i":1},0,0]
    locals 2 [{"a":0},0,1]
    for [{"a":2},0]
    for 2 [{"a":4},0]
    var [{"a":5},null]
    var pat [{"a":5},null]
    var obj pat [{"a":5},null]
    var for [{"a":5},null]
    var for pat [{"a":5},null]
    default [{"a":3,"d":3}]
    rest [{"a":5,"d":[6,7]}]
    eval [1,5]
    eval 2 [1,5,2]
    eval 3 [5,2]
    block fn [1,"function"]
    nested with [{"a":7},{"b":8},9]
    let in with [{"a":1},16]
    in {"a":"y"}
    var in [{"a":"y"},null]
    setter [1,2,3,4]
    unscopables [{"a":1},5]
    const TypeError
    const 2 [1,{"c":5}]
    global 5
    catch {"a":1}
    closure [5,1,5,6,6]
    params [6,1]
    eval in with [0,{"a":6}]
    logical [0,{"a":7}]
    """#

@Suite("With Statements")
struct WithStatementTests {
    @Test("writes in with blocks match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan", "debugger statements"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(withStatementScript, moduleName: "with.js", debugStatements: mode == "debugger statements")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "with.js")
                : try vm.loadModule(bytecode, sourceURL: "with.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), withStatementExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
