import CChamoisABI
import Chamois
import Testing

// Typed arrays that are made from arrays, strings, array-likes, and iterables
// (`JSVM.iterableToList`), and the code points that string iteration gives. The expected string is
// the output of Node.js for the same script.
//
// Arrays without holes and strings do not use the iterator protocol. The script checks that a
// changed iterator, a getter, and a map function that changes the source have their normal effect.

private let typedArrayFromScript = #"""
    var out = [];
    function log(name, f) {
      var r;
      try { r = f(); } catch (e) { r = e.constructor.name; }
      if (r && r.buffer instanceof ArrayBuffer) r = r.constructor.name + "[" + Array.prototype.join.call(r, ",") + "]";
      out.push(name + ": " + r);
    }
    var kinds = [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array];
    // Arrays with doubles, small integers, holes, strings, and objects.
    for (var i = 0; i < kinds.length; i++) {
      var K = kinds[i];
      log("doubles", function () { return new K([1.5, -2.25, 300, 1e20, NaN, -0]); });
      log("smis", function () { return K.from([1, 2, 300, -4]); });
      log("mixed", function () { return new K([1, "2", null, undefined, true, { valueOf: function () { return 77; } }, [5]]); });
      log("holes", function () { return K.from([1, , 3]); });
      log("of", function () { return K.of(1, "7", 2.5, 260); });
      log("empty", function () { return K.from([]).length + new K([]).length + new K("").length; });
    }
    log("symbol element", function () { return new Uint8Array([1, Symbol("x")]); });
    log("bigint element", function () { return new Uint8Array([1, 2n]); });
    log("bigint array", function () { return new BigInt64Array([1n, -2n, true, "12"]); });
    log("bigint from", function () { return BigUint64Array.from([1, 2, 3], function (x) { return BigInt(x) - 2n; }); });
    log("bigint from numbers", function () { return BigInt64Array.from([1, 2]); });
    log("bigint of", function () { return BigInt64Array.of(5n, -6n); });
    // Strings.
    function cc(c) { return c.charCodeAt(0); }
    log("ascii", function () { return Uint8Array.from("hello", cc); });
    log("digits", function () { return Uint8Array.from("90210"); });
    log("latin1", function () { return Uint8Array.from("\u00ff\u0080a\u007f\u00e9", cc); });
    log("surrogates", function () { return Uint32Array.from("a\u{1F600}\ud83d\ude01\ud83dx\ude00\ud83d", function (c) { return c.codePointAt(0) * 10 + c.length; }); });
    log("joined pair", function () { var hi = "x\ud83d", lo = "\ude00y"; return Uint32Array.from(hi + lo, function (c) { return c.codePointAt(0); }); });
    log("array from string", function () { return Array.from("a\u00e9\u20ac\u{1F600}\ud83d-\ude00").map(function (c) { return c.length + ":" + c.codePointAt(0).toString(16); }).join(); });
    log("string iterator", function () { var r = []; for (var c of "a\u00e9\u20ac\u{1F600}\ud83d-\ude00") r.push(c.length + ":" + c.codePointAt(0).toString(16)); return r.join(); });
    log("string object", function () { return new Uint8Array(new String("123")); });
    log("string to constructor", function () { return new Uint8Array("3"); });
    log("atob", function () { return Uint8Array.from(atob("AAEC/f7/gIE="), function (c) { return c.charCodeAt(0); }); });
    // The map function: arguments, this, changes of the source.
    log("map args", function () { var seen = []; Uint8Array.from([7, 8], function (v, i) { seen.push(v, i, arguments.length, this.t); return v; }, { t: 9 }); return seen.join(); });
    log("map grows source", function () { var a = [1, 2, 3]; return Uint8Array.from(a, function (v, i) { a.push(9); a[2] = 50; return v * 2; }); });
    log("map throws", function () { return Uint8Array.from([1, 2], function () { throw new RangeError("x"); }); });
    log("valueOf grows source", function () { var a = [1, { valueOf: function () { a.push(4); a[2] = 60; return 2; } }, 3]; return new Uint8Array(a); });
    log("map returns objects", function () { return Float64Array.from([1, 2], function (v) { return { valueOf: function () { return v + 0.5; } }; }); });
    log("map not callable", function () { return Uint8Array.from([1], 5); });
    log("detach", function () {
      var target;
      function C(n) { target = new Uint8Array(n); return target; }
      Object.setPrototypeOf(C, Uint8Array);
      var r = Uint8Array.from.call(C, [1, 2, 3], function (v, i) { if (i === 1) target.buffer.transfer(); return v; });
      return r.length;
    });
    // Constructors.
    log("subclass", function () { class T extends Uint16Array { get sum() { return this[0] + this[1]; } } var t = T.from([40, 2]); return t.constructor.name + (t instanceof T) + t.sum + new T([1, 2]).sum; });
    log("longer result", function () { return Uint8Array.from.call(function (n) { return new Uint8Array(n + 2); }, [1, 2]); });
    log("shorter result", function () { return Uint8Array.from.call(function (n) { return new Uint8Array(n - 1); }, [1, 2]); });
    log("of shorter result", function () { return Uint8Array.of.call(function (n) { return new Uint8Array(n - 1); }, 1, 2); });
    log("not a typed array", function () { return Uint8Array.from.call(Array, [1]); });
    log("other kind", function () { return Uint8Array.from.call(Float32Array, [1.5, 300]); });
    // Array-likes and other iterables.
    log("array-like", function () { return Uint8Array.from({ length: 3, 0: 1, 2: "9" }, function (v) { return v === undefined ? 4 : v; }); });
    log("array-like constructor", function () { return new Uint8Array({ length: 2, 0: 5 }); });
    log("set", function () { return Uint8Array.from(new Set([3, 1, 3, 2])); });
    log("map values", function () { return new Uint8Array(new Map([[1, 10], [2, 20]]).values()); });
    log("generator", function () { return Uint8Array.from((function* () { yield 1; yield 2; })(), function (v, i) { return v * 10 + i; }); });
    log("typed array", function () { return Uint8Array.from(new Float32Array([1.5, 258]), function (v) { return v + 1; }); });
    log("arguments", function () { return (function () { return new Uint8Array(arguments); })(4, 5); });
    log("bad iterator", function () { var o = {}; o[Symbol.iterator] = function () { return 1; }; return Uint8Array.from(o); });
    log("bad iterator result", function () { var o = {}; o[Symbol.iterator] = function () { return { next: function () { return 1; } }; }; return Uint8Array.from(o); });
    log("bad iterator method", function () { var o = {}; o[Symbol.iterator] = 5; return Uint8Array.from(o); });
    log("null", function () { return Uint8Array.from(null); });
    // Getters behind holes, and elements outside dense storage.
    log("hole getter", function () {
      Object.defineProperty(Array.prototype, 1, { configurable: true, get: function () { return this.length * 10; } });
      try { return Uint8Array.from([1, , 3]); } finally { delete Array.prototype[1]; }
    });
    log("accessor element", function () { var a = [1, 2, 3]; Object.defineProperty(a, 1, { get: function () { a.length = 2; return 8; } }); return new Uint8Array(a); });
    log("far element", function () { var a = [1]; a[20] = 5; a.length = 22; return new Uint8Array(a); });
    // Own and changed iterators.
    log("own iterator", function () { var a = [1, 2, 3]; a[Symbol.iterator] = function* () { yield 9; }; return Uint8Array.from(a) + "|" + new Uint8Array(a); });
    log("subclass iterator", function () { class A extends Array { *[Symbol.iterator]() { yield 6; yield 7; } } return new Uint8Array(A.of(1, 2, 3)); });
    log("subclass array", function () { class A extends Array { } return new Uint8Array(A.of(1, 2, 3)); });
    var many = [];
    for (var k = 0; k < 3000; k++) many.push(k % 7 ? k : k + 0.5);
    log("many", function () { var t = Float64Array.from(many, function (v) { return v * 2; }), s = 0; for (var i = 0; i < t.length; i++) s += t[i]; return t.length + ":" + s; });
    log("many strings", function () { var s = ""; for (var i = 0; i < 700; i++) s += String.fromCharCode(i); var t = Uint16Array.from(s, cc), n = 0; for (var i = 0; i < 700; i++) if (t[i] === i) n++; return n; });
    // Changed builtin iterators, last.
    var AIP = Object.getPrototypeOf([][Symbol.iterator]()), oldNext = AIP.next;
    AIP.next = function () { var r = oldNext.call(this); if (!r.done) r.value = r.value + 100; return r; };
    log("changed array next", function () { return Uint8Array.from([1, 2]) + "|" + new Uint8Array([3, 4]); });
    AIP.next = oldNext;
    log("restored array next", function () { return Uint8Array.from([1, 2]) + "|" + new Uint8Array([3, 4]); });
    var SIP = Object.getPrototypeOf(""[Symbol.iterator]()), oldStrNext = SIP.next;
    SIP.next = function () { var r = oldStrNext.call(this); if (!r.done) r.value = "5" + r.value; return r; };
    log("changed string next", function () { return Uint8Array.from("12") + "|" + Array.from("12"); });
    SIP.next = oldStrNext;
    log("restored string next", function () { return Uint8Array.from("12") + "|" + Array.from("12"); });
    var oldStrIter = String.prototype[Symbol.iterator];
    String.prototype[Symbol.iterator] = function* () { yield 1; yield 2; };
    log("changed string iterator", function () { return Uint8Array.from("789"); });
    String.prototype[Symbol.iterator] = oldStrIter;
    var oldArrIter = Array.prototype[Symbol.iterator];
    Array.prototype[Symbol.iterator] = function* () { yield 4; };
    log("changed array iterator", function () { return Uint8Array.from([7, 8, 9]) + "|" + new Uint8Array([7, 8, 9]); });
    Array.prototype[Symbol.iterator] = oldArrIter;
    out.join("\n");
    """#

private let typedArrayFromExpected = #"""
    doubles: Int8Array[1,-2,44,0,0,0]
    smis: Int8Array[1,2,44,-4]
    mixed: Int8Array[1,2,0,0,1,77,5]
    holes: Int8Array[1,0,3]
    of: Int8Array[1,7,2,4]
    empty: 0
    doubles: Uint8Array[1,254,44,0,0,0]
    smis: Uint8Array[1,2,44,252]
    mixed: Uint8Array[1,2,0,0,1,77,5]
    holes: Uint8Array[1,0,3]
    of: Uint8Array[1,7,2,4]
    empty: 0
    doubles: Uint8ClampedArray[2,0,255,255,0,0]
    smis: Uint8ClampedArray[1,2,255,0]
    mixed: Uint8ClampedArray[1,2,0,0,1,77,5]
    holes: Uint8ClampedArray[1,0,3]
    of: Uint8ClampedArray[1,7,2,255]
    empty: 0
    doubles: Int16Array[1,-2,300,0,0,0]
    smis: Int16Array[1,2,300,-4]
    mixed: Int16Array[1,2,0,0,1,77,5]
    holes: Int16Array[1,0,3]
    of: Int16Array[1,7,2,260]
    empty: 0
    doubles: Uint16Array[1,65534,300,0,0,0]
    smis: Uint16Array[1,2,300,65532]
    mixed: Uint16Array[1,2,0,0,1,77,5]
    holes: Uint16Array[1,0,3]
    of: Uint16Array[1,7,2,260]
    empty: 0
    doubles: Int32Array[1,-2,300,1661992960,0,0]
    smis: Int32Array[1,2,300,-4]
    mixed: Int32Array[1,2,0,0,1,77,5]
    holes: Int32Array[1,0,3]
    of: Int32Array[1,7,2,260]
    empty: 0
    doubles: Uint32Array[1,4294967294,300,1661992960,0,0]
    smis: Uint32Array[1,2,300,4294967292]
    mixed: Uint32Array[1,2,0,0,1,77,5]
    holes: Uint32Array[1,0,3]
    of: Uint32Array[1,7,2,260]
    empty: 0
    doubles: Float32Array[1.5,-2.25,300,100000002004087730000,NaN,0]
    smis: Float32Array[1,2,300,-4]
    mixed: Float32Array[1,2,0,NaN,1,77,5]
    holes: Float32Array[1,NaN,3]
    of: Float32Array[1,7,2.5,260]
    empty: 0
    doubles: Float64Array[1.5,-2.25,300,100000000000000000000,NaN,0]
    smis: Float64Array[1,2,300,-4]
    mixed: Float64Array[1,2,0,NaN,1,77,5]
    holes: Float64Array[1,NaN,3]
    of: Float64Array[1,7,2.5,260]
    empty: 0
    symbol element: TypeError
    bigint element: TypeError
    bigint array: BigInt64Array[1,-2,1,12]
    bigint from: BigUint64Array[18446744073709551615,0,1]
    bigint from numbers: TypeError
    bigint of: BigInt64Array[5,-6]
    ascii: Uint8Array[104,101,108,108,111]
    digits: Uint8Array[9,0,2,1,0]
    latin1: Uint8Array[255,128,97,127,233]
    surrogates: Uint32Array[971,1285122,1285132,553571,1201,568321,553571]
    joined pair: Uint32Array[120,128512,121]
    array from string: 1:61,1:e9,1:20ac,2:1f600,1:d83d,1:2d,1:de00
    string iterator: 1:61,1:e9,1:20ac,2:1f600,1:d83d,1:2d,1:de00
    string object: Uint8Array[1,2,3]
    string to constructor: Uint8Array[0,0,0]
    atob: Uint8Array[0,1,2,253,254,255,128,129]
    map args: 7,0,2,9,8,1,2,9
    map grows source: Uint8Array[2,4,6]
    map throws: RangeError
    valueOf grows source: Uint8Array[1,2,3]
    map returns objects: Float64Array[1.5,2.5]
    map not callable: TypeError
    detach: 0
    subclass: Ttrue423
    longer result: Uint8Array[1,2,0,0]
    shorter result: TypeError
    of shorter result: TypeError
    not a typed array: TypeError
    other kind: Float32Array[1.5,300]
    array-like: Uint8Array[1,4,9]
    array-like constructor: Uint8Array[5,0]
    set: Uint8Array[3,1,2]
    map values: Uint8Array[10,20]
    generator: Uint8Array[10,21]
    typed array: Uint8Array[2,3]
    arguments: Uint8Array[4,5]
    bad iterator: TypeError
    bad iterator result: TypeError
    bad iterator method: TypeError
    null: TypeError
    hole getter: Uint8Array[1,30,3]
    accessor element: Uint8Array[1,8]
    far element: Uint8Array[1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,5,0]
    own iterator: 9|9
    subclass iterator: Uint8Array[6,7]
    subclass array: Uint8Array[1,2,3]
    many: 3000:8997429
    many strings: 700
    changed array next: 101,102|103,104
    restored array next: 1,2|3,4
    changed string next: 51,52|51,52
    restored string next: 1,2|1,2
    changed string iterator: Uint8Array[1,2]
    changed array iterator: 4|4
    """#

@Suite("Typed Arrays from Iterables")
struct TypedArrayFromTests {
    @Test("TypedArray.from, TypedArray.of, and typed array constructors match Node.js (interpreter, JIT, AOT with UBSan, small nurseries, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(typedArrayFromScript, moduleName: "typedarrays.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for mode in ["interpreter", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (16_384, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = try vm.loadModule(bytecode, sourceURL: "typedarrays.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), typedArrayFromExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
