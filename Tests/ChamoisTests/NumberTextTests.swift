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

// `Number` and `parseFloat` of strings: decimals of all lengths, and strings that are no numbers. The expected
// string comes from Node.js.
private let textToNumberScript = #"""
    (function () {
    let seed = 12345;
    const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 8) % n; };
    const show = (v) => typeof v === "number" ? (Object.is(v, -0) ? "-0" : String(v)) : typeof v;
    const out = [];
    let h = 0;
    const add = (s) => { const t = `${show(Number(s))}|${show(parseFloat(s))}|${show(+s)}|${show(s * 1)}`; for (let i = 0; i < t.length; i++) h = (Math.imul(h, 31) + t.charCodeAt(i)) | 0; return t; };
    const fixed = ["", "-", ".", "-.", "+", "+1", "-1", "0", "-0", "-0.0", "00", "007", "1.", "-1.", ".5", "-.5", "..", "1..", "1.2.3", ".1.", "--1", "1-", "1 ", " 1", "1a", "a", "1e3", "1e", "0x10", "-0x10", "0b1", "0o7", "1_0", "Infinity", "-Infinity", "Infinit", "NaN", "/", ":", "1/2", "1:2",
      "123456789012345", "1234567890123456", "12345678901234567", "-123456789012345", "-1234567890123456", "0.1234567890123", "0.12345678901234", "0.123456789012345", "12345678901234.", "123456789012345.", ".12345678901234", ".123456789012345", "9007199254740993", "999999999999999", "0.000000000000001", "99999999999999.9", "4.35", "0.1", "0.2", "0.3", "2.675", "1.005", "\t1.5\n", "1.5\u00a0", "1.5é", "é", "1,5", "１"];
    for (const s of fixed) out.push(JSON.stringify(s) + " " + add(s));
    const chars = "0123456789".repeat(4) + "...--+ eExX";
    for (let i = 0; i < 4000; i++) { const n = rnd(19); let s = ""; for (let j = 0; j < n; j++) s += chars[rnd(i % 3 === 0 ? chars.length : 41)]; if (i % 5 === 0) s = "-" + s; const t = add(s); if (i % 400 === 0) out.push(JSON.stringify(s) + " " + t); }
    for (let i = 0; i < 4000; i++) { const d = rnd(8), v = rnd(16777216) * (rnd(2) ? 1 : 977) / 10 ** d; const t = add(v.toFixed(d)); const back = Number(String(v)); if (back !== v) out.push("round trip " + v); if (i % 400 === 0) out.push(v.toFixed(d) + " " + t); }
    out.push("hash " + h);
    return out.join("\n");
    })()
    """#

private let textToNumberExpected = #"""
    "" 0|NaN|0|0
    "-" NaN|NaN|NaN|NaN
    "." NaN|NaN|NaN|NaN
    "-." NaN|NaN|NaN|NaN
    "+" NaN|NaN|NaN|NaN
    "+1" 1|1|1|1
    "-1" -1|-1|-1|-1
    "0" 0|0|0|0
    "-0" -0|-0|-0|-0
    "-0.0" -0|-0|-0|-0
    "00" 0|0|0|0
    "007" 7|7|7|7
    "1." 1|1|1|1
    "-1." -1|-1|-1|-1
    ".5" 0.5|0.5|0.5|0.5
    "-.5" -0.5|-0.5|-0.5|-0.5
    ".." NaN|NaN|NaN|NaN
    "1.." NaN|1|NaN|NaN
    "1.2.3" NaN|1.2|NaN|NaN
    ".1." NaN|0.1|NaN|NaN
    "--1" NaN|NaN|NaN|NaN
    "1-" NaN|1|NaN|NaN
    "1 " 1|1|1|1
    " 1" 1|1|1|1
    "1a" NaN|1|NaN|NaN
    "a" NaN|NaN|NaN|NaN
    "1e3" 1000|1000|1000|1000
    "1e" NaN|1|NaN|NaN
    "0x10" 16|0|16|16
    "-0x10" NaN|-0|NaN|NaN
    "0b1" 1|0|1|1
    "0o7" 7|0|7|7
    "1_0" NaN|1|NaN|NaN
    "Infinity" Infinity|Infinity|Infinity|Infinity
    "-Infinity" -Infinity|-Infinity|-Infinity|-Infinity
    "Infinit" NaN|NaN|NaN|NaN
    "NaN" NaN|NaN|NaN|NaN
    "/" NaN|NaN|NaN|NaN
    ":" NaN|NaN|NaN|NaN
    "1/2" NaN|1|NaN|NaN
    "1:2" NaN|1|NaN|NaN
    "123456789012345" 123456789012345|123456789012345|123456789012345|123456789012345
    "1234567890123456" 1234567890123456|1234567890123456|1234567890123456|1234567890123456
    "12345678901234567" 12345678901234568|12345678901234568|12345678901234568|12345678901234568
    "-123456789012345" -123456789012345|-123456789012345|-123456789012345|-123456789012345
    "-1234567890123456" -1234567890123456|-1234567890123456|-1234567890123456|-1234567890123456
    "0.1234567890123" 0.1234567890123|0.1234567890123|0.1234567890123|0.1234567890123
    "0.12345678901234" 0.12345678901234|0.12345678901234|0.12345678901234|0.12345678901234
    "0.123456789012345" 0.123456789012345|0.123456789012345|0.123456789012345|0.123456789012345
    "12345678901234." 12345678901234|12345678901234|12345678901234|12345678901234
    "123456789012345." 123456789012345|123456789012345|123456789012345|123456789012345
    ".12345678901234" 0.12345678901234|0.12345678901234|0.12345678901234|0.12345678901234
    ".123456789012345" 0.123456789012345|0.123456789012345|0.123456789012345|0.123456789012345
    "9007199254740993" 9007199254740992|9007199254740992|9007199254740992|9007199254740992
    "999999999999999" 999999999999999|999999999999999|999999999999999|999999999999999
    "0.000000000000001" 1e-15|1e-15|1e-15|1e-15
    "99999999999999.9" 99999999999999.9|99999999999999.9|99999999999999.9|99999999999999.9
    "4.35" 4.35|4.35|4.35|4.35
    "0.1" 0.1|0.1|0.1|0.1
    "0.2" 0.2|0.2|0.2|0.2
    "0.3" 0.3|0.3|0.3|0.3
    "2.675" 2.675|2.675|2.675|2.675
    "1.005" 1.005|1.005|1.005|1.005
    "\t1.5\n" 1.5|1.5|1.5|1.5
    "1.5 " 1.5|1.5|1.5|1.5
    "1.5é" NaN|1.5|NaN|NaN
    "é" NaN|NaN|NaN|NaN
    "1,5" NaN|1|NaN|NaN
    "１" NaN|NaN|NaN|NaN
    "-677x7302e4 .71414" NaN|-677|NaN|NaN
    "-8853936601410220" -8853936601410220|-8853936601410220|-8853936601410220|-8853936601410220
    "-7854" -7854|-7854|-7854|-7854
    "-945.21X78098" NaN|-945.21|NaN|NaN
    "-0541955" -541955|-541955|-541955|-541955
    "-8084348944330257" -8084348944330257|-8084348944330257|-8084348944330257|-8084348944330257
    "-E+-87" NaN|NaN|NaN|NaN
    "-285" -285|-285|-285|-285
    "-601370705849348603" -601370705849348600|-601370705849348600|-601370705849348600|-601370705849348600
    "-x5594445796548064" NaN|NaN|NaN|NaN
    15665.941 15665.941|15665.941|15665.941|15665.941
    863873.6 863873.6|863873.6|863873.6|863873.6
    46870.63 46870.63|46870.63|46870.63|46870.63
    1.0854250 1.085425|1.085425|1.085425|1.085425
    814944.9 814944.9|814944.9|814944.9|814944.9
    2860.519220 2860.51922|2860.51922|2860.51922|2860.51922
    1090.5362907 1090.5362907|1090.5362907|1090.5362907|1090.5362907
    89484.27022 89484.27022|89484.27022|89484.27022|89484.27022
    1678.061005 1678.061005|1678.061005|1678.061005|1678.061005
    6252198.168 6252198.168|6252198.168|6252198.168|6252198.168
    hash 1864164466
    """#

// `toFixed`, `toPrecision`, and `toExponential` of numbers in the middle of two results.
private let roundingScript = #"""
    (function () {
    const out = [];
    let S = 12345, hash = 0;
    const rnd = (n) => { S ^= S << 13; S >>>= 0; S ^= S >>> 17; S ^= S << 5; S >>>= 0; return S % n; };
    const add = (s) => { for (let k = 0; k < s.length; k++) hash = (Math.imul(hash, 31) + s.charCodeAt(k)) | 0; return s; };
    for (const [v, d] of [[2.25, 1], [2.35, 1], [0.5, 0], [1.5, 0], [2.5, 0], [9.5, 0], [99.5, 0], [0.125, 2], [0.375, 2], [9.96875, 4], [999.9375, 3], [0.0625, 3], [2 ** -20, 19], [2 ** 40 + 0.5, 0], [2 ** 51 + 0.5, 0], [4503599627370495.5, 0], [1.005, 2], [10.235, 2], [1e21, 2], [123.456, 2], [0, 2], [-0, 2], [-0.0000001, 2], [0.0000005, 6], [5e-324, 100], [2 ** -99, 98], [2 ** -101, 100]])
      out.push(add(`${v} ${d} ${v.toFixed(d)} ${(-v).toFixed(d)}`), add(`${v.toPrecision(d % 100 + 1)} ${(-v).toPrecision(d % 100 + 1)} ${v.toExponential(d)} ${(-v).toExponential(d)}`));
    // Numbers in the middle of two results: an odd number divided by a power of two.
    const middle = (k) => (rnd(2) ? 1 : -1) * (rnd(2 ** (4 + rnd(26))) * 2 + 1) / 2 ** k;
    for (const name of ["toFixed", "toPrecision", "toExponential"]) {
      hash = 0;
      for (let i = 0; i < 3000; i++) { const k = 1 + rnd(12), v = middle(k), d = rnd(3) ? k - 1 : 1 + rnd(20); const s = add(v[name](d + (name === "toPrecision" ? 1 : 0))); if (i % 600 === 0) out.push(`${name} ${v} ${d} ${s}`); }
      for (let i = 0; i < 1000; i++) { const v = rnd(4294967295) * 2 ** (rnd(120) - 80), d = 1 + rnd(30); const s = add(v[name](d)); if (i % 500 === 0) out.push(`${name} ${v} ${d} ${s}`); }
      out.push(name + " " + hash);
    }
    return out.join("\n");
    })();
    """#

private let roundingExpected = #"""
    2.25 1 2.3 -2.3
    2.3 -2.3 2.3e+0 -2.3e+0
    2.35 1 2.4 -2.4
    2.4 -2.4 2.4e+0 -2.4e+0
    0.5 0 1 -1
    0.5 -0.5 5e-1 -5e-1
    1.5 0 2 -2
    2 -2 2e+0 -2e+0
    2.5 0 3 -3
    3 -3 3e+0 -3e+0
    9.5 0 10 -10
    1e+1 -1e+1 1e+1 -1e+1
    99.5 0 100 -100
    1e+2 -1e+2 1e+2 -1e+2
    0.125 2 0.13 -0.13
    0.125 -0.125 1.25e-1 -1.25e-1
    0.375 2 0.38 -0.38
    0.375 -0.375 3.75e-1 -3.75e-1
    9.96875 4 9.9688 -9.9688
    9.9688 -9.9688 9.9688e+0 -9.9688e+0
    999.9375 3 999.938 -999.938
    999.9 -999.9 9.999e+2 -9.999e+2
    0.0625 3 0.063 -0.063
    0.06250 -0.06250 6.250e-2 -6.250e-2
    9.5367431640625e-7 19 0.0000009536743164063 -0.0000009536743164063
    9.5367431640625000000e-7 -9.5367431640625000000e-7 9.5367431640625000000e-7 -9.5367431640625000000e-7
    1099511627776.5 0 1099511627777 -1099511627777
    1e+12 -1e+12 1e+12 -1e+12
    2251799813685248.5 0 2251799813685249 -2251799813685249
    2e+15 -2e+15 2e+15 -2e+15
    4503599627370495.5 0 4503599627370496 -4503599627370496
    5e+15 -5e+15 5e+15 -5e+15
    1.005 2 1.00 -1.00
    1.00 -1.00 1.00e+0 -1.00e+0
    10.235 2 10.23 -10.23
    10.2 -10.2 1.02e+1 -1.02e+1
    1e+21 2 1e+21 -1e+21
    1.00e+21 -1.00e+21 1.00e+21 -1.00e+21
    123.456 2 123.46 -123.46
    123 -123 1.23e+2 -1.23e+2
    0 2 0.00 0.00
    0.00 0.00 0.00e+0 0.00e+0
    0 2 0.00 0.00
    0.00 0.00 0.00e+0 0.00e+0
    -1e-7 2 -0.00 0.00
    -1.00e-7 1.00e-7 -1.00e-7 1.00e-7
    5e-7 6 0.000000 -0.000000
    5.000000e-7 -5.000000e-7 5.000000e-7 -5.000000e-7
    5e-324 100 0.0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000 -0.0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000
    5e-324 -5e-324 4.9406564584124654417656879286822137236505980261432476442558568250067550727020875186529983636163599238e-324 -4.9406564584124654417656879286822137236505980261432476442558568250067550727020875186529983636163599238e-324
    1.5777218104420236e-30 98 0.00000000000000000000000000000157772181044202361082345713056557245934641287021804600954055786132813 -0.00000000000000000000000000000157772181044202361082345713056557245934641287021804600954055786132813
    1.57772181044202361082345713056557245934641287021804600954055786132812500000000000000000000000000000e-30 -1.57772181044202361082345713056557245934641287021804600954055786132812500000000000000000000000000000e-30 1.57772181044202361082345713056557245934641287021804600954055786132812500000000000000000000000000000e-30 -1.57772181044202361082345713056557245934641287021804600954055786132812500000000000000000000000000000e-30
    3.944304526105059e-31 100 0.0000000000000000000000000000003944304526105059027058642826413931148366032175545115023851394653320313 -0.0000000000000000000000000000003944304526105059027058642826413931148366032175545115023851394653320313
    4e-31 -4e-31 3.9443045261050590270586428264139311483660321755451150238513946533203125000000000000000000000000000000e-31 -3.9443045261050590270586428264139311483660321755451150238513946533203125000000000000000000000000000000e-31
    toFixed 19107962.625 2 19107962.63
    toFixed 2997.8203125 6 2997.820313
    toFixed 9114.20458984375 10 9114.2045898438
    toFixed -0.037109375 8 -0.03710938
    toFixed -7385203.5 4 -7385203.5000
    toFixed 2.9259015923735975e-12 16 0.0000000000029259
    toFixed 129269879101456380 18 129269879101456384.000000000000000000
    toFixed 1398360767
    toPrecision -209.862060546875 11 -209.862060547
    toPrecision -168942.25 6 -168942.3
    toPrecision -0.4375 3 -0.4375
    toPrecision -7.99609375 7 -7.9960938
    toPrecision -9349.09375 4 -9349.1
    toPrecision 4523211.484375 23 4523211.4843750000000000
    toPrecision 0.000006355011407777056 6 0.00000635501
    toPrecision 128851590
    toExponential -0.24609375 7 -2.4609375e-1
    toExponential 2.140625 16 2.1406250000000000e+0
    toExponential -4.73828125 3 -4.738e+0
    toExponential -178022.9375 17 -1.78022937500000000e+5
    toExponential -113.01806640625 13 -1.1301806640625e+2
    toExponential 85584795074560 11 8.55847950746e+13
    toExponential 4.333430443027495e-12 14 4.33343044302749e-12
    toExponential -1212845824
    """#

@Suite("Number Text")
struct NumberTextTests {
    @Test("numbers as text, and powers, match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        try run(numberTextScript, expected: numberTextExpected)
    }

    @Test("text as numbers matches Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func textToNumber() throws {
        try run(textToNumberScript, expected: textToNumberExpected)
    }

    @Test("toFixed, toPrecision, and toExponential round like Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func rounding() throws {
        try run(roundingScript, expected: roundingExpected)
    }

    private func run(_ script: String, expected: String) throws {
        let bytecode = try JSCompiler.compile(script, moduleName: "numbertext.js")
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
                let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
