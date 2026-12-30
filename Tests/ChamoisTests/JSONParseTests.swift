import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// `JSON.parse` of numbers, and of objects that the parser reads with templates of earlier objects
// (`jp_parse_object_template`). The expected strings come from Node.js.
private let jsonParseScript = #"""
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
    const digits = (n) => { let s = String(1 + r(9)); while (s.length < n) { const k = r(6); s += k === 0 ? "0" : k === 1 ? "9" : k === 2 ? "5" : String(r(10)); } return s; };
    const special = ["0", "-0", "0.0", "-0.0", "-0e5", "0e-400", "1e400", "268435455", "268435456", "-268435456", "-268435457", "268435455.0", "-268435456.0", "9007199254740991",
      "9007199254740993", "9007199254740992.5", "18446744073709551615", "18446744073709551616", "9999999999999999999", "99999999999999999999", "1e22", "1e23", "1e-22", "1e-23",
      "9007199254740991e22", "0.30000000000000004", "5e-324", "2.4703282292062327e-324", "1.7976931348623157e308", "1.7976931348623159e308"];
    // The text of a random number: up to 21 digits, exponents around the limits of the fast path, and ties.
    const num = () => {
      const sign = r(4) === 0 ? "-" : "";
      switch (r(9)) {
        case 0: return sign + digits(1 + r(21));
        case 1: { const d = digits(1 + r(20)), p = r(d.length); return sign + (p === 0 ? "0" : d.slice(0, p)) + "." + d.slice(p); }
        case 2: return sign + "0." + "0".repeat(r(25)) + digits(1 + r(20));
        case 3: return sign + digits(1 + r(20)) + "e" + (r(2) ? "-" : r(2) ? "+" : "") + r(26);
        case 4: { const d = digits(1 + r(19)); return sign + d[0] + (d.length > 1 ? "." + d.slice(1) : "") + "E" + (r(2) ? "-" : "") + r(330); }
        case 5: { buf.setUint32(0, u32()); buf.setUint32(4, u32()); const v = buf.getFloat64(0); return Number.isFinite(v) ? JSON.stringify(v) : "0"; }
        case 6: {
          const v = ((1n << 53n) + (BigInt(u32()) << 20n) + BigInt(r(1 << 20))) * 2n + 1n, q = r(5), t = String(v * 5n ** BigInt(q));
          return sign + t.slice(0, t.length - q) + (q ? "." + t.slice(t.length - q) : "");
        }
        case 7: return String((r(2000000) - 1000000) / [1, 10, 100, 1000, 3, 7][r(6)]);
        default: return special[r(special.length)];
      }
    };
    let wrong = 0;
    for (let i = 0; i < 3000; i++) { const t = num(), v = JSON.parse(t); put(v); if (!Object.is(v, Number(t))) wrong++; }
    out.push("numbers " + wrong + " " + h1 + " " + h2);
    // Lists of objects with one or two shapes, which the parser reads with templates.
    for (let round = 0; round < 60; round++) {
      const sizes = [1 + r(17), 1 + r(17)], parts = [], want = [];
      for (let i = 0; i < 12; i++) {
        const o = [];
        for (let k = 0, n = sizes[r(3) ? 0 : 1]; k < n; k++) {
          const kind = r(6);
          const t = kind < 3 ? num() : kind === 3 ? JSON.stringify("s" + r(1000) + "x".repeat(r(40))) : kind === 4 ? '"\\u00e9\\n' + r(10) + '"' : ["true", "null", "[1.5,2]", '{"q":0.1}', '{"q":{"z":[0.5,"a"]},"w":-7}'][r(5)];
          o.push('"k' + k + '"' + (r(30) ? ":" : " : ") + t); want.push(t);
        }
        parts.push("{" + o.join(r(30) ? "," : ", ") + "}");
      }
      const list = JSON.parse("[" + parts.join(",") + "]");
      let w = 0;
      for (const o of list) for (const k in o) {
        const t = want[w++], v = o[k];
        if (typeof v === "number") { put(v); if (!Object.is(v, Number(t))) wrong++; } else { const s = JSON.stringify(v); put(s); if (s !== JSON.stringify(JSON.parse(t))) wrong++; }
      }
      if (w !== want.length) wrong++;
    }
    out.push("objects " + wrong + " " + h1 + " " + h2);
    return out.join("\n");
    })();
    """#

private let jsonParseExpected = #"""
    numbers 0 3944468650 2940215846
    objects 0 313931462 1500348986
    """#

@Suite("JSON.parse")
struct JSONParseTests {
    @Test("numbers and objects match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        try checkInAllModes(jsonParseScript, expected: jsonParseExpected, name: "jsonparse.js")
    }

    // Each level that does not match its template after the nested value reads that value again. Without a limit,
    // the time is 3 times longer for each level: 14 levels needed 300,000,000 ns.
    @Test("nested objects that do not match their templates do not take exponential time")
    func nestedMisses() throws {
        let vm = JSVM()
        let result = try vm.run(try vm.loadModule(try JSCompiler.compile("""
            (() => {
              let good = '{"a":1,"b":1}', other = '{"a":1,"c":1}', bad = '{"a":1,"b" :1}';
              for (let i = 0; i < 14; i++) { good = `{"a":${good},"b":1}`; other = `{"a":${other},"c":1}`; bad = `{"a":${bad},"b" :1}`; }
              const text = `[${good},${other},${bad}]`, start = performance.now();
              let same = 0;
              for (let i = 0; i < 200; i++) if (JSON.stringify(JSON.parse(text)) === text.replaceAll(" ", "")) same++;
              return same + " " + (performance.now() - start < 20000);
            })();
            """, moduleName: "nested.js")))
        #expect(vm.readString(result) == "200 true")
    }
}
