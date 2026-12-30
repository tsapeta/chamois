import CChamoisABI
import Chamois
import Testing

// The prototype of the object that `super()` returns (`LLP 0007#super-calls`): base constructors that return an object
// of their own, builtin base classes, bound functions, proxies, and `Reflect.construct`. The expected string comes from
// Node.js.
private let superCallScript = #"""
    (function () {
    const out = [];
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : Array.isArray(v) ? "[" + Array.from(v, str).join() + "]" : typeof v === "function" ? "fn" : v !== null && typeof v === "object" ? "{" + Object.keys(v).map((k) => k + ":" + str(v[k])).join() + "}" : Object.is(v, -0) ? "-0" : String(v);
    const run = (f) => { try { return str(f()); } catch (e) { return e instanceof Error ? e.name : "thrown " + str(e); } };
    const check = (name, ...list) => { out.push(name + " " + list.map(run).join(" | ")); };
    const proto = Object.getPrototypeOf;

    // Base constructors that return their argument.
    const F = function (o) { return o; };
    class G { constructor(o) { return o; } }
    class A1 extends F {}
    class A2 extends G {}
    class A3 extends G { constructor(o) { super(o); this.n = 1; } }
    class A4 extends A2 {}
    class A5 extends F { constructor(...a) { super(...a); } }
    class A6 extends F { constructor(o) { const f = () => super(o); f(); } }
    class A7 extends Object.assign(F.bind(null), { prototype: {} }) {}
    class A8 extends (new Proxy(F, {})) {}
    class A9 extends (new Proxy(class {}, { construct: (t, a) => a[0] })) {}
    class B1 extends Object { constructor(o) { super(o); } }
    class B2 extends F { constructor(o) { eval("super(o)"); } }
    const classes = [A1, A2, A3, A4, A5, A6, A7, A8, A9, B1, B2];
    const kinds = {
      object: () => ({ a: 1 }), array: () => [3, 1, 2], fn: () => () => 1, map: () => new Map([[1, 2]]), date: () => new Date(0), nullproto: () => Object.create(null), other: () => new (class K { m() { return "K"; } })(),
      typed: () => new Uint8Array(1), buffer: () => new ArrayBuffer(4), view: () => new DataView(new ArrayBuffer(4)), proxy: () => new Proxy([], {}), regexp: () => /x/, frozen: () => Object.freeze([1]), promise: () => Promise.resolve(), error: () => new Error("x"), generator: () => (function* () {})(),
      wrapper: () => new String("s"), derived: () => new (class extends Array { })(), args: () => (function () { return arguments; })(1), undef: () => undefined, prim: () => 5, nul: () => null,
    };
    for (const [name, make] of Object.entries(kinds)) check(name, ...classes.map((C) => () => {
      const o = make(), isObject = o !== null && (typeof o === "object" || typeof o === "function"), before = isObject ? proto(o) : null, r = new C(o);
      return isObject && r === o ? "same " + (proto(o) === before) : [r instanceof C, proto(r) === C.prototype];
    }));
    check("methods stay", () => { const list = [3, 1, 2]; new A1(list); return list.sort().map((x) => x * 2); }, () => { const m = new Map(); new A2(m); m.set(1, 2); return m.get(1); }, () => { const t = new Uint8Array(2); new A3(t); return t.fill(4).join(); });
    check("cached prototypes", () => { const r = []; class S extends F { who() { return "S"; } } class T { who() { return "T"; } } const own = [new T(), new T()]; for (let i = 0; i < 300; i++) { const o = i % 3 === 0 ? new S(new T()) : i % 3 === 1 ? new S(own[i % 2]) : new S(); r.push(o.who()); } return r.join("").slice(0, 60) + r.length; });

    // Builtin base classes: the object has the prototype of newTarget, at each depth and in warm code.
    const bases = { Array: [Array, [3]], ArrayList: [Array, [1, 2, 3]], Map: [Map, [[[1, 2]]]], Set: [Set, [[1, 2]]], WeakMap: [WeakMap, []], WeakSet: [WeakSet, []], Date: [Date, [5]], RegExp: [RegExp, ["a", "g"]], Error: [Error, ["m"]], TypeError: [TypeError, ["m"]], AggregateError: [AggregateError, [[1], "m"]], Promise: [Promise, [(r) => r(1)]], Uint8Array: [Uint8Array, [[1, 2]]], Float64Array: [Float64Array, [2]], ArrayBuffer: [ArrayBuffer, [8]], DataView: [DataView, [new ArrayBuffer(8), 1]], Function: [Function, ["return 7"]], String: [String, ["text"]], Number: [Number, [4]], Boolean: [Boolean, [true]], Object: [Object, [[1]]], WeakRef: [WeakRef, [{}]], Symbol: [Symbol, []], Proxy: [Proxy, [{}, {}]] };
    for (const [name, [Base, args]] of Object.entries(bases)) check(name, () => {
      class One extends Base { one() { return "one"; } } class Two extends One { one() { return "two" + super.one(); } constructor(...a) { super(...a); this.own = 1; } }
      const r = [];
      for (let i = 0; i < 12; i++) { const a = new One(...args), b = new Two(...args), c = new Base(...args); r.push([proto(a) === One.prototype, proto(b) === Two.prototype, proto(c) === Base.prototype || proto(c) === proto(new Base(...args)), a.one(), b.one(), c.one === undefined, b.own, a instanceof Base, b instanceof One, Object.prototype.toString.call(b)].join()); }
      return [new Set(r).size, r[0]];
    });

    // newTarget with an unusual prototype.
    check("newTarget", () => { const N = function () {}; N.prototype = { mark: 1 }; const o = Reflect.construct(Array, [1, 2], N); return [o.mark, o.length, Array.isArray(o)]; },
      () => { const N = function () {}; N.prototype = 5; const o = Reflect.construct(Array, [1, 2], N); return proto(o) === Array.prototype; },
      () => { const N = function () {}; N.prototype = null; class E extends Map {} const o = Reflect.construct(E, [], N); return [proto(o) === Map.prototype, o.size]; },
      () => { class E extends F {} const list = [1]; const o = Reflect.construct(E, [list], Date); return [o === list, proto(o) === Array.prototype]; },
      () => { class E extends Array {} const o = Reflect.construct(E, [2], Set); return [proto(o) === Set.prototype, Array.isArray(o)]; },
      () => { const log = []; const N = new Proxy(function () {}, { get(t, k, r) { log.push(String(k)); return Reflect.get(t, k, r); } }); Reflect.construct(class extends Set {}, [], N); Reflect.construct(F, [{}], N); return log; });
    check("changed base", () => { class E extends Array {} const first = proto(new E()) === E.prototype; Object.setPrototypeOf(E, Map); const o = new E(); return [first, proto(o) === E.prototype, o instanceof Array, Object.prototype.toString.call(o)]; },
      () => { class E extends Array {} Object.setPrototypeOf(E, F); const list = {}; return [new E(list) === list, proto(list) === Object.prototype]; });
    check("species", () => { class E extends Array { sum() { return this.reduce((a, b) => a + b, 0); } } const e = E.from([1, 2, 3]).map((x) => x * 2); return [e.sum(), e.filter((x) => x > 2).sum(), proto(e.concat([1])) === E.prototype]; });
    check("order", () => { const log = []; class E extends G { x = log.push("field"); constructor(o) { log.push("before"); super(o); log.push(this === o); } } const o = Object.preventExtensions({}); try { new E(o); } catch (e) { log.push(e.name); } const p = {}; new E(p); return [log, Object.keys(p)]; });
    check("two calls", () => { class E extends G { constructor(o) { super(o); super({}); } } new E([1]); });
    return out.join("\n");
    })()
    """#

private let superCallExpected = #"""
    object "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    array "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    fn "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    map "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    date "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    nullproto "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    other "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    typed "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    buffer "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    view "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    proxy "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    regexp "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    frozen "same true" | "same true" | TypeError | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    promise "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    error "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    generator "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    wrapper "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    derived "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    args "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | "same true" | [true,true] | "same true"
    undef [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | TypeError | [true,true] | [true,true]
    prim [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | TypeError | [true,true] | [true,true]
    nul [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | [true,true] | TypeError | [true,true] | [true,true]
    methods stay [2,4,6] | 2 | "4,4"
    cached prototypes "TTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTSTTS300"
    Array [1,"true,true,true,one,twoone,true,1,true,true,[object Array]"]
    ArrayList [1,"true,true,true,one,twoone,true,1,true,true,[object Array]"]
    Map [1,"true,true,true,one,twoone,true,1,true,true,[object Map]"]
    Set [1,"true,true,true,one,twoone,true,1,true,true,[object Set]"]
    WeakMap [1,"true,true,true,one,twoone,true,1,true,true,[object WeakMap]"]
    WeakSet [1,"true,true,true,one,twoone,true,1,true,true,[object WeakSet]"]
    Date [1,"true,true,true,one,twoone,true,1,true,true,[object Date]"]
    RegExp [1,"true,true,true,one,twoone,true,1,true,true,[object RegExp]"]
    Error [1,"true,true,true,one,twoone,true,1,true,true,[object Error]"]
    TypeError [1,"true,true,true,one,twoone,true,1,true,true,[object Error]"]
    AggregateError [1,"true,true,true,one,twoone,true,1,true,true,[object Error]"]
    Promise [1,"true,true,true,one,twoone,true,1,true,true,[object Promise]"]
    Uint8Array [1,"true,true,true,one,twoone,true,1,true,true,[object Uint8Array]"]
    Float64Array [1,"true,true,true,one,twoone,true,1,true,true,[object Float64Array]"]
    ArrayBuffer [1,"true,true,true,one,twoone,true,1,true,true,[object ArrayBuffer]"]
    DataView [1,"true,true,true,one,twoone,true,1,true,true,[object DataView]"]
    Function [1,"true,true,true,one,twoone,true,1,true,true,[object Function]"]
    String [1,"true,true,true,one,twoone,true,1,true,true,[object String]"]
    Number [1,"true,true,true,one,twoone,true,1,true,true,[object Number]"]
    Boolean [1,"true,true,true,one,twoone,true,1,true,true,[object Boolean]"]
    Object [1,"true,true,true,one,twoone,true,1,true,true,[object Object]"]
    WeakRef [1,"true,true,true,one,twoone,true,1,true,true,[object WeakRef]"]
    Symbol TypeError
    Proxy TypeError
    newTarget [1,2,true] | true | [true,0] | [true,true] | [true,true] | ["prototype","prototype"]
    changed base [true,true,true,"[object Object]"] | [true,true]
    species [12,10,true]
    order [["before","field","TypeError","before","field",true],["x"]]
    two calls ReferenceError
    """#

private final class Machine {
    var speed: Double
    init(speed: Double) { self.speed = speed }
}

@Suite("Super Calls")
struct SuperCallTests {
    @Test("the object of super() has the prototype of Node.js", arguments: ["interpreter", "mapped image", "debugger statements", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(superCallScript, moduleName: "super.js", debugStatements: mode == "debugger statements")
        let linked = mode == "linked AOT with UBSan"
        let aotLib = linked || mode == "AOT with UBSan"
            ? try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(linked: linked), ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "super.js")
                : try vm.loadModule(bytecode, sourceURL: "super.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), superCallExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    // The property caches know a Swift object by its shape and do not look at its prototype when they run a Swift getter.
    @Test("Swift objects with other prototypes do not share the caches of their class", arguments: ["interpreter", "JIT", "AOT"], [false, true])
    func swiftClasses(mode: String, gcStress: Bool) throws {
        let script = """
            const read = (o) => o.speed;
            const log = [];
            function fill(n) { let s = 0; for (let i = 0; i < n; i++) s += read(new Machine(1)); return s; }
            // A base constructor that returns a Swift object.
            { class L extends (function (o) { return o; }) {} const m = new Machine(2); log.push(new L(m) === m, Object.getPrototypeOf(m) === Machine.prototype, read(m)); }
            // Classes that have a getter of their own, and classes that do not. Each round makes new prototypes.
            for (let round = 0; round < 12; round++) {
              class Plain extends Machine { name() { return "plain" + round; } }
              class Own extends Machine { get speed() { return "own" + round; } }
              class Deep extends Plain { constructor(v) { super(v); this.extra = 1; } }
              const list = [new Plain(3), new Own(4), new Deep(5), new Machine(6)];
              const seen = [];
              for (let i = 0; i < 80; i++) seen.push(read(list[i % 4]));
              log.push(seen.slice(0, 4).join() + (seen.every((v, i) => v === seen[i % 4]) ? "" : " changed"));
              if (round % 3 === 0) { let junk = []; for (let i = 0; i < 600; i++) junk = [junk, { i }].slice(-1); log.push(junk.length); }
              const later = [new Own(7), new Plain(8), new Deep(9)];
              log.push([...later, ...list].map(read).join(), later[2].name());
            }
            // The prototype of a Swift object that script code changes.
            { const a = new Machine(10), b = new Machine(11); fill(50); Object.setPrototypeOf(a, { get speed() { return "changed"; } }); for (let i = 0; i < 60; i++) { read(a); read(b); }
              log.push(read(a), read(b)); Object.setPrototypeOf(a, Machine.prototype); log.push(read(a), read(b), fill(20)); }
            // Prototypes of other kinds, prototypes that cannot get properties, and prototypes that change later.
            { const a = new Machine(12), b = new Machine(13), later = {}, fn = () => 0, list = [1];
              fn.speed = "function"; list.speed = "array";
              const frozen = [1, 2].map((n) => Object.freeze({ get speed() { return "frozen" + n; } }));
              const all = [frozen[0], null, frozen[1], fn, list, later, new Proxy({}, { get: (t, k) => k === "speed" ? "proxy" : t[k] }), Machine.prototype];
              for (let k = 0; k < 2; k++) for (const p of all) { Object.setPrototypeOf(a, p); let v; for (let i = 0; i < 30; i++) { v = read(a); if (read(b) !== 13) log.push("wrong"); } log.push(String(v) + (Object.getPrototypeOf(a) === p)); }
              Object.setPrototypeOf(a, later); for (let i = 0; i < 30; i++) read(a);
              later.speed = "later"; log.push(read(a), read(b)); delete later.speed; log.push(String(read(a)), read(b));
              log.push(Reflect.ownKeys(later).length, JSON.stringify(later), Reflect.ownKeys(frozen[0]).join()); }
            log.join("|");
            """
        let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        vm.heap.gcStress = gcStress
        try vm.registerClass(Machine.self, named: "Machine") { cls in
            cls.constructor { (speed: Double) in Machine(speed: speed) }
            try cls.property("speed", keyPath: \Machine.speed)
        }
        let result: JSValue
        if mode == "AOT" {
            let (value, library) = try vm.evaluateAOT(script, ubsan: true)
            defer { withExtendedLifetime(library) {} }
            result = value
        } else {
            result = try vm.evaluate(script)
        }
        var expected = ["true", "true", "2"]
        for round in 0..<12 {
            expected.append("3,own\(round),5,6")
            if round % 3 == 0 { expected.append("1") }
            expected += ["own\(round),8,9,3,own\(round),5,6", "plain\(round)"]
        }
        expected += ["changed", "11", "10", "11", "20"]
        for _ in 0..<2 { expected += ["frozen1true", "undefinedtrue", "frozen2true", "functiontrue", "arraytrue", "undefinedtrue", "proxytrue", "12true"] }
        expected += ["later", "13", "undefined", "13", "0", "{}", "speed"]
        let difference = textDifference(vm.readString(result)?.replacing("|", with: "\n"), expected.joined(separator: "\n"))
        #expect(difference == nil)
    }

    // The classes of a round die in a major GC, and prototypes of the next round get their offsets (`LLP 0003#shapes-of-swift-objects`).
    @Test("a prototype at the offset of a dead prototype has a shape of its own")
    func reusedOffsets() throws {
        let vm = JSVM(nurseryBytes: 65_536, oldSemiSpaceBytes: 8 * 1024 * 1024)
        try vm.registerClass(Machine.self, named: "Machine") { cls in
            cls.constructor { (speed: Double) in Machine(speed: speed) }
            try cls.property("speed", keyPath: \Machine.speed)
        }
        _ = try vm.evaluate("""
            let list = [], wrong = 0;
            const read = (o) => o.speed;
            function make(own, n) {
              const C = own ? class extends Machine { get speed() { return 'own' + n; } } : class extends Machine { get other() { return n; } };
              return new C(n);
            }
            function round(own) {
              list = [];
              for (let i = 0; i < 20; i++) list.push(make(own, i));
              for (let k = 0; k < 3; k++) list.forEach((o, i) => { if (read(o) !== (own ? 'own' + i : i)) wrong++; });
            }
            """)
        for number in 0..<12 {
            _ = try vm.evaluate("round(\(number % 2 == 1)); list = [];")
            try vm.collectMajorGC()
        }
        #expect(try vm.evaluate("wrong").asNumber == 0)
    }
}
