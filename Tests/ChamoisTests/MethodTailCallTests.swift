import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Strict functions that return the result of a method call (LLP 0004, Tail Calls of Methods): the order of the method
// read and the arguments, methods of all kinds, and random classes. The expected string comes from Node.js.
private let methodTailCalls = #"""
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
    // Methods that call other methods in return position.
    class Point {
      constructor(x, y) { this.x = x; this.y = y; this.list = [x, y]; this.next = null; }
      getX() { return this.x; }
      sum(k) { return this.x + this.y + k; }
      three(a, b, c) { return a * 100 + b * 10 + c + this.x; }
      first() { return this.getX(); }
      second() { return this.first(); }
      third() { return this.second(); }
      constant() { return this.sum(3); }
      parameter(k) { return this.sum(k); }
      property() { return this.sum(this.y); }
      element(i) { return this.sum(this.list[i] ?? 'none'); }
      length() { return this.sum(this.list.length); }
      arithmetic(k) { return this.sum(this.x * k - 1); }
      choice(k) { return this.sum(k > 2 ? this.x : 7); }
      logical(k) { return this.sum(k && this.y); }
      many(a, b) { return this.three(a, b, this.y); }
      fewer(a) { return this.three(a); }
      more(a) { return this.getX(a, a + 1, this.y); }
      other(o) { return o.sum(this.x); }
      chain(o) { return o.next.sum(o.next.x); }
      make(k) { return new Point(this.x + k, this.y); }
      made(k) { return this.make(k); }
      madeTwice(k) { return this.make(k).make(this.x); }
      nested(k) { return this.sum(this.sum(this.getX())); }
      set(k) { this.x = k; return this; }
      setAndGet(k) { return this.set(k).getX(); }
      add(k) { this.x += k; return this.x; }
      addAndReturn(k) { return this.add(k); }
      addTwice(k) { return this.add(this.add(k)); }
      condition(k) { if (k > 3) return this.sum(k); return this.getX(); }
      either(k) { return k > 3 ? this.sum(k) : this.getX(); }
      and(k) { return k && this.sum(k); }
      or(k) { return k || this.sum(1); }
      nullish(k) { return k ?? this.sum(1); }
      missing() { return this.nothing(); }
      notFunction() { return this.x(); }
      get value() { return this.getX(); }
      static of(x) { return new Point(x, 1); }
      static from(x) { return this.of(x); }
      static direct(x) { return Point.of(x); }
    }
    {
      const p = new Point(1, 2), q = new Point(3, 4);
      q.next = p; p.next = q;
      for (const k of ['first', 'second', 'third', 'constant', 'property', 'length', 'missing', 'notFunction']) check(k, () => p[k](), () => q[k](), () => Point.prototype[k].call(5), () => Point.prototype[k].call(null));
      for (const k of ['parameter', 'element', 'arithmetic', 'choice', 'logical', 'fewer', 'more', 'made', 'madeTwice', 'nested', 'condition', 'either', 'and', 'or', 'nullish']) {
        check(k, () => p[k](1), () => q[k](5), () => q[k](undefined), () => q[k](null), () => q[k]('a'), () => q[k](-0), () => q[k](10n), () => q[k]({ valueOf() { return 7; } }), () => q[k](Symbol.unscopables));
      }
      check('many', () => p.many(1, 2), () => q.many('a', 1), () => q.many());
      check('other', () => p.other(q), () => p.other({ sum: (k) => k * 2 }), () => p.other({ sum(k) { return [this === undefined, k]; } }), () => p.other({}), () => p.other(null), () => p.other(5), () => p.other('text'));
      check('chain', () => p.chain(q), () => q.chain(p), () => p.chain({ next: { x: 5, sum: (k) => k } }), () => p.chain({ next: {} }), () => p.chain({ next: null }), () => p.chain({}));
      check('setAndGet', () => new Point(1, 2).setAndGet(5), () => Object.freeze(new Point(1, 2)).setAndGet(5));
      check('addAndReturn', () => new Point(1, 2).addAndReturn(5), () => new Point(1, 2).addTwice(5), () => Object.freeze(new Point(1, 2)).addAndReturn(5), () => new Point('a', 2).addTwice('b'));
      check('getter', () => p.value, () => Object.create(p, { getX: { value: () => 'own' } }).value);
      check('static', () => Point.from(4).x, () => Point.direct(5).x, () => Point.from.call({ of: (x) => x }, 6), () => Point.from.call(undefined, 6));
      // Other objects at the same places in the code.
      class Child extends Point {
        getX() { return super.getX() + 100; }
        sum(k) { return super.sum(k + 1); }
        first() { return super.first(); }
      }
      const c = new Child(5, 6), own = new Point(7, 8), proxy = new Proxy(p, { get(t, k) { return k === 'sum' ? (v) => 'proxy ' + v : t[k]; } });
      own.sum = (k) => 'own ' + k; own.getX = function () { return ['own', this === own]; };
      const plain = { x: 9, y: 10, list: [1, 2], getX: Point.prototype.getX, sum: Point.prototype.sum };
      for (const o of [c, own, proxy, plain, Object.create(c)]) {
        for (const k of ['first', 'second', 'third', 'constant', 'property', 'length', 'parameter', 'element', 'arithmetic', 'choice', 'nested', 'condition', 'either']) out.push(k + ' ' + attempt(() => Point.prototype[k].call(o, 1)) + ' ' + attempt(() => Point.prototype[k].call(o, 4)));
      }
      // A method that changes after the caches know it.
      const sum = Point.prototype.sum, getX = Point.prototype.getX;
      Point.prototype.sum = function (k) { return 'new ' + k; };
      Point.prototype.getX = () => 'new';
      out.push(['first', 'second', 'third', 'constant', 'property', 'length', 'nested'].map((k) => p[k]()).join());
      delete Point.prototype.getX;
      out.push(attempt(() => p.first()), attempt(() => p.third()), attempt(() => p.constant()));
      Point.prototype.getX = 5;
      out.push(attempt(() => p.first()), attempt(() => p.third()));
      Point.prototype.getX = getX; Point.prototype.sum = sum;
      out.push(attempt(() => p.first()), attempt(() => p.third()), attempt(() => p.constant()), attempt(() => p.element(1)));
    }
    // The method is read before the arguments.
    {
      let n = 1;
      const log = [];
      const target = {
        get changes() { n++; log.push('get'); return (...a) => a.concat(n); },
        get throws() { log.push('throws'); throw new RangeError('getter'); },
        replace: (...a) => ['old', ...a],
        y: 5,
      };
      const noisy = { valueOf() { log.push('valueOf'); target.replace = (...a) => ['new', ...a]; return 1; } };
      const later = () => { log.push('call'); target.replace = () => 'later'; return 2; };
      const restore = () => { target.replace = (...a) => ['old', ...a]; };
      check('variable after a getter', () => { n = 1; return target.changes(n); });
      check('expression after a getter', () => { n = 1; return target.changes(n + 1, -n, n > 1, typeof n, !n, n === 2); });
      check('property after a getter', () => { target.y = 5; return target.changes(target.y); });
      check('constant after a getter', () => target.changes(1, 'a', null, undefined, true, 2.5));
      check('closure after a getter', () => { n = 1; return target.changes(() => n); });
      check('getter that throws', () => target.throws(n), () => target.throws(later()), () => target.throws(noisy + 1));
      check('argument that replaces the method', () => { restore(); return target.replace(noisy + 1); }, () => { restore(); return target.replace(later()); }, () => { restore(); return target.replace(noisy > 0 ? 1 : 2, later()); }, () => { restore(); return target.replace(`${noisy}`); }, () => { restore(); return target.replace(-noisy); });
      check('no receiver', () => { const o = null; return o.m(noisy + 1); }, () => { const o = undefined; return o.m(later()); }, () => { const o = null; return o.m(early); }, () => { const o = {}; return o.m(later()); }, () => { const o = {}; return o.m(early); }, () => { const o = {}; return o.m(o.a.b); });
      const spy = new Proxy({}, { get(t, k) { log.push('trap ' + String(k)); n = 7; return (...a) => a; } });
      check('proxy', () => { n = 1; return spy.m(n); }, () => { n = 1; return spy.m(n + 1, spy.k === 5); }, () => spy.m(1, 'a'));
      let early = 1;
      out.push(log.length + ' ' + log.slice(0, 5).join() + ' ' + log.slice(-24).join());
    }
    // Built-in methods.
    {
      const text = 'a,b,cd', list = [3, 1, 2], map = new Map([[1, 'one'], ['k', 2]]), set = new Set([1]), re = /b+/g;
      check('charCodeAt', () => { const i = 2; return text.charCodeAt(i); }, () => (function (s) { return s.charCodeAt(0); })([1]), () => (function (s, i) { return s.charCodeAt(i); })('é€', 1), () => (function (s, i) { return s.charCodeAt(i + 1); })('xyz', 1));
      check('string', () => (function (s) { return s.slice(1); })(text), () => (function (s) { return s.split(','); })(text), () => (function (s) { return s.replace(/b/, 'x'); })(text), () => (function (s) { return s.replace(/b/, () => 'y'); })(text), () => (function (s) { return s.toUpperCase(); })(text), () => (function (s) { return s.indexOf('c'); })(text), () => (function (s) { return s.toUpperCase(); })(5), () => (function (s) { return s.padStart(8, '-'); })(text));
      const push = (l, v) => { return l.push(v); }, pop = (l) => { return l.pop(); }, at = (l, i) => l.indexOf(i), join = (l, s) => l.join(s);
      check('push', () => { const l = [1]; push(l, 2); push(l, 'a'); return [push(l, null), l]; }, () => push({ push: (v) => v }, 5), () => push(Object.freeze([1]), 2), () => push(null, 2));
      check('pop', () => { const l = [1, 2]; return [pop(l), pop(l), pop(l), l]; }, () => pop({ pop: () => 5 }), () => pop({}));
      check('indexOf', () => at(list, 2), () => at('abc', 'c'), () => at([NaN], NaN), () => join(list, '-'), () => join(['é', 1], 'ü'), () => join({ join: (s) => s + 1 }, 2));
      check('callbacks', () => (function (l) { return l.map((v) => v * 2); })(list), () => (function (l, k) { return l.filter((v) => v > k); })(list, 1), () => (function (l) { return l.reduce((a, b) => a + b, 0); })(list), () => (function (l) { return l.slice().sort((a, b) => a - b); })(list), () => (function (l) { return l.find((v) => { if (v === 2) throw new TypeError('x'); }); })(list));
      check('map', () => (function (m, k) { return m.get(k); })(map, 1), () => (function (m, k) { return m.get(k); })(map, 'k'), () => (function (m, k) { return m.has(k); })(set, 1), () => (function (m, k) { return m.set(k, 1).size; })(map, 5), () => (function (m, k) { return m.add(k).size; })(set, 5), () => (function (m, k) { return m.get(k); })({ get: (k) => k }, 5), () => (function (m, k) { return m.get(k); })({}, 5));
      const floor = (x) => Math.floor(x), half = (x) => { return Math.floor(x / 2); }, max = (a, b) => Math.max(a, b), clamp = (a) => Math.min(Math.max(a, 0), 9), length = (p) => { return Math.sqrt(p.x * p.x + p.y * p.y); };
      check('Math', () => [floor(2.5), half(5), max(1, 2), clamp(20), length({ x: 3, y: 4 })], () => [floor('7.5'), half('9'), max('3', 2), clamp(NaN), length({ x: '3', y: 4 })], () => floor(1n), () => floor(Symbol()), () => floor({ valueOf: () => 3.5 }), () => length({}), () => length(null), () => [half(-0), floor(-0.5), max(-0, 0)]);
      const original = Math.floor;
      Math.floor = (x) => 'changed ' + x;
      out.push(show(floor(2.5)), show(half(5)));
      Math.floor = original;
      check('other builtins', () => (function (o) { return Object.keys(o); })({ a: 1 }), () => (function (o) { return Array.isArray(o); })([]), () => (function (o) { return JSON.stringify(o); })({ a: [1] }), () => (function (o) { return re.exec(o); })('abbc')?.[0], () => (function (o) { return /b/.test(o); })('abbc'), () => (function (o) { return o.toFixed(1); })(2.5), () => (function (o) { return o.toString(); })(true), () => (function (o, k) { return o.hasOwnProperty(k); })({ a: 1 }, 'a'), () => (function (o) { return Number.isInteger(o); })(5), () => (function (o) { return String.fromCharCode(o); })(65));
    }
    // call, apply, and bind.
    {
      function target(a, b) { return [this === undefined ? 'none' : show(this), a, b, arguments.length]; }
      const forward = function () { return target.apply(this, arguments); }, forwardFirst = function (a) { return target.call(this, a); }, own = { target, forward() { return this.target.apply(this, arguments); }, size: 1 };
      const literal = function (a) { return target.apply(null, [a, 2]); }, bound = function (a) { return target.bind('b', a)(3); };
      check('apply', () => forward(1, 2), () => forward.call(5, 1), () => forward.call('s', 1, 2, 3), () => forward(), () => own.forward(1, 2, 3).slice(1));
      check('call', () => forwardFirst(1), () => forwardFirst.call(5, 1), () => forwardFirst.call(null), () => literal(1), () => bound(1));
      const applied = function (f, a) { return f.apply(null, a); };
      check('apply of values', () => applied(target, [1, 2]), () => applied(target, null), () => applied(target, 5), () => applied(Math.max, [1, 5, 3]), () => applied({ apply: (a, b) => b }, 5), () => applied({}, 5));
      class Base { init(a, b) { this.a = a; this.b = b; } }
      function Klass() { return this.initialize.apply(this, arguments); }
      Klass.prototype.initialize = function (a, b) { this.a = a; this.b = b; };
      function Returns() { return this.initialize(1, 2); }
      Returns.prototype.initialize = function (a, b) { return a === 1 ? { a, b } : 5; };
      check('constructors', () => new Klass(1, 2), () => new Klass(), () => new Returns(), () => new (class extends Base { constructor() { super(); return this.init(1, 2); } })());
    }
    // Other forms of calls and functions.
    {
      const o = { x: 1, m(a) { return [this.x, a]; }, 'a b'(a) { return a; }, get g() { return this.m(3); }, set s(v) { return this.m((this.x = v)); }, async later(a) { return this.m(a); }, *steps(a) { return this.m(a); }, arrow() { return (() => this.m(4))(); } };
      check('forms', () => ((o, k) => o[k](1))(o, 'm'), () => ((o) => o?.m(1))(o), () => ((o) => o?.m(1))(null), () => ((o) => o.m?.(1))(o), () => ((o) => o.n?.(1))(o), () => ((o) => o['a b'](1))(o), () => ((o) => o.m(...[1, 2]))(o), () => o.g, () => { o.s = 5; return o.x; }, () => o.arrow(), () => o.steps(1).next(), () => typeof o.later(1).then);
      const inTry = (o) => { try { return o.m(1); } catch (e) { return 'caught ' + e.name; } finally { o && (o.count = (o.count | 0) + 1); } };
      const inCatch = (o) => { try { throw 1; } catch (e) { return o.m(e); } };
      check('try', () => inTry({ m: (a) => a }), () => inTry({}), () => inTry(null), () => inCatch({ m: (a) => a + 1 }), () => inCatch({}));
      const select = (o, k) => { switch (k) { case 1: return o.a(k); case 2: return o.b(k, o.c); case 'x': return o.a(o.c + 1); default: return o.b(); } };
      const s = { a: (v) => ['a', v], b: (...v) => ['b', ...v], c: 5 };
      check('switch', () => select(s, 1), () => select(s, 2), () => select(s, 'x'), () => select(s), () => select({}, 2));
      const literals = (o, a) => { return o.m({ a, b: [a, 2], c: { d: a } }); }, constants = (o) => o.m({ a: 1, b: [1, 2] }), arrays = (o, a) => o.m([a, a + 1]);
      const id = { m: (v) => v };
      check('literals', () => literals(id, 1), () => constants(id), () => arrays(id, 1), () => constants(id) === constants(id), () => arrays({}, 1));
      const template = (o, a) => o.m(`${a}-${o.x}`);
      check('template', () => template(o, 1), () => template(o, 'é'), () => template(o, {}), () => template(o, Symbol()));
    }
    // Recursion.
    {
      class Tree {
        constructor(v, l, r) { this.v = v; this.l = l; this.r = r; }
        depth(d) { return this.l === null ? d : this.l.depth(d + 1); }
        min() { if (this.l === null) return this.v; return this.l.min(); }
        find(v) { if (v === this.v) return this; if (v < this.v) return this.l && this.l.find(v); return this.r && this.r.find(v); }
        total() { return this.v + (this.l ? this.l.total() : 0) + (this.r ? this.r.total() : 0); }
        count(n, acc) { if (n <= 0) return acc; return this.count(n - 1, acc + this.v); }
        even(n) { return n === 0 ? true : this.odd(n - 1); }
        odd(n) { return n === 0 ? false : this.even(n - 1); }
        walk(f) { if (this.l) this.l.walk(f); f(this.v); return this.r ? this.r.walk(f) : f; }
        same(n) { return n > 0 && this.same.length ? this.same2(n) : n; }
        same2(n) { const k = n - 1; return this.same(k); }
      }
      const build = (a, b) => { if (a > b) return null; const m = (a + b) >> 1; return new Tree(m, build(a, m - 1), build(m + 1, b)); };
      const t = build(1, 63);
      check('tree', () => [t.depth(0), t.min(), t.find(17).v, t.find(99), t.total(), t.count(20, 0), t.even(31), t.same(9)], () => { const l = []; t.walk((v) => { l.push(v); }); return l.join(); }, () => t.count(2000, 0), () => t.even(1501), () => t.same(1000), () => t.count(3), () => t.find('17'));
    }

    // Random classes.
    const values = [1, 2, -0, 0.5, "s", null, undefined, true, [1], { a: 1 }, 1e9];
    const K = 5; let V = 1, W = 0;
    class C0_0 { constructor(a, b, c) { this.a = a; this.b = b; this.c = c; this.l = [a, 2]; this.o = this; } m0(p, q) { return this.c; } m1(p, q) { return (q >= this.b) ? this.m0("s", (this.d >= this.l.length), this.m0(this.o.b)) : Math.abs(this.l.length); } m2(p, q) { return Math.abs((p + p)); } m3(p, q) { return this.m1(p, (this.m1(this.l[q]) - [q, "s"])); } m4(p, q) { p = p.o; if ((p * this.c)) return this.m3(this.b); return this.m2(this.l.length, this.l[0]); } m5(p, q) { return this.m3((p || q), (p + 2), (this.o.a * this.o.c)); } m6(p, q) { return Math.max(0.5, (this.b * q)); } }
    class C0_1 { constructor(a, b, c) { this.a = a; this.b = b; this.c = c; this.l = [a, 2]; this.o = this; } m0(p, q) { return this.c; } m1(p, q) { const t0 = this.o.a; if (t0) q = t0; return this.o.o.m0(q, `${typeof 1}-`); } m2(p, q) { return q || this.o.o.m0(this.m1(this.c)); } m3(p, q) { return Math.max(q, [q, p]); } m4(p, q) { return this.m3((p ? 0 : p)); } m5(p, q) { const t0 = this.o.b; if (t0) q = t0; return this.m3(`${typeof p}-`); } m6(p, q) { return Math.max("s", this.o.m3(this.c, this.a)); } }
    class C0_2 extends C0_0 { constructor(a, b, c) { super(a, b, c); this.a = a; this.b = b; this.c = c; this.l = [a, 2]; this.o = this; } m0(p, q) { return ({ a: this.l[1], b: 2 }); } m2(p, q) { if ((q - q)) return q && this.m0(-this.b, (this.o.c ? this.b : p), this.l.length); return this.o.m1(this.l[q], this.l.length, this.b); } m3(p, q) { return this.a ? Math.sqrt((this.c - p)) : Math.max(this.o.m2(this.l.length, p), (this.d - this.a)); } m4(p, q) { const t0 = this.c; if (t0) q = t0; return p.m3(); } }
    for (const [k, make] of [() => new C0_0(1, 2, 3), () => new C0_1(1, 2, 3), () => new C0_2(1, 2, 3), () => new C0_0('x', 1.5, null), () => { const o = new C0_1(1, 2, 3); o.o = new C0_2(4, 5, 6); return o; }, () => { const o = new C0_2(1, 2, 3); o.m1 = (v) => [v, V]; o.o = new Proxy(new C0_0(7, 8, 9), {}); return o; }].entries()) {
      for (let m = 0; m < 7; m++) { V = 1; W = 0; const name = 'm' + m, arg = new C0_0(3, 2, 1); check('0 ' + k + ' ' + name, () => { V = 1; return make()[name](arg, 1); }, ...values.map((v) => () => make()[name](arg, v)), () => make()[name](), () => make()[name](1, arg)); }
    }
    class C1_0 { constructor(a, b, c) { this.a = a; this.b = b; this.c = c; this.l = [a, 2]; this.o = this; } m0(p, q) { return this.l.length; } m1(p, q) { return p.m0((this.l[1] + this.b)); } m2(p, q) { return this.o.m1(this.l[0], (q < p), (this.l.length ?? V)); } m3(p, q) { p = this; return Math.min(this.l[1], this.l[0]); } m4(p, q) { if (({ a: q, b: 1 })) return q || this.o.m3(this.b, (-1 + p)); return this.o.m0(({ a: 1000003, b: 2 }), ({ a: this.o.b, b: 1 })); } m5(p, q) { const t0 = (q - this.l.length); if (t0) q = t0; return this.m1([this.o.b, this.o.a]); } m6(p, q) { return this.l.length || p.o.m1((this.o.a ? q : this.o.a), this.o.o.m2(this.o.c)); } set d(v) { W += 2; } get d() { W++; V = W & 3; return this.b; } }
    class C1_1 { constructor(a, b, c) { this.a = a; this.b = b; this.c = c; this.l = [a, 2]; this.o = this; } m0(p, q) { return this.c; } m1(p, q) { V = 2; return this.m0(this.a); } m2(p, q) { return this.o.o.m0(this.c, this.b); } m3(p, q) { return Math.min((this.l.length - this.l[q]), q); } m4(p, q) { this.a = -this.o.a; return this.m3((q && q)); } m5(p, q) { p = this; return Math.min(this.a, (this.o.b && this.l[q])); } m6(p, q) { const t0 = (q + this.o.b); if (t0) q = t0; p = this.o; return this.o.o.m5((this.l.length + (p === this.o.d))); } }
    class C1_2 { constructor(a, b, c) { this.b = b; this.a = a; this.d = 1; this.c = c; this.l = [a, 2]; this.o = this; } m0(p, q) { return this.d; } m1(p, q) { return this.o.m0(this.c); } m2(p, q) { return this.o.m1(this.o.c, p, this.a); } m3(p, q) { return p.o.m0(this.b, 2); } m4(p, q) { return this.m0(({ a: this.l[0], b: 1 }), (this.l.length ? this.a : p)); } m5(p, q) { return this.o.o.m0(this.o.a); } m6(p, q) { V = p; return this.m1(this.l.length, (this.l.length == q)); } }
    for (const [k, make] of [() => new C1_0(1, 2, 3), () => new C1_1(1, 2, 3), () => new C1_2(1, 2, 3), () => new C1_0('x', 1.5, null), () => { const o = new C1_1(1, 2, 3); o.o = new C1_2(4, 5, 6); return o; }, () => { const o = new C1_2(1, 2, 3); o.m1 = (v) => [v, V]; o.o = new Proxy(new C1_0(7, 8, 9), {}); return o; }].entries()) {
      for (let m = 0; m < 7; m++) { V = 1; W = 0; const name = 'm' + m, arg = new C1_0(3, 2, 1); check('1 ' + k + ' ' + name, () => { V = 1; return make()[name](arg, 1); }, ...values.map((v) => () => make()[name](arg, v)), () => make()[name](), () => make()[name](1, arg)); }
    }
    """#

private let methodTailCallsExpected = #"""
    first: 1 | 3 | !TypeError | !TypeError | 1
    second: 1 | 3 | !TypeError | !TypeError | 1
    third: 1 | 3 | !TypeError | !TypeError | 1
    constant: 6 | 10 | !TypeError | !TypeError | 6
    property: 5 | 11 | !TypeError | !TypeError | 5
    length: 5 | 9 | !TypeError | !TypeError | 5
    missing: !TypeError | !TypeError | !TypeError | !TypeError | !TypeError
    notFunction: !TypeError | !TypeError | !TypeError | !TypeError | !TypeError
    parameter: 4 | 12 | NaN | 7 | "7a" | 7 | !TypeError | 14 | !TypeError | 4
    element: 5 | "7none" | "7none" | "7none" | "7none" | 10 | "7none" | "7none" | !TypeError | 5
    arithmetic: 3 | 21 | NaN | 6 | NaN | 6 | !TypeError | 27 | !TypeError | 3
    choice: 10 | 10 | 14 | 14 | 14 | 14 | 10 | 10 | !TypeError | 10
    logical: 5 | 11 | NaN | 7 | 11 | 7 | 11 | 11 | 11 | 5
    fewer: NaN | NaN | NaN | NaN | NaN | NaN | !TypeError | NaN | !TypeError | NaN
    more: 1 | 3 | 3 | 3 | 3 | 3 | !TypeError | 3 | !TypeError | 1
    made: {x:2,y:2,list:[2,2],next:null} | {x:8,y:4,list:[8,4],next:null} | {x:NaN,y:4,list:[NaN,4],next:null} | {x:3,y:4,list:[3,4],next:null} | {x:"3a",y:4,list:["3a",4],next:null} | {x:3,y:4,list:[3,4],next:null} | !TypeError | {x:10,y:4,list:[10,4],next:null} | !TypeError | {x:2,y:2,list:[2,2],next:null}
    madeTwice: {x:3,y:2,list:[3,2],next:null} | {x:11,y:4,list:[11,4],next:null} | {x:NaN,y:4,list:[NaN,4],next:null} | {x:6,y:4,list:[6,4],next:null} | {x:"3a3",y:4,list:["3a3",4],next:null} | {x:6,y:4,list:[6,4],next:null} | !TypeError | {x:13,y:4,list:[13,4],next:null} | !TypeError | {x:3,y:2,list:[3,2],next:null}
    nested: 7 | 17 | 17 | 17 | 17 | 17 | 17 | 17 | 17 | 7
    condition: 1 | 12 | 3 | 3 | 3 | 3 | !TypeError | 14 | !TypeError | 1
    either: 1 | 12 | 3 | 3 | 3 | 3 | !TypeError | 14 | !TypeError | 1
    and: 4 | 12 | undefined | null | "7a" | -0 | !TypeError | 14 | !TypeError | 4
    or: 1 | 5 | 8 | 8 | "a" | 8 | 10 | {valueOf:function} | symbol | 1
    nullish: 1 | 5 | 8 | 8 | "a" | -0 | 10 | {valueOf:function} | symbol | 1
    many: 123 | NaN | NaN | 123
    other: 8 | 2 | [false,1] | !TypeError | !TypeError | !TypeError | !TypeError | 8
    chain: 4 | 10 | 5 | !TypeError | !TypeError | !TypeError | 4
    setAndGet: 5 | !TypeError | 5
    addAndReturn: 6 | 12 | !TypeError | "abab" | 6
    getter: 1 | "own" | 1
    static: 4 | 5 | 6 | !TypeError | 4
    first 105 105
    second 105 105
    third 105 105
    constant 15 15
    property 18 18
    length 14 14
    parameter 13 16
    element 18 "11none1"
    arithmetic 16 31
    choice 19 17
    nested 129 129
    condition 105 16
    either 105 16
    first ["own",true] ["own",true]
    second ["own",true] ["own",true]
    third ["own",true] ["own",true]
    constant "own 3" "own 3"
    property "own 8" "own 8"
    length "own 2" "own 2"
    parameter "own 1" "own 4"
    element "own 8" "own none"
    arithmetic "own 6" "own 27"
    choice "own 7" "own 7"
    nested "own own own,true" "own own own,true"
    condition ["own",true] "own 4"
    either ["own",true] "own 4"
    first 1 1
    second 1 1
    third 1 1
    constant "proxy 3" "proxy 3"
    property "proxy 2" "proxy 2"
    length "proxy 2" "proxy 2"
    parameter "proxy 1" "proxy 4"
    element "proxy 2" "proxy none"
    arithmetic "proxy 0" "proxy 3"
    choice "proxy 7" "proxy 1"
    nested "proxy proxy 1" "proxy proxy 1"
    condition 1 "proxy 4"
    either 1 "proxy 4"
    first 9 9
    second !TypeError !TypeError
    third !TypeError !TypeError
    constant 22 22
    property 29 29
    length 21 21
    parameter 20 23
    element 21 "19none"
    arithmetic 27 54
    choice 26 28
    nested 47 47
    condition 9 23
    either 9 23
    first 105 105
    second 105 105
    third 105 105
    constant 15 15
    property 18 18
    length 14 14
    parameter 13 16
    element 18 "11none1"
    arithmetic 16 31
    choice 19 17
    nested 129 129
    condition 105 16
    either 105 16
    new,new,new,new 3,new 2,new 2,new new new
    !TypeError
    !TypeError
    "new 3"
    !TypeError
    !TypeError
    1
    1
    6
    5
    variable after a getter: [2,2] | [2,2]
    expression after a getter: [3,-2,true,"number",false,true,2] | [3,-2,true,"number",false,true,2]
    property after a getter: [5,42] | [5,43]
    constant after a getter: [1,"a",null,undefined,true,2.5,83] | [1,"a",null,undefined,true,2.5,84]
    closure after a getter: [function,2] | [function,2]
    getter that throws: !RangeError | !RangeError | !RangeError | !RangeError
    argument that replaces the method: ["old",2] | ["old",2] | ["old",1,2] | ["old","[object Object]"] | ["old",-1] | ["old",2]
    no receiver: !TypeError | !TypeError | !TypeError | !TypeError | !ReferenceError | !TypeError | !TypeError
    proxy: [7] | [8,false] | [1,"a"] | [7]
    338 get,get,get,get,get trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap m,trap k,trap m,trap m
    charCodeAt: 98 | !TypeError | 8364 | 122 | 98
    string: ",b,cd" | ["a","b","cd"] | "a,x,cd" | "a,y,cd" | "A,B,CD" | 4 | !TypeError | "--a,b,cd" | ",b,cd"
    push: [4,[1,2,"a",null]] | 5 | !TypeError | !TypeError | [4,[1,2,"a",null]]
    pop: [2,1,undefined,[]] | 5 | !TypeError | [2,1,undefined,[]]
    indexOf: 2 | 2 | -1 | "3-1-2" | "éü1" | 3 | 2
    callbacks: [6,2,4] | [3,2] | 6 | [1,2,3] | !TypeError | [6,2,4]
    map: "one" | 2 | true | 3 | 2 | 5 | !TypeError | "one"
    Math: [2,2,2,9,5] | [7,4,3,NaN,5] | !TypeError | !TypeError | 3 | NaN | !TypeError | [-0,-1,0] | [2,2,2,9,5]
    "changed 2.5"
    "changed 2.5"
    other builtins: ["a"] | true | "{\"a\":[1]}" | "bb" | true | "2.5" | "true" | true | true | "A" | ["a"]
    apply: ["none",1,2,2] | ["5",1,undefined,1] | ["\"s\"",1,2,3] | ["none",undefined,undefined,0] | [1,2,3] | ["none",1,2,2]
    call: ["none",1,undefined,1] | ["5",1,undefined,1] | ["null",undefined,undefined,1] | ["null",1,2,2] | ["\"b\"",1,3,2] | ["none",1,undefined,1]
    apply of values: ["null",1,2,2] | ["null",undefined,undefined,0] | !TypeError | 5 | 5 | !TypeError | ["null",1,2,2]
    constructors: {a:1,b:2} | {a:undefined,b:undefined} | {a:1,b:2} | {a:1,b:2} | {a:1,b:2}
    forms: [1,1] | [1,1] | undefined | [1,1] | undefined | 1 | [1,1] | [1,3] | 5 | [5,4] | {value:[5,1],done:true} | "function" | [5,1]
    try: 1 | "caught TypeError" | "caught TypeError" | 2 | !TypeError | 1
    switch: ["a",1] | ["b",2,5] | ["a",6] | ["b"] | !TypeError | ["a",1]
    literals: {a:1,b:[1,2],c:{d:1}} | {a:1,b:[1,2]} | [1,2] | false | !TypeError | {a:1,b:[1,2],c:{d:1}}
    template: [5,"1-5"] | [5,"é-5"] | [5,"[object Object]-5"] | !TypeError | [5,"1-5"]
    tree: [5,1,17,null,2016,640,false,0] | "1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63" | 64000 | false | 0 | NaN | null | [5,1,17,null,2016,640,false,0]
    0 0 m0: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    0 0 m1: 2 | 2 | 3 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 3 | 2 | 2 | 2
    0 0 m2: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | 2 | NaN
    0 0 m3: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    0 0 m4: 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | !TypeError | 4 | 4
    0 0 m5: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    0 0 m6: 2 | 2 | 4 | 0.5 | 1 | NaN | 0.5 | NaN | 2 | 2 | NaN | 2000000000 | NaN | NaN | 2
    0 1 m0: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    0 1 m1: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    0 1 m2: 1 | 1 | 2 | 3 | 0.5 | "s" | 3 | 3 | true | [1] | {a:1} | 1000000000 | 3 | {a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}} | 1
    0 1 m3: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    0 1 m4: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    0 1 m5: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    0 1 m6: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    0 2 m0: {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2}
    0 2 m1: 2 | 2 | {a:2,b:2} | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | {a:2,b:2} | 2 | 2 | 2
    0 2 m2: {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2}
    0 2 m3: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | 1.4142135623730951 | NaN
    0 2 m4: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | !TypeError | !TypeError | 2
    0 2 m5: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | 1.4142135623730951 | NaN
    0 2 m6: 2 | 2 | 4 | 0.5 | 1 | NaN | 0.5 | NaN | 2 | 2 | NaN | 2000000000 | NaN | NaN | 2
    0 3 m0: null | null | null | null | null | null | null | null | null | null | null | null | null | null | null
    0 3 m1: 2 | 2 | null | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | null | 2 | 2 | 2
    0 3 m2: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | 2 | NaN
    0 3 m3: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    0 3 m4: 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | 4 | !TypeError | 4 | 4
    0 3 m5: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    0 3 m6: 1.5 | 1.5 | 3 | 0.5 | 0.75 | NaN | 0.5 | NaN | 1.5 | 1.5 | NaN | 1500000000 | NaN | NaN | 1.5
    0 4 m0: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    0 4 m1: {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2}
    0 4 m2: 1 | 1 | 2 | {a:2,b:2} | 0.5 | "s" | {a:2,b:2} | {a:2,b:2} | true | [1] | {a:1} | 1000000000 | {a:2,b:2} | {a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}} | 1
    0 4 m3: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    0 4 m4: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    0 4 m5: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    0 4 m6: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    0 5 m0: {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2} | {a:2,b:2}
    0 5 m1: [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [undefined,1] | [1,1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1]
    0 5 m2: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    0 5 m3: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | 1.4142135623730951 | NaN
    0 5 m4: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | !TypeError | !TypeError | 2
    0 5 m5: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | 1.4142135623730951 | NaN
    0 5 m6: 2 | 2 | 4 | 0.5 | 1 | NaN | 0.5 | NaN | 2 | 2 | NaN | 2000000000 | NaN | NaN | 2
    1 0 m0: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    1 0 m1: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | !TypeError | !TypeError | 2
    1 0 m2: !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError
    1 0 m3: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 0 m4: 1 | 1 | 2 | 1 | 0.5 | "s" | 1 | 1 | true | [1] | {a:1} | 1000000000 | 1 | {a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}} | 1
    1 0 m5: !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError
    1 0 m6: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    1 1 m0: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    1 1 m1: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    1 1 m2: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    1 1 m3: 0 | 0 | NaN | -0 | NaN | NaN | NaN | NaN | NaN | 0 | NaN | NaN | NaN | NaN | 0
    1 1 m4: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    1 1 m5: 1 | 1 | NaN | 1 | NaN | NaN | NaN | NaN | NaN | 1 | NaN | NaN | NaN | NaN | 1
    1 1 m6: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    1 2 m0: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 2 m1: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 2 m2: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 2 m3: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | !TypeError | !TypeError | 2
    1 2 m4: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 2 m5: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 2 m6: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 3 m0: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    1 3 m1: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | !TypeError | !TypeError | 2
    1 3 m2: !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError
    1 3 m3: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    1 3 m4: 1 | 1 | 2 | NaN | 0.5 | "s" | NaN | NaN | true | [1] | {a:1} | 1000000000 | NaN | {a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}} | 1
    1 3 m5: !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError
    1 3 m6: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    1 4 m0: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    1 4 m1: 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3 | 3
    1 4 m2: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 4 m3: 0 | 0 | NaN | -0 | NaN | NaN | NaN | NaN | NaN | 0 | NaN | NaN | NaN | NaN | 0
    1 4 m4: NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN | NaN
    1 4 m5: 1 | 1 | NaN | 1 | NaN | NaN | NaN | NaN | NaN | 1 | NaN | NaN | NaN | NaN | 1
    1 4 m6: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 5 m0: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 5 m1: [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1] | [undefined,1] | [1,1] | [{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}},1]
    1 5 m2: !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError
    1 5 m3: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | !TypeError | !TypeError | 2
    1 5 m4: 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1
    1 5 m5: 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2 | 2
    1 5 m6: [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}] | [2,undefined] | [2,1] | [2,{a:3,b:2,c:1,l:[3,2],o:{a:3,b:2,c:1,l:...,o:...}}]
    """#

/// Where the variables of the program are: in the global object, or captured from a function.
enum MethodTailCallForm: String, CaseIterable, Sendable {
    case script, wrapper, module

    fileprivate var source: String {
        switch self {
        case .script: "'use strict';\n" + methodTailCalls + "\nout.join('\\n');"
        case .wrapper: "(function () { 'use strict';\n" + methodTailCalls + "\nreturn out.join('\\n');\n})();"
        case .module: methodTailCalls + "\nglobalThis.result = out.join('\\n');\nexport {};"
        }
    }
}

@Suite("Tail Calls of Methods")
struct MethodTailCallTests {
    private static let nurseries = [(2 * 1024 * 1024, false), (4096, false), (32_768, true)]

    @Test("scripts and function wrappers match Node.js",
          arguments: [MethodTailCallForm.script, .wrapper],
          ["interpreter", "mapped image", "debugger statements", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(form: MethodTailCallForm, mode: String) throws {
        let bytecode = try JSCompiler.compile(form.source, moduleName: "tail.js", debugStatements: mode == "debugger statements")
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
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "tail.js")
                : try vm.loadModule(bytecode, sourceURL: "tail.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), methodTailCallsExpected)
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
            try vm.evaluateModule(MethodTailCallForm.module.source, virtualPath: "/main/main.mjs", loader: loader)
            let difference = textDifference(vm.readString(try vm.evaluate("result")), methodTailCallsExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("AOT code inlines the same methods in strict and in sloppy functions", arguments: [
        "return this.getX();", "return this.sum(3);", "return this.sum(k);", "return this.sum(this.x);", "return this.sum(k * 2);",
        "return k > 2 ? this.getX() : this.sum(k);", "if (k > 2) return this.sum(1); return this.getX();", "return this.set(k);",
    ])
    func inlineMethods(body: String) throws {
        let program = """
            function P(x) { this.x = x; }
            P.prototype.getX = function () { return this.x; };
            P.prototype.sum = function (k) { return this.x + k; };
            P.prototype.set = function (k) { this.x = k; return k; };
            P.prototype.tail = function (k) { \(body) };
            function run(p) { let s = 0; for (let i = 0; i < 10; i++) s += p.tail(i); return s; }
            run(new P(1));
            """
        let counts = try ["", "'use strict';\n"].map { mode in
            let code = try AOTEmitter.emitCModule(JSCompiler.compile(mode + program, moduleName: "tail.js"))
            return code.split(separator: "\n").count { $0.contains("_inl_") }
        }
        #expect(counts[0] > 0 && counts[0] == counts[1], "\(counts)")
    }

    @Test("tail calls of methods do not use the stack", arguments: ["interpreter", "JIT", "AOT with UBSan"])
    func deepTailCalls(mode: String) throws {
        let source = """
            (function () {
                'use strict';
                class Counter {
                    constructor() { this.steps = 0; }
                    down(n) { this.steps++; return n === 0 ? this.steps : this.down(n - 1); }
                    even(n) { if (n === 0) return 'even'; return this.odd(n - 1); }
                    odd(n) { if (n === 0) return 'odd'; return this.even(n - 1); }
                    three(a, b, c) { return a === 0 ? b + c : this.three(a - 1, c, b + 1); }
                }
                const list = { next: null, last() { return this.next === null ? 'last' : this.next.last(); } };
                let first = list;
                for (let i = 0; i < 100000; i++) first = { next: first, last: list.last };
                const c = new Counter();
                return [c.down(100000), c.even(100000), c.even(99999), c.three(100000, 1, 2), first.last()].join();
            })();
            """
        let bytecode = try JSCompiler.compile(source, moduleName: "tail.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 32 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "tail.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        #expect(vm.readString(try vm.run(loaded)) == "100001,even,odd,100003,last")
    }
}
