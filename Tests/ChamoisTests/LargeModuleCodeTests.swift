import CChamoisABI
@testable import Chamois
@testable import ChamoisAOT
@testable import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

// Property reads and writes, globals, calls, and exceptions with values of all kinds, in functions that have no loop and
// more than 60 words, and in a long loop. In a module with more than 32 functions, AOT code uses short versions for them
// (`LLP 0004#code-size-of-large-modules`). The program prints a hash for each result of a long list.
private let largeModuleScript = #"""
    "use strict";
    var out = [];
    // Prints the items of a list, or a short hash of each item when the text is long.
    function hash(s) { var h = 0x811c9dc5; for (var i = 0; i < s.length; i++) h = Math.imul(h ^ s.charCodeAt(i), 16777619); return (h >>> 0).toString(36).slice(-4); }
    function show(name, list) { var items = [].concat(list).map(String), s = items.join(" "); out.push(name + ": " + (s.length < 200 ? s : items.map(hash).join(" "))); }
    // The text of a value of any type
    function text(v) {
      if (v === null) return "null";
      switch (typeof v) {
        case "number": return Object.is(v, -0) ? "-0" : String(v);
        case "string": return v.length > 12 ? "'" + v.slice(0, 5) + "~" + v.length : "'" + v;
        case "bigint": return v + "n";
        case "function": return "f " + v.name;
        case "object": return Array.isArray(v) ? "[" + v.length + "]" : "{" + Object.keys(v).slice(0, 5) + "}";
        default: return String(v);
      }
    }
    function attempt(f, a, b) { try { return f(a, b); } catch (e) { return e instanceof Error ? e.name : "thrown " + text(e); } }
    function each(list, f) { var r = []; for (var i = 0; i < list.length; i++) r.push(f(list[i], i)); return r; }
    var symbol = Symbol("sym"), garbage = [];
    function litter(n) { for (var i = 0; i < n; i++) garbage[i & 63] = { i: i, s: "g" + i, d: i + 0.5 }; return n; }

    // Values of all types, also numbers that need a box
    var values = [0, -0, 1, -1, 268435455, 268435456, -268435457, 536870912, 2147483648, 1.5, -2.25, NaN, Infinity, 1e300, 5e-324, "", "s", "a longer string that has its own cell", "\u00e9\ud83d\ude00", true, false, null, undefined, 10n, -12345678901234567890n, symbol];
    function freshValue(i) { return i % 5 === 0 ? { n: i } : i % 5 === 1 ? [i, i] : i % 5 === 2 ? function named() { return i; } : i % 5 === 3 ? "text " + i : i + 0.25; }

    // Reads. A function has no loop and more than 60 words, so its reads use the short version.
    class Base { constructor(a) { this.a = a; this.b = a; } get g() { return this.a; } m() { return 1; } get grow() { return litter(40) + this.b; } static get g() { return "static g"; } }
    Base.prototype.c = "proto c";
    class Child extends Base { constructor(a) { super(a); this.z = -0; } get g() { return "child " + super.g; } get bad() { throw new RangeError("bad"); } }
    function many(n, v) { var o = {}; for (var i = 0; i < n; i++) o["k" + i] = i; o.a = v; o.b = v; o.c = v; o.g = v; return o; }
    function withDeletes(v) { var o = many(40, v); for (var i = 0; i < 38; i++) delete o["k" + i]; return o; }
    function ownKeys(f) { f.a = "fa"; f.b = 2.5; f.c = f; return f; }
    function kinds(v) {
      return [{ a: v, b: 1, c: 2, g: 3 }, { b: v, a: 2 }, { c: 1, b: 2, a: v }, { x: 1 }, many(3, v), many(30, v), withDeletes(v), new Base(v), new Child(v), Object.create(new Base(v)),
        Object.create(null), Object.create({ a: v, g: v }), Object.freeze({ a: v, b: v }), { get a() { return v; }, get g() { return this.b; }, b: v }, { set a(x) {}, b: v }, { __proto__: { get a() { litter(30); return v; } }, c: v },
        [v, v], Object.assign([1, 2, 3], { a: v, g: v }), new Uint8Array(3), "text", "\u00e9", 5, 1.5, true, symbol, 7n, ownKeys(function (p, q) {}), ownKeys(() => 1), Base, Child, Math, new Map([[1, 2]]), new Date(0),
        /x/g, new Error("e"), (function () { return arguments; })(1, 2), new Proxy({ a: v, b: 1 }, {}), new Proxy({}, { get: function (t, k) { return "trap " + String(k); } }), new ArrayBuffer(8), new String("abc"), Promise.resolve(1)];
    }
    function read1(o) { return text(o.a) + "," + text(o.b) + "," + text(o.c) + "," + text(o.g) + "," + text(o.length) + "," + text(o.name) + "," + text(o.size); }
    function read2(o) { var a = o.a, b = o.b, c = o.c; o = o.g; return text(a) + "/" + text(b) + "/" + text(c) + "/" + text(o) + "/" + text(a === undefined ? "none" : a) + "/" + (b === c) + "/" + (a === b); }
    function read3(o) { var r = text(o.m) + ";" + text(o.constructor === undefined) + ";" + text(o.toString === Object.prototype.toString) + ";" + text(o.missing); return r + ";" + text(o.byteLength) + ";" + text(o.lastIndex) + ";" + text(o.message); }
    function read4(o) { var kept = text(o.b), more = [kept, 1.5, o]; var g = o.grow; return kept + "|" + text(g) + "|" + more[1] + "|" + (more[2] === o) + "|" + text(o.bad === undefined ? o.z : "bad") + "|" + kept.length; }
    function read5(o) { var before = o.x, r; try { r = o.y.z + o.a.b; } catch (e) { r = e.name + text(before) + text(o === null || o === undefined ? 0 : o.w); } return r + "," + text(before) + "," + text(r.length) + "," + text(typeof before); }
    var allKinds = kinds("v").concat(kinds(1.5), kinds(3), kinds(null));
    [read1, read2, read3, read4].forEach(function (f, n) {
      show("read" + (n + 1), each(allKinds, function (o) { return attempt(f, o); }));
      show("read" + (n + 1) + " again", each(kinds(true), function (o) { attempt(f, o); attempt(f, o); return attempt(f, o); }));
    });
    show("read5", each([{ x: 1, y: { z: 2 }, a: { b: 3 } }, { x: 1.5, y: null, w: "w" }, { x: "s", y: { z: 1 }, w: -0 }, null, undefined, 5, { x: {}, y: 1, a: 1 }], function (o) { return attempt(read5, o); }));
    // Values of all types in slots of the object, in the overflow array, and in the prototype
    function slots(v) { return [{ a: v, b: 1, c: v, g: 1 }, many(12, v), Object.create({ a: v, b: v, c: v, g: v }), new Base(v)]; }
    show("slots", each(values, function (v) { return each(slots(v), function (o) { return attempt(read1, o) + attempt(read2, o); }); }));

    // Writes to objects of all kinds
    function write1(o, v) { o.a = v; o.b = 1; o.c = null; o.g = v; o.d = true; o.e = "e"; o.f = v; return text(o.a) + "," + text(o.b) + "," + text(o.c) + "," + text(o.g) + "," + text(o.d) + "," + text(o.f); }
    function write2(o, v) { var old = o.b; o.b = v; o.b = o.a; o.a = v; o.a = v; v = old; o.c = v; return text(o.a) + "/" + text(o.b) + "/" + text(o.c) + "/" + text(old) + "/" + text(v === old); }
    function write3(o, v) { var r = 0, last = -1; try { o.a = v; r = 1; last = 0.5; o.length = 1; r = 2; last = "t"; o.x = v; r = 3; o.name = v; r = 4; o.z = v; r = 5; } catch (e) { last = e.name + text(last); } return r + ":" + last + ":" + text(v) + ":" + text(o.a); }
    function writable() {
      return kinds(1).concat([Object.seal({ a: 1, b: 2.5 }), Object.preventExtensions({ a: 1.5 }), Object.defineProperty({ b: 0.5 }, "a", { value: 9 }), { __proto__: Object.freeze({ a: 1 }) }, { __proto__: { set a(x) { this.set = x; litter(20); } } },
        { set a(x) { throw x; } }, new Proxy({}, { set: function (t, k, x) { t["_" + k] = x; return k !== "c"; } }), null, undefined]);
    }
    [write1, write2, write3].forEach(function (f, n) {
      show("write" + (n + 1), each([5, 0.5, "w", null], function (v) { return each(writable(), function (o) { return attempt(f, o, v); }); }));
      show("write" + (n + 1) + " values", each(values, function (v) { return each([{ a: 1, b: 2, c: 3, g: 4 }, { a: 0.5, b: 1.5, c: -0, g: 1e9 }, { a: "x", b: {}, c: [], g: null }, many(9, 2.5), new Child(0.5)], function (o) { return attempt(f, o, v); }); }));
    });
    // A number box belongs to one slot, also after copies of the object
    function boxes(v) { var o = { a: 0.5, b: 1.5 }, p = { ...o }, q = Object.assign({}, o), r = [o.a, o.b]; o.a = v; p.b = v; q.a = 7; o.b = 8.5; r.push(o.a, o.b, p.a, p.b, q.a, q.b); o.a = 0.25; p.b = 3; return r.concat(o.a, o.b, p.a, p.b).map(text).join(); }
    show("boxes", each(values, boxes));
    // Old objects that point to new values
    var olds = []; for (var i = 0; i < 40; i++) olds.push(i % 2 ? { a: 1, b: 2, c: 3, g: 4 } : many(9, i)); litter(3000);
    function writeOld(o, v) { o.a = v; o.b = [v]; o.c = { v: v }; o.g = "new " + text(v); litter(50); return text(o.a) + text(o.b[0]) + text(o.c.v) + o.g; }
    show("old", each(olds, function (o, i) { return attempt(writeOld, o, freshValue(i)); }));
    litter(3000);
    show("old later", each(olds, function (o, i) { return text(o.a) + text(o.b.length) + text(o.c.v) + o.g; }));
    // Normal objects first, then objects of the same shape that need more work at the same place
    function writeSame(o, v) { o.a = v; o.b = v; o.c = v; var r = text(o.a) + text(o.b) + text(o.c); return r + text(r.length) + text(o.a === o.b) + text(o.b === o.c) + text(o.a === v) + text(typeof o.a) + text(typeof o.c); }
    function readSame(o) { return text(o.a) + "," + text(o.b) + "," + text(o.c) + "," + text(o.d) + "," + text(o.a === o.b) + "," + text(typeof o.a) + "," + text(o.c === undefined) + "," + text(o.b === null); }
    function same(i) { return { a: i, b: "b" + i, c: null }; }
    var holder = same(0), under = Object.create(holder), sameOld = [];
    for (var i = 0; i < 40; i++) sameOld.push(same(i)); litter(3000);
    show("same shape", each([0, 1, 2, 3, 4, 5, 6, 7], function (n) { return writeSame(same(n), n) + readSame(under) + readSame(Object.create(under)); }));
    show("same shape, prototype", each([1, "s", null, 2.5, true, {}], function (v) { return writeSame(holder, v) + readSame(under) + readSame(Object.create(under)) + writeSame(same(1), v) + readSame(under); }));
    function callSame(o, x) { return text(o.a(x)) + "," + text(o.b(x, 1)) + "," + text(o.c()) + "," + text(typeof o.a) + "," + text(o.a === o.b) + "," + text(x) + "," + text(o.a.length) + "," + text(o.a(o.b(x))); }
    function callOften(o) { var r = ""; for (var i = 0; i < 20; i++) r = o.a(i) + "," + o.b(i, i) + "," + o.c(); return r; }
    show("same shape, methods of a prototype", each([(x) => x, Math.abs, function (x, y) { return arguments.length; }, function () { return this === under; }, 5, function (x) { return x + 1; }, (x) => x * 2], function (f) { writeSame(holder, f); return attempt(callSame, under, 3) + attempt(callSame, under, 4) + attempt(callOften, under) + attempt(callOften, Object.create(under)); }));
    show("same shape, fixed objects", each([Object.freeze, Object.seal, Object.preventExtensions, Object.freeze], function (f) { var o = f(same(1)); return attempt(writeSame, o, 2) + readSame(o) + attempt(writeSame, o, "s") + readSame(o); }));
    sameOld.forEach(function (o, i) { writeSame(o, freshValue(i)); if (i % 8 === 0) litter(500); }); litter(3000);
    show("same shape, old objects", each(sameOld, function (o, i) { return readSame(o) + text(typeof o.a === "object" ? (o.a.n || o.b[1]) : i); }));
    // Writes to prototypes change what other places read
    var protoA = { a: "first", b: 1 }, heir = Object.create(protoA);
    function readHeir() { return text(heir.a) + text(heir.b) + text(heir.c) + text(heir.toString === protoA.toString) + text(heir.d) + text(heir.e) + text(heir.f); }
    function writeProto(v) { protoA.a = v; protoA.b = v; if (v === 3) protoA.c = "late"; protoA.d = v; return readHeir() + text(protoA.a) + text(protoA.b) + text(protoA.c); }
    show("prototypes", each([1, 2, 3, "s", 1.5, null, 3, 4], function (v) { return writeProto(v) + readHeir(); }));

    // Globals
    var counter = 0, ratio = 0.5, label = "label", later;
    let lexical = 1, box = { v: 1 };
    const fixed = "fixed";
    function globals1() { return text(counter) + text(ratio) + text(label) + text(later) + text(lexical) + text(box.v) + text(fixed) + text(typeof Math) + text(Array.isArray([])) + text(Object === globalThis.Object) + text(isNaN(NaN)); }
    function globals2(v) { counter = v; ratio = v; later = v; lexical = v; box = { v: v }; label = counter; counter = 1; return globals1() + text(counter) + text(ratio) + text(later) + text(lexical) + text(box.v) + text(label); }
    function globals3() { return text(typeof notThere) + text(typeof added === "undefined" ? "no" : added) + text(attempt(function () { return notThere; })) + text(attempt(function () { return early; })) + text(Math.max(1, 2)) + text(String(parseInt("12px", 10))) + text(undefined) + text(NaN) + text(Infinity); }
    let phase = 0;
    show("globals", [globals1()].concat(each(values, globals2), globals1()));
    show("globals later", each([0, 1, 2, 3, 4, 5, 6], function (n) {
      var r = globals3() + globals3();
      if (n === 1) globalThis.added = 1;
      if (n === 2) Object.defineProperty(globalThis, "added", { get: function () { litter(20); return "getter " + ++counter; }, configurable: true });
      if (n === 3) delete globalThis.added;
      if (n === 4) globalThis.added = 2.5;
      if (n === 5) { delete globalThis.added; globalThis.parseInt = function (s) { return s + "!"; }; }
      return r;
    }));
    let early = "early";
    show("globals at the end", globals3() + globals1());
    for (var i = 0; i < 40; i++) globalThis["extra" + i] = i;
    show("more globals", globals3() + globals1() + text(extra39));

    // Calls of functions that change
    var callee = function (a, b) { return "one " + text(a) + text(b); };
    function call1(a, b) { var x = callee(a, b), y = callee(b), z = callee(), kept = 0.5; var w = callee(a, b, x, y, z); return text(x) + "," + text(y) + "," + text(z) + "," + text(w) + "," + kept + "," + text(a) + "," + text(b); }
    function call2(o, a) { var x = o.run(a), y = o.run(a, 1.5), z; try { z = o.run(); } catch (e) { z = "caught " + text(e.name) + text(x); } return text(x) + "/" + text(y) + "/" + text(z) + "/" + text(a) + "/" + text(o.run === undefined) + "/" + text(o.n); }
    function call3(f, a) { var r = f(a), s = f.call(null, a), t = f.apply(undefined, [a, 1]), u = typeof f, v = f.length; return text(r) + ";" + text(s) + ";" + text(t) + ";" + text(u) + ";" + text(v) + ";" + text(new Array(a).length) + ";" + text(a); }
    var callees = [callee, Math.max, function () { return this === undefined; }, (a) => a, String, callee.bind(null, "bound"), new Proxy(callee, {}), function (...r) { litter(60); return r.length; }, function () { return arguments.length; },
      Base, { not: "callable" }, undefined, null, 5, function () { throw "thrown"; }, function () { throw new RangeError("r"); }, function inner(n) { return n > 0 ? inner(n - 1) : "done"; }, function endless(n) { return endless(n) + 1; }, function* () { yield 1; }, async function () { return 1; }];
    show("calls", each(callees.concat(callees), function (f, i) { callee = f; return attempt(call1, 3, 1.5) + attempt(call1, "s", null) + attempt(call3, f, 2); }));
    class Runner { constructor(n) { this.n = n; } run(a, b) { return [this.n, a, b].map(text).join(""); } }
    class Loud extends Runner { run(a) { return super.run(a).toUpperCase(); } }
    var runners = [new Runner(1), new Runner("n"), new Loud(2.5), { run: (a) => a, n: 1 }, { run: Math.sqrt }, { n: 0, get run() { litter(20); return function (a) { return this.n + a; }; } }, Object.create(new Runner(null)), {}, { run: 5 }, null, new Proxy(new Runner(3), {}),
      { run: function (a) { if (a === undefined) throw new RangeError("none"); return a; } }, many(20, 1), Object.assign([], { run: function () { return this.length; } }), Object.assign(function () {}, { run: function () { return this.name; } })];
    show("methods", each(runners.concat(runners), function (o) { return attempt(call2, o, 4) + attempt(call2, o, "t"); }));

    // Exceptions leave several functions, and the variables of the function that catches them are the same
    function thrower(kind, v) { var before = [kind, v]; if (kind === 1) throw v; if (kind === 2) return v.a.b.c; if (kind === 3) return notThere; if (kind === 4) return v(); if (kind === 5) return new v(); if (kind === 6) Object.freeze(before).push(1); if (kind === 7) return null[v]; return before.length; }
    function through(kind, v) { var a = kind + 0.5, b = thrower(kind, v), c = thrower(0, v); return text(a) + text(b) + text(c) + text(kind) + text(v) + text(a + b) + text(b === c) + text(a === b) + text(typeof c); }
    function guard(kind, v) { var x = 1.5, y = "y", z = { k: kind }, r = "none"; try { x = 2.5; r = through(kind, v); y = "after"; } catch (e) { r = e instanceof Error ? e.name : text(e); y = y + text(x); } finally { z.k = z.k + 1; x = x + 1; } return r + text(x) + text(y) + text(z.k) + text(kind) + text(v); }
    show("exceptions", each(values, function (v, i) { return guard(i % 9, v) + " " + guard((i + 4) % 9, v); }));
    function deep(n) { var a = { n: n }, b = n + 0.5, c = "c" + n; var r = n === 0 ? thrower(1, "bottom") : deep(n - 1); return text(a.n) + text(b) + text(c) + text(r) + text(a) + text(b === n) + text(c.length); }
    show("deep", attempt(deep, 200));
    // Small functions and loops, which keep the complete versions
    function small(o) { return o.a; }
    function put(o, v) { o.a = v; return o; }
    function loop(o, n) { var t = 0; for (var i = 0; i < n; i++) { o.a = i; o.b = o.a + 0.5; t += o.a + o.b + counter + small(o); put(o, t); if (o.a !== t) return "wrong"; } return text(t) + text(o.a) + text(o.b); }
    show("small and loops", each(kinds(1.5), function (o) { return attempt(small, o) + attempt(loop, o, 30); }));
    // A loop with a long body also has the short versions
    function longLoop(list, v) {
      var r = [], previous = null, total = 0.5, n = 0;
      for (var i = 0; i < list.length; i++) {
        var o = list[i], s = "", kept = i + 0.5, box = [i];
        try {
          s += text(o.a) + text(o.b) + text(o.c) + text(o.length); counter = i; s += text(counter) + text(ratio) + text(label);
          o.a = v; o.b = previous; o.c = kept; s += text(o.a) + text(o.b) + text(o.c) + text(o.a === v); o.d = box; o.e = null; o.f = i;
          if (i % 3 === 0) { s += text(callee(o, i)) + text(Math.max(i, 3)); o.g = s; } else if (i % 7 === 0) { litter(20); s += text(o.d[0]); continue; }
          n++; s += text(o.g) + text(o.d === box) + text(o.f + n) + text(typeof o.e) + text(isNaN(o.f)); total += o.f + o.d[0]; label = "l" + i;
        } catch (e) { s += (e instanceof Error ? e.name : text(e)) + text(kept) + text(o) + text(n) + text(box[0]); n--; } finally { r.push(s); previous = s.length % 2 ? s : s.length; }
      }
      return r.concat(text(total) + text(n) + text(previous));
    }
    callee = function (o, i) { return i % 2 ? o.a : i; };
    [1, 0.5, "v", null, undefined, symbol].forEach(function (v) { show("long loop", longLoop(kinds(v).concat(writable(), sameOld), v)); });
    show("end", garbage.length + text(garbage[5]));
    out.join("\n");
    """#

private let largeModuleExpected = #"""
    read1: 84qs ym4a xbf5 1dgz tb2n tb2n tb2n jtxo jtdq jtxo 1dgz 68mx ppll 685y ieqw epfx huj9 hu9s 3gtu y6j7 2ang 1dgz 1dgz 1dgz 1dgz 1dgz cyp1 sf7v xtwe eiun 1dgz jvws 1dgz 1dgz f9ug huj9 miin kccg 1dgz 3gtu 1dgz 1bht g8jj i41s 1dgz wuqb wuqb wuqb bkcf l31w bkcf 1dgz kzir 0kar yh0l ajxh 428n huj9 0ytu 3gtu y6j7 2ang 1dgz 1dgz 1dgz 1dgz 1dgz cyp1 sf7v xtwe eiun 1dgz jvws 1dgz 1dgz f9ug huj9 eaye kccg 1dgz 3gtu 1dgz z1zm u2qg eqqv 1dgz ovw3 ovw3 ovw3 ftrc szzz ftrc 1dgz 4ur7 zcmr evt2 02bq p733 huj9 qilu 3gtu y6j7 2ang 1dgz 1dgz 1dgz 1dgz 1dgz cyp1 sf7v xtwe eiun 1dgz jvws 1dgz 1dgz f9ug huj9 a8z9 kccg 1dgz 3gtu 1dgz 9i7s 6a5u bpol 1dgz 1g5j 1g5j 1g5j lw2o rba9 lw2o 1dgz kgz5 2d9d parq 5v6c 00vh huj9 styg 3gtu y6j7 2ang 1dgz 1dgz 1dgz 1dgz 1dgz cyp1 sf7v xtwe eiun 1dgz jvws 1dgz 1dgz f9ug huj9 yjcz kccg 1dgz 3gtu 1dgz
    read1 again: 9jcd ttjb q9u4 1dgz pyt7 pyt7 pyt7 9j4z czgy 9j4z 1dgz 4xhz iszb y4kd avgp e74r huj9 5pja 3gtu y6j7 2ang 1dgz 1dgz 1dgz 1dgz 1dgz cyp1 sf7v xtwe eiun 1dgz jvws 1dgz 1dgz f9ug huj9 4b1e kccg 1dgz 3gtu 1dgz
    read2: qte5 wplq nqoy c9t2 ybui ybui ybui o56e 6hhg o56e c9t2 g0gl daw5 58h0 7lj1 tspe c9t2 g0gl c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 0s0a 0s0a u434 u434 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 uy5w 9khz c9t2 c9t2 c9t2 dij7 ntrl 18ae c9t2 k3u7 k3u7 k3u7 zjnm ck1d zjnm c9t2 o5wy wmvy 2keg dmg2 o07h c9t2 o5wy c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 0s0a 0s0a u434 u434 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 t5m0 9khz c9t2 c9t2 c9t2 blaj 7k2m m0n6 c9t2 ddic ddic ddic 4s9e l6nt 4s9e c9t2 4bx7 ca9f whcg k6mt n82u c9t2 4bx7 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 0s0a 0s0a u434 u434 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 jb5g 9khz c9t2 c9t2 c9t2 gp25 7ml2 x1x2 c9t2 qqpq qqpq qqpq z36a ekmp z36a c9t2 29ax gift bktc ip0h r9wa c9t2 29ax c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 0s0a 0s0a u434 u434 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 7lro 9khz c9t2 c9t2 c9t2
    read2 again: icqv b14f dz98 c9t2 3bcn 3bcn 3bcn tk9q 4d0t tk9q c9t2 mfn8 9oww vvqw jb34 mplp c9t2 mfn8 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 0s0a 0s0a u434 u434 c9t2 c9t2 c9t2 c9t2 c9t2 c9t2 m3dm 9khz c9t2 c9t2 c9t2
    read3: y2hk y2hk y2hk y2hk y2hk y2hk y2hk m4en m4en m4en nmo4 y2hk y2hk y2hk y2hk y2hk 59v7 59v7 e4be 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 y2hk y2hk 59v7 ts7j ms21 y2hk y2hk m7mm 86ks 59v7 y2hk y2hk y2hk y2hk y2hk y2hk y2hk y2hk m4en m4en m4en nmo4 y2hk y2hk y2hk y2hk y2hk 59v7 59v7 e4be 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 y2hk y2hk 59v7 ts7j ms21 y2hk y2hk m7mm 86ks 59v7 y2hk y2hk y2hk y2hk y2hk y2hk y2hk y2hk m4en m4en m4en nmo4 y2hk y2hk y2hk y2hk y2hk 59v7 59v7 e4be 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 y2hk y2hk 59v7 ts7j ms21 y2hk y2hk m7mm 86ks 59v7 y2hk y2hk y2hk y2hk y2hk y2hk y2hk y2hk m4en m4en m4en nmo4 y2hk y2hk y2hk y2hk y2hk 59v7 59v7 e4be 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 y2hk y2hk 59v7 ts7j ms21 y2hk y2hk m7mm 86ks 59v7 y2hk
    read3 again: y2hk y2hk y2hk y2hk y2hk y2hk y2hk m4en m4en m4en nmo4 y2hk y2hk y2hk y2hk y2hk 59v7 59v7 e4be 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 59v7 y2hk y2hk 59v7 ts7j ms21 y2hk y2hk m7mm 86ks 59v7 y2hk
    read4: m3m5 huds x6ru s7c4 huds huds huds se9r difo se9r s7c4 s7c4 huds huds huds s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 6l53 6l53 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 m3m5 pkv7 s7c4 s7c4 s7c4 m3m5 jiao x6ru s7c4 jiao jiao jiao k9qo difo k9qo s7c4 s7c4 jiao jiao jiao s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 6l53 6l53 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 m3m5 pkv7 s7c4 s7c4 s7c4 m3m5 1p1j x6ru s7c4 1p1j 1p1j 1p1j mexo difo mexo s7c4 s7c4 1p1j 1p1j 1p1j s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 6l53 6l53 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 m3m5 pkv7 s7c4 s7c4 s7c4 m3m5 w5ty x6ru s7c4 w5ty w5ty w5ty tkgm difo tkgm s7c4 s7c4 w5ty w5ty w5ty s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 6l53 6l53 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 m3m5 pkv7 s7c4 s7c4 s7c4
    read4 again: m3m5 sjtt x6ru s7c4 sjtt sjtt sjtt 7yqm difo 7yqm s7c4 s7c4 sjtt sjtt sjtt s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 6l53 6l53 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 s7c4 m3m5 pkv7 s7c4 s7c4 s7c4
    read5: 5,1,undefined,'number TypeError1.5'w,1.5,14,'number TypeError's-0,'s,13,'string TypeError TypeError TypeErrorundefinedundefined,undefined,27,'undefined NaN,{},undefined,'object
    slots: 5qtc 55k2 5u6i bgy8 47os 0gqk n8zq 8o0c 9rci s8ek 3frw 5feb qtk4 qzr4 zheo btzw etzs 3gjs wyuu bst0 9u0c 284u ksbo v3t0 y2ki aajo
    write1: bcex lbkv y6yi hhv5
    write1 values: szvd kb85 570p du55 jje1 bz9d 6ipx bt9d q5sl s0s9 y1s9 mc1l txzl dsix 9l6h rqo9 ca6x j8qx rzml 81wh 0kzl 5t31 rda1 rn7d 6b2t mgoh
    write2: snk3 1phh pq15 b3ua
    write2 values: jky2 uae5 jwr9 xsyq 4q3k wdi5 d1ap z32t pqu9 qjn8 c9ys m1uv s4yg knv8 dhcs vpj3 2hw6 4ild 2udd ygt8 wa0h ib6t oupu ki9j fzxr lby8
    write3: 9fjj y9id u3h2 0cei
    write3 values: o1ae 65do bzui p73y j7me 8wjq xziw w746 hmjw sbha i5me 2cwm 5kgm uvyi i85m z4qi weq6 ycwa o2og fz3a y3li mniw ri56 e5ma r8c0 bkqm
    boxes: o9n7 wfv9 p8t7 br9n poir 0cvr 3r1t mbjb 9fgl 7yc3 7ht7 je37 5t97 ro03 cmv7 7anv 1suj 74wr zs1p gwv7 jtsf 53u5 pvf7 rgar 3bq9 rx9z
    old: uv6f sv5j 9b7j 68vb 4lr3 uv6f sv5j 9b7j 5kgr x6bn uv6f sv5j 9b7j tbcr nt8f uv6f sv5j 9b7j 48ub vk4n uv6f sv5j 9b7j nevf d6kr uv6f sv5j 9b7j 3svv juaj uv6f sv5j 9b7j kpdb 97iz uv6f sv5j 9b7j d8k7 2vl7
    old later: 4pws z1bc izpz 4kf3 wubv 4pws z1bc izpz bufu qg6c 4pws z1bc izpz z2ng 5gyw 4pws z1bc izpz veqz b3nl 4pws z1bc izpz j111 6jw1 4pws z1bc izpz rohy 6vmw 4pws z1bc izpz pb8q 7ma2 4pws z1bc izpz laqh dzr3
    same shape: 7vq8 k9dn izoi uvx1 owng n74n fsry 5t3l
    same shape, prototype: w360 bsmt qqeh q9ro 47c6 5atp
    same shape, methods of a prototype: 9oxl 92e3 vt8u u0yx w4px u8f3 1096
    same shape, fixed objects: 4k2v k8am k8am 4k2v
    same shape, old objects: uag5 swuu tvch oqj5 k0ko zzw6 rpxr sofe hrrl fnhs in7a ya05 s1by ly4p vshc gno5 125c q1st 9uvp so70 k0y5 yaye s6wp j8bp gwqk m0ha x41b qzzm 32ix zne0 j9ac fnv7 gao4 sod1 n8nk kg7f doc2 hhl7 aha9 pt5g
    prototypes: p29r rgq7 1f7c bkq8 y8fs o2n8 1f7c jve8
    globals: 4ywa f5ss 9rcs c9ai so3k 1rh4 0kyu 4q3c ee6u q124 7rls cf1k rxhi 3i7g dmws ybx8 9u62 wg74 o1ai f7uw 0zgc h8di cmpc zqj8 c09u ovc8 8ip0 mcuv
    globals later: tl9h tl9h pgxf bi95 tl9h mc9z kj9t
    globals at the end: 'undefined'no'Refer~14'early2'12px!undefinedNaNInfinity5Symbol(sym)Symbol(sym)Symbol(sym)Symbol(sym)Symbol(sym)'fixed'objecttruetruetrue
    more globals: 'undefined'no'Refer~14'early2'12px!undefinedNaNInfinity5Symbol(sym)Symbol(sym)Symbol(sym)Symbol(sym)Symbol(sym)'fixed'objecttruetruetrue39
    calls: ei7y oyay jqvr h1kq 5con j5ea ei7y un1g un1g hag9 hag9 hag9 hag9 hag9 3hks 53os lf18 53os 4gfy 4gfy ei7y oyay jqvr h1kq 5con j5ea ei7y un1g un1g hag9 hag9 hag9 hag9 hag9 3hks 53os lf18 53os 4gfy 4gfy
    methods: pivs n4uj tqg6 4936 7gww wwac 75d3 dlbp dlbp dlbp 4xv8 xw7s dlbp 9bhm 45vg pivs n4uj tqg6 4936 7gww wwac 75d3 dlbp dlbp dlbp 4xv8 xw7s dlbp 9bhm 45vg
    exceptions: n99s 9c3a wjb1 3c22 5yt7 mgep lvjo crq1 3m7n 0m7a ddj3 zwod dita r5bd iu9o cows 7urz ylj1 v4wl sdwj cz7l dm82 rc3t snkb mnza calz
    deep: thrown 'bottom
    small and loops: ps8t zgs9 ps8t j253 ps8t ps8t ps8t ps8t ps8t ps8t j253 ps8t hw2d hw2d d3ik hw2d j253 ps8t j253 jszn jszn jszn jszn jszn jszn jszn jc58 jc58 2kvs 2kvs 2kvs j253 j253 j253 j253 j253 ps8t mzti j253 j253 j253
    long loop: uvjs z04b ttge wf9d kyhm 5qnq vhfc 5kws vyj7 6iwh qrzu le17 csfq 2bl3 q89y 4kyj hqmz hakg bbyj 3to5 req5 tf1z 0szu xag6 a8xu 6f09 cjcd 5h4v 7lwa g2xn u1f0 rsf0 qtn0 e53s vgp8 5sfc k8hz tce9 s584 qodg x1bl kfn5 33gd twgv bc76 pqja a7s0 8yu4 9co2 i85y 5abx uor2 u5p7 hztl azn6 9rv1 2clc bknl 43l7 0lzu bj20 oitz w5cp agxo c2x4 1ouo 1mw4 uzhb ycwb nul6 a5et my8d opun slp3 i90w 3r0e ja3w nuwk zji3 ku39 fnmq t4mw a7n0 hnoy wvn7 tj9m 42w6 yers at8l x8a7 c7l5 148k 99ay 3boy u1qz 9fk0 b94w uhll 1sex b3ep 92w3 cg7q 0yjp n4ys uqa1 w17o 6hon avdt 114f 2cu3 iaxl qt8g 8aok hj9y 1bct 84o6 e4sl 5l9v u60m jyfm el2x 3m3h q5vf g0xi k3q6 sdqv d9nr zsio vamj sngy f3c2 765e
    long loop: b860 bhx0 6kpl 7viw 1ldm q7g5 pvec 80qq wj8o e5pj tmpe 8bn1 h6mu u8zr d77c mfcj kj02 le7k lbfm 3to5 req5 tf1z 0szu xag6 a8xu 6f09 30rj mavy 2qwa 26ip 7yeb y670 a4jk ioy4 b99s eze2 rkii tce9 tzqi eipb a3da rwvx i03v c7m4 pzz2 s4nk ddwx e2b8 c3wv rgom zq4q w95y llit hztl azn6 9rv1 2clc oa9i ez25 4i7m bj20 oitz w5cp agxo c2x4 1ouo 1mw4 d77p kkp3 793i 6oad 008h tsv0 hud7 9tlw kr9j vm2g yhlr zji3 ioxj puiy y5g6 a7n0 hnoy wvn7 tj9m 42w6 7asu at8l x8a7 c7l5 udsq 0d3f zztd g6kg mitp 9eq7 j4wh ex4r 6b8q u74s jeny qrqd 9yfi oxt7 5rok c9zr yyy0 tkjg 5k3k wmgg vih6 4v78 9pjm r3ou wpvp c1vj exm6 1p8b xez7 l8cr dah0 2c51 ekq8 znjx mknp t2li 92ug 1r4t ni7k vzqo kqe8
    long loop: bmtz 9f9f 6vvj g3xj vabg k9a1 0eb5 ewuf 9t6j 40t6 ku5y 9se3 u4oc o0yp 2oh0 39kh mhxh ptl8 4vty 3to5 req5 tf1z 0szu xag6 a8xu 6f09 y60z s2gw 5ih5 g3qt 461d effk qtjw 9392 kjva nqqs sfon tce9 81ew 9op2 dxje kg1l sg67 bljo him7 n9zo ufx4 lij2 mman 2und 0pzm ujk6 6uz7 hztl azn6 9rv1 2clc l6ej 872d wid5 bj20 oitz w5cp agxo c2x4 1ouo 1mw4 4mgp xgcv n6mm z05u zpwg 8ny5 e14l vz9a i0qo mlxe de3m zji3 euft 4jsu u4e3 a7n0 hnoy wvn7 tj9m 42w6 ewg0 at8l x8a7 c7l5 0w0k k73s dcse q2ef szp5 juhv qw5w zsju ngh9 zuyy qpbx hcqu ui8w mzfx hcvt grjc vkou fnsn unij motd lhs9 20nz rgg7 ndnt 2lec 5i9e qt81 pde7 s2x4 0c3k 6jqo agzn lt1m byms gbo2 de6l cub2 ez1b bawh pigg ye9d
    long loop: kdzm uogi uurz o4mx 7ik2 oash 5852 kw6m ifx3 neec vxzd whq7 fisk lmbt wqcw 1js1 opcy 1eaq 45si 3to5 req5 tf1z 0szu xag6 a8xu 6f09 wap7 7tb6 729r ymo8 m75y 9zfu qmws 8qje dx2i y6hi jp39 tce9 mwmk yqjn 4bd2 k9m5 bl3r 24rq irni tgtw 6b7u twhq edv1 pqo8 aioz jwga j93n hztl azn6 9rv1 2clc kfq4 lqcd ayfj bj20 oitz w5cp agxo c2x4 1ouo 1mw4 isdp yaz5 nf1d 39re 981y fenz 8zal 56ks j4df rclg 9tgj zji3 4bm5 5xow 79g6 a7n0 hnoy wvn7 tj9m 42w6 w1wo at8l x8a7 c7l5 pgqy w0sh 511k 6phs dmly yp9x o2uq kspm luqc kn71 nxrv un24 0u4e faxn 67bz mvmi m5rd ovq5 87sn qb6r atk5 ziuo mzls f764 fn9u 5tbk q6ij tago j5ch 9pkm la7k czx5 f8y8 ivu5 aen8 f3mj 51op znsk h7oi 701m ick2
    long loop: s8w7 sux3 ehkm s9qa m1so k7tn ohwt gpfj dt32 binb fesc 1eek sjgc 82ep eao1 alz3 usw8 y2rk g0kg 3to5 req5 tf1z 0szu xag6 a8xu 6f09 taj2 yexp 3fbm cxrt 8266 b6rt hgu3 nb0v 8cxk lcl5 smhl tce9 uww7 3q1d c889 du5a 9lli 7p7m hq2c 1b0r pbzy iz8o ogge 6f4q ikj0 5r1x fzx3 hztl azn6 xt44 2clc 0w37 l4qc d5iv bj20 oitz w5cp agxo c2x4 1ouo 1mw4 oalm shgr j594 cr3v o7g5 xk3t tnav nd5h cvt5 hwue v4et zji3 j77s zimz 6hed a7n0 hnoy wvn7 tj9m sbet jo45 at8l x8a7 c7l5 kkk3 xb3j dugi 2wir 85fp 874a aq7k 5hbe lqyp zth5 vews 5xf0 mror wriz p3dy iyyp fh1m fkdk s7cz gg10 2ygd e0wq et9a ypjz u35q ls6v yc7d yqb5 8qc3 71y5 68kd 8pbp 3csd wnau bkot oe06 7fcm eh1c wrn7 4ac9 hizr
    long loop: ky9m 9ryt t79q adbu d5im q5cd se72 ho9o 3bft 1isa osba 2z2c na73 sszs ff9z qul4 f1zd nd7n 94op 9s8m i8vo 6fog kw2b 5em5 ldrr xbw2 tjun u2np 2a4r bkfl 5p2z 56vg 6otd xd6y ksbf qdit udmd 89gu l09i tph9 msb4 saxt de1v 8dnh xtg7 kh4y o0sm n27r 9znr 6tj6 r76v 6clv te07 hfpw 6m8x 1xyc qrpb i5iv o8ve ie72 ig5r bhlm 2umq 0gkx 276v y410 y42b uaul 5tfu sgvo 7u93 qerz 4ncc 3g7b 9jva tqiq i7u8 qj8n q2n0 n4xn 6ngu go0h rpsn hexv p3ag tzy7 ndev lm9q my6i a5u6 o4g2 wbiw 0noi gkkv iitl cvz9 lfir btd3 89tk ri7v iij9 nmw9 2qui 8q68 wq39 89i1 ld3x 9n8d dxwp 5ypo ugqg rq9q mrkb lsq6 0ytb uttf ap46 uzhh lcp6 1lsk tcd9 0l7b p5kl mqgz jwyi jgm2 g5mi at7i gmd9 x4ry x9ry zys7
    end: 64{i,s,d}
    """#

@Suite("AOT code of large modules")
struct LargeModuleCodeTests {
    @Test("operations with a short version match Node.js",
          arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(largeModuleScript, moduleName: "large.js")
        #expect(bytecode.functions.count > 32)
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
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "large.js")
                : try vm.loadModule(bytecode, sourceURL: "large.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), largeModuleExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    /// The C code of the functions `long`, `short`, `loop`, and `longLoop` in a module with `count` other functions.
    private func code(otherFunctions count: Int) throws -> [String: Substring] {
        let use = "o.a = o.b; o.c = o.a; o.d = Math.PI; o.e = o.c; o.f = o.g; o.h = o.d; "
        let bytecode = try JSCompiler.compile("""
            function long(o) { \(use)\(use)\(use) return o; }
            function short(o) { \(use) return o; }
            function loop(o, n) { \(use)\(use)\(use) while (o.next !== null) { o = o.next; o.seen = Math.PI; } return o; }
            function longLoop(o, n) { while (o.next !== null) { o = o.next; \(String(repeating: use, count: 12)) } return o; }
            \((0..<count).map { "function other\($0)() { return \($0); }" }.joined(separator: "\n"))
            """, moduleName: "large.js")
        let source = try AOTEmitter.emitCModule(bytecode)
        var result: [String: Substring] = [:]
        for name in ["long", "short", "loop", "longLoop"] {
            let id = try #require(bytecode.functions.firstIndex { $0.name == name })
            let bodies = ["_fn_\(id)(", "_reg_\(id)("].compactMap { mark -> Substring? in
                source.ranges(of: mark).lazy.compactMap { range -> Substring? in
                    let line = source[source[..<range.lowerBound].lastIndex(of: "\n")!...].dropFirst()
                    guard line.hasPrefix("CH_AOT_FN"), let end = line.range(of: "\n}\n"), let brace = line.firstIndex(of: "{"),
                          !line[..<brace].contains(";") else { return nil }
                    return line[..<end.lowerBound]
                }.first
            }
            result[name] = bodies.max { $0.count < $1.count }
        }
        return result
    }

    @Test("large modules have the complete versions only in short loops and in small functions")
    func places() throws {
        let slim = ["ch_aot_get_prop_mega_slim(", "ch_aot_set_prop_slim(", "ch_aot_get_global_slim("]
        let full = ["ch_aot_get_prop_mega(", "ch_aot_set_prop(", "ch_aot_get_global("]
        let large = try code(otherFunctions: 40), small = try code(otherFunctions: 2)
        let long = try #require(large["long"]), short = try #require(large["short"]), loop = try #require(large["loop"])
        #expect(slim.allSatisfy { long.contains($0) } && !full.contains { long.contains($0) })
        #expect(!slim.contains { short.contains($0) } && full.allSatisfy { short.contains($0) })
        // The function with a loop has both.
        #expect(slim.allSatisfy { loop.contains($0) } && loop.contains(full[0]))
        let longLoop = try #require(large["longLoop"])
        #expect(slim.allSatisfy { longLoop.contains($0) } && !full.contains { longLoop.contains($0) })
        for name in ["long", "short", "loop", "longLoop"] {
            let body = try #require(small[name])
            #expect(!slim.contains { body.contains($0) }, "\(name)")
        }
    }

    // `ch_pack_nonnum_sv` depends on the order of the tags.
    @Test("each kind of value that is not a number has its SmallValue")
    func conversion() {
        let pointers: [(UInt64, UInt32)] = [
            (CH_PTAG_STRING, CH_STAG_STRING), (CH_PTAG_CLOSURE, CH_STAG_CLOSURE), (CH_PTAG_OBJECT, CH_STAG_OBJECT), (CH_PTAG_CELL, CH_STAG_CELL),
        ]
        for (tag, smallTag) in pointers {
            for offset: UInt32 in [0, 8, 16, 0x0001_2348, 0x7fff_fff8, 0x8000_0000, 0xffff_fff8] {
                #expect(ch_pack_nonnum_sv(tag | UInt64(offset)) == offset | smallTag)
            }
        }
        for id: UInt32 in [0, 1, 2, 12_345, 0x1fff_ffff] {
            #expect(ch_pack_nonnum_sv(CH_ETAG_HOST_CAP | UInt64(id)) == id << 3 | CH_STAG_HOST_CAP)
        }
        let constants: [(UInt64, UInt32)] = [
            (CH_ETAG_EMPTY, CH_SV_EMPTY), (CH_ETAG_UNDEFINED, CH_SV_UNDEFINED), (CH_ETAG_NULL, CH_SV_NULL), (CH_ETAG_FALSE, CH_SV_FALSE), (CH_ETAG_TRUE, CH_SV_TRUE),
        ]
        for (value, smallValue) in constants {
            #expect(ch_pack_nonnum_sv(value) == smallValue)
        }
    }

    // The end of the fuel leaves a function through the same exit as an exception, but no `catch` or `finally` block runs.
    @Test("the end of the fuel is not an exception", arguments: ["interpreter", "AOT"])
    func fuel(mode: String) throws {
        let bytecode = try JSCompiler.compile("""
            var log = "", turns = 0;
            function work(n) { var t = 0; for (var i = 0; i < n; i++) { t += i; turns++; } return t; }
            function spin(n) { try { log += "a"; work(n); while (n > 5) { turns++; } log += "b"; } catch (e) { log += "caught"; } finally { log += "f"; } return log; }
            function outer(n) { try { spin(n); log += "c"; } catch (e) { log += "caught"; } return log; }
            \((0..<40).map { "function other\($0)() { return \($0); }" }.joined(separator: "\n"))
            """, moduleName: "large.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM()
        let loaded = try vm.loadModule(bytecode, sourceURL: "large.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        #expect(vm.readString(try vm.evaluate("outer(5)")) == "abfc")
        vm.setFuelBudget(1_000_000)
        #expect(vm.readString(try vm.evaluate("outer(3)")) == "abfcabfc")
        vm.setFuelBudget(10_000)
        #expect(throws: (any Error).self) { _ = try vm.evaluate("outer(100)") }
        vm.setFuelBudget(nil)
        #expect(vm.readString(try vm.evaluate("log")) == "abfcabfca")
        let turns = try #require(try vm.evaluate("turns").asNumber)
        #expect(turns > 1_000 && turns <= 10_108)
    }
}
