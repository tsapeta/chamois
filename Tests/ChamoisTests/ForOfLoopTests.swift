import CChamoisABI
import Chamois
import ChamoisAOT
import ChamoisCompile
import Foundation
import Testing

// `for...of` loops (`LLP 0003#for-of-loops-in-the-interpreter`): 27 forms of loops, each with about 55
// iterables, so the kind of iterator at a site changes. Also iterables that change during the loop, changed
// parts of the iteration protocol before and during a loop, and large loops. The expected string comes from
// Node.js.
private let forOfLoopScript = #"""
    (function () {
    const out = [];
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : Array.isArray(v) ? "[" + Array.from({ length: v.length }, (_, i) => i in v ? str(v[i]) : "").join() + "]" : v !== null && typeof v === "object" ? "{" + Object.keys(v).map((k) => k + ":" + str(v[k])).join() + "}" : Object.is(v, -0) ? "-0" : typeof v === "function" ? "fn" : typeof v === "symbol" ? "symbol" : String(v);
    const t = (f) => { try { return str(f()); } catch (e) { return e && e.name || "thrown " + str(e); } };
    const section = (name, list) => { out.push(name + " " + list.map(t).join(" | ")); };
    const junk = (n) => { let s = ""; for (let i = 0; i < n; i++) { s = [i, { i }, "x" + i, i + 0.5].join() + s.length; } return s; };
    const seq = (n, f = (i) => i) => Array.from({ length: n }, (_, i) => f(i));
    function* gen(log, ...values) { try { for (const v of values) { log.push("y" + String(v)); yield v; } log.push("end"); return "result"; } finally { log.push("close"); } }
    const iterable = (log, n, opts = {}) => ({ [Symbol.iterator]() { let i = 0; log.push("open"); return { next() { log.push("next"); if (i === opts.throwAt) throw new RangeError("next"); return { done: i >= n, value: i++ }; }, return(...a) { log.push("return" + a.length); if (opts.throwOnReturn) throw new EvalError("return"); return opts.badReturn ? 1 : {}; } }; } });

    // Loops of many forms. Each one sees iterables of all kinds, so a site changes its fast path.
    const loops = {
      collect: (v) => { const r = []; for (const x of v) r.push(x); return r; },
      let: (v) => { const r = []; for (let x of v) { x = [x]; r.push(x); } return r; },
      var: (v) => { for (var x of v); return x; },
      outer: (v) => { let x = "before"; for (x of v); return x; },
      member: (v) => { const o = {}; for (o.x of v); return o; },
      allocate: (v) => { const r = []; for (const x of v) { junk(2); r.push([x, junk(1).length]); } return r; },
      capture: (v) => { const fs = []; for (const x of v) fs.push(() => x); return fs.map((f) => f()); },
      captureLet: (v) => { const fs = []; for (let x of v) { fs.push(() => x); x = [x, 1]; } return fs.map((f) => f()); },
      break: (v) => { let n = 0, last; for (const x of v) { last = x; if (++n === 2) break; } return [n, last]; },
      continue: (v) => { const r = []; let n = 0; for (const x of v) { if (n++ % 2) continue; r.push(x); } return r; },
      return: (v) => { for (const x of v) return [x, "first"]; return "none"; },
      throw: (v) => { try { for (const x of v) throw [x]; } catch (e) { return e; } return "none"; },
      finally: (v) => { const r = []; for (const x of v) { try { if (r.length > 1) break; r.push(x); continue; } finally { r.push("f"); } } return r; },
      labeled: (v) => { const r = []; a: for (const x of v) { for (const y of v) { if (r.length > 6) break a; if (y === x) continue a; r.push(y); } } return r; },
      nested: (v) => { let n = 0; for (const x of v) for (const y of v) for (const z of [1, 2]) n += z; return n; },
      same: (v) => { let n = 0; for (const x of v) { n++; for (const y of v) { n++; break; } } return n; },
      pattern: (v) => { const r = []; for (const [a, b] of v) r.push(a, b); return r; },
      patternObject: (v) => { const r = []; for (const { length, x = length } of v) r.push(length, x); return r; },
      entries: (v) => { const r = []; for (const [i, x] of [...v].entries()) r.push(i, x); return r; },
      spread: (v) => { const r = []; for (const x of [...v, ...v]) r.push(x); return r.length; },
      generator: (v) => [...(function* () { for (const x of v) { const y = yield x; if (y) return; } yield "end"; })()],
      generatorReturn: (v) => { const g = (function* () { try { for (const x of v) yield x; } finally { yield "f"; } })(); return [g.next(), g.return(5), g.next(), g.next()]; },
      recursive: function f(v, d = 0) { let s = 0; for (const x of v) s += d < 3 ? f([x, x], d + 1) : 1; return s; },
      switch: (v) => { const r = []; for (const x of v) { switch (typeof x) { case "number": r.push("n"); break; case "string": r.push("s"); continue; default: r.push("o"); } r.push(1); } return r; },
      args: function (v) { const r = []; for (const x of arguments) for (const y of x) r.push(y); return r; },
      tail: (v) => { const pick = (x) => [x, "picked"]; for (const x of v) return pick(x); return pick(); },
      letClosureHead: (v) => { let f; for (const x of (f = () => v, v)) return [x, f() === v]; return "none"; },
    };
    const values = [
      () => [1, 2, 3], () => [], () => [1.5, -0, NaN], () => ["a", 1, null, undefined, { x: 1 }], () => [1, , 3], () => [, ,], () => new Array(3), () => { const a = [1]; a[70] = 2; a.length = 4; return a; }, () => { const a = [1, 2]; a.x = 3; return a; }, () => /(a)(b)?/.exec("a"), () => Object.freeze([1, 2]),
      () => { const a = [1, 2]; Object.defineProperty(a, 0, { get: () => "getter" }); return a; }, () => { const a = [1, 2]; a[Symbol.iterator] = function* () { yield "own"; }; return a; }, () => { class A extends Array {} return A.of(7, 8, 9); }, () => { class A extends Array { *[Symbol.iterator]() { yield "sub"; } } return A.of(7, 8, 9); }, () => Object.setPrototypeOf([1, 2], null), () => new Proxy([1, 2], {}),
      () => "xy", () => "é😀", () => "", () => new Set([1, "two", 3.5]), () => new Set(), () => new Set([[1, 2], [3, 4]]), () => new Set([1, 2]).keys(), () => new Set([1, 2]).entries(), () => new Map([["k", "v"], [1, 2], [{ o: 1 }, [2]]]), () => new Map(), () => new Map([["k", "v"], [1, 2]]).keys(), () => new Map([["k", 1.5], [1, { v: 2 }]]).values(), () => new Map([["k", "v"], [1.5, 2]]).entries(),
      () => { const m = new Map([[1, 1], [2, 2], [3, 3]]); m.delete(2); return m; }, () => { const s = new Set([1, 2, 3]); const it = s.values(); it.next(); return it; }, () => { const it = new Map([[1, 2], [3, 4]])[Symbol.iterator](); it.next(); it.next(); it.next(); return it; }, () => { const it = [1, 2, 3].values(); it.next(); return it; }, () => [5, 6].keys(), () => [5, , 6].entries(), () => "ab"[Symbol.iterator](),
      () => { const it = [1, 2].values(); it.return = () => { out.push("own return"); return {}; }; return it; }, () => { const it = new Set([1, 2]).values(); it.next = () => ({ done: true }); return it; }, () => { class M extends Map { *[Symbol.iterator]() { yield ["sub", 1]; } } return new M([[1, 2]]); }, () => { class S extends Set {} return new S([1, 2]); }, () => { const s = new Set([1]); s.extra = 1; return s; }, () => { const m = new Map([[1, 2]]); m[Symbol.iterator] = () => [["own", 0]].values(); return m; },
      () => new Uint8Array([1, 2, 3]), () => new Float64Array([0.5, -0]), () => (function () { return arguments; })(1, 2), () => gen([], 1, 2, 3), () => iterable([], 3), () => "a1b2".matchAll(/\d/g),
      () => undefined, () => null, () => 5, () => ({}), () => ({ length: 1 }), () => ({ [Symbol.iterator]: 1 }), () => ({ [Symbol.iterator]: () => 1 }), () => ({ [Symbol.iterator]: () => ({ next: () => 1 }) }), () => Object.create(new Set([1])), () => { throw new RangeError("value"); },
    ];
    for (let round = 0; round < 3; round++) for (const name in loops) {
      const from = out.length, result = values.map((v) => t(() => loops[name](v()))).join(" "), logged = out.splice(from).join();
      const line = name + ": " + result + " " + logged;
      if (round === 0) out.push(line); else if (!out.includes(line)) out.push(name + " differs in round " + round);
    }

    section("protocol", [
      () => { const l = []; for (const x of iterable(l, 2)) l.push(x); return l; }, () => { const l = []; for (const x of iterable(l, 3)) { l.push(x); if (x) break; } return l; }, () => { const l = []; try { for (const x of iterable(l, 3)) { l.push(x); throw "t"; } } catch (e) { l.push(e); } return l; }, () => { const l = []; try { for (const x of iterable(l, 3, { throwOnReturn: true })) throw "t"; } catch (e) { l.push(str(e)); } return l; },
      () => { const l = []; try { for (const x of iterable(l, 3, { throwOnReturn: true })) break; } catch (e) { l.push(e.name); } return l; }, () => { const l = []; try { for (const x of iterable(l, 3, { badReturn: true })) break; } catch (e) { l.push(e.name); } return l; }, () => { const l = []; try { for (const x of iterable(l, 3, { throwAt: 1 })) l.push(x); } catch (e) { l.push(e.name); } return l; }, () => { const l = []; const f = () => { for (const x of iterable(l, 3)) for (const y of iterable(l, 3)) return "r"; }; return [f(), l]; },
      () => { const l = []; a: for (const x of iterable(l, 2)) for (const y of gen(l, 1, 2)) { l.push(x + "" + y); continue a; } return l; }, () => { const l = []; for (const x of gen(l, 1, 2)) l.push("b" + x); return l; }, () => { const l = [], o = { set x(v) { throw "set" + v; } }; try { for (o.x of iterable(l, 2)); } catch (e) { l.push(e); } return l; }, () => { const l = []; try { for (const [x] of iterable(l, 2)); } catch (e) { l.push(e.name); } return l; },
      () => { let n = 0; const it = { [Symbol.iterator]() { return this; }, next() { if (++n === 2) this.next = () => { throw "changed"; }; return { value: n, done: n > 4 }; } }; const r = []; for (const x of it) r.push(x); return r; },
    ]);

    // Changes of the source during the loop.
    section("changes", [
      () => { const a = [1, 2, 3], r = []; for (const x of a) { r.push(x); if (a.length < 6) a.push(x * 10); } return r; }, () => { const a = [1, 2, 3, 4], r = []; for (const x of a) { r.push(x); a.pop(); } return r; }, () => { const a = [1, 2, 3], r = []; for (const x of a) { r.push(x); a.length = 0; } a.push(9); return [r, a]; }, () => { const a = [1, 2, 3], r = []; for (const x of a) { r.push(x); a[1] = "s"; a[2] = 2.5; } return r; },
      () => { const a = [1, 2, 3], r = []; for (const x of a) { r.push(x); if (x === 1) Object.defineProperty(a, 1, { get: () => "g" }); } return r; }, () => { const a = [1, 2, 3], r = []; for (const x of a) { r.push(x); a.x = x; delete a[2]; } return r; }, () => { const a = [1, 2, 3], r = []; for (const x of a) { r.push(x); a.shift(); } return r; }, () => { const a = [1, 2], r = []; for (const x of a) { r.push(x); if (x === 1) a[100] = "far"; } return r.length; },
      () => { const a = [1, 2, 3], r = []; for (const x of a) { r.push(x); if (x === 1) { Object.setPrototypeOf(a, null); } } return r; }, () => { const a = [3, 1, 2], r = []; for (const x of a) { r.push(x); a.sort(); } return r; }, () => { let a = [1, 2, 3]; const r = []; for (const x of a) { r.push(x); a = []; } return r; }, () => { const a = [1, 2, 3, 4], r = []; for (const x of a) { r.push(x); a.splice(1, 1); } return r; },
      () => { const s = new Set([1, 2, 3]), r = []; for (const x of s) { r.push(x); if (x < 6) s.add(x + 3); s.delete(x); } return [r, s.size]; }, () => { const s = new Set([1, 2, 3]), r = []; for (const x of s) { r.push(x); s.clear(); if (r.length < 3) s.add(x + 5); } return r; }, () => { const s = new Set([1, 2, 3]), r = []; for (const x of s) { r.push(x); s.delete(2); } return r; }, () => { const s = new Set([1]), r = []; for (const x of s) { r.push(x); if (x < 300) { s.delete(x); s.add(x + 1); } } return [r.length, s.size]; },
      () => { const m = new Map([[1, 1], [2, 2]]), r = []; for (const [k, v] of m) { r.push(k, v); m.set(2, "new"); if (k < 4) m.set(k + 2, v); } return r; }, () => { const m = new Map([[1, 1], [2, 2]]), r = []; for (const e of m) { r.push(e); m.delete(e[0]); if (e[0] < 9) m.set(e[0] + 2, "a"); } return [r, m.size]; }, () => { const m = new Map([[1, 1], [2, 2]]), r = []; for (const k of m.keys()) { r.push(k); m.delete(2); m.set(2, 5); if (r.length > 5) break; } return r; }, () => { const m = new Map([["a", 1]]), r = []; for (const v of m.values()) { r.push(v); if (v < 100) { m.clear(); m.set("a", v + 1); } } return r.length; },
      () => { const it = [1, 2, 3, 4].values(), r = []; for (const x of it) r.push(x, it.next()); return r; }, () => { const it = new Set([1, 2, 3, 4]).values(), r = []; for (const x of it) { r.push(x, it.next().value); if (x > 2) break; } return [r, it.next()]; }, () => { const it = new Map([[1, 2], [3, 4], [5, 6]]).entries(), r = []; for (const e of it) { r.push(e, it.next()); } return [r, it.next()]; }, () => { const it = [1, 2, 3].values(), r = []; for (const x of it) { r.push(x); break; } for (const x of it) r.push(x); return r; },
      () => { const it = [1, 2, 3].values(), r = []; for (const x of it) { r.push(x); it.next = () => ({ value: "own", done: r.length > 3 }); } return r; }, () => { const it = new Set([1, 2, 3]).values(), r = []; for (const x of it) { r.push(x); it.next = () => ({ value: "own", done: r.length > 3 }); it.return = () => { r.push("ret"); return {}; }; if (x === 3) break; } return r; }, () => { const it = new Map([[1, 2], [3, 4]]).entries(), r = []; for (const x of it) { r.push(x); Object.setPrototypeOf(it, { return() { r.push("ret"); return {}; } }); if (x[0] === 3) break; } return r; },
    ]);

    const define = (o, k, d) => () => { const old = Object.getOwnPropertyDescriptor(o, k); Object.defineProperty(o, k, { configurable: true, ...("value" in d && { writable: true }), ...d }); return () => old ? Object.defineProperty(o, k, old) : delete o[k]; };
    const protoOf = (it) => Object.getPrototypeOf(it);
    const ArrayIterator = protoOf([].values()), MapIterator = protoOf(new Map().values()), SetIterator = protoOf(new Set().values()), Iterator = protoOf(ArrayIterator);
    const wrapNext = (P) => { const next = P.next; return { value: function () { const r = next.call(this); return r.done ? r : { value: [r.value], done: false }; } }; };
    const probe = () => { const r = [], m = new Map([[1, 2], [3, 4]]), s = new Set([5, 6]); for (const x of [1, 2]) r.push(x); for (const x of [1, 2]) { r.push(x); break; } for (const x of m) r.push(x); for (const [k, v] of m) { r.push(k, v); break; } for (const x of m.keys()) r.push(x); for (const x of s) { r.push(x); if (x === 6) break; } for (const x of [7, , 8].entries()) r.push(x); for (const x of "ab") r.push(x); return r; };
    const changes = {
      none: () => () => {},
      arrayIterator: define(Array.prototype, Symbol.iterator, { value: function* () { yield "p"; } }), mapIterator: define(Map.prototype, Symbol.iterator, { value: function* () { yield ["p", 0]; } }), setIterator: define(Set.prototype, Symbol.iterator, { value: function* () { yield "p"; } }),
      arrayNext: define(ArrayIterator, "next", wrapNext(ArrayIterator)), mapNext: define(MapIterator, "next", wrapNext(MapIterator)), setNext: define(SetIterator, "next", wrapNext(SetIterator)), sameNext: define(ArrayIterator, "next", { value: ArrayIterator.next }),
      arrayReturn: define(ArrayIterator, "return", { value: () => { out.push("return 1"); return {}; } }), mapReturn: define(MapIterator, "return", { value: () => { out.push("return 2"); return {}; } }), setReturn: define(SetIterator, "return", { get: () => { out.push("return 3"); } }), iteratorReturn: define(Iterator, "return", { value: () => { out.push("return 4"); return {}; } }), objectReturn: define(Object.prototype, "return", { value: () => { out.push("return 5"); return 1; } }),
      index: define(Array.prototype, 1, { value: "index 1" }), extra: define(Iterator, "extra", { value: 1 }), proto: () => { Object.setPrototypeOf(SetIterator, { return() { out.push("return 6"); return {}; }, [Symbol.iterator]() { return this; } }); return () => Object.setPrototypeOf(SetIterator, Iterator); }, noNext: () => { const { next } = ArrayIterator; delete ArrayIterator.next; return () => { ArrayIterator.next = next; }; },
    };
    for (const name of [...Object.keys(changes), "none"]) { const undo = changes[name](); let r; try { r = t(probe); } finally { undo(); } out.push("change " + name + " " + r + " after " + t(probe)); }
    // The change happens in the body of the loop, so the loop already uses its fast path.
    const inBody = (make, change) => { const r = []; let undo; try { for (const x of make()) { r.push(x); undo ??= change(); if (r.length > 5) break; } } catch (e) { r.push(e.name); } finally { undo?.(); } return r; };
    section("change in the body", [["array", () => [1, 2, 3], ArrayIterator], ["map", () => new Map([[1, 2], [3, 4], [5, 6]]), MapIterator], ["set", () => new Set([1, 2, 3]), SetIterator]].flatMap(([, make, P]) => [() => inBody(make, define(P, "next", { value: () => ({ done: false, value: "changed" }) })), () => inBody(make, define(P, "return", { value: () => { out.push("return " + P[Symbol.toStringTag]); return {}; } })), () => inBody(make, define(Array.prototype, 1, { value: "index" }))]));

    section("large", [
      () => { let h = 0; for (const x of seq(5000)) h = (h * 31 + x) % 1000003; return h; }, () => { let h = 0; for (const x of seq(3000, (i) => i / 8)) { h = (h * 31 + x) % 1000003; } return h; }, () => { let h = 0; for (const x of seq(1500, (i) => ({ i }))) { const y = { ...x, s: "s" + x.i }; h = (h * 31 + y.i + y.s.length) % 1000003; } return h; }, () => { let h = 0; for (const [k, v] of new Map(seq(3000, (i) => ["k" + i, i / 4]))) h = (h * 31 + k.length + v * 4) % 1000003; return h; },
      () => { let h = 0; const m = new Map(seq(2000, (i) => [i, { i }])); for (let j = 0; j < 3; j++) for (const [k, v] of m) h = (h * 7 + k + v.i) % 1000003; return h; }, () => { let h = 0; for (const e of new Map(seq(2000, (i) => [i + 0.5, "v" + i]))) { h = (h * 31 + e[0] * 2 + e[1].length + e.length) % 1000003; } return h; }, () => { let h = 0; for (const x of new Set(seq(3000, (i) => "k" + i))) h = (h * 31 + x.length + x.charCodeAt(x.length - 1)) % 1000003; return h; }, () => { let n = 0; for (const x of seq(300)) for (const y of [x, x + 1]) for (const z of new Set([y, 0])) n = (n * 3 + z) % 1000003; return n; },
      () => { const keep = []; for (const e of new Map(seq(1500, (i) => ["k" + i, [i]]))) keep.push(e); return [keep.length, keep[0], keep[700], keep[1499]]; }, () => { const depth = (n) => { for (const x of [n]) return x ? depth(x - 1) + 1 : 0; }; return depth(500); }, () => { const f = () => { for (const x of [1]) for (const y of new Set([1])) f(); }; try { f(); } catch (e) { return e.name; } }, () => { let s = 0; const add = (v) => { for (const x of v) s += x; }; for (let i = 0; i < 400; i++) { add([i, 1]); add(new Set([i, 2])); add(new Map([[i, 3]]).values()); add(gen([], i)); } return s; },
    ]);
    return out.join("\n");
    })()
    """#

private let forOfLoopExpected = #"""
    collect: [1,2,3] [] [1.5,-0,NaN] ["a",1,null,undefined,{x:1}] [1,undefined,3] [undefined,undefined] [undefined,undefined,undefined] [1,undefined,undefined,undefined] [1,2] ["a","a",undefined] [1,2] ["getter",2] ["own"] [7,8,9] ["sub"] TypeError [1,2] ["x","y"] ["é","😀"] [] [1,"two",3.5] [] [[1,2],[3,4]] [1,2] [[1,1],[2,2]] [["k","v"],[1,2],[{o:1},[2]]] [] ["k",1] [1.5,{v:2}] [["k","v"],[1.5,2]] [[1,1],[3,3]] [2,3] [] [2,3] [0,1] [[0,5],[1,undefined],[2,6]] ["a","b"] [1,2] [] [["sub",1]] [1,2] [1] [["own",0]] [1,2,3] [0.5,-0] [1,2] [1,2,3] [0,1,2] [["1"],["2"]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    let: [[1],[2],[3]] [] [[1.5],[-0],[NaN]] [["a"],[1],[null],[undefined],[{x:1}]] [[1],[undefined],[3]] [[undefined],[undefined]] [[undefined],[undefined],[undefined]] [[1],[undefined],[undefined],[undefined]] [[1],[2]] [["a"],["a"],[undefined]] [[1],[2]] [["getter"],[2]] [["own"]] [[7],[8],[9]] [["sub"]] TypeError [[1],[2]] [["x"],["y"]] [["é"],["😀"]] [] [[1],["two"],[3.5]] [] [[[1,2]],[[3,4]]] [[1],[2]] [[[1,1]],[[2,2]]] [[["k","v"]],[[1,2]],[[{o:1},[2]]]] [] [["k"],[1]] [[1.5],[{v:2}]] [[["k","v"]],[[1.5,2]]] [[[1,1]],[[3,3]]] [[2],[3]] [] [[2],[3]] [[0],[1]] [[[0,5]],[[1,undefined]],[[2,6]]] [["a"],["b"]] [[1],[2]] [] [[["sub",1]]] [[1],[2]] [[1]] [[["own",0]]] [[1],[2],[3]] [[0.5],[-0]] [[1],[2]] [[1],[2],[3]] [[0],[1],[2]] [[["1"]],[["2"]]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    var: 3 undefined NaN {x:1} 3 undefined undefined undefined 2 undefined 2 2 "own" 9 "sub" TypeError 2 "y" "😀" undefined 3.5 undefined [3,4] 2 [2,2] [{o:1},[2]] undefined 1 {v:2} [1.5,2] [3,3] 3 undefined 3 1 [2,6] "b" 2 undefined ["sub",1] 2 1 ["own",0] 3 -0 2 3 2 ["2"] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    outer: 3 "before" NaN {x:1} 3 undefined undefined undefined 2 undefined 2 2 "own" 9 "sub" TypeError 2 "y" "😀" "before" 3.5 "before" [3,4] 2 [2,2] [{o:1},[2]] "before" 1 {v:2} [1.5,2] [3,3] 3 "before" 3 1 [2,6] "b" 2 "before" ["sub",1] 2 1 ["own",0] 3 -0 2 3 2 ["2"] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    member: {x:3} {} {x:NaN} {x:{x:1}} {x:3} {x:undefined} {x:undefined} {x:undefined} {x:2} {x:undefined} {x:2} {x:2} {x:"own"} {x:9} {x:"sub"} TypeError {x:2} {x:"y"} {x:"😀"} {} {x:3.5} {} {x:[3,4]} {x:2} {x:[2,2]} {x:[{o:1},[2]]} {} {x:1} {x:{v:2}} {x:[1.5,2]} {x:[3,3]} {x:3} {} {x:3} {x:1} {x:[2,6]} {x:"b"} {x:2} {} {x:["sub",1]} {x:2} {x:1} {x:["own",0]} {x:3} {x:-0} {x:2} {x:3} {x:2} {x:["2"]} TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    allocate: [[1,25],[2,25],[3,25]] [] [[1.5,25],[-0,25],[NaN,25]] [["a",25],[1,25],[null,25],[undefined,25],[{x:1},25]] [[1,25],[undefined,25],[3,25]] [[undefined,25],[undefined,25]] [[undefined,25],[undefined,25],[undefined,25]] [[1,25],[undefined,25],[undefined,25],[undefined,25]] [[1,25],[2,25]] [["a",25],["a",25],[undefined,25]] [[1,25],[2,25]] [["getter",25],[2,25]] [["own",25]] [[7,25],[8,25],[9,25]] [["sub",25]] TypeError [[1,25],[2,25]] [["x",25],["y",25]] [["é",25],["😀",25]] [] [[1,25],["two",25],[3.5,25]] [] [[[1,2],25],[[3,4],25]] [[1,25],[2,25]] [[[1,1],25],[[2,2],25]] [[["k","v"],25],[[1,2],25],[[{o:1},[2]],25]] [] [["k",25],[1,25]] [[1.5,25],[{v:2},25]] [[["k","v"],25],[[1.5,2],25]] [[[1,1],25],[[3,3],25]] [[2,25],[3,25]] [] [[2,25],[3,25]] [[0,25],[1,25]] [[[0,5],25],[[1,undefined],25],[[2,6],25]] [["a",25],["b",25]] [[1,25],[2,25]] [] [[["sub",1],25]] [[1,25],[2,25]] [[1,25]] [[["own",0],25]] [[1,25],[2,25],[3,25]] [[0.5,25],[-0,25]] [[1,25],[2,25]] [[1,25],[2,25],[3,25]] [[0,25],[1,25],[2,25]] [[["1"],25],[["2"],25]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    capture: [1,2,3] [] [1.5,-0,NaN] ["a",1,null,undefined,{x:1}] [1,undefined,3] [undefined,undefined] [undefined,undefined,undefined] [1,undefined,undefined,undefined] [1,2] ["a","a",undefined] [1,2] ["getter",2] ["own"] [7,8,9] ["sub"] TypeError [1,2] ["x","y"] ["é","😀"] [] [1,"two",3.5] [] [[1,2],[3,4]] [1,2] [[1,1],[2,2]] [["k","v"],[1,2],[{o:1},[2]]] [] ["k",1] [1.5,{v:2}] [["k","v"],[1.5,2]] [[1,1],[3,3]] [2,3] [] [2,3] [0,1] [[0,5],[1,undefined],[2,6]] ["a","b"] [1,2] [] [["sub",1]] [1,2] [1] [["own",0]] [1,2,3] [0.5,-0] [1,2] [1,2,3] [0,1,2] [["1"],["2"]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    captureLet: [[1,1],[2,1],[3,1]] [] [[1.5,1],[-0,1],[NaN,1]] [["a",1],[1,1],[null,1],[undefined,1],[{x:1},1]] [[1,1],[undefined,1],[3,1]] [[undefined,1],[undefined,1]] [[undefined,1],[undefined,1],[undefined,1]] [[1,1],[undefined,1],[undefined,1],[undefined,1]] [[1,1],[2,1]] [["a",1],["a",1],[undefined,1]] [[1,1],[2,1]] [["getter",1],[2,1]] [["own",1]] [[7,1],[8,1],[9,1]] [["sub",1]] TypeError [[1,1],[2,1]] [["x",1],["y",1]] [["é",1],["😀",1]] [] [[1,1],["two",1],[3.5,1]] [] [[[1,2],1],[[3,4],1]] [[1,1],[2,1]] [[[1,1],1],[[2,2],1]] [[["k","v"],1],[[1,2],1],[[{o:1},[2]],1]] [] [["k",1],[1,1]] [[1.5,1],[{v:2},1]] [[["k","v"],1],[[1.5,2],1]] [[[1,1],1],[[3,3],1]] [[2,1],[3,1]] [] [[2,1],[3,1]] [[0,1],[1,1]] [[[0,5],1],[[1,undefined],1],[[2,6],1]] [["a",1],["b",1]] [[1,1],[2,1]] [] [[["sub",1],1]] [[1,1],[2,1]] [[1,1]] [[["own",0],1]] [[1,1],[2,1],[3,1]] [[0.5,1],[-0,1]] [[1,1],[2,1]] [[1,1],[2,1],[3,1]] [[0,1],[1,1],[2,1]] [[["1"],1],[["2"],1]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    break: [2,2] [0,undefined] [2,-0] [2,1] [2,undefined] [2,undefined] [2,undefined] [2,undefined] [2,2] [2,"a"] [2,2] [2,2] [1,"own"] [2,8] [1,"sub"] TypeError [2,2] [2,"y"] [2,"😀"] [0,undefined] [2,"two"] [0,undefined] [2,[3,4]] [2,2] [2,[2,2]] [2,[1,2]] [0,undefined] [2,1] [2,{v:2}] [2,[1.5,2]] [2,[3,3]] [2,3] [0,undefined] [2,3] [2,1] [2,[1,undefined]] [2,"b"] [2,2] [0,undefined] [1,["sub",1]] [2,2] [1,1] [1,["own",0]] [2,2] [2,-0] [2,2] [2,2] [2,1] [2,["2"]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError own return
    continue: [1,3] [] [1.5,NaN] ["a",null,{x:1}] [1,3] [undefined] [undefined,undefined] [1,undefined] [1] ["a",undefined] [1] ["getter"] ["own"] [7,9] ["sub"] TypeError [1] ["x"] ["é"] [] [1,3.5] [] [[1,2]] [1] [[1,1]] [["k","v"],[{o:1},[2]]] [] ["k"] [1.5] [["k","v"]] [[1,1]] [2] [] [2] [0] [[0,5],[2,6]] ["a"] [1] [] [["sub",1]] [1] [1] [["own",0]] [1,3] [0.5] [1] [1,3] [0,2] [["1"]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    return: [1,"first"] "none" [1.5,"first"] ["a","first"] [1,"first"] [undefined,"first"] [undefined,"first"] [1,"first"] [1,"first"] ["a","first"] [1,"first"] ["getter","first"] ["own","first"] [7,"first"] ["sub","first"] TypeError [1,"first"] ["x","first"] ["é","first"] "none" [1,"first"] "none" [[1,2],"first"] [1,"first"] [[1,1],"first"] [["k","v"],"first"] "none" ["k","first"] [1.5,"first"] [["k","v"],"first"] [[1,1],"first"] [2,"first"] "none" [2,"first"] [0,"first"] [[0,5],"first"] ["a","first"] [1,"first"] "none" [["sub",1],"first"] [1,"first"] [1,"first"] [["own",0],"first"] [1,"first"] [0.5,"first"] [1,"first"] [1,"first"] [0,"first"] [["1"],"first"] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError own return
    throw: [1] "none" [1.5] ["a"] [1] [undefined] [undefined] [1] [1] ["a"] [1] ["getter"] ["own"] [7] ["sub"] {} [1] ["x"] ["é"] "none" [1] "none" [[1,2]] [1] [[1,1]] [["k","v"]] "none" ["k"] [1.5] [["k","v"]] [[1,1]] [2] "none" [2] [0] [[0,5]] ["a"] [1] "none" [["sub",1]] [1] [1] [["own",0]] [1] [0.5] [1] [1] [0] [["1"]] {} {} {} {} {} {} {} {} {} RangeError own return
    finally: [1,"f","f"] [] [1.5,"f","f"] ["a","f","f"] [1,"f","f"] [undefined,"f","f"] [undefined,"f","f"] [1,"f","f"] [1,"f","f"] ["a","f","f"] [1,"f","f"] ["getter","f","f"] ["own","f"] [7,"f","f"] ["sub","f"] TypeError [1,"f","f"] ["x","f","f"] ["é","f","f"] [] [1,"f","f"] [] [[1,2],"f","f"] [1,"f","f"] [[1,1],"f","f"] [["k","v"],"f","f"] [] ["k","f","f"] [1.5,"f","f"] [["k","v"],"f","f"] [[1,1],"f","f"] [2,"f","f"] [] [2,"f","f"] [0,"f","f"] [[0,5],"f","f"] ["a","f","f"] [1,"f","f"] [] [["sub",1],"f"] [1,"f","f"] [1,"f"] [["own",0],"f"] [1,"f","f"] [0.5,"f","f"] [1,"f","f"] [1,"f","f"] [0,"f","f"] [["1"],"f","f"] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError own return
    labeled: [1,1,2] [] [1.5,1.5,-0,NaN] ["a","a",1,"a",1,null,"a"] [1,1,undefined] [] [] [1,1,1] [1] ["a","a"] [1] ["getter"] [] [7,7,8] [] TypeError [1] ["x"] ["é"] [] [1,1,"two"] [] [[1,2]] [2] [[2,2]] [["k","v"],[1,2],[{o:1},[2]],["k","v"],[1,2],[{o:1},[2]],["k","v"]] [] [1] [{v:2}] [[1.5,2]] [[1,1],[3,3],[1,1],[3,3]] [3] [] [3] [1] [[1,undefined],[2,6]] ["b"] [2] [] [["sub",1]] [1] [] [["own",0]] [1,1,2] [0.5] [1] [2,3] [0,0,1] [["2"]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    nested: 27 0 27 75 27 12 27 48 12 27 12 12 3 27 3 TypeError 12 12 12 0 27 0 12 3 3 27 0 3 3 3 12 3 0 3 3 6 3 3 0 3 12 3 3 27 12 12 6 27 3 TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    same: 6 0 6 10 6 4 6 8 4 6 4 4 2 6 2 TypeError 4 4 4 0 6 0 4 2 2 6 0 2 2 2 4 2 0 2 2 3 2 2 0 2 4 2 2 6 4 4 2 6 2 TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError own return
    pattern: TypeError [] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError ["o","w"] TypeError ["s","u"] TypeError TypeError ["x",undefined,"y",undefined] ["é",undefined,"😀",undefined] [] TypeError [] [1,2,3,4] TypeError [1,1,2,2] ["k","v",1,2,{o:1},[2]] [] TypeError TypeError ["k","v",1.5,2] [1,1,3,3] TypeError [] TypeError TypeError [0,5,1,undefined,2,6] ["a",undefined,"b",undefined] TypeError [] ["sub",1] TypeError TypeError ["own",0] TypeError TypeError TypeError TypeError TypeError ["1",undefined,"2",undefined] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError own return
    patternObject: [undefined,undefined,undefined,undefined,undefined,undefined] [] [undefined,undefined,undefined,undefined,undefined,undefined] TypeError TypeError TypeError TypeError TypeError [undefined,undefined,undefined,undefined] TypeError [undefined,undefined,undefined,undefined] [6,6,undefined,undefined] [3,3] [undefined,undefined,undefined,undefined,undefined,undefined] [3,3] TypeError [undefined,undefined,undefined,undefined] [1,1,1,1] [1,1,2,2] [] [undefined,undefined,3,3,undefined,undefined] [] [2,2,2,2] [undefined,undefined,undefined,undefined] [2,2,2,2] [2,2,2,2,2,2] [] [1,1,undefined,undefined] [undefined,undefined,undefined,undefined] [2,2,2,2] [2,2,2,2] [undefined,undefined,undefined,undefined] [] [undefined,undefined,undefined,undefined] [undefined,undefined,undefined,undefined] [2,2,2,2,2,2] [1,1,1,1] [undefined,undefined,undefined,undefined] [] [2,2] [undefined,undefined,undefined,undefined] [undefined,undefined] [2,2] [undefined,undefined,undefined,undefined,undefined,undefined] [undefined,undefined,undefined,undefined] [undefined,undefined,undefined,undefined] [undefined,undefined,undefined,undefined,undefined,undefined] [undefined,undefined,undefined,undefined,undefined,undefined] [1,1,1,1] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    entries: [0,1,1,2,2,3] [] [0,1.5,1,-0,2,NaN] [0,"a",1,1,2,null,3,undefined,4,{x:1}] [0,1,1,undefined,2,3] [0,undefined,1,undefined] [0,undefined,1,undefined,2,undefined] [0,1,1,undefined,2,undefined,3,undefined] [0,1,1,2] [0,"a",1,"a",2,undefined] [0,1,1,2] [0,"getter",1,2] [0,"own"] [0,7,1,8,2,9] [0,"sub"] TypeError [0,1,1,2] [0,"x",1,"y"] [0,"é",1,"😀"] [] [0,1,1,"two",2,3.5] [] [0,[1,2],1,[3,4]] [0,1,1,2] [0,[1,1],1,[2,2]] [0,["k","v"],1,[1,2],2,[{o:1},[2]]] [] [0,"k",1,1] [0,1.5,1,{v:2}] [0,["k","v"],1,[1.5,2]] [0,[1,1],1,[3,3]] [0,2,1,3] [] [0,2,1,3] [0,0,1,1] [0,[0,5],1,[1,undefined],2,[2,6]] [0,"a",1,"b"] [0,1,1,2] [] [0,["sub",1]] [0,1,1,2] [0,1] [0,["own",0]] [0,1,1,2,2,3] [0,0.5,1,-0] [0,1,1,2] [0,1,1,2,2,3] [0,0,1,1,2,2] [0,["1"],1,["2"]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    spread: 6 0 6 10 6 4 6 8 4 6 4 4 2 6 2 TypeError 4 4 4 0 6 0 4 2 2 6 0 2 2 2 4 2 0 2 2 3 2 2 0 2 4 2 2 6 4 4 3 6 2 TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    generator: [1,2,3,"end"] ["end"] [1.5,-0,NaN,"end"] ["a",1,null,undefined,{x:1},"end"] [1,undefined,3,"end"] [undefined,undefined,"end"] [undefined,undefined,undefined,"end"] [1,undefined,undefined,undefined,"end"] [1,2,"end"] ["a","a",undefined,"end"] [1,2,"end"] ["getter",2,"end"] ["own","end"] [7,8,9,"end"] ["sub","end"] TypeError [1,2,"end"] ["x","y","end"] ["é","😀","end"] ["end"] [1,"two",3.5,"end"] ["end"] [[1,2],[3,4],"end"] [1,2,"end"] [[1,1],[2,2],"end"] [["k","v"],[1,2],[{o:1},[2]],"end"] ["end"] ["k",1,"end"] [1.5,{v:2},"end"] [["k","v"],[1.5,2],"end"] [[1,1],[3,3],"end"] [2,3,"end"] ["end"] [2,3,"end"] [0,1,"end"] [[0,5],[1,undefined],[2,6],"end"] ["a","b","end"] [1,2,"end"] ["end"] [["sub",1],"end"] [1,2,"end"] [1,"end"] [["own",0],"end"] [1,2,3,"end"] [0.5,-0,"end"] [1,2,"end"] [1,2,3,"end"] [0,1,2,"end"] [["1"],["2"],"end"] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    generatorReturn: [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:1.5,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"a",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:undefined,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:undefined,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"a",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"getter",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"own",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:7,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"sub",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"x",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"é",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:[1,2],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:[1,1],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:["k","v"],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"k",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1.5,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:["k","v"],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:[1,1],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:2,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:2,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:0,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:[0,5],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"a",done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:["sub",1],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:["own",0],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:0.5,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:1,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:0,done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:["1"],done:false},{value:"f",done:false},{value:5,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] [{value:"f",done:false},{value:5,done:true},{value:undefined,done:true},{value:undefined,done:true}] RangeError own return
    recursive: 24 0 24 40 24 16 24 32 16 24 16 16 8 24 8 TypeError 16 16 16 0 24 0 16 16 16 24 0 16 16 16 16 16 0 16 16 24 16 16 0 8 16 8 8 24 16 16 24 24 16 TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    switch: ["n",1,"n",1,"n",1] [] ["n",1,"n",1,"n",1] ["s","n",1,"o",1,"o",1,"o",1] ["n",1,"o",1,"n",1] ["o",1,"o",1] ["o",1,"o",1,"o",1] ["n",1,"o",1,"o",1,"o",1] ["n",1,"n",1] ["s","s","o",1] ["n",1,"n",1] ["s","n",1] ["s"] ["n",1,"n",1,"n",1] ["s"] TypeError ["n",1,"n",1] ["s","s"] ["s","s"] [] ["n",1,"s","n",1] [] ["o",1,"o",1] ["n",1,"n",1] ["o",1,"o",1] ["o",1,"o",1,"o",1] [] ["s","n",1] ["n",1,"o",1] ["o",1,"o",1] ["o",1,"o",1] ["n",1,"n",1] [] ["n",1,"n",1] ["n",1,"n",1] ["o",1,"o",1,"o",1] ["s","s"] ["n",1,"n",1] [] ["o",1] ["n",1,"n",1] ["n",1] ["o",1] ["n",1,"n",1,"n",1] ["n",1,"n",1] ["n",1,"n",1] ["n",1,"n",1,"n",1] ["n",1,"n",1,"n",1] ["o",1,"o",1] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    args: [1,2,3] [] [1.5,-0,NaN] ["a",1,null,undefined,{x:1}] [1,undefined,3] [undefined,undefined] [undefined,undefined,undefined] [1,undefined,undefined,undefined] [1,2] ["a","a",undefined] [1,2] ["getter",2] ["own"] [7,8,9] ["sub"] TypeError [1,2] ["x","y"] ["é","😀"] [] [1,"two",3.5] [] [[1,2],[3,4]] [1,2] [[1,1],[2,2]] [["k","v"],[1,2],[{o:1},[2]]] [] ["k",1] [1.5,{v:2}] [["k","v"],[1.5,2]] [[1,1],[3,3]] [2,3] [] [2,3] [0,1] [[0,5],[1,undefined],[2,6]] ["a","b"] [1,2] [] [["sub",1]] [1,2] [1] [["own",0]] [1,2,3] [0.5,-0] [1,2] [1,2,3] [0,1,2] [["1"],["2"]] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError 
    tail: [1,"picked"] [undefined,"picked"] [1.5,"picked"] ["a","picked"] [1,"picked"] [undefined,"picked"] [undefined,"picked"] [1,"picked"] [1,"picked"] ["a","picked"] [1,"picked"] ["getter","picked"] ["own","picked"] [7,"picked"] ["sub","picked"] TypeError [1,"picked"] ["x","picked"] ["é","picked"] [undefined,"picked"] [1,"picked"] [undefined,"picked"] [[1,2],"picked"] [1,"picked"] [[1,1],"picked"] [["k","v"],"picked"] [undefined,"picked"] ["k","picked"] [1.5,"picked"] [["k","v"],"picked"] [[1,1],"picked"] [2,"picked"] [undefined,"picked"] [2,"picked"] [0,"picked"] [[0,5],"picked"] ["a","picked"] [1,"picked"] [undefined,"picked"] [["sub",1],"picked"] [1,"picked"] [1,"picked"] [["own",0],"picked"] [1,"picked"] [0.5,"picked"] [1,"picked"] [1,"picked"] [0,"picked"] [["1"],"picked"] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError own return
    letClosureHead: [1,true] "none" [1.5,true] ["a",true] [1,true] [undefined,true] [undefined,true] [1,true] [1,true] ["a",true] [1,true] ["getter",true] ["own",true] [7,true] ["sub",true] TypeError [1,true] ["x",true] ["é",true] "none" [1,true] "none" [[1,2],true] [1,true] [[1,1],true] [["k","v"],true] "none" ["k",true] [1.5,true] [["k","v"],true] [[1,1],true] [2,true] "none" [2,true] [0,true] [[0,5],true] ["a",true] [1,true] "none" [["sub",1],true] [1,true] [1,true] [["own",0],true] [1,true] [0.5,true] [1,true] [1,true] [0,true] [["1"],true] TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError own return
    protocol ["open","next",0,"next",1,"next"] | ["open","next",0,"next",1,"return0"] | ["open","next",0,"return0","t"] | ["open","next","return0","\"t\""] | ["open","next","return0","EvalError"] | ["open","next","return0","TypeError"] | ["open","next",0,"next","RangeError"] | ["r",["open","next","open","next","return0","return0"]] | ["open","next","y1","01","close","next","y1","11","close","next"] | ["y1","b1","y2","b2","end","close"] | ["open","next","return0","set0"] | ["open","next","return0","TypeError"] | [1,2,3,4]
    changes [1,2,3,10,20,30] | [1,2] | [[1],[9]] | [1,"s",2.5] | [1,"g",3] | [1,2,undefined] | [1,3] | 101 | [1,2,3] | [3,2,3] | [1,2,3] | [1,3] | [[1,2,3,4,5,6,7,8],0] | [1,6,11] | [1,3] | [300,1] | [1,1,2,"new",3,1,4,"new",5,1] | [[[1,1],[2,2],[3,"a"],[4,"a"],[5,"a"],[6,"a"],[7,"a"],[8,"a"],[9,"a"],[10,"a"]],0] | [1,2,2,2,2,2] | 100 | [1,{value:2,done:false},3,{value:4,done:false}] | [[1,2,3,4],{value:undefined,done:true}] | [[[1,2],{value:[3,4],done:false},[5,6],{value:undefined,done:true}],{value:undefined,done:true}] | [1,2,3] | [1,2,3] | [1,2,3,"ret"] | [[1,2],[3,4],"ret"]
    change none [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change arrayIterator TypeError after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change mapIterator [1,2,1,["p",0],"p",0,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change setIterator [1,2,1,[1,2],[3,4],1,2,1,3,"p",[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change arrayNext [[1],[2],[1],[[1,2],undefined],[[3,4],undefined],[[1,2]],[undefined],[1,2],[3,4],[5],[6],[[0,7]],[[1,undefined]],[[2,8]],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change mapNext [1,2,1,[[1,2]],[[3,4]],[1,2],undefined,[1],[3],5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change setNext [1,2,1,[1,2],[3,4],1,2,1,3,[5],[6],[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change sameNext [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    return 1
    return 1
    change arrayReturn [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    return 2
    change mapReturn [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    return 3
    change setReturn [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    return 4
    return 4
    return 4
    return 4
    change iteratorReturn [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    return 5
    change objectReturn TypeError after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change index [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,"index 1"],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change extra [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    return 6
    change proto [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change noNext TypeError after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change none [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"] after [1,2,1,[1,2],[3,4],1,2,1,3,5,6,[0,7],[1,undefined],[2,8],"a","b"]
    change in the body [1,2,3] | [1,2,3] | [1,2,3] | [[1,2],[3,4],[5,6]] | [[1,2],[3,4],[5,6]] | [[1,2],[3,4],[5,6]] | [1,2,3] | [1,2,3] | [1,2,3]
    large 479161 | 652580.5 | 16298 | 624615 | 320292 | 670271 | 283751 | 26812 | [1500,["k0",[0]],["k700",[700]],["k1499",[1499]]] | 500 | "RangeError" | 241798
    """#

// The iterators that need a step of their own (`LLP 0003#iteration-in-c`): typed arrays of all kinds, also with
// buffers that change during the loop, the functions that make array iterators, and script iterators with all
// kinds of `next` functions and results. The last loops are in the code of the script itself. The expected
// string comes from Node.js.
private let iteratorStepScript = #"""
    const out = [];
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : Array.isArray(v) ? "[" + v.map(str).join() + "]" : typeof v === "bigint" ? v + "n" : v !== null && typeof v === "object" ? "{" + Object.keys(v).map((k) => k + ":" + str(v[k])).join() + "}" : Object.is(v, -0) ? "-0" : typeof v === "function" ? "fn" : typeof v === "symbol" ? "symbol" : String(v);
    const t = (f) => { try { return str(f()); } catch (e) { return e && e.name || "thrown " + str(e); } };
    const junk = (n) => { let s = ""; for (let i = 0; i < n; i++) { s = [i, { i }, "x" + i, i + 0.5].join() + s.length; } return s; };
    const kinds = [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array, BigInt64Array, BigUint64Array];
    const fill = (K, ...v) => K.from(v, K === BigInt64Array || K === BigUint64Array ? (x) => BigInt(Math.trunc(x)) : (x) => x);

    // Typed arrays of all kinds in one loop of each form.
    const forms = {
      values: (v) => { const r = []; for (const x of v) r.push(x); return r; },
      keys: (v) => { const r = []; for (const x of v.keys()) r.push(x); return r; },
      entries: (v) => { const r = []; for (const e of v.entries()) { junk(1); r.push(e); } return r; },
      pattern: (v) => { const r = []; for (const [i, x] of v.entries()) r.push(i, x); return r; },
      capture: (v) => { const r = []; for (const x of v) r.push(() => x); return r.map((f) => f()); },
      control: (v) => { const r = []; for (const x of v) { try { if (x == 2) continue; if (r.length > 1) break; r.push(x); } finally { r.push("f"); } } return r; },
      nested: (v) => { let n = 0; for (const x of v) for (const y of v) n += Number(x) * 3 + Number(y); return n; },
      same: (v) => { const it = v.values(), r = []; for (const x of it) { r.push(x, it.next().value); } return [r, it.next()]; },
      write: (v) => { const r = []; for (const x of v) { r.push(x); v[v.length - 1] = x; } return r; },
      generator: (v) => [...(function* () { for (const x of v) yield [x]; })()],
    };
    for (let round = 0; round < 3; round++) for (const name in forms) {
      const line = name + " " + kinds.map((K) => t(() => forms[name](fill(K, 1, 2, -3.5, 300, 5e9)))).join(" ") + " " + t(() => forms[name](new Uint8Array(0))) + " " + t(() => forms[name](fill(Int32Array, 1, 2, 3, 4).subarray(1, 3)));
      if (round === 0) out.push(line); else if (!out.includes(line)) out.push(name + " differs in round " + round);
    }

    // The buffer or the iterator changes in the body.
    const during = (make, change, limit = 6) => { const r = [], v = make(); try { for (const x of v) { r.push(x); change(v, r); if (r.length > limit) break; } } catch (e) { r.push(e.name); } return r; };
    const resizable = (n, max, ...a) => { const b = new ArrayBuffer(n, { maxByteLength: max }), w = new Uint8Array(b, ...a); for (let i = 0; i < w.length; i++) w[i] = i + 1; return w; };
    const buffers = [
      () => during(() => new Uint8Array([1, 2, 3]), (v) => v.buffer.transfer()), () => during(() => new Uint8Array([1, 2, 3]), (v, r) => { if (r.length === 3) v.buffer.transfer(); }), () => during(() => resizable(4, 8), (v, r) => { if (r.length === 2) v.buffer.resize(6); }), () => during(() => resizable(4, 8), (v, r) => { if (r.length === 2) v.buffer.resize(1); }),
      () => during(() => resizable(4, 8, 0, 3), (v, r) => { if (r.length === 2) v.buffer.resize(3); }), () => during(() => resizable(4, 8, 1, 3), (v, r) => { if (r.length === 1) v.buffer.resize(2); }), () => during(() => resizable(4, 8, 2), (v, r) => { if (r.length === 1) v.buffer.resize(1); }), () => during(() => new Float64Array([0.5, NaN, -0]), (v, r) => { v[2] = r.length; }),
      () => during(() => new Uint8Array([1, 2, 3]), (v) => { Object.setPrototypeOf(v, null); }), () => during(() => new Uint8Array([1, 2, 3]), (v) => { v.length2 = 1; Object.defineProperty(v, "length", { value: 1, configurable: true }); }), () => { const it = new Uint8Array([1, 2]).values(); for (const x of it); return [it.next(), it.next()]; }, () => { const it = new Uint8Array([1, 2, 3]).values(), r = []; for (const x of it) { r.push(x); break; } for (const x of it) r.push(x); return r; },
      () => during(() => new Uint8Array([1, 2, 3]).values(), (it, r) => { it.next = () => ({ value: "own", done: r.length > 4 }); }), () => during(() => new Uint8Array([1, 2, 3]).values(), (it) => { Object.setPrototypeOf(it, null); }), () => during(() => new Int16Array([1, 2, 3]).entries(), (it) => { it.extra = 1; }), () => during(() => { class T extends Uint8Array { *[Symbol.iterator]() { yield "sub"; } } return new T(2); }, () => {}),
      () => { const u = new Uint8Array([1, 2]), it = u.values(), r = []; for (const x of it) r.push(x); u.buffer.transfer(); return [r, it.next(), [...it]]; }, () => { const u = new Uint8Array([1, 2]), it = u.keys(); it.next(); u.buffer.transfer(); return it.next(); },
    ];
    for (let round = 0; round < 3; round++) { const line = "buffers " + buffers.map(t).join(" "); if (round === 0) out.push(line); else if (!out.includes(line)) out.push("buffers differ in round " + round); }

    // How iterators are made: `keys`, `values`, `entries`, and `[Symbol.iterator]` with all kinds of `this`, and changed typed arrays.
    const TypedArray = Object.getPrototypeOf(Uint8Array), typed = TypedArray.prototype, methods = ["keys", "values", "entries", Symbol.iterator];
    const receivers = [() => [1, , 3], () => new Uint8Array([1, 2]), () => ({ length: 2, 0: "a", 1: "b" }), () => ({}), () => "xy", () => new String("st"), () => 5, () => null, () => undefined, () => new Proxy([1, 2], {}), () => (function () { return arguments; })(1, 2), () => new Set([1]), () => () => 1, () => { const u = new Uint8Array(3); u.buffer.transfer(); return u; }, () => { const u = resizable(3, 8); u.buffer.resize(1); return u; }, () => resizable(3, 8, 0, 2), () => { const u = resizable(3, 8, 0, 2); u.buffer.resize(1); return u; }, () => new BigInt64Array([1n, 2n]), () => new DataView(new ArrayBuffer(2)), () => Object.assign(new Int8Array([4]), { x: 1 }), () => typed, () => Object.create(new Uint8Array([1]))];
    const nexts = (it) => { const r = [Object.getPrototypeOf(it) === Object.getPrototypeOf([].values())]; for (let i = 0; i < 4; i++) { const s = it.next(); r.push(s.value, s.done); } return r; };
    for (let round = 0; round < 3; round++) for (const [name, proto] of [["Array", Array.prototype], ["TypedArray", typed]]) for (const m of methods) {
      const line = name + " " + String(m) + " " + receivers.map((f) => t(() => typeof proto[m].call(f())) + t(() => nexts(proto[m].call(f())))).join(" ");
      if (round === 0) out.push(line); else if (!out.includes(line)) out.push(name + " " + String(m) + " differs in round " + round);
    }
    const reads = (v) => { const r = []; for (const x of v) r.push(x); const [a, , ...b] = v; let c, d; [c, d = 9] = v; return [r, [...v], Array.from(v), a, b, c, d, Math.max(...v), new Set(v).size, new Float32Array(v).length]; };
    const swap = (o, k, d, f) => { const old = Object.getOwnPropertyDescriptor(o, k); Object.defineProperty(o, k, { configurable: true, ...d }); try { return f(); } finally { if (old) Object.defineProperty(o, k, old); else delete o[k]; } };
    const two = { value: function* () { yield 7; yield 8; } };
    const changed = [
      () => reads(new Uint8Array([1, 2, 3])), () => reads(Object.defineProperty(new Uint8Array(1), Symbol.iterator, two)), () => { class T extends Int16Array { *[Symbol.iterator]() { yield 5; } } return reads(new T(2)); }, () => { class T extends Int16Array {} return reads(new T([5, 6])); }, () => reads(Object.setPrototypeOf(new Uint8Array(2), { [Symbol.iterator]: two.value })), () => reads(Object.setPrototypeOf(new Uint8Array(2), Float64Array.prototype)), () => reads(Object.setPrototypeOf(new Uint8Array(2), null)),
      () => swap(Uint8Array.prototype, Symbol.iterator, two, () => [reads(new Uint8Array([1, 2, 3])), reads(new Int8Array([1, 2]))]), () => swap(typed, Symbol.iterator, two, () => reads(new Uint8Array([1, 2, 3]))), () => swap(typed, Symbol.iterator, { get: () => two.value }, () => reads(new Uint8Array([1, 2, 3]))), () => swap(typed, Symbol.iterator, { value: undefined }, () => { for (const x of new Uint8Array(1)); }), () => swap(typed, "values", two, () => reads(new Uint8Array([1, 2, 3]))),
      () => swap(Object.getPrototypeOf([].values()), "next", { value: function () { return { value: "n", done: this.n = !this.n }; } }, () => reads(new Uint8Array([1, 2, 3]))), () => reads(resizable(3, 8)), () => reads(resizable(3, 8, 1, 2)), () => { const u = new Uint8Array(3); u.buffer.transfer(); return reads(u); },
    ];
    for (let round = 0; round < 3; round++) for (const i in changed) { const line = "changed " + i + " " + t(changed[i]); if (round === 0) out.push(line); else if (!out.includes(line)) out.push("changed " + i + " differs in round " + round); }

    // Script iterators: all kinds of `next` functions and results.
    const log = [];
    const iter = (next, more) => ({ [Symbol.iterator]() { return { next, i: 0, return() { log.push("return"); return {}; }, ...more }; } });
    class Range { #i = 0; #n; constructor(n) { this.#n = n; } [Symbol.iterator]() { return this; } next() { return this.#i < this.#n ? { value: this.#i++, done: false } : { value: "last", done: true }; } }
    class Tree { constructor(l, v, r) { this.l = l; this.v = v; this.r = r; } *walk() { if (this.l) yield* this.l; yield this.v; if (this.r) yield* this.r; } [Symbol.iterator]() { const s = [], push = (n) => { for (; n; n = n.l) s.push(n); }; push(this); return { next: () => { const n = s.pop(); if (!n) return { done: true, value: undefined }; push(n.r); return { done: false, value: n.v }; } }; } }
    const tree = (d) => d ? new Tree(tree(d - 1), d, tree(d - 1)) : null;
    const upTo = (n, f) => iter(function () { const i = this.i++; return f(i, i >= n, this); });
    const iterators = {
      range: () => new Range(4), tree: () => tree(3), shapes: () => upTo(5, (i, done) => i === 0 ? { done, value: i } : i === 1 ? { value: i, done } : i === 2 ? { x: 1, done, value: i } : i === 3 ? { value: i } : { done, value: i, y: 2 }),
      truthy: () => upTo(3, (i, done) => ({ done: done ? "yes" : i ? 0 : "", value: [i] })), noValue: () => upTo(2, (i, done) => ({ done })), empty: () => upTo(0, () => ({ done: 1 })), getters: () => upTo(2, (i, done) => ({ get done() { log.push("done"); return done; }, get value() { log.push("value"); junk(1); return i; } })),
      inherited: () => upTo(2, (i, done) => Object.create({ done, value: "i" + i })), fnResult: () => upTo(2, (i, done) => Object.assign(() => 1, { done, value: i })), arrayResult: () => upTo(2, (i, done) => Object.assign([i], { done, value: i })), proxyResult: () => upTo(2, (i, done) => new Proxy({ done, value: i }, {})), frozen: () => upTo(2, (i, done) => Object.freeze({ done, value: i })),
      sameResult: () => { const o = { value: 0, done: false }; return upTo(3, (i, done) => { o.value = i; o.done = done; return o; }); }, throwsNow: () => upTo(0, () => { throw new RangeError("now"); }), throwsLater: () => upTo(9, (i, done) => { if (i === 2) throw "later"; return { done, value: i }; }),
      number: () => upTo(3, (i, done) => i === 1 ? 1 : { done, value: i }), string: () => upTo(3, (i, done) => i === 1 ? "s" : { done, value: i }), undefinedResult: () => upTo(3, (i, done) => i === 1 ? undefined : { done, value: i }), nullResult: () => upTo(3, () => null), symbol: () => upTo(3, () => Symbol()), bigint: () => upTo(3, () => 1n),
      doneThrows: () => upTo(3, () => ({ get done() { throw new EvalError("done"); } })), valueThrows: () => upTo(3, () => ({ done: false, get value() { throw new EvalError("value"); } })), args: () => iter(function () { log.push("args" + arguments.length); return { done: this.i++ > 1, value: arguments[0] }; }), allocates: () => upTo(3, (i, done) => { junk(3); return { done, value: { s: junk(1) + i } }; }),
      bound: () => iter(function () { return { done: this.i++ > 1, value: this.i }; }.bind({ i: 0 })), native: () => iter(Map.prototype.entries), nativeNext: () => { const a = [1, 2].values(); return { [Symbol.iterator]: () => ({ next: a.next.bind(a) }) }; }, wrongThis: () => ({ [Symbol.iterator]: () => ({ next: [].values().next }) }), proxyNext: () => iter(new Proxy(function () { return { done: this.i++ > 1, value: this.i }; }, {})),
      classNext: () => iter(class {}), noNext: () => iter(undefined), numberNext: () => iter(5), getterNext: () => ({ [Symbol.iterator]: () => ({ i: 0, get next() { log.push("get next"); return function () { return { done: this.i++ > 1, value: this.i }; }; } }) }), changedNext: () => iter(function () { this.next = null; return { done: this.i++ > 2, value: this.i }; }),
      generatorNext: () => iter(function* () { yield 1; }), asyncNext: () => iter(async () => ({ done: true })), wrapped: () => { const g = (function* () { try { yield* [1, 2, 3]; } finally { log.push("closed"); } })(); return { [Symbol.iterator]: () => ({ next: () => g.next(), return: () => g.return() }) }; }, nestedLoop: () => upTo(3, (i, done) => { let s = 0; for (const x of new Range(i + 2)) s += x; return { done, value: s }; }), deep: () => { const wrap = (v, d) => d ? wrap({ [Symbol.iterator]() { const it = v[Symbol.iterator](); return { next: () => it.next() }; } }, d - 1) : v; return wrap([1, 2, 3], 40); },
    };
    const uses = {
      collect: (v) => { const r = []; for (const x of v) { r.push(x); if (r.length > 5) break; } return r; },
      body: (v) => { const r = []; for (const x of v) { junk(1); if (r.length === 1) { r.push("skip"); continue; } if (r.length > 3) return r; r.push([x]); } return [r, "end"]; },
      pattern: (v) => { const [a, , b = "d"] = v; return [a, b]; },
      delegate: (v) => { const g = (function* () { return [yield* v, "result"]; })(), r = []; for (let i = 0; i < 6; i++) { const s = g.next("arg" + i); r.push(s.value); if (s.done) break; } return r; },
    };
    for (let round = 0; round < 3; round++) for (const use in uses) for (const name in iterators) {
      const result = t(() => uses[use](iterators[name]())), line = use + " " + name + " " + result + " " + log.splice(0).join();
      if (round === 0) out.push(line); else if (!out.includes(line)) out.push(use + " " + name + " differs in round " + round);
    }

    // The body uses up the iterator, changes its source, or makes the source longer after the end.
    const sources = {
      array: [() => [1, 2, 3], (v, x) => v.push(x)], doubles: [() => [1.5, 2.5, 3.5], (v, x) => v.push(x + 0.25)], holes: [() => [1, , 3], (v) => { v.length += 2; }], set: [() => new Set([1, 2, 3]), (v, x) => v.add([x])], map: [() => new Map([[1, 2], [3, 4], [5, 6]]), (v, x) => v.set([x], x)],
      bytes: [() => new Uint8Array([1, 2, 3]), (v, x) => { v[2] = 9; }], string: [() => "a😀b", () => {}], script: [() => new Range(3), () => {}], generator: [() => (function* () { yield 1; yield 2; yield 3; })(), () => {}],
    };
    const bodies = {
      rest: (it, v, add, r) => { for (const x of it) { r.push(x); if (r.length === 2) r.push([...it]); } },
      first: (it, v, add, r) => { for (const x of it) r.push(x, [...it]); },
      inner: (it, v, add, r) => { for (const x of it) { for (const y of it) r.push([x, y]); r.push("end"); } },
      after: (it, v, add, r) => { for (const x of it) r.push(x); add(v, 5); r.push(it.next().done); for (const x of it) r.push("no"); r.push([...it]); },
      longer: (it, v, add, r) => { for (const x of it) { r.push(x); if (r.length < 6) add(v, r.length); } },
      length: (it, v, add, r) => { for (const x of it) { r.push(x); if (Array.isArray(v) && r.length === 1) { v.length = 6; v[7] = 0.5; } } },
      short: (it, v, add, r) => { for (const x of it) { r.push(x); if (Array.isArray(v)) v.length = 1; else if (v.clear) v.clear(); add(v, 1); if (r.length > 4) break; } r.push(it.next().done); },
      again: (it, v, add, r) => { for (let i = 0; i < 3; i++) { for (const x of it) { r.push(x); if (i === 0) break; } r.push("loop"); } },
    };
    for (let round = 0; round < 3; round++) for (const b in bodies) for (const s in sources) {
      const [make, add] = sources[s], line = "body " + b + " " + s + " " + t(() => { const v = make(), r = []; bodies[b](v[Symbol.iterator](), v, add, r); return [r, v instanceof Map ? [...v] : v instanceof Set ? [...v] : 0]; });
      if (round === 0) out.push(line); else if (!out.includes(line)) out.push("body " + b + " " + s + " differs in round " + round);
    }

    // Loops in the code of the script itself, which has a different form in AOT code.
    let sum = 0, text = "";
    const list = Array.from({ length: 300 }, (_, i) => i % 7 ? i : i + 0.5), map = new Map(list.map((x, i) => ["k" + i, x]));
    for (const x of list) sum += x;
    for (const x of new Set(list)) { if (x % 3 === 0) continue; sum += x; }
    for (const [k, v] of map) { sum += v * k.length; if (v === 200) map.delete("k201"); }
    for (const v of map.values()) { if (v > 250) break; sum -= v; }
    for (const x of new Float32Array(list)) sum += x;
    for (const x of new Uint8Array(list).keys()) sum += x;
    for (const x of new Range(50)) for (const y of new Range(x % 5)) sum += y;
    for (const x of tree(4)) text += x;
    for (const c of "añ😀z") text = c + text;
    for (const x of (function* () { yield 1; yield* [2, 3]; })()) text += x;
    try { for (const x of list) { for (const y of [x, x + 1]) { if (y > 20) throw "stop " + y; sum += y; } } } catch (e) { text += e; }
    for (var last of [1, 2, 3]) { const f = () => last; last = [f()]; }
    out.push("script " + sum + " " + text + " " + str(last));
    {
      const callAll = () => { let s = 0; const depth = (n) => { let r = 0; for (const x of new Range(1)) r += n ? depth(n - 1) : 1; return r; }; for (const x of new Range(3000)) s += x; return [s, depth(300)]; };
      out.push("many " + t(callAll));
      const endless = () => { for (const x of { [Symbol.iterator]: () => ({ next: endless }) }); };
      out.push("too deep " + t(endless));
    }
    out.join("\n");
    """#

private let iteratorStepExpected = #"""
    values [1,2,-3,44,0] [1,2,253,44,0] [1,2,0,255,255] [1,2,-3,300,-3584] [1,2,65533,300,61952] [1,2,-3,300,705032704] [1,2,4294967293,300,705032704] [1,2,-3.5,300,5000000000] [1,2,-3.5,300,5000000000] [1n,2n,-3n,300n,5000000000n] [1n,2n,18446744073709551613n,300n,5000000000n] [] [2,3]
    keys [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [0,1,2,3,4] [] [0,1]
    entries [[0,1],[1,2],[2,-3],[3,44],[4,0]] [[0,1],[1,2],[2,253],[3,44],[4,0]] [[0,1],[1,2],[2,0],[3,255],[4,255]] [[0,1],[1,2],[2,-3],[3,300],[4,-3584]] [[0,1],[1,2],[2,65533],[3,300],[4,61952]] [[0,1],[1,2],[2,-3],[3,300],[4,705032704]] [[0,1],[1,2],[2,4294967293],[3,300],[4,705032704]] [[0,1],[1,2],[2,-3.5],[3,300],[4,5000000000]] [[0,1],[1,2],[2,-3.5],[3,300],[4,5000000000]] [[0,1n],[1,2n],[2,-3n],[3,300n],[4,5000000000n]] [[0,1n],[1,2n],[2,18446744073709551613n],[3,300n],[4,5000000000n]] [] [[0,2],[1,3]]
    pattern [0,1,1,2,2,-3,3,44,4,0] [0,1,1,2,2,253,3,44,4,0] [0,1,1,2,2,0,3,255,4,255] [0,1,1,2,2,-3,3,300,4,-3584] [0,1,1,2,2,65533,3,300,4,61952] [0,1,1,2,2,-3,3,300,4,705032704] [0,1,1,2,2,4294967293,3,300,4,705032704] [0,1,1,2,2,-3.5,3,300,4,5000000000] [0,1,1,2,2,-3.5,3,300,4,5000000000] [0,1n,1,2n,2,-3n,3,300n,4,5000000000n] [0,1n,1,2n,2,18446744073709551613n,3,300n,4,5000000000n] [] [0,2,1,3]
    capture [1,2,-3,44,0] [1,2,253,44,0] [1,2,0,255,255] [1,2,-3,300,-3584] [1,2,65533,300,61952] [1,2,-3,300,705032704] [1,2,4294967293,300,705032704] [1,2,-3.5,300,5000000000] [1,2,-3.5,300,5000000000] [1n,2n,-3n,300n,5000000000n] [1n,2n,18446744073709551613n,300n,5000000000n] [] [2,3]
    control [1,"f","f","f"] [1,"f","f","f"] [1,"f","f","f"] [1,"f","f","f"] [1,"f","f","f"] [1,"f","f","f"] [1,"f","f","f"] [1,"f","f","f"] [1,"f","f","f"] [1n,"f","f","f"] [1n,"f","f","f"] [] ["f",3,"f"]
    nested 880 6000 10260 -65680 2555760 14100660080 100000006000 100000005990 100000005990 100000006000 368934881574191100000 0 40
    same [[1,2,-3,44,0,undefined],{value:undefined,done:true}] [[1,2,253,44,0,undefined],{value:undefined,done:true}] [[1,2,0,255,255,undefined],{value:undefined,done:true}] [[1,2,-3,300,-3584,undefined],{value:undefined,done:true}] [[1,2,65533,300,61952,undefined],{value:undefined,done:true}] [[1,2,-3,300,705032704,undefined],{value:undefined,done:true}] [[1,2,4294967293,300,705032704,undefined],{value:undefined,done:true}] [[1,2,-3.5,300,5000000000,undefined],{value:undefined,done:true}] [[1,2,-3.5,300,5000000000,undefined],{value:undefined,done:true}] [[1n,2n,-3n,300n,5000000000n,undefined],{value:undefined,done:true}] [[1n,2n,18446744073709551613n,300n,5000000000n,undefined],{value:undefined,done:true}] [[],{value:undefined,done:true}] [[2,3],{value:undefined,done:true}]
    write [1,2,-3,44,44] [1,2,253,44,44] [1,2,0,255,255] [1,2,-3,300,300] [1,2,65533,300,300] [1,2,-3,300,300] [1,2,4294967293,300,300] [1,2,-3.5,300,300] [1,2,-3.5,300,300] [1n,2n,-3n,300n,300n] [1n,2n,18446744073709551613n,300n,300n] [] [2,2]
    generator [[1],[2],[-3],[44],[0]] [[1],[2],[253],[44],[0]] [[1],[2],[0],[255],[255]] [[1],[2],[-3],[300],[-3584]] [[1],[2],[65533],[300],[61952]] [[1],[2],[-3],[300],[705032704]] [[1],[2],[4294967293],[300],[705032704]] [[1],[2],[-3.5],[300],[5000000000]] [[1],[2],[-3.5],[300],[5000000000]] [[1n],[2n],[-3n],[300n],[5000000000n]] [[1n],[2n],[18446744073709551613n],[300n],[5000000000n]] [] [[2],[3]]
    buffers [1,"TypeError"] [1,2,3,"TypeError"] [1,2,3,4,0,0] [1,2] [1,2,3] [1,"TypeError"] [1,"TypeError"] [0.5,NaN,2] [1,2,3] [1,2,3] [{value:undefined,done:true},{value:undefined,done:true}] [1,2,3] [1,2,3] [1,2,3] [[0,1],[1,2],[2,3]] ["sub"] [[1,2],{value:undefined,done:true},[]] TypeError
    Array keys "object"[true,0,false,1,false,2,false,undefined,true] "object"[true,0,false,1,false,undefined,true,undefined,true] "object"[true,0,false,1,false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,0,false,1,false,undefined,true,undefined,true] "object"[true,0,false,1,false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError "object"[true,0,false,1,false,undefined,true,undefined,true] "object"[true,0,false,1,false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"TypeError "object"[true,0,false,undefined,true,undefined,true,undefined,true] "object"[true,0,false,1,false,undefined,true,undefined,true] "object"TypeError "object"[true,0,false,1,false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,0,false,undefined,true,undefined,true,undefined,true] "object"TypeError "object"TypeError
    Array values "object"[true,1,false,undefined,false,3,false,undefined,true] "object"[true,1,false,2,false,undefined,true,undefined,true] "object"[true,"a",false,"b",false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,"x",false,"y",false,undefined,true,undefined,true] "object"[true,"s",false,"t",false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError "object"[true,1,false,2,false,undefined,true,undefined,true] "object"[true,1,false,2,false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"TypeError "object"[true,1,false,undefined,true,undefined,true,undefined,true] "object"[true,1,false,2,false,undefined,true,undefined,true] "object"TypeError "object"[true,1n,false,2n,false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,4,false,undefined,true,undefined,true,undefined,true] "object"TypeError "object"TypeError
    Array entries "object"[true,[0,1],false,[1,undefined],false,[2,3],false,undefined,true] "object"[true,[0,1],false,[1,2],false,undefined,true,undefined,true] "object"[true,[0,"a"],false,[1,"b"],false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,[0,"x"],false,[1,"y"],false,undefined,true,undefined,true] "object"[true,[0,"s"],false,[1,"t"],false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError "object"[true,[0,1],false,[1,2],false,undefined,true,undefined,true] "object"[true,[0,1],false,[1,2],false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"TypeError "object"[true,[0,1],false,undefined,true,undefined,true,undefined,true] "object"[true,[0,1],false,[1,2],false,undefined,true,undefined,true] "object"TypeError "object"[true,[0,1n],false,[1,2n],false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,[0,4],false,undefined,true,undefined,true,undefined,true] "object"TypeError "object"TypeError
    Array Symbol(Symbol.iterator) "object"[true,1,false,undefined,false,3,false,undefined,true] "object"[true,1,false,2,false,undefined,true,undefined,true] "object"[true,"a",false,"b",false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,"x",false,"y",false,undefined,true,undefined,true] "object"[true,"s",false,"t",false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError "object"[true,1,false,2,false,undefined,true,undefined,true] "object"[true,1,false,2,false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"TypeError "object"[true,1,false,undefined,true,undefined,true,undefined,true] "object"[true,1,false,2,false,undefined,true,undefined,true] "object"TypeError "object"[true,1n,false,2n,false,undefined,true,undefined,true] "object"[true,undefined,true,undefined,true,undefined,true,undefined,true] "object"[true,4,false,undefined,true,undefined,true,undefined,true] "object"TypeError "object"TypeError
    TypedArray keys TypeErrorTypeError "object"[true,0,false,1,false,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError "object"[true,0,false,undefined,true,undefined,true,undefined,true] "object"[true,0,false,1,false,undefined,true,undefined,true] TypeErrorTypeError "object"[true,0,false,1,false,undefined,true,undefined,true] TypeErrorTypeError "object"[true,0,false,undefined,true,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError
    TypedArray values TypeErrorTypeError "object"[true,1,false,2,false,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError "object"[true,1,false,undefined,true,undefined,true,undefined,true] "object"[true,1,false,2,false,undefined,true,undefined,true] TypeErrorTypeError "object"[true,1n,false,2n,false,undefined,true,undefined,true] TypeErrorTypeError "object"[true,4,false,undefined,true,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError
    TypedArray entries TypeErrorTypeError "object"[true,[0,1],false,[1,2],false,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError "object"[true,[0,1],false,undefined,true,undefined,true,undefined,true] "object"[true,[0,1],false,[1,2],false,undefined,true,undefined,true] TypeErrorTypeError "object"[true,[0,1n],false,[1,2n],false,undefined,true,undefined,true] TypeErrorTypeError "object"[true,[0,4],false,undefined,true,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError
    TypedArray Symbol(Symbol.iterator) TypeErrorTypeError "object"[true,1,false,2,false,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError TypeErrorTypeError "object"[true,1,false,undefined,true,undefined,true,undefined,true] "object"[true,1,false,2,false,undefined,true,undefined,true] TypeErrorTypeError "object"[true,1n,false,2n,false,undefined,true,undefined,true] TypeErrorTypeError "object"[true,4,false,undefined,true,undefined,true,undefined,true] TypeErrorTypeError TypeErrorTypeError
    changed 0 [[1,2,3],[1,2,3],[1,2,3],1,[3],1,2,3,3,3]
    changed 1 [[7,8],[7,8],[7,8],7,[],7,8,8,2,1]
    changed 2 [[5],[5],[5],5,[],5,9,5,1,2]
    changed 3 [[5,6],[5,6],[5,6],5,[],5,6,6,2,2]
    changed 4 [[7,8],[7,8],[7,8],7,[],7,8,8,2,2]
    changed 5 [[0,0],[0,0],[0,0],0,[],0,0,0,1,2]
    changed 6 TypeError
    changed 7 [[[7,8],[7,8],[7,8],7,[],7,8,8,2,3],[[1,2],[1,2],[1,2],1,[],1,2,2,2,2]]
    changed 8 [[7,8],[7,8],[7,8],7,[],7,8,8,2,3]
    changed 9 [[7,8],[7,8],[7,8],7,[],7,8,8,2,3]
    changed 10 TypeError
    changed 11 [[1,2,3],[1,2,3],[1,2,3],1,[3],1,2,3,3,3]
    changed 12 [[],[],[],undefined,[],undefined,9,-Infinity,0,0]
    changed 13 [[1,2,3],[1,2,3],[1,2,3],1,[3],1,2,3,3,3]
    changed 14 [[1,2],[1,2],[1,2],1,[],1,2,2,2,2]
    changed 15 TypeError
    collect range [0,1,2,3] 
    collect tree [1,2,1,3,1,2] 
    collect shapes [0,1,2,3,4] 
    collect truthy [[0],[1],[2]] 
    collect noValue [undefined,undefined] 
    collect empty [] 
    collect getters [0,1] done,value,done,value,done
    collect inherited ["i0","i1"] 
    collect fnResult [0,1] 
    collect arrayResult [0,1] 
    collect proxyResult [0,1] 
    collect frozen [0,1] 
    collect sameResult [0,1,2] 
    collect throwsNow RangeError 
    collect throwsLater thrown "later" 
    collect number TypeError 
    collect string TypeError 
    collect undefinedResult TypeError 
    collect nullResult TypeError 
    collect symbol TypeError 
    collect bigint TypeError 
    collect doneThrows EvalError 
    collect valueThrows EvalError 
    collect args [undefined,undefined] args0,args0,args0
    collect allocates [{s:"0,[object Object],x0,0.500"},{s:"0,[object Object],x0,0.501"},{s:"0,[object Object],x0,0.502"}] 
    collect bound [1,2] 
    collect native TypeError 
    collect nativeNext [1,2] 
    collect wrongThis TypeError 
    collect proxyNext [1,2] 
    collect classNext TypeError 
    collect noNext TypeError 
    collect numberNext TypeError 
    collect getterNext [1,2] get next
    collect changedNext [1,2,3] 
    collect generatorNext [undefined,undefined,undefined,undefined,undefined,undefined] return
    collect asyncNext [undefined,undefined,undefined,undefined,undefined,undefined] return
    collect wrapped [1,2,3] closed
    collect nestedLoop [1,3,6] 
    collect deep [1,2,3] 
    body range [[[0],"skip",[2],[3]],"end"] 
    body tree [[1],"skip",[1],[3]] 
    body shapes [[0],"skip",[2],[3]] return
    body truthy [[[[0]],"skip",[[2]]],"end"] 
    body noValue [[[undefined],"skip"],"end"] 
    body empty [[],"end"] 
    body getters [[[0],"skip"],"end"] done,value,done,value,done
    body inherited [[["i0"],"skip"],"end"] 
    body fnResult [[[0],"skip"],"end"] 
    body arrayResult [[[0],"skip"],"end"] 
    body proxyResult [[[0],"skip"],"end"] 
    body frozen [[[0],"skip"],"end"] 
    body sameResult [[[0],"skip",[2]],"end"] 
    body throwsNow RangeError 
    body throwsLater thrown "later" 
    body number TypeError 
    body string TypeError 
    body undefinedResult TypeError 
    body nullResult TypeError 
    body symbol TypeError 
    body bigint TypeError 
    body doneThrows EvalError 
    body valueThrows EvalError 
    body args [[[undefined],"skip"],"end"] args0,args0,args0
    body allocates [[[{s:"0,[object Object],x0,0.500"}],"skip",[{s:"0,[object Object],x0,0.502"}]],"end"] 
    body bound [[[1],"skip"],"end"] 
    body native TypeError 
    body nativeNext [[[1],"skip"],"end"] 
    body wrongThis TypeError 
    body proxyNext [[[1],"skip"],"end"] 
    body classNext TypeError 
    body noNext TypeError 
    body numberNext TypeError 
    body getterNext [[[1],"skip"],"end"] get next
    body changedNext [[[1],"skip",[3]],"end"] 
    body generatorNext [[undefined],"skip",[undefined],[undefined]] return
    body asyncNext [[undefined],"skip",[undefined],[undefined]] return
    body wrapped [[[1],"skip",[3]],"end"] closed
    body nestedLoop [[[1],"skip",[6]],"end"] 
    body deep [[[1],"skip",[3]],"end"] 
    pattern range [0,2] 
    pattern tree [1,1] 
    pattern shapes [0,2] return
    pattern truthy [[0],[2]] return
    pattern noValue [undefined,"d"] 
    pattern empty [undefined,"d"] 
    pattern getters [0,"d"] done,value,done,done
    pattern inherited ["i0","d"] 
    pattern fnResult [0,"d"] 
    pattern arrayResult [0,"d"] 
    pattern proxyResult [0,"d"] 
    pattern frozen [0,"d"] 
    pattern sameResult [0,2] return
    pattern throwsNow RangeError 
    pattern throwsLater thrown "later" 
    pattern number TypeError 
    pattern string TypeError 
    pattern undefinedResult TypeError 
    pattern nullResult TypeError 
    pattern symbol TypeError 
    pattern bigint TypeError 
    pattern doneThrows EvalError 
    pattern valueThrows EvalError 
    pattern args [undefined,"d"] args0,args0,args0
    pattern allocates [{s:"0,[object Object],x0,0.500"},{s:"0,[object Object],x0,0.502"}] return
    pattern bound [1,"d"] 
    pattern native TypeError 
    pattern nativeNext [1,"d"] 
    pattern wrongThis TypeError 
    pattern proxyNext [1,"d"] 
    pattern classNext TypeError 
    pattern noNext TypeError 
    pattern numberNext TypeError 
    pattern getterNext [1,"d"] get next
    pattern changedNext [1,3] return
    pattern generatorNext [undefined,"d"] return
    pattern asyncNext [undefined,"d"] return
    pattern wrapped [1,3] closed
    pattern nestedLoop [1,6] return
    pattern deep [1,3] 
    delegate range [0,1,2,3,["last","result"]] 
    delegate tree [1,2,1,3,1,2] 
    delegate shapes [0,1,2,3,4,[5,"result"]] 
    delegate truthy [[0],[1],[2],[[3],"result"]] 
    delegate noValue [undefined,undefined,[undefined,"result"]] 
    delegate empty [[undefined,"result"]] 
    delegate getters [0,1,[2,"result"]] done,value,done,done,value,done,done,value
    delegate inherited ["i0","i1",["i2","result"]] 
    delegate fnResult [0,1,[2,"result"]] 
    delegate arrayResult [0,1,[2,"result"]] 
    delegate proxyResult [0,1,[2,"result"]] 
    delegate frozen [0,1,[2,"result"]] 
    delegate sameResult [0,1,2,[3,"result"]] 
    delegate throwsNow RangeError 
    delegate throwsLater thrown "later" 
    delegate number TypeError 
    delegate string TypeError 
    delegate undefinedResult TypeError 
    delegate nullResult TypeError 
    delegate symbol TypeError 
    delegate bigint TypeError 
    delegate doneThrows EvalError 
    delegate valueThrows EvalError 
    delegate args [undefined,"arg1",["arg2","result"]] args1,args1,args1
    delegate allocates [{s:"0,[object Object],x0,0.500"},{s:"0,[object Object],x0,0.501"},{s:"0,[object Object],x0,0.502"},[{s:"0,[object Object],x0,0.503"},"result"]] 
    delegate bound [1,2,[3,"result"]] 
    delegate native TypeError 
    delegate nativeNext [1,2,[undefined,"result"]] 
    delegate wrongThis TypeError 
    delegate proxyNext [1,2,[3,"result"]] 
    delegate classNext TypeError 
    delegate noNext TypeError 
    delegate numberNext TypeError 
    delegate getterNext [1,2,[3,"result"]] get next
    delegate changedNext [1,2,3,[4,"result"]] 
    delegate generatorNext [undefined,undefined,undefined,undefined,undefined,undefined] 
    delegate asyncNext [undefined,undefined,undefined,undefined,undefined,undefined] 
    delegate wrapped [1,2,3,[undefined,"result"]] closed
    delegate nestedLoop [1,3,6,[10,"result"]] 
    delegate deep [1,2,3,[undefined,"result"]] 
    body rest array [[1,2,[3]],0]
    body rest doubles [[1.5,2.5,[3.5]],0]
    body rest holes [[1,undefined,[3]],0]
    body rest set [[1,2,[3]],[1,2,3]]
    body rest map [[[1,2],[3,4],[[5,6]]],[[1,2],[3,4],[5,6]]]
    body rest bytes [[1,2,[3]],0]
    body rest string [["a","😀",["b"]],0]
    body rest script [[0,1,[2]],0]
    body rest generator [[1,2,[3]],0]
    body first array [[1,[2,3]],0]
    body first doubles [[1.5,[2.5,3.5]],0]
    body first holes [[1,[undefined,3]],0]
    body first set [[1,[2,3]],[1,2,3]]
    body first map [[[1,2],[[3,4],[5,6]]],[[1,2],[3,4],[5,6]]]
    body first bytes [[1,[2,3]],0]
    body first string [["a",["😀","b"]],0]
    body first script [[0,[1,2]],0]
    body first generator [[1,[2,3]],0]
    body inner array [[[1,2],[1,3],"end"],0]
    body inner doubles [[[1.5,2.5],[1.5,3.5],"end"],0]
    body inner holes [[[1,undefined],[1,3],"end"],0]
    body inner set [[[1,2],[1,3],"end"],[1,2,3]]
    body inner map [[[[1,2],[3,4]],[[1,2],[5,6]],"end"],[[1,2],[3,4],[5,6]]]
    body inner bytes [[[1,2],[1,3],"end"],0]
    body inner string [[["a","😀"],["a","b"],"end"],0]
    body inner script [[[0,1],[0,2],"end"],0]
    body inner generator [[[1,2],[1,3],"end"],0]
    body after array [[1,2,3,true,[]],0]
    body after doubles [[1.5,2.5,3.5,true,[]],0]
    body after holes [[1,undefined,3,true,[]],0]
    body after set [[1,2,3,true,[]],[1,2,3,[5]]]
    body after map [[[1,2],[3,4],[5,6],true,[]],[[1,2],[3,4],[5,6],[[5],5]]]
    body after bytes [[1,2,3,true,[]],0]
    body after string [["a","😀","b",true,[]],0]
    body after script [[0,1,2,true,[]],0]
    body after generator [[1,2,3,true,[]],0]
    body longer array [[1,2,3,1,2,3,4,5],0]
    body longer doubles [[1.5,2.5,3.5,1.25,2.25,3.25,4.25,5.25],0]
    body longer holes [[1,undefined,3,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined],0]
    body longer set [[1,2,3,[1],[2],[3],[4],[5]],[1,2,3,[1],[2],[3],[4],[5]]]
    body longer map [[[1,2],[3,4],[5,6],[[1],1],[[2],2],[[3],3],[[4],4],[[5],5]],[[1,2],[3,4],[5,6],[[1],1],[[2],2],[[3],3],[[4],4],[[5],5]]]
    body longer bytes [[1,2,9],0]
    body longer string [["a","😀","b"],0]
    body longer script [[0,1,2],0]
    body longer generator [[1,2,3],0]
    body length array [[1,2,3,undefined,undefined,undefined,undefined,0.5],0]
    body length doubles [[1.5,2.5,3.5,undefined,undefined,undefined,undefined,0.5],0]
    body length holes [[1,undefined,3,undefined,undefined,undefined,undefined,0.5],0]
    body length set [[1,2,3],[1,2,3]]
    body length map [[[1,2],[3,4],[5,6]],[[1,2],[3,4],[5,6]]]
    body length bytes [[1,2,3],0]
    body length string [["a","😀","b"],0]
    body length script [[0,1,2],0]
    body length generator [[1,2,3],0]
    body short array [[1,1,true],0]
    body short doubles [[1.5,1.25,true],0]
    body short holes [[1,undefined,undefined,true],0]
    body short set [[1,[1],[1],[1],[1],false],[[1]]]
    body short map [[[1,2],[[1],1],[[1],1],[[1],1],[[1],1],false],[[[1],1]]]
    body short bytes [[1,2,9,true],0]
    body short string [["a","😀","b",true],0]
    body short script [[0,1,2,true],0]
    body short generator [[1,2,3,true],0]
    body again array [[1,"loop",2,3,"loop","loop"],0]
    body again doubles [[1.5,"loop",2.5,3.5,"loop","loop"],0]
    body again holes [[1,"loop",undefined,3,"loop","loop"],0]
    body again set [[1,"loop",2,3,"loop","loop"],[1,2,3]]
    body again map [[[1,2],"loop",[3,4],[5,6],"loop","loop"],[[1,2],[3,4],[5,6]]]
    body again bytes [[1,"loop",2,3,"loop","loop"],0]
    body again string [["a","loop","😀","b","loop","loop"],0]
    body again script [[0,"loop",1,2,"loop","loop"],0]
    body again generator [[1,"loop","loop","loop"],0]
    script 309829 z😀ña121312141213121123stop 21 [3]
    many [4498500,1]
    too deep RangeError
    """#

nonisolated(unsafe) private var forOfSwiftCalls = 0
nonisolated(unsafe) private var forOfCallNative: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UInt64, UInt64, UnsafePointer<UInt64>?, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)!

@Suite("For-Of Loops")
struct ForOfLoopTests {
    @Test("loops match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan", "debugger statements"])
    func matchesNode(mode: String) throws {
        try check(forOfLoopScript, forOfLoopExpected, mode: mode)
    }

    @Test("steps of typed arrays and script iterators match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan", "debugger statements"])
    func iteratorSteps(mode: String) throws {
        try check(iteratorStepScript, iteratorStepExpected, mode: mode)
    }

    private func check(_ script: String, _ expected: String, mode: String) throws {
        let bytecode = try JSCompiler.compile(script, moduleName: "forofloop.js", debugStatements: mode == "debugger statements")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "forofloop.js")
                : try vm.loadModule(bytecode, sourceURL: "forofloop.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("a loop that does not end uses fuel", arguments: ["const a = [1]; for (const x of a) a.push(x);", "const s = new Set([1]); for (const x of s) { s.delete(x); s.add(x + 1); }", "const m = new Map([[1, 1]]); for (const [k, v] of m) { m.delete(k); m.set(k + 1, v); }", "const u = new Uint8Array(1e6); for (const x of u);", "for (const x of { [Symbol.iterator]: () => ({ next: () => ({ done: false }) }) });"])
    func fuel(loop: String) throws {
        let bytecode = try JSCompiler.compile("(function () { \(loop) })()", moduleName: "fuel.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for mode in ["interpreter", "JIT", "AOT"] {
            let vm = JSVM()
            vm.jitEnabled = mode == "JIT"
            vm.setFuelBudget(200_000)
            let loaded = try vm.loadModule(bytecode, sourceURL: "fuel.js")
            if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            do {
                _ = try vm.run(loaded)
                Issue.record("the loop ended, \(mode)")
            } catch VMError.outOfFuel {}
        }
    }

    @Test("AOT code does the next step at the end of the body")
    func generatedCode() throws {
        let bodies = ["for (const x of v) f(x);", "for (let x of v) { if (x) continue; f(() => x); }", "for (const [a, b] of v) f(a, b);", "for (const x of v) for (const y of x) { if (y) break; f(y); }", "for (o.x of v) f(o);", "try { for (const x of v) { try { f(x); } finally { f(1); } } } catch {}"]
        for body in bodies {
            let loops = body.components(separatedBy: " of ").count - 1
            for text in ["function g(v, f, o) { \(body) }", "(function () { let f, o; function g(v) { \(body) } f = g; })()"] {
                let code = try AOTEmitter.emitCModule(JSCompiler.compile(text, moduleName: "loops.js"))
                #expect(code.components(separatedBy: "ch_aot_for_of_array(vm, cage").count - 1 >= loops, "\(text)")
            }
        }
    }

    @Test("the steps of native and script iterators do not call Swift", arguments: ["interpreter", "JIT", "AOT"])
    func staysInC(mode: String) throws {
        let bytecode = try JSCompiler.compile(#"""
            const list = [1, 2, 3], map = new Map([[1, 2], [3, 4]]), set = new Set(list), bytes = new Uint8Array(list), doubles = new Float64Array(list);
            const script = { [Symbol.iterator]() { let i = 0; return { next: () => i < 3 ? { value: ++i, done: false } : { value: undefined, done: true } }; } };
            function work(n) {
              let s = 0;
              for (let i = 0; i < n; i++) {
                for (const x of list) s += x;
                for (const x of list.keys()) s += x;
                for (const [k, v] of map) s += k * v;
                for (const v of map.values()) s += v;
                for (const x of set) s += x;
                for (const x of bytes) s += x;
                for (const x of doubles) s += x;
                for (const [k, v] of doubles.entries()) s += k * v;
                for (const c of "abc") s += c.length;
                for (const x of script) s += x;
                for (const [i, x] of list.entries()) s += i * x;
                const [a, ...b] = bytes, it = doubles.values();
                s += a + b[1] + [...bytes].length + Array.from(doubles)[1] + it.next().value;
              }
              return s;
            }
            """#, moduleName: "steps.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "steps.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        forOfCallNative = vm.statePtr.pointee.ops.callNative
        vm.statePtr.pointee.ops.callNative = { state, callee, this, args, count, out in
            forOfSwiftCalls += 1
            return forOfCallNative(state, callee, this, args, count, out)
        }
        #expect(try vm.evaluate("work(1000)").asNumber == 82_000)
        forOfSwiftCalls = 0
        #expect(try vm.evaluate("work(2000)").asNumber == 164_000)
        // Swift runs only when the nursery is full.
        #expect(forOfSwiftCalls < 100, "\(mode): \(forOfSwiftCalls) calls")
    }
}
