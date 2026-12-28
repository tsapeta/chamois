import CChamoisABI
import Chamois
import Testing

// Patterns from a random generator, with character classes that overlap. The expected string comes from Node.js.
private let regExpClassesScript = #"""
    // Patterns from a random generator, with classes that overlap: the start and the end of each match.
    var seed = 12345;
    function rnd(n) { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 16) % n; }
    function pick(a) { return a[rnd(a.length)]; }
    var classes = ["\\d", "\\w", "\\s", "\\S", "\\W", ".", "[a-c]", "[^a-c]", "[b-y0-5]", "[^\\n]", "[-+x]", "[0-9a-f]", "[^\"x]", "\\.", "[\\s\\S]"];
    function atom(d) {
      var r = rnd(10);
      if (r < 4) return pick(["a", "b", "x", "1", " ", "-", "z"]);
      if (r < 8 || d == 0) return pick(classes);
      return pick(["(", "(?:"]) + alt(d - 1) + pick([")", ")?", ")", "){2}"]);
    }
    function seq(d) { var s = ""; for (var i = rnd(4) + 1; i > 0; i--) { var t = atom(d); s += t[0] == "(" ? t : t + pick(["", "", "", "*", "+", "?", "{2}", "{1,3}", "+?"]); } return s; }
    function alt(d) { var s = seq(d); for (var i = pick([0, 0, 1, 2]); i > 0; i--) s += "|" + seq(d); return s; }
    var subjects = ["", "a", "abcabc 123", "xx--++ 0a1f", "b\nc\r\n1.5", "zażółć é 1", "aaaaaaaaaaaaaaaaaaab", "  a  b  "];
    var hash = 0, matches = 0, sample = [];
    for (var i = 0; i < 400; i++) {
      var src = pick(["", "", "", "^"]) + alt(2) + pick(["", "", "", "$"]), re = new RegExp(src, pick(["", "g", "i", "s", "y"]));
      for (var j = 0; j < subjects.length; j++) {
        re.lastIndex = 0;
        var m = re.exec(subjects[j]), t = m ? m.index + ":" + m.join("|") : "-";
        if (m) matches++;
        re.lastIndex = 0;
        t += re.test(subjects[j]) + subjects[j].replace(re, "<$&>") + subjects[j].search(re);
        for (var k = 0; k < t.length; k++) hash = (Math.imul(hash, 31) + t.charCodeAt(k)) | 0;
      }
      if (i % 100 == 0) sample.push(re + " " + t);
    }
    // A line terminator that is in one alternative, but not in the class of "." in the next one.
    [/\s|.+?/, /\W|.+?x/, /\s?.+?/, /\s|a?.+?-?/, /[\n-]|x*.+?/i].forEach(function (re) {
      sample.push(re + ["\n", "\r\n1", "x\ny"].map(function (s) { var m = re.exec(s); return m ? m.index + JSON.stringify(m[0]) + s.search(re) + re.test(s) : "-"; }).join());
    });
    sample.concat(matches, hash).join("\n");
    """#

private let regExpClassesExpected = #"""
    /\S{2}/ -false  a  b  -1
    /(\W +|b{1,3}|[^a-c]?(?:1{1,3}x{2} {2}\.+?|[^"x]))1b|a?.?|[a-c]$/y 0: |true < >a  b  0
    /[a-c]( ?(?: [^"x]+ {1,3}.)?(?:[\s\S]{2}1\w|[a-c]*){2}){2}|z|[-+x]{1,3}a*/i 2:a  b  |true  <a  b  >2
    /xx{2}\d{2}1/i -false  a  b  -1
    /\s|.+?/0"\n"0true,0"\r"0true,0"x"0true
    /\W|.+?x/0"\n"0true,0"\r"0true,1"\n"1true
    /\s?.+?/-,1"\n1"1true,0"x"0true
    /\s|a?.+?-?/0"\n"0true,0"\r"0true,0"x"0true
    /[\n-]|x*.+?/i0"\n"0true,1"\n"1true,0"x"0true
    1202
    -1415278934
    """#

@Suite("RegExp Character Classes")
struct RegExpCharacterClassTests {
    @Test("Random patterns with overlapping classes match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(regExpClassesScript, moduleName: "regexpclasses.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "regexpclasses.js")
                    : try vm.loadModule(bytecode, sourceURL: "regexpclasses.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), regExpClassesExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
