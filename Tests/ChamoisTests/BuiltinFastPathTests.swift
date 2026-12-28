import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Foundation
import Testing

// Builtins with a C version and builtins with cached lookups: copies of arrays (`with`, `toReversed`,
// `toSpliced`), `fill`, `substr`, `concat`, Object.prototype.toString, Math.random, the traps of
// proxies, and Reflect. The expected string comes from Node.js.
private let builtinFastPathScript = #"""
    (function () {
    const out = [];
    const N = 60;
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : typeof v === "symbol" ? v.toString() : Object.is(v, -0) ? "-0" : Array.isArray(v) ? "[" + Array.from({ length: v.length }, (_, i) => i in v ? str(v[i]) : "").join() + "]" : typeof v === "function" ? "function" : v !== null && typeof v === "object" ? "{" + Object.keys(v).map((k) => k + ":" + str(v[k])).join() + "}" : String(v);
    const t = (f) => { try { return str(f()); } catch (e) { return e && e.name || "thrown " + str(e); } };
    // Runs `f` many times, so that the caches are warm, and writes each different result with its count.
    const runs = (n, f) => { let last, count = 0; const parts = []; for (let i = 0; i < n; i++) { const v = t(() => f(i)); if (v === last) count++; else { if (count) parts.push(last + "*" + count); last = v; count = 1; } } parts.push(last + "*" + count); return parts.join(" "); };
    const section = (name, list) => { out.push(name + " " + list.map((f) => runs(3, f)).join(" | ")); };
    const junk = (n) => { let s = 0; for (let i = 0; i < n; i++) s += [i, i + 0.5, "x" + i].length; return s; };

    // Copies of arrays.
    const mixed = () => [1, "two", 3.5, { a: 1 }, null, undefined, 1e300, true];
    const doubles = () => [0.5, 1.5, -0, NaN, 1e300];
    const lots = (n) => Array.from({ length: n }, (_, i) => i % 3 ? i + 0.25 : i);
    section("with", [
      () => mixed().with(1, 2.5), () => mixed().with(-1, "last"), () => mixed().with(8, 1), () => mixed().with(-9, 1), () => doubles().with(0, 7), () => doubles().with(4, "x"), () => doubles().with(2, 0.1), () => [1, , 3].with(0, 9), () => [1, , 3].with(1, 9), () => [].with(0, 1),
      () => mixed().with("2", 5), () => mixed().with(1.9, 5), () => mixed().with(NaN, 5), () => mixed().with(undefined, 5), () => mixed().with({ valueOf: () => 3 }, 5), () => mixed().with(Infinity, 5), () => mixed().with(), () => mixed().with(3), () => Array.prototype.with.call({ length: 2, 0: "a" }, 1, "b"), () => Array.prototype.with.call("abc", 1, "x"), () => Array.prototype.with.call(null, 1, "x"),
      () => { const a = Object.freeze([1, 2.5, 3]); const b = a.with(0, 4.5); b.push(5); return [a, b, Object.isFrozen(b)]; }, () => { class A extends Array {} const a = A.of(1, 2); const b = a.with(0, 3); return [b, b instanceof A, b.constructor === Array]; }, () => { const a = [1, 2]; a.foo = 1; return Object.keys(a.with(0, 3)); },
      () => { const a = lots(3000), b = a.with(1500, "m"); return [b.length, b[1499], b[1500], b[1501], a[1500], b[2999]]; }, () => { const a = [1, 2, 3]; a.length = 5; return a.with(4, 1); }, () => { const o = { k: 1 }, a = [o, 2], b = a.with(1, 3); return b[0] === o; },
    ]);
    section("toReversed", [
      () => mixed().toReversed(), () => doubles().toReversed(), () => [1, , 3].toReversed(), () => [].toReversed(), () => [1].toReversed(), () => Array.prototype.toReversed.call({ length: 2, 0: "a" }), () => Array.prototype.toReversed.call("abc"), () => Array.prototype.toReversed.call(undefined),
      () => { const a = lots(2500), b = a.toReversed(); return [b.length, b[0], b[1], b[2499], b[1200], a[0]]; }, () => { const a = [3, 1, 2], b = a.toReversed(); b.sort(); return [a, b]; }, () => { const a = [1.5, 2.5], b = a.toReversed(); b[0] += 1; a[0] += 10; return [a, b]; },
      () => { const a = [1, 2]; Object.defineProperty(a, 0, { get() { return "g"; } }); return a.toReversed(); }, () => { Array.prototype[1] = "p"; try { return [1, , 3].toReversed(); } finally { delete Array.prototype[1]; } }, () => new Proxy([1, 2, 3], {}).toReversed === [].toReversed && Array.prototype.toReversed.call(new Proxy([1, 2, 3], {})),
    ]);
    section("toSpliced", [
      () => mixed().toSpliced(), () => mixed().toSpliced(2), () => mixed().toSpliced(2, 1), () => mixed().toSpliced(2, 1, "n"), () => mixed().toSpliced(-2, 1, "n", 2.5, null), () => mixed().toSpliced(2, undefined), () => mixed().toSpliced(undefined), () => mixed().toSpliced(100, 1, "e"), () => mixed().toSpliced(-100, 2), () => mixed().toSpliced(1, -5, "i"), () => mixed().toSpliced(1, 1000, "i"),
      () => doubles().toSpliced(1, 1), () => doubles().toSpliced(1, 1, 9.5), () => doubles().toSpliced(1, 0, "s"), () => [1, , 3, , 5].toSpliced(1, 1), () => [].toSpliced(0, 0, 1, 2), () => [1, 2].toSpliced(1.7, "1", 3), () => [1, 2].toSpliced({ valueOf: () => 1 }, 1), () => [1, 2].toSpliced(NaN, NaN, "z"), () => [1, 2].toSpliced(Infinity, 0, "z"), () => [1, 2].toSpliced(-Infinity, 1, "z"),
      () => { const a = lots(2000), b = a.toSpliced(1000, 10, "x", "y"); return [a.length, b.length, b[999], b[1000], b[1001], b[1002], b[1991]]; }, () => { const a = [1.5, 2, 3], b = a.toSpliced(0, 0); b[0]++; a[0] += 5; return [a, b]; }, () => Array.prototype.toSpliced.call({ length: 3, 0: 1, 2: 3 }, 1, 1), () => Array.prototype.toSpliced.call({ length: 2 ** 53 - 1 }, 0, 0, 1), () => { const a = [1, 2, 3]; return a.toSpliced(0, { valueOf() { a.length = 1; return 1; } }); },
    ]);
    // The copies and the originals share no changes, also when numbers with a fraction change in place.
    out.push("copies " + runs(N, (i) => { const a = [i + 0.5, i + 0.25, "s", i]; const bs = [a.with(3, 1), a.toReversed(), a.toSpliced(1, 0, 0.125), a.slice(), a.concat([0.75])]; for (let k = 0; k < 4; k++) { a[0] += 1; a[1] *= 2; } bs[1][3]++; junk(3); return [a[0] - i, a[1] - 16 * i, bs[0][0] - i, bs[0][1] - i, bs[1][3] - i, bs[1][2] - i, bs[2][0] - i, bs[2][1], bs[2][2] - i, bs[3][0] - i, bs[4][4]]; }));
    section("fill", [
      () => { const a = [1, 2, 3].fill(2.5); junk(40); return a; }, () => { const a = new Array(5).fill(0.1); a[2] += 1; junk(40); return a; }, () => { const a = ["a", "b"].fill(1e300, 1); junk(40); return a; }, () => { const a = [1, 2]; a.fill({ x: 1.5 }); junk(40); return a[0] === a[1] && a; }, () => { const a = lots(700).fill(3.25, 10, 690); junk(60); return [a[9], a[10], a[689], a[690], a.reduce((x, y) => x + y)]; },
      () => { const a = [1, 2, 3, 4]; a.copyWithin(0, 2); junk(30); return a; }, () => { const a = [1, "x", 3]; a.splice(1, 1, 0.5, 0.25); junk(40); return a; }, () => { const a = [3, "x"]; a.unshift(0.5, 1.25); junk(40); return a; }, () => { const a = [[3.5, "b"], [1.5, "a"]].sort((x, y) => x[0] - y[0]); junk(40); return a; }, () => { const a = [1.5, "a", 2.5]; a.reverse(); junk(40); return a; },
    ]);

    // Strings.
    const S = ["abcdefgh", "", "żółć€", "a😀b", "x", "k".repeat(5000), new String("wrap")];
    section("substr", [
      () => S.map((s) => s.substr(1, 3)), () => S.map((s) => s.substr(-2)), () => S.map((s) => s.substr(-3, 2)), () => S.map((s) => s.substr(0).length), () => S.map((s) => s.substr().length), () => "abc".substr(1, undefined), () => "abc".substr(1, null), () => "abc".substr(NaN, 2), () => "abc".substr("1", "1"), () => "abc".substr(1.9, 1.9), () => "abc".substr(-Infinity, Infinity), () => "abc".substr(Infinity), () => "abc".substr(1, -1), () => "abc".substr(5, 1),
      () => "abc".substr({ valueOf: () => 1 }), () => "abc".substr(0, 2 ** 40), () => String.prototype.substr.call(12345, 1, 2), () => String.prototype.substr.call(null, 1), () => ("k".repeat(300) + "end").substr(-5, 4), () => "a\ud83d\ude00".substr(1, 1).charCodeAt(0),
    ]);
    section("concat", [
      () => "a".concat("b"), () => "a".concat(), () => "a".concat("b", "c", "d", "e"), () => "a".concat(1, null, undefined, true, 1.5, -0), () => "a".concat({ toString: () => "o" }, [1, 2]), () => "a".concat(Symbol()), () => "é".concat("ü", "x"), () => ("\ud83d".concat("\ude00")).length, () => "\ud83d".concat("\ude00") === "😀", () => "".concat("", ""), () => String.prototype.concat.call(5, "x"), () => String.prototype.concat.call(undefined, "x"), () => "ab".repeat(400).concat("c", "d".repeat(700)).length,
      () => { let s = "a"; for (let i = 0; i < 200; i++) s = s.concat("b", i); return s.length + s.slice(-6); }, () => { const a = "x".concat("y"), b = a.concat("1"), c = a.concat("2"); return a + b + c; }, () => "a".concat({ toString() { throw new EvalError("x"); } }),
    ]);

    // Object.prototype.toString.
    const tos = (v) => Object.prototype.toString.call(v);
    class Tagged { get [Symbol.toStringTag]() { return "Tagged"; } }
    class SubArray extends Array {}
    const nullProto = Object.create(null);
    section("toString", [
      () => [undefined, null, 1, "s", true, Symbol(), 1n, () => 1, class {}, {}, [], new Date(0), /x/, new Error("e"), new TypeError("e")].map(tos), () => [new Number(1), new String("s"), new Boolean(true), (function () { return arguments; })(), new Map(), new Set(), new WeakMap(), Promise.resolve(), new ArrayBuffer(1), new Uint8Array(1), new DataView(new ArrayBuffer(1))].map(tos),
      () => [Math, JSON, Reflect, globalThis === undefined, (function* () {})(), [].values(), new Map().keys(), async () => 1, function* () {}].map(tos), () => [new Tagged(), Object.create(new Tagged()), nullProto, new SubArray(1), Object.create([]), Object.create(null, { [Symbol.toStringTag]: { value: "own" } })].map(tos),
      () => [{ [Symbol.toStringTag]: "T" }, { [Symbol.toStringTag]: 1 }, { [Symbol.toStringTag]: undefined }, { [Symbol.toStringTag]: "" }, { [Symbol.toStringTag]: "é" }].map(tos), () => [new Proxy({}, {}), new Proxy([], {}), new Proxy(function () {}, {}), new Proxy({}, { get: (_, k) => k === Symbol.toStringTag ? "P" : undefined })].map(tos), () => ({}).toString() + [].toString() + `${{}}` + String({ a: 1 }) + ({ toString: Object.prototype.toString }).toString(),
      () => { const { proxy, revoke } = Proxy.revocable([], {}); revoke(); return tos(proxy); }, () => tos({ get [Symbol.toStringTag]() { throw new EvalError("x"); } }), () => { const e = Object.create(Error.prototype), f = Object.assign(new Error("m"), { extra: 1 }); return [tos(e), tos(f), tos(Object.setPrototypeOf(new Date(0), null)), tos(Object.setPrototypeOf([], null)), tos(Object.setPrototypeOf(/x/, {}))]; },
    ]);
    out.push("tag that appears later " + runs(N, (i) => { const o = { a: 1 }; if (i === 20) Object.prototype[Symbol.toStringTag] = "Later"; if (i === 40) delete Object.prototype[Symbol.toStringTag]; return [tos(o), tos({}), tos([]), tos(1), tos(new Date(0)), tos(nullProto)]; }));
    out.push("tag on one object " + (() => { const o = { a: 1 }, a = [1]; return runs(N, (i) => { if (i === 15) o[Symbol.toStringTag] = "One"; if (i === 30) delete o[Symbol.toStringTag]; if (i === 30) a[Symbol.toStringTag] = "Arr"; if (i === 45) Object.setPrototypeOf(o, new Tagged()); return [tos(o), tos(a), tos({ a: 1 }), tos([1])]; }); })());
    out.push("tag on Array.prototype " + runs(N, (i) => { if (i === 20) Array.prototype[Symbol.toStringTag] = "AP"; if (i === 40) delete Array.prototype[Symbol.toStringTag]; return [tos([]), tos([1.5]), tos({}), tos(new SubArray())]; }));
    out.push("tag on Number.prototype " + runs(N, (i) => { if (i === 20) Number.prototype[Symbol.toStringTag] = "NP"; if (i === 40) delete Number.prototype[Symbol.toStringTag]; return [tos(1), tos(1.5), tos("s"), tos(new Number(1))]; }));
    out.push("tag on an object between " + (() => { const top = {}, mid = Object.create(top), low = Object.create(mid); low.x = 1; return runs(N, (i) => { if (i === 10) top[Symbol.toStringTag] = "top"; if (i === 20) mid[Symbol.toStringTag] = "mid"; if (i === 30) delete mid[Symbol.toStringTag]; if (i === 40) Object.setPrototypeOf(mid, null); return tos(low); }); })());

    // Math.random.
    out.push("random " + (() => { let bad = 0, sum = 0; const seen = new Set(); for (let i = 0; i < 1000; i++) { const x = Math.random(i, "x"); if (!(x >= 0 && x < 1)) bad++; sum += x; seen.add(x); } return [bad, seen.size > 990, sum > 400 && sum < 600, Math.random.length, typeof (0, Math.random)()].join(); })());

    // Proxies.
    const sym = Symbol("s"), tagOf = Object.prototype.toString;
    const logger = (log, over = {}) => new Proxy(over, { get(h, trap) { return h[trap] !== undefined ? h[trap] : (...a) => { log.push(trap + ":" + a.slice(1).map((x) => typeof x === "object" && x !== null ? "obj" : typeof x === "symbol" ? "sym" : typeof x + " " + String(x)).join()); return Reflect[trap](...a); }; } });
    section("trap calls", [
      () => { const l = [], p = new Proxy({ a: 1, 5: "five", [sym]: 2 }, logger(l)); p.a; p[5]; p["5"]; p[sym]; p.none; p[1.5]; return l; }, () => { const l = [], p = new Proxy({ a: 1 }, logger(l)); p.a = 2; p[3] = 4; p[sym] = 5; return [l, p.a, p[3], p[sym]]; }, () => { const l = [], p = new Proxy({ a: 1 }, logger(l)); return ["a" in p, "b" in p, 7 in p, sym in p, Reflect.has(p, "a"), l]; },
      () => { const l = [], p = new Proxy({ a: 1, b: 2 }, logger(l)); return [delete p.a, delete p.zz, delete p[1], Reflect.deleteProperty(p, "b"), l]; }, () => { const l = [], p = new Proxy({ a: 1, [sym]: 1 }, logger(l)); return [Object.keys(p), Reflect.ownKeys(p).length, { ...p }.a, Object.entries(p), l]; }, () => { const l = [], p = new Proxy({ a: 1 }, logger(l)); const ks = []; for (const k in p) ks.push(k); l.length = 0; return [ks, Object.getOwnPropertyNames(p), JSON.stringify(p), l]; },
      () => { const l = [], p = new Proxy([1, 2.5], logger(l)); p.push(3); return [p.length, p[1], [...p], l.length]; }, () => { const l = [], p = new Proxy({}, logger(l)); Object.defineProperty(p, "x", { value: 1 }); return [Object.getOwnPropertyDescriptor(p, "x"), Object.isExtensible(p), Object.getPrototypeOf(p) === Object.prototype, l]; }, () => { const l = [], p = new Proxy(new Proxy({ a: 1 }, logger(l)), logger(l)); return [p.a, "a" in p, l]; },
    ]);
    const target = { a: 1, get g() { return this === target ? "target" : this.name; }, set s(v) { this.stored = v; }, name: "t" };
    section("no traps", [
      () => { const p = new Proxy(target, {}); return [p.a, p.g, p.none, "a" in p, "none" in p, p.toString === Object.prototype.toString, p.hasOwnProperty("a")]; }, () => { const p = new Proxy({ v: 1.5 }, {}); p.v += 1; p.w = "n"; return [p.v, p.w, Object.keys(p), delete p.v, p.v]; }, () => { const o = Object.create(new Proxy(target, {})); o.name = "o"; return [o.a, o.g, o.none, "a" in o]; },
      () => { const p = new Proxy([1, 2, 3], {}); return [p.length, p[1], p[9], p.map((x) => x * 2), Array.isArray(p)]; }, () => { const f = new Proxy(function (a, b) { return a + b; }, {}); return [f(1, 2), f.length, typeof f, f.call(null, 3, 4), f.x]; }, () => { const p = new Proxy(Object.freeze({ a: 1 }), {}); return [p.a, Reflect.set(p, "a", 2), Reflect.set(p, "b", 2), Reflect.deleteProperty(p, "a")]; }, () => { const p = new Proxy({ a: 1 }, null); return p.a; }, () => { const { proxy: p, revoke } = Proxy.revocable({ a: 1 }, {}); const x = p.a; revoke(); return [x, p.a]; },
    ]);
    out.push("target that changes " + (() => { const o = { a: 1 }, proto = {}, p = new Proxy(Object.setPrototypeOf(o, proto), {}); return runs(N, (i) => { if (i === 8) o.late = "own"; if (i === 16) proto.inh = "inherited"; if (i === 24) Object.defineProperty(o, "a", { get() { return this === p ? "proxy getter" : "getter"; }, configurable: true }); if (i === 32) delete o.late; if (i === 40) proto.late = "from proto"; if (i === 48) Object.setPrototypeOf(o, null); return [p.a, p.late, p.inh, typeof p.toString]; }); })());
    out.push("handler that changes " + (() => { const base = {}, h = Object.create(base), p = new Proxy({ a: 1, b: 2 }, h); return runs(N, (i) => { if (i === 8) h.get = (o, k) => "own trap " + String(k); if (i === 16) delete h.get; if (i === 24) base.get = (o, k) => "inherited trap"; if (i === 28) base.has = () => false; if (i === 32) h.get = null; if (i === 36) h.get = undefined; if (i === 40) h.get = 1; if (i === 44) Object.defineProperty(h, "get", { get() { return () => "from getter"; }, configurable: true }); if (i === 52) { delete h.get; delete base.get; } return [p.a, "a" in p]; }); })());
    section("invariants", [
      () => new Proxy(Object.freeze({ a: 1 }), { get: () => 2 }).a, () => new Proxy(Object.freeze({ a: 1 }), { get: () => 1 }).a, () => new Proxy(Object.freeze({ a: 1 }), { get: () => 2 }).b, () => new Proxy(Object.defineProperty({}, "a", { set() {}, configurable: false }), { get: () => 2 }).a, () => new Proxy(Object.defineProperty({ b: 1 }, "a", { value: NaN }), { get: () => NaN }).a, () => new Proxy(Object.seal({ a: 1 }), { get: () => 2 }).a,
      () => Reflect.set(new Proxy(Object.freeze({ a: 1 }), { set: () => true }), "a", 2), () => Reflect.set(new Proxy(Object.freeze({ a: 1 }), { set: () => true }), "a", 1), () => Reflect.set(new Proxy(Object.freeze({ a: 1 }), { set: () => true }), "b", 2), () => Reflect.set(new Proxy(Object.defineProperty({}, "a", { get() {} }), { set: () => true }), "a", 2), () => { "use strict"; new Proxy({ a: 1 }, { set: () => false }).a = 2; }, () => Reflect.set(new Proxy({ a: 1 }, { set: () => 0 }), "a", 2),
      () => "a" in new Proxy(Object.freeze({ a: 1 }), { has: () => false }), () => "b" in new Proxy(Object.freeze({ a: 1 }), { has: () => false }), () => "a" in new Proxy(Object.preventExtensions({ a: 1 }), { has: () => false }), () => "a" in new Proxy({ a: 1 }, { has: () => false }), () => "a" in new Proxy(Object.defineProperty({}, "a", { value: 1 }), { has: () => 0 }), () => "a" in new Proxy([1], { has: () => false }), () => "length" in new Proxy([1], { has: () => false }), () => "zz" in new Proxy({}, { has: () => "yes" }),
      () => delete new Proxy(Object.freeze({ a: 1 }), { deleteProperty: () => true }).a, () => delete new Proxy(Object.preventExtensions({ a: 1 }), { deleteProperty: () => true }).a, () => Reflect.deleteProperty(new Proxy({ a: 1 }, { deleteProperty: () => false }), "a"), () => delete new Proxy({ a: 1 }, { deleteProperty: () => true }).a,
      () => Object.keys(new Proxy({ a: 1, b: 2 }, { ownKeys: () => ["b", "zz"] })), () => Reflect.ownKeys(new Proxy({ a: 1 }, { ownKeys: () => ["b", "zz", sym] })), () => Reflect.ownKeys(new Proxy({ a: 1 }, { ownKeys: () => ["b", "b"] })), () => Reflect.ownKeys(new Proxy({ a: 1 }, { ownKeys: () => ["b", 1] })), () => Reflect.ownKeys(new Proxy({ a: 1 }, { ownKeys: () => 1 })), () => Reflect.ownKeys(new Proxy({ a: 1 }, { ownKeys: () => ({ length: 2, 0: "x", 1: "y" }) })), () => Reflect.ownKeys(new Proxy({ a: 1 }, { ownKeys: () => ["b", , "c"] })),
      () => Reflect.ownKeys(new Proxy(Object.freeze({ a: 1 }), { ownKeys: () => ["b"] })), () => Reflect.ownKeys(new Proxy(Object.freeze({ a: 1 }), { ownKeys: () => ["a", "b"] })), () => Reflect.ownKeys(new Proxy(Object.freeze({ a: 1 }), { ownKeys: () => ["a"] })), () => Reflect.ownKeys(new Proxy(Object.defineProperty({ b: 1 }, "a", { value: 1 }), { ownKeys: () => ["b"] })), () => Reflect.ownKeys(new Proxy(Object.defineProperty({ b: 1 }, "a", { value: 1 }), { ownKeys: () => ["a", "q"] })), () => Reflect.ownKeys(new Proxy([1], { ownKeys: () => ["0"] })),
      () => { const ks = Array.from({ length: 50 }, (_, i) => "k" + i); return [Reflect.ownKeys(new Proxy({}, { ownKeys: () => ks })).length, t(() => Reflect.ownKeys(new Proxy({}, { ownKeys: () => [...ks, "k7"] })))]; }, () => { const { proxy, revoke } = Proxy.revocable({}, {}); revoke(); return ["a" in proxy]; }, () => new Proxy({ a: 1 }, { get(o, k, r) { junk(20); return [k, r === undefined, o.a + 0.5]; } }).a,
    ]);

    // Reflect.
    const base = { v: 1.5, get me() { return this && this.id; }, id: "base", [sym]: "symbol", 7: "seven" };
    const child = Object.create(base, { id: { value: "child", enumerable: true } });
    section("reflect", [
      () => [Reflect.get(base, "v"), Reflect.get(child, "v"), Reflect.get(child, "me"), Reflect.get(base, "me", { id: "r" }), Reflect.get(base, "v", { v: 2 }), Reflect.get(base, "none"), Reflect.get(base, sym), Reflect.get(base, 7), Reflect.get(base, "7"), Reflect.get(base, "me", undefined)], () => [Reflect.get([1, 2.5], 1), Reflect.get([1, 2.5], "1"), Reflect.get([1, 2.5], "length"), Reflect.get(function f(a, b) {}, "length"), Reflect.get(new Uint8Array([4]), 0), Reflect.get(new String("ab"), 1)],
      () => [Reflect.get(base, { toString: () => "v" }), Reflect.get(base), Reflect.get({ undefined: 1 }), Reflect.get({ null: 1 }, null), Reflect.get({ 1.5: "f" }, 1.5), Reflect.get({ "-0": 1, 0: 2 }, -0)], () => Reflect.get(1, "v"), () => Reflect.get(), () => Reflect.get(null, "v"), () => Reflect.get("abc", "length"), () => Reflect.get(base, { toString() { throw new EvalError("k"); } }),
      () => [Reflect.has(base, "v"), Reflect.has(child, "v"), Reflect.has(base, "none"), Reflect.has(base, sym), Reflect.has(base, 7), Reflect.has(base, "7"), Reflect.has([1], 0), Reflect.has([1], 1), Reflect.has([1], "length"), Reflect.has(base, "toString"), Reflect.has(() => 1, "call"), Reflect.has(base, { toString: () => "v" }), Reflect.has(new Uint8Array(2), "1"), Reflect.has(new Uint8Array(2), "2")], () => Reflect.has(1, "v"), () => Reflect.has("abc", "length"), () => Reflect.has(), () => Reflect.has({ undefined: 1 }), () => Reflect.has(null, "x"),
      () => { const o = { a: 1 }, r = {}; return [Reflect.set(o, "a", 2.5), o.a, Reflect.set(o, "b", 3, r), o.b, r.b, Reflect.set(o, 5, "x"), o[5], Reflect.set(o, sym, 1), o[sym], Reflect.set(target, "s", 9, r), r.stored, Reflect.set(o, "a"), o.a]; }, () => { const o = Object.defineProperty({}, "x", { value: 1 }); return [Reflect.set(o, "x", 2), Reflect.set(Object.create(o), "x", 2), Reflect.deleteProperty(o, "x"), Reflect.deleteProperty(o, "y"), Reflect.set([], "length", 3)]; }, () => { const o = { a: 1, 3: 1, [sym]: 1 }; return [Reflect.deleteProperty(o, "a"), Reflect.deleteProperty(o, 3), Reflect.deleteProperty(o, sym), Reflect.ownKeys(o)]; },
    ]);
    section("symbols", [
      () => String.prototype.concat.call(sym), () => String.prototype.concat.call(sym, "a"), () => "a".concat(sym), () => "a".concat("b", sym), () => String.prototype.substr.call(sym, 1), () => "abc".substr(sym), () => [tagOf.call(sym), tagOf.call(Object(sym))], () => [1, 2].with(sym, 1), () => [1, 2.5].with(1, sym), () => [1, sym, 3].toReversed(), () => [1, 2].toSpliced(0, 1, sym, 5), () => Reflect.get(sym, "description"), () => Reflect.has(sym, "description"),
    ]);
    // Objects that deletes and many properties turn into dictionaries: a dictionary shape id is used again later.
    out.push("dictionaries " + (() => {
      const tags = [], many = {};
      for (let i = 0; i < 40; i++) many["k" + i] = i;
      for (let i = 0; i < 30; i++) delete many["k" + i];
      tags.push(runs(5, () => tagOf.call(many))); many[Symbol.toStringTag] = "Many"; tags.push(runs(5, () => tagOf.call(many))); delete many[Symbol.toStringTag]; tags.push(runs(5, () => tagOf.call(many)));
      tags.push(runs(60, (r) => { const d = {}; for (let i = 0; i < 20; i++) d["k" + i] = i; for (let i = 0; i < 18; i++) delete d["k" + i]; if (r % 20 === 0) { d[Symbol.toStringTag] = "D"; junk(300); } const p = new Proxy(d, {}); return [tagOf.call(d), tagOf.call(d), Reflect.get(d, "k18"), Reflect.get(d, "k1"), Reflect.has(d, "k19"), Reflect.has(d, "k2"), p.k18, "k1" in p]; }));
      return tags.join(" | ");
    })());

    out.push("reflect with changes " + (() => { const top = { t: 1 }, o = Object.create(top); return runs(N, (i) => { if (i === 10) o.k = 1.5; if (i === 20) o.k = "s"; if (i === 30) delete o.k; if (i === 40) top.k = "top"; if (i === 50) Object.defineProperty(top, "k", { get() { return this === o; } }); const key = i % 2 ? "k" : ["k"].join(); return [Reflect.get(o, key), Reflect.has(o, key), Reflect.get(o, "t"), Reflect.get(o, "zz")]; }); })());

    // A proxy that keeps all accesses in a log, as state libraries do, against plain objects.
    out.push("random operations " + (() => {
      let seed = 4242, hash = 0, count = 0; const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 8) % n; };
      const add = (v) => { const s = str(v); for (let i = 0; i < s.length; i++) hash = (Math.imul(hash, 31) + s.charCodeAt(i)) | 0; };
      const keys = ["a", "b", "c", "dd", "e1", 0, 1, 12, sym, "toString"];
      const wrap = (o) => new Proxy(o, { get(x, k, r) { count++; return Reflect.get(x, k, r); }, set(x, k, v, r) { count++; return Reflect.set(x, k, v, r); }, has(x, k) { count++; return Reflect.has(x, k); }, deleteProperty(x, k) { count++; return Reflect.deleteProperty(x, k); }, ownKeys(x) { count++; return Reflect.ownKeys(x); } });
      let plain = {}, twin = {}, p = wrap(twin), q = new Proxy(twin, {}), bad = 0;
      const same = (x, y) => { if (!Object.is(x, y)) bad++; add(typeof x === "function" ? "fn" : x); };
      for (let i = 0; i < 2500; i++) {
        const k = keys[rnd(keys.length)], v = [i, i + 0.5, "v" + i, null, undefined][rnd(5)], via = rnd(2) ? p : q;
        switch (rnd(9)) {
          case 0: case 1: same(plain[k], via[k]); break;
          case 2: case 3: plain[k] = v; via[k] = v; break;
          case 4: same(k in plain, k in via); break;
          case 5: same(delete plain[k], delete via[k]); break;
          case 6: same(Reflect.ownKeys(plain).length, Reflect.ownKeys(via).length); add(Object.keys(via)); break;
          case 7: same(JSON.stringify(plain), JSON.stringify(via)); break;
          case 8: if (rnd(12) === 0) { plain = Object.assign(rnd(2) ? {} : Object.create({ b: "proto" }), plain); twin = Object.assign(Object.create(Object.getPrototypeOf(plain)), twin); p = wrap(twin); q = new Proxy(twin, {}); } else same(Object.prototype.toString.call(plain), Object.prototype.toString.call(via)); break;
        }
      }
      return [bad, count, hash].join();
    })());
    return out.join("\n");
    })()
    """#

private let builtinFastPathExpected = #"""
    with [1,2.5,3.5,{a:1},null,undefined,1e+300,true]*3 | [1,"two",3.5,{a:1},null,undefined,1e+300,"last"]*3 | RangeError*3 | RangeError*3 | [7,1.5,-0,NaN,1e+300]*3 | [0.5,1.5,-0,NaN,"x"]*3 | [0.5,1.5,0.1,NaN,1e+300]*3 | [9,undefined,3]*3 | [1,9,3]*3 | RangeError*3 | [1,"two",5,{a:1},null,undefined,1e+300,true]*3 | [1,5,3.5,{a:1},null,undefined,1e+300,true]*3 | [5,"two",3.5,{a:1},null,undefined,1e+300,true]*3 | [5,"two",3.5,{a:1},null,undefined,1e+300,true]*3 | [1,"two",3.5,5,null,undefined,1e+300,true]*3 | RangeError*3 | [undefined,"two",3.5,{a:1},null,undefined,1e+300,true]*3 | [1,"two",3.5,undefined,null,undefined,1e+300,true]*3 | ["a","b"]*3 | ["a","x","c"]*3 | TypeError*3 | [[1,2.5,3],[4.5,2.5,3,5],false]*3 | [[3,2],false,true]*3 | ["0","1"]*3 | [3000,1499.25,"m",1501.25,1500,2999.25]*3 | [1,2,3,undefined,1]*3 | true*3
    toReversed [true,1e+300,undefined,null,{a:1},3.5,"two",1]*3 | [1e+300,NaN,-0,1.5,0.5]*3 | [3,undefined,1]*3 | []*3 | [1]*3 | [undefined,"a"]*3 | ["c","b","a"]*3 | TypeError*3 | [2500,2499,2498.25,0,1299,0]*3 | [[3,1,2],[1,2,3]]*3 | [[11.5,2.5],[3.5,1.5]]*3 | [2,"g"]*3 | [3,"p",1]*3 | [3,2,1]*3
    toSpliced [1,"two",3.5,{a:1},null,undefined,1e+300,true]*3 | [1,"two"]*3 | [1,"two",{a:1},null,undefined,1e+300,true]*3 | [1,"two","n",{a:1},null,undefined,1e+300,true]*3 | [1,"two",3.5,{a:1},null,undefined,"n",2.5,null,true]*3 | [1,"two",3.5,{a:1},null,undefined,1e+300,true]*3 | []*3 | [1,"two",3.5,{a:1},null,undefined,1e+300,true,"e"]*3 | [3.5,{a:1},null,undefined,1e+300,true]*3 | [1,"i","two",3.5,{a:1},null,undefined,1e+300,true]*3 | [1,"i"]*3 | [0.5,-0,NaN,1e+300]*3 | [0.5,9.5,-0,NaN,1e+300]*3 | [0.5,"s",1.5,-0,NaN,1e+300]*3 | [1,3,undefined,5]*3 | [1,2]*3 | [1,3]*3 | [1]*3 | ["z",1,2]*3 | [1,2,"z"]*3 | ["z",2]*3 | [2000,1992,999,"x","y",1010.25,1999.25]*3 | [[6.5,2,3],[2.5,2,3]]*3 | [1,3]*3 | TypeError*3 | [undefined,undefined]*3
    copies [4.5,4,0.5,0.25,1.5,0.25,0.5,0.125,0.25,0.5,0.75]*60
    fill [2.5,2.5,2.5]*3 | [0.1,0.1,1.1,0.1,0.1]*3 | ["a",1e+300]*3 | [{x:1.5},{x:1.5}]*3 | [9,3.25,3.25,690,9203]*3 | [3,4,3,4]*3 | [1,0.5,0.25,3]*3 | [0.5,1.25,3,"x"]*3 | [[1.5,"a"],[3.5,"b"]]*3 | [2.5,"a",1.5]*3
    substr ["bcd","","ółć","😀b","","kkk","rap"]*3 | ["gh","","ć€","\ude00b","x","kk","ap"]*3 | ["fg","","łć","😀","x","kk","ra"]*3 | [8,0,5,4,1,5000,4]*3 | [8,0,5,4,1,5000,4]*3 | "bc"*3 | ""*3 | "ab"*3 | "b"*3 | "b"*3 | "abc"*3 | ""*3 | ""*3 | ""*3 | "bc"*3 | "abc"*3 | "23"*3 | TypeError*3 | "kken"*3 | 55357*3
    concat "ab"*3 | "a"*3 | "abcde"*3 | "a1nullundefinedtrue1.50"*3 | "ao1,2"*3 | TypeError*3 | "éüx"*3 | 2*3 | true*3 | ""*3 | "5x"*3 | TypeError*3 | 1501*3 | "69198b199"*3 | "xyxy1xy2"*3 | EvalError*3
    toString ["[object Undefined]","[object Null]","[object Number]","[object String]","[object Boolean]","[object Symbol]","[object BigInt]","[object Function]","[object Function]","[object Object]","[object Array]","[object Date]","[object RegExp]","[object Error]","[object Error]"]*3 | ["[object Number]","[object String]","[object Boolean]","[object Arguments]","[object Map]","[object Set]","[object WeakMap]","[object Promise]","[object ArrayBuffer]","[object Uint8Array]","[object DataView]"]*3 | ["[object Math]","[object JSON]","[object Reflect]","[object Boolean]","[object Generator]","[object Array Iterator]","[object Map Iterator]","[object AsyncFunction]","[object GeneratorFunction]"]*3 | ["[object Tagged]","[object Tagged]","[object Object]","[object Array]","[object Object]","[object own]"]*3 | ["[object T]","[object Object]","[object Object]","[object ]","[object é]"]*3 | ["[object Object]","[object Array]","[object Function]","[object P]"]*3 | "[object Object][object Object][object Object][object Object]"*3 | TypeError*3 | EvalError*3 | ["[object Object]","[object Error]","[object Date]","[object Array]","[object RegExp]"]*3
    tag that appears later ["[object Object]","[object Object]","[object Array]","[object Number]","[object Date]","[object Object]"]*20 ["[object Later]","[object Later]","[object Later]","[object Later]","[object Later]","[object Object]"]*20 ["[object Object]","[object Object]","[object Array]","[object Number]","[object Date]","[object Object]"]*20
    tag on one object ["[object Object]","[object Array]","[object Object]","[object Array]"]*15 ["[object One]","[object Array]","[object Object]","[object Array]"]*15 ["[object Object]","[object Arr]","[object Object]","[object Array]"]*15 ["[object Tagged]","[object Arr]","[object Object]","[object Array]"]*15
    tag on Array.prototype ["[object Array]","[object Array]","[object Object]","[object Array]"]*20 ["[object AP]","[object AP]","[object Object]","[object AP]"]*20 ["[object Array]","[object Array]","[object Object]","[object Array]"]*20
    tag on Number.prototype ["[object Number]","[object Number]","[object String]","[object Number]"]*20 ["[object NP]","[object NP]","[object String]","[object NP]"]*20 ["[object Number]","[object Number]","[object String]","[object Number]"]*20
    tag on an object between "[object Object]"*10 "[object top]"*10 "[object mid]"*10 "[object top]"*10 "[object Object]"*20
    random 0,true,true,0,number
    trap calls ["get:string a,obj","get:string 5,obj","get:string 5,obj","get:sym,obj","get:string none,obj","get:string 1.5,obj"]*3 | [["set:string a,number 2,obj","getOwnPropertyDescriptor:string a","defineProperty:string a,obj","set:string 3,number 4,obj","getOwnPropertyDescriptor:string 3","defineProperty:string 3,obj","set:sym,number 5,obj","getOwnPropertyDescriptor:sym","defineProperty:sym,obj","get:string a,obj","get:string 3,obj","get:sym,obj"],2,4,5]*3 | [true,false,false,false,true,["has:string a","has:string b","has:string 7","has:sym","has:string a"]]*3 | [true,true,true,true,["deleteProperty:string a","deleteProperty:string zz","deleteProperty:string 1","deleteProperty:string b"]]*3 | [["a"],2,1,[["a",1]],["ownKeys:","getOwnPropertyDescriptor:string a","ownKeys:","ownKeys:","getOwnPropertyDescriptor:string a","get:string a,obj","getOwnPropertyDescriptor:sym","get:sym,obj","ownKeys:","getOwnPropertyDescriptor:string a","get:string a,obj"]]*3 | [["a"],["a"],"{\"a\":1}",["ownKeys:","get:string toJSON,obj","ownKeys:","getOwnPropertyDescriptor:string a","get:string a,obj"]]*3 | [3,2.5,[1,2.5,3],18]*3 | [{value:1,writable:false,enumerable:false,configurable:false},true,true,["defineProperty:string x,obj","getOwnPropertyDescriptor:string x","isExtensible:","getPrototypeOf:"]]*3 | [1,true,["get:string a,obj","get:string a,obj","getOwnPropertyDescriptor:string a","has:string a","has:string a"]]*3
    no traps [1,"t",undefined,true,false,true,true]*3 | [2.5,"n",["v","w"],true,undefined]*3 | [1,"o",undefined,true]*3 | [3,2,undefined,[2,4,6],true]*3 | [3,2,"function",7,undefined]*3 | [1,false,false,false]*3 | TypeError*3 | TypeError*3
    target that changes [1,undefined,undefined,"function"]*8 [1,"own",undefined,"function"]*8 [1,"own","inherited","function"]*8 ["proxy getter","own","inherited","function"]*8 ["proxy getter",undefined,"inherited","function"]*8 ["proxy getter","from proto","inherited","function"]*8 ["proxy getter",undefined,undefined,"undefined"]*12
    handler that changes [1,true]*8 ["own trap a",true]*8 [1,true]*8 ["inherited trap",true]*4 ["inherited trap",false]*4 [1,false]*8 TypeError*4 ["from getter",false]*8 [1,false]*8
    invariants TypeError*3 | 1*3 | 2*3 | TypeError*3 | NaN*3 | 2*3 | TypeError*3 | true*3 | true*3 | TypeError*3 | TypeError*3 | false*3 | TypeError*3 | false*3 | TypeError*3 | false*3 | TypeError*3 | false*3 | TypeError*3 | true*3 | TypeError*3 | TypeError*3 | false*3 | true*3 | ["b"]*3 | ["b","zz",Symbol(s)]*3 | TypeError*3 | TypeError*3 | TypeError*3 | ["x","y"]*3 | TypeError*3 | TypeError*3 | TypeError*3 | ["a"]*3 | TypeError*3 | ["a","q"]*3 | TypeError*3 | [50,"TypeError"]*3 | TypeError*3 | ["a",false,1.5]*3
    reflect [1.5,1.5,"child","r",1.5,undefined,"symbol","seven","seven",undefined]*3 | [2.5,2.5,2,2,4,"b"]*3 | [1.5,undefined,1,1,"f",2]*3 | TypeError*3 | TypeError*3 | TypeError*3 | TypeError*3 | EvalError*3 | [true,true,false,true,true,true,true,false,true,true,true,true,true,false]*3 | TypeError*3 | TypeError*3 | TypeError*3 | true*3 | TypeError*3 | [true,2.5,true,undefined,3,true,"x",true,1,true,9,true,undefined]*3 | [false,false,false,true,true]*3 | [true,true,true,[]]*3
    symbols TypeError*3 | TypeError*3 | TypeError*3 | TypeError*3 | TypeError*3 | TypeError*3 | ["[object Symbol]","[object Symbol]"]*3 | TypeError*3 | [1,Symbol(s)]*3 | [3,Symbol(s),1]*3 | [Symbol(s),5,2]*3 | TypeError*3 | TypeError*3
    dictionaries "[object Object]"*5 | "[object Many]"*5 | "[object Object]"*5 | ["[object D]","[object D]",18,undefined,true,false,18,false]*1 ["[object Object]","[object Object]",18,undefined,true,false,18,false]*19 ["[object D]","[object D]",18,undefined,true,false,18,false]*1 ["[object Object]","[object Object]",18,undefined,true,false,18,false]*19 ["[object D]","[object D]",18,undefined,true,false,18,false]*1 ["[object Object]","[object Object]",18,undefined,true,false,18,false]*19
    reflect with changes [undefined,false,1,undefined]*10 [1.5,true,1,undefined]*10 ["s",true,1,undefined]*10 [undefined,false,1,undefined]*10 ["top",true,1,undefined]*10 [true,true,1,undefined]*10
    random operations 0,2290,-968360204
    """#

@Suite("Builtin Fast Paths")
struct BuiltinFastPathTests {
    @Test("copies, strings, tags, proxies, and Reflect (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(builtinFastPathScript, moduleName: "builtinfastpath.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "builtinfastpath.js")
                    : try vm.loadModule(bytecode, sourceURL: "builtinfastpath.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), builtinFastPathExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    private static let probe = #"""
        const plain = { a: 1 }, list = [1], date = new Date(0), handler = {}, proxy = new Proxy(plain, handler);
        const tag = (v) => Object.prototype.toString.call(v).slice(8, -1);
        function probe() {
          let r;
          for (let i = 0; i < 40; i++) r = [tag(plain), tag(list), tag(date), tag(1), proxy.a, proxy.b, "b" in proxy, Reflect.get(plain, "b"), Reflect.has(plain, "b")].join();
          return r;
        }
        probe();
        """#

    @Test("a rollback, a fork, and a snapshot do not keep the lookups of the other state")
    func otherStates() throws {
        let before = "Object,Array,Date,Number,1,,false,,false", after = "New,New,New,New,trap,trap,true,proto,true"
        let change = """
            for (let i = 0; i < 9; i++) ({})["unused" + i] = i;
            Object.prototype[Symbol.toStringTag] = "New"; Object.prototype.b = "proto"; handler.get = () => "trap"; probe()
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

    @Test("each VM makes its own random numbers")
    func randomNumbers() throws {
        let script = "Array.from({ length: 200 }, () => Math.random()).join()"
        let vm = JSVM()
        var seen = Set<String>()
        for _ in 0..<2 { seen.insert(vm.readString(try vm.evaluate(script)) ?? "") }
        let checkpoint = try vm.checkpoint()
        for _ in 0..<2 {
            seen.insert(vm.readString(try vm.evaluate(script)) ?? "")
            try vm.rollback(to: checkpoint)
        }
        for _ in 0..<2 {
            let fork = try vm.fork()
            seen.insert(fork.readString(try fork.evaluate(script)) ?? "")
        }
        #expect(seen.count == 6)
    }

    @Test("functions of a second realm use the prototypes of their realm")
    func secondRealm() throws {
        for gcStress in [false, true] {
            let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.heap.gcStress = gcStress
            try vm.evaluate(Self.probe)
            let (_, otherGlobal) = try vm.createRealm()
            try vm.setGlobal("other", otherGlobal)
            #expect(vm.readString(try vm.evaluate(#"""
                (() => {
                  const O = other.Object, A = other.Array, a = [1.5, 2], b = new A(3, 4);
                  let r;
                  for (let i = 0; i < 40; i++) {
                    if (i === 20) O.prototype[Symbol.toStringTag] = "Other";
                    const x = A.prototype.toReversed.call(a), y = Array.prototype.with.call(b, 0, 9), z = A.prototype.toSpliced.call(a, 0, 1);
                    r = [x instanceof A, x.join(), y instanceof Array, y.join(), z instanceof A, tag(new O()), tag(b), tag({}), O.prototype.toString.call([]), other.Reflect.get(plain, "a")].join("|");
                  }
                  return r;
                })()
                """#)) == "true|2,1.5|true|9,4|true|Other|Other|Object|[object Array]|1")
            #expect(vm.readString(try vm.evaluate("probe()")) == "Object,Array,Date,Number,1,,false,,false")
        }
    }
}
