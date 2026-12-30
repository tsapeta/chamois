import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
@testable @_spi(ChamoisInternal) import ChamoisNode
@_spi(ChamoisInternal) import ChamoisVM
import Testing

/// Values of all kinds with 30 sets of options for `util.inspect`. The result has the text for calls without options, and a
/// hash of the texts for the other sets.
private let inspectScript = #"""
    var inspect = util.inspect, custom = Symbol.for("nodejs.util.inspect.custom"), results = [];
    function show(name, f, options) {
        var text;
        try { text = inspect(f(), options); } catch (e) { text = "throws " + e; }
        results.push(name + "> " + text);
    }
    function fixed(error, stack) { return Object.defineProperty(error, "stack", { value: stack, writable: true, configurable: true }); }
    class Point { constructor(x, y) { this.x = x; this.y = y; } get sum() { return this.x + this.y; } static origin = 1; }
    class Point3 extends Point { #secret = 5; constructor() { super(1, 2); this.z = 3; } method() {} }
    class Named { get [Symbol.toStringTag]() { return "Tag"; } }
    class List extends Array {}
    class Dict extends Map {}
    class Bag extends Set {}
    class Later extends Promise {}
    class Problem extends Error { constructor(m) { super(m); this.code = "E_PROBLEM"; } }
    class ValidationError extends TypeError { constructor(m) { super(m); this.name = "ValidationError"; } }
    class Bytes extends Uint8Array {}
    class Rx extends RegExp {}
    class Day extends Date {}
    class Text2 extends String {}
    function Old(a) { this.a = a; }
    Old.prototype.b = 2;
    var sym = Symbol("desc");
    function circular() { var a = { name: "a" }; a.self = a; a.list = [a, { a: a }]; return a; }
    function circular2() { var a = {}, b = { a: a }; a.b = b; a.c = { b: b }; return [a, b]; }
    function deep(n) { var o = { end: n }; for (var i = 0; i < n; i++) o = { ["l" + i]: o, i: i }; return o; }
    function getters() { return { get a() { return 1; }, set a(v) {}, get b() { return { c: [1, 2] }; }, set c(v) {}, get d() { throw fixed(new RangeError("in d"), "RangeError: in d\n    at x (y.js:1:1)"); }, get e() { return "text"; } }; }
    var longWords = "lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore et dolore magna aliqua".split(" ");
    function nullProto(props) { return Object.assign(Object.create(null), props); }
    function args() { return arguments; }
    function sloppy(a, b) { return a + b; }
    sloppy.extra = 1;
    var cases = {
        primitives: () => [1, -0, 0, 1.5, 1e21, 1e-7, NaN, Infinity, "a", "", true, false, null, undefined, 10n, -5n, sym, Symbol(), Symbol("")],
        topString: () => "it's",
        topString2: () => 'it\'s "quoted"',
        topString3: () => "it's \"quoted\" and `ticked`",
        topString4: () => "it's \"${x}\"",
        controls: () => "a\nb\tc\\d\u0000\u001b\u007f\u0085\ud800x\udc00\u{1F600}é",
        symbolKeys: () => ({ [sym]: 1, [Symbol("a b")]: 2, [Symbol()]: 3, [Symbol("it's")]: 4 }),
        keys: () => ({ a: 1, "b-c": 2, "1": 3, $d: 4, _e: 5, "é": 6, "": 7, "it's": 8, "new\nline": 9, class: 10, a1: 11, "1a": 12 }),
        protoKey: () => ({ ["__proto__"]: 1, a: 2 }),
        empty: () => [{}, [], new Map(), new Set(), "", nullProto({}), new Point(), function () {}, () => {}, class {}, args()],
        nested: () => ({ a: { b: { c: { d: 1 } } }, e: [[[[1]]]], f: { g: {} , h: { i: [] } } }),
        deep: () => deep(6),
        circular: circular, circular2: circular2,
        circularMap: () => { var m = new Map(); m.set("m", m); m.set(m, { m: m }); return m; },
        circularSet: () => { var s = new Set([1]); s.add(s).add([s]); return s; },
        shared: () => { var o = { x: 1 }; return [o, o, { o: o }]; },
        classes: () => [Point, Point3, class {}, class extends Point {}, class A extends null {}, Named, List, Problem],
        instances: () => [new Point(1, 2), new Point3(), new Named(), new Old(3), new (class {})(), new (class extends Point {})(1, 2)],
        functions: () => [sloppy, function () {}, () => 1, async () => {}, async function af() {}, function* gen() {}, async function* agen() {}, Math.max, Object.assign(function f() {}, { a: 1, b: { c: 2 } }), (function () {}).bind(null), sloppy.bind(null)],
        methods: () => ({ m() {}, get g() { return 1; }, async am() {}, *gm() {}, arrow: () => 1, fn: function () {}, cls: class {}, "a b"() {} }),
        functionNoProto: () => { var f = function f() {}; Object.setPrototypeOf(f, null); return f; },
        functionName: () => { var f = function () {}; Object.defineProperty(f, "name", { value: 5 }); return [f, Object.defineProperty(function () {}, "name", { value: "" }), Object.defineProperty(function x() {}, "name", { value: sym })]; },
        generatorObject: () => [(function* () {})(), (async function* () {})(), [][Symbol.iterator](), "a"[Symbol.iterator](), "a".matchAll(/a/g)],
        boxed: () => [new Number(1), new Number(-0), new String("abc"), new Boolean(false), Object(sym), Object(10n), Object.assign(new Number(5), { a: 1 }), Object.assign(new String("xy"), { a: 1 }), new Text2("t")],
        dates: () => [new Date(0), new Date(NaN), new Date(-1), new Date(8.64e15), new Date(-62198755200000), new Date(253402300800000), new Date(1e12 + 123), Object.assign(new Date(5), { a: 1 }), new Day(0)],
        regexps: () => [/a/, /a\/b/gi, new RegExp("/"), new RegExp(""), Object.assign(/x/, { a: 1 }), new Rx("y", "g"), /[\n]/],
        errors: () => [fixed(new Error("one"), "Error: one\n    at a (x.js:1:2)\n    at b (y.js:3:4)"), fixed(new TypeError("two"), "TypeError: two\n    at a (x.js:1:2)")],
        errorNoFrames: () => [fixed(new Error("one"), "Error: one"), fixed(new Error(""), "Error"), fixed(new Error("x"), ""), fixed(new Error("x"), undefined), fixed(new Error("x"), 5), fixed(new RangeError("x"), true)],
        errorProps: () => Object.assign(fixed(new Error("one"), "Error: one\n    at a (x.js:1:2)"), { code: "E1", info: { a: [1] } }),
        errorSub: () => [fixed(new Problem("p"), "Error: p\n    at a (x.js:1:2)"), fixed(new ValidationError("v"), "TypeError: v\n    at a (x.js:1:2)"), fixed(new ValidationError("v"), "ValidationError: v\n    at a (x.js:1:2)")],
        errorName: () => { var e = fixed(new Error("m"), "Error: m\n    at a (x.js:1:2)"); e.name = "Custom"; return e; },
        errorMessage: () => { var e = fixed(new Error("m"), "Error: m\n    at a (x.js:1:2)"); e.message = "changed"; return e; },
        errorOwnMessage: () => Object.assign(fixed(new Error("m"), "Error: m\n    at a (x.js:1:2)"), { message: "m", name: "Error" }),
        errorCause: () => fixed(new Error("outer", { cause: fixed(new TypeError("inner"), "TypeError: inner\n    at c (z.js:1:1)\n    at a (x.js:1:2)\n    at b (y.js:3:4)\n    at d (y.js:3:4)\n    at e (y.js:5:4)") }), "Error: outer\n    at f (z.js:9:1)\n    at a (x.js:1:2)\n    at b (y.js:3:4)\n    at d (y.js:3:4)\n    at e (y.js:5:4)"),
        errorCauseValue: () => [fixed(new Error("o", { cause: { a: 1 } }), "Error: o\n    at f (z.js:9:1)"), fixed(new Error("o", { cause: undefined }), "Error: o\n    at f (z.js:9:1)"), fixed(new Error("o", { cause: "text" }), "Error: o")],
        aggregate: () => fixed(new AggregateError([fixed(new Error("a"), "Error: a\n    at x (y.js:1:1)"), 5], "many"), "AggregateError: many\n    at f (z.js:9:1)"),
        errorNested: () => ({ e: fixed(new Error("one\ntwo"), "Error: one\ntwo\n    at a (x.js:1:2)"), list: [[fixed(new Error("in"), "Error: in\n    at a (x.js:1:2)")]] }),
        errorDeep: () => ({ a: { b: { c: fixed(new Error("in"), "Error: in\n    at a (x.js:1:2)"), d: Object.assign(fixed(new Error("in"), "Error: in\n    at a (x.js:1:2)"), { p: { q: 1 } }) } } }),
        errorNoProto: () => { var e = fixed(new Error("np"), "Error: np\n    at a (x.js:1:2)"); Object.setPrototypeOf(e, null); return e; },
        errorNull: () => { var e = fixed(new Error("np"), "Error: np\n    at a (x.js:1:2)"); Object.defineProperty(e, "constructor", { value: null }); return e; },
        errorPlain: () => { var o = Object.create(Error.prototype); o.x = 1; return [o, Object.create(TypeError.prototype)]; },
        errorAtInMessage: () => fixed(new Error("bad\n    at the start"), "Error: bad\n    at the start\n    at a (x.js:1:2)"),
        errorRecursion: () => fixed(new Error("r"), "Error: r\n" + "    at f (x.js:1:2)\n".repeat(12) + "    at g (x.js:9:9)"),
        errorRecursion2: () => fixed(new Error("r"), "Error: r\n" + "    at f (x.js:1:2)\n    at h (x.js:4:4)\n".repeat(9) + "    at g (x.js:9:9)"),
        errorRecursion3: () => fixed(new Error("r"), "Error: r\n    at s (q.js:1:1)\n" + "    at f (x.js:1:2)\n    at h (x.js:4:4)\n    at f (x.js:1:2)\n    at k (x.js:4:4)\n".repeat(4) + "    at g (x.js:9:9)"),
        errorStackGetter: () => { var e = new Error("sg"); Object.defineProperty(e, "stack", { get() { throw 1; } }); return e; },
        errorThrowingMessage: () => { var e = fixed(new Error("tm"), "Error: tm\n    at a (x.js:1:2)"); Object.defineProperty(e, "message", { get() { throw 1; } }); return e; },
        promises: () => [Promise.resolve(4), Promise.resolve({ a: { b: 1 } }), new Promise(() => {}), Object.assign(Promise.resolve("x"), { a: 1 }), Later.resolve(1)],
        maps: () => [new Map([[1, { a: 2 }], ["k", [1]]]), new Map([[{ a: { b: { c: 1 } } }, new Map([[1, 2]])]]), Object.assign(new Map([[1, 2]]), { extra: 1 }), new Dict([[1, 2]])],
        sets: () => [new Set([1, "b", { c: 1 }]), new Set([new Set([new Set([new Set([1])])])]), Object.assign(new Set([1]), { extra: 1 }), new Bag([1])],
        weak: () => [new WeakMap(), new WeakSet(), new WeakRef({ a: 1 })],
        iterators: () => [new Map([[1, 2]]).entries(), new Map([[1, 2]]).keys(), new Map([[1, 2]]).values(), new Set([1, 2]).values(), new Set([1, 2]).entries(), new Map([[1, { a: { b: 1 } }]])[Symbol.iterator]()],
        iteratorsMoved: () => { var i = new Map([[1, 2], [3, 4], [5, 6]]).entries(), s = new Set([1, 2, 3]).values(); i.next(); s.next(); s.next(); var e = new Set([1]).values(); e.next(); e.next(); return [i, s, e]; },
        arrays: () => [[1, , 3], [, ,], new Array(5), Object.assign([1, 2], { a: 1, "-1": 2 }), [undefined, null], new List(1, 2, 3), [[]], [[], []]],
        sparse: () => { var a = [1]; a[5] = 2; a[1000] = 3; a.x = 1; return a; },
        longNumbers: () => Array.from({ length: 120 }, (_, i) => i * 7),
        longNumbers2: () => Array.from({ length: 101 }, (_, i) => i),
        decimals: () => Array.from({ length: 30 }, (_, i) => i / 8 - 1),
        longStrings: () => longWords,
        shortStrings: () => Array.from({ length: 27 }, (_, i) => String.fromCharCode(97 + i % 26).repeat(i % 5 + 1)),
        mixed: () => [1, "a", 2, "bcd", 3, null, undefined, true, 1.25, 10n],
        bigints: () => [1n, 22n, 333n, 4444n, 55555n, 6n, 7n, 8n],
        six: () => [1, 2, 3, 4, 5, 6], seven: () => [1, 2, 3, 4, 5, 6, 7],
        objectsInArray: () => Array.from({ length: 8 }, (_, i) => ({ id: i, name: "n" + i })),
        arraysInArray: () => Array.from({ length: 9 }, (_, i) => [i, i * i]),
        wide: () => ["中文字", "日本", "한국어", "ab", "e\u0301", "😀", "a", "b"],
        longObject: () => ({ first: "a value that is not short", second: "another value that is long", third: { inner: "more text in here", list: [1, 2, 3] } }),
        longLine: () => ({ a: "x".repeat(70), b: 1 }), longLine2: () => ({ a: "x".repeat(75), b: 1 }), width72: () => ({ a: "x".repeat(30), b: "y".repeat(28) }), width76: () => ({ a: "x".repeat(30), b: "y".repeat(31) }),
        manyKeys: () => { var o = {}; for (var i = 0; i < 40; i++) o["key" + i] = i; return o; },
        multiline: () => ({ text: "first line\nsecond line\nthird", other: ["a\nb"] }),
        multilineLong: () => ({ text: "the first line of the text is long\nthe second line of the text is long too\n\nend\n", nested: { t: "the first line of the text is long\nthe second line of the text is long too" } }),
        veryLongString: () => "a".repeat(10010),
        typed: () => [new Uint8Array([1, 2, 3]), new Float64Array([1.5, -0, NaN]), new BigInt64Array([1n, -2n]), new Uint8ClampedArray(2), new Int16Array(0), new Bytes(2), new Float32Array([0.1])],
        typedLong: () => new Uint8Array(200).map((_, i) => i),
        typedProps: () => Object.assign(new Uint8Array(2), { a: 1 }),
        buffers: () => [new ArrayBuffer(4), new Uint8Array([1, 2, 255]).buffer, new DataView(new ArrayBuffer(2)), new ArrayBuffer(0), Object.assign(new ArrayBuffer(1), { a: 1 }), new SharedArrayBuffer(2)],
        bufferLong: () => new ArrayBuffer(60), bufferVeryLong: () => new ArrayBuffer(130),
        getters: getters,
        nullProto: () => [nullProto({ a: 1 }), nullProto({ a: nullProto({}) }), Object.setPrototypeOf([1, 2], null), Object.setPrototypeOf(new Map([[1, 2]]), null), Object.setPrototypeOf(new Set([1]), null), Object.setPrototypeOf(new Date(0), null), Object.setPrototypeOf(/a/g, null), Object.setPrototypeOf(Promise.resolve(1), null), Object.setPrototypeOf(new Uint8Array(2), null), Object.setPrototypeOf(class Foo {}, null), Object.setPrototypeOf(new Number(3), null)],
        objectProtos: () => [Object.create({}), Object.create({ a: 1 }), Object.create(Object.create(null)), Object.create(new Point(1, 2)), Object.create(Point.prototype), Object.prototype, Point.prototype, Point3.prototype, Array.prototype, Map.prototype, Function.prototype, Error.prototype, Old.prototype],
        tags: () => [{ [Symbol.toStringTag]: "Own" }, Object.create({ [Symbol.toStringTag]: "Far" }), new Named(), nullProto({ [Symbol.toStringTag]: "N" }), Object.create({ [Symbol.toStringTag]: "Object" }), { [Symbol.toStringTag]: "" }, { get [Symbol.toStringTag]() { throw 1; } }, Object.create({ [Symbol.toStringTag]: "A.B" }), Object.assign(new (class Foo { get [Symbol.toStringTag]() { return "Foo"; } })(), { a: 1 })],
        builtins: () => [Math, JSON, Reflect, Object, Map, Symbol, Promise, Array, Symbol.iterator],
        constructorProp: () => [{ constructor: 1 }, { constructor: "text" }, { constructor: { name: "Fake" } }, { constructor: function Fake() {} }, { constructor: Point }, Object.create({ constructor: Point }), Object.assign(new Point(1, 2), { constructor: null })],
        proxies: () => [new Proxy({ a: 1 }, {}), new Proxy([1, 2], {}), new Proxy(function f() {}, {}), new Proxy(new Proxy({ b: 1 }, {}), {}), new Proxy(new Map([[1, 2]]), {}), new Proxy(class A {}, { get() { throw 1; } })],
        proxyTraps: () => new Proxy({ a: { b: 1 } }, { get() { throw new Error("trap"); }, ownKeys() { throw new Error("trap"); }, getOwnPropertyDescriptor() { throw new Error("trap"); }, getPrototypeOf() { throw new Error("trap"); } }),
        revoked: () => { var r = Proxy.revocable({}, {}); r.revoke(); return [r.proxy, new Proxy({ a: 1 }, {})]; },
        revokedInside: () => { var r = Proxy.revocable({}, {}); var p = new Proxy(r.proxy, {}); r.revoke(); return p; },
        argumentsObject: () => [args(1, "b", { c: 1 }), args()],
        hidden: () => Object.defineProperty({ a: 1 }, "hidden", { value: 2 }),
        hiddenSymbol: () => Object.defineProperty({ a: 1 }, sym, { value: 2 }),
        customText: () => ({ [custom]() { return "custom text"; } }),
        customValue: () => [{ [custom]() { return { replaced: true }; } }, { [custom]() { return 5; } }, { [custom]() { return null; } }],
        customThis: () => ({ a: 1, [custom]() { return this; } }),
        customArgs: () => ({ [custom](depth, options, inspect2) { return depth + " " + Object.keys(options).join() + " " + (inspect2 === inspect) + " " + options.stylize("s", "string") + " " + inspect2({ a: 1 }, options); } }),
        customNested: () => ({ in: { [custom](depth) { return "line 1\nline 2 at " + depth; } }, list: [{ [custom](depth) { return "d" + depth; } }] }),
        customClass: () => { class Money { constructor(v) { this.v = v; } [custom](depth, options) { return options.stylize("Money<" + this.v + ">", "special"); } } return [new Money(5), Money, Money.prototype, { m: new Money(1) }, new Proxy(new Money(7), {})]; },
        customThrows: () => ({ [custom]() { throw new Error("in custom"); } }),
        customNotFunction: () => ({ [custom]: 5 }),
        customOptions: () => ({ [custom](depth, options) { return JSON.stringify({ d: depth, s: options.showHidden, c: options.compact, b: options.breakLength, x: options.extra }); } }),
        globalNames: () => ({ undefined: undefined, null: null, NaN: NaN }),
        fieldOrder: () => ({ b: 1, a: 2, 10: 3, 2: 4, [sym]: 5, c: 6 }),
        bigNumbers: () => [123456789, 1234.5678, -1234567, 1234567n, 0.123456789, 1e21, 999, 1000, -1000.5],
        hiddenProto: () => new Point3(),
    };
    var optionSets = {
        "": undefined,
        hidden: { showHidden: true },
        depth0: { depth: 0 }, depthNull: { depth: null }, depth1: { depth: 1 }, depth5: { depth: 5 }, depthInfinity: { depth: Infinity }, depthUndefined: { depth: undefined }, depthNegative: { depth: -1 },
        colors: { colors: true },
        compactTrue: { compact: true }, compactFalse: { compact: false }, compact1: { compact: 1 }, compact10: { compact: 10, breakLength: 40 },
        break20: { breakLength: 20 }, breakInfinity: { breakLength: Infinity }, break120: { breakLength: 120 }, compactTrue30: { compact: true, breakLength: 30 },
        sorted: { sorted: true }, sortedFunction: { sorted: (a, b) => a < b ? 1 : -1 },
        getters: { getters: true }, gettersGet: { getters: "get" }, gettersSet: { getters: "set" },
        array3: { maxArrayLength: 3, maxStringLength: 5 }, array0: { maxArrayLength: 0, maxStringLength: 0 }, arrayNull: { maxArrayLength: null, maxStringLength: null },
        noCustom: { customInspect: false }, proxy: { showProxy: true }, separator: { numericSeparator: true }, extra: { extra: 5, showHidden: false },
        hiddenProxyDeep: { showHidden: true, showProxy: true, depth: 4 },
    };
    // The order of the properties of V8 is different for these, and Node.js has other colors for parts of patterns.
    var skipped = { hidden: /^(classes|error|aggregate|objectProtos|builtins)/, colors: /^(regexps|nullProto)/ };
    skipped.hiddenProxyDeep = skipped.hidden;
    function hash(text) { for (var h = 2166136261, i = 0; i < text.length; i++) h = Math.imul(h ^ text.charCodeAt(i), 16777619); return h >>> 0; }
    function runCases(option) {
        results = [];
        for (var name in cases) if (name !== "veryLongString" && !(skipped[option] && skipped[option].test(name))) show(name, cases[name], optionSets[option]);
        return option ? option + " " + results.length + " " + hash(results.join("\n")) : results.join("\n");
    }
    Object.keys(optionSets).map(runCases).join("\n");

    """#

/// The output of Node.js 26 for `inspectScript`.
private let inspectExpected = #"""
    primitives> [
      1,            -0,
      0,            1.5,
      1e+21,        1e-7,
      NaN,          Infinity,
      'a',          '',
      true,         false,
      null,         undefined,
      10n,          -5n,
      Symbol(desc), Symbol(),
      Symbol()
    ]
    topString> "it's"
    topString2> `it's "quoted"`
    topString3> 'it\'s "quoted" and `ticked`'
    topString4> 'it\'s "${x}"'
    controls> 'a\nb\tc\\d\x00\x1B\x7F\x85\ud800x\udc00😀é'
    symbolKeys> { Symbol(desc): 1, Symbol(a b): 2, Symbol(): 3, Symbol(it\'s): 4 }
    keys> {
      '1': 3,
      a: 1,
      'b-c': 2,
      '$d': 4,
      _e: 5,
      'é': 6,
      '': 7,
      "it's": 8,
      'new\nline': 9,
      class: 10,
      a1: 11,
      '1a': 12
    }
    protoKey> { ['__proto__']: 1, a: 2 }
    empty> [
      {},
      [],
      Map(0) {},
      Set(0) {},
      '',
      [Object: null prototype] {},
      Point { x: undefined, y: undefined },
      [Function (anonymous)],
      [Function (anonymous)],
      [class (anonymous)],
      [Arguments] {}
    ]
    nested> {
      a: { b: { c: [Object] } },
      e: [ [ [Array] ] ],
      f: { g: {}, h: { i: [] } }
    }
    deep> { l5: { l4: { l3: [Object], i: 3 }, i: 4 }, i: 5 }
    circular> <ref *1> {
      name: 'a',
      self: [Circular *1],
      list: [ [Circular *1], { a: [Circular *1] } ]
    }
    circular2> [
      <ref *1> { b: { a: [Circular *1] }, c: { b: [Object] } },
      <ref *2> { a: <ref *1> { b: [Circular *2], c: [Object] } }
    ]
    circularMap> <ref *1> Map(2) {
      'm' => [Circular *1],
      [Circular *1] => { m: [Circular *1] }
    }
    circularSet> <ref *1> Set(3) { 1, [Circular *1], [ [Circular *1] ] }
    shared> [ { x: 1 }, { x: 1 }, { o: { x: 1 } } ]
    classes> [
      [class Point] { origin: 1 },
      [class Point3 extends Point],
      [class (anonymous)],
      [class (anonymous) extends Point],
      [class A],
      [class Named],
      [class List extends Array],
      [class Problem extends Error]
    ]
    instances> [
      Point { x: 1, y: 2 },
      Point3 { x: 1, y: 2, z: 3 },
      Named [Tag] {},
      Old { a: 3 },
      {},
      Point { x: 1, y: 2 }
    ]
    functions> [
      [Function: sloppy] { extra: 1 },
      [Function (anonymous)],
      [Function (anonymous)],
      [AsyncFunction (anonymous)],
      [AsyncFunction: af],
      [GeneratorFunction: gen],
      [AsyncGeneratorFunction: agen],
      [Function: max],
      [Function: f] { a: 1, b: { c: 2 } },
      [Function: bound ],
      [Function: bound sloppy]
    ]
    methods> {
      m: [Function: m],
      g: [Getter],
      am: [AsyncFunction: am],
      gm: [GeneratorFunction: gm],
      arrow: [Function: arrow],
      fn: [Function: fn],
      cls: [class cls],
      'a b': [Function: a b]
    }
    functionNoProto> [Function (null prototype): f]
    functionName> [ [Function: 5], [Function (anonymous)], [Function: Symbol(desc)] ]
    generatorObject> [
      Object [Generator] {},
      Object [AsyncGenerator] {},
      Object [Array Iterator] {},
      Object [String Iterator] {},
      Object [RegExp String Iterator] {}
    ]
    boxed> [
      [Number: 1],
      [Number: -0],
      [String: 'abc'],
      [Boolean: false],
      [Symbol: Symbol(desc)],
      [BigInt: 10n],
      [Number: 5] { a: 1 },
      [String: 'xy'] { a: 1 },
      [String (Text2): 't']
    ]
    dates> [
      1970-01-01T00:00:00.000Z,
      Invalid Date,
      1969-12-31T23:59:59.999Z,
      +275760-09-13T00:00:00.000Z,
      -000001-01-01T00:00:00.000Z,
      +010000-01-01T00:00:00.000Z,
      2001-09-09T01:46:40.123Z,
      1970-01-01T00:00:00.005Z { a: 1 },
      Day 1970-01-01T00:00:00.000Z
    ]
    regexps> [ /a/, /a\/b/gi, /\//, /(?:)/, /x/ { a: 1 }, Rx /y/g, /[\n]/ ]
    errors> [
      Error: one
          at a (x.js:1:2)
          at b (y.js:3:4),
      TypeError: two
          at a (x.js:1:2)
    ]
    errorNoFrames> [
      [Error: one],
      [Error],
      [Error: x],
      [Error: x],
      [Error: x
          5],
      [RangeError: x
          true]
    ]
    errorProps> Error: one
        at a (x.js:1:2) {
      code: 'E1',
      info: { a: [ 1 ] }
    }
    errorSub> [
      Problem [Error]: p
          at a (x.js:1:2) {
        code: 'E_PROBLEM'
      },
      TypeError: v
          at a (x.js:1:2) {
        name: 'ValidationError'
      },
      ValidationError: v
          at a (x.js:1:2)
    ]
    errorName> Error: m
        at a (x.js:1:2) {
      name: 'Custom'
    }
    errorMessage> Error: m
        at a (x.js:1:2)
    errorOwnMessage> Error: m
        at a (x.js:1:2)
    errorCause> Error: outer
        at f (z.js:9:1)
        at a (x.js:1:2)
        ... 2 lines matching cause stack trace ...
        at e (y.js:5:4) {
      [cause]: TypeError: inner
          at c (z.js:1:1)
          at a (x.js:1:2)
          at b (y.js:3:4)
          at d (y.js:3:4)
          at e (y.js:5:4)
    }
    errorCauseValue> [
      Error: o
          at f (z.js:9:1) {
        [cause]: { a: 1 }
      },
      Error: o
          at f (z.js:9:1) {
        [cause]: undefined
      },
      [Error: o] { [cause]: 'text' }
    ]
    aggregate> AggregateError: many
        at f (z.js:9:1) {
      [errors]: [
        Error: a
            at x (y.js:1:1),
        5
      ]
    }
    errorNested> {
      e: Error: one
      two
          at a (x.js:1:2),
      list: [
        [
          Error: in
              at a (x.js:1:2)
        ]
      ]
    }
    errorDeep> {
      a: {
        b: {
          c: Error: in
              at a (x.js:1:2),
          d: [Error]
        }
      }
    }
    errorNoProto> [Error: null prototype]: np
        at a (x.js:1:2)
    errorNull> Error: np
        at a (x.js:1:2)
    errorPlain> [ [Error] { x: 1 }, [TypeError] ]
    errorAtInMessage> Error: bad
        at the start
        at a (x.js:1:2)
    errorRecursion> Error: r
        at f (x.js:1:2)
        ... collapsed 11 duplicate lines matching above 1 lines 11 times...
        at g (x.js:9:9)
    errorRecursion2> Error: r
        at f (x.js:1:2)
        at h (x.js:4:4)
        ... collapsed 16 duplicate lines matching above 2 lines 8 times...
        at g (x.js:9:9)
    errorRecursion3> Error: r
        at s (q.js:1:1)
        at f (x.js:1:2)
        at h (x.js:4:4)
        at f (x.js:1:2)
        at k (x.js:4:4)
        ... collapsed 12 duplicate lines matching above 4 lines 3 times...
        at g (x.js:9:9)
    errorStackGetter> [Error: sg]
    errorThrowingMessage> Error: tm
        at a (x.js:1:2)
    promises> [
      Promise { 4 },
      Promise { { a: [Object] } },
      Promise { <pending> },
      Promise { 'x', a: 1 },
      Later [Promise] { 1 }
    ]
    maps> [
      Map(2) { 1 => { a: 2 }, 'k' => [ 1 ] },
      Map(1) { { a: [Object] } => Map(1) { 1 => 2 } },
      Map(1) { 1 => 2, extra: 1 },
      Dict(1) [Map] { 1 => 2 }
    ]
    sets> [
      Set(3) { 1, 'b', { c: 1 } },
      Set(1) { Set(1) { [Set] } },
      Set(1) { 1, extra: 1 },
      Bag(1) [Set] { 1 }
    ]
    weak> [
      WeakMap { <items unknown> },
      WeakSet { <items unknown> },
      WeakRef {}
    ]
    iterators> [
      [Map Entries] { [ 1, 2 ] },
      [Map Iterator] { 1 },
      [Map Iterator] { 2 },
      [Set Iterator] { 1, 2 },
      [Set Entries] { [ 1, 1 ], [ 2, 2 ] },
      [Map Entries] { [ 1, { a: [Object] } ] }
    ]
    iteratorsMoved> [
      [Map Entries] { [ 3, 4 ], [ 5, 6 ] },
      [Set Iterator] { 3 },
      [Set Iterator] {  }
    ]
    arrays> [
      [ 1, <1 empty item>, 3 ],
      [ <2 empty items> ],
      [ <5 empty items> ],
      [ 1, 2, a: 1, '-1': 2 ],
      [ undefined, null ],
      List(3) [ 1, 2, 3 ],
      [ [] ],
      [ [], [] ]
    ]
    sparse> [ 1, <4 empty items>, 2, <994 empty items>, 3, x: 1 ]
    longNumbers> [
        0,   7,  14,  21,  28,  35,  42,  49,  56,  63,  70,  77,
       84,  91,  98, 105, 112, 119, 126, 133, 140, 147, 154, 161,
      168, 175, 182, 189, 196, 203, 210, 217, 224, 231, 238, 245,
      252, 259, 266, 273, 280, 287, 294, 301, 308, 315, 322, 329,
      336, 343, 350, 357, 364, 371, 378, 385, 392, 399, 406, 413,
      420, 427, 434, 441, 448, 455, 462, 469, 476, 483, 490, 497,
      504, 511, 518, 525, 532, 539, 546, 553, 560, 567, 574, 581,
      588, 595, 602, 609, 616, 623, 630, 637, 644, 651, 658, 665,
      672, 679, 686, 693,
      ... 20 more items
    ]
    longNumbers2> [
       0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11,
      12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23,
      24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35,
      36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
      48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59,
      60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71,
      72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83,
      84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95,
      96, 97, 98, 99,
      ... 1 more item
    ]
    decimals> [
          -1, -0.875,  -0.75, -0.625,  -0.5,
      -0.375,  -0.25, -0.125,      0, 0.125,
        0.25,  0.375,    0.5,  0.625,  0.75,
       0.875,      1,  1.125,   1.25, 1.375,
         1.5,  1.625,   1.75,  1.875,     2,
       2.125,   2.25,  2.375,    2.5, 2.625
    ]
    longStrings> [
      'lorem',      'ipsum',
      'dolor',      'sit',
      'amet',       'consectetur',
      'adipiscing', 'elit',
      'sed',        'do',
      'eiusmod',    'tempor',
      'incididunt', 'ut',
      'labore',     'et',
      'dolore',     'magna',
      'aliqua'
    ]
    shortStrings> [
      'a',     'bb',    'ccc',   'dddd',
      'eeeee', 'f',     'gg',    'hhh',
      'iiii',  'jjjjj', 'k',     'll',
      'mmm',   'nnnn',  'ooooo', 'p',
      'qq',    'rrr',   'ssss',  'ttttt',
      'u',     'vv',    'www',   'xxxx',
      'yyyyy', 'z',     'aa'
    ]
    mixed> [ 1, 'a', 2, 'bcd', 3, null, undefined, true, 1.25, 10n ]
    bigints> [
          1n,   22n,
        333n, 4444n,
      55555n,    6n,
          7n,    8n
    ]
    six> [ 1, 2, 3, 4, 5, 6 ]
    seven> [
      1, 2, 3, 4,
      5, 6, 7
    ]
    objectsInArray> [
      { id: 0, name: 'n0' },
      { id: 1, name: 'n1' },
      { id: 2, name: 'n2' },
      { id: 3, name: 'n3' },
      { id: 4, name: 'n4' },
      { id: 5, name: 'n5' },
      { id: 6, name: 'n6' },
      { id: 7, name: 'n7' }
    ]
    arraysInArray> [
      [ 0, 0 ],  [ 1, 1 ],
      [ 2, 4 ],  [ 3, 9 ],
      [ 4, 16 ], [ 5, 25 ],
      [ 6, 36 ], [ 7, 49 ],
      [ 8, 64 ]
    ]
    wide> [
      '中文字', '日本',
      '한국어', 'ab',
      'é',      '😀',
      'a',      'b'
    ]
    longObject> {
      first: 'a value that is not short',
      second: 'another value that is long',
      third: { inner: 'more text in here', list: [ 1, 2, 3 ] }
    }
    longLine> {
      a: 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
      b: 1
    }
    longLine2> {
      a: 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
      b: 1
    }
    width72> {
      a: 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
      b: 'yyyyyyyyyyyyyyyyyyyyyyyyyyyy'
    }
    width76> {
      a: 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
      b: 'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy'
    }
    manyKeys> {
      key0: 0,
      key1: 1,
      key2: 2,
      key3: 3,
      key4: 4,
      key5: 5,
      key6: 6,
      key7: 7,
      key8: 8,
      key9: 9,
      key10: 10,
      key11: 11,
      key12: 12,
      key13: 13,
      key14: 14,
      key15: 15,
      key16: 16,
      key17: 17,
      key18: 18,
      key19: 19,
      key20: 20,
      key21: 21,
      key22: 22,
      key23: 23,
      key24: 24,
      key25: 25,
      key26: 26,
      key27: 27,
      key28: 28,
      key29: 29,
      key30: 30,
      key31: 31,
      key32: 32,
      key33: 33,
      key34: 34,
      key35: 35,
      key36: 36,
      key37: 37,
      key38: 38,
      key39: 39
    }
    multiline> { text: 'first line\nsecond line\nthird', other: [ 'a\nb' ] }
    multilineLong> {
      text: 'the first line of the text is long\n' +
        'the second line of the text is long too\n' +
        '\n' +
        'end\n',
      nested: {
        t: 'the first line of the text is long\n' +
          'the second line of the text is long too'
      }
    }
    typed> [
      Uint8Array(3) [ 1, 2, 3 ],
      Float64Array(3) [ 1.5, -0, NaN ],
      BigInt64Array(2) [ 1n, -2n ],
      Uint8ClampedArray(2) [ 0, 0 ],
      Int16Array(0) [],
      Bytes(2) [Uint8Array] [ 0, 0 ],
      Float32Array(1) [ 0.10000000149011612 ]
    ]
    typedLong> Uint8Array(200) [
       0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11,
      12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23,
      24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35,
      36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
      48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59,
      60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71,
      72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83,
      84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95,
      96, 97, 98, 99,
      ... 100 more items
    ]
    typedProps> Uint8Array(2) [ 0, 0, a: 1 ]
    buffers> [
      ArrayBuffer { [Uint8Contents]: <00 00 00 00>, [byteLength]: 4 },
      ArrayBuffer { [Uint8Contents]: <01 02 ff>, [byteLength]: 3 },
      DataView {
        [byteLength]: 2,
        [byteOffset]: 0,
        [buffer]: ArrayBuffer { [Uint8Contents]: <00 00>, [byteLength]: 2 }
      },
      ArrayBuffer { [Uint8Contents]: <>, [byteLength]: 0 },
      ArrayBuffer { [Uint8Contents]: <00>, [byteLength]: 1, a: 1 },
      SharedArrayBuffer { [Uint8Contents]: <00 00>, [byteLength]: 2 }
    ]
    bufferLong> ArrayBuffer {
      [Uint8Contents]: <00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00>,
      [byteLength]: 60
    }
    bufferVeryLong> ArrayBuffer {
      [Uint8Contents]: <00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 ... 30 more bytes>,
      [byteLength]: 130
    }
    getters> {
      a: [Getter/Setter],
      b: [Getter],
      c: [Setter],
      d: [Getter],
      e: [Getter]
    }
    nullProto> [
      [Object: null prototype] { a: 1 },
      [Object: null prototype] { a: [Object: null prototype] {} },
      [Array(2): null prototype] [ 1, 2 ],
      [Map(1): null prototype] { 1 => 2 },
      [Set(1): null prototype] { 1 },
      [Date: null prototype] 1970-01-01T00:00:00.000Z,
      [RegExp: null prototype] /a/g,
      [Promise: null prototype] { 1 },
      [Uint8Array(2): null prototype] [ 0, 0 ],
      [class Foo extends [null prototype]],
      [Number (null prototype): 3]
    ]
    objectProtos> [
      {},
      {},
      Object <[Object: null prototype] {}> {},
      Point {},
      Point {},
      [Object: null prototype] {},
      {},
      Point {},
      Object(0) [],
      Object [Map] {},
      [Function (anonymous)] Object,
      {},
      { b: 2 }
    ]
    tags> [
      { Symbol(Symbol.toStringTag): 'Own' },
      Object [Far] {},
      Named [Tag] {},
      [N: null prototype] { Symbol(Symbol.toStringTag): 'N' },
      Object {},
      { Symbol(Symbol.toStringTag): '' },
      { Symbol(Symbol.toStringTag): [Getter] },
      Object [A.B] {},
      Foo { a: 1 }
    ]
    builtins> [
      Object [Math] {},
      Object [JSON] {},
      Object [Reflect] {},
      [Function: Object],
      [Function: Map],
      [Function: Symbol],
      [Function: Promise],
      [Function: Array],
      Symbol(Symbol.iterator)
    ]
    constructorProp> [
      { constructor: 1 },
      { constructor: 'text' },
      { constructor: { name: 'Fake' } },
      { constructor: [Function: Fake] },
      { constructor: [class Point] { origin: 1 } },
      {},
      Point { x: 1, y: 2, constructor: null }
    ]
    proxies> [
      Proxy({ a: 1 }),
      Proxy([ 1, 2 ]),
      Proxy([Function: f]),
      Proxy(Proxy({ b: 1 })),
      Proxy(Map(1) { 1 => 2 }),
      Proxy([class A])
    ]
    proxyTraps> Proxy({ a: { b: 1 } })
    revoked> [ <Revoked Proxy>, Proxy({ a: 1 }) ]
    revokedInside> Proxy(<Revoked Proxy>)
    argumentsObject> [ [Arguments] { '0': 1, '1': 'b', '2': { c: 1 } }, [Arguments] {} ]
    hidden> { a: 1 }
    hiddenSymbol> { a: 1 }
    customText> custom text
    customValue> [ { replaced: true }, 5, null ]
    customThis> {
      a: 1,
      Symbol(nodejs.util.inspect.custom): [Function: [nodejs.util.inspect.custom]]
    }
    customArgs> 2 stylize,showHidden,depth,colors,customInspect,showProxy,maxArrayLength,maxStringLength,breakLength,compact,sorted,getters,numericSeparator true s { a: 1 }
    customNested> {
      in: line 1
      line 2 at 1,
      list: [ d0 ]
    }
    customClass> [ Money<5>, [class Money], {}, { m: Money<1> }, Money<7> ]
    customThrows> throws Error: in custom
    customNotFunction> { Symbol(nodejs.util.inspect.custom): 5 }
    customOptions> {"d":2,"s":false,"c":3,"b":80}
    globalNames> { undefined: undefined, null: null, NaN: NaN }
    fieldOrder> { '2': 4, '10': 3, b: 1, a: 2, c: 6, Symbol(desc): 5 }
    bigNumbers> [
        123456789, 1234.5678,
         -1234567,  1234567n,
      0.123456789,     1e+21,
              999,      1000,
          -1000.5
    ]
    hiddenProto> Point3 { x: 1, y: 2, z: 3 }
    hidden 84 410009730
    depth0 108 2908825899
    depthNull 108 1398425756
    depth1 108 707295292
    depth5 108 1677297655
    depthInfinity 108 2719896299
    depthUndefined 108 2218906474
    depthNegative 108 775871484
    colors 106 1939292722
    compactTrue 108 2616629587
    compactFalse 108 619771736
    compact1 108 1167380594
    compact10 108 1661973522
    break20 108 1299883421
    breakInfinity 108 956329061
    break120 108 2917403005
    compactTrue30 108 407235950
    sorted 108 1895771856
    sortedFunction 108 2714420656
    getters 108 1737380558
    gettersGet 108 1857621353
    gettersSet 108 2517184973
    array3 108 2345538523
    array0 108 1083430921
    arrayNull 108 2405620447
    noCustom 108 3609385384
    proxy 108 2368421424
    separator 108 3176296943
    extra 108 4100853151
    hiddenProxyDeep 84 3678239605

    """#

/// The functions of `console`, `util.format`, and `util.formatWithOptions`. `emit` writes a line of the script.
private let consoleScript = #"""
    var { inspect, format, formatWithOptions } = util, custom = Symbol.for("nodejs.util.inspect.custom");
    function run(name, f) {
        emit("--- " + name);
        try { var r = f(); if (r !== undefined) emit("returns " + String(r)); } catch (e) { emit("throws " + (e.code ? e.name + " " + e.code : e)); }
    }
    function fixed(error, stack) { error.stack = stack; return error; }
    var sym = Symbol("s"), circular = { a: 1 }; circular.self = circular;
    class Shape { constructor() { this.x = 1; } }
    class Speaker { toString() { return "speaker"; } }
    class Loud extends Speaker { constructor() { super(); this.y = 2; } }
    var programs = {
        keys: () => Object.keys(console).slice(0, 19).join(),
        text: () => { console.log("plain"); console.log(); console.log(""); console.log("a", "b"); console.log("two\nlines"); },
        values: () => console.log(1, -0, "s", null, undefined, true, 5n, sym, [1, "a"], { a: "b" }),
        levels: () => { console.info({ i: 1 }); console.debug([1]); console.warn({ w: 1 }); console.error("e", { e: 1 }); },
        string: () => console.log("%s|%s|%s|%s|%s|%s|%s", "x", 5, -0, 10n, sym, null, undefined),
        stringObjects: () => console.log("%s|%s|%s|%s|%s", { a: { b: 1 } }, [1, [2, [3]]], new Shape(), new Speaker(), new Loud()),
        stringObjects2: () => console.log("%s|%s|%s|%s", Object.assign(function f() {}, { toString() { return "f"; } }), class A { static toString() { return "A"; } }, new Date(0), fixed(new Error("m"), "Error: m\n    at x (y.js:1:1)")),
        stringObjects3: () => console.log("%s|%s|%s", { toString() { return "own"; } }, Object.create(null), { [Symbol.toPrimitive]() { return "prim"; } }),
        stringObjects4: () => console.log("%s|%s|%s", { toString: 5 }, Object.create({ toString() { return "far"; } }), new Proxy(new Speaker(), {})),
        stringThrows: () => console.log("%s", { toString() { throw new Error("no text"); } }),
        decimal: () => console.log("%d|%d|%d|%d|%d|%d|%d|%d", 42, "42.5", "x", 10n, sym, {}, -0, null),
        decimalObject: () => console.log("%d|%d", { valueOf() { return 7; } }, [8]),
        integer: () => console.log("%i|%i|%i|%i|%i|%i|%i", 42.9, "42.5abc", "x", 10n, sym, -0.5, "0x1f"),
        float: () => console.log("%f|%f|%f|%f|%f|%f", 42.5, "42.5abc", "x", sym, "-0", 1e21),
        json: () => console.log("%j|%j|%j|%j", { a: [1, null] }, "text", undefined, circular),
        jsonThrows: () => console.log("%j", { toJSON() { throw new TypeError("no JSON"); } }),
        jsonBigInt: () => console.log("%j", 1n),
        object: () => console.log("%O|%O|%O", { a: { b: { c: { d: 1 } } } }, "text", 5),
        objectHidden: () => console.log("%o|%o", { a: { b: { c: { d: { e: 1 } } } } }, [1, [2]]),
        functionHidden: () => console.log("%o", function named(a) {}),
        css: () => console.log("%cstyled%c text", "color: red", ""),
        percent: () => { console.log("100%"); console.log("%%", "a"); console.log("%% %s %%", "a"); console.log("%%"); console.log("%", 1); console.log("%x %s", 1, 2); },
        missing: () => { console.log("%s %s", "one"); console.log("%s"); console.log("%d%%", 5); console.log("%s%s%s", 1, 2, 3, 4, { a: 1 }); },
        notFirst: () => { console.log(5, "%s", "a"); console.log({ a: 1 }, "x", { b: 2 }); console.log(sym, "%s", 1); },
        surrogates: () => console.log("%s ok é 😀", "日本"),
        dir: () => { console.dir({ a: { b: { c: { d: 1 } } } }); console.dir({ a: { b: { c: { d: 1 } } } }, { depth: 0 }); console.dir("text"); console.dir({ [custom]() { return "custom"; }, a: 1 }); console.dir({ [custom]() { return "custom"; } }, { customInspect: true }); console.dir(); },
        dirxml: () => console.dirxml({ a: 1 }, "x"),
        group: () => { console.group("Group", { a: 1 }); console.log("in\nside"); console.group(); console.warn({ long: "x".repeat(40), list: [1, 2, 3], b: "y".repeat(30) }); console.groupEnd(); console.log("back"); console.groupEnd(); console.groupEnd(); console.log("out"); console.groupCollapsed("C"); console.dir([1]); console.groupEnd(); },
        count: () => { console.count(); console.count("x"); console.count(); console.count("x"); console.count(undefined); console.countReset("x"); console.count("x"); console.count(5); console.count({}); console.count("__proto__"); console.count("toString"); },
        countSymbol: () => console.count(sym),
        assert: () => { console.assert(true, "no"); console.assert(false); console.assert(false, "text %s", "x"); console.assert(0, { a: 1 }, "b"); console.assert(); console.assert(false, sym); },
        table: () => { console.table([{ a: 1, b: "x" }, { a: 2, c: true }]); console.table([[1, 2], [3, 4, 5]]); console.table([1, "two", { a: 3 }]); console.table({ r1: { c: 1 }, r2: { c: [1, 2, 3, 4] } }); },
        tableColumns: () => { console.table([{ a: 1, b: 2 }, { b: 3 }, 5], ["b"]); console.table([{ a: 1, b: 2 }], ["b", "zz", "a"]); console.table([{ a: 1 }], []); },
        tableOther: () => { console.table("text"); console.table(5); console.table(null); console.table(undefined); console.table(); console.table([]); console.table({}); console.table(function f() {}); },
        tableCollections: () => { console.table(new Map([["a", 1], [{ x: 1 }, [2]]])); console.table(new Set([1, { a: 1 }])); console.table(new Map([[1, 2]]).entries()); console.table(new Map([[1, 2]]).keys()); console.table(new Set([5]).values()); },
        tableWide: () => console.table([{ "名前": "日本語", b: "é" }, { "名前": "x", b: "😀" }]),
        tableNested: () => console.table([{ a: { b: 1 }, l: { x: 1, y: 2, z: 3 }, f: function g() {}, e: [[1]], n: null }, { a: undefined }]),
        tableOrder: () => { console.table([{ b: 1, 5: 2, a: 3, 1: 4 }]); console.table({ z: 1, 3: 2, x: { q: 1 } }); console.table(new Uint8Array([1, 2])); },
        tableHoles: () => { console.table([1, , 3]); console.table([[1, , 3]]); console.table(Object.assign([{ a: 1 }], { extra: { a: 2 } })); },
        tableError: () => console.table([1], "x"),
        tableGetter: () => console.table([{ get a() { return { b: 1 }; } }, Object.create({ a: 5 })]),
        replaced: () => { var old = console.log, seen = []; console.log = function (...a) { seen.push(a.length); }; console.table([1]); console.count("r"); console.group("g"); console.groupEnd(); console.log = old; console.log("seen", seen); },
        detached: () => { var { log, group, groupEnd, table } = console; log("detached"); group("g"); table([1]); groupEnd(); },
        types: () => Object.keys(console).slice(0, 19).map((k) => typeof console[k]).join(),
        format: () => [format("%s", "a"), format("a", "b"), format(), format(1, 2), format("%s"), format("%%"), format({ a: 1 }), format(undefined), format("%s", undefined), format("a%", 5)].join("|"),
        formatWithOptions: () => [formatWithOptions({ colors: true }, "%s %O", { a: 1 }, { b: 2 }), formatWithOptions({ compact: false }, { a: 1 }), formatWithOptions({ numericSeparator: true }, "%d %s %i %f", 1234567, 12345, 99999, 1234.5678)].join("|"),
        formatWithOptionsError: () => { try { formatWithOptions(5, "x"); } catch (e) { return e.name + e.code; } },
        legacy: () => [inspect({ a: { b: { c: 1 } } }, true, 0, true), inspect({ a: { b: 1 } }, false, 0), inspect({ a: { b: { c: { d: 1 } } } }, undefined, null)].join("|"),
        properties: () => [Object.keys(inspect).join(), typeof inspect.custom, inspect.colors.red.join(), inspect.styles.number, Object.keys(inspect.colors).length, inspect.colors.bgCyanBright.join(), Object.keys(inspect.defaultOptions).join()].join("|"),
        defaults: () => { inspect.defaultOptions.depth = 0; console.log({ a: { b: 1 } }); inspect.defaultOptions = { depth: 5, compact: false }; console.log({ a: { b: 1 } }); var r = JSON.stringify(inspect.defaultOptions); inspect.defaultOptions = { depth: 2, compact: 3 }; console.log({ a: { b: 1 } }); return r; },
        noArguments: () => inspect() + inspect(undefined, null) + inspect("a", { depth: null }),
    };
    for (var name in programs) run(name, programs[name]);

    """#

/// The lines that Node.js 26 writes for `consoleScript`: "1:" for stdout and "2:" for stderr.
private let consoleExpected = #"""
    --- keys
    returns log,info,debug,warn,error,dir,time,timeEnd,timeLog,trace,assert,clear,count,countReset,group,groupEnd,table,dirxml,groupCollapsed
    --- text
    1:plain
    1:
    1:
    1:a b
    1:two
    lines
    --- values
    1:1 -0 s null undefined true 5n Symbol(s) [ 1, 'a' ] { a: 'b' }
    --- levels
    1:{ i: 1 }
    1:[ 1 ]
    2:{ w: 1 }
    2:e { e: 1 }
    --- string
    1:x|5|-0|10n|Symbol(s)|null|undefined
    --- stringObjects
    1:{ a: [Object] }|[ 1, [Array] ]|Shape { x: 1 }|speaker|speaker
    --- stringObjects2
    1:f|A|1970-01-01T00:00:00.000Z|Error: m
        at x (y.js:1:1)
    --- stringObjects3
    1:own|[Object: null prototype] {}|prim
    --- stringObjects4
    1:{ toString: 5 }|far|speaker
    --- stringThrows
    throws Error: no text
    --- decimal
    1:42|42.5|NaN|10n|NaN|NaN|-0|0
    --- decimalObject
    1:7|8
    --- integer
    1:42|42|NaN|10n|NaN|-0|31
    --- float
    1:42.5|42.5|NaN|NaN|-0|1e+21
    --- json
    1:{"a":[1,null]}|"text"|undefined|[Circular]
    --- jsonThrows
    throws TypeError: no JSON
    --- jsonBigInt
    throws TypeError: Do not know how to serialize a BigInt
    --- object
    1:{ a: { b: { c: [Object] } } }|'text'|5
    --- objectHidden
    1:{
      a: {
        b: { c: { d: { e: 1 } } }
      }
    }|[ 1, [ 2, [length]: 1 ], [length]: 2 ]
    --- functionHidden
    1:<ref *1> [Function: named] {
      [length]: 1,
      [name]: 'named',
      [prototype]: { [constructor]: [Circular *1] }
    }
    --- css
    1:styled text
    --- percent
    1:100%
    1:% a
    1:% a %
    1:%%
    1:% 1
    1:%x 1 2
    --- missing
    1:one %s
    1:%s
    1:5%
    1:123 4 { a: 1 }
    --- notFirst
    1:5 %s a
    1:{ a: 1 } x { b: 2 }
    1:Symbol(s) %s 1
    --- surrogates
    1:日本 ok é 😀
    --- dir
    1:{ a: { b: { c: [Object] } } }
    1:{ a: [Object] }
    1:'text'
    1:{
      a: 1,
      Symbol(nodejs.util.inspect.custom): [Function: [nodejs.util.inspect.custom]]
    }
    1:custom
    1:undefined
    --- dirxml
    1:{ a: 1 } x
    --- group
    1:Group { a: 1 }
    1:  in
      side
    2:    {
          long: 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
          list: [ 1, 2, 3 ],
          b: 'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyy'
        }
    1:  back
    1:out
    1:C
    1:  [ 1 ]
    --- count
    1:default: 1
    1:x: 1
    1:default: 2
    1:x: 2
    1:default: 3
    1:x: 1
    1:5: 1
    1:[object Object]: 1
    1:__proto__: 1
    1:toString: 1
    --- countSymbol
    throws TypeError: Cannot convert a Symbol value to a string
    --- assert
    2:Assertion failed
    2:Assertion failed: text x
    2:Assertion failed { a: 1 } b
    2:Assertion failed
    2:Assertion failed Symbol(s)
    --- table
    1:┌─────────┬───┬─────┬──────┐
    │ (index) │ a │ b   │ c    │
    ├─────────┼───┼─────┼──────┤
    │ 0       │ 1 │ 'x' │      │
    │ 1       │ 2 │     │ true │
    └─────────┴───┴─────┴──────┘
    1:┌─────────┬───┬───┬───┐
    │ (index) │ 0 │ 1 │ 2 │
    ├─────────┼───┼───┼───┤
    │ 0       │ 1 │ 2 │   │
    │ 1       │ 3 │ 4 │ 5 │
    └─────────┴───┴───┴───┘
    1:┌─────────┬───┬────────┐
    │ (index) │ a │ Values │
    ├─────────┼───┼────────┤
    │ 0       │   │ 1      │
    │ 1       │   │ 'two'  │
    │ 2       │ 3 │        │
    └─────────┴───┴────────┘
    1:┌─────────┬──────────────────────────────┐
    │ (index) │ c                            │
    ├─────────┼──────────────────────────────┤
    │ r1      │ 1                            │
    │ r2      │ [ 1, 2, 3, ... 1 more item ] │
    └─────────┴──────────────────────────────┘
    --- tableColumns
    1:┌─────────┬───┐
    │ (index) │ b │
    ├─────────┼───┤
    │ 0       │ 2 │
    │ 1       │ 3 │
    │ 2       │   │
    └─────────┴───┘
    1:┌─────────┬───┬────┬───┐
    │ (index) │ b │ zz │ a │
    ├─────────┼───┼────┼───┤
    │ 0       │ 2 │    │ 1 │
    └─────────┴───┴────┴───┘
    1:┌─────────┐
    │ (index) │
    ├─────────┤
    │ 0       │
    └─────────┘
    --- tableOther
    1:text
    1:5
    1:null
    1:undefined
    1:undefined
    1:┌─────────┐
    │ (index) │
    ├─────────┤
    └─────────┘
    1:┌─────────┐
    │ (index) │
    ├─────────┤
    └─────────┘
    1:[Function: f]
    --- tableCollections
    1:┌───────────────────┬──────────┬────────┐
    │ (iteration index) │ Key      │ Values │
    ├───────────────────┼──────────┼────────┤
    │ 0                 │ 'a'      │ 1      │
    │ 1                 │ { x: 1 } │ [ 2 ]  │
    └───────────────────┴──────────┴────────┘
    1:┌───────────────────┬──────────┐
    │ (iteration index) │ Values   │
    ├───────────────────┼──────────┤
    │ 0                 │ 1        │
    │ 1                 │ { a: 1 } │
    └───────────────────┴──────────┘
    1:┌───────────────────┬─────┬────────┐
    │ (iteration index) │ Key │ Values │
    ├───────────────────┼─────┼────────┤
    │ 0                 │ 1   │ 2      │
    └───────────────────┴─────┴────────┘
    1:┌───────────────────┬────────┐
    │ (iteration index) │ Values │
    ├───────────────────┼────────┤
    │ 0                 │ 1      │
    └───────────────────┴────────┘
    1:┌───────────────────┬────────┐
    │ (iteration index) │ Values │
    ├───────────────────┼────────┤
    │ 0                 │ 5      │
    └───────────────────┴────────┘
    --- tableWide
    1:┌─────────┬──────────┬──────┐
    │ (index) │ 名前     │ b    │
    ├─────────┼──────────┼──────┤
    │ 0       │ '日本語' │ 'é'  │
    │ 1       │ 'x'      │ '😀' │
    └─────────┴──────────┴──────┘
    --- tableNested
    1:┌─────────┬───────────┬──────────┬───────────────┬─────────────┬──────┐
    │ (index) │ a         │ l        │ f             │ e           │ n    │
    ├─────────┼───────────┼──────────┼───────────────┼─────────────┼──────┤
    │ 0       │ { b: 1 }  │ [Object] │ [Function: g] │ [ [Array] ] │ null │
    │ 1       │ undefined │          │               │             │      │
    └─────────┴───────────┴──────────┴───────────────┴─────────────┴──────┘
    --- tableOrder
    1:┌─────────┬───┬───┬───┬───┐
    │ (index) │ 1 │ 5 │ b │ a │
    ├─────────┼───┼───┼───┼───┤
    │ 0       │ 4 │ 2 │ 1 │ 3 │
    └─────────┴───┴───┴───┴───┘
    1:┌─────────┬───┬────────┐
    │ (index) │ q │ Values │
    ├─────────┼───┼────────┤
    │ 3       │   │ 2      │
    │ z       │   │ 1      │
    │ x       │ 1 │        │
    └─────────┴───┴────────┘
    1:┌─────────┬────────┐
    │ (index) │ Values │
    ├─────────┼────────┤
    │ 0       │ 1      │
    │ 1       │ 2      │
    └─────────┴────────┘
    --- tableHoles
    1:┌─────────┬────────┐
    │ (index) │ Values │
    ├─────────┼────────┤
    │ 0       │ 1      │
    │ 2       │ 3      │
    └─────────┴────────┘
    1:┌─────────┬───┬───┐
    │ (index) │ 0 │ 2 │
    ├─────────┼───┼───┤
    │ 0       │ 1 │ 3 │
    └─────────┴───┴───┘
    1:┌─────────┬───┐
    │ (index) │ a │
    ├─────────┼───┤
    │ 0       │ 1 │
    │ extra   │ 2 │
    └─────────┴───┘
    --- tableError
    throws TypeError ERR_INVALID_ARG_TYPE
    --- tableGetter
    1:┌─────────┬──────────┐
    │ (index) │ a        │
    ├─────────┼──────────┤
    │ 0       │ { b: 1 } │
    │ 1       │          │
    └─────────┴──────────┘
    --- replaced
    1:seen [ 1, 1, 1 ]
    --- detached
    1:detached
    1:g
    1:  ┌─────────┬────────┐
      │ (index) │ Values │
      ├─────────┼────────┤
      │ 0       │ 1      │
      └─────────┴────────┘
    --- types
    returns function,function,function,function,function,function,function,function,function,function,function,function,function,function,function,function,function,function,function
    --- format
    returns a|a b||1 2|%s|%%|{ a: 1 }|undefined|undefined|a% 5
    --- formatWithOptions
    returns { a: 1 } { b: \#u{1B}[33m2\#u{1B}[39m }|{
      a: 1
    }|1_234_567 12_345 99_999 1_234.567_8
    --- formatWithOptionsError
    returns TypeErrorERR_INVALID_ARG_TYPE
    --- legacy
    returns { a: \#u{1B}[36m[Object]\#u{1B}[39m }|{ a: [Object] }|{
      a: { b: { c: { d: 1 } } }
    }
    --- properties
    returns custom,colors,styles|symbol|31,39|yellow|44|106,49|showHidden,depth,colors,customInspect,showProxy,maxArrayLength,maxStringLength,breakLength,compact,sorted,getters,numericSeparator
    --- defaults
    1:{ a: [Object] }
    1:{
      a: {
        b: 1
      }
    }
    1:{ a: { b: 1 } }
    returns {"showHidden":false,"depth":5,"colors":false,"customInspect":true,"showProxy":false,"maxArrayLength":100,"maxStringLength":10000,"breakLength":80,"compact":false,"sorted":false,"getters":false,"numericSeparator":false}
    --- noArguments
    returns undefinedundefined'a'

    """#

/// `Buffer` and the objects of the Web globals.
private let hostScript = #"""
    var inspect = util.inspect, results = [];
    class Link extends URL {} class Params extends URLSearchParams {} class Bytes extends Uint8Array {}
    function show(value, options) { results.push(inspect(value, options)); }
    var texts = [Buffer.from("hello"), Buffer.alloc(0), Buffer.alloc(51, 1), Buffer.alloc(60, 2), { b: Buffer.from("ab") }, Object.assign(Buffer.from("ab"), { x: 1, y: { z: [1] } }), Object.assign(Buffer.alloc(0), { x: 1 }), new Bytes(2), Buffer.prototype === Object.getPrototypeOf(Buffer.from("a"))];
    var links = () => [new URL("https://user:pw@example.com:8080/a/b?x=1&y=2#h"), { u: new URL("http://a.b/"), deep: { d: { u: new URL("http://a.b/") } } }, new Link("http://a.b/?q"), [new Link("http://a.b/")], { a: [[new Link("http://a.b/")]] }, new URLSearchParams("a=1&b=2&a=it's"), new URLSearchParams(), new Params("x=1"), new URLSearchParams("abcdefghijklmnop=abcdefghijklmnopqrstuvwxyz&b=abcdefghijklmnopqrstuvwxyz&c=abcdefghijkl"), { a: { b: new URLSearchParams("a=1"), c: { d: new URLSearchParams("a=1") } } }];
    var web = () => [new Headers({ a: "1", "x-long": "b".repeat(80) }), new Headers(), { h: { h: { h: new Headers({ a: 1 }) } } }];
    for (var options of [undefined, { depth: 0 }, { colors: true }, { compact: false }, { compact: true, breakLength: 40 }, { customInspect: false, depth: 1 }, { breakLength: Infinity }]) for (var list of [texts, links(), web()]) for (var value of list) {
        // Without the custom functions, Node.js shows internal properties.
        if (options && options.customInspect === false && list !== texts) continue;
        show(value, options);
    }
    show(new TextDecoder("latin1", { fatal: true }));
    show({ a: { b: new TextDecoder() } });
    results.push(util.format("%s %s %s %o", new URL("http://a.b/"), Buffer.from("ab"), new URLSearchParams("a=1"), Buffer.from("c")));
    results.join("\n");

    """#

/// The output of Node.js 26 for `hostScript`.
private let hostExpected = #"""
    <Buffer 68 65 6c 6c 6f>
    <Buffer >
    <Buffer 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 ... 1 more byte>
    <Buffer 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 ... 10 more bytes>
    { b: <Buffer 61 62> }
    <Buffer 61 62, x: 1, y: { z: [ 1 ] }>
    <Buffer x: 1>
    Bytes(2) [Uint8Array] [ 0, 0 ]
    true
    URL {
      href: 'https://user:pw@example.com:8080/a/b?x=1&y=2#h',
      origin: 'https://example.com:8080',
      protocol: 'https:',
      username: 'user',
      password: 'pw',
      host: 'example.com:8080',
      hostname: 'example.com',
      port: '8080',
      pathname: '/a/b',
      search: '?x=1&y=2',
      searchParams: URLSearchParams { 'x' => '1', 'y' => '2' },
      hash: '#h'
    }
    {
      u: URL {
        href: 'http://a.b/',
        origin: 'http://a.b',
        protocol: 'http:',
        username: '',
        password: '',
        host: 'a.b',
        hostname: 'a.b',
        port: '',
        pathname: '/',
        search: '',
        searchParams: URLSearchParams {},
        hash: ''
      },
      deep: { d: { u: URL {} } }
    }
    Link {
      href: 'http://a.b/?q',
      origin: 'http://a.b',
      protocol: 'http:',
      username: '',
      password: '',
      host: 'a.b',
      hostname: 'a.b',
      port: '',
      pathname: '/',
      search: '?q',
      searchParams: URLSearchParams { 'q' => '' },
      hash: ''
    }
    [
      Link {
        href: 'http://a.b/',
        origin: 'http://a.b',
        protocol: 'http:',
        username: '',
        password: '',
        host: 'a.b',
        hostname: 'a.b',
        port: '',
        pathname: '/',
        search: '',
        searchParams: URLSearchParams {},
        hash: ''
      }
    ]
    { a: [ [ Link [URL] {} ] ] }
    URLSearchParams { 'a' => '1', 'b' => '2', 'a' => "it's" }
    URLSearchParams {}
    Params { 'x' => '1' }
    URLSearchParams {
      'abcdefghijklmnop' => 'abcdefghijklmnopqrstuvwxyz',
      'b' => 'abcdefghijklmnopqrstuvwxyz',
      'c' => 'abcdefghijkl' }
    { a: { b: URLSearchParams { 'a' => '1' }, c: { d: [Object] } } }
    Headers {
      a: '1',
      'x-long': 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
    }
    Headers {}
    { h: { h: { h: Headers { a: '1' } } } }
    <Buffer 68 65 6c 6c 6f>
    <Buffer >
    <Buffer 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 ... 1 more byte>
    <Buffer 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 ... 10 more bytes>
    { b: <Buffer 61 62> }
    <Buffer 61 62, x: 1, y: [Object]>
    <Buffer x: 1>
    Bytes(2) [Uint8Array] [ 0, 0 ]
    true
    URL {
      href: 'https://user:pw@example.com:8080/a/b?x=1&y=2#h',
      origin: 'https://example.com:8080',
      protocol: 'https:',
      username: 'user',
      password: 'pw',
      host: 'example.com:8080',
      hostname: 'example.com',
      port: '8080',
      pathname: '/a/b',
      search: '?x=1&y=2',
      searchParams: [Object],
      hash: '#h'
    }
    { u: URL {}, deep: [Object] }
    Link {
      href: 'http://a.b/?q',
      origin: 'http://a.b',
      protocol: 'http:',
      username: '',
      password: '',
      host: 'a.b',
      hostname: 'a.b',
      port: '',
      pathname: '/',
      search: '?q',
      searchParams: [Object],
      hash: ''
    }
    [ Link [URL] {} ]
    { a: [Array] }
    URLSearchParams { 'a' => '1', 'b' => '2', 'a' => "it's" }
    URLSearchParams {}
    Params { 'x' => '1' }
    URLSearchParams {
      'abcdefghijklmnop' => 'abcdefghijklmnopqrstuvwxyz',
      'b' => 'abcdefghijklmnopqrstuvwxyz',
      'c' => 'abcdefghijkl' }
    { a: [Object] }
    Headers {
      a: '1',
      'x-long': 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
    }
    Headers {}
    { h: [Object] }
    <Buffer 68 65 6c 6c 6f>
    <Buffer >
    <Buffer 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 ... 1 more byte>
    <Buffer 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 ... 10 more bytes>
    { b: <Buffer 61 62> }
    <Buffer 61 62, x: \#u{1B}[33m1\#u{1B}[39m, y: { z: [ \#u{1B}[33m1\#u{1B}[39m ] }>
    <Buffer x: \#u{1B}[33m1\#u{1B}[39m>
    Bytes(2) [Uint8Array] [ \#u{1B}[33m0\#u{1B}[39m, \#u{1B}[33m0\#u{1B}[39m ]
    \#u{1B}[33mtrue\#u{1B}[39m
    URL {
      href: \#u{1B}[32m'https://user:pw@example.com:8080/a/b?x=1&y=2#h'\#u{1B}[39m,
      origin: \#u{1B}[32m'https://example.com:8080'\#u{1B}[39m,
      protocol: \#u{1B}[32m'https:'\#u{1B}[39m,
      username: \#u{1B}[32m'user'\#u{1B}[39m,
      password: \#u{1B}[32m'pw'\#u{1B}[39m,
      host: \#u{1B}[32m'example.com:8080'\#u{1B}[39m,
      hostname: \#u{1B}[32m'example.com'\#u{1B}[39m,
      port: \#u{1B}[32m'8080'\#u{1B}[39m,
      pathname: \#u{1B}[32m'/a/b'\#u{1B}[39m,
      search: \#u{1B}[32m'?x=1&y=2'\#u{1B}[39m,
      searchParams: URLSearchParams { \#u{1B}[32m'x'\#u{1B}[39m => \#u{1B}[32m'1'\#u{1B}[39m, \#u{1B}[32m'y'\#u{1B}[39m => \#u{1B}[32m'2'\#u{1B}[39m },
      hash: \#u{1B}[32m'#h'\#u{1B}[39m
    }
    {
      u: URL {
        href: \#u{1B}[32m'http://a.b/'\#u{1B}[39m,
        origin: \#u{1B}[32m'http://a.b'\#u{1B}[39m,
        protocol: \#u{1B}[32m'http:'\#u{1B}[39m,
        username: \#u{1B}[32m''\#u{1B}[39m,
        password: \#u{1B}[32m''\#u{1B}[39m,
        host: \#u{1B}[32m'a.b'\#u{1B}[39m,
        hostname: \#u{1B}[32m'a.b'\#u{1B}[39m,
        port: \#u{1B}[32m''\#u{1B}[39m,
        pathname: \#u{1B}[32m'/'\#u{1B}[39m,
        search: \#u{1B}[32m''\#u{1B}[39m,
        searchParams: URLSearchParams {},
        hash: \#u{1B}[32m''\#u{1B}[39m
      },
      deep: { d: { u: URL {} } }
    }
    Link {
      href: \#u{1B}[32m'http://a.b/?q'\#u{1B}[39m,
      origin: \#u{1B}[32m'http://a.b'\#u{1B}[39m,
      protocol: \#u{1B}[32m'http:'\#u{1B}[39m,
      username: \#u{1B}[32m''\#u{1B}[39m,
      password: \#u{1B}[32m''\#u{1B}[39m,
      host: \#u{1B}[32m'a.b'\#u{1B}[39m,
      hostname: \#u{1B}[32m'a.b'\#u{1B}[39m,
      port: \#u{1B}[32m''\#u{1B}[39m,
      pathname: \#u{1B}[32m'/'\#u{1B}[39m,
      search: \#u{1B}[32m'?q'\#u{1B}[39m,
      searchParams: URLSearchParams { \#u{1B}[32m'q'\#u{1B}[39m => \#u{1B}[32m''\#u{1B}[39m },
      hash: \#u{1B}[32m''\#u{1B}[39m
    }
    [
      Link {
        href: \#u{1B}[32m'http://a.b/'\#u{1B}[39m,
        origin: \#u{1B}[32m'http://a.b'\#u{1B}[39m,
        protocol: \#u{1B}[32m'http:'\#u{1B}[39m,
        username: \#u{1B}[32m''\#u{1B}[39m,
        password: \#u{1B}[32m''\#u{1B}[39m,
        host: \#u{1B}[32m'a.b'\#u{1B}[39m,
        hostname: \#u{1B}[32m'a.b'\#u{1B}[39m,
        port: \#u{1B}[32m''\#u{1B}[39m,
        pathname: \#u{1B}[32m'/'\#u{1B}[39m,
        search: \#u{1B}[32m''\#u{1B}[39m,
        searchParams: URLSearchParams {},
        hash: \#u{1B}[32m''\#u{1B}[39m
      }
    ]
    { a: [ [ Link [URL] {} ] ] }
    URLSearchParams { \#u{1B}[32m'a'\#u{1B}[39m => \#u{1B}[32m'1'\#u{1B}[39m, \#u{1B}[32m'b'\#u{1B}[39m => \#u{1B}[32m'2'\#u{1B}[39m, \#u{1B}[32m'a'\#u{1B}[39m => \#u{1B}[32m"it's"\#u{1B}[39m }
    URLSearchParams {}
    Params { \#u{1B}[32m'x'\#u{1B}[39m => \#u{1B}[32m'1'\#u{1B}[39m }
    URLSearchParams {
      \#u{1B}[32m'abcdefghijklmnop'\#u{1B}[39m => \#u{1B}[32m'abcdefghijklmnopqrstuvwxyz'\#u{1B}[39m,
      \#u{1B}[32m'b'\#u{1B}[39m => \#u{1B}[32m'abcdefghijklmnopqrstuvwxyz'\#u{1B}[39m,
      \#u{1B}[32m'c'\#u{1B}[39m => \#u{1B}[32m'abcdefghijkl'\#u{1B}[39m }
    { a: { b: URLSearchParams { \#u{1B}[32m'a'\#u{1B}[39m => \#u{1B}[32m'1'\#u{1B}[39m }, c: { d: \#u{1B}[36m[Object]\#u{1B}[39m } } }
    Headers {
      a: \#u{1B}[32m'1'\#u{1B}[39m,
      \#u{1B}[32m'x-long'\#u{1B}[39m: \#u{1B}[32m'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'\#u{1B}[39m
    }
    Headers {}
    { h: { h: { h: Headers { a: \#u{1B}[32m'1'\#u{1B}[39m } } } }
    <Buffer 68 65 6c 6c 6f>
    <Buffer >
    <Buffer 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 ... 1 more byte>
    <Buffer 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 ... 10 more bytes>
    {
      b: <Buffer 61 62>
    }
    <Buffer 61 62, x: 1, y: { z: [ 1 ] }>
    <Buffer x: 1>
    Bytes(2) [Uint8Array] [
      0,
      0
    ]
    true
    URL {
      href: 'https://user:pw@example.com:8080/a/b?x=1&y=2#h',
      origin: 'https://example.com:8080',
      protocol: 'https:',
      username: 'user',
      password: 'pw',
      host: 'example.com:8080',
      hostname: 'example.com',
      port: '8080',
      pathname: '/a/b',
      search: '?x=1&y=2',
      searchParams: URLSearchParams { 'x' => '1', 'y' => '2' },
      hash: '#h'
    }
    {
      u: URL {
        href: 'http://a.b/',
        origin: 'http://a.b',
        protocol: 'http:',
        username: '',
        password: '',
        host: 'a.b',
        hostname: 'a.b',
        port: '',
        pathname: '/',
        search: '',
        searchParams: URLSearchParams {},
        hash: ''
      },
      deep: {
        d: {
          u: URL {}
        }
      }
    }
    Link {
      href: 'http://a.b/?q',
      origin: 'http://a.b',
      protocol: 'http:',
      username: '',
      password: '',
      host: 'a.b',
      hostname: 'a.b',
      port: '',
      pathname: '/',
      search: '?q',
      searchParams: URLSearchParams { 'q' => '' },
      hash: ''
    }
    [
      Link {
        href: 'http://a.b/',
        origin: 'http://a.b',
        protocol: 'http:',
        username: '',
        password: '',
        host: 'a.b',
        hostname: 'a.b',
        port: '',
        pathname: '/',
        search: '',
        searchParams: URLSearchParams {},
        hash: ''
      }
    ]
    {
      a: [
        [
          Link [URL] {}
        ]
      ]
    }
    URLSearchParams { 'a' => '1', 'b' => '2', 'a' => "it's" }
    URLSearchParams {}
    Params { 'x' => '1' }
    URLSearchParams {
      'abcdefghijklmnop' => 'abcdefghijklmnopqrstuvwxyz',
      'b' => 'abcdefghijklmnopqrstuvwxyz',
      'c' => 'abcdefghijkl' }
    {
      a: {
        b: URLSearchParams { 'a' => '1' },
        c: {
          d: [Object]
        }
      }
    }
    Headers {
      a: '1',
      'x-long': 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
    }
    Headers {}
    {
      h: {
        h: {
          h: Headers {
            a: '1'
          }
        }
      }
    }
    <Buffer 68 65 6c 6c 6f>
    <Buffer >
    <Buffer 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 ... 1 more byte>
    <Buffer 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 ... 10 more bytes>
    { b: <Buffer 61 62> }
    <Buffer 61 62, x: 1, y: { z: [ 1 ] }>
    <Buffer x: 1>
    Bytes(2) [Uint8Array] [ 0, 0 ]
    true
    URL { href:
       'https://user:pw@example.com:8080/a/b?x=1&y=2#h',
      origin: 'https://example.com:8080',
      protocol: 'https:',
      username: 'user',
      password: 'pw',
      host: 'example.com:8080',
      hostname: 'example.com',
      port: '8080',
      pathname: '/a/b',
      search: '?x=1&y=2',
      searchParams:
       URLSearchParams { 'x' => '1', 'y' => '2' },
      hash: '#h' }
    { u:
       URL { href: 'http://a.b/',
         origin: 'http://a.b',
         protocol: 'http:',
         username: '',
         password: '',
         host: 'a.b',
         hostname: 'a.b',
         port: '',
         pathname: '/',
         search: '',
         searchParams: URLSearchParams {},
         hash: '' },
      deep: { d: { u: URL {} } } }
    Link { href: 'http://a.b/?q',
      origin: 'http://a.b',
      protocol: 'http:',
      username: '',
      password: '',
      host: 'a.b',
      hostname: 'a.b',
      port: '',
      pathname: '/',
      search: '?q',
      searchParams: URLSearchParams { 'q' => '' },
      hash: '' }
    [ Link { href: 'http://a.b/',
        origin: 'http://a.b',
        protocol: 'http:',
        username: '',
        password: '',
        host: 'a.b',
        hostname: 'a.b',
        port: '',
        pathname: '/',
        search: '',
        searchParams: URLSearchParams {},
        hash: '' } ]
    { a: [ [ Link [URL] {} ] ] }
    URLSearchParams { 'a' => '1', 'b' => '2', 'a' => "it's" }
    URLSearchParams {}
    Params { 'x' => '1' }
    URLSearchParams {
      'abcdefghijklmnop' => 'abcdefghijklmnopqrstuvwxyz',
      'b' => 'abcdefghijklmnopqrstuvwxyz',
      'c' => 'abcdefghijkl' }
    { a:
       { b: URLSearchParams { 'a' => '1' },
         c: { d: [Object] } } }
    Headers { a: '1',
      'x-long':
       'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' }
    Headers {}
    { h: { h: { h: Headers { a: '1' } } } }
    Buffer(5) [Uint8Array] [ 104, 101, 108, 108, 111 ]
    Buffer(0) [Uint8Array] []
    Buffer(51) [Uint8Array] [
      1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
      1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
      1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
      1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
      1, 1, 1, 1, 1, 1, 1
    ]
    Buffer(60) [Uint8Array] [
      2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
      2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
      2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
      2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
      2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2
    ]
    { b: Buffer(2) [Uint8Array] [ 97, 98 ] }
    Buffer(2) [Uint8Array] [ 97, 98, x: 1, y: { z: [Array] } ]
    Buffer(0) [Uint8Array] [ x: 1 ]
    Bytes(2) [Uint8Array] [ 0, 0 ]
    true
    <Buffer 68 65 6c 6c 6f>
    <Buffer >
    <Buffer 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 01 ... 1 more byte>
    <Buffer 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 02 ... 10 more bytes>
    { b: <Buffer 61 62> }
    <Buffer 61 62, x: 1, y: { z: [ 1 ] }>
    <Buffer x: 1>
    Bytes(2) [Uint8Array] [ 0, 0 ]
    true
    URL { href: 'https://user:pw@example.com:8080/a/b?x=1&y=2#h', origin: 'https://example.com:8080', protocol: 'https:', username: 'user', password: 'pw', host: 'example.com:8080', hostname: 'example.com', port: '8080', pathname: '/a/b', search: '?x=1&y=2', searchParams: URLSearchParams { 'x' => '1', 'y' => '2' }, hash: '#h' }
    { u: URL { href: 'http://a.b/', origin: 'http://a.b', protocol: 'http:', username: '', password: '', host: 'a.b', hostname: 'a.b', port: '', pathname: '/', search: '', searchParams: URLSearchParams {}, hash: '' }, deep: { d: { u: URL {} } } }
    Link { href: 'http://a.b/?q', origin: 'http://a.b', protocol: 'http:', username: '', password: '', host: 'a.b', hostname: 'a.b', port: '', pathname: '/', search: '?q', searchParams: URLSearchParams { 'q' => '' }, hash: '' }
    [ Link { href: 'http://a.b/', origin: 'http://a.b', protocol: 'http:', username: '', password: '', host: 'a.b', hostname: 'a.b', port: '', pathname: '/', search: '', searchParams: URLSearchParams {}, hash: '' } ]
    { a: [ [ Link [URL] {} ] ] }
    URLSearchParams { 'a' => '1', 'b' => '2', 'a' => "it's" }
    URLSearchParams {}
    Params { 'x' => '1' }
    URLSearchParams { 'abcdefghijklmnop' => 'abcdefghijklmnopqrstuvwxyz', 'b' => 'abcdefghijklmnopqrstuvwxyz', 'c' => 'abcdefghijkl' }
    { a: { b: URLSearchParams { 'a' => '1' }, c: { d: [Object] } } }
    Headers { a: '1', 'x-long': 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' }
    Headers {}
    { h: { h: { h: Headers { a: '1' } } } }
    TextDecoder { encoding: 'windows-1252', fatal: true, ignoreBOM: false }
    {
      a: {
        b: TextDecoder { encoding: 'utf-8', fatal: false, ignoreBOM: false }
      }
    }
    http://a.b/ ab a=1 <Buffer 63>

    """#

@Suite("Text of values")
struct ValueInspectionTests {
    private final class Lines { var all: [String] = [] }

    /// A VM with the modules of Node.js. The lines of `console` and of the function `emit` go to the list.
    private func makeVM(nurseryBytes: Int = 2 * 1024 * 1024, lazily: Bool = true) throws -> (vm: JSVM, lines: Lines) {
        let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.dynamicCodeCompiler = .javaScript
        try vm.installWebGlobals()
        if lazily { try NodeBuiltins.installLazily(on: vm) } else { try NodeBuiltins.install(on: vm) }
        let lines = Lines()
        connect(vm, lines)
        try vm.withBoundary {
            try vm.setGlobal("util", try NodeUtil.buildModule(on: vm))
            try vm.setGlobal("emit", try vm.registerNativeFunction({ vm, _, args in
                lines.all.append(vm.toDisplayString(args[0]))
                return .undefined
            }, name: "emit", snapshotKey: "test.emit"))
        }
        return (vm, lines)
    }

    private func connect(_ vm: JSVM, _ lines: Lines) {
        vm.onConsoleLog = { lines.all.append("1:" + $0) }
        vm.onConsoleWarn = { lines.all.append("2:" + $0) }
        vm.onConsoleError = { lines.all.append("2:" + $0) }
    }

    @Test("util.inspect and console print values like Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func matchesNode(mode: String) throws {
        for (name, script, expected) in [("inspect", inspectScript, inspectExpected), ("console", consoleScript, consoleExpected), ("hosts", hostScript, hostExpected)] {
            let bytecode = try JSCompiler.compile(script, moduleName: name)
            let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
            defer { withExtendedLifetime(aotLib) {} }
            let image = bytecode.serialized()
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let (vm, lines) = try makeVM(nurseryBytes: nurseryBytes, lazily: mode != "mapped image")
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: name)
                    : try vm.loadModule(bytecode, sourceURL: name)
                if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let result = try vm.run(loaded)
                let text = name == "console" ? lines.all.joined(separator: "\n") : vm.readString(result)
                let difference = textDifference(text.map { $0 + "\n" }, expected)
                #expect(difference == nil, "\(name), \(mode), nursery: \(nurseryBytes), GC stress: \(gcStress): \(difference ?? "")")
            }
        }
    }

    /// The lines of `console` for a script, without the prefix of the stream.
    private func lines(of script: String, on vm: JSVM, _ lines: Lines) throws -> [String] {
        lines.all = []
        _ = try vm.evaluate(script, moduleName: "main.js")
        return lines.all.map { String($0.dropFirst(2)) }
    }

    @Test("console.time, console.trace, and warnings", arguments: [false, true])
    func timersAndTraces(gcStress: Bool) throws {
        let (vm, lines) = try makeVM()
        vm.heap.gcStress = gcStress
        let times = try self.lines(of: "console.time(); console.time('a%s'); console.timeLog('a%s', { b: 1 }, 'c'); console.timeEnd(); console.timeEnd('a%s'); console.timeEnd('a%s'); console.time(5); console.time(5); console.timeLog('x')", on: vm, lines)
        #expect(times.count == 6, "\(times)")
        #expect(times[0].hasPrefix("a%s: ") && times[0].hasSuffix("ms { b: 1 } c") && times[1].hasPrefix("default: ") && times[2].hasPrefix("a%s: ") && times[2].hasSuffix("ms"), "\(times)")
        #expect(times.suffix(3) == [
            "Warning: No such label 'a%s' for console.timeEnd()", "Warning: Label '5' already exists for console.time()", "Warning: No such label 'x' for console.timeLog()",
        ])
        for (milliseconds, text) in [(0.0004, "0ms"), (0.1234, "0.123ms"), (12.5, "12.5ms"), (999.9994, "999.999ms"), (1000, "1.000s"), (59_999.4, "59.999s"),
                                     (61_002, "1:01.002 (m:ss.mmm)"), (3_723_004, "1:02:03.004 (h:mm:ss.mmm)")] {
            #expect(NodeConsole.timeText(milliseconds) == text)
        }
        let trace = try self.lines(of: "function inner() { console.trace('at %d', 5, { a: 1 }); }\n(function outer() { inner(); })(); console.trace();", on: vm, lines)
        #expect(trace.count == 2 && lines.all[0].hasPrefix("2:"))
        #expect(trace[0].split(separator: "\n").prefix(3) == ["Trace: at 5 { a: 1 }", "    at inner (main.js:1:20)", "    at outer (main.js:2:21)"], "\(trace)")
        #expect(trace[1].hasPrefix("Trace\n    at main.js:2"), "\(trace)")
        #expect(try self.lines(of: "console.countReset('none'); console.clear()", on: vm, lines) == ["Warning: Count for 'none' does not exist"])
    }

    @Test("groups, counters, and default options in forks, rollbacks, and snapshots", arguments: [false, true])
    func savedState(gcStress: Bool) throws {
        let (vm, lines) = try makeVM(lazily: false)
        vm.heap.gcStress = gcStress
        #expect(try self.lines(of: "console.group('g'); console.count(); util.inspect.defaultOptions.depth = 0; console.log({ a: {} })", on: vm, lines) == ["g", "  default: 1", "  { a: {} }"])
        let script = "console.log({ a: [1] }); console.count(); console.group(); console.log(1); console.groupEnd(); console.groupEnd(); console.log(2);"
        let expected = ["  { a: [Array] }", "  default: 2", "    1", "2"]
        let checkpoint = try vm.checkpoint()
        let binder = NodeBuiltins.makeSnapshotHostBinder(extraFunctions: ["test.emit": { _, _, _ in .undefined }])
        let restored = try JSVM(snapshotData: try vm.serializeSnapshot(), options: SnapshotLoadOptions(hostBinder: binder))
        #expect(try self.lines(of: script, on: vm, lines) == expected)
        try vm.rollback(to: checkpoint)
        for (label, other) in [("rollback", vm), ("fork", try checkpoint.fork()), ("snapshot", restored)] {
            connect(other, lines)
            other.heap.gcStress = gcStress
            #expect(try self.lines(of: script, on: other, lines) == expected, "\(label)")
        }
    }

    @Test("the functions of console are lazy, scripts can replace them, and a VM without the modules keeps its own")
    func installation() throws {
        let (vm, lines) = try makeVM()
        #expect(try self.lines(of: "console.log(Object.keys(console).length, typeof console.table, console.log.name, console.hasOwnProperty('group'))", on: vm, lines) == ["19 function log true"])
        #expect(try self.lines(of: "console.warn = (...a) => console.log('w', ...a); console.assert(false, 1); delete console.log; console.log ?? console.info('none');", on: vm, lines) == ["w Assertion failed 1", "none"])
        #expect(vm.consoleOutput.count == 3)
        vm.keepsConsoleOutput = false
        _ = try self.lines(of: "console.info(1)", on: vm, lines)
        #expect(vm.consoleOutput.count == 3)

        let plain = JSVM()
        connect(plain, lines)
        #expect(try self.lines(of: "console.log({}, 'a'); console.error(1); console.log(typeof console.table)", on: plain, lines) == ["[object Object] a", "1", "undefined"])
        #expect(plain.consoleOutput == ["[object Object] a", "1", "undefined"])
        // A program can replace the global before a module installs its functions.
        let replaced = JSVM()
        _ = try replaced.evaluate("console = undefined")
        try NodeBuiltins.install(on: replaced)
        #expect(replaced.toDisplayString(try replaced.evaluate("typeof console")) == "undefined")
    }

    @Test("colors of console and of the text of uncaught errors")
    func colors() throws {
        let (vm, lines) = try makeVM()
        vm.consoleHasColors = { !$0 }
        #expect(try self.lines(of: "console.log(1, 'a', ['a']); console.log('a'); console.error(1); console.log('%s %d', 'a', 1); console.table([1]); console.dir('a')", on: vm, lines) == [
            "\u{1B}[33m1\u{1B}[39m a [ \u{1B}[32m'a'\u{1B}[39m ]", "a", "1", "a 1",
            "┌─────────┬────────┐\n│ (index) │ Values │\n├─────────┼────────┤\n│ 0       │ \u{1B}[33m1\u{1B}[39m      │\n└─────────┴────────┘", "\u{1B}[32m'a'\u{1B}[39m",
        ])
        #expect(NodeBuiltins.consoleText(of: try vm.evaluate("({ a: null })"), on: vm) == "{ a: \u{1B}[1mnull\u{1B}[22m }")
        vm.consoleHasColors = nil
        #expect(NodeBuiltins.consoleText(of: try vm.evaluate("({ a: null })"), on: vm) == "{ a: null }")
        #expect(NodeBuiltins.consoleText(of: try vm.evaluate("({ [Symbol.for('nodejs.util.inspect.custom')]() { throw 1; } })"), on: vm) == "[object Object]")
    }

    @Test("very deep values, errors in the middle, and very long texts")
    func limits() throws {
        let (vm, _) = try makeVM()
        func text(_ script: String) -> String {
            do { return vm.toDisplayString(try vm.evaluate(script)) } catch { return "error \(error)" }
        }
        let deep = "var o = {}; for (var i = 0; i < 20000; i++) o = { o }; var t = util.inspect(o, { depth: null }); "
        #expect(text(deep + "t.startsWith('{') && t.includes('[Object: Inspection interrupted prematurely. Maximum call stack size exceeded.]')") == "true")
        #expect(text("var a = []; for (var i = 0; i < 20000; i++) a = [a]; util.inspect(a, { depth: Infinity }).includes('[Array: Inspection interrupted')") == "true")
        // The state of the inspector after an error in a getter is the state before it.
        let afterError = text("""
            var shared = { s: 1 }, bad = { get x() { return { shared, y: { [util.inspect.custom]() { throw new RangeError("deep"); } } }; }, shared };
            var lines = util.inspect(bad, { getters: true }).split("\\n"); [lines[0], lines[1].slice(0, 49), lines.at(-2), lines.at(-1)].join("|")
            """)
        #expect(afterError == "{|  x: [Getter: <Inspection threw (RangeError: deep|  shared: { s: 1 }|}")
        #expect(text("try { util.inspect({ [util.inspect.custom]() { throw 5; } }) } catch (e) { e }") == "5")
        #expect(text("util.inspect('a'.repeat(3e6), { maxStringLength: null }).length") == "3000002")
        #expect(text("util.inspect(Array.from({ length: 2000 }, (_, i) => i), { maxArrayLength: null }).split(/,\\s+/).length") == "2000")
        // A function that uses `util.inspect` for itself again and again: the limit of nested calls or of the stack.
        #expect(text("class R { [util.inspect.custom](d, o, inspect) { return inspect({ r: new R() }, o); } }; try { util.inspect(new R()).includes('Inspection interrupted') } catch (e) { e.name === 'RangeError' }") == "true")
    }
}
