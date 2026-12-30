import CChamoisABI
import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Getters of all kinds (`LLP 0003#getters`, `LLP 0004#inline-getters`): classes, object literals, exports of compiled
// modules, and prototypes far away, on objects, arrays, functions, builtins, and primitives. The expected string
// comes from Node.js.
private let getterScript = #"""
    (function () {
    const out = [], N = 60;
    const show = (v) => Array.isArray(v) ? "[" + v.map(show).join() + "]" : typeof v === "function" ? "function" : typeof v === "object" && v !== null ? "{" + Object.keys(v).join() + "}" : typeof v === "string" ? JSON.stringify(v) : Object.is(v, -0) ? "-0" : typeof v === "symbol" ? "symbol" : String(v);
    const attempt = (f, a, b) => { try { return show(f(a, b)); } catch (e) { return e instanceof Error ? "!" + e.name : "!" + show(e); } };
    // Each different result with its number of repetitions.
    const runs = (f) => { let last, count = 0; const parts = []; for (let i = 0; i < N; i++) { const v = attempt(f, i); if (v === last) count++; else { if (count) parts.push(last + (count > 1 ? "*" + count : "")); last = v; count = 1; } } parts.push(last + (count > 1 ? "*" + count : "")); return parts.join(" "); };
    const t = (name, f) => { out.push(name + ": " + attempt(f)); };
    const id = (x) => x, wide = (n) => { const o = {}; for (let i = 0; i < n; i++) o["w" + i] = i; return o; };

    // Getters of all kinds, on a class.
    let captured = 1; const fixed = { z: 26 }; globalThis.getterGlobal = 7;
    class Point {
      static count = 0; static get total() { return this.count; } static get self() { return this; }
      #secret = 42;
      constructor(x, y) { this.x = x; this.y = y; this.list = [x, y, "end"]; this.next = null; this.text = "text" + x; }
      get px() { return this.x; } get sum() { return this.x + this.y; } get size() { return this.list.length; } get last() { return this.list[this.list.length - 1]; }
      get first() { return this.list[0]; } get even() { return this.x % 2 === 0; } get empty() { return this.list.length === 0; } get none() {} get one() { return 1; } get half() { return 0.5; }
      get me() { return this; } get kind() { return typeof this; } get label() { return "p" + this.x; } get pair() { return [this.x, this.y]; } get box() { return { x: this.x, y: this.y }; }
      get live() { return captured; } get fixed() { return fixed.z; } get global() { return getterGlobal; } get missing() { return this.nothing; } get chain() { return this.next?.px ?? "no next"; }
      get twice() { return this.px * 2; } get nested() { return this.twice + this.sum; } get secret() { return this.#secret; } get #hidden() { return this.x * 3; } get shown() { return this.#hidden; }
      get method() { return this.add; } add(n) { return (this?.x ?? "no this") + n; } get arrow() { return (n) => this.x * n; } get calls() { return this.add(10); }
      get counter() { return ++this.y; } get grow() { this.list.push(this.x); return this.list.length; } get lazy() { const value = { made: this.x }; Object.defineProperty(this, "lazy", { value, configurable: true }); return value; }
      get cached() { return this.store ??= [this.x]; } get boom() { throw new TypeError("boom"); } get boomIf() { if (this.x > 3) throw this.x; return this.x; } get deep() { return this.x > 0 ? new Point(this.x - 1, 0).deep + 1 : 0; }
      get loop() { let s = 0; for (const v of this.list) s += v; return s; } get tried() { try { return this.boom; } catch (e) { return e.message; } } get neg() { return -this.x; } get cmp() { return this.x > this.y ? this.x : this.y; }
      get upper() { return this.text.toUpperCase(); } get code() { return this.text.charCodeAt(4); } get isList() { return Array.isArray(this.list); } get root() { return Math.max(this.x, this.y); }
    }
    const readers = {
      px: (o) => o.px, sum: (o) => o.sum, size: (o) => o.size, last: (o) => o.last, first: (o) => o.first, even: (o) => o.even, empty: (o) => o.empty, none: (o) => o.none, one: (o) => o.one, half: (o) => o.half, me: (o) => o.me, kind: (o) => o.kind, label: (o) => o.label, pair: (o) => o.pair, box: (o) => o.box, live: (o) => o.live, fixed: (o) => o.fixed, global: (o) => o.global, missing: (o) => o.missing, chain: (o) => o.chain, twice: (o) => o.twice, nested: (o) => o.nested, secret: (o) => o.secret, shown: (o) => o.shown, method: (o) => o.method, arrow: (o) => o.arrow, calls: (o) => o.calls, counter: (o) => o.counter, grow: (o) => o.grow, lazy: (o) => o.lazy, cached: (o) => o.cached, boom: (o) => o.boom, boomIf: (o) => o.boomIf, deep: (o) => o.deep, loop: (o) => o.loop, tried: (o) => o.tried, neg: (o) => o.neg, cmp: (o) => o.cmp, upper: (o) => o.upper, code: (o) => o.code, isList: (o) => o.isList, root: (o) => o.root,
    };
    Object.entries(readers).forEach(([name, read]) => t("point." + name, () => { const p = new Point(4, 9), q = new Point(5, 2); q.next = p; return runs((i) => read(i % 5 === 4 ? q : p)); }));

    class Sub extends Point { get px() { return super.px + 100; } get sum() { return super.sum; } get extra() { return this.x + super.twice; } }
    class Leaf extends Sub { constructor(x, y) { super(x, y); this.z = 3; } get one() { return this.z; } }
    class Deep extends class extends Leaf {} { get two() { return this.px; } }
    const make = [() => new Point(1, 2), () => new Sub(3, 4), () => new Leaf(5, 6), () => new Deep(7, 8)];
    const reads = [
      (o) => o.px, (o) => o.sum, (o) => o.one, (o) => o.last, (o) => o.nested, (o) => o.extra, (o) => o.two, (o) => o.shown, (o) => o.box.y, (o) => o.pair[1], (o) => o.label + o.label, (o) => o.px + o.px * o.sum, (o) => o.me.me.px,
      (o) => o.method(1), (o) => o.arrow(2), (o) => o.calls, (o) => (0, o.method)(1), (o) => { const { px, sum, one = 5, two = 6 } = o; return [px, sum, one, two]; }, (o) => o?.px?.toFixed(1), (o) => o.none ?? o.half, (o) => o.even ? o.px : o.size,
      (o) => o["px"], (o) => o[id("sum")], (o) => "px" in o, (o) => o.empty || o.first, (o) => !o.even, (o) => typeof o.box, (o) => `${o.px}:${o.label}`, (o) => { let s = 0; for (let i = 0; i < 5; i++) s += o.px + i; return s; }, (o) => [o.px, ...o.pair],
      (o) => { o.px = 5; return o.px; }, (o) => { "use strict"; o.px = 5; }, (o) => o.counter + o.counter, (o) => { o.x++; return o.px; }, (o) => o.px === o.x, (o) => new o.method(1).x, (o) => o.global + o.live + o.fixed,
    ];
    reads.forEach((f, k) => t("one class " + k, () => { const os = make.map((m) => m()); return os.map((o) => runs(() => f(o))); }));
    reads.forEach((f, k) => t("four classes " + k, () => { const os = make.map((m) => m()); return runs((i) => f(os[i & 3])); }));

    // A write between two reads. Compiled functions keep the values of data properties, but not of getters.
    t("writes between reads", () => {
      const a = (o, n) => { let s = 0; for (let i = 0; i < n; i++) { s += o.px; o.x = i; s += o.px * 10; } return s; };
      const b = (o, n) => { let s = 0; for (let i = 0; i < n; i++) { s += o.sum; o.y += 1; o.x -= 1; s += o.sum * 3 + o.x; } return s; };
      const c = (o, n) => { let s = 0; for (let i = 0; i < n; i++) { s += o.live; captured++; s += o.live * 2; } captured = 1; return s; };
      const d = (o, n) => { let s = 0; for (let i = 0; i < n; i++) { s += o.last; o.list[2] = i; s += o.last; o.list.length = 2; s += o.last; o.list.push(5); } return s; };
      const e = (o, p, n) => { let s = 0; for (let i = 0; i < n; i++) { s += o.px + p.px; p.x = i; s += o.px * 2 + p.px; o.x++; } return s; };
      const f = (o, n) => { let s = ""; for (let i = 0; i < n; i++) { s += o.first; o.list = [i]; s += o.first; if (i % 3 === 0) { o.me.list[0] = "c"; s += o.first; } } return s; };
      const g = (o, n) => { let s = 0; for (let i = 0; i < n; i++) { const before = o.counter; s += o.y - before; s += o.counter - o.y; s += o.grow - o.list.length; } return s + o.y; };
      return [a(new Point(1, 2), 40), b(new Point(1, 2), 40), c(new Point(1, 2), 40), d(new Point(1, 2), 10), e(new Point(1, 2), new Sub(3, 4), 40), f(new Point(1, 2), 9), g(new Point(1, 2), 40), (() => { const o = new Point(1, 2); return e(o, o, 9); })()];
    });

    // Own getters: object literals and Object.defineProperty, as in compiled modules.
    t("module exports", () => {
      const exports = {}, inner = { default: { v: 1 }, List: (n) => n * 2 }; let counter = 0; const NAME = "name"; function View() { return "view"; } var Later;
      Object.defineProperty(exports, "__esModule", { value: true });
      Object.defineProperty(exports, "View", { enumerable: true, get: function () { return View; } });
      Object.defineProperty(exports, "List", { enumerable: true, get: function () { return inner.List; } });
      Object.defineProperty(exports, "value", { enumerable: true, get: function () { return inner.default.v; } });
      Object.defineProperty(exports, "counter", { enumerable: true, get: () => counter });
      Object.defineProperty(exports, "NAME", { get: () => NAME, enumerable: true });
      Object.defineProperty(exports, "Later", { get() { return Later; } });
      Object.defineProperty(exports, "early", { get: () => early });
      const first = attempt(() => exports.early); const early = "now";
      const use = (m, i) => [m.View(), m.List(i), m.value, m.counter, m.NAME, m.Later, m.early, (0, m.List)(2)];
      return first + runs((i) => { counter = i >> 4; inner.default.v = i >> 5; if (i === 40) Later = "set"; if (i === 50) inner.List = null; return use(exports, 3); });
    });
    t("getters of literals", () => { const make = (n) => ({ n, get a() { return this.n; }, get b() { return this.a + 1; }, set b(v) { this.n = v; }, get c() { return n; }, ["d" + 1]: 1, get ["e"]() { return this.n * 2; } }); const os = [make(1), make(2)]; return runs((i) => { const o = os[i % 9 === 8 ? 1 : 0]; if (i === 30) o.b = 10; if (i > 40) o.b += 1; return [o.a, o.b, o.c, o.d1, o.e]; }); });
    t("static getters", () => runs((i) => { Point.count = i >> 4; return [Point.total, Point.self === Point, Sub.total, Sub.self === Sub]; }));
    t("getters on functions", () => { function F() {} Object.defineProperty(F, "info", { get() { return typeof this + this.tag; } }); F.tag = "t"; Object.defineProperty(F.prototype, "up", { get: function () { return this.v; }, configurable: true }); F.prototype.v = 5; const o = new F(), p = new F(); p.v = 6; return runs((i) => [F.info, o.up, p.up, i > 40 ? (F.prototype.v = i >> 4, o.up) : 0]); });

    // The object, the prototype, or the getter changes.
    t("other getters", () => { class A { constructor() { this.v = 1; } get g() { return this.v; } } const a = new A(), b = new A(), read = (o) => o.g; const log = []; const step = (name) => { let r; for (let i = 0; i < 20; i++) r = read(i & 1 ? a : b); log.push(name + "=" + show(r)); };
      step("start"); Object.defineProperty(A.prototype, "g", { get() { return this.v + 10; }, configurable: true }); step("new getter"); Object.defineProperty(A.prototype, "g", { value: "data", writable: true }); step("data"); A.prototype.g = "written"; step("written");
      Object.defineProperty(A.prototype, "g", { set() {}, get: undefined }); step("no getter"); Object.defineProperty(A.prototype, "g", { get: Math.random.constructor.prototype.valueOf }); log.push(typeof read(a)); delete A.prototype.g; step("deleted");
      Object.setPrototypeOf(A.prototype, { get g() { return "far" + this.v; } }); step("far"); Object.defineProperty(a, "g", { get() { return "own" + this.v; } }); step("own"); Object.setPrototypeOf(a, null); a.v = 3; step("no prototype"); return log.join(); });
    t("shadows", () => { const o = Object.create(new Point(1, 2)); const p = Object.create(o); return runs((i) => { if (i === 30) Object.defineProperty(o, "px", { value: "mine", configurable: true }); if (i === 45) delete o.px; return [o.px, p.px, p.sum]; }); });
    t("many shapes", () => { const os = []; for (let i = 0; i < 12; i++) { const o = i % 3 === 2 ? new Sub(i, 1) : new Point(i, 1); o["extra" + i] = i; if (i % 4 === 3) delete o.next; os.push(o); } const f = (o) => o.px + o.sum + o.size; return [0, 1, 2].map(() => os.map(f)); });
    t("plain values", () => { const os = [new Point(1, 2), { px: "own", sum: 5 }, Object.create({ px: "proto" }), { get px() { return "literal"; } }, [1], "s", 5, null, undefined, () => 1]; const f = (o) => o.px; return [0, 1, 2, 3].map(() => os.map((o) => attempt(f, o))); });
    t("large objects", () => { class W { constructor() { Object.assign(this, wide(30)); this.v = 1; } get g() { return this.w29 + this.v; } get h() { return this.w3; } } for (let i = 0; i < 20; i++) Object.defineProperty(W.prototype, "p" + i, { get() { return this.v + i; } }); const o = new W(), big = wide(40); Object.defineProperty(big, "own", { get() { return this.w39; } }); Object.defineProperty(big, "own2", { get() { return this.own + 1; } }); return runs(() => [o.g, o.h, o.p0, o.p19, big.own, big.own2]); });
    t("null prototype", () => { const o = Object.create(null, { g: { get() { return this === o; } }, v: { value: 2 }, h: { get() { return this.v; } } }); return runs(() => [o.g, o.h]); });
    t("proxies", () => { const log = []; const p = new Proxy(new Point(2, 3), { get(target, key, receiver) { log.push(typeof key === "string" ? key : "symbol"); return Reflect.get(target, key, receiver); } }); const f = (o) => o.sum; const r = [f(p), f(p), Object.create(p).px, Reflect.get(Point.prototype, "sum", { x: 5, y: 6 })]; return [r, log]; });

    // Receivers that are not plain objects.
    class Items extends Array { get top() { return this[this.length - 1]; } get count() { return this.length; } }
    class Bytes extends Uint8Array { get head() { return this[0]; } } class Dict extends Map { get entriesCount() { return this.size; } get size2() { return super.size; } } class Fault extends Error { get short() { return this.message.slice(0, 2); } }
    t("classes of builtins", () => { const a = Items.of(1, 2, 3), b = Bytes.of(9, 8), d = new Dict([[1, 2]]), e = new Fault("wrong"), f = Object.assign(() => 1, { v: 2 }); Object.defineProperty(f, "twice", { get() { return this.v * 2; } }); return runs((i) => { if (i === 30) { a.push(4); d.set(5, 6); f.v = 4; } return [a.top, a.count, b.head, d.entriesCount, d.size2, e.short, f.twice]; }); });
    t("primitives", () => {
      const define = (proto, name, get) => Object.defineProperty(proto, name, { get, configurable: true });
      for (const proto of [String.prototype, Number.prototype, Boolean.prototype, Symbol.prototype, BigInt.prototype]) { define(proto, "sloppy", function () { return typeof this; }); define(proto, "strict", function () { "use strict"; return typeof this; }); define(proto, "same", function () { "use strict"; return this; }); define(proto, "len", function () { return this.length; }); }
      const f = (v) => [v.sloppy, v.strict, v.same, v.len]; const r = [0, 1, 2].map(() => ["abc", 5, 1.5, true, Symbol("s"), 10n].map((v) => attempt(f, v)));
      for (const proto of [String.prototype, Number.prototype, Boolean.prototype, Symbol.prototype, BigInt.prototype]) for (const name of ["sloppy", "strict", "same", "len"]) delete proto[name];
      return r;
    });
    t("array index getters", () => { const a = [1, 2, 3]; Object.defineProperty(a, 1, { get() { return this.length * 10; } }); Object.defineProperty(a, "g", { get() { return this[1] + 1; } }); return runs((i) => { if (i === 30) a.push(4); return [a[1], a.g, a[id(1)]]; }); });
    t("named length and size", () => { class S { constructor(n) { this.n = n; this._size = n; } get length() { return this.n; } get size() { return this._size; } get name() { return "n" + this.n; } } const s = new S(3), u = [new S(1), [1, 2], "abc", { length: 9 }, new Set([1])]; return [runs((i) => { s.n = i >> 4; return [s.length, s.size, s.name]; }), runs((i) => u[i % 5].length ?? u[i % 5].size)]; });

    // Getters that call, throw, and allocate a lot.
    t("recursion", () => { class R { constructor(d) { this.d = d; } get down() { return this.d === 0 ? 0 : new R(this.d - 1).down + 1; } get forever() { return this.forever; } } return [new R(50).down, runs(() => new R(3).down), attempt(() => new R(1).forever), attempt(() => new R(1).forever)]; });
    t("errors", () => { const f = (o) => { try { return o.boomIf; } catch (e) { return "caught" + e; } finally { captured++; } }; const p = new Point(1, 1); const r = runs((i) => { p.x = i >> 3; return f(p); }); captured = 1; return [r, attempt((o) => o.boom + 1, p), attempt((o) => [1, o.boom], p), attempt(() => { const { boom } = p; return boom; })]; });
    t("garbage", () => { class G { constructor(i) { this.i = i; this.s = "s" + i; } get fresh() { const l = []; for (let k = 0; k < 20; k++) l.push({ k, s: this.s + k }); return l; } get text() { return this.s + ":" + this.i; } get wrap() { return { inner: this }; } } let s = 0; for (let i = 0; i < 200; i++) { const g = new G(i); s += g.fresh[19].s.length + g.text.length + g.wrap.inner.i + g.wrap.inner.wrap.inner.text.length; } return s; });
    t("generators and async getters", () => { class Q { constructor() { this.v = [1, 2]; } get iterate() { return function* (o) { yield* o.v; }(this); } get [Symbol.iterator]() { return () => this.v[Symbol.iterator](); } } const q = new Q(); return runs(() => [[...q.iterate], [...q]]); });
    t("super getters in methods", () => { class A { get v() { return this.w; } } class B extends A { constructor() { super(); this.w = 1; } get v() { return "B" + super.v; } both() { return [this.v, super.v, (() => super.v)()]; } static get v() { return "static" + this.s; } } B.s = 1; const b = new B(); return runs((i) => { b.w = i >> 4; return [b.both(), B.v]; }); });
    t("inherited names", () => { const make = (n) => { class K { get g() { return n; } } return new K(); }; const os = [make(1), make(2), make("x")]; return runs((i) => os[i % 3 === 2 ? 2 : i & 1].g); });
    delete globalThis.getterGlobal;
    return out.join("\n");
    })()
    """#

private let getterExpected = #"""
    point.px: "4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5"
    point.sum: "13*4 7 13*4 7 13*4 7 13*4 7 13*4 7 13*4 7 13*4 7 13*4 7 13*4 7 13*4 7 13*4 7 13*4 7"
    point.size: "3*60"
    point.last: "\"end\"*60"
    point.first: "4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5"
    point.even: "true*4 false true*4 false true*4 false true*4 false true*4 false true*4 false true*4 false true*4 false true*4 false true*4 false true*4 false true*4 false"
    point.empty: "false*60"
    point.none: "undefined*60"
    point.one: "1*60"
    point.half: "0.5*60"
    point.me: "{x,y,list,next,text}*60"
    point.kind: "\"object\"*60"
    point.label: "\"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\" \"p4\"*4 \"p5\""
    point.pair: "[4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2] [4,9]*4 [5,2]"
    point.box: "{x,y}*60"
    point.live: "1*60"
    point.fixed: "26*60"
    point.global: "7*60"
    point.missing: "undefined*60"
    point.chain: "\"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4 \"no next\"*4 4"
    point.twice: "8*4 10 8*4 10 8*4 10 8*4 10 8*4 10 8*4 10 8*4 10 8*4 10 8*4 10 8*4 10 8*4 10 8*4 10"
    point.nested: "21*4 17 21*4 17 21*4 17 21*4 17 21*4 17 21*4 17 21*4 17 21*4 17 21*4 17 21*4 17 21*4 17 21*4 17"
    point.secret: "42*60"
    point.shown: "12*4 15 12*4 15 12*4 15 12*4 15 12*4 15 12*4 15 12*4 15 12*4 15 12*4 15 12*4 15 12*4 15 12*4 15"
    point.method: "function*60"
    point.arrow: "function*60"
    point.calls: "14*4 15 14*4 15 14*4 15 14*4 15 14*4 15 14*4 15 14*4 15 14*4 15 14*4 15 14*4 15 14*4 15 14*4 15"
    point.counter: "10 11 12 13 3 14 15 16 17 4 18 19 20 21 5 22 23 24 25 6 26 27 28 29 7 30 31 32 33 8 34 35 36 37 9 38 39 40 41 10 42 43 44 45 11 46 47 48 49 12 50 51 52 53 13 54 55 56 57 14"
    point.grow: "4 5 6 7 4 8 9 10 11 5 12 13 14 15 6 16 17 18 19 7 20 21 22 23 8 24 25 26 27 9 28 29 30 31 10 32 33 34 35 11 36 37 38 39 12 40 41 42 43 13 44 45 46 47 14 48 49 50 51 15"
    point.lazy: "{made}*60"
    point.cached: "[4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5] [4]*4 [5]"
    point.boom: "!TypeError*60"
    point.boomIf: "!4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5 !4*4 !5"
    point.deep: "4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5 4*4 5"
    point.loop: "\"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\" \"13end\"*4 \"7end\""
    point.tried: "\"boom\"*60"
    point.neg: "-4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5 -4*4 -5"
    point.cmp: "9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5"
    point.upper: "\"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\" \"TEXT4\"*4 \"TEXT5\""
    point.code: "52*4 53 52*4 53 52*4 53 52*4 53 52*4 53 52*4 53 52*4 53 52*4 53 52*4 53 52*4 53 52*4 53 52*4 53"
    point.isList: "true*60"
    point.root: "9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5 9*4 5"
    one class 0: ["1*60","103*60","105*60","107*60"]
    one class 1: ["3*60","7*60","11*60","15*60"]
    one class 2: ["1*60","1*60","3*60","3*60"]
    one class 3: ["\"end\"*60","\"end\"*60","\"end\"*60","\"end\"*60"]
    one class 4: ["5*60","213*60","221*60","229*60"]
    one class 5: ["undefined*60","209*60","215*60","221*60"]
    one class 6: ["undefined*60","undefined*60","undefined*60","107*60"]
    one class 7: ["3*60","9*60","15*60","21*60"]
    one class 8: ["2*60","4*60","6*60","8*60"]
    one class 9: ["2*60","4*60","6*60","8*60"]
    one class 10: ["\"p1p1\"*60","\"p3p3\"*60","\"p5p5\"*60","\"p7p7\"*60"]
    one class 11: ["4*60","824*60","1260*60","1712*60"]
    one class 12: ["1*60","103*60","105*60","107*60"]
    one class 13: ["2*60","4*60","6*60","8*60"]
    one class 14: ["2*60","6*60","10*60","14*60"]
    one class 15: ["11*60","13*60","15*60","17*60"]
    one class 16: ["\"no this1\"*60","\"no this1\"*60","\"no this1\"*60","\"no this1\"*60"]
    one class 17: ["[1,3,1,6]*60","[103,7,1,6]*60","[105,11,3,6]*60","[107,15,3,107]*60"]
    one class 18: ["\"1.0\"*60","\"103.0\"*60","\"105.0\"*60","\"107.0\"*60"]
    one class 19: ["0.5*60","0.5*60","0.5*60","0.5*60"]
    one class 20: ["3*60","3*60","3*60","3*60"]
    one class 21: ["1*60","103*60","105*60","107*60"]
    one class 22: ["3*60","7*60","11*60","15*60"]
    one class 23: ["true*60","true*60","true*60","true*60"]
    one class 24: ["1*60","3*60","5*60","7*60"]
    one class 25: ["true*60","true*60","true*60","true*60"]
    one class 26: ["\"object\"*60","\"object\"*60","\"object\"*60","\"object\"*60"]
    one class 27: ["\"1:p1\"*60","\"103:p3\"*60","\"105:p5\"*60","\"107:p7\"*60"]
    one class 28: ["15*60","525*60","535*60","545*60"]
    one class 29: ["[1,1,2]*60","[103,3,4]*60","[105,5,6]*60","[107,7,8]*60"]
    one class 30: ["1*60","103*60","105*60","107*60"]
    one class 31: ["!TypeError*60","!TypeError*60","!TypeError*60","!TypeError*60"]
    one class 32: ["7 11 15 19 23 27 31 35 39 43 47 51 55 59 63 67 71 75 79 83 87 91 95 99 103 107 111 115 119 123 127 131 135 139 143 147 151 155 159 163 167 171 175 179 183 187 191 195 199 203 207 211 215 219 223 227 231 235 239 243","11 15 19 23 27 31 35 39 43 47 51 55 59 63 67 71 75 79 83 87 91 95 99 103 107 111 115 119 123 127 131 135 139 143 147 151 155 159 163 167 171 175 179 183 187 191 195 199 203 207 211 215 219 223 227 231 235 239 243 247","15 19 23 27 31 35 39 43 47 51 55 59 63 67 71 75 79 83 87 91 95 99 103 107 111 115 119 123 127 131 135 139 143 147 151 155 159 163 167 171 175 179 183 187 191 195 199 203 207 211 215 219 223 227 231 235 239 243 247 251","19 23 27 31 35 39 43 47 51 55 59 63 67 71 75 79 83 87 91 95 99 103 107 111 115 119 123 127 131 135 139 143 147 151 155 159 163 167 171 175 179 183 187 191 195 199 203 207 211 215 219 223 227 231 235 239 243 247 251 255"]
    one class 33: ["2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61","104 105 106 107 108 109 110 111 112 113 114 115 116 117 118 119 120 121 122 123 124 125 126 127 128 129 130 131 132 133 134 135 136 137 138 139 140 141 142 143 144 145 146 147 148 149 150 151 152 153 154 155 156 157 158 159 160 161 162 163","106 107 108 109 110 111 112 113 114 115 116 117 118 119 120 121 122 123 124 125 126 127 128 129 130 131 132 133 134 135 136 137 138 139 140 141 142 143 144 145 146 147 148 149 150 151 152 153 154 155 156 157 158 159 160 161 162 163 164 165","108 109 110 111 112 113 114 115 116 117 118 119 120 121 122 123 124 125 126 127 128 129 130 131 132 133 134 135 136 137 138 139 140 141 142 143 144 145 146 147 148 149 150 151 152 153 154 155 156 157 158 159 160 161 162 163 164 165 166 167"]
    one class 34: ["true*60","false*60","false*60","false*60"]
    one class 35: ["!TypeError*60","!TypeError*60","!TypeError*60","!TypeError*60"]
    one class 36: ["34*60","34*60","34*60","34*60"]
    four classes 0: "1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107"
    four classes 1: "3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15"
    four classes 2: "1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2 1*2 3*2"
    four classes 3: "\"end\"*60"
    four classes 4: "5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229 5 213 221 229"
    four classes 5: "undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221 undefined 209 215 221"
    four classes 6: "undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107 undefined*3 107"
    four classes 7: "3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21 3 9 15 21"
    four classes 8: "2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8"
    four classes 9: "2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8"
    four classes 10: "\"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\" \"p1p1\" \"p3p3\" \"p5p5\" \"p7p7\""
    four classes 11: "4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712 4 824 1260 1712"
    four classes 12: "1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107"
    four classes 13: "2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8 2 4 6 8"
    four classes 14: "2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14 2 6 10 14"
    four classes 15: "11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17 11 13 15 17"
    four classes 16: "\"no this1\"*60"
    four classes 17: "[1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107] [1,3,1,6] [103,7,1,6] [105,11,3,6] [107,15,3,107]"
    four classes 18: "\"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\" \"1.0\" \"103.0\" \"105.0\" \"107.0\""
    four classes 19: "0.5*60"
    four classes 20: "3*60"
    four classes 21: "1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107"
    four classes 22: "3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15 3 7 11 15"
    four classes 23: "true*60"
    four classes 24: "1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7 1 3 5 7"
    four classes 25: "true*60"
    four classes 26: "\"object\"*60"
    four classes 27: "\"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\" \"1:p1\" \"103:p3\" \"105:p5\" \"107:p7\""
    four classes 28: "15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545 15 525 535 545"
    four classes 29: "[1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8] [1,1,2] [103,3,4] [105,5,6] [107,7,8]"
    four classes 30: "1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107 1 103 105 107"
    four classes 31: "!TypeError*60"
    four classes 32: "7 11 15 19 11 15 19 23 15 19 23 27 19 23 27 31 23 27 31 35 27 31 35 39 31 35 39 43 35 39 43 47 39 43 47 51 43 47 51 55 47 51 55 59 51 55 59 63 55 59 63 67 59 63 67 71 63 67 71 75"
    four classes 33: "2 104 106 108 3 105 107 109 4 106 108 110 5 107 109 111 6 108 110 112 7 109 111 113 8 110 112 114 9 111 113 115 10 112 114 116 11 113 115 117 12 114 116 118 13 115 117 119 14 116 118 120 15 117 119 121 16 118 120 122"
    four classes 34: "true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3 true false*3"
    four classes 35: "!TypeError*60"
    four classes 36: "34*60"
    writes between reads: [8542,-300,2540,"0end02512522532542552562572582592",11984,"10cc11223cc44556cc778",82,182]
    module exports: "!ReferenceError[\"view\",6,0,0,\"name\",undefined,\"now\",4]*16 [\"view\",6,0,1,\"name\",undefined,\"now\",4]*16 [\"view\",6,1,2,\"name\",undefined,\"now\",4]*8 [\"view\",6,1,2,\"name\",\"set\",\"now\",4]*8 [\"view\",6,1,3,\"name\",\"set\",\"now\",4]*2 !TypeError*10"
    getters of literals: "[1,2,1,1,2]*8 [2,3,2,1,4] [1,2,1,1,2]*8 [2,3,2,1,4] [1,2,1,1,2]*8 [2,3,2,1,4] [1,2,1,1,2]*3 [10,11,1,1,20]*5 [2,3,2,1,4] [10,11,1,1,20]*5 [12,13,1,1,24] [14,15,1,1,28] [16,17,1,1,32] [4,5,2,1,8] [18,19,1,1,36] [20,21,1,1,40] [22,23,1,1,44] [24,25,1,1,48] [26,27,1,1,52] [28,29,1,1,56] [30,31,1,1,60] [32,33,1,1,64] [6,7,2,1,12] [34,35,1,1,68] [36,37,1,1,72] [38,39,1,1,76] [40,41,1,1,80] [42,43,1,1,84] [44,45,1,1,88]"
    static getters: "[0,true,0,true]*16 [1,true,1,true]*16 [2,true,2,true]*16 [3,true,3,true]*12"
    getters on functions: "[\"functiont\",5,6,0]*41 [\"functiont\",5,6,2] [\"functiont\",2,6,2]*6 [\"functiont\",2,6,3] [\"functiont\",3,6,3]*11"
    other getters: "start=1,new getter=11,data=\"data\",written=\"written\",no getter=undefined,object,deleted=undefined,far=\"far1\",own=\"own1\",no prototype=\"own3\""
    shadows: "[1,1,3]*30 [\"mine\",\"mine\",3]*15 [1,1,3]*15"
    many shapes: [[4,6,108,10,12,114,16,18,120,22,24,126],[4,6,108,10,12,114,16,18,120,22,24,126],[4,6,108,10,12,114,16,18,120,22,24,126]]
    plain values: [["1","\"own\"","\"proto\"","\"literal\"","undefined","undefined","undefined","!TypeError","!TypeError","undefined"],["1","\"own\"","\"proto\"","\"literal\"","undefined","undefined","undefined","!TypeError","!TypeError","undefined"],["1","\"own\"","\"proto\"","\"literal\"","undefined","undefined","undefined","!TypeError","!TypeError","undefined"],["1","\"own\"","\"proto\"","\"literal\"","undefined","undefined","undefined","!TypeError","!TypeError","undefined"]]
    large objects: "[30,3,1,20,39,40]*60"
    null prototype: "[true,2]*60"
    proxies: [[5,5,2,11],["sum","x","y","sum","x","y","px","x"]]
    classes of builtins: "[3,3,9,1,1,\"wr\",4]*30 [4,4,9,2,2,\"wr\",8]*30"
    primitives: [["[\"object\",\"string\",\"abc\",3]","[\"object\",\"number\",5,undefined]","[\"object\",\"number\",1.5,undefined]","[\"object\",\"boolean\",true,undefined]","[\"object\",\"symbol\",symbol,undefined]","[\"object\",\"bigint\",10,undefined]"],["[\"object\",\"string\",\"abc\",3]","[\"object\",\"number\",5,undefined]","[\"object\",\"number\",1.5,undefined]","[\"object\",\"boolean\",true,undefined]","[\"object\",\"symbol\",symbol,undefined]","[\"object\",\"bigint\",10,undefined]"],["[\"object\",\"string\",\"abc\",3]","[\"object\",\"number\",5,undefined]","[\"object\",\"number\",1.5,undefined]","[\"object\",\"boolean\",true,undefined]","[\"object\",\"symbol\",symbol,undefined]","[\"object\",\"bigint\",10,undefined]"]]
    array index getters: "[30,31,30]*30 [40,41,40]*30"
    named length and size: ["[0,3,\"n0\"]*16 [1,3,\"n1\"]*16 [2,3,\"n2\"]*16 [3,3,\"n3\"]*12","1 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1*2 2 3 9 1"]
    recursion: [50,"3*60","!RangeError","!RangeError"]
    errors: ["0*8 1*8 2*8 3*8 \"caught4\"*8 \"caught5\"*8 \"caught6\"*8 \"caught7\"*4","!TypeError","!TypeError","!TypeError"]
    garbage: 23750
    generators and async getters: "[[1,2],[1,2]]*60"
    super getters in methods: "[[\"B0\",0,0],\"static1\"]*16 [[\"B1\",1,1],\"static1\"]*16 [[\"B2\",2,2],\"static1\"]*16 [[\"B3\",3,3],\"static1\"]*12"
    inherited names: "1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\" 1 2 \"x\" 2 1 \"x\""
    """#

nonisolated(unsafe) private var swiftCalls = 0
nonisolated(unsafe) private var swiftCallNative: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UInt64, UInt64, UnsafePointer<UInt64>?, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)!

@Suite("Getters")
struct GetterTests {
    @Test("getters match Node.js",
          arguments: ["interpreter", "mapped image", "debugger statements", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(getterScript, moduleName: "getters.js", debugStatements: mode == "debugger statements")
        let linked = mode == "linked AOT with UBSan"
        let aotLib = linked || mode == "AOT with UBSan"
            ? try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(linked: linked), ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "getters.js")
                : try vm.loadModule(bytecode, sourceURL: "getters.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), getterExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    private static let pointClass = """
        const view = { default: { v: 3 } }, exports = {};
        Object.defineProperty(exports, "View", { enumerable: true, get: function () { return view.default; } });
        class Point {
          constructor(x) { this.x = x; this.list = [x]; this.child = null; }
          get px() { return this.x; } get size() { return this.list.length; } get last() { return this.list[this.list.length - 1]; } get isRoot() { return this.child === null; }
          get grow() { return this.x++; } get far() { return this.px; }
        }
        """

    @Test("AOT code has small getters inline", arguments: [
        ("o.px", "px", true), ("o.px + o.size * o.px", "size", true), ("o.child.last", "last", true), ("o.isRoot ? 1 : 2", "isRoot", true),
        ("exports.View.v", "get", true), ("o.grow", "grow", false), ("o.far", "far", false),
    ] as [(String, String, Bool)])
    func inlineGetters(expression: String, getter: String, isInline: Bool) throws {
        let bytecode = try JSCompiler.compile("(function () { \(Self.pointClass) function run(o) { return \(expression); } run(new Point(1)); })();", moduleName: "getters.js")
        let code = try AOTEmitter.emitCModule(bytecode)
        let ids = bytecode.functions.indices.filter { bytecode.functions[$0].name.hasSuffix(getter) }
        #expect(!ids.isEmpty)
        #expect(ids.contains { code.contains("if (_gId == \($0)u)") } == isInline, "\(ids)")
    }

    // Compiled functions keep the value of a data property until a write of that property. The value of a getter
    // changes with other writes.
    @Test("a function that reads a getter two times sees the writes between them", arguments: ["interpreter", "JIT", "AOT"])
    func writesBetweenReads(mode: String) throws {
        let bytecode = try JSCompiler.compile("""
            class Box { constructor(v) { this.v = v; } get value() { return this.v; } get twice() { return this.value * 2; } }
            const run = (o, n) => { let s = 0; for (let i = 0; i < n; i++) { s += o.value; o.v = i; s += o.value * 10 + o.twice; o.v++; s += o.twice; } return s; };
            let sum = 0;
            for (let i = 0; i < 20; i++) sum += run(new Box(i), 30);
            sum;
            """, moduleName: "getters.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM()
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "getters.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        #expect(try vm.run(loaded).asNumber == 131890)
    }

    @Test("getters of script code do not call Swift", .serialized, arguments: ["interpreter", "JIT", "AOT"])
    func staysInC(mode: String) throws {
        let bytecode = try JSCompiler.compile("""
            \(Self.pointClass)
            class Sub extends Point {}
            Object.defineProperty(view, "late", { get() { return this.default; } });
            function work(n) {
              const o = new Point(1), p = new Sub(2);
              let s = 0;
              for (let i = 0; i < n; i++) s += o.px + o.size + p.px + p.last + p.far + exports.View.v + view.late.v + (o.isRoot ? 1 : 0) + p["px"];
              return s;
            }
            """, moduleName: "getters.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "getters.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        swiftCallNative = vm.statePtr.pointee.ops.callNative
        vm.statePtr.pointee.ops.callNative = { state, callee, this, args, count, out in
            swiftCalls += 1
            return swiftCallNative(state, callee, this, args, count, out)
        }
        #expect(try vm.evaluate("work(1000)").asNumber == 17_000)
        swiftCalls = 0
        #expect(try vm.evaluate("work(2000)").asNumber == 34_000)
        #expect(swiftCalls < 100, "\(mode): \(swiftCalls) calls")
    }

    @Test("getters use fuel, also in functions without loops", arguments: ["interpreter", "JIT", "AOT"])
    func fuel(mode: String) throws {
        let bytecode = try JSCompiler.compile("""
            var leaves = 0;
            class Tree { constructor(n) { this.n = n; this.v = 1; } get value() { return this.v; } get sum() { if (this.n === 0) { leaves++; return this.value; } const o = new Tree(this.n - 1); return o.sum + o.sum; } }
            function start(n) { return new Tree(n).sum; }
            """, moduleName: "getters.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "getters.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        #expect(try vm.evaluate("start(8)").asNumber == 256)
        vm.setFuelBudget(1_000_000)
        #expect(try vm.evaluate("start(8)").asNumber == 256)
        vm.setFuelBudget(100_000)
        #expect(throws: (any Error).self) { _ = try vm.evaluate("start(60)") }
        #expect(try vm.evaluate("leaves").asNumber! < 100_000)
    }

    @Test("warm getters in forks, snapshots, and after a rollback", arguments: [false, true])
    func copies(gcStress: Bool) throws {
        let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.heap.gcStress = gcStress
        _ = try vm.evaluate("""
            var made = 0;
            class A { constructor(v) { this.v = v; } get g() { return this.v; } get h() { return this.g + made; } }
            globalThis.a = new A(1); globalThis.b = Object.create(new A(2)); globalThis.A = A;
            globalThis.read = () => { let r; for (let i = 0; i < 30; i++) r = [a.g, a.h, b.g, b.h].join(); return r; };
            read();
            """)
        #expect(vm.readString(try vm.evaluate("read()")) == "1,1,2,2")
        let checkpoint = try vm.checkpoint()
        #expect(vm.readString(try vm.evaluate("made = 5; a.v = 3; Object.defineProperty(A.prototype, 'g', { get() { return -this.v; }, configurable: true }); read()")) == "-3,2,-2,3")
        let copies = [try checkpoint.fork(), try JSVM(snapshotData: try vm.serializeSnapshot())]
        for (copy, expected) in zip(copies, ["1,1,2,2", "-3,2,-2,3"]) {
            copy.heap.gcStress = gcStress
            #expect(copy.readString(try copy.evaluate("read()")) == expected)
            #expect(copy.readString(try copy.evaluate("Object.defineProperty(A.prototype, 'g', { value: 7 }); read()")) == (expected == "1,1,2,2" ? "7,7,7,7" : "7,12,7,12"))
        }
        try vm.rollback(to: checkpoint)
        #expect(vm.readString(try vm.evaluate("read()")) == "1,1,2,2")
    }
}
