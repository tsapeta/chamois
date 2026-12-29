import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// `JSON.stringify` of objects and arrays inside each other, which `js_write_compact` writes with frames of its own
// (`LLP 0003#json-stringify`): 9 kinds of objects and arrays with up to 65 levels, 15 kinds of values that need the
// host at each level, script code that changes the outer objects, cycles of many lengths with a log of the getters,
// more shapes than the cache of the descriptors has entries, each place in the output buffer, and strings and
// integers of all lengths. The expected string comes from Node.js.
private let jsonNestingScript = #"""
    (function () {
    const out = [];
    const hashOf = (s) => { let h = 0; for (let i = 0; i < s.length; i++) h = (Math.imul(h, 31) + s.charCodeAt(i)) | 0; return s.length + ":" + h; };
    let results = [];
    const add = (f) => { let r; try { r = f(); } catch (e) { r = "throws " + e.name; } results.push(String(r)); };
    const end = (name) => { out.push(name + " => " + results.length + " " + hashOf(results.join("\n"))); results = []; };
    const t = (name, f) => { add(f); out.push(name + " => " + results.pop()); };

    // Objects and arrays inside each other, with the inner value at different places.
    const kinds = {
      object: (v) => ({ a: v }),
      both: (v) => ({ a: 1, b: v, c: "end" }),
      array: (v) => [v],
      mixed: (v, i) => i % 2 ? [i, v, "x"] : { k: v, i },
      wide: (v, i) => ({ p: { q: i }, v, r: [[], {}, [i]] }),
      overflow: (v, i) => { const o = {}; for (let k = 0; k < 7; k++) o["n" + k] = k; o.v = v; o.z = i; return o; },
      omitted: (v, i) => ({ u: undefined, v, f: () => 1, i, w: undefined }),
      last: (v) => ({ v, u: undefined, g() {} }),
      dictionary: (v, i) => { const o = {}; for (let k = 0; k < 20; k++) o["d" + k] = k; for (let k = 0; k < 18; k++) delete o["d" + k]; o.v = v; o.i = i; return o; },
    };
    const deep = (kind, n, leaf) => { let v = leaf; for (let i = 0; i < n; i++) v = kinds[kind](v, i); return v; };
    const values = [1, {}, [], undefined, 1.5, "text", "a text that is longer than 32 characters", [1.25, 2.5], [{ a: 1 }, { a: 2 }, { b: 3 }], { "ż": "é" }, "é"];
    for (const kind in kinds) {
      for (const n of [0, 1, 2, 6, 7, 8, 9, 10, 15, 16, 17, 24, 25, 33, 65]) for (const v of values) add(() => JSON.stringify(deep(kind, n, v)));
      end("levels, " + kind);
    }

    // A value that needs the host, at each level. The log shows the order of the calls.
    let log = [];
    const hostValues = {
      toJSON: () => ({ toJSON(k) { log.push("t" + k); return { k, l: [k] }; } }),
      toJSONUndefined: () => ({ toJSON() { log.push("u"); } }),
      date: () => new Date(0),
      getter: () => ({ x: 1, get g() { log.push("g"); return [1, 2]; }, y: 2 }),
      boxed: () => new Number(4),
      proxy: () => new Proxy({ a: 1 }, { get(o, k) { log.push(String(k)); return o[k]; } }),
      getterThrows: () => ({ get g() { log.push("G"); throw new Error("g"); } }),
      bigint: () => 10n,
      symbol: () => Symbol("s"),
      sparse: () => { const a = [1, 2, 3]; a.length = 5; return a; },
      hole: () => [1, , 3],
      named: () => { const a = [1, 2]; a.x = 1; return a; },
      nullPrototype: () => Object.assign(Object.create(null), { a: 1 }),
      instance: () => new (class { constructor() { this.v = 1; } })(),
      inherited: () => Object.create({ toJSON() { return "inherited"; } }),
    };
    for (const kind in kinds) {
      for (const name in hostValues) for (const n of [0, 1, 2, 7, 8, 9, 17]) add(() => { log = []; return JSON.stringify(deep(kind, n, hostValues[name]())) + " " + log.join(); });
      end("host values, " + kind);
    }

    // Script code changes the objects that the writer is in the middle of.
    const changes = {
      delete: (o) => { delete o.b; o.d = 4; }, replace: (o) => { o.c = { n: [1, 2] }; }, add: (o) => { o.e = 5; },
      getter: (o) => { Object.defineProperty(o, "c", { get() { return "got"; }, enumerable: true }); },
      shorter: (o) => { o.l.length = 1; }, longer: (o) => { o.l.push(9); }, element: (o) => { o.l[2] = { m: 1 }; },
      prototype: (o) => { Object.setPrototypeOf(o.c2, { toJSON() { return "P"; } }); },
      builtin: () => { Object.prototype.toJSON = function () { return Array.isArray(this) ? "A" : "O"; }; },
      allocate: () => { const all = []; for (let i = 0; i < 300; i++) all.push({ i, s: "s" + i }); },
      nested: () => JSON.stringify(deep("mixed", 11, [1, { a: "b" }])),
    };
    for (const name in changes) for (const n of [0, 1, 3, 8, 12]) {
      add(() => {
        const o = { a: 1, b: 2 };
        o.l = [1, deep("both", n, { toJSON() { changes[name](o); return "changed"; } }), 3, { z: 1 }, 4.5]; o.c = "c"; o.c2 = { v: 1 };
        try { return JSON.stringify({ first: o, second: [o], third: { o } }); } finally { delete Object.prototype.toJSON; }
      });
    }
    end("changes");

    // Cycles of different lengths. The writer finds a cycle late, but script code must not run two times.
    for (const kind in kinds) {
      for (const length of [1, 2, 3, 7, 8, 9, 10, 20]) for (const before of [0, 1, 5, 7, 8, 9]) add(() => {
        log = [];
        const start = { get seen() { log.push("s"); return 1; }, next: null, get after() { log.push("a"); return 2; } };
        start.next = deep(kind, length - 1, start);
        try { return JSON.stringify(deep(kind, before, start)); } catch (e) { return e.name + " " + log.join(""); }
      });
      end("cycles, " + kind);
    }
    t("cycle with toJSON", () => [1, 2, 7, 8, 9].map((n) => { log = []; const o = { a: { toJSON() { log.push("j"); return 1; } }, next: null }; o.next = deep("both", n - 1, o); try { return JSON.stringify([o]); } catch (e) { return e.name + log.join(""); } }).join());
    t("cycle in toJSON", () => { const o = { a: 1, b: { toJSON() { return o; } } }; try { return JSON.stringify(o); } catch (e) { return e.name; } });
    t("cycle of arrays", () => { const a = [1], b = [a, "b"]; a.push(b); return JSON.stringify({ a }); });
    t("cycle with a large text", () => { const a = { text: "x".repeat(300000), self: null }; a.self = a; return JSON.stringify(a); });
    t("cycle and BigInt", () => { const a = { self: null, n: 1n }, b = { n: 1n, self: null }; a.self = a; b.self = b; return [a, b].map((o) => { try { return JSON.stringify(o); } catch (e) { return e.name; } }).join(); });
    t("one object at many places", () => { const x = deep("both", 12, 1), y = { x, z: [x, x] }; return hashOf(JSON.stringify({ a: x, b: { c: { d: x } }, e: [x, [x]], y, l: [y, y, { y }] })); });
    t("the largest depth", () => ["object", "array", "mixed"].map((kind) => JSON.stringify(deep(kind, 511, [])).length).join());

    // More shapes than the cache of the descriptors has entries, and a second document with other shapes.
    {
      const shapes = (name, n) => { const r = []; for (let i = 0; i < n; i++) r.push({ [name + i]: { [name + "c" + i]: [i, { [name + i % 7]: 1 }] }, same: { x: i } }); return r; };
      const a = shapes("a", 900), b = shapes("b", 900);
      for (const d of [a, b, a, { a, b }, b]) add(() => hashOf(JSON.stringify(d)));
      end("many shapes");
      const poly = []; for (let i = 0; i < 60; i++) poly.push({ v: [{ a: i }, { b: i }, { a: i, b: 1 }, [i], i, "s" + i, null, { c: { toJSON: () => i } }][i % 8] });
      t("one property with many shapes", () => hashOf(JSON.stringify(poly) + JSON.stringify(poly)));
    }

    // Each place in the output buffer: the ends of many objects, long keys, and long numbers.
    const tail = (s) => s.length + s.slice(-420);
    const inner = { a: deep("object", 9, "0123456789abcdef0123456789abcdef"), b: [[[[[]]]]], c: { d: { e: {} } }, f: -536870912, g: false, h: 1.7976931348623157e308, ["k".repeat(70)]: 1, ["l".repeat(16)]: { ["m".repeat(15)]: null, ["n".repeat(14)]: -1.2345678901234567e-300 } };
    const x = "p".repeat(16384);
    for (let pad = 16384 - 90; pad < 16384 + 20; pad++) add(() => tail(JSON.stringify({ p: x.slice(0, 200) + pad, q: x.slice(0, pad - 600), r: inner, s: inner.a })));
    for (let pad = 16384 - 640; pad < 16384 - 420; pad += 3) add(() => tail(JSON.stringify([x.slice(0, pad), inner, [[[[[[[[1]]]]]]]], { a: "r".repeat(33) }, [1.5, 2.25]])));
    end("room");

    // Strings with all lengths up to 40, with a special character at different places.
    const letters = "abcdefghijklmnopqrstuvwxyz0123456789_-+*";
    for (let n = 0; n <= 40; n++) for (const c of ["", "\"", "\\", "\n", "\x1f", " ", "\x7f", "é", "\ud800"]) for (const at of c === "" ? [0] : [0, n >> 1, n]) {
      const s = letters.slice(0, at) + c + letters.slice(at, n);
      add(() => JSON.stringify([s, { k: s, l: s }, s]));
    }
    end("strings");
    const integers = [];
    for (let p = 1; p < 2 ** 53; p *= 10) for (const d of [-1, 0, 1]) integers.push(p + d, -p - d);
    for (let k = 0; k < 53; k++) integers.push(2 ** k, 2 ** k - 1, -(2 ** k));
    for (const n of integers) add(() => JSON.stringify([n, { n, m: [n, n] }]) === "[N,{\"n\":N,\"m\":[N,N]}]".replaceAll("N", String(n === 0 ? 0 : n)));
    end("integers");
    t("other values", () => JSON.stringify([true, false, null, undefined, { a: true, b: false, c: null, d: undefined }, [undefined], [null], [true], [false]]));
    t("keys", () => JSON.stringify({ "": 1, "é": { "\n\"": 2, "\\": {} }, "0": 3, "-1": 4, ["x".repeat(13)]: 5, ["x".repeat(14)]: 6, ["x".repeat(29)]: 7, ["x".repeat(30)]: 8 }));
    return out.join("\n");
    })()
    """#

private let jsonNestingExpected = #"""
    levels, object => 165 17370:16934447
    levels, both => 165 59244:1941947355
    levels, array => 165 7010:1904572835
    levels, mixed => 165 29379:72817389
    levels, wide => 165 93410:-820351835
    levels, overflow => 165 162721:-267445949
    levels, omitted => 165 34439:-158403997
    levels, last => 165 17370:1545960093
    levels, dictionary => 165 81563:-663370049
    host values, object => 105 4805:-1001233533
    host values, both => 105 13945:-2041371819
    host values, array => 105 2613:1746010685
    host values, mixed => 105 7276:-11811100
    host values, wide => 105 20991:-426413251
    host values, overflow => 105 36344:1300277372
    host values, omitted => 105 8316:1653064636
    host values, last => 105 4805:-1709823393
    host values, dictionary => 105 18612:1907246080
    changes => 55 27616:-429298047
    cycles, object => 48 575:-1050012262
    cycles, both => 48 575:-1050012262
    cycles, array => 48 575:-1050012262
    cycles, mixed => 48 575:-1050012262
    cycles, wide => 48 575:-1050012262
    cycles, overflow => 48 575:-1050012262
    cycles, omitted => 48 575:-1050012262
    cycles, last => 48 575:-1050012262
    cycles, dictionary => 48 575:-1050012262
    cycle with toJSON => TypeErrorj,TypeErrorj,TypeErrorj,TypeErrorj,TypeErrorj
    cycle in toJSON => TypeError
    cycle of arrays => throws TypeError
    cycle with a large text => throws TypeError
    cycle and BigInt => TypeError,TypeError
    one object at many places => 4349:-964411379
    the largest depth => 3068,1024,6026
    many shapes => 5 82:-2070354192
    one property with many shapes => 1634:-1907136864
    room => 184 78383:-511004525
    strings => 1025 116931:948001681
    integers => 255 1274:-25767922
    other values => [true,false,null,null,{"a":true,"b":false,"c":null},[null],[null],[true],[false]]
    keys => {"0":3,"":1,"é":{"\n\"":2,"\\":{}},"-1":4,"xxxxxxxxxxxxx":5,"xxxxxxxxxxxxxx":6,"xxxxxxxxxxxxxxxxxxxxxxxxxxxxx":7,"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx":8}
    """#

// Chamois writes at most 512 levels. A getter at each level needs native stack for each of them.
private let jsonDepthScript = """
    (function () {
      const length = (v) => { try { return JSON.stringify(v).length; } catch (e) { return e.name; } };
      const nest = (n, f, v) => { for (let i = 0; i < n; i++) v = f(v, i); return v; };
      const getter = (v) => ({ get a() { return v; } });
      return [
        [510, 511, 512, 513, 519, 520, 521, 700].map((n) => [
          length(nest(n, (v) => ({ a: v }), 1)), length(nest(n, (v) => [v], 1)), length(nest(n, (v, i) => i % 3 ? [v] : { a: v }, 1)),
          length([nest(n - 1, (v) => ({ a: v }), 1)]),
        ].join(" ")).join(", "),
        ["RangeError", 601].includes(length(nest(100, getter, 1))), length(nest(20, getter, 1)), length(nest(400, (v) => ({ a: [v] }), 1)),
        ["RangeError", 1801].includes(length(nest(300, getter, 1))), length(nest(3000, getter, 1)), length(nest(200, (v) => ({ a: v }), 1)),
      ].join("; ");
    })()
    """

@Suite("JSON nesting")
struct JSONNestingTests {
    @Test("JSON.stringify of nested objects and arrays matches Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(jsonNestingScript, moduleName: "jsonnesting.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "jsonnesting.js")
                : try vm.loadModule(bytecode, sourceURL: "jsonnesting.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), jsonNestingExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("JSON.stringify ends with a RangeError after 512 levels, also on threads with small stacks", arguments: [512, 2048, 16_384])
    func largestDepth(stackKiB: Int) {
        nonisolated(unsafe) var results: [String?] = []
        let ran = ChamoisPlatform.runOnLargeStack(stackBytes: stackKiB << 10) {
            for gcStress in [false, true] {
                let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.heap.gcStress = gcStress
                results.append((try? vm.evaluate(jsonDepthScript)).flatMap { vm.readString($0) })
            }
        }
        #expect(ran)
        let error = "RangeError RangeError RangeError RangeError"
        let written = "3061 1021 1701 3057, 3067 1023 1707 3063, 3073 1025 1709 3069"
        func expected(_ upTo512: String) -> String {
            "\(upTo512), \(error), \(error), \(error), \(error), \(error); true; 121; RangeError; true; RangeError; 1201"
        }
        // Without optimization, the C writer uses 5,056 bytes of the native stack for 8 levels (448 with -O3).
        // So a thread with 512 KiB can be too small for 512 levels, and then the result is a RangeError.
        let small = stackKiB == 512 ? [expected(written), expected("\(error), \(error), \(error)")] : [expected(written)]
        #expect(results.count == 2 && results.allSatisfy { small.contains($0 ?? "") }, "\(results)")
    }
}
