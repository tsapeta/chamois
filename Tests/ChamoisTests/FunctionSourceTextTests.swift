import Chamois
import ChamoisAOT
import ChamoisCompile
@_spi(ChamoisInternal) import ChamoisCore
import ChamoisNode
import ChamoisVM
import Foundation
import Testing

// `Function.prototype.toString` (`LLP 0007#source-text-of-functions`): functions, arrows, methods, accessors, and classes
// of all forms, nested functions, `eval`, the `Function` constructors, and builtins. The expected string comes from Node.js.
private let sourceTextScript = #"""
    // é 😀 first line
    /* a comment */ function  plain ( a, b = 1 , ...c ) /* c */ { return a + b; } // after
    function* gen(){ yield 1 }
    async   function  asy ( ) { await 1; }
    async function * agen() { yield 1 }
    const out = [];
    const t = (name, f) => out.push(name + " => " + String(f));
    t("plain", plain); t("gen", gen); t("asy", asy); t("agen", agen);
    t("fe", function () { return 1 }); t("fe named", function named() {}); t("fe gen", function*(){}); t("fe async", async function(){}); t("fe async gen", async function * x (){});
    t("arrow", x => x); t("arrow2", (x) => x + 1 /* no */); t("arrow3", ( x , y ) => ({ x, y }) ); t("arrow4", async x => { await x }); t("arrow5", async ( ) => 1);
    t("arrow6", x => `a${x}b`); t("arrow7", x => `none`); t("arrow8", x => /re[/]g/gi); t("arrow9", x => "s\"t"); t("arrow10", x => 1.5e3); t("arrow11", x => x.y); t("arrow12", x => x[0]); t("arrow13", x => x()); t("arrow14", x => y => z => x + y + z);
    t("arrow15", x => x++); t("arrow16", (() => (1, 2))); t("arrow17", ((a) => a)); t("arrow18", x => ({}).a); t("arrow19", x => function () {}); t("arrow20", x => class { }); t("arrow21", x => { }); t("arrow22", x => 10n); t("arrow23", x => null); t("arrow24", x =>
      /* before */ x /* after */
      ); t("arrow25", x => `a${`b${x => x}`}c`); t("arrow26", x => \u0061bc); t("arrow27", (x) => x ? 1 : 2); t("arrow28", x => 'é😀'); t("arrow29", x => ü);
    class A { }
    class  B  extends  A { constructor ( ) { super(); } m ( ) { } static s(){} get g(){ return 1 } set  g ( v ) {} async am(){} *gm(){} async * agm() {} static async sam(){} static get sg() { return 1 } 'str'(){} 5(){} [`c${1}`](){} static *sgm(){} #p(){} static priv(o) { return o.#p } f = () => this; static sf = function(){}; g1 = 1; static { } }
    t("A", A); t("B", B); t("ce", class { x = 1 }); t("ce named", class  Q { }); t("ce ext", class extends A { constructor(...a) { super(...a) } });
    const b = new B();
    for (const o of [B.prototype, B]) for (const k of Reflect.ownKeys(o)) { const d = Object.getOwnPropertyDescriptor(o, k); for (const f of [d.value, d.get, d.set]) if (typeof f === "function") t("B." + String(k), f); }
    t("priv", B.priv(b)); t("field", b.f);
    const obj = { a(){}, b: function(){}, c: () => 1, get d ( ) { return 1 }, set d(x) {}, async e(){}, *f(){}, async *g(){}, 'h i'(){}, 6(){}, ["j" + 1](){}, async: 1, get: 2, async get(){}, k: async () => {}, get static(){ return 1 }, async async(){} };
    for (const k of Reflect.ownKeys(obj)) { const d = Object.getOwnPropertyDescriptor(obj, k); for (const f of [d.value, d.get, d.set]) if (typeof f === "function") t("obj." + k, f); }
    t("nested", (() => { function outer() { return function inner(a) { return () => a } } return outer()(1); })()); t("nested2", (() => { function outer() { return function inner(a) { return () => a } } return outer(); })());
    t("default", (function (f = function d(){ return 1 }) { return f })()); t("strict", (function () { "use strict"; return function s() {} })());
    t("eval", eval("(function ev ( a ) { return a })")); t("eval2", eval("x => x")); t("indirect", (0, eval)("function inEval ( ) { } inEval")); t("eval class", eval("(class  E { m ( ) { } })").prototype.m);
    t("Function", new Function("a", "b", "return a + b")); t("Function0", Function()); t("Function1", new Function("a, b", "c = 1", "/* x */ return a")); t("GeneratorFunction", new (Object.getPrototypeOf(function* () {}).constructor)("a", "yield a")); t("AsyncFunction", new (Object.getPrototypeOf(async function () {}).constructor)("await 1"));
    t("bound", plain.bind(1)); t("proxy", new Proxy(plain, {})); t("native", [].push); t("native getter", Object.getOwnPropertyDescriptor(Map.prototype, "size").get); t("native symbol", [][Symbol.iterator]); t("native class", Map); t("native Function", Function.prototype); t("species", Object.getOwnPropertyDescriptor(Array, Symbol.species).get); t("parseInt", parseInt); t("Object", Object); t("Symbol.hasInstance", Function.prototype[Symbol.hasInstance]); t("Math.max", Math.max); t("JSON.parse", JSON.parse); t("Reflect.get", Reflect.get);
    t("tagged", (x => `a${1}`)); t("ctor of instance", b.constructor); t("get method", obj.get); t("computed", { [plain.name]() { return 1 } }.plain); t("comma", (0, function () { })); t("cond", true ? () => 1 : 2); t("in array", [() => [1, 2], x => x][0]); t("in template", `${() => 1}`); t("in call", (f => f)(() => 1)); t("after arrow", x => x
    ); t("logical", null ?? (() => 7)); t("trailing dot", x => x?.y); t("neg", x => -x); t("typeof", x => typeof x); t("in parens", x => (x)); t("spread", (...a) => [...a]); t("destr", ({ a, b: [c] }, d = { e: 1 }) => a);
    if (true) { function inBlock() { return 1 } t("block", inBlock); }
    label: function lab() { } t("label", lab);
    t("instance", Function.prototype.toString.call(class{})); t("equal", String(plain) === String(plain));
    out.join("\n");
    """#

private let sourceTextExpected = #"""
    plain => function  plain ( a, b = 1 , ...c ) /* c */ { return a + b; }
    gen => function* gen(){ yield 1 }
    asy => async   function  asy ( ) { await 1; }
    agen => async function * agen() { yield 1 }
    fe => function () { return 1 }
    fe named => function named() {}
    fe gen => function*(){}
    fe async => async function(){}
    fe async gen => async function * x (){}
    arrow => x => x
    arrow2 => (x) => x + 1
    arrow3 => ( x , y ) => ({ x, y })
    arrow4 => async x => { await x }
    arrow5 => async ( ) => 1
    arrow6 => x => `a${x}b`
    arrow7 => x => `none`
    arrow8 => x => /re[/]g/gi
    arrow9 => x => "s\"t"
    arrow10 => x => 1.5e3
    arrow11 => x => x.y
    arrow12 => x => x[0]
    arrow13 => x => x()
    arrow14 => x => y => z => x + y + z
    arrow15 => x => x++
    arrow16 => () => (1, 2)
    arrow17 => (a) => a
    arrow18 => x => ({}).a
    arrow19 => x => function () {}
    arrow20 => x => class { }
    arrow21 => x => { }
    arrow22 => x => 10n
    arrow23 => x => null
    arrow24 => x =>
      /* before */ x
    arrow25 => x => `a${`b${x => x}`}c`
    arrow26 => x => \u0061bc
    arrow27 => (x) => x ? 1 : 2
    arrow28 => x => 'é😀'
    arrow29 => x => ü
    A => class A { }
    B => class  B  extends  A { constructor ( ) { super(); } m ( ) { } static s(){} get g(){ return 1 } set  g ( v ) {} async am(){} *gm(){} async * agm() {} static async sam(){} static get sg() { return 1 } 'str'(){} 5(){} [`c${1}`](){} static *sgm(){} #p(){} static priv(o) { return o.#p } f = () => this; static sf = function(){}; g1 = 1; static { } }
    ce => class { x = 1 }
    ce named => class  Q { }
    ce ext => class extends A { constructor(...a) { super(...a) } }
    B.5 => 5(){}
    B.constructor => class  B  extends  A { constructor ( ) { super(); } m ( ) { } static s(){} get g(){ return 1 } set  g ( v ) {} async am(){} *gm(){} async * agm() {} static async sam(){} static get sg() { return 1 } 'str'(){} 5(){} [`c${1}`](){} static *sgm(){} #p(){} static priv(o) { return o.#p } f = () => this; static sf = function(){}; g1 = 1; static { } }
    B.m => m ( ) { }
    B.g => get g(){ return 1 }
    B.g => set  g ( v ) {}
    B.am => async am(){}
    B.gm => *gm(){}
    B.agm => async * agm() {}
    B.str => 'str'(){}
    B.c1 => [`c${1}`](){}
    B.s => s(){}
    B.sam => async sam(){}
    B.sg => get sg() { return 1 }
    B.sgm => *sgm(){}
    B.priv => priv(o) { return o.#p }
    B.sf => function(){}
    priv => #p(){}
    field => () => this
    obj.6 => 6(){}
    obj.a => a(){}
    obj.b => function(){}
    obj.c => () => 1
    obj.d => get d ( ) { return 1 }
    obj.d => set d(x) {}
    obj.e => async e(){}
    obj.f => *f(){}
    obj.g => async *g(){}
    obj.h i => 'h i'(){}
    obj.j1 => ["j" + 1](){}
    obj.async => async async(){}
    obj.get => async get(){}
    obj.k => async () => {}
    obj.static => get static(){ return 1 }
    nested => () => a
    nested2 => function inner(a) { return () => a }
    default => function d(){ return 1 }
    strict => function s() {}
    eval => function ev ( a ) { return a }
    eval2 => x => x
    indirect => function inEval ( ) { }
    eval class => m ( ) { }
    Function => function anonymous(a,b
    ) {
    return a + b
    }
    Function0 => function anonymous(
    ) {

    }
    Function1 => function anonymous(a, b,c = 1
    ) {
    /* x */ return a
    }
    GeneratorFunction => function* anonymous(a
    ) {
    yield a
    }
    AsyncFunction => async function anonymous(
    ) {
    await 1
    }
    bound => function () { [native code] }
    proxy => function () { [native code] }
    native => function push() { [native code] }
    native getter => function get size() { [native code] }
    native symbol => function values() { [native code] }
    native class => function Map() { [native code] }
    native Function => function () { [native code] }
    species => function get [Symbol.species]() { [native code] }
    parseInt => function parseInt() { [native code] }
    Object => function Object() { [native code] }
    Symbol.hasInstance => function [Symbol.hasInstance]() { [native code] }
    Math.max => function max() { [native code] }
    JSON.parse => function parse() { [native code] }
    Reflect.get => function get() { [native code] }
    tagged => x => `a${1}`
    ctor of instance => class  B  extends  A { constructor ( ) { super(); } m ( ) { } static s(){} get g(){ return 1 } set  g ( v ) {} async am(){} *gm(){} async * agm() {} static async sam(){} static get sg() { return 1 } 'str'(){} 5(){} [`c${1}`](){} static *sgm(){} #p(){} static priv(o) { return o.#p } f = () => this; static sf = function(){}; g1 = 1; static { } }
    get method => async get(){}
    computed => [plain.name]() { return 1 }
    comma => function () { }
    cond => () => 1
    in array => () => [1, 2]
    in template => () => 1
    in call => () => 1
    after arrow => x => x
    logical => () => 7
    trailing dot => x => x?.y
    neg => x => -x
    typeof => x => typeof x
    in parens => x => (x)
    spread => (...a) => [...a]
    destr => ({ a, b: [c] }, d = { e: 1 }) => a
    block => function inBlock() { return 1 }
    label => function lab() { }
    instance => class{}
    equal => true
    """#

@Suite("Source Text of Functions")
struct FunctionSourceTextTests {
    @Test("the text matches Node.js (interpreter, mapped image, lazy, JIT, AOT with UBSan, GC stress, fork, snapshot)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(sourceTextScript, moduleName: "texts.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "module from a file", "lazy", "JIT", "AOT", "debug statements"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.dynamicCodeCompiler = .javaScript
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = switch mode {
                case "mapped image": try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "texts.js")
                case "module from a file": try vm.loadModule(image.withUnsafeBytes { try BytecodeModule(serialized: $0) }, sourceURL: "texts.js")
                case "lazy": try vm.loadModule(JSCompiler.compile(sourceTextScript, moduleName: "texts.js", lazy: true), sourceURL: "texts.js")
                case "debug statements": try vm.loadModule(JSCompiler.compile(sourceTextScript, moduleName: "texts.js", debugStatements: true), sourceURL: "texts.js")
                default: try vm.loadModule(bytecode, sourceURL: "texts.js")
                }
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), sourceTextExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("forks and snapshots keep the text")
    func copiesOfTheVM() throws {
        let source = "globalThis.show = () => [plain, Box, Box.prototype.size, make()].map(String).join('|'); function plain(é) { return '😀' } class Box { size() { return 1 } } function make() { return (x) => x }"
        let expected = "function plain(é) { return '😀' }|class Box { size() { return 1 } }|size() { return 1 }|(x) => x"
        for (mapped, lazy) in [(false, false), (true, false), (false, true)] {
            let vm = JSVM()
            vm.dynamicCodeCompiler = .javaScript
            let bytecode = try JSCompiler.compile(source, moduleName: "box.js", lazy: lazy)
            _ = try vm.run(mapped
                ? vm.loadMappedModule(bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "box.js")
                : vm.loadModule(bytecode, sourceURL: "box.js"))
            let restored = try JSVM(snapshotData: vm.serializeSnapshot())
            restored.dynamicCodeCompiler = .javaScript
            for (name, copy) in [("source", vm), ("fork", try vm.checkpoint().fork()), ("snapshot", restored), ("second snapshot", try JSVM(snapshotData: restored.serializeSnapshot()))] {
                copy.dynamicCodeCompiler = .javaScript
                #expect(copy.readString(try copy.evaluate("show()")) == expected, "\(name), mapped: \(mapped), lazy: \(lazy)")
            }
        }
    }

    @Test("modules with imports, whose names the compiler replaces, keep their text")
    func modules() throws {
        let vm = JSVM()
        let loader = JSModuleLoader()
        try vm.installNodeBuiltins(loader: loader)
        _ = try vm.evaluateModule(#"""
            import { join } from "node:path";
            export default   async function ( ) { return join; }
            export function  named ( ) { return join }
            export class  Cls { m ( ) { return join } static get  s ( ) { return join } }
            export const arrow = ( ) => join /* t */, make = function ( ) { const f = () => join; return f };
            globalThis.texts = [named, Cls, Cls.prototype.m, Object.getOwnPropertyDescriptor(Cls, "s").get, arrow, make, make()].map(String).join("|");
            """#, virtualPath: "/texts/main.mjs", loader: loader)
        #expect(vm.readString(vm.getGlobal("texts")) == #"function  named ( ) { return join }|class  Cls { m ( ) { return join } static get  s ( ) { return join } }|m ( ) { return join }|get  s ( ) { return join }|( ) => join|function ( ) { const f = () => join; return f }|() => join"#)
    }

    // Node.js cannot run these programs. The text is a part of the source, with its types and JSX elements.
    @Test("TypeScript and JSX functions have the text of the source")
    func typeScriptAndJSX() throws {
        let typed = [
            "function f(a: number, b?: string): Array<Array<number>> { return [[a as number]] }", "<T,>(x: T) => x as unknown as Array<Array<T>>", "async (x: number): Promise<number> => x",
            "class C<T> extends Object { private x: T | null = null; constructor(public y: number) { super() } m<U>(u: U): U { return u } }", "(x: number) => x!", "function (this: void) { }",
        ]
        let elements = ["() => <div a=\"1\">é {1} 😀</div>", "( ) => <br/>", "(x) => <>{x => x}</>", "function View() { return <p>it's</p> }"]
        for (language, functions) in [(SourceLanguage.typeScript, typed), (.tsx, typed), (.jsx, elements), (.tsx, elements)] {
            let source = "var React = { createElement() {}, Fragment: 1 };\n[\(functions.map { "(\($0))" }.joined(separator: ",\n /* c */ "))].map(String).join('|');"
            let vm = JSVM()
            let result = try vm.run(vm.loadModule(try JSCompiler.compile(source, moduleName: "typed", language: language)))
            #expect(vm.readString(result) == functions.joined(separator: "|"), "\(language)")
        }
    }

    @Test("a module has one copy of the text, and withoutSourceText removes it")
    func oneCopy() throws {
        let depth = 60
        let source = String(repeating: "function f(a) { /* a comment that makes the text longer */ return ", count: depth) + "a" + String(repeating: "; }", count: depth) + " String(f(1)(1)) + String(f)"
        let bytecode = try JSCompiler.compile(source, moduleName: "nested.js")
        let stripped = bytecode.withoutSourceText()
        #expect(bytecode.functions.filter { $0.sourceText != nil }.count == depth)
        #expect(bytecode.contentHash == stripped.contentHash)
        // 48 bytes for the longer descriptor of each function.
        #expect(bytecode.serialized().count - stripped.serialized().count <= source.utf8.count + depth * 48 + 64)
        let again = try bytecode.serialized().withUnsafeBytes { try BytecodeModule(serialized: $0) }
        #expect(again.functions.map(\.sourceText) == bytecode.functions.map(\.sourceText))
        #expect(again.serialized() == bytecode.serialized())
        let vm = JSVM()
        let result = try vm.run(vm.loadMappedModule(stripped.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }))
        #expect(vm.readString(result) == "function f() { [native code] }function f() { [native code] }")
    }
}
