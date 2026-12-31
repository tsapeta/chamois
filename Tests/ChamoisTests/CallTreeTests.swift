import Chamois
@testable import ChamoisAOT
import CChamoisABI
import ChamoisCompile
import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

// Loops that call methods and functions (LLP 0004, Call Trees). `check` runs a function 20 times, so that the tables of the
// trees are full, and then with other objects and values. The last classes are random. The expected strings come from Node.js.
private let callTrees = #"""
    const out = [];
    const show = (v, d = 0) => typeof v === 'function' ? 'f' : Object.is(v, -0) ? '-0' : v !== null && typeof v === 'object' ? (d > 2 ? '..' : Array.isArray(v) ? '[' + v.map((e) => show(e, d + 1)).join() + ']' : '{' + Object.keys(v).map((k) => k + ':' + show(v[k], d + 1)).join() + '}') : typeof v === 'string' ? JSON.stringify(v) : String(v);
    const attempt = (f) => { try { return show(f()); } catch (e) { return e instanceof Error ? '!' + e.name : '!' + show(e); } };
    const hash = (s) => { let h = 7; for (let i = 0; i < s.length; i++) h = (Math.imul(h, 31) + s.charCodeAt(i)) | 0; return h >>> 0; };
    // Runs a function 20 times, so that a tree runs often, and then the other uses with one more run after each.
    const check = (name, warm, ...uses) => {
      const r = [];
      let last = '';
      for (let i = 0; i < 20; i++) last = attempt(warm);
      r.push(last);
      for (const f of uses) { r.push(attempt(f)); const again = attempt(warm); if (again !== last) r.push('then ' + again); }
      out.push(name + ': ' + r.join(' | '));
    };
    // A list of objects with methods that call other methods.
    function Node(value, next) { this.value = value; this.next = next; this.count = 0; this.flags = 0; }
    Node.prototype.add = function (k) { this.count += k; return this.count; };
    Node.prototype.mark = function (bit) { this.flags = this.flags | bit; return this; };
    Node.prototype.isMarked = function (bit) { return (this.flags & bit) != 0; };
    Node.prototype.step = function (k) { if (this.isMarked(1)) { this.add(k); return this.next; } return this.mark(1); };
    function list(values) { let head = null; for (let i = values.length - 1; i >= 0; i--) head = new Node(values[i], head); return head; }
    function walk(head, k) { let steps = 0, n = head; while (n !== null) { n = n.step(k); steps++; } return steps; }
    function sum(head) { let s = 0; for (let n = head; n != null; n = n.next) s += n.add(n.value); return s; }
    check('walk', () => { const l = list([1, 2, 3]); return [walk(l, 2), sum(l), l]; },
      () => walk(null, 1), () => walk(undefined, 1), () => walk(5, 1), () => walk({}, 1),
      () => { const l = list([1, 2]); l.next.next = { step() { return null; } }; return [walk(l, 1), l]; },
      () => { const l = list([1, 2]); l.next.flags = 1.5; l.next.count = -0; return [walk(l, 0.5), walk(l, -0), l]; },
      () => { const l = list([1, 2]); l.next.count = 'a'; return [walk(l, 1), l]; },
      () => { const l = list(['x', 2]); return [sum(l), l]; }, () => { const l = list([2 ** 28 - 1, 2 ** 28, -(2 ** 28), 2 ** 31, 2 ** 53]); return [sum(l), sum(l), l]; },
      () => { const l = list([1, 2]); l.next.flags = 1; Object.freeze(l.next); return [walk(l, 1), l]; },
      () => { const l = list([1, 2]); l.next.extra = 1; l.next.next = Object.assign(new Node(3, null), { flags: 1 }); return [walk(l, 1), l]; },
      () => { const l = list([1, 2]); delete l.next.count; return [walk(l, 1), l]; },
      () => { const l = list([1, 2]); Object.defineProperty(l.next, 'count', { get() { return 40; }, set(v) { l.seen = v; }, enumerable: true }); return [walk(l, 1), l]; },
      () => { const l = list([1, 2]); l.next.add = () => 'own'; return [walk(l, 1), l]; },
      () => { const l = list([1, 2]); Object.setPrototypeOf(l.next, { step() { return null; } }); return [walk(l, 1), l]; },
      () => { const l = list([1, 2]), log = []; l.next = new Proxy(l.next, { get(t, k) { log.push(String(k)); return t[k]; } }); return [walk(l, 1), log.join(), l.next.count]; },
      () => { const l = list([1, 2]); l.next = Object.create(l.next); return [walk(l, 1), l]; });
    // Methods that change while the program runs.
    {
      const old = Node.prototype.add;
      check('changed methods', () => { const l = list([1, 2]); return [walk(l, 2), l]; },
        () => { Node.prototype.add = function (k) { this.count -= k; return 'new'; }; const l = list([1, 2]); const r = [walk(l, 2), sum(l), l]; Node.prototype.add = old; return r; },
        () => { delete Node.prototype.add; const l = list([1, 2]); const r = [attempt(() => walk(l, 2)), l]; Node.prototype.add = old; return r; },
        () => { Node.prototype.add = 5; const l = list([1, 2]); const r = [attempt(() => walk(l, 2)), l]; Node.prototype.add = old; return r; },
        () => { Object.defineProperty(Node.prototype, 'add', { get() { return () => 7; }, configurable: true }); const l = list([1]); const r = [walk(l, 2), sum(l), l]; Object.defineProperty(Node.prototype, 'add', { value: old, writable: true, enumerable: true, configurable: true }); return r; },
        () => { Object.prototype.count = 5; const l = list([1, 2]); const r = [walk(l, 2), l]; delete Object.prototype.count; return r; });
      function Switcher() { this.n = 0; }
      Switcher.prototype.work = function (i) { if (i === 5) Switcher.prototype.work = other; this.n += 1; return i; };
      const first = Switcher.prototype.work, other = function (i) { this.n += 100; return -i; };
      function drive(s, n) { let r = 0; for (let i = 0; i < n; i++) r += s.work(i); return r; }
      check('a method that replaces itself', () => { const s = new Switcher(); return [drive(s, 5), s]; }, () => { const s = new Switcher(); const r = [drive(s, 9), s]; Switcher.prototype.work = first; return r; });
    }
    // Different classes at one place.
    class Shape { constructor(w) { this.w = w; this.used = false; } area() { return 0; } use() { this.used = true; return this.area(); } }
    class Square extends Shape { area() { return this.w * this.w; } }
    class Box extends Shape { constructor(w, h) { super(w); this.h = h; } area() { return this.w * this.h; } }
    class Ring extends Box { constructor(w, h, inner) { super(w, h); this.inner = inner; } area() { return super.area() - this.inner.area(); } }
    class Circle extends Shape { area() { return this.w * this.w * 3.25; } }
    class Other extends Shape { area() { return 1; } } class Last extends Shape { area() { return 2; } } class More extends Shape { area() { return 3; } }
    function total(shapes, limit) { let s = 0; for (let i = 0; i < shapes.length; i++) { const a = shapes[i].use(); if (a > limit) continue; s += a; } return s; }
    check('shapes', () => { const l = [new Square(3), new Box(2, 5), new Shape(9)]; return [total(l, 100), total(l, 9), l]; },
      () => { const l = [new Circle(2), new Square(1.5), new Ring(5, 6, new Square(2))]; return [total(l, 100), l]; },
      () => { const l = [new Other(1), new Last(1), new More(1), new Square(1), new Box(1, 1), new Shape(1), new Circle(1)]; return [total(l, 100), l]; },
      () => total([new Square(3), null], 5), () => total([new Square(3), , new Square(4)], 50), () => total({ length: 2, 0: new Square(3), 1: new Box(1, 2) }, 50), () => total([], 5), () => total([new Square('a')], 5), () => total([new Square(70000)], 5e9), () => total([new Square(2n)], 5), () => total([{ use: () => 8 }, new Square(2)], 9), () => total(new Set(), 1), () => total('ab', 1));
    // Numbers: overflows, -0, fractions, and results that do not fit a small integer.
    function Counter(v) { this.v = v; this.last = 0; this.hits = 0; }
    Counter.prototype.plus = function (k) { this.last = this.v; this.v = this.v + k; this.hits++; return this.v; };
    Counter.prototype.times = function (k) { this.v = this.v * k; return this.v; };
    Counter.prototype.minus = function (k) { this.v = this.v - k; return -this.v; };
    Counter.prototype.mix = function (k) { this.v = ((this.v ^ k) << 3) - (this.v >>> 1) + (this.v >> 2) + (~k & 255); return this.v; };
    Counter.prototype.rest = function (k) { this.v = this.v % k; return this.v; };
    Counter.prototype.half = function (k) { this.v = this.v / k; return this.v; };
    for (const name of ['plus', 'times', 'minus', 'rest', 'half', 'mix']) {
      const run = new Function('c', 'k', 'n', `let r = 0; for (let i = 0; i < n; i++) { r = c.${name}(k); } return [r, c.v, c.last, c.hits];`);
      const values = [0, 1, -1, 7, 0.5, -0, 2 ** 28 - 1, -(2 ** 28), 2 ** 28, 2 ** 31 - 1, -(2 ** 31), 2 ** 32 + 1, 2 ** 53, 1e300, NaN, Infinity, 'a', null, undefined, true, '3', 5n];
      check('numbers ' + name, () => run(new Counter(3), 2, 9), ...values.map((v) => () => run(new Counter(v), 3, 4)), ...values.map((v) => () => run(new Counter(5), v, 4)));
    }
    function runPlus(c, k, n) { let r = 0; for (let i = 0; i < n; i++) r = c.plus(k) + c.minus(1) * 2; return [r, c]; }
    function runMix(c, k, n) { let r = 0; for (let i = 0; i < n; i++) { r = (r + c.mix(k)) | 0; if (c.v > 1e6 || c.v < -1e6) c.v = i; } return [r, c]; }
    function runTimes(c, k, n) { let r = 0; for (let i = 0; i < n; i++) { r = c.times(k); r = c.rest(1000) + r; c.half(4); } return [r, c]; }
    for (const [name, run] of [['runPlus', runPlus], ['runMix', runMix], ['runTimes', runTimes]]) {
      check(name, () => run(new Counter(4), 2, 12), ...[-0, 0.25, 2 ** 28 - 3, -(2 ** 28) + 2, 2 ** 31 - 2, -5, NaN, 'x', null, undefined, false, 7n].map((v) => () => run(new Counter(v), 3, 5)), ...[-0, 0.25, -3, 2 ** 30, NaN, 'x', null, undefined, true, 7n].map((v) => () => run(new Counter(9), v, 5)));
    }
    // A field that is an integer first and a fraction later, and other variables that keep its old value.
    function Body(x, v) { this.x = x; this.v = v; this.old = x; this.max = 0; }
    Body.prototype.move = function (dt) { const before = this.x; this.x = this.x + this.v * dt; this.old = before; if (this.x > this.max) this.max = this.x; return before; };
    function simulate(b, dt, n) { let s = 0, first = b.x; for (let i = 0; i < n; i++) { const before = b.move(dt); s += before; if (b.old !== before) s = -1e9; } return [s, first, b.x, b.old, b.max]; }
    check('fractions', () => simulate(new Body(0, 1), 1, 8), () => simulate(new Body(0, 1), 0.25, 8), () => simulate(new Body(0.5, 0.5), 0.5, 8), () => simulate(new Body(0, 0.1), 3, 8), () => simulate(new Body(NaN, 1), 1, 3), () => simulate(new Body(1e308, 1e308), 1, 3), () => simulate(new Body(-0, 0), 1, 3), () => simulate(new Body(2 ** 28 - 2, 1), 1, 6));
    check('fractions often', () => { const b = new Body(1.5, 0.5); return [simulate(b, 0.5, 5), simulate(b, 2, 5), b]; });
    // Arrays: elements, stores, holes, and lengths.
    function Table(n) { this.items = []; for (let i = 0; i < n; i++) this.items.push(i * 3); this.size = n; this.sum = 0; }
    Table.prototype.at = function (i) { return this.items[i]; };
    Table.prototype.put = function (i, v) { this.items[i] = v; return v; };
    Table.prototype.swap = function (i, j) { const t = this.items[i]; this.items[i] = this.items[j]; this.items[j] = t; this.sum += t; };
    function reverse(t, n) { for (let i = 0, j = n - 1; i < j; i++, j--) t.swap(i, j); return [t.items, t.sum]; }
    function fill(t, v, n) { let s = 0; for (let i = 0; i < n; i++) { t.put(i, v); s += t.at(i) === v ? 1 : 0; } return [s, t.items.length, t.items.slice(0, 6)]; }
    const thing = {};
    check('arrays', () => reverse(new Table(7), 7), () => reverse(new Table(3), 6), () => { const t = new Table(4); t.items[2] = 0.5; return reverse(t, 4); }, () => { const t = new Table(4); delete t.items[1]; return reverse(t, 4); }, () => { const t = new Table(4); t.items = 'abcd'; return reverse(t, 4); },
      () => { const t = new Table(4); t.items = new Int32Array([1, 2, 3, 4]); return [reverse(t, 4)[1], [...t.items]]; }, () => { const t = new Table(4); Object.freeze(t.items); return reverse(t, 4); }, () => { const t = new Table(4); t.items.length = 2; return reverse(t, 4); }, () => { const t = new Table(4); t.items.name = 1; return reverse(t, 4); },
      () => { const t = new Table(4); t.items = { 0: 1, 1: 2, 2: 3, 3: 4 }; return reverse(t, 4); }, () => { const t = new Table(4); t.items[0] = thing; t.items[1] = null; t.items[3] = 'é'; return reverse(t, 4); });
    check('fill', () => fill(new Table(6), 5, 6), () => fill(new Table(6), 0.5, 6), () => fill(new Table(6), 'text', 6), () => fill(new Table(6), thing, 6), () => fill(new Table(2), 1, 6), () => fill(new Table(6), NaN, 6), () => fill(new Table(6), -0, 6), () => fill(new Table(6), undefined, 6), () => fill(new Table(6), 2 ** 30, 6),
      () => { const t = new Table(3); t.items = Array(6); return fill(t, 2, 6); }, () => { const t = new Table(3); t.items = Array(4); Object.prototype[2] = 'p'; const r = fill(t, 2, 4); delete Object.prototype[2]; return r; }, () => { const t = new Table(3); t.items = Array(4); let seen = 0; Object.defineProperty(Array.prototype, 1, { set(v) { seen += v; }, get() { return 'g'; }, configurable: true }); const r = [fill(t, 2, 4), seen]; delete Array.prototype[1]; return r; });
    // Objects with old and new values: a GC must find the values that the methods store.
    function Holder() { this.kept = null; this.items = [null, null, null, null]; this.n = 0; }
    Holder.prototype.keep = function (o) { this.kept = o; this.items[this.n & 3] = o; this.n++; return this.kept; };
    function keepAll(h, objects) { let last = null; for (let i = 0; i < objects.length; i++) last = h.keep(objects[i]); return last; }
    {
      const old = new Holder();
      check('old objects', () => { const r = keepAll(old, [{ a: 1 }, { b: [2] }, 'text' + old.n % 2, { c: { d: 3 } }, { e: 4 }]); const junk = []; for (let i = 0; i < 200; i++) junk.push({ i, s: 's' + i }); return [r, old.kept, old.items, junk[7].s]; });
    }
    // Loops of all forms.
    function Machine(p) { this.program = p; this.pc = 0; this.a = 0; this.steps = 0; this.done = false; }
    Machine.prototype.next = function () { const op = this.program[this.pc]; this.pc = this.pc + 1; return op; };
    Machine.prototype.run = function (limit) {
      outer: while (!this.done) {
        if (++this.steps > limit) return 'limit';
        const op = this.next();
        if (op === undefined) { this.done = true; break; }
        if (op === 0) continue;
        if (op < 0) { for (let i = 0; i < 3; i++) { if (this.a > 40) continue outer; this.a += this.next() | 0; if (i === 1 && op === -2) break; } continue; }
        if (op === 9) { this.pc = this.a & 3; this.a -= 5; continue; }
        this.a = op & 1 ? this.a + op : this.a - (op >> 1);
      }
      return this.a;
    };
    check('machine', () => { const m = new Machine([1, 2, 0, 7, -1, 5, 6, 7, -2, 3, 4, 9, 8]); return [m.run(100), m]; }, () => new Machine([]).run(5), () => new Machine([1, 0.5, 3]).run(9), () => new Machine(['1', 2, null]).run(9), () => new Machine([9, 1, 9, 1]).run(50), () => new Machine('123').run(9));
    function nested(t, n) { let c = 0; for (let i = 0; i < n; i++) { for (let j = i; j > 0; j--) { if (t.at(j) > t.at(j - 1)) t.swap(j, j - 1); else break; c++; } do { c++; } while (c % 4 !== 0); } return [c, t.items]; }
    check('nested loops', () => nested(new Table(6), 6), () => nested(new Table(3), 5), () => { const t = new Table(5); t.items[3] = 1.5; return nested(t, 5); });
    // Values of variables: conditions, comparisons, and values of other types.
    function Values(a, b) { this.a = a; this.b = b; this.r = null; }
    Values.prototype.compare = function (k) { let r = 0; if (this.a == this.b) r |= 1; if (this.a === this.b) r |= 2; if (this.a) r |= 4; if (!this.b) r |= 8; if (this.a == null) r |= 16; if (this.b !== undefined) r |= 32; if (this.a < this.b) r |= 64; if (this.a >= k) r |= 128; this.r = this.a && this.b; return r; };
    function compareAll(v, k, n) { let r = 0; for (let i = 0; i < n; i++) r = r * 3 + v.compare(k); return [r, v.r]; }
    {
      const s = 'té', o = {}, f = () => 1, all = [0, 1, -0, 0.5, NaN, 2 ** 40, '', 'té', 't' + 'é', null, undefined, true, false, o, {}, f, [], 3n, Symbol.iterator];
      check('compare', () => compareAll(new Values(1, 2), 1, 3), ...all.flatMap((a) => all.map((b) => () => compareAll(new Values(a, b), 1, 2))));
    }
    // Variables that change their type in a loop.
    function Cursor(l) { this.l = l; this.i = 0; this.found = undefined; }
    Cursor.prototype.read = function () { return this.i < this.l.length ? this.l[this.i++] : null; };
    function search(c, wanted) { let last, best = null, n = 0, half = 0; while ((last = c.read()) !== null) { if (last === wanted) { best = last; half = n / 2; } n++; if (n > 50) return 'long'; } return [best, n, half, last]; }
    check('variables', () => search(new Cursor([1, 2, 3]), 2), () => search(new Cursor([1, 'a', 3]), 'a'), () => search(new Cursor([1, , 3]), undefined), () => search(new Cursor([0.5, 1]), 0.5), () => search(new Cursor([]), 1), () => search(new Cursor([thing, 1]), thing), () => search(new Cursor([null, 1]), 1), () => search(new Cursor('abc'), 'b'));
    // Methods as values, functions with a different `this`, and functions that are not methods.
    function helper(a, b) { return a * 2 + b; }
    function selfOf() { return this === undefined ? 'none' : typeof this; }
    function Caller(v) { this.v = v; this.f = helper; }
    Caller.prototype.get = function (k) { return this.v + k; };
    Caller.prototype.viaValue = function (k) { const g = this.get; return g.call(this, k); };
    Caller.prototype.viaField = function (k) { return this.f(this.v, k); };
    Caller.prototype.viaFunction = function (k) { return helper(this.v, k) + helper(k); };
    Caller.prototype.viaArguments = function () { return this.get(...arguments); };
    Caller.prototype.fewer = function (a, b) { return b === undefined ? a : b; };
    Caller.prototype.more = function (k) { return this.fewer(k) + this.fewer(k, k + 1, k + 2); };
    function calls(c, n) { let r = 0; for (let i = 0; i < n; i++) { r += c.viaValue(i); r += c.viaField(i); r += c.viaFunction(i) | 0; r += c.more(i); } return r; }
    function callsRest(c, n) { let r = ''; for (let i = 0; i < n; i++) { r += c.viaArguments(i) + c.fewer() + selfOf(); } return r; }
    check('calls', () => calls(new Caller(5), 4), () => callsRest(new Caller(5), 3), () => { const c = new Caller(5); c.f = (a) => a; return calls(c, 3); }, () => { const c = new Caller(5); c.f = 5; return calls(c, 3); }, () => { const c = new Caller('s'); return calls(c, 3); }, () => { const c = new Caller(5); c.get = () => 1; return calls(c, 3); }, () => { const c = new Caller(5); c.f = Math.max; return calls(c, 3); }, () => { const c = new Caller(1); c.f = helper.bind(null, 1); return calls(c, 3); });
    // Strict code: `this` of any type and calls in return position.
    {
      'use strict';
      class Strict {
        constructor(n) { this.n = n; this.log = 0; }
        down(k) { if (k <= 0) return this.n; return this.down(k - 1); }
        one() { this.log++; return this.two(this.log); }
        two(k) { this.log += 2; return this.three(k + this.log, this.n); }
        three(a, b) { this.log += 3; return a - b; }
        fail(k) { if (k === 3) throw new RangeError('three'); return this.one(); }
        call(f, k) { return f(k); }
      }
      const strictLoop = (s, n) => { let r = 0; for (let i = 0; i < n; i++) r += s.one(); return [r, s.log]; };
      const failLoop = (s, n) => { let r = 0; for (let i = 0; i < n; i++) r += s.fail(i); return [r, s.log]; };
      const callLoop = (s, f, n) => { let r = 0; for (let i = 0; i < n; i++) r += s.call(f, i) + s.down(3); return r; };
      check('strict', () => strictLoop(new Strict(2), 5), () => strictLoop(new Strict('a'), 3), () => failLoop(new Strict(1), 3), () => { const s = new Strict(1); return [attempt(() => failLoop(s, 9)), s]; }, () => callLoop(new Strict(1), (k) => k + 1, 4), () => callLoop(new Strict(1), (k) => { throw k; }, 4), () => callLoop(new Strict(1), 5, 4), () => strictLoop.call(null, { one: Strict.prototype.one, two: () => 4, log: 0 }, 3), () => Strict.prototype.one.call(5), () => Strict.prototype.one.call(undefined));
    }
    function sloppyThis(n) { let r = 0; for (let i = 0; i < n; i++) r += this.get(i); return r; }
    function strictThis(n) { 'use strict'; let r = 0; for (let i = 0; i < n; i++) r += this === undefined ? 1 : this.get(i); return r; }
    check('this', () => [sloppyThis.call(new Caller(1), 4), strictThis.call(new Caller(1), 4)], () => strictThis(4), () => sloppyThis.call(null, 0), () => sloppyThis.call(5, 2), () => strictThis.call(5, 2), () => strictThis.call('s', 1), () => strictThis.call({ get: (i) => i }, 5));
    // Errors with a stack, and exceptions that a caller catches in the middle of its own loop.
    function Thrower(at) { this.at = at; this.n = 0; }
    Thrower.prototype.work = function (i) { this.n++; if (i === this.at) this.fail(i); return i; };
    Thrower.prototype.fail = function (i) { throw new TypeError('at ' + i); };
    function working(t, n) { let r = 0; for (let i = 0; i < n; i++) r += t.work(i); return r; }
    check('errors', () => working(new Thrower(-1), 6), () => { const t = new Thrower(3); try { working(t, 6); } catch (e) { return [e.message, t]; } }, () => { let r = 0; for (let i = 0; i < 6; i++) { try { r += working(new Thrower(i), 4); } catch (e) { r += 100; } } return r; });
    // Global variables and constants that change.
    var G = 3, H = 4;
    let limit = 6;
    const STEP = 2;
    function Reader() { this.r = 0; }
    Reader.prototype.read = function (i) { this.r += G * STEP + H; return this.r > limit * 100 ? 0 : i; };
    function reading(o, n) { let s = 0; for (let i = 0; i < n; i++) s += o.read(i); return [s, o.r]; }
    check('globals', () => reading(new Reader(), 5), () => { G = 5; return reading(new Reader(), 5); }, () => { G = 0.5; const r = reading(new Reader(), 5); G = 3; return r; }, () => { H = 'h'; const r = reading(new Reader(), 5); H = 4; return r; }, () => { limit = 0; const r = reading(new Reader(), 5); limit = 6; return r; }, () => { limit = null; const r = reading(new Reader(), 5); limit = 6; return r; }, () => { const read = Reader.prototype.read; Reader.prototype.read = function (i) { if (i === 2) G = 100; return read.call(this, i); }; const r = reading(new Reader(), 5); Reader.prototype.read = read; G = 3; return r; });
    { const early = () => reading2(new Reader(), 3); function reading2(o, n) { let s = 0; for (let i = 0; i < n; i++) s += o.read(i) + LATE; return s; } check('a constant without a value yet', () => reading(new Reader(), 2), early); }
    const LATE = 9;
    { function reading3(o, n) { let s = 0; for (let i = 0; i < n; i++) s += o.read(i) + LATE; return s; } check('a constant with a value', () => reading3(new Reader(), 3)); }
    // Captured variables.
    function makeQueue() {
      let size = 0, high = 0; const items = [0, 0, 0, 0, 0, 0, 0, 0];
      function Queue(id) { this.id = id; this.bad = 0; }
      Queue.prototype.push = function (v) { if (size === 8) { this.bad++; return false; } items[size] = v; size++; if (size > high) high = size; return true; };
      Queue.prototype.pop = function () { if (size === 0) return -1; size--; return items[size]; };
      function pump(q, n, k) { let r = 0; for (let i = 0; i < n; i++) { if (i % k === 0) r = (r * 7 + q.pop()) & 0xffff; else q.push(i); } return [r, size, high, q.bad]; }
      return { q: new Queue(1), pump, set: (v) => { size = v; } };
    }
    check('captured variables', () => { const m = makeQueue(); return [m.pump(m.q, 9, 3), m.pump(m.q, 30, 2), m.pump(m.q, 40, 5)]; }, () => { const m = makeQueue(); m.set(0.5); return m.pump(m.q, 9, 3); }, () => { const m = makeQueue(); m.set('1'); return m.pump(m.q, 9, 3); }, () => { const m = makeQueue(), o = makeQueue(); return [m.pump(o.q, 9, 3), o.pump(m.q, 7, 4)]; });
    // Deep chains of calls: more functions than a tree has, and recursion.
    function Deep(v) { this.v = v; }
    for (let i = 1; i <= 14; i++) Deep.prototype['d' + i] = new Function('k', i === 14 ? 'this.v += k; return this.v;' : `return this.d${i + 1}(k + 1) + ${i};`);
    Deep.prototype.a1 = function (k) { this.v++; return this.a2(k + 1) + 1; }; Deep.prototype.a2 = function (k) { return this.a3(k + 1) + 2; }; Deep.prototype.a3 = function (k) { return this.a4(k + 1) + 3; };
    Deep.prototype.a4 = function (k) { this.v--; return this.a5(k + 1) + 4; }; Deep.prototype.a5 = function (k) { return this.a6(k + 1) + 5; }; Deep.prototype.a6 = function (k) { return this.a7(k + 1) + 6; };
    Deep.prototype.a7 = function (k) { return this.a8(k + 1) + 7; }; Deep.prototype.a8 = function (k) { return this.a9(k + 1) + 8; }; Deep.prototype.a9 = function (k) { return this.a10(k + 1) + 9; }; Deep.prototype.a10 = function (k) { this.v += k; return this.v; };
    Deep.prototype.fact = function (n) { return n < 2 ? 1 : (n * this.fact(n - 1)) & 0xffff; };
    function deep(o, n) { let s = 0; for (let i = 0; i < n; i++) { s += o.a1(i); s += o.fact(i); } return [s, o.v]; }
    function deeper(o, n) { let s = 0; for (let i = 0; i < n; i++) s += o.d1(i); return [s, o.v]; }
    check('deep', () => [deep(new Deep(1), 9), deeper(new Deep(1), 5)], () => deep(new Deep('a'), 3), () => deep(new Deep(0.5), 3));
    function recurse(o, n) { let r = 0; for (let i = 0; i < 2; i++) r += o.a1(i) & 1; return n === 0 ? r : recurse(o, n - 1) + r; }
    check('recursion', () => recurse(new Deep(1), 50), () => attempt(() => recurse(new Deep(1), 1e6)));
    // The object that a program has only one time.
    function World() { this.tick = 0; this.first = null; this.list = [0, 0, 0]; }
    World.prototype.advance = function () { this.tick++; return this; };
    function Actor(w, id) { this.w = w; this.id = id; this.energy = 10; }
    Actor.prototype.act = function () { this.w.advance(); this.w.list[this.id] += this.energy; this.energy--; return this.w.first; };
    const world = new World();
    world.first = new Actor(world, 0);
    function play(w, a, n) { let x = a; for (let i = 0; i < n; i++) { x = x.act(); if (x === null) x = a; w.advance(); } return [w.tick, w.list, a.energy]; }
    check('one object', () => { world.tick = 0; world.list = [0, 0, 0]; world.first.energy = 10; return play(world, world.first, 7); }, () => { const w = new World(); return [play(w, new Actor(w, 1), 5), play(world, new Actor(w, 2), 5), play(w, world.first, 3)]; }, () => { const w = new World(); w.first = new Actor(world, 1); return play(world, w.first, 4); });
    // Variables of a loop: booleans, values of different kinds, and variables that the code after the loop uses.
    function Source(values) { this.values = values; this.at = 0; this.open = true; }
    Source.prototype.take = function () { const v = this.values[this.at]; this.at++; if (this.at >= this.values.length) this.open = false; return v; };
    Source.prototype.isOpen = function () { return this.open; };
    Source.prototype.peek = function () { return this.at < this.values.length ? this.values[this.at] : null; };
    function drain(s) { let any = false, kind = 0, first = null, count = 0, w = 0.5; while (s.isOpen()) { const v = s.take(); if (v === thing) { kind = v; any = s.open; } else if (v) { kind = count; w = w + v; } if (first === null) first = v; count++; } return [any, kind, first, count, w]; }
    check('kinds of variables', () => drain(new Source([1, 2, 3])), () => drain(new Source([1, thing, 0])), () => drain(new Source([thing, 5, 7])), () => drain(new Source([0.5, 2])), () => drain(new Source(['a', 1])), () => drain(new Source([null, undefined, true])), () => drain(new Source([])), () => drain({ isOpen() { return false; } }));
    // Several loops in one function, and all ways out of them.
    function loops(s, n, stop) {
      let r = 0, last;
      for (let i = 0; i < n; i++) r += s.take() | 0;
      outer: for (let i = 0; i < 3; i++) { for (let j = 0; j < n; j++) { const v = s.peek(); if (v === stop) break outer; if (v === null) continue outer; last = v; s.take(); r += j; } r += 100; }
      do { if (s.at > 40) return ['at', s.at, r]; s.take(); } while (s.isOpen());
      let i = 0;
      while (i < n) { i++; if (s.peek() === stop) break; r = r * 2 + i; }
      return [r, last, i, s.at];
    }
    check('several loops', () => loops(new Source([1, 2, 3, 4, 5, 6, 7, 8, 9]), 3, 6), () => loops(new Source([1, 2, 3, 4]), 2, 9), () => loops(new Source([1, 'a', 0.5, null, 5, 6]), 2, null), () => loops(new Source([1, 2]), 0, 1), () => loops(new Source(Array(60).fill(3)), 50, 1), () => loops(new Source([5, 5, 5]), 2.5, 7), () => loops(new Source([5, 5, 5]), '2', 7));
    function guarded(s, n) { let r = 0; try { for (let i = 0; i < n; i++) r += s.take(); } catch (e) { r = -r; } finally { r += 0.5; } for (let i = 0; i < n; i++) { try { r += s.at; s.take(); } catch { r += 1000; } } try { r++; } finally { for (let i = 0; i < n; i++) if (s.isOpen()) r += 2; else return ['closed', r]; } return r; }
    check('loops and try', () => guarded(new Source([1, 2, 3, 4, 5, 6]), 3), () => guarded(new Source([1, 2, 3, 4, 5, 6, 7, 8]), 3), () => guarded(new Source([1]), 3), () => guarded({ take: null, isOpen: () => true, at: 2 }, 2), () => guarded(null, 0), () => guarded(null, 1));
    // Loops in methods, with `this` and parameters that change.
    Source.prototype.skip = function (n, k) { while (n > 0 && this.isOpen()) { this.take(); n -= k; k = k === 3 ? 1 : k; } return [n, k, this.at]; };
    Source.prototype.each = function (o) { let s = this, turns = 0; while (s !== null && turns < 6) { s.take(); turns++; s = s === this ? o : turns > 4 ? null : this; } return [turns, this.at]; };
    check('loops in methods', () => [new Source([1, 2, 3, 4, 5]).skip(4, 1), new Source([1, 2, 3, 4, 5]).skip(9, 3), new Source([1, 2]).each(new Source([1, 2, 3]))], () => new Source([1, 2, 3]).skip(2.5, 0.5), () => new Source([1, 2, 3]).skip('3', 1), () => new Source([1, 2, 3]).each(undefined), () => Source.prototype.skip.call({ isOpen: () => true, take() { this.at = 7; }, at: 0 }, 2, 1));
    // A loop that starts itself again, from a function that it calls.
    function Again(d) { this.d = d; this.n = 0; }
    Again.prototype.go = function (k) { let r = 0; for (let i = 0; i < 3; i++) { this.n++; r += this.sub(k, i); } return r; };
    Again.prototype.sub = function (k, i) { return k === 0 ? i : i === 1 ? this.go(k - 1) + 10 : this.leaf(i); };
    Again.prototype.leaf = function (i) { this.n += 1; return i & 1; };
    check('a loop in a loop of the same function', () => { const a = new Again(1); return [a.go(0), a.go(4), a.n]; }, () => { const a = new Again(1); a.n = 0.5; return [a.go(3), a.n]; });
    // Variables that closures keep, and loops without a use of their variables.
    function closures(s, n) { let t = 0, u = 1; const get = () => t + u; for (let i = 0; i < n; i++) { t += s.take(); u = i; } const a = get(); for (let i = 0; i < n; i++) s.take(); for (; ;) { s.take(); if (s.at > 9) break; } return [a, get(), s.at]; }
    check('variables of closures', () => closures(new Source([1, 2, 3, 4]), 3), () => closures(new Source([1, 0.5, 'a', 4]), 3), () => closures(new Source([]), 2));
    // Random classes with methods that call each other, and random loops.
    let K0_700 = 65535;
    let K1_700 = 7;
    let K2_700 = 255;
    let G0_700 = 5, D0_700 = 0.5;
    function C0_700(a, b) {   this.f0 = false; this.c0f1 = null; this.f2 = [1, 2, 3, 4]; this.x = 0; }
    C0_700.prototype.m3 = function (a, b) {  ; let v8 = K1_700; if ((!((v8 % 7) * (this.x + K2_700)))) { v8 = (~((1.25 | 0) & 255)); { const v9 = this.c0f1; if (v9 !== null) { var v10 = a; } } } return (- ((this.x >> K0_700) * 1.25)); };
    C0_700.prototype.m4 = function m4(a, b) {  if (this.c0f1 != null) { this.c0f1.f0 = false; } if (this.c0f1 != null) { this.c0f1.x = (this.c0f1.x + 1) & 15; } ; return this.x; };
    C0_700.prototype.m5 = function m5() {  if (this.f2.length > 2) this.f2[1] = (~((this.x % 3) - (this.x - this.x))); return this.c0f1; };
    function C1_700(a, b) {  C0_700.call(this, b, a); this.c1f1 = a > b; }
    C1_700.prototype = Object.create(C0_700.prototype);
    C1_700.prototype.m0 = function () {  this.c1f1 = (!((-2.5 > 3) || (!this.f0))); return 2; };
    C1_700.prototype.m1 = function (a) {  for (let i6 = 0; i6 < 3; i6++) { if (this.f0) return this.x;  } var v7 = ((~(this.x & K0_700)) >>> 2); if (this.c0f1 !== null) { this.c0f1.c0f1 = this.c0f1; } return G0_700; };
    C1_700.prototype.m2 = function () {  if (this.c0f1 != null) { this.c0f1.c0f1 = this.c0f1; } if (this.c1f1) return this.c0f1; if (false) { if (this.f0) { if (this.f2.length > 2) this.f2[(1 & 1)] = (((!this.x) ? (K0_700 - 0) : (K1_700 % 16)) % 2); } else { if (this.c0f1 !== null) { this.c0f1.x = (this.c0f1.x + 1) & 255; } } } else { if ((3 > D0_700)) return null; } return this.c0f1; };
    C1_700.prototype.m3 = function (a, b) {  let v11 = this.c0f1; for (let i12 = 0; i12 < 3; i12++) { if (((i12 / 8) <= 0.5)) { let v13 = G0_700; } this.m0();  } return -2.5; };
    C1_700.prototype.m4 = function (a, b) {  this.c1f1 = (G0_700 !== K0_700); a = this.f2.length; return this.m1(1.25); };
    function C2_700(a, b) {  C0_700.call(this, b, a); this.f1 = a > b; this.c2f2 = a | 1; this.c2f3 = null; }
    C2_700.prototype = Object.create(C0_700.prototype);
    C2_700.prototype.m0 = function () {  { const v0 = this.c2f3; if (v0 != null) { if (this.f1) { let v1 = (this.c2f2 >> 7); if (this.f2.length > 2) this.f2[1] = this.x; } else { ; } let v2 = (((K2_700 <= 8) && (0.5 < -2.5)) || this.f0); } } let v3 = 0.5; if (this.f0) { if (this.f0) { let v4 = this; } else { v3 = (- D0_700); } let v5 = this.f0; } else { if (this.f2.length > 2) this.f2[0] = v3; if (this.f2.length > 2) this.f2[(K1_700 & 1)] = this.c2f2; } return ((this.c2f2 + this.x) + (this.x % 7)); };
    C2_700.prototype.m2 = function m2() {  if (this.f2.length > 2) this.f2[(this.x & 1)] = G0_700; return this.c2f3; };
    C2_700.prototype.m3 = function (a, b) {  this.f2 = this.f2; if (this.f0) { ; } else { this.x--; } ; return ((this.f2.length >>> 3) / 2); };
    C2_700.prototype.m4 = function (a, b) {  if (this.c0f1 !== null) { this.c0f1.c0f1 = null; } if (this.f2.length > 2) this.f2[0] = (this.m0() ^ 7); return ((K0_700 - this.x) | 255); };
    C2_700.prototype.m5 = function () {  { const v14 = this.c2f3; if (v14 != null) { if (this.f2.length > 2) this.f2[1] = ((v14.x - v14.m4(this.x, this.f0)) - this.m0()); v14.x = this.m0(); } } let v15 = this.m4(((this.f0 || this.f0) ? (-2.5 | 0) : (2 - 2)), (this.c2f3 === undefined)); if (this.c2f3 != null) { this.c2f3.f0 = this.f0; } return this.c2f3; };
    function run0_700(p, q, n, list) {  let s = 0, d = 0; for (let i = 0; i < n; i++) { const o = list[i % list.length]; let v16 = o.f0; o.m5(); if (q.f0) { ; } q.c2f2 += (q.x * (-2.5 | 0)); s = (s + p.m0()) | 0; } return [s, d]; }
    function run1_700(p, q, n, list) {  let s = 0, d = 0; for (let i = 0; i < n; i++) { const o = list[i % list.length]; let v17 = ((n >> K0_700) + (q.x + (i + n))); if ((G0_700 !== (d | 0))) return q.m1((o.m3(q, o) + d)); s = (s + p.m4((~q.m4(s, true)), ((p !== null) || (q !== q)))) | 0; } return [s, d]; }
    function run2_700(p, q, n, list) {  let s = 0, d = 0, c = -1, seen = false, last = null; for (let i19 = 0; i19 < n; i19++) { const o = list[i19 % list.length]; { const v20 = last; if (v20 != null) { if ((!null)) { if (last != null) { last.f0 = (last == v20); } ; } } } s = (s + p.m4((o.f1 ? -1 : (K2_700 - n)), o.f1)) | 0; s = (s + c) | 0;   } return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function world_700(k) {
      const all = [[new C0_700(k, 2), new C0_700(3, k), new C0_700(k + 1, 5)], [new C1_700(k, 2), new C1_700(3, k), new C1_700(k + 1, 5)], [new C2_700(k, 2), new C2_700(3, k), new C2_700(k + 1, 5)]];
      all[0].forEach((o, i) => { o.c0f1 = all[0][(i + 0) % 3]; });
      all[1].forEach((o, i) => { o.c0f1 = all[0][(i + 0) % 3]; });
      all[2].forEach((o, i) => { o.c0f1 = all[0][(i + 1) % 3]; });
      all[2].forEach((o, i) => { o.c2f3 = all[0][(i + 2) % 3]; });
      return all;
    }
    { const parts = [];
      const use = (f, a, b, c, n, change) => { const all = world_700(n & 7); if (change) change(all); const r = attempt(() => f(all[a][0], all[b][1], n, all[c])); parts.push(r + show(all, -1)); return r; };
      for (let i = 0; i < 24; i++) use(run0_700, 1, 2, 0, i);
      out.push('run0_700 ' + use(run0_700, 1, 2, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run0_700, 1, 2, 0, 4, (all) => { all[0][0] = new Proxy(all[0][0], {}); }).slice(0, 60)); use(run0_700, 1, 2, 0, 5);
      out.push(use(run0_700, 1, 2, 0, 9, (all) => { Object.setPrototypeOf(all[0][0], C2_700.prototype); }).slice(0, 60)); use(run0_700, 1, 2, 0, 5);
      out.push(use(run0_700, 1, 2, 0, 9, (all) => { const o = all[0][0]; delete o.f2; o.f2 = 4; }).slice(0, 60)); use(run0_700, 1, 2, 0, 5);
      out.push(use(run0_700, 1, 2, 0, 10, (all) => { all[0].length = 5; }).slice(0, 60)); use(run0_700, 1, 2, 0, 5);
      G0_700 = 6; use(run0_700, 1, 2, 0, 6); G0_700 = 5; use(run0_700, 1, 2, 0, 7);
      for (let i = 0; i < 12; i++) use(run0_700, 1, 2, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run1_700, 0, 1, 0, i);
      out.push('run1_700 ' + use(run1_700, 0, 1, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run1_700, 0, 1, 0, 10, (all) => { all[0][0].m4 = () => 5; }).slice(0, 60)); use(run1_700, 0, 1, 0, 5);
      out.push(use(run1_700, 0, 1, 0, 3, (all) => { all[0][0] = new Proxy(all[0][0], {}); }).slice(0, 60)); use(run1_700, 0, 1, 0, 5);
      out.push(use(run1_700, 0, 1, 0, 7, (all) => { all[0][0] = Object.freeze(all[0][0]); }).slice(0, 60)); use(run1_700, 0, 1, 0, 5);
      out.push(use(run1_700, 0, 1, 0, 5, (all) => { all[0][0] = Object.create(all[0][0]); }).slice(0, 60)); use(run1_700, 0, 1, 0, 5);
      G0_700 = 0.5; use(run1_700, 0, 1, 0, 6); G0_700 = 5; use(run1_700, 0, 1, 0, 7);
      for (let i = 0; i < 12; i++) use(run1_700, 0, 1, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run2_700, 1, 0, 2, i);
      out.push('run2_700 ' + use(run2_700, 1, 0, 2, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run2_700, 1, 0, 2, 10, (all) => { all[1][0].m0 = () => 5; }).slice(0, 60)); use(run2_700, 1, 0, 2, 5);
      out.push(use(run2_700, 1, 0, 2, 10, (all) => { Object.setPrototypeOf(all[1][0], C0_700.prototype); }).slice(0, 60)); use(run2_700, 1, 0, 2, 5);
      out.push(use(run2_700, 1, 0, 2, 9, (all) => { all[1][0].f0 = 268435455; }).slice(0, 60)); use(run2_700, 1, 0, 2, 5);
      out.push(use(run2_700, 1, 0, 2, 3, (all) => { all[1][0].f0 = 268435455; }).slice(0, 60)); use(run2_700, 1, 0, 2, 5);
      { const old = C1_700.prototype.m0; C1_700.prototype.m0 = function (a) { return old.apply(this, arguments); }; use(run2_700, 1, 0, 2, 6); use(run2_700, 1, 0, 2, 7); if (old) C1_700.prototype.m0 = old; else delete C1_700.prototype.m0; use(run2_700, 1, 0, 2, 8); }
      for (let i = 0; i < 12; i++) use(run2_700, 1, 0, 2, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
    }
    const K0_701 = 2;
    var K1_701 = 0;
    const K2_701 = 3;
    let G0_701 = 5, D0_701 = 0.5;
    function C0_701(a, b) {   this.c0f0 = a; this.f1 = b; this.c0f2 = null; }
    C0_701.prototype.m0 = function (a) {  if (a !== null) { a.c1f1++; } { const v0 = this.c0f2; if (v0 !== null) { if (this.c0f2 != null) { this.c0f2.c2f1 = (0.5 | 0); } { const v1 = this.c0f2; if (v1 != null) { if (this.c0f2 !== null) { this.c0f2.c2f0 = (true || (K1_701 > this.f1)); } } } } } return a; };
    C0_701.prototype.m1 = function (a) {  if (this.c0f2 != null) { this.c0f2.c2f0 = false; } { const v2 = this.c0f2; if (v2 !== null) { v2.c2f1 = this.f1; v2.c2f1 = v2.c2f1; } } return this.c0f2; };
    C0_701.prototype.m3 = function (a) {  if (false) { ; } if ((this.c0f2 == this)) { this.m0(this.c0f2); this.c0f2 = this.c0f2; } else { this.c0f2 = this.c0f2; } if (this.c0f2 != null) { this.c0f2.c2f1 = (a ^ 7); } return (- D0_701); };
    C0_701.prototype.m4 = function (a) {  { const v5 = this.c0f2; if (v5 !== null) { ; ; } } if (false) { if (this.c0f2 != null) { this.c0f2.c2f0 = (!this); } } else { let v6 = (this.c0f0 / 8); this.m3((K0_701 - this.f1)); } if ((K1_701 > ((~K1_701) % 3))) return (~((this.c0f0 & 1) + (false ? a : a))); return this.f1; };
    C0_701.prototype.m5 = function m5(a, b) {  if (a) return this.f1; { const v7 = this.c0f2; if (v7 !== null) { if (false) { if (this.c0f2 !== null) { this.c0f2.c2f1 = 3; } let v8 = G0_701; } if (this.c0f2 !== null) { this.c0f2.c2f0 = ((a && (-1 > this.c0f0)) || (!(this.f1 == this.c0f0))); } } } let v9 = (this.c0f2.m4(b) >>> 7); return ([1, 2][(~(this.c0f0 & 15)) & 1] | 0); };
    function C1_701(a, b) {   this.f0 = null; this.c1f1 = 1.5; this.c1f2 = 3; }
    C1_701.prototype.m1 = function m1(a) {  this.f0 = this.f0; this.f0 = this.f0; let v3 = true; return this.f0; };
    C1_701.prototype.m2 = function m2() {  this.f0.c2f1 -= -1; if ((G0_701 != (3 | 0))) { { const v4 = this.f0; if (v4 !== null) { this.c1f2 += ((G0_701 * (1 / 8)) | 0); } } this.c1f2 -= -1; } return (this.c1f1 + 1.25); };
    C1_701.prototype.m4 = function (a) {  if ((!this.f0)) { this.c1f1 = this.m2(); } else { this.c1f2 = (this.c1f2 + 1) & 65535; ; } return (a & K0_701); };
    function C2_701(a, b) {   this.c2f0 = false; this.c2f1 = b; }
    C2_701.prototype.m1 = function (a) {  ; if (this.c2f0) { if ((this == undefined)) { this.c2f0 = false; } else { ; this.c2f0 = this.c2f0; } this.c2f0 = (a >= a); } else { ; } return this; };
    C2_701.prototype.m2 = function () {  this.c2f0 = this.c2f0; this.c2f1 = G0_701; return -2.5; };
    C2_701.prototype.m4 = function (a) {  this.c2f0 = (this === this.m1((-2.5 * 1.25))); return ([1, 2][K1_701 & 1] | 0); };
    C2_701.prototype.m5 = function m5(a, b) {  ; return this.c2f1; };
    function run0_701(p, q, n, list) {  let s = 0, d = 0; for (let i = 0; i < n; i++) { const o = list[i % list.length]; let v10 = q.c2f0; p.c0f0++; s = (s + p.m4(n)) | 0; } return [s, d]; }
    function run1_701(p, q, n, list) {  let s = 0, d = 0.5, c = 1, seen = false, last = null; for (let j = 0; j < 2; j++) { try { for (let i11 = 0, e = n; i11 < e; i11 += 2) { const o = list[i11 % list.length]; ; ; s = (s + q.m4(q.c0f0)) | 0; c++; if (((p.m4(i11) == K1_701) || seen)) continue; c++; } } finally { d += 0.5; } } return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function run2_701(p, q, n, list) {  let s = 0, d = 0, c = -1, seen = false, last = null; try { { let i13 = n; while (i13-- > 0) { const o = list[i13 % list.length]; o.c0f0 = (o.c0f0 + 1) & 255; s = (s + p.m4((last.m5(seen, s) + q.c0f0))) | 0; d = (-2.5 * ((-2.5 + 0.5) + d));   } } } catch (e) { c = e instanceof TypeError ? -1 : -2; } for (let i13 = 0; i13 < n; i13++) { const o = list[i13 % list.length];  s = (s + p.m5(seen, ((~c) ^ K0_701))) | 0; last = last === null ? o : null; if (s > 10) return s; last = last === null ? o : null; } return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function world_701(k) {
      const all = [[new C0_701(k, 2), new C0_701(3, k), new C0_701(k + 1, 5)], [new C1_701(k, 2), new C1_701(3, k), new C1_701(k + 1, 5)], [new C2_701(k, 2), new C2_701(3, k), new C2_701(k + 1, 5)]];
      all[0].forEach((o, i) => { o.c0f2 = all[2][(i + 2) % 3]; });
      all[1].forEach((o, i) => { o.f0 = all[2][(i + 0) % 3]; });
      return all;
    }
    { const parts = [];
      const use = (f, a, b, c, n, change) => { const all = world_701(n & 7); if (change) change(all); const r = attempt(() => f(all[a][0], all[b][1], n, all[c])); parts.push(r + show(all, -1)); return r; };
      for (let i = 0; i < 24; i++) use(run0_701, 0, 2, 0, i);
      out.push('run0_701 ' + use(run0_701, 0, 2, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run0_701, 0, 2, 0, 8, (all) => { Object.setPrototypeOf(all[0][0], C2_701.prototype); }).slice(0, 60)); use(run0_701, 0, 2, 0, 5);
      out.push(use(run0_701, 0, 2, 0, 10, (all) => { all[0][0] = Object.create(all[0][0]); }).slice(0, 60)); use(run0_701, 0, 2, 0, 5);
      out.push(use(run0_701, 0, 2, 0, 7, (all) => { all[0][0].m3 = () => 5; }).slice(0, 60)); use(run0_701, 0, 2, 0, 5);
      out.push(use(run0_701, 0, 2, 0, 6, (all) => { all[0][0].c0f2 = null; }).slice(0, 60)); use(run0_701, 0, 2, 0, 5);
      { const old = C0_701.prototype.m3; C0_701.prototype.m3 = function (a) { return 7; }; use(run0_701, 0, 2, 0, 6); use(run0_701, 0, 2, 0, 7); if (old) C0_701.prototype.m3 = old; else delete C0_701.prototype.m3; use(run0_701, 0, 2, 0, 8); }
      for (let i = 0; i < 12; i++) use(run0_701, 0, 2, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run1_701, 2, 0, 1, i);
      out.push('run1_701 ' + use(run1_701, 2, 0, 1, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run1_701, 2, 0, 1, 6, (all) => { all[1][0] = Object.assign({}, all[1][0], { m1() { return 6; } }); }).slice(0, 60)); use(run1_701, 2, 0, 1, 5);
      out.push(use(run1_701, 2, 0, 1, 10, (all) => { all[1][0].f0 = 1.5; }).slice(0, 60)); use(run1_701, 2, 0, 1, 5);
      out.push(use(run1_701, 2, 0, 1, 4, (all) => { all[1][0] = new Proxy(all[1][0], {}); }).slice(0, 60)); use(run1_701, 2, 0, 1, 5);
      out.push(use(run1_701, 2, 0, 1, 5, (all) => { Object.defineProperty(all[1][0], 'f0', { get() { return 3; }, set(v) { parts.push('set ' + show(v)); }, enumerable: true, configurable: true }); }).slice(0, 60)); use(run1_701, 2, 0, 1, 5);
      { const old = C1_701.prototype.m1; C1_701.prototype.m1 = function (a) { return 0.5; }; use(run1_701, 2, 0, 1, 6); use(run1_701, 2, 0, 1, 7); if (old) C1_701.prototype.m1 = old; else delete C1_701.prototype.m1; use(run1_701, 2, 0, 1, 8); }
      for (let i = 0; i < 12; i++) use(run1_701, 2, 0, 1, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run2_701, 0, 0, 0, i);
      out.push('run2_701 ' + use(run2_701, 0, 0, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run2_701, 0, 0, 0, 5, (all) => { all[0][0] = Object.create(all[0][0]); }).slice(0, 60)); use(run2_701, 0, 0, 0, 5);
      out.push(use(run2_701, 0, 0, 0, 7, (all) => { all[0][0] = new Proxy(all[0][0], {}); }).slice(0, 60)); use(run2_701, 0, 0, 0, 5);
      out.push(use(run2_701, 0, 0, 0, 3, (all) => { Object.defineProperty(all[0][0], 'c0f0', { get() { return 3; }, set(v) { parts.push('set ' + show(v)); }, enumerable: true, configurable: true }); }).slice(0, 60)); use(run2_701, 0, 0, 0, 5);
      out.push(use(run2_701, 0, 0, 0, 6, (all) => { Object.setPrototypeOf(all[0][0], C1_701.prototype); }).slice(0, 60)); use(run2_701, 0, 0, 0, 5);
      { const old = C0_701.prototype.m4; C0_701.prototype.m4 = function (a) { return a; }; use(run2_701, 0, 0, 0, 6); use(run2_701, 0, 0, 0, 7); if (old) C0_701.prototype.m4 = old; else delete C0_701.prototype.m4; use(run2_701, 0, 0, 0, 8); }
      G0_701 = null; use(run2_701, 0, 0, 0, 6); G0_701 = 5; use(run2_701, 0, 0, 0, 7);
      for (let i = 0; i < 12; i++) use(run2_701, 0, 0, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
    }
    var K0_702 = -1;
    let K1_702 = -1;
    var K2_702 = 0;
    let G0_702 = 5, D0_702 = 0.5;
    class C0_702 { constructor(a, b) {  this.c0f0 = a; this.c0f1 = b / 4; this.f2 = 0; this.f3 = a; this.c0f4 = 3; }
      m0() { this.c0f4 = (~((this.c0f0 + 8) ^ 3)); return (this.c0f1 | 0); }
      m2() { for (let i1 = 0; i1 < 2; i1++) { this.c0f1 = (this.c0f1 + 1) & 255; let v2 = G0_702;  } if ((G0_702 === this.f2)) { this.c0f1 = this.c0f1; let v3 = ((3 | 0) < ((this.c0f0 ^ 2) | 15)); } return ((this.f2 % 2) - 0.5); }
      m4() { this.c0f4 = G0_702; let v10 = false; ; return (((this.f3 - this.c0f4) * this.f2) << 15); }
      m5(a, b) { b = this.c0f1; this.c0f1 = (- (8 - (- b))); return (((this.c0f1 | 0) + (this.c0f0 % 16)) / 2); }
    }
    class C1_702 { constructor(a, b) {  this.f0 = null; this.c1f1 = a; }
      m1() { for (let i0 = 0; i0 < (8 & 3); i0++) { if (this.f0 != null) { this.f0.c1f1--; }  } return (K1_702 + 0.5); }
      m2() { for (let i4 = 0; i4 < ((~this.c1f1) & 3); i4++) { this.f0 = null; if (false) return (-2.5 + (- this.m1())); if ((K2_702 !== ((- 1.25) | 0))) continue; } for (let i5 = 0; i5 < 4; i5++) { if (false) { ; } this.c1f1 = (false ? K2_702 : i5); this.m1(); if (false) break; } return (this.m1() * D0_702); }
      m3(a, b) { let v7 = -2.5; return a; }
      m4() { if ((this.f0 === this.f0)) { if (this.f0 != null) { this.f0.f0 = this.f0; } if ((!false)) { this.c1f1 = G0_702; if (this.f0 !== null) { this.f0.f0 = this.f0; } } else { ; } } else { let v11 = (G0_702 - ((this == undefined) ? [1, 2].length : 0)); } return this.c1f1; }
      m5(a, b) { this.c1f1++; return this.m2(); }
    }
    class C2_702 { constructor(a, b) {  this.f0 = a; this.f1 = [a, b, 3]; this.c2f2 = a + b; this.c2f3 = true; this.c2f4 = null; }
      m0() { if (this.c2f4 != null) { this.c2f4.f3--; } if (this.c2f4 !== null) { this.c2f4.c0f1 = (((~8) / 8) * this.f0); } return (D0_702 | 0); }
      m1() { if ((!this.c2f4)) return this.f0; return this.f0; }
      m2() { let v6 = this.c2f3; return (- D0_702); }
      m3(a, b) { var v8 = this.c2f4; this.f0 -= ((~(this.f1[0 & 1] | 0)) - this.m1()); if (this.c2f3) { ; if (this.c2f3) { var v9 = this.c2f2; } } else { a = (a + (~a)); } return this.m0(); }
      m4() { if (this.c2f3) return this.c2f2; this.m3(((G0_702 % 3) + (G0_702 << 255)), this.f0); ; return (this.c2f2 ^ 2); }
      m5(a, b) { { const v12 = this.c2f4; if (v12 !== null) { if (this.f1.length > 2) this.f1[1] = v12.c0f0; if ((!((!this.c2f2) || this.c2f3))) { v12.c0f4 = (v12.m2() | 0); } } } this.c2f4 = this; return this.f0; }
    }
    function run0_702(p, q, n, list) {  let s = 0, d = 0, c = -1, seen = false, last = null; const f = () => { c += 2; return c; }; for (let i13 = 0, e = n; i13 < e; i13 += 2) { const o = list[i13 % list.length];  s = (s + q.m4()) | 0; { let t = false; if (p.c2f3) t = o; if (t) c = c + 1; } if ((q.c1f1 > (p.f1[o.c1f1 & 1] | 0))) return [s, d, i13, 'early']; last = last === null ? o : null; } f(); return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function run1_702(p, q, n, list) {  let s = 0, d = 0.5; for (let i = 0; i < n; i++) { const o = list[i % list.length]; let v14 = ((true ? i : (d | 0)) >= (p.m4() - i)); let v15 = p; s = (s + p.m4()) | 0; } return [s, d]; }
    function run2_702(p, q, n, list) {  let s = 0, d = 0.5, c = -1, seen = false, last = null; const f = () => { c += 2; return c; }; { let i18 = 0; do { const o = list[i18 % list.length]; p.f0 = (p.f0 * d); s = (s + p.m3(K2_702, (- d))) | 0; s = (s + p.c2f2) | 0; if (false) continue;  } while (++i18 < n && !seen); } f(); return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function world_702(k) {
      const all = [[new C0_702(k, 2), new C0_702(3, k), new C0_702(k + 1, 5)], [new C1_702(k, 2), new C1_702(3, k), new C1_702(k + 1, 5)], [new C2_702(k, 2), new C2_702(3, k), new C2_702(k + 1, 5)]];
      all[1].forEach((o, i) => { o.f0 = null; });
      all[2].forEach((o, i) => { o.c2f4 = all[0][(i + 2) % 3]; });
      return all;
    }
    { const parts = [];
      const use = (f, a, b, c, n, change) => { const all = world_702(n & 7); if (change) change(all); const r = attempt(() => f(all[a][0], all[b][1], n, all[c])); parts.push(r + show(all, -1)); return r; };
      for (let i = 0; i < 24; i++) use(run0_702, 2, 1, 1, i);
      out.push('run0_702 ' + use(run0_702, 2, 1, 1, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run0_702, 2, 1, 1, 8, (all) => { all[1].push('s'); }).slice(0, 60)); use(run0_702, 2, 1, 1, 5);
      out.push(use(run0_702, 2, 1, 1, 4, (all) => { all[1].push('s'); }).slice(0, 60)); use(run0_702, 2, 1, 1, 5);
      out.push(use(run0_702, 2, 1, 1, 5, (all) => { all[1].length = 5; }).slice(0, 60)); use(run0_702, 2, 1, 1, 5);
      out.push(use(run0_702, 2, 1, 1, 5, (all) => { all[1][0] = Object.create(all[1][0]); }).slice(0, 60)); use(run0_702, 2, 1, 1, 5);
      for (let i = 0; i < 12; i++) use(run0_702, 2, 1, 1, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run1_702, 0, 0, 1, i);
      out.push('run1_702 ' + use(run1_702, 0, 0, 1, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run1_702, 0, 0, 1, 6, (all) => { Object.defineProperty(all[0][0], 'c0f1', { get() { return 3; }, set(v) { parts.push('set ' + show(v)); }, enumerable: true, configurable: true }); }).slice(0, 60)); use(run1_702, 0, 0, 1, 5);
      out.push(use(run1_702, 0, 0, 1, 8, (all) => { all[0][0] = Object.assign({}, all[0][0], { m2() { return 6; } }); }).slice(0, 60)); use(run1_702, 0, 0, 1, 5);
      out.push(use(run1_702, 0, 0, 1, 10, (all) => { all[0].length = 5; }).slice(0, 60)); use(run1_702, 0, 0, 1, 5);
      out.push(use(run1_702, 0, 0, 1, 10, (all) => { all[0][0] = Object.create(all[0][0]); }).slice(0, 60)); use(run1_702, 0, 0, 1, 5);
      { const old = C0_702.prototype.m2; C0_702.prototype.m2 = function (a) { return 7; }; use(run1_702, 0, 0, 1, 6); use(run1_702, 0, 0, 1, 7); if (old) C0_702.prototype.m2 = old; else delete C0_702.prototype.m2; use(run1_702, 0, 0, 1, 8); }
      for (let i = 0; i < 12; i++) use(run1_702, 0, 0, 1, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run2_702, 2, 0, 0, i);
      out.push('run2_702 ' + use(run2_702, 2, 0, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run2_702, 2, 0, 0, 3, (all) => { all[0][0] = Object.assign({}, all[0][0], { m5() { return 6; } }); }).slice(0, 60)); use(run2_702, 2, 0, 0, 5);
      out.push(use(run2_702, 2, 0, 0, 4, (all) => { all[0][0].m5 = () => 5; }).slice(0, 60)); use(run2_702, 2, 0, 0, 5);
      out.push(use(run2_702, 2, 0, 0, 7, (all) => { all[0][0] = Object.create(all[0][0]); }).slice(0, 60)); use(run2_702, 2, 0, 0, 5);
      out.push(use(run2_702, 2, 0, 0, 3, (all) => { all[0][0].c0f4 = 1.5; }).slice(0, 60)); use(run2_702, 2, 0, 0, 5);
      for (let i = 0; i < 12; i++) use(run2_702, 2, 0, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
    }
    let K0_703 = 0;
    let K1_703 = -1;
    let K2_703 = 1000;
    let G0_703 = 5, D0_703 = 0.5;
    function C0_703(a, b) {   this.f0 = 1.5; this.f1 = null; this.c0f2 = null; this.f3 = null; this.f4 = [1, 2, 3, 4]; this.x = a | 1; }
    C0_703.prototype.m2 = function (a) {  a = K2_703; return 3; };
    C0_703.prototype.m4 = function m4(a) {  { const v7 = this.f1; if (v7 !== null) { ; } } this.f1 = this.c0f2; return ((true || (G0_703 < 8)) || a); };
    C0_703.prototype.m5 = function (a) {  for (let i10 = 0; i10 < (3 & 3); i10++) { if (this.f3 != null) { this.f3.f0 = this.f1; } let v11 = true;  } return (this.m2((true ? a : this.x)) >>> 7); };
    function C1_703(a, b) {  C0_703.call(this, b, a); this.c1f0 = null; this.c1f1 = null; this.f2 = 0.25; this.c1f3 = a | 1; this.c1f4 = false; }
    C1_703.prototype = Object.create(C0_703.prototype);
    C1_703.prototype.m0 = function (a, b) {  ; let v0 = -2.5; return ((3 % 7) % 2); };
    C1_703.prototype.m1 = function (a, b) {  if ((((G0_703 ^ 1) <= this.f4.length) && true)) return (((this.c1f3 + this.x) << 2) << 255); if (this.c0f2 !== null) { this.c0f2.f3 = this.c1f0; } let v2 = ((~(~b)) / 3); return this.m0(this, null); };
    C1_703.prototype.m2 = function (a) {  if ((this.m0(this, this.c1f1) > (~(this.c1f3 & 7)))) return this.m1((G0_703 / 2), this.m1((- this.f0), (~3))); return (this.x & 1); };
    C1_703.prototype.m4 = function (a) {  this.m0(this.c0f2.f1, this.c0f2); ; return a; };
    function C2_703(a, b) {   this.f0 = null; this.f1 = [1, 2, 3, 4]; this.x = 3; }
    C2_703.prototype.m0 = function (a, b) {  if (true) { if (true) { a.x -= (this.x % 2); } else { let v1 = (G0_703 >> 7); if (a !== null) { a.f4 = this.f1; } } this.f1 = this.f1; } else { ; } return 5; };
    C2_703.prototype.m1 = function m1(a, b) {  if (true) return this.m0(this.f0, this.f0); if (this.f0 !== null) { this.f0.f3 = this.f0; } if (this.f0 !== null) { this.f0.x++; } return K0_703; };
    C2_703.prototype.m2 = function (a) {  ; if (this.f0 != null) { this.f0.x -= this.m0(this.f0, null); } if (this.f1.length > 2) this.f1[1] = (K1_703 - ((- 0.5) * -2.5)); return (this.x | 2); };
    C2_703.prototype.m3 = function () {  if (true) { if ((!true)) { let v3 = null; } else { var v4 = this; } { const v5 = this.f0; if (v5 !== null) { v5.f1 = v5.f3; } } } else { { const v6 = this.f0; if (v6 !== null) { ; } } } return (- D0_703); };
    C2_703.prototype.m4 = function (a) {  if ((this.m3() <= this.m3())) return a; this.m2((this.x - (this.x >>> 1))); if ((((a && true) ? K1_703 : (this.x - this.x)) >= 3)) { if (a) { if (this.f0 != null) { this.f0.f1 = null; } if (this.f0 != null) { this.f0.c0f2 = null; } } { const v8 = this.f0; if (v8 != null) { if (this.f1.length > 2) this.f1[(this.x & 1)] = this.x; let v9 = (this.m1(v8.f0, this.x) % 2); } } } return (((this.f1[G0_703 & 1] | 0) >> 1) == this.x); };
    C2_703.prototype.m5 = function m5(a) {  { const v12 = this.f0; if (v12 != null) { a = (((true && true) ? this.x : (G0_703 | K0_703)) | 7); let v13 = true; } } if ((this.x === (true ? a : K0_703))) return ((true ? this.x : 5) - (D0_703 | 0)); for (let i14 = 0; i14 < (this.f1.length & 3); i14++) { let v15 = (1.25 * (- (0.5 + 0.5))); { const v16 = this.f0; if (v16 !== null) { let v17 = ((this.m4(true) ? (false ? K2_703 : G0_703) : (K0_703 >> 1)) >= (G0_703 ^ 2)); v16.f3 = this; } } this.m3();  } return (this.x >> 1); };
    function run0_703(p, q, n, list) {  let s = 0, d = 0.5, i = 0; let o = p; while (o !== null && i < n) { o.x = (false ? (p.f4[(s * n) & 1] | 0) : o.x); q.c1f0 = q; if (q.c1f4) return i; s = (s + q.m2(q.x)) | 0; i++; o = o.f1 ?? null; } return [s, d, i]; }
    function run1_703(p, q, n, list) {  let s = 0, d = 0, c = 1, seen = false, last = null; { let i18 = 0; do { const o = list[i18 % list.length]; ; s = (s + p.m2(n)) | 0; d = q.f0; if (s > 100) return s;  } while (++i18 < n && !seen); } { let i18 = 0; do { const o = list[i18 % list.length]; q.f3 = p; for (let i19 = 0; i19 < (n & 3); i19++) { ;  } s = (s + q.m0(null, q)) | 0; if ((o == undefined)) last = o;   } while (++i18 < n && !seen); } return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function run2_703(p, q, n, list) {  let s = 0, d = 0, c = 1, seen = false, last = null; try { { let i21 = 0; do { const o = list[i21 % list.length]; q.x -= ((q.m5(i21) - o.m0(o, q)) % 16); q.c0f2 = p; s = (s + q.m0(p, o)) | 0; d = q.f2; if (s > 1000) return s;  } while (++i21 < n && !seen); } } catch (e) { c = e instanceof TypeError ? -1 : -2; } for (let i21 = 0, e = n; i21 < e; i21 += 2) { const o = list[i21 % list.length];  s = (s + o.m0(o, last)) | 0; seen = false;  last = last === null ? o : null; } return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function world_703(k) {
      const all = [[new C0_703(k, 2), new C0_703(3, k), new C0_703(k + 1, 5)], [new C1_703(k, 2), new C1_703(3, k), new C1_703(k + 1, 5)], [new C2_703(k, 2), new C2_703(3, k), new C2_703(k + 1, 5)]];
      all[0].forEach((o, i) => { o.f1 = all[0][(i + 1) % 3]; });
      all[0].forEach((o, i) => { o.c0f2 = null; });
      all[0].forEach((o, i) => { o.f3 = all[2][(i + 0) % 3]; });
      all[1].forEach((o, i) => { o.f1 = all[0][(i + 2) % 3]; });
      all[1].forEach((o, i) => { o.c0f2 = null; });
      all[1].forEach((o, i) => { o.f3 = all[2][(i + 1) % 3]; });
      all[1].forEach((o, i) => { o.c1f0 = all[1][(i + 2) % 3]; });
      all[1].forEach((o, i) => { o.c1f1 = null; });
      all[2].forEach((o, i) => { o.f0 = all[0][(i + 0) % 3]; });
      return all;
    }
    { const parts = [];
      const use = (f, a, b, c, n, change) => { const all = world_703(n & 7); if (change) change(all); const r = attempt(() => f(all[a][0], all[b][1], n, all[c])); parts.push(r + show(all, -1)); return r; };
      for (let i = 0; i < 24; i++) use(run0_703, 0, 1, 0, i);
      out.push('run0_703 ' + use(run0_703, 0, 1, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run0_703, 0, 1, 0, 5, (all) => { all[0][0].m2 = () => 5; }).slice(0, 60)); use(run0_703, 0, 1, 0, 5);
      out.push(use(run0_703, 0, 1, 0, 10, (all) => { all[0][0] = Object.assign({}, all[0][0], { m2() { return 6; } }); }).slice(0, 60)); use(run0_703, 0, 1, 0, 5);
      out.push(use(run0_703, 0, 1, 0, 6, (all) => { all[0][0] = Object.assign({}, all[0][0], { m2() { return 6; } }); }).slice(0, 60)); use(run0_703, 0, 1, 0, 5);
      out.push(use(run0_703, 0, 1, 0, 5, (all) => { all[0][0] = new Proxy(all[0][0], {}); }).slice(0, 60)); use(run0_703, 0, 1, 0, 5);
      G0_703 = null; use(run0_703, 0, 1, 0, 6); G0_703 = 5; use(run0_703, 0, 1, 0, 7);
      for (let i = 0; i < 12; i++) use(run0_703, 0, 1, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run1_703, 0, 1, 0, i);
      out.push('run1_703 ' + use(run1_703, 0, 1, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run1_703, 0, 1, 0, 7, (all) => { all[0].forEach((o) => { o.extra = 1; }); }).slice(0, 60)); use(run1_703, 0, 1, 0, 5);
      out.push(use(run1_703, 0, 1, 0, 10, (all) => { Object.defineProperty(all[0][0], 'f4', { get() { return 3; }, set(v) { parts.push('set ' + show(v)); }, enumerable: true, configurable: true }); }).slice(0, 60)); use(run1_703, 0, 1, 0, 5);
      out.push(use(run1_703, 0, 1, 0, 5, (all) => { all[0][0] = new Proxy(all[0][0], {}); }).slice(0, 60)); use(run1_703, 0, 1, 0, 5);
      out.push(use(run1_703, 0, 1, 0, 7, (all) => { Object.setPrototypeOf(all[0][0], C2_703.prototype); }).slice(0, 60)); use(run1_703, 0, 1, 0, 5);
      for (let i = 0; i < 12; i++) use(run1_703, 0, 1, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run2_703, 0, 1, 2, i);
      out.push('run2_703 ' + use(run2_703, 0, 1, 2, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run2_703, 0, 1, 2, 8, (all) => { all[0][0] = Object.freeze(all[0][0]); }).slice(0, 60)); use(run2_703, 0, 1, 2, 5);
      out.push(use(run2_703, 0, 1, 2, 3, (all) => { Object.defineProperty(all[0][0], 'f0', { get() { return 3; }, set(v) { parts.push('set ' + show(v)); }, enumerable: true, configurable: true }); }).slice(0, 60)); use(run2_703, 0, 1, 2, 5);
      out.push(use(run2_703, 0, 1, 2, 10, (all) => { all[0].length = 5; }).slice(0, 60)); use(run2_703, 0, 1, 2, 5);
      out.push(use(run2_703, 0, 1, 2, 10, (all) => { all[0].push(undefined); }).slice(0, 60)); use(run2_703, 0, 1, 2, 5);
      { const old = C0_703.prototype.m4; C0_703.prototype.m4 = function (a) { return this; }; use(run2_703, 0, 1, 2, 6); use(run2_703, 0, 1, 2, 7); if (old) C0_703.prototype.m4 = old; else delete C0_703.prototype.m4; use(run2_703, 0, 1, 2, 8); }
      for (let i = 0; i < 12; i++) use(run2_703, 0, 1, 2, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
    }
    let K0_704 = 3;
    let K1_704 = -1;
    let K2_704 = 7;
    let G0_704 = 5, D0_704 = 0.5;
    class C0_704 { constructor(a, b) {  this.c0f0 = []; this.c0f1 = null; this.c0f2 = 3; this.c0f3 = b / 4; }
      m0(a, b) { if (this.c0f1 !== null) { this.c0f1.c0f3 = 3; } return this.c0f1; }
      m2(a, b) { var v8 = G0_704; { const v9 = this.c0f1; if (v9 != null) { ; if (true) { if (b != null) { b.c0f1 = a; } let v10 = (this.c0f2 - ((G0_704 / 2) | 0)); } else { v9.m1((v9.c1f1 + (- 3))); } } } if (true) { if (a != null) { a.f3++; } } return -2.5; }
      m3(a) { this.m0(((K2_704 % 7) >>> 255), (- (this.c0f2 / 2))); this.m0(((a % 2) - (a >>> 15)), this.c0f3); return (- ((-1 * 0.5) * (K2_704 - 1.25))); }
      m4(a) { this.m0((0 | 7), this.c0f3); for (let i11 = 0; i11 < ((false ? 1 : K0_704) & 3); i11++) { ; this.c0f1 = null;  } if (this.c0f0.length > 2) this.c0f0[0] = (G0_704 % 3); return a; }
      m5(a) { this.c0f1 = this; if (this.c0f1 != null) { this.c0f1.c0f3 += ((-2.5 | 0) - (~(1 << 15))); } if (((this.m2(this.c0f1, this.c0f1) | 0) != (K0_704 * (5 >> 255)))) return ((this.c0f2 >> 255) >> 1); return this.m4(8); }
    }
    class C1_704 extends C0_704 { constructor(a, b) { super(b, a); this.f0 = null; this.c1f1 = 3; this.f2 = b; this.f3 = a; this.c1f4 = 1.5; }
      m0(a, b) { if ((false && false)) return this.f0; this.f2 = (b | 0); return this.f0; }
      m1(a) { for (let i0 = 0; i0 < 4; i0++) { { const v1 = this.c0f1; if (v1 != null) { var v2 = true; var v3 = 0.5; } } if (false) return this.c0f1; ;  } for (let i4 = 0; i4 < 4; i4++) { if (false) { this.c0f1 = this.m0(this.c0f2, this.c0f3); } else { ; a = this.f3; } if (this.c0f1 !== null) { this.c0f1.c0f2++; }  } { const v5 = this.f0; if (v5 !== null) { let v6 = v5.c0f1; { const v7 = v6; if (v7 != null) { if (v6 != null) { v6.c1f4 = (- this.c1f4); } if (this.c0f1 != null) { this.c0f1.f0 = this.c0f1; } } } } } return this.c0f1; }
      m2(a, b) { ; return (- this.c0f3); }
      m4(a) { if (this.c0f1 != null) { this.c0f1.c1f4 += ((this.c1f4 | 0) >>> 15); } return this.f2; }
      m5(a) { if (this.f0 != null) { this.f0.c0f0 = this.c0f1.c0f0; } return ((this.c0f2 >>> 1) % 7); }
    }
    function run0_704(p, q, n, list) { 'use strict'; let s = 0, d = 0.5, c = -1, seen = false, last = null; try { { let i13 = n; while (i13-- > 0) { const o = list[i13 % list.length]; q.c0f0 = [1, 2]; s = (s + q.m4(p.m4((n % 2)))) | 0; last = o;  c++; } } } catch (e) { c = e instanceof TypeError ? -1 : -2; } for (let i13 = 0; i13 < n; i13++) { const o = list[i13 % list.length]; { const v14 = last; if (v14 != null) { let v15 = seen; } } s = (s + q.m4((o.c0f0[q.m4(3) & 1] | 0))) | 0; { let t = null; if ((q.c0f2 < (p.c0f3 | 0))) t = o; if (t) c = c + 1; }  d = d; } return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function run1_704(p, q, n, list) { 'use strict'; let s = 0, d = 0, c = -1, seen = false, last = null; for (let j = 0; j < 2; j++) { try { { let i17 = 0; do { const o = list[i17 % list.length]; let v18 = p.c0f3; s = c; s = (s + q.m4((p.c0f3 | 0))) | 0; last = last === null ? o : null;  s = (s + 5) | 0; } while (++i17 < n && !seen); } } finally { d += 0.5; } } return [s, d, c, seen, last === null ? 0 : last === p ? 1 : typeof last]; }
    function run2_704(p, q, n, list) { 'use strict'; let s = 0, d = 0.5; for (let i = 0; i < n; i++) { const o = list[i % list.length]; var v19 = false; ; let v20 = ((~(true ? 1 : n)) % 2); o.m0((s >>> 7), (s - (G0_704 / 8))); s = (s + p.m4(n)) | 0; } return [s, d]; }
    function world_704(k) {
      const all = [[new C0_704(k, 2), new C0_704(3, k), new C0_704(k + 1, 5)], [new C1_704(k, 2), new C1_704(3, k), new C1_704(k + 1, 5)]];
      all[0].forEach((o, i) => { o.c0f1 = all[1][(i + 1) % 3]; });
      all[1].forEach((o, i) => { o.c0f1 = all[1][(i + 2) % 3]; });
      all[1].forEach((o, i) => { o.f0 = all[0][(i + 1) % 3]; });
      return all;
    }
    { const parts = [];
      const use = (f, a, b, c, n, change) => { const all = world_704(n & 7); if (change) change(all); const r = attempt(() => f(all[a][0], all[b][1], n, all[c])); parts.push(r + show(all, -1)); return r; };
      for (let i = 0; i < 24; i++) use(run0_704, 1, 0, 0, i);
      out.push('run0_704 ' + use(run0_704, 1, 0, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run0_704, 1, 0, 0, 4, (all) => { all[1][0] = new Proxy(all[1][0], {}); }).slice(0, 60)); use(run0_704, 1, 0, 0, 5);
      out.push(use(run0_704, 1, 0, 0, 7, (all) => { all[1][0] = new Proxy(all[1][0], {}); }).slice(0, 60)); use(run0_704, 1, 0, 0, 5);
      out.push(use(run0_704, 1, 0, 0, 3, (all) => { Object.defineProperty(all[1][0], 'c1f4', { get() { return 3; }, set(v) { parts.push('set ' + show(v)); }, enumerable: true, configurable: true }); }).slice(0, 60)); use(run0_704, 1, 0, 0, 5);
      out.push(use(run0_704, 1, 0, 0, 9, (all) => { all[1][0] = Object.freeze(all[1][0]); }).slice(0, 60)); use(run0_704, 1, 0, 0, 5);
      { const old = C1_704.prototype.m5; C1_704.prototype.m5 = function (a) { return a; }; use(run0_704, 1, 0, 0, 6); use(run0_704, 1, 0, 0, 7); if (old) C1_704.prototype.m5 = old; else delete C1_704.prototype.m5; use(run0_704, 1, 0, 0, 8); }
      for (let i = 0; i < 12; i++) use(run0_704, 1, 0, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run1_704, 1, 0, 1, i);
      out.push('run1_704 ' + use(run1_704, 1, 0, 1, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run1_704, 1, 0, 1, 7, (all) => { all[1][0] = Object.freeze(all[1][0]); }).slice(0, 60)); use(run1_704, 1, 0, 1, 5);
      out.push(use(run1_704, 1, 0, 1, 4, (all) => { all[1][0].f0 = 1.5; }).slice(0, 60)); use(run1_704, 1, 0, 1, 5);
      out.push(use(run1_704, 1, 0, 1, 5, (all) => { all[1][0].m2 = () => 5; }).slice(0, 60)); use(run1_704, 1, 0, 1, 5);
      out.push(use(run1_704, 1, 0, 1, 5, (all) => { all[1].length = 5; }).slice(0, 60)); use(run1_704, 1, 0, 1, 5);
      G0_704 = -0; use(run1_704, 1, 0, 1, 6); G0_704 = 5; use(run1_704, 1, 0, 1, 7);
      for (let i = 0; i < 12; i++) use(run1_704, 1, 0, 1, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
      for (let i = 0; i < 24; i++) use(run2_704, 1, 1, 0, i);
      out.push('run2_704 ' + use(run2_704, 1, 1, 0, 9) + ' ' + hash(parts.join('|')));
      out.push(use(run2_704, 1, 1, 0, 8, (all) => { all[0].length = 5; }).slice(0, 60)); use(run2_704, 1, 1, 0, 5);
      out.push(use(run2_704, 1, 1, 0, 10, (all) => { all[0][0] = Object.create(all[0][0]); }).slice(0, 60)); use(run2_704, 1, 1, 0, 5);
      out.push(use(run2_704, 1, 1, 0, 8, (all) => { Object.setPrototypeOf(all[0][0], C1_704.prototype); }).slice(0, 60)); use(run2_704, 1, 1, 0, 5);
      out.push(use(run2_704, 1, 1, 0, 7, (all) => { all[0][0].c0f2 = null; }).slice(0, 60)); use(run2_704, 1, 1, 0, 5);
      { const old = C0_704.prototype.m5; C0_704.prototype.m5 = function (a) { return a; }; use(run2_704, 1, 1, 0, 6); use(run2_704, 1, 1, 0, 7); if (old) C0_704.prototype.m5 = old; else delete C0_704.prototype.m5; use(run2_704, 1, 1, 0, 8); }
      G0_704 = null; use(run2_704, 1, 1, 0, 6); G0_704 = 5; use(run2_704, 1, 1, 0, 7);
      for (let i = 0; i < 12; i++) use(run2_704, 1, 1, 0, i);
      out.push(hash(parts.join('|'))); parts.length = 0;
    }
    out.push(hash(out.join('\n')));
    """#

private let callTreesExpected = #"""
    walk: [6,12,{value:1,next:{value:2,next:..,count:4,flags:1},count:3,flags:1}] | 0 | !TypeError | !TypeError | !TypeError | [5,{value:1,next:{value:2,next:..,count:1,flags:1},count:1,flags:1}] | [3,2,{value:1,next:{value:2,next:null,count:0.5,flags:1.5},count:0.5,flags:1}] | [4,{value:1,next:{value:2,next:null,count:"a1",flags:1},count:1,flags:1}] | ["00x2",{value:"x",next:{value:2,next:null,count:2,flags:0},count:"0x",flags:0}] | [9007201670660096,18014403341320190,{value:268435455,next:{value:268435456,next:..,count:536870912,flags:0},count:536870910,flags:0}] | [3,{value:1,next:{value:2,next:null,count:0,flags:1},count:1,flags:1}] | [5,{value:1,next:{value:2,next:..,count:1,flags:1,extra:1},count:1,flags:1}] | [4,{value:1,next:{value:2,next:null,flags:1,count:NaN},count:1,flags:1}] | [4,{value:1,next:{value:2,next:null,count:40,flags:1},count:1,flags:1,seen:41}] | [4,{value:1,next:{value:2,next:null,count:0,flags:1,add:f},count:1,flags:1}] | [3,{value:1,next:{value:2,next:null,count:0,flags:0},count:1,flags:1}] | [4,"step,isMarked,flags,mark,flags,step,isMarked,flags,add,count,count,next",1] | [4,{value:1,next:{flags:1,count:1},count:1,flags:1}]
    changed methods: [4,{value:1,next:{value:2,next:null,count:2,flags:1},count:2,flags:1}] | [4,"0newnew",{value:1,next:{value:2,next:null,count:-4,flags:1},count:-3,flags:1}] | ["!TypeError",{value:1,next:{value:2,next:null,count:0,flags:0},count:0,flags:1}] | ["!TypeError",{value:1,next:{value:2,next:null,count:0,flags:0},count:0,flags:1}] | [2,7,{value:1,next:null,count:0,flags:1}] | [4,{value:1,next:{value:2,next:null,count:2,flags:1},count:2,flags:1}]
    a method that replaces itself: [10,{n:5}] | [-6,{n:306}]
    shapes: [19,9,[{w:3,used:true},{w:2,used:true,h:5},{w:9,used:true}]] | [41.25,[{w:2,used:true},{w:1.5,used:true},{w:5,used:true,h:6,inner:..}]] | [11.25,[{w:1,used:true},{w:1,used:true},{w:1,used:true},{w:1,used:true},{w:1,used:true,h:1},{w:1,used:true},{w:1,used:true}]] | !TypeError | !TypeError | 11 | 0 | NaN | 4900000000 | !TypeError | 12 | 0 | !TypeError
    numbers plus: [21,21,19,9] | [12,12,9,4] | [13,13,10,4] | [11,11,8,4] | [19,19,16,4] | [12.5,12.5,9.5,4] | [12,12,9,4] | [268435467,268435467,268435464,4] | [-268435444,-268435444,-268435447,4] | [268435468,268435468,268435465,4] | [2147483659,2147483659,2147483656,4] | [-2147483636,-2147483636,-2147483639,4] | [4294967309,4294967309,4294967306,4] | [9007199254741008,9007199254741008,9007199254741004,4] | [1e+300,1e+300,1e+300,4] | [NaN,NaN,NaN,4] | [Infinity,Infinity,Infinity,4] | ["a3333","a3333","a333",4] | [12,12,9,4] | [NaN,NaN,NaN,4] | [13,13,10,4] | ["33333","33333","3333",4] | !TypeError | [5,5,5,4] | [9,9,8,4] | [1,1,2,4] | [33,33,26,4] | [7,7,6.5,4] | [5,5,5,4] | [1073741825,1073741825,805306370,4] | [-1073741819,-1073741819,-805306363,4] | [1073741829,1073741829,805306373,4] | [8589934593,8589934593,6442450946,4] | [-8589934587,-8589934587,-6442450939,4] | [17179869193,17179869193,12884901896,4] | [36028797018963970,36028797018963970,27021597764222980,4] | [4e+300,4e+300,3e+300,4] | [NaN,NaN,NaN,4] | [Infinity,Infinity,Infinity,4] | ["5aaaa","5aaaa","5aaa",4] | [5,5,5,4] | [NaN,NaN,NaN,4] | [9,9,8,4] | ["53333","53333","5333",4] | !TypeError
    numbers times: [1536,1536,0,0] | [0,0,0,0] | [81,81,0,0] | [-81,-81,0,0] | [567,567,0,0] | [40.5,40.5,0,0] | [-0,-0,0,0] | [21743271855,21743271855,0,0] | [-21743271936,-21743271936,0,0] | [21743271936,21743271936,0,0] | [173946175407,173946175407,0,0] | [-173946175488,-173946175488,0,0] | [347892351057,347892351057,0,0] | [729583139634020400,729583139634020400,0,0] | [8.100000000000001e+301,8.100000000000001e+301,0,0] | [NaN,NaN,0,0] | [Infinity,Infinity,0,0] | [NaN,NaN,0,0] | [0,0,0,0] | [NaN,NaN,0,0] | [81,81,0,0] | [243,243,0,0] | !TypeError | [0,0,0,0] | [5,5,0,0] | [5,5,0,0] | [12005,12005,0,0] | [0.3125,0.3125,0,0] | [0,0,0,0] | [2.5961483905817876e+34,2.5961483905817876e+34,0,0] | [2.596148429267414e+34,2.596148429267414e+34,0,0] | [2.596148429267414e+34,2.596148429267414e+34,0,0] | [1.0633823946472286e+38,1.0633823946472286e+38,0,0] | [1.0633823966279327e+38,1.0633823966279327e+38,0,0] | [1.7014118361892556e+39,1.7014118361892556e+39,0,0] | [3.291009114642412e+64,3.291009114642412e+64,0,0] | [Infinity,Infinity,0,0] | [NaN,NaN,0,0] | [Infinity,Infinity,0,0] | [NaN,NaN,0,0] | [0,0,0,0] | [NaN,NaN,0,0] | [5,5,0,0] | [405,405,0,0] | !TypeError
    numbers minus: [15,-15,0,0] | [12,-12,0,0] | [11,-11,0,0] | [13,-13,0,0] | [5,-5,0,0] | [11.5,-11.5,0,0] | [12,-12,0,0] | [-268435443,268435443,0,0] | [268435468,-268435468,0,0] | [-268435444,268435444,0,0] | [-2147483635,2147483635,0,0] | [2147483660,-2147483660,0,0] | [-4294967285,4294967285,0,0] | [-9007199254740980,9007199254740980,0,0] | [-1e+300,1e+300,0,0] | [NaN,NaN,0,0] | [-Infinity,Infinity,0,0] | [NaN,NaN,0,0] | [12,-12,0,0] | [NaN,NaN,0,0] | [11,-11,0,0] | [9,-9,0,0] | !TypeError | [-5,5,0,0] | [-1,1,0,0] | [-9,9,0,0] | [23,-23,0,0] | [-3,3,0,0] | [-5,5,0,0] | [1073741815,-1073741815,0,0] | [-1073741829,1073741829,0,0] | [1073741819,-1073741819,0,0] | [8589934583,-8589934583,0,0] | [-8589934597,8589934597,0,0] | [17179869183,-17179869183,0,0] | [36028797018963964,-36028797018963964,0,0] | [4e+300,-4e+300,0,0] | [NaN,NaN,0,0] | [Infinity,-Infinity,0,0] | [NaN,NaN,0,0] | [-5,5,0,0] | [NaN,NaN,0,0] | [-1,1,0,0] | [7,-7,0,0] | !TypeError
    numbers rest: [1,1,0,0] | [0,0,0,0] | [1,1,0,0] | [-1,-1,0,0] | [1,1,0,0] | [0.5,0.5,0,0] | [-0,-0,0,0] | [0,0,0,0] | [-1,-1,0,0] | [1,1,0,0] | [1,1,0,0] | [-2,-2,0,0] | [2,2,0,0] | [2,2,0,0] | [0,0,0,0] | [NaN,NaN,0,0] | [NaN,NaN,0,0] | [NaN,NaN,0,0] | [0,0,0,0] | [NaN,NaN,0,0] | [1,1,0,0] | [0,0,0,0] | !TypeError | [NaN,NaN,0,0] | [0,0,0,0] | [0,0,0,0] | [5,5,0,0] | [0,0,0,0] | [NaN,NaN,0,0] | [5,5,0,0] | [5,5,0,0] | [5,5,0,0] | [5,5,0,0] | [5,5,0,0] | [5,5,0,0] | [5,5,0,0] | [5,5,0,0] | [NaN,NaN,0,0] | [5,5,0,0] | [NaN,NaN,0,0] | [NaN,NaN,0,0] | [NaN,NaN,0,0] | [0,0,0,0] | [2,2,0,0] | !TypeError
    numbers half: [0.005859375,0.005859375,0,0] | [0,0,0,0] | [0.012345679012345678,0.012345679012345678,0,0] | [-0.012345679012345678,-0.012345679012345678,0,0] | [0.08641975308641975,0.08641975308641975,0,0] | [0.006172839506172839,0.006172839506172839,0,0] | [-0,-0,0,0] | [3314017.962962963,3314017.962962963,0,0] | [-3314017.975308642,-3314017.975308642,0,0] | [3314017.975308642,3314017.975308642,0,0] | [26512143.79012346,26512143.79012346,0,0] | [-26512143.802469134,-26512143.802469134,0,0] | [53024287.61728395,53024287.61728395,0,0] | [111199990799271.5,111199990799271.5,0,0] | [1.234567901234568e+298,1.234567901234568e+298,0,0] | [NaN,NaN,0,0] | [Infinity,Infinity,0,0] | [NaN,NaN,0,0] | [0,0,0,0] | [NaN,NaN,0,0] | [0.012345679012345678,0.012345679012345678,0,0] | [0.037037037037037035,0.037037037037037035,0,0] | !TypeError | [Infinity,Infinity,0,0] | [5,5,0,0] | [5,5,0,0] | [0.0020824656393169513,0.0020824656393169513,0,0] | [80,80,0,0] | [Infinity,Infinity,0,0] | [9.629649865429142e-34,9.629649865429142e-34,0,0] | [9.62964972193618e-34,9.62964972193618e-34,0,0] | [9.62964972193618e-34,9.62964972193618e-34,0,0] | [2.3509887060236327e-37,2.3509887060236327e-37,0,0] | [2.350988701644575e-37,2.350988701644575e-37,0,0] | [1.4693679371594039e-38,1.4693679371594039e-38,0,0] | [7.596454196607839e-64,7.596454196607839e-64,0,0] | [0,0,0,0] | [NaN,NaN,0,0] | [0,0,0,0] | [NaN,NaN,0,0] | [Infinity,Infinity,0,0] | [NaN,NaN,0,0] | [5,5,0,0] | [0.0617283950617284,0.0617283950617284,0,0] | !TypeError
    numbers mix: [-393578525,-393578525,0,0] | [147092,147092,0,0] | [143620,143620,0,0] | [-2784896595,-2784896595,0,0] | [148169,148169,0,0] | [147092,147092,0,0] | [147092,147092,0,0] | [-2817402451,-2817402451,0,0] | [-4195205484,-4195205484,0,0] | [-2817376620,-2817376620,0,0] | [-2273191507,-2273191507,0,0] | [-1182646636,-1182646636,0,0] | [143620,143620,0,0] | [147092,147092,0,0] | [147092,147092,0,0] | [147092,147092,0,0] | [147092,147092,0,0] | [147092,147092,0,0] | [147092,147092,0,0] | [147092,147092,0,0] | [143620,143620,0,0] | [132793,132793,0,0] | !TypeError | [154371,154371,0,0] | [149620,149620,0,0] | [-1744803453,-1744803453,0,0] | [135819,135819,0,0] | [154371,154371,0,0] | [154371,154371,0,0] | [637561219,637561219,0,0] | [570579715,570579715,0,0] | [570579715,570579715,0,0] | [-1744803453,-1744803453,0,0] | [154371,154371,0,0] | [149620,149620,0,0] | [154371,154371,0,0] | [154371,154371,0,0] | [154371,154371,0,0] | [154371,154371,0,0] | [154371,154371,0,0] | [154371,154371,0,0] | [154371,154371,0,0] | [149620,149620,0,0] | [155152,155152,0,0] | !TypeError
    runPlus: [-15,{v:16,last:15,hits:12}] | [-9,{v:10,last:8,hits:5}] | [-9.25,{v:10.25,last:8.25,hits:5}] | [-268435462,{v:268435463,last:268435461,hits:5}] | [268435445,{v:-268435444,last:-268435446,hits:5}] | [-2147483655,{v:2147483656,last:2147483654,hits:5}] | [-4,{v:5,last:3,hits:5}] | [NaN,{v:NaN,last:NaN,hits:5}] | [NaN,{v:NaN,last:NaN,hits:5}] | [-9,{v:10,last:8,hits:5}] | [NaN,{v:NaN,last:NaN,hits:5}] | [-9,{v:10,last:8,hits:5}] | !TypeError | [-3,{v:4,last:5,hits:5}] | [-4.25,{v:5.25,last:6,hits:5}] | [12,{v:-11,last:-7,hits:5}] | [-5368709123,{v:5368709124,last:4294967301,hits:5}] | [NaN,{v:NaN,last:NaN,hits:5}] | ["NaNxNaN",{v:NaN,last:NaN,hits:5}] | [-3,{v:4,last:5,hits:5}] | [NaN,{v:NaN,last:NaN,hits:5}] | [-8,{v:9,last:9,hits:5}] | !TypeError
    runMix: [2813529,{v:2864,last:0,hits:0}] | [1308966,{v:4,last:0,hits:0}] | [1308966,{v:4,last:0,hits:0}] | [2080543748,{v:147092,last:0,hits:0}] | [67277850,{v:147092,last:0,hits:0}] | [-536701957,{v:147092,last:0,hits:0}] | [-2147314732,{v:147092,last:0,hits:0}] | [1308966,{v:4,last:0,hits:0}] | [1308966,{v:4,last:0,hits:0}] | [1308966,{v:4,last:0,hits:0}] | [1308966,{v:4,last:0,hits:0}] | [1308966,{v:4,last:0,hits:0}] | !TypeError | [1502466,{v:4,last:0,hits:0}] | [1502466,{v:4,last:0,hits:0}] | [886,{v:-15,last:0,hits:0}] | [1502466,{v:4,last:0,hits:0}] | [1502466,{v:4,last:0,hits:0}] | [1502466,{v:4,last:0,hits:0}] | [1502466,{v:4,last:0,hits:0}] | [1502466,{v:4,last:0,hits:0}] | [1468260,{v:4,last:0,hits:0}] | !TypeError
    runTimes: [0.0078125,{v:0.0009765625,last:0,hits:0}] | [-0,{v:-0,last:0,hits:0}] | [0.474609375,{v:0.059326171875,last:0,hits:0}] | [227.1796875,{v:28.3974609375,last:0,hits:0}] | [-229.078125,{v:-28.634765625,last:0,hits:0}] | [593.578125,{v:74.197265625,last:0,hits:0}] | [-9.4921875,{v:-1.1865234375,last:0,hits:0}] | [NaN,{v:NaN,last:0,hits:0}] | [NaN,{v:NaN,last:0,hits:0}] | [0,{v:0,last:0,hits:0}] | [NaN,{v:NaN,last:0,hits:0}] | [0,{v:0,last:0,hits:0}] | !TypeError | [-0,{v:-0,last:0,hits:0}] | [0.00006866455078125,{v:0.00000858306884765625,last:0,hits:0}] | [-17.0859375,{v:-2.1357421875,last:0,hits:0}] | [122406568872,{v:234,last:0,hits:0}] | [NaN,{v:NaN,last:0,hits:0}] | [NaN,{v:NaN,last:0,hits:0}] | [0,{v:0,last:0,hits:0}] | [NaN,{v:NaN,last:0,hits:0}] | [0.0703125,{v:0.0087890625,last:0,hits:0}] | !TypeError
    fractions: [28,0,8,7,8] | [7,0,2,1.75,2] | [11,0.5,2.5,2.25,2.5] | [8.400000000000002,0,2.4000000000000004,2.1000000000000005,2.4000000000000004] | [-1000000000,NaN,NaN,NaN,0] | [Infinity,1e+308,Infinity,Infinity,Infinity] | [0,-0,0,0,0] | [1610612739,268435454,268435460,268435459,268435460]
    fractions often: [[10,1.5,2.75,2.5,2.75],[23.75,2.75,7.75,6.75,7.75],{x:7.75,v:0.5,old:6.75,max:7.75}]
    arrays: [[18,15,12,9,6,3,0],9] | [[undefined,undefined,undefined,6,3,0],9] | [[9,0.5,3,0],3] | [[9,6,undefined,0],NaN] | ["abcd","0ab"] | [3,[4,3,2,1]] | [[0,3,6,9],3] | [[undefined,undefined,3,0],3] | [[9,6,3,0],3] | [{0:4,1:3,2:2,3:1},3] | [["é",6,null,{}],"0[object Object]null"]
    fill: [6,6,[5,5,5,5,5,5]] | [6,6,[0.5,0.5,0.5,0.5,0.5,0.5]] | [6,6,["text","text","text","text","text","text"]] | [6,6,[{},{},{},{},{},{}]] | [6,6,[1,1,1,1,1,1]] | [0,6,[NaN,NaN,NaN,NaN,NaN,NaN]] | [6,6,[-0,-0,-0,-0,-0,-0]] | [6,6,[undefined,undefined,undefined,undefined,undefined,undefined]] | [6,6,[1073741824,1073741824,1073741824,1073741824,1073741824,1073741824]] | [6,6,[2,2,2,2,2,2]] | [4,4,[2,2,2,2]] | [[3,4,[2,"g",2,2]],2]
    old objects: [{e:4},{e:4},[{b:..},"text1",{c:..},{e:4}],"s7"]
    machine: ["limit",{program:[1,2,0,7,-1,5,6,7,-2,3,4,9,8],pc:0,a:131,steps:101,done:false}] | 0 | 4 | 0 | -9 | "03"
    nested loops: [32,[15,12,9,6,3,0]] | [20,[6,3,0]] | [24,[12,6,3,1.5,0]]
    compare: [2964,2] | [172,0] | [384,0] | [172,0] | [384,0] | [160,0] | [384,0] | [164,0] | [128,0] | [128,0] | [160,0] | [32,0] | [384,0] | [164,0] | [128,0] | [128,0] | [128,0] | [132,0] | [384,0] | !TypeError | [688,0] | [668,1] | [688,-0] | [656,0.5] | [688,NaN] | [912,1099511627776] | [688,""] | [656,"té"] | [656,"té"] | [688,null] | [560,undefined] | [660,true] | [688,false] | [656,{}] | [656,{}] | [656,f] | [656,[]] | [912,3] | !TypeError | [172,-0] | [384,-0] | [172,-0] | [384,-0] | [160,-0] | [384,-0] | [164,-0] | [128,-0] | [128,-0] | [160,-0] | [32,-0] | [384,-0] | [164,-0] | [128,-0] | [128,-0] | [128,-0] | [132,-0] | [384,-0] | !TypeError | [176,0] | [400,1] | [176,-0] | [156,0.5] | [176,NaN] | [400,1099511627776] | [176,""] | [144,"té"] | [144,"té"] | [176,null] | [48,undefined] | [400,true] | [176,false] | [144,{}] | [144,{}] | [144,f] | [144,[]] | [400,3] | !TypeError | [160,NaN] | [128,NaN] | [160,NaN] | [128,NaN] | [160,NaN] | [128,NaN] | [160,NaN] | [128,NaN] | [128,NaN] | [160,NaN] | [32,NaN] | [128,NaN] | [160,NaN] | [128,NaN] | [128,NaN] | [128,NaN] | [128,NaN] | [128,NaN] | !TypeError | [688,0] | [656,1] | [688,-0] | [656,0.5] | [688,NaN] | [668,1099511627776] | [688,""] | [656,"té"] | [656,"té"] | [688,null] | [560,undefined] | [656,true] | [688,false] | [656,{}] | [656,{}] | [656,f] | [656,[]] | [656,3] | !TypeError | [164,""] | [384,""] | [164,""] | [384,""] | [160,""] | [384,""] | [172,""] | [384,""] | [384,""] | [160,""] | [32,""] | [384,""] | [164,""] | [384,""] | [384,""] | [384,""] | [132,""] | [384,""] | !TypeError | [176,0] | [144,1] | [176,-0] | [144,0.5] | [176,NaN] | [144,1099511627776] | [176,""] | [156,"té"] | [156,"té"] | [176,null] | [48,undefined] | [144,true] | [176,false] | [144,{}] | [144,{}] | [144,f] | [144,[]] | [144,3] | !TypeError | [176,0] | [144,1] | [176,-0] | [144,0.5] | [176,NaN] | [144,1099511627776] | [176,""] | [156,"té"] | [156,"té"] | [176,null] | [48,undefined] | [144,true] | [176,false] | [144,{}] | [144,{}] | [144,f] | [144,[]] | [144,3] | !TypeError | [224,null] | [448,null] | [224,null] | [448,null] | [224,null] | [448,null] | [224,null] | [192,null] | [192,null] | [236,null] | [100,null] | [448,null] | [224,null] | [192,null] | [192,null] | [192,null] | [192,null] | [448,null] | !TypeError | [224,undefined] | [192,undefined] | [224,undefined] | [192,undefined] | [224,undefined] | [192,undefined] | [224,undefined] | [192,undefined] | [192,undefined] | [228,undefined] | [108,undefined] | [192,undefined] | [224,undefined] | [192,undefined] | [192,undefined] | [192,undefined] | [192,undefined] | [192,undefined] | !TypeError | [688,0] | [660,1] | [688,-0] | [656,0.5] | [688,NaN] | [912,1099511627776] | [688,""] | [656,"té"] | [656,"té"] | [688,null] | [560,undefined] | [668,true] | [688,false] | [656,{}] | [656,{}] | [656,f] | [656,[]] | [912,3] | !TypeError | [164,false] | [384,false] | [164,false] | [384,false] | [160,false] | [384,false] | [164,false] | [128,false] | [128,false] | [160,false] | [32,false] | [384,false] | [172,false] | [128,false] | [128,false] | [128,false] | [132,false] | [384,false] | !TypeError | [176,0] | [144,1] | [176,-0] | [144,0.5] | [176,NaN] | [144,1099511627776] | [176,""] | [400,"té"] | [400,"té"] | [176,null] | [48,undefined] | [144,true] | [176,false] | [156,{}] | [144,{}] | [144,f] | [144,[]] | [144,3] | !TypeError | [176,0] | [144,1] | [176,-0] | [144,0.5] | [176,NaN] | [144,1099511627776] | [176,""] | [400,"té"] | [400,"té"] | [176,null] | [48,undefined] | [144,true] | [176,false] | [144,{}] | [156,{}] | [144,f] | [144,[]] | [144,3] | !TypeError | [176,0] | [144,1] | [176,-0] | [144,0.5] | [176,NaN] | [144,1099511627776] | [176,""] | [400,"té"] | [400,"té"] | [176,null] | [48,undefined] | [144,true] | [176,false] | [400,{}] | [400,{}] | [156,f] | [144,[]] | [144,3] | !TypeError | [180,0] | [400,1] | [180,-0] | [400,0.5] | [176,NaN] | [400,1099511627776] | [180,""] | [400,"té"] | [400,"té"] | [176,null] | [48,undefined] | [400,true] | [180,false] | [400,{}] | [400,{}] | [400,f] | [156,[]] | [400,3] | !TypeError | [688,0] | [656,1] | [688,-0] | [656,0.5] | [688,NaN] | [912,1099511627776] | [688,""] | [656,"té"] | [656,"té"] | [688,null] | [560,undefined] | [656,true] | [688,false] | [656,{}] | [656,{}] | [656,f] | [656,[]] | [668,3] | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError | !TypeError
    variables: [2,3,0.5,null] | ["a",3,0.5,null] | [undefined,3,0.5,null] | [0.5,2,0,null] | [null,0,0,null] | [{},2,0,null] | [null,0,0,null] | ["b",3,0.5,null]
    calls: 88 | "NaNobjectNaNobjectNaNobject" | 42 | !TypeError | "0s0NaN01s1NaN03s2NaN05" | 45 | 42 | 24
    strict: [130,30] | [NaN,18] | [45,18] | ["!RangeError",{n:1,log:18}] | 14 | !0 | !TypeError | [12,3] | !TypeError | !TypeError
    this: [10,10] | 4 | 0 | !TypeError | !TypeError | !TypeError | 10
    errors: 15 | ["at 3",{at:3,n:4}] | 412
    globals: [10,50] | [10,70] | then [10,70] | [10,25] | [10,"06h6h6h6h6h"] | [0,50] | [0,50] | [6,632]
    a constant without a value yet: [1,20] | !ReferenceError
    a constant with a value: 30
    captured variables: [[65506,4,4,0],[48334,4,4,0],[59205,8,8,20]] | [19,3.5,3.5,0] | [19,4,4,0] | [[65506,0,0,0],[65532,4,4,0]]
    deep: [[47173,118],[675,76]] | [NaN,NaN] | [198.5,30.5]
    recursion: 52 | "!RangeError"
    one object: [14,[49,0,0],3] | [[10,[0,40,40],5],[19,[55,0,0],5],[18,[0,40,40],0]] | [22,[55,10,0],9]
    kinds of variables: [false,2,1,3,6.5] | [true,{},1,3,1.5] | [true,2,{},3,12.5] | [false,1,0.5,2,3] | [false,1,"a",2,"0.5a1"] | [false,2,undefined,3,1.5] | [false,0,undefined,1,0.5] | [false,0,null,0,0.5]
    several loops: [67,5,3,9] | [420,4,2,5] | [1,0.5,1,6] | [300,undefined,0,2] | ["at",60,195] | [131,undefined,3,4] | [44,5,2,4]
    loops and try: ["closed",19.5] | 25.5 | ["closed",NaN] | 2009.5 | 1.5 | !TypeError
    loops in methods: [[0,1,4],[2,1,5],[6,3]] | [1,0.5,3] | [0,1,3] | !TypeError | [0,1,7]
    a loop in a loop of the same function: [3,43,26] | [33,18.5]
    variables of closures: [8,8,10] | ["1.5a2","1.5a2",10] | [NaN,NaN,10]
    run0_700 [18,0] 269346368
    [8,0]
    [18,0]
    [18,0]
    !TypeError
    459031610
    run1_700 5 1208046454
    5
    5
    5
    5
    142190044
    run2_700 [36,0,-1,false,0] 2662181338
    [40,0,-1,false,0]
    [-10,0,-1,false,0]
    [-9,0,-1,false,0]
    [-3,0,-1,false,0]
    1654557563
    run0_701 [-94,0] 3742686852
    [8,0]
    [-115,0]
    [-59,0]
    [-45,0]
    4254600266
    run1_701 [-50,1.5,21,false,0] 37743744
    [-30,1.5,13,false,0]
    [-50,1.5,21,false,0]
    [-20,1.5,9,false,0]
    [-30,1.5,13,false,0]
    3732327474
    run2_701 [9,0,-1,false,0] 2460478257
    [5,0,-1,false,0]
    12
    [3,0,-1,false,0]
    !TypeError
    1851411267
    run0_702 [5,0,0,"early"] 3693623234
    [5,0,0,"early"]
    [5,0,0,"early"]
    [5,0,0,"early"]
    [5,0,0,"early"]
    1572325599
    run1_702 [0,0.5] 1488816953
    [0,0.5]
    !TypeError
    [0,0.5]
    [0,0.5]
    3942473363
    run2_702 [27,0.5,1,false,0] 1956780986
    [15,0.5,1,false,0]
    [24,0.5,1,false,0]
    [63,0.5,1,false,0]
    [15,0.5,1,false,0]
    1947825763
    run0_703 [0,0.5,9] 721835743
    [0,0.5,5]
    [0,0.5,10]
    [0,0.5,6]
    [0,0.5,5]
    82492181
    run1_703 [36,1.5,1,false,0] 4046150710
    [28,1.5,1,false,0]
    [40,1.5,1,false,0]
    [20,1.5,1,false,0]
    [56,1.5,1,false,0]
    3889437187
    run2_703 [34,0.25,1,false,"object"] 1989509229
    [28,0.25,1,false,0]
    [13,0.25,1,false,0]
    [35,0.25,1,false,"object"]
    [35,0.25,1,false,"object"]
    4231209149
    run0_704 [24,0.5,8,false,"object"] 3482615585
    [10,0.5,3,false,"object"]
    [18,0.5,6,false,"object"]
    [8,0.5,2,false,"object"]
    [24,0.5,8,false,"object"]
    3698035750
    run1_704 [4,1,-1,false,0] 1844558843
    [5,1,-1,false,0]
    [5,1,-1,false,0]
    [5,1,-1,false,0]
    [5,1,-1,false,0]
    3186972618
    run2_704 [18,0.5] 2487032858
    !TypeError
    [20,0.5]
    [16,0.5]
    [14,0.5]
    3386835027
    3996935311
    """#

/// The lines that are different in strict code: the number of the line and its text.
private let callTreesExpectedInModules: [(Int, String)] = [
    (0, #"walk: [6,12,{value:1,next:{value:2,next:..,count:4,flags:1},count:3,flags:1}] | 0 | !TypeError | !TypeError | !TypeError | [5,{value:1,next:{value:2,next:..,count:1,flags:1},count:1,flags:1}] | [3,2,{value:1,next:{value:2,next:null,count:0.5,flags:1.5},count:0.5,flags:1}] | [4,{value:1,next:{value:2,next:null,count:"a1",flags:1},count:1,flags:1}] | ["00x2",{value:"x",next:{value:2,next:null,count:2,flags:0},count:"0x",flags:0}] | [9007201670660096,18014403341320190,{value:268435455,next:{value:268435456,next:..,count:536870912,flags:0},count:536870910,flags:0}] | !TypeError | [5,{value:1,next:{value:2,next:..,count:1,flags:1,extra:1},count:1,flags:1}] | [4,{value:1,next:{value:2,next:null,flags:1,count:NaN},count:1,flags:1}] | [4,{value:1,next:{value:2,next:null,count:40,flags:1},count:1,flags:1,seen:41}] | [4,{value:1,next:{value:2,next:null,count:0,flags:1,add:f},count:1,flags:1}] | [3,{value:1,next:{value:2,next:null,count:0,flags:0},count:1,flags:1}] | [4,"step,isMarked,flags,mark,flags,step,isMarked,flags,add,count,count,next",1] | [4,{value:1,next:{flags:1,count:1},count:1,flags:1}]"#),
    (15, #"arrays: [[18,15,12,9,6,3,0],9] | [[undefined,undefined,undefined,6,3,0],9] | [[9,0.5,3,0],3] | [[9,6,undefined,0],NaN] | !TypeError | [3,[4,3,2,1]] | !TypeError | [[undefined,undefined,3,0],3] | [[9,6,3,0],3] | [{0:4,1:3,2:2,3:1},3] | [["é",6,null,{}],"0[object Object]null"]"#),
    (22, #"calls: 88 | "NaNnoneNaNnoneNaNnone" | 42 | !TypeError | "0s0NaN01s1NaN03s2NaN05" | 45 | 42 | 24"#),
    (103, #"!TypeError"#),
    (104, #"338878268"#),
    (129, #"292431432"#),
]

/// Where the variables of the program are: in the global object, or captured from a function.
enum CallTreeForm: String, CaseIterable, Sendable {
    case script, wrapper

    fileprivate var source: String {
        switch self {
        case .script: callTrees + "\nout.join('\\n');"
        case .wrapper: "(function () {\n" + callTrees + "\nreturn out.join('\\n');\n})();"
        }
    }
}

@Suite("Call Trees")
struct CallTreeTests {
    /// The run with GC stress is the first one: a tree that leaves too often is off for all later VMs.
    private static let nurseries = [(32_768, true), (4096, false), (2 * 1024 * 1024, false)]

    /// The C compiler needs a long time for this program, so each form has two of the four kinds of AOT code.
    private static let runs = CallTreeForm.allCases.flatMap { form in
        ["interpreter", "mapped image", "debugger statements", "JIT"].map { (form, $0) }
    } + [
        (.script, "AOT with UBSan that tests exits"), (.script, "linked AOT with UBSan"),
        (.wrapper, "linked AOT with UBSan that tests exits"), (.wrapper, "AOT with UBSan"),
    ]

    @Test("scripts and function wrappers match Node.js", arguments: runs)
    func matchesNode(form: CallTreeForm, mode: String) throws {
        let bytecode = try JSCompiler.compile(form.source, moduleName: "trees.js", debugStatements: mode == "debugger statements")
        let linked = mode.hasPrefix("linked")
        var options = AOTEmitOptions(linked: linked)
        options.testsCallTreeExits = mode.hasSuffix("exits")
        let aotLib = mode.contains("AOT") ? try ClangAOTDriver.compileAndLoad(bytecode, options: options, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in Self.nurseries {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "trees.js")
                : try vm.loadModule(bytecode, sourceURL: "trees.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), callTreesExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
            let trees = Self.statistics(vm)
            #expect(aotLib == nil ? trees.trees == 0 : trees.trees > 10 && trees.exits > 100, "\(trees)")
        }
    }

    @Test("ES modules match Node.js", arguments: ["interpreter", "JIT", "AOT with UBSan"])
    func modules(mode: String) throws {
        let aot = mode == "AOT with UBSan"
        var expected = callTreesExpected.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for (line, text) in callTreesExpectedInModules { expected[line] = text }
        for (nurseryBytes, gcStress) in aot ? [(32_768, true)] : Self.nurseries {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loader = JSModuleLoader(options: JSModuleLoaderOptions(aot: aot, aotUBSan: aot))
            try vm.evaluateModule(callTrees + "\nglobalThis.result = out.join('\\n');\nexport {};", virtualPath: "/main/main.mjs", loader: loader)
            let difference = textDifference(vm.readString(try vm.evaluate("result")), expected.joined(separator: "\n"))
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    // MARK: - Which programs have trees

    private static func statistics(_ vm: JSVM) -> ChTreeStatistics {
        var result = ChTreeStatistics()
        chamois_trees_statistics(vm.statePtr, &result)
        return result
    }

    /// A VM with the AOT code of a program that ran.
    private func run(_ source: String, linked: Bool = false, testsExits: Bool = false) throws -> (vm: JSVM, library: CompiledAOTLibrary) {
        let bytecode = try JSCompiler.compile(source, moduleName: "trees.js")
        var options = AOTEmitOptions(linked: linked)
        options.testsCallTreeExits = testsExits
        let library = try ClangAOTDriver.compileAndLoad(bytecode, options: options, ubsan: false)
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        let image = bytecode.serialized()
        let loaded = linked
            ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "trees.js")
            : try vm.loadModule(bytecode, sourceURL: "trees.js")
        try vm.registerAOTModule(library.modulePointer, for: loaded)
        _ = try vm.run(loaded)
        return (vm, library)
    }

    private static let counter = """
        function Counter(step) { this.step = step; this.total = 0; this.other = null; }
        Counter.prototype.add = function (k) { this.total += k * this.step; return this.total; };
        Counter.prototype.next = function (k) { return this.other === null ? this.add(k) : this.other.add(k) & 0xffff; };
        // The analysis knows only the objects that the module makes.
        const example = new Counter(1); example.other = new Counter(2);
        function work(c, n) { let r = 0; for (let i = 0; i < n; i++) r = c.next(i & 7); return r; }
        """

    @Test("loops run in trees without exits", arguments: [
        "function work(c, n) { let r = 0; for (let i = 0; i < n; i++) r = c.next(i & 7); return r; }",
        "function work(c, n) { let r = 0, i = 0; while (i < n) { r = c.next(i & 7); i++; } return r; }",
        "function work(c, n) { let r = 0; const list = [c, c]; for (let i = 0; i < n; i++) { const o = list[i & 1]; r = o.next(i & 7); } return { r }.r; }",
        "const work = (c, n) => { let r = 0; try { r = c.next(1); } catch { r = 5; } for (let i = 0; i < n; i++) { if (i === n - 1) break; r = c.next(i & 7); } try { r = c.next(2); } finally { r++; } return r; }",
        "Counter.prototype.work = function (n) { let r = 0; for (let i = 0; i < n; i++) r = this.next(i & 7); return r; }; function work(c, n) { return c.work(n); }",
        "class Work { constructor(c) { this.c = c; } run(n) { let r = 0; for (let i = 0; i < n; i++) r = this.c.next(i & 7); return r; } } function work(c, n) { return new Work(c).run(n); }",
    ])
    func usefulTrees(loop: String) throws {
        let program = Self.counter.replacingOccurrences(of: "function work", with: "function oldWork")
        for (before, after) in [("", ""), ("(function () { 'use strict';\n", "\nglobalThis.work = work; globalThis.Counter = Counter;\n})();")] {
            for linked in [false, true] {
                let (vm, library) = try run(before + program + "\n" + loop + after, linked: linked)
                defer { withExtendedLifetime(library) {} }
                let first = try vm.evaluate("work(new Counter(1), 1000)").asNumber
                #expect(first != nil)
                for _ in 0..<20 { #expect(try vm.evaluate("work(new Counter(1), 1000)").asNumber == first) }
                let trees = Self.statistics(vm)
                #expect(trees.steps > 15_000 && trees.exits <= 42, "\(loop), linked: \(linked): \(trees)")
            }
        }
    }

    @Test("a tree never contains a loop that another pass has a faster version of", arguments: [
        // The inner loops are in a function that the outer loop calls: integers, a small function, an array, and a typed array.
        "function count() { let s = 0; for (let i = 0; i < 100000; i++) s += i & 1; return s; }",
        "function next(x) { return x + 1 | 0; }\nfunction count() { let s = 0; for (let i = 0; i < 100000; i++) s = next(s); return s; }",
        "const list = Array.from({ length: 1000 }, (_, i) => i);\nfunction count() { let s = 0; for (let i = 0; i < list.length; i++) s += list[i]; return s; }",
        "const bytes = new Uint8Array(1000).fill(3);\nfunction count() { let s = 0; for (let i = 0; i < bytes.length; i++) s += bytes[i]; return s; }",
        // The inner loop is in the function with the outer loop.
        "function one() { return 1; }\nfunction count(k) { let s = 0; for (let j = 0; j < 3; j++) { s += one(j); for (let i = 0; i < 1000; i++) s += i & 1; } return s; }",
    ])
    func loopsOfOtherPasses(functions: String) throws {
        for (before, after) in [("", ""), ("(function () { 'use strict';\n", "\n})();")] {
            let bytecode = try JSCompiler.compile(
                before + functions + "\nfunction work(n) { let r = 0; for (let k = 0; k < n; k++) r = count(k); return r; }\nglobalThis.result = work(50);" + after,
                moduleName: "fastloops.js")
            var options = AOTEmitOptions()
            let code = try AOTEmitter.emitCModule(bytecode, options: options)
            options.callTrees = false
            #expect(try code == AOTEmitter.emitCModule(bytecode, options: options), "\(functions)")
        }
    }

    @Test("a loop that always leaves its tree does not start it again")
    func offTrees() throws {
        let (vm, library) = try run(Self.counter)
        defer { withExtendedLifetime(library) {} }
        // Each object has a getter in the place of a field. The general code runs the only step, and then the tree sees the end.
        _ = try vm.evaluate("""
            for (let i = 0; i < 100; i++) { const c = new Counter(1); Object.defineProperty(c, 'step', { get() { return 2; } }); work(c, 1); }
            """)
        let trees = Self.statistics(vm)
        #expect(trees.trees == 1 && trees.runs < 20 && trees.exits == 10, "\(trees)")
        #expect(try vm.evaluate("work(new Counter(3), 10)").asNumber == 87)
        #expect(Self.statistics(vm).runs == trees.runs)
    }

    // MARK: - The state of the VM

    @Test("a change of a method during a loop", arguments: [false, true])
    func changedMethods(testsExits: Bool) throws {
        let (vm, library) = try run(Self.counter, testsExits: testsExits)
        defer { withExtendedLifetime(library) {} }
        #expect(vm.readString(try vm.evaluate("""
            const add = Counter.prototype.add, r = [];
            const again = () => { const c = new Counter(2), d = new Counter(1); d.other = c; r.push(work(c, 20), work(d, 20), c.total); };
            for (let i = 0; i < 5; i++) again();
            Counter.prototype.add = function (k) { this.total++; return -k; }; again();
            Counter.prototype.add = add; again();
            Counter.prototype.other = 5; again();
            Object.setPrototypeOf(Counter.prototype, { add() { return 'parent'; } }); delete Counter.prototype.add; again();
            r.slice(12).join();
            """)) == "124,248,248,-3,65533,40,124,248,248,124,248,248,parent,0,0")
    }

    @Test("forks, snapshots, rollbacks, and a second realm", arguments: [false, true])
    func copies(gcStress: Bool) throws {
        let (vm, library) = try run(Self.counter)
        defer { withExtendedLifetime(library) {} }
        vm.heap.gcStress = gcStress
        let test = "{ const c = new Counter(2), d = new Counter(1); d.other = c; [work(c, 50), work(d, 50), c.total].join(); }"
        let expected = "338,676,676"
        for _ in 0..<5 { #expect(vm.readString(try vm.evaluate(test)) == expected) }
        let runs = Self.statistics(vm).runs
        #expect(runs == 10)
        let checkpoint = try vm.checkpoint()
        for copy in [try checkpoint.fork(), try JSVM(snapshotData: try vm.serializeSnapshot())] {
            copy.heap.gcStress = gcStress
            #expect(Self.statistics(copy).trees == 0)
            _ = try copy.evaluate("Counter.prototype.add = function (k) { return this.total += 1; };")
            for _ in 0..<3 { #expect(copy.readString(try copy.evaluate(test)) == "50,100,100") }
        }
        for _ in 0..<3 { #expect(vm.readString(try vm.evaluate(test)) == expected) }

        // Another module gets the function ids of a module that the rollback removes.
        let empty = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
        empty.heap.gcStress = gcStress
        let start = try empty.checkpoint()
        for step in 1...3 {
            let bytecode = try JSCompiler.compile(Self.counter.replacingOccurrences(of: "* this.step", with: "* this.step + \(step)"), moduleName: "trees.js")
            let other = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false)
            defer { withExtendedLifetime(other) {} }
            let loaded = try empty.loadModule(bytecode, sourceURL: "trees.js")
            try empty.registerAOTModule(other.modulePointer, for: loaded)
            _ = try empty.run(loaded)
            for _ in 0..<3 { #expect(empty.readString(try empty.evaluate(test)) == "\(338 + 50 * step),\(676 + 100 * step),\(676 + 100 * step)") }
            #expect(Self.statistics(empty).trees == 1)
            try empty.rollback(to: start)
            #expect(Self.statistics(empty).trees == 0)
        }

        // The function with the loop gets objects of a second realm, and code of that realm calls it.
        let (realm, _) = try vm.createRealm()
        try vm.setGlobal("theirs", try vm.withRealm(realm) {
            try vm.evaluate("({ step: 3, total: 0, other: null, add(k) { return this.total += k; }, next(k) { return this.add(k) + 1; } })")
        })
        #expect(vm.readString(try vm.evaluate("[work(theirs, 50), work(theirs, 2), theirs.total].join()")) == "170,171,170")
        try vm.withRealm(realm) { [work = try vm.evaluate("work"), ours = try vm.evaluate("new Counter(2)")] in
            try vm.setGlobal("work", work)
            try vm.setGlobal("ours", ours)
            #expect(vm.readString(try vm.evaluate("[work(ours, 50), ours.total].join()")) == "338,338")
        }
        for _ in 0..<3 { #expect(vm.readString(try vm.evaluate(test)) == expected) }
    }

    @Test("a fuel limit ends a loop, and trees run again without it")
    func fuel() throws {
        let (vm, library) = try run(Self.counter)
        defer { withExtendedLifetime(library) {} }
        #expect(try vm.evaluate("work(new Counter(1), 100)").asNumber == 342)
        let steps = Self.statistics(vm).steps
        vm.setFuelBudget(10_000)
        #expect(throws: (any Error).self) { _ = try vm.evaluate("work(new Counter(1), 1e9)") }
        #expect(Self.statistics(vm).steps == steps)
        vm.setFuelBudget(nil)
        #expect(try vm.evaluate("work(new Counter(1), 100)").asNumber == 342)
        #expect(Self.statistics(vm).steps > steps)
    }

    @Test("a second thread that starts the debugger ends a tree")
    func debuggerStart() throws {
        let (vm, library) = try run(Self.counter)
        defer { withExtendedLifetime(library) {} }
        nonisolated(unsafe) let running = vm
        let thread = Thread {
            Thread.sleep(forTimeInterval: 0.02)
            running.requestDebuggerPauseAsync()
        }
        thread.start()
        // The general code runs the rest of the loop.
        #expect(try vm.evaluate("work(new Counter(1), 5e7)").asNumber == 175_000_000)
        let steps = Self.statistics(vm).steps
        #expect(steps > 0 && steps < 50_000_000, "\(steps)")
    }

    @Test("stack traces of functions in trees", arguments: [false, true])
    func stackTraces(testsExits: Bool) throws {
        let (vm, library) = try run("""
            function Thrower(at) { this.at = at; this.n = 0; }
            Thrower.prototype.work = function work(i) {
              this.n++;
              if (i === this.at) this.fail(i);
              return i;
            };
            Thrower.prototype.fail = function fail(i) {
              throw new TypeError('at ' + i);
            };
            function working(t, n) {
              let r = 0;
              for (let i = 0; i < n; i++)
                r += t.work(i);
              return r;
            }
            const example = new Thrower(1);
            """, testsExits: testsExits)
        defer { withExtendedLifetime(library) {} }
        // Only frames of the interpreter have lines.
        for _ in 0..<5 {
            let stack = vm.readString(try vm.evaluate("""
                working(new Thrower(-1), 30);
                { let s; try { working(new Thrower(7), 30); } catch (e) { s = e.stack.split('\\n').slice(0, 4).join().replace(/:\\d+:\\d+/g, ''); } s; }
                """))
            #expect(stack == "TypeError: at 7,    at fail (trees.js),    at work (trees.js),    at working (trees.js)")
        }
        #expect(Self.statistics(vm).steps > 100)
    }
}
