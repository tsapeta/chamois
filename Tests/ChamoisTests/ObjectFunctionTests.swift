import CChamoisABI
import Chamois
import Testing

// `Object.assign`, `Object.defineProperty`, `Reflect.defineProperty`, `keys`, `values`, `entries`, `in`, `hasOwn`,
// `for...in`, object spread, and object rest (`LLP 0003#object-functions-in-c`): 31 reads of 43 objects, and
// copies and definitions with 23 targets, all with new shapes and with shapes that the caches know. The rounds
// repeat them after changes of `Object.prototype`. Each line has the hash of the results of all objects. The
// expected string comes from Node.js.
private let objectFunctionScript = #"""
    var sym = Symbol("s"), sym2 = Symbol("t"), lines = [];
    function show(v, depth) {
      if (depth === undefined) depth = 0;
      if (typeof v === "string") return JSON.stringify(v);
      if (typeof v === "symbol") return v.toString();
      if (typeof v === "function") return "fn";
      if (typeof v !== "object" || v === null) return Object.is(v, -0) ? "-0" : String(v);
      if (depth > 2) return "deep";
      if (Array.isArray(v) && v.length < 1000) return "[" + v.map(function (x) { return show(x, depth + 1); }).join() + "]";
      return (v === globalThis ? "global" : "") + "{" + Reflect.ownKeys(v).filter(function (k) { return k !== "stack"; }).map(function (k) {
        var d = Object.getOwnPropertyDescriptor(v, k);
        if (d === undefined) return "gone";
        return show(k) + (d.enumerable ? "e" : "-") + (d.configurable ? "c" : "-") + (d.get || d.set ? "a" + (d.get ? "g" : "-") + (d.set ? "s" : "-") : (d.writable ? "w" : "-") + show(d.value, depth + 1));
      }).join() + "}" + (Object.isExtensible(v) ? "" : "!");
    }
    function hash(s) {
      var h = 2166136261;
      for (var i = 0; i < s.length; i++) h = Math.imul(h ^ s.charCodeAt(i), 16777619);
      return (h >>> 0).toString(16);
    }
    function attempt(f, a, b) { try { return show(f(a(), b && b())); } catch (e) { return e instanceof Error ? e.name : "thrown " + show(e); } }
    function wide(n, prefix) { var o = {}; for (var i = 0; i < n; i++) o[prefix + i] = i % 3 ? i + 0.5 : i % 2 ? "v" + i : i; return o; }
    function defined(names, attrs) { var o = {}; names.forEach(function (k, i) { Object.defineProperty(o, k, Object.assign({ value: i + 0.25 }, attrs)); }); return o; }
    class Fields { #p = 1; a = 2; b = 0.5; [sym] = 3; static has(o) { return #p in o; } get p() { return this.#p; } }
    class Sub extends Fields { #q = 5; c = "c"; get q() { return this.#q; } }
    function Parent() { this.a = 1; } Parent.prototype.inherited = 2; Object.defineProperty(Parent.prototype, "hidden", { value: 3, enumerable: false });
    var sources = {
      empty: function () { return {}; }, one: function () { return { a: 1 }; }, values: function () { return { a: -0, b: 1.5, c: NaN, d: null, e: undefined, f: "x", g: [1], h: { i: 1 }, j: 1e300, k: -268435456, l: 2147483648, m: true }; },
      wide40: function () { return wide(40, "a"); }, wide300: function () { return wide(300, "b"); }, wide600: function () { return wide(600, "c"); },
      indexes: function () { return { b: 1, 10: 2, 2: 3, a: 4, "01": 5, 4294967294: 6, 4294967295: 7, 0: 8, "-1": 9, "1a": 10, 1.5: 11 }; },
      manyIndexes: function () { var o = { z: 1 }; for (var i = 30; i > 0; i--) o[i * 7 % 31] = i; return o; },
      proto: function () { return { ["__proto__"]: { x: 1 }, a: 2 }; }, symbols: function () { return { [sym]: 1, a: 2, [sym2]: 0.5 }; },
      hiddenSymbol: function () { var o = { a: 1 }; Object.defineProperty(o, sym, { value: 1 }); return o; },
      hidden: function () { var o = { a: 1, b: 2 }; Object.defineProperty(o, "a", { enumerable: false }); Object.defineProperty(o, "c", { value: 3 }); return o; },
      readOnly: function () { return defined(["a", "b", "z"], { enumerable: true }); }, writable: function () { return defined(["b", "a"], { enumerable: true, writable: true, configurable: true }); },
      getter: function () { return { n: 1, get a() { return this.n++; }, set b(v) { this.n = v; }, c: 3 }; },
      thrower: function () { return { x: 1, get a() { throw new RangeError("a"); }, b: 2 }; }, changing: function () { return { get a() { delete this.b; this.d = 4; return 1; }, b: 2, c: 3 }; },
      frozen: function () { return Object.freeze({ a: 1.5, b: 2 }); }, noProto: function () { var o = Object.create(null); o.b = 2; o.a = 1; return o; },
      child: function () { var o = Object.create({ a: 5, inherited: 6 }); o.b = 7; return o; }, parent: function () { return new Parent(); }, fields: function () { return new Fields(); }, sub: function () { return new Sub(); },
      names: function () { return { "": 1, "żółć": 2, "日本": 3, "😀": 4, "a name that is longer than thirty-two bytes": 5, "exactly16bytes!!": 6, "seventeen bytes!!": 7, constructor: 8, toString: 9, length: 10 }; },
      deleted: function () { var o = { a: 1, b: 2, c: 3, d: 4 }; delete o.b; o.e = 5; delete o.a; o.a = 6; return o; }, attributes: function () { var o = { a: 1, b: 2 }; Object.defineProperty(o, "b", { writable: false }); return o; },
      error: function () { var e = new Error("m"); e.code = 1; return e; }, date: function () { var d = new Date(0); d.a = 1; return d; }, args: function () { return (function () { return arguments; })(1, "b"); }, sloppy: function () { return (function (p) { arguments[0] = 2; p = 3; return arguments; })(1, 2); },
      array: function () { var a = [1, 2.5]; a.x = 3; return a; }, holes: function () { return [, 1, , 2]; }, fn: function () { var f = function (x, y) {}; f.a = 1; return f; }, string: function () { return "ab"; }, boxed: function () { var s = new String("ab"); s.a = 1; return s; },
      number: function () { return 5; }, nil: function () { return null; }, undef: function () { return undefined; }, symbol: function () { return sym; },
      proxy: function () { return new Proxy({ a: 1, b: 2 }, {}); }, map: function () { var m = new Map([[1, 2]]); m.a = 1; return m; }, regexp: function () { var r = /a/g; r.a = 1; return r; }, typed: function () { return new Uint8Array([1, 2]); }
    };
    var targets = {
      empty: function () { return {}; }, some: function () { return { z: 1, y: 2 }; }, same: function () { return { a: 7, b: 8, c: 9 }; }, setter: function () { return { log: "", set a(v) { this.log += show(v); }, get b() { return 4; } }; },
      frozen: function () { return Object.freeze({ a: 1 }); }, sealed: function () { return Object.seal({ a: 1 }); }, closed: function () { return Object.preventExtensions({ a: 1, b: 2 }); }, readOnly: function () { var o = { q: 1 }; Object.defineProperty(o, "b", { value: 5, configurable: true }); return o; },
      noProto: function () { return Object.create(null); }, setterProto: function () { return Object.create({ set a(v) { this.was = v; } }); }, readOnlyProto: function () { return Object.create(Object.freeze({ b: 1 })); }, dataProto: function () { return Object.create({ a: 1, b: 2 }); },
      used: function () { var p = { m: 1 }, o = Object.create(p); for (var i = 0; i < 3; i++) o.m; return p; }, wide: function () { return wide(33, "a"); }, instance: function () { return new Parent(); }, fields: function () { return new Sub(); }, array: function () { return [1]; }, fn: function () { return function () {}; },
      proxy: function () { return new Proxy({}, {}); }, old: function () { return oldObjects[oldIndex++ % oldObjects.length]; }, date: function () { return new Date(0); }, map: function () { return new Map(); }, boxed: function () { return Object(1); }
    };
    var oldObjects, oldIndex = 0;
    function makeOld() { oldObjects = []; oldIndex = 0; for (var i = 0; i < 400; i++) oldObjects.push(i % 2 ? {} : { o: i }); for (var j = 0; j < (typeof step === "number" && step > 5 ? 9 : 9000); j++) ({ j: j, s: "s" + j }); }
    function Assigned(s) { this.first = 1; Object.assign(this, s); this.last = 2; }
    function Copied(s) { for (var k in s) this[k] = s[k]; this.last = 3; }
    var names = ["a", "b", "0", "2", "10", "", "żółć", "__proto__", "toString", "constructor", "inherited", "hidden", "length", "exactly16bytes!!", "seventeen bytes!!", "a name that is longer than thirty-two bytes", "missing", sym, sym2, 0, 1, 1.5, -1, 4294967294, true, null, undefined];
    var reads = {
      keys: function (o) { return Object.keys(o); }, values: function (o) { return Object.values(o); }, entries: function (o) { return Object.entries(o); }, names: function (o) { return Object.getOwnPropertyNames(o).filter(function (k) { return k !== "stack"; }); },
      forIn: function (o) { var out = []; for (var k in o) out.push(k); return out; }, forInDelete: function (o) { var out = []; for (var k in o) { out.push(k); if (typeof o === "object" && !Array.isArray(o)) { delete o.c; delete o[2]; } } return out; }, forInAdd: function (o) { var out = [], n = 0; for (var k in o) { out.push(k); if (n++ < 3) o["new" + n] = n; } return out.length + " " + out.indexOf("new1"); },
      keysChanged: function (o) { var k = Object.keys(o); k.push("more"); k[0] = "changed"; for (var n in o) k.push(n); return [k, Object.keys(o)]; }, valuesChanged: function (o) { var v = Object.values(o); for (var i = 0; i < v.length; i++) if (typeof v[i] === "number") v[i]++; return [v, Object.values(o)]; },
      entriesChanged: function (o) { Object.entries(o).forEach(function (e) { e[0] += "!"; e[1] = typeof e[1] === "number" ? e[1] + 1 : 0; }); return Object.entries(o); }, fromEntries: function (o) { return Object.fromEntries(Object.entries(o)); }, spread: function (o) { return { ...o }; }, spreadMore: function (o) { return { b: 0, ...o, a: 0.5, ...o }; },
      has: function (o) { return names.map(function (k) { return k in o ? 1 : 0; }).join(""); }, own: function (o) { return names.map(function (k) { return Object.hasOwn(o, k) ? 1 : 0; }).join(""); }, ownMethod: function (o) { return names.map(function (k) { return Object.prototype.hasOwnProperty.call(o, k) ? 1 : 0; }).join(""); }, reflectHas: function (o) { return names.map(function (k) { return Reflect.has(o, k) ? 1 : 0; }).join(""); },
      descriptors: function (o) { return names.map(function (k) { return Object.getOwnPropertyDescriptor(o, k); }); }, get: function (o) { return names.map(function (k) { return k === "__proto__" ? 0 : Reflect.get(o, k); }); },
      rest: function (o) { var { ...r } = o; return r; }, restA: function (o) { var { a, ...r } = o; return [a, r]; }, restMore: function (o) { var { a, b: { ...x }, 2: two, [sym]: s, "żółć": z, missing = 1, ...r } = Object(o).b === undefined || o.b === null ? Object.assign({ b: 1 }, o) : o; return [a, x, two, s, z, r]; },
      restKey: function (o) { var k = "b", { [k]: v, [sym2]: w, [1.5]: n, ...r } = o; r.a = 9; return [v, w, n, r, o]; }, restArg: function (o) { return (function ({ a, "exactly16bytes!!": e, "seventeen bytes!!": f, ...r }) { return [a, e, f, r]; })(o); }, assigned: function (o) { return new Assigned(o); }, copied: function (o) { return new Copied(o); },
      self: function (o) { return Object.assign(o, o); }, twice: function (o) { return Object.assign({}, o, o); }, more: function (o) { return Object.assign({ first: 0 }, null, o, undefined, { a: "last", n: 1.5 }, "xy", 5); }, alias: function (o) { var c = Object.assign({}, o); if (typeof c.b === "number") { c.b += 0.25; c.b += 0.25; } c.a = 5; return [c, o]; }, noSources: function (o) { return Object.assign(o) === o; }
    };
    var plain = { value: 1, enumerable: true, __proto__: null }, getter = function () { return 1; }, descriptors = {
      data: { value: 1.5 }, all: { value: "v", writable: true, enumerable: true, configurable: true }, order: { configurable: true, enumerable: false, writable: true, value: -0 }, none: {}, flags: { writable: true, enumerable: true }, falsy: { value: undefined, writable: 0, enumerable: "", configurable: null }, truthy: { value: [1], writable: 1, enumerable: "yes", configurable: {} },
      getter: { get: getter }, both: { get: getter, set: function (v) {}, enumerable: true, configurable: true }, setter: { set: function (v) {}, configurable: true }, native: { get: Object.getOwnPropertyDescriptor(Map.prototype, "size").get, enumerable: true }, method: { get: Math.max }, noGetter: { get: undefined, enumerable: true }, badGetter: { get: 1 }, mixed: { get: getter, value: 1 }, mixedWritable: { set: undefined, writable: false },
      extra: { value: 1, other: 2, get2: 3 }, more: wide(40, "x"), inherited: Object.create({ value: 5, enumerable: true }), accessor: { get value() { return 6; }, enumerable: true }, array: [1], fn: getter, number: 5, nil: null, instance: new (class { value = 7; writable = true; })(), noProto: Object.assign(Object.create(null), { value: 8, configurable: true }), hidden: defined(["value", "enumerable"], {})
    };
    var keys = ["a", "b", "n1", "7", 7, 1.5, "żó", "", sym, "__proto__", "a name that is longer than thirty-two bytes", { toString: function () { return "k"; } }];
    var runs = 0; // `step` and `first` are global variables of the test. With 5 and 2, only the lines 2, 7, 12, and so on run.
    function run(label, group, f) { if (typeof step === "number" && runs++ % step !== first) return; var out = Object.keys(group).map(function (name) { return name + ":" + f(group[name]); }); lines.push(label + " " + hash(out.join("\n"))) }
    function round(tag) {
      Object.keys(reads).forEach(function (r) { run(tag + r, sources, function (make) { return attempt(reads[r], make) + attempt(reads[r], make); }); });
      Object.keys(targets).forEach(function (t) {
        if (t === "old") makeOld();
        run(tag + "assign " + t, sources, function (make) { return attempt(function (o, s) { Object.assign(o, s); return o; }, targets[t], make) + attempt(function (o, s) { return Object.assign(o, s, { b: 0.5, last: 1 }); }, targets[t], make); });
        if (t === "old") makeOld();
        run(tag + "define " + t, descriptors, function (d) { return keys.map(function (k) { return attempt(function (o) { Object.defineProperty(o, k, d); Object.defineProperty(o, "after", plain); return o; }, targets[t]) + attempt(function (o) { return [Reflect.defineProperty(o, k, d), Reflect.defineProperty(o, k, d), o]; }, targets[t]); }).join(); });
      });
    }
    round("1 "); round("2 ");
    // More properties than the constructor keeps inline, defined in all ways.
    function Many(n) { for (var i = 0; i < n; i++) { if (i % 3 === 0) this["m" + i] = i / 2; else if (i % 3 === 1) Object.defineProperty(this, "m" + i, { value: i, enumerable: true, configurable: true }); else Object.assign(this, { ["m" + i]: "a" + i }); } }
    for (var n = 0; n < 40; n += 3) lines.push("many " + n + " " + hash(show(new Many(n)) + show(new Many(n + 1)) + show(new Many(n))));
    // Object.prototype with changes.
    Object.prototype.get = undefined; round("get "); delete Object.prototype.get;
    Object.defineProperty(Object.prototype, "a", { set: function (v) { Object.defineProperty(this, "caught", { value: v, enumerable: true, configurable: true, writable: true }); }, configurable: true }); round("setter "); delete Object.prototype.a;
    Object.prototype.visible = 1; round("visible "); delete Object.prototype.visible;
    Object.defineProperty(Object.prototype, "b", { value: 1, configurable: true }); round("read-only "); delete Object.prototype.b;
    round("3 ");
    lines.join("\n");
    """#

private let objectFunctionExpected = #"""
    1 keys 8386d9f
    1 values 17205193
    1 entries 87a3bb97
    1 names 7ad8cfa1
    1 forIn a06fabbd
    1 forInDelete 7ddc5319
    1 forInAdd b01b0719
    1 keysChanged b4783043
    1 valuesChanged d9640a71
    1 entriesChanged c5a9f057
    1 fromEntries bf18bd79
    1 spread 9a9fb9d7
    1 spreadMore ce51bffd
    1 has 3c4966c7
    1 own dab23459
    1 ownMethod dab23459
    1 reflectHas 3c4966c7
    1 descriptors 44e5375b
    1 get 3ef03a8d
    1 rest c35eef37
    1 restA c386b2a5
    1 restMore 96a4f57d
    1 restKey 1dd97e5b
    1 restArg 3312add3
    1 assigned f05c4191
    1 copied cb1d6c0f
    1 self be281d6b
    1 twice b25f689b
    1 more 7d1d2761
    1 alias 625772b
    1 noSources b8d389bb
    1 assign empty 19076c9f
    1 define empty b832dca8
    1 assign some 32538c05
    1 define some 45daeef8
    1 assign same c3d29602
    1 define same bb319364
    1 assign setter 9a053cb5
    1 define setter 2308bb68
    1 assign frozen 42b01739
    1 define frozen 435c18be
    1 assign sealed 988d239
    1 define sealed 3d1381b4
    1 assign closed fb77995a
    1 define closed 3889ba8f
    1 assign readOnly 687772a6
    1 define readOnly b09baa7c
    1 assign noProto cad90a35
    1 define noProto b832dca8
    1 assign setterProto 6524c403
    1 define setterProto b832dca8
    1 assign readOnlyProto 7f544bdb
    1 define readOnlyProto b832dca8
    1 assign dataProto 19076c9f
    1 define dataProto b832dca8
    1 assign used b5475a11
    1 define used fe6ac6c
    1 assign wide fa7ee727
    1 define wide e103218
    1 assign instance 1a91c909
    1 define instance 71a1f62e
    1 assign fields 9a5060eb
    1 define fields d0e698a4
    1 assign array eb4f304b
    1 define array b7407c96
    1 assign fn 289cef95
    1 define fn efd1593a
    1 assign proxy 19076c9f
    1 define proxy b832dca8
    1 assign old 75f3688c
    1 define old d71f3a76
    1 assign date 19076c9f
    1 define date b832dca8
    1 assign map 19076c9f
    1 define map b832dca8
    1 assign boxed 19076c9f
    1 define boxed b832dca8
    2 keys 8386d9f
    2 values 17205193
    2 entries 87a3bb97
    2 names 7ad8cfa1
    2 forIn a06fabbd
    2 forInDelete 7ddc5319
    2 forInAdd b01b0719
    2 keysChanged b4783043
    2 valuesChanged d9640a71
    2 entriesChanged c5a9f057
    2 fromEntries bf18bd79
    2 spread 9a9fb9d7
    2 spreadMore ce51bffd
    2 has 3c4966c7
    2 own dab23459
    2 ownMethod dab23459
    2 reflectHas 3c4966c7
    2 descriptors 44e5375b
    2 get 3ef03a8d
    2 rest c35eef37
    2 restA c386b2a5
    2 restMore 96a4f57d
    2 restKey 1dd97e5b
    2 restArg 3312add3
    2 assigned f05c4191
    2 copied cb1d6c0f
    2 self be281d6b
    2 twice b25f689b
    2 more 7d1d2761
    2 alias 625772b
    2 noSources b8d389bb
    2 assign empty 19076c9f
    2 define empty b832dca8
    2 assign some 32538c05
    2 define some 45daeef8
    2 assign same c3d29602
    2 define same bb319364
    2 assign setter 9a053cb5
    2 define setter 2308bb68
    2 assign frozen 42b01739
    2 define frozen 435c18be
    2 assign sealed 988d239
    2 define sealed 3d1381b4
    2 assign closed fb77995a
    2 define closed 3889ba8f
    2 assign readOnly 687772a6
    2 define readOnly b09baa7c
    2 assign noProto cad90a35
    2 define noProto b832dca8
    2 assign setterProto 6524c403
    2 define setterProto b832dca8
    2 assign readOnlyProto 7f544bdb
    2 define readOnlyProto b832dca8
    2 assign dataProto 19076c9f
    2 define dataProto b832dca8
    2 assign used b5475a11
    2 define used fe6ac6c
    2 assign wide fa7ee727
    2 define wide e103218
    2 assign instance 1a91c909
    2 define instance 71a1f62e
    2 assign fields 9a5060eb
    2 define fields d0e698a4
    2 assign array eb4f304b
    2 define array b7407c96
    2 assign fn 289cef95
    2 define fn efd1593a
    2 assign proxy 19076c9f
    2 define proxy b832dca8
    2 assign old 75f3688c
    2 define old d71f3a76
    2 assign date 19076c9f
    2 define date b832dca8
    2 assign map 19076c9f
    2 define map b832dca8
    2 assign boxed 19076c9f
    2 define boxed b832dca8
    many 0 cead6df9
    many 3 3ca1c74f
    many 6 b77ec905
    many 9 f08f1a34
    many 12 c091c5ca
    many 15 544f823b
    many 18 623e5706
    many 21 501d0506
    many 24 5d0504b4
    many 27 e5822633
    many 30 10078e57
    many 33 dbc1861e
    many 36 d0ae02cd
    many 39 35c757f7
    get keys c3e764f7
    get values 988ab99d
    get entries d9944ae3
    get names 6cb92c85
    get forIn bbe001b9
    get forInDelete 8fe936fd
    get forInAdd 50b7786f
    get keysChanged d31bc9d5
    get valuesChanged 15e1db9f
    get entriesChanged d33002a3
    get fromEntries 5c33bf61
    get spread b3bcb377
    get spreadMore 477037f1
    get has 6ba1019
    get own 905f02f9
    get ownMethod 905f02f9
    get reflectHas 6ba1019
    get descriptors 6684a083
    get get 193361dd
    get rest 8fd2ecd7
    get restA e891c7d1
    get restMore 8f4e0937
    get restKey 3c6807d9
    get restArg 91d31cd7
    get assigned aed52d3b
    get copied d66f35eb
    get self 172c1c07
    get twice 3526d59b
    get more 48b97459
    get alias f3c6b5c1
    get noSources 8943dd0b
    get assign empty 389067d6
    get define empty ab08b3f8
    get assign some 67a921fa
    get define some 3096414
    get assign same 48e1a8e
    get define same cccab82e
    get assign setter ce2a30f0
    get define setter c0261984
    get assign frozen 42b01739
    get define frozen da85755a
    get assign sealed 1e826035
    get define sealed b36c4c42
    get assign closed c8ef1ef6
    get define closed 6164cc3
    get assign readOnly f11248e5
    get define readOnly cfa23452
    get assign noProto 8a3a5d04
    get define noProto ab08b3f8
    get assign setterProto b5b49452
    get define setterProto ab08b3f8
    get assign readOnlyProto 79589836
    get define readOnlyProto ab08b3f8
    get assign dataProto 389067d6
    get define dataProto ab08b3f8
    get assign used d2994e98
    get define used a9de71ce
    get assign wide ded26f62
    get define wide aae24f48
    get assign instance 6b8337ee
    get define instance 2cc1e328
    get assign fields eb03f756
    get define fields c5e70dea
    get assign array aa020779
    get define array 2481c45e
    get assign fn 615e40c5
    get define fn e56d94d2
    get assign proxy 389067d6
    get define proxy ab08b3f8
    get assign old aa24d8c
    get define old 780edb94
    get assign date 389067d6
    get define date ab08b3f8
    get assign map 389067d6
    get define map ab08b3f8
    get assign boxed 389067d6
    get define boxed ab08b3f8
    setter keys 4258fd17
    setter values 17205193
    setter entries 63766cd1
    setter names 30991a05
    setter forIn a7a65801
    setter forInDelete 51d8755
    setter forInAdd b01b0719
    setter keysChanged d3cef427
    setter valuesChanged d9640a71
    setter entriesChanged b07f9691
    setter fromEntries 32934123
    setter spread ff5ad6a1
    setter spreadMore 1333a791
    setter has 3228f38f
    setter own 381df397
    setter ownMethod 381df397
    setter reflectHas 3228f38f
    setter descriptors b30c5b71
    setter get 9d926855
    setter rest cf70c5d1
    setter restA 10572ea1
    setter restMore 3eba4b57
    setter restKey 759b1bb9
    setter restArg e52dfd77
    setter assigned 8950364f
    setter copied 28a95de1
    setter self 33907b7f
    setter twice 83c3312f
    setter more aa52d87d
    setter alias e3a3e65f
    setter noSources b8d389bb
    setter assign empty 2ef55d65
    setter define empty b832dca8
    setter assign some 47cf8d5b
    setter define some 45daeef8
    setter assign same a820c754
    setter define same bb319364
    setter assign setter 9a8b99b2
    setter define setter 2308bb68
    setter assign frozen 42b01739
    setter define frozen 435c18be
    setter assign sealed c61cc9f7
    setter define sealed 3d1381b4
    setter assign closed 107eb263
    setter define closed 3889ba8f
    setter assign readOnly 5515cfa0
    setter define readOnly b09baa7c
    setter assign noProto 26bb39a3
    setter define noProto b832dca8
    setter assign setterProto ee3ff85
    setter define setterProto b832dca8
    setter assign readOnlyProto fb5eb850
    setter define readOnlyProto b832dca8
    setter assign dataProto 9fec6d99
    setter define dataProto b832dca8
    setter assign used aeb8d53f
    setter define used fe6ac6c
    setter assign wide d7ba4bf9
    setter define wide e103218
    setter assign instance e75a3ec7
    setter define instance b18dadb0
    setter assign fields ed802f4d
    setter define fields d0e698a4
    setter assign array 27af8069
    setter define array b7407c96
    setter assign fn 289cef95
    setter define fn efd1593a
    setter assign proxy 2ef55d65
    setter define proxy b832dca8
    setter assign old a133df92
    setter define old d71f3a76
    setter assign date 2ef55d65
    setter define date b832dca8
    setter assign map 2ef55d65
    setter define map b832dca8
    setter assign boxed 2ef55d65
    setter define boxed b832dca8
    visible keys 8386d9f
    visible values 17205193
    visible entries 87a3bb97
    visible names 7ad8cfa1
    visible forIn 21d99ac5
    visible forInDelete 3faa8b31
    visible forInAdd 42ae1a9f
    visible keysChanged ed8aa94d
    visible valuesChanged d9640a71
    visible entriesChanged c5a9f057
    visible fromEntries bf18bd79
    visible spread 9a9fb9d7
    visible spreadMore ce51bffd
    visible has 3c4966c7
    visible own dab23459
    visible ownMethod dab23459
    visible reflectHas 3c4966c7
    visible descriptors 44e5375b
    visible get 3ef03a8d
    visible rest c35eef37
    visible restA c386b2a5
    visible restMore 96a4f57d
    visible restKey 1dd97e5b
    visible restArg 3312add3
    visible assigned f05c4191
    visible copied 3f32557
    visible self be281d6b
    visible twice b25f689b
    visible more 7d1d2761
    visible alias 625772b
    visible noSources b8d389bb
    visible assign empty 19076c9f
    visible define empty b832dca8
    visible assign some 32538c05
    visible define some 45daeef8
    visible assign same c3d29602
    visible define same bb319364
    visible assign setter 9a053cb5
    visible define setter 2308bb68
    visible assign frozen 42b01739
    visible define frozen 435c18be
    visible assign sealed 988d239
    visible define sealed 3d1381b4
    visible assign closed fb77995a
    visible define closed 3889ba8f
    visible assign readOnly 687772a6
    visible define readOnly b09baa7c
    visible assign noProto cad90a35
    visible define noProto b832dca8
    visible assign setterProto 6524c403
    visible define setterProto b832dca8
    visible assign readOnlyProto 7f544bdb
    visible define readOnlyProto b832dca8
    visible assign dataProto 19076c9f
    visible define dataProto b832dca8
    visible assign used b5475a11
    visible define used fe6ac6c
    visible assign wide fa7ee727
    visible define wide e103218
    visible assign instance 1a91c909
    visible define instance 71a1f62e
    visible assign fields 9a5060eb
    visible define fields d0e698a4
    visible assign array eb4f304b
    visible define array b7407c96
    visible assign fn 289cef95
    visible define fn efd1593a
    visible assign proxy 19076c9f
    visible define proxy b832dca8
    visible assign old 75f3688c
    visible define old d71f3a76
    visible assign date 19076c9f
    visible define date b832dca8
    visible assign map 19076c9f
    visible define map b832dca8
    visible assign boxed 19076c9f
    visible define boxed b832dca8
    read-only keys 5f3024c7
    read-only values 21fa5ca1
    read-only entries a8568df5
    read-only names fab123b9
    read-only forIn 59e852e9
    read-only forInDelete ed84cd25
    read-only forInAdd 1c1fe89
    read-only keysChanged 666675c3
    read-only valuesChanged edc7a4b3
    read-only entriesChanged ee3217b5
    read-only fromEntries 51141205
    read-only spread d3d2180b
    read-only spreadMore 27d280c7
    read-only has 3b89a8f5
    read-only own c45acd5f
    read-only ownMethod c45acd5f
    read-only reflectHas 3b89a8f5
    read-only descriptors 30ac8a51
    read-only get c1e3b4d3
    read-only rest a942755b
    read-only restA 63bbd0df
    read-only restMore cb72a5d7
    read-only restKey 46e86bf
    read-only restArg a2c9c1bd
    read-only assigned 61530eb
    read-only copied 46a96df3
    read-only self 31daecf
    read-only twice 1820289d
    read-only more 8ac6b453
    read-only alias ffeaf1e1
    read-only noSources b8d389bb
    read-only assign empty e2198c39
    read-only define empty b832dca8
    read-only assign some da85b57
    read-only define some 45daeef8
    read-only assign same f47e64b7
    read-only define same bb319364
    read-only assign setter af4825a3
    read-only define setter 2308bb68
    read-only assign frozen 602b9233
    read-only define frozen 435c18be
    read-only assign sealed 615d58b9
    read-only define sealed 3d1381b4
    read-only assign closed d7095e19
    read-only define closed 3889ba8f
    read-only assign readOnly 661baf11
    read-only define readOnly b09baa7c
    read-only assign noProto f7c60a1b
    read-only define noProto b832dca8
    read-only assign setterProto b09592f
    read-only define setterProto b832dca8
    read-only assign readOnlyProto e2198c39
    read-only define readOnlyProto b832dca8
    read-only assign dataProto 677018b7
    read-only define dataProto b832dca8
    read-only assign used 8c1be489
    read-only define used fe6ac6c
    read-only assign wide cf6a3e79
    read-only define wide e103218
    read-only assign instance 7b233ccf
    read-only define instance 71a1f62e
    read-only assign fields 1baef593
    read-only define fields d0e698a4
    read-only assign array 2ef05241
    read-only define array b7407c96
    read-only assign fn ae45e745
    read-only define fn efd1593a
    read-only assign proxy e2198c39
    read-only define proxy b832dca8
    read-only assign old 4b4be797
    read-only define old d71f3a76
    read-only assign date e2198c39
    read-only define date b832dca8
    read-only assign map e2198c39
    read-only define map b832dca8
    read-only assign boxed e2198c39
    read-only define boxed b832dca8
    3 keys 8386d9f
    3 values 17205193
    3 entries 87a3bb97
    3 names 7ad8cfa1
    3 forIn a06fabbd
    3 forInDelete 7ddc5319
    3 forInAdd b01b0719
    3 keysChanged b4783043
    3 valuesChanged d9640a71
    3 entriesChanged c5a9f057
    3 fromEntries bf18bd79
    3 spread 9a9fb9d7
    3 spreadMore ce51bffd
    3 has 3c4966c7
    3 own dab23459
    3 ownMethod dab23459
    3 reflectHas 3c4966c7
    3 descriptors 44e5375b
    3 get 3ef03a8d
    3 rest c35eef37
    3 restA c386b2a5
    3 restMore 96a4f57d
    3 restKey 1dd97e5b
    3 restArg 3312add3
    3 assigned f05c4191
    3 copied cb1d6c0f
    3 self be281d6b
    3 twice b25f689b
    3 more 7d1d2761
    3 alias 625772b
    3 noSources b8d389bb
    3 assign empty 19076c9f
    3 define empty b832dca8
    3 assign some 32538c05
    3 define some 45daeef8
    3 assign same c3d29602
    3 define same bb319364
    3 assign setter 9a053cb5
    3 define setter 2308bb68
    3 assign frozen 42b01739
    3 define frozen 435c18be
    3 assign sealed 988d239
    3 define sealed 3d1381b4
    3 assign closed fb77995a
    3 define closed 3889ba8f
    3 assign readOnly 687772a6
    3 define readOnly b09baa7c
    3 assign noProto cad90a35
    3 define noProto b832dca8
    3 assign setterProto 6524c403
    3 define setterProto b832dca8
    3 assign readOnlyProto 7f544bdb
    3 define readOnlyProto b832dca8
    3 assign dataProto 19076c9f
    3 define dataProto b832dca8
    3 assign used b5475a11
    3 define used fe6ac6c
    3 assign wide fa7ee727
    3 define wide e103218
    3 assign instance 1a91c909
    3 define instance 71a1f62e
    3 assign fields 9a5060eb
    3 define fields d0e698a4
    3 assign array eb4f304b
    3 define array b7407c96
    3 assign fn 289cef95
    3 define fn efd1593a
    3 assign proxy 19076c9f
    3 define proxy b832dca8
    3 assign old 75f3688c
    3 define old d71f3a76
    3 assign date 19076c9f
    3 define date b832dca8
    3 assign map 19076c9f
    3 define map b832dca8
    3 assign boxed 19076c9f
    3 define boxed b832dca8
    """#

nonisolated(unsafe) private var swiftCallNative: (@convention(c) (UnsafeMutablePointer<ChVmState>?, UInt64, UInt64, UnsafePointer<UInt64>?, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32)!
nonisolated(unsafe) private var swiftCalls = 0

@Suite("Object functions")
struct ObjectFunctionTests {
    private static let modes = ["interpreter", "mapped image", "JIT", "AOT with UBSan", "debugger statements"]

    @Test("reads, copies, and definitions match Node.js", arguments: modes)
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(objectFunctionScript, moduleName: "object-functions.js", debugStatements: mode == "debugger statements")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        let lines = objectFunctionExpected.split(separator: "\n")
        let modeIndex = try #require(Self.modes.firstIndex(of: mode))
        for (run, (nurseryBytes, gcStress)) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)].enumerated() {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            // Debug builds are slow, so only one run has all lines. The other runs have different lines.
            let step = gcStress ? 60 : mode == "interpreter" && run == 0 ? 1 : 5
            let first = (modeIndex * 7 + run) % step
            _ = try vm.evaluate("var step = \(step), first = \(first);")
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "object-functions.js")
                : try vm.loadModule(bytecode, sourceURL: "object-functions.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            var runs = 0
            let expected = lines.filter { line in
                if line.hasPrefix("many ") { return true }
                defer { runs += 1 }
                return runs % step == first
            }.joined(separator: "\n")
            let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    /// Each round makes objects with new shapes, so no cache knows them.
    @Test("the first use of a shape stays in C", arguments: ["interpreter", "JIT", "AOT"])
    func staysInC(mode: String) throws {
        let bytecode = try JSCompiler.compile(#"""
            function Fields(o) { Object.assign(this, o); }
            function work(from, to) {
              let s = 0;
              for (let i = from; i < to; i++) {
                const o = { a: 1, b: 2.5 }, name = "k" + i;
                o[name] = i;
                Object.defineProperty(o, "d" + i, { value: i, enumerable: true });
                Object.defineProperty(o, "e", { enumerable: false, get() { return 1; } });
                Reflect.defineProperty(o, "f", { value: "f", writable: true, enumerable: true, configurable: true });
                const { a, ...rest } = o, copy = { ...o, z: 1 }, assigned = Object.assign({}, o, rest), more = new Fields(o);
                s += Object.keys(rest).length + Object.values(copy).length + Object.entries(assigned).length;
                s += (name in more) + ("missing" + i in o) + Object.hasOwn(o, name) + o.hasOwnProperty("e") + Reflect.has(o, "f");
                for (const k in more) s += k.length > 0;
              }
              return s;
            }
            """#, moduleName: "objectcalls.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: false) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 1024 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "objectcalls.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        _ = try vm.run(loaded)
        swiftCallNative = vm.statePtr.pointee.ops.callNative
        vm.statePtr.pointee.ops.callNative = { state, callee, this, args, count, out in
            swiftCalls += 1
            return swiftCallNative(state, callee, this, args, count, out)
        }
        #expect(try vm.evaluate("work(0, 20)").asNumber == 480)
        swiftCalls = 0
        #expect(try vm.evaluate("work(20, 220)").asNumber == 4_800)
        #expect(swiftCalls < 20, "\(mode): \(swiftCalls) calls")
    }
}
