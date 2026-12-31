@_spi(ChamoisInternal) import Chamois
import ChamoisCompile
import ChamoisCore
@testable @_spi(ChamoisInternal) import ChamoisVM
import Testing

// Own properties of objects that are not plain objects (LLP 0003, Property Holders): objects of Swift classes, objects of
// the Web globals, typed arrays, buffers, arrays, functions, and others. `Gauge` is a Swift class here. For the expected
// strings, Node.js ran the same program with a JavaScript class of the same form.

private let script = #"""
    const lines = [];
    const kinds = {
      gauge: () => new Gauge(2), headers: () => new Headers({ a: "1" }), url: () => new URL("http://a/b"), encoder: () => new TextEncoder(),
      typed: () => new Uint8Array(0), buffer: () => new ArrayBuffer(4), view: () => new DataView(new ArrayBuffer(4)), array: () => [], fn: () => function f() {},
      arrow: () => () => 1, klass: () => class A {}, native: () => Math.max.bind(null), map: () => new Map(), regexp: () => /a/, args: () => (function () { return arguments; })(),
    };
    const programs = {
      define: (o) => { Object.defineProperty(o, "x", { value: 1, enumerable: true, configurable: true, writable: true }); o.y = 2; return [o.x, "x" in o, Object.hasOwn(o, "x"), own(o), Object.keys(o)]; },
      descriptors: (o) => { o.y = 1; Object.defineProperty(o, "x", { value: 1 }); return ["x", "y", "z"].map((k) => JSON.stringify(Object.getOwnPropertyDescriptor(o, k))); },
      receiver: (o) => { const r = []; Object.defineProperty(o, "acc", { get() { r.push(this === o); return 7; }, set(v) { r.push(this === o, v); }, configurable: true }); o.acc = 4; r.push(o.acc, Reflect.get(o, "acc", {}), Reflect.set(o, "acc", 5)); return r; },
      getterOnly: (o) => { Object.defineProperty(o, "g", { get() { return 1; } }); o.g = 2; return o.g; },
      getterOnlyStrict: (o) => { "use strict"; Object.defineProperty(o, "g", { get() { return 1; } }); o.g = 2; return o.g; },
      setterOnly: (o) => { Object.defineProperty(o, "s", { set(v) { this.z = v; } }); o.s = 2; return [o.s, o.z]; },
      readOnly: (o) => { Object.defineProperty(o, "ro", { value: 5 }); o.ro = 6; return [o.ro, delete o.ro, Reflect.set(o, "ro", 1)]; },
      readOnlyStrict: (o) => { "use strict"; Object.defineProperty(o, "ro", { value: 5 }); o.ro = 6; },
      deleteStrict: (o) => { "use strict"; Object.defineProperty(o, "ro", { value: 5 }); return delete o.ro; },
      redefine: (o) => { Object.defineProperty(o, "ro", { value: 5 }); return [{ value: 5 }, { value: 6 }, { enumerable: true }].map((d) => Reflect.defineProperty(o, "ro", d)); },
      redefineKeepsValue: (o) => { o.k = 1; Object.defineProperty(o, "k", { enumerable: false }); return [JSON.stringify(Object.getOwnPropertyDescriptor(o, "k")), Object.keys(o)]; },
      symbols: (o) => { const s = Symbol("s"), n = Object.getOwnPropertySymbols(o).length; o[s] = 1; Object.defineProperty(o, Symbol.for("t"), { value: 2 }); return [o[s], o[Symbol.for("t")], Object.getOwnPropertySymbols(o).length - n]; },
      deletes: (o) => { o.a = 1; o.b = 2; return [delete o.a, o.a, "a" in o, own(o), delete o.zz]; },
      order: (o) => { o.z = 1; o.a = 2; o[Symbol("q")] = 3; o.m = 4; delete o.z; o.z = 5; return own(o); },
      preventExtensions: (o) => { o.a1 = 1; const r = [Object.isExtensible(o)]; Object.preventExtensions(o); o.b1 = 1; o.a1 = 2; r.push(Object.isExtensible(o), o.b1, o.a1, Reflect.defineProperty(o, "c1", { value: 1 }), Reflect.set(o, "d1", 1), Object.isSealed(o), Object.isFrozen(o), delete o.a1); o.a1 = 3; r.push(o.a1); return r; },
      preventExtensionsFirst: (o) => { Object.preventExtensions(o); o.b1 = 1; return [o.b1, own(o)]; },
      preventExtensionsStrict: (o) => { "use strict"; Object.preventExtensions(o); o.b1 = 1; },
      seal: (o) => { o.a1 = 1; Object.seal(o); o.a1 = 2; o.b1 = 3; return [Object.isSealed(o), Object.isFrozen(o), delete o.a1, o.a1, o.b1]; },
      sealStrict: (o) => { "use strict"; o.a1 = 1; Object.seal(o); delete o.a1; },
      freeze: (o) => { o.a1 = 1; globalThis.last = 0; Object.defineProperty(o, "acc", { get() { return 1; }, set(v) { globalThis.last = v; }, configurable: true }); Object.freeze(o); o.a1 = 2; o.b1 = 1; o.acc = 7; return [Object.isFrozen(o), Object.isSealed(o), Object.isExtensible(o), o.a1, o.b1, delete o.a1, globalThis.last]; },
      freezeStrict: (o) => { "use strict"; o.a1 = 1; Object.freeze(o); o.a1 = 2; },
      freezeEmpty: (o) => { Object.freeze(o); o.b1 = 1; return [Object.isFrozen(o), o.b1, Object.isExtensible(o), Reflect.setPrototypeOf(o, null), Reflect.setPrototypeOf(o, Object.getPrototypeOf(o))]; },
      notFrozen: (o) => { o.a = 1; Object.preventExtensions(o); return [Object.isFrozen(o), Object.isSealed(o)]; },
      child: (o) => { o.p = 1; Object.defineProperty(o, "ro", { value: 2 }); Object.defineProperty(o, "acc", { get() { return this === c; }, set(v) { this.w = v; }, configurable: true }); const c = Object.create(o); c.ro = 5; c.acc = 8; c.p = 3; return [c.p, o.p, "p" in c, c.ro, c.acc, c.w, Object.hasOwn(c, "w"), Object.hasOwn(o, "w"), Object.hasOwn(c, "ro")]; },
      childStrict: (o) => { "use strict"; Object.defineProperty(o, "ro", { value: 2 }); const c = Object.create(o); c.ro = 5; },
      childKeys: (o) => { o.p1 = 1; const c = Object.create(o), r = []; c.q1 = 2; for (const k in c) if (k === "p1" || k === "q1") r.push(k); return r; },
      grandchild: (o) => { o.p1 = 1; o.f = function () { return this === c; }; const c = Object.create(Object.create(o)); return [c.p1, c.f(), "f" in c, c.none]; },
      otherChildren: (o) => { o.p1 = 1; const a = [1], f = function () {}, b = new ArrayBuffer(1), g = new Gauge(1); for (const x of [a, f, b, g]) Object.setPrototypeOf(x, o); return [a.p1, a.length, f.p1, b.p1, g.p1, "p1" in g]; },
      hides: (o) => { const inherited = o.toString; Object.defineProperty(o, "toString", { value: () => "own", configurable: true }); const r = [String(o)]; delete o.toString; r.push(o.toString === inherited); return r; },
      json: (o) => { if (typeof o === "function") return "-"; Object.defineProperty(o, "toJSON", { value: () => "j", writable: true }); return JSON.stringify({ a: [o] }); },
      copies: (o) => { o.a = 1; Object.defineProperty(o, "h", { value: 1 }); Object.defineProperty(o, "g", { get() { return 3; }, enumerable: true }); const { a, ...rest } = o; return [{ ...o }, Object.assign({}, o), rest, Object.entries(o)].map((x) => JSON.stringify(x)); },
      assign: (o) => { Object.assign(o, { a: 1, b: 2 }); return own(o); },
      privateFields: (o) => { new Stamp(o); Stamp.write(o, 5); const r = [Stamp.has(o), Stamp.read(o), Stamp.has({}), own(o)]; try { new Stamp(o); } catch (e) { r.push(e.name); } return r; },
      privateFrozen: (o) => { new Stamp(o); Object.freeze(o); Stamp.write(o, 5); return [Stamp.read(o), Object.isFrozen(o)]; },
      fields: (o) => { new Fields(o); return own(o); },
      indexes: (o) => { if (o.length !== undefined) return "-"; o[3] = "i"; o[1] = "j"; o[0] = "h"; Object.defineProperty(o, 2, { value: "k", enumerable: true }); o.length = 4; return [o[2], o["1"], Object.keys(o), Array.from(o), Array.prototype.indexOf.call(o, "k"), Array.prototype.join.call(o, "-"), Array.prototype.includes.call(o, "j")]; },
      sparse: (o) => { if (o.length !== undefined) return "-"; o.length = 1000000; o[999999] = "z"; o[5] = "f"; return [Array.prototype.indexOf.call(o, "z"), Array.prototype.lastIndexOf.call(o, "f")]; },
      proxy: (o) => { const p = new Proxy(o, {}); p.k = 1; Object.defineProperty(p, "l", { value: 2, enumerable: true }); Object.freeze(p); return [own(p), o.k, o.l, Object.isFrozen(o)]; },
      reflectSet: (o) => { const r = {}; return [Reflect.set(o, "k", 1, r), r.k, o.k, Reflect.set({}, "k2", 5, o), o.k2, Reflect.set(o, "k", 1, 5)]; },
      many: (o) => { let s = 0; for (let i = 0; i < 40; i++) o["p" + i] = i; for (let i = 0; i < 40; i++) s += o["p" + i]; for (let i = 0; i < 40; i += 2) delete o["p" + i]; return [s, own(o).length, o.p1, o.p2]; },
      setPrototype: (o) => { o.a = 1; const p = { q: 9, get g9() { return this.a; }, set g9(v) { this.b = v; } }; Object.setPrototypeOf(o, p); o.g9 = 3; return [o.a, o.q, o.g9, o.b, Object.getPrototypeOf(o) === p]; },
      collected: (o) => { o.a = { v: 1 }; Object.defineProperty(o, "f", { get() { return { v: this.a.v + 1 }; }, configurable: true }); const keep = []; for (let i = 0; i < 40; i++) keep.push({ i, s: "x" + i }); o.a.v += keep.length; return [o.a.v, o.f.v]; },
    };
    class Ground { constructor(o) { return o; } }
    class Stamp extends Ground { #v = 1; static has(o) { return #v in o; } static read(o) { return o.#v; } static write(o, v) { o.#v = v; } }
    class Fields extends Ground { v = 1; ["w" + 1] = 2; }
    const base = {}; for (const kind in kinds) base[kind] = Reflect.ownKeys(kinds[kind]()).map(String);
    let current; const own = (o) => Reflect.ownKeys(o).map(String).filter((k) => !base[current].includes(k));
    const show = (r) => Array.isArray(r) ? r.map((x) => Array.isArray(x) ? "[" + x + "]" : String(x)).join(" ") : String(r);
    // One line for each result, and the kinds of objects that have it. The most common result has no kinds.
    for (const name in programs) {
      const results = new Map();
      for (current in kinds) { let r; try { r = show(programs[name](kinds[current]())); } catch (e) { r = "threw " + e.name; } results.set(r, [...(results.get(r) ?? []), current]); }
      const sorted = [...results].sort((a, b) => b[1].length - a[1].length);
      sorted.forEach(([r, names], i) => lines.push(name + (i ? " " + names : "") + ": " + r));
    }
    // Accessors of a class that own properties hide, at places that know the accessors.
    {
      const read = (o) => o.level, write = (o, v) => { o.level = v; }, call = (o) => o.twice(), total = (o) => o.sum;
      const plain = new Gauge(1), r = [];
      for (let i = 0; i < 300; i++) { write(plain, i); if (read(plain) !== i || call(plain) !== 2 * i || total(plain) !== i + 1) r.push("wrong " + i); }
      const other = new Gauge(3); other.note = "n"; write(other, 4); r.push(read(other), call(other), total(other), keys(other));
      Object.defineProperty(other, "level", { value: 50, writable: true, configurable: true }); r.push(read(other), call(other), total(other)); write(other, 60); r.push(read(other), call(other), read(plain));
      Object.defineProperty(other, "sum", { get() { return "own"; }, configurable: true }); r.push(total(other)); other.twice = () => "own"; r.push(call(other));
      delete other.level; delete other.sum; delete other.twice; r.push(read(other), call(other), total(other)); write(other, 9); r.push(read(other), keys(other));
      const early = new Gauge(5); early.extra = 1; const extra = (o) => o.extra, setExtra = (o, v) => { o.extra = v; };
      Object.defineProperty(Gauge.prototype, "extra", { get() { return "proto"; }, set(v) { this.note = v; }, configurable: true });
      const late = new Gauge(6); for (let i = 0; i < 300; i++) { setExtra(late, i); extra(late); } setExtra(early, 77); r.push(extra(early), extra(late), late.note, early.note); delete Gauge.prototype.extra;
      r.push(extra(late), extra(early)); lines.push("hidden accessors: " + r.join(" "));
      function keys(o) { return "[" + Reflect.ownKeys(o) + "]"; }
    }
    // Script classes that extend classes in Swift.
    {
      class Meter extends Gauge { unit = "bar"; #count = 0; static made = 0; static set limit(v) { this.max = v; Meter.self = this; } constructor(v) { super(v); this.id = ++Meter.made; } get label() { return this.level + this.unit; } set label(v) { this.level = parseInt(v); this.unit = v.slice(-3); } tick() { return ++this.#count; } }
      const a = new Meter(3), b = new Meter(4), r = []; for (let i = 0; i < 200; i++) { a.tick(); b.label = i + "psi"; } Meter.limit = 8;
      r.push(a.unit, a.id, a.label, a.tick(), b.label, b.level, b.tick(), JSON.stringify(a), Object.keys(b), Meter.max, Meter.self === Meter, Object.keys(Meter), a instanceof Gauge);
      class Query extends URLSearchParams { extra = 1; add(k, v) { this.append(k, v); this.extra++; return this; } } const q = new Query("a=1").add("b", 2).add("c", 3); r.push(String(q), q.extra, Object.keys(q), q.size);
      lines.push("classes: " + r.join(" "));
    }
    // Accessors of functions and arrays.
    {
      const r = []; class S { static #v = 1; static get v() { return this === S ? S.#v : "other"; } static set v(x) { r.push(this === S); S.#v = x; } } class T extends S {}
      for (let i = 0; i < 200; i++) S.v = i; r.length = 0; S.v = 5; T.v = 6; r.push(S.v, T.v, Object.hasOwn(T, "v"), Reflect.get(S, "v", T));
      const fnDescriptor = (f) => JSON.stringify(Object.getOwnPropertyDescriptor(f, "prototype"), (k, v) => k === "value" ? "p" : v); r.push(fnDescriptor(function () {}), fnDescriptor(Object.freeze(function () {})), fnDescriptor(class {}));
      Object.defineProperty(Array.prototype, "tail", { get() { return this[this.length - 1]; }, set(v) { r.push("set", v); }, configurable: true }); const list = Object.freeze([1, 2]); list.tail = 9; r.push(list.tail); delete Array.prototype.tail;
      lines.push("functions: " + r.join(" "));
    }
    lines.join("\n");
    """#

private let expected = #"""
    define: 1 true true [x,y] [x,y]
    descriptors: {"value":1,"writable":false,"enumerable":false,"configurable":false} {"value":1,"writable":true,"enumerable":true,"configurable":true} undefined
    receiver: true 4 true false true 5 7 7 true
    getterOnly: 1
    getterOnlyStrict: threw TypeError
    setterOnly: undefined 2
    readOnly: 5 false false
    readOnlyStrict: threw TypeError
    deleteStrict: threw TypeError
    redefine: true false false
    redefineKeepsValue: {"value":1,"writable":true,"enumerable":false,"configurable":true} []
    symbols: 1 2 2
    deletes: true undefined false [b] true
    order: a m z Symbol(q)
    preventExtensions: true false undefined 2 false false false false true undefined
    preventExtensionsFirst: undefined []
    preventExtensionsStrict: threw TypeError
    seal: true false false 2 undefined
    sealStrict: threw TypeError
    freeze: true true false 1 undefined false 7
    freezeStrict: threw TypeError
    freezeEmpty: true undefined false false true
    notFrozen: false false
    child: 3 1 true 2 true 8 true false false
    childStrict: threw TypeError
    childKeys: q1 p1
    grandchild: 1 true true undefined
    otherChildren: 1 1 1 1 1 true
    hides: own true
    json: {"a":["j"]}
    json fn,arrow,klass,native: -
    copies: {"a":1,"g":3} {"a":1,"g":3} {"g":3} [["a",1],["g",3]]
    assign: a b
    privateFields: true 5 false [] TypeError
    privateFrozen: 5 true
    fields: v w1
    indexes: -
    indexes gauge,url,encoder,buffer,view,regexp: k j [0,1,2,3,length] [h,j,k,i] 2 h-j-k-i true
    indexes headers: k j [0,1,2,3,length] [a,1] 2 h-j-k-i true
    indexes map: k j [0,1,2,3,length] [] 2 h-j-k-i true
    sparse: 999999 5
    sparse typed,array,fn,arrow,klass,native,args: -
    proxy: [k,l] 1 2 true
    reflectSet: true 1 undefined true 5 false
    many: 780 20 1 undefined
    setPrototype: 1 9 1 3 true
    collected: 41 42
    hidden accessors: 4 8 5 [note] 50 8 5 60 8 299 own own 4 8 5 9 [note] 77 proto 299   77
    classes: bar 1 3bar 201 199psi 199 1 {"unit":"bar","id":1} unit,id 8 true made,max,self true a=1&b=2&c=3 3 extra 3
    functions: true false 6 other false other {"value":"p","writable":true,"enumerable":false,"configurable":false} {"value":"p","writable":false,"enumerable":false,"configurable":false} {"value":"p","writable":false,"enumerable":false,"configurable":false} set 9 2
    """#

private final class Gauge {
    var level: Double
    init(level: Double) { self.level = level }
}

/// A class with the same layout as `FastGauge`, but with a reference where that class has a number.
private final class Box {
    var content: AnyObject = Gauge(level: 1)
}

private final class FastGauge {
    var level: Double = 1
}

private func addFastClasses(to vm: JSVM) throws {
    try vm.registerClass(FastGauge.self, named: "FastGauge") { cls in
        cls.constructor { FastGauge() }
        try cls.fastProperty(
            "level",
            get: { JSValue.number(Unmanaged<FastGauge>.fromOpaque($0!).takeUnretainedValue().level).raw },
            set: { Unmanaged<FastGauge>.fromOpaque($0!).takeUnretainedValue().level = JSValue(raw: $1).asNumber ?? -1 }
        )
    }
    try vm.registerClass(Box.self, named: "Box") { cls in cls.constructor { Box() } }
}

private func addGauge(to vm: JSVM) throws {
    try vm.registerClass(Gauge.self, named: "Gauge") { cls in
        cls.constructor { (level: Double) in Gauge(level: level) }
        try cls.property("level", keyPath: \Gauge.level)
        try cls.property("sum", get: { $0.level + 1 })
        try cls.method("twice") { (gauge: Gauge) -> Double in gauge.level * 2 }
    }
}

@Suite("Property holders")
struct PropertyHolderTests {
    @Test("objects of all kinds keep, protect, and list their own properties as in Node.js")
    func matchesNode() throws {
        try checkInAllModes(script, expected: expected, name: "property_holders") { vm in
            try vm.installWebGlobals()
            try addGauge(to: vm)
        }
    }

    @Test("forks and rollbacks keep the own properties of Swift objects")
    func savedState() throws {
        for gcStress in [false, true] {
            let vm = JSVM(nurseryBytes: 16_384)
            try addGauge(to: vm)
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate("""
                var a = new Gauge(1); a.x = 1; Object.defineProperty(a, "level", { value: 5, configurable: true });
                var b = Object.freeze(Object.assign(new Gauge(2), { y: { z: 3 } }));
                var show = () => JSON.stringify([a, a.level, b, b.level, Object.isFrozen(b), Reflect.ownKeys(a)]);
                """)
            let first = #"[{"x":1},5,{"y":{"z":3}},2,true,["x","level"]]"#
            let checkpoint = try vm.checkpoint()
            _ = try vm.evaluate("a.x = 2; a.w = 3; delete a.level; a.level = 7; b.y.z = 4")
            let second = #"[{"x":2,"w":3},7,{"y":{"z":4}},2,true,["x","w"]]"#
            #expect(vm.readString(try vm.evaluate("show()")) == second)
            let fork = try checkpoint.fork()
            #expect(fork.readString(try fork.evaluate("show()")) == first)
            try vm.rollback(to: checkpoint)
            #expect(vm.readString(try vm.evaluate("show()")) == first)
        }
    }

    @Test("fast accessors of a Swift class accept only objects of this class")
    func fastAccessors() throws {
        try checkInAllModes(#"""
            const attempt = (f) => { try { return f(); } catch (e) { return "threw"; } };
            const read = (o) => o.level, write = (o, v) => { "use strict"; o.level = v; return "done"; };
            const gauge = new FastGauge(), out = [];
            for (let i = 0; i < 300; i++) { write(gauge, i); if (read(gauge) !== i) out.push("wrong"); }
            const box = new Box(); Object.setPrototypeOf(box, FastGauge.prototype);
            const others = [box, Object.create(gauge), Object.create(FastGauge.prototype), FastGauge.prototype, Object.setPrototypeOf([1], FastGauge.prototype), Object.setPrototypeOf(new ArrayBuffer(8), gauge)];
            for (const o of others) out.push(attempt(() => read(o)), attempt(() => write(o, 5)), attempt(() => Reflect.get(gauge, "level", o)), attempt(() => Reflect.set(gauge, "level", 7, o)));
            out.push(read(gauge), Reflect.set(gauge, "level", 8), read(gauge));
            const { get, set } = Object.getOwnPropertyDescriptor(FastGauge.prototype, "level"); out.push(typeof get, typeof set, get.call(gauge), set.call(gauge, 9), read(gauge), attempt(() => get.call(box)));
            const proxy = new Proxy(gauge, {}); write(gauge, 10); out.push(attempt(() => proxy.level), attempt(() => { proxy.level = 11; return read(gauge); }));
            class Child extends FastGauge { note = 1; } const child = new Child(); for (let i = 0; i < 300; i++) { write(child, i); if (read(child) !== i) out.push("wrong"); } out.push(Object.keys(child));
            Object.defineProperty(child, "level", { value: "own", writable: true }); out.push(read(child)); write(child, "new"); out.push(read(child), read(gauge));
            out.join(" ");
            """#, expected: "threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw threw 299 true 8 function function 8  9 threw threw threw note own new 10", name: "fast_accessors", setup: addFastClasses)
    }
}
