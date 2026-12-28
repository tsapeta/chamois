import CChamoisABI
import Chamois
@testable import ChamoisVM
import Testing

// Reads and writes that use the property caches of the VM after a miss in the caches of the instruction
// (`LLP 0003#element-reads-without-a-property` and `LLP 0003#pic-invalidation-and-epochs`): `length`,
// getters on far prototypes, reads past the end of arrays and strings, number keys, and new fields in
// the overflow array. The expected string comes from Node.js.
private let propertyCacheScript = #"""
    (function () {
    const out = [];
    const N = 160;
    function runs(n, f) { let last, count = 0; const parts = []; for (let i = 0; i < n; i++) { let v; try { v = String(f(i)); } catch (e) { v = e.name; } if (v === last) count++; else { if (count) parts.push(last + "*" + count); last = v; count = 1; } } parts.push(last + "*" + count); return parts.join(" "); }
    function t(name, f) { out.push(name + ": " + f()); }
    const lens = (o) => o.length;
    t("length of plain objects", () => { const os = [{ length: 1 }, { a: 1, length: 2 }, { a: 1, b: 2 }, Object.create({ length: 3 }), Object.create(null), { get length() { return this.n; }, n: 4 }]; const o5 = { a: 1 }; for (let i = 0; i < 12; i++) o5["k" + i] = i; o5.length = 5; os.push(o5); return runs(N, (i) => { let s = ""; for (const o of os) s += lens(o) + ","; return s; }); });
    t("length that changes", () => { const o = { a: 1 }; return runs(N, (i) => { if (i === 20) o.length = 7; if (i === 40) delete o.length; if (i === 60) Object.defineProperty(o, "length", { get() { return "g" + this.a; }, configurable: true }); if (i === 80) o.a = 2; if (i === 100) Object.setPrototypeOf(o, { length: 8 }); if (i === 120) delete o.length; if (i === 140) Object.setPrototypeOf(o, null); return o.length; }); });
    class Base { get length() { return this.items.length; } get size() { return "s" + this.items.length; } get self() { return this; } get [Symbol.toStringTag]() { return "T" + this.items.length; } }
    class Mid extends Base {} class Low extends Mid { constructor(n) { super(); this.items = new Array(n).fill(0); } }
    t("inherited getters", () => { const a = new Low(3), b = new Low(5), c = new Mid(); c.items = "ab"; return runs(N, (i) => { const o = i % 40 < 20 ? a : i % 40 < 30 ? b : c; return lens(o) + o.size + (o.self === o) + o[Symbol.toStringTag] + Object.prototype.toString.call(o); }); });
    t("inherited getters that change", () => { class A { get v() { return "a" + this.k; } } class B extends A {} class C extends B {} const o = new C(); o.k = 1; return runs(N, (i) => { if (i === 20) Object.defineProperty(A.prototype, "v", { get() { return "x" + this.k; }, configurable: true }); if (i === 40) Object.defineProperty(B.prototype, "v", { get() { return "b" + this.k; }, configurable: true }); if (i === 60) Object.defineProperty(B.prototype, "v", { value: "data", configurable: true, writable: true }); if (i === 80) delete B.prototype.v; if (i === 100) Object.setPrototypeOf(B.prototype, { get v() { return "new" + this.k; } }); if (i === 120) Object.setPrototypeOf(C.prototype, null); return o.v; }); });
    t("inherited getters in a large prototype", () => { const p = {}; for (let i = 0; i < 20; i++) p["m" + i] = i; Object.defineProperty(p, "late", { get() { return "late" + this.id; } }); Object.defineProperty(p, "bad", { get() { throw new TypeError("bad"); } }); Object.defineProperty(p, "only", { set(v) {} }); const o1 = Object.create(p), o2 = Object.create(Object.create(Object.create(p))); o1.id = 1; o2.id = 2; return runs(N, (i) => { const o = i % 30 < 15 ? o1 : o2; let r = o.late + o.only; if (i % 30 > 12) r += o.bad; return r; }); });
    t("new fields on literals and JSON objects", () => { let sum = ""; return runs(N, (i) => { const o = i % 32 < 16 ? { a: 1, b: 2 } : JSON.parse('{"a":1,"b":2}'); o.seen = i % 16; o.d = 0.5 + (i & 1); o.s = "s" + (i % 4); o.e = [i & 3]; o.f = null; o.g = undefined; o.h = true; o.i = -0; o.j = 1e300; o.k = () => o; o.l = o; o.m = 13; return Object.keys(o).join("") + (o.l === o) + (o.k() === o) + o.d % 1 + o.m + o.j + Object.is(o.i, -0) + o.e.length; }); });
    t("new fields on old objects", () => { const list = []; for (let i = 0; i < 3000; i++) list.push(i % 2 ? { a: i } : JSON.parse('{"a":' + i + "}")); for (const o of list) { o.next = { v: o.a * 2 }; o.w = o.a + 0.5; } for (const o of list) { o.late = [o.a]; o.later = "x" + o.a; for (let j = 0; j < 9; j++) o["f" + j] = { j }; } let s = 0; for (const o of list) s += o.next.v + o.w + o.late[0] + o.later.length + o.f8.j; return s; });
    t("new fields and setters", () => { const p = {}, log = []; const r = runs(N, (i) => { if (i === 40) Object.defineProperty(p, "x", { set(v) { log.push(v); }, get() { return "acc"; }, configurable: true }); if (i === 60) Object.defineProperty(p, "x", { value: "ro", writable: false, configurable: true }); if (i === 80) Object.defineProperty(p, "x", { value: "rw", writable: true, configurable: true }); if (i === 100) delete p.x; const o = Object.create(p); o.a = 1; o.b = 2; o.c = 3; o.d = 4; o.e = 5; o.x = i % 8; return Object.keys(o).join("") + (typeof o.x); }); return r + " " + log.length; });
    t("new fields and strict mode", () => { "use strict"; return runs(N, (i) => { const o = { a: 1 }; o.b = 1; if (i % 40 === 20) Object.preventExtensions(o); if (i % 40 === 30) Object.freeze(o); if (i % 40 === 35) Object.seal(o); o.c = 2; return Object.keys(o).join("") + o.c; }); });
    t("new fields on Object.prototype setters", () => { const seen = []; const r = runs(N, (i) => { if (i === 50) Object.defineProperty(Object.prototype, "zz", { set(v) { seen.push(v); }, configurable: true }); if (i === 90) delete Object.prototype.zz; const o = { a: 1 }; o.zz = i; return Object.keys(o).join("") + (i > 3 ? typeof o.zz : ""); }); return r + " " + seen.length; });
    t("fields in constructors", () => { function F(n) { this.a = 1; this.b = 2; this.c = 3; this.d = 4; this.e = 5; this.f = 6; this.g = 7; this.h = 8; this.i = 9; if (n) this.j = n; } class G extends F { constructor(n) { super(n); this.k = 11; this.l = 12; this.m = n; } } return runs(N, (i) => { const f = new F(i % 7), g = new G(i % 3); f.extra = 1; g.extra = 2; return Object.keys(f).join("") === "abcdefghi" + (i % 7 ? "j" : "") + "extra" && Object.keys(g).join("") === "abcdefghi" + (i % 3 ? "j" : "") + "klmextra" && g.m === i % 3; }); });
    t("deleted and added again", () => runs(N, (i) => { const o = { a: 1 }; o.b = 1; o.c = 2; o.d = 3; delete o.c; o.c = "again"; delete o.a; o.a = i % 5; return Object.keys(o).join("") + o.c; }));
    const at = (a, i) => a[i];
    t("array reads without an element", () => { const a = [1, 2, 3], holes = [1, , 3], doubles = [0.5, 1.5], empty = [], named = [1]; named.foo = 1; named[-1] = "neg"; named["1.5"] = "frac"; const keys = [3, 4, -1, 1.5, -0, 1e10, 2 ** 31, 2 ** 32, NaN, Infinity, 1]; return runs(N, (i) => { let s = ""; for (const k of keys) s += [at(a, k), at(holes, k), at(doubles, k), at(empty, k), at(named, k)] + ";"; return s + a[a.length - 1] + empty[empty.length - 1]; }); });
    t("array prototypes with elements", () => { const a = [1, , 3], e = []; const read = () => at(a, 1) + "," + at(a, 5) + "," + at(a, -1) + "," + at(e, 0) + "," + at(e, e.length - 1) + "," + at("ab", 5) + "," + at("ab", -1); return runs(N * 2, (i) => { switch (i) { case 20: Array.prototype.extra = 1; break; case 40: Array.prototype[5] = "p5"; break; case 60: delete Array.prototype[5]; break; case 80: Object.prototype[1] = "o1"; break; case 100: Object.defineProperty(Object.prototype, "-1", { get() { return typeof this; }, configurable: true }); break; case 120: delete Object.prototype[1]; break; case 140: delete Object.prototype[-1]; break; case 160: delete Array.prototype.extra; break; case 180: String.prototype[5] = "s5"; break; case 200: delete String.prototype[5]; break; case 220: Object.setPrototypeOf(e, { 0: "zero", "-1": "minus" }); break; case 240: Object.setPrototypeOf(e, Array.prototype); break; case 260: Object.setPrototypeOf(Array.prototype, { 0: "ap0" }); break; case 280: Object.setPrototypeOf(Array.prototype, Object.prototype); } return read(); }); });
    t("string reads without a character", () => { const s = ["abc", "", "żółć", "a😀", "x".repeat(40), new String("ab")]; return runs(N, (i) => s.map((x) => JSON.stringify([at(x, 2), at(x, 3), at(x, -1), at(x, 0.5), at(x, 1e9), at(x, x.length)])).join(";")); });
    t("writes after reads past the end", () => { const a = []; return runs(60, (i) => { const before = at(a, i); a[i] = i; if (i === 30) a.length = 10; return (before === undefined) + "" + (at(a, a.length) === undefined); }); });
    t("number keys", () => { const o = {}, p = Object.create({ 5: "five", get 6() { return "six" + this[7]; } }); p[7] = "own"; return runs(N, (i) => { const k = i % 16; if (i < 16) o[k] = k * 2; if (i === 64) delete o[3]; if (i === 80) o["3"] = "str"; if (i === 96) Object.defineProperty(o, 4, { get() { return "get" + this[5]; } }); return [at(o, 3), at(o, 4), at(o, "5"), at(o, 99), at(o, -1), at(o, -0), at(p, 5), at(p, 6), at(p, 7), at(p, 8)]; }); });
    t("many number keys", () => { let bad = 0; for (let r = 0; r < 3; r++) { const o = {}; for (let i = 0; i < 2600; i += 1 + r) o[i - 40] = i; for (let i = 0; i < 2600; i += 1 + r) { if (o[i - 40] !== i || o[String(i - 40)] !== i) bad++; o[i - 40] = -i; } for (let i = 0; i < 2600; i += 1 + r) { if (o[i - 40] !== -i || o[i + 5000] !== undefined) bad++; } } return bad; });
    t("number keys on other values", () => { const f = function () {}, m = new Map(), d = new Date(0); class K {} const list = [f, m, d, K, new K(), (function () { return arguments; })(1, 2), new Error("e"), /x/]; for (const v of list) { v[2] = "two"; v[-3] = "minus"; } return runs(N, (i) => list.map((v) => at(v, 2) + at(v, -3) + at(v, 1) + at(v, 9)).join()); });
    t("number keys in strict mode", () => { "use strict"; const o = Object.freeze({ 1: 1 }), q = { get 2() { return 2; } }, log = []; const r = runs(N, (i) => { const k = i % 4; if (k === 0) o[1] = 2; if (k === 1) o[5] = 2; if (k === 2) q[2] = 3; return at(o, 1) + "" + at(o, 5) + at(q, 2); }); return r; });
    t("random operations", () => {
      let seed = 12345, hash = 0; const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 8) % n; };
      const add = (v) => { const s = typeof v === "object" && v !== null ? "o" + v.tag : String(v); for (let i = 0; i < s.length; i++) hash = (Math.imul(hash, 31) + s.charCodeAt(i)) | 0; };
      const names = ["length", "a", "b", "c", "d", "e", "f", "g", "h", "tag", "x1", "x2", "x3"], keys = [0, 1, 2, 7, 40, 1025, 2049, -1, -7, 1.5, ...names];
      const top = {}, mid = Object.create(top), low = Object.create(mid);
      const make = [() => ({}), () => ({ a: 1, b: 2 }), () => JSON.parse('{"tag":1,"x":[1]}'), () => Object.create(low), () => Object.create(mid), () => Object.create(null), () => [1, , 3], () => Object.create(top, { a: { get() { return "own" + this.b; }, set(v) { this.b = v; }, configurable: true, enumerable: true } })];
      const pool = make.map((f) => f());
      for (let i = 0; i < 6000; i++) {
        const oi = rnd(pool.length), o = pool[oi], k = keys[rnd(keys.length)];
        switch (rnd(16)) {
          case 0: pool[oi] = make[oi](); break;
          case 1: delete o[k]; break;
          case 2: { const p = [top, mid, low][rnd(3)]; if (rnd(2)) Object.defineProperty(p, k, { get() { return "get" + k + (k === "d" ? "" : this.d); }, set(v) { hash ^= i; }, configurable: true }); else p[k] = i; break; }
          case 3: { const p = [top, mid, low][rnd(3)]; delete p[k]; break; }
          case 4: case 5: case 6: case 7: case 8: if (oi !== 6 || k !== "length") o[k] = rnd(4) === 0 ? { tag: i } : rnd(2) ? i / 4 : "s" + i; break;
          case 9: add(o.length); add(o.a); add(o.d); break;
          case 10: o.d = i; o.x1 = "x" + i; break;
          case 11: add(Object.keys(o).join()); break;
          default: add(o[k]);
        }
      }
      return hash + " " + pool.map((o) => Object.keys(o).length);
    });
    return out.join("\n");
    })()
    """#

private let propertyCacheExpected = #"""
    length of plain objects: 1,2,undefined,3,undefined,4,5,*160
    length that changes: undefined*20 7*20 undefined*20 g1*20 g2*40 8*20 undefined*20
    inherited getters: 3s3trueT3[object T3]*20 5s5trueT5[object T5]*10 2s2trueT2[object T2]*10 3s3trueT3[object T3]*20 5s5trueT5[object T5]*10 2s2trueT2[object T2]*10 3s3trueT3[object T3]*20 5s5trueT5[object T5]*10 2s2trueT2[object T2]*10 3s3trueT3[object T3]*20 5s5trueT5[object T5]*10 2s2trueT2[object T2]*10
    inherited getters that change: a1*20 x1*20 b1*20 data*20 x1*20 new1*20 undefined*40
    inherited getters in a large prototype: late1undefined*13 TypeError*17 late1undefined*13 TypeError*17 late1undefined*13 TypeError*17 late1undefined*13 TypeError*17 late1undefined*13 TypeError*17 late1undefined*10
    new fields on literals and JSON objects: abseendsefghijklmtruetrue0.5131e+300true1*160
    new fields on old objects: 18033390
    new fields and setters: abcdexnumber*40 abcdestring*40 abcdexnumber*80 20
    new fields and strict mode: abc2*20 TypeError*1 abc2*9 TypeError*1 abc2*4 TypeError*1 abc2*24 TypeError*1 abc2*9 TypeError*1 abc2*4 TypeError*1 abc2*24 TypeError*1 abc2*9 TypeError*1 abc2*4 TypeError*1 abc2*24 TypeError*1 abc2*9 TypeError*1 abc2*4 TypeError*1 abc2*4
    new fields on Object.prototype setters: azz*4 azznumber*46 aundefined*40 azznumber*70 40
    fields in constructors: true*160
    deleted and added again: bdcaagain*160
    array reads without an element: ,,,,;,,,,;,,,,neg;,,,,frac;1,1,0.5,,1;,,,,;,,,,;,,,,;,,,,;,,,,;2,,1.5,,;3undefined*160
    array prototypes with elements: undefined,undefined,undefined,undefined,undefined,undefined,undefined*40 undefined,p5,undefined,undefined,undefined,undefined,undefined*20 undefined,undefined,undefined,undefined,undefined,undefined,undefined*20 o1,undefined,undefined,undefined,undefined,undefined,undefined*20 o1,undefined,object,undefined,object,undefined,object*20 undefined,undefined,object,undefined,object,undefined,object*20 undefined,undefined,undefined,undefined,undefined,undefined,undefined*40 undefined,undefined,undefined,undefined,undefined,s5,undefined*20 undefined,undefined,undefined,undefined,undefined,undefined,undefined*20 undefined,undefined,undefined,zero,minus,undefined,undefined*20 undefined,undefined,undefined,undefined,undefined,undefined,undefined*20 undefined,undefined,undefined,ap0,undefined,undefined,undefined*20 undefined,undefined,undefined,undefined,undefined,undefined,undefined*40
    string reads without a character: ["c",null,null,null,null,null];[null,null,null,null,null,null];["ł","ć",null,null,null,null];["\ude00",null,null,null,null,null];["x","x",null,null,null,null];[null,null,null,null,null,null]*160
    writes after reads past the end: truetrue*60
    number keys: ,,,,,0,five,sixown,own,*3 6,,,,,0,five,sixown,own,*1 6,8,,,,0,five,sixown,own,*1 6,8,10,,,0,five,sixown,own,*59 ,8,10,,,0,five,sixown,own,*16 str,8,10,,,0,five,sixown,own,*16 str,get10,10,,,0,five,sixown,own,*64
    many number keys: 0
    number keys on other values: twominusundefinedundefined,twominusundefinedundefined,twominusundefinedundefined,twominusundefinedundefined,twominusundefinedundefined,twominus2undefined,twominusundefinedundefined,twominusundefinedundefined*160
    number keys in strict mode: TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1 TypeError*3 1undefined2*1
    random operations: -195366021 3,5,3,1,4,1,13,8
    """#

@Suite("Property Caches")
struct PropertyCacheTests {
    @Test("reads and writes through the caches of the VM (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(propertyCacheScript, moduleName: "propertycache.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "propertycache.js")
                    : try vm.loadModule(bytecode, sourceURL: "propertycache.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), propertyCacheExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("a rollback removes the atoms and the shapes that the caches know")
    func rollback() throws {
        for (jit, gcStress) in [(false, false), (true, false), (false, true)] {
            let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = jit
            vm.heap.gcStress = gcStress
            try vm.evaluate(#"""
                class Base { get tag() { return "tag" + this.id; } }
                class Mid extends Base {}
                class Leaf extends Mid { constructor(id) { super(); this.id = id; } }
                const leaf = new Leaf(1), list = [1, 2, 3], text = "abc";
                function read(o, k) { return o[k]; }
                function write(o, k, v) { o[k] = v; }
                function many(o, names) { for (const n of names) o[n] = n; return Object.keys(o).join(); }
                function deep(o) { return o.tag; }
                function probe(prefix) {
                  const out = [], map = {}, names = [];
                  for (let i = 0; i < 12; i++) names.push(prefix + i);
                  for (let r = 0; r < 30; r++) {
                    for (let i = 500; i < 520; i++) { write(map, i, prefix + i); out[0] = read(map, i); }
                    out[1] = [read(list, 5), read(list, -1), read(text, 7), read(leaf, 9)].join();
                    out[2] = many({}, names);
                    out[3] = deep(leaf);
                  }
                  return out.join("|");
                }
                """#)
            let checkpoint = try vm.checkpoint()
            for round in 0..<3 {
                let name = "p\(round)_"
                let names = (0..<12).map { name + String($0) }.joined(separator: ",")
                // New names first, so that the atoms and the shapes get other numbers in each round.
                try vm.evaluate("for (let i = 0; i < \(round * 7); i++) ({})['other' + i] = i; String.prototype.extra\(round) = 1;")
                #expect(vm.readString(try vm.evaluate("probe('\(name)')")) == "\(name)519|,,,|\(names)|tag1")
                try vm.evaluate("Object.defineProperty(Base.prototype, 'tag', { get() { return 'new' + this.id; } });")
                try vm.evaluate("String.prototype[7] = 's'; Array.prototype[5] = 'a'; Object.prototype[9] = 'o'; Object.prototype[-1] = 'm';")
                #expect(vm.readString(try vm.evaluate("probe('\(name)')")) == "\(name)519|a,m,s,o|\(names)|new1")
                try vm.rollback(to: checkpoint)
            }
        }
    }

    @Test("reads past the end of arrays and strings make no atoms")
    func absentIndexesMakeNoAtoms() throws {
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        try vm.evaluate(#"""
            function scan(list, text, n) {
              let absent = 0;
              for (let i = 0; i < n; i++) {
                if (list[i] === undefined) absent++;
                if (list[-1 - i] === undefined) absent++;
                if (text[i] === undefined) absent++;
              }
              return absent;
            }
            scan([1, 2], "ab", 10);
            """#)
        let before = vm.atomTable.count
        #expect(try vm.evaluate("scan([1, 2], 'ab', 20000)").asNumber == 59_996)
        #expect(vm.atomTable.count - before < 100)
    }
}
