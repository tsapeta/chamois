import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Loops that make objects or write variables outside the function, which AOT code runs with a second version of the
// loop (LLP 0004, Alloc and Array Loop Bailouts). The loops of `loops` are random. The expected string comes from Node.js.
private let allocatingLoops = #"""
    let A = 0, B = null, C = "", D = 0.5; // the variables that the loops write
    const HOLES = ["a", , "c", "d"], TEXTS = ["ab", "cd", "ef", "gh"], HALVES = ["\ud83d", "\ude00", "a", "\u017c"], BIGS = [10n, 10n, 11n, 10n], NUMBERS = [1, 2, 3, 4];
    const SHORT_TEXTS = ["ab", "cd"], SHORT_NUMBERS = [1, 2, 3], LIMIT = 40, MASK = 3, BASE = 1000, zero = -0;
    SHORT_TEXTS.length = 50; SHORT_NUMBERS.length = 50;
    const out = [];
    function show(v, d) {
      if (typeof v === "string") { let s = "'"; for (let i = 0; i < v.length && i < 12; i++) { const c = v.charCodeAt(i); s += c > 31 && c < 127 ? v[i] : "<" + c.toString(16) + ">"; } return s + "'" + (v.length > 12 ? v.length : ""); }
      if (typeof v === "bigint") return v + "n";
      if (Object.is(v, -0)) return "-0";
      if (typeof v === "function") return "f";
      if (typeof v !== "object" || v === null) return String(v);
      if (d > 3) return "...";
      if (Array.isArray(v)) { let s = ""; for (let i = 0; i < v.length && i < 9; i++) s += (i ? "," : "") + (i in v ? show(v[i], d + 1) : ""); return "[" + s + (v.length > 9 ? " " + v.length : "") + "]"; }
      let s = ""; for (const k in v) s += (s ? "," : "") + k + ":" + show(v[k], d + 1); return "{" + s + "}";
    }
    // Calls f four times with the same variables, and writes each different result.
    function check(name, f, ...values) {
      let last = "";
      for (let t = 0; t < 4; t++) {
        A = 0; B = null; C = ""; D = 0.5; let r;
        try { r = f(...values); } catch (e) { r = e.name; }
        const text = show([r, A, B, C, D], 0);
        if (text !== last) out.push(name + " " + text);
        last = text;
      }
    }

    // Values in literals: big numbers, fractions, -0, strings, holes, and variables that the literal writes.
    for (const s of [5, 9007199254740000, 0.25, -0, 268435456, -268435457, 1e9, NaN, "text", null, undefined, true, 7n, TEXTS]) {
      check("a1", (s) => { for (let i = 0; i < 40; i++) { B = [i, s, 1]; } return s; }, s);
      check("a2", (s) => { for (let i = 0; i < 40; i++) { B = { a: i, b: s, c: 1, d: s }; } return s; }, s);
      check("a3", (s) => { for (let i = 0; i < 40; i++) { B = { a: i & MASK, b: s + 1, c: i * 2 }; } return s; }, s);
      check("a4", (s) => { let x = 5; for (let i = 0; i < 40; i++) { x = s; B = [x, i]; A = x; } return x; }, s);
      check("a5", (s) => { D = s; for (let i = 0; i < 40; i++) { B = [D, i, BASE]; D = i; } return B[0]; }, s);
    }
    check("a6", () => { let y = -1; for (let i = 0; i < 40; i++) { B = { a: (y = i), b: 2 }; } return y; });
    check("a7", () => { let y = 0; for (let i = 0; i < 40; i++) { B = [y, y = i + 1, y]; } return y; });
    check("a8", () => { let y = 0.5; for (let i = 0; i < 40; i++) { B = [y, y = y + 1, y]; } return y; });
    check("a9", () => { let y = 0; for (let i = 0; i < 40; i++) { y = 7; B = { a: (y = 3.5), b: y }; } return y; });
    check("a10", () => { let s = 0; for (let i = 0; i < 40; i++) { const a = [i, , 3]; s += a[1] === undefined ? 1 : 0; B = a; } return s; });
    check("a11", () => { let s = 0; for (let i = 0; i < 40; i++) { const a = [i, undefined, 3]; if (a[1] === undefined) s++; } return s; });
    check("a12", () => { for (let i = 0; i < 40; i++) { B = [i, B === null ? 0 : B[0]]; } return B; });
    check("a13", () => { for (let i = 0; i < 40; i++) { B = { v: i, next: i & 7 ? B : null }; } return B; });
    check("a14", () => { for (let i = 0; i < 40; i++) { A = i * 0.5; B = { a: A, b: i }; } return B; });
    check("a15", () => { let o = null, n = 0; for (let i = 0; i < 40; i++) { const p = {}; if (p !== o) n++; o = p; B = o; } return [n, o === B]; });

    // Elements: holes, indexes after the last element, and arrays with a large length.
    check("b1", () => { let x, s = 0; for (let i = 0; i < 4; i++) { x = HOLES[i]; B = [x, 1]; if (x === undefined) s++; } return s; });
    check("b2", () => { let x, s = 0; for (let i = 0; i < 9; i++) { x = SHORT_TEXTS[i]; B = [x, 1]; if (x === undefined) s++; } return s; });
    check("b3", () => { let s = 0; for (let i = 0; i < 9; i++) { s += SHORT_NUMBERS[i]; A = s; B = {}; } return s; });
    check("b4", () => { let s = 0; for (let i = 0; i < 9; i++) { s += SHORT_NUMBERS[i & 1]; A = s; B = {}; } return s; });
    check("b5", () => { let s = 0; for (let i = 0; i < 40; i++) { s += (TEXTS[i & 3] + TEXTS[(i + 1) & 3]).length - 3; } return s; });
    check("b6", () => { let s = 0; for (let i = 0; i < 40; i++) { s += (SHORT_TEXTS[i & 3] + SHORT_TEXTS[0]).length; } return s; });
    check("b7", () => { let s = 0; for (let i = 0; i < 40; i++) { s += (HALVES[i & 3] + HALVES[(i + 1) & 3]).length; } return s; });
    check("b8", () => { let s = 0; for (let i = 0; i < 40; i++) { s += (HOLES[i & 3] + HOLES[2]).length; } return s; });
    check("b9", () => { let s = 0; for (let i = 0; i < 40; i++) { const a = [i, 1.5, "z", null]; s += a[1]; C = a[2]; B = a[i & 7]; } return s; });

    // Strings that meet at a surrogate pair, and comparisons.
    check("c1", (x, y) => { let n = 0; for (let i = 0; i < 40; i++) { C = x + y; B = {}; if (C === "\u{1f600}") n++; } return n; }, "\ud83d", "\ude00");
    check("c2", (x, y) => { let n = 0; for (let i = 0; i < 40; i++) { C = x + y; B = {}; n += C.length; } return n; }, "\u017c", "b");
    check("c3", (x, y) => { let n = 0; for (let i = 0; i < 40; i++) { B = {}; if (x === y) n++; if (x !== y) n += 100; } return n; }, 7n, 2n + 5n);
    check("c4", () => { let n = 0; for (let i = 0; i < 40; i++) { B = {}; if (BIGS[i & 3] === BIGS[0]) n++; } return n; });
    for (const [x, y] of [[1, 1], [NaN, NaN], [0, -0], ["ab", "a" + "b"], [null, undefined], [TEXTS, TEXTS], [show, show], [1, "1"], [Symbol.iterator, Symbol.iterator]]) {
      check("c5", (x, y) => { let e = null; for (let i = 0; i < 40; i++) { B = {}; e = x === y; } return e; }, x, y);
    }
    check("c6", () => { let n = 0; for (let i = 0; i < 40; i++) { D = i * 0.5; B = {}; const b = (i + 1) < 5; if (b) n++; C = b; } return n; });
    check("c7", () => { let n = 0; for (let i = 0; i < 40; i++) { D = i * 0.5; B = {}; const b = D < (i & 7); if (b) n++; C = !b; } return n; });
    check("c8", () => { let n = 0; for (let i = 0; i < 40; i++) { n += (C + C).length; B = {}; if ((i + 1).length === undefined) n++; } return n; });
    check("c9", () => { let n = 0; for (let i = 0; i < 40; i++) { B = {}; n += (TEXTS[2] + (i & 1)).length; } return n; });

    // Functions that the loop calls and that read the variables.
    const readA = () => A, readB = () => B, readNested = () => readA() + 1, first = (o) => o.a, plus = (x, y) => x + y;
    check("d1", () => { let s = 0; for (let i = 0; i < 40; i++) { A = i; s += readA(); } return s; });
    check("d2", () => { let s = 0; for (let i = 0; i < 40; i++) { B = { a: i }; s += readB().a; } return s; });
    check("d3", () => { let s = 0; for (let i = 0; i < 40; i++) { A = A + 1; s += readNested(); B = {}; } return s; });
    check("d4", () => { let s = 0; for (let i = 0; i < 40; i++) { B = { a: i, b: 1 }; s += first(B); s = plus(s, i); } return s; });
    check("d5", () => { let s = 0; for (let i = 0; i < 40; i++) { const f = () => i & 1; if (f !== B) s += f(); B = f; } return [s, B()]; });
    check("d6", () => { let s = 0; for (let i = 0; i < 40; i++) { const f = () => A + i; s += f(); A = i; B = f; } return [s, B()]; });
    check("d7", () => { let s = 0; for (let i = 0; i < 40; i++) { const x = i * 2; const f = () => x; s += f(); B = f; D = x; } return [s, B()]; });

    // Variables of this function that other functions capture.
    check("e1", () => { let s = 0, o = null; const get = () => [s, o]; for (let i = 0; i < 40; i++) { s += i & 3; o = { a: s, b: i }; } return get(); });
    check("e2", () => { let s = 0.5, t = ""; const get = () => [s, t]; for (let i = 0; i < 40; i++) { s = i * 0.5; t = TEXTS[i & 3]; B = {}; } return get(); });
    check("e3", () => { let s = 0; const add = () => { s += 10; return s; }; for (let i = 0; i < 40; i++) { s++; B = { a: s, b: 1 }; } add(); for (let i = 0; i < 40; i++) { s++; B = [s, B.a]; } return add(); });
    check("e4", () => { let o = null; const fs = []; const get = () => o; for (let t = 0; t < 3; t++) { for (let i = 0; i < 20; i++) { o = [i, o === null ? 0 : o[0]]; } fs.push(get()); } return fs; });
    check("e5", () => { let last = null, n = 0; const get = () => last; for (let i = 0; i < 40; i++) { const f = () => i; if (f !== last) n++; last = f; } return [n, get()()]; });

    // Loops that end early, and loops without a step.
    check("f1", () => { let i = 0; for (; i < 40; i++) { B = { a: i, b: 1 }; if (i === 17) break; A = i; } return i; });
    check("f2", () => { let n = 0; for (let i = 0; i < 40; i++) { if (i & 1) continue; B = [i, n]; n++; A = B[1]; } return n; });
    check("f3", () => { let x = -0; for (let i = 0; i < 0; i++) { B = {}; x = i; A = x; } return x; });
    check("f4", (n) => { let x = 1; for (let i = 0; i < n; i++) { B = {}; x = i; D = x; } return x; }, "12");
    check("f5", () => { for (let i = 0; i < LIMIT; i++) { B = { a: i + BASE, b: LIMIT, c: zero }; D = BASE; } return B; });

    // A variable that has no value yet.
    const early = (n) => { let s = 0; for (let i = 0; i < n; i++) { B = { a: LATE, b: i }; s++; } return s; };
    const earlyWrite = (n) => { for (let i = 0; i < n; i++) { B = {}; LATE = i; } return n; };
    check("g1", early, 0); check("g1", early, 9); check("g2", earlyWrite, 0); check("g2", earlyWrite, 9);
    let LATE = 3;
    check("g3", early, 9); check("g4", earlyWrite, 9); check("g5", early, 9);

    // Many objects, so that the loop ends at a full nursery many times, with numbers that need a cell.
    check("h1", () => { let s = 0; for (let i = 0; i < 9000; i++) { const o = B; D = i + 0.5; A = i * 0.25; if (o !== null) s += o.x; B = { x: i, y: 1 }; } return s; });
    check("h2", () => { let s = 0; for (let i = 0; i < 9000; i++) { if (B !== null) s += B.y; D = i + 0.5; A = D * 0.5; B = { x: C, y: 1 }; C = [i, 2]; } return s; });
    check("h3", () => { let p = 0.5, q = null; const get = () => [p, q]; for (let i = 0; i < 9000; i++) { const o = q; p = i + 0.5; q = { x: i, y: o === null ? 0 : o.x }; A = i * 0.125; } return get(); });
    check("h4", () => { let n = 0; for (let i = 0; i < 9000; i++) { C = TEXTS[i & 3] + TEXTS[(i + 1) & 3]; if (C === "cdef") n++; B = [C, i]; D = i / 4; } return n; });

    // Random loops.
    const loops = [
    () => { let x = -0; A = 100; for (let i = 0; i < 5; i++) { { const b = !A; if (b) { x += (SHORT_TEXTS[i & 7] + "\ud83d").length; } x = { a: (i & 3), b: i, c: A }; } } return [x]; },
    () => { let x = [1, 2], y = 3, z = 0.5; A = { a: 1, b: 2 }, B = ""; for (let i = 0; i < 100; i++) { A++; if (x !== z) { y = A; } else { y = A.a; } } return [x, y, z]; },
    () => { let x = 100; A = -0, B = 0; for (var i = 0; i < 1; i++) { { const o = { a: "abcdefgh" + A, b: A[(i + 1) & 3] }; if (o !== x) x += 1; A = o; } x = {}; x = [true, 5]; } return [x]; },
    () => { let x = 100, y = 0, z = { a: 1, b: 2 }; A = "ab", B = -1; for (var i = 0; i < 40; i++) { y += (HOLES[i & 3] + "\ud83d").length; { const c = () => z; z = c(); } } return [x, y, z]; },
    () => { let x = 0.5, y = NaN, z = -1; A = 1, B = { a: 1, b: 2 }; for (var i = 0; i < 1; i++) { B = { a: z !== y, b: (x - A) }; } return [x, y, z]; },
    () => { let x = 1, y = 1; A = "\ud83d", B = 1, C = "ab", D = -0; for (let i = 0; i < 40; i++) { { const c = () => i & 1; y += c(); } y = C[(i + 1) & 3]; C = { a: (i + 0), b: (y * A), c: B }; if (!x) break; } return [x, y]; },
    () => { let x = 0.5, y = { a: 1, b: 2 }; A = [10n, 10n, 11n, 1n], B = { a: 1, b: 2 }, C = [1, 2, 3, 4]; for (let i = 0; i < 5; i++) { x = { a: "k" + "k", b: (i & 3) }; C = "\ud83d" + A; A = C; } return [x, y]; },
    () => { let x = 0, y = { a: 1, b: 2 }; A = "", B = 3; for (var i = 0; i < 40; i++) { if ((i & 3) === 1) continue; { const c = () => i + y; x += c(); } } return [x, y]; },
    () => { let x = 0.5, y = -0; A = 0, B = "\ude00", C = null; for (let i = 0; i < 40; i++) { B = (B = i > 31); y = (A = A[i & 3]); { const o = { a: (i & 3), b: (i & 1), c: B }; if (o !== y) y += o.a; A = o; } } return [x, y]; },
    () => { let x = "ab", y = null, z = 999999990; A = "\ude00"; for (let i = 0; i < 1; i += 2) { z = i > 26; y = {}; { const b = !z; if (!b) { z = { a: i, b: TEXTS[i & 3] }; } x = { a: i, b: x }; } y++; } return [x, y, z]; },
    () => { let x = 0, y = [1, 2], z = 0.5; A = "ab"; for (let i = 2; i < 1; i += 1) { A = -z > (i & 7); { const b = !A; if (!b) { x = i; } x = b; } } return [x, y, z]; },
    () => { let x = [1, 2], y = true; A = "\ude00", B = ""; for (let i = 0; i < 100; i++) { y = 5; A++; } return [x, y]; },
    () => { let x = null, y = -1; A = 268435450, B = null, C = null; for (var i = 0; i < 1; i++) { { const c = () => i & 1; x += c(); } { const b = (A * 2) <= -B; if (b) { { const b = i > 7; if (!b) { { const b = C === undefined; if (b) {  } B = {}; } } x = b; } } A = b; } } return [x, y]; },
    () => { let x = 0.5, y = 1; A = [1, 2], B = { a: 1, b: 2 }, C = 3, D = [0.5, 1.5, 2, 3]; for (let i = 0; i < 700; i += 1) { A = { a: (B - 1), b: (i + 4), c: A }; } return [x, y]; },
    () => { let x = 1, y = 1, z = [1, 2]; A = null, B = -0, C = 3, D = "\ude00"; for (let i = 1; i < 100; i += 1) { if (y !== D) { A = {}; } } return [x, y, z]; },
    () => { let x = 100; A = "", B = [1, 2], C = "\ude00", D = 0.5; for (let i = 0; i < 40; i++) { if (!C) continue; A = {}; } return [x]; },
    () => { let x = [1, , 3, 4], y = [1, 2, 3, 4]; A = 1, B = -1, C = 3; for (var i = 0; i < 5; i++) { A = y; if (i <= -i) break; } return [x, y]; },
    () => { let x = -1; A = -0, B = ""; for (let i = 0; i < 40; i++) { B = {}; x = { a: i, b: -B }; if (x === NUMBERS[i & 7]) continue; } return [x]; },
    () => { let x = { a: 1, b: 2 }, y = undefined, z = [10n, 10n, 11n, 1n]; A = "\ude00", B = "", C = "\ude00"; for (let i = 0; i < 40; i++) { if (!A) { C++; } A = i; A = { a: (i & 3), b: i }; } return [x, y, z]; },
    () => { let x = 1e9; A = "\ude00", B = -1, C = null, D = ["ab", "cd", "ef", "gh"]; for (let i = 1; i < 40; i += 1) { { const b = (i & 3) === 0; if (!b) { x += (C + D[i & 7]).length; } B = b; } D = "\ud83d" + C; x = A[i]; } return [x]; },
    () => { let x = { a: 1, b: 2 }; A = "ab", B = { a: 1, b: 2 }, C = [1, 2], D = 3; for (let i = 0; i < 40; i++) { A = {}; } return [x]; },
    () => { let x = ""; A = 1, B = { a: 1, b: 2 }, C = [10n, 10n, 11n, 1n]; for (var i = 0; i < 40; i++) { C++; { const o = { a: (i + 2), b: x }; if (o !== C) x += o.a; C = o; } B = !A; } return [x]; },
    () => { let x = -0; A = -1, B = "", C = ""; for (let i = 0; i < 40; i++) { A = { a: i, b: x, c: A }; } return [x]; },
    () => { let x = 0, y = { a: 1, b: 2 }; A = 0; for (var i = 0; i < 1; i++) { y = 1; { const c = () => x; x = (c !== null); } } return [x, y]; },
    () => { let x = null, y = 1; A = "\ude00", B = [1, 2, 3, 4]; for (let i = 3; i < 5; i += 2) { y = ["\ud83d" + "\ud83d", (i * 0.5)]; } return [x, y]; },
    () => { let x = 0, y = -0, z = [1, 2]; A = null; for (var i = 0; i < 1; i++) { if (x !== x) break; { const c = () => i + x; x += c(); } } return [x, y, z]; },
    () => { let x = -0, y = "ab"; A = { a: 1, b: 2 }, B = "", C = ["ab", "\ud83d", "\ude00", ""]; for (let i = 2; i < 5; i += 1) { { const c = () => i + y; x += c(); } } return [x, y]; },
    () => { let x = 100, y = "", z = 9007199254740000; A = [1, 2], B = [1, 2], C = 0, D = "ab"; for (let i = 0; i < 100; i++) { { const o = {}; if (o !== D) x += o.length; C = o; } C = null; z = 2; } return [x, y, z]; },
    () => { let x = 3; A = [1, 2], B = { a: 1, b: 2 }; for (let i = 0; i < 1; i++) { B = {}; { const o = { a: A, b: i, c: x }; if (o !== B) x += o.length; A = o; } } return [x]; },
    () => { let x = 1, y = -0, z = 3; A = 0; for (let i = 0; i < 100; i++) { z = { a: NUMBERS[(i + 1) & 3], b: 0 }; x = { a: y, b: i }; z++; } return [x, y, z]; },
    () => { let x = 0, y = 0.5, z = 999999990; A = null, B = ""; for (let i = 1; i < 1; i += 1) { { const b = y === "ab"; if (!b) { y++; } y = b; } z = (i + 2); B = { a: A, b: (i + 3) }; } return [x, y, z]; },
    () => { let x = -268435450, y = 3; A = 1, B = 0.5; for (let i = 0; i < 100; i++) { { const o = { a: (i + 0), b: SHORT_TEXTS[i & 3] }; if (o !== y) x += o[1]; x = o; } A = { a: (i + 4), b: (i + 3), c: x }; { const o = {}; if (o !== y) x += o[0]; y = o; } } return [x, y]; },
    () => { let x = null; A = 999999990; for (var i = 0; i < 1; i++) { A = i; { const o = { a: x, b: x.length }; if (o !== x) x += o.length; A = o; } { const b = A !== A; if (b) { A = !A; } x = !b; } } return [x]; },
    () => { let x = 0, y = ["ab", "\ud83d", "\ude00", ""]; A = -0, B = 268435450; for (var i = 0; i < 40; i++) { B = B; } return [x, y]; },
    () => { let x = 100; A = [1, 2], B = -1; for (let i = 0; i < 40; i++) { A = B; if ((i & 1) === 0) break; } return [x]; },
    () => { let x = -0, y = 1, z = -1; A = null, B = "ab", C = true; for (let i = 0; i < 5; i++) { A = {}; B = (i * 0.5); } return [x, y, z]; },
    () => { let x = 3, y = "ab"; A = "ab", B = "\ude00"; for (let i = 1; i < 5; i += 1) { x += ("k" + "\ud83d").length; A = { a: (i + 1), b: x, c: x }; } return [x, y]; },
    () => { let x = [1, 2], y = -1, z = [1, 2]; A = ["ab", "\ud83d", "\ude00", ""], B = 0.5, C = ""; for (var i = 0; i < 40; i++) { if (B !== x) { A = [(z - 2), x]; } } return [x, y, z]; },
    () => { let x = 0.5; A = "ab"; for (let i = 1; i < 100; i += 2) { x = x.a; A += 2; x += ("k" + HALVES[i & 7]).length; } return [x]; },
    () => { let x = { a: 1, b: 2 }, y = { a: 1, b: 2 }, z = 0.5; A = ["ab", "cd", "ef", "gh"], B = "ab"; for (var i = 0; i < 700; i++) { { const b = !y; if (!b) { y = { a: 3, b: i, c: y }; } B = { a: A.length, b: B[i & 3] }; } } return [x, y, z]; },
    () => { let a = -0, b = null, x = -0; const get = () => [a, b]; for (let i = 2; i < 40; i += 2) { a += b[(i + 1) & 3]; } return [get(), x]; },
    () => { let a = 100, x = { a: 1, b: 2 }, y = 100, z = { a: 1, b: 2 }; const get = () => [a]; for (let i = 0; i < 100; i += 2) { if (a === "ab") break; y = ["q", , a]; } return [get(), x, y, z]; },
    () => { let a = { a: 1, b: 2 }, x = null, y = 9007199254740000, z = "\u017c"; const get = () => [a]; for (var i = 0; i < 40; i++) { { const c = () => a; y += (c !== null); } } return [get(), x, y, z]; },
    () => { let a = null, b = 3, x = SHORT_NUMBERS; const get = () => [a, b]; for (let i = 0; i < 700; i++) { x = (i & 7); b = [i, i, x]; } return [get(), x]; },
    () => { let a = -0, b = "", x = -1; const get = () => [a, b]; for (let i = 0; i < 40; i++) { b = {}; x = { a: i, b: -b }; if (x === NUMBERS[i & 7]) continue; } return [get(), x]; },
    () => { let a = { a: 1, b: 2 }, b = "", x = [1, 2], y = 3, z = 0.5; const get = () => [a, b]; for (let i = 0; i < 100; i++) { a++; if (x !== z) { y = a; } else { y = a.a; } } return [get(), x, y, z]; },
    () => { let a = 1, b = 268435450, x = 1, y = 0; const get = () => [a, b]; for (let i = 0; i < 100; i++) { { const c = () => b; y += c(); } b = {}; } return [get(), x, y]; },
    () => { let a = -1, b = "", c = "", x = -0; const get = () => [a, b, c]; for (let i = 0; i < 40; i++) { a = { a: i, b: x, c: a }; } return [get(), x]; },
    () => { let a = NaN, b = "ab", c = "", x = { a: 1, b: 2 }, y = 999999990, z = [1, 2]; const get = () => [a, b, c]; for (var i = 0; i < 700; i++) { y = "q"; z = (y + i); } return [get(), x, y, z]; },
    () => { let a = -1, b = [1, 2], c = null, x = null, y = "\ud83d"; const get = () => [a, b, c]; for (let i = 0; i < 1; i++) { c = SHORT_NUMBERS[i & 7]; } return [get(), x, y]; },
    () => { let a = { a: 1, b: 2 }, x = -1; const get = () => [a]; for (let i = 0; i < 40; i++) { x = "abcdefgh" + x; } return [get(), x]; },
    () => { let a = "ab", b = "\ude00", x = 3, y = "ab"; const get = () => [a, b]; for (let i = 1; i < 5; i += 1) { x += ("k" + "\ud83d").length; a = { a: (i + 1), b: x, c: x }; } return [get(), x, y]; },
    () => { let a = "", b = 3, x = 0, y = { a: 1, b: 2 }; const get = () => [a, b]; for (var i = 0; i < 40; i++) { if ((i & 3) === 1) continue; { const c = () => i + y; x += c(); } } return [get(), x, y]; },
    () => { let a = 1, b = { a: 1, b: 2 }, c = [10n, 10n, 11n, 1n], x = ""; const get = () => [a, b, c]; for (var i = 0; i < 40; i++) { c++; { const o = { a: (i + 2), b: x }; if (o !== c) x += o.a; c = o; } b = !a; } return [get(), x]; },
    () => { let a = "\ude00", b = "", c = 100, d = -0, x = null; const get = () => [a, b, c, d]; for (let i = 0; i < 5; i++) { c = i > 49; } return [get(), x]; },
    () => { let a = 0, b = "\ude00", c = null, x = 0.5, y = -0; const get = () => [a, b, c]; for (let i = 0; i < 40; i++) { b = (b = i > 31); y = (a = a[i & 3]); { const o = { a: (i & 3), b: (i & 1), c: b }; if (o !== y) y += o.a; a = o; } } return [get(), x, y]; },
    () => { let a = null, x = [1, 2], y = { a: 1, b: 2 }; const get = () => [a]; for (let i = 0; i < 5; i++) { y++; x = { a: x !== a, b: x }; a = x; } return [get(), x, y]; },
    () => { let a = -1, x = null; const get = () => [a]; for (let i = 0; i < 1; i++) { x = {}; if (!a) { { const b = (i & 3) === 0; if (b) { a = {}; } x = b; } } } return [get(), x]; },
    () => { let a = "\ude00", b = "", c = "\ude00", x = { a: 1, b: 2 }, y = undefined, z = [10n, 10n, 11n, 1n]; const get = () => [a, b, c]; for (let i = 0; i < 40; i++) { if (!a) { c++; } a = i; a = { a: (i & 3), b: i }; } return [get(), x, y, z]; },
    () => { let a = "\ude00", b = "", c = 0, x = [1, 2], y = [0.5, 1.5, 2, 3], z = { a: 1, b: 2 }; const get = () => [a, b, c]; for (let i = 1; i < 100; i += 1) { { const o = { a: (i * 3), b: true }; if (o !== b) y += o.a; x = o; } } return [get(), x, y, z]; },
    ];
    loops.forEach((f, i) => check("r" + i, f));
    """#

private let allocatingLoopsExpected = #"""
    a1 [5,0,[39,5,1],'',0.5]
    a2 [5,0,{a:39,b:5,c:1,d:5},'',0.5]
    a3 [5,0,{a:3,b:6,c:78},'',0.5]
    a4 [5,5,[5,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [9007199254740000,0,[39,9007199254740000,1],'',0.5]
    a2 [9007199254740000,0,{a:39,b:9007199254740000,c:1,d:9007199254740000},'',0.5]
    a3 [9007199254740000,0,{a:3,b:9007199254740001,c:78},'',0.5]
    a4 [9007199254740000,9007199254740000,[9007199254740000,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [0.25,0,[39,0.25,1],'',0.5]
    a2 [0.25,0,{a:39,b:0.25,c:1,d:0.25},'',0.5]
    a3 [0.25,0,{a:3,b:1.25,c:78},'',0.5]
    a4 [0.25,0.25,[0.25,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [-0,0,[39,-0,1],'',0.5]
    a2 [-0,0,{a:39,b:-0,c:1,d:-0},'',0.5]
    a3 [-0,0,{a:3,b:1,c:78},'',0.5]
    a4 [-0,-0,[-0,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [268435456,0,[39,268435456,1],'',0.5]
    a2 [268435456,0,{a:39,b:268435456,c:1,d:268435456},'',0.5]
    a3 [268435456,0,{a:3,b:268435457,c:78},'',0.5]
    a4 [268435456,268435456,[268435456,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [-268435457,0,[39,-268435457,1],'',0.5]
    a2 [-268435457,0,{a:39,b:-268435457,c:1,d:-268435457},'',0.5]
    a3 [-268435457,0,{a:3,b:-268435456,c:78},'',0.5]
    a4 [-268435457,-268435457,[-268435457,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [1000000000,0,[39,1000000000,1],'',0.5]
    a2 [1000000000,0,{a:39,b:1000000000,c:1,d:1000000000},'',0.5]
    a3 [1000000000,0,{a:3,b:1000000001,c:78},'',0.5]
    a4 [1000000000,1000000000,[1000000000,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [NaN,0,[39,NaN,1],'',0.5]
    a2 [NaN,0,{a:39,b:NaN,c:1,d:NaN},'',0.5]
    a3 [NaN,0,{a:3,b:NaN,c:78},'',0.5]
    a4 [NaN,NaN,[NaN,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 ['text',0,[39,'text',1],'',0.5]
    a2 ['text',0,{a:39,b:'text',c:1,d:'text'},'',0.5]
    a3 ['text',0,{a:3,b:'text1',c:78},'',0.5]
    a4 ['text','text',['text',39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [null,0,[39,null,1],'',0.5]
    a2 [null,0,{a:39,b:null,c:1,d:null},'',0.5]
    a3 [null,0,{a:3,b:1,c:78},'',0.5]
    a4 [null,null,[null,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [undefined,0,[39,undefined,1],'',0.5]
    a2 [undefined,0,{a:39,b:undefined,c:1,d:undefined},'',0.5]
    a3 [undefined,0,{a:3,b:NaN,c:78},'',0.5]
    a4 [undefined,undefined,[undefined,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [true,0,[39,true,1],'',0.5]
    a2 [true,0,{a:39,b:true,c:1,d:true},'',0.5]
    a3 [true,0,{a:3,b:2,c:78},'',0.5]
    a4 [true,true,[true,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [7n,0,[39,7n,1],'',0.5]
    a2 [7n,0,{a:39,b:7n,c:1,d:7n},'',0.5]
    a3 ['TypeError',0,null,'',0.5]
    a4 [7n,7n,[7n,39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a1 [['ab','cd','ef','gh'],0,[39,['ab','cd','ef','gh'],1],'',0.5]
    a2 [['ab','cd','ef','gh'],0,{a:39,b:['ab','cd','ef','gh'],c:1,d:['ab','cd','ef','gh']},'',0.5]
    a3 [['ab','cd','ef','gh'],0,{a:3,b:'ab,cd,ef,gh1',c:78},'',0.5]
    a4 [['ab','cd','ef','gh'],['ab','cd','ef','gh'],[['ab','cd','ef','gh'],39],'',0.5]
    a5 [38,0,[38,39,1000],'',39]
    a6 [39,0,{a:39,b:2},'',0.5]
    a7 [40,0,[39,40,40],'',0.5]
    a8 [40.5,0,[39.5,40.5,40.5],'',0.5]
    a9 [3.5,0,{a:3.5,b:3.5},'',0.5]
    a10 [40,0,[39,,3],'',0.5]
    a11 [40,0,null,'',0.5]
    a12 [[39,38],0,[39,38],'',0.5]
    a13 [{v:39,next:{v:38,next:{v:37,next:...}}},0,{v:39,next:{v:38,next:{v:37,next:...}}},'',0.5]
    a14 [{a:19.5,b:39},19.5,{a:19.5,b:39},'',0.5]
    a15 [[40,true],0,{},'',0.5]
    b1 [1,0,['d',1],'',0.5]
    b2 [7,0,[undefined,1],'',0.5]
    b3 [NaN,NaN,{},'',0.5]
    b4 [13,13,{},'',0.5]
    b5 [40,0,null,'',0.5]
    b6 [300,0,null,'',0.5]
    b7 [80,0,null,'',0.5]
    b8 [160,0,null,'',0.5]
    b9 [60,0,undefined,'z',0.5]
    c1 [40,0,{},'<d83d><de00>',0.5]
    c2 [80,0,{},'<17c>b',0.5]
    c3 [40,0,{},'',0.5]
    c4 [30,0,{},'',0.5]
    c5 [true,0,{},'',0.5]
    c5 [false,0,{},'',0.5]
    c5 [true,0,{},'',0.5]
    c5 [true,0,{},'',0.5]
    c5 [false,0,{},'',0.5]
    c5 [true,0,{},'',0.5]
    c5 [true,0,{},'',0.5]
    c5 [false,0,{},'',0.5]
    c5 [true,0,{},'',0.5]
    c6 [4,0,{},false,19.5]
    c7 [7,0,{},true,19.5]
    c8 [40,0,{},'',0.5]
    c9 [120,0,{},'',0.5]
    d1 [780,39,null,'',0.5]
    d2 [780,0,{a:39},'',0.5]
    d3 [860,40,{},'',0.5]
    d4 [1560,0,{a:39,b:1},'',0.5]
    d5 [[20,1],0,f,'',0.5]
    d6 [[1521,78],39,f,'',0.5]
    d7 [[1560,78],0,f,'',78]
    e1 [[60,{a:60,b:39}],0,null,'',0.5]
    e2 [[19.5,'gh'],0,{},'',0.5]
    e3 [100,0,[90,undefined],'',0.5]
    e4 [[[19,18],[19,18],[19,18]],0,null,'',0.5]
    e5 [[40,39],0,null,'',0.5]
    f1 [17,16,{a:17,b:1},'',0.5]
    f2 [20,19,[38,19],'',0.5]
    f3 [-0,0,null,'',0.5]
    f4 [11,0,{},'',11]
    f5 [{a:1039,b:40,c:-0},0,{a:1039,b:40,c:-0},'',1000]
    g1 [0,0,null,'',0.5]
    g1 ['ReferenceErr'14,0,null,'',0.5]
    g2 [0,0,null,'',0.5]
    g2 ['ReferenceErr'14,0,{},'',0.5]
    g3 [9,0,{a:3,b:8},'',0.5]
    g4 [9,0,{},'',0.5]
    g5 [9,0,{a:8,b:8},'',0.5]
    h1 [40486501,2249.75,{x:8999,y:1},'',8999.5]
    h2 [8999,4499.75,{x:[8998,2],y:1},[8999,2],8999.5]
    h3 [[8999.5,{x:8999,y:8998}],1124.875,null,'',0.5]
    h4 [2250,0,['ghab',8999],'ghab',2249.75]
    r0 [[{a:0,b:4,c:100}],100,null,'',0.5]
    r1 [[[1,2],NaN,0.5],NaN,'','',0.5]
    r2 [[[true,5]],{a:'abcdefgh0',b:undefined},0,'',0.5]
    r3 [[100,160,{a:1,b:2}],'ab',-1,'',0.5]
    r4 [[0.5,NaN,-1],1,{a:true,b:-0.5},'',0.5]
    r5 [[1,undefined],'<d83d>',1,{a:39,b:NaN,c:1},-0]
    r6 [[{a:'kk',b:0},{a:1,b:2}],'<d83d><d83d><d83d><d83d><d83d>10,10,1'15,{a:1,b:2},'<d83d><d83d><d83d><d83d><d83d>10,10,1'15,0.5]
    r7 [['00[object Ob'504,{a:1,b:2}],'',3,'',0.5]
    r8 [[0.5,NaN],{a:3,b:1,c:true},true,null,0.5]
    r9 [[{a:0,b:'ab'},NaN,false],'<de00>',null,'',0.5]
    r10 [[0,[1,2],0.5],'ab',null,'',0.5]
    r11 [[[1,2],5],NaN,'','',0.5]
    r12 [[0,-1],false,null,null,0.5]
    r13 [[0.5,1],{a:NaN,b:703,c:{a:NaN,b:702,c:{a:NaN,b:701,c:...}}},{a:1,b:2},3,[0.5,1.5,2,3]]
    r14 [[1,1,[1,2]],{},-0,3,'<de00>']
    r15 [[100],{},[1,2],'<de00>',0.5]
    r16 [[[1,,3,4],[1,2,3,4]],[1,2,3,4],-1,3,0.5]
    r17 [[{a:39,b:NaN}],-0,{},'',0.5]
    r18 [[{a:1,b:2},undefined,[10n,10n,11n,1n]],{a:3,b:39},'','<de00>',0.5]
    r19 [[undefined],'<de00>',false,null,'<d83d>null']
    r20 [[{a:1,b:2}],{},{a:1,b:2},[1,2],3]
    r21 [['234567891011'72],1,false,{a:41,b:'234567891011'70},0.5]
    r22 [[-0],{a:39,b:-0,c:{a:38,b:-0,c:{a:37,b:-0,c:...}}},'','',0.5]
    r23 [[true,1],0,null,'',0.5]
    r24 [[null,['<d83d><d83d>',1.5]],'<de00>',[1,2,3,4],'',0.5]
    r25 [[0,-0,[1,2]],null,null,'',0.5]
    r26 [['02ab3ab4ab','ab'],{a:1,b:2},'',['ab','<d83d>','<de00>',''],0.5]
    r27 [[NaN,'',2],[1,2],[1,2],null,'ab']
    r28 [[NaN],{a:[1,2],b:0,c:3},{},'',0.5]
    r29 [[{a:-0,b:99},-0,NaN],0,null,'',0.5]
    r30 [[0,0.5,999999990],null,'','',0.5]
    r31 [['[object Obje'24,{}],{a:103,b:102,c:{a:99,b:undefined}},0.5,'',0.5]
    r32 ['TypeError',0,null,'',0.5]
    r33 [[0,['ab','<d83d>','<de00>','']],-0,268435450,'',0.5]
    r34 [[100],-1,-1,'',0.5]
    r35 [[-0,1,-1],{},2,true,0.5]
    r36 [[11,'ab'],{a:5,b:11,c:11},'<de00>','',0.5]
    r37 [[[1,2],-1,[1,2]],[NaN,[1,2]],0.5,'',0.5]
    r38 [[NaN],'ab2222222222'52,null,'',0.5]
    r39 [[{a:1,b:2},{a:3,b:699,c:{a:3,b:698,c:...}},0.5],['ab','cd','ef','gh'],{a:4,b:undefined},'',0.5]
    r40 ['TypeError',0,null,'',0.5]
    r41 [[[100],{a:1,b:2},['q',,100],{a:1,b:2}],0,null,'',0.5]
    r42 [[[{a:1,b:2}],null,9007199254740040,'<17c>'],0,null,'',0.5]
    r43 [[[null,[699,699,3]],3],0,null,'',0.5]
    r44 [[[-0,{}],{a:39,b:NaN}],0,null,'',0.5]
    r45 [[[NaN,''],[1,2],NaN,0.5],0,null,'',0.5]
    r46 [[[1,{}],1,'268435450[ob'1494],0,null,'',0.5]
    r47 [[[{a:39,b:-0,c:...},'',''],-0],0,null,'',0.5]
    r48 [[[NaN,'ab',''],{a:1,b:2},'q','q699'],0,null,'',0.5]
    r49 [[[-1,[1,2],1],null,'<d83d>'],0,null,'',0.5]
    r50 [[[{a:1,b:2}],'abcdefghabcd'322],0,null,'',0.5]
    r51 [[[{a:5,b:11,c:11},'<de00>'],11,'ab'],0,null,'',0.5]
    r52 [[['',3],'00[object Ob'504,{a:1,b:2}],0,null,'',0.5]
    r53 [[[1,false,{a:41,b:'234567891011'70}],'234567891011'72],0,null,'',0.5]
    r54 [[['<de00>','',false,-0],null],0,null,'',0.5]
    r55 [[[{a:3,b:1,c:true},true,null],0.5,NaN],0,null,'',0.5]
    r56 [[[{a:false,b:...}],{a:false,b:{a:false,b:...}},NaN],0,null,'',0.5]
    r57 [[[-1],{}],0,null,'',0.5]
    r58 [[[{a:3,b:39},'','<de00>'],{a:1,b:2},undefined,[10n,10n,11n,1n]],0,null,'',0.5]
    r59 [[['<de00>','',0],{a:297,b:true},'0.5,1.5,2,33'272,{a:1,b:2}],0,null,'',0.5]
    """#

/// Loops where the second version often fails: the called function changes, or the objects have different shapes.
private let failingLoops = #"""
    const out = [];
    function checker(limit) {
      const names = ["a", "b"];
      return (o, path) => {
        for (let i = 0; i < names.length; i++) if (o[names[i]] > limit) return { ok: false, path };
        return { ok: true, value: o };
      };
    }
    const minus = (a, b) => a - b, first = (o, path) => o.a, pair = (o, path) => ({ ok: true, value: o });
    const check = checker(900), checks = [check, first, minus, pair, (o, path) => o.b + path.length];
    const items = [];
    for (let i = 0; i < 3000; i++) items.push(i % 7 === 6 ? { b: i, a: i & 1023 } : { a: i & 1023, b: i % 13 });

    // A function that the compiler does not know: the small functions with two parameters are only guesses.
    function unknown() {
      let ok = 0, sum = 0;
      for (let i = 0; i < items.length; i++) {
        const r = check(items[i], "root");
        if (r.ok) { ok++; sum += r.value.a; }
      }
      return ok + ":" + sum;
    }
    // The function changes after 1, 3, 40, ... steps, so the fast loop can run again after many failures.
    let seen = null, limit = 9;
    function changing(steps) {
      let changes = 0;
      for (let i = 0; i < 2600; i++) {
        const f = checks[steps[i >> 2]];
        const r = f(items[i], "abc");
        if (r === seen) changes += 1; else if (r !== limit) changes += i;
        if (r < limit) changes += 2;
        seen = r;
      }
      return changes + ":" + JSON.stringify(seen);
    }
    // Objects with a second shape in some steps or in all steps.
    let kept = null;
    function shapes(from, to) {
      let n = 0;
      for (let i = from; i < to; i++) { const o = { v: items[i].a, w: i }; n += o.v; if (o !== kept) kept = o; }
      return n + ":" + kept.v + ":" + kept.w;
    }
    function text(list) {
      let n = 0;
      for (let i = 0; i < list.length; i++) n += (list[i] + "ab").length;
      return n;
    }
    // The same loop runs again and again inside another loop, and some of the runs have no steps.
    function nested() {
      let s = 0;
      for (let k = 0; k < 40; k++) {
        const f = checks[k % 5], n = (k * 37) % 90;
        for (let i = 0; i < n; i++) { const r = f(items[i], "k"); if (r === seen) s += i; if (r < limit) s++; seen = r; }
      }
      return s + ":" + JSON.stringify(seen);
    }
    function pattern(kind, i) {
      switch (kind) {
        case 0: return 1;
        case 1: return 0;
        case 2: return i < 40 ? 0 : 1;
        case 3: return i < 300 ? 0 : 4;
        case 4: return i < 300 ? 1 : 0;
        case 5: return i % 5;
        case 6: return i & 64 ? 1 : 0;
        case 7: return i < 600 ? 3 : 1;
        case 8: return i % 100 === 99 ? 0 : 1;
        default: return i % 100 === 99 ? 1 : 3;
      }
    }
    for (let round = 0; round < 3; round++) {
      out.push(unknown());
      for (let kind = 0; kind < 10; kind++) {
        const steps = [];
        for (let i = 0; i < 650; i++) steps.push(pattern(kind, i));
        out.push(changing(steps));
      }
      const mixed = [];
      for (let i = 0; i < 2000; i++) mixed.push(i < 900 ? "\u00e9" + i : i % 300 === 0 ? i : "x" + i);
      out.push(shapes(0, 3000), shapes(0, 6), shapes(6, 7), shapes(5, 9), text(mixed), text(["a"]), text([]), nested());
    }
    """#

private let failingLoopsExpected = #"""
    2445:1099992
    3375655:551
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    3375646:551
    3203629:15
    3377694:{"ok":true,"value":{"a":551,"b":12}}
    3335636:15
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    3378700:551
    3375655:551
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    1500228:951:2999
    15:5:5
    6:6:6
    26:8:8
    12886
    3
    0
    361:3
    2445:1099992
    3375655:551
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    3375646:551
    3203629:15
    3377694:{"ok":true,"value":{"a":551,"b":12}}
    3335636:15
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    3378700:551
    3375655:551
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    1500228:951:2999
    15:5:5
    6:6:6
    26:8:8
    12886
    3
    0
    361:3
    2445:1099992
    3375655:551
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    3375646:551
    3203629:15
    3377694:{"ok":true,"value":{"a":551,"b":12}}
    3335636:15
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    3378700:551
    3375655:551
    3378700:{"ok":true,"value":{"a":551,"b":12}}
    1500228:951:2999
    15:5:5
    6:6:6
    26:8:8
    12886
    3
    0
    361:3
    """#

/// Where the variables of the program are: in the global object, or captured from a function.
enum AllocatingLoopForm: String, CaseIterable, Sendable {
    case script, wrapper, module

    /// `loops` writes its results to the array `out`.
    fileprivate func source(_ loops: String) -> String {
        switch self {
        case .script: loops + "\nout.join('\\n');"
        case .wrapper: "(function () {\n" + loops + "\nreturn out.join('\\n');\n})();"
        case .module: loops + "\nglobalThis.result = out.join('\\n');\nexport {};"
        }
    }
}

@Suite("Allocating Loops")
struct AllocatingLoopTests {
    private static let nurseries = [(2 * 1024 * 1024, false), (4096, false), (32_768, true)]

    @Test("loops of scripts and function wrappers match Node.js",
          arguments: [AllocatingLoopForm.script, .wrapper], ["interpreter", "mapped image", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(form: AllocatingLoopForm, mode: String) throws {
        try expect(allocatingLoopsExpected, from: JSCompiler.compile(form.source(allocatingLoops), moduleName: "loops.js"), mode: mode)
    }

    private func expect(_ expected: String, from bytecode: BytecodeModule, mode: String) throws {
        let linked = mode == "linked AOT with UBSan"
        let aotLib = linked || mode == "AOT with UBSan"
            ? try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(linked: linked), ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in Self.nurseries {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "loops.js")
                : try vm.loadModule(bytecode, sourceURL: "loops.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("loops that fail in many steps match Node.js",
          arguments: [AllocatingLoopForm.script, .wrapper], ["interpreter", "mapped image", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func failingSteps(form: AllocatingLoopForm, mode: String) throws {
        let bytecode = try JSCompiler.compile(form.source(failingLoops), moduleName: "loops.js")
        try expect(failingLoopsExpected, from: bytecode, mode: mode)
        let code = try AOTEmitter.emitCModule(bytecode)
        #expect(code.components(separatedBy: "Fast hoisted allocating loop").count == 6)
        // Each loop waits after a failed try.
        #expect(code.components(separatedBy: "= 0u, _fl_last_").count == 6)
    }

    @Test("loops of ES modules match Node.js", arguments: ["interpreter", "JIT", "AOT with UBSan"])
    func modules(mode: String) throws {
        let aot = mode == "AOT with UBSan"
        for (nurseryBytes, gcStress) in aot ? [(32_768, true)] : Self.nurseries {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loader = JSModuleLoader(options: JSModuleLoaderOptions(aot: aot, aotUBSan: aot))
            try vm.evaluateModule(AllocatingLoopForm.module.source(allocatingLoops), virtualPath: "/loops/main.mjs", loader: loader)
            let difference = textDifference(vm.readString(try vm.evaluate("result")), allocatingLoopsExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("AOT code has the second version of the same loops in scripts and in function wrappers", arguments: [
        "last = { a: i, b: 1 };",
        "const o = {}; if (o !== last) s++; last = o;",
        "const a = [i & 1, 1, 2, 3]; if (a !== last) s += a[0] + a[3]; last = a;",
        "const f = () => i & 1; if (f !== last) s += f(); last = f;",
        "s += (texts[i & 3] + texts[(i + 1) & 3]).length;",
        "count = count + i;",
        "last = [i, s, 1]; count = number;",
        "last = { a: first(last), b: i };",
    ])
    func loopForms(body: String) throws {
        let source = """
            let last = { a: 1 }, count = 0;
            const texts = ["ab", "cd", "ef", "gh"], number = 5, first = (o) => o.a;
            function f() { let s = 0; for (let i = 0; i < 100; i++) { \(body) } return s; }
            f();
            """
        for text in [source, "(function () {\n\(source)\n})();"] {
            let code = try AOTEmitter.emitCModule(JSCompiler.compile(text, moduleName: "loops.js"))
            #expect(code.contains("Fast hoisted allocating loop"), "\(text)")
        }
    }

    @Test("a loop does not hold a variable that a function in the loop reads")
    func calledFunctions() throws {
        let source = """
            let count = 0;
            const read = () => count;
            function f() { let s = 0; for (let i = 0; i < 100; i++) { count = i; s += read(); } return s; }
            f();
            """
        for text in [source, "(function () {\n\(source)\n})();"] {
            let code = try AOTEmitter.emitCModule(JSCompiler.compile(text, moduleName: "loops.js"))
            #expect(!code.contains("Fast hoisted allocating loop"), "\(text)")
        }
    }
}
