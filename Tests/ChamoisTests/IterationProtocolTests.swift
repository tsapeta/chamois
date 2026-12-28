import CChamoisABI
import Chamois
import Testing

// The iteration protocol in C (`LLP 0003#iteration-in-c`): spread, `Array.from`, destructuring, `for of`,
// generators, `yield*`, and the builtins that read an iterable. The inputs are native iterators (arrays,
// Maps, Sets, strings with lone surrogates), iterables that log each call, iterables that throw, and
// native iterators with changed prototypes. The expected string comes from Node.js.
private let iterationProtocolScript = #"""
    (function () {
    const out = [];
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : Array.isArray(v) ? "[" + Array.from({ length: v.length }, (_, i) => i in v ? str(v[i]) : "").join() + "]" : v !== null && typeof v === "object" ? "{" + Object.keys(v).map((k) => k + ":" + str(v[k])).join() + "}" : Object.is(v, -0) ? "-0" : typeof v === "symbol" ? "symbol" : typeof v === "function" ? "fn" : String(v);
    const t = (f) => { try { return str(f()); } catch (e) { return e && e.name || "thrown " + str(e); } };
    const section = (name, list) => { out.push(name + " " + list.map(t).join(" | ")); };
    const junk = (n) => { let s = ""; for (let i = 0; i < n; i++) { s = [i, { i }, "x" + i, i + 0.5].join() + s.length; } return s; };
    const big = (n, f) => { const m = new Map(); for (let i = 0; i < n; i++) m.set(f(i), i + 0.25); return m; };
    const sum = (a) => { let h = a.length; for (const x of a) h = (h * 31 + (typeof x === "number" ? Math.round(x * 4) : String(x).length)) % 1000003; return h; };
    // An iterable that logs the calls of the protocol.
    const iterable = (log, values, opts = {}) => ({
      get [Symbol.iterator]() {
        log.push("get @@iterator");
        return function () {
          log.push("open " + arguments.length);
          let i = 0;
          const it = {
            get next() { log.push("get next"); return function () {
              log.push("next " + arguments.length + (this === it));
              junk(3);
              if (i === opts.throwAt) throw new RangeError("next");
              const done = i >= values.length, value = values[i++];
              return opts.make ? opts.make(done, value) : { get done() { log.push("done"); return done; }, get value() { log.push("value"); return value; } };
            }; },
            get return() { log.push("get return"); return function () { log.push("return " + arguments.length); if (opts.throwOnReturn) throw new EvalError("return"); return opts.badReturn ? 1 : {}; }; },
          };
          return it;
        };
      },
    });
    const m = new Map([["a", 1], ["b", { x: 2 }], [3, "three"], [4.5, null]]), s = new Set([1, "two", 3.5, undefined, null]);

    section("spread", [
      () => [...m], () => [...m.keys()], () => [...m.values()], () => [...m.entries()], () => [...s], () => [...s.keys()], () => [...s.entries()], () => [0, ...m.keys(), 9, ...s, ...[7, 8].keys()],
      () => [...[1, , 3]], () => [...[1, , 3].keys()], () => [...[1.5, , 3].entries()], () => [..."abc"], () => [...""], () => [..."aé€😀z"], () => [..."\ud83d\ude00"].length, () => [..."\ud83dx\ude00"].map((c) => c.length),
      () => { const h = "\ud83d", l = "\ude00"; return [...(h + l + "a" + l + h)].map((c) => c.codePointAt(0)); }, () => [...new String("ab")], () => [...new Uint8Array([1, 2])], () => [...new Float64Array([0.5, NaN])].length,
      () => (function () { return [...arguments]; })(1, 2, "x"), () => Math.max(...m.size ? [1, 5, 2] : [], ...new Set([9, 4])), () => [...new Map()], () => [...new Set()], () => [...[]], () => String.fromCharCode(...new Map([[104, 0], [105, 0]]).keys()),
      () => { const it = m.keys(); it.next(); return [[...it], [...it], it.next()]; }, () => { const it = "a😀b"[Symbol.iterator](); it.next(); return [[...it], [...it], it.next()]; }, () => { const it = [1, 2, 3].entries(); it.next(); return [[...it], it.next()]; },
      () => { const x = new Map([[1, 1], [2, 2], [3, 3]]); x.delete(2); const it = x.values(); it.next(); x.delete(1); x.set(4, 4); return [...it]; },
    ]);

    section("not iterable", [
      () => [...null], () => [...undefined], () => [...1], () => [...{}], () => [...{ [Symbol.iterator]: 1 }], () => [...{ [Symbol.iterator]: () => 1 }], () => [...{ [Symbol.iterator]: () => ({}) }], () => [...{ [Symbol.iterator]: () => ({ next: 1 }) }],
      () => [...{ [Symbol.iterator]: () => ({ next: () => 1 }) }], () => [...{ [Symbol.iterator]: () => ({ next: () => null }) }], () => [...{ [Symbol.iterator]() { throw new EvalError("open"); } }], () => [...{ [Symbol.iterator]: class {} }], () => [...{ [Symbol.iterator]: () => ({ next: class {} }) }],
      () => { const [a] = {}; }, () => { const [a] = null; }, () => { for (const x of 5) ; }, () => { for (const x of { [Symbol.iterator]: () => ({ next: () => 1 }) }) ; }, () => new Set({}), () => Array.from({ [Symbol.iterator]: 1 }), () => Array.from(null), () => Array.from([], 1),
      () => Object.fromEntries(null), () => Object.fromEntries({}), () => Object.fromEntries([1]), () => new AggregateError({ length: 1 }), () => new AggregateError(null), () => Object.groupBy(1, () => 1), () => Object.groupBy([1], 1),
    ]);

    section("protocol", [
      () => { const l = []; return [[...iterable(l, [1, 2])], l]; }, () => { const l = []; return [Array.from(iterable(l, [1, 2]), (x, i) => x + i), l]; }, () => { const l = []; const [a] = iterable(l, [1, 2]); return [a, l]; }, () => { const l = []; const [a, b, c] = iterable(l, [1]); return [a, b, c, l]; },
      () => { const l = []; for (const x of iterable(l, [1, 2])) { l.push("body " + x); if (x === 2) break; } return l; }, () => { const l = []; try { for (const x of iterable(l, [1, 2])) throw "t"; } catch (e) { l.push(e); } return l; },
      () => { const l = []; try { Array.from(iterable(l, [1, 2]), () => { throw "m"; }); } catch (e) { l.push(e); } return l; }, () => { const l = []; try { Array.from(iterable(l, [1, 2], { throwOnReturn: true }), () => { throw "m"; }); } catch (e) { l.push(e); } return l; },
      () => { const l = []; try { Array.from(iterable(l, [1, 2], { throwAt: 1 })); } catch (e) { l.push(e.name); } return l; }, () => { const l = []; try { [...iterable(l, [1], { make: () => 5 })]; } catch (e) { l.push(e.name); } return l; },
      () => [...iterable([], [1, 2, 3], { make: (done, value) => ({ done, value }) })], () => [...iterable([], [1, 2, 3], { make: (done, value) => ({ value, done }) })], () => [...iterable([], [1, 2], { make: (done, value) => done ? { done: 1 } : { value } })], () => [...iterable([], [1, 2], { make: (done, value) => done ? { done: "x" } : {} })],
      () => [...iterable([], [1, 2], { make: (done, value) => Object.assign(Object.create({ done }), { value }) })], () => [...iterable([], [1, 2], { make: (done, value) => { const f = () => 0; f.done = done; f.value = value; return f; } })], () => [...iterable([], [1, 2], { make: (done, value) => new Proxy({ done, value }, {}) })],
      () => { const l = []; try { Object.fromEntries(iterable(l, [["a", 1], 2])); } catch (e) { l.push(e.name); } return l; }, () => { const l = []; return [Object.fromEntries(iterable(l, [["a", 1], ["b", 2]])), l.length]; }, () => { const l = []; try { Object.groupBy(iterable(l, [1, 2]), () => { throw "g"; }); } catch (e) { l.push(e); } return l; },
      () => { let n = 0; const it = { [Symbol.iterator]() { return this; }, next() { if (++n === 2) this.next = () => { throw "changed"; }; return { value: n, done: n > 4 }; } }; return [...it]; },
    ]);

    section("array from", [
      () => Array.from(m), () => Array.from(m.values(), (v, i) => [i, v]), () => Array.from(s, (v) => typeof v), () => Array.from([3, 1, 2], (x, i) => x * i), () => Array.from([1, , 3]), () => Array.from([1, , 3], (x) => x), () => Array.from("aé😀b"), () => Array.from("aé😀b", (c, i) => i + c), () => Array.from("abc", (c) => c.toUpperCase()),
      () => Array.from({ length: 3 }), () => Array.from({ length: 3 }, (_, i) => i * 2), () => Array.from({ length: 2, 0: "a", 1: "b" }), () => Array.from([1, 2], function (x) { return this.k * x; }, { k: 5 }), () => Array.from([1, 2], String), () => Array.from(["1", "2.5"], Number), () => Array.from([1, 2, 3], Math.sqrt), () => Array.from("123", parseInt),
      () => Array.from([1, 2], ((a, b) => a + b).bind(null, 10)), () => Array.from([1, 2], new Proxy((x) => x + 1, {})), () => Array.from([1], class {}), () => Array.from(true), () => Array.from(5), () => Array.from.call(Object, [1, 2]), () => Array.from.call(null, [1, 2]), () => { class A extends Array {} const a = A.from(new Set([1, 2]), (x) => x + 1); return [a instanceof A, a.length, a[1]]; },
      () => Array.from.call(function () { this.made = arguments.length; }, "ab"), () => Array.from.call(function () { return Object.freeze([]); }, "ab"), () => { const a = [1, 2, 3]; return Array.from(a, (x) => { if (a.length < 6) a.push(x * 10); return x; }); }, () => { const x = new Set([1, 2]); return Array.from(x, (v) => { if (v < 5) x.add(v + 2); return v; }); },
      () => { const a = [1, 2, 3, 4]; return Array.from(a, (x) => { a.length = 2; return x; }); }, () => Array.from([1, 2], (x) => Array.from("ab", (c) => c + x)), () => Array.from(big(300, (i) => "k" + i).keys(), (k, i) => k + i).join("").length, () => sum(Array.from(big(3000, (i) => i))), () => sum([...big(3000, (i) => i + 0.5).values()]),
    ]);

    section("large", [
      () => sum([...big(2500, (i) => "k" + i).keys()]), () => sum([...big(2500, (i) => i * 1.5)].map((e) => e[0] + e[1])), () => sum([...new Set(Array.from({ length: 2000 }, (_, i) => i + 0.125))]), () => sum([..."ab".repeat(2000)]), () => sum([..."aé".repeat(1500)]), () => [..."ab".repeat(700) + "é" + "cd".repeat(700)].length,
      () => sum([...Array.from({ length: 1500 }, (_, i) => i).entries()].map((e) => e[0] * e[1])), () => sum("xyz".repeat(900).split("")), () => { let h = 0; for (const [k, v] of big(1500, (i) => i)) h = (h * 7 + k + v) % 99991; return h; }, () => { let h = 0; for (const [i, v] of Array.from({ length: 1500 }, (_, i) => i + 0.5).entries()) h = (h * 7 + i + v) % 99991; return h; },
    ]);

    section("for of", [
      () => { const r = []; for (const c of "aé😀\ud83d") r.push(c.length, c.codePointAt(0)); return r; }, () => { const r = []; for (const [i, c] of [..."ab"].entries()) r.push(i + c); return r; }, () => { const r = []; for (const k of ["a", "b"].keys()) r.push(k); return r; }, () => { const a = [1, 2], r = []; for (const [i, x] of a.entries()) { if (a.length < 5) a.push(x + 1); r.push([i, x]); } return r; },
      () => { const r = []; for (const x of [1, , 3].entries()) r.push(x); return r; }, () => { const x = { 0: "a", 1: "b", length: 2 }; return [...Array.prototype.entries.call(x)]; }, () => [...Array.prototype.keys.call("abc")], () => [...new Uint8Array([4, 5]).entries()], () => { const [a, ...r] = "x😀y"; return [a, r]; }, () => { const [a, b = 9] = new Set([1]); return [a, b]; }, () => { const [, [k, v]] = m; return [k, v]; }, () => { const [a, b] = "z"; return [a, b]; },
    ]);

    function* g3() { try { yield 1; const r = yield 2; yield r; } finally { log.push("fin"); } }
    let log = [];
    section("generators", [
      () => [...g3()], () => Array.from(g3(), (x) => x), () => { const [a] = g3(); return [a, log.splice(0)]; }, () => { const g = g3(); return [g.next(), g.next(), g.next("in"), g.next(), g.next()]; }, () => { function* d() { const r = yield* g3(); return r; } const g = d(); return [g.next(), g.next(), g.next("deep"), g.next()]; }, () => { function* d() { yield* [1, 2]; yield* "aé"; yield* new Set([3]); yield* m.keys(); } return [...d()]; },
      () => { function* d() { try { yield* g3(); } catch (e) { yield "caught " + e; } } const g = d(); g.next(); return [g.throw("t"), g.next(), log.splice(0)]; }, () => { function* d() { yield* g3(); } const g = d(); g.next(); return [g.return(5), g.next(), log.splice(0)]; }, () => { const l = []; function* d() { return yield* iterable(l, [1], { make: (done, value) => ({ done, value }) }); } const g = d(); return [g.next("a"), g.next("b"), l]; },
      () => { function* d() { yield* 1; } return [...d()]; }, () => { function* d() { yield* { [Symbol.iterator]: () => ({ next: () => 1 }) }; } return [...d()]; }, () => { function* g() {} g.prototype = null; const x = g(); return [Object.getPrototypeOf(x) === Object.getPrototypeOf(function* () {}).prototype, [...x]]; }, () => { function* g() {} const p = g.prototype; const x = g(); return [Object.getPrototypeOf(x) === p, x instanceof g, Object.keys(x), str(x)]; },
      () => { function* g() { yield 1; } g.prototype = { extra: 1 }; const x = g(); return [x.extra, typeof x.next]; }, () => { const f = function* (n) { if (n > 0) { yield n; yield* f(n - 1); } }; return [...f(12)]; }, () => { class A { *[Symbol.iterator]() { yield* this.items; } constructor() { this.items = [1, 2]; } } return [[...new A()], Array.from(new A(), (x) => -x), Math.max(...new A())]; },
      () => { function* g() { yield 1; throw "late"; } return [...g()]; }, () => { function* g() { while (true) yield junk(2).length; } let n = 0; for (const x of g()) if (++n > 50) break; return n; }, () => { const g = (function* () { yield [...g]; })(); return g.next(); }, () => { const x = g3(); x.next(); return Object.fromEntries([["a", x.next().value]]); },
    ]);

    section("builtins", [
      () => Object.fromEntries(m), () => Object.fromEntries(new Map([["x", 1], ["x", 2], ["__proto__", 3]]).entries()), () => Object.fromEntries([[1, 2], [Symbol.iterator, 3]]), () => Object.fromEntries(["ab", "cd"]), () => Object.fromEntries([new String("ab")]), () => Object.fromEntries(big(200, (i) => "p" + i)).p199, () => Object.fromEntries([{ 0: "a", 1: "b" }, { 0: "c" }]),
      () => Object.groupBy([1, 2, 3, 4, 5], (x) => x % 2 ? "odd" : "even"), () => Object.groupBy("aé😀a", (c) => c.length), () => Object.groupBy(new Set([1.5, 2]), (x, i) => i), () => { const g = Object.groupBy([1, 2, 3], (x) => x === 2 ? "__proto__" : "toString"); return [Object.getPrototypeOf(g), Object.keys(g), g.toString]; }, () => Object.groupBy([1, 2], () => Symbol.iterator)[Symbol.iterator], () => Object.groupBy([1, 2, 3], (x) => x === 1 ? undefined : x === 2 ? null : 1.5),
      () => new AggregateError(new Set([1, "é"]), "msg").errors, () => new AggregateError("a\ud83d").errors.map((c) => c.length), () => new AggregateError([1, , 2]).errors, () => "abc".split(""), () => "".split(""), () => "aé😀".split("").length, () => "abc".split("", 2), () => { const a = "abc".split(""); a.push("d"); a[0] = 5; return [a, "abc".split("")]; },
      () => new Uint8Array(new Set([1, 2, 300])), () => Float64Array.from("12", (x) => x / 2), () => Uint8Array.from(m.values(), () => 7), () => new Map(iterable([], [[1, 2], [3, 4]])).get(3), () => new Set("aé😀a").size, () => [...new Set("hello").values()].join(""), () => Array.prototype.concat.apply([], [...new Set([[1], [2]])]),
    ]);

    section("iterator helpers", [
      () => m.keys().map((x) => x + "!").toArray(), () => [...s.values().filter((x) => x)], () => "aé😀b"[Symbol.iterator]().take(3).toArray(), () => [5, 6, 7].values().drop(1).toArray(), () => [...[1, 2].values().flatMap((x) => [x, x * 10])], () => new Set([1, 2, 3]).values().reduce((a, b) => a + b), () => g3().take(2).toArray(), () => Iterator.from(iterable([], [1, 2])).toArray(), () => Iterator.from({ next: 1 }).toArray(), () => [1, 2].values().some((x) => x === 2),
    ]);

    // Prototypes that change: the native iterators must call the new functions.
    section("changed prototypes", [
      () => { const P = Object.getPrototypeOf(new Map().values()), o = P.next; let n = 0; P.next = function () { n++; return o.call(this); }; try { return [[...m.keys()], Array.from(m, (e) => e[0]), n]; } finally { P.next = o; } },
      () => { const P = Object.getPrototypeOf(""[Symbol.iterator]()), o = P.next; P.next = function () { const r = o.call(this); return { done: r.done, value: r.value + "!" }; }; try { return [[..."aé"], Array.from("ab"), "ab".split("")]; } finally { P.next = o; } },
      () => { const P = Object.getPrototypeOf([].values()), o = P.next; P.next = () => ({ done: true }); try { return [[...[1, 2]], [...[1, 2].keys()], Array.from([1, 2])].map((a) => a.length); } finally { P.next = o; } },
      () => { const o = String.prototype[Symbol.iterator]; String.prototype[Symbol.iterator] = function* () { yield this.length; }; try { return [[..."abc"], Array.from("ab", (x) => x), new Set("abcd").size]; } finally { String.prototype[Symbol.iterator] = o; } },
      () => { const o = Map.prototype[Symbol.iterator]; Map.prototype[Symbol.iterator] = Map.prototype.keys; try { return [[...m], Array.from(m)]; } finally { Map.prototype[Symbol.iterator] = o; } }, () => { const it = [1, 2, 3].values(); it.next = () => ({ done: true }); return [...it]; }, () => { const it = "ab"[Symbol.iterator](); Object.setPrototypeOf(it, { next: () => ({ done: true }), [Symbol.iterator]() { return this; } }); return [...it]; },
      () => { const x = new Map([[1, 2]]); x[Symbol.iterator] = () => [7][Symbol.iterator](); return [...x]; }, () => { Number.prototype[Symbol.iterator] = function* () { for (let i = 0; i < this; i++) yield i; }; try { return [...3]; } finally { delete Number.prototype[Symbol.iterator]; } }, () => [[...m].length, [..."ab"], [...[1, 2].values()]],
      () => Object.getPrototypeOf(""[Symbol.iterator]()).next.call({}), () => { const n = ""[Symbol.iterator]().next; return [n.call("ab"[Symbol.iterator]()), t(() => n.call([].values()))]; }, () => { const it = "ab"[Symbol.iterator](); return [Object.keys(it), Object.prototype.toString.call(it), JSON.stringify(it), it[Symbol.iterator]() === it]; }, () => String.prototype[Symbol.iterator].call(12).next(), () => String.prototype[Symbol.iterator].call(null), () => [...String.prototype[Symbol.iterator].call({ toString: () => "ts" })],
    ]);

    // Deep nesting and long lives of iterators. Each level of `yield*` needs up to 29 KiB of native stack in
    // debug builds with the fallback interpreter, and threads on Windows have 1 MiB.
    section("nested", [
      () => { const f = (n) => n === 0 ? [0] : [...f(n - 1).values(), n]; return f(30); }, () => { const deep = { [Symbol.iterator]() { return [...deep][Symbol.iterator](); } }; return [...deep]; }, () => { const f = (n) => ({ *[Symbol.iterator]() { if (n) yield* f(n - 1); yield n; } }); return [...f(15)].length; },
      () => { const its = []; for (let i = 0; i < 60; i++) { its.push(("k" + i + "é😀")[Symbol.iterator](), new Map([[i, i + 0.5]]).entries(), [i + 0.25, "v" + i].entries()); its[i].next(); } junk(200); return sum(its.map((it) => [...it].flat().join())); },
      () => { const all = []; for (let r = 0; r < 40; r++) { const x = big(20, (i) => "r" + r + "i" + i); all.push(...x.keys(), ...Array.from(x.values(), (v) => ({ v }).v), ...("s" + r + "é").split(""), ...[..."t" + r + "ü"]); } return [all.length, sum(all)]; },
    ]);
    return out.join("\n");
    })()
    """#

private let iterationProtocolExpected = #"""
    spread [["a",1],["b",{x:2}],[3,"three"],[4.5,null]] | ["a","b",3,4.5] | [1,{x:2},"three",null] | [["a",1],["b",{x:2}],[3,"three"],[4.5,null]] | [1,"two",3.5,undefined,null] | [1,"two",3.5,undefined,null] | [[1,1],["two","two"],[3.5,3.5],[undefined,undefined],[null,null]] | [0,"a","b",3,4.5,9,1,"two",3.5,undefined,null,0,1] | [1,undefined,3] | [0,1,2] | [[0,1.5],[1,undefined],[2,3]] | ["a","b","c"] | [] | ["a","é","€","😀","z"] | 1 | [1,1,1] | [128512,97,56832,55357] | ["a","b"] | [1,2] | 2 | [1,2,"x"] | 9 | [] | [] | [] | "hi" | [["b",3,4.5],[],{value:undefined,done:true}] | [["😀","b"],[],{value:undefined,done:true}] | [[[1,2],[2,3]],{value:undefined,done:true}] | [3,4]
    not iterable TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | EvalError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError
    protocol [[1,2],["get @@iterator","open 0","get next","next 0true","done","value","next 0true","done","value","next 0true","done"]] | [[1,3],["get @@iterator","open 0","get next","next 0true","done","value","next 0true","done","value","next 0true","done"]] | [1,["get @@iterator","open 0","get next","next 0true","done","value","get return","return 0"]] | [1,undefined,undefined,["get @@iterator","open 0","get next","next 0true","done","value","next 0true","done"]] | ["get @@iterator","open 0","get next","next 0true","done","value","body 1","next 0true","done","value","body 2","get return","return 0"] | ["get @@iterator","open 0","get next","next 0true","done","value","get return","return 0","t"] | ["get @@iterator","open 0","get next","next 0true","done","value","get return","return 0","m"] | ["get @@iterator","open 0","get next","next 0true","done","value","get return","return 0","m"] | ["get @@iterator","open 0","get next","next 0true","done","value","next 0true","RangeError"] | ["get @@iterator","open 0","get next","next 0true","TypeError"] | [1,2,3] | [1,2,3] | [1,2] | [undefined,undefined] | [1,2] | [1,2] | [1,2] | ["get @@iterator","open 0","get next","next 0true","done","value","next 0true","done","value","get return","return 0","TypeError"] | [{a:1,b:2},11] | ["get @@iterator","open 0","get next","next 0true","done","value","get return","return 0","g"] | [1,2,3,4]
    array from [["a",1],["b",{x:2}],[3,"three"],[4.5,null]] | [[0,1],[1,{x:2}],[2,"three"],[3,null]] | ["number","string","number","undefined","object"] | [0,1,4] | [1,undefined,3] | [1,undefined,3] | ["a","é","😀","b"] | ["0a","1é","2😀","3b"] | ["A","B","C"] | [undefined,undefined,undefined] | [0,2,4] | ["a","b"] | [5,10] | ["1","2"] | [1,2.5] | [1,1.4142135623730951,1.7320508075688772] | [1,NaN,NaN] | [11,12] | [2,3] | TypeError | [] | [] | {0:1,1:2,length:2} | [1,2] | [true,2,3] | {0:"a",1:"b",made:0,length:2} | TypeError | [1,2,3,10,20,30] | [1,2,3,4,5,6] | [1,2] | [["a1","b1"],["a2","b2"]] | 1880 | 566772 | 19464
    large 1573 | 463950 | 927116 | 643509 | 136951 | 2801 | 539161 | 579155 | 46367 | 37884
    for of [1,97,1,233,2,128512,1,55357] | ["0a","1b"] | [0,1] | [[0,1],[1,2],[2,2],[3,3],[4,3]] | [[0,1],[1,undefined],[2,3]] | [[0,"a"],[1,"b"]] | [0,1,2] | [[0,4],[1,5]] | ["x",["😀","y"]] | [1,9] | ["b",{x:2}] | ["z",undefined]
    generators [1,2,undefined] | [1,2,undefined] | [1,["fin","fin","fin"]] | [{value:1,done:false},{value:2,done:false},{value:"in",done:false},{value:undefined,done:true},{value:undefined,done:true}] | [{value:1,done:false},{value:2,done:false},{value:"deep",done:false},{value:undefined,done:true}] | [1,2,"a","é",3,"a","b",3,4.5] | [{value:"caught t",done:false},{value:undefined,done:true},["fin","fin","fin"]] | [{value:5,done:true},{value:undefined,done:true},["fin"]] | [{done:false,value:1},{value:undefined,done:true},["get @@iterator","open 0","get next","next 1true","next 1true"]] | TypeError | TypeError | [true,[]] | [true,true,[],"{}"] | [1,"undefined"] | [12,11,10,9,8,7,6,5,4,3,2,1] | [[1,2],[-1,-2],2] | thrown "late" | 51 | TypeError | {a:2}
    builtins {3:"three",a:1,b:{x:2},4.5:null} | {x:2,__proto__:3} | {1:2} | TypeError | {a:"b"} | 199.25 | {a:"b",c:undefined} | {odd:[1,3,5],even:[2,4]} | {1:["a","é","a"],2:["😀"]} | {0:[1.5],1:[2]} | [null,["toString","__proto__"],[1,3]] | [1,2] | {undefined:[1],null:[2],1.5:[3]} | [1,"é"] | [1,1] | [1,undefined,2] | ["a","b","c"] | [] | 4 | ["a","b"] | [[5,"b","c","d"],["a","b","c"]] | {0:1,1:2,2:44} | {0:0.5,1:1} | {0:7,1:7,2:7,3:7} | 4 | 3 | "helo" | [1,2]
    iterator helpers ["a!","b!","3!","4.5!"] | [1,"two",3.5] | ["a","é","😀"] | [6,7] | [1,10,2,20] | 6 | [1,2] | [1,2] | TypeError | true
    changed prototypes [["a","b",3,4.5],["a","b",3,4.5],10] | [["a!","é!"],["a!","b!"],["a","b"]] | [0,0,0] | [[3],[2],1] | [["a","b",3,4.5],["a","b",3,4.5]] | [] | [] | [7] | [0,1,2] | [4,["a","b"],[1,2]] | TypeError | [{value:"a",done:false},"TypeError"] | [[],"[object String Iterator]","{}",true] | {value:"1",done:false} | TypeError | ["t","s"]
    nested [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30] | RangeError | 16 | 241453 | [1900,177453]
    """#

@Suite("Iteration Protocol")
struct IterationProtocolTests {
    @Test("iterables (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(iterationProtocolScript, moduleName: "iterationprotocol.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "iterationprotocol.js")
                    : try vm.loadModule(bytecode, sourceURL: "iterationprotocol.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), iterationProtocolExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
