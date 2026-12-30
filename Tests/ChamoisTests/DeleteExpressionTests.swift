import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// `delete` with optional chains and with primitive strings (LLP 0007, Optional Chains in `delete`). The expected string
// comes from Node.js.
private let deleteScript = #"""
    const out = [];
    const log = [];
    const say = (name, value) => { log.push(name); return value; };
    const show = (f) => { log.length = 0; let r; try { r = f(); } catch (e) { r = e.constructor.name; } return JSON.stringify(r) + (log.length ? " " + log.join("") : ""); };
    const make = () => ({ a: { b: { c: 1, d: 2 }, list: [1, 2, 3], f() { log.push("f"); return this; } }, n: null, x: 1, length: 9 });
    class C { #p = { q: 1, r: { s: 2 } }; static k = { m: 1 }; drop() { const r = delete this.#p?.q; return [r, this.#p]; } deep(o) { return [delete o?.#p.r?.s, o && o.#p]; } }
    let shared = make();
    const programs = {
      name(o) { return [delete o?.x, o]; },
      parens(o) { return [delete (o?.x), o]; },
      key(o) { const k = "x"; return [delete o?.[k], o]; },
      deep(o) { return [delete o?.a.b.c, o]; },
      steps(o) { return [delete o?.a?.b?.c, o]; },
      mixed(o) { return [delete o.a?.["b"].d, o]; },
      last(o) { return [delete o.a.b?.c, o]; },
      parensInside(o) { return [delete (o?.a).b, o]; },
      nothing(o) { return [delete o?.n?.y.z.w, delete o?.none?.y[say("k", "q")], delete o?.n?.[say("k", "q")], o]; },
      noShortEnd(o) { return [delete o?.none.y]; },
      nullEnd(o) { return [delete o?.a.none.y]; },
      length(o) { return [delete o?.length, o]; },
      element(o) { return [delete o?.a.list[1], o.a.list, 1 in o.a.list]; },
      arrayLength(o) { return [delete o?.a.list.length]; },
      call(o) { return [delete o?.a.f(), delete o?.a.f().b, o]; },
      callEnd(o) { return [delete o.a?.f?.(), delete o.a?.missing?.().b, o]; },
      order(o) { return [delete say("o", o)?.a[say("k", { toString() { return say("s", "b"); } })], o]; },
      frozen(o) { return [delete Object.freeze(o)?.x, o]; },
      hidden(o) { Object.defineProperty(o, "y", { value: 1 }); return [delete o?.y, o.y]; },
      proxy(o) { return [delete new Proxy(o, { deleteProperty(t, k) { log.push(k); return k !== "a" && delete t[k]; } })?.x, o]; },
      proxyNo(o) { return [delete new Proxy(o, { deleteProperty() { return false; } })?.x]; },
      text(o) { return [delete "abc"?.x, delete "abc"?.length]; },
      number() { return [delete (5)?.x]; },
      condition(o) { return (delete o?.x) ? "x" in o : "kept"; },
      unused(o) { delete o?.x; return o; },
      kind(o) { return [typeof delete o?.x, !delete o?.n, void delete o?.length, o]; },
      private(o) { return new C().drop().concat(new C().deep(new C())).concat([delete C?.k?.m, C.k.m]); },
      captured(o) { const f = () => delete o?.a?.b; return [f(), f(), o]; },
      global() { shared = make(); const r = [delete globalThis?.notThere, delete shared?.a.b, shared]; return r; },
      loop(o) { let n = 0; for (const k of ["x", "n", "zz", "a", "x"]) { if (delete o?.[k]) n++; } return [n, o]; },
      inTry(o) { try { return [delete o?.a.none.y]; } catch (e) { return [e instanceof TypeError, delete o?.x, o]; } finally { delete o?.a; } },
      defaults(o, p = delete o?.x) { return [p, o]; },
      sequence(o) { return [(1, delete o?.x), o]; },
      nested(o) { const m = { k: "x" }; return [delete o?.[delete m?.k ? "x" : "n"], o, m]; },
      symbols(o) { const s = Symbol("s"); o[s] = 1; return [delete o?.[s], s in o]; },
      superBase(o) { return new (class extends Object { m() { return delete this?.w; } constructor() { super(); this.w = 1; } })().m(); },
      map(o) { return [[o, null, undefined, { x: 5, y: 6 }].map((v) => delete v?.x), o]; },
      asyncKey(o) { const g = (function* () { return [delete o?.[yield 1], o]; })(); g.next(); return g.next("x").value; },
    };
    for (const strict of [false, true]) {
      for (const k in programs) {
        const f = strict ? (0, eval)("'use strict'; const say = (n, v) => (globalThis.logOf.push(n), v), log = globalThis.logOf, make = globalThis.makeOf, C = globalThis.C0; let shared = make(); ({" + programs[k].toString() + "})")[k] : programs[k];
        globalThis.logOf = log; globalThis.makeOf = make; globalThis.C0 = C;
        const line = [make, () => null, () => undefined, () => ({})].map((v) => show(() => f(v())));
        for (let i = 0; i < 20; i++) if (show(() => f(make())) !== line[0]) { out.push(k + " changed in step " + i); break; }
        out.push((strict ? "strict " : "") + k + " " + line.join(" | "));
      }
    }
    for (const source of ["class A { #p; m(a) { delete a?.#p; } }", "class A { #p; m(a) { delete a?.b.#p; } }", "class A { #p; m(a) { delete (a?.#p); } }", "class A { #p; m(a) { delete a?.#p.b; } }", "'use strict'; delete a?.b", "delete a?.b = 1"]) {
      try { new Function(source); out.push("ok"); } catch (e) { out.push(e.name); }
    }
    out.join("\n")
    """#

private let deleteExpected = #"""
    name [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    parens [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    key [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    deep [true,{"a":{"b":{"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,null] | [true,null] | "TypeError"
    steps [true,{"a":{"b":{"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,null] | [true,null] | [true,{}]
    mixed [true,{"a":{"b":{"c":1},"list":[1,2,3]},"n":null,"x":1,"length":9}] | "TypeError" | "TypeError" | [true,{}]
    last [true,{"a":{"b":{"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | "TypeError" | "TypeError" | "TypeError"
    parensInside [true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | "TypeError" | "TypeError" | "TypeError"
    nothing [true,true,true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,true,null] | [true,true,true,null] | [true,true,true,{}]
    noShortEnd "TypeError" | [true] | [true] | "TypeError"
    nullEnd "TypeError" | [true] | [true] | "TypeError"
    length [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"x":1}] | [true,null] | [true,null] | [true,{}]
    element [true,[1,null,3],false] | "TypeError" | "TypeError" | "TypeError"
    arrayLength [false] | [true] | [true] | "TypeError"
    call [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] ff | [true,true,null] | [true,true,null] | "TypeError"
    callEnd [true,true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] f | "TypeError" | "TypeError" | [true,true,{}]
    order [true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] oks | [true,null] o | [true,null] o | "TypeError" ok
    frozen [false,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,null] | [true,null] | [true,{}]
    hidden [false,1] | "TypeError" | "TypeError" | [false,1]
    proxy [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] x | "TypeError" | "TypeError" | [true,{}] x
    proxyNo [false] | "TypeError" | "TypeError" | [false]
    text [true,false] | [true,false] | [true,false] | [true,false]
    number [true] | [true] | [true] | [true]
    condition false | "TypeError" | "TypeError" | false
    unused {"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9} | null | undefined | {}
    kind ["boolean",false,null,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]}}] | ["boolean",false,null,null] | ["boolean",false,null,null] | ["boolean",false,null,{}]
    private [true,{"r":{"s":2}},true,{"q":1,"r":{}},true,null] | [true,{"r":{"s":2}},true,{"q":1,"r":{}},true,null] | [true,{"r":{"s":2}},true,{"q":1,"r":{}},true,null] | [true,{"r":{"s":2}},true,{"q":1,"r":{}},true,null]
    captured [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,null] | [true,true,null] | [true,true,{}]
    global [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}]
    loop [5,{"length":9}] | [5,null] | [5,null] | [5,{}]
    inTry [true,true,{"n":null,"length":9}] | [true] | [true] | [true,true,{}]
    defaults [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    sequence [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    nested [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9},{}] | [true,null,{"k":"x"}] | [true,null,{"k":"x"}] | [true,{},{}]
    symbols [true,false] | "TypeError" | "TypeError" | [true,false]
    superBase true | true | true | true
    map [[true,true,true,true],{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [[true,true,true,true],null] | [[true,true,true,true],null] | [[true,true,true,true],{}]
    asyncKey [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | undefined | undefined | [true,{}]
    strict name [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    strict parens [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    strict key [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    strict deep [true,{"a":{"b":{"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,null] | [true,null] | "TypeError"
    strict steps [true,{"a":{"b":{"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,null] | [true,null] | [true,{}]
    strict mixed [true,{"a":{"b":{"c":1},"list":[1,2,3]},"n":null,"x":1,"length":9}] | "TypeError" | "TypeError" | [true,{}]
    strict last [true,{"a":{"b":{"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | "TypeError" | "TypeError" | "TypeError"
    strict parensInside [true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | "TypeError" | "TypeError" | "TypeError"
    strict nothing [true,true,true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,true,null] | [true,true,true,null] | [true,true,true,{}]
    strict noShortEnd "TypeError" | [true] | [true] | "TypeError"
    strict nullEnd "TypeError" | [true] | [true] | "TypeError"
    strict length [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"x":1}] | [true,null] | [true,null] | [true,{}]
    strict element [true,[1,null,3],false] | "TypeError" | "TypeError" | "TypeError"
    strict arrayLength "TypeError" | [true] | [true] | "TypeError"
    strict call [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] ff | [true,true,null] | [true,true,null] | "TypeError"
    strict callEnd [true,true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"x":1,"length":9}] f | "TypeError" | "TypeError" | [true,true,{}]
    strict order [true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] oks | [true,null] o | [true,null] o | "TypeError" ok
    strict frozen "TypeError" | [true,null] | [true,null] | [true,{}]
    strict hidden "TypeError" | "TypeError" | "TypeError" | "TypeError"
    strict proxy [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] x | "TypeError" | "TypeError" | [true,{}] x
    strict proxyNo "TypeError" | "TypeError" | "TypeError" | "TypeError"
    strict text "TypeError" | "TypeError" | "TypeError" | "TypeError"
    strict number [true] | [true] | [true] | [true]
    strict condition false | "TypeError" | "TypeError" | false
    strict unused {"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9} | null | undefined | {}
    strict kind ["boolean",false,null,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]}}] | ["boolean",false,null,null] | ["boolean",false,null,null] | ["boolean",false,null,{}]
    strict private [true,{"r":{"s":2}},true,{"q":1,"r":{}},true,null] | [true,{"r":{"s":2}},true,{"q":1,"r":{}},true,null] | [true,{"r":{"s":2}},true,{"q":1,"r":{}},true,null] | [true,{"r":{"s":2}},true,{"q":1,"r":{}},true,null]
    strict captured [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,null] | [true,true,null] | [true,true,{}]
    strict global [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}] | [true,true,{"a":{"list":[1,2,3]},"n":null,"x":1,"length":9}]
    strict loop [5,{"length":9}] | [5,null] | [5,null] | [5,{}]
    strict inTry [true,true,{"n":null,"length":9}] | [true] | [true] | [true,true,{}]
    strict defaults [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    strict sequence [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [true,null] | [true,null] | [true,{}]
    strict nested [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9},{}] | [true,null,{"k":"x"}] | [true,null,{"k":"x"}] | [true,{},{}]
    strict symbols [true,false] | "TypeError" | "TypeError" | [true,false]
    strict superBase true | true | true | true
    strict map [[true,true,true,true],{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | [[true,true,true,true],null] | [[true,true,true,true],null] | [[true,true,true,true],{}]
    strict asyncKey [true,{"a":{"b":{"c":1,"d":2},"list":[1,2,3]},"n":null,"length":9}] | undefined | undefined | [true,{}]
    SyntaxError
    SyntaxError
    SyntaxError
    ok
    ok
    SyntaxError
    """#

@Suite("Delete Expressions")
struct DeleteExpressionTests {
    @Test("delete with optional chains matches Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func deleteExpressions(mode: String) throws {
        let bytecode = try JSCompiler.compile(deleteScript, moduleName: "delete.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "delete.js")
                : try vm.loadModule(bytecode, sourceURL: "delete.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let result = vm.readString(try vm.run(loaded))
            let difference = textDifference(result, deleteExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
