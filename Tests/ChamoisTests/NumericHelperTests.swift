import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Functions that only work with numbers, which AOT code runs with C functions that take `double` values (LLP 0004,
// Numeric Helpers). The functions h0 to h39 are random. The expected string comes from Node.js.
private let numericHelpers = #"""
    const out = [];
    const show = (v) => Object.is(v, -0) ? "-0" : typeof v === "number" ? (Number.isInteger(v) && Math.abs(v) < 1e15 ? String(v) : v.toPrecision(17)) : typeof v === "function" ? "f" : typeof v + ":" + String(v);
    // Calls f three times with numbers, and then with each list of arguments.
    function check(name, f, lists) {
      let line = name;
      const call = (list) => { try { return show(f(...list)); } catch (e) { return e.name; } };
      for (let t = 0; t < 3; t++) call(lists[0]);
      for (const list of lists) line += " " + call(list);
      out.push(line);
    }
    const NUMBERS = [[9], [0], [1], [20], [-0], [-3], [2.5], [NaN], ["7"], [true], [null], [undefined], []];
    const PAIRS = [[9, 3], [0, 1], [40, 7], [-0, -0], [12, -0], [30, 2 ** 53 - 1], [30, -(2 ** 53)], [30, 2 ** 31], [5, 0.5], [6, NaN], [6, Infinity], [7, 1e300], [2.5, 4], [NaN, 1], ["6", 2], [6, "2"], [true, 3], [null, null], [6]];

    // Functions that call functions in variables outside the function.
    function fib(n: number): number { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
    const factorial = function self(n: number): number { return n < 2 ? 1 : n * self(n - 1); };
    const triangle = (n: number): number => n < 1 ? 0 : n + triangle(n - 1);
    let isEven = (n: number): number => n < 1 ? 1 : isOdd(n - 1) + 0, isOdd = (n: number): number => n < 1 ? 0 : isEven(n - 1) + 0;
    const add = (a: number, b: number): number => a + b, twice = (a: number): number => add(a, a) * 1;
    const chain = (n: number, m: number): number => twice(add(n, m)) - twice(m) + Math.floor(n / 2);
    const hypot = (a: number, b: number): number => Math.sqrt(a * a + b * b) + Math.max(a, b);
    check("fib", fib, NUMBERS); check("factorial", factorial, NUMBERS); check("triangle", triangle, NUMBERS); check("isEven", isEven, NUMBERS);
    check("twice", twice, NUMBERS); check("chain", chain, PAIRS); check("hypot", hypot, PAIRS);
    // Strict code (ES modules) makes tail calls for these functions.
    const FINITE = [[9], [0], [1], [20], [-0], [-3], [2.5], ["7"], [true], [null], [300]], FINITE_PAIRS = PAIRS.filter((p) => p[0] === p[0]);
    const lastOf = (n: number): number => n < 1 ? n : lastOf(n - 1);
    const sumTo = (n: number, m: number): number => n < 1 ? m : sumTo(n - 1, m + n);
    const swapTo = (n: number, m: number): number => { if (n < 1) return m; const k = n * 2 - m; return swapTo(n - 1, k); };
    const evenTail = (n: number): number => n < 1 ? 1 : oddTail(n - 1), oddTail = (n: number): number => n < 1 ? 0 : evenTail(n - 1);
    const floorOf = (n: number): number => Math.floor(n * 0.7), sumOf = (a: number, b: number): number => add(a * 2, b), rootOf = (a: number, b: number): number => { const s = a * a + b; return Math.max(s, a); };
    check("lastOf", lastOf, FINITE); check("sumTo", sumTo, FINITE_PAIRS); check("swapTo", swapTo, FINITE_PAIRS); check("evenTail", evenTail, FINITE);
    check("floorOf", floorOf, NUMBERS); check("sumOf", sumOf, PAIRS); check("rootOf", rootOf, PAIRS);
    check("deep", triangle, [[50], [300], [1e7]]);

    // A variable that has no value yet, and variables that change.
    const early = (n: number): number => late(n) + late(n + 1);
    check("early", early, NUMBERS);
    const late = (n: number): number => n * 2 + 1;
    check("late", early, NUMBERS);
    isOdd = (n: number): number => n * 100 + 7; check("changed", isEven, NUMBERS);
    isOdd = (n) => "text" + n; check("text", isEven, NUMBERS);
    isOdd = (n) => ({ valueOf: () => 5 }); check("object", isEven, NUMBERS);
    isOdd = null; check("null", isEven, NUMBERS);
    isOdd = Math.abs; check("builtin", isEven, NUMBERS);
    isOdd = isEven; check("itself", isEven, NUMBERS);
    let step = (a: number): number => a + 1;
    function steps(n: number): number { let s = 0; for (let i = 0; i < n; i++) s = step(s) + 1; return s; }
    check("steps", steps, NUMBERS); step = (a: number): number => a + 0.5; check("half", steps, NUMBERS);
    step = (a: number): number => a * 3; check("times", steps, [[9], [40], [90], [700]]);
    { const abs = Math.abs; Math.abs = (x) => 42; check("math", (a: number): number => Math.abs(a) + a * 2, NUMBERS); Math.abs = abs; check("math2", (a: number): number => Math.abs(a) + a * 2, NUMBERS); }

    // Closures of one function that capture different functions.
    function make(inner, k) {
      const g = k ? (x: number): number => x + k : (x: number): number => x - 1;
      const apply = (n: number): number => { let s = 0; for (let i = 0; i < n; i++) s = g(s) + inner(1) * 2; return s; };
      const down = (n: number): number => n < 1 ? inner(n) + 0 : down(n - 1) + g(1);
      return { g, apply, down };
    }
    const one = (x: number): number => x, two = (x: number): number => x * 10, made = [make(one, 0), make(two, 0), make(one, 3), make(two, 5), make((x) => "s", 0), make(undefined, 0)];
    made.forEach((m, i) => { check("apply" + i, m.apply, NUMBERS); check("down" + i, m.down, NUMBERS); });
    const outer = (n: number): number => { let s = 0; for (let i = 0; i < n; i++) s = current(s) + 1; return s; };
    let current = made[0].down; for (const m of made) { current = m.down; check("outer", outer, [[5], [0], [12]]); }
    // Two closures of `link` call each other: they have the same code but different variables.
    const link = (next, k) => { const f = (n: number): number => n < 1 ? base(n) : next.call0(n - 1); const base = (n: number): number => n + k; return { call0: f, f, base }; };
    function pair(k) { let other; const f = (n: number): number => n < 1 ? tail(n) + 0 : other(n - 1) + 1; const tail = (n: number): number => k(n) + 0; return { f, set: (o) => { other = o; } }; }
    const p1 = pair((n: number): number => n + 100), p2 = pair((n: number): number => n + 200);
    p1.set(p1.f); p2.set(p2.f); check("own1", p1.f, NUMBERS); check("own2", p2.f, NUMBERS);
    p1.set(p2.f); p2.set(p1.f); check("cross1", p1.f, NUMBERS); check("cross2", p2.f, NUMBERS);
    check("link", link(link({ call0: (n) => n }, 1), 2).f, NUMBERS);

    // Loops: limits, steps, directions, zero steps, -0, fractions, and large values.
    const loops = {
      sum(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += i; return s; },
      sumFrom(n: number, m: number): number { let s = m; for (let i = 0; i < n; i++) s += i; return s; },
      subtract(n: number, m: number): number { let s = m; for (let i = 0; i < n; i++) s -= i & 7; return s; },
      mask(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += i & 3; return s; },
      hash(n: number): number { let h = 7; for (let i = 0; i < n; i++) h = (h ^ (i & 255)) + 3; return h; },
      hash32(n: number, m: number): number { let h = m | 0; for (let i = 0; i < n; i++) h = (h << 5) - h + i | 0; return h; },
      unsigned(n: number, m: number): number { let h = m >>> 0; for (let i = 0; i < n; i++) h = ((h << 3) ^ i ^ (h >>> 5)) >>> 0; return h; },
      product(n: number, m: number): number { let p = 1; for (let i = 1; i <= n; i++) p = p * i + m; return p; },
      square(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += i * i; return s; },
      cube(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += i * i * i * 1000003 * 1000003; return s; },
      counter(n: number): number { let i = 0, s = 0; for (; i < n; i++) s += 2; return s * 1000 + i; },
      counterFrom(n: number, m: number): number { let i = m > 0 ? 3 : -5, s = 0; for (; i < n; i++) s += 1; return s + i; },
      byTwo(n: number): number { let s = 0; for (let i = 0; i < n; i += 2) s += i; return s; },
      byHalf(n: number): number { let s = 0; for (let i = 0; i < n; i += 0.5) s += i; return s; },
      down(n: number): number { let s = 0; for (let i = n; i > 0; i--) s += i; return s; },
      downTo(n: number): number { let s = 0; for (let i = n; i >= 0; i--) s = s * 3 + i & 0xffff; return s; },
      closed(n: number): number { let s = 0; for (let i = 0; i <= n; i++) s += i; return s; },
      nested(n: number): number { let s = 0; for (let i = 0; i < n; i++) for (let j = 0; j < i; j++) s += j & 1; return s; },
      nested2(n: number, m: number): number { let s = 0; for (let i = 0; i < n; i++) { let t = m; for (let j = 0; j < 4; j++) t += i ^ j; s += t; } return s; },
      branch(n: number): number { let s = 0; for (let i = 0; i < n; i++) { if (i & 1) s += i; else s -= 1; } return s; },
      leave(n: number): number { let s = 0; for (let i = 0; i < n; i++) { if (i > 6) break; if (i === 3) continue; s += i; } return s; },
      whileLoop(n: number): number { let s = 0, i = 0; while (i < n) { s += i; i++; } return s + i; },
      doLoop(n: number): number { let s = 0, i = 0; do { s += i + 1; i++; } while (i < n); return s + i; },
      negative(n: number): number { let s = -0; for (let i = 0; i < n; i++) s = s * -1; return s; },
      zeros(n: number, m: number): number { let s = m; for (let i = 0; i < n; i++) s = s * 0; return s; },
      minusZero(n: number, m: number): number { let s = m; for (let i = 0; i < n; i++) s = s + -0; return s; },
      modulo(n: number, m: number): number { let s = 0; for (let i = 0; i < n; i++) s += i % 5 + m % 3; return s; },
      modulo2(n: number, m: number): number { let s = m; for (let i = 0; i < n; i++) s = (s - i) % 7; return s; },
      divide(n: number, m: number): number { let s = m; for (let i = 1; i < n; i++) s = s / 2 + i; return s; },
      shifts(n: number, m: number): number { let s = 0; for (let i = 0; i < n; i++) s += (m >> i) + (m >>> i) + (i << 28); return s; },
      invert(n: number, m: number): number { let s = m; for (let i = 0; i < n; i++) s = ~s - i; return s; },
      reuse(n: number, m: number): number { let s = 0, last = -1; for (let i = 0; i < n; i++) { last = i * m; s += last; } return s + last; },
      swap(n: number): number { let a = 0, b = 1; for (let i = 0; i < n; i++) { const t = a + b; a = b; b = t; } return a; },
      limitMoves(n: number): number { let s = 0; for (let i = 0; i < n; i++) { s += i; if (i < 5) n -= 1; } return s + n; },
      counterMoves(n: number): number { let s = 0; for (let i = 0; i < n; i++) { s += i; i += i & 1; } return s; },
      bigStart(n: number): number { let s = 9007199254740000; for (let i = 0; i < n; i++) s += i * 100; return s; },
      bigSteps(n: number): number { let s = 1; for (let i = 0; i < n; i++) s = s * 4 + 1; return s; },
      minimum(n: number): number { let s = -2147483648; for (let i = 0; i < n; i++) s = s - 1 | 0; return s; },
      calls(n: number): number { let s = 0; for (let i = 0; i < n; i++) s = add(s, i) + 1; return s; },
      calls2(n: number, m: number): number { let s = m; for (let i = 0; i < n; i++) s = add(twice(i), s); return s; },
      calls3(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += loopSum(i & 7); return s; },
      roots(n: number, m: number): number { let s = 0; for (let i = 0; i < n; i++) s += Math.sqrt(i) + Math.min(i, m) + Math.imul(i, 3); return s; },
      unused(n: number, m: number): number { let s = m; for (let i = 0; i < n; i++) { const t = s + i; } return s; },
      threeLoops(n: number, m: number): number { let s = 0; for (let i = 0; i < n; i++) s += i; for (let i = 0; i < 9; i++) s += m; for (let i = n; i < 20; i++) s ^= i; return s; },
    };
    const loopSum = (n: number): number => { let s = 0; for (let i = 0; i < n; i++) s += i * 2; return s; };
    for (const name in loops) check(name, loops[name], loops[name].length > 1 ? PAIRS : [...NUMBERS, [100], [300]]);

    // Random functions.
    let h0 = (n: number, m: number): number => { let x = 255, y = 2; for (let i0 = n; i0 > 0; i0--) { y = 2; } for (let i1 = 0; i1 < n; i1++) { x = Math.abs((i1 + n)); x *= Math.min(n, x); x = i1; } if (!(n >= 1)) return y; return h0(n - 1, x) + 1; };
    function h1(n: number, m: number): number { let x = 3, y = 2; for (let i0 = 0; i0 < (n + 1); i0++) { x = 0.5; for (let i1 = 1; i1 <= 3; i1++) { x = ((y + x) + y); if (Math.imul(255, (-1)) !== (n + i1)) m = (0.5 ^ 9007199254740991); else m += (n | i0); { const t2 = 2; y = (i0 & 1); } } } return y * 2 + x; }
    let h2 = (n: number, m: number): number => { let x = 1, y = -0; for (let i0 = 0; i0 < n; i0 += 2) { y *= 9007199254740991; { const t1 = ((i0 * n) + (-0)); y = i0; } } if (!(n >= 1)) return y; return h2(n - 1, x) + 1; };
    const h3 = (n: number, m: number): number => { let x = m, y = 9007199254740991; for (let i0 = 1; i0 <= (n + 1); i0++) { m = ((x + m) >> (y / 4)); y = (~(~i0)); } return Math.abs((n ^ m)); };
    const h4 = (n: number, m: number): number => { let x = -0, y = 2; for (let i0 = n; i0 >= 0; i0 -= 2) { x *= (i0 | 0); x = y; } return Math.max(x, (x * m)); };
    let h5 = (n: number, m: number): number => { let x = 3, y = 3; for (let i0 = 40; i0 >= 0; i0 -= 2) { x ^= (i0 >> 31); if ((-m) > 7) x = h0((4294967296 & 7), 9007199254740991); else x += (n + 9007199254740991); } if (!(n >= 1)) return x; return h5(n - 1, y); };
    function h6(n: number, m: number): number { let x = 0, y = -0; for (let i0 = 0; i0 < (n + 1); i0 += 2) { y += (4294967296 - y); } if (!(n >= 1)) return x; return h6(n - 1, (y * 2)); }
    const h7 = (n: number, m: number): number => { let x = 3, y = 0; for (let i0 = n; i0 >= 0; i0 -= 2) { x = Math.sqrt((-x)); } for (let i1 = 0; i1 < 40; i1++) { { const t2 = h2(((2 | 0) & 7), (3 | 0)); x = (i1 - i1); } { const t3 = (m - (2147483647 + i1)); x = 255; } if ((1 * n) === (3 + x)) x = Math.ceil(x); else x += i1; if ((i1 + 0) <= (i1 + m)) break; } return Math.sqrt((x | y)); };
    let h8 = (n: number, m: number): number => { let x = 2, y = 0.5; for (let i0 = 0; i0 < n; i0 += 0.5) { m += (-0); y = ((i0 * i0) | 0); } return x + y; };
    const h9 = (n: number, m: number): number => { let x = 7, y = 255; { const t0 = (n + (n / 4)); x = (0.5 - 1000003); } x = ((7 + 3) + (x + n)); return (n * y); };
    function h10(n: number, m: number): number { let x = m, y = 1000003; y -= ((-1) + 0); y = (m + 0); if (!(n >= 1)) return y; return h10(n - 1, x) + 1; }
    const h11 = (n: number, m: number): number => { let x = 9007199254740991, y = 2; for (let i0 = 0; i0 < n; i0++) { x += (1000003 + y); } return x - m; };
    function h12(n: number, m: number): number { let x = 7, y = 0; for (let i0 = 0; i0 < n; i0++) { x += (7 & 7); } return Math.sqrt((x ^ y)); }
    let h13 = (n: number, m: number): number => { let x = 255, y = 3; for (let i0 = 0; i0 < n; i0 += 3) { y = (n & 7); y = ((m - (-1)) | 0); y = Math.floor((y - 2)); } if (!(n >= 1)) return x; return h13(n - 1, m); };
    function h14(n: number, m: number): number { let x = m, y = 9007199254740991; for (let i0 = 0; i0 < n; i0++) { if ((2 + m) > (y | 0)) { m = Math.imul((1000003 | 1000003), 0); } x = (((-1) << 3) >>> n); m = ((0 * m) - (3 ^ m)); } return Math.abs((x + 1)); }
    const h15 = (n: number, m: number): number => { let x = 0.5, y = 0.5; for (let i0 = 0; i0 < (n + 1); i0 += 3) { x = ((2147483647 - i0) ^ (i0 & 7)); x = Math.floor((9007199254740991 & 255)); { const t1 = Math.imul((-1), y); x = 9007199254740991; } } for (let i2 = 40; i2 >= 0; i2 -= 2) { if ((i2 + 0) !== Math.floor(4294967296)) x = (i2 + m); else x += (i2 / 4); } return y * 2 + x; };
    function h16(n: number, m: number): number { let x = 4294967296, y = 0.5; for (let i0 = n; i0 >= 0; i0 -= 2) { x = (~(n | 0)); x *= (y + (-1)); x ^= (i0 * n); if (h10(n, 0.5) > x) break; } if (!(n >= 1)) return x; return h16(n - 1, (n - y)); }
    function h17(n: number, m: number): number { let x = -1, y = 4294967296; for (let i0 = 0; i0 < n; i0++) { for (let i1 = 0; i1 < (n & 7); i1++) { x -= (2 * m); x += (x * (-1)); x *= m; } { const t2 = Math.min(x, i0); x = i0; } } if (!(n >= 1)) return y; return h17(n - 1, x) + 1; }
    let h18 = (n: number, m: number): number => { let x = 3, y = 2147483647; for (let i0 = 0; i0 < (n + 1); i0++) { x = Math.ceil((-1)); { const t1 = ((1000003 - 9007199254740991) / (y + i0)); m = (m % 7); } x = (~Math.ceil(0.5)); } for (let i2 = (n + 1); i2 > 0; i2--) { y = i2; m = (h9(i2, 3) + (i2 - 0)); if ((y + m) > 1000003) break; } return h2((x & 7), y); };
    let h19 = (n: number, m: number): number => { let x = -0, y = 0.5; for (let i0 = n; i0 >= 0; i0 -= 2) { m = (~(x % 1000)); m = (Math.imul(i0, y) & 65535); } if (!(n >= 1)) return x; return h19(n - 1, (m * y)); };
    function h20(n: number, m: number): number { let x = -1, y = 2; for (let i0 = (n + 1); i0 > 0; i0--) { { const t1 = 7; y = (n + t1); } } return x; }
    function h21(n: number, m: number): number { let x = 9007199254740991, y = -0; for (let i0 = 1; i0 <= n; i0++) { x += (n * i0); } return h0((x & 7), y); }
    const h22 = (n: number, m: number): number => { let x = n, y = 2; for (let i0 = (n + 1); i0 > 0; i0--) { y *= (7 - i0); if ((n * n) === (i0 % 1)) x = i0; else x += (y % i0); if ((x % 0.5) === (2147483647 * m)) x = 0; else x += Math.abs(3); } return x; };
    const h23 = (n: number, m: number): number => { let x = 1, y = -0; for (let i0 = 40; i0 >= 0; i0 -= 2) { y += (2147483647 % 7); if ((i0 | 0) === (~m)) y = (i0 * 255); else y += (~4294967296); y += (0.5 | 0); } if (!(n >= 1)) return y; return h23(n - 1, x) + 1; };
    let h24 = (n: number, m: number): number => { let x = 9007199254740991, y = -1; for (let i0 = 1; i0 <= n; i0++) { { const t1 = ((-i0) * h1((4294967296 & 7), 7)); y = (i0 * n); } } if (!(n >= 1)) return x; return h24(n - 1, (2147483647 + 2147483647)); };
    const h25 = (n: number, m: number): number => { let x = 0.5, y = m; for (let i0 = 0; i0 < 40; i0++) { if ((7 * m) > n) { if ((x % 7) <= (m * m)) { x = Math.floor((0.5 + y)); } } y = ((n - 1000003) | 0); } return Math.imul(x, (1000003 | 4294967296)); };
    let h26 = (n: number, m: number): number => { let x = 4294967296, y = 255; for (let i0 = 0; i0 < (n + 1); i0 += 0.5) { for (let i1 = (n & 7); i1 >= 0; i1 -= 2) { m = (9007199254740991 | 0); x += (n | m); if ((i0 / 4) <= (3 - (-1))) break; } y = Math.min((4294967296 + 1000003), (0 + (-1))); if (h9(y, i0) <= x) { { const t2 = (n >> 1); x = n; } } } for (let i3 = 0; i3 < 40; i3 += 0.5) { y = ((n * x) - Math.sqrt(i3)); if ((i3 | 0) === (-i3)) y = i3; else y += (x - x); x += ((-1) * 0); } return x; };
    let h27 = (n: number, m: number): number => { let x = 3, y = 3; for (let i0 = 0; i0 < 40; i0++) { m = h16(((2 & 65535) & 7), Math.ceil(x)); x -= (y + (-0)); } if (!(n >= 1)) return y; return h27(n - 1, x) + 1; };
    function h28(n: number, m: number): number { let x = 9007199254740991, y = m; for (let i0 = 40; i0 >= 0; i0 -= 2) { x = ((4294967296 & 1) - (4294967296 - m)); { const t1 = m; x = Math.floor(4294967296); } x = (2 * (-1)); } return x; }
    let h29 = (n: number, m: number): number => { let x = 4294967296, y = -0; for (let i0 = n; i0 > 0; i0--) { { const t1 = n; y = (m ^ x); } x = ((i0 + m) - (3 + 1000003)); if (i0 !== (~1000003)) y = (x - (-1)); else y += 2147483647; } return Math.floor(h4((2147483647 & 7), 2)); };
    const h30 = (n: number, m: number): number => { let x = 9007199254740991, y = 2147483647; for (let i0 = 0; i0 < n; i0 += 0.5) { x = h16((h5((3 & 7), 3) & 7), (m - 3)); y += 1000003; x = (Math.abs(0.5) - (~i0)); } return h2((x & 7), y); };
    let h31 = (n: number, m: number): number => { let x = 0.5, y = 4294967296; for (let i0 = 40; i0 >= 0; i0 -= 2) { x = Math.abs((i0 | x)); } return Math.floor(m); };
    const h32 = (n: number, m: number): number => { let x = 2, y = 0.5; for (let i0 = 1; i0 <= 40; i0++) { { const t1 = Math.trunc((n | 0)); x = (i0 * x); } y = (((-0) >> 1) - (0 / 2)); } for (let i2 = 0; i2 < n; i2++) { y = (1000003 | (m + (-1))); x = ((4294967296 >> 3) / (2 * n)); } return x; };
    const h33 = (n: number, m: number): number => { let x = -0, y = 1000003; for (let i0 = 1; i0 <= (n + 1); i0++) { x = i0; x = ((~(-1)) * (-2)); } return m; };
    const h34 = (n: number, m: number): number => { let x = 2, y = m; x -= x; m = (Math.trunc(x) + h26((x & 7), y)); return Math.imul(x, Math.max(x, (-1))); };
    const h35 = (n: number, m: number): number => { let x = 7, y = -0; for (let i0 = 40; i0 > 0; i0--) { if (((-1) * i0) === (m * 9007199254740991)) { y = ((x - x) + ((-0) * 7)); } y = ((0.5 * x) + (~y)); } return x; };
    const h36 = (n: number, m: number): number => { let x = -1, y = 2147483647; for (let i0 = 0; i0 < (n + 1); i0++) { if (7 !== ((-1) + i0)) x = i0; else x += ((-0) + y); x ^= (-(-1)); } return x + y; };
    let h37 = (n: number, m: number): number => { let x = 255, y = m; for (let i0 = 0; i0 < n; i0++) { m = ((m * n) / 2); } if (!(n >= 1)) return x; return h37(n - 1, Math.max((-1), n)); };
    const h38 = (n: number, m: number): number => { let x = 9007199254740991, y = m; for (let i0 = 1; i0 <= n; i0++) { if ((n - i0) >= h0(((-1) & 7), m)) { { const t1 = n; m = (3 + y); } } for (let i2 = 0; i2 < 5; i2++) { m = Math.ceil((i0 ^ 9007199254740991)); { const t3 = i0; y = ((-0) - y); } m = Math.sqrt((i0 * n)); if (i0 >= (i0 + y)) break; } } return x; };
    const h39 = (n: number, m: number): number => { let x = 7, y = 1000003; for (let i0 = n; i0 > 0; i0--) { y ^= h20((n & 7), y); y = Math.max((1000003 << 1), h9(0.5, i0)); y -= (n + y); } for (let i1 = 0; i1 < 40; i1 += 2) { x = ((255 * n) << 31); } return x; };
    for (const f of [h0, h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16, h17, h18, h19, h20, h21, h22, h23, h24, h25, h26, h27, h28, h29, h30, h31, h32, h33, h34, h35, h36, h37, h38, h39]) check(f.name, f, PAIRS);
    """#

private let numericHelpersExpected = #"""
    fib 34 0 1 6765 -0 -3 2 RangeError 13 boolean:true object:null RangeError RangeError
    factorial 362880 1 1 2.4329020081766400e+18 1 1 2.5000000000000000 RangeError 5040 1 1 RangeError RangeError
    triangle 45 0 1 210 0 0 4 RangeError string:721 1 0 RangeError RangeError
    isEven 0 1 0 1 1 1 1 RangeError 0 0 1 RangeError RangeError
    twice 18 0 2 40 -0 -6 5 NaN 77 2 0 NaN NaN
    chain 22 0 100 0 30 73 75 75 12 NaN NaN 3 6 NaN 6261 6243 2 0 NaN
    hypot 18.486832980505138 2 80.607881008493905 0 24 18014398509481982 9007199254741022.0 4294967296 10.024937810560445 NaN Infinity Infinity 8.7169905660283007 NaN 12.324555320336760 12.324555320336760 6.1622776601683800 0 NaN
    lastOf 0 0 0 0 -0 -3 0.50000000000000000 0 0 object:null 0
    sumTo 48 1 827 -0 78 9007199254741468.0 -9007199254740527.0 2147484113 15.500000000000000 NaN Infinity 1.0000000000000001e+300 8 string:2654321 string:2654321 4 object:null NaN
    swapTo 7 1 -33 -0 -12 9007199254740961.0 -9007199254741022.0 2147483618 5.5000000000000000 NaN Infinity -1.0000000000000001e+300 2 -4 -4 -1 object:null NaN
    evenTail 0 1 0 1 1 1 1 0 0 1 1
    floorOf 6 0 0 14 -0 -3 1 NaN 4 0 0 NaN NaN
    sumOf 21 1 87 -0 24 9007199254741052.0 -9007199254740932.0 2147483708 10.500000000000000 NaN Infinity 1.0000000000000001e+300 9 NaN 14 string:122 5 0 NaN
    rootOf 84 1 1607 0 144 9007199254741892.0 30 2147484548 25.500000000000000 NaN Infinity 1.0000000000000001e+300 10.250000000000000 NaN 38 362 4 0 NaN
    deep 1275 45150 RangeError
    early ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError ReferenceError
    late 40 4 8 84 4 -8 14 NaN 158 8 4 NaN NaN
    changed 807 1 7 1907 1 1 157 NaN 607 7 1 NaN NaN
    text string:text80 1 string:text00 string:text190 1 1 string:text1.50 string:textNaN0 string:text60 string:text00 1 string:textNaN0 string:textNaN0
    object 5 1 5 5 1 1 5 5 5 5 1 5 5
    null TypeError 1 TypeError TypeError 1 1 TypeError TypeError TypeError TypeError 1 TypeError TypeError
    builtin 8 1 0 19 1 1 1.5000000000000000 NaN 6 0 1 NaN NaN
    itself 1 1 1 1 1 1 1 RangeError 1 1 1 RangeError RangeError
    steps 18 0 2 40 0 0 6 0 14 2 0 0 0
    half 13.500000000000000 0 1.5000000000000000 30 0 0 4.5000000000000000 0 10.500000000000000 1.5000000000000000 0 0 0
    times 9841 6.0788327295284644e+18 4.3639817840438566e+42 Infinity
    math 60 42 44 82 42 36 47 NaN 56 44 42 NaN NaN
    math2 27 0 3 60 0 -3 7.5000000000000000 NaN 21 3 0 NaN NaN
    apply0 9 0 1 20 0 0 3 0 7 1 0 0 0
    down0 0 0 0 0 0 -3 0.50000000000000000 RangeError 0 0 0 RangeError RangeError
    apply1 171 0 19 380 0 0 57 0 133 19 0 0 0
    down1 0 0 0 0 0 -30 5 RangeError 0 0 0 RangeError RangeError
    apply2 45 0 5 100 0 0 15 0 35 5 0 0 0
    down2 36 0 4 80 0 -3 8.5000000000000000 RangeError 28 4 0 RangeError RangeError
    apply3 225 0 25 500 0 0 75 0 175 25 0 0 0
    down3 54 0 6 120 0 -30 17 RangeError 42 6 0 RangeError RangeError
    apply4 NaN 0 NaN NaN 0 0 NaN 0 NaN NaN 0 0 0
    down4 string:s0000000000 string:s0 string:s00 string:s000000000000000000000 string:s0 string:s0 string:s000 RangeError string:s00000000 string:s00 string:s0 RangeError RangeError
    apply5 TypeError 0 TypeError TypeError 0 0 TypeError 0 TypeError TypeError 0 0 0
    down5 TypeError TypeError TypeError TypeError TypeError TypeError TypeError RangeError TypeError TypeError TypeError RangeError RangeError
    outer 1 0 1
    outer 1 0 1
    outer 341 0 RangeError
    outer 1555 0 RangeError
    outer RangeError 0 RangeError
    outer TypeError 0 TypeError
    own1 109 100 101 120 100 97 102.50000000000000 RangeError 107 101 100 RangeError RangeError
    own2 209 200 201 220 200 197 202.50000000000000 RangeError 207 201 200 RangeError RangeError
    cross1 209 100 201 120 100 97 102.50000000000000 RangeError 207 201 100 RangeError RangeError
    cross2 109 200 101 220 200 197 202.50000000000000 RangeError 107 101 200 RangeError RangeError
    link 7 2 1 18 2 -1 0.50000000000000000 NaN 5 1 2 NaN NaN
    sum 36 0 0 190 0 0 3 0 21 0 0 0 0 4950 44850
    sumFrom 39 1 787 -0 66 9007199254741412.0 -9007199254740557.0 2147484083 10.500000000000000 NaN Infinity 1.0000000000000001e+300 7 1 17 string:2012345 3 object:null NaN
    subtract -25 1 -133 -0 -34 9007199254740892.0 -9007199254741076.0 2147483549 -9.5000000000000000 NaN Infinity 1.0000000000000001e+300 1 1 -13 -13 3 object:null NaN
    mask 12 0 0 30 0 0 3 0 9 0 0 0 0 150 450
    hash 10 7 10 15 7 7 15 7 11 10 7 7 7 15 7
    hash32 -1276953631 1 -1368382181 0 -320062458 1124195278 1474995215 -672488433 31810 986115 986115 30569571 119197 1 1775993477 1775993477 93 0 986115
    unsigned 405924419 1 1337502673 0 1401369372 3416562210 3960130100 3959998516 670 5345 5345 42921 2058 1 529641 529641 24 0 5345
    product 2233470 1 1.0629722116616041e+49 1 479001600 4.1052937910017364e+48 -4.1052937910017364e+48 9.7877831271035382e+41 223 NaN Infinity 8.6600000000000028e+303 14 1 3194 string:871446122 4 1 NaN
    square 204 0 0 2470 0 0 5 0 91 0 0 0 0 328350 8955050
    cube 1296007776011664.0 0 0 36100216600324896 0 0 9000054000081 0 441002646003969 0 0 0 0 2.4502647015220527e+19 2.0115345691531034e+21
    counter 18009 0 2001 40020 0 0 6003 0 14007 2001 0 0 0 200100 600300
    counterFrom 15 3 77 5 29 57 65 57 7 17 9 11 3 3 9 9 3 5 17
    byTwo 20 0 0 90 0 0 2 0 12 0 0 0 0 2450 22350
    byHalf 76.500000000000000 0 0.50000000000000000 390 0 0 5 0 45.500000000000000 0.50000000000000000 0 0 0 9950 89850
    down 45 0 1 210 0 0 4.5000000000000000 0 string:07654321 1 0 0 0 5050 45150
    downTo 54351 0 3 9810 0 0 21 0 21324 3 0 0 0 36250 30158
    closed 45 0 1 210 0 0 3 0 28 1 0 0 0 5050 45150
    nested 16 0 0 90 0 0 1 0 9 0 0 0 0 2450 22350
    nested2 177 0 3400 0 264 2.7021597764223146e+17 -2.7021597764222803e+17 64424511188 48.500000000000000 NaN Infinity 6.9999999999999998e+300 30 0 80 string:0201232103222301232102456725476 9 0 NaN
    branch 11 0 -1 90 0 0 -1 0 5 -1 0 0 0 2450 22350
    leave 18 0 0 18 0 0 3 0 18 0 0 0 0 18 18
    whileLoop 45 0 1 210 0 0 6 0 28 1 0 0 0 5050 45150
    doLoop 54 2 2 230 2 2 9 2 35 2 2 2 2 5150 45450
    negative 0 -0 0 -0 -0 -0 0 -0 0 0 -0 -0 -0 -0 -0
    zeros 0 1 0 -0 -0 0 -0 0 0 NaN NaN 0 0 1 0 0 0 object:null NaN
    minusZero 3 1 7 -0 -0 9007199254740991.0 -9007199254740992.0 2147483648 0.50000000000000000 NaN Infinity 1.0000000000000001e+300 4 1 2 string:2000000 3 object:null NaN
    modulo 16 0 120 0 21 90 0 120 12.500000000000000 NaN NaN 11 6 0 22 22 0 0 NaN
    modulo2 -5 1 -3 -0 -3 -5 -5 -6 -2.5000000000000000 NaN NaN -6 1 1 -6 -6 3 object:null NaN
    divide 14.019531250000000 1 76.000000000016371 -0 20.000976562500000 16777272 -16777159.999999996 60.000000003725290 6.1562500000000000 NaN Infinity 1.5625000000000001e+298 3.5000000000000000 1 8.1250000000000000 8.1250000000000000 3 object:null NaN
    shifts 5368709128 0 3221225516 0 536870912 5100273596 -3489660928 -3489660928 2684354560 4026531840 4026531840 5637144576 805306382 0 4026531846 4026531846 6 0 4026531840
    invert -8 1 -13 -0 -6 -16 -15 -2147483663 -3 -3 -3 -4 -6 1 -1 -1 -4 object:null -3
    reuse 132 -1 5733 -1 0 4.1793404541998198e+18 -4.1793404541998203e+18 996432412672 7 NaN NaN 2.6999999999999998e+301 20 -1 40 40 0 -1 NaN
    swap 34 0 1 6765 0 0 2 0 13 1 0 0 0 3.5422484817926200e+20 2.2223224462942035e+62
    limitMoves 14 0 0 120 0 -3 1.5000000000000000 NaN 9 0 0 NaN NaN 4560 43660
    counterMoves 16 0 0 100 0 0 1 0 9 0 0 0 0 2500 22500
    bigStart 9007199254743600.0 9007199254740000.0 9007199254740000.0 9007199254759000.0 9007199254740000.0 9007199254740000.0 9007199254740300.0 9007199254740000.0 9007199254742100.0 9007199254740000.0 9007199254740000.0 9007199254740000.0 9007199254740000.0 9007199255235000.0 9007199259225000.0
    bigSteps 349525 1 5 1466015503701 1 1 85 1 21845 5 1 1 1 2.1425840590119869e+60 5.5326874251746570e+180
    minimum 2147483639 -2147483648 2147483647 2147483628 -2147483648 -2147483648 2147483645 -2147483648 2147483641 2147483647 -2147483648 -2147483648 -2147483648 2147483548 2147483348
    calls 45 0 1 210 0 0 6 0 28 1 0 0 0 5050 45150
    calls2 75 1 1567 -0 132 9007199254741860.0 -9007199254740122.0 2147484518 20.500000000000000 NaN Infinity 1.0000000000000001e+300 10 1 32 string:10864202 3 object:null NaN
    calls3 112 0 0 232 0 0 2 0 70 0 0 0 0 1352 4152
    roots 145.30600052603572 0 2757.2912326841642 0 223.78490297655949 1846.6056196406414 -2.7021597764222835e+17 1846.6056196406414 38.146264369941974 NaN 68.382332347441761 94.831822090224932 14.414213562373096 0 62.382332347441761 62.382332347441761 0 0 NaN
    unused 3 1 7 -0 -0 9007199254740991.0 -9007199254740992.0 2147483648 0.50000000000000000 NaN Infinity 1.0000000000000001e+300 4 1 2 string:2 3 object:null undefined:undefined
    threeLoops 55 9 843 0 66 81064793292669360 -81064793292668496 19327353267 10 1 1 7 38 9 32 -1957646961 27 0 1
    h0 11 2 42 2 14 32 32 32 7 8 8 9 4 2 8 8 3 2 8
    h1 6.5000000000000000 4.5000000000000000 2.5000000000000000 4.5000000000000000 2.5000000000000000 2.5000000000000000 2.5000000000000000 2.5000000000000000 6.5000000000000000 2.5000000000000000 2.5000000000000000 6.5000000000000000 6.5000000000000000 7 2.5000000000000000 2.5000000000000000 6.5000000000000000 4.5000000000000000 2.5000000000000000
    h2 9 -0 40 -0 12 30 30 30 5 6 6 7 2 -0 6 6 1 -0 6
    h3 8 0 40 0 12 31 30 16647150 5 6 6 7 10 1 6 1052783 2 0 6
    h4 6 2 14 2 2 18014398509481982 2 4294967296 2 NaN Infinity 2.0000000000000001e+300 8 -0 4 4 6 2 NaN
    h5 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740996.0 NaN 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0 9007199254740973.0
    h6 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
    h7 15.968719422671311 15.968719422671311 15.968719422671311 15.968719422671311 15.968719422671311 15.968719422671311 17.146428199482248 15.968719422671311 15.968719422671311 17.146428199482248 15.968719422671311 15.968719422671311 15.968719422671311 15.968719422671311 15.968719422671311 15.968719422671311 15.968719422671311 15.968719422671311 17.146428199482248
    h8 74 2.5000000000000000 1562 2.5000000000000000 134 872 872 872 22 32 32 44 6 2.5000000000000000 32 32 2 2.5000000000000000 32
    h9 2295 0 10200 -0 3060 7650 7650 7650 1275 1530 1530 1785 637.50000000000000 NaN 1530 1530 255 0 1530
    h10 12 1 47 0 12 9007199254740992.0 -9007199254740962.0 2147483678 5.5000000000000000 NaN Infinity 1.0000000000000001e+300 6 1 8 string:20111111 4 0 NaN
    h11 9007199263741024.0 9007199254740990.0 9007199294741144.0 9007199254740991.0 9007199266741040.0 30000121 18014398539482104 9007197137257464.0 9007199259741012.0 NaN -Infinity -1.0000000000000001e+300 9007199257741000.0 9007199254740990.0 9007199260741014.0 9007199260741014.0 9007199255740992.0 9007199254740991.0 NaN
    h12 8.3666002653407556 2.6457513110645907 16.941074346097416 2.6457513110645907 9.5393920141694561 14.730919862656235 14.730919862656235 14.730919862656235 6.4807406984078604 7 7 7.4833147735478827 5.2915026221291814 2.6457513110645907 7 7 3.7416573867739413 2.6457513110645907 7
    h13 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255
    h14 8388608 2 16777216 1 1048576 4 4 4 134217728 67108864 67108864 33554432 1073741823 2 67108864 67108864 2147483645 1 67108864
    h15 4 2 8 1 1 9007199254740992.0 -9007199254740991.0 2147483649 1.5000000000000000 NaN Infinity 1.0000000000000001e+300 5 2 3 string:102 4 1 NaN
    h16 0 0 0 0 0 0 0 0 0 0 0 0 0 4294967296 0 0 0 0 0
    h17 4294967305 4294967296 4294967336 4294967296 4294967308 4294967326 4294967326 4294967326 4294967301 4294967302 4294967302 4294967303 4294967298 4294967296 4294967302 4294967302 4294967297 4294967296 4294967302
    h18 6 6 6 6 6 6 6 6 6 6 6 6 6 3 6 6 6 6 6
    h19 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0 -0
    h20 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1
    h21 2 9 2 9 2 6 6 6 2 6 6 6 2 9 6 6 2 9 6
    h22 32 4 81 0 0 103 103 103 29 27 27 29 16.875000000000000 NaN string:6-473243-523563-33303-40303030303463-483163-273303-40303-43123-213163-263103-153243-133183-8303-9303-123203-10343-9303-73103-7383-2383-8303-33103-5343-4343-230303030303030303 27 7 0 27
    h23 9 0 40 0 12 30 30 30 5 6 6 7 2 0 6 6 1 0 6
    h24 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0
    h25 730379986 721379959 761380079 0 0 751380049 0 751380049 0 0 0 728379980 724379968 0 727379977 727379977 722379962 0 0
    h26 9 0 40 -0 12 30 30 30 5 6 6 7 2.5000000000000000 4294967296 string:6-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-1-100000000000000000000000000000000000000000000000000000000000000000000000000000000 6 1 0 6
    h27 12 3 43 3 15 33 33 33 8 9 9 10 5 3 9 9 4 3 9
    h28 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2 -2
    h29 4 4 4 4 4 4 4 4 4 4 4 4 4 4 4 4 4 4 4
    h30 1 7 -0 7 4 6 6 6 5 6 6 7 3 7 6 6 1 7 6
    h31 3 1 7 -0 -0 9007199254740991.0 -9007199254740992.0 2147483648 0 NaN Infinity 1.0000000000000001e+300 4 1 2 2 3 0 NaN
    h32 0 1.6318305664957954e+48 0 1.6318305664957954e+48 0 0 0 0 0 0 0 0 0 1.6318305664957954e+48 0 0 0 1.6318305664957954e+48 0
    h33 3 1 7 -0 -0 9007199254740991.0 -9007199254740992.0 2147483648 0.50000000000000000 NaN Infinity 1.0000000000000001e+300 4 1 2 string:2 3 object:null undefined:undefined
    h34 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
    h35 7 7 7 7 7 7 7 7 7 7 7 7 7 7 7 7 7 7 7
    h36 2147483655 2147483648 2147483688 2147483648 2147483660 2147483678 2147483678 2147483678 2147483651 2147483654 2147483654 2147483653 2147483649 2147483646 2147483708 2147483654 2147483647 2147483648 2147483654
    h37 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255 255
    h38 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0 9007199254740991.0
    h39 -2147483648 0 0 0 0 0 0 0 -2147483648 0 0 -2147483648 -2147483648 0 0 0 -2147483648 0 0
    """#

/// Where the functions of the program are (in the global object, or captured from a function), with or without types.
enum NumericHelperForm: String, CaseIterable, Sendable {
    case script, typedScript, wrapper, typedWrapper, module, typedModule

    fileprivate var language: SourceLanguage {
        switch self {
        case .script, .wrapper, .module: .javaScript
        case .typedScript, .typedWrapper, .typedModule: .typeScript
        }
    }

    fileprivate var source: String {
        let program = language == .typeScript ? numericHelpers : numericHelpers.replacing(": number", with: "")
        return switch self {
        case .script, .typedScript: program + "\nout.join('\\n');"
        case .wrapper, .typedWrapper: "(function () {\n" + program + "\nreturn out.join('\\n');\n})();"
        case .module, .typedModule: program + "\nglobalThis.result = out.join('\\n');\nexport {};"
        }
    }
}

@Suite("Numeric Helpers")
struct NumericHelperTests {
    private static let nurseries = [(2 * 1024 * 1024, false), (4096, false), (32_768, true)]

    @Test("functions of scripts and function wrappers match Node.js",
          arguments: [NumericHelperForm.script, .typedScript, .wrapper, .typedWrapper],
          ["interpreter", "mapped image", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(form: NumericHelperForm, mode: String) throws {
        let bytecode = try JSCompiler.compile(form.source, moduleName: "helpers.js", language: form.language)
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
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "helpers.js")
                : try vm.loadModule(bytecode, sourceURL: "helpers.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), numericHelpersExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("functions of ES modules match Node.js", arguments: [NumericHelperForm.module, .typedModule], ["interpreter", "JIT", "AOT with UBSan"])
    func modules(form: NumericHelperForm, mode: String) throws {
        let aot = mode == "AOT with UBSan"
        for (nurseryBytes, gcStress) in aot ? [(32_768, true)] : Self.nurseries {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loader = JSModuleLoader(options: JSModuleLoaderOptions(aot: aot, aotUBSan: aot))
            try vm.evaluateModule(form.source, virtualPath: form.language == .typeScript ? "/helpers/main.ts" : "/helpers/main.mjs", loader: loader)
            let difference = textDifference(vm.readString(try vm.evaluate("result")), numericHelpersExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    /// The generated code of a program as a script and in a function wrapper, in sloppy and in strict mode.
    private func generatedCode(_ program: String) throws -> [(form: String, code: String)] {
        try [
            ("script", program), ("strict script", "'use strict'; " + program),
            ("wrapper", "(function () { \(program) })();"), ("strict wrapper", "(function () { 'use strict'; \(program) })();"),
        ].map { ($0.0, try AOTEmitter.emitCModule(JSCompiler.compile($0.1, moduleName: "helpers.ts", language: .typeScript))) }
    }

    private func helperCount(_ code: String) -> Int {
        code.split(separator: "\n").count { $0.hasPrefix("static") && $0.contains("_unboxed_") && $0.hasSuffix("{") }
    }

    @Test("AOT code has the same helpers for global and captured functions, and for tail calls of strict code", arguments: [
        ("const add = (a, b) => a + b * 2, f = (a) => add(a, a); f(1);", 2),
        ("let add = (a, b) => a + b * 2, f = (a) => { return add(a, a) + 1; }; f(1); add = null;", 2),
        ("const f = function g(n) { return n < 1 ? 0.5 : n * g(n - 1); }; f(4);", 1),
        ("const f = (n, m) => n < 1 ? m : f(n - 1, m + n); f(4, 0);", 1),
        ("const f = (a) => Math.floor(a * 0.5); f(3);", 1),
        ("const f = (a, b) => { const c = a * b; return Math.max(c, a); }; f(3, 4);", 1),
        ("const add = (a, b) => (a + b) | 0, f = (n) => { let s = 0; for (let i = 0; i < n; i++) s = add(s, i) + 1; return s; }; f(3);", 2),
        ("const f = (a) => g(a) + 1, g = (a) => a.x; f({});", 0),
    ])
    func helpers(program: String, count: Int) throws {
        for (form, code) in try generatedCode(program) { #expect(helperCount(code) == count, "\(form)") }
    }

    @Test("a loop of a helper has a version with integers")
    func integerLoops() throws {
        let loops = ["s += i;", "s += i & 3;", "s = (s ^ (i & 255)) + 3;", "s = add(s, i);", "s += add(i, 1);"]
        for body in loops {
            let program = "const add = (a: number, b: number): number => a + b, f = (n) => { let s = 0; for (let i = 0; i < n; i++) \(body) return s; }; f(3);"
            for (form, code) in try generatedCode(program) {
                let start = try #require(code.firstRange(of: "L_un_"), "\(form): \(body)")
                let helper = code[start.lowerBound...].prefix(4000)
                #expect(helper.contains("Specialized "), "\(form): \(body)")
            }
        }
    }

    @Test("a loop of a helper reads a captured variable that it does not use")
    func unusedVariables() throws {
        try checkInAllModes("""
            (function () {
                let k = 5, g = (x) => x + 1;
                const unused = (n) => { let s = 0; for (let i = 0; i < n; i++) { let v = k; s = s + i; } return s; };
                const withCall = (n) => { let s = 0; for (let i = 0; i < n; i++) { let v = k; s = s + g(i); } return s; };
                const late = (n) => { let s = 0; for (let i = 0; i < n; i++) { let v = z; s = s + i; } return s; };
                let r = 0, error = '';
                for (let i = 0; i < 100; i++) r += unused(i) + withCall(i);
                k = 'a';
                r += unused(5) + withCall(5);
                try { late(1); } catch (e) { error = e.name; }
                let z = 1;
                return [r, error, late(4)].join();
            })();
            """, expected: "328375,ReferenceError,6", name: "unused.js")
    }

    @Test("tail calls of strict functions do not use the stack", arguments: ["interpreter", "JIT", "AOT with UBSan"])
    func tailCalls(mode: String) throws {
        let source = """
            (function () {
                'use strict';
                const sum = (n, m) => n < 1 ? m : sum(n - 1, m + n);
                const isEven = (n) => n < 1 ? 1 : isOdd(n - 1), isOdd = (n) => n < 1 ? 0 : isEven(n - 1);
                return [sum(9, 0.5), sum(100000, 0), isEven(9), isEven(100000)].join();
            })();
            """
        let bytecode = try JSCompiler.compile(source, moduleName: "tail.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        let loaded = try vm.loadModule(bytecode, sourceURL: "tail.js")
        if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
        #expect(vm.readString(try vm.run(loaded)) == "45.5,5000050000,0,1")
        if mode == "AOT with UBSan" {
            // `isEven` and `isOdd` have no helper: it would use the stack of C.
            #expect(helperCount(try AOTEmitter.emitCModule(bytecode)) == 1)
        }
    }
}
