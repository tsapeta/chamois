import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Counted loops, which AOT code can run without the general code of each instruction (LLP 0004, Counted Loops). Each
// program makes the list `out`. The loops of `loops` are random. The expected string comes from Node.js.
private let countedLoops = #"""
    function repeat(n, f) { var a = []; for (var i = 0; i < n; i++) a.push(f(i)); return a; }
    var U8 = new Uint8Array(repeat(64, function (i) { return i * 7 & 255; }));
    let F64 = new Float64Array(repeat(64, function (i) { return i * 0.5 - 3; }));
    var I32 = new Int32Array(repeat(64, function (i) { return i * 1000003 | 0; }));
    let DA = repeat(64, function (i) { return i + 0.25; });
    var IA = repeat(64, function (i) { return i * 3 - 20; });
    let SA = repeat(64, function (i) { return "s" + (i & 7); });
    var OA = repeat(64, function (i) { return { x: i, y: i * 2, z: i & 3 }; });
    let OB = repeat(64, function (i) { return i & 1 ? { x: i, y: 1.5, z: 2 } : { w: 1, x: i, y: 2, z: 3 }; });
    const BIG = repeat(64, function (i) { return { x: 30000 + i, y: 31000 + i, z: 32000 }; });
    const SHORT_OBJECTS = [{ x: 1, y: 2, z: 3 }, { x: 4, y: 5, z: 6 }]; SHORT_OBJECTS.length = 100;
    const SHORT_NUMBERS = [1.5, 2.5]; SHORT_NUMBERS.length = 100;
    const HOLES = [1.5, , 2.5, 3.5];
    let G = 0; var H = null; var S = ""; const K = 3; var LIM = 40; const MSK = 7; let LIM2 = 0;
    function l0a() { return 1; }
    const l0b = () => K;
    function l1a(a) { return a + 1; }
    var l1b = function (a) { return a * 0.5; };
    const l1c = (a) => a & 15;
    function l1d(a) { return a + K; }
    function l2a(a, b) { return a + b; }
    let l2b = (a, b) => a * b - 1;
    function l3a(a, b, c) { return a + b + c; }
    function dot(o) { return o.x * o.y + o.z; }
    const sumxy = (o) => o.x + o.y;
    var px = function (o) { return o.x; };
    function mul5(o) { return o.x * o.y * o.z * o.x * o.y; }
    const OBJ = { inc: function (a) { return a + 1; }, add: function (a, b) { return a + b; }, n: 0, k: 5 };
    function fibr(n) { return n < 2 ? n : fibr(n - 1) + fibr(n - 2); }
    function sumr(n, k) { if (n < 1) return k; return sumr(n - 1, k + n); }

    const show = (v) => v.map(function (e) {
      if (typeof e === "function") return "function";
      if (e === null || e === undefined) return "" + e;
      if (typeof e === "object") return e.length > 20 ? "array" + e.length : JSON.stringify(e);
      if (typeof e === "string" && e.length > 24) return e.length + ":" + e.slice(0, 8) + e.slice(-8);
      return typeof e === "number" ? (Object.is(e, -0) ? "-0" : "" + e) : typeof e + ":" + e; }).join();
    const out = [];
    function call(f, ...args) { try { const r = f(...args); return Array.isArray(r) ? show(r) : show([r]); } catch (e) { return e.name; } }
    function check(name, f, ...lists) { out.push(name + " " + lists.map((args) => { let r; for (let t = 0; t < 4; t++) r = call(f, ...args); return r; }).join(" ")); }

    // Variables that a loop writes and later code reads.
    check("a1", () => { var s = 0, x = -1; for (var i = 0; i < U8.length; i++) { x = U8[i]; s += x; } return [s, x]; }, []);
    check("a2", () => { var s = 0, x = -1; for (var i = 0; i < DA.length; i++) { x = DA[i]; s += x; } return [s, x]; }, []);
    check("a3", () => { var s = 0, x = -1; for (var i = 0; i < U8.length; i++) { x = U8; s += x[i]; } return [s, x === U8]; }, []);
    check("a4", () => { var s = 0, x = -1; for (var i = 0; i < OA.length; i++) { x = dot(OA[i]); s += x; } return [s, x]; }, []);
    check("a5", () => { var s = 0, x = -1; for (var i = 0; i < 100; i++) { x = l1a; s += x(i); } return [s, x === l1a]; }, []);
    check("a6", () => { var s = 0, x = -1; for (var i = 0; i < 100; i++) { x = OA[i & 7]; s += x.x; } return [s, x.x]; }, []);
    check("a7", () => { var s = 0, x = -1; for (var i = 0; i < 100; i++) { x = OA[i & 7].x; s += x; } return [s, x]; }, []);
    check("a8", () => { var s = 0, x = -1; for (var i = 0; i < 100; i++) { x = i & 7; s += OA[x].x; } return [s, x]; }, []);
    check("a9", () => { var s = 0, x = -1; for (var i = 0; i < 100; i++) { x = i; s = s + l1a(i); } return [s, x]; }, []);
    check("a10", () => { var s = 0, n = -1; for (var i = 0; i < (n = U8.length); i++) { s += U8[i]; } return [s, n]; }, []);
    check("a11", () => { var s = 0, n = -1; for (var i = 0; i < (n = 60); i++) { s += U8[i]; } return [s, n]; }, []);
    check("a12", () => { var s = 0, c = 5; for (var i = 0; (c = i < 60); i++) { s += U8[i]; } return [s, c]; }, []);
    check("a13", () => { var s = 0, o = 5; for (var i = 0; i < OA.length; i++) { o = OA[i]; s += dot(o); } return [s, o.x]; }, []);
    check("a14", () => { var s = 0, p = 5; for (var i = 0; i < 60; i++) { p = i++; s += U8[p]; } return [s, p]; }, []);
    check("a15", () => { var s = 0, p = 5; for (var i = 0; i < 60; p = i++) { s += U8[i]; } return [s, p]; }, []);
    check("a16", () => { var s = 0, p = 5; for (var i = 0; i < 60; p = i++) { s += OA[i].x; } return [s, p]; }, []);
    check("a17", () => { var s = 0, p = 5; for (var i = 0; i < OA.length; p = i++) { s += dot(OA[i]); } return [s, p]; }, []);
    check("a18", () => { var s = 0, i = 0; for (; i < OA.length; i++) { s += sumxy(OA[i]); } return [s, i]; }, []);

    // Loops without a step, -0, fractions, and numbers near and above 2^53.
    check("b1", (n) => { var s = 0, x = -1; for (var i = 0; i < n; i++) { x = i & 7; s += x; } return [s, x]; }, [0], [9], [0.5], [-1], ["9"], [NaN]);
    check("b2", (n) => { var s = 0, x = -1; for (var i = 0; i < n; i++) { s = l1a(s); x = i; } return [s, x]; }, [0], [9], [2.5]);
    check("b3", (n) => { var s = 0; for (var i = 0; i < n; i++) { s += i; } return s; }, [1000], [3000000]);
    check("b4", (n) => { var s = 1; for (var i = 0; i < n; i++) { s = s + s + 1; } return s; }, [30], [60], [80]);
    check("b5", (n) => { var s = 1; for (var i = 0; i < n; i++) { s = l1a(s + s); } return s; }, [30], [80]);
    check("b6", (n) => { var s = 1, t = 1; for (var i = 0; i < n; i++) { t = t + s; s = s + t; } return s; }, [20], [60]);
    check("b7", (s) => { for (var i = 0; i < 0; i++) { s = s + 1; } return s; }, [-0], [0]);
    check("b8", (s) => { for (var i = 0; i < U8.length - 64; i++) { s += U8[i]; } return s; }, [-0], [0]);
    check("b9", (s) => { for (var i = 64; i < U8.length; i++) { s += U8[i]; } return s; }, [-0], [0]);
    check("b10", (s) => { for (var i = 0; i < U8.length; i++) { s += U8[i]; } return s; }, [0], [0.1], [-0], [9007199254740001], [-9007199254740993], [Infinity], ["q"], [null]);
    check("b11", (s) => { for (var i = 0; i < OA.length; i++) { s += sumxy(OA[i]); } return s; }, [0], [0.1], [9007199254740001], [undefined]);
    check("b12", () => { var s = 0; for (var i = 0; i < BIG.length; i++) { s += mul5(BIG[i]); } return s; }, []);
    check("b13", (i, n) => { var s = 0; for (; i < n; i++) { s += U8[i]; } return [s, i]; }, [0, 64], [1.5, 9], [-2, 9], [60, 70], [0, 10.5], [-0, 3]);
    check("b14", (h, n) => { for (var i = 0; i < n; i++) { h = (h ^ (i & 255)) + ((i & 7) + 1); } return h; }, [216613626, 5000], [2147483640, 100], [1e10, 10], [0.5, 10], [-0, 1]);
    check("b15", (s, k, n) => { for (var i = 0; i < n; i++) { s = s + k; } return s; }, [0, 2147483647, 9], [0, -0, 3], [-0, -0, 3], [1, 0.1, 9], ["", 1, 3]);
    check("b16", (n) => { var s = 0; for (var i = 0; i <= n; i++) { s = s * 2 - i; } return s; }, [5], [70]);
    check("b17", (n) => { var s = 0; for (var i = 0; i < n; i++) { s = s - i | 0; s = s << 1 ^ i; } return s; }, [5], [70]);

    // Properties and arrays.
    check("c1", () => { var s = 0; for (var i = 0; i < BIG.length; i++) { s += BIG[i].x + BIG[i].y; } return s; }, []);
    check("c2", () => { var s = 0; for (var i = 0; i < 64; i++) { var r = OB[i]; s += r.x + r.y; } return s; }, []);
    check("c3", () => { var s = 0; for (var i = 0; i < 64; i++) { var v = OA[i].x; s += v; s += v; } return s; }, []);
    check("c4", (s) => { for (var i = 0; i < 64; i++) { s = s + OA[i].x + OA[i].y; } return s; }, [0], ["q"], [0.3]);
    check("c5", (n) => { var s = 0; for (var i = 0; i < n; i++) { s += SHORT_OBJECTS[i].x; } return s; }, [2], [3], [100]);
    check("c6", (n) => { var s = 0; for (var i = 0; i < n; i++) { s += px(SHORT_OBJECTS[i]); } return s; }, [2], [3], [100]);
    check("c7", (n) => { var s = 0; for (var i = 0; i < n; i++) { s += SHORT_NUMBERS[i]; } return s; }, [2], [3], [100]);
    check("c8", (a) => { var s = 0; for (var i = 0; i < a.length; i++) { s += a[i]; } return s; }, [HOLES], [DA], [IA], [U8], [F64], [I32], ["1234"], [[]], [{ length: 2, 0: 5, 1: 6 }], [null]);
    check("c9", (a, n) => { var s = 0; for (var i = 0; i < n; i++) { s += a[i & 3].x; } return s; }, [OA, 9], [OB, 9], [SHORT_OBJECTS, 2], [SHORT_OBJECTS, 9], [[1, 2, 3, 4], 5]);

    // Limits, operands, and functions in variables.
    check("d1", (a) => { var t = a + 990; var s = 0; for (var i = 0; i < LIM; i++) { s += U8[i]; } return [s, t]; }, [5]);
    check("d2", () => { var s = 0; for (var i = 0; i < LIM; i++) { s += K; } return s; }, []);
    check("d3", () => { var s = 0; for (var i = 0; i < K; i++) { s += LIM; s = l2a(s, K); } return s; }, []);
    check("d4", () => { var s = 0; for (var i = 0; i < LIM; i++) { s += OBJ.inc(i); } return s; }, []);
    check("d5", () => { var s = 0; for (var i = 0; i < LIM; i++) { s = OBJ.add(s, i & MSK); } return s; }, []);
    check("d6", (f) => { var s = 0; for (var i = 0; i < LIM; i++) { s += f(OA[i]); } return s; }, [dot], [sumxy], [px], [(o) => o.z], [Math.sqrt], [null]);
    check("d7", (f) => { var s = 0; for (var i = 0; i < LIM; i++) { s = f(s, i); } return s; }, [l2a], [l2b], [(a, b) => a + "" + b], [Math.max], [5]);

    // Variables that have no value yet.
    function late1(n) { var s = 0; for (var i = 0; i < n; i++) s += LATE; return s; }
    function late2(s) { for (var i = 0; i < LATE; i++) s += i; return s; }
    function late3(n) { var s = 0; for (var i = 0; i < n; i++) s += LATE_ARRAY[i]; return s; }
    function late4(n) { var s = 0; for (var i = 0; i < n; i++) s += lateFunction(i); return s; }
    function late5(n) { var s = 0; for (var i = 0; i < n; i++) s += px(LATE_OBJECTS[i]); return s; }
    const late = () => [late1, late2, late3, late4, late5].forEach((f, i) => check("e" + i, f, [0], [2]));
    late();
    let LATE = 2; const LATE_ARRAY = [4.5, 5.5]; const lateFunction = (a) => a + 1; let LATE_OBJECTS = [{ x: 1 }, { x: 2 }];
    late();
    LATE = 2.5; LATE_OBJECTS = [{ x: "a" }, { x: "b" }];
    late();

    // Functions with captured variables of their own, and variables that other functions change.
    const make = (array, limit, f, k) => () => { var s = 0; for (var i = 0; i < limit; i++) { s += f(array[i]); } for (var j = 0; j < limit; j++) { s += k; } return s; };
    const makers = [make(OA, 9, dot, 1), make(OB, 33, px, 0.5), make(BIG, 64, sumxy, 2), make(OA, 3, px, "t"), make(SHORT_OBJECTS, 3, px, 1)];
    makers.forEach((f, i) => check("f" + i, f, []));
    function counter() {
      let c = 1, limit = 5, f = (a) => a + 1; const items = [1.5, 2.5, 3.5, 4.5, 5.5, 6.5];
      return {
        sum() { var s = 0; for (var i = 0; i < limit; i++) { s += c; } for (var j = 0; j < limit; j++) { s += items[j]; } for (var k = 0; k < limit; k++) { s = f(s); } return s; },
        next() { c++; limit = c & 7; f = c & 1 ? (a) => a * 2 : (a) => a - 1; return c; } };
    }
    const c1 = counter(), c2 = counter(); c2.next(); c2.next();
    check("g1", () => { const r = []; for (let k = 0; k < 6; k++) { r.push(c1.sum(), c2.sum(), c1.next()); } return r; }, [], []);
    check("g2", (n) => {
      let k = 3, m = n, a = DA; const change = () => { k++; m--; a = a === DA ? U8 : DA; };
      const r = []; for (let t = 0; t < 4; t++) { let s = 0; for (let i = 0; i < m; i++) { s += k; } for (let i = 0; i < m; i++) { s += a[i]; } r.push(s); change(); } return r; }, [9], [2]);

    // Random loops. The arrays and the limit get other values between the phases.
    const loops = [
    (m) => { var s = 1.5, x = m; for (var i = 0; i < m; i++) { LIM2 = i; s += LIM2; } return [s, i]; },
    (m) => { var s = 0, x = -1; for (let i = 0; i < U8.length; i++) { s += (x = U8[i]); } return [s, G, H, S]; },
    (m) => { var s = 1.5, x = null; for (var i = 0; i < m; i++) { x = OBJ; s += x.add(i, K); x = i; } return [s, G, H, S]; },
    (m) => { var s = LIM, x = null, n = 30.5; for (let i = 0; i < 8; i++) { s = s + DA[i]; } return [s, G]; },
    (m) => { var s = 0, x = null, n = 30.5; for (var i = 0; i < OB.length; i++) { s += sumxy(OB[i]); } return [s, i, G]; },
    (m) => { var s = 0, x = m, n = "30"; for (var i = 0; i < U8.length; i++) { x = U8[i]; s += x; } return [s, i, G, H, S]; },
    (m) => { var s = LIM, x = null; for (var i = 0; i <= 8; i++) { x = SA[i]; s += x; } return [s, x, G]; },
    (m) => { var s = "q", x = null; for (var i = 0; i < 8; x = i++) { s ^= i; x = s; } return [s, i, G, H, S]; },
    (m) => { var s = -1, x = -1; for (let i = 0; i < LIM; x = i++) { s += i; } return [s, G, H, S]; },
    (m) => { var s = -1, x = m; for (let i = 0; i < m; x = i++) { s += OB[i & 7].z; } return [s, G]; },
    (m) => { var s = 9007199254740000, x = m, n = 40; for (var i = 0; i < n; i++) { s += l1c(s); } return [s, G, H, S]; },
    (m) => { var s = "q", x = -1; for (var i = 0; i <= 8; i++) { x = OBJ.add(i, i); s = x; } return [s, x]; },
    (m) => { var s = 0, x = -1; for (let i = 0; i < 64; i++) { s = l0b() | 0; } return [s, x]; },
    (m) => { var s = 0, x = m; for (let i = 0; i < F64.length; i++) { s = s + F64[i]; } return [s]; },
    (m) => { var s = 1.5, x = -1; for (let i = 0; i < m; i++) { x = OBJ.inc(s); s = s + x; } return [s, x]; },
    (m) => { var s = -1, x = -1; for (var i = 0; i < m; x = i++) { s = s + OB[i & 63].z + OB[i & 63].y; } return [s]; },
    (m) => { var s = "q", x = null; for (let i = 0; i < 8; i++) { x = l1b(s); s = s + x; } return [s, G, H, S]; },
    (m) => { var s = 0, x = m; for (let i = 0; i <= m; i++) { s = s * 2 + i | 0; } return [s, x, G]; },
    (m) => { var s = 0, x = m; for (var i = 0; i < m; i += 1) { x = l3a(s, K, 2.5); s = s + x; } return [s, i, G]; },
    (m) => { var s = 1.5, x = null; for (let i = 0; i < LIM; i++) { s += l3a(i, i & 3, K); } return [s, x]; },
    (m) => { var s = 0, x = -1; for (let i = 0; i < 40; i++) { s += fibr(i & 7); } return [s, x, G, H, S]; },
    (m) => { var s = 1.5, x = null; for (let i = 0; i < I32.length; i++) { x = I32[i]; s += x; } return [s, x, G, H, S]; },
    (m) => { var s = 0, x = null, n = m; for (var i = 0; i < OA.length; i++) { x = OA[i]; s += px(x); } return [s, x]; },
    (m) => { var s = 1.5, x = null; for (let i = 0; i < 64; i++) { x = dot; s += x(OB[i]); } return [s, x]; },
    (m) => { var s = 9007199254740000, x = -1; for (let i = 0; i < 40; i++) { x = OBJ.add(i, K); s += x; } return [s, x]; },
    (m) => { var s = LIM, x = null; for (var i = 0; i < 8; i++) { x = l1b; s += x(s); } return [s, x, i, G, H, S]; },
    (m) => { var s = -1, x = m; for (var i = 0; i < IA.length; i++) { s += IA[i]; } return [s]; },
    (m) => { var s = 0, x = m; for (let i = 0; i < OB.length; i++) { s += px(OB[i]); } return [s, x]; },
    (m) => { var s = 0, x = null; for (var i = 0; i < 64; i++) { s += OBJ.inc(s); } return [s, x, G]; },
    (m) => { var s = LIM, x = m; for (let i = 0; i < 8; i++) { s = OBJ.inc(s); x = i; } return [s, x, G]; },
    (m) => { var s = LIM, x = -1; for (let i = 0; i < (x = 8); i++) { x = px(OA[i]); s += x; } return [s, x, G, H, S]; },
    (m) => { var s = 9007199254740000, x = -1; for (var i = 0; (x = i < LIM); x = i++) { G = i; x = G; s = s + l1d(x); } return [s, x, G, H, S]; },
    (m) => { var s = "q", x = null; for (let i = 0; i < 8; i++) { s += fibr(K); } return [s]; },
    (m) => { var s = 0, x = m, n = "30"; for (var i = 0; i < n; i++) { x = l1d(s); s = s + x; } return [s]; },
    (m) => { var s = 0, x = null; for (var i = 0; i < m; i += 1) { x = IA[i & 7]; G += x; } return [s, i, G, H, S]; },
    (m) => { var s = -1, x = null, n = 30.5; for (let i = 0; i < n; x = i++) { x = OA[i]; s += x.y; } return [s, x, G, H, S]; },
    (m) => { var s = 9007199254740000, x = -1; for (var i = 0; i < (x = F64.length); ++i) { x = F64[i]; s = s + x; } return [s, x]; },
    (m) => { var s = 1.5, x = null; for (var i = 0; i < 64; i++) { s += F64[i & 7]; } return [s, x, G, H, S]; },
    (m) => { var s = LIM, x = m; for (var i = 0; i < 8; i++) { s += U8[i & 7]; } return [s, x, G, H, S]; },
    (m) => { var s = -1, x = null; for (let i = 0; i < IA.length; i++) { x = IA[i]; s = s + x; } return [s]; },
    (m) => { var s = 0, x = -1; for (let i = 0; i <= OA.length; x = i++) { x = OA[i]; s += dot(x); } return [s, x, G]; },
    (m) => { var s = "q", x = m; for (var i = 0; i < 8; i++) { x = OBJ; s += x.inc(s); } return [s, x, i]; },
    (m) => { var s = 1.5, x = null; for (let i = 0; i < (x = 64); i++) { s += fibr(K); } return [s, x]; },
    (m) => { var s = -1, x = null, n = "30"; for (var i = 0; (x = i < n); i++) { s += OB[i].z + OB[i].z; } return [s, G]; },
    (m) => { var s = 0, x = -1; for (let i = 0; (x = i < 40); i++) { x = l1c(s); s = x | 0; x = i & 3; } return [s, x]; },
    (m) => { var s = 1.5, x = m; for (var i = 0; i < (x = 40); i += 1) { x = OA[i & 7]; s += x.x + x.z; } return [s, x, i]; },
    (m) => { var s = 1.5, x = null; for (let i = 0; i < m; i += 1) { s += fibr(K); } return [s, x, G, H, S]; },
    (m) => { var s = 0, x = -1; for (let i = 0; (x = i < 40); i++) { s ^= i; x = s; } return [s, x, G, H, S]; },
    (m) => { var s = 0, x = m, n = 40; for (var i = 0; i < OB.length; ++i) { x = OB[i]; s += dot(x); } return [s, x, G, H, S]; },
    (m) => { var s = LIM, x = -1, n = 40; for (var i = 0; i < 8; i++) { s += dot(OA[i]); } return [s, G]; },
    (m) => { var s = 0, x = -1; for (var i = 0; i < OB.length; ++i) { x = OB[i]; s += sumxy(x); } return [s, x, i]; },
    (m) => { var s = 1.5, x = m; for (let i = 0; i < SA.length; i++) { s = s + SA[i]; } return [s, x, G]; },
    (m) => { var s = "q", x = -1; for (var i = 0; i < 8; i++) { s += fibr(K); } return [s, G, H, S]; },
    (m) => { var s = LIM, x = m; for (let i = 0; i < (x = 8); x = i++) { LIM2 = i; s += LIM2; } return [s, x]; },
    (m) => { var s = 1.5, x = m; for (var i = 0; i < m; i++) { x = i; s += x * 2; } return [s, i]; },
    (m) => { var s = 0, x = -1; for (let i = 0; i < (x = 64); x = i++) { x = i & 7; s += x; } return [s, G]; },
    (m) => { var s = -1, x = -1; for (let i = 0; i < LIM; i++) { s += fibr(i & 7); } return [s]; },
    (m) => { var s = 0, x = null, n = 40; for (var i = 0; i < F64.length; i++) { x = F64[i]; s += x; } return [s, x]; },
    (m) => { var s = 0, x = m; for (var i = 0; (x = i < m); i++) { x = OB[i]; x = x.z; s += x; } return [s, i, G]; },
    (m) => { var s = 0, x = null; for (let i = 0; i < I32.length; i++) { x = I32[i]; s = s + x; } return [s, x, G]; },
    ];
    const loop = (phase, m) => loops.forEach((f, i) => { let r; for (let t = 0; t < 3; t++) { G = 0; H = null; S = ""; r = call(f, m); } out.push(phase + i + " " + r); });
    loop("p", 40);
    DA = repeat(64, function (i) { return i + 0.75; }); U8 = new Uint8Array(repeat(64, function (i) { return i; })); OA = OB; loop("q", 33);
    IA = repeat(64, function (i) { return i % 5 ? i : "z"; }); OA = repeat(64, function (i) { return i == 50 ? { x: "k", y: 1, z: 2 } : { x: i, y: 1, z: 2 }; }); LIM = 20.5; loop("r", 64);
    DA = "a string that has more than sixty-four characters, for reads of characters"; OB = repeat(30, function (i) { return { x: i, get y() { return G++; }, z: 1 }; }); LIM = "12"; loop("s", "17");
    """#

private let countedLoopsExpected = #"""
    a1 7200,185
    a2 2032,63.25
    a3 7200,boolean:true
    a4 170784,7941
    a5 5050,boolean:true
    a6 342,3
    a7 342,3
    a8 342,3
    a9 5050,99
    a10 7200,64
    a11 6502,60
    a12 6502,boolean:false
    a13 170784,63
    a14 3274,58
    a15 6502,59
    a16 1770,59
    a17 170784,63
    a18 6048,64
    b1 0,-1 28,0 0,0 0,-1 28,0 0,-1
    b2 0,-1 9,8 3,2
    b3 499500 4499998500000
    b4 2147483647 2305843009213694000 2.4178516392292583e+24
    b5 2147483647 2.4178516392292583e+24
    b6 267914296 1.402836665349892e+25
    b7 -0 0
    b8 -0 0
    b9 -0 0
    b10 7200 7200.1 7200 9007199254747224 -9007199254733792 Infinity 161:q071421271178185 7200
    b11 6048 6048.1 9007199254746068 NaN
    b12 1.77864998914911e+24
    b13 7200,64 NaN,9.5 NaN,9 NaN,70 385,11 21,3
    b14 216623386 -2147483556 1410065418 10 1
    b15 19327352823 0 -0 1.9000000000000008 string:111
    b16 -57 -2.3611832414348223e+21
    b17 -50 -228569193
    c1 3908032
    c2 2128
    c3 4032
    c4 6048 256:q001224312463126 6048.3
    c5 5 TypeError TypeError
    c6 5 TypeError TypeError
    c7 4 NaN NaN
    c8 NaN 2032 4768 7200 816 2016006048 string:01234 0 11 TypeError
    c9 12 12 5 TypeError NaN
    d1 4692,995
    d2 120
    d3 129
    d4 820
    d5 140
    d6 41140 2340 780 60 NaN TypeError
    d7 780 -5.544719220036937e+46 71:0012345636373839 39 TypeError
    e0 0 ReferenceError
    e1 ReferenceError ReferenceError
    e2 0 ReferenceError
    e3 0 ReferenceError
    e4 0 ReferenceError
    e0 0 4
    e1 1 3
    e2 0 10
    e3 0 3
    e4 0 3
    e0 0 5
    e1 3 5
    e2 0 10
    e3 0 3
    e4 0 string:0ab
    f0 429
    f1 544.5
    f2 3908160
    f3 string:3ttt
    f4 TypeError
    g1 516,132,20,88,132,21,3920,132,22,150,132,23,NaN,132,24,0,132,25 1092,132,44,184,132,45,7760,132,46,294,132,47,NaN,132,48,0,132,49
    g2 65.25,228,57.75,141 7.5,4,0,0
    p0 781.5,40
    p1 7200,0,null,string:
    p2 901.5,0,null,string:
    p3 70,0
    p4 2128,64,0
    p5 7200,64,0,null,string:
    p6 string:40s0s1s2s3s4s5s6s7s0,string:s0,0
    p7 0,8,0,null,string:
    p8 779,0,null,string:
    p9 99,0
    p10 9007199254740000,0,null,string:
    p11 16,16
    p12 3,-1
    p13 816
    p14 2748779069439,1374389534720
    p15 169
    p16 25:qNaNNaNNaNNaNNaN,0,null,string:
    p17 -42,40,0
    p18 6047313952762.5,40,0
    p19 961.5,null
    p20 165,-1,0,null,string:
    p21 2016006049.5,63000189,0,null,string:
    p22 2016,{"x":63,"y":126,"z":3}
    p23 3681.5,function
    p24 9007199254740900,42
    p25 1025.15625,function,8,0,null,string:
    p26 4767
    p27 2016,40
    p28 18446744073709552000,null,0
    p29 48,7,0
    p30 68,8,0,null,string:
    p31 9007199254740900,boolean:false,39,null,string:
    p32 string:q22222222
    p33 3221225469
    p34 0,40,-380,null,string:
    p35 929,30,0,null,string:
    p36 9007199254740800,64
    p37 -78.5,null,0,null,string:
    p38 236,40,0,null,string:
    p39 4767
    p40 TypeError
    p41 511:qq1qq11q11111111,{"n":0,"k":5},8
    p42 129.5,64
    p43 149,0
    p44 0,boolean:false
    p45 201.5,40,40
    p46 81.5,null,0,null,string:
    p47 0,boolean:false,0,null,string:
    p48 3680,{"x":63,"y":1.5,"z":2},0,null,string:
    p49 332,0
    p50 2128,{"x":63,"y":1.5,"z":2},64
    p51 131:1.5s0s1ss4s5s6s7,40,0
    p52 string:q22222222,0,null,string:
    p53 68,8
    p54 1561.5,40
    p55 224,0
    p56 164
    p57 816,28.5
    p58 100,40,0
    p59 2016006048,63000189,0
    q0 529.5,33
    q1 2016,0,null,string:
    q2 628.5,0,null,string:
    q3 74,0
    q4 2128,64,0
    q5 2016,64,0,null,string:
    q6 string:40s0s1s2s3s4s5s6s7s0,string:s0,0
    q7 0,8,0,null,string:
    q8 779,0,null,string:
    q9 82,0
    q10 9007199254740000,0,null,string:
    q11 16,16
    q12 3,-1
    q13 816
    q14 21474836479,10737418240
    q15 140
    q16 25:qNaNNaNNaNNaNNaN,0,null,string:
    q17 -35,33,0
    q18 47244640250.5,33,0
    q19 961.5,null
    q20 165,-1,0,null,string:
    q21 2016006049.5,63000189,0,null,string:
    q22 2016,{"x":63,"y":1.5,"z":2}
    q23 3681.5,function
    q24 9007199254740900,42
    q25 1025.15625,function,8,0,null,string:
    q26 4767
    q27 2016,33
    q28 18446744073709552000,null,0
    q29 48,7,0
    q30 68,8,0,null,string:
    q31 9007199254740900,boolean:false,39,null,string:
    q32 string:q22222222
    q33 3221225469
    q34 0,33,-324,null,string:
    q35 53.5,30,0,null,string:
    q36 9007199254740800,64
    q37 -78.5,null,0,null,string:
    q38 68,33,0,null,string:
    q39 4767
    q40 TypeError
    q41 511:qq1qq11q11111111,{"n":0,"k":5},8
    q42 129.5,64
    q43 149,0
    q44 0,boolean:false
    q45 241.5,40,40
    q46 67.5,null,0,null,string:
    q47 0,boolean:false,0,null,string:
    q48 3680,{"x":63,"y":1.5,"z":2},0,null,string:
    q49 108,0
    q50 2128,{"x":63,"y":1.5,"z":2},64
    q51 131:1.5s0s1ss4s5s6s7,33,0
    q52 string:q22222222,0,null,string:
    q53 68,8
    q54 1057.5,33
    q55 224,0
    q56 164
    q57 816,28.5
    q58 83,33,0
    q59 2016006048,63000189,0
    r0 2017.5,64
    r1 2016,0,null,string:
    r2 2209.5,0,null,string:
    r3 54.5,0
    r4 2128,64,0
    r5 2016,64,0,null,string:
    r6 string:20.5s0s1s2s3s4s5s6s7s0,string:s0,0
    r7 0,8,0,null,string:
    r8 209,0,null,string:
    r9 159,0
    r10 9007199254740000,0,null,string:
    r11 16,16
    r12 3,-1
    r13 816
    r14 46116860184273880000,23058430092136940000
    r15 271
    r16 25:qNaNNaNNaNNaNNaN,0,null,string:
    r17 -66,64,0
    r18 101457092405402520000,64,0
    r19 304.5,null
    r20 165,-1,0,null,string:
    r21 2016006049.5,63000189,0,null,string:
    r22 31:1225k51560616263,{"x":63,"y":1,"z":2}
    r23 3681.5,function
    r24 9007199254740900,42
    r25 525.392578125,function,8,0,null,string:
    r26 109:-1z1234z9z616263
    r27 2016,64
    r28 18446744073709552000,null,0
    r29 28.5,7,0
    r30 48.5,8,0,null,string:
    r31 9007199254740273,boolean:false,20,null,string:
    r32 string:q22222222
    r33 3221225469
    r34 0,64,65:0z1234z6z1234z67,null,string:
    r35 30,30,0,null,string:
    r36 9007199254740800,64
    r37 -78.5,null,0,null,string:
    r38 48.5,64,0,null,string:
    r39 109:-1z1234z9z616263
    r40 TypeError
    r41 511:qq1qq11q11111111,{"n":0,"k":5},8
    r42 129.5,64
    r43 149,0
    r44 0,boolean:false
    r45 221.5,40,40
    r46 129.5,null,0,null,string:
    r47 0,boolean:false,0,null,string:
    r48 3680,{"x":63,"y":1.5,"z":2},0,null,string:
    r49 64.5,0
    r50 2128,{"x":63,"y":1.5,"z":2},64
    r51 131:1.5s0s1ss4s5s6s7,64,0
    r52 string:q22222222,0,null,string:
    r53 48.5,8
    r54 4033.5,64
    r55 224,0
    r56 72
    r57 816,28.5
    r58 160,64,0
    r59 2016006048,63000189,0
    s0 137.5,17
    s1 2016,0,null,string:
    s2 188.5,0,null,string:
    s3 string:12a string,0
    s4 870,30,30
    s5 2016,64,0,null,string:
    s6 string:12s0s1s2s3s4s5s6s7s0,string:s0,0
    s7 0,8,0,null,string:
    s8 65,0,null,string:
    s9 16,0
    s10 9007199254740000,0,null,string:
    s11 16,16
    s12 3,-1
    s13 816
    s14 327679,163840
    s15 152
    s16 25:qNaNNaNNaNNaNNaN,0,null,string:
    s17 262125,string:17,0
    s18 720890.5,17,0
    s19 121.5,null
    s20 165,-1,0,null,string:
    s21 2016006049.5,63000189,0,null,string:
    s22 31:1225k51560616263,{"x":63,"y":1,"z":2}
    s23 TypeError
    s24 9007199254740900,42
    s25 34:12663633aNNaNNaN,function,8,0,null,string:
    s26 109:-1z1234z9z616263
    s27 435,string:17
    s28 18446744073709552000,null,0
    s29 string:1211111111,7,0
    s30 string:1201234567,8,0,null,string:
    s31 9007199254740102,boolean:false,11,null,string:
    s32 string:q22222222
    s33 3221225469
    s34 0,17,string:0z1234z67z1234z67z,null,string:
    s35 30,30,0,null,string:
    s36 9007199254740800,64
    s37 -78.5,null,0,null,string:
    s38 string:1201234567,string:17,0,null,string:
    s39 109:-1z1234z9z616263
    s40 TypeError
    s41 511:qq1qq11q11111111,{"n":0,"k":5},8
    s42 129.5,64
    s43 59,0
    s44 0,boolean:false
    s45 221.5,40,40
    s46 35.5,null,0,null,string:
    s47 0,boolean:false,0,null,string:
    s48 8585,{"x":29,"y":30,"z":1},30,null,string:
    s49 string:1223456789,0
    s50 870,{"x":29,"y":30,"z":1},30
    s51 131:1.5s0s1ss4s5s6s7,string:17,0
    s52 string:q22222222,0,null,string:
    s53 string:1201234567,8
    s54 273.5,17
    s55 224,0
    s56 36
    s57 816,28.5
    s58 17,17,0
    s59 2016006048,63000189,0
    """#

/// Where the variables of the program are: in the global object, or captured from a function.
enum CountedLoopForm: String, CaseIterable, Sendable {
    case script, wrapper, module

    fileprivate var source: String {
        switch self {
        case .script: countedLoops + "\nout.join('\\n');"
        case .wrapper: "(function () {\n" + countedLoops + "\nreturn out.join('\\n');\n})();"
        case .module: countedLoops + "\nglobalThis.result = out.join('\\n');\nexport {};"
        }
    }
}

@Suite("Counted Loops")
struct CountedLoopTests {
    private static let nurseries = [(2 * 1024 * 1024, false), (4096, false), (32_768, true)]

    @Test("loops of scripts and function wrappers match Node.js",
          arguments: [CountedLoopForm.script, .wrapper], ["interpreter", "mapped image", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(form: CountedLoopForm, mode: String) throws {
        let bytecode = try JSCompiler.compile(form.source, moduleName: "loops.js")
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
            let difference = textDifference(vm.readString(try vm.run(loaded)), countedLoopsExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("loops of ES modules match Node.js", arguments: ["interpreter", "JIT", "AOT with UBSan"])
    func modules(mode: String) throws {
        let aot = mode == "AOT with UBSan"
        for (nurseryBytes, gcStress) in aot ? [(32_768, true)] : Self.nurseries {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loader = JSModuleLoader(options: JSModuleLoaderOptions(aot: aot, aotUBSan: aot))
            try vm.evaluateModule(CountedLoopForm.module.source, virtualPath: "/loops/main.mjs", loader: loader)
            let difference = textDifference(vm.readString(try vm.evaluate("result")), countedLoopsExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("AOT code finds the same loops in scripts and in function wrappers", arguments: [
        ("s += i & 1;", "unboxed numeric loop"),
        ("s += number;", "unboxed numeric loop"),
        ("s += bytes[i];", "vectorizable TypedArray/PackedDouble sum loop"),
        ("x = bytes[i]; s += x;", "vectorizable TypedArray/PackedDouble sum loop"),
        ("s += items[i & 7].x;", "hoisted object-array PIC loop"),
        ("s += sum(items[i]);", "hoisted array-element InlineLeaf loop"),
        ("s += next(i);", "hoisted call loop"),
        ("s += object.next(i);", "hoisted call loop"),
    ])
    func loopForms(body: String, comment: String) throws {
        for limit in ["100", "limit"] {
            for declaration in ["const", "let", "var"] {
                let source = """
                    \(declaration) bytes = new Uint8Array(100), items = [], number = 5, limit = 100;
                    \(declaration) object = { next(a) { return a + 1; } };
                    \(declaration) sum = (o) => o.x + o.y, next = (a) => a + 1;
                    function f() { let s = 0, x = 0; for (let i = 0; i < \(limit); i++) { \(body) } return s; }
                    function change() { \(declaration == "const" ? "" : "bytes = items = number = object = sum = next = limit = null;") }
                    f();
                    """
                for text in [source, "(function () {\n\(source)\n})();"] {
                    let code = try AOTEmitter.emitCModule(JSCompiler.compile(text, moduleName: "loops.js"))
                    #expect(code.contains("Specialized \(comment)"), "\(text)")
                }
            }
        }
    }
}
