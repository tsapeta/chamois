import CChamoisABI
import Chamois
@testable import ChamoisVM
import Foundation
import Testing

// Operations that compiled code (AOT and JIT) does through shared functions in C: globals while the global object changes,
// builtins that are own properties of `Math`, `Object`, and `JSON`, `forEach` of Map and Set, and elements of typed arrays
// (`LLP 0003#calls-of-builtins-from-compiled-code` and `LLP 0003#pic-invalidation-and-epochs`). The expected string comes
// from Node.js.
private let compiledCodeScript = #"""
    const out = [];
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : typeof v === "bigint" ? v + "n" : Object.is(v, -0) ? "-0" : Array.isArray(v) ? "[" + v.map(str).join() + "]" : String(v);
    // Runs `f` many times, so that the caches are warm, and writes each different result with its count.
    function runs(name, n, f) { let last, count = 0; const parts = []; for (let i = 0; i < n; i++) { let v; try { v = str(f(i)); } catch (e) { v = e && e.name || "thrown " + str(e); } if (v === last) count++; else { if (count) parts.push(last + "*" + count); last = v; count = 1; } } parts.push(last + "*" + count); out.push(name + " " + parts.join(" ")); }

    // Functions that read and write globals, while the global object gets, loses, and changes properties.
    var total = 0, factor = 2;
    const lexical = 10;
    function twice(a) { return a * factor; }
    function useGlobals(i) { total = total + 1; return twice(i % 3) + lexical + Math.max(1, i % 2) + (typeof late === "undefined" ? 0 : late) + (total > 1e6 ? 1 : 0); }
    runs("globals", 420, (i) => {
      switch (i) {
        case 30: globalThis.fresh = 1; break;
        case 60: BigInt(5); break;
        case 90: late = 100; break;
        case 120: delete globalThis.late; break;
        case 150: Object.defineProperty(globalThis, "late", { get() { return 200; }, configurable: true }); break;
        case 180: Object.defineProperty(globalThis, "late", { value: 300, writable: true, configurable: true }); break;
        case 210: twice = (a) => a * 1000; break;
        case 240: factor = 3; twice = function (a) { return a + factor; }; break;
        case 270: for (let k = 0; k < 40; k++) globalThis["many" + k] = k; break;
        case 300: for (let k = 0; k < 40; k++) delete globalThis["many" + k]; break;
        case 330: Reflect.ownKeys({}); globalThis.other = 2; break;
        case 360: late = "text"; break;
        case 390: delete globalThis.late; break;
      }
      const a = useGlobals(0), b = useGlobals(1), c = useGlobals(2);
      return [a, b, c];
    });
    out.push("total " + total);

    // Builtins that are own properties of a builtin object, with all numbers of arguments.
    const mixed = [1, 2.5, -0, 0, NaN, Infinity, "3", null, undefined, true, { valueOf() { return 7; } }];
    function own3(a, b, c) { return [Math.min(a, b, c), Math.max(a, b, c), Math.min(), Math.max(a), Math.hypot(a, b), Math.pow(b, a), Math.imul(a, c), Math.sign(a)]; }
    runs("Math", 121, (i) => own3(mixed[i % 11], mixed[(i / 11) | 0], mixed[(i * 7) % 11]));
    runs("own methods", 120, (i) => {
      const o = i % 6 === 5 ? [i, , 3] : i % 6 === 4 ? "text" : i % 6 === 3 ? new Map([[1, 2]]) : { a: i % 6, b: [1], c: { d: null } };
      return [Object.keys(o), Array.isArray(o), JSON.stringify(o), Object.values(o).length, Object.entries(o).length, String.fromCharCode(65 + i % 3), Number.isInteger(o.a), Object.getPrototypeOf(o) === Array.prototype];
    });
    runs("own methods that change", 160, (i) => {
      if (i === 40) Math.min = (...a) => "mine" + a.length;
      if (i === 80) Math.min = Math.max;
      if (i === 100) Object.defineProperty(Math, "min", { get() { return () => "getter"; }, configurable: true });
      if (i === 120) delete Math.min;
      if (i === 140) Math.min = "text";
      return Math.min(3, 1, 2);
    });
    runs("namespace objects", 90, (i) => { const n = i % 3 === 0 ? Math : i % 3 === 1 ? { max: (a) => "plain" + a } : { __proto__: Math, x: 1 }; return n.max(i % 3, 1, 2); });

    // JSON: values, spaces, revivers, replacers, errors, `toJSON`, and getters.
    const text = '{"a":[1,2.5,{"b":"\\u017c\\n"}],"c":null,"d":true,"e":{"f":-0,"g":1e3}}';
    runs("JSON.parse", 60, (i) => {
      switch (i % 6) {
        case 0: return JSON.stringify(JSON.parse(text));
        case 1: return JSON.stringify(JSON.parse(text, (k, v) => typeof v === "number" ? v + 1 : v));
        case 2: return JSON.parse("{bad");
        case 3: return JSON.parse(12) + JSON.parse(" 7 ") + JSON.parse(true);
        case 4: return JSON.parse();
        default: return JSON.parse({ toString() { return "[1,2]"; } }).length;
      }
    });
    runs("JSON.stringify", 90, (i) => {
      switch (i % 9) {
        case 0: return JSON.stringify({ a: 1, b: [1, "x", null, undefined, () => 1], c: undefined, d: NaN });
        case 1: return JSON.stringify([1, { a: 2 }], null, 2);
        case 2: return JSON.stringify({ a: 1, b: 2 }, ["b"]);
        case 3: return JSON.stringify({ a: 1, b: "s" }, (k, v) => typeof v === "number" ? v * 2 : v);
        case 4: return JSON.stringify({ toJSON() { return { made: [i % 2, "é"] }; } });
        case 5: { const o = {}; o.o = o; return JSON.stringify(o); }
        case 6: return JSON.stringify({ get x() { throw new RangeError("x"); } });
        case 7: return JSON.stringify(undefined);
        default: return JSON.stringify({ get x() { const l = []; for (let k = 0; k < 40; k++) l.push({ k }); return l.length; }, y: "z".repeat(20) });
      }
    });
    function where(f) { try { f(); return "no error"; } catch (e) { return [e.name, e.stack.includes("where"), e.stack.includes("thrower")]; } }
    runs("errors in callbacks", 40, (i) => where(() => { const thrower = () => { throw new Error("t"); }; if (i % 4 === 0) JSON.stringify({ toJSON: thrower }); if (i % 4 === 1) new Map([[1, 1]]).forEach(thrower); if (i % 4 === 2) new Set([1]).forEach(thrower); if (i % 4 === 3) [1].map(thrower); }));

    // `forEach` of Map and Set: changes during the walk, results, receivers, and errors.
    runs("forEach of Map and Set", 80, (i) => {
      const m = new Map([["a", 1], ["b", 2], ["c", 3]]), s = new Set(["x", "y"]), log = [];
      switch (i % 8) {
        case 0: m.forEach((v, k, all) => { log.push(k + v + (all === m)); }); break;
        case 1: s.forEach(function (v, k, all) { log.push(v + k + (all === s) + this.id); }, { id: 5 }); break;
        case 2: m.forEach((v, k) => { log.push(k); if (k === "a") { m.delete("b"); m.set("d", 4); } if (k === "d" && m.size < 6) m.set("e", 5); }); break;
        case 3: s.forEach((v) => { log.push(v); if (v === "x") s.clear(); s.add("z" + s.size); if (log.length > 5) throw new TypeError("end"); }); break;
        case 4: m.forEach(Math.max); s.forEach(log.push.bind(log)); break;
        case 5: m.forEach("text"); break;
        case 6: Map.prototype.forEach.call(s, () => 1); break;
        default: m.forEach((v) => s.forEach((w) => { log.push({ v, w }.v + w); }));
      }
      return log.map(String);
    });

    // Typed arrays of all kinds with all kinds of indexes, on shared access sites.
    const read = (a, k) => a[k];
    const write = (a, k, v) => { a[k] = v; return a[k]; };
    const kinds = [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array];
    const keys = [0, 1, 3, 4, 5, -1, 0.5, -0, 2 ** 31, 2 ** 32, 4294967295, NaN, Infinity, "2", "x", "-0", "1.0"];
    const values = [1, -1, 200, 300, 70000, 1.5, -1.5, 2.5, NaN, Infinity, -0, 2 ** 31, 2 ** 53, "12", null, undefined, true];
    runs("typed array reads", 36, (i) => { const a = new kinds[i % 9]([1, 2, 3, 4, 5]); return keys.map((k) => read(a, k)); });
    runs("typed array writes", 36, (i) => { const a = new kinds[i % 9](6); return values.map((v, k) => write(a, k % 5, v)); });
    runs("typed array writes past the end", 36, (i) => { const a = new kinds[i % 9](3); const r = keys.map((k) => write(a, k, 9)); return [r, a.join(), Object.keys(a).join()]; });
    runs("typed array views", 27, (i) => { const b = new ArrayBuffer(32); new Uint8Array(b).set([1, 2, 3, 4, 5, 6, 7, 8, 200, 201, 202, 203, 204, 205, 206, 207]); const a = new kinds[i % 9](b, 8, 2); const before = [read(a, 0), read(a, 1), read(a, 2)]; write(a, 1, 65); write(a, 2, 66); return [before, new Uint8Array(b).join()]; });
    // All bits of a NaN in the data give the same value. The index is a number for the compiler here.
    const readAt = (a, k) => a[k + 1 | 0];
    runs("typed array reads of NaN and of large numbers", 12, (i) => { const b = new ArrayBuffer(24), w = new Uint32Array(b); w.fill([0xffffffff, 0x7ff80001, 0xfffa0000, 0x7fc00001][i % 4]); const f = [read(new Float64Array(b), 1), readAt(new Float64Array(b), 0), read(new Float32Array(b), 3), readAt(new Float32Array(b), 1)]; return [f, f.map((v) => typeof v + (v !== v)), read(w, 2), readAt(w, 4), readAt(w, 5), readAt(new Int32Array(b), -1), readAt(new Int16Array(b), 0), readAt(new Uint16Array(b), 0), readAt(new Int8Array(b), 2), readAt("text", 1), readAt([1, 2.5], 0), readAt([1, 2.5], 1), readAt({ 1: "one" }, 0)]; });
    runs("BigInt arrays", 20, (i) => { const a = i % 2 ? new BigInt64Array([1n, -2n]) : new BigUint64Array([1n, 2n]); write(a, 0, -5n); return [read(a, 0), read(a, 1), read(a, 2), read(a, -1), i % 4 < 2 ? 0 : write(a, 1, 5)]; });
    runs("detached and resized buffers", 30, (i) => {
      const b = new ArrayBuffer(8, { maxByteLength: 16 }), all = new Uint8Array(b), part = new Uint8Array(b, 4, 4), far = new Uint16Array(b, 6); write(all, 7, 77); const r = [read(all, 7), read(part, 3), read(far, 0)];
      b.resize(16); write(all, 12, 12); r.push(read(all, 12), all.length, read(part, 3), read(part, 4), far.length, read(far, 3));
      b.resize(5); r.push(read(all, 4), read(all, 5), read(part, 0), part.length, read(far, 0), write(part, 0, 5), write(all, 7, 5));
      b.resize(8); r.push(read(part, 0), read(part, 3), read(far, 0));
      const c = new ArrayBuffer(4), d = new Uint8Array(c); write(d, 1, 9); r.push(read(d, 1)); c.transfer(); r.push(read(d, 1), write(d, 1, 3), d.length); return r;
    });
    function sums(a, n) { let s = 0; for (let k = 0; k < n; k++) { const v = a[k]; if (v === undefined) s += 0.5; else s += v; a[k] = v + 1; } return s; }
    // Computed names on shared access sites, while the prototypes and the shapes of the objects change.
    const at = (o, k) => o[k];
    const names = ["id", "name", "kind", "a long name with more than 32 bytes in it", "\u017c\u00f3\u0142w", "extra", "toString", "none", "12"];
    function record(i) { const o = { id: i, name: "n" + i, kind: i & 1 }; o["a long name with more than 32 bytes in it"] = 4; o["\u017c\u00f3\u0142w"] = 5; for (let k = 0; k < 7; k++) o["more" + k] = k; o.extra = "e"; return o; }
    function Base(i) { this.id = i; } Base.prototype.name = "base";
    let records = []; for (let i = 0; i < 6; i++) records.push(i % 3 === 2 ? new Base(i) : record(i));
    runs("computed names", 40, (i) => {
      switch (i) {
        case 4: Object.prototype.none = "inherited"; break;
        case 8: delete Object.prototype.none; break;
        case 12: Base.prototype.kind = "added"; break;
        case 16: Object.defineProperty(records[0], "name", { get() { return "getter"; }, configurable: true, enumerable: true }); break;
        case 20: BigInt(5); Object.prototype[12] = "twelve"; break;
        case 24: delete Object.prototype[12]; delete records[1].kind; break;
        case 28: Object.setPrototypeOf(records[2], { name: "other", none: 0 }); break;
        case 32: Object.setPrototypeOf(records[3], null); records[3].none = -0; break;
        case 36: records = records.map((r) => ({ ...r })); break;
      }
      let last; for (let round = 0; round < 3; round++) last = records.map((r) => names.map((k) => { const v = at(r, k); return typeof v === "function" ? "function" : v; }));
      return last;
    });
    // Small functions, which AOT code writes into the caller, at sites that see objects with many shapes.
    let sumOfReads = 0;
    function addPoint(o) { sumOfReads += o.x + o.y; }
    function xOf(o) { return o.x; }
    function Point(k) { this["own" + k] = k; this.x = 10; this.y = 20; }
    const points = []; for (let k = 0; k < 12; k++) points.push(new Point(k));
    const far = {}; for (let k = 0; k < 20; k++) far["far" + k] = k; far.x = 1; far.y = 2;
    const others = [far, { z: 1, __proto__: { x: 3, y: 4 } }, { get x() { return 5; }, y: 6 }, { x: 0.5, y: -0 }, { x: "text", y: 1 }, Object.assign([], { x: 7, y: 8 }), Object.assign(() => 1, { x: 9, y: 1 })];
    function walk(list, n) { sumOfReads = 0; for (let k = 0; k < n; k++) addPoint(list[k % list.length]); return sumOfReads; }
    function lastX(list, n) { let v; for (let k = 0; k < n; k++) v = xOf(list[k % list.length]); return v; }
    runs("many shapes in small functions", 48, (i) => {
      if (i === 8) points.push(...others.slice(0, 4));
      if (i === 16) { Object.prototype.y = 100; delete points[3].y; points[4].x = 1.5; }
      if (i === 24) { delete Object.prototype.y; points[3].y = 20; }
      if (i === 32) Object.defineProperty(points[5], "x", { get() { return 50; } });
      if (i === 40) points.push(...others.slice(4));
      return [walk(points, 60), lastX(points, 40 + i % 4)];
    });
    runs("one loop for arrays of all kinds", 66, (i) => { const k = i % 11, a = k < 9 ? new kinds[k]([250, 2, 3]) : k === 9 ? [1, 2.5, 3] : [1, 2, 3]; return [sums(a, k < 9 ? 5 : 3), a.join()]; });
    out.join("\n");
    """#

private let compiledCodeExpected = #"""
    globals [11,13,15]*90 [111,113,115]*30 [11,13,15]*30 [211,213,215]*30 [311,313,315]*30 [311,1311,2311]*30 [314,315,316]*120 ["14text0","15text0","16text0"]*30 [14,15,16]*30
    total 1260
    Math [1,1,Infinity,1,1.4142135623730951,1,1,1]*1 [0,2.5,Infinity,2.5,2.6925824035672523,1,0,1]*1 [-0,1,Infinity,-0,1,1,0,-0]*1 [0,7,Infinity,0,1,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,NaN,0,1]*1 [1,3,Infinity,3,3.1622776601683795,1,3,1]*1 [0,Infinity,Infinity,0,1,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,1.4142135623730951,1,0,1]*1 [NaN,NaN,Infinity,7,7.0710678118654755,1,0,1]*1 [1,2.5,Infinity,1,2.6925824035672523,2.5,1,1]*1 [0,2.5,Infinity,2.5,3.5355339059327378,9.882117688026186,0,1]*1 [-0,2.5,Infinity,-0,2.5,1,0,-0]*1 [0,7,Infinity,0,2.5,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,Infinity,0,1]*1 [1,3,Infinity,3,3.905124837953328,15.625,3,1]*1 [0,Infinity,Infinity,0,2.5,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,2.6925824035672523,2.5,0,1]*1 [NaN,NaN,Infinity,7,7.433034373659253,610.3515625,0,1]*1 [-0,1,Infinity,1,1,-0,1,1]*1 [-0,2.5,Infinity,2.5,2.5,0,0,1]*1 [-0,0,Infinity,-0,0,1,0,-0]*1 [-0,7,Infinity,0,0,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,0,0,1]*1 [-0,3,Infinity,3,3,-0,3,1]*1 [-0,Infinity,Infinity,0,0,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,1,-0,0,1]*1 [NaN,NaN,Infinity,7,7,-0,0,1]*1 [0,1,Infinity,1,1,0,1,1]*1 [0,2.5,Infinity,2.5,2.5,0,0,1]*1 [-0,0,Infinity,-0,0,1,0,-0]*1 [0,7,Infinity,0,0,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,0,0,1]*1 [0,3,Infinity,3,3,0,3,1]*1 [0,Infinity,Infinity,0,0,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,1,0,0,1]*1 [NaN,NaN,Infinity,7,7,0,0,1]*1 [NaN,NaN,Infinity,1,NaN,NaN,1,1]*1 [NaN,NaN,Infinity,2.5,NaN,NaN,0,1]*1 [NaN,NaN,Infinity,-0,NaN,1,0,-0]*1 [NaN,NaN,Infinity,0,NaN,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,Infinity,Infinity,NaN,0,1]*1 [NaN,NaN,Infinity,3,NaN,NaN,3,1]*1 [NaN,NaN,Infinity,0,NaN,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,NaN,NaN,0,1]*1 [NaN,NaN,Infinity,7,NaN,NaN,0,1]*1 [1,Infinity,Infinity,1,Infinity,Infinity,1,1]*1 [0,Infinity,Infinity,2.5,Infinity,Infinity,0,1]*1 [-0,Infinity,Infinity,-0,Infinity,1,0,-0]*1 [0,Infinity,Infinity,0,Infinity,1,0,0]*1 [NaN,NaN,Infinity,NaN,Infinity,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,Infinity,0,1]*1 [1,Infinity,Infinity,3,Infinity,Infinity,3,1]*1 [0,Infinity,Infinity,0,Infinity,1,0,0]*1 [NaN,NaN,Infinity,NaN,Infinity,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,Infinity,Infinity,0,1]*1 [NaN,NaN,Infinity,7,Infinity,Infinity,0,1]*1 [1,3,Infinity,1,3.1622776601683795,3,1,1]*1 [0,3,Infinity,2.5,3.905124837953328,15.588457268119896,0,1]*1 [-0,3,Infinity,-0,3,1,0,-0]*1 [0,7,Infinity,0,3,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,Infinity,0,1]*1 [1,3,Infinity,3,4.242640687119286,27,3,1]*1 [0,Infinity,Infinity,0,3,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,3.1622776601683795,3,0,1]*1 [NaN,NaN,Infinity,7,7.615773105863909,2187,0,1]*1 [0,1,Infinity,1,1,0,1,1]*1 [0,2.5,Infinity,2.5,2.5,0,0,1]*1 [-0,0,Infinity,-0,0,1,0,-0]*1 [0,7,Infinity,0,0,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,0,0,1]*1 [0,3,Infinity,3,3,0,3,1]*1 [0,Infinity,Infinity,0,0,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,1,0,0,1]*1 [NaN,NaN,Infinity,7,7,0,0,1]*1 [NaN,NaN,Infinity,1,NaN,NaN,1,1]*1 [NaN,NaN,Infinity,2.5,NaN,NaN,0,1]*1 [NaN,NaN,Infinity,-0,NaN,1,0,-0]*1 [NaN,NaN,Infinity,0,NaN,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,Infinity,Infinity,NaN,0,1]*1 [NaN,NaN,Infinity,3,NaN,NaN,3,1]*1 [NaN,NaN,Infinity,0,NaN,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,NaN,NaN,0,1]*1 [NaN,NaN,Infinity,7,NaN,NaN,0,1]*1 [1,1,Infinity,1,1.4142135623730951,1,1,1]*1 [0,2.5,Infinity,2.5,2.6925824035672523,1,0,1]*1 [-0,1,Infinity,-0,1,1,0,-0]*1 [0,7,Infinity,0,1,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,NaN,0,1]*1 [1,3,Infinity,3,3.1622776601683795,1,3,1]*1 [0,Infinity,Infinity,0,1,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,1.4142135623730951,1,0,1]*1 [NaN,NaN,Infinity,7,7.0710678118654755,1,0,1]*1 [1,7,Infinity,1,7.0710678118654755,7,1,1]*1 [0,7,Infinity,2.5,7.433034373659253,129.64181424216494,0,1]*1 [-0,7,Infinity,-0,7,1,0,-0]*1 [0,7,Infinity,0,7,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [-0,Infinity,Infinity,Infinity,Infinity,Infinity,0,1]*1 [1,7,Infinity,3,7.615773105863909,343,3,1]*1 [0,Infinity,Infinity,0,7,1,0,0]*1 [NaN,NaN,Infinity,NaN,NaN,NaN,0,NaN]*1 [NaN,NaN,Infinity,1,7.0710678118654755,7,0,1]*1 [NaN,NaN,Infinity,7,9.899494936611665,823543,0,1]*1
    own methods [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[5,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[11,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[17,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[23,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[29,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[35,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[41,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[47,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[53,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[59,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[65,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[71,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[77,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[83,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[89,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[95,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[101,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[107,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[113,null,3]",2,2,"C",false,true]*1 [["a","b","c"],false,"{\"a\":0,\"b\":[1],\"c\":{\"d\":null}}",3,3,"A",true,false]*1 [["a","b","c"],false,"{\"a\":1,\"b\":[1],\"c\":{\"d\":null}}",3,3,"B",true,false]*1 [["a","b","c"],false,"{\"a\":2,\"b\":[1],\"c\":{\"d\":null}}",3,3,"C",true,false]*1 [[],false,"{}",0,0,"A",false,false]*1 [["0","1","2","3"],false,"\"text\"",4,4,"B",false,false]*1 [["0","2"],true,"[119,null,3]",2,2,"C",false,true]*1
    own methods that change 1*40 "mine3"*40 3*20 "getter"*20 TypeError*40
    namespace objects 2*1 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*2 "plain1"*1 2*1
    JSON.parse "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1 "{\"a\":[1,2.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":0,\"g\":1000}}"*1 "{\"a\":[2,3.5,{\"b\":\"ż\\n\"}],\"c\":null,\"d\":true,\"e\":{\"f\":1,\"g\":1001}}"*1 SyntaxError*1 20*1 SyntaxError*1 2*1
    JSON.stringify "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[0,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[1,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[0,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[1,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[0,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[1,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[0,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[1,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[0,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1 "{\"a\":1,\"b\":[1,\"x\",null,null,null],\"d\":null}"*1 "[\n  1,\n  {\n    \"a\": 2\n  }\n]"*1 "{\"b\":2}"*1 "{\"a\":2,\"b\":\"s\"}"*1 "{\"made\":[1,\"é\"]}"*1 TypeError*1 RangeError*1 undefined*1 "{\"x\":40,\"y\":\"zzzzzzzzzzzzzzzzzzzz\"}"*1
    errors in callbacks ["Error",true,true]*40
    forEach of Map and Set ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1 ["a1true","b2true","c3true"]*1 ["xxtrue5","yytrue5"]*1 ["a","c","d","e"]*1 TypeError*1 ["x","x","[object Set]","y","y","[object Set]"]*1 TypeError*2 ["1x","1y","2x","2y","3x","3y"]*1
    typed array reads [1,2,4,5,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,undefined,3,undefined,undefined,undefined]*36
    typed array writes [1,-1,-56,44,112,1,-1,2,0,0,0,0,0,12,0,0,1]*1 [1,255,200,44,112,1,255,2,0,0,0,0,0,12,0,0,1]*1 [1,0,200,255,255,2,0,2,0,255,0,255,255,12,0,0,1]*1 [1,-1,200,300,4464,1,-1,2,0,0,0,0,0,12,0,0,1]*1 [1,65535,200,300,4464,1,65535,2,0,0,0,0,0,12,0,0,1]*1 [1,-1,200,300,70000,1,-1,2,0,0,0,-2147483648,0,12,0,0,1]*1 [1,4294967295,200,300,70000,1,4294967295,2,0,0,0,2147483648,0,12,0,0,1]*1 [1,-1,200,300,70000,1.5,-1.5,2.5,NaN,Infinity,-0,2147483648,9007199254740992,12,0,NaN,1]*2 [1,-1,-56,44,112,1,-1,2,0,0,0,0,0,12,0,0,1]*1 [1,255,200,44,112,1,255,2,0,0,0,0,0,12,0,0,1]*1 [1,0,200,255,255,2,0,2,0,255,0,255,255,12,0,0,1]*1 [1,-1,200,300,4464,1,-1,2,0,0,0,0,0,12,0,0,1]*1 [1,65535,200,300,4464,1,65535,2,0,0,0,0,0,12,0,0,1]*1 [1,-1,200,300,70000,1,-1,2,0,0,0,-2147483648,0,12,0,0,1]*1 [1,4294967295,200,300,70000,1,4294967295,2,0,0,0,2147483648,0,12,0,0,1]*1 [1,-1,200,300,70000,1.5,-1.5,2.5,NaN,Infinity,-0,2147483648,9007199254740992,12,0,NaN,1]*2 [1,-1,-56,44,112,1,-1,2,0,0,0,0,0,12,0,0,1]*1 [1,255,200,44,112,1,255,2,0,0,0,0,0,12,0,0,1]*1 [1,0,200,255,255,2,0,2,0,255,0,255,255,12,0,0,1]*1 [1,-1,200,300,4464,1,-1,2,0,0,0,0,0,12,0,0,1]*1 [1,65535,200,300,4464,1,65535,2,0,0,0,0,0,12,0,0,1]*1 [1,-1,200,300,70000,1,-1,2,0,0,0,-2147483648,0,12,0,0,1]*1 [1,4294967295,200,300,70000,1,4294967295,2,0,0,0,2147483648,0,12,0,0,1]*1 [1,-1,200,300,70000,1.5,-1.5,2.5,NaN,Infinity,-0,2147483648,9007199254740992,12,0,NaN,1]*2 [1,-1,-56,44,112,1,-1,2,0,0,0,0,0,12,0,0,1]*1 [1,255,200,44,112,1,255,2,0,0,0,0,0,12,0,0,1]*1 [1,0,200,255,255,2,0,2,0,255,0,255,255,12,0,0,1]*1 [1,-1,200,300,4464,1,-1,2,0,0,0,0,0,12,0,0,1]*1 [1,65535,200,300,4464,1,65535,2,0,0,0,0,0,12,0,0,1]*1 [1,-1,200,300,70000,1,-1,2,0,0,0,-2147483648,0,12,0,0,1]*1 [1,4294967295,200,300,70000,1,4294967295,2,0,0,0,2147483648,0,12,0,0,1]*1 [1,-1,200,300,70000,1.5,-1.5,2.5,NaN,Infinity,-0,2147483648,9007199254740992,12,0,NaN,1]*2
    typed array writes past the end [[9,9,undefined,undefined,undefined,undefined,undefined,9,undefined,undefined,undefined,undefined,undefined,9,9,undefined,9],"9,9,9","0,1,2,x,1.0"]*36
    typed array views [[-56,-55,undefined],"1,2,3,4,5,6,7,8,200,65,202,203,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[200,201,undefined],"1,2,3,4,5,6,7,8,200,65,202,203,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*2 [[-13880,-13366,undefined],"1,2,3,4,5,6,7,8,200,201,65,0,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[51656,52170,undefined],"1,2,3,4,5,6,7,8,200,201,65,0,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-875902520,-808530484,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,65,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[3419064776,3486436812,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,65,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-26579856,-6939187200,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,0,0,130,66,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-2.786600511251514e+76,0,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,204,205,206,207,0,0,0,0,0,64,80,64,0,0,0,0,0,0,0,0"]*1 [[-56,-55,undefined],"1,2,3,4,5,6,7,8,200,65,202,203,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[200,201,undefined],"1,2,3,4,5,6,7,8,200,65,202,203,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*2 [[-13880,-13366,undefined],"1,2,3,4,5,6,7,8,200,201,65,0,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[51656,52170,undefined],"1,2,3,4,5,6,7,8,200,201,65,0,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-875902520,-808530484,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,65,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[3419064776,3486436812,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,65,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-26579856,-6939187200,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,0,0,130,66,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-2.786600511251514e+76,0,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,204,205,206,207,0,0,0,0,0,64,80,64,0,0,0,0,0,0,0,0"]*1 [[-56,-55,undefined],"1,2,3,4,5,6,7,8,200,65,202,203,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[200,201,undefined],"1,2,3,4,5,6,7,8,200,65,202,203,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*2 [[-13880,-13366,undefined],"1,2,3,4,5,6,7,8,200,201,65,0,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[51656,52170,undefined],"1,2,3,4,5,6,7,8,200,201,65,0,204,205,206,207,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-875902520,-808530484,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,65,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[3419064776,3486436812,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,65,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-26579856,-6939187200,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,0,0,130,66,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"]*1 [[-2.786600511251514e+76,0,undefined],"1,2,3,4,5,6,7,8,200,201,202,203,204,205,206,207,0,0,0,0,0,64,80,64,0,0,0,0,0,0,0,0"]*1
    typed array reads of NaN and of large numbers [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],4294967295,4294967295,undefined,-1,-1,65535,-1,"x",2.5,undefined,"one"]*1 [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],2146959361,2146959361,undefined,2146959361,32760,32760,127,"x",2.5,undefined,"one"]*1 [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],4294574080,4294574080,undefined,-393216,-6,65530,-1,"x",2.5,undefined,"one"]*1 [[2.2471196310109267e+307,2.2471196310109267e+307,NaN,NaN],["numberfalse","numberfalse","numbertrue","numbertrue"],2143289345,2143289345,undefined,2143289345,32704,32704,127,"x",2.5,undefined,"one"]*1 [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],4294967295,4294967295,undefined,-1,-1,65535,-1,"x",2.5,undefined,"one"]*1 [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],2146959361,2146959361,undefined,2146959361,32760,32760,127,"x",2.5,undefined,"one"]*1 [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],4294574080,4294574080,undefined,-393216,-6,65530,-1,"x",2.5,undefined,"one"]*1 [[2.2471196310109267e+307,2.2471196310109267e+307,NaN,NaN],["numberfalse","numberfalse","numbertrue","numbertrue"],2143289345,2143289345,undefined,2143289345,32704,32704,127,"x",2.5,undefined,"one"]*1 [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],4294967295,4294967295,undefined,-1,-1,65535,-1,"x",2.5,undefined,"one"]*1 [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],2146959361,2146959361,undefined,2146959361,32760,32760,127,"x",2.5,undefined,"one"]*1 [[NaN,NaN,NaN,NaN],["numbertrue","numbertrue","numbertrue","numbertrue"],4294574080,4294574080,undefined,-393216,-6,65530,-1,"x",2.5,undefined,"one"]*1 [[2.2471196310109267e+307,2.2471196310109267e+307,NaN,NaN],["numberfalse","numberfalse","numbertrue","numbertrue"],2143289345,2143289345,undefined,2143289345,32704,32704,127,"x",2.5,undefined,"one"]*1
    BigInt arrays [18446744073709551611n,2n,undefined,undefined,0]*1 [-5n,-2n,undefined,undefined,0]*1 TypeError*2 [18446744073709551611n,2n,undefined,undefined,0]*1 [-5n,-2n,undefined,undefined,0]*1 TypeError*2 [18446744073709551611n,2n,undefined,undefined,0]*1 [-5n,-2n,undefined,undefined,0]*1 TypeError*2 [18446744073709551611n,2n,undefined,undefined,0]*1 [-5n,-2n,undefined,undefined,0]*1 TypeError*2 [18446744073709551611n,2n,undefined,undefined,0]*1 [-5n,-2n,undefined,undefined,0]*1 TypeError*2
    detached and resized buffers [77,77,19712,12,16,77,undefined,5,12,0,undefined,undefined,0,undefined,undefined,undefined,0,0,0,9,undefined,undefined,0]*30
    computed names [[0,"n0",0,4,5,"e","function",undefined,undefined],[1,"n1",1,4,5,"e","function",undefined,undefined],[2,"base",undefined,undefined,undefined,undefined,"function",undefined,undefined],[3,"n3",1,4,5,"e","function",undefined,undefined],[4,"n4",0,4,5,"e","function",undefined,undefined],[5,"base",undefined,undefined,undefined,undefined,"function",undefined,undefined]]*4 [[0,"n0",0,4,5,"e","function","inherited",undefined],[1,"n1",1,4,5,"e","function","inherited",undefined],[2,"base",undefined,undefined,undefined,undefined,"function","inherited",undefined],[3,"n3",1,4,5,"e","function","inherited",undefined],[4,"n4",0,4,5,"e","function","inherited",undefined],[5,"base",undefined,undefined,undefined,undefined,"function","inherited",undefined]]*4 [[0,"n0",0,4,5,"e","function",undefined,undefined],[1,"n1",1,4,5,"e","function",undefined,undefined],[2,"base",undefined,undefined,undefined,undefined,"function",undefined,undefined],[3,"n3",1,4,5,"e","function",undefined,undefined],[4,"n4",0,4,5,"e","function",undefined,undefined],[5,"base",undefined,undefined,undefined,undefined,"function",undefined,undefined]]*4 [[0,"n0",0,4,5,"e","function",undefined,undefined],[1,"n1",1,4,5,"e","function",undefined,undefined],[2,"base","added",undefined,undefined,undefined,"function",undefined,undefined],[3,"n3",1,4,5,"e","function",undefined,undefined],[4,"n4",0,4,5,"e","function",undefined,undefined],[5,"base","added",undefined,undefined,undefined,"function",undefined,undefined]]*4 [[0,"getter",0,4,5,"e","function",undefined,undefined],[1,"n1",1,4,5,"e","function",undefined,undefined],[2,"base","added",undefined,undefined,undefined,"function",undefined,undefined],[3,"n3",1,4,5,"e","function",undefined,undefined],[4,"n4",0,4,5,"e","function",undefined,undefined],[5,"base","added",undefined,undefined,undefined,"function",undefined,undefined]]*4 [[0,"getter",0,4,5,"e","function",undefined,"twelve"],[1,"n1",1,4,5,"e","function",undefined,"twelve"],[2,"base","added",undefined,undefined,undefined,"function",undefined,"twelve"],[3,"n3",1,4,5,"e","function",undefined,"twelve"],[4,"n4",0,4,5,"e","function",undefined,"twelve"],[5,"base","added",undefined,undefined,undefined,"function",undefined,"twelve"]]*4 [[0,"getter",0,4,5,"e","function",undefined,undefined],[1,"n1",undefined,4,5,"e","function",undefined,undefined],[2,"base","added",undefined,undefined,undefined,"function",undefined,undefined],[3,"n3",1,4,5,"e","function",undefined,undefined],[4,"n4",0,4,5,"e","function",undefined,undefined],[5,"base","added",undefined,undefined,undefined,"function",undefined,undefined]]*4 [[0,"getter",0,4,5,"e","function",undefined,undefined],[1,"n1",undefined,4,5,"e","function",undefined,undefined],[2,"other",undefined,undefined,undefined,undefined,"function",0,undefined],[3,"n3",1,4,5,"e","function",undefined,undefined],[4,"n4",0,4,5,"e","function",undefined,undefined],[5,"base","added",undefined,undefined,undefined,"function",undefined,undefined]]*4 [[0,"getter",0,4,5,"e","function",undefined,undefined],[1,"n1",undefined,4,5,"e","function",undefined,undefined],[2,"other",undefined,undefined,undefined,undefined,"function",0,undefined],[3,"n3",1,4,5,"e",undefined,-0,undefined],[4,"n4",0,4,5,"e","function",undefined,undefined],[5,"base","added",undefined,undefined,undefined,"function",undefined,undefined]]*4 [[0,"getter",0,4,5,"e","function",undefined,undefined],[1,"n1",undefined,4,5,"e","function",undefined,undefined],[2,undefined,undefined,undefined,undefined,undefined,"function",undefined,undefined],[3,"n3",1,4,5,"e","function",-0,undefined],[4,"n4",0,4,5,"e","function",undefined,undefined],[5,undefined,undefined,undefined,undefined,undefined,"function",undefined,undefined]]*4
    many shapes in small functions [1800,10]*8 [1504.5,10]*8 [1790.5,10]*8 [1470.5,10]*8 [1630.5,10]*8 ["413text115103030303021.57030303030303037110.5text115103030303021.57030303030303037110.5text11510303030",10]*3 ["413text115103030303021.57030303030303037110.5text115103030303021.57030303030303037110.5text11510303030",1.5]*1 ["413text115103030303021.57030303030303037110.5text115103030303021.57030303030303037110.5text11510303030",10]*3 ["413text115103030303021.57030303030303037110.5text115103030303021.57030303030303037110.5text11510303030",1.5]*1
    one loop for arrays of all kinds [0,"-5,3,4"]*1 [256,"251,3,4"]*8 [6.5,"2,3.5,4"]*1 [6,"2,3,4"]*1 [0,"-5,3,4"]*1 [256,"251,3,4"]*8 [6.5,"2,3.5,4"]*1 [6,"2,3,4"]*1 [0,"-5,3,4"]*1 [256,"251,3,4"]*8 [6.5,"2,3.5,4"]*1 [6,"2,3,4"]*1 [0,"-5,3,4"]*1 [256,"251,3,4"]*8 [6.5,"2,3.5,4"]*1 [6,"2,3,4"]*1 [0,"-5,3,4"]*1 [256,"251,3,4"]*8 [6.5,"2,3.5,4"]*1 [6,"2,3,4"]*1 [0,"-5,3,4"]*1 [256,"251,3,4"]*8 [6.5,"2,3.5,4"]*1 [6,"2,3,4"]*1
    """#

/// The number of calls that read or write a global in Swift. Only the test below changes it.
nonisolated(unsafe) private var globalSlowCalls = 0
nonisolated(unsafe) private var swiftGetGlobal: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UInt32, UnsafeMutablePointer<ChPic4>?, UnsafeMutablePointer<UInt64>?) -> Int32)!
nonisolated(unsafe) private var swiftSetGlobal: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UInt32, UInt64, UnsafeMutablePointer<ChPic4>?) -> Int32)!

@Suite("Calls and Elements in Compiled Code")
struct CompiledCodeCallTests {
    @Test("globals, builtins, and typed arrays match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(compiledCodeScript, moduleName: "compiledcode.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "compiledcode.js")
                : try vm.loadModule(bytecode, sourceURL: "compiledcode.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), compiledCodeExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    // Node.js does not have `transferToImmutable`, so this is not in the program above.
    @Test("writes to an immutable buffer have no effect", arguments: ["interpreter", "JIT", "AOT with UBSan"])
    func immutableBuffers(mode: String) throws {
        let bytecode = try JSCompiler.compile(#"""
            const write = (a, k, v) => { a[k] = v; return a[k]; };
            const strictWrite = (a, k, v) => { "use strict"; try { a[k] = v; } catch (e) { return e.name; } return a[k]; };
            const lines = new Set();
            for (let i = 0; i < 200; i++) {
                const plain = new Uint16Array([1, 2, 3]), fixed = new Uint16Array(new Uint16Array([4, 5, 6]).buffer.transferToImmutable());
                lines.add([write(plain, 1, 9), write(fixed, 1, 9), strictWrite(plain, 2, 8), strictWrite(fixed, 2, 8), plain.join("-"), fixed.join("-")].join());
            }
            [...lines].join("|");
            """#, moduleName: "immutable.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "immutable.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        #expect(vm.readString(try vm.run(loaded)) == "9,5,8,TypeError,1-9-8,4-5-6")
    }

    // AOT and JIT code read only the first entry of the cache of a global site. An entry with the old shape of the global
    // object in this place sent each later read to Swift, for the rest of the program.
    @Test("a new global does not make the later reads and writes of globals slow", arguments: ["interpreter", "JIT", "AOT"])
    func newGlobalKeepsCaches(mode: String) throws {
        let bytecode = try JSCompiler.compile(#"""
            var count = 0;
            function step(a) { return a + 1; }
            function work(n) { let s = 0; for (let i = 0; i < n; i++) { count = count + 1; s += step(i) + Math.max(i, 1); } return s; }
            """#, moduleName: "newglobal.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "newglobal.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        swiftGetGlobal = vm.statePtr.pointee.ops.getGlobal
        swiftSetGlobal = vm.statePtr.pointee.ops.setGlobal
        vm.statePtr.pointee.ops.getGlobal = { state, atom, cache, out in
            globalSlowCalls += 1
            return swiftGetGlobal(state, atom, cache, out)
        }
        vm.statePtr.pointee.ops.setGlobal = { state, atom, value, cache in
            globalSlowCalls += 1
            return swiftSetGlobal(state, atom, value, cache)
        }
        for change in ["0", "globalThis.added = 1", "BigInt(5)", "Reflect.ownKeys({})", "delete globalThis.added", "implicit = 2"] {
            try vm.evaluate(change)
            globalSlowCalls = 0
            #expect(try vm.evaluate("work(2000)").asNumber == 4_000_001)
            // Each site can call Swift a few times before its cache is warm.
            #expect(globalSlowCalls < 60, "\(mode), \(change)")
        }
        #expect(try vm.evaluate("count").asNumber == 12_000)
    }

    // Compiled code looks for a computed name only in `byValGet` before its slow path. A change of `picEpoch` empties this
    // cache and `megaGetCache`. A hit in `megaGetCache` must fill `byValGet` again, or each later read takes the slow path.
    // The interpreter looks in both caches, so the JIT part runs only on platforms that have the JIT.
    @Test("computed names get back into the first cache after a change of the epoch",
          arguments: chamois_jit_is_supported() != 0 ? ["JIT", "AOT"] : ["AOT"])
    func computedNamesKeepCache(mode: String) throws {
        let bytecode = try JSCompiler.compile(#"""
            const names = ["id", "name", "kind", "a long name with 29 bytes in", "extra"];
            const record = { id: 1, name: 2, kind: 3, "a long name with 29 bytes in": 4 };
            for (let i = 0; i < 12; i++) record["more" + i] = i;
            record.extra = 5;
            function read(k) { return record[k]; }
            function work(n) { let s = 0; for (let i = 0; i < n; i++) s += read(names[i % 5]); return s; }
            // Fills megaGetCache, but not byValGet.
            function direct(o) { return o.id + o.name + o.kind + o["a long name with 29 bytes in"] + o.extra; }
            function warm() { let s = 0; for (let i = 0; i < 40; i++) s += direct(i % 8 === 7 ? record : { ["x" + i % 8]: 0, id: 0, name: 0, kind: 0, "a long name with 29 bytes in": 0, extra: 0 }); return s; }
            """#, moduleName: "computednames.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "computednames.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        #expect(try vm.evaluate("work(2000)").asNumber == 6000)
        for change in ["Object.prototype.added = 1", "delete Object.prototype.added", "BigInt(5)"] {
            try vm.evaluate(change)
            vm.invalidatePICs()
            #expect(try vm.evaluate("warm()").asNumber == 75)
            #expect(try vm.evaluate("work(2000)").asNumber == 6000)
            for name in ["id", "name", "kind", "a long name with 29 bytes in", "extra"] {
                let object = try vm.evaluate("record"), key = try vm.evaluate("names[names.indexOf('\(name)')]")
                let state = vm.statePtr.pointee
                let shape = UnsafeRawPointer(try #require(state.cageBase)).load(fromByteOffset: Int(ch_as_ptr(object.raw)), as: ChCellHeader.self).extra
                var lo: UInt64 = 0, hi: UInt64 = 0, hi2: UInt64 = 0, hi3: UInt64 = 0, length: UInt32 = 0, index: UInt32 = 0
                #expect(ch_byval_pack_key(state.cageBase, key.raw, &lo, &hi, &hi2, &hi3, &length, &index, shape) != 0)
                #expect(ch_byval_find(state.byValGet, index, shape, lo, hi, hi2, hi3, length, state.picEpoch) != nil, "\(mode), \(change), \(name)")
            }
        }
    }

    @Test("functions that keep the registers of their callers are static or hidden")
    func preserveMostFunctionsAreHidden() throws {
        // @ref LLP 0001#preserve-most-functions-are-hidden -- the first call of an exported function on Linux can lose registers
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/CChamoisABI").standardizedFileURL
        let header = try String(contentsOf: folder.appendingPathComponent("include/DispatchABI.h"), encoding: .utf8)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { ["c", "h", "m"].contains($0.pathExtension) }
        var names: [String] = []
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline) {
                guard !line.contains("static "), let match = line.firstMatch(of: /^(?:\w+ )*CH_PRESERVE_MOST \w+ \**(\w+)\(/) else { continue }
                names.append(String(match.1))
            }
        }
        #expect(names.count >= 14)
        let declarations = header.split(whereSeparator: \.isNewline)
        for name in names {
            #expect(declarations.contains { $0.contains("CH_PRESERVE_MOST_HIDDEN ") && $0.contains(" \(name)(") }, "\(name) must have a CH_PRESERVE_MOST_HIDDEN declaration")
        }
        for line in declarations where line.hasPrefix("extern CH_PRESERVE_MOST ") || line.hasPrefix("CH_PRESERVE_MOST ") {
            Issue.record("this declaration is not hidden: \(line)")
        }
    }
}
