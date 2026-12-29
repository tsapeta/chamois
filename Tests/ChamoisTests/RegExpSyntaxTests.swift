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
}
