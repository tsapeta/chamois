import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// `TextEncoder` and `TextDecoder` (LLP 0008, Text Coding Globals): lone surrogates, all encodings, errors, byte order
// marks, and streams with chunks of many sizes. The expected string comes from Node.js.
private let textCodingScript = #"""
    const out = [];
    const digits = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));
    const hex = (b) => { let r = ""; for (let i = 0; i < b.length; i++) r += digits[b[i]]; return r; };
    const esc = (s) => s.replace(/[^ -~]/g, (c) => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0"));
    const show = (f) => { try { const r = f(); return typeof r === "string" ? esc(r) : String(r); } catch (e) { return e.name; } };
    const enc = new TextEncoder();
    const strings = ["", "abc", "é", "zażółć gęślą jaźń", "\u{1F600}x\u{1F1F5}\u{1F1F1}", "a\uD800b", "\uDC00", "\uD83D", "\uDE00\uD83D", "\uFEFFx", "\u0000\u007F\u0080\u07FF\u0800\uFFFF\u{10000}\u{10FFFF}", "퟿\uE000", "x".repeat(300), "ż".repeat(300), "a".repeat(255) + "\uDBFF" + "b".repeat(300), ("ab" + "\u{1F600}").repeat(100) + "\uD800"];
    for (const s of strings) {
      const b = enc.encode(s);
      out.push([b.constructor.name, b.length, b.byteOffset, b.buffer.byteLength, hex(b.subarray(0, 40)), hex(b.subarray(-6)), show(() => new TextDecoder().decode(b).slice(-20))].join(" "));
      for (const size of [0, 2, 3, 5, 400, 1000]) {
        const target = new Uint8Array(size + 4).fill(0xAA), view = target.subarray(2, 2 + size);
        const r = enc.encodeInto(s, view);
        out.push(size + ":" + r.read + "," + r.written + " " + hex(target.subarray(0, 12)) + " " + hex(target.subarray(-3)));
      }
    }
    out.push([enc.encode().length, hex(enc.encode(undefined)), hex(enc.encode(null)), hex(enc.encode(12.5)), hex(enc.encode({ toString() { return "\uD800!"; } })), show(() => enc.encode(Symbol())), enc.encoding].join(" "));
    out.push([show(() => enc.encodeInto("a")), show(() => enc.encodeInto("a", new Uint16Array(2))), show(() => enc.encodeInto("a", [])), JSON.stringify(enc.encodeInto("é!", new Uint8Array(8)))].join(" "));
    out.push([Object.prototype.toString.call(enc), Object.prototype.toString.call(new TextDecoder()), typeof TextEncoder, TextDecoder.name, show(() => TextEncoder.prototype.encode.call({})), show(() => TextDecoder.prototype.decode.call({})), show(() => new TextDecoder("nope"))].join(" "));

    // Decoders for each encoding, with whole buffers of all kinds and with chunks of all sizes.
    let seed = 7;
    const rnd = (n) => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) % n;
    const lists = [[], [0x61], [0xEF, 0xBB, 0xBF, 0x41, 0x42], [0xEF, 0xBB], [0xEF, 0xBB, 0x41], [0xEF, 0xBB, 0xBF, 0xEF, 0xBB, 0xBF], [0xC3, 0xA9], [0xC3], [0xC3, 0x41], [0xE2, 0x82, 0xAC], [0xE2, 0x82], [0xE2, 0x82, 0x41], [0xF0, 0x9F, 0x98, 0x80], [0xF0, 0x9F, 0x98], [0xF0, 0x9F, 0x41], [0xC0, 0x80], [0xE0, 0x80, 0x80], [0xED, 0xA0, 0x80], [0xED, 0x9F, 0xBF], [0xF4, 0x90, 0x80, 0x80], [0xF4, 0x8F, 0xBF, 0xBF], [0xF5, 0x80], [0xFF, 0xFE, 0x41, 0x00], [0xFE, 0xFF, 0x00, 0x41], [0x80, 0x80], [0x3D, 0xD8, 0x00, 0xDE], [0x3D, 0xD8], [0x3D, 0xD8, 0x00], [0x00, 0xDE, 0x3D, 0xD8], [0x3D, 0xD8, 0x41, 0x00], Array.from({ length: 128 }, (_, i) => i + 128)];
    const parts = [[0x41], [0xC3, 0xA9], [0xE2, 0x82, 0xAC], [0xF0, 0x9F, 0x98, 0x80], [0xE2], [0xF0, 0x9F], [0x80], [0xED, 0xA0], [0xFF], [0xEF, 0xBB, 0xBF], [0x0A, 0xD8], [0x00, 0xDC]];
    for (let i = 0; i < 8; i++) { const l = []; for (let k = 0, n = rnd(12) + 1; k < n; k++) l.push(...parts[rnd(parts.length)]); lists.push(l); }
    { const l = []; for (let i = 0; i < 120; i++) l.push(...parts[rnd(4)]); lists.push(l, l.concat(0xE2, 0x82)); }
    for (const label of ["utf-8", "UTF-16LE", " utf-16be ", "latin1"]) {
      for (const [k, options] of [["", undefined], ["f", { fatal: true }], ["b", { ignoreBOM: true }]]) {
        const one = new TextDecoder(label, options), again1 = new TextDecoder(label, options); let d = new TextDecoder(label, options);
        out.push([one.encoding, one.fatal, one.ignoreBOM].join(" "));
        for (const l of lists) {
          const bytes = new Uint8Array(l), whole = show(() => one.decode(bytes));
          const again = show(() => again1.decode(new Uint8Array([9, 9, ...l, 9]).subarray(2, 2 + l.length)));
          const view = show(() => one.decode(new DataView(bytes.buffer))), buffer = show(() => one.decode(bytes.buffer));
          let line = k + hex(l).slice(0, 60) + " " + (whole.length > 120 ? whole.length + whole.slice(-40) : whole);
          if (whole !== again || whole !== view || whole !== buffer) line += " DIFFERENT " + [again, view, buffer].join();
          for (const size of [1, 3]) {
            const chunks = show(() => { let r = ""; for (let i = 0; i < l.length; i += size) r += d.decode(bytes.subarray(i, i + size), { stream: true }); r += d.decode(); return r + d.decode(new Uint8Array([0x41, 0x42])).length; });
            const expected = whole === "TypeError" ? whole : whole + (label.includes("16") ? 1 : 2);
            if (chunks === "TypeError") d = new TextDecoder(label, options);
            if (chunks !== expected) line += " " + size + "=" + chunks;
          }
          out.push(line);
        }
      }
    }
    { const d = new TextDecoder(), r = []; for (const b of [[0xE2], [], [0x82], [0xAC, 0xF0]]) r.push(d.decode(new Uint8Array(b), { stream: true }).length); r.push(esc(d.decode())); r.push(d.decode(undefined, { stream: 1 }).length, show(() => d.decode(5)), show(() => d.decode(new Uint8Array(1), 5))); out.push(r.join()); }
    { const d = new TextDecoder(), a = d.decode(new Uint8Array([0xC3]), { stream: true }), b = d.decode(new Uint8Array([0xA9]), { get stream() { return true; } }); out.push(a.length + esc(b)); }
    // Many decoders with open streams, which a GC frees.
    { let n = 0, keep = []; for (let i = 0; i < 120; i++) { const d = new TextDecoder(); n += d.decode(new Uint8Array([0x41, 0xC3]), { stream: true }).length; if (i % 12 === 0) keep.push(d); } out.push(n + keep.map((d) => esc(d.decode(new Uint8Array([0xA9])))).join("")); }
    { let s = ""; for (let i = 0; i < 60; i++) { s += "ab\u00e9\u{1F600}" + i; const t = new TextDecoder().decode(enc.encode(s)); if (t !== s || t.length !== s.length) { out.push("wrong " + i); break; } } out.push(s.length + " " + new TextDecoder().decode(enc.encode(s)).length); }
    out.join("\n")
    """#

private let textCodingExpected = #"""
    Uint8Array 0 0 0   
    0:0,0 aaaaaaaa aaaaaa
    2:0,0 aaaaaaaaaaaa aaaaaa
    3:0,0 aaaaaaaaaaaaaa aaaaaa
    5:0,0 aaaaaaaaaaaaaaaaaa aaaaaa
    400:0,0 aaaaaaaaaaaaaaaaaaaaaaaa aaaaaa
    1000:0,0 aaaaaaaaaaaaaaaaaaaaaaaa aaaaaa
    Uint8Array 3 0 3 616263 616263 abc
    0:0,0 aaaaaaaa aaaaaa
    2:2,2 aaaa6162aaaa 62aaaa
    3:3,3 aaaa616263aaaa 63aaaa
    5:3,3 aaaa616263aaaaaaaa aaaaaa
    400:3,3 aaaa616263aaaaaaaaaaaaaa aaaaaa
    1000:3,3 aaaa616263aaaaaaaaaaaaaa aaaaaa
    Uint8Array 2 0 2 c3a9 c3a9 \u00e9
    0:0,0 aaaaaaaa aaaaaa
    2:1,2 aaaac3a9aaaa a9aaaa
    3:1,2 aaaac3a9aaaaaa aaaaaa
    5:1,2 aaaac3a9aaaaaaaaaa aaaaaa
    400:1,2 aaaac3a9aaaaaaaaaaaaaaaa aaaaaa
    1000:1,2 aaaac3a9aaaaaaaaaaaaaaaa aaaaaa
    Uint8Array 26 0 26 7a61c5bcc3b3c582c4872067c499c59b6cc485206a61c5bac584 6a61c5bac584 za\u017c\u00f3\u0142\u0107 g\u0119\u015bl\u0105 ja\u017a\u0144
    0:0,0 aaaaaaaa aaaaaa
    2:2,2 aaaa7a61aaaa 61aaaa
    3:2,2 aaaa7a61aaaaaa aaaaaa
    5:3,4 aaaa7a61c5bcaaaaaa aaaaaa
    400:17,26 aaaa7a61c5bcc3b3c582c487 aaaaaa
    1000:17,26 aaaa7a61c5bcc3b3c582c487 aaaaaa
    Uint8Array 13 0 13 f09f988078f09f87b5f09f87b1 87b5f09f87b1 \ud83d\ude00x\ud83c\uddf5\ud83c\uddf1
    0:0,0 aaaaaaaa aaaaaa
    2:0,0 aaaaaaaaaaaa aaaaaa
    3:0,0 aaaaaaaaaaaaaa aaaaaa
    5:3,5 aaaaf09f988078aaaa 78aaaa
    400:7,13 aaaaf09f988078f09f87b5f0 aaaaaa
    1000:7,13 aaaaf09f988078f09f87b5f0 aaaaaa
    Uint8Array 5 0 5 61efbfbd62 61efbfbd62 a\ufffdb
    0:0,0 aaaaaaaa aaaaaa
    2:1,1 aaaa61aaaaaa aaaaaa
    3:1,1 aaaa61aaaaaaaa aaaaaa
    5:3,5 aaaa61efbfbd62aaaa 62aaaa
    400:3,5 aaaa61efbfbd62aaaaaaaaaa aaaaaa
    1000:3,5 aaaa61efbfbd62aaaaaaaaaa aaaaaa
    Uint8Array 3 0 3 efbfbd efbfbd \ufffd
    0:0,0 aaaaaaaa aaaaaa
    2:0,0 aaaaaaaaaaaa aaaaaa
    3:1,3 aaaaefbfbdaaaa bdaaaa
    5:1,3 aaaaefbfbdaaaaaaaa aaaaaa
    400:1,3 aaaaefbfbdaaaaaaaaaaaaaa aaaaaa
    1000:1,3 aaaaefbfbdaaaaaaaaaaaaaa aaaaaa
    Uint8Array 3 0 3 efbfbd efbfbd \ufffd
    0:0,0 aaaaaaaa aaaaaa
    2:0,0 aaaaaaaaaaaa aaaaaa
    3:1,3 aaaaefbfbdaaaa bdaaaa
    5:1,3 aaaaefbfbdaaaaaaaa aaaaaa
    400:1,3 aaaaefbfbdaaaaaaaaaaaaaa aaaaaa
    1000:1,3 aaaaefbfbdaaaaaaaaaaaaaa aaaaaa
    Uint8Array 6 0 6 efbfbdefbfbd efbfbdefbfbd \ufffd\ufffd
    0:0,0 aaaaaaaa aaaaaa
    2:0,0 aaaaaaaaaaaa aaaaaa
    3:1,3 aaaaefbfbdaaaa bdaaaa
    5:1,3 aaaaefbfbdaaaaaaaa aaaaaa
    400:2,6 aaaaefbfbdefbfbdaaaaaaaa aaaaaa
    1000:2,6 aaaaefbfbdefbfbdaaaaaaaa aaaaaa
    Uint8Array 4 0 4 efbbbf78 efbbbf78 x
    0:0,0 aaaaaaaa aaaaaa
    2:0,0 aaaaaaaaaaaa aaaaaa
    3:1,3 aaaaefbbbfaaaa bfaaaa
    5:2,4 aaaaefbbbf78aaaaaa aaaaaa
    400:2,4 aaaaefbbbf78aaaaaaaaaaaa aaaaaa
    1000:2,4 aaaaefbbbf78aaaaaaaaaaaa aaaaaa
    Uint8Array 20 0 20 007fc280dfbfe0a080efbfbff0908080f48fbfbf 8080f48fbfbf \u0000\u007f\u0080\u07ff\u0800\uffff\ud800\udc00\udbff\udfff
    0:0,0 aaaaaaaa aaaaaa
    2:2,2 aaaa007faaaa 7faaaa
    3:2,2 aaaa007faaaaaa aaaaaa
    5:3,4 aaaa007fc280aaaaaa aaaaaa
    400:10,20 aaaa007fc280dfbfe0a080ef aaaaaa
    1000:10,20 aaaa007fc280dfbfe0a080ef aaaaaa
    Uint8Array 6 0 6 ed9fbfee8080 ed9fbfee8080 \ud7ff\ue000
    0:0,0 aaaaaaaa aaaaaa
    2:0,0 aaaaaaaaaaaa aaaaaa
    3:1,3 aaaaed9fbfaaaa bfaaaa
    5:1,3 aaaaed9fbfaaaaaaaa aaaaaa
    400:2,6 aaaaed9fbfee8080aaaaaaaa aaaaaa
    1000:2,6 aaaaed9fbfee8080aaaaaaaa aaaaaa
    Uint8Array 300 0 300 78787878787878787878787878787878787878787878787878787878787878787878787878787878 787878787878 xxxxxxxxxxxxxxxxxxxx
    0:0,0 aaaaaaaa aaaaaa
    2:2,2 aaaa7878aaaa 78aaaa
    3:3,3 aaaa787878aaaa 78aaaa
    5:5,5 aaaa7878787878aaaa 78aaaa
    400:300,300 aaaa78787878787878787878 aaaaaa
    1000:300,300 aaaa78787878787878787878 aaaaaa
    Uint8Array 600 0 600 c5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bcc5bc c5bcc5bcc5bc \u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c\u017c
    0:0,0 aaaaaaaa aaaaaa
    2:1,2 aaaac5bcaaaa bcaaaa
    3:1,2 aaaac5bcaaaaaa aaaaaa
    5:2,4 aaaac5bcc5bcaaaaaa aaaaaa
    400:200,400 aaaac5bcc5bcc5bcc5bcc5bc bcaaaa
    1000:300,600 aaaac5bcc5bcc5bcc5bcc5bc aaaaaa
    Uint8Array 558 0 558 61616161616161616161616161616161616161616161616161616161616161616161616161616161 626262626262 bbbbbbbbbbbbbbbbbbbb
    0:0,0 aaaaaaaa aaaaaa
    2:2,2 aaaa6161aaaa 61aaaa
    3:3,3 aaaa616161aaaa 61aaaa
    5:5,5 aaaa6161616161aaaa 61aaaa
    400:398,400 aaaa61616161616161616161 62aaaa
    1000:556,558 aaaa61616161616161616161 aaaaaa
    Uint8Array 603 0 603 6162f09f98806162f09f98806162f09f98806162f09f98806162f09f98806162f09f98806162f09f 9f9880efbfbd b\ud83d\ude00ab\ud83d\ude00ab\ud83d\ude00ab\ud83d\ude00ab\ud83d\ude00\ufffd
    0:0,0 aaaaaaaa aaaaaa
    2:2,2 aaaa6162aaaa 62aaaa
    3:2,2 aaaa6162aaaaaa aaaaaa
    5:2,2 aaaa6162aaaaaaaaaa aaaaaa
    400:266,398 aaaa6162f09f98806162f09f aaaaaa
    1000:401,603 aaaa6162f09f98806162f09f aaaaaa
    0  6e756c6c 31322e35 efbfbd21 TypeError utf-8
    TypeError TypeError TypeError {"read":2,"written":3}
    [object TextEncoder] [object TextDecoder] function TextDecoder TypeError TypeError RangeError
    utf-8 false false
     
    61 a
    efbbbf4142 AB
    efbb \ufffd
    efbb41 \ufffdA
    efbbbfefbbbf \ufeff
    c3a9 \u00e9
    c3 \ufffd
    c341 \ufffdA
    e282ac \u20ac
    e282 \ufffd
    e28241 \ufffdA
    f09f9880 \ud83d\ude00
    f09f98 \ufffd
    f09f41 \ufffdA
    c080 \ufffd\ufffd
    e08080 \ufffd\ufffd\ufffd
    eda080 \ufffd\ufffd\ufffd
    ed9fbf \ud7ff
    f4908080 \ufffd\ufffd\ufffd\ufffd
    f48fbfbf \udbff\udfff
    f580 \ufffd\ufffd
    fffe4100 \ufffd\ufffdA\u0000
    feff0041 \ufffd\ufffd\u0000A
    8080 \ufffd\ufffd
    3dd800de =\ufffd\u0000\ufffd
    3dd8 =\ufffd
    3dd800 =\ufffd\u0000
    00de3dd8 \u0000\ufffd=\ufffd
    3dd84100 =\ufffdA\u0000
    808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 768fffd\ufffd\ufffd\ufffd\ufffd\ufffd\ufffd
    41 A
    41ffffffff A\ufffd\ufffd\ufffd\ufffd
    ff \ufffd
    4141e2e24141e241e2 AA\ufffd\ufffdAA\ufffdA\ufffd
    e2e2ff414141e241e2 \ufffd\ufffd\ufffdAAA\ufffdA\ufffd
    ff41ffe2ff \ufffdA\ufffd\ufffd\ufffd
    ffe2e2ff4141e241ff \ufffd\ufffd\ufffd\ufffdAA\ufffdA\ufffd
    ff \ufffd
    414141414141414141414141414141414141414141414141414141414141 130AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    414141414141414141414141414141414141414141414141414141414141 136AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\ufffd
    utf-8 true false
    f 
    f61 a
    fefbbbf4142 AB
    fefbb TypeError
    fefbb41 TypeError
    fefbbbfefbbbf \ufeff
    fc3a9 \u00e9
    fc3 TypeError
    fc341 TypeError
    fe282ac \u20ac
    fe282 TypeError
    fe28241 TypeError
    ff09f9880 \ud83d\ude00
    ff09f98 TypeError
    ff09f41 TypeError
    fc080 TypeError
    fe08080 TypeError
    feda080 TypeError
    fed9fbf \ud7ff
    ff4908080 TypeError
    ff48fbfbf \udbff\udfff
    ff580 TypeError
    ffffe4100 TypeError
    ffeff0041 TypeError
    f8080 TypeError
    f3dd800de TypeError
    f3dd8 TypeError
    f3dd800 TypeError
    f00de3dd8 TypeError
    f3dd84100 TypeError
    f808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d TypeError
    f41 A
    f41ffffffff TypeError
    fff TypeError
    f4141e2e24141e241e2 TypeError
    fe2e2ff414141e241e2 TypeError
    fff41ffe2ff TypeError
    fffe2e2ff4141e241ff TypeError
    fff TypeError
    f414141414141414141414141414141414141414141414141414141414141 130AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    f414141414141414141414141414141414141414141414141414141414141 TypeError
    utf-8 false true
    b 
    b61 a
    befbbbf4142 \ufeffAB
    befbb \ufffd
    befbb41 \ufffdA
    befbbbfefbbbf \ufeff\ufeff
    bc3a9 \u00e9
    bc3 \ufffd
    bc341 \ufffdA
    be282ac \u20ac
    be282 \ufffd
    be28241 \ufffdA
    bf09f9880 \ud83d\ude00
    bf09f98 \ufffd
    bf09f41 \ufffdA
    bc080 \ufffd\ufffd
    be08080 \ufffd\ufffd\ufffd
    beda080 \ufffd\ufffd\ufffd
    bed9fbf \ud7ff
    bf4908080 \ufffd\ufffd\ufffd\ufffd
    bf48fbfbf \udbff\udfff
    bf580 \ufffd\ufffd
    bfffe4100 \ufffd\ufffdA\u0000
    bfeff0041 \ufffd\ufffd\u0000A
    b8080 \ufffd\ufffd
    b3dd800de =\ufffd\u0000\ufffd
    b3dd8 =\ufffd
    b3dd800 =\ufffd\u0000
    b00de3dd8 \u0000\ufffd=\ufffd
    b3dd84100 =\ufffdA\u0000
    b808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 768fffd\ufffd\ufffd\ufffd\ufffd\ufffd\ufffd
    b41 A
    b41ffffffff A\ufffd\ufffd\ufffd\ufffd
    bff \ufffd
    b4141e2e24141e241e2 AA\ufffd\ufffdAA\ufffdA\ufffd
    be2e2ff414141e241e2 \ufffd\ufffd\ufffdAAA\ufffdA\ufffd
    bff41ffe2ff \ufffdA\ufffd\ufffd\ufffd
    bffe2e2ff4141e241ff \ufffd\ufffd\ufffd\ufffdAA\ufffdA\ufffd
    bff \ufffd
    b414141414141414141414141414141414141414141414141414141414141 130AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    b414141414141414141414141414141414141414141414141414141414141 136AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\ufffd
    utf-16le false false
     
    61 \ufffd
    efbbbf4142 \ubbef\u41bf\ufffd
    efbb \ubbef
    efbb41 \ubbef\ufffd
    efbbbfefbbbf \ubbef\uefbf\ubfbb
    c3a9 \ua9c3
    c3 \ufffd
    c341 \u41c3
    e282ac \u82e2\ufffd
    e282 \u82e2
    e28241 \u82e2\ufffd
    f09f9880 \u9ff0\u8098
    f09f98 \u9ff0\ufffd
    f09f41 \u9ff0\ufffd
    c080 \u80c0
    e08080 \u80e0\ufffd
    eda080 \ua0ed\ufffd
    ed9fbf \u9fed\ufffd
    f4908080 \u90f4\u8080
    f48fbfbf \u8ff4\ubfbf
    f580 \u80f5
    fffe4100 A
    feff0041 \ufffe\u4100
    8080 \u8080
    3dd800de \ud83d\ude00
    3dd8 \ufffd
    3dd800 \ufffd
    00de3dd8 \ufffd\ufffd
    3dd84100 \ufffdA
    808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 384f3f2\uf5f4\uf7f6\uf9f8\ufbfa\ufdfc\ufffe
    41 \ufffd
    41ffffffff \uff41\uffff\ufffd
    ff \ufffd
    4141e2e24141e241e2 \u4141\ue2e2\u4141\u41e2\ufffd
    e2e2ff414141e241e2 \ue2e2\u41ff\u4141\u41e2\ufffd
    ff41ffe2ff \u41ff\ue2ff\ufffd
    ffe2e2ff4141e241ff \ue2ff\uffe2\u4141\u41e2\ufffd
    ff \ufffd
    414141414141414141414141414141414141414141414141414141414141 3664141\u4141\u4141\u4141\u4141\u4141\u4141
    414141414141414141414141414141414141414141414141414141414141 3724141\u4141\u4141\u4141\u4141\u4141\u82e2
    utf-16le true false
    f 
    f61 TypeError
    fefbbbf4142 TypeError
    fefbb \ubbef
    fefbb41 TypeError
    fefbbbfefbbbf \ubbef\uefbf\ubfbb
    fc3a9 \ua9c3
    fc3 TypeError
    fc341 \u41c3
    fe282ac TypeError
    fe282 \u82e2
    fe28241 TypeError
    ff09f9880 \u9ff0\u8098
    ff09f98 TypeError
    ff09f41 TypeError
    fc080 \u80c0
    fe08080 TypeError
    feda080 TypeError
    fed9fbf TypeError
    ff4908080 \u90f4\u8080
    ff48fbfbf \u8ff4\ubfbf
    ff580 \u80f5
    ffffe4100 A
    ffeff0041 \ufffe\u4100
    f8080 \u8080
    f3dd800de \ud83d\ude00
    f3dd8 TypeError
    f3dd800 TypeError
    f00de3dd8 TypeError
    f3dd84100 TypeError
    f808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d TypeError
    f41 TypeError
    f41ffffffff TypeError
    fff TypeError
    f4141e2e24141e241e2 TypeError
    fe2e2ff414141e241e2 TypeError
    fff41ffe2ff TypeError
    fffe2e2ff4141e241ff TypeError
    fff TypeError
    f414141414141414141414141414141414141414141414141414141414141 3664141\u4141\u4141\u4141\u4141\u4141\u4141
    f414141414141414141414141414141414141414141414141414141414141 3724141\u4141\u4141\u4141\u4141\u4141\u82e2
    utf-16le false true
    b 
    b61 \ufffd
    befbbbf4142 \ubbef\u41bf\ufffd
    befbb \ubbef
    befbb41 \ubbef\ufffd
    befbbbfefbbbf \ubbef\uefbf\ubfbb
    bc3a9 \ua9c3
    bc3 \ufffd
    bc341 \u41c3
    be282ac \u82e2\ufffd
    be282 \u82e2
    be28241 \u82e2\ufffd
    bf09f9880 \u9ff0\u8098
    bf09f98 \u9ff0\ufffd
    bf09f41 \u9ff0\ufffd
    bc080 \u80c0
    be08080 \u80e0\ufffd
    beda080 \ua0ed\ufffd
    bed9fbf \u9fed\ufffd
    bf4908080 \u90f4\u8080
    bf48fbfbf \u8ff4\ubfbf
    bf580 \u80f5
    bfffe4100 \ufeffA
    bfeff0041 \ufffe\u4100
    b8080 \u8080
    b3dd800de \ud83d\ude00
    b3dd8 \ufffd
    b3dd800 \ufffd
    b00de3dd8 \ufffd\ufffd
    b3dd84100 \ufffdA
    b808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 384f3f2\uf5f4\uf7f6\uf9f8\ufbfa\ufdfc\ufffe
    b41 \ufffd
    b41ffffffff \uff41\uffff\ufffd
    bff \ufffd
    b4141e2e24141e241e2 \u4141\ue2e2\u4141\u41e2\ufffd
    be2e2ff414141e241e2 \ue2e2\u41ff\u4141\u41e2\ufffd
    bff41ffe2ff \u41ff\ue2ff\ufffd
    bffe2e2ff4141e241ff \ue2ff\uffe2\u4141\u41e2\ufffd
    bff \ufffd
    b414141414141414141414141414141414141414141414141414141414141 3664141\u4141\u4141\u4141\u4141\u4141\u4141
    b414141414141414141414141414141414141414141414141414141414141 3724141\u4141\u4141\u4141\u4141\u4141\u82e2
    utf-16be false false
     
    61 \ufffd
    efbbbf4142 \uefbb\ubf41\ufffd
    efbb \uefbb
    efbb41 \uefbb\ufffd
    efbbbfefbbbf \uefbb\ubfef\ubbbf
    c3a9 \uc3a9
    c3 \ufffd
    c341 \uc341
    e282ac \ue282\ufffd
    e282 \ue282
    e28241 \ue282\ufffd
    f09f9880 \uf09f\u9880
    f09f98 \uf09f\ufffd
    f09f41 \uf09f\ufffd
    c080 \uc080
    e08080 \ue080\ufffd
    eda080 \ueda0\ufffd
    ed9fbf \ued9f\ufffd
    f4908080 \uf490\u8080
    f48fbfbf \uf48f\ubfbf
    f580 \uf580
    fffe4100 \ufffe\u4100
    feff0041 A
    8080 \u8080
    3dd800de \u3dd8\u00de
    3dd8 \u3dd8
    3dd800 \u3dd8\ufffd
    00de3dd8 \u00de\u3dd8
    3dd84100 \u3dd8\u4100
    808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 384f2f3\uf4f5\uf6f7\uf8f9\ufafb\ufcfd\ufeff
    41 \ufffd
    41ffffffff \u41ff\uffff\ufffd
    ff \ufffd
    4141e2e24141e241e2 \u4141\ue2e2\u4141\ue241\ufffd
    e2e2ff414141e241e2 \ue2e2\uff41\u4141\ue241\ufffd
    ff41ffe2ff \uff41\uffe2\ufffd
    ffe2e2ff4141e241ff \uffe2\ue2ff\u4141\ue241\ufffd
    ff \ufffd
    414141414141414141414141414141414141414141414141414141414141 3664141\u4141\u4141\u4141\u4141\u4141\u4141
    414141414141414141414141414141414141414141414141414141414141 3724141\u4141\u4141\u4141\u4141\u4141\ue282
    utf-16be true false
    f 
    f61 TypeError
    fefbbbf4142 TypeError
    fefbb \uefbb
    fefbb41 TypeError
    fefbbbfefbbbf \uefbb\ubfef\ubbbf
    fc3a9 \uc3a9
    fc3 TypeError
    fc341 \uc341
    fe282ac TypeError
    fe282 \ue282
    fe28241 TypeError
    ff09f9880 \uf09f\u9880
    ff09f98 TypeError
    ff09f41 TypeError
    fc080 \uc080
    fe08080 TypeError
    feda080 TypeError
    fed9fbf TypeError
    ff4908080 \uf490\u8080
    ff48fbfbf \uf48f\ubfbf
    ff580 \uf580
    ffffe4100 \ufffe\u4100
    ffeff0041 A
    f8080 \u8080
    f3dd800de \u3dd8\u00de
    f3dd8 \u3dd8
    f3dd800 TypeError
    f00de3dd8 \u00de\u3dd8
    f3dd84100 \u3dd8\u4100
    f808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d TypeError
    f41 TypeError
    f41ffffffff TypeError
    fff TypeError
    f4141e2e24141e241e2 TypeError
    fe2e2ff414141e241e2 TypeError
    fff41ffe2ff TypeError
    fffe2e2ff4141e241ff TypeError
    fff TypeError
    f414141414141414141414141414141414141414141414141414141414141 3664141\u4141\u4141\u4141\u4141\u4141\u4141
    f414141414141414141414141414141414141414141414141414141414141 3724141\u4141\u4141\u4141\u4141\u4141\ue282
    utf-16be false true
    b 
    b61 \ufffd
    befbbbf4142 \uefbb\ubf41\ufffd
    befbb \uefbb
    befbb41 \uefbb\ufffd
    befbbbfefbbbf \uefbb\ubfef\ubbbf
    bc3a9 \uc3a9
    bc3 \ufffd
    bc341 \uc341
    be282ac \ue282\ufffd
    be282 \ue282
    be28241 \ue282\ufffd
    bf09f9880 \uf09f\u9880
    bf09f98 \uf09f\ufffd
    bf09f41 \uf09f\ufffd
    bc080 \uc080
    be08080 \ue080\ufffd
    beda080 \ueda0\ufffd
    bed9fbf \ued9f\ufffd
    bf4908080 \uf490\u8080
    bf48fbfbf \uf48f\ubfbf
    bf580 \uf580
    bfffe4100 \ufffe\u4100
    bfeff0041 \ufeffA
    b8080 \u8080
    b3dd800de \u3dd8\u00de
    b3dd8 \u3dd8
    b3dd800 \u3dd8\ufffd
    b00de3dd8 \u00de\u3dd8
    b3dd84100 \u3dd8\u4100
    b808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 384f2f3\uf4f5\uf6f7\uf8f9\ufafb\ufcfd\ufeff
    b41 \ufffd
    b41ffffffff \u41ff\uffff\ufffd
    bff \ufffd
    b4141e2e24141e241e2 \u4141\ue2e2\u4141\ue241\ufffd
    be2e2ff414141e241e2 \ue2e2\uff41\u4141\ue241\ufffd
    bff41ffe2ff \uff41\uffe2\ufffd
    bffe2e2ff4141e241ff \uffe2\ue2ff\u4141\ue241\ufffd
    bff \ufffd
    b414141414141414141414141414141414141414141414141414141414141 3664141\u4141\u4141\u4141\u4141\u4141\u4141
    b414141414141414141414141414141414141414141414141414141414141 3724141\u4141\u4141\u4141\u4141\u4141\ue282
    windows-1252 false false
     
    61 a
    efbbbf4142 \u00ef\u00bb\u00bfAB
    efbb \u00ef\u00bb
    efbb41 \u00ef\u00bbA
    efbbbfefbbbf \u00ef\u00bb\u00bf\u00ef\u00bb\u00bf
    c3a9 \u00c3\u00a9
    c3 \u00c3
    c341 \u00c3A
    e282ac \u00e2\u201a\u00ac
    e282 \u00e2\u201a
    e28241 \u00e2\u201aA
    f09f9880 \u00f0\u0178\u02dc\u20ac
    f09f98 \u00f0\u0178\u02dc
    f09f41 \u00f0\u0178A
    c080 \u00c0\u20ac
    e08080 \u00e0\u20ac\u20ac
    eda080 \u00ed\u00a0\u20ac
    ed9fbf \u00ed\u0178\u00bf
    f4908080 \u00f4\u0090\u20ac\u20ac
    f48fbfbf \u00f4\u008f\u00bf\u00bf
    f580 \u00f5\u20ac
    fffe4100 \u00ff\u00feA\u0000
    feff0041 \u00fe\u00ff\u0000A
    8080 \u20ac\u20ac
    3dd800de =\u00d8\u0000\u00de
    3dd8 =\u00d8
    3dd800 =\u00d8\u0000
    00de3dd8 \u0000\u00de=\u00d8
    3dd84100 =\u00d8A\u0000
    808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 76800f9\u00fa\u00fb\u00fc\u00fd\u00fe\u00ff
    41 A
    41ffffffff A\u00ff\u00ff\u00ff\u00ff
    ff \u00ff
    4141e2e24141e241e2 AA\u00e2\u00e2AA\u00e2A\u00e2
    e2e2ff414141e241e2 \u00e2\u00e2\u00ffAAA\u00e2A\u00e2
    ff41ffe2ff \u00ffA\u00ff\u00e2\u00ff
    ffe2e2ff4141e241ff \u00ff\u00e2\u00e2\u00ffAA\u00e2A\u00ff
    ff \u00ff
    414141414141414141414141414141414141414141414141414141414141 142AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    414141414141414141414141414141414141414141414141414141414141 154AAAAAAAAAAAAAAAAAAAAAAAAAAAA\u00e2\u201a
    windows-1252 true false
    f 
    f61 a
    fefbbbf4142 \u00ef\u00bb\u00bfAB
    fefbb \u00ef\u00bb
    fefbb41 \u00ef\u00bbA
    fefbbbfefbbbf \u00ef\u00bb\u00bf\u00ef\u00bb\u00bf
    fc3a9 \u00c3\u00a9
    fc3 \u00c3
    fc341 \u00c3A
    fe282ac \u00e2\u201a\u00ac
    fe282 \u00e2\u201a
    fe28241 \u00e2\u201aA
    ff09f9880 \u00f0\u0178\u02dc\u20ac
    ff09f98 \u00f0\u0178\u02dc
    ff09f41 \u00f0\u0178A
    fc080 \u00c0\u20ac
    fe08080 \u00e0\u20ac\u20ac
    feda080 \u00ed\u00a0\u20ac
    fed9fbf \u00ed\u0178\u00bf
    ff4908080 \u00f4\u0090\u20ac\u20ac
    ff48fbfbf \u00f4\u008f\u00bf\u00bf
    ff580 \u00f5\u20ac
    ffffe4100 \u00ff\u00feA\u0000
    ffeff0041 \u00fe\u00ff\u0000A
    f8080 \u20ac\u20ac
    f3dd800de =\u00d8\u0000\u00de
    f3dd8 =\u00d8
    f3dd800 =\u00d8\u0000
    f00de3dd8 \u0000\u00de=\u00d8
    f3dd84100 =\u00d8A\u0000
    f808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 76800f9\u00fa\u00fb\u00fc\u00fd\u00fe\u00ff
    f41 A
    f41ffffffff A\u00ff\u00ff\u00ff\u00ff
    fff \u00ff
    f4141e2e24141e241e2 AA\u00e2\u00e2AA\u00e2A\u00e2
    fe2e2ff414141e241e2 \u00e2\u00e2\u00ffAAA\u00e2A\u00e2
    fff41ffe2ff \u00ffA\u00ff\u00e2\u00ff
    fffe2e2ff4141e241ff \u00ff\u00e2\u00e2\u00ffAA\u00e2A\u00ff
    fff \u00ff
    f414141414141414141414141414141414141414141414141414141414141 142AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    f414141414141414141414141414141414141414141414141414141414141 154AAAAAAAAAAAAAAAAAAAAAAAAAAAA\u00e2\u201a
    windows-1252 false true
    b 
    b61 a
    befbbbf4142 \u00ef\u00bb\u00bfAB
    befbb \u00ef\u00bb
    befbb41 \u00ef\u00bbA
    befbbbfefbbbf \u00ef\u00bb\u00bf\u00ef\u00bb\u00bf
    bc3a9 \u00c3\u00a9
    bc3 \u00c3
    bc341 \u00c3A
    be282ac \u00e2\u201a\u00ac
    be282 \u00e2\u201a
    be28241 \u00e2\u201aA
    bf09f9880 \u00f0\u0178\u02dc\u20ac
    bf09f98 \u00f0\u0178\u02dc
    bf09f41 \u00f0\u0178A
    bc080 \u00c0\u20ac
    be08080 \u00e0\u20ac\u20ac
    beda080 \u00ed\u00a0\u20ac
    bed9fbf \u00ed\u0178\u00bf
    bf4908080 \u00f4\u0090\u20ac\u20ac
    bf48fbfbf \u00f4\u008f\u00bf\u00bf
    bf580 \u00f5\u20ac
    bfffe4100 \u00ff\u00feA\u0000
    bfeff0041 \u00fe\u00ff\u0000A
    b8080 \u20ac\u20ac
    b3dd800de =\u00d8\u0000\u00de
    b3dd8 =\u00d8
    b3dd800 =\u00d8\u0000
    b00de3dd8 \u0000\u00de=\u00d8
    b3dd84100 =\u00d8A\u0000
    b808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d 76800f9\u00fa\u00fb\u00fc\u00fd\u00fe\u00ff
    b41 A
    b41ffffffff A\u00ff\u00ff\u00ff\u00ff
    bff \u00ff
    b4141e2e24141e241e2 AA\u00e2\u00e2AA\u00e2A\u00e2
    be2e2ff414141e241e2 \u00e2\u00e2\u00ffAAA\u00e2A\u00e2
    bff41ffe2ff \u00ffA\u00ff\u00e2\u00ff
    bffe2e2ff4141e241ff \u00ff\u00e2\u00e2\u00ffAA\u00e2A\u00ff
    bff \u00ff
    b414141414141414141414141414141414141414141414141414141414141 142AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    b414141414141414141414141414141414141414141414141414141414141 154AAAAAAAAAAAAAAAAAAAAAAAAAAAA\u00e2\u201a
    0,0,0,1,\ufffd,0,TypeError,TypeError
    0\u00e9
    120\u00e9\u00e9\u00e9\u00e9\u00e9\u00e9\u00e9\u00e9\u00e9\u00e9
    410 410
    """#

@Suite("Text Coding")
struct TextCodingTests {
    @Test("TextEncoder and TextDecoder match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func textCoding(mode: String) throws {
        let bytecode = try JSCompiler.compile(textCodingScript, moduleName: "textCoding.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            try vm.installTextCodingGlobalsLazily()
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "textCoding.js")
                : try vm.loadModule(bytecode, sourceURL: "textCoding.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let result = vm.readString(try vm.run(loaded))
            let difference = textDifference(result, textCodingExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("the lazy globals are the same as the Web globals, and scripts can replace them")
    func lazyGlobals() throws {
        let check = """
            const d = (n) => { const p = Object.getOwnPropertyDescriptor(globalThis, n); return [p.writable, p.enumerable, p.configurable, p.value.name, p.value.length, p.value.prototype.constructor === p.value].join(); };
            [d("TextEncoder"), d("TextDecoder"), Object.getOwnPropertyNames(TextDecoder.prototype).sort().join(), Object.getOwnPropertyNames(TextEncoder.prototype).sort().join(), new TextDecoder().decode(new TextEncoder().encode("\u{1F600}")).length].join(" ")
            """
        let expected = "true,false,true,TextEncoder,0,true true,false,true,TextDecoder,0,true constructor,decode,encoding,fatal,ignoreBOM constructor,encode,encodeInto,encoding 2"
        let lazy = JSVM()
        try lazy.installTextCodingGlobalsLazily()
        #expect(lazy.readString(try lazy.evaluate(check)) == expected)
        let web = JSVM()
        try web.installWebGlobals(options: .sandboxed)
        #expect(web.readString(try web.evaluate(check)) == expected)
        let both = JSVM()
        try both.installTextCodingGlobalsLazily()
        try both.installWebGlobals(options: .sandboxed)
        #expect(both.readString(try both.evaluate(check)) == expected)

        let replaced = JSVM()
        try replaced.installTextCodingGlobalsLazily()
        let result = try replaced.evaluate("""
            const before = Object.getOwnPropertyNames(globalThis).filter((n) => n.startsWith("Text")).join();
            globalThis.TextEncoder = 5; delete globalThis.TextDecoder;
            [before, TextEncoder, typeof TextDecoder].join(" ")
            """)
        #expect(replaced.readString(result) == "TextEncoder,TextDecoder 5 undefined")
        let plain = JSVM()
        #expect(plain.readString(try plain.evaluate("typeof TextEncoder")) == "undefined")
    }

    @Test("forks and rollbacks have their own state of a stream", arguments: [false, true])
    func streamsInForks(gcStress: Bool) throws {
        let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        try vm.installTextCodingGlobalsLazily()
        vm.heap.gcStress = gcStress
        _ = try vm.evaluate("var d = new TextDecoder(), more = (...b) => d.decode(new Uint8Array(b), { stream: true }); more(0x41, 0xF0, 0x9F)")
        #expect(throws: SnapshotError.self) { try vm.serializeSnapshot() }
        let checkpoint = try vm.checkpoint()
        let fork = try vm.fork()
        #expect(vm.readString(try vm.evaluate("more(0x98) + more(0x80, 0xC3) + d.decode()")) == "\u{1F600}\u{FFFD}")
        #expect(fork.readString(try fork.evaluate("more(0x98) + more(0x81)")) == "\u{1F601}")
        try vm.rollback(to: checkpoint)
        #expect(vm.readString(try vm.evaluate("more(0x98, 0x82, 0x42)")) == "\u{1F602}B")
        #expect(vm.readString(try vm.evaluate("d.decode(new Uint8Array([0xEF, 0xBB, 0xBF, 0x43]))")) == "\u{FEFF}C")
        #expect(vm.readString(try vm.evaluate("d.decode(new Uint8Array([0xEF, 0xBB, 0xBF, 0x43]))")) == "C")
    }

    @Test("a VM from snapshot data has working decoders")
    func snapshots() throws {
        let vm = JSVM()
        try vm.installTextCodingGlobalsLazily()
        _ = try vm.evaluate("var d = new TextDecoder('latin1'), e = new TextEncoder();")
        let restored = try JSVM(snapshotData: vm.serializeSnapshot())
        let result = try restored.evaluate("d.decode(new Uint8Array([0x80, 0xE9])) + e.encode('\u{20AC}').length + new TextDecoder().decode(e.encode('\u{E9}'))")
        #expect(restored.readString(result) == "\u{20AC}\u{E9}3\u{E9}")
    }
}
