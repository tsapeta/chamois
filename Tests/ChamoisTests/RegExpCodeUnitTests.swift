import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// RegExp patterns without the flags `u` and `v` on strings with surrogate pairs and lone surrogates, with and without
// the flag `i` (LLP 0001, RegExp tiers): fixed patterns, classes over all code units, random patterns, and patterns
// with many loops, many backtracking points, and many steps. The expected string comes from Node.js.
private let regExpCodeUnitScript = #"""
    (function () {
    // Patterns without the flags u and v read code units: the two halves of an emoji are two characters.
    const lines = [];
    const hash = (v) => { const s = JSON.stringify(v); let h = 0; for (let i = 0; i < s.length; i++) h = (Math.imul(h, 31) + s.charCodeAt(i)) | 0; return h; };
    const show = (s) => { let r = ""; for (let i = 0; i < s.length; i++) { const c = s.charCodeAt(i); r += c > 31 && c < 127 ? s[i] : "\\u" + c.toString(16).padStart(4, "0"); } return r; };
    const apply = (re, all, sticky, s) => { sticky.lastIndex = 1; all.lastIndex = 0; const m = re.exec(s); return [m, m && m.index, re.test(s), s.search(re), s.match(all), s.replace(all, "<$&>"), s.replace(all, (...a) => a.length + a[0]), s.split(re), sticky.exec(s), sticky.lastIndex]; };
    const patterns = ["[\\u0080-\\uffff]", "[^\\x00-\\x7f]+", "[^a]", "\\W", "\\S+", ".", "a..b", "[ż-žź]", "[\\ud83d]", "\\ud83d", "\\ude00", "😀", "😀+", "[😀]", "[😀🤖]+", "[\\ud800-\\udbff][\\udc00-\\udfff]", "[^\\u4e00-\\u9fff]", "[a\\u0100-\\uffff]", "x[^]y", "(.)\\1", "[^\\s\\S]", "[^\\ud83d]", "[a-😀]", "[😀-\\uffff]", "[\\udfff-😀]", "[\\ud83e-\\ud83d]", "[\\s-a-z]", "[\\d-\\0-\\x7f]", "[\\W-\\u3000]", "[a-\\d-z]", "[^\\d-é-]", "\\é\\\u4e2d", "(?<=\\ud83d)\\ude00", "(?<!\\ud83d).", "é|Ż|ß", "[é-ż]", "[^é-ż]+", "(é)\\1", "µ|Μ", "[σ]", "ÿ", "[Ǆ-ǆ]", "ı|ſ|\\u212a", "(?=[^é])."];
    const texts = ["a😀b", "😀", "x😀😀y a", "\ud83dq", "q\ude00", "ż😀Ża", "é ü中文", "x\u{10ffff}y", "aéÉéb ß", "µμΜ ΣσςÇ", "ÿŸ ǄǅǆıIiſSs\u212aKk", "-5a-z\0 ~b", "🤖😀🤖"];
    for (const p of patterns) for (const fl of ["", "i"]) {
      let r; try { r = new RegExp(p, fl); } catch (e) { lines.push(show(p) + " " + fl + " " + e.name); continue; }
      const all = new RegExp(p, fl + "g"), sticky = new RegExp(p, fl + "y");
      let n = 0; const h = hash(texts.map((s) => { const x = apply(r, all, sticky, s); n += x[4] ? x[4].length : 0; return x; }));
      lines.push(show(p) + " " + fl + " " + n + " " + h);
    }
    // The code units that the flag i makes equal, over all code units.
    let units = ""; for (let i = 0; i < 65536; i += 1024) units += String.fromCharCode(...Array.from({ length: 1024 }, (_, k) => i + k));
    for (const p of ["[\\u00e0-\\u00f6]+", "[\\u0100-\\u024f]+", "[^\\u0100-\\u024f]+", "[\\u0370-\\u03ff]+", "[\\u0410-\\u042f]+", "[\\u1e00-\\u1fff]+", "[\\uff21-\\uff3a]+", "[\\u10a0-\\u10ff]+", "[\\u13a0]", "[\\w\\u017f]+"]) {
      const m = units.match(new RegExp(p, "gi")); lines.push(p + " " + m.length + " " + m.join("").length + " " + hash(m));
    }
    // Random patterns.
    let seed = 77, groups = 0; const rnd = (n) => (seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff, (seed >> 8) % n), pick = (a) => a[rnd(a.length)];
    const atoms = ["a", "b", "x", " ", "\\n", "\\u00e9", "\\u0117", "\\u017c", "\\u4e2d", "\\ud83d", "\\ude00", "\\ud83e", "\\udc00", "\\udfff", "\\ud800", "\\uffff", "\\u2028", "\\u3000", "\\x7f", "\\x80", "中", "-"];
    const ranges = ["a-z", "\\u0080-\\uffff", "\\ud800-\\udbff", "\\udc00-\\udfff", "\\ud800-\\udfff", "\\0-\\x7f", "\\u00a0-\\u00ff", "b-\\u4e2d", "\\ude00-\\uffff", "\\u2000-\\u206f", "\\s", "\\S", "\\w", "\\W", "\\d", "\\D", "一-鿿", "😀", "\\ud83d\\ude00-\\ude4f"];
    const cls = () => { let s = rnd(3) ? "[" : "[^"; for (let i = 0, n = rnd(4) + (rnd(12) ? 1 : 0); i < n; i++) s += rnd(2) ? pick(ranges) : pick(atoms); return s + "]"; };
    const quant = () => pick(["", "", "", "*", "+", "?", "{2}", "{1,2}", "*?", "+?", "??"]);
    const atom = (d) => { const k = rnd(d > 1 ? 9 : 14); if (k < 5) return cls(); if (k < 8) return pick(atoms); if (k === 8) return pick([".", "\\b", "\\B", "$", "^", "\\s", "\\S", "\\W", "😀"]); if (k < 11) { groups++; return "(" + alt(d + 1) + ")"; } if (k === 11) return "(?:" + alt(d + 1) + ")"; if (k === 12) return pick(["(?=", "(?!", "(?<=", "(?<!"]) + alt(d + 1) + ")"; return groups ? "\\" + (1 + rnd(groups)) : cls(); };
    const seq = (d) => { let s = ""; for (let i = 0, n = 1 + rnd(2); i < n; i++) { const a = atom(d); s += a + (/^(\\b|\\B|\$|\^|\(\?[=!<])/.test(a) ? "" : quant()); } return s; };
    const alt = (d) => { let s = seq(d); while (rnd(6) === 0) s += "|" + seq(d); return s; };
    const pieces = ["a", "b", "x", " ", "\n", "é", "É", "ż", "中", "😀", "😀", "\ud83d", "\ude00", "🤖", "\u{10000}", "\uffff", "\u2028", "\u3000", "\x7f", "\x80", "ab", "aa"];
    const text = () => { let s = ""; for (let i = 0, n = rnd(7); i < n; i++) s += pick(pieces); return s; };
    let block = [];
    for (let k = 1; k <= 400; k++) {
      groups = 0; const p = alt(0), fl = pick(["", "", "m", "s", "i", "i"]), t = [text(), text(), text()]; let r = "error";
      try { const re = new RegExp(p, fl), all = new RegExp(p, fl + "g"), sticky = new RegExp(p, fl + "y"); r = t.map((s) => apply(re, all, sticky, s)); } catch (e) { r = e.name; }
      block.push(hash(r)); if (k % 40 === 0) { lines.push(k + ": " + block.join(" ")); block = []; }
    }
    // Many loops, many backtracking points, and many steps.
    const many = "(?:a|é)*".repeat(24) + "(\\w)$"; lines.push(hash(new RegExp(many).exec("aéaéab")) + " " + hash(new RegExp(many).exec("aaab")));
    for (const [r, s] of [[/^(?:a|(b))*$/, "ab"], [/^(?:é|b|[^c])*$/, "éb"], [/"(?:[^"\\]|\\.)*"/, '"x\\n"']]) { const m = r.exec(s.repeat(200000)); lines.push(r + " " + (m && m[0].length)); }
    lines.push(String(/([\W\u0080-\uffff\n]*[\u2000-\u206fb-\u4e2d\udc00-\udfff]*)+?(?:[\u0117\ud83d\u2000-\u206f\u017c]{2}){2}/.exec("éééééééé")));
    return lines.join("\n");
    })();
    """#

private let regExpCodeUnitExpected = #"""
    [\u0080-\uffff]  45 1513330303
    [\u0080-\uffff] i 45 1513330303
    [^\x00-\x7f]+  18 863311142
    [^\x00-\x7f]+ i 18 863311142
    [^a]  72 538497004
    [^a] i 72 538497004
    \W  55 1926460853
    \W i 55 1926460853
    \S+  19 523064064
    \S+ i 19 523064064
    .  77 1116036758
    . i 77 1116036758
    a..b  1 455968213
    a..b i 1 455968213
    [\u017c-\u017e\u017a]  1 1881270903
    [\u017c-\u017e\u017a] i 2 -1830389496
    [\ud83d]  7 619409560
    [\ud83d] i 7 619409560
    \ud83d  7 619409560
    \ud83d i 7 619409560
    \ude00  7 -737776369
    \ude00 i 7 -737776369
    \ud83d\ude00  6 -1912562738
    \ud83d\ude00 i 6 -1912562738
    \ud83d\ude00+  6 -1912562738
    \ud83d\ude00+ i 6 -1912562738
    [\ud83d\ude00]  14 -349688255
    [\ud83d\ude00] i 14 -349688255
    [\ud83d\ude00\ud83e\udd16]+  7 -2033082951
    [\ud83d\ude00\ud83e\udd16]+ i 7 -2033082951
    [\ud800-\udbff][\udc00-\udfff]  9 1516179054
    [\ud800-\udbff][\udc00-\udfff] i 9 1516179054
    [^\u4e00-\u9fff]  75 1552724444
    [^\u4e00-\u9fff] i 75 1552724444
    [a\u0100-\uffff]  41 -579910379
    [a\u0100-\uffff] i 43 -1087880255
    x[^]y  0 -1037810804
    x[^]y i 0 -1037810804
    (.)\1  0 -1037810804
    (.)\1 i 8 -1385337281
    [^\s\S]  0 -1037810804
    [^\s\S] i 0 -1037810804
    [^\ud83d]  70 -1010603509
    [^\ud83d] i 70 -1010603509
    [a-\ud83d\ude00]  58 1386443056
    [a-\ud83d\ude00] i 61 -1431612587
    [\ud83d\ude00-\uffff]  15 743279351
    [\ud83d\ude00-\uffff] i 15 743279351
    [\udfff-\ud83d\ude00]  SyntaxError
    [\udfff-\ud83d\ude00] i SyntaxError
    [\ud83e-\ud83d]  SyntaxError
    [\ud83e-\ud83d] i SyntaxError
    [\s-a-z]  14 -1191358551
    [\s-a-z] i 14 -1191358551
    [\d-\0-\x7f]  4 -273349515
    [\d-\0-\x7f] i 4 -273349515
    [\W-\u3000]  55 1926460853
    [\W-\u3000] i 55 1926460853
    [a-\d-z]  9 665541206
    [a-\d-z] i 9 665541206
    [^\d-\u00e9-]  71 1058977557
    [^\d-\u00e9-] i 70 769150068
    \\u00e9\\u4e2d  0 -1037810804
    \\u00e9\\u4e2d i 0 -1037810804
    (?<=\ud83d)\ude00  6 -487109051
    (?<=\ud83d)\ude00 i 6 -487109051
    (?<!\ud83d).  70 -9906036
    (?<!\ud83d). i 70 -9906036
    \u00e9|\u017b|\u00df  5 -825173986
    \u00e9|\u017b|\u00df i 7 1693694067
    [\u00e9-\u017c]  9 -76112867
    [\u00e9-\u017c] i 10 1019755192
    [^\u00e9-\u017c]+  18 -1001440712
    [^\u00e9-\u017c]+ i 17 -1370642507
    (\u00e9)\1  0 -1037810804
    (\u00e9)\1 i 1 1023153575
    \u00b5|\u039c  2 -690627791
    \u00b5|\u039c i 3 -1748034097
    [\u03c3]  1 1526209314
    [\u03c3] i 3 -844333758
    \u00ff  1 1011172952
    \u00ff i 2 -1910609822
    [\u01c4-\u01c6]  3 1584602015
    [\u01c4-\u01c6] i 3 1584602015
    \u0131|\u017f|\u212a  3 -1737502212
    \u0131|\u017f|\u212a i 3 -1737502212
    (?=[^\u00e9]).  74 -818965098
    (?=[^\u00e9]). i 73 -1290963339
    [\u00e0-\u00f6]+ 2 46 1120866066
    [\u0100-\u024f]+ 18 363 1415645454
    [^\u0100-\u024f]+ 19 65173 -1507526128
    [\u0370-\u03ff]+ 4 147 -261583418
    [\u0410-\u042f]+ 2 71 1153601357
    [\u1e00-\u1fff]+ 4 515 876170995
    [\uff21-\uff3a]+ 2 52 1498765164
    [\u10a0-\u10ff]+ 6 182 -1197414176
    [\u13a0] 2 2 -443933076
    [\w\u017f]+ 5 64 1716201863
    40: 490693685 1124192954 1825790249 1241474448 61979258 695175197 -629525193 256775142 2006873787 -892600938 1141580822 1282009186 -1370448046 -1771761394 -2112879542 -136556894 -639401514 803759381 579349996 -975010224 -1409523886 1726505713 1194965871 1167749242 869334857 462518680 842300339 1438673211 1629177216 -1168928822 -24338229 -305687736 2023485841 -352233831 1835812231 -1754690498 -1397567494 643689064 916656994 -1826094284
    80: 1601118790 -52765017 -1267850636 2126862745 1136847317 -1647066589 -642482733 1115222681 -618064736 1949904921 -1788027761 -968186452 1613498524 2112773952 -1243782914 -1205861803 -934886883 -553949861 2130736068 1625047410 234757863 1630949414 -182627566 1375856138 148520401 1565762364 287312961 -425805225 -624558057 -556710204 -1267309284 221045038 -430171512 992116485 -1080753048 1085416584 2073209438 -783401849 -795004226 1814434896
    120: -512755519 1816379101 1453021758 -1131732345 -619729504 -1602785109 -1532233622 -1365756724 468159667 1939826331 -1417823808 1550093326 -1571505021 1105728981 -449120587 167052915 474738844 209408183 915934328 -1038899635 -1151522222 -1282752886 1799217759 1492666350 95802993 207696406 1784391200 -1765688329 436181795 -362730245 -1745008510 909115157 385264522 -1932750818 338363552 -583712137 1405550877 487498561 973058991 -1456427793
    160: 750681530 -334756264 733668872 -2047643143 415917514 -138442878 2137004961 1882329271 1884811459 1283993534 -22357683 -1933011727 -1190853474 -1361302038 -1806076864 -1756032008 -1453581066 -749598519 954177479 1879352472 -1522695126 -1020615618 911347504 69868016 1820718780 -517919987 -624781270 1663803748 -810559718 1629777214 -966941216 1233911853 -1261736603 -467099925 1623270494 -432178838 492067577 401761310 -1012657299 -649976155
    200: 2141596871 -1086562432 -278616578 1632844297 1993744404 -441640036 -1771262700 -1017055564 -38963407 1638922600 355236347 -173288532 601094925 1056324633 -411761598 1535269117 134784520 -760226425 -1628893706 165623035 -1315104766 606355891 1559831690 1773283408 204263271 -883928522 -1726766232 -1766165446 -175273329 -115893820 958494886 -924832842 109916050 -1988484358 1836030784 -434934899 1777515143 -508369178 -1353912201 -862771743
    240: 448122586 -1196652353 1486938019 -555947389 -517522887 58001473 -1413360426 1324707998 -1055016741 826543429 1923440934 1586382865 373323968 1144742131 -1726850358 -117781394 -1167879002 -77430759 -1237584731 -1343435364 -386652826 -1550411066 1858883191 22066242 -238817764 -740501034 1248626868 -952972481 -129821749 -844557388 -1138056641 -1837083263 -77930359 237829227 -485929796 1131941595 1196919334 416948111 381434578 2060585507
    280: 399615049 1043346894 6271115 495684530 -1855741604 -1341778739 568232181 294289052 1676711838 -1375261076 -414917479 1904197268 1637284620 1736191700 -1738319771 -1567731268 -1851420692 123174416 2090549677 90326273 -1699593185 -1156101532 -16100797 198024904 -412832031 -1008917547 667756194 -960333708 -494086563 -1438001756 -1851997442 41434607 -914046548 2080785870 704374498 -1358647140 -334301250 -2124674527 -214052150 -1224879119
    320: -30029251 2132299575 35755408 1820335708 1817429171 -829879728 -485095537 1281800660 -1611715732 -823393863 -516959427 -1631904895 -975763829 -1266473365 207290462 1935535794 -1247386089 -1357290025 588672127 434258827 971435755 -1816735527 1193046874 -167507934 -175553027 -1799062710 -1150781323 1008695122 -273759102 1989639552 -187409986 -394310843 -1975729348 1343689863 22716899 1003070598 -2039503160 1907883525 -1312164459 -1227732307
    360: 1287967879 -1835651032 947687452 -1098708661 -338035077 245475315 -405075522 -278785525 -1175612013 -1237850625 1194899389 58765634 -660089414 706894921 -932819965 585228810 -372597770 -186323612 880336959 668548298 -1661067822 -1737222877 1490967805 1873362468 1461781023 1842283041 1455825052 -1979981160 797148589 414226002 639954739 -87118812 679654444 1291400611 -1545520471 -2001966820 1788315901 1936361118 -55580456 -459182682
    400: -1217056349 -1669721988 -1854734858 -1485087906 -467853069 1933533710 -414950694 -1619588714 1199872294 1272597206 967846667 1545861257 1923256201 19162005 2011758993 461807416 103198385 986907515 189745915 -1309126332 -861432226 1031506813 581756266 -1241118585 321765094 1820967348 -1938814982 -1128247730 -1682589587 -59850646 -1967703053 -643446283 -1039933830 1350148733 1794538865 -1692624939 2053974659 1483352474 887124737 744100618
    -1060687971 423483949
    /^(?:a|(b))*$/ 400000
    /^(?:é|b|[^c])*$/ 400000
    /"(?:[^"\\]|\\.)*"/ 5
    null
    """#

@Suite("RegExp Code Units")
struct RegExpCodeUnitTests {
    @Test("patterns without the flag u match code units like Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(regExpCodeUnitScript, moduleName: "regexpcodeunits.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "regexpcodeunits.js")
                : try vm.loadModule(bytecode, sourceURL: "regexpcodeunits.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), regExpCodeUnitExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
