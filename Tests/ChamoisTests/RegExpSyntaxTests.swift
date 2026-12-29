import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// A quantifier after a lookahead, and groups with the count {0}. The expected string comes from Node.js.
private let regExpLookaheadScript = #"""
    var out = [], seed = 99;
    // ICU runs the patterns with `\c`, because no control character follows.
    var fixed = [/(?=a)*b/, /(?=(a))+a/, /(?=(a))?a/, /(?!a){2}b/, /x(?=(a)\1){2,3}?a/, /(?:(?=(a))?a)+/, /(?:(?=(\w))+.)*/, /(?=a){0}b/, /^(?=.*\d)+(?!b)*\w+$/, /(a)(?=\1)*a/, /(?=(b)|(a))+\w/, /(?!(a)){0,1}./g, /(?=\u00e9)*\u00e9/, /(?=[^a])+./, /x\c|(?=(b))+?\w/, /x\c|(?!b){1,2}(\w)/, /x\c|(?=(a)|b){0,2}?\w(?=1)?/, /(a){0}b/, /(a){0}(b)/, /(a){0}.(b)?/i, /(?:(a){0}b)+/, /\w(a){0}$/, /\c?(?=(a))*\w/, /[\c](?!(b)|a){0,3}?|(?=(a))+a/, /\c|(?!(a)|b){00}\w/];
    var subjects = ["", "a", "b", "ab1", "aab", "xaab", "ba1b", "\u00e9a", "ab\u2028\ud83d\ude00"];
    function show(re, s) { re.lastIndex = 0; var m = re.exec(s); return m ? m.index + ":" + Array.from(m, function (x) { return x === undefined ? "-" : x; }).join("|") : "none"; }
    fixed.forEach(function (re) { out.push(re + " " + subjects.map(function (s) { return JSON.stringify(show(re, s)); }).join(" ") + " " + "aab1".replace(re, "<$&>")); });
    function rnd(n) { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 8) % n; }
    function pick(a) { return a[rnd(a.length)]; }
    function look(d) { return pick(["(?=", "(?!"]) + pick([atom(d - 1), "(" + atom(d - 1) + ")", atom(d - 1) + "|" + atom(d - 1)]) + ")" + pick(["*", "+", "?", "{2}", "{0,2}", "{1,3}", "*?", "+?", "{0}", ""]); }
    function atom(d) { var r = rnd(d > 0 ? 9 : 4); return r < 4 ? pick(["a", "b", "\\w", ".", "[^b]"]) : r < 7 ? look(d) : "(" + atom(d - 1) + look(d) + atom(d - 1) + ")" + pick(["", "*", "?"]); }
    var hash = 0, found = 0;
    for (var i = 0; i < 300; i++) {
      var re = new RegExp(look(2) + atom(2) + atom(1), pick(["", "g", "i"]));
      for (var j = 0; j < subjects.length; j++) { var t = show(re, subjects[j]); if (t !== "none") found++; for (var k = 0; k < t.length; k++) hash = (Math.imul(hash, 31) + t.charCodeAt(k)) | 0; }
    }
    ["u", "v"].forEach(function (f) { try { new RegExp("(?=a)*", f); out.push("no error"); } catch (e) { out.push(e.name); } });
    out.push(found + " " + hash);
    out.join("\n");
    """#

private let regExpLookaheadExpected = #"""
    /(?=a)*b/ "none" "none" "0:b" "1:b" "2:b" "3:b" "0:b" "none" "1:b" aa<b>1
    /(?=(a))+a/ "none" "0:a|a" "none" "0:a|a" "0:a|a" "1:a|a" "1:a|a" "1:a|a" "0:a|a" <a>ab1
    /(?=(a))?a/ "none" "0:a|-" "none" "0:a|-" "0:a|-" "1:a|-" "1:a|-" "1:a|-" "0:a|-" <a>ab1
    /(?!a){2}b/ "none" "none" "0:b" "1:b" "2:b" "3:b" "0:b" "none" "1:b" aa<b>1
    /x(?=(a)\1){2,3}?a/ "none" "none" "none" "none" "none" "0:xa|a" "none" "none" "none" aab1
    /(?:(?=(a))?a)+/ "none" "0:a|-" "none" "0:a|-" "0:aa|-" "1:aa|-" "1:a|-" "1:a|-" "0:a|-" <aa>b1
    /(?:(?=(\w))+.)*/ "0:|-" "0:a|a" "0:b|b" "0:ab1|1" "0:aab|b" "0:xaab|b" "0:ba1b|b" "0:|-" "0:ab|b" <aab1>
    /(?=a){0}b/ "none" "none" "0:b" "1:b" "2:b" "3:b" "0:b" "none" "1:b" aa<b>1
    /^(?=.*\d)+(?!b)*\w+$/ "none" "none" "none" "0:ab1" "none" "none" "0:ba1b" "none" "none" <aab1>
    /(a)(?=\1)*a/ "none" "none" "none" "none" "0:aa|a" "1:aa|a" "none" "none" "none" <aa>b1
    /(?=(b)|(a))+\w/ "none" "0:a|-|a" "0:b|b|-" "0:a|-|a" "0:a|-|a" "1:a|-|a" "0:b|b|-" "1:a|-|a" "0:a|-|a" <a>ab1
    /(?!(a)){0,1}./g "none" "0:a|-" "0:b|-" "0:a|-" "0:a|-" "0:x|-" "0:b|-" "0:é|-" "0:a|-" <a><a><b><1>
    /(?=\u00e9)*\u00e9/ "none" "none" "none" "none" "none" "none" "none" "0:é" "none" aab1
    /(?=[^a])+./ "none" "none" "0:b" "1:b" "2:b" "0:x" "0:b" "0:é" "1:b" aa<b>1
    /x\c|(?=(b))+?\w/ "none" "none" "0:b|b" "1:b|b" "2:b|b" "3:b|b" "0:b|b" "none" "1:b|b" aa<b>1
    /x\c|(?!b){1,2}(\w)/ "none" "0:a|a" "none" "0:a|a" "0:a|a" "0:x|x" "1:a|a" "1:a|a" "0:a|a" <a>ab1
    /x\c|(?=(a)|b){0,2}?\w(?=1)?/ "none" "0:a|-" "0:b|-" "0:a|-" "0:a|-" "0:x|-" "0:b|-" "1:a|-" "0:a|-" <a>ab1
    /(a){0}b/ "none" "none" "0:b|-" "1:b|-" "2:b|-" "3:b|-" "0:b|-" "none" "1:b|-" aa<b>1
    /(a){0}(b)/ "none" "none" "0:b|-|b" "1:b|-|b" "2:b|-|b" "3:b|-|b" "0:b|-|b" "none" "1:b|-|b" aa<b>1
    /(a){0}.(b)?/i "none" "0:a|-|-" "0:b|-|-" "0:ab|-|b" "0:a|-|-" "0:x|-|-" "0:b|-|-" "0:é|-|-" "0:ab|-|b" <a>ab1
    /(?:(a){0}b)+/ "none" "none" "0:b|-" "1:b|-" "2:b|-" "3:b|-" "0:b|-" "none" "1:b|-" aa<b>1
    /\w(a){0}$/ "none" "0:a|-" "0:b|-" "2:1|-" "2:b|-" "3:b|-" "3:b|-" "1:a|-" "none" aab<1>
    /\c?(?=(a))*\w/ "none" "none" "none" "none" "none" "none" "none" "none" "none" aab1
    /[\c](?!(b)|a){0,3}?|(?=(a))+a/ "none" "0:a|-|a" "none" "0:a|-|a" "0:a|-|a" "1:a|-|a" "1:a|-|a" "1:a|-|a" "0:a|-|a" <a>ab1
    /\c|(?!(a)|b){00}\w/ "none" "0:a|-" "0:b|-" "0:a|-" "0:a|-" "0:x|-" "0:b|-" "1:a|-" "0:a|-" <a>ab1
    SyntaxError
    SyntaxError
    1404 745569830
    """#

// Patterns at the limits of `ch_re_scan_simple` (LLP 0001, RegExp tiers), and random patterns: SyntaxError or the
// number of captures. The expected string comes from Node.js.
private let regExpSyntaxScript = #"""
    var out = [];
    function captures(src, flags) {
      try { new RegExp(src, flags); } catch (e) { return e.constructor === SyntaxError ? "error" : "other " + e; }
      return new RegExp(src + "|", flags).exec("").length - 1;
    }
    // Patterns at the limits of the fast check: counts, groups, classes, escapes, and lengths.
    var fixed = ["", "a", "^", "$", "|", "||a", "a|*", "^*", "$+", "\\b?", "\\B{2}", "(?=a)", "(?=a)*", "(?!a)+b", "(?=(a))", "(?:)", "()", "(", ")", "(a", "a)", "(?", "(?a", "(?:", "(?:a", "((a)(b(c)))", "(?:(a)|(b))+",
      "a*", "a*?", "a**", "a+?+", "a??", "a???", "*", "?a", "+", "a{2}", "a{2}?", "a{2}{3}", "a{2,1}", "a{1,2}", "a{,2}", "a{", "a{1", "a{1,", "a{1,2", "a}", "{", "}", "{1}", "{1", "a{}", "a{,}", "a{0}", "a{0,0}", "a{999}", "a{1000}", "a{12345,12346}", "a{17,18}b{17}", "a{1a}",
      "[", "]", "[]", "[^]", "[]a]", "[a", "[a-]", "[-a]", "[a-z]", "[z-a]", "[a-a]", "[a-b-c]", "[a-b-+]", "[a-b--c]", "[--a]", "[a--]", "[+--]", "[---]", "[----]", "[\\d-a]", "[a-\\d]", "[\\w-\\d]", "[\\d-]", "[-\\d]", "[\\b]", "[\\B]", "[\\b-\\t]", "[\\t-\\b]", "[\\]]", "[\\-a]", "[a\\-z]", "[\\x41-\\x5a]", "[\\x5a-\\x41]", "[\\u0061-z]", "[z-\\u0061]", "[[]", "[[a]]", "[^^]", "[a^]", "[(]", "[)*]", "[/]", "[\\0]", "[\\c]", "[\\u00e9-\\u2028]", "[\\u2028-\\u00e9]",
      "\\", "\\d", "\\D+", "\\x4", "\\x41{2}", "\\xg", "\\u004", "\\u0041*", "\\u{41}", "\\0", "\\01", "\\1", "(a)\\1", "\\2(a)", "\\8", "\\k", "\\k<n>", "(?<n>a)", "(?<n>a)\\k<n>", "(?<n>a)|(?<n>b)", "(?<n>a)(?<n>b)", "(?<n>a)\\k", "(?<=a)b", "(?<!a)b", "(?i:a)", "(?i-i:a)", "\\cA", "\\c", "\\a", "\\_", "\\-", "\\/", "/", "\\.", "\\ ", "\\\n", "\n", "\t", "\u00e9", "[\u00e9-a]", "\\\u00e9", "\\p{L}", "\\P{Foo}",
      "(a)".repeat(31), "(a)".repeat(32), "(".repeat(63) + "a" + ")".repeat(63), "(?:".repeat(64) + "a" + ")".repeat(64), "a".repeat(256), "a".repeat(255) + ")", "a".repeat(256) + ")", "a".repeat(257) + "(b)", "\\s".repeat(100) + "(b)", "(?:a{16}){16}", "(?:(?:a{16}){16}){16}"];
    fixed.forEach(function (src) { out.push(JSON.stringify(src.length > 30 ? src.slice(0, 30) + src.length : src) + " " + captures(src, "") + " " + captures(src, "gi") + " " + captures(src, "u")); });
    var seed = 4711;
    function rnd(n) { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 8) % n; }
    var parts = ["a", "b", "z", "-", "-", "]", "]", "[", "[", "[^", "(", "(", "(?:", "(?=", "(?!", ")", ")", ")", "*", "+", "?", "{2}", "{2,1}", "{1,3}", "{300,}", "{", "}", "|", "^", "$", ".", "\\d", "\\W", "\\b", "\\B", "\\1", "\\0", "\\x41", "\\x4", "\\u0061", "\\u00", "\\c", "\\-", "\\/", "\\]", "\\[", "\\", "a-z", "z-a", "0-9", ",", ":", "=", "/", "(?<n>", "(?<=", "[a-z]", "(\\d+)"];
    var hash = 0, valid = 0, errors = 0;
    for (var i = 0; i < 2000; i++) {
      var src = "";
      for (var k = 1 + rnd(3 + i % 12); k > 0; k--) src += parts[rnd(parts.length)];
      var r = captures(src, ["", "i", "m", "gs", "y"][i % 5]);
      if (r === "error") errors++; else valid++;
      r = src + r;
      for (var j = 0; j < r.length; j++) hash = (Math.imul(hash, 31) + r.charCodeAt(j)) | 0;
    }
    out.push(valid + " valid, " + errors + " errors, " + hash);
    out.join("\n");
    """#

private let regExpSyntaxExpected = #"""
    "" 0 0 0
    "a" 0 0 0
    "^" 0 0 0
    "$" 0 0 0
    "|" 0 0 0
    "||a" 0 0 0
    "a|*" error error error
    "^*" error error error
    "$+" error error error
    "\\b?" error error error
    "\\B{2}" error error error
    "(?=a)" 0 0 0
    "(?=a)*" 0 0 error
    "(?!a)+b" 0 0 error
    "(?=(a))" 1 1 1
    "(?:)" 0 0 0
    "()" 1 1 1
    "(" error error error
    ")" error error error
    "(a" error error error
    "a)" error error error
    "(?" error error error
    "(?a" error error error
    "(?:" error error error
    "(?:a" error error error
    "((a)(b(c)))" 4 4 4
    "(?:(a)|(b))+" 2 2 2
    "a*" 0 0 0
    "a*?" 0 0 0
    "a**" error error error
    "a+?+" error error error
    "a??" 0 0 0
    "a???" error error error
    "*" error error error
    "?a" error error error
    "+" error error error
    "a{2}" 0 0 0
    "a{2}?" 0 0 0
    "a{2}{3}" error error error
    "a{2,1}" error error error
    "a{1,2}" 0 0 0
    "a{,2}" 0 0 error
    "a{" 0 0 error
    "a{1" 0 0 error
    "a{1," 0 0 error
    "a{1,2" 0 0 error
    "a}" 0 0 error
    "{" 0 0 error
    "}" 0 0 error
    "{1}" error error error
    "{1" 0 0 error
    "a{}" 0 0 error
    "a{,}" 0 0 error
    "a{0}" 0 0 0
    "a{0,0}" 0 0 0
    "a{999}" 0 0 0
    "a{1000}" 0 0 0
    "a{12345,12346}" 0 0 0
    "a{17,18}b{17}" 0 0 0
    "a{1a}" 0 0 error
    "[" error error error
    "]" 0 0 error
    "[]" 0 0 0
    "[^]" 0 0 0
    "[]a]" 0 0 error
    "[a" error error error
    "[a-]" 0 0 0
    "[-a]" 0 0 0
    "[a-z]" 0 0 0
    "[z-a]" error error error
    "[a-a]" 0 0 0
    "[a-b-c]" 0 0 0
    "[a-b-+]" 0 0 0
    "[a-b--c]" 0 0 0
    "[--a]" 0 0 0
    "[a--]" error error error
    "[+--]" 0 0 0
    "[---]" 0 0 0
    "[----]" 0 0 0
    "[\\d-a]" 0 0 error
    "[a-\\d]" 0 0 error
    "[\\w-\\d]" 0 0 error
    "[\\d-]" 0 0 0
    "[-\\d]" 0 0 0
    "[\\b]" 0 0 0
    "[\\B]" 0 0 error
    "[\\b-\\t]" 0 0 0
    "[\\t-\\b]" error error error
    "[\\]]" 0 0 0
    "[\\-a]" 0 0 0
    "[a\\-z]" 0 0 0
    "[\\x41-\\x5a]" 0 0 0
    "[\\x5a-\\x41]" error error error
    "[\\u0061-z]" 0 0 0
    "[z-\\u0061]" error error error
    "[[]" 0 0 0
    "[[a]]" 0 0 error
    "[^^]" 0 0 0
    "[a^]" 0 0 0
    "[(]" 0 0 0
    "[)*]" 0 0 0
    "[/]" 0 0 0
    "[\\0]" 0 0 0
    "[\\c]" 0 0 error
    "[\\u00e9-\\u2028]" 0 0 0
    "[\\u2028-\\u00e9]" error error error
    "\\" error error error
    "\\d" 0 0 0
    "\\D+" 0 0 0
    "\\x4" 0 0 error
    "\\x41{2}" 0 0 0
    "\\xg" 0 0 error
    "\\u004" 0 0 error
    "\\u0041*" 0 0 0
    "\\u{41}" 0 0 0
    "\\0" 0 0 0
    "\\01" 0 0 error
    "\\1" 0 0 error
    "(a)\\1" 1 1 1
    "\\2(a)" 1 1 error
    "\\8" 0 0 error
    "\\k" 0 0 error
    "\\k<n>" 0 0 error
    "(?<n>a)" 1 1 1
    "(?<n>a)\\k<n>" 1 1 1
    "(?<n>a)|(?<n>b)" 2 2 2
    "(?<n>a)(?<n>b)" error error error
    "(?<n>a)\\k" error error error
    "(?<=a)b" 0 0 0
    "(?<!a)b" 0 0 0
    "(?i:a)" 0 0 0
    "(?i-i:a)" error error error
    "\\cA" 0 0 0
    "\\c" 0 0 error
    "\\a" 0 0 error
    "\\_" 0 0 error
    "\\-" 0 0 error
    "\\/" 0 0 0
    "/" 0 0 0
    "\\." 0 0 0
    "\\ " 0 0 error
    "\\\n" 0 0 error
    "\n" 0 0 0
    "\t" 0 0 0
    "é" 0 0 0
    "[é-a]" error error error
    "\\é" 0 0 error
    "\\p{L}" 0 0 0
    "\\P{Foo}" 0 0 error
    "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)93" 31 31 31
    "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)96" 32 32 32
    "((((((((((((((((((((((((((((((127" 63 63 63
    "(?:(?:(?:(?:(?:(?:(?:(?:(?:(?:257" 0 0 0
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa256" 0 0 0
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa256" error error error
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa257" error error error
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa260" 1 1 1
    "\\s\\s\\s\\s\\s\\s\\s\\s\\s\\s\\s\\s\\s\\s\\s203" 1 1 1
    "(?:a{16}){16}" 0 0 0
    "(?:(?:a{16}){16}){16}" 0 0 0
    661 valid, 1339 errors, 98105861
    """#

@Suite("RegExp Syntax")
struct RegExpSyntaxTests {
    private func check(_ script: String, _ expected: String) throws {
        let bytecode = try JSCompiler.compile(script, moduleName: "regexpsyntax.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "regexpsyntax.js")
                    : try vm.loadModule(bytecode, sourceURL: "regexpsyntax.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("Quantifiers after lookaheads and groups with the count {0} match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func lookaheadsMatchNode() throws {
        try check(regExpLookaheadScript, regExpLookaheadExpected)
    }

    @Test("Syntax errors and capture counts match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func syntaxMatchesNode() throws {
        try check(regExpSyntaxScript, regExpSyntaxExpected)
    }

    @Test("A pattern that the fast check accepts gives ICU the same pattern as the full translation")
    func simplePatternsHaveTheSameTranslation() throws {
        let patterns = ["", "a", "^a|b$", #"^((?:\(tabs\)\/)?components\/)$"#, #"(\d+)(?:px|em)?[^\s\w-]*?"#, #"(?=(a))+[\b\x41-\u005a]{2,3}"#, "[ks]ks\n\u{0}"]
        for pattern in patterns {
            for flags in ["", "i", "gm", "s", "dy"] {
                let simple = try JSRegExpCompiler.compile(pattern: pattern, flags: flags)
                let full = try JSRegExpCompiler.compile(units: Array(pattern.utf16), flags: flags)
                #expect(simple.icuPattern == full.icuPattern)
                #expect(simple.totalCaptures == full.totalCaptures)
                #expect(simple.namedGroups.isEmpty)
                #expect(simple.flags == full.flags)
            }
        }
    }
}
