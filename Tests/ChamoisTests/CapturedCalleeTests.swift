import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Constructors, small functions, and objects that functions capture (LLP 0004, Static Callee Hints), with changes of the
// variables and properties between two uses. The last functions are random. The expected string comes from Node.js.
private let capturedCallees = #"""
    const out = [];
    const show = (v, d = 0) => typeof v === 'function' ? 'function' : typeof v === 'symbol' ? 'symbol' : Object.is(v, -0) ? '-0'
      : v !== null && typeof v === 'object' ? (d > 2 ? '...' : Array.isArray(v) ? '[' + v.map((e) => show(e, d + 1)).join() + ']' : '{' + Object.keys(v).map((k) => k + ':' + show(v[k], d + 1)).join() + '}') : typeof v === 'string' ? JSON.stringify(v) : String(v);
    // The text of a function is not the same in all engines.
    Function.prototype.toString = () => 'function';
    const attempt = (f) => { try { return show(f()); } catch (e) { return e instanceof Error ? '!' + e.name : '!' + show(e); } };
    // Runs a function 40 times first, so that all caches are warm.
    const check = (name, warm, ...uses) => {
      const r = [];
      let last = '';
      for (let i = 0; i < 40; i++) last = attempt(warm);
      r.push(last);
      for (const f of uses) r.push(attempt(f));
      r.push(attempt(warm));
      out.push(name + ': ' + r.join(' | '));
    };
    const values = [1, 2, -0, 0.5, "s", null, undefined, true, [1], { a: 1 }, 1e9];
    // Constructors and small functions that other functions capture.
    function Point(x, y) { this.x = x; this.y = y; }
    Point.prototype.plus = function (o) { return new Point(this.x + o.x, this.y + o.y); };
    Point.prototype.scale = function (k) { return new Point(this.x * k, this.y * k); };
    function Point3(x, y, z) { Point.call(this, x, y); this.z = z; }
    Point3.prototype.plus = function (o) { return new Point3(this.x + o.x, this.y + o.y, this.z + o.z); };
    function Line(a, b) { this.from = new Point(a, b); this.to = null; this.size = 0; }
    function Wrap(v) { this.v = v; if (v === 2) return { other: v }; }
    function Later(v) { this.point = new Later2(v); this.v = v; }
    function Later2(v) { this.w = v; }
    const Class = { create() { return function () { this.initialize.apply(this, arguments); }; } };
    const Color = Class.create(), Shape = Class.create();
    Color.prototype = { initialize(r, g) { this.r = r; this.g = g; }, add(o) { return new Color(this.r + o.r, this.g + o.g); } };
    Shape.prototype = { initialize(k) { this.color = new Color(k, 1); this.k = k; } };
    const point = (x, y) => new Point(x, y), sumOf = (p) => p.x + p.y, line = (a) => new Line(a, 2);
    let Changing = Point, Missing, count = 0;
    class Base { constructor(a) { this.a = a; } get twice() { return this.a * 2; } }
    class Derived extends Base { constructor(a, b) { super(a); this.b = b; } copy() { return new Derived(this.a, this.b); } }
    check('new', () => { const p = new Point(1, 2); return [p.x, p.y, p instanceof Point]; }, () => new Point(), () => new Point(1), () => new Point(1, 2, 3), () => Point(1, 2));
    check('plus', () => point(1, 2).plus(point(3, 4)), () => point('a', 1).plus(point(1, 'b')), () => point(1, 2).plus(null), () => point(0.5, -0).scale(-1));
    check('call of the parent', () => new Point3(1, 2, 3), () => new Point3(1, 2, 3).plus(new Point3(4, 5, 6)), () => Object.keys(new Point3(3)).join());
    check('nested', () => new Line(1, 2), () => { const l = line(5); l.to = l.from; l.from.x = 7; return l.to.x; }, () => line('a').from.x);
    check('returned object', () => new Wrap(1), () => new Wrap(2), () => new Wrap(3) instanceof Wrap, () => new Wrap(2) instanceof Wrap);
    check('later', () => new Later(1), () => new Later({ a: 1 }));
    check('initialize', () => new Color(1, 2).add(new Color(3, 4)), () => new Shape(7), () => new Shape(7).color.add(new Color('a', 'b')), () => new Color());
    check('changing constructor', () => { const p = new Changing(1, 2); return [Object.keys(p).join(), sumOf(p)]; },
      () => { Changing = Point3; const p = new Changing(1, 2, 3); Changing = Line; const l = new Changing(4, 5); Changing = Point; return [p, l, new Changing(6, 7)]; },
      () => { Changing = () => 1; try { return new Changing(1, 2); } finally { Changing = Point; } }, () => new Missing(1), () => { Missing = Point; try { return new Missing(1, 2); } finally { Missing = undefined; } });
    check('changing prototype', () => new Color(1, 2).add(new Color(3, 4)).r, () => { const old = Color.prototype; Color.prototype = { initialize(r) { this.q = r; } }; try { return [new Color(5), new Shape(6)]; } finally { Color.prototype = old; } });
    check('changing initialize', () => new Shape(1).color.g, () => { const old = Color.prototype.initialize; Color.prototype.initialize = function (r, g) { this.g = r; this.r = g; }; try { return new Shape(5); } finally { Color.prototype.initialize = old; } });
    check('setter of the prototype', () => new Point(1, 2).x, () => { Object.defineProperty(Point.prototype, 'x', { set(v) { count += v; }, get() { return 'get'; }, configurable: true }); try { return [new Point(5, 6), new Point3(1, 2, 3), count]; } finally { delete Point.prototype.x; } }, () => new Point(8, 9));
    check('classes', () => new Derived(1, 2).copy(), () => new Derived(3, 4).twice, () => Derived(1), () => new Derived(5, 6).copy() instanceof Base);
    check('functions as values', () => [1, 2, 3].map((v) => new Point(v, v).scale(2).x), () => [point, line].map((f) => f(1, 2)), () => [Point, Point3, Wrap].map((C) => Object.keys(new C(1, 2, 3)).join()));
    check('in a loop', () => { let p = point(0, 0), n = 0; for (let i = 0; i < 20; i++) { p = p.plus(new Point(i, 1)); n += sumOf(p); if (i === 9) p = p.scale(0.5); } return [p, n]; });

    // Paths of properties that start at a captured variable.
    let lib = { math: { Vector: Point, k: 2, get next() { return ++count; }, nested: { v: 1 } }, name: 'one' };
    const constant = { math: { k: 3, nested: { v: 5 } } };
    const replace = (k) => { lib = { math: { Vector: Point3, k, next: 0, nested: { v: k } }, name: 'two' }; };
    const restore = () => { lib = first; lib.math = firstMath; firstMath.k = 2; firstMath.nested = { v: 1 }; constant.math.k = 3; constant.math.nested.v = 5; count = 0; };
    const first = lib, firstMath = lib.math, bump = () => lib.math.k++, readK = () => lib.math.k + constant.math.k;
    const twice = (name, f, ...more) => check(name, () => { restore(); return f(); }, ...more.map((g) => () => { restore(); return g(); }));
    twice('same path', () => [lib.math.k, lib.math.k + lib.math.nested.v, lib.math.nested.v], () => constant.math.k * constant.math.k + constant.math.nested.v - constant.math.nested.v);
    twice('write between', () => { const a = lib.math.k; lib.math.k = 7; const b = lib.math.k; lib.math = { k: 9 }; return [a, b, lib.math.k]; }, () => { const a = constant.math.nested.v; constant.math.nested.v = a + 1; return [a, constant.math.nested.v]; });
    twice('other variable between', () => { const a = lib.math.k + lib.math.k; lib = { math: { k: 'new' } }; return [a, lib.math.k, lib.math.k]; });
    twice('call between', () => { const a = lib.math.k + lib.math.k; bump(); const b = lib.math.k; replace(5); return [a, b, lib.math.k, lib.math.nested.v, lib.name]; }, () => [lib.math.k, readK(), lib.math.k]);
    twice('getter', () => [lib.math.next, lib.math.next, lib.math.next, count]);
    twice('getter that writes', () => { const o = { get g() { replace(8); return 1; } }; return [lib.math.k, lib.math.nested.v, o.g, lib.math.k, lib.math.nested.v]; });
    twice('conversion that writes', () => { const o = { valueOf() { replace(6); return 1; } }; return [lib.math.k + lib.math.k, lib.math.k + o, lib.math.k]; });
    twice('in a loop', () => { let s = 0; for (let i = 0; i < 6; i++) { s += lib.math.k * lib.math.nested.v; if (i === 2) replace(4); if (i === 4) lib.math.nested = { v: 10 }; s += lib.math.nested.v; } return s; });
    twice('in branches', () => [0, 1, 2].map((i) => { let r = lib.math.k; if (i === 1) lib.math.k = 20; else if (i === 2) replace(30); r += lib.math.k; return r + lib.math.k; }));
    twice('constructor on a path', () => [new lib.math.Vector(1, 2), new lib.math.Vector(3, 4).plus(new lib.math.Vector(5, 6))], () => { const a = new lib.math.Vector(1, 2); replace(1); return [a, new lib.math.Vector(1, 2, 3)]; });
    twice('missing', () => { lib.math = null; return lib.math.k; }, () => { lib = undefined; return lib.math; }, () => { delete lib.math; return typeof lib.math; }, () => lib.math.none?.k);
    twice('many objects', () => { let s = 0; for (let i = 0; i < 200; i++) { const p = new lib.math.Vector(i, lib.math.k); s += p.x * lib.math.k + p.y; if (i % 50 === 49) lib.math.k++; } return s; });
    twice('before the declaration', () => { const f = () => late.a.b + late.a.b; let r; try { r = f(); } catch (e) { r = e.name; } const late = { a: { b: 2 } }; return [r, f(), late.a.b]; });
    twice('own variable', () => { let box = { a: { b: 1 } }; const set = (v) => { box = { a: { b: v } }; }; const f = () => { const r = [box.a.b, box.a.b]; set(3); r.push(box.a.b, box.a.b); box.a.b = 4; r.push(box.a.b); return r; }; return f().concat(f()); });
    // A test for each callback: the function has its own captured variables.
    twice('two closures', () => { const make = (v) => { let o = { p: { q: v } }; return [() => o.p.q + o.p.q, () => { o = { p: { q: v + 1 } }; }]; }; const [a, b] = make(1), [c, d] = make('x'); const r = [a(), c()]; b(); r.push(a(), c()); d(); return r.concat(a(), c()); });
    restore();

    // Random functions.
    let V0 = 1, G0 = 0;
    function P00(a, b) { this.a = a; this.b = b; }
    let P0 = P00;
    function Q0(a) { P00.call(this, a, 1); this.c = a; this.h = 2; }
    function W0(a) { this.a = a; this.p = new P00(a, 7); this.b = 3; }
    const Class0 = { create() { return function () { this.start.apply(this, arguments); }; } };
    const I0 = Class0.create();
    I0.prototype = { start: function (a, b) { this.a = a; this.b = b; }, mk(v) { return new P00(v, this.a); } };
    P00.prototype.mk = function (v) { return new P00(this.a, v); };
    Q0.prototype = { mk(v) { return new Q0(v); } };
    W0.prototype.mk = function (v) { return new P0(v, 2); };
    function mk0(v) { return new P00(v, 2); }
    function lib0(v) {
      const part = (n) => ({ k: n, o: { x: n + 1, y: v, sum(z) { return this.x + z; } }, f(z) { return this.k ? z : v; }, C: P00, get d() { G0++; if ((G0 & 7) === 5) this.k = G0; if ((G0 & 15) === 9) L0 = K0; return this.k; } });
      return { A: part(1), B: part(10) };
    }
    let L0 = lib0(0);
    const K0 = lib0(5);
    function set0(v) { L0.A.k = v; V0 = 3; L0 = { A: L0.B, B: L0.A }; }
    const reset0 = () => { V0 = 1; G0 = 0; P0 = P00; L0 = lib0(0); Object.assign(K0, lib0(5)); };
    function f0_0(p, q) { const r = []; let c = new P0(p, q); delete K0.A.o.y; c = new I0(L0.A.o.y, L0.A.o.x); set0(L0.A.k); L0.B.o = { y: L0.A.k, x: c.a, sum: K0.A.f }; P0 = P00; r.push((p + null), p); return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f0_1(p, q) { const r = []; let c = new P0(p, q); V0 = L0.A.o.sum(p); L0.A.o.x = (L0.A.d + L0.B.o.y); r.push(new L0.A.C("s", L0.B.k)); L0.A = L0.B; c = new L0.A.C(p); L0.A.k = (q * c.b); r.push(new P0(V0, q) instanceof P0); if ((new I0(K0.A.d, p)).a) { r.push(c.mk(p) instanceof P0); } else { L0.A = L0.B; } return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f0_2(p, q) { const r = []; let c = new P0(p, q); if (K0.B.k) { L0 = lib0(p); } else { r.push((K0.A.o.sum(null) + f0_1(2, 0.5))); } for (let i = 0; i < 4; i++) { r.push(K0.B.o.sum(c.b), L0.A.d); r.push(2); r.push(new L0.B.C(2) instanceof P0); } r.push(c.a, (q + K0.B.o.x)); { const t = K0.A; r.push(t.k, t.o.x, L0.A.k); } for (let i = 0; i < 2; i++) { c = new P0(K0.A.d); delete L0.B.o.y; V0 = K0.A.f(L0.A.d); } set0(L0.A.k); P0 = P00; K0.A.o.x = (L0.A.o.y * "s"); return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f0_3(p, q) { const r = []; let c = new P0(p, q); K0.A.k = (L0.A.d ? L0.A.o.x : L0.A.o.x); for (let i = 0; i < 4; i++) { V0 = f0_2(c.a, "s"); r.push(V0); r.push((L0.B.o.x * L0.A.o.x)); } P0 = P0; P0 = P00; return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f0_4(p, q) { const r = []; let c = new P0(p, q); set0(L0.A.o.x); c = new Q0(p); r.push(1); r.push(new P0(K0.A.o.x, L0.A.o.x)); return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f0_5(p, q) { const r = []; let c = new P0(p, q); r.push(new Q0(L0.A.o.x)); r.push(K0.B.o.x); r.push(f0_1(c.a, K0.B.o.x), f0_1(K0.A.o.y, null)); r.push((L0.A.f(p) + K0.A.f(L0.A.o.x))); r.push(L0.A.k); if (null) { r.push((K0.B.k + L0.A.d)); } else { r.push(p); } r.push(L0.A.d); return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    for (const f of [f0_0, f0_1, f0_2, f0_3, f0_4, f0_5]) { reset0(); check('0 ' + f.name, () => { reset0(); return f(1, 2); }, ...values.map((v) => () => f(v, 3)), ...values.map((v) => () => f(2, v))); }
    let V1 = 1, G1 = 0;
    function P01(a, b) { this.a = a; this.b = b; }
    let P1 = P01;
    function Q1(a) { P01.call(this, a, 1); this.c = a; this.h = 2; }
    function W1(a) { this.a = a; this.p = new P01(a, 7); this.b = 3; }
    const Class1 = { create() { return function () { this.start.apply(this, arguments); }; } };
    const I1 = Class1.create();
    I1.prototype = { start: function (a, b) { this.a = a; this.b = b; }, mk(v) { return new P01(v, this.a); } };
    P01.prototype.mk = function (v) { return new P01(this.a, v); };
    Q1.prototype = { mk(v) { return new Q1(v); } };
    W1.prototype.mk = function (v) { return new P1(v, 2); };
    function mk1(v) { return new P01(v, 2); }
    function lib1(v) {
      const part = (n) => ({ k: n, o: { x: n + 1, y: v, sum(z) { return this.x + z; } }, f(z) { return this.k ? z : v; }, C: P01, get d() { G1++; if ((G1 & 7) === 5) this.k = G1; if ((G1 & 15) === 9) L1 = K1; return this.k; } });
      return { A: part(1), B: part(10) };
    }
    let L1 = lib1(0);
    const K1 = lib1(5);
    function set1(v) { L1.A.k = v; V1 = 3; L1 = { A: L1.B, B: L1.A }; }
    const reset1 = () => { V1 = 1; G1 = 0; P1 = P01; L1 = lib1(0); Object.assign(K1, lib1(5)); };
    function f1_0(p, q) { const r = []; let c = new P1(p, q); delete L1.A.o.y; r.push(c.b); L1.A = L1.B; L1.A = L1.B; return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f1_1(p, q) { const r = []; let c = new P1(p, q); P1 = function (a, b) { this.b = b; this.a = a; this.e = 1; }; r.push(L1.A.f(K1.A.o.x), c.b); V1 = V1; L1.A = L1.B; for (let i = 0; i < 2; i++) { r.push(c.mk(L1.B.o.x)); L1 = lib1(c.a); r.push(c.mk(1) instanceof P1); } c = new P1(V1, V1); return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f1_2(p, q) { const r = []; let c = new P1(p, q); P1 = P01; r.push(new I1(c.b, c.a) instanceof P1); delete L1.A.o.y; r.push(c.b); return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f1_3(p, q) { const r = []; let c = new P1(p, q); set1(V1); r.push(L1.A.k, q); L1.A = L1.B; return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f1_4(p, q) { const r = []; let c = new P1(p, q); delete L1.A.o.y; L1.A.o.x = K1.A.k; L1.A.o = { y: L1.A.o.x, x: L1.A.o.y, sum: K1.B.f }; if (L1.A.o.y) { r.push((L1.A.o.sum(0.5) + L1.B.o.sum(L1.A.o.y))); } else { V1 = c.a; } c = new W1(c.a); L1.B.k = (null + c.b); r.push(L1.A.f(q), L1.A.f(L1.B.o.x)); if (c.b) { L1.A.o.x = (new Q1(L1.A.k)).a; } else { r.push((c.mk(c.b)).a); } return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f1_5(p, q) { const r = []; let c = new P1(p, q); r.push(p); V1 = c.a; if ((K1.A.d + L1.A.o.y)) { r.push(new W1(K1.A.o.x) instanceof P1); } else { set1(V1); } c = new W1(p); L1.A.o.x = L1.A.f(L1.A.o.y); r.push(new L1.A.C(L1.B.o.x, L1.A.o.y)); if (K1.A.o.x) { r.push((L1.A.o.y * null), c.a); } else { r.push(mk1(L1.B.k)); } delete K1.A.o.y; return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    for (const f of [f1_0, f1_1, f1_2, f1_3, f1_4, f1_5]) { reset1(); check('1 ' + f.name, () => { reset1(); return f(1, 2); }, ...values.map((v) => () => f(v, 3)), ...values.map((v) => () => f(2, v))); }
    let V2 = 1, G2 = 0;
    function P02(a, b) { this.a = a; this.b = b; }
    let P2 = P02;
    function Q2(a) { P02.call(this, a, 1); this.c = a; this.h = 2; }
    function W2(a) { this.a = a; this.p = new P02(a, 7); this.b = 3; }
    const Class2 = { create() { return function () { this.start.apply(this, arguments); }; } };
    const I2 = Class2.create();
    I2.prototype = { start: function (a, b) { this.a = a; this.b = b; }, mk(v) { return new P02(v, this.a); } };
    P02.prototype.mk = function (v) { return new P02(this.a, v); };
    Q2.prototype = { mk(v) { return new Q2(v); } };
    W2.prototype.mk = function (v) { return new P2(v, 2); };
    function mk2(v) { return new P02(v, 2); }
    function lib2(v) {
      const part = (n) => ({ k: n, o: { x: n + 1, y: v, sum(z) { return this.x + z; } }, f(z) { return this.k ? z : v; }, C: P02, get d() { G2++; if ((G2 & 7) === 5) this.k = G2; if ((G2 & 15) === 9) L2 = K2; return this.k; } });
      return { A: part(1), B: part(10) };
    }
    let L2 = lib2(0);
    const K2 = lib2(5);
    function set2(v) { L2.A.k = v; V2 = 3; L2 = { A: L2.B, B: L2.A }; }
    const reset2 = () => { V2 = 1; G2 = 0; P2 = P02; L2 = lib2(0); Object.assign(K2, lib2(5)); };
    function f2_0(p, q) { const r = []; let c = new P2(p, q); set2(L2.A.k); for (let i = 0; i < 2; i++) { c = new P2(p); V2 = (q + L2.A.k); K2.A.o.x = p; } delete L2.A.o.y; return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f2_1(p, q) { const r = []; let c = new P2(p, q); r.push((new L2.A.C(q)).a); r.push(L2.A.o.x); r.push(mk2(0.5) instanceof P2); for (let i = 0; i < 2; i++) { r.push(K2.B.f(L2.A.k)); c = new P2(K2.A.k); r.push(c.mk(L2.A.k) instanceof P2); } r.push(new W2(p) instanceof P2); r.push(f2_0(c.a, K2.B.o.x)); P2 = P2; return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f2_2(p, q) { const r = []; let c = new P2(p, q); r.push((L2.A.k + p)); set2(L2.A.o.x); { const t = L2.B; r.push(t.k, t.o.x, K2.A.k); } return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f2_3(p, q) { const r = []; let c = new P2(p, q); r.push((L2.A.o.y + (0.5 + K2.A.o.y))); delete K2.A.o.y; if (L2.A.f(c.a)) { r.push(L2.A.o.sum((new I2(V2, c.b)).a)); } else { set2(L2.A.k); } c = new P2(p, L2.A.d); L2.B.k = L2.A.o.sum(c.a); r.push(new I2(K2.A.o.x, p) instanceof P2); return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f2_4(p, q) { const r = []; let c = new P2(p, q); r.push((new P2(c.a)).a); r.push(new L2.A.C(L2.A.k, L2.A.o.x) instanceof P2); r.push(L2.A.k); r.push((new K2.A.C(K2.A.d, c.b)).a); K2.B.o.x = L2.A.d; c = new Q2(L2.B.o.x); delete K2.A.o.y; r.push(c.mk(V2) instanceof P2); return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    function f2_5(p, q) { const r = []; let c = new P2(p, q); L2.B.k = L2.A.o.y; r.push(L2.A.o.x); for (let i = 0; i < 3; i++) { r.push(new P2(L2.A.k)); r.push(L2.A.o.x); L2.B.k = c.a; } delete L2.B.o.y; return r.concat(c.a).slice(-9).map((x) => typeof x === 'object' ? x : [x]); }
    for (const f of [f2_0, f2_1, f2_2, f2_3, f2_4, f2_5]) { reset2(); check('2 ' + f.name, () => { reset2(); return f(1, 2); }, ...values.map((v) => () => f(v, 3)), ...values.map((v) => () => f(2, v))); }
    """#

private let capturedCalleesExpected = #"""
    new: [1,2,true] | {x:undefined,y:undefined} | {x:1,y:undefined} | {x:1,y:2} | !TypeError | [1,2,true]
    plus: {x:4,y:6} | {x:"a1",y:"1b"} | !TypeError | {x:-0.5,y:0} | {x:4,y:6}
    call of the parent: {x:1,y:2,z:3} | {x:5,y:7,z:9} | "x,y,z" | {x:1,y:2,z:3}
    nested: {from:{x:1,y:2},to:null,size:0} | 7 | "a" | {from:{x:1,y:2},to:null,size:0}
    returned object: {v:1} | {other:2} | true | false | {v:1}
    later: {point:{w:1},v:1} | {point:{w:{a:1}},v:{a:1}} | {point:{w:1},v:1}
    initialize: {r:4,g:6} | {color:{r:7,g:1},k:7} | {r:"7a",g:"1b"} | {r:undefined,g:undefined} | {r:4,g:6}
    changing constructor: ["x,y",3] | [{x:1,y:2,z:3},{from:{x:4,y:5},to:null,size:0},{x:6,y:7}] | !TypeError | !TypeError | {x:1,y:2} | ["x,y",3]
    changing prototype: 4 | [{q:5},{color:{q:6},k:6}] | 4
    changing initialize: 1 | {color:{g:5,r:1},k:5} | 1
    setter of the prototype: 1 | [{y:6},{x:1,y:2,z:3},5] | {x:8,y:9} | 1
    classes: {a:1,b:2} | 6 | !TypeError | true | {a:1,b:2}
    functions as values: [2,4,6] | [{x:1,y:2},{from:{x:1,y:2},to:null,size:0}] | ["x,y","x,y,z","v"] | [2,4,6]
    in a loop: [{x:167.5,y:15},1265] | [{x:167.5,y:15},1265]
    same path: [2,3,1] | 9 | [2,3,1]
    write between: [2,7,9] | [5,6] | [2,7,9]
    other variable between: [4,"new","new"] | [4,"new","new"]
    call between: [4,3,5,5,"two"] | [2,5,2] | [4,3,5,5,"two"]
    getter: [1,2,3,3] | [1,2,3,3]
    getter that writes: [2,1,1,8,8] | [2,1,1,8,8]
    conversion that writes: [4,3,6] | [4,3,6]
    in a loop: 108 | 108
    in branches: [6,42,80] | [6,42,80]
    constructor on a path: [{x:1,y:2},{x:8,y:10}] | [{x:1,y:2},{x:1,y:2,z:3}] | [{x:1,y:2},{x:8,y:10}]
    missing: !TypeError | !TypeError | "undefined" | undefined | !TypeError
    many objects: 82850 | 82850
    before the declaration: ["ReferenceError",4,2] | ["ReferenceError",4,2]
    own variable: [1,1,3,3,4,4,4,3,3,4] | [1,1,3,3,4,4,4,3,3,4]
    two closures: [2,"xx",4,"xx",4,"x1x1"] | [2,"xx",4,"xx",4,"x1x1"]
    0 f0_0: [[1],[1],[0]] | [[1],[1],[0]] | [[2],[2],[10]] | [[0],[-0],[1]] | [[0.5],[0.5],[10]] | [["snull"],["s"],[1]] | [[0],null,[10]] | [[NaN],[undefined],[1]] | [[1],[true],[10]] | [["1null"],[1],[1]] | [["[object Object]null"],{a:1},[10]] | [[1000000000],[1000000000],[1]] | [[2],[2],[10]] | [[2],[2],[1]] | [[2],[2],[10]] | [[2],[2],[1]] | [[2],[2],[10]] | [[2],[2],[1]] | [[2],[2],[10]] | [[2],[2],[1]] | [[2],[2],[10]] | [[2],[2],[1]] | [[2],[2],[10]] | [[1],[1],[0]]
    0 f0_1: [{a:"s",b:10},[true],[true],[1]] | [{a:"s",b:NaN},[true],[true],[1]] | [{a:"s",b:5},[true],[true],[2]] | [{a:"s",b:NaN},[true],[true],[-0]] | [{a:"s",b:10},[true],[0.5]] | [{a:"s",b:NaN},[true],["s"]] | [{a:"s",b:13},[true],null] | [{a:"s",b:NaN},[true],[undefined]] | [{a:"s",b:NaN},[true],[true]] | [{a:"s",b:NaN},[true],[1]] | [{a:"s",b:21},[true],{a:1}] | [{a:"s",b:NaN},[true],[1000000000]] | [{a:"s",b:NaN},[true],[2]] | [{a:"s",b:NaN},[true],[2]] | [{a:"s",b:29},[true],[2]] | [{a:"s",b:NaN},[true],[2]] | [{a:"s",b:NaN},[true],[2]] | [{a:"s",b:NaN},[true],[2]] | [{a:"s",b:37},[true],[2]] | [{a:"s",b:NaN},[true],[2]] | [{a:"s",b:NaN},[true],[2]] | [{a:"s",b:NaN},[true],[2]] | [{a:"s",b:45},[true],[2]] | [{a:"s",b:10},[true],[true],[1]]
    0 f0_2: [[1],[2],[true],[1],[13],[1],[2],[1],[5]] | [[5],[2],[true],[1],[14],[5],[NaN],[5],[13]] | [[1],[2],[true],[2],[14],[13],[NaN],[1],[21]] | [[21],[2],[true],[-0],[14],[21],[NaN],[21],[29]] | [[1],[2],[true],[0.5],[14],[29],[NaN],[1],[37]] | [[37],[2],[true],["s"],[14],[37],[NaN],[37],[45]] | [[1],[2],[true],null,[14],[45],[NaN],[1],[53]] | [[53],[2],[true],[undefined],[14],[53],[NaN],[53],[61]] | [[1],[2],[true],[true],[14],[61],[NaN],[1],[69]] | [[69],[2],[true],[1],[14],[69],[NaN],[69],[77]] | [[1],[2],[true],{a:1},[14],[77],[NaN],[1],[85]] | [[85],[2],[true],[1000000000],[14],[85],[NaN],[85],[93]] | [[1],[2],[true],[2],[12],[93],[NaN],[1],[101]] | [[101],[2],[true],[2],[13],[101],[NaN],[101],[109]] | [[1],[2],[true],[2],[11],[109],[NaN],[1],[117]] | [[117],[2],[true],[2],[11.5],[117],[NaN],[117],[125]] | [[1],[2],[true],[2],["s11"],[125],[NaN],[1],[133]] | [[133],[2],[true],[2],[11],[133],[NaN],[133],[141]] | [[1],[2],[true],[2],[NaN],[141],[NaN],[1],[149]] | [[149],[2],[true],[2],[12],[149],[NaN],[149],[157]] | [[1],[2],[true],[2],["111"],[157],[NaN],[1],[165]] | [[165],[2],[true],[2],["[object Object]11"],[165],[NaN],[165],[173]] | [[1],[2],[true],[2],[1000000011],[173],[NaN],[1],[181]] | [[1],[2],[true],[1],[13],[1],[2],[1],[5]]
    0 f0_3: [[[5],[2],[true],[1],["s11"],[2],[2],[5],[2]],[NaN],[[13],[2],[true],[1],["s11"],[2],[NaN],[13],[2]],[22],[[21],[2],[true],[1],["s11"],[2],[NaN],[21],[2]],[NaN],[[29],[2],[true],[1],["s11"],[2],[NaN],[29],[2]],[22],[1]] | [[[37],[2],[true],[1],["s11"],[11],[NaN],[37],[11]],[NaN],[[45],[2],[true],[1],["s11"],[11],[NaN],[45],[11]],[22],[[53],[2],[true],[1],["s11"],[11],[NaN],[53],[11]],[NaN],[[61],[2],[true],[1],["s11"],[11],[NaN],[61],[11]],[22],[1]] | [[[69],[2],[true],[2],["s11"],[11],[NaN],[69],[11]],[NaN],[[77],[2],[true],[2],["s11"],[11],[NaN],[77],[11]],[22],[[85],[2],[true],[2],["s11"],[11],[NaN],[85],[11]],[NaN],[[93],[2],[true],[2],["s11"],[11],[NaN],[93],[11]],[22],[2]] | [[[101],[2],[true],[-0],["s11"],[11],[NaN],[101],[11]],[NaN],[[109],[2],[true],[-0],["s11"],[11],[NaN],[109],[11]],[22],[[117],[2],[true],[-0],["s11"],[11],[NaN],[117],[11]],[NaN],[[125],[2],[true],[-0],["s11"],[11],[NaN],[125],[11]],[22],[-0]] | [[[1],[2],[true],[0.5],["s11"],[11],[NaN],[11],[11]],[NaN],[[1],[2],[true],[0.5],["s11"],[141],[NaN],[1],[141]],[22],[[1],[2],[true],[0.5],["s11"],[141],[NaN],[141],[141]],[NaN],[[1],[2],[true],[0.5],["s11"],[157],[NaN],[1],[157]],[22],[0.5]] | [[[11],[2],[true],["s"],["s11"],[11],[NaN],[11],[173]],[NaN],[[1],[2],[true],["s"],["s11"],[173],[NaN],[1],[181]],[22],[[181],[2],[true],["s"],["s11"],[181],[NaN],[181],[189]],[NaN],[[1],[2],[true],["s"],["s11"],[189],[NaN],[1],[197]],[22],["s"]] | [[[11],[2],[true],null,["s11"],[11],[NaN],[11],[205]],[NaN],[[1],[2],[true],null,["s11"],[205],[NaN],[1],[205]],[22],[[205],[2],[true],null,["s11"],[205],[NaN],[205],[221]],[NaN],[[1],[2],[true],null,["s11"],[221],[NaN],[1],[221]],[22],null] | [[[11],[2],[true],[undefined],["s11"],[11],[NaN],[11],[237]],[NaN],[[1],[2],[true],[undefined],["s11"],[237],[NaN],[1],[245]],[22],[[245],[2],[true],[undefined],["s11"],[245],[NaN],[245],[253]],[NaN],[[1],[2],[true],[undefined],["s11"],[253],[NaN],[1],[261]],[22],[undefined]] | [[[269],[2],[true],[true],["s11"],[NaN],[NaN],[269],[NaN]],[22],[[277],[2],[true],[true],["s11"],[NaN],[NaN],[277],[NaN]],[NaN],[[285],[2],[true],[true],["s11"],[NaN],[NaN],[285],[NaN]],[22],[[293],[2],[true],[true],["s11"],[NaN],[NaN],[293],[NaN]],[NaN],[true]] | [[[301],[2],[true],[1],["s11"],[11],[NaN],[301],[11]],[22],[[309],[2],[true],[1],["s11"],[11],[NaN],[309],[11]],[NaN],[[317],[2],[true],[1],["s11"],[11],[NaN],[317],[11]],[22],[[325],[2],[true],[1],["s11"],[11],[NaN],[325],[11]],[NaN],[1]] | [[[333],[2],[true],{a:1},["s11"],[11],[NaN],[333],[11]],[22],[[341],[2],[true],{a:1},["s11"],[11],[NaN],[341],[11]],[NaN],[[349],[2],[true],{a:1},["s11"],[11],[NaN],[349],[11]],[22],[[357],[2],[true],{a:1},["s11"],[11],[NaN],[357],[11]],[NaN],{a:1}] | [[[365],[2],[true],[1000000000],["s11"],[11],[NaN],[365],[11]],[22],[[373],[2],[true],[1000000000],["s11"],[11],[NaN],[373],[11]],[NaN],[[381],[2],[true],[1000000000],["s11"],[11],[NaN],[381],[11]],[22],[[389],[2],[true],[1000000000],["s11"],[11],[NaN],[389],[11]],[NaN],[1000000000]] | [[[1],[2],[true],[2],["s11"],[11],[NaN],[1],[11]],[22],[[1],[2],[true],[2],["s11"],[11],[NaN],[11],[11]],[NaN],[[1],[2],[true],[2],["s11"],[413],[NaN],[1],[413]],[22],[[1],[2],[true],[2],["s11"],[413],[NaN],[413],[413]],[NaN],[2]] | [[[1],[2],[true],[2],["s11"],[11],[NaN],[1],[437]],[22],[[437],[2],[true],[2],["s11"],[437],[NaN],[437],[445]],[NaN],[[1],[2],[true],[2],["s11"],[445],[NaN],[1],[453]],[22],[[453],[2],[true],[2],["s11"],[453],[NaN],[453],[461]],[NaN],[2]] | [[[1],[2],[true],[2],["s11"],[11],[NaN],[1],[11]],[22],[[11],[2],[true],[2],["s11"],[11],[NaN],[11],[477]],[NaN],[[1],[2],[true],[2],["s11"],[477],[NaN],[1],[477]],[22],[[477],[2],[true],[2],["s11"],[477],[NaN],[477],[493]],[NaN],[2]] | [[[1],[2],[true],[2],["s11"],[11],[NaN],[1],[501]],[22],[[501],[2],[true],[2],["s11"],[501],[NaN],[501],[509]],[NaN],[[1],[2],[true],[2],["s11"],[509],[NaN],[1],[517]],[22],[[517],[2],[true],[2],["s11"],[517],[NaN],[517],[525]],[NaN],[2]] | [[[533],[2],[true],[2],["s11"],[11],[NaN],[533],[11]],[NaN],[[541],[2],[true],[2],["s11"],[11],[NaN],[541],[11]],[22],[[549],[2],[true],[2],["s11"],[11],[NaN],[549],[11]],[NaN],[[557],[2],[true],[2],["s11"],[11],[NaN],[557],[11]],[22],[2]] | [[[565],[2],[true],[2],["s11"],[11],[NaN],[565],[11]],[NaN],[[573],[2],[true],[2],["s11"],[11],[NaN],[573],[11]],[22],[[581],[2],[true],[2],["s11"],[11],[NaN],[581],[11]],[NaN],[[589],[2],[true],[2],["s11"],[11],[NaN],[589],[11]],[22],[2]] | [[[597],[2],[true],[2],["s11"],[11],[NaN],[597],[11]],[NaN],[[605],[2],[true],[2],["s11"],[11],[NaN],[605],[11]],[22],[[613],[2],[true],[2],["s11"],[11],[NaN],[613],[11]],[NaN],[[621],[2],[true],[2],["s11"],[11],[NaN],[621],[11]],[22],[2]] | [[[629],[2],[true],[2],["s11"],[11],[NaN],[629],[11]],[NaN],[[637],[2],[true],[2],["s11"],[11],[NaN],[637],[11]],[22],[[645],[2],[true],[2],["s11"],[11],[NaN],[645],[11]],[NaN],[[653],[2],[true],[2],["s11"],[11],[NaN],[653],[11]],[22],[2]] | [[[1],[2],[true],[2],["s11"],[11],[NaN],[11],[11]],[NaN],[[1],[2],[true],[2],["s11"],[669],[NaN],[1],[669]],[22],[[1],[2],[true],[2],["s11"],[669],[NaN],[669],[669]],[NaN],[[1],[2],[true],[2],["s11"],[685],[NaN],[1],[685]],[22],[2]] | [[[11],[2],[true],[2],["s11"],[11],[NaN],[11],[701]],[NaN],[[1],[2],[true],[2],["s11"],[701],[NaN],[1],[709]],[22],[[709],[2],[true],[2],["s11"],[709],[NaN],[709],[717]],[NaN],[[1],[2],[true],[2],["s11"],[717],[NaN],[1],[725]],[22],[2]] | [[[11],[2],[true],[2],["s11"],[11],[NaN],[11],[733]],[NaN],[[1],[2],[true],[2],["s11"],[733],[NaN],[1],[733]],[22],[[733],[2],[true],[2],["s11"],[733],[NaN],[733],[749]],[NaN],[[1],[2],[true],[2],["s11"],[749],[NaN],[1],[749]],[22],[2]] | [[[5],[2],[true],[1],["s11"],[2],[2],[5],[2]],[NaN],[[13],[2],[true],[1],["s11"],[2],[NaN],[13],[2]],[22],[[21],[2],[true],[1],["s11"],[2],[NaN],[21],[2]],[NaN],[[29],[2],[true],[1],["s11"],[2],[NaN],[29],[2]],[22],[1]]
    0 f0_4: [[1],{a:2,b:11},[1]] | [[1],{a:2,b:2},[1]] | [[1],{a:2,b:11},[2]] | [[1],{a:2,b:2},[-0]] | [[1],{a:2,b:11},[0.5]] | [[1],{a:2,b:2},["s"]] | [[1],{a:2,b:11},null] | [[1],{a:2,b:2},[undefined]] | [[1],{a:2,b:11},[true]] | [[1],{a:2,b:2},[1]] | [[1],{a:2,b:11},{a:1}] | [[1],{a:2,b:2},[1000000000]] | [[1],{a:2,b:11},[2]] | [[1],{a:2,b:2},[2]] | [[1],{a:2,b:11},[2]] | [[1],{a:2,b:2},[2]] | [[1],{a:2,b:11},[2]] | [[1],{a:2,b:2},[2]] | [[1],{a:2,b:11},[2]] | [[1],{a:2,b:2},[2]] | [[1],{a:2,b:11},[2]] | [[1],{a:2,b:2},[2]] | [[1],{a:2,b:11},[2]] | [[1],{a:2,b:11},[1]]
    0 f0_5: [{a:2,b:1,c:2,h:2},[11],[{a:"s",b:10},[true],[true],[1]],[{a:"s",b:NaN},[true],[true],[5]],[NaN],[NaN],[1],[5],[1]] | [{a:NaN,b:1,c:NaN,h:2},[11],[{a:"s",b:5},[true],[true],[1]],[{a:"s",b:NaN},[true],[true],[5]],[3],[1],[1],[1],[1]] | [{a:2,b:1,c:2,h:2},[11],[{a:"s",b:10},[true],[2]],[{a:"s",b:13},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:18,b:1,c:18,h:2},[18],[{a:"s",b:NaN},[true],[-0]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[-0],[NaN],[-0]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:21},[true],[0.5]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[0.5],[NaN],[0.5]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:NaN},[true],["s"]],[{a:"s",b:NaN},[true],[true],[5]],["sNaN"],[29],["s"],[29],["s"]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:29},[true],null],[{a:"s",b:NaN},[true],[5]],[10],[NaN],null,[NaN],null] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:NaN},[true],[true],[undefined]],[{a:"s",b:37},[true],[5]],[10],[NaN],[undefined],[NaN],[undefined]] | [{a:42,b:1,c:42,h:2},[42],[{a:"s",b:NaN},[true],[true]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[true],[45],[true]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:45},[true],[1]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[1],[NaN],[1]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:NaN},[true],{a:1}],[{a:"s",b:53},[true],[5]],[10],[NaN],{a:1},[NaN],{a:1}] | [{a:58,b:1,c:58,h:2},[58],[{a:"s",b:NaN},[true],[1000000000]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[1000000000],[NaN],[1000000000]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:61},[true],[2]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:NaN},[true],[2]],[{a:"s",b:NaN},[true],[true],[5]],[NaN],[69],[2],[69],[2]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:69},[true],[2]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:NaN},[true],[true],[2]],[{a:"s",b:77},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:82,b:1,c:82,h:2},[82],[{a:"s",b:NaN},[true],[2]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[2],[85],[2]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:85},[true],[2]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:NaN},[true],[2]],[{a:"s",b:93},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:98,b:1,c:98,h:2},[98],[{a:"s",b:NaN},[true],[2]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:101},[true],[2]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:NaN},[true],[2]],[{a:"s",b:NaN},[true],[true],[5]],[NaN],[109],[2],[109],[2]] | [{a:NaN,b:1,c:NaN,h:2},[NaN],[{a:"s",b:109},[true],[2]],[{a:"s",b:NaN},[true],[5]],[10],[NaN],[2],[NaN],[2]] | [{a:2,b:1,c:2,h:2},[11],[{a:"s",b:10},[true],[true],[1]],[{a:"s",b:NaN},[true],[true],[5]],[NaN],[NaN],[1],[5],[1]]
    1 f1_0: [[2],[1]] | [[3],[1]] | [[3],[2]] | [[3],[-0]] | [[3],[0.5]] | [[3],["s"]] | [[3],null] | [[3],[undefined]] | [[3],[true]] | [[3],[1]] | [[3],{a:1}] | [[3],[1000000000]] | [[1],[2]] | [[2],[2]] | [[-0],[2]] | [[0.5],[2]] | [["s"],[2]] | [null,[2]] | [[undefined],[2]] | [[true],[2]] | [[1],[2]] | [{a:1},[2]] | [[1000000000],[2]] | [[2],[1]]
    1 f1_1: [[2],[2],{a:1,b:11},[false],{a:1,b:11},[false],[1]] | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | [[2],[2],{a:1,b:11},[false],{a:1,b:11},[false],[1]]
    1 f1_2: [[false],[2],[1]] | [[false],[3],[1]] | [[false],[3],[2]] | [[false],[3],[-0]] | [[false],[3],[0.5]] | [[false],[3],["s"]] | [[false],[3],null] | [[false],[3],[undefined]] | [[false],[3],[true]] | [[false],[3],[1]] | [[false],[3],{a:1}] | [[false],[3],[1000000000]] | [[false],[1],[2]] | [[false],[2],[2]] | [[false],[-0],[2]] | [[false],[0.5],[2]] | [[false],["s"],[2]] | [[false],null,[2]] | [[false],[undefined],[2]] | [[false],[true],[2]] | [[false],[1],[2]] | [[false],{a:1},[2]] | [[false],[1000000000],[2]] | [[false],[2],[1]]
    1 f1_3: [[10],[2],[1]] | [[3],[3],[1]] | [[3],[3],[2]] | [[3],[3],[-0]] | [[3],[3],[0.5]] | [[3],[3],["s"]] | [[3],[3],null] | [[3],[3],[undefined]] | [[3],[3],[true]] | [[3],[3],[1]] | [[3],[3],{a:1}] | [[3],[3],[1000000000]] | [[3],[1],[2]] | [[3],[2],[2]] | [[3],[-0],[2]] | [[3],[0.5],[2]] | [[3],["s"],[2]] | [[3],null,[2]] | [[3],[undefined],[2]] | [[3],[true],[2]] | [[3],[1],[2]] | [[3],{a:1},[2]] | [[3],[1000000000],[2]] | [[10],[2],[1]]
    1 f1_4: [[17],[2],[11],[1]] | [[17],[3],[11],[1]] | [[17],[3],[11],[2]] | [[17],[3],[11],[-0]] | [[17],[3],[11],[0.5]] | [[17],[3],[11],["s"]] | [[17],[3],[11],null] | [[17],[3],[11],[undefined]] | [[17],[3],[11],[true]] | [[17],[3],[11],[1]] | [[17],[3],[11],{a:1}] | [[17],[3],[11],[1000000000]] | [[17],[1],[11],[2]] | [[17],[2],[11],[2]] | [[17],[-0],[11],[2]] | [[17],[0.5],[11],[2]] | [[17],["s"],[11],[2]] | [[17],null,[11],[2]] | [[17],[undefined],[11],[2]] | [[17],[true],[11],[2]] | [[17],[1],[11],[2]] | [[17],{a:1},[11],[2]] | [[17],[1000000000],[11],[2]] | [[17],[2],[11],[1]]
    1 f1_5: [[1],[false],{a:11,b:0},[0],[1],[1]] | [[1],[false],{a:11,b:0},[0],[1],[1]] | [[2],[false],{a:11,b:0},[0],[2],[2]] | [[-0],[false],{a:11,b:0},[0],[-0],[-0]] | [[0.5],[false],{a:11,b:0},[0],[0.5],[0.5]] | [["s"],[false],{a:11,b:0},[0],["s"],["s"]] | [null,[false],{a:11,b:0},[0],null,null] | [[undefined],[false],{a:11,b:0},[0],[undefined],[undefined]] | [[true],{a:2,b:5},[0],[true],[true]] | [[1],[false],{a:2,b:5},[0],[1],[1]] | [{a:1},[false],{a:2,b:5},[0],{a:1},{a:1}] | [[1000000000],[false],{a:2,b:5},[0],[1000000000],[1000000000]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[2],[false],{a:2,b:5},[0],[2],[2]] | [[1],[false],{a:11,b:0},[0],[1],[1]]
    2 f2_0: [[1]] | [[1]] | [[2]] | [[-0]] | [[0.5]] | [["s"]] | [null] | [[undefined]] | [[true]] | [[1]] | [{a:1}] | [[1000000000]] | [[2]] | [[2]] | [[2]] | [[2]] | [[2]] | [[2]] | [[2]] | [[2]] | [[2]] | [[2]] | [[2]] | [[1]]
    2 f2_1: [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[11],[true],[10],[true],[10],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]] | [[2],[true],[1],[true],[1],[true],[false],[[1]],[1]]
    2 f2_2: [[2],[2],[2],[1],[1]] | [[11],[11],[11],[1],[1]] | [[4],[2],[2],[1],[2]] | [[11],[11],[11],[1],[-0]] | [[2.5],[2],[2],[1],[0.5]] | [["11s"],[11],[11],[1],["s"]] | [[2],[2],[2],[1],null] | [[NaN],[11],[11],[1],[undefined]] | [[3],[2],[2],[1],[true]] | [["111"],[11],[11],[1],[1]] | [["2[object Object]"],[2],[2],[1],{a:1}] | [[1000000011],[11],[11],[1],[1000000000]] | [[4],[2],[2],[1],[2]] | [[13],[11],[11],[1],[2]] | [[4],[2],[2],[1],[2]] | [[13],[11],[11],[1],[2]] | [[4],[2],[2],[1],[2]] | [[13],[11],[11],[1],[2]] | [[4],[2],[2],[1],[2]] | [[13],[11],[11],[1],[2]] | [[4],[2],[2],[1],[2]] | [[13],[11],[11],[1],[2]] | [[4],[2],[2],[1],[2]] | [[2],[2],[2],[1],[1]]
    2 f2_3: [[5.5],[3],[false],[1]] | [[NaN],[3],[false],[1]] | [[NaN],[3],[false],[2]] | [[NaN],[false],[-0]] | [[NaN],[14],[false],[0.5]] | [[NaN],[14],[false],["s"]] | [[NaN],[false],null] | [[NaN],[false],[undefined]] | [[NaN],[14],[false],[true]] | [[NaN],[5],[false],[1]] | [[NaN],[5],[false],{a:1}] | [[NaN],[5],[false],[1000000000]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[NaN],[5],[false],[2]] | [[5.5],[3],[false],[1]]
    2 f2_4: [[1],[true],[1],[1],[false],[11]] | [[1],[true],[1],[1],[false],[11]] | [[2],[true],[1],[5],[false],[11]] | [[-0],[true],[1],[5],[false],[11]] | [[0.5],[true],[1],[5],[false],[5]] | [["s"],[true],[5],[5],[false],[5]] | [null,[true],[5],[13],[false],[13]] | [[undefined],[true],[13],[13],[false],[13]] | [[true],[true],[13],[13],[false],[13]] | [[1],[true],[13],[13],[false],[13]] | [{a:1},[true],[13],[21],[false],[21]] | [[1000000000],[true],[21],[21],[false],[21]] | [[2],[true],[21],[21],[false],[21]] | [[2],[true],[21],[21],[false],[21]] | [[2],[true],[21],[29],[false],[29]] | [[2],[true],[29],[29],[false],[29]] | [[2],[true],[29],[29],[false],[29]] | [[2],[true],[29],[29],[false],[29]] | [[2],[true],[29],[37],[false],[37]] | [[2],[true],[37],[37],[false],[37]] | [[2],[true],[37],[37],[false],[37]] | [[2],[true],[37],[37],[false],[37]] | [[2],[true],[37],[45],[false],[45]] | [[1],[true],[1],[1],[false],[11]]
    2 f2_5: [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[1]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[1]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[-0]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[0.5]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],["s"]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],null] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[undefined]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[true]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[1]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1}] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[1000000000]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[2]] | [[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],{a:1,b:undefined},[2],[1]]
    """#

/// Where the variables of the program are: in the global object, or captured from a function.
enum CapturedCalleeForm: String, CaseIterable, Sendable {
    case script, wrapper, manyVariables, module

    fileprivate var source: String {
        switch self {
        case .script: "'use strict';\n" + capturedCallees + "\nout.join('\\n');"
        case .wrapper: "(function () { 'use strict';\n" + capturedCallees + "\nreturn out.join('\\n');\n})();"
        case .manyVariables:
            // More variables than registers: the function keeps the cells of the variables in an array.
            "(function () { 'use strict';\nvar " + (0..<230).map { "v\($0) = \($0)" }.joined(separator: ", ") + ";\nconst all = () => " +
                (0..<230).map { "v\($0)" }.joined(separator: " + ") + ";\n" + capturedCallees + "\nreturn all() === 26335 ? out.join('\\n') : all();\n})();"
        case .module: capturedCallees + "\nglobalThis.result = out.join('\\n');\nexport {};"
        }
    }
}

@Suite("Captured Constructors and Property Paths")
struct CapturedCalleeTests {
    private static let nurseries = [(2 * 1024 * 1024, false), (4096, false), (32_768, true)]

    @Test("scripts and function wrappers match Node.js",
          arguments: [CapturedCalleeForm.script, .wrapper, .manyVariables],
          ["interpreter", "mapped image", "debugger statements", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(form: CapturedCalleeForm, mode: String) throws {
        let bytecode = try JSCompiler.compile(form.source, moduleName: "captured.js", debugStatements: mode == "debugger statements")
        let linked = mode == "linked AOT with UBSan"
        let aotLib = linked || mode == "AOT with UBSan"
            ? try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(linked: linked), ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in Self.nurseries {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "captured.js")
                : try vm.loadModule(bytecode, sourceURL: "captured.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), capturedCalleesExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("ES modules match Node.js", arguments: ["interpreter", "JIT", "AOT with UBSan"])
    func modules(mode: String) throws {
        let aot = mode == "AOT with UBSan"
        for (nurseryBytes, gcStress) in aot ? [(32_768, true)] : Self.nurseries {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loader = JSModuleLoader(options: JSModuleLoaderOptions(aot: aot, aotUBSan: aot))
            try vm.evaluateModule(CapturedCalleeForm.module.source, virtualPath: "/main/main.mjs", loader: loader)
            let difference = textDifference(vm.readString(try vm.evaluate("result")), capturedCalleesExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    /// The number of lines of the generated code that contain `text`, for the program in the forms of this suite.
    private func lines(with text: String, _ program: String) throws -> [Int] {
        let names = (0..<230).map { "v\($0)" }
        let many = "var \(names.joined(separator: ", "));\nconst all = () => \(names.joined(separator: " + "));\n"
        return try ["\(program)", "(function () {\n\(program)\n})();", "(function () {\n\(many)\(program)\n})();"].map { source in
            let code = try AOTEmitter.emitCModule(JSCompiler.compile(source, moduleName: "captured.js"))
            return code.split(separator: "\n").count { $0.contains(text) }
        }
    }

    @Test("AOT code inlines the same constructors for global and captured variables", arguments: [
        "return new P(i, 1).x;",
        "return add(new P(i, 1));",
        "return new Q(i).x;",
        "return new W(i).p.x;",
        "return make(i).x;",
        "return new C(i, 1).x;",
        "return new P(i, 2).plus(p).x;",
    ])
    func inlineConstructors(body: String) throws {
        let counts = try lines(with: "_inlctor_", """
            function P(x, y) { this.x = x; this.y = y; }
            P.prototype.plus = function (o) { return new P(this.x + o.x, this.y + o.y); };
            function Q(x) { this.x = x; this.p = null; }
            function W(x) { this.x = x; this.p = new P(x, 1); }
            const Class = { create() { return function () { this.initialize.apply(this, arguments); }; } }, C = Class.create();
            C.prototype.initialize = function (x, y) { this.x = x; this.y = y; };
            function make(x) { return new P(x, 5); }
            function add(p) { return p.x + p.y; }
            function f(i, p) { \(body) }
            f(1, new P(1, 2));
            """)
        #expect(counts[0] > 0 && counts.allSatisfy { $0 == counts[0] }, "\(counts)")
    }

    @Test("AOT code keeps the values of repeated property paths of global and captured variables")
    func propertyPaths() throws {
        let counts = try lines(with: "_pcv_", """
            const lib = { math: { k: 1, v: 2 } };
            let other = { math: { k: 1 } };
            const change = () => { other = lib; };
            function f(n) { let s = 0; for (let i = 0; i < n; i++) { s += lib.math.k * i + lib.math.v + lib.math.k + other.math.k * other.math.k; } return s; }
            f(1);
            """)
        #expect(counts[0] > 0 && counts.allSatisfy { $0 > 0 }, "\(counts)")
    }

    @Test("AOT code inlines the methods of classes")
    func classMethods() throws {
        let counts = try lines(with: "_inl_", """
            class P { constructor(x) { this.x = x; } getX() { return this.x; } first() { return this.getX(); } }
            function f(p) { return p.getX() + p.first(); }
            f(new P(1));
            """)
        #expect(counts[0] > 0 && counts.allSatisfy { $0 == counts[0] }, "\(counts)")
    }
}
