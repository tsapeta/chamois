import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Patterns that fall back from Tier-1 DFA to the Tier-1b 64-state bit-parallel Glushkov NFA
// (DFA state explosion, lazy quantifiers, larger bounded repeats, and tricky leftmost-start
// alternations / EOF anchors). The expected string comes from Node.js.
private let regExpBitParallelScript = #"""
    (function () {
      const patterns = [
        /a.{0,12}b/g,
        /a.{1,10}b/g,
        /[a-z]{2,12}[0-9]/g,
        /(?:a|b)*a.{6}b/,
        /(?:alpha|beta|gamma|delta|epsilon|zeta|eta|theta|iota)/g,
        /(?:foo|bar|baz|qux|quux|corge|grault|garply|waldo|fred)/gi,
        /.*foo.*bar/,
        /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi,
        /[a-z]{10,15}/g,
        /(?:01|10){5,8}/g,
        /a.*?b.*?c/g,
        /(?:foo|bar).*?baz/g,
        /<([a-z]+).*?>.*?<\/[a-z]+>/gi,
        /[a-z]+?foo/g,
        /a{1,10}?b/g,
        /(?:a|ab)+?c/g,
        /a*?$/,
        /a.*b|c/g,
        /a+b|c/g,
        /x.*d|ab/g,
        /a.*b$|x/g,
        /a$|b/g,
        /a|b$/g,
        /(?:a|b?)$/,
        /(?:ab|a)b/g,
        /(?:a)?(?:ab)?/g,
        /x(a|b$)/,
        /a$b/,
        /(a$|b){2,}/,
        /(a$|b?){2,}/,
        /^(?:foo|bar|baz|qux|hello|world){2,3}$/i,
        /(foo|bar|baz).{0,10}(qux|quux)/g,
        /([a-z0-9._%+-]+)@([a-z0-9.-]+)\.([a-z]{2,10})/gi,
      ];
      const subjects = [
        "",
        "a",
        "ab",
        "axb",
        "axcyb",
        "xxabcd",
        "xxab_ab",
        "aaac",
        "aaab",
        "ba",
        "baa",
        "xxb",
        "foo1234567890qux bar99quux",
        "user.name+tag@sub.example.com and bad@x",
        "id=550e8400-e29b-41d4-a716-446655440000!",
        "alpha beta gamma delta epsilon zeta eta theta iota",
        "<div>hello</div><span>world</span>",
        "a123456789012b a1234567890123b",
        "0110011001100110",
        "zażółć alpha é 550e8400-e29b-41d4-a716-446655440000 żółć",
        "a".repeat(35) + "c",
        "x".repeat(40) + "foo" + "y".repeat(40) + "bar",
        "foobaz barxxxxyyyyzzz",
      ];
      const results = [];
      for (const re of patterns) {
        let hash = 0;
        let found = 0;
        const sticky = new RegExp(re.source, re.flags.includes("y") ? re.flags : re.flags + "y");
        const global = new RegExp(re.source, re.flags.includes("g") ? re.flags : re.flags + "g");
        for (const s of subjects) {
          const parts = [];
          re.lastIndex = 0;
          const m = re.exec(s);
          if (m) { found++; parts.push(m.index, m.join("|"), re.lastIndex); }
          re.lastIndex = 0;
          parts.push(re.test(s), s.search(re), s.replace(re, "<$&$1>"), s.replace(re, ""), s.replace(re, (x, y) => x.length + ":" + String(y)));
          for (const at of [0, 1, 4, s.length]) {
            sticky.lastIndex = at;
            const y = sticky.exec(s);
            parts.push(y ? y.index + ":" + y[0] + ":" + sticky.lastIndex : "-");
            global.lastIndex = at;
            parts.push(global.test(s), global.lastIndex);
          }
          parts.push((s.match(global) || []).join("~"), s.split(re).join("^"), s.replace(global, "_"));
          const text = parts.join("\u0001");
          for (let k = 0; k < text.length; k++) hash = (Math.imul(hash, 31) + text.charCodeAt(k)) | 0;
        }
        results.push(re + " " + found + " " + hash);
      }
      let seed = 98765;
      function rnd(n) { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 16) % n; }
      function pick(a) { return a[rnd(a.length)]; }
      const atoms = ["a", "b", "c", "x", "1", ".", "\\d", "\\w", "[a-c]", "[^a]", "[0-9a-f]"];
      function quant() { return pick(["", "", "*", "+", "?", "*?", "+?", "??", "{1,4}", "{0,6}", "{2,5}?"]); }
      function genSeq(d) {
        let s = "";
        const len = rnd(3) + 1;
        for (let i = 0; i < len; i++) {
          if (d > 0 && rnd(4) === 0) s += pick(["(?:", "("]) + genAlt(d - 1) + ")" + pick(["", "?", "*?", "+"]);
          else s += pick(atoms) + quant();
        }
        return s;
      }
      function genAlt(d) {
        let s = genSeq(d);
        const n = pick([0, 1, 2, 3]);
        for (let i = 0; i < n; i++) s += "|" + genSeq(d);
        return s;
      }
      const rSubjs = ["", "a", "abc", "aaabbcx1", "xxa123bc", "zażółć abc 12", "aaaaaaaab", "0f1a2b3c"];
      let rHash = 0, rMatches = 0;
      for (let i = 0; i < 250; i++) {
        const src = pick(["", "", "", "^"]) + genAlt(1) + pick(["", "", "", "$"]);
        const re = new RegExp(src, pick(["", "g", "i", "s", "y"]));
        for (const s of rSubjs) {
          re.lastIndex = 0;
          const m = re.exec(s);
          if (m) rMatches++;
          re.lastIndex = 0;
          const t = (m ? m.index + ":" + m.join("|") : "-") + "|" + re.test(s) + "|" + s.search(re) + "|" + s.replace(re, "[$&]");
          for (let k = 0; k < t.length; k++) rHash = (Math.imul(rHash, 31) + t.charCodeAt(k)) | 0;
        }
      }
      results.push("rand:" + rMatches + ":" + rHash);
      return results.join("\n");
    })()
    """#

private let regExpBitParallelExpected = #"""
    /a.{0,12}b/g 10 1388242487
    /a.{1,10}b/g 7 -414472197
    /[a-z]{2,12}[0-9]/g 1 -1465849746
    /(?:a|b)*a.{6}b/ 0 -674370135
    /(?:alpha|beta|gamma|delta|epsilon|zeta|eta|theta|iota)/g 2 270576539
    /(?:foo|bar|baz|qux|quux|corge|grault|garply|waldo|fred)/gi 3 -36791697
    /.*foo.*bar/ 3 191046070
    /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi 2 1729340107
    /[a-z]{10,15}/g 3 -1142117211
    /(?:01|10){5,8}/g 1 493430333
    /a.*?b.*?c/g 2 -401634103
    /(?:foo|bar).*?baz/g 1 -781966312
    /<([a-z]+).*?>.*?<\/[a-z]+>/gi 1 -573774890
    /[a-z]+?foo/g 1 1155903830
    /a{1,10}?b/g 4 896684354
    /(?:a|ab)+?c/g 3 -447865115
    /a*?$/ 23 145374699
    /a.*b|c/g 13 -1424113751
    /a+b|c/g 8 -1895027181
    /x.*d|ab/g 5 -1677534305
    /a.*b$|x/g 12 -1562536027
    /a$|b/g 18 -1625315585
    /a|b$/g 21 1951292943
    /(?:a|b?)$/ 23 -1332207074
    /(?:ab|a)b/g 4 -1998930774
    /(?:a)?(?:ab)?/g 23 773450006
    /x(a|b$)/ 5 1709251830
    /a$b/ 0 -674370135
    /(a$|b){2,}/ 1 -56018527
    /(a$|b?){2,}/ 23 459410241
    /^(?:foo|bar|baz|qux|hello|world){2,3}$/i 0 -674370135
    /(foo|bar|baz).{0,10}(qux|quux)/g 1 -718120707
    /([a-z0-9._%+-]+)@([a-z0-9.-]+)\.([a-z]{2,10})/gi 1 -1481517787
    rand:1660:-1390617612
    """#

@Suite("Bit-Parallel RegExp NFA")
struct RegExpBitParallelTests {
    @Test("DFA-overflow, lazy, bounded-repeat, and random patterns match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(regExpBitParallelScript, moduleName: "regexpbitparallel.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "regexpbitparallel.js")
                    : try vm.loadModule(bytecode, sourceURL: "regexpbitparallel.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), regExpBitParallelExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("Linear-time rejection on long inputs for DFA-overflow and lazy patterns")
    func linearRejectionOnLongInputs() throws {
        let script = #"""
            (function () {
              const s = "a".repeat(20000);
              const sMatch = "a".repeat(20000) + "c";
              const r1 = /a.{0,12}b/;
              const r2 = /a.*?b.*?c/;
              const r3 = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i;
              const r4 = /(?:a+)+b/;
              const r5 = /a+b|c/;
              return [
                r1.test(s),
                r1.exec(s),
                r2.test(s),
                r2.exec(s),
                r3.test(s),
                r4.test(s),
                r4.exec(s),
                r5.exec(sMatch)[0],
                r5.exec(sMatch).index,
              ].join("|");
            })()
            """#
        let vm = JSVM()
        let result = vm.readString(try vm.evaluate(script))
        #expect(result == "false||false||false|false||c|20000")
    }
}
