import CChamoisABI
import Chamois
import Testing

// `JSON.stringify` and the method `toJSON`: inherited (dates, classes, changed prototypes), own, from
// getters, and for functions, arrays, proxies, and wrapper objects. Many methods and getters change
// the object that the C writer is in the middle of. The expected string comes from Node.js.
private let jsonToJSONScript = #"""
    (function () {
    const out = [];
    const t = (name, f) => { let r; try { r = f(); } catch (e) { r = "throws " + e.name + ": " + e.message.split("\n")[0]; } out.push(name + " => " + String(r)); };
    t("date root", () => JSON.stringify(new Date(0)));
    t("date prop", () => JSON.stringify({ d: new Date(0), e: 1 }));
    t("date elem", () => JSON.stringify([new Date(0), new Date(NaN)]));
    t("date indent", () => JSON.stringify({ d: new Date(0), l: [new Date(1)] }, null, 2));
    class P { constructor(x) { this.x = x; } toJSON(k) { return { k, x: this.x }; } }
    class Q extends P {}
    t("class root", () => JSON.stringify(new P(1)));
    t("class prop", () => JSON.stringify({ a: new P(1), b: [new Q(2), new P(3)] }));
    t("class indent", () => JSON.stringify({ a: new P(1), b: [new Q(2), new P(3)] }, null, 1));
    t("getter class", () => JSON.stringify(new (class { get toJSON() { return () => "g"; } })));
    t("hidden own", () => { const o = { a: 1 }; Object.defineProperty(o, "toJSON", { value: () => "hidden", enumerable: false }); return JSON.stringify([o, { o }]); });
    t("own not callable", () => { const o = new P(4); o.toJSON = 5; return JSON.stringify([o, { o }]); });
    t("own undefined", () => { const o = new P(4); o.toJSON = undefined; return JSON.stringify([o, { o }]); });
    t("calls once with getter", () => { let n = 0; const r = JSON.stringify({ a: { toJSON() { return ++n; } }, get b() { return 1; } }); return r + " " + n; });
    t("calls once with bigint", () => { let n = 0; try { JSON.stringify({ a: { toJSON() { return ++n; } }, b: 1n }); } catch (e) { return e.name + n; } });
    t("calls once with boxed", () => { let n = 0; const r = JSON.stringify({ a: { toJSON() { return ++n; } }, b: new Number(3) }); return r + " " + n; });
    t("calls once with holes", () => { let n = 0; const a = []; a.length = 3; const r = JSON.stringify({ a: { toJSON() { return ++n; } }, a2: a }); return r + " " + n; });
    t("fn own", () => { const f = () => 1; f.toJSON = () => "f"; return JSON.stringify([f, { f }, f]) + JSON.stringify(f); });
    t("class static", () => { class S { static toJSON() { return "S"; } } return JSON.stringify({ S }); });
    t("native own", () => { const f = Math.max.bind(null); f.toJSON = () => "bound"; return JSON.stringify([f, { f }]); });
    t("typed own proto", () => { class U extends Uint8Array { toJSON() { return "U" + this.length; } } return JSON.stringify([new U(3), { u: new U(2) }]) + JSON.stringify(new U(1)); });
    t("array subclass", () => { class A extends Array { toJSON() { return "A" + this.length; } } return JSON.stringify([A.of(1, 2), { a: A.of(1) }]) + JSON.stringify(A.of(3)); });
    t("array own", () => { const a = [1, 2]; a.toJSON = () => "arr"; return JSON.stringify([a, { a }]) + JSON.stringify(a); });
    t("array buffer", () => JSON.stringify([new ArrayBuffer(8), new DataView(new ArrayBuffer(8)), new Uint8Array(2)]));
    t("map set", () => JSON.stringify([new Map([[1, 2]]), new Set([1]), new WeakMap(), Promise.resolve(1), /a/g, new Error("x")]));
    t("map patched", () => { Map.prototype.toJSON = function () { return [...this]; }; try { return JSON.stringify({ m: new Map([[1, 2]]) }); } finally { delete Map.prototype.toJSON; } });
    t("object proto", () => { Object.prototype.toJSON = function (k) { return "o" + k; }; try { return JSON.stringify({ a: 1 }) + JSON.stringify([1]) + JSON.stringify("s"); } finally { delete Object.prototype.toJSON; } });
    t("array proto", () => { Array.prototype.toJSON = function (k) { return "a" + k; }; try { return JSON.stringify({ a: [1], b: [[1]] }) + JSON.stringify([1]); } finally { delete Array.prototype.toJSON; } });
    t("function proto", () => { Function.prototype.toJSON = function (k) { return "f" + k; }; try { return JSON.stringify({ a() {} }) + JSON.stringify(() => 1) + JSON.stringify([Math.max]); } finally { delete Function.prototype.toJSON; } });
    t("date changed", () => { const old = Date.prototype.toJSON; Date.prototype.toJSON = function () { return "D" + this.getTime(); }; try { return JSON.stringify({ d: new Date(5) }); } finally { Date.prototype.toJSON = old; } });
    t("date iso changed", () => { const old = Date.prototype.toISOString; Date.prototype.toISOString = function () { return "I" + this.getTime(); }; try { return JSON.stringify({ d: new Date(5) }); } finally { Date.prototype.toISOString = old; } });
    t("date own iso", () => { const d = new Date(5); d.toISOString = () => "own"; return JSON.stringify([d]); });
    t("null proto", () => JSON.stringify(Object.assign(Object.create(null), { a: 1 })));
    t("proto chain toJSON", () => JSON.stringify([Object.create({ toJSON() { return "c"; } }), Object.create(Object.create({ toJSON: 1 }))]));
    t("proxy proto", () => JSON.stringify([Object.create(new Proxy({}, { get(t, k) { return k === "toJSON" ? () => "px" : undefined; } }))]));
    t("circular class", () => { const a = new P(1); a.x = a; return JSON.stringify(a); });
    t("returns self", () => { class R { constructor() { this.v = 1; } toJSON() { return this; } } return JSON.stringify([new R(), { r: new R() }]) + JSON.stringify(new R()); });
    t("returns undefined", () => { class R { toJSON() { } } return JSON.stringify([new R(), { r: new R(), z: 1 }]) + JSON.stringify(new R()); });
    t("throws", () => { class R { toJSON() { throw new RangeError("no"); } } return JSON.stringify([new R()]); });
    t("throws own", () => JSON.stringify({ toJSON() { throw new RangeError("own"); } }));
    t("adds while running", () => { class R { toJSON() { P.prototype.toJSON = () => "new"; return 1; } } const old = P.prototype.toJSON; try { return JSON.stringify([new P(1), new R(), new P(1)]); } finally { P.prototype.toJSON = old; } });
    t("removes while running", () => { class R { constructor(o) { this.o = o; } toJSON() { delete this.o.b; this.o.c = 5; this.o.d = 6; return 1; } } const o = { a: 0, b: 2, c: 3 }; o.a = new R(o); return JSON.stringify(o); });
    t("replacer", () => JSON.stringify({ d: new Date(0), p: new P(1) }, (k, v) => typeof v === "string" ? v + "!" : v));
    t("keys", () => JSON.stringify({ d: new Date(0), p: new P(1) }, ["d", "x", "k", "p"]));
    t("bigint proto", () => { BigInt.prototype.toJSON = function () { return "b" + this; }; try { return JSON.stringify({ a: 1n, b: [2n] }) + JSON.stringify(3n); } finally { delete BigInt.prototype.toJSON; } });
    t("string wrapper", () => JSON.stringify([new String("a"), new Boolean(false), Object(1n) === 1n]));
    t("arguments", () => (function () { return JSON.stringify(arguments); })(1, 2));
    t("symbol", () => JSON.stringify([Symbol("a"), { s: Symbol("b") }, Object(Symbol("c"))]));
    const junk = () => { let s = []; for (let i = 0; i < 20; i++) s.push({ i, s: "x" + i }); return s.length; };
    class M { constructor(f) { this.f = f; } toJSON(k) { junk(); return this.f(k); } }
    // The indented texts are long, so the test compares their hashes.
    const hash = (s) => { let h = 0; for (let i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) | 0; return s.length + ":" + h; };
    for (const sp of [undefined, 2, "--"]) {
      const t = (name, f) => { let r; try { r = f(); } catch (e) { r = "throws " + e.name; } r = String(r); out.push(name + " => " + (sp === undefined ? r : hash(r))); };
      t("truncate array", () => { const a = [1, new M(() => { a.length = 2; return "t"; }), 3, 4, { x: 1 }]; return JSON.stringify({ a, z: 1 }, null, sp); });
      t("grow array", () => { const a = [1, new M(() => { for (let i = 0; i < 300; i++) a.push(i); return "g"; }), 3]; return JSON.stringify(a, null, sp); });
      t("array to doubles", () => { const a = [new M(() => { for (let i = 0; i < 3; i++) a[i] = i + 0.5; return "d"; }), 3, { x: 1 }]; return JSON.stringify(a, null, sp); });
      t("array gets accessor", () => { const a = [new M(() => { Object.defineProperty(a, 1, { get() { junk(); return { got: 1 }; } }); return "ac"; }), 3, { x: 1 }]; return JSON.stringify(a, null, sp); });
      t("delete and reuse", () => { const o = { a: 0, b: 2, c: 3, d: { e: 1 } }; o.a = new M(() => { delete o.b; delete o.c; o.z = 5; o.c = "again"; o.d = [1]; return "r"; }); return JSON.stringify({ o, p: [o.d] }, null, sp); });
      t("inherited after delete", () => { const o = Object.create({ b: "inh" }); o.a = new M(() => { delete o.b; return 1; }); o.b = 2; return JSON.stringify(o, null, sp); });
      t("getter own", () => JSON.stringify({ a: 1, get b() { junk(); return { c: [this.a, new Date(5)] }; }, d: 4 }, null, sp));
      t("getter changes", () => { const o = { a: 1, get b() { delete o.c; o.e = 7; return "b"; }, c: 3, d: 4, e: 5 }; return JSON.stringify([o, o], null, sp); });
      t("getter undefined", () => JSON.stringify({ get b() { return undefined; }, get c() { return () => 1; }, get d() { return Symbol("x"); } }, null, sp));
      t("getter throws", () => JSON.stringify({ x: [{ get b() { throw new TypeError("gt"); } }] }, null, sp));
      t("nested stringify", () => { const inner = { q: [new M((k) => "in" + k)] }; const o = { a: { b: { c: new M((k) => JSON.stringify(inner) + JSON.stringify(inner, null, 1) + k) } }, d: { e: [1, { f: 2 }] } }; return JSON.stringify([o, o], null, sp); });
      t("nested parse", () => { const o = { a: { b: new M(() => JSON.parse('{"x":[1,{"y":2}]}')) }, d: { e: [1, { f: 2 }] } }; return JSON.stringify([o, o], null, sp); });
      t("many levels", () => { let v = new M((k) => k); for (let i = 0; i < 100; i++) v = i % 2 ? [v, i] : { ["k" + i]: v, i }; return JSON.stringify(v, null, sp).length; });
      t("returns kinds", () => JSON.stringify([1, "s", 1.5, true, null, undefined, () => 1, Symbol("a"), [1], { a: 1 }, new Date(3), new Number(4), new String("w"), new Boolean(false), new Uint8Array(2), new Map(), new Proxy([1, 2], {}), new Proxy({ a: 1 }, {}), new Proxy(function () { }, {})].map((v) => new M(() => v)), null, sp));
      t("prop kinds", () => { const o = {}; [1, "s", 1.5, true, null, undefined, () => 1, Symbol("a"), [1], { a: 1 }, new Date(3), new Number(4), new String("w"), new Boolean(false), new Uint8Array(2), new Map(), new Proxy([1, 2], {}), new Proxy({ a: 1 }, {}), new Proxy(function () { }, {})].forEach((v, i) => { o["d" + i] = v; o["m" + i] = new M(() => v); }); return JSON.stringify(o, null, sp); });
      t("proxy nested", () => JSON.stringify({ a: [new Proxy({ x: { y: [1, 2, { z: 3 }] } }, {})], b: new Proxy([1, [2, { c: 3 }]], {}) }, null, sp));
      t("circular", () => { const o = { a: [{}] }; o.a[0].b = o; return JSON.stringify(o, null, sp); });
      t("circular proxy", () => { const o = { a: [] }; o.a.push(new Proxy({ o }, {})); return JSON.stringify(o, null, sp); });
      t("circular boxed", () => { const n = new Number(1); n.x = n; return JSON.stringify([n, [n]], null, sp); });
      t("shared not circular", () => { const o = { q: 1 }; return JSON.stringify([o, { o, p: [o, o] }], null, sp); });
      t("long array", () => { const a = []; for (let i = 0; i < 40; i++) a.push({ d: new Date(i * 1e9), i, m: i % 3 ? null : new M((k) => i + k) }); const r = JSON.stringify(a, null, sp); let h = 0; for (let i = 0; i < r.length; i++) h = (h * 31 + r.charCodeAt(i)) | 0; return r.length + ":" + h; });
      t("match array", () => JSON.stringify({ m: "abc".match(/b(c)/), s: "a-b".split("-") }, null, sp));
      t("holes", () => JSON.stringify([[, 1], [1, , 3], new Array(3), (() => { const a = [1.5, 2.5]; a.length = 4; return a; })(), (() => { const a = [1.5]; a[3] = 2; return a; })()], null, sp));
      t("array with props", () => { const a = [1, [2]]; a.x = 5; a.y = { z: 1 }; return JSON.stringify({ a }, null, sp); });
      t("escaped keys", () => JSON.stringify({ 'a"b': new M((k) => k), "\n": new M((k) => k + "|"), "é😀": new M((k) => k), 5: new M((k) => typeof k + k), "": new M((k) => "e" + k) }, null, sp));
      t("bigint", () => JSON.stringify({ a: [1n] }, null, sp));
      t("undefined slots", () => JSON.stringify({ a: undefined, b: { c: undefined }, d: [undefined] }, null, sp));
      t("dictionary", () => { const o = {}; for (let i = 0; i < 40; i++) o["p" + i] = i; for (let i = 0; i < 20; i++) delete o["p" + i]; o.p30 = new M(() => { delete o.p35; o.n1 = "new"; o.p36 = "changed"; return "dict"; }); return JSON.stringify({ o, k: o }, null, sp); });
      t("class fields", () => { class A { #p = 1; a = 1; static s = 2; get g() { return 5; } m() { } } class B extends A { b = [new A()]; toJSON() { return { ...this, t: "B" }; } } return JSON.stringify([new A(), new B(), { n: new B() }], null, sp); });
    }
    t("proto patched in call", () => { const o = [new M(() => { Object.prototype.toJSON = function (k) { return "O" + k; }; return 1; }), { a: 1 }, [1]]; try { return JSON.stringify(o); } finally { delete Object.prototype.toJSON; } });
    t("class changed in call", () => { class K { constructor() { this.v = 1; } } const o = { a: new K(), b: new M(() => { K.prototype.toJSON = () => "K"; return 1; }), c: new K(), d: [new K()] }; return JSON.stringify(o); });
    t("setPrototypeOf", () => { const o = { a: 1 }; Object.setPrototypeOf(o, { toJSON() { return "sp" + this.a; } }); return JSON.stringify([o, { o }]); });
    t("many protos", () => { const l = []; for (let i = 0; i < 40; i++) { const p = i % 5 ? {} : { toJSON() { return "p" + i; } }; const o = Object.create(p); o.i = i; l.push(o); } return JSON.stringify([l, l]); });
    t("array in chain", () => JSON.stringify([Object.create([1]), Object.create(function f() { }), Object.create(new Date(0))]));
    t("map toJSON", () => { const m = new Map([[1, 2]]); m.toJSON = () => "own map"; return JSON.stringify([m]); });
    t("error", () => { class E extends Error { constructor(m) { super(m); this.code = 5; } toJSON() { return { message: this.message, code: this.code }; } } return JSON.stringify({ e: new E("bad"), f: new Error("x") }); });
    return out.join("\n");
    })()
    """#

private let jsonToJSONExpected = #"""
    date root => "1970-01-01T00:00:00.000Z"
    date prop => {"d":"1970-01-01T00:00:00.000Z","e":1}
    date elem => ["1970-01-01T00:00:00.000Z",null]
    date indent => {
      "d": "1970-01-01T00:00:00.000Z",
      "l": [
        "1970-01-01T00:00:00.001Z"
      ]
    }
    class root => {"k":"","x":1}
    class prop => {"a":{"k":"a","x":1},"b":[{"k":"0","x":2},{"k":"1","x":3}]}
    class indent => {
     "a": {
      "k": "a",
      "x": 1
     },
     "b": [
      {
       "k": "0",
       "x": 2
      },
      {
       "k": "1",
       "x": 3
      }
     ]
    }
    getter class => "g"
    hidden own => ["hidden",{"o":"hidden"}]
    own not callable => [{"x":4,"toJSON":5},{"o":{"x":4,"toJSON":5}}]
    own undefined => [{"x":4},{"o":{"x":4}}]
    calls once with getter => {"a":1,"b":1} 1
    calls once with bigint => TypeError1
    calls once with boxed => {"a":1,"b":3} 1
    calls once with holes => {"a":1,"a2":[null,null,null]} 1
    fn own => ["f",{"f":"f"},"f"]"f"
    class static => {"S":"S"}
    native own => ["bound",{"f":"bound"}]
    typed own proto => ["U3",{"u":"U2"}]"U1"
    array subclass => ["A2",{"a":"A1"}]"A1"
    array own => ["arr",{"a":"arr"}]"arr"
    array buffer => [{},{},{"0":0,"1":0}]
    map set => [{},{},{},{},{},{}]
    map patched => {"m":[[1,2]]}
    object proto => "o""o""s"
    array proto => {"a":"aa","b":"ab"}"a"
    function proto => {"a":"fa"}"f"["f0"]
    date changed => {"d":"D5"}
    date iso changed => {"d":"I5"}
    date own iso => ["own"]
    null proto => {"a":1}
    proto chain toJSON => ["c",{}]
    proxy proto => ["px"]
    circular class => throws RangeError: Maximum call stack size exceeded
    returns self => [{"v":1},{"r":{"v":1}}]{"v":1}
    returns undefined => [null,{"z":1}]undefined
    throws => throws RangeError: no
    throws own => throws RangeError: own
    adds while running => [{"k":"0","x":1},1,"new"]
    removes while running => {"a":1,"c":5}
    replacer => {"d":"1970-01-01T00:00:00.000Z!","p":{"k":"p!","x":1}}
    keys => {"d":"1970-01-01T00:00:00.000Z","p":{"x":1,"k":"p"}}
    bigint proto => {"a":"b1","b":["b2"]}"b3"
    string wrapper => ["a",false,false]
    arguments => {"0":1,"1":2}
    symbol => [null,{},{}]
    truncate array => {"a":[1,"t",null,null,null],"z":1}
    grow array => [1,"g",3]
    array to doubles => ["d",1.5,2.5]
    array gets accessor => ["ac",{"got":1},{"x":1}]
    delete and reuse => {"o":{"a":"r","c":"again","d":[1]},"p":[{"e":1}]}
    inherited after delete => {"a":1,"b":"inh"}
    getter own => {"a":1,"b":{"c":[1,"1970-01-01T00:00:00.005Z"]},"d":4}
    getter changes => [{"a":1,"b":"b","d":4,"e":7},{"a":1,"b":"b","d":4,"e":7}]
    getter undefined => {}
    getter throws => throws TypeError
    nested stringify => [{"a":{"b":{"c":"{\"q\":[\"in0\"]}{\n \"q\": [\n  \"in0\"\n ]\n}c"}},"d":{"e":[1,{"f":2}]}},{"a":{"b":{"c":"{\"q\":[\"in0\"]}{\n \"q\": [\n  \"in0\"\n ]\n}c"}},"d":{"e":[1,{"f":2}]}}]
    nested parse => [{"a":{"b":{"x":[1,{"y":2}]}},"d":{"e":[1,{"f":2}]}},{"a":{"b":{"x":[1,{"y":2}]}},"d":{"e":[1,{"f":2}]}}]
    many levels => 989
    returns kinds => [1,"s",1.5,true,null,null,null,null,[1],{"a":1},{},4,"w",false,{"0":0,"1":0},{},[1,2],{"a":1},null]
    prop kinds => {"d0":1,"m0":1,"d1":"s","m1":"s","d2":1.5,"m2":1.5,"d3":true,"m3":true,"d4":null,"m4":null,"d8":[1],"m8":[1],"d9":{"a":1},"m9":{"a":1},"d10":"1970-01-01T00:00:00.003Z","m10":{},"d11":4,"m11":4,"d12":"w","m12":"w","d13":false,"m13":false,"d14":{"0":0,"1":0},"m14":{"0":0,"1":0},"d15":{},"m15":{},"d16":[1,2],"m16":[1,2],"d17":{"a":1},"m17":{"a":1}}
    proxy nested => {"a":[{"x":{"y":[1,2,{"z":3}]}}],"b":[1,[2,{"c":3}]]}
    circular => throws TypeError
    circular proxy => throws TypeError
    circular boxed => [1,[1]]
    shared not circular => [{"q":1},{"o":{"q":1},"p":[{"q":1},{"q":1}]}]
    long array => 1961:-202589340
    match array => {"m":["bc","c"],"s":["a","b"]}
    holes => [[null,1],[1,null,3],[null,null,null],[1.5,2.5,null,null],[1.5,null,null,2]]
    array with props => {"a":[1,[2]]}
    escaped keys => {"5":"string5","a\"b":"a\"b","\n":"\n|","é😀":"é😀","":"e"}
    bigint => throws TypeError
    undefined slots => {"b":{},"d":[null]}
    dictionary => {"o":{"p20":20,"p21":21,"p22":22,"p23":23,"p24":24,"p25":25,"p26":26,"p27":27,"p28":28,"p29":29,"p30":"dict","p31":31,"p32":32,"p33":33,"p34":34,"p36":"changed","p37":37,"p38":38,"p39":39},"k":{"p20":20,"p21":21,"p22":22,"p23":23,"p24":24,"p25":25,"p26":26,"p27":27,"p28":28,"p29":29,"p30":"dict","p31":31,"p32":32,"p33":33,"p34":34,"p36":"changed","p37":37,"p38":38,"p39":39,"n1":"new"}}
    class fields => [{"a":1},{"a":1,"b":[{"a":1}],"t":"B"},{"n":{"a":1,"b":[{"a":1}],"t":"B"}}]
    truncate array => 71:-1233253666
    grow array => 19:157866795
    array to doubles => 23:2050237445
    array gets accessor => 52:-1218472302
    delete and reuse => 112:-1371581056
    inherited after delete => 26:-192137183
    getter own => 95:1490980128
    getter changes => 118:-1790208964
    getter undefined => 2:3938
    getter throws => 16:1262847163
    nested stringify => 398:-328808094
    nested parse => 432:-1910643740
    many levels => 5:48611095
    returns kinds => 211:1851010500
    prop kinds => 576:-67061447
    proxy nested => 216:1961153705
    circular => 16:1262847163
    circular proxy => 16:1262847163
    circular boxed => 22:-1343099320
    shared not circular => 142:505199287
    long array => 15:2130838296
    match array => 65:1074688821
    holes => 187:784838531
    array with props => 43:1437140310
    escaped keys => 80:420153110
    bigint => 16:1262847163
    undefined slots => 36:1399462089
    dictionary => 637:1510595975
    class fields => 219:145640056
    truncate array => 71:-586083586
    grow array => 19:-1966016117
    array to doubles => 23:1006309989
    array gets accessor => 52:-573940046
    delete and reuse => 112:-1310238528
    inherited after delete => 26:437244769
    getter own => 95:1808200160
    getter changes => 118:-237640132
    getter undefined => 2:3938
    getter throws => 16:1262847163
    nested stringify => 398:-668698206
    nested parse => 432:-2026576924
    many levels => 5:48611095
    returns kinds => 211:353752388
    prop kinds => 576:-1224653831
    proxy nested => 216:676794953
    circular => 16:1262847163
    circular proxy => 16:1262847163
    circular boxed => 22:-1288289944
    shared not circular => 142:-1338590697
    long array => 15:1871598183
    match array => 65:-728995211
    holes => 187:808301635
    array with props => 43:-423752202
    escaped keys => 80:214571190
    bigint => 16:1262847163
    undefined slots => 36:-191561111
    dictionary => 637:-1348803833
    class fields => 219:-1442721192
    proto patched in call => [1,"O1","O2"]
    class changed in call => {"a":{"v":1},"b":1,"c":"K","d":["K"]}
    setPrototypeOf => ["sp1",{"o":"sp1"}]
    many protos => [["p0",{"i":1},{"i":2},{"i":3},{"i":4},"p5",{"i":6},{"i":7},{"i":8},{"i":9},"p10",{"i":11},{"i":12},{"i":13},{"i":14},"p15",{"i":16},{"i":17},{"i":18},{"i":19},"p20",{"i":21},{"i":22},{"i":23},{"i":24},"p25",{"i":26},{"i":27},{"i":28},{"i":29},"p30",{"i":31},{"i":32},{"i":33},{"i":34},"p35",{"i":36},{"i":37},{"i":38},{"i":39}],["p0",{"i":1},{"i":2},{"i":3},{"i":4},"p5",{"i":6},{"i":7},{"i":8},{"i":9},"p10",{"i":11},{"i":12},{"i":13},{"i":14},"p15",{"i":16},{"i":17},{"i":18},{"i":19},"p20",{"i":21},{"i":22},{"i":23},{"i":24},"p25",{"i":26},{"i":27},{"i":28},{"i":29},"p30",{"i":31},{"i":32},{"i":33},{"i":34},"p35",{"i":36},{"i":37},{"i":38},{"i":39}]]
    array in chain => throws TypeError: this is not a Date object.
    map toJSON => ["own map"]
    error => {"e":{"message":"bad","code":5},"f":{}}
    """#

@Suite("JSON toJSON")
struct JSONToJSONTests {
    @Test("JSON.stringify with toJSON methods, getters, and changes during a call matches Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(jsonToJSONScript, moduleName: "jsontojson.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "jsontojson.js")
                    : try vm.loadModule(bytecode, sourceURL: "jsontojson.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), jsonToJSONExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
