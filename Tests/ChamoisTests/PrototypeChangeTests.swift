import CChamoisABI
import Chamois
import Testing

// Objects, arrays, functions, and prototypes that get a different prototype after the property caches
// know the old one (`JSVM.invalidatePICsAfterPrototypeChange`), and the `Math` functions that the
// interpreter runs in C. The expected string comes from Node.js.
private let prototypeChangeScript = #"""
    (function () {
    const out = [];
    const t = (name, f) => { let r; try { r = f(); } catch (e) { r = "throws " + e.name; } out.push(name + " => " + String(r)); };
    // Runs `step(i)` often enough for caches and compiled code, and joins the different results in order.
    const runs = (n, step) => { const r = []; let last; for (let i = 0; i < n; i++) { const v = String(step(i)); if (v !== last) r.push(i + ":" + v); last = v; } return r.join(" "); };
    const N = 120;
    t("own object gets a prototype", () => { const p = { a: 1 }, q = { a: 2, b: 3 }, o = {}; Object.setPrototypeOf(o, p); return runs(N, (i) => { if (i === 60) Object.setPrototypeOf(o, q); if (i === 90) Object.setPrototypeOf(o, null); return o.a + "," + o.b; }); });
    t("prototype gets a prototype", () => { const top = { a: 1 }, mid = Object.create(top), o = Object.create(mid), other = Object.create(mid); other.z = 1; return runs(N, (i) => { if (i === 50) Object.setPrototypeOf(mid, { a: 2, b: 4 }); if (i === 80) Object.setPrototypeOf(mid, null); return [o.a, o.b, other.a, other.b, "a" in o].join(); }); });
    t("third level", () => { const l3 = { a: 1 }, l2 = Object.create(l3), l1 = Object.create(l2), o = Object.create(l1); return runs(N, (i) => { if (i === 40) Object.setPrototypeOf(l2, { b: 5 }); if (i === 70) Object.setPrototypeOf(l1, { a: 7 }); if (i === 100) Object.setPrototypeOf(o, l3); return o.a + "," + o.b; }); });
    t("holder used first as receiver", () => { const p = { m() { return "p"; } }, q = { m() { return "q"; } }, mid = Object.create(p), o = Object.create(mid); return runs(N, (i) => { const a = mid.m(), b = o.m(); if (i === 60) Object.setPrototypeOf(mid, q); return a + b + mid.m() + o.m(); }); });
    t("methods", () => { class A { m() { return "A"; } } class B extends A { } class C { m() { return "C"; } } const b = new B(), b2 = new B(); return runs(N, (i) => { if (i === 40) Object.setPrototypeOf(b, C.prototype); if (i === 80) Object.setPrototypeOf(B.prototype, C.prototype); return b.m() + b2.m() + (b instanceof A) + (b2 instanceof A); }); });
    t("getters and setters", () => { let log = ""; const p = { get v() { return "p"; }, set w(x) { log += "p" + x; } }, q = { get v() { return "q"; }, set w(x) { log += "q" + x; } }; const o = Object.create(p); const r = runs(N, (i) => { if (i === 60) Object.setPrototypeOf(o, q); if (i === 100) Object.setPrototypeOf(o, null); o.w = i % 10; return o.v; }); return r + " " + log + " " + Object.keys(o); });
    t("add with a setter in a new chain", () => { let hits = 0; const mk = (i) => { const o = { a: i }; if (i >= 60) Object.setPrototypeOf(o, { set b(x) { hits++; } }); if (i >= 90) Object.setPrototypeOf(o, Object.freeze({ b: 1 })); o.b = 2; return Object.keys(o).join(); }; return runs(N, mk) + " " + hits; });
    t("add below a changed holder", () => { let hits = 0; const top = {}, mid = Object.create(top); const mk = (i) => { if (i === 60) Object.setPrototypeOf(mid, { set b(x) { hits++; } }); const o = Object.create(mid); o.a = 1; o.b = 2; return Object.keys(o).join(); }; return runs(N, mk) + " " + hits; });
    t("absent", () => { const o = { x: 1 }, p = {}; Object.setPrototypeOf(o, p); return runs(N, (i) => { if (i === 40) Object.setPrototypeOf(p, { gone: 1 }); if (i === 80) Object.setPrototypeOf(p, Object.prototype); return o.gone; }); });
    t("keyed", () => { const s = Symbol("s"), p = { k: 1, [s]: "s1", 5: "five" }, q = { k: 2, [s]: "s2", 5: "FIVE" }, o = Object.create(p); const keys = ["k", s, 5]; return runs(N, (i) => { if (i === 60) Object.setPrototypeOf(o, q); return keys.map((k) => o[k]).join(); }); });
    t("many receivers", () => { const protos = []; for (let i = 0; i < 12; i++) protos.push({ m() { return i; }, d: i }); const l = protos.map((p, i) => { const o = Object.create(p); for (let j = 0; j < i; j++) o["f" + j] = j; return o; }); return runs(N, (i) => { if (i % 40 === 39) l.forEach((o, j) => Object.setPrototypeOf(o, protos[(j + i) % 12])); let s = 0; for (const o of l) s = s * 3 + o.m() + o.d; return s; }); });
    t("array prototypes", () => { const p = Object.create(Array.prototype, { m: { value() { return "m" + this.length; }, configurable: true } }); const a = [1, 2]; return runs(N, (i) => { if (i === 40) Object.setPrototypeOf(a, p); if (i === 80) Object.setPrototypeOf(a, null); if (i === 100) Object.setPrototypeOf(a, Array.prototype); return typeof a.m + typeof a.push + a[0] + a[5] + a.length; }); });
    t("array elements from a prototype", () => { const a = [1, , 3], b = [, 2]; return runs(N, (i) => { if (i === 40) Object.setPrototypeOf(a, { 1: "p1", 7: "p7", length: 9 }); if (i === 80) Object.setPrototypeOf(a, Array.prototype); return a[1] + "," + a[7] + "," + a.length + "," + b[0]; }); });
    t("array subclass", () => { class L extends Array { sum() { let s = 0; for (const v of this) s += v; return s; } } class M extends L { sum() { return -super.sum(); } } return runs(N, (i) => { const l = i % 50 < 40 ? new L() : new M(); l.push(1, 2, 3); return l.sum() + "," + l.map((x) => x * 2).sum() + "," + (l instanceof L) + l.length; }); });
    t("iterator changes", () => { const a = [1, 2]; const p = Object.create(Array.prototype); p[Symbol.iterator] = function* () { yield "it"; }; return runs(N, (i) => { if (i === 60) Object.setPrototypeOf(a, p); return [...a].join() + Array.from(a).join(); }); });
    t("map subclass", () => { class D extends Map { get(k) { return super.get(k) ?? "none"; } inc(k) { this.set(k, (this.has(k) ? super.get(k) : 0) + 1); return this; } } return runs(N, (i) => { const d = new D([["a", i % 2]]); d.inc("a").inc("b"); return [d.get("a") - (i % 2), d.get("b"), d.get("c"), d.size].join(); }); });
    t("error subclass", () => { class E extends Error { constructor(m) { super(m); Object.setPrototypeOf(this, new.target.prototype); this.name = "E"; } show() { return this.name + this.message; } } class F extends E { show() { return "F" + super.show(); } } return runs(N, (i) => (i % 60 < 50 ? new E("x") : new F("y")).show()); });
    t("old class pattern", () => { function A(x) { const self = Reflect.construct(Object, [], new.target || A); self.x = x; return self; } A.prototype.get = function () { return "A" + this.x; }; function B(x) { const s = A.call(this, x) || this; Object.setPrototypeOf(s, B.prototype); return s; } Object.setPrototypeOf(B, A); B.prototype = Object.create(A.prototype); B.prototype.twice = function () { return this.get() + this.get(); }; return runs(N, () => new B(4).twice()); });
    t("super get", () => { const p = { m() { return "p"; } }, q = { m() { return "q"; } }; const o = { __proto__: p, m() { return "o" + super.m(); } }; const c = Object.create(o); return runs(N, (i) => { if (i === 60) Object.setPrototypeOf(o, q); return c.m() + o.m(); }); });
    t("__proto__ literals", () => { const p = { a: 1 }, q = { a: 2 }; return runs(N, (i) => { const o = { __proto__: i < 60 ? p : q, z: 1 }; const n = { __proto__: null, z: 2 }; o.__proto__ = i % 2 ? o.__proto__ : Object.getPrototypeOf(o); return o.a + "," + n.a + "," + n.z; }); });
    t("function prototypes", () => { const f = () => 1; const p = Object.create(Function.prototype); p.extra = "x"; return runs(N, (i) => { if (i === 60) Object.setPrototypeOf(f, p); return f.extra + typeof f.call; }); });
    t("static inheritance", () => { class A { static s() { return "A"; } } class B extends A { } class C { static s() { return "C"; } } return runs(N, (i) => { if (i === 60) Object.setPrototypeOf(B, C); return B.s(); }); });
    t("regexp prototype", () => { const re = /b/, p = Object.create(RegExp.prototype); p.exec = () => null; return runs(N, (i) => { if (i === 60) Object.setPrototypeOf(re, p); return re.test("abc") + "," + "abc".replace(re, "x"); }); });
    t("global object", () => { const g = Object.getPrototypeOf(globalThis); try { return runs(N, (i) => { if (i === 40) Object.setPrototypeOf(globalThis, { protoOnly: 1 }); if (i === 80) Object.setPrototypeOf(globalThis, g); return typeof protoOnly + globalThis.protoOnly; }); } finally { Object.setPrototypeOf(globalThis, g); } });
    t("proxy in the chain", () => { const o = { a: 1 }; let gets = 0; return runs(N, (i) => { if (i === 60) Object.setPrototypeOf(o, new Proxy({}, { get(x, k) { gets++; return "px" + String(k); } })); return o.a + "," + o.b; }) + " " + gets; });
    t("Object.assign and spread", () => { const p = { a: 1 }, q = { a: 2 }; return runs(N, (i) => { const o = Object.setPrototypeOf({ b: 1 }, i < 60 ? p : q); const c = Object.assign(Object.create(o), { ...o }); return c.a + "," + Object.keys(c); }); });
    t("receivers become prototypes", () => { const objs = []; for (let i = 0; i < 6; i++) objs.push({ ["v" + i]: i }); return runs(N, (i) => { if (i % 6 === 0) { for (const o of objs) Object.setPrototypeOf(o, null); for (let j = 1; j < 6; j++) Object.setPrototypeOf(objs[(j + i / 6) % 6], objs[(j - 1 + i / 6) % 6]); } let s = ""; for (const o of objs) s += (o["v" + (i % 6)] ?? "-") + (o.v3 ?? "-"); return s; }); });
    t("changes in a getter", () => { const q = { get v() { return "q"; } }; const p = { get v() { Object.setPrototypeOf(this, q); return "p"; } }; return runs(N, () => { const o = Object.create(p); return o.v + o.v + o.v; }); });
    t("math", () => { const l = [0, -0, 1, -1, 1.5, 0.3, 2 ** 31, 2 ** 32 + 5, -(2 ** 33) - 7, NaN, Infinity, -Infinity, 1e300]; const k = (x) => Object.is(x, -0) ? "-0" : String(x); return runs(3, () => l.map((x) => [Math.clz32(x), k(Math.imul(x, 7)), k(Math.imul(3, x)), k(Math.sin(x === 1e300 ? 1 : x)), k(Math.atan2(x, -0)), k(Math.exp(Math.min(x, 1)) > 2)].join()).join(";")); });
    t("math arguments", () => { const v = { valueOf() { return 8; } }; return runs(N, () => [Math.clz32(), Math.clz32("8"), Math.clz32(v), Math.imul(3), Math.imul("3", v), Math.sin(), Math.cos(null), Math.log("1"), Math.exp(false), Math.atan2(0), Math.log(-1), [8, 16].map(Math.clz32)].join()); });
    t("math errors", () => { const r = []; for (const f of [Math.clz32, Math.sin, Math.log]) for (const a of [1n, Symbol("x")]) try { f(a); } catch (e) { r.push(e.name); } return r.join(); });
    return out.join("\n");
    })()
    """#

private let prototypeChangeExpected = #"""
    own object gets a prototype => 0:1,undefined 60:2,3 90:undefined,undefined
    prototype gets a prototype => 0:1,,1,,true 50:2,4,2,4,true 80:,,,,false
    third level => 0:1,undefined 40:undefined,5 70:7,undefined 100:1,undefined
    holder used first as receiver => 0:pppp 60:ppqq 61:qqqq
    methods => 0:AAtruetrue 40:CAfalsetrue 80:CCfalsefalse
    getters and setters => 0:p 60:q 100:undefined p0p1p2p3p4p5p6p7p8p9p0p1p2p3p4p5p6p7p8p9p0p1p2p3p4p5p6p7p8p9p0p1p2p3p4p5p6p7p8p9p0p1p2p3p4p5p6p7p8p9p0p1p2p3p4p5p6p7p8p9q0q1q2q3q4q5q6q7q8q9q0q1q2q3q4q5q6q7q8q9q0q1q2q3q4q5q6q7q8q9q0q1q2q3q4q5q6q7q8q9 w
    add with a setter in a new chain => 0:a,b 60:a 30
    add below a changed holder => 0:a,b 60:a 60
    absent => 0:undefined 40:1 80:undefined
    keyed => 0:1,s1,five 60:2,s2,FIVE
    many receivers => 0:265708 39:1859716 79:3959556 119:3985796
    array prototypes => 0:undefinedfunction1undefined2 40:functionfunction1undefined2 80:undefinedundefined1undefined2 100:undefinedfunction1undefined2
    array elements from a prototype => 0:undefined,undefined,3,undefined 40:p1,p7,3,undefined 80:undefined,undefined,3,undefined
    array subclass => 0:6,12,true3 40:-6,-12,true3 50:6,12,true3 90:-6,-12,true3 100:6,12,true3
    iterator changes => 0:1,21,2 60:itit
    map subclass => 0:1,1,none,2
    error subclass => 0:Ex 50:FEy 60:Ex 110:FEy
    old class pattern => 0:A4A4
    super get => 0:opop 60:oqoq
    __proto__ literals => 0:1,undefined,2 60:2,undefined,2
    function prototypes => 0:undefinedfunction 60:xfunction
    static inheritance => 0:A 60:C
    regexp prototype => 0:true,axc 60:false,abc
    global object => 0:undefinedundefined 40:number1 80:undefinedundefined
    proxy in the chain => 0:1,undefined 60:1,pxb 60
    Object.assign and spread => 0:1,b 60:2,b
    receivers become prototypes => 0:0-0-0-333 1:--1-1-444 2:----2-555 3:------666 4:-------377 5:-------3-38 6:3-----3-3-3 7:41-1-444 8:5--2-555 9:6----666 10:7-----377 11:8-----3-38 12:33---3-3-3 13:-34---3-3-3 14:552-555 15:66--666 16:77---377 17:88---3-38 18:333-3-3-3 19:-344-3-3-3 20:-3-35-3-3-3 21:666666 22:777-377 23:888-3-38 24:0-0-0-3---- 25:--1-1-4---- 26:----2-5---- 27:------6---- 28:4-4-4-74-4- 29:5-5-5-8--5- 30:0-0-0-33-- 31:--1-1-44-- 32:----2-55-- 33:------66-- 34:-------37-- 35:5-5-5-885- 36:0-0-0-333 37:--1-1-444 38:----2-555 39:------666 40:-------377 41:-------3-38 42:3-----3-3-3 43:41-1-444 44:5--2-555 45:6----666 46:7-----377 47:8-----3-38 48:33---3-3-3 49:-34---3-3-3 50:552-555 51:66--666 52:77---377 53:88---3-38 54:333-3-3-3 55:-344-3-3-3 56:-3-35-3-3-3 57:666666 58:777-377 59:888-3-38 60:0-0-0-3---- 61:--1-1-4---- 62:----2-5---- 63:------6---- 64:4-4-4-74-4- 65:5-5-5-8--5- 66:0-0-0-33-- 67:--1-1-44-- 68:----2-55-- 69:------66-- 70:-------37-- 71:5-5-5-885- 72:0-0-0-333 73:--1-1-444 74:----2-555 75:------666 76:-------377 77:-------3-38 78:3-----3-3-3 79:41-1-444 80:5--2-555 81:6----666 82:7-----377 83:8-----3-38 84:33---3-3-3 85:-34---3-3-3 86:552-555 87:66--666 88:77---377 89:88---3-38 90:333-3-3-3 91:-344-3-3-3 92:-3-35-3-3-3 93:666666 94:777-377 95:888-3-38 96:0-0-0-3---- 97:--1-1-4---- 98:----2-5---- 99:------6---- 100:4-4-4-74-4- 101:5-5-5-8--5- 102:0-0-0-33-- 103:--1-1-44-- 104:----2-55-- 105:------66-- 106:-------37-- 107:5-5-5-885- 108:0-0-0-333 109:--1-1-444 110:----2-555 111:------666 112:-------377 113:-------3-38 114:3-----3-3-3 115:41-1-444 116:5--2-555 117:6----666 118:7-----377 119:8-----3-38
    changes in a getter => 0:pqq
    math => 0:32,0,0,0,3.141592653589793,false;32,0,0,-0,-3.141592653589793,false;31,7,3,0.8414709848078965,1.5707963267948966,true;0,-7,-3,-0.8414709848078965,-1.5707963267948966,false;31,7,3,0.9974949866040544,1.5707963267948966,true;32,0,0,0.29552020666133955,1.5707963267948966,false;0,-2147483648,-2147483648,-0.9713101757929392,1.5707963267948966,true;29,35,15,0.719409269064724,1.5707963267948966,true;0,-49,-21,-0.9943357160349829,-1.5707963267948966,false;32,0,0,NaN,NaN,false;32,0,0,NaN,1.5707963267948966,true;32,0,0,NaN,-1.5707963267948966,false;32,0,0,0.8414709848078965,1.5707963267948966,true
    math arguments => 0:32,28,28,0,24,NaN,1,0,1,NaN,NaN,28,27
    math errors => TypeError,TypeError,TypeError,TypeError,TypeError,TypeError
    """#

@Suite("Prototype Changes")
struct PrototypeChangeTests {
    @Test("property caches see each prototype change (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(prototypeChangeScript, moduleName: "prototypechange.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "prototypechange.js")
                    : try vm.loadModule(bytecode, sourceURL: "prototypechange.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), prototypeChangeExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("async functions throw for a variable that has no value yet, and accept every value after that")
    func asyncUninitializedVariables() throws {
        let source = #"""
            globalThis.log = [];
            const values = [undefined, null, 5, "s", Object.create(null), Object.create({}), [], () => 1, 1n, Symbol("x")];
            async function run(i, early) {
              try {
                const read = () => value;
                await 0;
                if (early) read();
                let value = values[i];
                await 0;
                let same = 0;
                for (let j = 0; j < 40; j++) if (read() === values[i] && value === values[i]) same++;
                log.push(i + ":" + same);
              } catch (e) { log.push(i + ":" + e.name + ":" + e.message.includes("before initialization")); }
            }
            for (let i = 0; i < values.length; i++) { run(i, false); run(i, i % 3 === 0); }
            """#
        let bytecode = try JSCompiler.compile(source, moduleName: "async-tdz.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for mode in ["interpreter", "JIT", "AOT"] {
            for gcStress in [false, true] {
                let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = try vm.loadModule(bytecode, sourceURL: "async-tdz.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                _ = try vm.run(loaded)
                try vm.drainMicrotasks()
                #expect(
                    vm.readString(try vm.evaluate("log.sort().join(' ')")) ==
                        "0:40 0:ReferenceError:true 1:40 1:40 2:40 2:40 3:40 3:ReferenceError:true 4:40 4:40 5:40 5:40 6:40 6:ReferenceError:true 7:40 7:40 8:40 8:40 9:40 9:ReferenceError:true",
                    "\(mode), GC stress: \(gcStress)"
                )
            }
        }
    }
}
