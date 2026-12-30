import CChamoisABI
import Chamois
@testable import ChamoisVM
import Testing

// Method calls of compiled code (`LLP 0003#calls-of-builtins-from-compiled-code`): sites that see receivers of all kinds,
// methods that change, `call`, `apply`, and `bind`, getters, the `size` of collections, arguments that allocate, and too
// many nested calls. A second program calls methods on global names. The expected strings come from Node.js.
private let methodCallScript = #"""
    const out = [];
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : typeof v === "bigint" ? v + "n" : typeof v === "function" ? "function" : Object.is(v, -0) ? "-0" : Array.isArray(v) ? "[" + v.map(str).join() + "]" : String(v);
    // Runs `f` many times, so that the caches are warm, and writes each different result with its count.
    function runs(name, n, f) { let last, count = 0; const parts = []; for (let i = 0; i < n; i++) { let v; try { v = str(f(i)); } catch (e) { v = e && e.name || "thrown " + str(e); } if (v === last) count++; else { if (count) parts.push(last + "*" + count); last = v; count = 1; } } parts.push(last + "*" + count); out.push(name + " " + parts.join(" ")); }
    // Calls `f` for each number below `n`, `rounds` times. Each round must give the same results, which are written once.
    function rounds(name, n, rounds, f) { const texts = new Set(); for (let r = 0; r < rounds; r++) { const parts = []; for (let i = 0; i < n; i++) { let v; try { v = str(f(i)); } catch (e) { v = e && e.name || "thrown " + str(e); } parts.push(v); } texts.add(parts.join(" ")); } out.push(name + " " + [...texts].join(" DIFFERS ")); }

    // One site for each number of arguments sees receivers of all kinds.
    const site0 = (o) => o.meth();
    const site1 = (o, a) => o.meth(a);
    const site3 = (o, a, b, c) => o.meth(a, b, c);
    const site9 = (o, a) => o.meth(a, 1, 2, 3, 4, 5, 6, 7, 8);
    const unused = (o, a) => { o.meth(a); return a; };
    function siteLoop(o, n) { let s = ""; for (let i = 0; i < n; i++) s += o.meth(i, n) + ";"; return s; }
    const list = (...a) => a.length + ":" + a.map((v) => typeof v === "object" ? "object" : String(v)).join("|");
    function sloppy(a, b) { return typeof this + "," + a + "," + b + "," + arguments.length; }
    function strict(a, b) { "use strict"; return typeof this + "," + a + "," + b + "," + arguments.length; }
    class Base { meth(a, b) { return "base" + a + b + (this.x ?? ""); } static meth(a) { return "static" + a + this.name; } }
    class Derived extends Base { constructor() { super(); this.x = 5; } meth(a, b) { return "derived" + super.meth(b, a); } }
    class Plain extends Base { constructor() { super(); this.x = 6; } }
    class Accessor { get meth() { const l = []; for (let k = 0; k < 20; k++) l.push({ k }); return (a, b) => "got" + a + b + l[19].k + (this instanceof Accessor); } }
    class Throwing { get meth() { throw new RangeError("get"); } }
    const wide = {}; for (let k = 0; k < 60; k++) wide["p" + k] = k; wide.meth = function (a) { return "wide" + a + this.p59; };
    const wideNative = {}; for (let k = 0; k < 60; k++) wideNative["q" + k] = k; wideNative.meth = Math.max;
    const dictionary = {}; for (let k = 0; k < 60; k++) dictionary["d" + k] = k; for (let k = 0; k < 40; k++) delete dictionary["d" + k]; dictionary.meth = (a) => "dictionary" + a;
    const nativeProto = Object.create({ meth: Math.min });
    const withProps = [1, 2]; withProps.meth = (a) => "array" + a;
    const ownFn = function () {}; ownFn.meth = function (a) { return "fn" + a + (this === ownFn); };
    const makeTagged = (t) => ({ t, meth(a, b) { return this.t + a + b; } });
    const receivers = {
      own: { meth: (a, b) => "own" + a + b }, tagged: makeTagged("t"), ownLater: { x: 1, y: 2, z: 3, meth: list }, native: { meth: Math.max }, nativeProto, wide, wideNative, dictionary,
      base: new Base(), derived: new Derived(), plain: new Plain(), statics: Base, inherited: Derived, accessor: new Accessor(), throwing: new Throwing(),
      withProps, ownFn, bound: { meth: list.bind(null, "b1", "b2") }, boundNative: { meth: Math.max.bind(null, 3) }, proxy: new Proxy({ meth: (a) => "proxy" + a }, {}),
      trap: new Proxy({}, { get: (t, k) => (...a) => String(k) + a.length }), none: { x: 1 }, number: { meth: 5 }, nil: { meth: null }, ctor: { meth: Base }, callableProxy: { meth: new Proxy(list, {}) },
      nullProto: Object.assign(Object.create(null), { meth: strict }), sloppy: { meth: sloppy }, map: Object.assign(new Map(), { meth: (a) => "map" + a }), date: Object.assign(new Date(0), { meth: Date.prototype.getTime }),
      generator: { *meth(a) { yield a; } }, frozen: Object.freeze({ meth: (a) => "frozen" + a }), undef: undefined, nul: null, zero: 0, text: "s",
    };
    const names = Object.keys(receivers);
    for (const n of names) runs(n, 24, (i) => { const o = receivers[n], r = [site0(o), site1(o, 0), site3(o, 1, 2, 3), site9(o, -4), unused(o, 7), siteLoop(o, 2)]; return r.map((v) => typeof v === "object" ? "object" : v); });
    rounds("all receivers", names.length, 6, (i) => { const o = receivers[names[(i * 7) % names.length]]; const v = site1(o, i % 3); return typeof v === "object" ? "object" : v; });

    // Methods on the prototypes of built-in objects and of primitive values.
    Object.defineProperty(Object.prototype, "meth", { value: function (a, b) { "use strict"; return "O" + typeof this + a + b; }, writable: true, configurable: true });
    const all = [[1, 2], "text", "ż" + "x".repeat(30), 5, 1.5, true, 7n, Symbol("s"), () => 1, function () {}, class {}, Math.max, Math, JSON, new Map(), new Set(), /a/g, new Date(0), new Uint8Array(2), Promise.resolve(), new Error("e"), {}, Object.create(null), [1.5], [], globalThis, list.bind(null)];
    rounds("inherited from Object.prototype", all.length, 4, (i) => site3(all[i % all.length], i % 2, "b", 0));
    for (const [k, p] of [["array", Array.prototype], ["string", String.prototype], ["number", Number.prototype], ["function", Function.prototype], ["map", Map.prototype], ["regexp", RegExp.prototype]]) {
      p.meth = function (a) { return k + typeof this + a; }; rounds("method of " + k, all.length, 3, (i) => site1(all[i % all.length], i % 2));
    }
    for (const p of [Array.prototype, String.prototype, Number.prototype, Function.prototype, Map.prototype, RegExp.prototype]) delete p.meth;
    rounds("methods removed", all.length, 2, (i) => site1(all[i % all.length], i % 2));
    delete Object.prototype.meth;
    runs("no method", all.length, (i) => site1(all[i], 1));

    // The method changes while the site is warm.
    function Changed(v) { this.v = v; }
    Changed.prototype.meth = function (a, b) { return "first" + a + b + this.v; };
    var changed = { a: new Changed(1), b: new Changed(2) };
    runs("changed methods", 260, (i) => {
      const o = i % 2 ? changed.a : changed.b;
      switch (i) {
        case 20: Changed.prototype.meth = function (a) { return "second" + a + this.v; }; break;
        case 40: changed.a.meth = (a) => "shadow" + a; break;
        case 60: delete changed.a.meth; break;
        case 80: Object.defineProperty(Changed.prototype, "meth", { get() { return Math.max; }, configurable: true }); break;
        case 100: Object.defineProperty(Changed.prototype, "meth", { value: Math.min, configurable: true, writable: true }); break;
        case 120: Object.setPrototypeOf(changed.b, { meth: () => "other prototype" }); break;
        case 140: delete Changed.prototype.meth; break;
        case 160: Object.prototype.meth = () => "from Object"; break;
        case 180: delete Object.prototype.meth; Changed.prototype.meth = list; break;
        case 200: changed.a.other = 1; changed.b.meth = 5; break;
        case 220: changed.b.meth = strict; break;
        case 240: Object.freeze(Changed.prototype); Object.freeze(changed.b); break;
      }
      return site3(o, 4, 5, 6);
    });

    // `call`, `apply`, and `bind` of functions of all kinds.
    const callIt = (f, t, a, b) => f.call(t, a, b);
    const call0 = (f) => f.call();
    const call1 = (f, t) => f.call(t);
    const callMany = (f) => f.call(1, 2, 3, 4, 5, 6, 7, 8, 9, 10);
    const applyIt = (f, t, a) => f.apply(t, a);
    function* gen(a) { yield a; }
    const targets = [list, sloppy, strict, Math.max, Array.prototype.slice, String.prototype.charAt, Base, gen, list.bind(1, 2), Object.prototype.toString, function (a) { return arguments[1] + a; }, (a) => a, (...r) => r.length, new Proxy(list, {}), Function.prototype.call, Object.keys, async (a) => a, String, Number, Array];
    const text = (v) => typeof v === "object" ? v === null ? "null" : Object.prototype.toString.call(v) + (Array.isArray(v) ? v.join() : "") : v;
    const attempt = (f) => { try { return text(f()); } catch (e) { return e.name; } };
    rounds("call", targets.length, 3, (i) => { const f = targets[i % targets.length]; return [attempt(() => callIt(f, "abc", 1, 2)), attempt(() => call0(f)), attempt(() => call1(f, [3, 4])), attempt(() => callMany(f)), attempt(() => callIt(f, null, { x: 1 }, 2))]; });
    rounds("apply", targets.length, 3, (i) => { const f = targets[i % targets.length]; return [attempt(() => applyIt(f, "abc", [1, 2])), attempt(() => applyIt(f, [5, 6])), attempt(() => applyIt(f, 1, { length: 2, 0: 7 })), attempt(() => applyIt(f, 1, 5)), attempt(() => applyIt(f, null, new Array(30).fill(2)))]; });
    rounds("call of a call", 2, 20, (i) => [Function.prototype.call.call(list, 1, 2, 3), list.call.call(strict, "t", i % 2), Function.prototype.call.apply(strict, [5, 6]), list.apply.call(sloppy, 1, [2]), Reflect.apply(list.call, strict, [1, 2, 3])]);
    rounds("call of other values", 6, 4, (i) => { const f = [5, "s", {}, null, undefined, { call: () => "own call" }][i % 6]; return callIt(f, 1, 2, 3); });
    rounds("own call and apply", 12, 4, (i) => { const f = (a) => "f" + a; if (i % 4 === 1) f.call = (t, a) => "mine" + a; if (i % 4 === 2) Object.setPrototypeOf(f, { call: () => "proto call" }); if (i % 4 === 3) f.x = 1; return callIt(f, 0, i % 3); });
    rounds("bind", 5, 8, (i) => { const g = targets[i % 5].bind("t", 1); return [attempt(() => g(2)), attempt(() => g.call(5, 3)), g.name === "bound " + targets[i % 5].name, attempt(() => applyIt(g, 0, [4, 5, 6]))]; });

    // Getters in reads of compiled code, and the `size` of collections.
    const readX = (o) => o.x;
    const readSize = (o) => o.size;
    let calls = 0;
    class Getters { constructor(v) { this.v = v; } get x() { calls++; return this.v + 1; } get size() { return "g" + this.v; } }
    class Allocating { get x() { const l = []; for (let k = 0; k < 30; k++) l.push([k, { k }]); return l[29][1].k + l.length; } }
    class SubMap extends Map { get x() { return this.size * 2; } }
    class OwnSize extends Set { get size() { return super.size + 100; } }
    const strictGetter = { get x() { "use strict"; return typeof this; } }, sloppyGetter = { get x() { return typeof this; } };
    const withGetter = [new Getters(1), new Getters(2.5), new Allocating(), new SubMap([[1, 1]]), strictGetter, sloppyGetter, { get x() { throw new TypeError("x"); } }, { x: 1 }, { __proto__: { get x() { return this.y; } }, y: 9 }, [1], "t", 5, { set x(v) {} }, Object.defineProperty([], "x", { get: Date.prototype.getTimezoneOffset }), Object.defineProperty(() => 1, "x", { get() { return typeof this; } }), new Proxy(new Getters(3), {})];
    rounds("getters", withGetter.length, 4, (i) => readX(withGetter[(i * 5) % withGetter.length]));
    Object.defineProperty(Object.prototype, "x", { get: Object.getOwnPropertyDescriptor(strictGetter, "x").get, configurable: true });
    rounds("getters of primitive values", 10, 6, (i) => readX([5, "s", true, 1n, Symbol(), [], () => 1, null, {}, Math][i % 10]));
    delete Object.prototype.x;
    const sized = [new Map([[1, 1], [2, 2]]), new Set([1]), new SubMap([[1, 1]]), new OwnSize([1, 2]), new Getters(4), { size: 7 }, new WeakMap(), [], Map.prototype, Object.create(new Map()), Object.assign(new Map(), { y: 1 })];
    runs("size", sized.length * 4, (i) => { const o = sized[i % sized.length]; if (i % sized.length === 0) o.set(i, i); if (i % sized.length === 1) o.delete(1); return readSize(o); });
    runs("size in a loop", 20, () => { const m = new Map(), s = new Set(); let t = 0; for (let k = 0; k < 40; k++) { m.set(k, { k }); s.add("k" + (k % 7)); t += m.size + s.size; } return [t, m.get(39).k]; });
    out.push("calls of the getter " + calls);

    // Many arguments, arguments that are calls, and results that must live across a GC.
    const many = { meth() { let s = 0; for (let k = 0; k < arguments.length; k++) s += arguments[k].v; return s; }, few(a, b) { return a.v + b.v; }, pair(a, b) { return { a, b, c: [a, b] }; } };
    const box = (v) => ({ v });
    rounds("arguments that allocate", 3, 20, (i) => [many.meth(box(1), box(i % 3), box(3), box(4), box(5), box(6), box(7), box(8), box(9), box(10), box(11), box(12)), many.few(many.pair(box(1), box(2)).a, many.pair(box(3), box(4)).c[1]), many.pair(box("x"), many.pair(box("y"), box("z"))).b.c[1].v]);
    runs("evaluation order", 40, () => { const log = []; const o = { get meth() { log.push("get"); return (...a) => { log.push("call"); return a.length; }; } }; const arg = (n) => { log.push(n); return n; }; o.meth(arg(1), arg(2)); try { o.missing(arg(3)); } catch (e) { log.push(e.name); } return log; });

    // Too many nested calls through each kind of call.
    const deep = { a(n) { return this.a(n + 1); }, b(n) { return deep.b.call(this, n + 1); }, c(n) { return deep.c.apply(this, [n + 1]); }, get d() { return this.d; }, e(n) { return [n].map((v) => this.e(v + 1)); }, f: null };
    deep.f = function (n) { return deep.f(n + 1); }.bind(deep);
    for (const k of ["a", "b", "c", "e", "f"]) runs("too deep " + k, 2, () => deep[k](0));
    runs("too deep getter", 2, () => deep.d);

    // A long function without a loop has the shortest code for each call.
    function long(o, s, l, m) {
      const r = [];
      r.push(o.meth(1, 2)); r.push(s.slice(1, 3)); r.push(s.indexOf("c")); r.push(s.toUpperCase()); r.push(s.replace(/b/, "-")); r.push(s.split("").length); r.push(l.concat([9]).length); r.push(l.includes(2)); r.push(l.indexOf(3)); r.push(l.join("+"));
      r.push(m.get("a")); r.push(m.has("b")); r.push(m.set("c", 3).size); r.push(m.delete("c")); r.push(Math.max(1, 2, 3)); r.push(Math.min(4, 5)); r.push(Math.abs(-3)); r.push(Math.floor(2.5)); r.push(Math.hypot(3, 4)); r.push(Object.keys({ a: 1, b: 2 }).length);
      r.push(Object.assign({}, { z: 1 }).z); r.push(Array.isArray(l)); r.push(Array.from(m).length); r.push(JSON.stringify({ a: [1] })); r.push(JSON.parse("[1,2]").length); r.push(l.map((v) => v * 2).join()); r.push(l.filter((v) => v > 1).length); r.push(l.reduce((a, b) => a + b, 0)); r.push([3, 1, 2].sort().join()); r.push([...m.keys()].join());
      r.push(list.call(1, 2, 3)); r.push(list.apply(1, [2, 3])); r.push(list.bind(1, 2)(3)); r.push(/c/.test(s)); r.push(/(b)/.exec(s)[1]); r.push(s.charCodeAt(0)); r.push((255).toString(16)); r.push((1.005).toFixed(2)); r.push(String.fromCharCode(65)); r.push(l.slice().reverse().join());
      /a/g.exec(s); s.replace("a", "b"); l.meth; r.push(typeof o.none); r.push(o.hasOwnProperty("t")); r.push(Object.prototype.toString.call(l)); r.push(new Date(0).getTime()); r.push(Number("12").toString()); r.push(Reflect.ownKeys({ q: 1 }).join()); r.push(s.at(-1)); r.push(s.padStart(5, "*")); r.push(l.at(0)); r.push(l.flat().length);
      return r;
    }
    rounds("long function", 10, 3, (i) => long(i % 5 === 4 ? new Derived() : makeTagged("L" + (i % 2)), i % 3 ? "abc" : "abcż", [1, 2, 3], new Map([["a", 1], ["b", 2]])));

    // `lastIndex` of a RegExp when nothing uses the result of the call.
    rounds("unused results", 2, 15, (i) => { const r = i % 2 ? /a/g : /a/y; r.exec("aba"); const p = r.lastIndex; r.exec("bba"); const q = r.lastIndex; "aa".replace(r, () => { r.seen = 1; return ""; }); return [p, q, r.lastIndex, r.seen]; });
    out.join("\n");
    """#

private let methodCallExpected = #"""
    own ["ownundefinedundefined","own0undefined","own12","own-41",7,"own02;own12;"]*24
    tagged ["tundefinedundefined","t0undefined","t12","t-41",7,"t02;t12;"]*24
    ownLater ["0:","1:0","3:1|2|3","9:-4|1|2|3|4|5|6|7|8",7,"2:0|2;2:1|2;"]*24
    native [-Infinity,0,3,8,7,"2;2;"]*24
    nativeProto [Infinity,0,1,-4,7,"0;1;"]*24
    wide ["wideundefined59","wide059","wide159","wide-459",7,"wide059;wide159;"]*24
    wideNative [-Infinity,0,3,8,7,"2;2;"]*24
    dictionary ["dictionaryundefined","dictionary0","dictionary1","dictionary-4",7,"dictionary0;dictionary1;"]*24
    base ["baseundefinedundefined","base0undefined","base12","base-41",7,"base02;base12;"]*24
    derived ["derivedbaseundefinedundefined5","derivedbaseundefined05","derivedbase215","derivedbase1-45",7,"derivedbase205;derivedbase215;"]*24
    plain ["baseundefinedundefined6","base0undefined6","base126","base-416",7,"base026;base126;"]*24
    statics ["staticundefinedBase","static0Base","static1Base","static-4Base",7,"static0Base;static1Base;"]*24
    inherited ["staticundefinedDerived","static0Derived","static1Derived","static-4Derived",7,"static0Derived;static1Derived;"]*24
    accessor ["gotundefinedundefined19true","got0undefined19true","got1219true","got-4119true",7,"got0219true;got1219true;"]*24
    throwing RangeError*24
    withProps ["arrayundefined","array0","array1","array-4",7,"array0;array1;"]*24
    ownFn ["fnundefinedtrue","fn0true","fn1true","fn-4true",7,"fn0true;fn1true;"]*24
    bound ["2:b1|b2","3:b1|b2|0","5:b1|b2|1|2|3","11:b1|b2|-4|1|2|3|4|5|6|7|8",7,"4:b1|b2|0|2;4:b1|b2|1|2;"]*24
    boundNative [3,3,3,8,7,"3;3;"]*24
    proxy ["proxyundefined","proxy0","proxy1","proxy-4",7,"proxy0;proxy1;"]*24
    trap ["meth0","meth1","meth3","meth9",7,"meth2;meth2;"]*24
    none TypeError*24
    number TypeError*24
    nil TypeError*24
    ctor TypeError*24
    callableProxy ["0:","1:0","3:1|2|3","9:-4|1|2|3|4|5|6|7|8",7,"2:0|2;2:1|2;"]*24
    nullProto ["object,undefined,undefined,0","object,0,undefined,1","object,1,2,3","object,-4,1,9",7,"object,0,2,2;object,1,2,2;"]*24
    sloppy ["object,undefined,undefined,0","object,0,undefined,1","object,1,2,3","object,-4,1,9",7,"object,0,2,2;object,1,2,2;"]*24
    map ["mapundefined","map0","map1","map-4",7,"map0;map1;"]*24
    date [0,0,0,0,7,"0;0;"]*24
    generator ["object","object","object","object",7,"[object Generator];[object Generator];"]*24
    frozen ["frozenundefined","frozen0","frozen1","frozen-4",7,"frozen0;frozen1;"]*24
    undef TypeError*24
    nul TypeError*24
    zero TypeError*24
    text TypeError*24
    all receivers "own0undefined" "dictionary1" RangeError TypeError "map1" TypeError 0 "got1undefined19true" "meth1" "object,0,undefined,1" TypeError "wide259" "static0Derived" "proxy1" "object,2,undefined,1" TypeError 1 "static2Base" 3 "1:1" TypeError 0 "base1undefined6" "3:b1|b2|2" TypeError "frozen1" "1:2" "derivedbaseundefined05" "fn1true" TypeError "object" "t1undefined" "base2undefined" "array0" TypeError 0
    inherited from Object.prototype "Oobject0b" "Ostring1b" "Ostring0b" "Onumber1b" "Onumber0b" "Oboolean1b" "Obigint0b" "Osymbol1b" "Ofunction0b" "Ofunction1b" "Ofunction0b" "Ofunction1b" "Oobject0b" "Oobject1b" "Oobject0b" "Oobject1b" "Oobject0b" "Oobject1b" "Oobject0b" "Oobject1b" "Oobject0b" "Oobject1b" TypeError "Oobject1b" "Oobject0b" "Oobject1b" "Ofunction0b"
    method of array "arrayobject0" "Ostring1undefined" "Ostring0undefined" "Onumber1undefined" "Onumber0undefined" "Oboolean1undefined" "Obigint0undefined" "Osymbol1undefined" "Ofunction0undefined" "Ofunction1undefined" "Ofunction0undefined" "Ofunction1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" TypeError "arrayobject1" "arrayobject0" "Oobject1undefined" "Ofunction0undefined"
    method of string "arrayobject0" "stringobject1" "stringobject0" "Onumber1undefined" "Onumber0undefined" "Oboolean1undefined" "Obigint0undefined" "Osymbol1undefined" "Ofunction0undefined" "Ofunction1undefined" "Ofunction0undefined" "Ofunction1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" TypeError "arrayobject1" "arrayobject0" "Oobject1undefined" "Ofunction0undefined"
    method of number "arrayobject0" "stringobject1" "stringobject0" "numberobject1" "numberobject0" "Oboolean1undefined" "Obigint0undefined" "Osymbol1undefined" "Ofunction0undefined" "Ofunction1undefined" "Ofunction0undefined" "Ofunction1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" TypeError "arrayobject1" "arrayobject0" "Oobject1undefined" "Ofunction0undefined"
    method of function "arrayobject0" "stringobject1" "stringobject0" "numberobject1" "numberobject0" "Oboolean1undefined" "Obigint0undefined" "Osymbol1undefined" "functionfunction0" "functionfunction1" "functionfunction0" "functionfunction1" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" TypeError "arrayobject1" "arrayobject0" "Oobject1undefined" "functionfunction0"
    method of map "arrayobject0" "stringobject1" "stringobject0" "numberobject1" "numberobject0" "Oboolean1undefined" "Obigint0undefined" "Osymbol1undefined" "functionfunction0" "functionfunction1" "functionfunction0" "functionfunction1" "Oobject0undefined" "Oobject1undefined" "mapobject0" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" TypeError "arrayobject1" "arrayobject0" "Oobject1undefined" "functionfunction0"
    method of regexp "arrayobject0" "stringobject1" "stringobject0" "numberobject1" "numberobject0" "Oboolean1undefined" "Obigint0undefined" "Osymbol1undefined" "functionfunction0" "functionfunction1" "functionfunction0" "functionfunction1" "Oobject0undefined" "Oobject1undefined" "mapobject0" "Oobject1undefined" "regexpobject0" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" TypeError "arrayobject1" "arrayobject0" "Oobject1undefined" "functionfunction0"
    methods removed "Oobject0undefined" "Ostring1undefined" "Ostring0undefined" "Onumber1undefined" "Onumber0undefined" "Oboolean1undefined" "Obigint0undefined" "Osymbol1undefined" "Ofunction0undefined" "Ofunction1undefined" "Ofunction0undefined" "Ofunction1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" TypeError "Oobject1undefined" "Oobject0undefined" "Oobject1undefined" "Ofunction0undefined"
    no method TypeError*27
    changed methods "first452"*1 "first451"*1 "first452"*1 "first451"*1 "first452"*1 "first451"*1 "first452"*1 "first451"*1 "first452"*1 "first451"*1 "first452"*1 "first451"*1 "first452"*1 "first451"*1 "first452"*1 "first451"*1 "first452"*1 "first451"*1 "first452"*1 "first451"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "shadow4"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 "second42"*1 "second41"*1 6*20 4*20 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 4*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 TypeError*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "from Object"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 "other prototype"*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 TypeError*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1 "object,4,5,3"*1 "3:4|5|6"*1
    call ["2:1|2","0:","0:","9:2|3|4|5|6|7|8|9|10","2:object|2"] ["object,1,2,2","object,undefined,undefined,0","object,undefined,undefined,0","object,2,3,9","object,[object Object],2,2"] ["string,1,2,2","undefined,undefined,undefined,0","object,undefined,undefined,0","number,2,3,9","object,[object Object],2,2"] [2,-Infinity,-Infinity,10,NaN] ["[object Array]b","TypeError","[object Array]3,4","[object Array]","TypeError"] ["b","TypeError","3","","TypeError"] ["TypeError","TypeError","TypeError","TypeError","TypeError"] ["[object Generator]","[object Generator]","[object Generator]","[object Generator]","[object Generator]"] ["3:2|1|2","1:2","1:2","10:2|2|3|4|5|6|7|8|9|10","3:2|object|2"] ["[object String]","[object Undefined]","[object Array]","[object Number]","[object Null]"] [3,NaN,NaN,5,"2[object Object]"] [1,undefined,undefined,2,"[object Object]"] [2,0,0,9,2] ["2:1|2","0:","0:","9:2|3|4|5|6|7|8|9|10","2:object|2"] ["TypeError","TypeError","TypeError","TypeError","TypeError"] ["[object Array]","TypeError","TypeError","[object Array]","[object Array]x"] ["[object Promise]","[object Promise]","[object Promise]","[object Promise]","[object Promise]"] ["1","","","2","[object Object]"] [1,0,0,2,NaN] ["[object Array]1,2","[object Array]","[object Array]","[object Array]2,3,4,5,6,7,8,9,10","[object Array][object Object],2"]
    apply ["2:1|2","0:","2:7|undefined","TypeError","30:2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2"] ["object,1,2,2","object,undefined,undefined,0","object,7,undefined,2","TypeError","object,2,2,30"] ["string,1,2,2","object,undefined,undefined,0","number,7,undefined,2","TypeError","object,2,2,30"] [2,-Infinity,NaN,"TypeError",2] ["[object Array]b","[object Array]5,6","[object Array]","TypeError","TypeError"] ["b","5","","TypeError","TypeError"] ["TypeError","TypeError","TypeError","TypeError","TypeError"] ["[object Generator]","[object Generator]","[object Generator]","TypeError","[object Generator]"] ["3:2|1|2","1:2","3:2|7|undefined","TypeError","31:2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2"] ["[object String]","[object Array]","[object Number]","TypeError","[object Null]"] [3,NaN,NaN,"TypeError",4] [1,undefined,7,"TypeError",2] [2,0,2,"TypeError",30] ["2:1|2","0:","2:7|undefined","TypeError","30:2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2|2"] ["TypeError","TypeError","TypeError","TypeError","TypeError"] ["[object Array]","TypeError","[object Array]","TypeError","[object Array]"] ["[object Promise]","[object Promise]","[object Promise]","TypeError","[object Promise]"] ["1","","7","TypeError","2"] [1,0,7,"TypeError",2] ["[object Array]1,2","[object Array]","[object Array]7,","TypeError","[object Array]2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2"]
    call of a call ["2:2|3","string,0,undefined,1","number,6,undefined,1","object,2,undefined,1","number,2,3,2"] ["2:2|3","string,1,undefined,1","number,6,undefined,1","object,2,undefined,1","number,2,3,2"]
    call of other values TypeError TypeError TypeError TypeError TypeError "own call"
    own call and apply "f0" "mine1" "proto call" "f0" "f1" "mine2" "proto call" "f1" "f2" "mine0" "proto call" "f2"
    bind ["2:1|2","2:1|3",true,"4:1|4|5|6"] ["object,1,2,2","object,1,3,2",true,"object,1,4,4"] ["string,1,2,2","string,1,3,2",true,"string,1,4,4"] [2,3,true,6] ["[object Array]","[object Array]",true,"[object Array]"]
    getters 2 "object" undefined 4 "object" undefined "function" 2 9 TypeError 59 1 undefined 3.5 TypeError undefined
    getters of primitive values "number" "string" "boolean" "bigint" "symbol" "object" "function" TypeError "object" "object"
    size 3*1 0*1 1*1 102*1 "g4"*1 7*1 undefined*2 TypeError*2 0*1 4*1 0*1 1*1 102*1 "g4"*1 7*1 undefined*2 TypeError*2 0*1 5*1 0*1 1*1 102*1 "g4"*1 7*1 undefined*2 TypeError*2 0*1 6*1 0*1 1*1 102*1 "g4"*1 7*1 undefined*2 TypeError*2 0*1
    size in a loop [1079,39]*20
    calls of the getter 12
    arguments that allocate [76,5,"z"] [77,5,"z"] [78,5,"z"]
    evaluation order ["get",1,2,"call",3,"TypeError"]*40
    too deep a RangeError*2
    too deep b RangeError*2
    too deep c RangeError*2
    too deep e RangeError*2
    too deep f RangeError*2
    too deep getter RangeError*2
    long function ["L012","bc",2,"ABCŻ","a-cż",4,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",true,"[object Array]",0,"12","q","ż","*abcż",1,3] ["L112","bc",2,"ABC","a-c",3,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",true,"[object Array]",0,"12","q","c","**abc",1,3] ["L012","bc",2,"ABC","a-c",3,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",true,"[object Array]",0,"12","q","c","**abc",1,3] ["L112","bc",2,"ABCŻ","a-cż",4,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",true,"[object Array]",0,"12","q","ż","*abcż",1,3] ["derivedbase215","bc",2,"ABC","a-c",3,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",false,"[object Array]",0,"12","q","c","**abc",1,3] ["L112","bc",2,"ABC","a-c",3,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",true,"[object Array]",0,"12","q","c","**abc",1,3] ["L012","bc",2,"ABCŻ","a-cż",4,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",true,"[object Array]",0,"12","q","ż","*abcż",1,3] ["L112","bc",2,"ABC","a-c",3,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",true,"[object Array]",0,"12","q","c","**abc",1,3] ["L012","bc",2,"ABC","a-c",3,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",true,"[object Array]",0,"12","q","c","**abc",1,3] ["derivedbase215","bc",2,"ABCŻ","a-cż",4,4,true,2,"1+2+3",1,true,3,true,3,4,3,2,5,2,1,true,2,"{\"a\":[1]}",2,"2,4,6",2,6,"1,2,3","a,b","2:2|3","2:2|3","2:2|3",true,"b",97,"ff","1.00","A","3,2,1","undefined",false,"[object Array]",0,"12","q","ż","*abcż",1,3]
    unused results [1,0,1,1] [1,3,0,1]
    """#

// Method calls on receivers from global names. Compiled code takes the inline lookup for the name of the method, also for
// classes with static methods of that name. The names have no `const` in a function, so they are global in the script.
private let globalReceiverScript = #"""
    var out = [];
    var text = (v) => typeof v === "bigint" ? v + "n" : typeof v === "function" ? "function" : typeof v === "string" ? JSON.stringify(v) : Object.is(v, -0) ? "-0" : Array.isArray(v) ? "[" + v.map(text).join() + "]" : v instanceof Map || v instanceof Set ? "[" + [...v].map(text).join() + "]" : String(v);
    // Runs `f` for each number below `n` until all caches are warm. All rounds must give the same results.
    var rounds = (name, n, count, f) => { const texts = new Set(); for (let r = 0; r < count; r++) { const parts = []; for (let i = 0; i < n; i++) { let v; try { v = text(f(i)); } catch (e) { v = e && e.name || "thrown"; } parts.push(v); } texts.add(parts.join(" ")); } out.push(name + " " + [...texts].join(" | ")); };

    // Math.min and Math.max with 0 to 6 arguments: numbers, and values that need a conversion.
    var min0 = () => Math.min(), min1 = (a) => Math.min(a), min2 = (a, b) => Math.min(a, b), min3 = (a, b, c) => Math.min(a, b, c), min4 = (a, b, c, d) => Math.min(a, b, c, d), min5 = (a, b, c, d, e) => Math.min(a, b, c, d, e), min6 = (a, b, c, d, e) => Math.min(a, b, c, d, e, 7);
    var max0 = () => Math.max(), max1 = (a) => Math.max(a), max2 = (a, b) => Math.max(a, b), max3 = (a, b, c) => Math.max(a, b, c), max4 = (a, b, c, d) => Math.max(a, b, c, d), max5 = (a, b, c, d, e) => Math.max(a, b, c, d, e), max6 = (a, b, c, d, e) => Math.max(a, b, c, d, e, -7);
    var numbers = [0, -0, 1, -1, 2.5, -2.5, NaN, Infinity, -Infinity, 5e-324, 2147483647, -2147483648, 4294967296.5, 9007199254740993];
    var values = [3, "2", null, undefined, true, [], [4], {}, { valueOf() { return -3; } }, { valueOf() { throw new RangeError("x"); } }, "x", "", new Date(5), 1n, Symbol("s"), () => 1];
    var pick = (list, i) => list[(i * 7 + (i >> 3)) % list.length];
    for (var list of [numbers, values]) {
      let m = list;
      rounds("min", 60, 6, (i) => { const a = pick(m, i), b = pick(m, i + 1), c = pick(m, i * 3 + 2), d = pick(m, i * 5 + 1), e = pick(m, i + 9); return [[min0(), max0()], [min1, max1], [min2, max2], [min3, max3], [min4, max4], [min5, max5], [min6, max6]][i % 7].map((f) => typeof f === "function" ? f(a, b, c, d, e) : f); });
      rounds("max", 60, 6, (i) => max4(pick(m, i), 1, pick(m, i + 3), -0) + max3(0, pick(m, i * 3), -0) + min4(-0, 0, pick(m, i), pick(m, i)));
    }
    // Every order of zeros and NaN.
    rounds("zeros", 81, 4, (i) => { const z = [0, -0, NaN]; const a = z[i % 3], b = z[(i / 3 | 0) % 3], c = z[(i / 9 | 0) % 3], d = z[i / 27 | 0]; return [min4(a, b, c, d), max4(a, b, c, d), min3(a, b, c), max3(a, b, c), min2(a, b), max2(a, b)]; });
    // The conversions happen in the order of the arguments, also after a NaN.
    rounds("order", 3, 20, (i) => { const log = []; const v = (n) => ({ valueOf() { log.push(n); return n === 2 ? NaN : n; } }); [() => min3(v(1), v(2), v(3)), () => max4(v(4), v(2), v(3), v(1)), () => min5(v(5), 1, v(2), v(4), v(3))][i](); return log; });
    // Functions that only work with numbers.
    function clamp(x, low, high) { return Math.max(low, Math.min(x, high)); }
    function cell(a, b, c) { return Math.min(a + 1, b + 1, c); }
    function widest(a, b, c, d) { return Math.max(a, b, c, d) - Math.min(a, b, c, d); }
    var sum = (n) => { let t = 0; for (let i = 0; i < n; i++) t += clamp(i - 20, -3.5, i % 7) + cell(i, i % 5, 3) + widest(i, -i, i * 0.5, 4) + Math.min(i, 9, -i, 2) * Math.max(i & 3, 1, 2); return t; };
    rounds("number functions", 4, 10, (i) => [sum(40 * i), clamp(NaN, 0, 1), clamp("5", 0, 3), cell(0, -0, -0), cell(-1, 5, -0), widest(-0, 0, -0, 0), widest(1, NaN, 2, 3), widest(Infinity, 1, 2, -Infinity)]);

    // Global names with arrays, strings, Maps, Sets, patterns, and classes with static methods of the same name.
    var arr = [1, 2, 3], map = new Map([["a", 1]]), set = new Set([5]), word = " some words ", pattern = /o(\w)/g;
    var useArray = (i) => [arr.push(i), arr.indexOf(i), arr.includes(2), arr.pop(), arr.unshift(i), arr.shift(), arr.slice(1), arr.join("-")];
    var useMap = (i) => [map.set("k" + i, i).size, map.get("k" + i), map.has("a"), map.delete("k" + i), map.get("zz")];
    var useSet = (i) => [set.add(i).size, set.has(i), set.delete(i), set.has(i)];
    var useWord = (i) => [word.trim(), word.substring(i, 5), word.charCodeAt(i), word.split("o").length, word.replace("s", "S"), word.toUpperCase(), word.startsWith(" s"), word.endsWith("x"), word.match(/w/).index, word.substr(1, i)];
    var usePattern = (i) => { pattern.lastIndex = i; return [pattern.test("foo bor"), pattern.lastIndex, (pattern.exec("foo bor") || [])[1]]; };
    rounds("builtins", 6, 12, (i) => [useArray(i), useMap(i), useSet(i), useWord(i), usePattern(i)]);
    class Store {
      static items = [];
      static get(k) { return "get " + k + this.items.length; }
      static set(k, v) { return this === Store || this.name; }
      static has(k) { return super.has === undefined; }
      static push(...v) { return v.length + "p"; }
      static min(a, b, c) { return "min" + a + b + c; }
      static floor(a) { return this.min(a, a, a); }
      static trim() { return "t"; }
      static join(s) { return s + s; }
    }
    class SubStore extends Store { static items = [1]; static floor(a) { return "sub" + super.floor(a); } }
    function Old() {} Old.get = (k) => "old" + k; Old.push = Array.prototype.push; Old.min = Math.min; Old.floor = Math.ceil;
    var useClass = (i) => [Store.get(i), Store.set(i, 1), Store.has(i), Store.push(i, i), Store.min(1, 2, i), Store.floor(i), Store.trim(), Store.join("x")];
    var useSub = (i) => [SubStore.get(i), SubStore.set(i, 1), SubStore.has(i), SubStore.push(i), SubStore.min(1, 2, i), SubStore.floor(i), SubStore.trim(), SubStore.join("y")];
    var useOld = (i) => { let e; try { e = Old.push(i); } catch (x) { e = x.name; } return [Old.get(i), e, Old.min(3, i, 2), Old.floor(i + 0.5)]; };
    rounds("static methods", 5, 12, (i) => [useClass(i), useSub(i), useOld(i)]);

    // One site and one global name with receivers of all kinds, one after the other.
    var any;
    var callGet = (k) => any.get(k), callPush = (v) => any.push(v), callMin = (a, b, c) => any.min(a, b, c), callFloor = (a) => any.floor(a), callTrim = () => any.trim(), callJoin = (s) => any.join(s);
    var kinds = [Store, new Map([[1, "one"]]), Math, SubStore, [7, 8], "  w ", Old, { get: (k) => "own" + k, push: Math.max, min: (...a) => a.length, floor: String, trim: () => 1, join: Number }, null, 5, new Proxy(Store, {}), Object.create(Math), undefined, new WeakMap(), new Float64Array([1.5, 2]), Object.assign(() => 1, { get: () => "f" }), new Proxy([1], {})];
    rounds("receivers", kinds.length, 14, (i) => { any = kinds[(i * 5) % kinds.length]; if (Array.isArray(any)) any.length = 1; return [() => callGet(1), () => callPush(4), () => callMin(3, 1, 2), () => callFloor(1.5), () => callTrim(), () => callJoin("+")].map((f) => { try { return f(); } catch (e) { return e.name; } }); });

    // The functions change while the sites are warm.
    var steps = [];
    var floorOf = (x) => Math.floor(x), realMin = Math.min, realFloor = Math.floor;
    for (var step = 0; step < 240; step++) {
      if (step === 40) Math.min = (...a) => "min" + a.length;
      if (step === 60) Math.min = realMin;
      if (step === 80) Math.floor = Math.ceil;
      if (step === 100) Object.defineProperty(Math, "floor", { get() { return realFloor; }, configurable: true });
      if (step === 120) Object.defineProperty(Math, "floor", { value: realFloor, configurable: true, writable: true });
      if (step === 140) Store.get = 5;
      if (step === 150) Store.get = (k) => "new" + k;
      if (step === 160) delete SubStore.floor;
      if (step === 180) Object.setPrototypeOf(SubStore, Old);
      if (step === 200) arr.push = (v) => "own push";
      if (step === 210) delete arr.push;
      if (step === 220) map = Store;
      let line; try { line = text([min3(4, 2, 3), min2(1, 2), floorOf(1.5), cell(1, 1, 5), step === 140 ? 0 : Store.get(1), SubStore.floor(2.5), arr.push(1), arr.pop(), map.get("a")]); } catch (e) { line = e.name; }
      if (steps[steps.length - 1] !== line) steps.push(step, line);
    }
    out.push(steps.join("\n"));
    out.join("\n");
    """#
private let globalReceiverExpected = #"""
    min [Infinity,-Infinity] [Infinity,Infinity] [0,Infinity] [-Infinity,Infinity] [-0,Infinity] [-1,Infinity] [-Infinity,Infinity] [Infinity,-Infinity] [-0,-0] [-Infinity,-0] [-Infinity,2.5] [-Infinity,Infinity] [-Infinity,2.5] [-Infinity,4294967296.5] [Infinity,-Infinity] [-Infinity,-Infinity] [5e-324,1] [5e-324,9007199254740992] [5e-324,Infinity] [-1,4294967296.5] [-2.5,Infinity] [Infinity,-Infinity] [1,1] [-1,5e-324] [-1,2147483647] [-1,2147483647] [-2147483648,2147483647] [-1,2147483647] [Infinity,-Infinity] [2147483647,2147483647] [-1,2147483647] [2.5,2147483647] [-2147483648,9007199254740992] [NaN,NaN] [-2147483648,9007199254740992] [Infinity,-Infinity] [2.5,2.5] [-2147483648,2.5] [-2147483648,2.5] [-2147483648,Infinity] [-2.5,9007199254740992] [NaN,NaN] [Infinity,-Infinity] [4294967296.5,4294967296.5] [-2.5,4294967296.5] [-2.5,4294967296.5] [-2.5,Infinity] [NaN,NaN] [NaN,NaN] [Infinity,-Infinity] [NaN,NaN] [NaN,NaN] [NaN,NaN] [NaN,NaN] [NaN,NaN] [NaN,NaN] [Infinity,-Infinity] [0,0] [0,Infinity] [-0,Infinity]
    max Infinity Infinity Infinity Infinity Infinity Infinity 2 Infinity 1 -Infinity 1 -Infinity 3.5 -Infinity 1 -Infinity NaN 9007199254740992 NaN 1 Infinity 1 2147483647 1 2147483646 2147483648 2147483646 2147483647 4294967293 2147483647 0 2147483649.5 4294967299 -2147483645.5 4294967299 NaN 9007199254740994 NaN 4294967296.5 Infinity 4294967294 4294967296.5 4294967294 4294967296.5 4294967295 NaN 9007199254740990 NaN NaN NaN NaN NaN NaN Infinity NaN Infinity Infinity Infinity Infinity Infinity
    min [Infinity,-Infinity] [NaN,NaN] TypeError TypeError [NaN,NaN] RangeError TypeError [Infinity,-Infinity] RangeError [NaN,NaN] TypeError TypeError TypeError [NaN,NaN] [Infinity,-Infinity] [NaN,NaN] RangeError RangeError [NaN,NaN] TypeError TypeError [Infinity,-Infinity] [5,5] [NaN,NaN] [NaN,NaN] RangeError RangeError RangeError [Infinity,-Infinity] TypeError [0,5] [1,5] [NaN,NaN] TypeError RangeError [Infinity,-Infinity] [3,3] TypeError TypeError TypeError TypeError [NaN,NaN] [Infinity,-Infinity] [0,0] RangeError [NaN,NaN] TypeError TypeError TypeError [Infinity,-Infinity] [1,1] [0,0] RangeError RangeError [NaN,NaN] TypeError [Infinity,-Infinity] [4,4] TypeError [0,1]
    max 6 NaN TypeError NaN 5 RangeError NaN NaN RangeError 6 NaN TypeError NaN 5 RangeError NaN NaN RangeError 6 NaN TypeError 4 9 RangeError 5 NaN RangeError 5 NaN TypeError 3 9 RangeError 5 NaN RangeError 5 TypeError TypeError 3 TypeError RangeError 5 NaN RangeError 6 TypeError TypeError 4 TypeError RangeError 3 NaN RangeError 4 TypeError TypeError 4 TypeError RangeError
    zeros [0,0,0,0,0,0] [-0,0,-0,0,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [-0,0,-0,0,-0,0] [-0,0,-0,0,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [-0,0,-0,0,0,0] [-0,0,-0,0,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [-0,0,-0,0,-0,0] [-0,0,-0,-0,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,0,0] [NaN,NaN,NaN,NaN,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,-0,0] [NaN,NaN,NaN,NaN,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [-0,0,0,0,0,0] [-0,0,-0,0,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [-0,0,-0,0,-0,0] [-0,0,-0,0,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [-0,0,-0,0,0,0] [-0,0,-0,0,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [-0,0,-0,0,-0,0] [-0,-0,-0,-0,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,0,0] [NaN,NaN,NaN,NaN,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,-0,0] [NaN,NaN,NaN,NaN,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,0,0,0,0] [NaN,NaN,-0,0,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,-0,0,-0,0] [NaN,NaN,-0,0,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,-0,0,0,0] [NaN,NaN,-0,0,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,-0,0,-0,0] [NaN,NaN,-0,-0,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,0,0] [NaN,NaN,NaN,NaN,-0,0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,-0,0] [NaN,NaN,NaN,NaN,-0,-0] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN]
    order [1,2,3] [4,2,3,1] [5,2,4,3]
    number functions [0,NaN,3,-0,-0,0,NaN,Infinity] [-117.5,NaN,3,-0,-0,0,NaN,Infinity] [-512.5,NaN,3,-0,-0,0,NaN,Infinity] [-1303.5,NaN,3,-0,-0,0,NaN,Infinity]
    builtins [[4,3,true,0,4,0,[2,3],"1-2-3"],[2,0,true,true,undefined],[2,true,true,false],["some words"," some",32,3," Some words "," SOME WORDS ",true,false,6,""],[true,3,"r"]] [[4,0,true,1,4,1,[2,3],"1-2-3"],[2,1,true,true,undefined],[2,true,true,false],["some words","some",115,3," Some words "," SOME WORDS ",true,false,6,"s"],[true,3,"r"]] [[4,1,true,2,4,2,[2,3],"1-2-3"],[2,2,true,true,undefined],[2,true,true,false],["some words","ome",111,3," Some words "," SOME WORDS ",true,false,6,"so"],[true,7,undefined]] [[4,2,true,3,4,3,[2,3],"1-2-3"],[2,3,true,true,undefined],[2,true,true,false],["some words","me",109,3," Some words "," SOME WORDS ",true,false,6,"som"],[true,7,undefined]] [[4,3,true,4,4,4,[2,3],"1-2-3"],[2,4,true,true,undefined],[2,true,true,false],["some words","e",101,3," Some words "," SOME WORDS ",true,false,6,"some"],[true,7,undefined]] [[4,3,true,5,4,5,[2,3],"1-2-3"],[2,5,true,true,undefined],[1,true,true,false],["some words","",32,3," Some words "," SOME WORDS ",true,false,6,"some "],[true,7,undefined]] | [[4,3,true,0,4,0,[2,3],"1-2-3"],[2,0,true,true,undefined],[1,true,true,false],["some words"," some",32,3," Some words "," SOME WORDS ",true,false,6,""],[true,3,"r"]] [[4,0,true,1,4,1,[2,3],"1-2-3"],[2,1,true,true,undefined],[1,true,true,false],["some words","some",115,3," Some words "," SOME WORDS ",true,false,6,"s"],[true,3,"r"]] [[4,1,true,2,4,2,[2,3],"1-2-3"],[2,2,true,true,undefined],[1,true,true,false],["some words","ome",111,3," Some words "," SOME WORDS ",true,false,6,"so"],[true,7,undefined]] [[4,2,true,3,4,3,[2,3],"1-2-3"],[2,3,true,true,undefined],[1,true,true,false],["some words","me",109,3," Some words "," SOME WORDS ",true,false,6,"som"],[true,7,undefined]] [[4,3,true,4,4,4,[2,3],"1-2-3"],[2,4,true,true,undefined],[1,true,true,false],["some words","e",101,3," Some words "," SOME WORDS ",true,false,6,"some"],[true,7,undefined]] [[4,3,true,5,4,5,[2,3],"1-2-3"],[2,5,true,true,undefined],[1,true,true,false],["some words","",32,3," Some words "," SOME WORDS ",true,false,6,"some "],[true,7,undefined]]
    static methods [["get 00",true,true,"2p","min120","min000","t","xx"],["get 01","SubStore",true,"1p","min120","submin000","t","yy"],["old0","TypeError",0,1]] [["get 10",true,true,"2p","min121","min111","t","xx"],["get 11","SubStore",true,"1p","min121","submin111","t","yy"],["old1","TypeError",1,2]] [["get 20",true,true,"2p","min122","min222","t","xx"],["get 21","SubStore",true,"1p","min122","submin222","t","yy"],["old2","TypeError",2,3]] [["get 30",true,true,"2p","min123","min333","t","xx"],["get 31","SubStore",true,"1p","min123","submin333","t","yy"],["old3","TypeError",2,4]] [["get 40",true,true,"2p","min124","min444","t","xx"],["get 41","SubStore",true,"1p","min124","submin444","t","yy"],["old4","TypeError",2,5]]
    receivers ["get 10","1p","min312","min1.51.51.5","t","++"] ["TypeError","TypeError","TypeError","TypeError","w","TypeError"] ["get 10","1p","min312","min1.51.51.5","t","++"] ["f","TypeError","TypeError","TypeError","TypeError","TypeError"] ["get 11","1p","min312","submin1.51.51.5","t","++"] ["TypeError","TypeError","TypeError","TypeError","TypeError","TypeError"] [undefined,"TypeError","TypeError","TypeError","TypeError","TypeError"] ["one","TypeError","TypeError","TypeError","TypeError","TypeError"] ["old1","TypeError",1,2,"TypeError","TypeError"] ["TypeError","TypeError",1,1,"TypeError","TypeError"] ["TypeError",2,"TypeError","TypeError","TypeError","1+4"] ["TypeError",2,"TypeError","TypeError","TypeError","7+4"] ["TypeError","TypeError","TypeError","TypeError","TypeError","TypeError"] ["TypeError","TypeError","TypeError","TypeError","TypeError","1.5+2"] ["TypeError","TypeError",1,1,"TypeError","TypeError"] ["own1",4,3,"1.5",1,NaN] ["TypeError","TypeError","TypeError","TypeError","TypeError","TypeError"]
    0
    [2,1,1,2,"get 10","submin2.52.52.5",4,1,1]
    40
    ["min3","min2",1,"min3","get 10","submin2.52.52.5",4,1,1]
    60
    [2,1,1,2,"get 10","submin2.52.52.5",4,1,1]
    80
    [2,1,2,2,"get 10","submin2.52.52.5",4,1,1]
    100
    [2,1,1,2,"get 10","submin2.52.52.5",4,1,1]
    140
    [2,1,1,2,0,"submin2.52.52.5",4,1,1]
    141
    TypeError
    150
    [2,1,1,2,"new1","submin2.52.52.5",4,1,1]
    160
    [2,1,1,2,"new1","min2.52.52.5",4,1,1]
    180
    [2,1,1,2,"new1",3,4,1,1]
    200
    [2,1,1,2,"new1",3,"own push",3,1]
    201
    [2,1,1,2,"new1",3,"own push",2,1]
    202
    [2,1,1,2,"new1",3,"own push",1,1]
    203
    [2,1,1,2,"new1",3,"own push",undefined,1]
    210
    [2,1,1,2,"new1",3,1,1,1]
    220
    [2,1,1,2,"new1",3,1,1,"newa"]
    """#

/// Functions that do nothing. In a module with more than 64 functions, compiled code has shorter code for calls.
private let otherFunctions = (0..<70).map { "function other\($0)(a) { return a + \($0); }" }.joined(separator: "\n") + "\n"

@Suite("Method Calls in Compiled Code")
struct CompiledMethodCallTests {
    @Test(
        "method calls, call and apply, getters, and nested calls match Node.js",
        arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"], [false, true]
    )
    func matchesNode(mode: String, manyFunctions: Bool) throws {
        let bytecode = try JSCompiler.compile((manyFunctions ? otherFunctions : "") + methodCallScript, moduleName: "methodcalls.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (5120, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 16 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "methodcalls.js")
                : try vm.loadModule(bytecode, sourceURL: "methodcalls.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), methodCallExpected)
            #expect(difference == nil, "\(mode), many functions: \(manyFunctions), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test(
        "method calls on global names match Node.js",
        arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"], ["script", "many functions", "function"]
    )
    func globalReceivers(mode: String, form: String) throws {
        let source = form == "script" ? globalReceiverScript
            : form == "many functions" ? otherFunctions + globalReceiverScript
            : "(function () {" + globalReceiverScript.replacing("\nout.join(\"\\n\");", with: "\nreturn out.join(\"\\n\");") + "})()"
        let bytecode = try JSCompiler.compile(source, moduleName: "globalreceivers.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (5120, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 16 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "globalreceivers.js")
                : try vm.loadModule(bytecode, sourceURL: "globalreceivers.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), globalReceiverExpected)
            #expect(difference == nil, "\(mode), \(form), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    // The inline lookup depends on the name of the method. The lookup for functions alone never finds the methods of
    // `Math`, arrays, and collections in a global variable.
    @Test("calls on global names use the inline code of builtins")
    func globalReceiversAreInline() throws {
        let code = try AOTEmitter.emitCModule(JSCompiler.compile(#"""
            var list = [], table = new Map();
            class Local { static own(v) { return v; } }
            function builtins(a, b, c) { list.push(a); table.set(a, b); return [Math.min(a, b, c), Math.floor(a)]; }
            function script(a) { return Local.own(a); }
            builtins(1, 2, 3); script(1);
            """#, moduleName: "inline.js"))
        for lookup in ["ch_aot_find_method_arr(", "ch_aot_find_method_native(", "ch_aot_find_method_math("] {
            #expect(code.contains("(ch_is_closure(_thisVal) ? ch_aot_get_fn_own_inline(cage, vm->picEpoch, _thisVal"), "closures")
            #expect(code.contains(": " + lookup), "\(lookup)")
        }
        #expect(code.contains("ch_js_math_min2(ch_js_math_min2("))
        #expect(code.contains("ch_aot_find_method_fn(cage, "))
    }

    // A program without loops: only the calls use fuel. Without a limit it would do 2^60 calls.
    @Test("method calls use fuel", arguments: ["interpreter", "AOT"], [false, true])
    func methodCallsUseFuel(mode: String, manyFunctions: Bool) throws {
        let bytecode = try JSCompiler.compile((manyFunctions ? otherFunctions : "") + #"""
            var leaves = 0;
            const tree = { leaf: Math.max, walk(n, other) { if (n === 0) { leaves++; return other.leaf(1, 2); } return other.walk(n - 1, this) + other.walk(n - 1, this); } };
            const second = { x: 1, leaf(a, b) { return b; }, walk: tree.walk };
            function start(n) { return tree.walk(n, second); }
            """#, moduleName: "fuelcalls.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        let loaded = try vm.loadModule(bytecode, sourceURL: "fuelcalls.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        #expect(try vm.evaluate("start(8)").asNumber == 512)
        vm.setFuelBudget(1_000_000)
        #expect(try vm.evaluate("start(8)").asNumber == 512)
        vm.setFuelBudget(100_000)
        #expect(throws: (any Error).self) { _ = try vm.evaluate("start(60)") }
        #expect(try vm.evaluate("leaves").asNumber! < 100_000)
    }

    @Test("getters, constructors, and callbacks use fuel", arguments: ["interpreter", "JIT", "AOT"])
    func fuelWithoutCallInstructions(mode: String) throws {
        let bytecode = try JSCompiler.compile(#"""
            var leaves = 0;
            class Sum { constructor(n) { this.n = n; } get sum() { if (this.n === 0) { leaves++; return 1; } const o = new Sum(this.n - 1); return o.sum + o.sum; } }
            class Tree { constructor(n) { if (n > 0) { this.a = new Tree(n - 1); this.b = new Tree(n - 1); } else leaves++; } }
            class Value { constructor(n) { this.n = n; } valueOf() { if (this.n === 0) { leaves++; return 1; } const o = new Value(this.n - 1); return +o + +o; } }
            const list = [1, 2];
            function each(n) { let s = 0; if (n === 0) { leaves++; return 1; } list.forEach(() => { s += each(n - 1); }); return s; }
            const start = { getter: (n) => new Sum(n).sum, constructor: (n) => { leaves = 0; new Tree(n); return leaves; }, valueOf: (n) => +new Value(n), callback: each };
            """#, moduleName: "fuelwithoutcalls.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "fuelwithoutcalls.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        for name in ["getter", "constructor", "valueOf", "callback"] {
            vm.setFuelBudget(nil)
            #expect(try vm.evaluate("start.\(name)(8)").asNumber == 256, "\(name)")
            vm.setFuelBudget(1_000_000)
            #expect(try vm.evaluate("start.\(name)(8)").asNumber == 256, "\(name)")
            _ = try vm.evaluate("leaves = 0")
            vm.setFuelBudget(100_000)
            #expect(throws: (any Error).self, "\(name)") { _ = try vm.evaluate("start.\(name)(40)") }
            #expect(try vm.evaluate("leaves").asNumber! < 100_000, "\(name)")
        }
    }
}
