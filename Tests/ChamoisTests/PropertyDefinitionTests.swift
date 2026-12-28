import CChamoisABI
import Chamois
import Testing

// New properties of plain objects, and the names of methods and accessors. The expected string comes from Node.js.
private let propertyDefinitionScript = #"""
    var log = [];
    function show(o) {
      return Object.getOwnPropertyNames(o).map(function (k) {
        var d = Object.getOwnPropertyDescriptor(o, k);
        var f = (d.enumerable ? "e" : "-") + (d.configurable ? "c" : "-") + (d.writable ? "w" : "-");
        var v = d.get || d.set ? "get=" + (d.get ? d.get.name + "/" + d.get.call(o) : "none") + ",set=" + (d.set ? d.set.name : "none")
          : typeof d.value === "function" ? "fn " + d.value.name + "/" + d.value.length : Object.is(d.value, -0) ? "-0" : String(d.value);
        return k + ":" + f + ":" + v;
      }).join(";");
    }
    function err(f) { try { f(); return "no error"; } catch (e) { return e.name; } }
    // Values of all kinds, in inline slots and in the overflow array.
    function many(n) {
      var o = {};
      for (var i = 0; i < n; i++) {
        var v = [i, i + 0.5, -0, "s" + i, null, undefined, true, 1e300, -268435456, 268435456, NaN][i % 11];
        Object.defineProperty(o, "p" + i, { value: v, writable: i % 2 == 0, enumerable: i % 3 != 0, configurable: i % 5 != 0 });
      }
      return o;
    }
    log.push(show(many(40)));
    // Object literals with fields, methods, and accessors.
    function lit(x) {
      return { a: x, b: x / 2, c: "c" + x, "d e": [x].length, f: function () { return x; }, g: () => x, m(p, q) { return x; },
        get n() { return this.a; }, set n(v) { this.a = v; }, get o() { return x; }, set q(v) {}, a: x + 1, 3: x, m2: null, r: { s: x } };
    }
    for (var i = 0; i < 6; i++) log.push(show(lit(i)));
    // Names of methods: compiled names, renamed functions, and names that are not ASCII.
    class A {
      static s1() {} static get s2() { return 1; } static set s2(v) {} static s3 = 1.5; static s4 = function () {};
      m1(a) {} get g1() { return 2; } set g1(v) {} f1 = -0; f2 = "x"; "a b"() {} "zażółć"() {} get "ż"() { return 3; } 7() {}
      ["comp" + 1]() {} get ["comp" + 2]() { return 4; } #p = 5; get priv() { return #p in this ? this.#p : 0; }
    }
    log.push(show(A).replace(/length.*?;|prototype.*?;/g, ""), show(A.prototype).replace(/constructor.*?;/, ""), show(new A()));
    class B extends A { constructor() { super(); this.z = 1; this.y = 2.25; } m1() {} }
    log.push(show(new B()), show(B.prototype).replace(/constructor.*?;/, ""));
    // The same function as a method of two objects: the name stays.
    var shared = function named() {};
    log.push(show({ a: shared, b: shared }), shared.name);
    // Exports as Babel and Metro write them.
    function mod(e) {
      Object.defineProperty(e, "__esModule", { value: true });
      Object.defineProperty(e, "x", { enumerable: true, get: function () { return 10; } });
      e.default = mod; e.y = 0.25; e.y = 2; e.f = lit;
      return e;
    }
    log.push(show(mod({})), show(mod({ y: 1 })), show(mod(Object.create({ y: 5 }))));
    // Objects that must take the general path.
    log.push(err(function () { "use strict"; Object.freeze(mod({})).k = 1; }));
    log.push(err(function () { Object.defineProperty(Object.preventExtensions({ a: 1 }), "b", { value: 1 }); }));
    log.push(err(function () { Object.defineProperty(Object.preventExtensions({ a: 1 }), "a", { value: 2 }); }));
    log.push(err(function () { Object.defineProperty(many(2), "p0", { value: 2 }); }));
    class C { constructor(o) { return o; } } class D extends C { fld = 1; }
    log.push(err(function () { new D(Object.freeze({})); }), err(function () { new D(Object.preventExtensions({})); }), show(new D({ q: 1 })), show(new D({ fld: 0.5 })),
      err(function () { new D(Object.defineProperty({}, "fld", { value: 1 })); }));
    var trap = []; new D(new Proxy({}, { defineProperty(t, k, d) { trap.push(k + d.value + d.enumerable); return Reflect.defineProperty(t, k, d); } })); log.push(trap.join());
    (function (a, b) { Object.defineProperty(arguments, "2", { value: 9, enumerable: true }); arguments.k = 1.5; arguments[0] = 7; log.push(a + "," + arguments[2] + "," + arguments.k); })(1, 2);
    // A property of a prototype object that caches use: later reads and writes must see it.
    var proto = { base: 1 }, child = Object.create(proto), seen = [];
    function rd(o) { return o.late; } function wr(o, v) { o.w = v; }
    for (var j = 0; j < 40; j++) {
      if (j == 20) Object.defineProperty(proto, "late", { value: "now", configurable: true });
      if (j == 30) Object.defineProperty(proto, "w", { set: function (v) { seen.push(v); } });
      var c2 = Object.create(proto); wr(c2, j); seen.push(rd(child) === undefined ? "-" : rd(child), Object.keys(c2).length);
    }
    log.push(seen.join(""));
    Array.prototype.extra1 = 1; RegExp.prototype.extra2 = 2.5; log.push([].extra1 + "," + /a/.extra2); delete Array.prototype.extra1; delete RegExp.prototype.extra2;
    // A constructor whose objects need more slots than the first ones.
    function Big(n) { for (var i = 0; i < n; i++) this["k" + i] = i / 2; }
    function Fixed(a) { this.a = a; this.b = a / 2; this.c = "c"; this.d = null; this.e = a; this.f = a; this.g = [a]; this.h = a; this.i = a / 4; this.j = a; this.k = a; }
    var t = 0; for (var i = 0; i < 30; i++) { var bg = new Big(i), fx = new Fixed(i); for (var k in bg) t += bg[k]; t += fx.b + fx.i + fx.k; }
    log.push(t);
    log.join("\n");
    """#

private let propertyDefinitionExpected = #"""
    p0:--w:0;p1:ec-:1.5;p2:ecw:-0;p3:-c-:s3;p4:ecw:null;p5:e--:undefined;p6:-cw:true;p7:ec-:1e+300;p8:ecw:-268435456;p9:-c-:268435456;p10:e-w:NaN;p11:ec-:11;p12:-cw:12.5;p13:ec-:-0;p14:ecw:s14;p15:---:null;p16:ecw:undefined;p17:ec-:true;p18:-cw:1e+300;p19:ec-:-268435456;p20:e-w:268435456;p21:-c-:NaN;p22:ecw:22;p23:ec-:23.5;p24:-cw:-0;p25:e--:s25;p26:ecw:null;p27:-c-:undefined;p28:ecw:true;p29:ec-:1e+300;p30:--w:-268435456;p31:ec-:268435456;p32:ecw:NaN;p33:-c-:33;p34:ecw:34.5;p35:e--:-0;p36:-cw:s36;p37:ec-:null;p38:ecw:undefined;p39:-c-:true
    3:ecw:0;a:ecw:1;b:ecw:0;c:ecw:c0;d e:ecw:1;f:ecw:fn f/0;g:ecw:fn g/0;m:ecw:fn m/2;n:ec-:get=get n/1,set=set n;o:ec-:get=get o/0,set=none;q:ec-:get=none,set=set q;m2:ecw:null;r:ecw:[object Object]
    3:ecw:1;a:ecw:2;b:ecw:0.5;c:ecw:c1;d e:ecw:1;f:ecw:fn f/0;g:ecw:fn g/0;m:ecw:fn m/2;n:ec-:get=get n/2,set=set n;o:ec-:get=get o/1,set=none;q:ec-:get=none,set=set q;m2:ecw:null;r:ecw:[object Object]
    3:ecw:2;a:ecw:3;b:ecw:1;c:ecw:c2;d e:ecw:1;f:ecw:fn f/0;g:ecw:fn g/0;m:ecw:fn m/2;n:ec-:get=get n/3,set=set n;o:ec-:get=get o/2,set=none;q:ec-:get=none,set=set q;m2:ecw:null;r:ecw:[object Object]
    3:ecw:3;a:ecw:4;b:ecw:1.5;c:ecw:c3;d e:ecw:1;f:ecw:fn f/0;g:ecw:fn g/0;m:ecw:fn m/2;n:ec-:get=get n/4,set=set n;o:ec-:get=get o/3,set=none;q:ec-:get=none,set=set q;m2:ecw:null;r:ecw:[object Object]
    3:ecw:4;a:ecw:5;b:ecw:2;c:ecw:c4;d e:ecw:1;f:ecw:fn f/0;g:ecw:fn g/0;m:ecw:fn m/2;n:ec-:get=get n/5,set=set n;o:ec-:get=get o/4,set=none;q:ec-:get=none,set=set q;m2:ecw:null;r:ecw:[object Object]
    3:ecw:5;a:ecw:6;b:ecw:2.5;c:ecw:c5;d e:ecw:1;f:ecw:fn f/0;g:ecw:fn g/0;m:ecw:fn m/2;n:ec-:get=get n/6,set=set n;o:ec-:get=get o/5,set=none;q:ec-:get=none,set=set q;m2:ecw:null;r:ecw:[object Object]
    name:-c-:A;s1:-cw:fn s1/0;s2:-c-:get=get s2/1,set=set s2;s3:ecw:1.5;s4:ecw:fn s4/0
    7:-cw:fn 7/0;m1:-cw:fn m1/1;g1:-c-:get=get g1/2,set=set g1;a b:-cw:fn a b/0;zażółć:-cw:fn zażółć/0;ż:-c-:get=get ż/3,set=none;comp1:-cw:fn comp1/0;comp2:-c-:get=get comp2/4,set=none;priv:-c-:get=get priv/0,set=none
    f1:ecw:-0;f2:ecw:x
    f1:ecw:-0;f2:ecw:x;z:ecw:1;y:ecw:2.25
    m1:-cw:fn m1/0
    a:ecw:fn named/0;b:ecw:fn named/0
    named
    __esModule:---:true;x:e--:get=get/10,set=none;default:ecw:fn mod/1;y:ecw:2;f:ecw:fn lit/1
    y:ecw:2;__esModule:---:true;x:e--:get=get/10,set=none;default:ecw:fn mod/1;f:ecw:fn lit/1
    __esModule:---:true;x:e--:get=get/10,set=none;default:ecw:fn mod/1;y:ecw:2;f:ecw:fn lit/1
    TypeError
    TypeError
    no error
    no error
    TypeError
    TypeError
    q:ecw:1;fld:ecw:1
    fld:ecw:1
    TypeError
    fld1true
    7,9,1.5
    -1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1now1now1now1now1now1now1now1now1now1now130now031now032now033now034now035now036now037now038now039now0
    1,2.5
    2791.25
    """#

@Suite("Property Definitions")
struct PropertyDefinitionTests {
    @Test("Object literals, classes, exports, and Object.defineProperty match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(propertyDefinitionScript, moduleName: "propertydefinition.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "propertydefinition.js")
                    : try vm.loadModule(bytecode, sourceURL: "propertydefinition.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), propertyDefinitionExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
