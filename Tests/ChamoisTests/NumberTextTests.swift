import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// The text of numbers of all sizes (random bits, short decimals, sums, subnormal numbers, numbers near powers of
// 2 and 10), and powers. The expected string comes from Node.js. Powers without an exact result depend on the C
// library, so the test does not use them.
private let numberTextScript = #"""
    (function () {
    const out = [], bits = new Uint32Array(2), dbl = new Float64Array(bits.buffer);
    let a = 123456789, b = 362436069;
    const next = () => { let t = a ^ (a << 11); a = b; b = (b ^ (b >>> 19) ^ t ^ (t >>> 8)) >>> 0; return b; };
    let hash = 0, wrong = 0;
    const add = (s) => { for (let k = 0; k < s.length; k++) hash = (Math.imul(hash, 31) + s.charCodeAt(k)) | 0; };
    // The text of a number in five ways. It must read as the same number.
    const check = (x) => {
      const s = String(x);
      if (Number(s) !== x || JSON.stringify(x) !== s || `${x}` !== s || JSON.stringify([x, 0.5])!== "[" + s + ",0.5]" || JSON.stringify({ v: x }) !== '{"v":' + s + "}") { if (x === x && x !== Infinity && x !== -Infinity) wrong++; }
      add(s + ";");
    };
    const section = (name, n, f) => { hash = 0; wrong = 0; for (let i = 0; i < n; i++) check(f(i)); out.push(name + " " + hash + " " + wrong); };
    section("random bits", 1500, () => { bits[0] = next(); bits[1] = next(); return dbl[0]; });
    section("short decimals", 1500, () => (next() % 10 ** (1 + next() % 9)) / 10 ** (next() % 12) * (next() & 1 ? 1 : -1));
    section("sums", 1500, (i) => -122.5 + i / 1e5);
    section("fractions", 1500, () => next() / 4294967296);
    section("large", 700, () => next() * Number("1e" + next() % 30));
    section("small", 700, () => next() / Number("1e" + (10 + next() % 300)));
    section("subnormal", 500, () => { bits[0] = next(); bits[1] = next() % 1048576 >>> next() % 20; return dbl[0]; });
    section("near powers of two", 1000, (i) => { bits[0] = 0; bits[1] = (i * 2 << 20) >>> 0; const p = dbl[0]; bits[0] = next() % 3; return i % 2 ? p : dbl[0]; });
    section("near powers of ten", 640, (i) => { const p = Number("1e" + (i - 325)); dbl[0] = p; if (i % 3 && p > 0) bits[0] += i % 3 === 1 ? 1 : -1; return dbl[0]; });
    section("up to seven decimals", 2000, (i) => { const k = i % 8; return (next() % 10 ** (1 + next() % 9) + (next() % 10 ** k) / 10 ** k) * (next() & 1 ? 1 : -1); });
    section("near six decimals", 1500, (i) => { dbl[0] = (next() % 10 ** (1 + next() % 8)) / 1e6 + next() % 10 ** (i % 9); bits[0] += i % 3 - 1; return dbl[0]; });
    section("near the limits", 600, (i) => { dbl[0] = [1e8, 99999999.999999, 1e-6, 5e-7, 1.5e-6, 0.000999, 1, 9.999999, 10.000001, 99.5][i % 10]; bits[0] += (i / 10 | 0) - 30; return dbl[0]; });
    out.push([0.1, 0.2 + 0.1, 1 / 3, 100, 1e21, 123456789012345680000, 1e-6, 1e-7, 1.5e-7, 12345.678, 5e-324, 1.7976931348623157e308, 2.2250738585072014e-308, 9007199254740993, 4.35, 0.000001234, 1e300 * 10, -1e-9, 999999999999999.9, 99999999999999.98, 0.1 + 0.7, 4503599627370495.5, 4503599627370497.5, 1.005, 35.5 * 1.1].join(" "));
    out.push([[2, 0.5], [9, 0.5], [2, 2], [1.1, 2], [-3, 2], [-0, 0.5], [0, 0.5], [Infinity, 0.5], [-Infinity, 0.5], [NaN, 2], [-0, 2], [1e200, 2], [1, Infinity], [-1, -Infinity], [2, -2], [NaN, 0], [-8, 1 / 3], [4, 1.5]].map(([x, y]) => { const p = Math.pow(x, y), q = x ** y; return Object.is(p, q) ? (Object.is(p, -0) ? "-0" : p) : "different " + p + " " + q; }).join(" "));
    return out.join("\n");
    })()
    """#

private let numberTextExpected = #"""
    random bits -369233078 0
    short decimals -1766074960 0
    sums -1599523836 0
    fractions -1316867397 0
    large 978563849 0
    small -126486353 0
    subnormal -1909947312 0
    near powers of two -861120827 0
    near powers of ten -1427755453 0
    up to seven decimals -1598398342 0
    near six decimals -2411233 0
    near the limits -38340567 0
    0.1 0.30000000000000004 0.3333333333333333 100 1e+21 123456789012345680000 0.000001 1e-7 1.5e-7 12345.678 5e-324 1.7976931348623157e+308 2.2250738585072014e-308 9007199254740992 4.35 0.000001234 1e+301 -1e-9 999999999999999.9 99999999999999.98 0.7999999999999999 4503599627370495.5 4503599627370498 1.005 39.050000000000004
    1.4142135623730951 3 4 1.2100000000000002 9 0 0 Infinity Infinity NaN 0 Infinity NaN NaN 0.25 1 NaN 8
    """#

@Suite("Number Text")
struct NumberTextTests {
    @Test("numbers as text, and powers, match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(numberTextScript, moduleName: "numbertext.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "numbertext.js")
                    : try vm.loadModule(bytecode, sourceURL: "numbertext.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), numberTextExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
