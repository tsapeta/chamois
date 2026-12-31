import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Calls of builtins with their own handlers in the interpreter (`LLP 0003#builtin-method-dispatch`): `sort` of numbers
// with a radix sort (`LLP 0003#sort-in-c`), the methods of `WeakMap`, and `shift`, `unshift`, and `splice`. The
// expected string comes from Node.js.
private let queueScript = #"""
    (function () {
    let s0 = 0x9e3779b9, s1 = 0x243f6a88, s2 = 0xb7e15162, s3 = 0xdeadbeef;
    const u32 = () => { const t = s0 ^ (s0 << 11); s0 = s1; s1 = s2; s2 = s3; s3 = (s3 ^ (s3 >>> 19)) ^ (t ^ (t >>> 8)); return s3 >>> 0; };
    const r = (n) => u32() % n;
    const buf = new DataView(new ArrayBuffer(8));
    let h1 = 0x811c9dc5, h2 = 0x1234567;
    const mix = (x) => { h1 = Math.imul(h1 ^ x, 0x01000193) >>> 0; h2 = (Math.imul(h2, 31) + x) >>> 0; };
    const put = (v) => {
      if (typeof v === "number") { buf.setFloat64(0, v); mix(buf.getUint32(0)); mix(buf.getUint32(4)); return; }
      const t = String(v); mix(t.length); for (let i = 0; i < t.length; i++) mix(t.charCodeAt(i));
    };
    const out = [];
    // Numbers of all kinds, with sizes around the limits between the algorithms, and lists that are nearly in order.
    const gens = [
      () => r(1000), () => r(2 ** 31) - 2 ** 30, () => u32() - 2 ** 31, () => u32() * 1000 - 1e12, () => (r(2000) - 1000) / 8,
      () => [0, -0, 1e-320, -1e-320, 5e-324, 1, -1, 1.7976931348623157e308][r(8)], () => { buf.setUint32(0, u32()); buf.setUint32(4, u32()); const v = buf.getFloat64(0); return Number.isFinite(v) ? v : 1; },
      () => r(50) === 0 ? undefined : r(100), () => r(3) ? r(10) : 268435455 + r(5) - 2, () => -r(300000000)];
    const compare = [(a, b) => a - b, (a, b) => b - a, undefined, (a, b) => a < b ? -1 : a > b ? 1 : 0, function (a, b) { return a - b; }];
    const sizes = [0, 1, 2, 3, 15, 16, 17, 32, 33, 64, 65, 127, 128, 129, 200, 256, 257, 700];
    for (let round = 0; round < 150; round++) {
      const n = sizes[r(sizes.length)], g = gens[r(gens.length)], shape = r(6), a = [];
      for (let i = 0; i < n; i++) a.push(g());
      if (shape === 1 || shape === 3) a.sort((x, y) => x - y);
      if (shape === 2) a.sort((x, y) => y - x);
      if (shape === 3 && n > 4) { a[r(n)] = g(); a[r(n)] = g(); }
      if (shape === 4 && n > 2) delete a[r(n)];
      const f = compare[r(compare.length)], b = r(4) === 0 ? a.toSorted(f) : a.sort(f);
      put(b.length); for (let i = 0; i < b.length; i++) if (i in b) put(b[i]); else mix(99);
    }
    out.push("sort " + h1 + " " + h2);
    // The warm calls of a weak collection see objects, functions, symbols, and values that cannot be keys.
    const wm = new WeakMap(), ws = new WeakSet(), keys = [];
    for (let i = 0; i < 90; i++) keys.push(i % 3 ? { i } : i % 2 ? () => i : function () {});
    const get = (m, k) => m.get(k), has = (m, k) => m.has(k), set = (m, k, v) => m.set(k, v), del = (m, k) => m.delete(k);
    for (let i = 0; i < 6000; i++) {
      const k = r(40) ? keys[r(90)] : [1, "a", null, undefined, Symbol.iterator][r(5)];
      let x;
      try {
        switch (r(5)) {
          case 0: x = set(wm, k, r(2) ? i : { i }) === wm; break;
          case 1: x = get(wm, k); if (typeof x === "object" && x) x = x.i; break;
          case 2: x = has(wm, k); break;
          case 3: x = del(wm, k); break;
          default: x = r(2) ? ws.add(k) === ws : ws.has(k);
        }
      } catch (e) { x = e.constructor.name; }
      put(x); if (r(100) === 0) keys[r(90)] = { i };
    }
    out.push("weak " + h1 + " " + h2);
    const q = [], show = (v) => typeof v === "object" && v ? v.i : v;
    const shift = (a) => a.shift(), unshift = (a, ...v) => a.unshift(...v), splice = (a, i, d, ...v) => a.splice(i, d, ...v);
    for (let i = 0; i < 5000; i++) {
      let x;
      switch (r(8)) {
        case 0: x = shift(q); break;
        case 1: x = unshift(q, i); break;
        case 2: x = unshift(q, i / 2, "s" + i); break;
        case 3: x = splice(q, r(20) - 5, r(4)).length; break;
        case 4: x = splice(q, r(q.length + 1), r(3), { i }, i, i + 0.5).length; break;
        case 5: x = q.push(i, i * 1.5); break;
        case 6: x = q.splice(r(9)).length; break;
        default: x = q.unshift();
      }
      put(show(x)); put(q.length); if (r(50) === 0) for (const v of q) put(show(v));
    }
    // Lists with one kind of value, and lists on both sides of the limit for old objects.
    for (const make of [(i) => i, (i) => i + 0.5, (i) => "s" + i, (i) => ({ i })]) {
      const a = Array.from({ length: 400 }, (_, i) => make(i));
      for (let i = 0; i < 300; i++) { put(show(a.shift())); if (i % 3 === 0) a.unshift(make(-i)); if (i % 5 === 0) put(a.splice(i % 50, 2, make(i)).map(show).join()); }
      put(a.map(show).join());
    }
    out.push("queue " + h1 + " " + h2);
    return out.join("\n");
    })();
    """#

private let queueExpected = #"""
    sort 2338990773 1692905543
    weak 1673544615 2846265089
    queue 1140382631 3638590649
    """#

@Suite("Number Sorts, Weak Maps, and Queues")
struct NumberSortAndQueueTests {
    @Test("sort, weak collections, shift, unshift, and splice match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        try checkInAllModes(queueScript, expected: queueExpected, name: "queues.js")
    }
}

/// Runs a script in the interpreter, from a mapped image, with the JIT, and as AOT code with UBSan, each with 3 kinds of nurseries. `setup`
/// prepares each VM.
func checkInAllModes(_ script: String, expected: String, name: String, setup: (JSVM) throws -> Void = { _ in }) throws {
    let bytecode = try JSCompiler.compile(script, moduleName: name)
    let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
    defer { withExtendedLifetime(aotLib) {} }
    let image = bytecode.serialized()
    for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            try setup(vm)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: name)
                : try vm.loadModule(bytecode, sourceURL: name)
            if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
