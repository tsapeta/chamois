import CChamoisABI
import Chamois
import Testing

// Builtins that make strings from the bytes of other strings (`WTF8Builder`): joins, templates, trim,
// repeat, case, and normalize, also with lone surrogates. The expected string comes from Node.js.
private let stringBytesScript = #"""
    (function () {
      var hi = "\ud83d", lo = "\ude00", face = "😀", lone = "\ud800";
      function units(s) { var r = []; for (var i = 0; i < s.length; i++) { var c = s.charCodeAt(i); r.push(c > 126 || c < 32 ? c.toString(16) : s[i]); } return r.join("."); }
      var out = [];
      function add(name, s) { out.push(name + "=" + units(s) + (s === face ? "!" : "")); }
      // 1. Joins and templates of the two halves of a surrogate pair, and of lone surrogates.
      add("join", [hi, lo].join("")); add("join1", [lone].join()); add("join2", ["", lo, hi, lo, hi].join("")); add("sep", ["a", "b", "c"].join(lone));
      add("sepPair", [hi, "b"].join(lo)); add("sepPair2", ["a" + hi, lo + "b"].join("-")); add("split", face.split("").join("")); add("reversed", face.split("").reverse().join(""));
      add("chars", "Zażółć 😀 gęślą".split("").join("")); add("reverse", "Kraków".split("").reverse().join("")); add("tpl", `${hi}${lo}`); add("tpl2", `<${lone}|${face}${lo}>`);
      add("toString", [hi, [lo, face], null, undefined, lone].toString()); add("String", String([lone])); add("StringObject", String(new String(hi)) + lo); add("map", [hi, lo].map(String).join(""));
      add("concat", "".concat([hi], [lo])); add("coerce", `${[hi]}${{ toString: function () { return lo; } }}`);
      // 2. Elements of all types, in the order of the conversions.
      var log = [];
      function part(name, value) { return { toString: function () { log.push(name); for (var i = 0, junk = []; i < 30; i++) junk.push({ i: name + i }); return value; } }; }
      add("types", [1, -0, 1.5, 1e21, 1e-7, NaN, Infinity, true, false, null, undefined, 12n, "é", [1, [2, 3]], {}, , 7].join("ą"));
      add("order", [part("a", "ż"), part("b", hi), part("c", lo), part("d", 5)].join(part("sep", "")));
      out.push(log.join(""));
      function error(f) { try { return "none:" + f(); } catch (e) { return e.name; } }
      out.push(error(function () { return [Symbol("x")].join("é"); }), error(function () { return ["é"].join(Symbol("x")); }), error(function () { return `é${Symbol("x")}`; }),
        error(function () { return ["é", { toString: function () { throw new RangeError("no"); } }].join(); }), error(function () { return [{ toString: function () { return {}; }, valueOf: function () { return {}; } }, "é"].join(); }));
      var growing = ["é", { toString: function () { growing.push("late"); return "g"; } }, "z"]; add("growing", growing.join("ü")); add("growing2", growing.join("ü"));
      // 3. trim, trimStart, and trimEnd with each white space, and with code points that have similar bytes.
      var spaces = "\t\n\v\f\r \u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff";
      var others = ["\u200b", "\u180e", "\u0085", "\u00a1", "\u2010", "\u202e", "\u3001", "\ufefe", "\u0160", "à", "\u2060", lone, lo, face, "a"];
      add("trim", (spaces + "é" + spaces + "b" + spaces).trim()); add("trimStart", (spaces + "é ").trimStart()); add("trimEnd", (" é" + spaces).trimEnd()); add("trimAll", spaces.trim() + spaces.trimStart() + spaces.trimEnd());
      for (var i = 0; i < others.length; i++) add("t" + i, (spaces + others[i] + spaces).trim() + "|" + (others[i] + " ").trimEnd() + "|" + (" " + others[i]).trimStart() + "|" + others[i].trim());
      add("trimObject", String.prototype.trim.call({ toString: function () { return "\u00a0é\u3000"; } })); out.push(error(function () { return String.prototype.trim.call(null); }));
      // 4. repeat, case, and normalize.
      add("repeat", (lo + hi).repeat(3)); add("repeat2", lone.repeat(2)); add("repeat3", "é".repeat(5) + "é".repeat(0)); out.push(error(function () { return "é".repeat(-1); }), error(function () { return "é".repeat(Infinity); }));
      add("upper", (lone + "aß" + lo + "é").toUpperCase()); add("lower", ("ΑΣ" + lone + "ΣΑ ΑΣ" + hi + "É").toLowerCase()); add("upper2", (face + "ﬁż").toUpperCase());
      add("nfc", ("e\u0301" + lone + "\u0301e\u0301").normalize()); add("nfd", (hi + "é").normalize("NFD")); add("nfkc", ("ﬁ" + lo).normalize("NFKC")); add("nfkd", "ﬁé".normalize("NFKD"));
      // 5. Equal strings have equal bytes: they are the same key.
      var keys = new Map(); keys.set(face, 1); keys.set([hi, lo].join(""), 2); keys.set(`${hi}${lo}`, 3); keys.set((lo + hi).repeat(2).slice(1, 3), 4); keys.set((" " + hi + lo).trim(), 5);
      out.push(keys.size + ":" + keys.get(face));
      return out.join("\n");
    })();
    """#

private let stringBytesExpected = #"""
    join=d83d.de00!
    join1=d800
    join2=de00.d83d.de00.d83d
    sep=a.d800.b.d800.c
    sepPair=d83d.de00.b
    sepPair2=a.d83d.-.de00.b
    split=d83d.de00!
    reversed=de00.d83d
    chars=Z.a.17c.f3.142.107. .d83d.de00. .g.119.15b.l.105
    reverse=w.f3.k.a.r.K
    tpl=d83d.de00!
    tpl2=<.d800.|.d83d.de00.de00.>
    toString=d83d.,.de00.,.d83d.de00.,.,.,.d800
    String=d800
    StringObject=d83d.de00!
    map=d83d.de00!
    concat=d83d.de00!
    coerce=d83d.de00!
    types=1.105.0.105.1...5.105.1.e.+.2.1.105.1.e.-.7.105.N.a.N.105.I.n.f.i.n.i.t.y.105.t.r.u.e.105.f.a.l.s.e.105.105.105.1.2.105.e9.105.1.,.2.,.3.105.[.o.b.j.e.c.t. .O.b.j.e.c.t.].105.105.7
    order=17c.d83d.de00.5
    sepabcd
    TypeError
    TypeError
    TypeError
    RangeError
    TypeError
    growing=e9.fc.g.fc.z
    growing2=e9.fc.g.fc.z.fc.l.a.t.e
    trim=e9.9.a.b.c.d. .a0.1680.2000.2001.2002.2003.2004.2005.2006.2007.2008.2009.200a.2028.2029.202f.205f.3000.feff.b
    trimStart=e9. 
    trimEnd= .e9
    trimAll=
    t0=200b.|.200b.|.200b.|.200b
    t1=180e.|.180e.|.180e.|.180e
    t2=85.|.85.|.85.|.85
    t3=a1.|.a1.|.a1.|.a1
    t4=2010.|.2010.|.2010.|.2010
    t5=202e.|.202e.|.202e.|.202e
    t6=3001.|.3001.|.3001.|.3001
    t7=fefe.|.fefe.|.fefe.|.fefe
    t8=160.|.160.|.160.|.160
    t9=e0.|.e0.|.e0.|.e0
    t10=2060.|.2060.|.2060.|.2060
    t11=d800.|.d800.|.d800.|.d800
    t12=de00.|.de00.|.de00.|.de00
    t13=d83d.de00.|.d83d.de00.|.d83d.de00.|.d83d.de00
    t14=a.|.a.|.a.|.a
    trimObject=e9
    TypeError
    repeat=de00.d83d.de00.d83d.de00.d83d
    repeat2=d800.d800
    repeat3=e9.e9.e9.e9.e9
    RangeError
    RangeError
    upper=d800.A.S.S.de00.c9
    lower=3b1.3c2.d800.3c3.3b1. .3b1.3c2.d83d.e9
    upper2=d83d.de00.F.I.17b
    nfc=e9.d800.301.e9
    nfd=d83d.e.301
    nfkc=f.i.de00
    nfkd=f.i.e.301
    1:5
    """#

// Strings with different bytes that Swift compares as equal (canonical equivalence): "\u{e9}" and "e\u{301}"
// are different JavaScript strings (`UTF8Key`). The expected string comes from Node.js.
private let equivalentStringsScript = #"""
    (function () {
      var a = "\u00e9", b = "e\u0301", out = [];
      function units(s) { return String(s).split("").map(function (c) { var n = c.charCodeAt(0); return n > 126 ? n.toString(16) : c; }).join(""); }
      function add(name) { out.push(name + "=" + Array.prototype.slice.call(arguments, 1).map(units).join(" ")); }
      // 1. String constants, property names, and function names.
      var o = { "\u00e9": 1, "e\u0301": 2, x: 3 }; o[a] += 10; o[b] += 20;
      add("constants", a.length, b.length, a === b, a < b, "\u00e9x", "e\u0301x"); add("object", o["\u00e9"], o["e\u0301"], Object.keys(o), JSON.stringify(o));
      var f = { "\u00e9f": function () {}, "e\u0301f": function () {} }; add("names", f["\u00e9f"].name, f["e\u0301f"].name);
      // 2. Lists of keys: for in, rest, Reflect.ownKeys, proxies, assign, and spread.
      var keys = []; for (var k in o) keys.push(k); add("for in", keys);
      var child = Object.create(o); child["e\u0301"] = 1; child["o\u0308"] = 1; o["\u00f6"] = 1; keys = []; for (k in child) keys.push(k); add("for in, prototype", keys);
      var { "\u00e9": first, ...rest } = o; add("rest", first, JSON.stringify(rest));
      var proxy = new Proxy({}, { ownKeys: function () { return [a, b]; }, getOwnPropertyDescriptor: function (t, k) { return { value: k.length, enumerable: true, configurable: true }; }, get: function (t, k) { return k.length; } });
      add("proxy", Reflect.ownKeys(proxy), JSON.stringify(Object.assign({}, proxy)), JSON.stringify({ ...proxy })); keys = []; for (k in proxy) keys.push(k); add("for in, proxy", keys);
      var { [b]: second, ...others } = proxy; add("rest, proxy", second, JSON.stringify(others));
      // 3. Collections, symbols, and switch.
      add("collections", new Set([a, b, a]).size, new Map([[a, 1], [b, 2]]).get(b), [a, b].indexOf(b), [a, b].includes("e\u0301"));
      add("symbols", Symbol.for(a) === Symbol.for(b), Symbol.keyFor(Symbol.for(a)), Symbol.keyFor(Symbol.for(b)), Symbol.for("\u00e9") === Symbol.for(a));
      function kind(s) { switch (s) { case "\u00e9": return 1; case "e\u0301": return 2; case "\u00f6": return 3; case "o\u0308": return 4; default: return 0; } }
      add("switch", kind(a), kind(b), kind("\u00f6"), kind("o\u0308"), kind("e"));
      // 4. Regular expressions with the same flags.
      var r1 = new RegExp(a), r2 = new RegExp(b); add("regexp", r1.test(a), r1.test(b), r2.test(a), r2.test(b), r1.source, r2.source, /\u00e9/.test(b), "e\u0301\u00e9".replace(/\u00e9/, "-"), "\u00e9e\u0301".replace(new RegExp(b), "-"));
      // 5. JSON with a list of keys and with a reviver.
      add("stringify", JSON.stringify(o, [b]), JSON.stringify(o, [a, b, a]));
      add("parse", JSON.stringify(JSON.parse('{"\u00e9":1,"e\u0301":[2,3],"o":{"o\u0308":4,"\u00f6":5}}', function (k, v) { return typeof v === "number" ? k.length + ":" + v : v; })));
      // 6. Code that is compiled at run time.
      add("Function", Function("return '" + a + "'")(), Function("return '" + b + "'")(), (0, eval)("'" + a + "'"), (0, eval)("'" + b + "'"), (0, eval)("['\u00e9', 'e\u0301'].join('|')"));
      return out.join("\n");
    })();
    """#

private let equivalentStringsExpected = #"""
    constants=1 2 false false e9x e301x
    object=11 22 e9,e301,x {"e9":11,"e301":22,"x":3}
    names=e9f e301f
    for in=e9,e301,x
    for in, prototype=e301,o308,e9,x,f6
    rest=11 {"e301":22,"x":3,"f6":1}
    proxy=e9,e301 {"e9":1,"e301":2} {"e9":1,"e301":2}
    for in, proxy=e9,e301
    rest, proxy=2 {"e9":1}
    collections=2 2 1 true
    symbols=false e9 e301 true
    switch=1 2 3 4 0
    regexp=true false false true e9 e301 false e301- e9-
    stringify={"e301":22} {"e9":11,"e301":22}
    parse={"e9":"1:1","e301":["1:2","1:3"],"o":{"o308":"2:4","f6":"1:5"}}
    Function=e9 e301 e9 e301 e9|e301
    """#

@Suite("String Bytes")
struct StringBytesTests {
    @Test("join, templates, trim, repeat, case, and normalize of non-ASCII strings match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        try check(stringBytesScript, stringBytesExpected, moduleName: "stringbytes.js")
    }

    @Test("canonically equivalent strings are different constants, keys, symbols, and patterns (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func equivalentStringsMatchNode() throws {
        try check(equivalentStringsScript, equivalentStringsExpected, moduleName: "equivalentstrings.js")
    }

    private func check(_ script: String, _ expected: String, moduleName: String) throws {
        let bytecode = try JSCompiler.compile(script, moduleName: moduleName)
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.dynamicCodeCompiler = .javaScript
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: moduleName)
                    : try vm.loadModule(bytecode, sourceURL: moduleName)
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    // Node.js has no `Iterator.prototype.join`, so the test compares it with `Array.prototype.join`.
    @Test("Iterator.prototype.join gives the same string as Array.prototype.join")
    func iteratorJoinMatchesArrayJoin() throws {
        let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
        vm.heap.gcStress = true
        let result = try vm.evaluate(#"""
            (function () {
              var lists = [[], ["é"], [null, "é", undefined, "\ud83d", "\ude00"], ["\ude00", 1.5, true, { toString: function () { return ["ż", "x"].join("\ud83d"); } }]];
              var separators = [undefined, "", "é", "\ud83d", "\ude00", 0];
              var wrong = [];
              lists.forEach(function (list, i) {
                separators.forEach(function (separator, j) { if (list.values().join(separator) !== list.join(separator)) wrong.push(i + ":" + j); });
              });
              return wrong.join(" ") + "|" + (lists[2].values().join("") === "é😀");
            })();
            """#)
        #expect(vm.readString(result) == "|true")
    }
}
