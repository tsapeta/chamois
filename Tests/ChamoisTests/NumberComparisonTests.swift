import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Functions that compare a parameter with a number and then use it. After `if (n < 3)`, `n` can still be a value
// that is not a number, such as `true`. The expected string comes from Node.js.
private let comparisonsScript = #"""
    const fns = [
      (n) => { if (!(n < 3)) return -n; return n - 1; },
      (n) => { if (n < 1) return ~n; return n >> 1; },
      (n) => { if (n < 0) return n + 1; return ~n; },
      (n) => { if (!(n < 3)) return n - 1; return (n--, n); },
      (n) => { if (n < 3) return n * 2; return typeof n; },
      (n) => { if (n < 1) return n; return n++; },
      (n) => { if (!(n < 0)) return n++; return n + n; },
      (n) => { if (n < 3) return (n++, n); return n * 2; },
      (n) => { if (n < 3) return (n--, n); return n < 9; },
      (n) => { if (!(n < 1)) return n | 0; return n + 1; },
      (n) => { if (n < 0) return n >> 1; return n | 0; },
      (n) => { if (n < 3) return n < 9; return -n; },
      (n) => { if (!(n < 3)) return n === 2; return (n++, n); },
      (n) => { if (n < 1) return n + n; return n / 2; },
      (n) => { if (n < 0) return n / 2; return n; },
      (n) => { if (!(n < 3)) return typeof n; return n === 2; },
      (n) => { if (n <= 3) return -n; return n - 1; },
      (n) => { if (n <= 1) return ~n; return n >> 1; },
      (n) => { if (!(n <= 0)) return n + 1; return ~n; },
      (n) => { if (n <= 3) return n - 1; return (n--, n); },
      (n) => { if (n <= 3) return n * 2; return typeof n; },
      (n) => { if (!(n <= 1)) return n; return n++; },
      (n) => { if (n <= 0) return n++; return n + n; },
      (n) => { if (n <= 3) return (n++, n); return n * 2; },
      (n) => { if (!(n <= 3)) return (n--, n); return n < 9; },
      (n) => { if (n <= 1) return n | 0; return n + 1; },
      (n) => { if (n <= 0) return n >> 1; return n | 0; },
      (n) => { if (!(n <= 3)) return n < 9; return -n; },
      (n) => { if (n <= 3) return n === 2; return (n++, n); },
      (n) => { if (n <= 1) return n + n; return n / 2; },
      (n) => { if (!(n <= 0)) return n / 2; return n; },
      (n) => { if (n <= 3) return typeof n; return n === 2; },
      (n) => { if (n > 3) return -n; return n - 1; },
      (n) => { if (!(n > 1)) return ~n; return n >> 1; },
      (n) => { if (n > 0) return n + 1; return ~n; },
      (n) => { if (n > 3) return n - 1; return (n--, n); },
      (n) => { if (!(n > 3)) return n * 2; return typeof n; },
      (n) => { if (n > 1) return n; return n++; },
      (n) => { if (n > 0) return n++; return n + n; },
      (n) => { if (!(n > 3)) return (n++, n); return n * 2; },
      (n) => { if (n > 3) return (n--, n); return n < 9; },
      (n) => { if (n > 1) return n | 0; return n + 1; },
      (n) => { if (!(n > 0)) return n >> 1; return n | 0; },
      (n) => { if (n > 3) return n < 9; return -n; },
      (n) => { if (n > 3) return n === 2; return (n++, n); },
      (n) => { if (!(n > 1)) return n + n; return n / 2; },
      (n) => { if (n > 0) return n / 2; return n; },
      (n) => { if (n > 3) return typeof n; return n === 2; },
      (n) => { if (!(n >= 3)) return -n; return n - 1; },
      (n) => { if (n >= 1) return ~n; return n >> 1; },
      (n) => { if (n >= 0) return n + 1; return ~n; },
      (n) => { if (!(n >= 3)) return n - 1; return (n--, n); },
      (n) => { if (n >= 3) return n * 2; return typeof n; },
      (n) => { if (n >= 1) return n; return n++; },
      (n) => { if (!(n >= 0)) return n++; return n + n; },
      (n) => { if (n >= 3) return (n++, n); return n * 2; },
      (n) => { if (n >= 3) return (n--, n); return n < 9; },
      (n) => { if (!(n >= 1)) return n | 0; return n + 1; },
      (n) => { if (n >= 0) return n >> 1; return n | 0; },
      (n) => { if (n >= 3) return n < 9; return -n; },
      (n) => { if (!(n >= 3)) return n === 2; return (n++, n); },
      (n) => { if (n >= 1) return n + n; return n / 2; },
      (n) => { if (n >= 0) return n / 2; return n; },
      (n) => { if (!(n >= 3)) return typeof n; return n === 2; },
      (n) => { if (n == 3) return -n; return n - 1; },
      (n) => { if (n == 1) return ~n; return n >> 1; },
      (n) => { if (!(n == 0)) return n + 1; return ~n; },
      (n) => { if (n == 3) return n - 1; return (n--, n); },
      (n) => { if (n == 3) return n * 2; return typeof n; },
      (n) => { if (!(n == 1)) return n; return n++; },
      (n) => { if (n == 0) return n++; return n + n; },
      (n) => { if (n == 3) return (n++, n); return n * 2; },
      (n) => { if (!(n == 3)) return (n--, n); return n < 9; },
      (n) => { if (n == 1) return n | 0; return n + 1; },
      (n) => { if (n == 0) return n >> 1; return n | 0; },
      (n) => { if (!(n == 3)) return n < 9; return -n; },
      (n) => { if (n == 3) return n === 2; return (n++, n); },
      (n) => { if (n == 1) return n + n; return n / 2; },
      (n) => { if (!(n == 0)) return n / 2; return n; },
      (n) => { if (n == 3) return typeof n; return n === 2; },
      (n) => { if (n != 3) return -n; return n - 1; },
      (n) => { if (!(n != 1)) return ~n; return n >> 1; },
      (n) => { if (n != 0) return n + 1; return ~n; },
      (n) => { if (n != 3) return n - 1; return (n--, n); },
      (n) => { if (!(n != 3)) return n * 2; return typeof n; },
      (n) => { if (n != 1) return n; return n++; },
      (n) => { if (n != 0) return n++; return n + n; },
      (n) => { if (!(n != 3)) return (n++, n); return n * 2; },
      (n) => { if (n != 3) return (n--, n); return n < 9; },
      (n) => { if (n != 1) return n | 0; return n + 1; },
      (n) => { if (!(n != 0)) return n >> 1; return n | 0; },
      (n) => { if (n != 3) return n < 9; return -n; },
      (n) => { if (n != 3) return n === 2; return (n++, n); },
      (n) => { if (!(n != 1)) return n + n; return n / 2; },
      (n) => { if (n != 0) return n / 2; return n; },
      (n) => { if (n != 3) return typeof n; return n === 2; },
      (n) => { if (!(n === 3)) return -n; return n - 1; },
      (n) => { if (n === 1) return ~n; return n >> 1; },
      (n) => { if (n === 0) return n + 1; return ~n; },
      (n) => { if (!(n === 3)) return n - 1; return (n--, n); },
      (n) => { if (n === 3) return n * 2; return typeof n; },
      (n) => { if (n === 1) return n; return n++; },
      (n) => { if (!(n === 0)) return n++; return n + n; },
      (n) => { if (n === 3) return (n++, n); return n * 2; },
      (n) => { if (n === 3) return (n--, n); return n < 9; },
      (n) => { if (!(n === 1)) return n | 0; return n + 1; },
      (n) => { if (n === 0) return n >> 1; return n | 0; },
      (n) => { if (n === 3) return n < 9; return -n; },
      (n) => { if (!(n === 3)) return n === 2; return (n++, n); },
      (n) => { if (n === 1) return n + n; return n / 2; },
      (n) => { if (n === 0) return n / 2; return n; },
      (n) => { if (!(n === 3)) return typeof n; return n === 2; },
      (n) => { if (n !== 3) return -n; return n - 1; },
      (n) => { if (n !== 1) return ~n; return n >> 1; },
      (n) => { if (!(n !== 0)) return n + 1; return ~n; },
      (n) => { if (n !== 3) return n - 1; return (n--, n); },
      (n) => { if (n !== 3) return n * 2; return typeof n; },
      (n) => { if (!(n !== 1)) return n; return n++; },
      (n) => { if (n !== 0) return n++; return n + n; },
      (n) => { if (n !== 3) return (n++, n); return n * 2; },
      (n) => { if (!(n !== 3)) return (n--, n); return n < 9; },
      (n) => { if (n !== 1) return n | 0; return n + 1; },
      (n) => { if (n !== 0) return n >> 1; return n | 0; },
      (n) => { if (!(n !== 3)) return n < 9; return -n; },
      (n) => { if (n !== 3) return n === 2; return (n++, n); },
      (n) => { if (n !== 1) return n + n; return n / 2; },
      (n) => { if (!(n !== 0)) return n / 2; return n; },
      (n) => { if (n !== 3) return typeof n; return n === 2; },
      (n) => { let s = 0; for (let i = 0; i < n; i++) s += i; return s + n; },
      (n) => { if (n < 3) { const x = -n; return [x, n]; } return n; },
      (n) => { if (n < 3) if (n > 0) return -n; return n; },
      (n) => { while (n < 3) { const m = n; n++; if (n > 2) return [m, n]; } return n; },
      (n, m = n) => { if (n < 3) return m - n; if (m > 5) return -m; return m; },
    ];
    const text = (x) => Array.isArray(x) ? "[" + x.map(text).join() + "]" : typeof x === "string" ? JSON.stringify(x) : typeof x === "bigint" ? x + "n" : Object.is(x, -0) ? "-0" : String(x);
    const values = [true, false, null, undefined, "2", "x", "", 1n, 1, 2.5, -0, 7, NaN, { valueOf() { return 2; }, toString() { return "o"; } }];
    const out = [];
    for (const f of fns) {
      let line = "";
      for (let i = 0; i < 300; i++) f(i % 9);
      for (let round = 0; round < 2; round++) for (const v of values) { let r; try { r = text(f(v)); } catch (e) { r = e.name; } line += r + " "; }
      out.push(line.trimEnd());
    }
    out.join("\n");
    """#

private let comparisonsExpected = #"""
    0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 -7 NaN 1 0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 -7 NaN 1
    0 -1 -1 0 1 0 -1 TypeError 0 1 -1 3 0 1 0 -1 -1 0 1 0 -1 TypeError 0 1 -1 3 0 1
    -2 -1 -1 -1 -3 -1 -1 -2n -2 -3 -1 -8 -1 -3 -2 -1 -1 -1 -3 -1 -1 -2n -2 -3 -1 -8 -1 -3
    0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1
    2 0 0 "undefined" 4 "string" 0 TypeError 2 5 -0 "number" "number" 4 2 0 0 "undefined" 4 "string" 0 TypeError 2 5 -0 "number" "number" 4
    1 false null NaN 2 NaN "" 1n 1 2.5 -0 7 NaN 2 1 false null NaN 2 NaN "" 1n 1 2.5 -0 7 NaN 2
    1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2 1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2
    2 1 1 NaN 3 NaN 1 2n 2 3.5 1 14 NaN 3 2 1 1 NaN 3 NaN 1 2n 2 3.5 1 14 NaN 3
    0 -1 -1 false 1 false -1 0n 0 1.5 -1 true false 1 0 -1 -1 false 1 false -1 0n 0 1.5 -1 true false 1
    1 1 1 0 2 0 "1" TypeError 1 2 1 7 0 2 1 1 1 0 2 0 "1" TypeError 1 2 1 7 0 2
    1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2 1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2
    true true true NaN true NaN true true true true true -7 NaN true true true true NaN true NaN true true true true true -7 NaN true
    2 1 1 false 3 false 1 2n 2 3.5 1 false false 3 2 1 1 false 3 false 1 2n 2 3.5 1 false false 3
    0.5 0 0 NaN 1 NaN "" TypeError 0.5 1.25 -0 3.5 NaN 1 0.5 0 0 NaN 1 NaN "" TypeError 0.5 1.25 -0 3.5 NaN 1
    true false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o true false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o
    false false false "undefined" false "string" false false false false false "number" "number" false false false false "undefined" false "string" false false false false false "number" "number" false
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 6 NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 6 NaN -2
    -2 -1 -1 0 1 0 -1 -2n -2 1 -1 3 0 1 -2 -1 -1 0 1 0 -1 -2n -2 1 -1 3 0 1
    2 -1 -1 NaN "21" "x1" -1 TypeError 2 3.5 -1 8 NaN 3 2 -1 -1 NaN "21" "x1" -1 TypeError 2 3.5 -1 8 NaN 3
    0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1
    2 0 0 "undefined" 4 "string" 0 TypeError 2 5 -0 "number" "number" 4 2 0 0 "undefined" 4 "string" 0 TypeError 2 5 -0 "number" "number" 4
    1 0 0 undefined "2" "x" 0 1n 1 2.5 -0 7 NaN o 1 0 0 undefined "2" "x" 0 1n 1 2.5 -0 7 NaN o
    2 0 0 NaN "22" "xx" 0 2n 2 5 -0 14 NaN 4 2 0 0 NaN "22" "xx" 0 2n 2 5 -0 14 NaN 4
    2 1 1 NaN 3 NaN 1 2n 2 3.5 1 14 NaN 3 2 1 1 NaN 3 NaN 1 2n 2 3.5 1 14 NaN 3
    true true true NaN true NaN true true true true true 6 NaN true true true true NaN true NaN true true true true true 6 NaN true
    1 0 0 NaN "21" "x1" 0 TypeError 1 3.5 0 8 NaN 3 1 0 0 NaN "21" "x1" 0 TypeError 1 3.5 0 8 NaN 3
    1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2 1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2
    -1 -0 -0 false -2 false -0 -1n -1 -2.5 0 true false -2 -1 -0 -0 false -2 false -0 -1n -1 -2.5 0 true false -2
    false false false NaN false NaN false false false false false 8 NaN false false false false NaN false NaN false false false false false 8 NaN false
    2 0 0 NaN 1 NaN "" 2n 2 1.25 -0 3.5 NaN 1 2 0 0 NaN 1 NaN "" 2n 2 1.25 -0 3.5 NaN 1
    0.5 false null NaN 1 NaN "" TypeError 0.5 1.25 -0 3.5 NaN 1 0.5 false null NaN 1 NaN "" TypeError 0.5 1.25 -0 3.5 NaN 1
    "boolean" "boolean" "object" false "string" false "string" "bigint" "number" "number" "number" false false "object" "boolean" "boolean" "object" false "string" false "string" "bigint" "number" "number" "number" false false "object"
    0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 -7 NaN 1 0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 -7 NaN 1
    -2 -1 -1 -1 1 -1 -1 -2n -2 1 -1 3 -1 1 -2 -1 -1 -1 1 -1 -1 -2n -2 1 -1 3 -1 1
    2 -1 -1 -1 "21" -1 -1 TypeError 2 3.5 -1 8 -1 3 2 -1 -1 -1 "21" -1 -1 TypeError 2 3.5 -1 8 -1 3
    0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1
    2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 "number" NaN 4 2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 "number" NaN 4
    1 0 0 NaN "2" NaN 0 1n 1 2.5 -0 7 NaN o 1 0 0 NaN "2" NaN 0 1n 1 2.5 -0 7 NaN o
    1 0 0 NaN 2 "xx" "" 1n 1 2.5 -0 7 NaN 2 1 0 0 NaN 2 "xx" "" 1n 1 2.5 -0 7 NaN 2
    2 1 1 NaN 3 NaN 1 2n 2 3.5 1 14 NaN 3 2 1 1 NaN 3 NaN 1 2n 2 3.5 1 14 NaN 3
    true true true false true false true true true true true 6 false true true true true false true false true true true true true 6 false true
    2 1 1 NaN 2 "x1" "1" TypeError 2 2 1 7 NaN 2 2 1 1 NaN 2 "x1" "1" TypeError 2 2 1 7 NaN 2
    1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2 1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 true NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 true NaN -2
    2 1 1 NaN 3 NaN 1 2n 2 3.5 1 false NaN 3 2 1 1 NaN 3 NaN 1 2n 2 3.5 1 false NaN 3
    2 0 0 NaN 1 "xx" "" 2n 2 1.25 -0 3.5 NaN 1 2 0 0 NaN 1 "xx" "" 2n 2 1.25 -0 3.5 NaN 1
    0.5 false null undefined 1 "x" "" TypeError 0.5 1.25 -0 3.5 NaN 1 0.5 false null undefined 1 "x" "" TypeError 0.5 1.25 -0 3.5 NaN 1
    false false false false false false false false false false false "number" false false false false false false false false false false false false false "number" false false
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 6 NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 6 NaN -2
    -2 0 0 0 -3 0 0 -2n -2 -3 0 -8 0 -3 -2 0 0 0 -3 0 0 -2n -2 -3 0 -8 0 -3
    2 1 1 -1 "21" -1 "1" TypeError 2 3.5 1 8 -1 3 2 1 1 -1 "21" -1 "1" TypeError 2 3.5 1 8 -1 3
    0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1
    "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" 14 "number" "object" "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" 14 "number" "object"
    true 0 0 NaN "2" NaN 0 1n 1 2.5 -0 7 NaN o true 0 0 NaN "2" NaN 0 1n 1 2.5 -0 7 NaN o
    2 0 0 NaN "22" NaN "" 2n 2 5 -0 14 NaN 4 2 0 0 NaN "22" NaN "" 2n 2 5 -0 14 NaN 4
    2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 8 NaN 4 2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 8 NaN 4
    true true true false true false true true true true true 6 false true true true true false true false true true true true true 6 false true
    2 0 0 0 "21" 0 0 TypeError 2 3.5 0 8 0 3 2 0 0 0 "21" 0 0 TypeError 2 3.5 0 8 0 3
    0 0 0 0 1 0 0 TypeError 0 1 0 3 0 1 0 0 0 0 1 0 0 TypeError 0 1 0 3 0 1
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 true NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 true NaN -2
    false false false false false false false false false false false 8 false false false false false false false false false false false false false 8 false false
    2 0 0 NaN "22" NaN 0 2n 2 5 -0 14 NaN 4 2 0 0 NaN "22" NaN 0 2n 2 5 -0 14 NaN 4
    0.5 0 0 undefined 1 "x" 0 TypeError 0.5 1.25 -0 3.5 NaN 1 0.5 0 0 undefined 1 "x" 0 TypeError 0.5 1.25 -0 3.5 NaN 1
    "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" false "number" "object" "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" false "number" "object"
    0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1
    -2 0 0 0 1 0 0 -2n -2 1 0 3 0 1 -2 0 0 0 1 0 0 -2n -2 1 0 3 0 1
    2 -1 1 NaN "21" "x1" -1 TypeError 2 3.5 -1 8 NaN 3 2 -1 1 NaN "21" "x1" -1 TypeError 2 3.5 -1 8 NaN 3
    0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1
    "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object" "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object"
    1 false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o 1 false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o
    2 0 0 NaN "22" "xx" 0 2n 2 5 -0 14 NaN 4 2 0 0 NaN "22" "xx" 0 2n 2 5 -0 14 NaN 4
    2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 14 NaN 4 2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 14 NaN 4
    0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1
    1 1 1 NaN "21" "x1" "1" TypeError 1 3.5 1 8 NaN 3 1 1 1 NaN "21" "x1" "1" TypeError 1 3.5 1 8 NaN 3
    1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2 1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2
    true true true false true false true true true true true true false true true true true false true false true true true true true true false true
    2 1 1 NaN 3 NaN 1 2n 2 3.5 1 8 NaN 3 2 1 1 NaN 3 NaN 1 2n 2 3.5 1 8 NaN 3
    2 0 0 NaN 1 NaN 0 2n 2 1.25 -0 3.5 NaN 1 2 0 0 NaN 1 NaN 0 2n 2 1.25 -0 3.5 NaN 1
    0.5 false 0 NaN 1 NaN "" TypeError 0.5 1.25 -0 3.5 NaN 1 0.5 false 0 NaN 1 NaN "" TypeError 0.5 1.25 -0 3.5 NaN 1
    false false false false false false false false false false false false false false false false false false false false false false false false false false false false
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2
    -2 0 0 0 1 0 0 -2n -2 1 0 3 0 1 -2 0 0 0 1 0 0 -2n -2 1 0 3 0 1
    2 -1 1 NaN "21" "x1" -1 TypeError 2 3.5 -1 8 NaN 3 2 -1 1 NaN "21" "x1" -1 TypeError 2 3.5 -1 8 NaN 3
    0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1
    "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object" "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object"
    1 false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o 1 false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o
    1 0 0 NaN 2 NaN "" 1n 1 2.5 -0 7 NaN 2 1 0 0 NaN 2 NaN "" 1n 1 2.5 -0 7 NaN 2
    2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 14 NaN 4 2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 14 NaN 4
    0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 0n 0 1.5 -1 6 NaN 1
    2 0 0 0 2 0 0 TypeError 2 2 0 7 0 2 2 0 0 0 2 0 0 TypeError 2 2 0 7 0 2
    1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2 1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2
    true true true false true false true true true true true true false true true true true false true false true true true true true true false true
    false false false false false false false false false false false false false false false false false false false false false false false false false false false false
    2 0 0 NaN 1 NaN 0 2n 2 1.25 -0 3.5 NaN 1 2 0 0 NaN 1 NaN 0 2n 2 1.25 -0 3.5 NaN 1
    0.5 false 0 NaN 1 NaN "" TypeError 0.5 1.25 -0 3.5 NaN 1 0.5 false 0 NaN 1 NaN "" TypeError 0.5 1.25 -0 3.5 NaN 1
    "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object" "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object"
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2
    0 0 0 0 1 0 0 TypeError -2 1 0 3 0 1 0 0 0 0 1 0 0 TypeError -2 1 0 3 0 1
    -2 -1 -1 -1 -3 -1 -1 -2n -2 -3 1 -8 -1 -3 -2 -1 -1 -1 -3 -1 -1 -2n -2 -3 1 -8 -1 -3
    0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1
    "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object" "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object"
    1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2 1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2
    1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2 1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2
    2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 14 NaN 4 2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 14 NaN 4
    true true true false true false true true true true true true false true true true true false true false true true true true true true false true
    1 0 0 0 2 0 0 TypeError 2 2 0 7 0 2 1 0 0 0 2 0 0 TypeError 2 2 0 7 0 2
    1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2 1 0 0 0 2 0 0 TypeError 1 2 0 7 0 2
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2
    false false false false false false false false false false false false false false false false false false false false false false false false false false false false
    0.5 0 0 NaN 1 NaN 0 TypeError 2 1.25 -0 3.5 NaN 1 0.5 0 0 NaN 1 NaN 0 TypeError 2 1.25 -0 3.5 NaN 1
    true false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o true false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o
    "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object" "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object"
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2
    -2 -1 -1 -1 -3 -1 -1 -2n 0 -3 -1 -8 -1 -3 -2 -1 -1 -1 -3 -1 -1 -2n 0 -3 -1 -8 -1 -3
    -2 -1 -1 -1 -3 -1 -1 -2n -2 -3 1 -8 -1 -3 -2 -1 -1 -1 -3 -1 -1 -2n -2 -3 1 -8 -1 -3
    0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1 0 -1 -1 NaN 1 NaN -1 TypeError 0 1.5 -1 6 NaN 1
    2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 14 NaN 4 2 0 0 NaN 4 NaN 0 TypeError 2 5 -0 14 NaN 4
    1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2 1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2
    1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2 1 0 0 NaN 2 NaN 0 1n 1 2.5 -0 7 NaN 2
    2 1 1 NaN 3 NaN 1 2n 2 3.5 1 8 NaN 3 2 1 1 NaN 3 NaN 1 2n 2 3.5 1 8 NaN 3
    true true true false true false true true true true true true false true true true true false true false true true true true true true false true
    1 0 0 0 2 0 0 TypeError 2 2 0 7 0 2 1 0 0 0 2 0 0 TypeError 2 2 0 7 0 2
    0 0 0 0 1 0 0 TypeError 0 1 0 3 0 1 0 0 0 0 1 0 0 TypeError 0 1 0 3 0 1
    -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2 -1 -0 -0 NaN -2 NaN -0 -1n -1 -2.5 0 -7 NaN -2
    false false false false false false false false false false false false false false false false false false false false false false false false false false false false
    2 0 0 NaN "22" "xx" "" 2n 0.5 5 -0 14 NaN 4 2 0 0 NaN "22" "xx" "" 2n 0.5 5 -0 14 NaN 4
    true false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o true false null undefined "2" "x" "" 1n 1 2.5 -0 7 NaN o
    "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object" "boolean" "boolean" "object" "undefined" "string" "string" "string" "bigint" "number" "number" "number" "number" "number" "object"
    1 0 0 NaN "12" "0x" "0" TypeError 1 5.5 0 28 NaN 3 1 0 0 NaN "12" "0x" "0" TypeError 1 5.5 0 28 NaN 3
    [-1,true] [-0,false] [-0,null] undefined [-2,"2"] "x" [-0,""] [-1n,1n] [-1,1] [-2.5,2.5] [0,-0] 7 NaN [-2,o] [-1,true] [-0,false] [-0,null] undefined [-2,"2"] "x" [-0,""] [-1n,1n] [-1,1] [-2.5,2.5] [0,-0] 7 NaN [-2,o]
    -1 false null undefined -2 "x" "" -1n -1 -2.5 -0 7 NaN -2 -1 false null undefined -2 "x" "" -1n -1 -2.5 -0 7 NaN -2
    [2,3] [2,3] [2,3] undefined ["2",3] "x" [2,3] [2n,3n] [2,3] [2.5,3.5] [2,3] 7 NaN [o,3] [2,3] [2,3] [2,3] undefined ["2",3] "x" [2,3] [2n,3n] [2,3] [2.5,3.5] [2,3] 7 NaN [o,3]
    0 0 0 undefined 0 "x" 0 0n 0 0 0 -7 NaN 0 0 0 0 undefined 0 "x" 0 0n 0 0 0 -7 NaN 0
    """#

@Suite("Number Comparisons")
struct NumberComparisonTests {
    @Test("values after a comparison with a number match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func comparisons(mode: String) throws {
        let bytecode = try JSCompiler.compile(comparisonsScript, moduleName: "comparisons.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "comparisons.js")
                : try vm.loadModule(bytecode, sourceURL: "comparisons.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let result = vm.readString(try vm.run(loaded))
            let difference = textDifference(result, comparisonsExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
