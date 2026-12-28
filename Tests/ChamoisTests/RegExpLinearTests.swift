import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Patterns that match in one pass without backtracking (LLP 0001, RegExp tiers), and similar patterns that need
// backtracking. The expected string comes from Node.js.
private let regExpLinearScript = #"""
    (function () {
    // Patterns that need no backtracking, and patterns that look like them but do need it.
    const patterns = [
      /\?.*$/, /\/\d+$/, /\s+$/, /^\s+/, /\d+$/g, /a+$/, /[^/]+$/, /\.[^.]*$/, /(\w+)=(\w*)/g, /^(\w+)\s*[:=]\s*(.*)$/, /<([a-z]+)>/gi, /<[^>]*>/g, /"([^"]*)"/g, /"[^"]*?"/g, /'.*?'/g, /\s*,\s*/g, /\s*;\s*$/, /[^a-z0-9]+/g, /-+$/, /(\d{2,3})-(\d+)/, /\d{1,3}$/, /a{0,2}b/g, /a?b?c/g, /x*y/g, /\bfoo\w*/g, /\w+\b/g, /[a-z]+\b\s/g, /\b[a-z]/g, /[ab]{0,2}\b/, /[^a][ab]{0,2}\b/, /-[ab]*\b/, /-{0,2}\Bb{2,}$/, /\W(\d{0,2}(\b))/, /\B\d+/, /[A-Z][a-z]*/g, /https?:\/\/[^\s]+/g, /^$/, /^a*$/, /\s*$/, /.+$/, /(.+)$/, /(\d+)$/, /()a/, /(a)()$/, /^(?:abc)/, /ab?$/, /a.c/s, /a.c/, /a\.b+/i, /K+$/i, /[^\n]*\n/g, /\\./g, /%[0-9a-f]{2}/gi, /#([0-9a-f]{3})$/i, /\{(\w+)\}/g, /:\w+/g, /(-?\d+)(px|em)?/g, /a+?b/g, /a+?$/, /a*?/g, /a{2,3}?/g, /[ab]+?b/, /\d+(?=x)/, /.*b/, /(a*)*b/, /\s+|x$/g, /^\d+\.\d+$/, /\S+\s$/, /[\s\S]*$/, /é$/, /\w+é/, /[^x]$/, /.$/,
    ];
    const subjects = ["", "a", "/api/users/123?page=2&x=1", "/api/users/123", "  key  =  some value  ", "a, b ,c;  d ; ", "<div><B>text</B></div>", 'say "hi" and "" then \'x\'', "foo-bar_baz 12-345-6789", "aaab aab ab b", "---bbb", " aaa ", "AA--1_____", "line one\nline two\n\nlast\n", "https://example.com/a.b?c#d http://x", "#fFf", "a\\nb%20%7e{name}:id 12px-3em", "aXbXc.B", "żółć é aé", "caf\u00e9 \u2028x\u2029", "\ud83d\ude00a1", "a".repeat(40) + "b", "x ".repeat(30) + "1.25", "kK\u212a", "\t\r\n "];
    const results = [];
    let hash = 0;
    for (const re of patterns) {
      hash = 0;
      let found = 0;
      const sticky = new RegExp(re.source, re.flags + "y"), global = new RegExp(re.source, re.flags.includes("g") ? re.flags : re.flags + "g");
      for (const s of subjects) {
        const parts = [];
        re.lastIndex = 0;
        const m = re.exec(s);
        if (m) { found++; parts.push(m.index, m.join("|"), re.lastIndex); }
        re.lastIndex = 0;
        parts.push(re.test(s), s.search(re), s.replace(re, "<$&$1>"), s.replace(re, ""), s.replace(re, (x, y) => x.length + String(y)));
        for (const at of [0, 1, 5, s.length]) { sticky.lastIndex = at; const y = sticky.exec(s); parts.push(y ? y.index + y[0] + sticky.lastIndex : "-"); global.lastIndex = at; parts.push(global.test(s), global.lastIndex); }
        parts.push((s.match(global) || []).join("~"), s.split(re).join("^"), s.replace(global, "_"), [...s.matchAll(global)].map((x) => x.index + ":" + x.slice(1).join()).join(" "));
        const text = parts.join("\u0001");
        for (let k = 0; k < text.length; k++) hash = (Math.imul(hash, 31) + text.charCodeAt(k)) | 0;
      }
      results.push(re + " " + found + " " + hash);
    }
    // Texts that are longer than the short loops, and a match at each place.
    const long = [];
    for (let i = 0; i < 70; i++) { const s = "-".repeat(i) + "42" + "-".repeat(69 - i); long.push(s.search(/\d+/), s.replace(/-+$/, "").length, s.replace(/^-+/, "").length, s.replace(/\d+-*$/, "").length); }
    results.push(long.join(" "));
    return results.join("\n");
    })()
    """#

private let regExpLinearExpected = #"""
    /\?.*$/ 2 2016726624
    /\/\d+$/ 1 1220970368
    /\s+$/ 6 -752000597
    /^\s+/ 3 -861387167
    /\d+$/g 5 2099780009
    /a+$/ 1 1797105758
    /[^/]+$/ 24 1288775513
    /\.[^.]*$/ 3 -1380134519
    /(\w+)=(\w*)/g 1 -1862137865
    /^(\w+)\s*[:=]\s*(.*)$/ 1 1945503448
    /<([a-z]+)>/gi 1 1263190720
    /<[^>]*>/g 1 519402697
    /"([^"]*)"/g 1 -1622779839
    /"[^"]*?"/g 1 -1384374824
    /'.*?'/g 1 -308460694
    /\s*,\s*/g 1 1974996073
    /\s*;\s*$/ 1 -41737735
    /[^a-z0-9]+/g 22 -923539701
    /-+$/ 0 936753930
    /(\d{2,3})-(\d+)/ 1 1470189789
    /\d{1,3}$/ 5 -881918025
    /a{0,2}b/g 8 -1221501352
    /a?b?c/g 4 129962833
    /x*y/g 2 -1002858998
    /\bfoo\w*/g 1 -734823514
    /\w+\b/g 23 -1298596708
    /[a-z]+\b\s/g 11 34960763
    /\b[a-z]/g 22 263554707
    /[ab]{0,2}\b/ 23 755009776
    /[^a][ab]{0,2}\b/ 22 -1464223186
    /-[ab]*\b/ 4 704975204
    /-{0,2}\Bb{2,}$/ 1 1196217394
    /\W(\d{0,2}(\b))/ 20 -739097096
    /\B\d+/ 6 -836225829
    /[A-Z][a-z]*/g 5 -536177800
    /https?:\/\/[^\s]+/g 1 1123801511
    /^$/ 1 -1685305540
    /^a*$/ 2 720992656
    /\s*$/ 25 -1754276045
    /.+$/ 22 1062362074
    /(.+)$/ 22 -1170540842
    /(\d+)$/ 5 1816908229
    /()a/ 17 -657597950
    /(a)()$/ 1 2006992358
    /^(?:abc)/ 0 936753930
    /ab?$/ 2 -1589387658
    /a.c/s 0 936753930
    /a.c/ 0 936753930
    /a\.b+/i 1 63920005
    /K+$/i 0 936753930
    /[^\n]*\n/g 2 -353194089
    /\\./g 1 1149154494
    /%[0-9a-f]{2}/gi 1 -294820492
    /#([0-9a-f]{3})$/i 1 1630953432
    /\{(\w+)\}/g 1 -1694334762
    /:\w+/g 1 717022204
    /(-?\d+)(px|em)?/g 7 -1010915831
    /a+?b/g 2 -1687926183
    /a+?$/ 1 1797105758
    /a*?/g 25 1464068695
    /a{2,3}?/g 3 1926615002
    /[ab]+?b/ 3 -485211969
    /\d+(?=x)/ 0 936753930
    /.*b/ 8 2018559054
    /(a*)*b/ 8 -1263256770
    /\s+|x$/g 13 1081827331
    /^\d+\.\d+$/ 0 936753930
    /\S+\s$/ 4 1676607859
    /[\s\S]*$/ 25 1501089603
    /é$/ 1 1063465537
    /\w+é/ 2 1333723616
    /[^x]$/ 23 1171980059
    /.$/ 22 1641744056
    0 2 71 0 1 3 70 1 2 4 69 2 3 5 68 3 4 6 67 4 5 7 66 5 6 8 65 6 7 9 64 7 8 10 63 8 9 11 62 9 10 12 61 10 11 13 60 11 12 14 59 12 13 15 58 13 14 16 57 14 15 17 56 15 16 18 55 16 17 19 54 17 18 20 53 18 19 21 52 19 20 22 51 20 21 23 50 21 22 24 49 22 23 25 48 23 24 26 47 24 25 27 46 25 26 28 45 26 27 29 44 27 28 30 43 28 29 31 42 29 30 32 41 30 31 33 40 31 32 34 39 32 33 35 38 33 34 36 37 34 35 37 36 35 36 38 35 36 37 39 34 37 38 40 33 38 39 41 32 39 40 42 31 40 41 43 30 41 42 44 29 42 43 45 28 43 44 46 27 44 45 47 26 45 46 48 25 46 47 49 24 47 48 50 23 48 49 51 22 49 50 52 21 50 51 53 20 51 52 54 19 52 53 55 18 53 54 56 17 54 55 57 16 55 56 58 15 56 57 59 14 57 58 60 13 58 59 61 12 59 60 62 11 60 61 63 10 61 62 64 9 62 63 65 8 63 64 66 7 64 65 67 6 65 66 68 5 66 67 69 4 67 68 70 3 68 69 71 2 69
    """#

@Suite("Linear RegExp Patterns")
struct RegExpLinearTests {
    @Test("linear patterns and patterns that look like them match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(regExpLinearScript, moduleName: "regexplinear.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "regexplinear.js")
                    : try vm.loadModule(bytecode, sourceURL: "regexplinear.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), regExpLinearExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
