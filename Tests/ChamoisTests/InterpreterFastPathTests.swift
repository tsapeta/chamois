import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// The fast paths of the interpreter: `for of`, calls of builtins, element reads by receiver, object literals, typeof,
// calls with more or fewer arguments, and JSON. Each site sees many kinds of values. The expected string comes from Node.js.
private let interpreterFastPathScript = #"""
    var scriptVar = 1, scriptText = "abc";
    let scriptLet = 2.5;
    const scriptConst = [10, 20, 30];
    function readGlobals(n) { let s = 0; for (let i = 0; i < n; i++) s += scriptVar + scriptLet + scriptConst[i % 3] + scriptText.length; return s; }
    (function () {
    const out = [];
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : typeof v === "symbol" ? v.toString() : typeof v === "bigint" ? v + "n" : Object.is(v, -0) ? "-0" : Array.isArray(v) ? "[" + Array.from({ length: v.length }, (_, i) => i in v ? str(v[i]) : "").join() + "]" : typeof v === "function" ? "function" : v !== null && typeof v === "object" ? "{" + Object.keys(v).map((k) => k + ":" + str(v[k])).join() + "}" : String(v);
    const t = (f) => { try { return str(f()); } catch (e) { return e && e.name || "thrown " + str(e); } };
    // Runs `f` many times, so that the caches are warm, and writes each different result with its count.
    const runs = (name, n, f) => { let last, count = 0; const parts = []; for (let i = 0; i < n; i++) { const v = t(() => f(i)); if (v === last) count++; else { if (count) parts.push(last + "*" + count); last = v; count = 1; } } parts.push(last + "*" + count); out.push(name + " " + parts.join(" ")); };
    // One access site for all values of a list, in an order that makes the site warm for one kind first.
    const each = (name, list, f) => { const r = []; for (const v of list) { let a = t(() => f(v)); for (let i = 0; i < 6; i++) { const b = t(() => f(v)); if (a !== b) a += "!" + b; } r.push(a); } for (const v of list) r.push(t(() => f(v))); out.push(name + " " + r.slice(0, list.length).join(" ") + (r.slice(list.length).join() === r.slice(0, list.length).join() ? "" : " second round " + r.slice(list.length).join(" "))); };
    const junk = (n) => { let s = 0; for (let i = 0; i < n; i++) s += [i, i + 0.5, "x" + i].length; return s; };

    // Globals of the script.
    runs("globals", 6, (i) => { if (i === 2) scriptVar = 1.5; if (i === 3) scriptLet = -1; if (i === 4) scriptText = "żó"; if (i === 5) globalThis.scriptVar = 7; return readGlobals(9); });

    // for...of with all kinds of iterables at one site.
    const sum = (it) => { let s = ""; for (const v of it) { if (v === "stop") break; s += str(v) + ";"; } return s; };
    each("for of", [[1, 2.5, "x"], [0.5, 1.5], [], [1, , 3], [1, "stop", 2], new Set([1, "a", 2.5]), new Map([[1, 2], ["k", { a: 1 }]]), "aé😀", new Uint8Array([1, 200]), new Float64Array([0.5, NaN]), new Map([[1, 2]]).keys(), (function* () { yield 1; yield* [2, 3]; })(), { [Symbol.iterator]: () => ({ n: 0, next() { return { value: this.n, done: this.n++ > 2 }; } }) }, null, 5, {}], sum);
    runs("for of, array changes", 4, () => { const a = [1, 2, 3], r = []; for (const v of a) { r.push(v); if (v === 1) a.push(4); if (v === 3) a.length = 3; } return r; });
    runs("for of, try", 4, () => { const r = []; for (const v of [1, 2, 3, 4]) { try { if (v === 2) continue; if (v === 3) throw v; r.push(v); } catch (e) { r.push("c" + e); } finally { r.push("f"); } } return r; });
    runs("for of, entries", 4, () => { let s = ""; for (const [k, v] of new Map([["a", 1], ["b", 2.5]])) s += k + v; for (const [i, v] of ["x", "y"].entries()) s += i + v; for (const { p, q = 9 } of [{ p: 1 }, { p: 2, q: 3 }]) s += p + "" + q; return s; });
    runs("for of, changed next", 30, (i) => { const p = Object.getPrototypeOf([][Symbol.iterator]()), next = p.next; if (i === 15) p.next = function () { const r = next.call(this); if (!r.done) r.value += 100; return r; }; let s = 0; try { for (const v of [1, 2]) s += v; } finally { p.next = next; } return s; });

    // Builtins that the interpreter calls through a table.
    each("Math.min and max", [[], [1], [-0, 0], [0, -0], [3, 1, 2], [NaN, 1], [1, NaN, 0], ["2", 1], [1, "x"], [5, 4, 3, 2, 1, 0], [Infinity, -Infinity], [null, 1], [undefined], [{ valueOf: () => 7 }, 8], [1n, 2]], (a) => [Math.min(...a), Math.max(...a), Math.min(a[0]), Math.max(a[0]), Math.min(a[0], a[1]), Math.max(a[0], a[1]), Math.min(a[0], a[1], a[2]), Math.max(a[0], a[1], a[2], a[3], a[4])]);
    each("Math", [1.5, -1.5, -0, 0, NaN, Infinity, -0.4, 2 ** 31, 2 ** 53, "7.9", null, undefined, true, [], "x", {}], (v) => [Math.floor(v), Math.ceil(v), Math.round(v), Math.trunc(v), Math.abs(v), Math.sqrt(v), Math.sign(v), Math.imul(v, 3), Math.fround(v), Math.pow(v, 2), Math.clz32(v)]);
    each("strings", ["abcabc", "", "żółć", "a😀", "x".repeat(300), new String("obj"), 12345, null, undefined, ["a", "b"], { toString: () => "own", charCodeAt: () => "mine", indexOf: () => "mine" }], (s) => [s.charCodeAt(1), s.indexOf("b"), s.includes("a"), s.slice(1, 3), s.at?.(-1)]);
    each("string methods", ["Hello World", "  pad ", "", "żÓłĆ", "a,b,,c"], (s) => [s.charAt(1), s.codePointAt(2), s.startsWith("He"), s.endsWith("d"), s.substring(4, 1), s.toUpperCase(), s.toLowerCase(), s.trim(), s.split(","), s.lastIndexOf("l"), s.padStart(8, "-"), s.repeat(2).length, s.concat("!", 1), s.localeCompare("b"), s[0], s.length]);
    each("arrays", [[1, 2, 3], ["a", 2.5, null], [], [0.5, 1.5], [1, , 3], Object.freeze([1, 2]), { length: 2, 0: "l", 1: "m" }, "ab", null], (a) => [a.slice(1), a.indexOf(2), a.includes(undefined), a.join("-"), a.concat([9]), a.at(-1)]);
    each("array changes", [[1, 2, 3], ["a", 2.5, null], [], [0.5, 1.5], Object.freeze([1, 2]), { length: 1 }], (a) => { const b = Array.isArray(a) && !Object.isFrozen(a) ? a.slice() : a; return [b.push(4), b.push(5.5, "y"), b.pop(), b.shift(), b.unshift("u"), b.length, b.reverse()]; });
    each("static functions", [{ b: 1, a: 2 }, [3, 4], "str", 5, null, Object.create({ x: 1 }, { y: { value: 2 }, z: { value: 3, enumerable: true } })], (v) => [Array.isArray(v), Number.isInteger(v), Object.is(v, v), Object.keys(v), Object.values(v), Object.entries(v)]);
    each("collections", [new Map([[1, "one"], [NaN, "nan"], ["s", 0]]), new Map(), new Set([1, NaN]), new WeakMap(), {}, null], (m) => [m.has(1), m.has(NaN), m.has(-0), m.size, m.get?.(1), m.get?.("s")]);
    runs("replaced builtin", 40, (i) => { if (i === 10) String.prototype.at = function () { return "replaced"; }; if (i === 20) delete String.prototype.at; if (i === 30) Object.prototype.at = () => "from Object"; try { return "abc".at(1); } finally { if (i === 39) delete Object.prototype.at; } });
    runs("replaced Math", 40, (i) => { const max = Math.max; if (i >= 20) Math.max = (...a) => a.length + 100; try { return Math.max(1, 2, 3); } finally { Math.max = max; } });
    runs("own method", 30, (i) => { const a = [3, 1]; if (i % 10 === 9) a.push = (v) => "own " + v; return a.push(i > 20 ? 1 : 2); });
    runs("callbacks", 4, () => { junk(50); return [[3, 1, 2].map((v, i) => v * 1.5 + i), ["1", "2", "3"].map(Number), ["1", "2", "3"].map(parseInt), [1, 2, 3, 4].filter((v) => v % 2), [1, 2, 3].reduce((x, y) => x + y), [[1], [2, 3]].flatMap((v) => v), [5, 1, 4].sort((x, y) => x - y), [1, 2].some((v) => v > 1), [1, 2].every((v) => v > 1), [4, 5].find((v) => v > 4), [4, 5].findIndex((v) => v > 9)]; });

    // Element reads at one site, for all kinds of receivers and keys.
    const at = (o, k) => o[k];
    const typed = [Uint8Array, Uint8ClampedArray, Int8Array, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array].map((C) => C.from([1, 200, -3, 4.7]));
    const keys = [0, 2, 3, 4, -1, 1.5, -0, "1", "x", NaN, 2 ** 32, undefined];
    each("typed arrays", [...typed, new BigInt64Array([5n, -6n]), typed[0].subarray(1), new Uint8Array(0)], (a) => keys.map((k) => at(a, k)));
    each("strings and arrays", ["hello", "żółć€", "a😀b", "", new String("obj"), [1, "b", 2.5, null], [0.5, 1.5, 2.5], [1, , 3], { 0: "zero", x: "ex", 1.5: "f" }, (() => { const a = [1, 2, 3]; a.x = "named"; return a; })()], (a) => keys.map((k) => at(a, k)));
    const readAll = (a, n) => { let s = 0; for (let i = 0; i < n; i++) s += a[i]; return s; };
    runs("typed array that changes", 8, (i) => { const b = i < 4 ? new ArrayBuffer(8) : new ArrayBuffer(8, { maxByteLength: 16 }), a = new Uint8Array(b).fill(3); const r = [readAll(a, 8)]; if (i % 4 === 1) b.transfer(); if (i >= 4) b.resize(i * 2); r.push(readAll(a, 8), a.length); return r; });
    runs("elements of new kinds", 40, (i) => readAll(i < 10 ? new Uint8Array([1, 2]) : i < 20 ? "ab" : i < 30 ? [1.5, 2] : new Float32Array([0.5, 0.25]), 2));

    // Object literals.
    const lit = (i) => ({ kind: "k", n: i, f: i + 0.5, s: "s" + (i & 1), o: null, list: [i], fn: at, big: 1e300 });
    runs("literals", 40, (i) => { const o = lit(1); junk(3); if (i === 15) Object.defineProperty(Object.prototype, "n", { set(v) { throw new Error("setter"); }, get() { return "proto"; }, configurable: true }); if (i === 25) delete Object.prototype.n; if (i === 30) Object.prototype.list = 1; if (i === 35) delete Object.prototype.list; o.f += 1; return [o, Object.keys(o).length, "n" in {}]; });
    runs("small literals", 30, (i) => { const o = { a: i & 1, b: undefined }, p = { x: -0 }, q = { a: 1, a: 2 }, r = { __proto__: o, c: true }; r.d = 1; return [o, p, q, r, r.b, r.a]; });
    runs("nested literals", 12, () => { const list = []; for (let k = 0; k < 40; k++) list.push({ type: "T", id: "i" + k, geo: { c: [k + 0.25, -k] }, props: { r: k, s: k / 4 } }); return [list[39], list[0], list.length]; });

    // typeof, equality, and nullish checks.
    const values = [undefined, null, true, 0, -0, NaN, 1.5, "", "a", Symbol.iterator, 10n, {}, [], () => 1, class {}, Math.max, new Proxy(function () {}, {}), new Proxy({}, {}), /x/, new Date(0), new Map()];
    out.push("typeof " + values.map((v) => { let r; for (let i = 0; i < 5; i++) r = [typeof v, typeof v === "undefined", typeof v === "object", typeof v === "function", typeof v === "string", typeof v === "number", typeof v === "boolean", typeof v === "symbol", typeof v === "bigint", typeof v !== "object", typeof v == "nothing"].map((x) => x === true ? 1 : x === false ? 0 : x).join(""); return r; }).join(" "));
    out.push("equality " + values.map((v) => { let r = ""; for (const w of [...values, "a".repeat(1), 1n * 10n, "\u00e9", "ab"]) r += (v === w ? 1 : 0) + (v !== w ? 0 : 2) + (v == w ? 4 : 0) + ((v ?? w) === v ? 0 : 1); return r; }).join(" "));
    runs("optional chains", 20, (i) => { const o = [{ a: { b: { c: i & 1 } } }, { a: null }, {}, null, { a: { b: () => "call" } }][i % 5]; return [o?.a?.b?.c, o?.a?.b?.(), o?.["a"]?.b, o?.x ?? "none"]; });
    const poly = [{ v: 1 }, { a: 1, v: 2 }, { b: 1, c: 2, v: 3 }, Object.create({ v: 4 }), { get v() { return 5; } }, { d: 1, e: 2, f: 3, g: 4, h: 5, v: 6 }, class { static v = 7; }, Object.create(Object.create({ v: 8 })), { v: undefined }, "str", 5, null];
    each("one property, many shapes", poly, (o) => [o.v, o.w]);
    class A { m() { return "A" + this.k; } get g() { return "gA"; } static s() { return "sA"; } } class B extends A { m() { return "B" + super.m(); } } class C extends B {}
    each("one method, many shapes", [new A(), new B(), new C(), { m: () => "own", k: 1 }, Object.assign(new A(), { k: 2 }), Object.assign(new B(), { z: 1, k: 3 }), {}, Object.create(new C())], (o) => [o.m?.(), o.g, o.m()]);

    // Calls with more and fewer arguments than parameters.
    const fns = [function () { return arguments.length; }, function (a) { return [a, arguments.length]; }, function (a, b, c) { return [a, b, c]; }, (a, b, c, d) => [d, c, b, a], (a, b, c, d, e) => { let x, y, z; return [a, e, x, y, z]; }, (a, b, c, d, e, f, g, h, i) => [a, i], (...r) => r.length, (a, ...r) => [a, r], (a = 1, b = a + 1) => [a, b], function (a, b) { "use strict"; let u1, u2, u3, u4, u5, u6; return [this === undefined, a, b, u1, u6]; }];
    each("calls", fns, (f) => [f(), f(1), f(1, 2), f(1, 2.5, "c"), f(1, 2, 3, 4), f(1, 2, 3, 4, 5), f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10), f.call(null, 1, 2), f.apply(null, [1, 2, 3, 4, 5, 6]), f(...[1, 2, 3])]);
    runs("deep calls", 3, () => { let depth = 0; const f = (a, b, c) => { depth++; let u, v, w; f(a + 1, b); return [u, v, w]; }; try { f(1, 2); } catch (e) { return [e.name, depth > 100]; } });
    runs("deep calls with many registers", 3, () => { let depth = 0; const f = (a, b, c, d, e, g, h, i) => { depth++; const x = [a, b, c, d, e, g, h, i]; let r1 = a, r2 = b, r3, r4, r5, r6, r7; const y = f(a, b, c, d); return [x, y, r1, r2, r3, r4, r5, r6, r7]; }; try { f(1, 2); } catch (e) { return [e.name, depth > 100]; } });

    // JSON.
    const texts = ['{"a":1}', '{"a":1,"b":"x"}', '{"method":"GET","path":"/a","status":200}', '{"method":"GET","path":"/a","status":200,"ms":1}', '[1,2.5,"x"]', '{}', '[]', '"s"', "12", " null ", '{"a":{"b":[]}}', '{"a":1', "{a:1}", "", "tru", '{"a":1}}', '{"__proto__":1,"x":2}', '{"1":1,"0":2}', '{"a":1,"a":2}', '"\\u00e9\\n"', "[1,]", '{"ż":"ó"}'];
    each("JSON.parse", texts, (s) => JSON.parse(s));
    runs("JSON.parse, short texts", 40, (i) => { const o = JSON.parse('{"id":' + (i & 1) + ',"k":"' + "v".repeat(i % 5) + '"}'); return [o.id * 0, Object.keys(o)]; });
    runs("JSON.parse as a callback", 3, () => ["1", "[2]", '{"a":3}'].map(JSON.parse));
    runs("JSON.parse, many keys", 2, () => { const o = {}; for (let i = 0; i < 90; i++) o["k" + i * 7] = i; const p = JSON.parse(JSON.stringify(o)); p.extra = 1; delete p.k7; return [Object.keys(p).length, p.k14, p.k623, JSON.parse(JSON.stringify([p, p]))[1].k21]; });
    runs("JSON.parse, reviver", 3, () => JSON.parse('{"a":[1,2],"b":3}', (k, v) => typeof v === "number" ? v * 2 : v));
    const circular = { a: 1 }; circular.self = circular;
    const late = { x: { toJSON() { junk(5); return { y: 1 }; } } }; late.self = late;
    let deep = []; for (let i = 0; i < 9; i++) deep = [deep, { d: deep.length }];
    each("JSON.stringify", [1.5, "é\n", null, undefined, () => 1, [undefined, 1, () => 1], { u: undefined, f() {}, s: Symbol() }, new Date(0), circular, late, { toJSON() { throw new EvalError("x"); } }, { get g() { junk(3); return "got"; } }, 10n, new Map([[1, 2]]), new Proxy({ p: 1 }, {}), deep, { toJSON: (k) => "key " + k }, [{ toJSON: (k) => "key " + k }], new Number(3), { a: [{ b: 1e21 }, -0, NaN] }], (v) => JSON.stringify(v));
    each("JSON.stringify, other arguments", [{ a: 1, b: [1, { c: 2 }] }, [[]], "s"], (v) => [JSON.stringify(v, null), JSON.stringify(v, undefined, undefined), JSON.stringify(v, null, 2), JSON.stringify(v, ["a"]), JSON.stringify(v, (k, x) => x === 1 ? "one" : x), JSON.stringify(v, 5, 0), JSON.stringify(v, null, ""), JSON.stringify()]);
    runs("JSON.stringify in toJSON", 3, () => JSON.stringify({ a: { toJSON() { return JSON.stringify({ b: [1] }, null, 1) + JSON.stringify({ c: 1 }); } }, d: { toJSON: () => { try { JSON.stringify(circular); } catch (e) { return e.name; } } } }, null, 1) + JSON.stringify({ a: 1 }));
    runs("changes of prototypes and JSON", 30, (i) => { if (i === 10) Object.prototype.toJSON = function () { return "P"; }; if (i === 20) delete Object.prototype.toJSON; return JSON.stringify({ a: { b: 1 } }) + JSON.stringify([1]); });
    out.push("JSON, strings of all lengths " + (() => { let h = 0, wrong = 0; const add = (s) => { for (let i = 0; i < s.length; i++) h = (Math.imul(h, 31) + s.charCodeAt(i)) | 0; };
      for (let n = 0; n < 50; n++) { const s = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".repeat(2).slice(0, n); for (let k = -1; k < n; k++) { const v = k < 0 ? s : s.slice(0, k) + "\"\\\n\u0001\u007f"[k % 5] + s.slice(k + 1), j = JSON.stringify({ v, a: [v], [v]: 1 }), p = JSON.parse(j); if (k % 7 < 1) add(j); if (p.v !== v || p.a[0] !== v || p[v] !== 1) wrong++; } }
      return h + " " + wrong; })());
    return out.join("\n");
    })()
    """#

private let interpreterFastPathExpected = #"""
    globals 238.5*2 243*1 211.5*1 202.5*1 252*1
    for of "1;2.5;\"x\";" "0.5;1.5;" "" "1;undefined;3;" "1;" "1;\"a\";2.5;" "[1,2];[\"k\",{a:1}];" "\"a\";\"é\";\"😀\";" "1;200;" "0.5;NaN;" "1;"!""!""!""!""!""!"" "1;2;3;"!""!""!""!""!""!"" "0;1;2;" TypeError TypeError TypeError second round "1;2.5;\"x\";" "0.5;1.5;" "" "1;undefined;3;" "1;" "1;\"a\";2.5;" "[1,2];[\"k\",{a:1}];" "\"a\";\"é\";\"😀\";" "1;200;" "0.5;NaN;" "" "" "0;1;2;" TypeError TypeError TypeError
    for of, array changes [1,2,3]*4
    for of, try [1,"f","f","c3","f",4,"f"]*4
    for of, entries "a1b2.50x1y1923"*4
    for of, changed next 3*15 203*1 3*14
    Math.min and max [Infinity,-Infinity,NaN,NaN,NaN,NaN,NaN,NaN] [1,1,1,1,NaN,NaN,NaN,NaN] [-0,0,-0,-0,-0,0,NaN,NaN] [-0,0,0,0,-0,0,NaN,NaN] [1,3,3,3,1,3,1,NaN] [NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN] [NaN,NaN,1,1,NaN,NaN,NaN,NaN] [1,2,2,2,1,2,NaN,NaN] [NaN,NaN,1,1,NaN,NaN,NaN,NaN] [0,5,5,5,4,5,3,5] [-Infinity,Infinity,Infinity,Infinity,-Infinity,Infinity,NaN,NaN] [0,1,0,0,0,1,NaN,NaN] [NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN] [7,8,7,7,7,8,NaN,NaN] TypeError
    Math [1,2,2,1,1.5,1.224744871391589,1,3,1.5,2.25,31] [-2,-1,-1,-1,1.5,NaN,-1,-3,-1.5,2.25,0] [-0,-0,-0,-0,0,-0,-0,0,-0,0,32] [0,0,0,0,0,0,0,0,0,0,32] [NaN,NaN,NaN,NaN,NaN,NaN,NaN,0,NaN,NaN,32] [Infinity,Infinity,Infinity,Infinity,Infinity,Infinity,1,0,Infinity,Infinity,32] [-1,-0,-0,-0,0.4,NaN,-1,0,-0.4000000059604645,0.16000000000000003,32] [2147483648,2147483648,2147483648,2147483648,2147483648,46340.95001184158,1,-2147483648,2147483648,4611686018427388000,0] [9007199254740992,9007199254740992,9007199254740992,9007199254740992,9007199254740992,94906265.62425156,1,0,9007199254740992,8.112963841460668e+31,32] [7,8,8,7,7.9,2.8106938645110393,1,21,7.900000095367432,62.410000000000004,29] [0,0,0,0,0,0,0,0,0,0,32] [NaN,NaN,NaN,NaN,NaN,NaN,NaN,0,NaN,NaN,32] [1,1,1,1,1,1,1,3,1,1,31] [0,0,0,0,0,0,0,0,0,0,32] [NaN,NaN,NaN,NaN,NaN,NaN,NaN,0,NaN,NaN,32] [NaN,NaN,NaN,NaN,NaN,NaN,NaN,0,NaN,NaN,32]
    strings [98,1,true,"bc","c"] [NaN,-1,false,"",undefined] [243,-1,false,"ół","ć"] [55357,-1,true,"😀","\ude00"] [120,-1,false,"xx","x"] [98,1,false,"bj","j"] TypeError TypeError TypeError TypeError TypeError
    string methods ["e",108,true,true,"ell","HELLO WORLD","hello world","Hello World",["Hello World"],9,"Hello World",22,"Hello World!1",1,"H",11] [" ",112,false,false," pa","  PAD ","  pad ","pad",["  pad "],-1,"--  pad ",12,"  pad !1",-1," ",6] ["",undefined,false,false,"","","","",[""],-1,"--------",0,"!1",-1,undefined,0] ["Ó",322,false,false,"ÓłĆ","ŻÓŁĆ","żółć","żÓłĆ",["żÓłĆ"],-1,"----żÓłĆ",8,"żÓłĆ!1",1,"ż",4] [",",98,false,false,",b,","A,B,,C","a,b,,c","a,b,,c",["a","b","","c"],-1,"--a,b,,c",12,"a,b,,c!1",-1,"a",6]
    arrays [[2,3],1,false,"1-2-3",[1,2,3,9],3] [[2.5,null],-1,false,"a-2.5-",["a",2.5,null,9],null] [[],-1,false,"",[9],undefined] [[1.5],-1,false,"0.5-1.5",[0.5,1.5,9],1.5] [[,3],-1,true,"1--3",[1,,3,9],3] [[2],1,false,"1-2",[1,2,9],2] TypeError TypeError TypeError
    array changes [4,6,"y",1,5,5,[5.5,4,3,2,"u"]] [4,6,"y","a",5,5,[5.5,4,null,2.5,"u"]] [1,3,"y",4,2,2,[5.5,"u"]] [3,5,"y",0.5,4,4,[5.5,4,1.5,"u"]] TypeError TypeError
    static functions [false,false,true,["b","a"],[1,2],[["b",1],["a",2]]] [true,false,true,["0","1"],[3,4],[["0",3],["1",4]]] [false,false,true,["0","1","2"],["s","t","r"],[["0","s"],["1","t"],["2","r"]]] [false,true,true,[],[],[]] TypeError [false,false,true,["z"],[3],[["z",3]]]
    collections [true,true,false,3,"one",0] [false,false,false,0,undefined,undefined] [true,true,false,2,undefined,undefined] [false,false,false,undefined,undefined,undefined] TypeError TypeError
    replaced builtin "b"*10 "replaced"*10 TypeError*10 "from Object"*10
    replaced Math 3*20 103*20
    own method 3*9 "own 2"*1 3*9 "own 2"*1 3*9 "own 1"*1
    callbacks [[4.5,2.5,5],[1,2,3],[1,NaN,NaN],[1,3],6,[1,2,3],[1,4,5],true,false,5,-1]*4
    typed arrays [1,253,4,undefined,undefined,undefined,1,200,undefined,undefined,undefined,undefined] [1,0,5,undefined,undefined,undefined,1,200,undefined,undefined,undefined,undefined] [1,-3,4,undefined,undefined,undefined,1,-56,undefined,undefined,undefined,undefined] [1,-3,4,undefined,undefined,undefined,1,200,undefined,undefined,undefined,undefined] [1,65533,4,undefined,undefined,undefined,1,200,undefined,undefined,undefined,undefined] [1,-3,4,undefined,undefined,undefined,1,200,undefined,undefined,undefined,undefined] [1,4294967293,4,undefined,undefined,undefined,1,200,undefined,undefined,undefined,undefined] [1,-3,4.699999809265137,undefined,undefined,undefined,1,200,undefined,undefined,undefined,undefined] [1,-3,4.7,undefined,undefined,undefined,1,200,undefined,undefined,undefined,undefined] [5n,undefined,undefined,undefined,undefined,undefined,5n,-6n,undefined,undefined,undefined,undefined] [200,4,undefined,undefined,undefined,undefined,200,253,undefined,undefined,undefined,undefined] [undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined]
    strings and arrays ["h","l","l","o",undefined,undefined,"h","e",undefined,undefined,undefined,undefined] ["ż","ł","ć","€",undefined,undefined,"ż","ó",undefined,undefined,undefined,undefined] ["a","\ude00","b",undefined,undefined,undefined,"a","\ud83d",undefined,undefined,undefined,undefined] [undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined] ["o","j",undefined,undefined,undefined,undefined,"o","b",undefined,undefined,undefined,undefined] [1,2.5,null,undefined,undefined,undefined,1,"b",undefined,undefined,undefined,undefined] [0.5,2.5,undefined,undefined,undefined,undefined,0.5,1.5,undefined,undefined,undefined,undefined] [1,3,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,undefined] ["zero",undefined,undefined,undefined,undefined,"f","zero",undefined,"ex",undefined,undefined,undefined] [1,3,undefined,undefined,undefined,undefined,1,2,"named",undefined,undefined,undefined]
    typed array that changes [24,24,8]*1 [24,NaN,0]*1 [24,24,8]*3 TypeError*1 [24,24,12]*1 [24,24,14]*1
    elements of new kinds 3*10 "0ab"*10 3.5*10 0.75*10
    literals [{kind:"k",n:1,f:2.5,s:"s1",o:null,list:[1],fn:function,big:1e+300},8,false]*15 [{kind:"k",n:1,f:2.5,s:"s1",o:null,list:[1],fn:function,big:1e+300},8,true]*10 [{kind:"k",n:1,f:2.5,s:"s1",o:null,list:[1],fn:function,big:1e+300},8,false]*15
    small literals [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1 [{a:0,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,0]*1 [{a:1,b:undefined},{x:-0},{a:2},{c:true,d:1},undefined,1]*1
    nested literals [{type:"T",id:"i39",geo:{c:[39.25,-39]},props:{r:39,s:9.75}},{type:"T",id:"i0",geo:{c:[0.25,-0]},props:{r:0,s:0}},40]*12
    typeof undefined1000000010 object0100000000 boolean0000010010 number0000100010 number0000100010 number0000100010 number0000100010 string0001000010 string0001000010 symbol0000001010 bigint0000000110 object0100000000 object0100000000 function0010000010 function0010000010 function0010000010 function0010000010 object0100000000 object0100000000 object0100000000 object0100000000
    equality 7511111111111111111111111 5711111111111111111111111 0070000000000000000000000 0007700400004000000000000 0007700400004000000000000 1111111111111111111111111 0000007000000000000000000 0004400700004000000000000 0000000070000000000007000 0000000007000000000000000 0000000000700000000000700 0000000000070000000000000 0004400400007000000000000 0000000000000700000000000 0000000000000070000000000 0000000000000007000000000 0000000000000000700000000 0000000000000000070000000 0000000000000000007000000 0000000000000000000700000 0000000000000000000070000
    optional chains TypeError*1 [undefined,undefined,undefined,"none"]*3 [undefined,"call",function,"none"]*1 TypeError*1 [undefined,undefined,undefined,"none"]*3 [undefined,"call",function,"none"]*1 TypeError*1 [undefined,undefined,undefined,"none"]*3 [undefined,"call",function,"none"]*1 TypeError*1 [undefined,undefined,undefined,"none"]*3 [undefined,"call",function,"none"]*1
    one property, many shapes [1,undefined] [2,undefined] [3,undefined] [4,undefined] [5,undefined] [6,undefined] [7,undefined] [8,undefined] [undefined,undefined] [undefined,undefined] [undefined,undefined] TypeError
    one method, many shapes ["Aundefined","gA","Aundefined"] ["BAundefined","gA","BAundefined"] ["BAundefined","gA","BAundefined"] ["own",undefined,"own"] ["A2","gA","A2"] ["BA3","gA","BA3"] TypeError ["BAundefined","gA","BAundefined"]
    calls [0,1,2,3,4,5,10,2,6,3] [[undefined,0],[1,1],[1,2],[1,3],[1,4],[1,5],[1,10],[1,2],[1,6],[1,3]] [[undefined,undefined,undefined],[1,undefined,undefined],[1,2,undefined],[1,2.5,"c"],[1,2,3],[1,2,3],[1,2,3],[1,2,undefined],[1,2,3],[1,2,3]] [[undefined,undefined,undefined,undefined],[undefined,undefined,undefined,1],[undefined,undefined,2,1],[undefined,"c",2.5,1],[4,3,2,1],[4,3,2,1],[4,3,2,1],[undefined,undefined,2,1],[4,3,2,1],[undefined,3,2,1]] [[undefined,undefined,undefined,undefined,undefined],[1,undefined,undefined,undefined,undefined],[1,undefined,undefined,undefined,undefined],[1,undefined,undefined,undefined,undefined],[1,undefined,undefined,undefined,undefined],[1,5,undefined,undefined,undefined],[1,5,undefined,undefined,undefined],[1,undefined,undefined,undefined,undefined],[1,5,undefined,undefined,undefined],[1,undefined,undefined,undefined,undefined]] [[undefined,undefined],[1,undefined],[1,undefined],[1,undefined],[1,undefined],[1,undefined],[1,9],[1,undefined],[1,undefined],[1,undefined]] [0,1,2,3,4,5,10,2,6,3] [[undefined,[]],[1,[]],[1,[2]],[1,[2.5,"c"]],[1,[2,3,4]],[1,[2,3,4,5]],[1,[2,3,4,5,6,7,8,9,10]],[1,[2]],[1,[2,3,4,5,6]],[1,[2,3]]] [[1,2],[1,2],[1,2],[1,2.5],[1,2],[1,2],[1,2],[1,2],[1,2],[1,2]] [[true,undefined,undefined,undefined,undefined],[true,1,undefined,undefined,undefined],[true,1,2,undefined,undefined],[true,1,2.5,undefined,undefined],[true,1,2,undefined,undefined],[true,1,2,undefined,undefined],[true,1,2,undefined,undefined],[false,1,2,undefined,undefined],[false,1,2,undefined,undefined],[true,1,2,undefined,undefined]]
    deep calls ["RangeError",true]*3
    deep calls with many registers ["RangeError",true]*3
    JSON.parse {a:1} {a:1,b:"x"} {method:"GET",path:"/a",status:200} {method:"GET",path:"/a",status:200,ms:1} [1,2.5,"x"] {} [] "s" 12 null {a:{b:[]}} SyntaxError SyntaxError SyntaxError SyntaxError SyntaxError {__proto__:1,x:2} {0:2,1:1} {a:2} "é\n" SyntaxError {ż:"ó"}
    JSON.parse, short texts [0,["id","k"]]*40
    JSON.parse as a callback [1,[2],{a:3}]*3
    JSON.parse, many keys [90,2,89,3]*2
    JSON.parse, reviver {a:[2,4],b:6}*3
    JSON.stringify "1.5" "\"é\\n\"" "null" undefined undefined "[null,1,null]" "{}" "\"1970-01-01T00:00:00.000Z\"" TypeError TypeError EvalError "{\"g\":\"got\"}" TypeError "{}" "{\"p\":1}" "[[[[[[[[[[],{\"d\":0}],{\"d\":2}],{\"d\":2}],{\"d\":2}],{\"d\":2}],{\"d\":2}],{\"d\":2}],{\"d\":2}],{\"d\":2}]" "\"key \"" "[\"key 0\"]" "3" "{\"a\":[{\"b\":1e+21},0,null]}"
    JSON.stringify, other arguments ["{\"a\":1,\"b\":[1,{\"c\":2}]}","{\"a\":1,\"b\":[1,{\"c\":2}]}","{\n  \"a\": 1,\n  \"b\": [\n    1,\n    {\n      \"c\": 2\n    }\n  ]\n}","{\"a\":1}","{\"a\":\"one\",\"b\":[\"one\",{\"c\":2}]}","{\"a\":1,\"b\":[1,{\"c\":2}]}","{\"a\":1,\"b\":[1,{\"c\":2}]}",undefined] ["[[]]","[[]]","[\n  []\n]","[[]]","[[]]","[[]]","[[]]",undefined] ["\"s\"","\"s\"","\"s\"","\"s\"","\"s\"","\"s\"","\"s\"",undefined]
    JSON.stringify in toJSON "{\n \"a\": \"{\\n \\\"b\\\": [\\n  1\\n ]\\n}{\\\"c\\\":1}\",\n \"d\": \"TypeError\"\n}{\"a\":1}"*3
    changes of prototypes and JSON "{\"a\":{\"b\":1}}[1]"*10 "\"P\"\"P\""*10 "{\"a\":{\"b\":1}}[1]"*10
    JSON, strings of all lengths -1252160250 0
    """#

@Suite("Interpreter Fast Paths")
struct InterpreterFastPathTests {
    @Test("one site with many kinds of values matches Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(interpreterFastPathScript, moduleName: "interpreterfastpath.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "interpreterfastpath.js")
                    : try vm.loadModule(bytecode, sourceURL: "interpreterfastpath.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), interpreterFastPathExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    private static let probe = #"""
        const list = [3, 1, 2], text = "abc", bytes = new Uint8Array([7, 8]);
        function probe() {
          let r;
          for (let i = 0; i < 40; i++) r = [Math.max(1, i, 2) >= 2, text.charCodeAt(1), list.indexOf(2), text[1], bytes[1], { a: 1, b: i }.b === i, JSON.stringify({ a: [1.5] }), JSON.parse('{"a":2}').a].join();
          return r;
        }
        probe();
        """#

    @Test("a rollback, a fork, and a snapshot do not keep the lookups of the other state")
    func otherStates() throws {
        let before = "true,98,2,b,8,true,{\"a\":[1.5]},2", after = "false,new,own,b,8,true,\"json\",parsed"
        let change = """
            for (let i = 0; i < 9; i++) ({})["unused" + i] = i;
            Math.max = () => 0; String.prototype.charCodeAt = () => "new"; list.indexOf = () => "own";
            Object.prototype.toJSON = () => "json"; JSON.parse = () => ({ a: "parsed" });
            Object.defineProperty(Object.prototype, "b", { set() { throw 1; }, configurable: true }); probe()
            """
        for (jit, gcStress) in [(false, false), (true, false), (false, true)] {
            let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = jit
            vm.heap.gcStress = gcStress
            try vm.evaluate(Self.probe)
            let checkpoint = try vm.checkpoint()
            let fork = try vm.fork()
            for _ in 0..<3 {
                #expect(vm.readString(try vm.evaluate("probe()")) == before)
                #expect(vm.readString(try vm.evaluate(change)) == after)
                try vm.rollback(to: checkpoint)
            }
            #expect(fork.readString(try fork.evaluate("probe()")) == before)
            #expect(fork.readString(try fork.evaluate(change)) == after)
            #expect(vm.readString(try vm.evaluate("probe()")) == before)
            let restored = try JSVM(snapshotData: vm.serializeSnapshot())
            #expect(restored.readString(try restored.evaluate("probe()")) == before)
            #expect(restored.readString(try restored.evaluate(change)) == after)
        }
    }

    @Test("calls near the end of the register stack")
    func registerStackEnd() throws {
        // Each capacity ends the stack at a different register of the last frame.
        for capacity in 2_048..<2_064 {
            let vm = JSVM(regStackCapacity: capacity, frameStackCapacity: 8_192)
            #expect(vm.readString(try vm.evaluate("""
                let depth = 0;
                const f = (a, b, c) => { depth++; let u, v; f(a + 1, b); return [u, v]; };
                const g = function () { depth++; return g(1, 2, 3, 4); };
                const r = [];
                for (const h of [f, g, f]) { depth = 0; try { h(1, 2); } catch (e) { r.push(e.name, depth > 50); } }
                r.join()
                """)) == "RangeError,true,RangeError,true,RangeError,true", "capacity \(capacity)")
        }
    }
}
