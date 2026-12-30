import CChamoisABI
import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Reads of 27 names and 11 keys of about 110 kinds of receivers (`LLP 0003#reads-that-no-cache-keeps`), with six copies
// of the reads that see the receivers in different orders. Then warm loops with getters, methods, and changes of the
// prototypes. The expected string comes from Node.js.
private let propertyReceiverScript = #"""
    (function () {
    const out = [];
    const tag = (v) => { try { return Object.prototype.toString.call(v).slice(8, -1); } catch { return "?"; } };
    const str = (v) => typeof v === "function" ? "f" : typeof v === "string" ? JSON.stringify(v) : typeof v === "symbol" ? "sym" : v !== null && typeof v === "object" ? tag(v) : typeof v === "bigint" ? v + "n" : Object.is(v, -0) ? "-0" : String(v);
    const attempt = (f, o) => { try { return str(f(o)); } catch (e) { return e instanceof Error ? e.name : "thrown " + str(e); } };
    const define = Object.defineProperty, setProto = Object.setPrototypeOf;
    let junk = null;
    const allocate = () => { for (let i = 0; i < 20; i++) junk = { junk: i & 7 ? junk : null, text: "t" + i }; };
    const reads = [
      [(o) => o.length, (o) => o.size, (o) => o.byteLength, (o) => o.byteOffset, (o) => o.buffer, (o) => o.BYTES_PER_ELEMENT, (o) => o.name, (o) => o.own, (o) => o.method, (o) => o.getter, (o) => o.deep, (o) => o.missing, (o) => o.hasOwnProperty, (o) => o.toString, (o) => o.constructor, (o) => o.prototype, (o) => o.at, (o) => o.map, (o) => o.slice, (o) => o.subarray, (o) => o.push, (o) => o.index, (o) => o.flags, (o) => o.message, (o) => o.description, (o) => o.apply, (o) => o.x,
        (o) => o[0], (o) => o["-0"], (o) => o["1.5"], (o) => o["01"], (o) => o["NaN"], (o) => o["length"], (o) => o["own"], (o) => o["getter"], (o) => o["missing"], (o) => o[Symbol.iterator], (o) => o[Symbol.toStringTag]],
      [(o) => o.length, (o) => o.size, (o) => o.byteLength, (o) => o.byteOffset, (o) => o.buffer, (o) => o.BYTES_PER_ELEMENT, (o) => o.name, (o) => o.own, (o) => o.method, (o) => o.getter, (o) => o.deep, (o) => o.missing, (o) => o.hasOwnProperty, (o) => o.toString, (o) => o.constructor, (o) => o.prototype, (o) => o.at, (o) => o.map, (o) => o.slice, (o) => o.subarray, (o) => o.push, (o) => o.index, (o) => o.flags, (o) => o.message, (o) => o.description, (o) => o.apply, (o) => o.x,
        (o) => o[0], (o) => o["-0"], (o) => o["1.5"], (o) => o["01"], (o) => o["NaN"], (o) => o["length"], (o) => o["own"], (o) => o["getter"], (o) => o["missing"], (o) => o[Symbol.iterator], (o) => o[Symbol.toStringTag]],
      [(o) => o.length, (o) => o.size, (o) => o.byteLength, (o) => o.byteOffset, (o) => o.buffer, (o) => o.BYTES_PER_ELEMENT, (o) => o.name, (o) => o.own, (o) => o.method, (o) => o.getter, (o) => o.deep, (o) => o.missing, (o) => o.hasOwnProperty, (o) => o.toString, (o) => o.constructor, (o) => o.prototype, (o) => o.at, (o) => o.map, (o) => o.slice, (o) => o.subarray, (o) => o.push, (o) => o.index, (o) => o.flags, (o) => o.message, (o) => o.description, (o) => o.apply, (o) => o.x,
        (o) => o[0], (o) => o["-0"], (o) => o["1.5"], (o) => o["01"], (o) => o["NaN"], (o) => o["length"], (o) => o["own"], (o) => o["getter"], (o) => o["missing"], (o) => o[Symbol.iterator], (o) => o[Symbol.toStringTag]],
      [(o) => o.length, (o) => o.size, (o) => o.byteLength, (o) => o.byteOffset, (o) => o.buffer, (o) => o.BYTES_PER_ELEMENT, (o) => o.name, (o) => o.own, (o) => o.method, (o) => o.getter, (o) => o.deep, (o) => o.missing, (o) => o.hasOwnProperty, (o) => o.toString, (o) => o.constructor, (o) => o.prototype, (o) => o.at, (o) => o.map, (o) => o.slice, (o) => o.subarray, (o) => o.push, (o) => o.index, (o) => o.flags, (o) => o.message, (o) => o.description, (o) => o.apply, (o) => o.x,
        (o) => o[0], (o) => o["-0"], (o) => o["1.5"], (o) => o["01"], (o) => o["NaN"], (o) => o["length"], (o) => o["own"], (o) => o["getter"], (o) => o["missing"], (o) => o[Symbol.iterator], (o) => o[Symbol.toStringTag]],
      [(o) => o.length, (o) => o.size, (o) => o.byteLength, (o) => o.byteOffset, (o) => o.buffer, (o) => o.BYTES_PER_ELEMENT, (o) => o.name, (o) => o.own, (o) => o.method, (o) => o.getter, (o) => o.deep, (o) => o.missing, (o) => o.hasOwnProperty, (o) => o.toString, (o) => o.constructor, (o) => o.prototype, (o) => o.at, (o) => o.map, (o) => o.slice, (o) => o.subarray, (o) => o.push, (o) => o.index, (o) => o.flags, (o) => o.message, (o) => o.description, (o) => o.apply, (o) => o.x,
        (o) => o[0], (o) => o["-0"], (o) => o["1.5"], (o) => o["01"], (o) => o["NaN"], (o) => o["length"], (o) => o["own"], (o) => o["getter"], (o) => o["missing"], (o) => o[Symbol.iterator], (o) => o[Symbol.toStringTag]],
      [(o) => o.length, (o) => o.size, (o) => o.byteLength, (o) => o.byteOffset, (o) => o.buffer, (o) => o.BYTES_PER_ELEMENT, (o) => o.name, (o) => o.own, (o) => o.method, (o) => o.getter, (o) => o.deep, (o) => o.missing, (o) => o.hasOwnProperty, (o) => o.toString, (o) => o.constructor, (o) => o.prototype, (o) => o.at, (o) => o.map, (o) => o.slice, (o) => o.subarray, (o) => o.push, (o) => o.index, (o) => o.flags, (o) => o.message, (o) => o.description, (o) => o.apply, (o) => o.x,
        (o) => o[0], (o) => o["-0"], (o) => o["1.5"], (o) => o["01"], (o) => o["NaN"], (o) => o["length"], (o) => o["own"], (o) => o["getter"], (o) => o["missing"], (o) => o[Symbol.iterator], (o) => o[Symbol.toStringTag]],
    ];
    class Base { h = 3; get length() { return this.h + 1; } get getter() { allocate(); return this.h * 2; } method() { return this.h; } static own = "static"; static method() { return this === Base ? 1 : 2; } static get getter() { return this.own + "!"; } }
    class Mid extends Base { get deep() { return "deep" + this.length; } static deep = 7; }
    class Leaf extends Mid { own = 1; static get x() { return super.getter; } }
    class Quiet extends Leaf {}
    class List extends Array { get getter() { return this.length + 0.5; } method() { return this.length; } own2 = 1; }
    class List2 extends List { get deep() { return this[0]; } }
    class Bytes extends Uint8Array { get getter() { return this.byteLength; } method() { return this[0]; } }
    class Buf extends ArrayBuffer { get getter() { return this.byteLength; } own = 5; }
    class View extends DataView { get getter() { return this.byteLength; } }
    class M extends Map { get getter() { return this.size + 1; } static own = "map"; }
    class Throws { get length() { throw new RangeError("no"); } get getter() { throw 5; } }
    const with_ = (o, props) => { for (const k of Reflect.ownKeys(props)) define(o, k, Object.getOwnPropertyDescriptor(props, k)); return o; };
    const extra = { own: 1, get getter() { return "own getter"; }, x: "x" };
    const bytes = (n) => { const b = new Uint8Array(n); for (let i = 0; i < n; i++) b[i] = i + 7; return b; };
    const detached = (v) => { (v.buffer ?? v).transfer(); return v; };
    const resizable = (n, max) => new ArrayBuffer(n, { maxByteLength: max });
    const makers = {
      empty: () => ({}), ownLength: () => ({ length: 5, size: 2, own: 1 }), base: () => new Base(), mid: () => new Mid(), leaf: () => new Leaf(), throws: () => new Throws(),
      setterOnly: () => ({ set length(v) {}, set getter(v) {} }), nullProto: () => Object.create(null), nullProtoLength: () => with_(Object.create(null), { length: 3, get getter() { return 1; } }), nullDeep: () => Object.create(Object.create(Object.create(null, { own: { value: 4 }, getter: { get() { return tag(this); } } }))),
      overArray: () => Object.create([4, 5]), overBytes: () => Object.create(bytes(3)), overBuffer: () => Object.create(new ArrayBuffer(3)), overFn: () => Object.create(function (a, b) {}), overClass: () => Object.create(Leaf), overProxy: () => Object.create(new Proxy({ own: 1 }, { get: (t, k) => typeof k === "symbol" ? undefined : "proxy " + k })), overMap: () => Object.create(new Map()), overString: () => Object.create(new String("ab")),
      deleted: () => { const o = {}; for (let i = 0; i < 40; i++) o["k" + i] = i; for (let i = 0; i < 40; i++) delete o["k" + i]; o.own = 1; return o; },
      array: () => [1, 2.5], arrayProps: () => with_([1, 2], extra), emptyArray: () => [], holes: () => [, 1], frozen: () => Object.freeze([1]), nullArray: () => setProto([1, 2], null), arrayOver: () => setProto([1, 2], new Leaf()), arrayOverBytes: () => setProto([3], bytes(2)), match: () => /b(.)/.exec("abc"),
      list: () => List.from([1, 2, 3]), list2: () => new List2(4, 5), list2Props: () => with_(new List2(4, 5), extra), emptyList: () => new List(),
      bytes: () => bytes(4), floats: () => new Float64Array([0.5, 1.5]), bigs: () => new BigInt64Array(2), clamped: () => new Uint8ClampedArray(3), shorts: () => new Int16Array(3), part: () => bytes(9).subarray(2, 6), offset: () => new Float32Array(new ArrayBuffer(16), 4, 2), noBytes: () => new Uint8Array(0),
      bytesProps: () => with_(bytes(2), extra), bytesOver: () => setProto(bytes(2), { x: 1, get getter() { return tag(this); } }), bytesNull: () => setProto(bytes(2), null), bytesClass: () => new Bytes(3), detachedBytes: () => detached(bytes(4)), sharedBytes: () => new Uint8Array(new SharedArrayBuffer(4), 1),
      tracking: () => { const b = resizable(8, 16), v = new Uint16Array(b, 2); b.resize(12); return v; }, outside: () => { const b = resizable(8, 16), v = new Uint8Array(b, 4, 4); b.resize(6); return v; }, inside: () => { const b = resizable(8, 16), v = new Uint8Array(b, 2, 2); b.resize(6); return v; }, trackingOutside: () => { const b = resizable(8, 16), v = new Uint8Array(b, 4); b.resize(2); return v; },
      buffer: () => new ArrayBuffer(6), largeBuffer: () => new ArrayBuffer(5000), bufferProps: () => with_(new ArrayBuffer(3), extra), bufferOver: () => setProto(new ArrayBuffer(3), { x: 2 }), bufferNull: () => setProto(new ArrayBuffer(3), null), bufferClass: () => new Buf(7), detachedBuffer: () => detached(new ArrayBuffer(8)), resized: () => { const b = resizable(4, 32); b.resize(20); return b; }, shared: () => new SharedArrayBuffer(12), sharedProps: () => with_(new SharedArrayBuffer(2), extra),
      view: () => new DataView(new ArrayBuffer(12), 4, 6), viewProps: () => with_(new DataView(new ArrayBuffer(5)), extra), viewClass: () => new View(new ArrayBuffer(5), 1),
      arrow: () => (a, b) => 1, fn: () => function named(a) {}, fnProps: () => with_(function named(a, b, c) {}, extra), fnNull: () => setProto(function (a) {}, null), fnOver: () => setProto((a) => 1, { own: 2, get getter() { return typeof this; } }), fnBare: () => { const f = with_(function named(a, b) {}, extra); delete f.name; delete f.length; return f; }, asyncFn: () => with_(async (a) => 1, { own: 1 }), genFn: () => with_(function* () {}, { own: 1 }),
      baseClass: () => Base, midClass: () => Mid, leafClass: () => Leaf, quietClass: () => Quiet, plainClass: () => class { static own = 1; }, listClass: () => List2, mapClass: () => M, bytesClass2: () => Bytes, nullClass: () => class extends null { static own = 3; }, native: () => Math.max, nativeProps: () => with_([].map.bind([]), extra), bound: () => Base.method.bind(null, 1), ctor: () => Uint8Array,
      ascii: () => "abc", wide: () => "zażółć", pair: () => "a\u{1f600}b", none: () => "", built: () => { let s = "ż"; for (let i = 0; i < 30; i++) s += i & 1 ? "ó" : "x"; return s; }, wrapper: () => new String("żó"), wrapperProps: () => with_(new String("ab"), extra), number: () => 5.5, bool: () => true, big: () => 5n, symbol: () => Symbol("żd"), undef: () => undefined, nul: () => null,
      map: () => new Map([[1, 2]]), mapSub: () => new M([[1, 2], [3, 4]]), set: () => new Set("abc"), setProps: () => with_(new Set("ab"), extra), weak: () => new WeakMap(), date: () => new Date(5), regexp: () => /x/gi, error: () => new TypeError("m"), errorSub: () => new (class E extends Error { get getter() { return this.message; } })("w"), promise: () => Promise.resolve(1),
      sloppyArgs: () => (function (a) { a = 9; return arguments; })(1, 2, 3), strictArgs: () => (function (a) { "use strict"; return arguments; })(1, 2), noArgs: () => (function () { return arguments; })(), generator: () => (function* () {})(), iterator: () => [1][Symbol.iterator](),
      proxy: () => new Proxy({ own: 1 }, {}), proxyArray: () => new Proxy([1, 2], {}), proxyGet: () => new Proxy(function () {}, { get: (t, k) => typeof k === "symbol" ? null : k }), json: () => JSON.parse('{"length":2,"x":[1],"own":{"a":1}}'), spread: () => ({ ...extra, length: 1.5 }),
    };
    // Six copies of the reads: each sees one receiver first, then the others, in a different order. `short` is true for GC stress.
    const all = Object.keys(makers), show = {}, short = globalThis.shortRun === true;
    for (let copy = short ? 4 : 0; copy < 6; copy++) {
      const list = reads[copy], order = copy === 5 ? all.slice().reverse() : all.filter((n, i) => i % 5 === copy).concat(copy & 1 ? all : []);
      for (const name of order) {
        const o = makers[name](), first = list.map((f) => attempt(f, o)).join();
        let same = true;
        for (let k = short ? 3 : 0; k < 4; k++) same = list.map((f) => attempt(f, k & 1 ? o : makers[name]())).join() === first && same;
        if (!same) out.push("changed " + copy + " " + name);
        if (show[name] === undefined) show[name] = first; else if (show[name] !== first) out.push("different " + copy + " " + name + " " + first);
      }
    }

    for (const name of all) out.push(name + " " + show[name]);

    // The same with keys in variables, at one site for all receivers and at one site for each key.
    const keys = ["own", "getter", "missing", "length", "name", "x", "deep", "method", "size", "byteLength", "byteOffset", "buffer", "constructor", "prototype", "index", "caller", "0", "1", "-0", "1.5", "01", "NaN", "Infinity", "-1", "Name", "In"];
    const readKey = (o, k) => o[k];
    const readers = [(o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k], (o, k) => o[k]];
    for (const name of all) {
      let line = "", same = true;
      for (let j = 0; j < keys.length; j++) {
        const o = makers[name](), r = attempt((o) => readKey(o, keys[j]), o);
        for (let k = short ? 1 : 0; k < 2; k++) same = attempt((o) => readKey(o, keys[j]), o) === r && attempt((o) => readers[j](o, keys[j]), makers[name]()) === r && same;
        line += " " + r.slice(0, 4);
      }
      out.push("keys of " + name + line + (same ? "" : " changed"));
    }

    // One site for each kind, in warm loops: values, method calls, and changes of the prototypes in the middle.
    const lines = [];
    const log = (name, f) => { let r; try { r = f(); } catch (e) { r = e instanceof Error ? e.name + (e.name === "TypeError" ? "" : " " + e.message.slice(0, 20)) : "thrown " + str(e); } lines.push(name + " " + (Array.isArray(r) ? r.map(str).join() : str(r))); };
    const N = 40;
    log("getter length", () => { class P { h = 0; get length() { return this.h; } } const p = new P(); let s = 0; for (let i = 0; i < N; i++) { p.h = i; s += p.length; } return s; });
    log("getter that allocates", () => { class P { constructor(v) { this.v = v; } get length() { allocate(); return this.v; } } const p = new P({ k: "kept" }), q = { t: "q" }; let r = []; for (let i = 0; i < N; i++) { const a = { i }, v = p.length; if (v.k !== "kept" || a.i !== i || q.t !== "q") r.push(i); } return [r.length, p.length.k]; });
    log("getter with a new value", () => { class P { get length() { return "v" + N; } get getter() { return [this.length]; } } const p = new P(); let s = ""; for (let i = 0; i < N; i++) s = p.length + p.getter[0]; return s; });
    log("getter that throws", () => { const p = new Throws(); let n = 0; for (let i = 0; i < N; i++) { try { p.length; } catch (e) { n += e.message.length; } try { n += p.getter; } catch (e) { n += e; } } return n; });
    log("endless getter", () => { class P { get length() { return this.length + 1; } } const p = new P(); let n = 0; for (let i = 0; i < 3; i++) { try { p.length; } catch (e) { n += e instanceof RangeError ? 1 : 100; } } return n; });
    log("endless keys", () => { class P { get getter() { return this[key] + 1; } } const key = "getter", p = new P(); let n = 0; for (let i = 0; i < 3; i++) { try { p[key]; } catch (e) { n += e instanceof RangeError ? 1 : 100; } } return n; });
    log("computed names", () => { const keys = ["length", "getter", "deep", "h", "missing"], p = new Leaf(), r = []; for (let i = 0; i < N; i++) r[i % 5] = p[keys[i % 5]]; return r; });
    log("symbol getters", () => { const k = Symbol("k"); class P { get [k]() { allocate(); return this.v; } static get [k]() { return this.name; } } class Q extends P { v = 4; } const q = new Q(); let r; for (let i = 0; i < N; i++) r = [q[k], Q[k]]; return r; });
    log("buffers", () => { const u = bytes(12).subarray(3, 9), b = u.buffer, v = new DataView(b, 2, 5), f = new Float64Array(2); let s = 0; for (let i = 0; i < N; i++) s += u.byteLength + u.byteOffset + u.length + b.byteLength + v.byteLength + v.byteOffset + f.byteLength + (u.buffer === b) + f.BYTES_PER_ELEMENT; return s; });
    log("typed array methods", () => { let s = 0; const u = bytes(8); for (let i = 0; i < N; i++) { const p = u.subarray(i & 3, 6), c = p.slice(1); c.fill(i); s += p.indexOf(9) + c.at(-1) + p.byteOffset + c.byteLength + p.join("").length; } return s; });
    log("static methods", () => { let s = 0; for (let i = 0; i < N; i++) s += Quiet.method() + Leaf.method() + Base.method() + Quiet.own.length + Leaf.getter.length + Leaf.x.length + (Leaf.missing === undefined) + Mid.deep; return s; });
    log("array classes", () => { const l = new List2(); for (let i = 0; i < N; i++) l.push(i); let s = 0; for (let i = 0; i < N; i++) s += l.getter + l.method() + l.deep + l.length + l.indexOf(i) + l.at(-1) + (l.missing === undefined) + (l.hasOwnProperty(i) ? 1 : 0); return [s, l.map((x) => x + 1).getter, l.slice(1, 3) instanceof List2]; });
    log("size of a class", () => { const m = new M(); let s = 0; for (let i = 0; i < N; i++) { m.set(i & 7, i); s += m.size + m.getter; } return s; });
    log("text", () => { let s = "", n = 0; for (let i = 0; i < N; i++) { s += i % 3 ? "ż" : "\u{1f600}"; n += s.length; } return [n, s.length]; });
    log("arguments", () => { function f() { let n = 0; for (let i = 0; i < arguments.length; i++) n += arguments[i]; return n + arguments.length; } function g(...r) { return r.length + arguments.length; } let s = 0; for (let i = 0; i < N; i++) s += f(i, 1) + f() + g(1, 2, 3); return s; });
    log("change of a static base", () => { class A { static v = 1; static get g() { return 2; } } class B extends A {} const read = () => [B.v, B.g, B.w, B.name], r = []; for (let i = 0; i < 40; i++) { if (i === 10) A.v = 5; if (i === 15) A.w = "new"; if (i === 20) B.v = 6; if (i === 25) define(A, "g", { value: "data" }); if (i === 30) setProto(B, { w: "other" }); if (i === 35) delete B.v; const x = read().map(str).join("/"); if (r[r.length - 1] !== x) r.push(x); } return r; });
    log("change of a list class", () => { class L extends Array { m() { return 1; } get g() { return 2; } } const l = L.of(1, 2), read = () => [l.m?.(), l.g, l.w, typeof l.push, l.length], r = []; for (let i = 0; i < 40; i++) { if (i === 10) L.prototype.m = () => 5; if (i === 15) Array.prototype.w = "w"; if (i === 20) { delete Array.prototype.w; define(L.prototype, "g", { get: () => "new" }); } if (i === 25) l.w = 3; if (i === 30) setProto(l, Array.prototype); if (i === 35) setProto(l, null); const x = read().map(str).join("/"); if (r[r.length - 1] !== x) r.push(x); } return r; });
    log("change of typed arrays", () => {
      const u = bytes(3), b = u.buffer, T = Object.getPrototypeOf(Uint8Array.prototype), read = () => [u.byteLength, u.length, u.g, u.w, typeof u.slice, b.byteLength, b.w, typeof b.slice], r = [], old = Object.getOwnPropertyDescriptor(T, "byteLength");
      for (let i = 0; i < 60; i++) {
        if (i === 10) define(Uint8Array.prototype, "byteLength", { value: "own", configurable: true });
        if (i === 15) delete Uint8Array.prototype.byteLength;
        if (i === 20) define(T, "byteLength", { get() { return "script " + this.length; }, configurable: true });
        if (i === 25) define(T, "byteLength", old);
        if (i === 30) T.g = 4;
        if (i === 35) { delete T.g; Object.prototype.w = "w"; }
        if (i === 40) { delete Object.prototype.w; u.g = 1; b.w = 2; }
        if (i === 45) setProto(u, { length: 1 });
        if (i === 48) define(b, "byteLength", { get: () => "own" });
        if (i === 50) setProto(b, null);
        const x = read().map((v) => str(v)).join("/"); if (r[r.length - 1] !== x) r.push(x);
      }
      return r;
    });
    log("copied getters", () => { const T = Object.getPrototypeOf(Uint8Array.prototype), g = Object.getOwnPropertyDescriptor(T, "byteLength").get, o = define({}, "byteLength", { get: g }), c = define(bytes(2), "size", { get: g }); let r = []; for (let i = 0; i < 5; i++) r = [attempt((v) => v.byteLength, o), c.size, g.call(bytes(4)), attempt((v) => g.call(v), []), g.name]; return r; });
    log("prototypes themselves", () => { const T = Object.getPrototypeOf(Uint8Array.prototype); return [[T, "byteLength"], [T, "length"], [T, "buffer"], [T, "byteOffset"], [Uint8Array.prototype, "byteLength"], [ArrayBuffer.prototype, "byteLength"], [DataView.prototype, "byteLength"], [Map.prototype, "size"], [Array.prototype, "length"], [Function.prototype, "length"]].map(([o, k]) => attempt((v) => v[k], o)); });
    return out.concat(lines).join("\n");
    })()
    """#

private let propertyReceiverExpected = #"""
    empty undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    ownLength 5,2,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,5,1,undefined,undefined,undefined,undefined
    base 4,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,6,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,4,undefined,6,undefined,undefined,undefined
    mid 4,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,6,"deep4",undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,4,undefined,6,undefined,undefined,undefined
    leaf 4,undefined,undefined,undefined,undefined,undefined,undefined,1,f,6,"deep4",undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,4,1,6,undefined,undefined,undefined
    throws RangeError,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,thrown 5,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,RangeError,undefined,thrown 5,undefined,undefined,undefined
    setterOnly undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    nullProto undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    nullProtoLength 3,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,3,undefined,1,undefined,undefined,undefined
    nullDeep undefined,undefined,undefined,undefined,undefined,undefined,undefined,4,undefined,"Object",undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,4,"Object",undefined,undefined,undefined
    overArray 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,4,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,undefined
    overBytes TypeError,undefined,TypeError,TypeError,TypeError,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,TypeError,undefined,undefined,undefined,f,undefined
    overBuffer undefined,undefined,TypeError,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"ArrayBuffer"
    overFn 2,undefined,undefined,undefined,undefined,undefined,"",undefined,undefined,undefined,undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,undefined,undefined
    overClass 0,undefined,undefined,undefined,undefined,undefined,"Leaf","static",f,"static!",7,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"static!",undefined,undefined,undefined,undefined,undefined,0,"static","static!",undefined,undefined,undefined
    overProxy "proxy length","proxy size","proxy byteLength","proxy byteOffset","proxy buffer","proxy BYTES_PER_ELEMENT","proxy name","proxy own","proxy method","proxy getter","proxy deep","proxy missing","proxy hasOwnProperty","proxy toString","proxy constructor","proxy prototype","proxy at","proxy map","proxy slice","proxy subarray","proxy push","proxy index","proxy flags","proxy message","proxy description","proxy apply","proxy x","proxy 0","proxy -0","proxy 1.5","proxy 01","proxy NaN","proxy length","proxy own","proxy getter","proxy missing",undefined,undefined
    overMap undefined,TypeError,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"Map"
    overString 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"a",undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,undefined
    deleted undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined
    array 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,undefined
    arrayProps 2,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,"own getter",undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,"x",1,undefined,undefined,undefined,undefined,2,1,"own getter",undefined,f,undefined
    emptyArray 0,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,f,undefined
    holes 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,undefined
    frozen 1,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,f,undefined
    nullArray 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,undefined,undefined
    arrayOver 2,undefined,undefined,undefined,undefined,undefined,undefined,1,f,6,"deep2",undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,2,1,6,undefined,undefined,undefined
    arrayOverBytes 1,undefined,TypeError,TypeError,TypeError,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,3,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,f,undefined
    match 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,1,undefined,undefined,undefined,undefined,undefined,"bc",undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,undefined
    list 3,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,3.5,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,3,undefined,3.5,undefined,f,undefined
    list2 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,2.5,4,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,4,undefined,undefined,undefined,undefined,2,undefined,2.5,undefined,f,undefined
    list2Props 2,undefined,undefined,undefined,undefined,undefined,undefined,1,f,"own getter",4,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,"x",4,undefined,undefined,undefined,undefined,2,1,"own getter",undefined,f,undefined
    emptyList 0,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,0.5,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,0.5,undefined,f,undefined
    bytes 4,undefined,4,0,ArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,4,undefined,undefined,undefined,f,"Uint8Array"
    floats 2,undefined,16,0,ArrayBuffer,8,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0.5,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,"Float64Array"
    bigs 2,undefined,16,0,ArrayBuffer,8,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0n,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,"BigInt64Array"
    clamped 3,undefined,3,0,ArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,3,undefined,undefined,undefined,f,"Uint8ClampedArray"
    shorts 3,undefined,6,0,ArrayBuffer,2,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,3,undefined,undefined,undefined,f,"Int16Array"
    part 4,undefined,4,2,ArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,9,undefined,undefined,undefined,undefined,4,undefined,undefined,undefined,f,"Uint8Array"
    offset 2,undefined,8,4,ArrayBuffer,4,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,"Float32Array"
    noBytes 0,undefined,0,0,ArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,f,"Uint8Array"
    bytesProps 2,undefined,2,0,ArrayBuffer,1,undefined,1,undefined,"own getter",undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,"x",7,undefined,undefined,undefined,undefined,2,1,"own getter",undefined,f,"Uint8Array"
    bytesOver undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"Object",undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,7,undefined,undefined,undefined,undefined,undefined,undefined,"Object",undefined,undefined,undefined
    bytesNull undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    bytesClass 3,undefined,3,0,ArrayBuffer,1,undefined,undefined,f,3,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,3,undefined,3,undefined,f,"Uint8Array"
    detachedBytes 0,undefined,0,0,ArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,f,"Uint8Array"
    sharedBytes 3,undefined,3,1,SharedArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,3,undefined,undefined,undefined,f,"Uint8Array"
    tracking 5,undefined,10,2,ArrayBuffer,2,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,5,undefined,undefined,undefined,f,"Uint16Array"
    outside 0,undefined,0,0,ArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,f,"Uint8Array"
    inside 2,undefined,2,2,ArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,"Uint8Array"
    trackingOutside 0,undefined,0,0,ArrayBuffer,1,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,f,"Uint8Array"
    buffer undefined,undefined,6,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"ArrayBuffer"
    largeBuffer undefined,undefined,5000,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"ArrayBuffer"
    bufferProps undefined,undefined,3,undefined,undefined,undefined,undefined,1,undefined,"own getter",undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"x",undefined,undefined,undefined,undefined,undefined,undefined,1,"own getter",undefined,undefined,"ArrayBuffer"
    bufferOver undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    bufferNull undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    bufferClass undefined,undefined,7,undefined,undefined,undefined,undefined,5,undefined,7,undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,5,7,undefined,undefined,"ArrayBuffer"
    detachedBuffer undefined,undefined,0,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"ArrayBuffer"
    resized undefined,undefined,20,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"ArrayBuffer"
    shared undefined,undefined,12,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"SharedArrayBuffer"
    sharedProps undefined,undefined,2,undefined,undefined,undefined,undefined,1,undefined,"own getter",undefined,undefined,f,f,f,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"x",undefined,undefined,undefined,undefined,undefined,undefined,1,"own getter",undefined,undefined,"SharedArrayBuffer"
    view undefined,undefined,6,4,ArrayBuffer,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"DataView"
    viewProps undefined,undefined,5,0,ArrayBuffer,undefined,undefined,1,undefined,"own getter",undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"x",undefined,undefined,undefined,undefined,undefined,undefined,1,"own getter",undefined,undefined,"DataView"
    viewClass undefined,undefined,4,1,ArrayBuffer,undefined,undefined,undefined,undefined,4,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,4,undefined,undefined,"DataView"
    arrow 2,undefined,undefined,undefined,undefined,undefined,"",undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,undefined,undefined
    fn 1,undefined,undefined,undefined,undefined,undefined,"named",undefined,undefined,undefined,undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,undefined
    fnProps 3,undefined,undefined,undefined,undefined,undefined,"named",1,undefined,"own getter",undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"x",undefined,undefined,undefined,undefined,undefined,3,1,"own getter",undefined,undefined,undefined
    fnNull 1,undefined,undefined,undefined,undefined,undefined,"",undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,undefined
    fnOver 1,undefined,undefined,undefined,undefined,undefined,"",2,undefined,"function",undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,2,"function",undefined,undefined,undefined
    fnBare 0,undefined,undefined,undefined,undefined,undefined,"",1,undefined,"own getter",undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"x",undefined,undefined,undefined,undefined,undefined,0,1,"own getter",undefined,undefined,undefined
    asyncFn 1,undefined,undefined,undefined,undefined,undefined,"",1,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,1,1,undefined,undefined,undefined,"AsyncFunction"
    genFn 0,undefined,undefined,undefined,undefined,undefined,"",1,undefined,undefined,undefined,undefined,f,f,f,Generator,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,1,undefined,undefined,undefined,"GeneratorFunction"
    baseClass 0,undefined,undefined,undefined,undefined,undefined,"Base","static",f,"static!",undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,"static","static!",undefined,undefined,undefined
    midClass 0,undefined,undefined,undefined,undefined,undefined,"Mid","static",f,"static!",7,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,"static","static!",undefined,undefined,undefined
    leafClass 0,undefined,undefined,undefined,undefined,undefined,"Leaf","static",f,"static!",7,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"static!",undefined,undefined,undefined,undefined,undefined,0,"static","static!",undefined,undefined,undefined
    quietClass 0,undefined,undefined,undefined,undefined,undefined,"Quiet","static",f,"static!",7,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"static!",undefined,undefined,undefined,undefined,undefined,0,"static","static!",undefined,undefined,undefined
    plainClass 0,undefined,undefined,undefined,undefined,undefined,"",1,undefined,undefined,undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,1,undefined,undefined,undefined,undefined
    listClass 0,undefined,undefined,undefined,undefined,undefined,"List2",undefined,undefined,undefined,undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,undefined
    mapClass 0,undefined,undefined,undefined,undefined,undefined,"M","map",undefined,undefined,undefined,undefined,f,f,f,Map,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,"map",undefined,undefined,undefined,undefined
    bytesClass2 0,undefined,undefined,undefined,undefined,1,"Bytes",undefined,undefined,undefined,undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,undefined
    nullClass 0,undefined,undefined,undefined,undefined,undefined,"",3,undefined,undefined,undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,3,undefined,undefined,undefined,undefined
    native 2,undefined,undefined,undefined,undefined,undefined,"max",undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,undefined,undefined
    nativeProps 1,undefined,undefined,undefined,undefined,undefined,"bound map",1,undefined,"own getter",undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"x",undefined,undefined,undefined,undefined,undefined,1,1,"own getter",undefined,undefined,undefined
    bound 0,undefined,undefined,undefined,undefined,undefined,"bound method",undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,undefined,undefined
    ctor 3,undefined,undefined,undefined,undefined,1,"Uint8Array",undefined,undefined,undefined,undefined,undefined,f,f,f,Object,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,3,undefined,undefined,undefined,undefined,undefined
    ascii 3,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"a",undefined,undefined,undefined,undefined,3,undefined,undefined,undefined,f,undefined
    wide 6,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"z",undefined,undefined,undefined,undefined,6,undefined,undefined,undefined,f,undefined
    pair 4,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"a",undefined,undefined,undefined,undefined,4,undefined,undefined,undefined,f,undefined
    none 0,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,f,undefined
    built 31,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"ż",undefined,undefined,undefined,undefined,31,undefined,undefined,undefined,f,undefined
    wrapper 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"ż",undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,undefined
    wrapperProps 2,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,"own getter",undefined,undefined,f,f,f,undefined,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"x","a",undefined,undefined,undefined,undefined,2,1,"own getter",undefined,f,undefined
    number undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    bool undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    big undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"BigInt"
    symbol undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"żd",undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"Symbol"
    undef TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError
    nul TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError
    map undefined,1,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"Map"
    mapSub undefined,2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,3,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,3,undefined,f,"Map"
    set undefined,3,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"Set"
    setProps undefined,2,undefined,undefined,undefined,undefined,undefined,1,undefined,"own getter",undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"x",undefined,undefined,undefined,undefined,undefined,undefined,1,"own getter",undefined,f,"Set"
    weak undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"WeakMap"
    date undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    regexp undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"gi",undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    error undefined,undefined,undefined,undefined,undefined,undefined,"TypeError",undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"m",undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined
    errorSub undefined,undefined,undefined,undefined,undefined,undefined,"Error",undefined,undefined,"w",undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"w",undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"w",undefined,undefined,undefined
    promise undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"Promise"
    sloppyArgs 3,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,9,undefined,undefined,undefined,undefined,3,undefined,undefined,undefined,f,undefined
    strictArgs 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,undefined
    noArgs 0,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,undefined,f,undefined
    generator undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,GeneratorFunction,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"Generator"
    iterator undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,"Array Iterator"
    proxy undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined
    proxyArray 2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,f,f,f,undefined,f,f,f,undefined,f,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,2,undefined,undefined,undefined,f,undefined
    proxyGet "length","size","byteLength","byteOffset","buffer","BYTES_PER_ELEMENT","name","own","method","getter","deep","missing","hasOwnProperty","toString","constructor","prototype","at","map","slice","subarray","push","index","flags","message","description","apply","x","0","-0","1.5","01","NaN","length","own","getter","missing",null,null
    json 2,undefined,undefined,undefined,undefined,undefined,undefined,Object,undefined,undefined,undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,Array,undefined,undefined,undefined,undefined,undefined,2,Object,undefined,undefined,undefined,undefined
    spread 1.5,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,"own getter",undefined,undefined,f,f,f,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,"x",undefined,undefined,undefined,undefined,undefined,1.5,1,"own getter",undefined,undefined,undefined
    keys of empty unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of ownLength 1 unde unde 5 unde unde unde unde 2 unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of base unde 6 unde 4 unde unde unde f unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of mid unde 6 unde 4 unde unde "dee f unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of leaf 1 6 unde 4 unde unde "dee f unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of throws unde thro unde Rang unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of setterOnly unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of nullProto unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of nullProtoLength unde 1 unde 3 unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of nullDeep 4 "Obj unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of overArray unde unde unde 2 unde unde unde unde unde unde unde unde f unde unde unde 4 5 unde unde unde unde unde unde unde unde
    keys of overBytes unde unde unde Type unde unde unde unde unde Type Type Type f unde unde unde 7 8 unde unde unde unde unde unde unde unde
    keys of overBuffer unde unde unde unde unde unde unde unde unde Type unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of overFn unde unde unde 2 "" unde unde unde unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of overClass "sta "sta unde 0 "Lea "sta 7 f unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of overProxy "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro "pro
    keys of overMap unde unde unde unde unde unde unde unde Type unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of overString unde unde unde 2 unde unde unde unde unde unde unde unde f unde unde unde "a" "b" unde unde unde unde unde unde unde unde
    keys of deleted 1 unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of array unde unde unde 2 unde unde unde unde unde unde unde unde f unde unde unde 1 2.5 unde unde unde unde unde unde unde unde
    keys of arrayProps 1 "own unde 2 unde "x" unde unde unde unde unde unde f unde unde unde 1 2 unde unde unde unde unde unde unde unde
    keys of emptyArray unde unde unde 0 unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of holes unde unde unde 2 unde unde unde unde unde unde unde unde f unde unde unde unde 1 unde unde unde unde unde unde unde unde
    keys of frozen unde unde unde 1 unde unde unde unde unde unde unde unde f unde unde unde 1 unde unde unde unde unde unde unde unde unde
    keys of nullArray unde unde unde 2 unde unde unde unde unde unde unde unde unde unde unde unde 1 2 unde unde unde unde unde unde unde unde
    keys of arrayOver 1 6 unde 2 unde unde "dee f unde unde unde unde f unde unde unde 1 2 unde unde unde unde unde unde unde unde
    keys of arrayOverBytes unde unde unde 1 unde unde unde unde unde Type Type Type f unde unde unde 3 8 unde unde unde unde unde unde unde unde
    keys of match unde unde unde 2 unde unde unde unde unde unde unde unde f unde 1 unde "bc" "c" unde unde unde unde unde unde unde unde
    keys of list unde 3.5 unde 3 unde unde unde f unde unde unde unde f unde unde unde 1 2 unde unde unde unde unde unde unde unde
    keys of list2 unde 2.5 unde 2 unde unde 4 f unde unde unde unde f unde unde unde 4 5 unde unde unde unde unde unde unde unde
    keys of list2Props 1 "own unde 2 unde "x" 4 f unde unde unde unde f unde unde unde 4 5 unde unde unde unde unde unde unde unde
    keys of emptyList unde 0.5 unde 0 unde unde unde f unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of bytes unde unde unde 4 unde unde unde unde unde 4 0 Arra f unde unde unde 7 8 unde unde unde unde unde unde unde unde
    keys of floats unde unde unde 2 unde unde unde unde unde 16 0 Arra f unde unde unde 0.5 1.5 unde unde unde unde unde unde unde unde
    keys of bigs unde unde unde 2 unde unde unde unde unde 16 0 Arra f unde unde unde 0n 0n unde unde unde unde unde unde unde unde
    keys of clamped unde unde unde 3 unde unde unde unde unde 3 0 Arra f unde unde unde 0 0 unde unde unde unde unde unde unde unde
    keys of shorts unde unde unde 3 unde unde unde unde unde 6 0 Arra f unde unde unde 0 0 unde unde unde unde unde unde unde unde
    keys of part unde unde unde 4 unde unde unde unde unde 4 2 Arra f unde unde unde 9 10 unde unde unde unde unde unde unde unde
    keys of offset unde unde unde 2 unde unde unde unde unde 8 4 Arra f unde unde unde 0 0 unde unde unde unde unde unde unde unde
    keys of noBytes unde unde unde 0 unde unde unde unde unde 0 0 Arra f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of bytesProps 1 "own unde 2 unde "x" unde unde unde 2 0 Arra f unde unde unde 7 8 unde unde unde unde unde unde unde unde
    keys of bytesOver unde "Obj unde unde unde 1 unde unde unde unde unde unde f unde unde unde 7 8 unde unde unde unde unde unde unde unde
    keys of bytesNull unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde 7 8 unde unde unde unde unde unde unde unde
    keys of bytesClass unde 3 unde 3 unde unde unde f unde 3 0 Arra f unde unde unde 0 0 unde unde unde unde unde unde unde unde
    keys of detachedBytes unde unde unde 0 unde unde unde unde unde 0 0 Arra f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of sharedBytes unde unde unde 3 unde unde unde unde unde 3 1 Shar f unde unde unde 0 0 unde unde unde unde unde unde unde unde
    keys of tracking unde unde unde 5 unde unde unde unde unde 10 2 Arra f unde unde unde 0 0 unde unde unde unde unde unde unde unde
    keys of outside unde unde unde 0 unde unde unde unde unde 0 0 Arra f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of inside unde unde unde 2 unde unde unde unde unde 2 2 Arra f unde unde unde 0 0 unde unde unde unde unde unde unde unde
    keys of trackingOutside unde unde unde 0 unde unde unde unde unde 0 0 Arra f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of buffer unde unde unde unde unde unde unde unde unde 6 unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of largeBuffer unde unde unde unde unde unde unde unde unde 5000 unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of bufferProps 1 "own unde unde unde "x" unde unde unde 3 unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of bufferOver unde unde unde unde unde 2 unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of bufferNull unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of bufferClass 5 7 unde unde unde unde unde unde unde 7 unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of detachedBuffer unde unde unde unde unde unde unde unde unde 0 unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of resized unde unde unde unde unde unde unde unde unde 20 unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of shared unde unde unde unde unde unde unde unde unde 12 unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of sharedProps 1 "own unde unde unde "x" unde unde unde 2 unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of view unde unde unde unde unde unde unde unde unde 6 4 Arra f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of viewProps 1 "own unde unde unde "x" unde unde unde 5 0 Arra f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of viewClass unde 4 unde unde unde unde unde unde unde 4 1 Arra f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of arrow unde unde unde 2 "" unde unde unde unde unde unde unde f unde unde Type unde unde unde unde unde unde unde unde unde unde
    keys of fn unde unde unde 1 "nam unde unde unde unde unde unde unde f Obje unde null unde unde unde unde unde unde unde unde unde unde
    keys of fnProps 1 "own unde 3 "nam "x" unde unde unde unde unde unde f Obje unde null unde unde unde unde unde unde unde unde unde unde
    keys of fnNull unde unde unde 1 "" unde unde unde unde unde unde unde unde Obje unde unde unde unde unde unde unde unde unde unde unde unde
    keys of fnOver 2 "fun unde 1 "" unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of fnBare 1 "own unde 0 "" "x" unde unde unde unde unde unde f Obje unde null unde unde unde unde unde unde unde unde unde unde
    keys of asyncFn 1 unde unde 1 "" unde unde unde unde unde unde unde f unde unde Type unde unde unde unde unde unde unde unde unde unde
    keys of genFn 1 unde unde 0 "" unde unde unde unde unde unde unde f Gene unde Type unde unde unde unde unde unde unde unde unde unde
    keys of baseClass "sta "sta unde 0 "Bas unde unde f unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of midClass "sta "sta unde 0 "Mid unde 7 f unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of leafClass "sta "sta unde 0 "Lea "sta 7 f unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of quietClass "sta "sta unde 0 "Qui "sta 7 f unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of plainClass 1 unde unde 0 "" unde unde unde unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of listClass unde unde unde 0 "Lis unde unde unde unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of mapClass "map unde unde 0 "M" unde unde unde unde unde unde unde f Map unde Type unde unde unde unde unde unde unde unde unde unde
    keys of bytesClass2 unde unde unde 0 "Byt unde unde unde unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of nullClass 3 unde unde 0 "" unde unde unde unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of native unde unde unde 2 "max unde unde unde unde unde unde unde f unde unde Type unde unde unde unde unde unde unde unde unde unde
    keys of nativeProps 1 "own unde 1 "bou "x" unde unde unde unde unde unde f unde unde Type unde unde unde unde unde unde unde unde unde unde
    keys of bound unde unde unde 0 "bou unde unde unde unde unde unde unde f unde unde Type unde unde unde unde unde unde unde unde unde unde
    keys of ctor unde unde unde 3 "Uin unde unde unde unde unde unde unde f Obje unde Type unde unde unde unde unde unde unde unde unde unde
    keys of ascii unde unde unde 3 unde unde unde unde unde unde unde unde f unde unde unde "a" "b" unde unde unde unde unde unde unde unde
    keys of wide unde unde unde 6 unde unde unde unde unde unde unde unde f unde unde unde "z" "a" unde unde unde unde unde unde unde unde
    keys of pair unde unde unde 4 unde unde unde unde unde unde unde unde f unde unde unde "a" "\ud unde unde unde unde unde unde unde unde
    keys of none unde unde unde 0 unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of built unde unde unde 31 unde unde unde unde unde unde unde unde f unde unde unde "ż" "x" unde unde unde unde unde unde unde unde
    keys of wrapper unde unde unde 2 unde unde unde unde unde unde unde unde f unde unde unde "ż" "ó" unde unde unde unde unde unde unde unde
    keys of wrapperProps 1 "own unde 2 unde "x" unde unde unde unde unde unde f unde unde unde "a" "b" unde unde unde unde unde unde unde unde
    keys of number unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of bool unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of big unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of symbol unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of undef Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type
    keys of nul Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type Type
    keys of map unde unde unde unde unde unde unde unde 1 unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of mapSub unde 3 unde unde unde unde unde unde 2 unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of set unde unde unde unde unde unde unde unde 3 unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of setProps 1 "own unde unde unde "x" unde unde 2 unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of weak unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of date unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of regexp unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of error unde unde unde unde "Typ unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of errorSub unde "w" unde unde "Err unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of promise unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of sloppyArgs unde unde unde 3 unde unde unde unde unde unde unde unde f unde unde unde 9 2 unde unde unde unde unde unde unde unde
    keys of strictArgs unde unde unde 2 unde unde unde unde unde unde unde unde f unde unde unde 1 2 unde unde unde unde unde unde unde unde
    keys of noArgs unde unde unde 0 unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of generator unde unde unde unde unde unde unde unde unde unde unde unde Gene unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of iterator unde unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of proxy 1 unde unde unde unde unde unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of proxyArray unde unde unde 2 unde unde unde unde unde unde unde unde f unde unde unde 1 2 unde unde unde unde unde unde unde unde
    keys of proxyGet "own "get "mis "len "nam "x" "dee "met "siz "byt "byt "buf "con "pro "ind "cal "0" "1" "-0" "1.5 "01" "NaN "Inf "-1" "Nam "In"
    keys of json Obje unde unde 2 unde Arra unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    keys of spread 1 "own unde 1.5 unde "x" unde unde unde unde unde unde f unde unde unde unde unde unde unde unde unde unde unde unde unde
    getter length 780
    getter that allocates 0,"kept"
    getter with a new value "v40v40"
    getter that throws 280
    endless getter 3
    endless keys 3
    computed names 4,6,"deep4",3,undefined
    symbol getters 4,"Q"
    buffers 2360
    typed array methods 1300
    static methods 1320
    array classes 7240,40.5,true
    size of a class 624
    text 1107,54
    arguments 1140
    change of a static base "1/2/undefined/\"B\"","5/2/undefined/\"B\"","5/2/\"new\"/\"B\"","6/2/\"new\"/\"B\"","6/\"data\"/\"new\"/\"B\"","6/undefined/\"other\"/\"B\"","undefined/undefined/\"other\"/\"B\""
    change of a list class "1/2/undefined/\"function\"/2","5/2/undefined/\"function\"/2","5/2/\"w\"/\"function\"/2","5/\"new\"/undefined/\"function\"/2","5/\"new\"/3/\"function\"/2","undefined/undefined/3/\"function\"/2","undefined/undefined/3/\"undefined\"/2"
    change of typed arrays "3/3/undefined/undefined/\"function\"/3/undefined/\"function\"","\"own\"/3/undefined/undefined/\"function\"/3/undefined/\"function\"","3/3/undefined/undefined/\"function\"/3/undefined/\"function\"","\"script 3\"/3/undefined/undefined/\"function\"/3/undefined/\"function\"","3/3/undefined/undefined/\"function\"/3/undefined/\"function\"","3/3/4/undefined/\"function\"/3/undefined/\"function\"","3/3/undefined/\"w\"/\"function\"/3/\"w\"/\"function\"","3/3/1/undefined/\"function\"/3/2/\"function\"","undefined/1/1/undefined/\"undefined\"/3/2/\"function\"","undefined/1/1/undefined/\"undefined\"/\"own\"/2/\"function\"","undefined/1/1/undefined/\"undefined\"/\"own\"/2/\"undefined\""
    copied getters "TypeError",2,4,"TypeError","get byteLength"
    prototypes themselves "TypeError","TypeError","TypeError","TypeError","TypeError","TypeError","TypeError","TypeError","0","0"
    """#

nonisolated(unsafe) private var swiftReads = 0
nonisolated(unsafe) private var swiftOps = ChSlowOps()

@Suite("Property reads by receiver")
struct PropertyReceiverTests {
    @Test("reads of all kinds of receivers match Node.js", arguments: ["interpreter", "mapped image", "debugger statements", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(propertyReceiverScript, moduleName: "receivers.js", debugStatements: mode == "debugger statements")
        let linked = mode == "linked AOT with UBSan"
        let aotLib = linked || mode == "AOT with UBSan"
            ? try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(linked: linked), ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            if gcStress { _ = try vm.evaluate("globalThis.shortRun = true") }
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "receivers.js")
                : try vm.loadModule(bytecode, sourceURL: "receivers.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), propertyReceiverExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("reads that no cache keeps do not call Swift", arguments: ["interpreter", "JIT", "AOT"])
    func staysInC(mode: String) throws {
        let bytecode = try JSCompiler.compile(#"""
            class A { static v = 1; static get g() { return 2; } static m() { return 3; } }
            class B extends A {}
            class List extends Array { get last() { return this[this.length - 1]; } count() { return this.length; } }
            class Table extends Map {}
            const u8 = new Uint8Array(12).subarray(2, 9), buffer = u8.buffer, view = new DataView(buffer, 1), list = List.of(1, 2, 3);
            const table = new Table([[1, 2]]), empty = Object.create(null), o = { get length() { return 5; } }, wide = "zażółć";
            const names = ["byteLength", "length", "last", "missing"];
            function work(n) {
              let s = 0;
              for (let i = 0; i < n; i++) {
                s += u8.byteLength + u8.byteOffset + u8.buffer.byteLength + buffer.byteLength + view.buffer.byteLength;
                s += u8.missing === undefined && buffer.missing === undefined && view.missing === undefined && list.missing === undefined && empty.missing === undefined ? 1 : 0;
                s += (u8.constructor === Uint8Array ? 1 : 0) + B.v + B.g + B.m() + list.last + list.count() + table.size + o.length + wide.length;
                s += u8[names[0]] + o[names[1]] + list[names[2]] + (B[names[3]] === undefined ? 1 : 0);
              }
              return s;
            }
            work(3);
            """#, moduleName: "receivercalls.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "receivercalls.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        swiftOps = vm.statePtr.pointee.ops
        vm.statePtr.pointee.ops.getProp = { state, object, atom, ic, result in
            swiftReads += 1
            return swiftOps.getProp(state, object, atom, ic, result)
        }
        vm.statePtr.pointee.ops.getElem = { state, object, key, result in
            swiftReads += 1
            return swiftOps.getElem(state, object, key, result)
        }
        vm.statePtr.pointee.ops.getLength = { state, object, result in
            swiftReads += 1
            return swiftOps.getLength(state, object, result)
        }
        vm.statePtr.pointee.ops.callNativeId = { state, id, receiver, arguments, count, result in
            swiftReads += 1
            return swiftOps.callNativeId(state, id, receiver, arguments, count, result)
        }
        vm.statePtr.pointee.ops.callNative = { state, callee, receiver, arguments, count, result in
            swiftReads += 1
            return swiftOps.callNative(state, callee, receiver, arguments, count, result)
        }
        swiftReads = 0
        let sum = try vm.call(vm.getGlobal("work"), args: [.number(500)])
        #expect(sum.asNumber == 43_500)
        #expect(swiftReads < 10, "calls of Swift: \(swiftReads)")
        // A getter that only Swift has, which shows that the count works.
        _ = try vm.evaluate("/a/g.source")
        #expect(swiftReads > 0)
    }

    @Test("buffers and typed arrays with own properties in forks and snapshots", arguments: [false, true])
    func copies(gcStress: Bool) throws {
        let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.heap.gcStress = gcStress
        _ = try vm.evaluate(#"""
            globalThis.plain = new ArrayBuffer(3); globalThis.own = new ArrayBuffer(4); own.x = 1; Object.defineProperty(own, "byteLength", { value: "own" });
            globalThis.other = Object.setPrototypeOf(new ArrayBuffer(5), { x: 2 }); globalThis.shared = new SharedArrayBuffer(6); shared.x = 3;
            globalThis.bytes = new Uint8Array(own); bytes.x = 4; globalThis.view = Object.setPrototypeOf(new DataView(own), { x: 5 });
            globalThis.read = (o) => [o.x, o.byteLength, o.byteOffset, typeof o.slice].join("/");
            globalThis.readAll = () => { let r; for (let i = 0; i < 5; i++) r = [plain, own, other, shared, bytes, view].map(read).join(" "); return r; };
            readAll();
            """#)
        let expected = "/3//function 1/own//function 2///undefined 3/6//function 4/4/0/function 5///undefined"
        #expect(vm.readString(try vm.evaluate("readAll()")) == expected)
        let checkpoint = try vm.checkpoint()
        #expect(vm.readString(try vm.evaluate("plain.x = 7; readAll()")) == "7" + expected)
        for copy in [try checkpoint.fork(), try JSVM(snapshotData: try vm.serializeSnapshot())] {
            copy.heap.gcStress = gcStress
            let isFork = copy.readString(try copy.evaluate("String(plain.x)")) == "undefined"
            #expect(copy.readString(try copy.evaluate("readAll()")) == (isFork ? "" : "7") + expected)
            #expect(copy.readString(try copy.evaluate("plain.y = 8; own.y = 9; [plain.y, own.y, other.y, new ArrayBuffer(1).y].join()")) == "8,9,,")
        }
        try vm.rollback(to: checkpoint)
        #expect(vm.readString(try vm.evaluate("readAll()")) == expected)
    }

    @Test("the keys of buffers and typed arrays with own properties", arguments: [false, true])
    func ownKeysOfBuffers(gcStress: Bool) throws {
        let script = #"""
            var log = [], sym = Symbol("s");
            function look(name, o) {
                var inLoop = []; for (var k in o) inLoop.push(k);
                log.push([name, Object.keys(o), Object.getOwnPropertyNames(o), Object.values(o), Object.entries(o).join(";"), inLoop, Reflect.ownKeys(o).map(String), JSON.stringify(o), Object.keys(Object.assign({}, o)), Object.keys({ ...o }), Object.getOwnPropertySymbols(o).length].map((x) => Array.isArray(x) ? x.join() : x).join("|"));
            }
            for (var [name, make] of [["buffer", () => new ArrayBuffer(4)], ["shared", () => new SharedArrayBuffer(4)], ["view", () => new DataView(new ArrayBuffer(4))], ["typed", () => new Uint8Array(2)], ["resizable", () => new ArrayBuffer(4, { maxByteLength: 8 })]]) {
                var o = make(); look(name, o);
                o.b = 1; o.a = 2; o[5] = 3; o[sym] = 4; Object.defineProperty(o, "hidden", { value: 5 }); Object.defineProperty(o, "getter", { get() { return 6; }, enumerable: true, configurable: true });
                look(name, o); delete o.b; o.b = 7; delete o.getter; look(name, o);
                var { a, ...rest } = o; log.push(Object.keys(rest).join());
                if (name === "buffer") { var p = new Proxy(o, {}); look("proxy", p); move(o); }
            }
            function move(b) { var t = b.transfer(); look("transferred", t); look("detached", b); }
            log.join("\n");
            """#
        // The output of Node.js.
        let expected = #"""
            buffer|||||||{}|||0
            buffer|5,b,a,getter|5,b,a,hidden,getter|3,1,2,6|5,3;b,1;a,2;getter,6|5,b,a,getter|5,b,a,hidden,getter,Symbol(s)|{"5":3,"b":1,"a":2,"getter":6}|5,b,a,getter|5,b,a,getter|1
            buffer|5,a,b|5,a,hidden,b|3,2,7|5,3;a,2;b,7|5,a,b|5,a,hidden,b,Symbol(s)|{"5":3,"a":2,"b":7}|5,a,b|5,a,b|1
            5,b
            proxy|5,a,b|5,a,hidden,b|3,2,7|5,3;a,2;b,7|5,a,b|5,a,hidden,b,Symbol(s)|{"5":3,"a":2,"b":7}|5,a,b|5,a,b|1
            transferred|||||||{}|||0
            detached|5,a,b|5,a,hidden,b|3,2,7|5,3;a,2;b,7|5,a,b|5,a,hidden,b,Symbol(s)|{"5":3,"a":2,"b":7}|5,a,b|5,a,b|1
            shared|||||||{}|||0
            shared|5,b,a,getter|5,b,a,hidden,getter|3,1,2,6|5,3;b,1;a,2;getter,6|5,b,a,getter|5,b,a,hidden,getter,Symbol(s)|{"5":3,"b":1,"a":2,"getter":6}|5,b,a,getter|5,b,a,getter|1
            shared|5,a,b|5,a,hidden,b|3,2,7|5,3;a,2;b,7|5,a,b|5,a,hidden,b,Symbol(s)|{"5":3,"a":2,"b":7}|5,a,b|5,a,b|1
            5,b
            view|||||||{}|||0
            view|5,b,a,getter|5,b,a,hidden,getter|3,1,2,6|5,3;b,1;a,2;getter,6|5,b,a,getter|5,b,a,hidden,getter,Symbol(s)|{"5":3,"b":1,"a":2,"getter":6}|5,b,a,getter|5,b,a,getter|1
            view|5,a,b|5,a,hidden,b|3,2,7|5,3;a,2;b,7|5,a,b|5,a,hidden,b,Symbol(s)|{"5":3,"a":2,"b":7}|5,a,b|5,a,b|1
            5,b
            typed|0,1|0,1|0,0|0,0;1,0|0,1|0,1|{"0":0,"1":0}|0,1|0,1|0
            typed|0,1,b,a,getter|0,1,b,a,hidden,getter|0,0,1,2,6|0,0;1,0;b,1;a,2;getter,6|0,1,b,a,getter|0,1,b,a,hidden,getter,Symbol(s)|{"0":0,"1":0,"b":1,"a":2,"getter":6}|0,1,b,a,getter|0,1,b,a,getter|1
            typed|0,1,a,b|0,1,a,hidden,b|0,0,2,7|0,0;1,0;a,2;b,7|0,1,a,b|0,1,a,hidden,b,Symbol(s)|{"0":0,"1":0,"a":2,"b":7}|0,1,a,b|0,1,a,b|1
            0,1,b
            resizable|||||||{}|||0
            resizable|5,b,a,getter|5,b,a,hidden,getter|3,1,2,6|5,3;b,1;a,2;getter,6|5,b,a,getter|5,b,a,hidden,getter,Symbol(s)|{"5":3,"b":1,"a":2,"getter":6}|5,b,a,getter|5,b,a,getter|1
            resizable|5,a,b|5,a,hidden,b|3,2,7|5,3;a,2;b,7|5,a,b|5,a,hidden,b,Symbol(s)|{"5":3,"a":2,"b":7}|5,a,b|5,a,b|1
            5,b
            """#
        let bytecode = try JSCompiler.compile(script, moduleName: "keys.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for isAOT in [false, true] {
            let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.heap.gcStress = gcStress
            let loaded = try vm.loadModule(bytecode, sourceURL: "keys.js")
            if isAOT { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
            #expect(difference == nil, "AOT: \(isAOT): \(difference ?? "")")
        }
    }
}
