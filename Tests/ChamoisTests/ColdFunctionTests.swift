import CChamoisABI
import Chamois
@testable import ChamoisVM
import Testing

// Functions that run only one time, as most functions do while an app starts. In a file-mapped image such a
// function has no inline caches, so property reads, writes, and builtins use the shapes directly
// (`LLP 0003#reads-and-writes-without-a-cache`). The program is each operation of `coldOperations` with each
// object of `coldReceivers`, in a function of its own. The expected hashes come from the output of Node.js.
private let coldPrelude = #"""
    const out = [], log = [];
    const isObject = (v) => (typeof v === "object" && v !== null) || typeof v === "function";
    function text(v) { return typeof v === "string" ? JSON.stringify(v) : typeof v === "symbol" ? v.toString() : Object.is(v, -0) ? "-0" : typeof v === "bigint" ? v + "n" : String(v); }
    function show(v, depth) {
      if (!isObject(v)) return text(v);
      const kind = typeof v === "function" ? "function" : Array.isArray(v) ? "array" : "object";
      if (depth > 2) return kind;
      let s = kind === "array" ? "[" : kind === "function" ? "f{" : "{";
      for (const k of Reflect.ownKeys(v)) {
        if (k === "stack") continue;
        const d = Reflect.getOwnPropertyDescriptor(v, k);
        if (kind === "function" && !d.enumerable) continue;
        const flags = (d.writable === false ? "r" : "") + (d.enumerable ? "" : "h") + (d.configurable ? "" : "p");
        s += (typeof k === "symbol" ? k.toString() : k) + (flags ? "/" + flags : "") + ":" + ("value" in d ? show(d.value, depth + 1) : (d.get ? "get" : "") + (d.set ? "set" : "")) + " ";
      }
      return s.trimEnd() + (kind === "array" ? "]" : "}") + (kind === "object" && Object.getPrototypeOf(v) === null ? "null" : "");
    }
    function t(name, make, run) {
      log.length = 0;
      const o = make();
      let r;
      try { r = show(run(o), 0); } catch (e) { r = "throws " + e.name; }
      out.push(name + ": " + r + (isObject(o) ? " of " + show(o, 0) : "") + (log.length ? " log " + log.join() : ""));
    }
    const S = Symbol("s"), H = Symbol("hidden");
    const ten = () => ({ a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8, i: 9, j: 10 });
    const many = (n) => { const o = {}; for (let i = 0; i < n; i++) o["p" + i] = i; o.a = "last"; return o; };
    const traps = (target) => new Proxy(target, {
      get(o, k, r) { log.push("get " + String(k)); return Reflect.get(o, k, r); },
      set(o, k, v, r) { log.push("set " + String(k)); return Reflect.set(o, k, v, r); },
      has(o, k) { log.push("has " + String(k)); return Reflect.has(o, k); },
      ownKeys(o) { log.push("keys"); return Reflect.ownKeys(o); },
      getOwnPropertyDescriptor(o, k) { log.push("desc " + String(k)); return Reflect.getOwnPropertyDescriptor(o, k); },
      defineProperty(o, k, d) { log.push("define " + String(k)); return Reflect.defineProperty(o, k, d); },
      deleteProperty(o, k) { log.push("delete " + String(k)); return Reflect.deleteProperty(o, k); },
    });
    class Base { constructor() { this.a = 1; } m(x) { return ["m", this.a, x]; } get g() { return "g" + this.a; } set g(v) { log.push("setter " + v); this.a = v; } static s = 4; static m() { return "static"; } }
    class Derived extends Base { #p = 5; constructor() { super(); this.b = 2.5; } get p() { return this.#p; } m(x) { return ["derived", super.m(x)]; } }
    const withGetters = () => ({ a: 1, get g() { log.push("getter"); return this.a; }, set g(v) { log.push("setter " + v); this.a = v; }, get only() { return [this.a]; }, set wo(v) { log.push("wo " + v); } });
    """#

private let coldReceivers = #"""
    ({})
    ({ a: 1 })
    ({ a: 1.5, b: -0, c: null, d: undefined })
    ({ a: { x: 1 }, b: [1, 2], c: "text", m(x) { return [this.c, x]; } })
    ({ b: 1, a: 2, 3: "three", 1: "one", "01": 0, "-1": 1, [S]: "sym" })
    ten()
    many(12)
    many(40)
    (() => { const o = many(40); for (let i = 0; i < 30; i++) delete o["p" + i]; return o; })()
    (() => { const o = ten(); delete o.a; delete o.e; return o; })()
    (() => { const o = { a: 1, b: 2 }; delete o.a; o.a = 3; return o; })()
    Object.create(null)
    Object.assign(Object.create(null), { a: 1, m: (x) => x })
    Object.create({ a: "inherited", m(x) { return x; }, get g() { return this.b; } }, { b: { value: 7, writable: true } })
    Object.create(Object.create({ a: "far", b: "far" }, { hidden: { value: 1 } }), { b: { value: "near", enumerable: false, writable: false } })
    Object.create(ten(), { a: { value: 0, enumerable: false }, z: { value: 1, enumerable: true } })
    Object.create([7, 8, 9])
    Object.create(traps({ a: 1 }))
    withGetters()
    Object.create(withGetters())
    Object.defineProperty({ b: 1 }, "a", { value: 1 })
    Object.create(Object.defineProperty({}, "a", { value: 1 }))
    Object.freeze({ a: 1, b: { c: 2 } })
    Object.seal({ a: 1, b: 2 })
    Object.preventExtensions({ a: 1 })
    new Base()
    new Derived()
    (class { static s = 4; static m(x) { return ["static", x]; } })
    (class extends Base { static b = 2; static get g() { return "static" + this.b; } })
    function named(p, q) {}
    Object.assign(() => 1, { a: 1, m: 2 })
    [1, , 2.5, "x"]
    Object.assign([1, 2], { a: 1, [S]: 2 })
    Object.assign(new Array(4), { 9: 1 })
    new String("wxyz")
    Object.assign(new String("ab"), { a: 1 })
    new Number(5)
    "text"
    "\u017c\u00f3\u0142w"
    12.5
    true
    null
    undefined
    S
    10n
    traps({ a: 1, b: 2, m() { return log.length; } })
    new Proxy([1, 2], {})
    new Map([["a", 1]])
    Object.assign(new Set([1]), { a: 1 })
    new Date(0)
    Object.assign(/x/gi, { a: 1 })
    Object.assign(Object.create(Error.prototype), { a: 1, message: "message" })
    new Uint8Array([1, 2, 3])
    Object.assign(new Float64Array(2), { a: 1 })
    (function () { return arguments; })(1, "two", 3)
    (function (p) { "use strict"; arguments.a = p; return arguments; })(1, 2)
    (function (p, q) { arguments[1] = "changed"; q = p; return arguments; })(1, 2)
    (function* () { yield 1; })()
    Promise.resolve(1)
    Object.assign(JSON.parse('{"a":1,"b":{"c":[1,2]},"m":null}'), { [S]: 1 })
    ({ __proto__: { a: 1, c: 2, [S]: 1 }, b: 2, [H]: 3 })
    """#.split(separator: "\n")

private let coldOperations = #"""
    o.a
    o.missing
    o.length
    o.g
    o[k]
    o["1"]
    o[1]
    o[S]
    o.a = 5
    o.a = { n: 1 }
    o.fresh = 1.5
    (o.f1 = 1, o.f2 = "two", o.f3 = [3], o.f4 = -0, o.f5 = null, o.f6 = 0.1)
    o[k] = "elem"
    o[fresh] = 1e21
    o[S] = 3
    o[2] = "index"
    o.g = 4
    o.wo = 4
    (() => { "use strict"; o.a = 6; o.b = 7; o.added = 8; return o.a; })()
    o.m(9)
    o[m](9)
    o.m?.(9)
    o.hasOwnProperty(k)
    Object.prototype.hasOwnProperty.call(o, "b")
    Object.prototype.toString.call(o)
    Array.prototype.slice.call(o, 1)
    Object.getOwnPropertyDescriptor(o, "a")
    Object.getOwnPropertyDescriptor(o, fresh)
    Object.getOwnPropertyDescriptor(o, "g")
    Object.getOwnPropertyDescriptor(o, 1)
    Object.getOwnPropertyDescriptor(o, S)
    "a" in o
    k in o
    fresh in o
    1 in o
    S in o
    "toString" in o
    (() => { const l = []; for (const p in o) l.push(p); return l; })()
    (() => { const l = []; for (const p in o) { l.push(p, o[p]); delete o.b; o.late = 1; } return l; })()
    (() => { const { a, ...rest } = o; return [a, rest]; })()
    (() => { const { ...rest } = o; rest.more = 1; return rest; })()
    (() => { const { [k]: x, b, missing = 3, ...rest } = o; return [x, b, missing, rest]; })()
    ((({ b, ...rest }) => rest)(o))
    Object.assign({}, o)
    Object.assign({ b: 0, z: 1 }, o, null, { b: 9 })
    Object.assign(o, { a: 8, n: 1.5, [S]: 2 })
    Object.assign(o, { x1: 1, x2: 2, x3: 3, x4: 4, x5: 5, x6: 6 })
    Object.assign([], o)
    ({ z: 1, ...o, b: "after" })
    Object.keys(o)
    Object.values(o)
    Object.entries(o)
    Object.getOwnPropertyNames(o).sort()
    Object.defineProperty(o, "a", { value: "defined" })
    Object.defineProperty(o, "acc", { enumerable: true, get() { return [this === o]; } })
    Object.defineProperty(o, "data", { enumerable: true, configurable: true, writable: true, value: 2.5 })
    Object.defineProperty(o, k, { get: undefined, set(v) { log.push("new setter"); } })
    delete o.a
    (() => { "use strict"; return delete o.b; })()
    o instanceof Object
    o instanceof Base
    o instanceof Uint8Array || o instanceof Float64Array ? 0 : Object.freeze(o)
    o.a++
    o.a += "x"
    o.a ??= 3
    o?.a?.x
    o.constructor === Object
    JSON.stringify(o)
    """#.split(separator: "\n")

/// The FNV-1a hashes of the lines of each operation. There are three hashes for an operation: the first one is
/// for the objects 0, 3, 6, and so on.
private let coldExpected: [UInt64] = [
    0x6a301fff97d98e9f, 0xf069d099f35489ac, 0xc6c7157096f8bcde, 0xc5cc12610f0ea033, 0xa024189d54461c58, 0xbca95540a77059c8,
    0xa72d55ab803f1170, 0x767272eca3032618, 0x5a32f222a9c95852, 0x4e6dba6aa22b4a84, 0xb5a4cb3e4f8b0943, 0x08720a50f13ef5c8,
    0xb36daecd66ce59e3, 0x2bb232cda9250dfc, 0xca4c63e8e27f924e, 0x8d32ce5f7f8071e4, 0x38e5b33ccc785c59, 0xfe76f6566a64e490,
    0x0d422e72f47aed7f, 0x30dab4dcedc6e6dd, 0xa18a46b64d188d18, 0x67652d0e8dfd5962, 0x1d693bda0f4b0357, 0x435c0036a9c52ec1,
    0xf5eedd20e85514ec, 0xaa4a1a99e7be89d4, 0xeb65f602c73ccaa2, 0x7668daeb3fb92587, 0xb29df53b61cb945e, 0xfdcef0bb27bd79ea,
    0x59798a934c575f0a, 0x4d49e5fe368d1b92, 0x4ff7e91cd4874e1a, 0x4ab534cc942db86c, 0x645c82ebce3b2608, 0xe8270eb45c92c1f4,
    0xb39348ba517df129, 0x83b7dce1004fa464, 0xbe5af46245896ed0, 0x80456d43a525be49, 0xe52f821081d4c1d2, 0xdbd937d3fb963e30,
    0x7d05d438ac7d8342, 0xa09e14413ad57a99, 0x251b3691123622f8, 0xc09e3ab9bf33fcba, 0x61acc94285a58b85, 0xdf09a3432a6bd343,
    0x4bf7801096a4cf9f, 0x825d6fa1004efdc2, 0xd70e73a726838e56, 0xb83371703d292ae5, 0x14d6f522d848f76a, 0x7db7f9ac0ebdbebe,
    0xc322a28a59ab6159, 0x52ff38416f9b5d20, 0x97bd71a09142e647, 0x5cc52674bbac4cc0, 0xedb7b0043ef6e7a2, 0x41bfdb00b9c925ac,
    0xd5b0288079559bc0, 0xaf5eb72ebe0921c6, 0x22acd3b7d4269894, 0x266e50f19cd78618, 0x393342d94c6d380f, 0x48a7e773038e8544,
    0x0cc37fec5cb6ce72, 0x8ee9ddade71a86b1, 0x4f48f6190dd0fc41, 0x7d7addf9fabc6a60, 0xc005d7fc8947fef9, 0x76625ce952f7079e,
    0xc68755ad347df6e9, 0x6ba7ab4d7d03b42f, 0xc9b93e720e0a43cb, 0xab1e980541604f8b, 0x30dc818ed1c00acf, 0x3e4a79f75849b987,
    0x8b9a4d91f51a5d29, 0x3d830be1291ea787, 0x5b0118aab20d41fb, 0xe804a1911a551086, 0x5baa9d91e93541c0, 0xa983514333e1aa1c,
    0x6abfbe3c54fd2404, 0x7c0328f9baf315ac, 0x4be235f4cdfa7d81, 0x4f52c7ecd015be63, 0x32955e4859c98af1, 0x753dc30a42a67163,
    0x932320b782c897d2, 0x433261c518ef786f, 0xb69abc3c4323b95f, 0x17dad0779ef1ce97, 0xc88ef0436cb5c893, 0x3eeeac1251ccd28d,
    0xc0d61add29a8941a, 0xe4ca55438e0a0b7b, 0x0220a01ea6f574f1, 0x0ddba614dc9184a6, 0xd3c4426c15cfbf54, 0xa8cf880ec657654b,
    0xea203832cdb3bef7, 0x482ffac8ffd6965e, 0x34818b74b8b1269c, 0x1734305f94b69443, 0x78215b74bbe8cf6f, 0x5aefa979e7c14f35,
    0xc91afcf28823432b, 0x67b95e9826fd0e31, 0x9198038e80455929, 0x2c59c6c6a8fed1bd, 0xc6c134aa3eb5052b, 0x45ec7731f3e4e457,
    0xccf6e24618e3fde5, 0x476073eff31464d1, 0x6e91445d4a9d77c7, 0xa35652d1d3fcf5f6, 0x0c376980b22c61de, 0xf7452a30536b0e8e,
    0xc63757039589e273, 0xacc75ac75ae5a2ee, 0x4907609bf694eedc, 0x9bf56105a28db760, 0x049026b40dea01d3, 0xcb837089b5e80928,
    0x626b241f7563c9c9, 0x46ace3c115cd0e36, 0x04a07dd367d4d009, 0xb3ee80c9c6c5c929, 0x7517950669484200, 0x9d9eccc85d4e4cad,
    0x2b9a02c185a67d14, 0x277d7e8b215d9410, 0x0ccd605fecb14698, 0x5149796ee9002f18, 0x7824623a21104c6b, 0xc5cce9c61a872993,
    0x104a1dff65e6d3f5, 0x2f0ea0f51063b116, 0x1130167a828830cf, 0xd71685081585c13c, 0xed16ca9ccde9f6b3, 0x2f5238c65eaadfc7,
    0xcf09356461e66805, 0x83f9ab9abb16a570, 0xbbe8144c5c18d9d4, 0x5df5f6f0deb92a12, 0x0048f4df6b37e96c, 0xeb369b6a95ff5611,
    0x4a09739566675478, 0x7e1ae1388b73474d, 0xda27d36605036480, 0x6e55ffd714f42193, 0x8e5814d3a7237ea3, 0x5d7a71f7e04e7715,
    0xed5305a7e0cb874b, 0x9a504c2bdbe75ddf, 0xaebbe0b1a8033a64, 0x08b64a02e0990a93, 0xf6ac04494aaf707d, 0x47a4a150a16c1c6c,
    0x3edc2baac5590330, 0xf6c3171c6db8158b, 0x45aef7e56855507a, 0xba9e27d6c4e9eb12, 0xca5d4e1663d6e995, 0xd53467f5e268fa46,
    0xdb918cfbbc630c9e, 0xa2968f765f646c33, 0xfce488c76b8de997, 0x664616a63c4a2ff8, 0x307e64823f7fce21, 0xbe7c79384b595514,
    0xdf4b2941fafc2cc0, 0xa942d7254f18c31f, 0x2de41bf2d66d0ceb, 0xb4fe7c13c8a33aa0, 0x126ee77d48bf1003, 0xa590cae787000021,
    0xbae982f9fe32ae48, 0x6a80162e7f278a2f, 0x57fda0f3c544fac0, 0x885c94664b0dedcb, 0x9f3bc7b061f2c90c, 0xf8f03d6e339579ae,
    0xe2c3353d199174ec, 0xa405ca014b933a04, 0xe36492d5591b6fc5, 0xddd689208c8487d0, 0xc74051c847b11099, 0x5161d673eeb00087,
    0x94cccb7a65d0b8ef, 0xff108cb3c7d3ee9f, 0x89b65b994e18e932, 0xc5daa9dc5ce79cfe, 0xc8be5b8f195f2e3c, 0xf1ec2d173dd0c68a,
    0xd68165a099cfd93f, 0xe3af231e1d9d24f0, 0x8b1612e841232bca, 0x281d3081b709d406, 0x020b0c4d6443c563, 0x1b565666139e55a4,
]

private func coldProgram(_ operations: Range<Int>, _ hasGroup: (_ operation: Int, _ group: Int) -> Bool) -> String {
    var source = "(function () {\nconst k = \"a\", m = \"m\", fresh = \"fresh\";\n\(coldPrelude)\n"
    for i in operations {
        for (j, receiver) in coldReceivers.enumerated() where hasGroup(i, j % 3) {
            source += "t(\"\(i) \(j)\", () => \(receiver), (o) => \(coldOperations[i]));\n"
        }
    }
    return source + "return out.join(\"\\n\");\n})()"
}

@Suite("Functions that run one time")
struct ColdFunctionTests {
    /// The operations whose results differ from Node.js, with the results.
    private func wrongOperations(_ mode: String, _ operations: Range<Int>, _ runs: [(nurseryBytes: Int, gcStress: Bool)]) throws -> [String] {
        // Clang needs a long time for this program, so AOT code uses a third of the objects for each operation.
        let isAOT = mode == "AOT with UBSan", hasGroup = { !isAOT || ($0 + $1) % 3 == 0 }
        let bytecode = try JSCompiler.compile(coldProgram(operations, hasGroup), moduleName: "cold.js")
        let aotLib = isAOT ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized(), trusted = mode == "trusted mapped image"
        var wrong: [String] = []
        for run in runs {
            let vm = JSVM(
                nurseryBytes: run.nurseryBytes,
                oldSemiSpaceBytes: 8 * 1024 * 1024,
                configuration: JSVMConfiguration(skipBytecodeChecksum: trusted)
            )
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = run.gcStress
            let loaded = mode.hasSuffix("mapped image")
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: !trusted) }, sourceURL: "cold.js")
                : try vm.loadModule(bytecode, sourceURL: "cold.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let result = try #require(vm.readString(try vm.run(loaded)))
            var lines: [Int: [Substring]] = [:]
            for line in result.split(separator: "\n") {
                let numbers = line.prefix { $0 != ":" }.split(separator: " ").compactMap { Int($0) }
                if numbers.count == 2 { lines[numbers[0] * 3 + numbers[1] % 3, default: []].append(line) }
            }
            for index in (operations.lowerBound * 3)..<(operations.upperBound * 3) where hasGroup(index / 3, index % 3) {
                let text = lines[index, default: []].joined(separator: "\n")
                let hash = text.utf8.reduce(into: 0xcbf2_9ce4_8422_2325 as UInt64) { $0 = ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
                if hash != coldExpected[index] {
                    wrong.append("\(coldOperations[index / 3]) (nursery: \(run.nurseryBytes), GC stress: \(run.gcStress)):\n\(text)")
                }
            }
        }
        return wrong
    }

    @Test("one operation in each function matches Node.js", arguments: ["interpreter", "mapped image", "trusted mapped image", "JIT"])
    func matchesNode(mode: String) throws {
        #expect(coldExpected.count == coldOperations.count * 3)
        let wrong = try wrongOperations(mode, coldOperations.indices, [(2 * 1024 * 1024, false), (4096, false), (32_768, true)])
        #expect(wrong == [])
    }

    @Test("one operation in each function matches Node.js (AOT with UBSan)", arguments: 0..<4)
    func aotMatchesNode(part: Int) throws {
        let count = coldOperations.count
        let wrong = try wrongOperations("AOT with UBSan", (part * count / 4)..<((part + 1) * count / 4), [(32_768, false), (32_768, true)])
        #expect(wrong == [])
    }

    @Test("a rollback, a fork, and a snapshot replace the shapes that cold functions read")
    func otherShapes() throws {
        // Each call of `use` runs a function that did not run before.
        let functions = (0..<60).map { i in
            """
            (o) => { o.n\(i % 7) = 1; o.own\(i) = \(i); o.b = "b"; const { b, ...rest } = o;
              return [o.own\(i), o.base, o.sum, "own\(i)" in o, Object.getOwnPropertyDescriptor(o, "own\(i)").value, Object.keys(o).length, Object.keys(rest).join("")].join(); }
            """
        }
        let source = """
            class Base { constructor() { this.a = 1; } get sum() { return this.a + this.own; } get own() { return 1; } get base() { return "base" + this.a; } }
            const functions = [\(functions.joined(separator: ",\n"))];
            let next = 0;
            globalThis.use = (i) => functions[i](new Base());
            globalThis.other = (name, count) => { let n = 0; for (let i = 0; i < count; i++) { const o = { [name + i]: 1 }; o["x" + (i % 9)] = 2; n += Object.keys(o).length; } return n; };
            """
        let image = try JSCompiler.compile(source, moduleName: "cold.js").serialized()
        func check(_ vm: JSVM, _ calls: Range<Int>, _ label: String) throws {
            for i in calls {
                let expected = "\(i),base1,2,true,\(i),4,an\(i % 7)own\(i)"
                #expect(vm.readString(try vm.evaluate("use(\(i))")) == expected, "\(label), function \(i)")
            }
        }
        for (trusted, gcStress) in [(false, false), (true, false), (true, true)] {
            let vm = JSVM(
                nurseryBytes: 64 * 1024,
                oldSemiSpaceBytes: 8 * 1024 * 1024,
                configuration: JSVMConfiguration(skipBytecodeChecksum: trusted)
            )
            vm.heap.gcStress = gcStress
            _ = try vm.run(vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: !trusted) }, sourceURL: "cold.js"))
            try check(vm, 0..<5, "first calls")
            let checkpoint = try vm.checkpoint()
            for round in 0..<3 {
                // More than 512 new shapes, and other properties in the memory of the old ones.
                #expect(try vm.evaluate("other('round\(round)_', \(600 * (round + 1)))").asNumber == Double(1200 * (round + 1)))
                try check(vm, (5 + round)..<(20 + round), "round \(round)")
                try vm.rollback(to: checkpoint)
                try check(vm, 20..<25, "after rollback \(round)")
                try vm.rollback(to: checkpoint)
            }
            let fork = try checkpoint.fork()
            _ = try vm.evaluate("other('vm', 700)")
            try check(fork, 25..<35, "fork")
            _ = try fork.evaluate("other('fork', 700)")
            try check(vm, 25..<35, "source of the fork")
            try check(fork, 35..<45, "fork with new shapes")
            let restored = try JSVM(snapshotData: vm.serializeSnapshot())
            try check(restored, 45..<60, "snapshot")
        }
    }
}
