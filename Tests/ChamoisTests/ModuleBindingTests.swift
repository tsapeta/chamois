import Chamois
import ChamoisCompile
import Testing

// Names in modules (`LLP 0007#es-module-graph-and-top-level-await`): declarations of all kinds that hide an
// import, `var`s of nested blocks, default values of parameters, and exports that come from patterns.
// The expected string comes from Node.js.
private let namesModule = #"""
    export let a = "A", b = "B", c = "C", d = "D"; export default "def"; export function bump() { a = a + "+"; }
    """#

private let patternsModule = #"""
    export const [p, q = 5, ...r] = [1]; export let { z, w: [u] } = { z: 2, w: [3] }; export var [v, , k] = [7, 8, 9];
    export const [[n1], { n2 }] = [[1], { n2: 2 }];
    let hid = 1; { const [hid] = [2]; } export { hid };
    export function set() { [hid] = [10]; [v, z] = [11, 12]; }
    for (var [loopVar] of [[1], [2]]); export { loopVar };
    if (true) { var [blockVar] = [3]; } export { blockVar };
    """#

private let mainModule = #"""
    import dd, { a, b, c, d, bump } from './m.mjs';
    import * as ns from './m.mjs';
    import * as patterns from './ex.mjs';
    const out = [];
    const t = (n, f) => { try { out.push(n + " " + String(f())); } catch (e) { out.push(n + " " + e.name); } };
    t("block array", () => { { const [a] = [1]; return a; } });
    t("block array 2", () => { let r = a; { const [a, b = a + 1] = [1]; r += "," + a + "," + b; } return r + "," + a + b; });
    t("block rest", () => { { const [a, ...b] = [1, 2, 3]; return a + ":" + b; } });
    t("block nested", () => { { const [[a], { b, c: [d] }] = [[1], { b: 2, c: [3] }]; return a + ":" + b + d + c; } });
    t("block object", () => { { const { a, x: b = 5, ...c } = { a: 1, y: 2 }; return a + ":" + b + JSON.stringify(c); } });
    t("block set", () => { { let [a, b] = new Set([1, 2]); a++; return a + ":" + b; } });
    t("fn array", () => { const [a] = [1]; return a; });
    t("param array", () => (([a, b = 7]) => a + ":" + b)([1]));
    t("param object", () => (({ a, b = 7 }) => a + ":" + b)({ a: 1 }));
    t("param default", () => ((a = b, [c] = [d]) => a + ":" + c)());
    t("for of", () => { let r = ""; for (const [a, b] of [[1, 2], [3, 4]]) r += a + ":" + b + ","; return r + a + b; });
    t("for of obj", () => { let r = ""; for (const { a, b } of [{ a: 1, b: 2 }]) r += a + ":" + b + ","; return r + a + b; });
    t("for of map", () => { let r = ""; for (const [a, b] of new Map([[1, 2], [3, 4]])) r += a + ":" + b + ","; return r + a + b; });
    t("for let", () => { let r = ""; for (let [a, b] = [0, 2]; a < b; a++) r += a + ":" + b + ","; return r + a + b; });
    t("for in", () => { let r = ""; for (const [a] in { xy: 1 }) r += a; return r + a; });
    t("catch", () => { try { throw [1, 2]; } catch ([a, b]) { return a + ":" + b; } });
    t("catch obj", () => { try { throw { a: 1, b: 2 }; } catch ({ a, b }) { return a + ":" + b; } });
    t("switch", () => { switch (1) { case 1: const [a] = [5]; return a; } });
    t("tdz", () => { { const f = () => a; const [a] = [5]; return f(); } });
    t("tdz 2", () => { { a; const [a] = [5]; return 1; } });
    t("var", () => { if (true) { var [a, b] = [1, 2]; } return a + ":" + b; });
    t("var for", () => { for (var [a] of [[1], [2]]); return a; });
    t("class", () => { { const [d] = [class { x = a; m([b]) { return b + c + this.x; } }]; return new d().m([4]); } });
    t("closure", () => { { const [a, b] = [1, 2]; return (() => a + b + c)(); } });
    t("live", () => { bump(); return a + ns.a + dd; });
    t("assign", () => { [a] = [1]; return a; });
    t("assign for", () => { for ([a] of [[1]]); return a; });
    t("assign obj", () => { ({ a } = { a: 1 }); return a; });
    t("computed", () => { { const { [a]: b } = { [a]: 5, "A+": 6 }; return b; } });
    t("source", () => { { const [b] = [a]; return b; } });
    t("labeled", () => { x: { const [a] = [9]; break x; } return a; });
    t("generator", () => [...(function* () { { const [a] = [yield 1]; yield a; } })()].join());
    t("param body", () => (function (x = a) { var a = 1; return x + a; })());
    t("param body 2", () => (function (x = () => a) { var a = 1; return x() + a; })());
    t("param body 3", () => ((x = [a, b], [c] = x) => { let r = x + c; { var b = 5; } return r + b; })());
    t("param method", () => ({ m(x = a) { if (x) { var a = 3; } return x + a; } }).m());
    t("param class", () => new (class { constructor(x = a, { b } = { b: d }) { for (var a of [7]) ; this.v = x + a + b + d; } })().v);
    t("nested var", () => { if (d) { var a = 4; } return a; });
    t("nested var 2", () => { const r = typeof a; for (var a = 0; a < 2; a++) ; return r + a; });
    t("nested var 3", () => { const f = () => a; try { throw 1; } catch (e) { var a = e; } return f(); });
    t("nested var 4", () => { switch (1) { case 0: var a; } return a; });
    t("nested var 5", () => { const f = () => { { { var a = 1; } } return a; }; return f() + a; });
    t("static block", () => { let r; class K { static { if (d) { var [a] = [6]; } r = a + b; } } return r + a; });
    t("generator var", () => [...(function* (x = a) { yield x; { var a = yield 1; } yield a; })()].join());
    t("async", () => { let r = []; (async (x = a, [c] = [b]) => { r.push(x, c); { var a = 2; } r.push(a, d); })(); return r.join(); });
    t("function in block", () => { { function a() { return 1; } return a(); } });
    t("function name", () => (function a() { return typeof a; })() + (class b { static x = typeof b; }).x);
    t("block fn scope", () => { { function a() { return 1; } } return a; });
    t("label var", () => { q: for (;;) { var a = 9; break q; } return a; });
    t("for of var", () => { for (var a of [1, 2]); for (var b in { z: 1 }); return a + b; });
    { const [a, b] = [10, 20]; out.push("top block " + a + b); }
    for (const [a] of [[30]]) out.push("top for " + a);
    await (async () => { for await (const [a, b] of [[1, 2]]) out.push("for await " + a + b); const [c] = [await 5]; out.push("async " + c + a); })();
    { using a = { [Symbol.dispose]() { out.push("disposed"); } }; out.push("using " + typeof a); }
    const fromTop = [a, b].join();
    out.push(fromTop);
    out.push(JSON.stringify(Object.entries(patterns).filter(([, v]) => typeof v !== "function")));
    patterns.set();
    out.push([patterns.hid, patterns.v, patterns.z, patterns.loopVar, patterns.blockVar].join());
    export { a as reA };
    globalThis.result = out.join("\n");
    """#

private let moduleBindingsExpected = #"""
    block array 1
    block array 2 A,1,2,AB
    block rest 1:2,3
    block nested 1:23C
    block object 1:5{"y":2}
    block set 2:2
    fn array 1
    param array 1:7
    param object 1:7
    param default B:D
    for of 1:2,3:4,AB
    for of obj 1:2,AB
    for of map 1:2,3:4,AB
    for let 0:2,1:2,AB
    for in xA
    catch 1:2
    catch obj 1:2
    switch 5
    tdz 5
    tdz 2 ReferenceError
    var 1:2
    var for 2
    class 4CA
    closure 3C
    live A+A+def
    assign TypeError
    assign for TypeError
    assign obj TypeError
    computed 6
    source A+
    labeled A+
    generator 1,
    param body A+1
    param body 2 A+1
    param body 3 A+,BA+5
    param method A+3
    param class A+7DD
    nested var 4
    nested var 2 undefined2
    nested var 3 1
    nested var 4 undefined
    nested var 5 1A+
    static block 6BA+
    generator var A+,1,
    async A+,B,2,D
    function in block 1
    function name functionfunction
    block fn scope A+
    label var 9
    for of var 2z
    top block 1020
    top for 30
    for await 12
    async 5A+
    using object
    disposed
    A+,B
    [["blockVar",3],["hid",1],["k",9],["loopVar",2],["n1",1],["n2",2],["p",1],["q",5],["r",[]],["u",3],["v",7],["z",2]]
    10,11,12,2,3
    """#

@Suite("Module Bindings")
struct ModuleBindingTests {
    @Test("names of imports and exports match Node.js", arguments: ["interpreter", "JIT", "AOT with UBSan", "debugger statements"])
    func matchesNode(mode: String) throws {
        for (nurseryBytes, gcStress) in mode == "AOT with UBSan" ? [(32_768, true)] : [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let aot = mode == "AOT with UBSan"
            let loader = JSModuleLoader(options: JSModuleLoaderOptions(aot: aot, aotUBSan: aot, debugStatements: mode == "debugger statements"))
            loader.registerVirtualModule(specifier: "./m.mjs", source: namesModule)
            loader.registerVirtualModule(specifier: "./ex.mjs", source: patternsModule)
            try vm.evaluateModule(mainModule, virtualPath: "/bindings/main.mjs", loader: loader)
            let result = vm.readString(try vm.evaluate("result"))
            let difference = textDifference(result, moduleBindingsExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("exports of TypeScript namespaces can come from patterns")
    func namespaces() throws {
        let source = """
            namespace N {
              export let a = "A", b = "B";
              export const inBlock = (() => { { const [a] = [1]; return a; } })();
              export const [x, y = a, [z]]: any = [1, , [3]];
              export const { p, q: [r] } = { p: 4, q: [5] };
              export function f() { const [b] = [x + y]; return a + b; }
            }
            JSON.stringify([N, N.f()]);
            """
        let vm = JSVM()
        let module = try vm.loadModule(try JSCompiler.compile(source, moduleName: "namespace.ts", language: .typeScript))
        #expect(vm.readString(try vm.run(module)) == #"[{"a":"A","b":"B","inBlock":1,"x":1,"y":"A","z":3,"p":4,"r":5},"A1A"]"#)
    }
}
