import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Recursive functions with number parameters, which AOT code can run without frames (LLP 0004, Fast Leaf and Typed
// AOT). The functions f0 to f35 are random. The expected string comes from Node.js.
private let recursiveFunctionsScript = #"""
    function fib(n) { if (n <= 1) return n; return fib(n - 1) + fib(n - 2); }
    function sum(n) { if (n < 1) return 0; return n + sum(n - 1); }
    function gap(n) { if (n <= 32767) return n; return gap(n - 32767) - 1; }
    function minus(n) { if (n <= 0) return -n; return minus(n - 1); }
    function sign(n) { if (n <= 0) return n; return -sign(n - 1); }
    function zero(n) { if (n <= 0) return 0; return 0 - zero(n - 1); }
    function even(n) { if (n <= 0) return n === 0; return even(n - 2); }
    function flip(n) { if (n < 1) return false; return !flip(n - 1); }
    function mixed(n) { if (n <= 1) return n; if (n === 5) return n > 2; return mixed(n - 1); }
    function nothing(n) { if (n <= 2) return; return nothing(n - 1); }
    function noReturn(n) { if (n <= 2) return n; noReturn(n - 1); }
    function bits(n) { if (n <= 2) return n & 1; return (bits(n - 1) << 1) ^ n; }
    function isUndefined(n) { if (n <= 2) return n === undefined; return isUndefined(n - 1); }
    function pair(n, m) { if (n <= 0) return m; return pair(n - 1, m + n); }
    function pairTest(n, m) { if (n <= 0) return m > 3; return pairTest(n - 1, m + 1); }
    function up(n) { if (n <= 1) return n; let x = n; const y = x++; return x + y + up(n - 1); }
    function other(n) { return fib(n) + sum(n); }
    function changed(n) { if (n <= 1) return n; return changed(n - 1) + 1; }
    function f0(n) {
      if (n < 1) { let q = n; q++; return q; }
      let x = 1 - n;
      x = x++ + 1;
      return 1 + n + f0(n - 1);
    }
    function f1(n) {
      if (n < 1) return n;
      let x = n;
      f1(n - 1);
    }
    function f2(n,m) {
      if (n <= 3) return 1 + m;
      return n === f2(n - 3, n);
    }
    function f3(n,m) {
      if (n < 3) return 1 + n;
      return -n;
    }
    function f4(n) {
      if (n <= 5) return (n, n);
      for (let i = 0; i < 3; i++) { n += 0; }
      return (f4(n - 3) + (n | n)) - f4(n - 3);
    }
    function f5(n,m) {
      if (n < 2) return 1;
      if (2 - 2) return 0;
      return m - m;
    }
    function f6(n) {
      if (n <= 0) return n;
      if (2 === n) return 1;
      let x = f6(n - 1) + n;
      for (let i = 0; i < 3; i++) { x += i; }
      return f6(n - 1) + f6(n - 1);
    }
    function f7(n) {
      if (n <= 1) return (-3);
      let x = (32767 % n);
      f7(n - 2);
    }
    function f8(n,m) {
      if (n <= 5) return (-3);
      if ((2 >>> n)) return (m + 2);
      let x = null;
      f8(n - 3, n);
    }
    function f9(n,m) {
      if (n < 3) return -n;
      return 1 + m - f9(n - 1, m + 1);
    }
    function f10(n) {
      if (n <= 5) { let q = (-3); q++; return q; }
      f10(n - 2);
    }
    function f11(n,m) {
      if (n <= 1) return (!m);
      return (-true);
    }
    function f12(n) {
      if (n < 0) { let q = (n - n); q++; return q; }
      return n;
    }
    function f13(n) {
      if (n <= 3) { let q = (3 ^ (-1)); q++; return q; }
      return (false | (n == n ? n : n));
    }
    function f14(n) {
      if (n <= 0) return ((-1) << n);
      return n < f14(n - 1);
    }
    function f15(n) {
      if (n < 0) return n;
      let x = n;
      return n;
    }
    function f16(n) {
      if (n <= 2) return 0.5;
      return n + f16(n - 3);
    }
    function f17(n,m) {
      if (n <= 1) return 2 + m;
      return m;
    }
    function f18(n) {
      if (n <= 2) return (!2);
      if ((n & n)) return (n * n);
      let x = (n < (n, n) ? n : true);
      x -= n;
      f18(n - 2);
    }
    function f19(n,m) {
      if (n <= 0) return (-5);
      for (let i = 0; i < 3; i++) { n += 0; }
      return undefined;
    }
    function f20(n) {
      if (n < 2) return (n ^ 5);
      if (n) return (n * n);
      return (!(n * n));
    }
    function f21(n) {
      if (n < 5) return (n != n ? (-3) : 1);
      if (Math.max(n, n)) return (n >>> n);
      let x = n;
      x = x++ + 1;
      return (n << (x + x));
    }
    function f22(n) {
      if (n < 5) return (0 == n ? n : n);
      return (n < undefined);
    }
    function f23(n) {
      if (n <= 5) return 1;
      if (n) return n;
      return n === f23(n - 3);
    }
    function f24(n) {
      if (n <= 5) { let q = -2; q++; return q; }
      let x = 1 + 1;
      x -= n;
      return f24(n - 2) - f24(n - 2);
    }
    function f25(n) {
      if (n < 2) { let q = -n; q++; return q; }
      let x = n - 0;
      x = x++ + 1;
      return n - 1 === f25(n - 1);
    }
    function f26(n) {
      if (n <= 2) return 0 !== 0;
      if (n) return 1;
      return n === 1 + f26(n - 1);
    }
    function f27(n) {
      if (n <= 3) return n;
      return (undefined ^ n) < f27(n - 1);
    }
    function f28(n,m) {
      if (n < 5) return n;
      return n - m;
    }
    function f29(n) {
      if (n < 2) return n;
      return (!(32767 == n ? 0.5 : (-3)));
    }
    function f30(n) {
      if (n < 5) return n;
      f30(n - 1);
    }
    function f31(n) {
      if (n <= 1) return 2;
      return n - f31(n - 1);
    }
    function f32(n,m) {
      if (n < 1) { let q = m; q++; return q; }
      return f32(n - 3, m) - f32(n - 3, m);
    }
    function f33(n) {
      if (n < 0) { let q = 2 - n; q++; return q; }
      return n + 0 + f33(n - 1);
    }
    function f34(n) {
      if (n < 1) return n;
      let x = -0;
      x -= n;
      return x - 1;
    }
    function f35(n) {
      if (n < 0) return 2 + n;
      return n;
    }
    const out = [];
    const text = (x) => typeof x === "number" ? (Object.is(x, -0) ? "-0" : String(x)) : typeof x === "boolean" ? String(x) : typeof x + ":" + String(x);
    const safe = (g) => { try { return text(g()); } catch (e) { return e.name; } };
    const V = [-0, 0, 1, 2, 3, 4, 5, 6.5, 8, 11, -1, -7, NaN, 0.1, 40, 36, true, undefined, null, "4", {}];
    const W = [-0, 0, 1, 2, 5, 9, 20, -3, 2.5, -0.5, "7", true, null, undefined, NaN];
    for (const f of [fib, sum, gap, minus, sign, zero, even, flip, mixed, nothing, noReturn, bits, isUndefined, pair, pairTest, up, other, changed]) out.push(f.name + " " + W.map((v) => safe(() => f(v, 1))).join() + " " + W.map((v) => safe(() => [v].map(f)[0])).join());
    out.push([fib(22), fib(23.5), sum(33), sum(34), sum(35), sum(200), sum(249), sum(250), sum(251), gap(32768), gap(-32768), gap(-32769), gap(200000), gap(-2147483649), gap(1e300 * 0)].map(text).join());
    out.push([minus(5), sign(5), sign(4), zero(4), even(8), even(7), flip(5), mixed(9), nothing(4), noReturn(2), noReturn(3), bits(9), isUndefined(1), pair(9, 1), pairTest(3, 0), pairTest(4, 0), up(5), other(10)].map(text).join());
    { let s = 0; for (let i = 0; i < 40; i++) s += fib(i % 15) + (even(i) ? 1 : 0) + sum(i); out.push(s); }
    { const old = changed; const a = [old(6), changed(6)]; changed = (n) => 100; a.push(old(6), changed(6), [6, 1].map(old)); changed = old; a.push(old(6), changed(6)); out.push(a.join()); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f0 " + vs.map(v => safe(() => f0(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f0)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f0(7, 2)) + " " + safe(() => f0(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f1 " + vs.map(v => safe(() => f1(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f1)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f1(7, 2)) + " " + safe(() => f1(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f2 " + vs.map(v => safe(() => f2(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f2)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f2(7, 2)) + " " + safe(() => f2(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f3 " + vs.map(v => safe(() => f3(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f3)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f3(7, 2)) + " " + safe(() => f3(-0, -0))); }
    { const vs = V.filter(v => false || !(Number(v) > 12)); out.push("f4 " + vs.map(v => safe(() => f4(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f4)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f4(7, 2)) + " " + safe(() => f4(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f5 " + vs.map(v => safe(() => f5(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f5)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f5(7, 2)) + " " + safe(() => f5(-0, -0))); }
    { const vs = V.filter(v => false || !(Number(v) > 6)); out.push("f6 " + vs.map(v => safe(() => f6(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f6)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f6(7, 2)) + " " + safe(() => f6(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f7 " + vs.map(v => safe(() => f7(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f7)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f7(7, 2)) + " " + safe(() => f7(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f8 " + vs.map(v => safe(() => f8(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f8)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f8(7, 2)) + " " + safe(() => f8(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f9 " + vs.map(v => safe(() => f9(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f9)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f9(7, 2)) + " " + safe(() => f9(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f10 " + vs.map(v => safe(() => f10(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f10)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f10(7, 2)) + " " + safe(() => f10(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f11 " + vs.map(v => safe(() => f11(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f11)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f11(7, 2)) + " " + safe(() => f11(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f12 " + vs.map(v => safe(() => f12(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f12)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f12(7, 2)) + " " + safe(() => f12(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f13 " + vs.map(v => safe(() => f13(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f13)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f13(7, 2)) + " " + safe(() => f13(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f14 " + vs.map(v => safe(() => f14(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f14)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f14(7, 2)) + " " + safe(() => f14(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f15 " + vs.map(v => safe(() => f15(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f15)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f15(7, 2)) + " " + safe(() => f15(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f16 " + vs.map(v => safe(() => f16(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f16)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f16(7, 2)) + " " + safe(() => f16(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f17 " + vs.map(v => safe(() => f17(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f17)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f17(7, 2)) + " " + safe(() => f17(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f18 " + vs.map(v => safe(() => f18(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f18)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f18(7, 2)) + " " + safe(() => f18(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f19 " + vs.map(v => safe(() => f19(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f19)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f19(7, 2)) + " " + safe(() => f19(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f20 " + vs.map(v => safe(() => f20(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f20)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f20(7, 2)) + " " + safe(() => f20(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f21 " + vs.map(v => safe(() => f21(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f21)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f21(7, 2)) + " " + safe(() => f21(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f22 " + vs.map(v => safe(() => f22(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f22)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f22(7, 2)) + " " + safe(() => f22(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f23 " + vs.map(v => safe(() => f23(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f23)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f23(7, 2)) + " " + safe(() => f23(-0, -0))); }
    { const vs = V.filter(v => false || !(Number(v) > 12)); out.push("f24 " + vs.map(v => safe(() => f24(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f24)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f24(7, 2)) + " " + safe(() => f24(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f25 " + vs.map(v => safe(() => f25(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f25)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f25(7, 2)) + " " + safe(() => f25(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f26 " + vs.map(v => safe(() => f26(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f26)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f26(7, 2)) + " " + safe(() => f26(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f27 " + vs.map(v => safe(() => f27(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f27)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f27(7, 2)) + " " + safe(() => f27(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f28 " + vs.map(v => safe(() => f28(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f28)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f28(7, 2)) + " " + safe(() => f28(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f29 " + vs.map(v => safe(() => f29(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f29)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f29(7, 2)) + " " + safe(() => f29(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f30 " + vs.map(v => safe(() => f30(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f30)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f30(7, 2)) + " " + safe(() => f30(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f31 " + vs.map(v => safe(() => f31(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f31)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f31(7, 2)) + " " + safe(() => f31(-0, -0))); }
    { const vs = V.filter(v => false || !(Number(v) > 12)); out.push("f32 " + vs.map(v => safe(() => f32(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f32)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f32(7, 2)) + " " + safe(() => f32(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f33 " + vs.map(v => safe(() => f33(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f33)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f33(7, 2)) + " " + safe(() => f33(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f34 " + vs.map(v => safe(() => f34(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f34)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f34(7, 2)) + " " + safe(() => f34(-0, -0))); }
    { const vs = V.filter(v => true || !(Number(v) > 12)); out.push("f35 " + vs.map(v => safe(() => f35(v, 3))).join() + " " + vs.map(v => { try { return text([v].map(f35)[0]); } catch (e) { return e.name; } }).join() + " " + safe(() => f35(7, 2)) + " " + safe(() => f35(-0, -0))); }
    out.join("\n");
    """#

private let recursiveFunctionsExpected = #"""
    fib -0,0,1,1,5,34,6765,-3,0.5,-0.5,13,true,object:null,RangeError,RangeError -0,0,1,1,5,34,6765,-3,0.5,-0.5,13,true,object:null,RangeError,RangeError
    sum 0,0,1,3,15,45,210,0,4,0,string:721,1,0,RangeError,RangeError 0,0,1,3,15,45,210,0,4,0,string:721,1,0,RangeError,RangeError
    gap -0,0,1,2,5,9,20,-3,2.5,-0.5,string:7,true,object:null,RangeError,RangeError -0,0,1,2,5,9,20,-3,2.5,-0.5,string:7,true,object:null,RangeError,RangeError
    minus 0,-0,-0,-0,-0,-0,-0,3,0.5,0.5,-0,-0,-0,RangeError,RangeError 0,-0,-0,-0,-0,-0,-0,3,0.5,0.5,-0,-0,-0,RangeError,RangeError
    sign -0,0,-0,0,-0,-0,0,-3,0.5,-0.5,-0,-0,object:null,RangeError,RangeError -0,0,-0,0,-0,-0,0,-3,0.5,-0.5,-0,-0,object:null,RangeError,RangeError
    zero 0,0,0,0,0,0,0,0,0,0,0,0,0,RangeError,RangeError 0,0,0,0,0,0,0,0,0,0,0,0,0,RangeError,RangeError
    even true,true,false,true,false,false,true,false,false,false,false,false,false,RangeError,RangeError true,true,false,true,false,false,true,false,false,false,false,false,false,RangeError,RangeError
    flip false,false,true,false,true,true,false,false,false,false,true,true,false,RangeError,RangeError false,false,true,false,true,true,false,false,false,false,true,true,false,RangeError,RangeError
    mixed -0,0,1,1,true,true,true,-3,0.5,-0.5,true,true,object:null,RangeError,RangeError -0,0,1,1,true,true,true,-3,0.5,-0.5,true,true,object:null,RangeError,RangeError
    nothing undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,RangeError,RangeError undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,RangeError,RangeError
    noReturn -0,0,1,2,undefined:undefined,undefined:undefined,undefined:undefined,-3,undefined:undefined,-0.5,undefined:undefined,true,object:null,RangeError,RangeError -0,0,1,2,undefined:undefined,undefined:undefined,undefined:undefined,-3,undefined:undefined,-0.5,undefined:undefined,true,object:null,RangeError,RangeError
    bits 0,0,1,0,1,37,73490,1,0,0,15,1,0,RangeError,RangeError 0,0,1,0,1,37,73490,1,0,0,15,1,0,RangeError,RangeError
    isUndefined false,false,false,false,false,false,false,false,false,false,false,false,false,RangeError,RangeError false,false,false,false,false,false,false,false,false,false,false,false,false,RangeError,RangeError
    pair 1,1,2,4,16,46,211,1,5.5,1,string:17654321,2,1,RangeError,RangeError 0,0,1,3,15,45,210,0,4.5,0,string:07654321,1,0,RangeError,RangeError
    pairTest false,false,false,false,true,true,true,false,true,false,true,false,false,RangeError,RangeError false,false,false,false,true,true,true,false,false,false,true,false,false,RangeError,RangeError
    up -0,0,1,6,33,97,438,-3,10.5,-0.5,61,true,object:null,RangeError,RangeError -0,0,1,6,33,97,438,-3,10.5,-0.5,61,true,object:null,RangeError,RangeError
    other 0,0,2,4,20,79,6975,-3,4.5,-0.5,string:13721,2,0,RangeError,RangeError 0,0,2,4,20,79,6975,-3,4.5,-0.5,string:13721,2,0,RangeError,RangeError
    changed -0,0,1,2,5,9,20,-3,2.5,-0.5,7,true,object:null,RangeError,RangeError -0,0,1,2,5,9,20,-3,2.5,-0.5,7,true,object:null,RangeError,RangeError
    17711,8855.5,561,595,630,20100,31125,31375,31626,0,-32768,-32769,3392,-2147483649,0
    -0,-0,0,0,true,false,true,true,undefined:undefined,2,undefined:undefined,37,false,46,false,true,33,110
    12740
    6,6,101,100,101,1,6,6
    f0 1,1,3,6,10,15,21,31.5,45,78,0,-6,RangeError,1.1,861,703,3,RangeError,1,string:1410,RangeError 1,1,3,6,10,15,21,31.5,45,78,0,-6,RangeError,1.1,861,703,3,RangeError,1,string:1410,RangeError 36 1
    f1 -0,0,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-1,-7,RangeError,0.1,undefined:undefined,undefined:undefined,undefined:undefined,RangeError,object:null,undefined:undefined,RangeError -0,0,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-1,-7,RangeError,0.1,undefined:undefined,undefined:undefined,undefined:undefined,RangeError,object:null,undefined:undefined,RangeError undefined:undefined -0
    f2 4,4,4,4,4,false,false,false,false,false,4,4,RangeError,4,false,false,4,RangeError,4,false,RangeError 1,1,1,1,1,false,false,false,false,false,1,1,RangeError,1,false,false,1,RangeError,1,false,RangeError false 1
    f3 1,1,2,3,-3,-4,-5,-6.5,-8,-11,0,-6,NaN,1.1,-40,-36,2,NaN,1,-4,NaN 1,1,2,3,-3,-4,-5,-6.5,-8,-11,0,-6,NaN,1.1,-40,-36,2,NaN,1,-4,NaN -7 1
    f4 -0,0,1,2,3,4,5,6,8,11,-1,-7,RangeError,0.1,true,RangeError,object:null,string:4,RangeError -0,0,1,2,3,4,5,6,8,11,-1,-7,RangeError,0.1,true,RangeError,object:null,string:4,RangeError 7 -0
    f5 1,1,1,0,0,0,0,0,0,0,1,1,0,1,0,0,1,0,1,0,0 1,1,1,0,0,0,0,0,0,0,1,1,0,1,0,0,1,0,1,0,0 0 1
    f6 -0,0,0,1,2,4,8,-1,-7,RangeError,-1.8,0,RangeError,object:null,4,RangeError -0,0,0,1,2,4,8,-1,-7,RangeError,-1.8,0,RangeError,object:null,4,RangeError 32 -0
    f7 -3,-3,-3,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-3,-3,RangeError,-3,undefined:undefined,undefined:undefined,-3,RangeError,-3,undefined:undefined,RangeError -3,-3,-3,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-3,-3,RangeError,-3,undefined:undefined,undefined:undefined,-3,RangeError,-3,undefined:undefined,RangeError undefined:undefined -3
    f8 -3,-3,-3,-3,-3,-3,-3,undefined:undefined,undefined:undefined,undefined:undefined,-3,-3,5,-3,undefined:undefined,undefined:undefined,-3,5,-3,-3,5 -3,-3,-3,-3,-3,-3,-3,undefined:undefined,undefined:undefined,undefined:undefined,-3,-3,2,-3,undefined:undefined,undefined:undefined,-3,2,-3,-3,2 undefined:undefined -3
    f9 0,-0,-1,-2,6,-3,7,-4.5,-5,10,1,7,RangeError,-0.1,-21,-19,-1,RangeError,-0,-3,RangeError 0,-0,-1,-2,3,-3,4,-4.5,-5,7,1,7,RangeError,-0.1,-21,-19,-1,RangeError,-0,-3,RangeError 7 0
    f10 -2,-2,-2,-2,-2,-2,-2,undefined:undefined,undefined:undefined,undefined:undefined,-2,-2,RangeError,-2,undefined:undefined,undefined:undefined,-2,RangeError,-2,-2,RangeError -2,-2,-2,-2,-2,-2,-2,undefined:undefined,undefined:undefined,undefined:undefined,-2,-2,RangeError,-2,undefined:undefined,undefined:undefined,-2,RangeError,-2,-2,RangeError undefined:undefined -2
    f11 false,false,false,-1,-1,-1,-1,-1,-1,-1,false,false,-1,false,-1,-1,false,-1,false,-1,-1 true,true,true,-1,-1,-1,-1,-1,-1,-1,true,true,-1,true,-1,-1,true,-1,true,-1,-1 -1 true
    f12 -0,0,1,2,3,4,5,6.5,8,11,1,1,NaN,0.1,40,36,true,undefined:undefined,object:null,string:4,object:[object Object] -0,0,1,2,3,4,5,6.5,8,11,1,1,NaN,0.1,40,36,true,undefined:undefined,object:null,string:4,object:[object Object] 7 -0
    f13 -3,-3,-3,-3,-3,4,5,6,8,11,-3,-3,0,-3,40,36,-3,0,-3,4,0 -3,-3,-3,-3,-3,4,5,6,8,11,-3,-3,0,-3,40,36,-3,0,-3,4,0 7 -3
    f14 -1,-1,false,false,false,false,false,false,false,false,-2147483648,-33554432,RangeError,false,false,false,false,RangeError,-1,false,RangeError -1,-1,false,false,false,false,false,false,false,false,-2147483648,-33554432,RangeError,false,false,false,false,RangeError,-1,false,RangeError false -1
    f15 -0,0,1,2,3,4,5,6.5,8,11,-1,-7,NaN,0.1,40,36,true,undefined:undefined,object:null,string:4,object:[object Object] -0,0,1,2,3,4,5,6.5,8,11,-1,-7,NaN,0.1,40,36,true,undefined:undefined,object:null,string:4,object:[object Object] 7 -0
    f16 0.5,0.5,0.5,0.5,3.5,4.5,5.5,10.5,13.5,24.5,0.5,0.5,RangeError,0.5,286.5,234.5,0.5,RangeError,0.5,string:40.5,RangeError 0.5,0.5,0.5,0.5,3.5,4.5,5.5,10.5,13.5,24.5,0.5,0.5,RangeError,0.5,286.5,234.5,0.5,RangeError,0.5,string:40.5,RangeError 11.5 0.5
    f17 5,5,5,3,3,3,3,3,3,3,5,5,3,5,3,3,5,3,5,3,3 2,2,2,0,0,0,0,0,0,0,2,2,0,2,0,0,2,0,2,0,0 2 2
    f18 false,false,false,false,9,16,25,42.25,64,121,false,false,RangeError,false,1600,1296,false,RangeError,false,16,RangeError false,false,false,false,9,16,25,42.25,64,121,false,false,RangeError,false,1600,1296,false,RangeError,false,16,RangeError 49 false
    f19 -5,-5,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-5,-5,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-5,undefined:undefined,undefined:undefined -5,-5,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-5,-5,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-5,undefined:undefined,undefined:undefined undefined:undefined -5
    f20 5,5,4,4,9,16,25,42.25,64,121,-6,-4,true,5,1600,1296,4,true,5,16,NaN 5,5,4,4,9,16,25,42.25,64,121,-6,-4,true,5,1600,1296,4,true,5,16,NaN 49 5
    f21 1,1,1,1,1,1,0,0,0,0,1,1,0,1,0,2,1,0,1,1,0 1,1,1,1,1,1,0,0,0,0,1,1,0,1,0,2,1,0,1,1,0 0 1
    f22 -0,0,1,2,3,4,false,false,false,false,-1,-7,false,0.1,false,false,true,false,object:null,string:4,false -0,0,1,2,3,4,false,false,false,false,-1,-7,false,0.1,false,false,true,false,object:null,string:4,false false -0
    f23 1,1,1,1,1,1,1,6.5,8,11,1,1,RangeError,1,40,36,1,RangeError,1,1,object:[object Object] 1,1,1,1,1,1,1,6.5,8,11,1,1,RangeError,1,40,36,1,RangeError,1,1,object:[object Object] 7 1
    f24 -1,-1,-1,-1,-1,-1,-1,0,0,0,-1,-1,RangeError,-1,-1,RangeError,-1,-1,RangeError -1,-1,-1,-1,-1,-1,-1,0,0,0,-1,-1,RangeError,-1,-1,RangeError,-1,-1,RangeError 0 -1
    f25 1,1,0,false,false,false,false,false,false,false,2,8,RangeError,0.9,false,false,0,RangeError,1,false,RangeError 1,1,0,false,false,false,false,false,false,false,2,8,RangeError,0.9,false,false,0,RangeError,1,false,RangeError false 1
    f26 false,false,false,false,1,1,1,1,1,1,false,false,RangeError,false,1,1,false,RangeError,false,1,1 false,false,false,false,1,1,1,1,1,1,false,false,RangeError,false,1,1,false,RangeError,false,1,1 1 false
    f27 -0,0,1,2,3,false,false,false,false,false,-1,-7,RangeError,0.1,false,false,true,RangeError,object:null,false,RangeError -0,0,1,2,3,false,false,false,false,false,-1,-7,RangeError,0.1,false,false,true,RangeError,object:null,false,RangeError false -0
    f28 -0,0,1,2,3,4,2,3.5,5,8,-1,-7,NaN,0.1,37,33,true,NaN,object:null,string:4,NaN -0,0,1,2,3,4,5,6.5,8,11,-1,-7,NaN,0.1,40,36,true,NaN,object:null,string:4,NaN 5 -0
    f29 -0,0,1,false,false,false,false,false,false,false,-1,-7,false,0.1,false,false,true,false,object:null,false,false -0,0,1,false,false,false,false,false,false,false,-1,-7,false,0.1,false,false,true,false,object:null,false,false false -0
    f30 -0,0,1,2,3,4,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-1,-7,RangeError,0.1,undefined:undefined,undefined:undefined,true,RangeError,object:null,string:4,RangeError -0,0,1,2,3,4,undefined:undefined,undefined:undefined,undefined:undefined,undefined:undefined,-1,-7,RangeError,0.1,undefined:undefined,undefined:undefined,true,RangeError,object:null,string:4,RangeError undefined:undefined -0
    f31 2,2,2,0,3,1,4,5,3,7,2,2,RangeError,2,19,17,2,RangeError,2,1,RangeError 2,2,2,0,3,1,4,5,3,7,2,2,RangeError,2,19,17,2,RangeError,2,1,RangeError 5 2
    f32 4,4,0,0,0,0,0,0,0,0,4,4,RangeError,4,0,RangeError,4,0,RangeError 1,1,0,0,0,0,0,0,0,0,1,1,RangeError,1,0,RangeError,1,0,RangeError 0 1
    f33 4,4,5,7,10,14,19,28,40,70,4,10,RangeError,4,824,670,5,RangeError,4,string:4010,RangeError 4,4,5,7,10,14,19,28,40,70,4,10,RangeError,4,824,670,5,RangeError,4,string:4010,RangeError 32 4
    f34 -0,0,-2,-3,-4,-5,-6,-7.5,-9,-12,-1,-7,NaN,0.1,-41,-37,-2,NaN,object:null,-5,NaN -0,0,-2,-3,-4,-5,-6,-7.5,-9,-12,-1,-7,NaN,0.1,-41,-37,-2,NaN,object:null,-5,NaN -8 -0
    f35 -0,0,1,2,3,4,5,6.5,8,11,1,-5,NaN,0.1,40,36,true,undefined:undefined,object:null,string:4,object:[object Object] -0,0,1,2,3,4,5,6.5,8,11,1,-5,NaN,0.1,40,36,true,undefined:undefined,object:null,string:4,object:[object Object] 7 -0
    """#

@Suite("Recursive Number Functions")
struct RecursiveNumberFunctionTests {
    @Test("results of recursive functions match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func recursiveFunctions(mode: String) throws {
        let bytecode = try JSCompiler.compile(recursiveFunctionsScript, moduleName: "recursive.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "recursive.js")
                : try vm.loadModule(bytecode, sourceURL: "recursive.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let result = vm.readString(try vm.run(loaded))
            let difference = textDifference(result, recursiveFunctionsExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("AOT code uses the integer version only when all values are small integers")
    func integerVersion() throws {
        func hasIntegerVersion(_ body: String) throws -> Bool {
            let source = "function f(n) { \(body) }\nf(9);"
            return try AOTEmitter.emitCModule(JSCompiler.compile(source, moduleName: "f.js")).contains("_intleaf_")
        }
        #expect(try hasIntegerVersion("if (n <= 1) return n; return f(n - 1) + f(n - 2);"))
        #expect(try hasIntegerVersion("if (n < 1) return 0; return n + f(n - 1);"))
        #expect(try !hasIntegerVersion("if (n <= 0) return -n; return f(n - 1);"))
        #expect(try !hasIntegerVersion("if (n <= 0) return n === 0; return f(n - 2);"))
        #expect(try !hasIntegerVersion("if (n <= 0) return 0.5; return f(n - 1);"))
        #expect(try !hasIntegerVersion("if (n <= 0) return 1; return f(n - 1) * n;"))
        #expect(try !hasIntegerVersion("if (n <= 0) return 1; return f(n - 0.5);"))
    }
}
