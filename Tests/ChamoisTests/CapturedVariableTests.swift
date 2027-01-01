import CChamoisABI
import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Variables that nested functions use, and names that nested functions and blocks declare again
// (`LLP 0007#captured-variables`): about 45 fixed programs, 70 random programs, async functions, and 60 programs
// with 10 to 16 functions, loops, and blocks inside each other. The expected strings come from Node.js.
private let capturedVariableScript = #"""
    (function () {
    const out = [];
    const name = (e) => e instanceof Error ? e.name : e;
    Error.prototype.toString = function () { return this.name; };
    const cases = {
      parameter: () => { let i = 0; const f = (i) => { i++; return i; }; for (let i = 0; i < 3; i++) out.push(i); i += f(5); return [i, f(1)]; },
      bothCaptured: () => { let i = 0, n = 0; const f = (i) => { i++; return i; }, g = () => i; i = 4; n = g(); i = 5; return [i, f(1), g(), n]; },
      innerWrite: () => { let x = 1; const f = () => { x = 2; { let x = 9; x++; } }, g = () => { let x = 5; x++; return x; }; f(); return [x, g(), x]; },
      outerInBlock: () => { let x = 1; const f = () => { { let x = 5; x++; } x += 10; return x; }; return [f(), x, f(), x]; },
      hoistedVar: () => { let x = 1; const f = () => { x = 7; var x; return x; }; x = 2; return [f(), x]; },
      varInBlock: () => { let x = 1; const f = (c) => { if (c) { var x = 3; } return x; }; x = 2; return [f(1), f(0), x]; },
      functionInBody: () => { let x = 1; const f = () => { function x() {} return typeof x; }; x = 2; return [f(), x]; },
      functionInBlock: () => { let x = 1; const f = () => { { function x() {} x = 5; } return typeof x; }; x = 2; return [f(), x]; },
      classInBody: () => { let K = 1; const f = () => { class K { static v = 4; } return K.v; }; K = 2; return [f(), K]; },
      classUsesOuter: () => { let v = 1; class K { a = v; static b = v; m(v) { v++; return v; } get g() { return v; } static { var v = 8; out.push(v); } } v = 2; const k = new K(); v = 3; return [k.a, K.b, k.m(5), k.g, v]; },
      computedKey: () => { let k = "a"; const f = (k) => { k += "z"; return { [k]: k }; }; const o = { [k + "b"]: () => k }; k = "c"; return [Object.keys(f("q")), o.ab(), Object.keys(o)]; },
      catchName: () => { let e = 1; const f = () => { try { throw 5; } catch (e) { e++; return e; } }, g = () => { try { throw 5; } catch (x) { e += x; } return e; }; e = 2; return [f(), e, g(), e]; },
      catchPattern: () => { let a = 1; const f = () => { try { throw [5, 6]; } catch ([a, b]) { a += b; return a; } }; a = 2; return [f(), a]; },
      switchScope: () => { let x = 1; const f = (v) => { switch (v) { case 0: let x = 4; x++; return x; case 1: return "c"; default: } x += 5; return x; }; x = 2; return [f(0), f(1), f(2), x]; },
      switchValue: () => { let x = 0; const f = () => { switch (x) { case 0: { let x = 7; return x; } default: return "d"; } }; const a = f(); x = 1; return [a, f()]; },
      forHead: () => { let i = 10; const f = () => { let s = 0; for (let i = 0; i < 3; i++) s += i; i += s; return i; }; return [f(), i, f(), i]; },
      forOfHead: () => { let x = [1, 2]; const f = () => { let s = 0; for (const x of [4, 5]) s += x; return s + x.length; }; const a = f(); x = [1]; return [a, f()]; },
      forOfSame: () => { let x = [1, 2]; const f = () => { for (const x of x) return x; }; try { f(); } catch (e) { out.push(name(e)); } x = 3; return x; },
      forOfPattern: () => { let k = 1, v = 2; const f = () => { let s = ""; for (const [k, v] of Object.entries({ a: 1, b: 2 })) s += k + v; return s; }; k = 3; const g = () => { for ([k, v] of [[7, 8]]); return k; }; return [f(), k, g(), k, v]; },
      forInHead: () => { let k = 1; const f = () => { let s = ""; for (let k in { a: 1, b: 2 }) { k += "!"; s += k; } return s + k; }; k = 2; return f(); },
      defaultValue: () => { let x = 5; const f = (a = x) => { var x = 1; return a + x; }; x = 6; return [f(), f(1), x]; },
      defaultClosure: () => { let x = 5; const f = (a = () => x) => { var x = 1; x++; return a() + x; }; x = 6; return [f(), x]; },
      defaultOwn: () => { let x = 5; const f = (x = 3, g = () => x) => { x++; return [g(), x]; }; x = 6; return [f(), f(1), x]; },
      defaultBodyVar: () => { const f = (x = 3, g = () => x) => { var x; x++; return [g(), x]; }; return f(); },
      patternParameter: () => { let a = 5, b = 6; const f = ({ a, c: [b] }) => { a += b; return a; }; a = 7; b = 8; return [f({ a: 1, c: [2] }), a, b]; },
      rest: () => { let r = 5; const f = (...r) => { r = r.length; return r; }; r = 6; return [f(1, 2), r]; },
      selfName: () => { let f = 1; const g = function f(n) { return n ? f(n - 1) : typeof f; }; f = 2; return [g(2), f]; },
      named: () => { var f = function f(n) { f = 3; return n + typeof f; }; const h = f; f = 1; return [h(1), f]; },
      hoistedFunctions: () => { let x = 1; const r = [g()]; function g() { try { return x; } catch (e) { return name(e); } } function h(x) { x++; return x; } x = 2; r.push(g(), h(5), x); let y = 1; return r; },
      beforeDeclaration: () => { const f = () => { try { return x; } catch (e) { return name(e); } }; const a = f(), h = (x) => ++x; let x = 3; const b = f(); x = 4; return [a, b, f(), h(1)]; },
      constant: () => { const f = () => { try { c = 1; } catch (e) { return name(e); } }; const a = f(); const c = 5; const g = (c) => { c++; return c; }; return [a, f(), c, g(1)]; },
      loops: () => { const fs = []; for (let i = 0; i < 3; i++) { fs.push(() => i); const g = (i) => { i *= 2; return i; }; out.push(g(i)); } for (let i = 0; i < 2; i++) { fs.push(() => i++); } return fs.map((f) => f()).concat(fs.map((f) => f())); },
      whileLoop: () => { const fs = []; let n = 0; while (n < 3) { let x = n; fs.push(() => x); const g = (x) => { x++; return x; }; x += g(x); n++; } return fs.map((f) => f()); },
      deep: () => { let a = 1; const f = () => { let b = a; const g = (a) => { a++; const h = () => { let a = 7; a++; b += a; return b; }; return h() + a; }; return g(b) + b; }; a = 2; return [f(), a]; },
      middle: () => { let a = 1; const f = (b) => { const g = () => { a += b; return a; }; { let a = 100; a++; b += a; } return g(); }; return [f(1), a]; },
      generator: () => { let x = 1; function* g(x) { x++; yield x; var x; x++; yield x; { let x = 50; x++; yield x; } yield x; } x = 2; return [...g(5), x]; },
      generatorClosure: () => { function* g(x) { const f = () => x; yield f(); x++; yield f(); var x = 9; yield f(); } return [...g(5)]; },
      generatorDefault: () => { let y = 1; function* g(x = y, f = () => x) { var x; x++; yield f(); yield x; } y = 4; return [...g(), y]; },
      directEval: () => { let x = 1; const f = () => { let y = 2; eval("x++; y++"); return y; }; const g = (x) => { x++; return x; }; return [f(), x, g(5)]; },
      evalVar: () => { let x = 1; const f = () => { eval("var x = 5"); x++; return x; }; return [f(), x]; },
      withObject: () => { let x = 1; const o = { x: 5 }, f = () => { with (o) { x++; { let x = 9; x++; } } x++; return x; }; return [f(), x, o.x]; },
      assignmentPattern: () => { let a = 1, b = 2; const f = () => { let a; [a, b] = [5, 6]; ({ a, b } = { a: a + b, b: 7 }); return a; }; return [f(), a, b]; },
      argumentsObject: () => { let a = 1; function f(a) { arguments[0] = 9; const g = () => a; a++; return [g(), arguments[0]]; } a = 2; return [f(3), a]; },
      updateInside: () => { let i = 0; const f = () => { for (var i = 0; i < 3; i++); return i; }, g = () => i++; g(); return [f(), i, g(), i]; },
    };
    for (const k in cases) { let r; try { r = JSON.stringify(cases[k]()); } catch (e) { r = name(e); } out.push(k + " " + r); }

    // Random programs in which each scope declares the names a, b, c, and i again.
    const run = (f) => { let n = 0; const log = []; const call = (g, v) => ++n > 300 ? 0 : g(v); try { f(call, [], (v) => { if (++n > 300) throw new Error("long"); log.push(v); }); } catch (e) { log.push(e.name); } return log.join(" "); };
    [
    (call, fs, log) => { "use strict"; var i = 8; let a = i; log(4); const r0 = [...(function* (a) { { try { log((a * 3 ^ (a + a)));  throw (a = i); } catch (a) { { const b = ((a < a ? a : (i++)) * 3 ^ i); const a = 2; } { log(3); log(5); } } log(0); log(2); log(7); }  yield 7; log(i);  yield 8; })(5)]; log(r0[0] + r0[1]); log(1); for (const f of fs) log(f(4)); for (const f of fs) log(f(4)); log([a, i].join("/")); },
    (call, fs, log) => { var b = 2; let c = 6; function g0(a) { log((b + b)); let c = 8; for (let b = 0, n1 = 0; n1 < 2; n1++, b += 2) { try { log(((a++) * 3 ^ c));  throw 7; } catch (b) { { try { for (let a of [c, b]) { a = c; }  throw (c < b ? a : 1); } catch (i) { { log(5); log(i); } { log(1); log(6); } } log(6); } } }  return 7; } log(g0(8)); log(8); log(5); log(c); for (const f of fs) log(f(2)); for (const f of fs) log(f(4)); log([b, c].join("/")); },
    (call, fs, log) => { "use strict"; let b = 0; let c = 7; log((6 * 3 ^ (b * 3 ^ (2 + 0)))); fs.push((v) => { class K { f = (b++); static s = (c * 3 ^ c); m(b) { for (let c of [b, ((b * 3 ^ (b < 7 ? b : 7)) < (b = b) ? b : ((b++) + (0 < b ? 1 : 2)))]) { log((c = (b++))); for (let b of [1, 7]) { log(c); log(0); log(5); } } log(3);  return this.f + 8; } } return new K().m(v) + K.s; }); log(8); log(1); for (const f of fs) log(f(2)); for (const f of fs) log(f(1)); log([b, c].join("/")); },
    (call, fs, log) => { var a = 1; let c = 0; for (let i = 0, n0 = 0; n0 < 3; n0++, i += 2) { if ((c++) & 1) { switch ((c++) & 1) { case 0: log(0); { log((i < (c < (c = i) ? c : 8) ? (a++) : (c * 3 ^ c))); fs.push((v) => { class K { f = (i * 3 ^ (a = (a++))); static s = a; m(a) { { for (let i = 0, n1 = 0; n1 < 3; n1++, i += 2) { let b = 8; log(a); } log(2); log(1); log(2); } log(a);  return this.f + 3; } } return new K().m(v) + K.s; }); } break; default: { log(i); log(4); } } } else { log(i); } log(7); log(6); } log(2); log(0); log(3); for (const f of fs) log(f(0)); for (const f of fs) log(f(0)); log([a, c].join("/")); },
    (call, fs, log) => { "use strict"; let a = 7; var b = 4; var c = 7; let i = 4; a ^= ((b < 6 ? c : (5 < 2 ? 4 : i)) * 3 ^ i); try { b ^= c; const r0 = [...(function* (c = 7) { function g1({ i = (c++) } = {}) { const b = (c + c); var a = ((i * 3 ^ i) + 1); log(5); log(0);  return 5; } log(g1(2)); log(1);  yield 2; log(0);  yield a; })(4)]; log(r0[0] + r0[1]);  throw 5; } catch (b) { { log(3); log(0); } { log(a); log(7); } } log(0); log(a); for (const f of fs) log(f(2)); for (const f of fs) log(f(2)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { var b = 1; var c = 4; let i = 8; const a = 7; fs.push((v) => { class K { f = (6 < (c = (c + c)) ? (2 < a ? (7 < i ? 0 : 6) : b) : ((c++) + (c++))); static s = ((8 < (0 + 8) ? (7 + 0) : (0 + 2)) < ((1 * 3 ^ 0) * 3 ^ c) ? i : b); m(b) { let c = 2; log(1);  return this.f + 2; } } return new K().m(v) + K.s; }); log(4); log(1); for (const f of fs) log(f(2)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; let b = 8; var c = 6; fs.push((v) => { class K { f = call((a) => a, (b++)); static s = (b * 3 ^ ((b * 3 ^ 8) < (0 < 6 ? 6 : 1) ? b : b)); m(i) { const r0 = [...(function* (b, c) { if (((i = c) < 7 ? c : 8) & 1) { let b = ((c++) < (i = 2) ? i : c); } else { try { i ^= 6;  throw b; } catch (b) { { log(4); log(3); } } }  yield 6; log(c);  yield 5; })(c)]; log(r0[0] + r0[1]); log(3);  return this.f + c; } } return new K().m(v) + K.s; }); log(6); log(c); log(b); for (const f of fs) log(f(3)); for (const f of fs) log(f(2)); log([b, c].join("/")); },
    (call, fs, log) => { let b = 5; let i = 0; fs.push((a, i) => { function g0({ a = ((b++) < ((b < 5 ? i : 2) + b) ? (i++) : i) } = {}) { const r1 = [...(function* ({ c = (i++) } = {}) { var a = c;  yield 6; log(c);  yield 4; })((0 + (b + (b < a ? 7 : 6))))]; log(r1[0] + r1[1]); let i = b;  return a; } log(g0(7)); log(7);  return i; }); log(2); log(5); log(7); for (const f of fs) log(f(1)); for (const f of fs) log(f(3)); log([b, i].join("/")); },
    (call, fs, log) => { "use strict"; let a = 2; var b = 6; var c = 8; var i = 0; try { const r0 = [...(function* (b) { var i = (c + c);  yield c; for (let a of [(b = ((b = 2) + b)), (b + i)]) { i = 6; const i = 4; a ^= (7 < 1 ? i : (c = c)); }  yield 7; })(a)]; log(r0[0] + r0[1]);  throw b; } catch (i) { { log(i); log(i); } { log(4); log(8); } } log(5); log(c); log(c); for (const f of fs) log(f(3)); for (const f of fs) log(f(0)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { var a = 0; var i = 0; for (let i of [(((a < 4 ? 0 : 1) * 3 ^ a) * 3 ^ a), a]) { { log(i); i = 6; if (i & 1) { i += (i < (i = 2) ? (5 < 8 ? (a + 3) : (7 + 3)) : i); log(a); } else { log(6); log(a); } } log(0); } log(0); log(a); log(3); for (const f of fs) log(f(2)); for (const f of fs) log(f(2)); log([a, i].join("/")); },
    (call, fs, log) => { "use strict"; let a = 2; let c = 8; try { log(((a = 3) < a ? ((a = 6) * 3 ^ (1 < 3 ? c : 5)) : (7 < a ? (c++) : c))); log(a);  throw a; } catch (i) { { for (let b of [((i < (6 + 8) ? (5 + a) : (c * 3 ^ c)) < (a * 3 ^ 4) ? i : 6), 6]) { log(b); log(5); } log(0); } { log(6); log(c); } } log(8); log(8); log(6); for (const f of fs) log(f(2)); for (const f of fs) log(f(1)); log([a, c].join("/")); },
    (call, fs, log) => { let a = 0; var b = 8; let c = 4; if ((c * 3 ^ b) & 1) { c += (b < ((6 < 0 ? 1 : 8) + a) ? 4 : 7); const b = (5 < ((7 < a ? a : 7) + a) ? c : 5); } else { try { try { fs.push((v) => { class K { f = a; static s = c; m(c) { log(6); log(b);  return this.f + c; } } return new K().m(v) + K.s; });  throw 0; } catch (c) { { log(3); log(6); } { log(3); log(c); } } log(4);  throw 3; } catch (i) { { log(b); log(2); } { log(0); log(6); } } log(5); } log(c); log(4); log(a); for (const f of fs) log(f(1)); for (const f of fs) log(f(0)); log([a, b, c].join("/")); },
    (call, fs, log) => { "use strict"; var a = 6; var b = 3; b = (b++); for (let a of [b, b]) { for (let i of [a, ((a++) < 1 ? (a++) : (b++))]) { a += i; { for (let a of [i, b]) { if ((a * 3 ^ 0) & 1) { log(b); { log(2); log(5); log(1); log(i); } } else { log(6); } log(i); } log(2); log(6); log(a); } log(b); } log(0); log(0); } log(4); log(5); for (const f of fs) log(f(2)); for (const f of fs) log(f(3)); log([a, b].join("/")); },
    (call, fs, log) => { let a = 0; let b = 4; let c = 2; let i = 8; log(b); { let a = (i++); let i = (((b = 5) + (c = 7)) + (c < (4 * 3 ^ 7) ? a : b)); i = (a++); } switch (a & 1) { case 0: log(0); { let i = 1; c += i; } break; default: { log(5); log(8); } } log(4); for (const f of fs) log(f(3)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 6; let b = 0; let c = 4; var i = 7; { fs.push(({ b = i } = {}) => { let c = b; i += i;  return (i < b ? (i * 3 ^ 4) : (i * 3 ^ a)); }); fs.push((v) => { class K { f = (((i + 8) * 3 ^ (2 < 7 ? 6 : 4)) < b ? (6 < (a < a ? b : 1) ? a : c) : 2); static s = 4; m(i) { log(1); log(i);  return this.f + 4; } } return new K().m(v) + K.s; }); } log(c); log(7); log(3); for (const f of fs) log(f(4)); for (const f of fs) log(f(3)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let a = 4; var b = 1; var i = 2; switch (b & 1) { case 0: log(0); { if (((a = 2) < ((b = 4) + 7) ? (i = (1 + i)) : b) & 1) { fs.push((c) => { fs.push((i, b) => { { const r0 = [...(function* (c, i) { log(a);  yield c; b ^= (i++);  yield 4; })(0)]; log(r0[0] + r0[1]); log(2); } log(a); log(a);  return 6; }); log(a);  return c; }); } else { log(0); } log(i); } break; default: { log(6); log(1); } } log(i); log(i); log(8); for (const f of fs) log(f(0)); for (const f of fs) log(f(4)); log([a, b, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 6; let i = 8; let c = i; const r0 = [...(function* (c, a) { log((6 < (i = a) ? ((2 + 5) * 3 ^ c) : 7)); let i = a;  yield 2; log(i);  yield (c < ((i++) + i) ? (c = (4 + a)) : (c++)); })(c)]; log(r0[0] + r0[1]); for (let c = 0, n1 = 0; n1 < 2; n1++, c += 2) { log(5); log(6); } log(8); for (const f of fs) log(f(4)); for (const f of fs) log(f(4)); log([a, c, i].join("/")); },
    (call, fs, log) => { let a = 4; let i = 8; var c = a; c ^= (c < 7 ? 2 : (3 < c ? i : c)); const b = c; i += ((c < (7 + 8) ? i : (0 * 3 ^ i)) * 3 ^ 8); for (const f of fs) log(f(0)); for (const f of fs) log(f(0)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 1; let b = 2; let i = 1; i = call((i) => { for (let i of [0, 6]) { { const a = (b + 0); const i = ((5 < (b = 1) ? (4 + b) : 1) + b); const c = ((b + (b * 3 ^ 8)) < (b++) ? (b = a) : a); log(6); } log(5); log(b); } log(4);  return 2; }, 1); log(a); log(5); log(6); for (const f of fs) log(f(1)); for (const f of fs) log(f(2)); log([a, b, i].join("/")); },
    (call, fs, log) => { let a = 4; var b = 6; var c = 7; let i = 1; i += call((i) => { let a = c; for (let a = 0, n0 = 0; n0 < 2; n0++, a += 2) { const r1 = [...(function* (b = i, c = ((i = a) < a ? (i++) : a)) { log((b++));  yield 4; let a = 0;  yield (c < (c = (6 < 7 ? b : 4)) ? (a++) : i); })((i++))]; log(r1[0] + r1[1]); } try { log(c);  throw i; } catch (b) { { log(5); log(1); } }  return 6; }, i); log(a); log(7); log(0); for (const f of fs) log(f(0)); for (const f of fs) log(f(0)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var b = 8; var c = 7; var i = 8; log(call((b = ((i = (i = 2)) * 3 ^ 6)) => { fs.push((v) => { class K { f = c; static s = i; m(i) { b ^= 8; try { for (let a of [3, b]) { fs.push((v) => { class K { f = a; static s = c; m(b) { log(8); switch (c & 1) { case 0: log(0); { if (6 & 1) { log(5); } else { log(i); log(i); } log(8); } break; default: { log(b); log(0); } }  return this.f + 3; } } return new K().m(v) + K.s; }); log(a); }  throw 8; } catch (b) { { log(b); log(2); } }  return this.f + c; } } return new K().m(v) + K.s; }); log(2);  return i; }, i)); log(7); log(6); log(3); for (const f of fs) log(f(3)); for (const f of fs) log(f(0)); log([b, c, i].join("/")); },
    (call, fs, log) => { var b = 5; var c = 0; let i = (c = b); let a = (8 < 8 ? ((i++) < i ? i : i) : c); b = i; try { log((a < (c++) ? ((0 + i) < (1 * 3 ^ 1) ? (a = 2) : c) : ((2 < 6 ? 8 : 8) * 3 ^ 5))); log(6);  throw 2; } catch (a) { { log(3); log(i); } } for (const f of fs) log(f(1)); for (const f of fs) log(f(1)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 5; var c = 2; const i = 1; c = 8; if ((8 * 3 ^ (c++)) & 1) { fs.push(({ b = (6 < (c++) ? c : i) } = {}) => { let c = b; { fs.push((a = (b++)) => { a += 4; const r0 = [...(function* (c = 8, a = 0) { log(1); log(7);  yield 5; log(b);  yield 2; })(a)]; log(r0[0] + r0[1]); log(3); log(4);  return 3; }); log(3); log(i); log(c); } log(2);  return 8; }); } else { log(8); log(a); } log(4); for (const f of fs) log(f(0)); for (const f of fs) log(f(4)); log([a, c, i].join("/")); },
    (call, fs, log) => { let a = 7; let c = 4; a = c; const b = c; let i = ((c = a) * 3 ^ c); a += (i = 6); for (const f of fs) log(f(3)); for (const f of fs) log(f(1)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 5; var i = 3; a += i; i ^= a; log(a); if (i & 1) { i = 3; } else { let c = ((i++) < i ? 2 : i); a += a; } for (const f of fs) log(f(0)); for (const f of fs) log(f(2)); log([a, i].join("/")); },
    (call, fs, log) => { let b = 0; var i = 2; { fs.push((v) => { class K { f = (3 + ((b + 8) + (i + 6))); static s = (i * 3 ^ 6); m(b) { fs.push((v) => { class K { f = (b++); static s = (b = 5); m(a) { if (i & 1) { { fs.push((i) => { switch (4 & 1) { case 0: log(0); { for (let a of [8, i]) { log(i); log(i); log(3); } log(i); } break; default: { log(7); log(b); } } log(b); log(6);  return b; }); log(8); log(0); } } else { log(b); } log(b);  return this.f + a; } } return new K().m(v) + K.s; }); log(5);  return this.f + i; } } return new K().m(v) + K.s; }); log(i); } log(b); log(b); log(i); for (const f of fs) log(f(4)); for (const f of fs) log(f(4)); log([b, i].join("/")); },
    (call, fs, log) => { "use strict"; let c = 4; let i = 2; const a = (i * 3 ^ ((2 + 7) < 0 ? (1 + 8) : c)); let b = c; c = c; try { log(((c < (0 < 7 ? c : 6) ? b : 5) + (c = (1 * 3 ^ i))));  throw a; } catch (c) { { fs.push((b) => { log(4); log(1);  return 4; }); log(6); } } for (const f of fs) log(f(2)); for (const f of fs) log(f(2)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { var b = 4; var c = 6; let i = 2; for (let b = 0, n0 = 0; n0 < 2; n0++, b += 2) { fs.push((c = (i = 4)) => (c * 3 ^ 4)); const b = (((2 * 3 ^ i) < (c = i) ? i : 2) < (i = c) ? (i++) : (c < i ? 1 : c)); i += i; } c += (b++); log(2); log(b); for (const f of fs) log(f(0)); for (const f of fs) log(f(3)); log([b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 0; var b = 6; var c = 2; var i = 5; a = b; switch (a & 1) { case 0: log(0); { const i = (b + (b++)); fs.push((v) => { class K { f = (4 + b); static s = c; m(b) { let i = (a + (a++)); c = a;  return this.f + b; } } return new K().m(v) + K.s; }); } break; default: { b += 6; log((3 * 3 ^ i)); } } log(b); log(b); for (const f of fs) log(f(0)); for (const f of fs) log(f(0)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let a = 2; let b = 2; let c = 3; var i = (c = a); if (c & 1) { if (6 & 1) { a += (c = ((c < i ? a : 2) * 3 ^ (4 * 3 ^ 1))); } else { try { if (i & 1) { c = (a < c ? (c = (b = i)) : b); log(8); } else { log(2); }  throw 7; } catch (a) { { log(i); log(0); } { log(7); log(i); } } log(2); } log(1); } else { log(4); } log(c); log(8); for (const f of fs) log(f(2)); for (const f of fs) log(f(0)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 0; var b = 7; var i = 6; const c = 3; log((((8 + 3) < 7 ? (4 * 3 ^ 7) : i) + (c < 5 ? b : i))); fs.push((v) => { class K { f = (i++); static s = (8 * 3 ^ (8 < (i++) ? (2 < a ? 4 : 3) : 7)); m(a) { function g0(a = c) { { log(i); log(4); } log(b); log(7); log(3);  return 6; } log(g0(1)); log(a);  return this.f + 2; } } return new K().m(v) + K.s; }); log(8); for (const f of fs) log(f(3)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { var b = 2; let c = 5; let i = 7; { log(i); let a = (b + ((4 * 3 ^ i) < (5 * 3 ^ 8) ? 3 : (7 < b ? i : c))); for (let i = 0, n0 = 0; n0 < 2; n0++, i += 2) { log((a++)); a += 2; } } let a = (b * 3 ^ 2); log(1); log(c); for (const f of fs) log(f(4)); for (const f of fs) log(f(2)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var b = 0; let c = 6; let i = 4; b = (0 * 3 ^ (c = c)); fs.push((b = (7 < 7 ? ((i++) < 1 ? (7 + 5) : 6) : (c++))) => { for (let b of [(8 < ((0 + i) * 3 ^ c) ? c : c), (((c++) < (c + 0) ? c : i) * 3 ^ (i++))]) { b = 7; } log(2);  return c; }); log(2); log(6); for (const f of fs) log(f(2)); for (const f of fs) log(f(0)); log([b, c, i].join("/")); },
    (call, fs, log) => { let b = 6; var i = 2; const a = i; fs.push((v) => { class K { f = 6; static s = ((b++) < b ? 1 : i); m(c) { const r0 = [...(function* (b, i) { for (let a of [i, b]) { a += (i++); for (let i of [c, a]) { log(i); } } try { b += 2; log(5);  throw 6; } catch (a) { { log(a); log(5); } { log(1); log(8); } }  yield b; log(b);  yield 2; })(c)]; log(r0[0] + r0[1]); log(c);  return this.f + i; } } return new K().m(v) + K.s; }); log(a); log(5); for (const f of fs) log(f(0)); for (const f of fs) log(f(3)); log([a, b, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 4; var b = 8; var c = 6; var i = 3; log((i = 0)); b = b; for (let b = 0, n0 = 0; n0 < 3; n0++, b += 2) { try { let i = (a = (1 < 2 ? a : 5));  throw (b < 0 ? a : (i = (a * 3 ^ 8))); } catch (c) { { switch ((2 < (i < (5 < 4 ? 5 : b) ? 2 : 1) ? 0 : b) & 1) { case 0: log(0); { log(1); log(6); } break; default: { log(a); log(2); } } log(a); } } } log(i); for (const f of fs) log(f(2)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let a = 1; var b = 4; var c = 3; log(call((a = c, b = a) => { try { a ^= (c < b ? (a = a) : (8 < (b = c) ? (c + a) : c)); for (let b of [a, c]) { let i = (a < (c < 4 ? (1 * 3 ^ a) : b) ? 2 : 4); }  throw c; } catch (c) { { log(3); log(a); } { log(7); log(b); } } log(2);  return 1; }, 4)); log(8); log(8); log(c); for (const f of fs) log(f(2)); for (const f of fs) log(f(3)); log([a, b, c].join("/")); },
    (call, fs, log) => { "use strict"; var a = 4; let b = 5; let i = 4; if ((b = a) & 1) { a += (8 * 3 ^ a); { for (let i of [(a + 6), (((a < 1 ? a : a) < a ? 3 : (b++)) < a ? 1 : (b + 1))]) { if (5 & 1) { const r0 = [...(function* (c, b) { i = c;  yield 1; log(3);  yield a; })(b)]; log(r0[0] + r0[1]); } else { log(2); log(b); } log(2); } log(4); } } else { log(1); log(3); } log(4); log(i); log(i); for (const f of fs) log(f(1)); for (const f of fs) log(f(1)); log([a, b, i].join("/")); },
    (call, fs, log) => { let a = 1; let b = 1; var c = 6; let i = 0; b += (b = ((b++) * 3 ^ 4)); a += (a + i); i += (5 * 3 ^ (b + (5 < 4 ? 1 : 6))); { for (let b of [a, c]) { c = 2; b ^= 4; } let c = 6; log(3); log(7); } for (const f of fs) log(f(4)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 8; let c = 3; var i = 2; for (let c = 0, n0 = 0; n0 < 1; n0++, c += 2) { a = a; } let b = (i++); c ^= (a++); { b += 2; const c = (i++); log((c < a ? a : ((8 < a ? 1 : 4) * 3 ^ 6))); let b = 2; } for (const f of fs) log(f(2)); for (const f of fs) log(f(1)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let a = 1; let c = 5; var i = 8; fs.push((v) => { class K { f = ((i++) + (a < c ? a : 4)); static s = c; m(a) { var b = a; for (let c of [i, i]) { log((a + 6)); { let i = (c++); let a = 7; } }  return this.f + a; } } return new K().m(v) + K.s; }); log(5); log(a); log(8); for (const f of fs) log(f(0)); for (const f of fs) log(f(1)); log([a, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 8; let c = 2; let i = 0; switch (a & 1) { case 0: log(0); { c ^= c; fs.push((v) => { class K { f = i; static s = 1; m(a) { const c = (a + ((2 * 3 ^ 6) * 3 ^ (i++))); a = (i < (i = (3 < c ? c : i)) ? 6 : ((a++) < a ? i : i));  return this.f + (i++); } } return new K().m(v) + K.s; }); } break; default: { a = c; log(6); } } log(3); log(0); log(4); for (const f of fs) log(f(3)); for (const f of fs) log(f(4)); log([a, c, i].join("/")); },
    (call, fs, log) => { let a = 5; let b = 3; var c = 7; for (let i of [a, (((a * 3 ^ 5) + b) * 3 ^ (5 < c ? 2 : 5))]) { switch (8 & 1) { case 0: log(0); { i = (((8 < 2 ? 1 : 5) < a ? (b < 5 ? 5 : 6) : (1 * 3 ^ a)) + ((4 * 3 ^ 5) < a ? (i = 6) : 0)); log(7); } break; default: { log(5); log(1); } } } log(8); log(7); log(8); for (const f of fs) log(f(1)); for (const f of fs) log(f(1)); log([a, b, c].join("/")); },
    (call, fs, log) => { "use strict"; var a = 8; var b = 7; let i = 7; fs.push((a) => { for (let b of [((i * 3 ^ (a = i)) + (a = (0 * 3 ^ 1))), a]) { a += (a < (i < b ? a : b) ? ((5 + a) * 3 ^ (2 * 3 ^ 5)) : i); if (b & 1) { b = ((i + a) * 3 ^ 0); } else { log(i); log(i); } } log(a); log(7); log(a);  return 5; }); log(1); log(b); log(6); for (const f of fs) log(f(0)); for (const f of fs) log(f(1)); log([a, b, i].join("/")); },
    (call, fs, log) => { let a = 5; var b = 3; var c = 1; b ^= (c * 3 ^ ((b++) < c ? b : (b * 3 ^ a))); b += c; a += c; fs.push(({ i = (a * 3 ^ ((5 < 4 ? 2 : 2) + 7)) } = {}) => (b = 7)); for (const f of fs) log(f(1)); for (const f of fs) log(f(1)); log([a, b, c].join("/")); },
    (call, fs, log) => { "use strict"; var a = 3; let b = 4; let c = 7; let i = 6; i ^= call((a = b, i = (b < 1 ? a : ((4 < c ? 7 : 7) < (b = 6) ? (8 < a ? b : 8) : c))) => ((b < c ? 8 : b) + b), 4); c += c; log(i); fs.push((a) => { switch (a & 1) { case 0: log(0); { log(6); log(i); } break; default: { log(4); log(a); } } log(1); log(b);  return i; }); for (const f of fs) log(f(4)); for (const f of fs) log(f(3)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let b = 3; let c = 2; let i = 5; log(((b++) < (i = c) ? (c < i ? b : b) : (b = (0 < 5 ? 5 : 3)))); fs.push((c = i) => c); switch (c & 1) { case 0: log(0); { log((c + (b < c ? i : 3))); log((8 < (i + 4) ? 2 : 1)); } break; default: { log(5); log(i); } } log(4); for (const f of fs) log(f(1)); for (const f of fs) log(f(1)); log([b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; let a = 1; fs.push((v) => { class K { f = 6; static s = a; m(i) { const a = ((i + (i * 3 ^ 4)) < (i < (8 * 3 ^ 2) ? i : i) ? (i = i) : (i < (i = 4) ? (i++) : i)); i ^= i;  return this.f + 5; } } return new K().m(v) + K.s; }); if (a & 1) { a ^= 8; } else { log(5); log(0); } log(a); for (const f of fs) log(f(1)); for (const f of fs) log(f(0)); log([a].join("/")); },
    (call, fs, log) => { let a = 0; let c = 1; var i = 3; var b = a; for (let b of [6, 5]) { let c = (4 < (a * 3 ^ b) ? b : 4); const r0 = [...(function* (a, i) { const b = (i++); const c = a;  yield (b + (b < (a = 6) ? (8 < c ? 2 : 4) : (6 * 3 ^ i))); log(c);  yield a; })(8)]; log(r0[0] + r0[1]); } log(c); log(a); for (const f of fs) log(f(2)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 7; let b = 1; var i = 0; let c = (b = ((a = b) + (2 + 0))); try { let a = c;  throw (c++); } catch (c) { { if (4 & 1) { fs.push((v) => { class K { f = c; static s = 3; m(b) { fs.push((v) => { class K { f = (b = ((b = 5) * 3 ^ b)); static s = i; m(c) { if (((0 * 3 ^ 5) + 8) & 1) { log(b); log(7); } else { log(i); log(7); } log(c);  return this.f + i; } } return new K().m(v) + K.s; }); log(b);  return this.f + 3; } } return new K().m(v) + K.s; }); } else { log(c); log(7); } log(i); } { log(2); log(1); } } log(1); log(a); for (const f of fs) log(f(0)); for (const f of fs) log(f(1)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let a = 0; var b = 1; let c = 1; let i = 0; log((c++)); a += (3 * 3 ^ i); fs.push((v) => { class K { f = 6; static s = a; m(a) { a = (a < ((a++) + a) ? 1 : ((a + 7) < (2 < 8 ? 4 : 7) ? 8 : (a < 6 ? b : 3))); function g0(b = i) { if (1 & 1) { log(7); log(3); } else { log(8); log(a); } log(1); log(5);  return 5; } log(g0(a));  return this.f + a; } } return new K().m(v) + K.s; }); log(1); for (const f of fs) log(f(2)); for (const f of fs) log(f(2)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 7; var b = 6; var c = 2; let i = 8; { let c = b; const r0 = [...(function* (i = a, b = a) { for (let a = 0, n1 = 0; n1 < 1; n1++, a += 2) { log((0 < b ? a : 8)); } { for (let a = 0, n2 = 0; n2 < 3; n2++, a += 2) { fs.push((v) => { class K { f = i; static s = (i < (i++) ? 3 : ((2 < 3 ? 6 : 2) < 2 ? 2 : 5)); m(a) { log(c); log(4);  return this.f + 7; } } return new K().m(v) + K.s; }); log(7); log(b); } log(2); }  yield 1; log(4);  yield i; })(b)]; log(r0[0] + r0[1]); log(c); } log(8); log(0); log(1); for (const f of fs) log(f(4)); for (const f of fs) log(f(2)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { var b = 5; let i = 4; switch (i & 1) { case 0: log(0); { switch (5 & 1) { case 0: log(0); { i ^= 6; switch (b & 1) { case 0: log(0); { log(0); b ^= i; } break; default: { let a = 5; try { for (let c = 0, n0 = 0; n0 < 3; n0++, c += 2) { fs.push((v) => { class K { f = (a++); static s = 5; m(b) { log(b); log(0);  return this.f + 5; } } return new K().m(v) + K.s; }); log(a); log(2); } log(1);  throw 6; } catch (b) { { log(1); log(a); } { log(2); log(5); } } } } } break; default: { log(b); log(5); } } log(b); } break; default: { log(i); log(i); } } log(3); log(i); log(5); for (const f of fs) log(f(0)); for (const f of fs) log(f(1)); log([b, i].join("/")); },
    (call, fs, log) => { "use strict"; var b = 3; var c = 1; var i = 5; for (let a = 0, n0 = 0; n0 < 1; n0++, a += 2) { if (i & 1) { if (c & 1) { switch (1 & 1) { case 0: log(0); { const r1 = [...(function* (a) { function g2(i) { function g3(c) { try { log((c = (c < (5 * 3 ^ 1) ? c : a)));  throw 3; } catch (b) { { b += b; log(7); } { log(7); log(b); } } log(a); log(7); log(6);  return i; } log(g3(b)); log(c);  return 6; } log(g2(c));  yield i; log(c);  yield b; })(5)]; log(r1[0] + r1[1]); log(4); } break; default: { log(3); log(6); } } } else { log(3); } log(7); } else { log(i); log(b); } log(5); } log(b); log(4); log(b); for (const f of fs) log(f(4)); for (const f of fs) log(f(0)); log([b, c, i].join("/")); },
    (call, fs, log) => { let a = 4; let c = 7; var i = 6; fs.push(({ c = call((b, i) => { const r0 = [...(function* ({ a = (b * 3 ^ (i + (6 * 3 ^ i))) } = {}) { let c = b;  yield (a = c); fs.push((c) => i);  yield (a = ((b = 5) * 3 ^ b)); })(3)]; log(r0[0] + r0[1]); try { a ^= (i = (b = b)); fs.push(({ c = i } = {}) => 2);  throw 3; } catch (a) { { log(i); log(7); } { log(b); log(b); } } log(i); log(8);  return 0; }, i) } = {}) => 4); log(4); log(2); log(i); for (const f of fs) log(f(0)); for (const f of fs) log(f(0)); log([a, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 2; let c = 0; let i = 7; var b = a; fs.push((v) => { class K { f = 7; static s = (7 * 3 ^ a); m(a) { log(1); log((b++));  return this.f + (i++); } } return new K().m(v) + K.s; }); try { a = ((i * 3 ^ (a * 3 ^ 3)) + ((7 * 3 ^ 0) < (i * 3 ^ 7) ? a : 4));  throw (2 < c ? 2 : b); } catch (i) { { log(0); log(5); } { log(5); log(b); } } log(8); for (const f of fs) log(f(4)); for (const f of fs) log(f(1)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let a = 4; let b = 4; let c = 5; let i = 8; fs.push((v) => { class K { f = call((i = (b * 3 ^ 8)) => (((a++) < (b * 3 ^ 6) ? (5 + 5) : 6) * 3 ^ ((a + 2) < (b++) ? (c < c ? i : 6) : i)), a); static s = c; m(i) { fs.push((v) => { class K { f = (b = (i < a ? (b++) : (a++))); static s = (b + (i < (b + 4) ? 8 : b)); m(a) { log(7); log(7);  return this.f + b; } } return new K().m(v) + K.s; }); log(0);  return this.f + 5; } } return new K().m(v) + K.s; }); log(8); log(2); log(0); for (const f of fs) log(f(1)); for (const f of fs) log(f(3)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var b = 1; let c = 4; let i = 5; { b += 4; fs.push((v) => { class K { f = (i++); static s = i; m(c) { function g0(c = b) { { const r1 = [...(function* (a = (6 < ((4 < c ? i : 0) < b ? c : (5 < 6 ? i : b)) ? b : 2)) { log(b); log(b);  yield 5; log(0);  yield 2; })(b)]; log(r1[0] + r1[1]); log(4); log(i); } log(5);  return 8; } log(g0(c)); log(3);  return this.f + b; } } return new K().m(v) + K.s; }); } log(b); log(b); log(c); for (const f of fs) log(f(1)); for (const f of fs) log(f(3)); log([b, c, i].join("/")); },
    (call, fs, log) => { let b = 8; var c = 5; var i = 2; i ^= ((6 + 3) * 3 ^ b); for (let b = 0, n0 = 0; n0 < 2; n0++, b += 2) { c += i; } c += (c = c); var a = (i = b); for (const f of fs) log(f(0)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var i = 5; { i += (3 * 3 ^ ((i++) * 3 ^ (7 < 8 ? 7 : 2))); i += ((i < i ? 8 : i) < (i = (i + i)) ? ((i * 3 ^ i) * 3 ^ i) : i); { let i = 3; let a = 2; log(a); } } log(0); log(0); log(i); for (const f of fs) log(f(4)); for (const f of fs) log(f(2)); log([i].join("/")); },
    (call, fs, log) => { let a = 8; try { let i = (a++);  throw 3; } catch (b) { { a = (b < (5 * 3 ^ (0 < a ? 4 : b)) ? (b = (b * 3 ^ a)) : 8); log((b = (b++))); } { for (let b of [4, (2 < ((a = 4) * 3 ^ a) ? a : (a = 5))]) { a ^= 6; log(a); log(b); } log(7); } } log(a); log(1); log(a); for (const f of fs) log(f(2)); for (const f of fs) log(f(2)); log([a].join("/")); },
    (call, fs, log) => { "use strict"; var a = 6; let c = 6; let i = 1; log(((i + (c = 4)) < ((c++) + 6) ? (i = (5 < 8 ? c : 0)) : ((i++) < i ? (i++) : a))); a += ((a = a) < a ? 4 : a); try { for (let a = 0, n0 = 0; n0 < 1; n0++, a += 2) { log(6); for (let a = 0, n1 = 0; n1 < 1; n1++, a += 2) { log(2); log(c); log(1); } }  throw 6; } catch (a) { { log(6); log(c); } { log(5); log(2); } } log(6); for (const f of fs) log(f(1)); for (const f of fs) log(f(0)); log([a, c, i].join("/")); },
    (call, fs, log) => { let a = 3; var b = 6; var c = 0; let i = 1; b += (a = 7); for (let b = 0, n0 = 0; n0 < 1; n0++, b += 2) { let i = 2; } for (let a = 0, n1 = 0; n1 < 3; n1++, a += 2) { try { { log((b < b ? a : (b++))); const r2 = [...(function* (i, a) { fs.push((a) => { try { a = 7;  throw b; } catch (a) { { log(a); log(7); } } log(c);  return 3; });  yield 7; log(c);  yield c; })(1)]; log(r2[0] + r2[1]); log(8); log(5); } log(8);  throw b; } catch (b) { { log(4); log(b); } } log(4); } log(i); for (const f of fs) log(f(2)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 6; var b = 7; let c = 6; let i = 5; b = (((i * 3 ^ 0) + (a + 6)) + (6 < (c = 1) ? (c++) : (b = 5))); b += 6; for (let c of [b, i]) { for (let i of [(b < 3 ? (b++) : ((4 + 8) * 3 ^ (b < 7 ? 4 : c))), c]) { const r0 = [...(function* (b, i) { log(c);  yield 5; log(i);  yield 0; })(3)]; log(r0[0] + r0[1]); } } log(4); for (const f of fs) log(f(1)); for (const f of fs) log(f(3)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let a = 3; let b = 3; var c = 8; const r0 = [...(function* (b) { c += (b++); b ^= 7;  yield 1; for (let i of [((b++) * 3 ^ 6), 8]) { for (let b of [(c + 3), (i++)]) { fs.push((a) => { var b = i; log(((c = (c++)) * 3 ^ (a++))); try { log(4);  throw a; } catch (b) { { log(7); log(6); } } log(c);  return 0; }); log(3); log(0); } }  yield 5; })(b)]; log(r0[0] + r0[1]); log(7); log(3); log(1); for (const f of fs) log(f(1)); for (const f of fs) log(f(4)); log([a, b, c].join("/")); },
    (call, fs, log) => { "use strict"; var b = 8; var c = 4; let i = 5; fs.push((v) => { class K { f = (7 < ((b = 1) * 3 ^ (7 < c ? 3 : b)) ? (c++) : ((c * 3 ^ 8) < 2 ? c : c)); static s = 2; m(c) { switch ((((c = 5) < b ? 4 : (4 < 7 ? b : 8)) + c) & 1) { case 0: log(0); { const r0 = [...(function* (i = 7) { let c = 4;  yield 0; log(5);  yield 7; })(b)]; log(r0[0] + r0[1]); log(4); } break; default: { log(0); log(b); } } log(8);  return this.f + i; } } return new K().m(v) + K.s; }); log(i); log(c); log(c); for (const f of fs) log(f(2)); for (const f of fs) log(f(1)); log([b, c, i].join("/")); },
    (call, fs, log) => { let a = 3; var b = 8; let i = 6; switch (a & 1) { case 0: log(0); { log(((4 * 3 ^ (a++)) + (a++))); const c = 8; } break; default: { try { for (let b = 0, n0 = 0; n0 < 2; n0++, b += 2) { let b = i; const r1 = [...(function* (i) { for (let i = 0, n2 = 0; n2 < 3; n2++, i += 2) { for (let b = 0, n3 = 0; n3 < 3; n3++, b += 2) { try { log(8);  throw a; } catch (b) { { log(i); log(0); } { log(6); log(b); } } } log(a); log(1); }  yield 1; log(7);  yield 5; })(a)]; log(r1[0] + r1[1]); log(b); }  throw 5; } catch (b) { { log(8); log(1); } } log(6); } } log(2); log(1); log(4); for (const f of fs) log(f(0)); for (const f of fs) log(f(4)); log([a, b, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 1; let i = 7; { for (let c = 0, n0 = 0; n0 < 1; n0++, c += 2) { a ^= (a < (a = c) ? (0 < (1 + a) ? (i = 2) : c) : i); log((a < 5 ? c : 7)); } for (let i = 0, n1 = 0; n1 < 3; n1++, i += 2) { let i = 7; if ((i + 6) & 1) { log(6); } else { log(i); log(3); } } } log(2); log(1); log(1); for (const f of fs) log(f(3)); for (const f of fs) log(f(2)); log([a, i].join("/")); },
    (call, fs, log) => { let a = 7; let i = 6; const b = call((b = 6) => { const r0 = [...(function* (b) { var a = 1;  yield a; const c = a;  yield 0; })(5)]; log(r0[0] + r0[1]); switch (b & 1) { case 0: log(0); { try { { { a = ((b < (0 < 2 ? 4 : 3) ? 2 : b) * 3 ^ 0); log(5); log(1); log(2); } log(i); } log(i);  throw 2; } catch (c) { { log(6); log(2); } { log(c); log(8); } } log(6); } break; default: { log(8); log(0); } }  return 8; }, a); log(5); log(1); log(a); for (const f of fs) log(f(4)); for (const f of fs) log(f(1)); log([a, b, i].join("/")); },
    (call, fs, log) => { "use strict"; var a = 1; var b = 0; var c = 1; let i = 7; const r0 = [...(function* ({ c = a } = {}) { try { fs.push(({ b = i } = {}) => { i += (c++); i ^= c;  return b; }); for (let i of [b, 5]) { { fs.push((i = ((5 + b) + 2)) => b); let i = 3; } }  throw 5; } catch (b) { { log(2); log(7); } } log(2);  yield i; log(8);  yield 4; })(a)]; log(r0[0] + r0[1]); log(6); log(a); log(i); for (const f of fs) log(f(3)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); },
    (call, fs, log) => { let a = 7; var b = 1; let c = 3; let i = 6; fs.push((b) => { function g0(i) { fs.push((v) => { class K { f = a; static s = (i = (2 * 3 ^ c)); m(i) { switch ((i++) & 1) { case 0: log(0); { let a = (((c < 7 ? 2 : 8) < b ? (4 * 3 ^ 4) : (c * 3 ^ 4)) < (c + (c++)) ? i : 4); c = 4; } break; default: { log(4); log(b); } } log(8);  return this.f + 6; } } return new K().m(v) + K.s; }); log(2); log(a); log(i);  return c; } log(g0(4)); log(4);  return 4; }); log(1); log(c); log(7); for (const f of fs) log(f(0)); for (const f of fs) log(f(3)); log([a, b, c, i].join("/")); }
    ].forEach((f, k) => out.push(k + ": " + run(f)));

    globalThis.__async = async () => {
      const log = [], tick = () => Promise.resolve();
      let x = 1;
      const f = async (x) => { x++; await tick(); var x; x++; const g = () => x; x++; return g(); };
      const g = async (x) => { const h = () => x; await tick(); x += 5; var y = x; return h() + y; };
      const h = async (a = x, b = () => a) => { await tick(); var a; a++; return b() * 100 + a; };
      const k = async () => { for (let x = 0; x < 2; x++) { await tick(); log.push(((x) => { x += 10; return x; })(x)); } x++; return x; };
      async function* m(x) { for await (const y of [x, x + 1]) { x += y; yield x; } { let x = 3; x++; yield x; } }
      log.push(await f(5), x, await g(1), await h(), await k(), x);
      for await (const y of m(2)) log.push(y);
      try { await (async () => { const z = () => q; await tick(); z(); let q = 1; })(); } catch (e) { log.push(e.name); }
      return log.join(" ");
    };
    return out.join("\n");
    })()
    """#

private let capturedVariableExpected = #"""
    0
    1
    2
    parameter [6,2]
    bothCaptured [5,2,5,4]
    innerWrite [2,6,2]
    outerInBlock [11,11,21,21]
    hoistedVar [7,2]
    varInBlock [3,null,2]
    functionInBody ["function",2]
    functionInBlock ["function",2]
    classInBody [4,2]
    8
    classUsesOuter [2,1,6,3,3]
    computedKey [["qz"],"c",["ab"]]
    catchName [6,2,7,7]
    catchPattern [11,2]
    switchScope [5,"c",7,7]
    switchValue [7,"d"]
    forHead [13,13,16,16]
    forOfHead [11,10]
    ReferenceError
    forOfSame 3
    forOfPattern ["a1b2",3,7,7,8]
    forInHead "a!b!2"
    defaultValue [7,2,6]
    defaultClosure [8,6]
    defaultOwn [[4,4],[2,2],6]
    defaultBodyVar [3,4]
    patternParameter [3,7,8]
    rest [2,6]
    selfName ["function",2]
    named ["1function",1]
    hoistedFunctions [1,2,6,2]
    beforeDeclaration ["ReferenceError",3,4,2]
    constant ["ReferenceError","TypeError",5,2]
    0
    2
    4
    loops [0,1,2,0,1,0,1,2,1,2]
    whileLoop [1,3,5]
    deep [23,2]
    middle [103,103]
    generator [6,7,51,7,2]
    generatorClosure [5,6,9]
    generatorDefault [4,5,4]
    directEval [3,2,6]
    evalVar [6,1]
    withObject [2,2,6]
    assignmentPattern [11,1,7]
    argumentsObject [[10,10],2]
    updateInside [3,1,1,2]
    0: 4 5 ReferenceError
    1: 4 16 5 1 1 6 6 19 5 1 1 6 6 7 8 5 6 2/6
    2: 16 8 1 3 3 0 5 3 0 5 4 4 0 5 4 0 5 3 26 2 2 0 5 2 0 5 3 3 0 5 3 0 5 3 27 2/7
    3: 0 7 6 0 1 7 6 4 7 6 2 0 3 0 0 0 2 1 2 0 9 0 0 0 2 1 2 0 9 2/3
    4: 5 0 5 1 0 24 3 0 22 7 0 22 22/3/7/4
    5: 4 1 1 10 1 3 7/1/16/8
    6: 6 6 8 4 3  11 3 30 4 3  11 3 33 10/6
    7: 2 5 7 ReferenceError
    8: ReferenceError ReferenceError 4 8 5 8 8 2/6/8/0
    9: 0 6 0 0 0 6 0 0 0 0 3 0/0
    10: 8 3 3 5 6 5 0 6 8 8 8 6 3/8
    11: 3 6 3 0 4 8 2 0 6 5 4 4 0 6 8 5 6 8 4 0/8/4
    12: 4 2 5 1 3 3 6 3 2 6 7 4 4 2 5 1 3 3 6 3 2 6 10 4 0 0 5 2 5 1 3 3 5 2 5 1 3 3 2 6 7 5 6 4 5 2 5 1 4 4 2 6 11 5 0 0 4 5 6/5
    13: 4 ReferenceError
    14: 4 7 3 44 1 4 10 82 1 3 10 6/0/4/28
    15: 6 1 2 2 8 4/1/2
    16: ReferenceError
    17: 4/6/6/24
    18: 6 5 2 6 5 2 4 1 5 6 1/2/2
    19: 1 4 0 6 7 5 1 4 7 0 4/6/7/7
    20: 2 8 7 6 3 3 0 8 2 22 8 3 0 13 8 3 0 10 3 8 8 2 22 8 0 0 13 8 0 0 10 8 0 0 13 8 0 0 18 8/7/8
    21: 29 6 3 5 5/5/6/5
    22: 8 5 4 5/9/1
    23: 10/4/4/6
    24: 8 8/3
    25: 2 0 0 2 5 21 6 6 14 5 21 6 6 14 6 6 14 0/2
    26: 6 6 4 1 4 4 1 4 2/4/1/2
    27: 2 5 4 4 13 13 5/8/8
    28: 0 7 7 13 18 8/7/8/5
    29: 4 2 8 2/2/2/2
    30: 13 8 8 4 7 7 3 6 3 40 10 4 7 7 3 6 4 42 0/7/3/10
    31: 7 7 10 1 5 4/2/5/7
    32: 2 6 2 7 2 8 6/8/6
    33: 2 5 0 NaN 0 NaN 5 6 5 1 8 2 4 0 9 3 NaN 3 NaN 5 6 5 1 8 5 7 3 9 2/8/2
    34: 0 0 1 6 4 0 1 6 4 0 1 6 4 0 4/8/6/0
    35: 3 0 7 4 2 1 8 8 3 1/4/3
    36: 1 3 4 4 4 4/4/4
    37: ReferenceError
    38: ReferenceError
    39: 5 1 8 6 6 14 7 7 16 1/5/10
    40: 0 3 0 4 2 9 8/0/7
    41: 0 7 0 7 8 7 8 5/3/7
    42: 1 7 6 15 7 15 5 15 7 15 5 8/7/7
    43: 7 7 6/7/1
    44: 8 0 6 8 1 6 8 4 3 1 6 8 3/6/14/8
    45: 5 0 5 1 4 1 1 5/2/2
    46: 9 20 20 9
    47: 8 NaN 8 NaN 1 0 0/0/1/3
    48: 3 7 0 2 1 1 1 1/3/4/0
    49: 1 1 7 3 1 5 5 16 7 3 1 5 5 16 9/1/2/0
    50: 0 7 7 7 7 7 7 2 4 7 6 8 0 1 6 4 19 6 4 20 6 4 21 6 4 22 6 4 23 6 4 24 7/6/2/8
    51: 0 5 5 5 3 4 5 5/4
    52: 3 6 7 5 3 4 3 3/1/5
    53: 4 2 6 16 5 7 5 5 5 8 4 5 2 16 5 7 5 5 5 8 4 5 2 5 2 4/7/6
    54: 0 5 5 2 8 1 2 15 1 3 16 20/4/0/9
    55: 8 2 0 0 36 7 7 23 0 37 7 7 26 7 7 26 6/6/5/8
    56: 5 5 4 5 5 0 7 4 6 5 8 3 15 5 5 0 7 4 7 5 8 3 17 5/4/7
    57: 8/8/78/8
    58: 2 0 0 122 122
    59: 0 2 4 4 4 7 4 1 4 4
    60: 5 6 2 5 1 6 5 5 2 6 12/5/5
    61: 13 0 7 8 5 8 4 14 4 14 0 7 8 5 8 4 15 4 15 0 7 8 5 8 4 16 4 1 16 7 0 3 16 7 0 3 16 7 0 3 16 7 0 3 16 7 0 3 16 7 0 3 7/16/0/1
    62: 38  5 38  5 5  5 5  5 4 6/38/1/5
    63: 3 0 3 0 3 0 3 0 6 7 3 1 32 4 7 6 11 0 32 4 7 6 11 0 32 4 7 6 11 0 32 4 7 6 11 0 37 4 7 6 11 0 37 4 7 6 11 0 37 4 7 6 11 0 37 4 7 6 11 0 3/3/11
    64: 5 4 4 0 5 7 4 8 11 0 5 7 4 8 11 1/4/5
    65: 8 0 0 6 3 8 0 0 6 3 8 0 0 6 3 3 1 8 2 0 6 3 8 2 0 6 3 8 2 0 6 3 3 1 8 4 0 6 3 8 4 0 6 3 8 4 0 6 3 3 1 7 6 6 8 0 0 6 3 8 0 0 6 3 8 0 0 6 3 3 1 8 2 0 6 3 8 2 0 6 3 8 2 0 6 3 3 1 8 4 0 6 3 8 4 0 6 3 8 4 0 6 3 3 1 7 6 6 8 1 6 2 1 4 3/8/6
    66: 7 6 6 6 2 1 1 6/7
    67: 1 8 0 5 1 7 7/8/6
    68: 2 7 2 8 11 6 1 7 7 0 0 10 0 0 1/0/1/15
    69: 1 3 7 2 7 4 3 4 4 0 8 18 2 7 4 4 4 4 4 0 8 15 4 3 8 15 7/1/4/6
    """#

private let capturedVariableAsyncExpected = "10 11 8 1 12 102 2 2 4 7 4 ReferenceError"

// Functions in places where the lazy mode skips the body, but that use variables of the code around them
// (`LLP 0007#lazy-dev-function-compilation`).
private let lazyCaptureScript = #"""
    const out = [], fns = [];
    const run = (f) => { let n = 0; const log = []; const call = (g, v) => ++n > 300 ? 0 : g(v); try { f(call, [], (v) => { if (++n > 300) throw new Error("long"); log.push(v); }); } catch (e) { log.push(e instanceof Error ? e.name : e); } return log.join(" "); };
    for (let i = 0; i < 3; i++) fns.push(function () { i += 10; return i; });
    out.push(fns.map((f) => f()).join(), fns.map((f) => f()).join());
    const pair = (x) => [function () { x++; return x; }, function () { return x; }];
    const [inc, get] = pair(5); inc(); inc(); out.push(get());
    const viaEval = (n) => (function () { return eval("n++; n + 1"); })() + n;
    out.push(viaEval(4));
    const inDefault = (a, b = function () { a++; return a; }) => b() + a;
    out.push(inDefault(1));
    for (const k of [1, 2]) fns.push(function () { return k; });
    out.push(fns[3](), fns[4]());
    for (let k in { x: 1, y: 2 }) fns.push(function () { k += "!"; return k; });
    out.push(fns[5](), fns[6](), fns[5]());
    with ({ w: 1 }) fns.push(function () { return ++w; });
    out.push(fns[7](), fns[7]());
    var sum = 0; for (let j = 0; j < 3; j++) (function () { sum += j; j++; })(); out.push(sum);
    function deferred(v) { return (function (x) { x += v; return () => x++; })(1); }
    const next = deferred(4); out.push(next(), next(), next());
    for (let a = 1, b = 2, c = 3, i = 4, k = 0; k < 2; k++) out.push(run(function (call, fs, log) { a++; ((call, fs, log) => { "use strict"; let b = 1; let i = 5; b ^= 2; for (let b = 0, n0 = 0; n0 < 2; n0++, b += 2) { fs.push((v) => { class K { f = 2; static s = (i + i); m(b) { for (let c of [(b = i), (1 * 3 ^ (b = (6 < b ? 1 : i)))]) { fs.push(({ a = 2 } = {}) => { log(5); log(0); log(i);  return 8; }); log(c); log(0); } log(b);  return this.f + 3; } } return new K().m(v) + K.s; }); log(i); log(5); } log(b); for (const f of fs) log(f(2)); for (const f of fs) log(f(1)); log([b, i].join("/")); })(call, fs, log); const g = () => { a++; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }) + [a, b, c, i]);
    out.push(((a, b, c, i) => [run(function (call, fs, log) { b += a; ((call, fs, log) => { let a = 1; var b = 3; let c = 2; let i = (a = 4); b += (5 < (i < (a < b ? 1 : 0) ? (5 < 3 ? 6 : b) : (1 * 3 ^ c)) ? (7 * 3 ^ (0 + 8)) : 8); log(a); for (const f of fs) log(f(0)); for (const f of fs) log(f(2)); log([a, b, c, i].join("/")); })(call, fs, log); const g = () => { a++; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }), a, b, c, i])(1, 2, 3, 4));
    for (const a of [1, 2]) out.push(run(((b, c, i) => function (call, fs, log) { c = c + 1; ((call, fs, log) => { "use strict"; var a = 7; let b = 7; for (let c = 0, n0 = 0; n0 < 1; n0++, c += 2) { const b = 6; a ^= (a++); } fs.push((i) => { fs.push(({ a = (b = b) } = {}) => { const r1 = [...(function* (b) { var c = 3;  yield b; log(8);  yield b; })(a)]; log(r1[0] + r1[1]); log(4);  return 2; }); log(4); log(1);  return 5; }); log(5); for (const f of fs) log(f(4)); for (const f of fs) log(f(3)); log([a, b].join("/")); })(call, fs, log); const g = () => { a++; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); })(a, 5, 6)));
    with ({ a: 1, b: 2, c: 3, i: 4 }) out.push(run(function (call, fs, log) { i--; ((call, fs, log) => { let a = 1; let c = 6; for (let c of [((a + (a = a)) + a), (((a < a ? a : a) + (a < a ? 0 : 2)) < (a++) ? 0 : ((8 + a) < 8 ? (1 * 3 ^ 1) : 1))]) { log(c); log(5); log(4); } log(c); log(7); for (const f of fs) log(f(0)); for (const f of fs) log(f(4)); log([a, c].join("/")); })(call, fs, log); const g = () => { a++; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }) + [a, b, c, i]);
    var a = 1, b = 2, c = 3, i = 4; out.push(run(function (call, fs, log) { [a, i] = [i, a]; ((call, fs, log) => { "use strict"; let b = 0; let c = 8; switch (c & 1) { case 0: log(0); { switch (c & 1) { case 0: log(0); { if ((c = (b + (5 < c ? b : 2))) & 1) { let i = b; for (let i of [b, 4]) { log(c); log(0); } } else { log(6); log(c); } log(1); } break; default: { log(5); log(8); } } log(6); } break; default: { log(b); log(8); } } log(c); log(5); for (const f of fs) log(f(4)); for (const f of fs) log(f(2)); log([b, c].join("/")); })(call, fs, log); const g = () => { b += a; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }) + [a, b, c, i]);
    out.push(((a, b = function (call, fs, log) { a++; ((call, fs, log) => { let b = 7; let c = 1; var a = ((b++) < (b < 4 ? 8 : 6) ? b : (b + c)); log((7 * 3 ^ (0 < c ? (3 < 8 ? c : 6) : (a * 3 ^ a)))); fs.push((c) => 7); for (const f of fs) log(f(3)); for (const f of fs) log(f(4)); log([a, b, c].join("/")); })(call, fs, log); const g = () => { b += a; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }, c = 3, i = 4) => run(b) + a + c + i)(1));
    for (let a = 1, b = 2, c = 3, i = 4, k = 0; k < 2; k++) out.push(run(function (call, fs, log) { b += a; ((call, fs, log) => { "use strict"; var c = 5; const a = (c + 0); fs.push((v) => { class K { f = a; static s = ((3 * 3 ^ a) < a ? ((4 + c) < c ? c : (7 * 3 ^ c)) : (1 < c ? 5 : a)); m(i) { log(5); log(8);  return this.f + 3; } } return new K().m(v) + K.s; }); log(8); for (const f of fs) log(f(1)); for (const f of fs) log(f(1)); log([a, c].join("/")); })(call, fs, log); const g = () => { b += a; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }) + [a, b, c, i]);
    out.push(((a, b, c, i) => [run(function (call, fs, log) { c = c + 1; ((call, fs, log) => { let a = 5; var b = 5; let c = 7; if ((c++) & 1) { log(((c + 4) < ((3 * 3 ^ 4) + b) ? (a++) : ((b = b) + (b++)))); } else { fs.push((v) => { class K { f = 8; static s = b; m(a) { let b = c; log(a);  return this.f + 4; } } return new K().m(v) + K.s; }); } log(7); log(5); for (const f of fs) log(f(2)); for (const f of fs) log(f(4)); log([a, b, c].join("/")); })(call, fs, log); const g = () => { b += a; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }), a, b, c, i])(1, 2, 3, 4));
    for (const a of [1, 2]) out.push(run(((b, c, i) => function (call, fs, log) { i--; ((call, fs, log) => { "use strict"; var a = 2; var b = 1; let i = 4; try { fs.push((v) => { class K { f = (((5 + 1) < (0 * 3 ^ 5) ? a : (2 * 3 ^ 7)) * 3 ^ b); static s = (((i++) + b) < (b++) ? (i + (8 + 6)) : (6 * 3 ^ 4)); m(b) { log(7); log(i);  return this.f + a; } } return new K().m(v) + K.s; });  throw i; } catch (i) { { log(0); log(i); } { log(0); log(3); } } log(3); log(b); for (const f of fs) log(f(1)); for (const f of fs) log(f(2)); log([a, b, i].join("/")); })(call, fs, log); const g = () => { c = c + 1; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); })(a, 5, 6)));
    with ({ a: 1, b: 2, c: 3, i: 4 }) out.push(run(function (call, fs, log) { [a, i] = [i, a]; ((call, fs, log) => { "use strict"; var a = 2; let c = 5; var i = 1; a = (((5 < 4 ? 3 : 8) < c ? c : (6 * 3 ^ c)) < c ? a : 5); for (let a = 0, n0 = 0; n0 < 3; n0++, a += 2) { if (a & 1) { log(6); log(i); } else { log(8); } } log(a); for (const f of fs) log(f(1)); for (const f of fs) log(f(4)); log([a, c, i].join("/")); })(call, fs, log); const g = () => { c = c + 1; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }) + [a, b, c, i]);
    var a = 1, b = 2, c = 3, i = 4; out.push(run(function (call, fs, log) { a++; ((call, fs, log) => { let a = 8; let i = 8; i += i; log(a); if (i & 1) { a += a; } else { log((a = ((4 * 3 ^ 3) * 3 ^ a))); a ^= i; } for (const f of fs) log(f(0)); for (const f of fs) log(f(0)); log([a, i].join("/")); })(call, fs, log); const g = () => { c = c + 1; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }) + [a, b, c, i]);
    out.push(((a, b = function (call, fs, log) { b += a; ((call, fs, log) => { let a = 8; let b = 7; var c = 2; const r0 = [...(function* (c) { { fs.push((v) => { class K { f = b; static s = (b < c ? (b * 3 ^ (4 + 6)) : (a++)); m(i) { fs.push((b) => (b < a ? ((b < 5 ? 5 : b) * 3 ^ 1) : 5)); log(7);  return this.f + 0; } } return new K().m(v) + K.s; }); log(8); log(6); } log(b);  yield 8; log(b);  yield 2; })(7)]; log(r0[0] + r0[1]); log(1); log(4); for (const f of fs) log(f(3)); for (const f of fs) log(f(4)); log([a, b, c].join("/")); })(call, fs, log); const g = () => { i--; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }, c = 3, i = 4) => run(b) + a + c + i)(1));
    for (let a = 1, b = 2, c = 3, i = 4, k = 0; k < 2; k++) out.push(run(function (call, fs, log) { c = c + 1; ((call, fs, log) => { "use strict"; var a = 6; let b = 8; let i = 6; fs.push((v) => { class K { f = (a < a ? ((2 * 3 ^ 6) < b ? b : (i < i ? 7 : a)) : i); static s = ((b++) < (i = a) ? 4 : (i = a)); m(c) { b += (i++); const b = 3;  return this.f + c; } } return new K().m(v) + K.s; }); log(7); log(4); for (const f of fs) log(f(0)); for (const f of fs) log(f(2)); log([a, b, i].join("/")); })(call, fs, log); const g = () => { i--; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }) + [a, b, c, i]);
    out.push(((a, b, c, i) => [run(function (call, fs, log) { i--; ((call, fs, log) => { let a = 3; var b = 4; var c = 0; let i = 3; b ^= (5 + ((5 < 1 ? 5 : b) * 3 ^ (6 < 4 ? 1 : 6))); { for (let c = 0, n0 = 0; n0 < 2; n0++, c += 2) { if ((i = a) & 1) { const r1 = [...(function* (a = 3) { log(0); log(2);  yield 5; log(3);  yield 4; })(i)]; log(r1[0] + r1[1]); log(c); } else { log(1); } } log(i); log(0); } log(i); for (const f of fs) log(f(3)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); })(call, fs, log); const g = () => { i--; return a + b + c + i; }; log.push(g(), a, b); a++; log.push(g(), c, i); }), a, b, c, i])(1, 2, 3, 4));
    for (const a of [1, 2]) out.push(run(((b, c, i) => function (call, fs, log) { [a, i] = [i, a]; ((call, fs, log) => { "use strict"; var a = 6; var b = 5; let c = 2; var i = 2; if (4 & 1) { for (let b of [(c = (3 < 8 ? (c * 3 ^ c) : c)), (i < c ? (a++) : (i = a))]) { c = (i = b); const b = 7; } } else { log(8); } log(1); log(c); for (const f of fs) log(f(0)); for (const f of fs) log(f(3)); log([a, b, c, i].join("/")); })(call, fs, log); const g = () => { [a, i] = [i, a]; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); })(a, 5, 6)));
    with ({ a: 1, b: 2, c: 3, i: 4 }) out.push(run(function (call, fs, log) { a++; ((call, fs, log) => { let a = 3; function g0({ c = a } = {}) { var a = (c + c); switch (a & 1) { case 0: log(0); { log(3); c ^= (c++); } break; default: { log((6 + 5)); log(c); } } log(7);  return c; } log(g0(5)); log(a); log(3); for (const f of fs) log(f(4)); for (const f of fs) log(f(2)); log([a].join("/")); })(call, fs, log); const g = () => { [a, i] = [i, a]; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); }) + [a, b, c, i]);
    var a = 1, b = 2, c = 3, i = 4; out.push(run(function (call, fs, log) { b += a; ((call, fs, log) => { "use strict"; let c = 7; var i = 2; function g0(c, a) { i = (c < ((0 < 2 ? 3 : 3) + a) ? (i = (8 + 2)) : 8); let b = (i++);  return a; } log(g0((i < i ? 8 : 7))); log(5); log(i); for (const f of fs) log(f(3)); for (const f of fs) log(f(2)); log([c, i].join("/")); })(call, fs, log); const g = () => { [a, i] = [i, a]; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); }) + [a, b, c, i]);
    out.push(((a, b = function (call, fs, log) { c = c + 1; ((call, fs, log) => { let c = 0; var i = 3; try { fs.push((v) => { class K { f = i; static s = ((7 + (c++)) + ((3 * 3 ^ 5) < 2 ? 1 : c)); m(a) { if ((7 < i ? 3 : c) & 1) { log(1); } else { log(i); log(c); } log(i);  return this.f + c; } } return new K().m(v) + K.s; }); log(2);  throw 4; } catch (a) { { log(i); log(4); } } log(3); for (const f of fs) log(f(0)); for (const f of fs) log(f(3)); log([c, i].join("/")); })(call, fs, log); const g = () => { [a, i] = [i, a]; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); }, c = 3, i = 4) => run(b) + a + c + i)(1));
    for (let a = 1, b = 2, c = 3, i = 4, k = 0; k < 2; k++) out.push(run(function (call, fs, log) { i--; ((call, fs, log) => { let a = 7; let b = 2; let c = 5; let i = 1; try { b += (c = 8);  throw i; } catch (i) { { log(0); for (let i of [(2 * 3 ^ ((5 * 3 ^ 4) < c ? b : c)), a]) { log(c); log(4); log(6); } } { log(6); log(4); } } log(3); log(b); for (const f of fs) log(f(2)); for (const f of fs) log(f(1)); log([a, b, c, i].join("/")); })(call, fs, log); const g = () => { a++; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); }) + [a, b, c, i]);
    out.push(((a, b, c, i) => [run(function (call, fs, log) { [a, i] = [i, a]; ((call, fs, log) => { "use strict"; var a = 5; let b = 7; var c = 6; let i = 0; for (let i of [6, (b = c)]) { for (let i = 0, n0 = 0; n0 < 2; n0++, i += 2) { log(((b = (4 < i ? 5 : 6)) + (b = (3 < 8 ? i : 7)))); } c += 3; log(0); } log(b); log(7); for (const f of fs) log(f(4)); for (const f of fs) log(f(4)); log([a, b, c, i].join("/")); })(call, fs, log); const g = () => { a++; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); }), a, b, c, i])(1, 2, 3, 4));
    for (const a of [1, 2]) out.push(run(((b, c, i) => function (call, fs, log) { a++; ((call, fs, log) => { let a = 7; var b = 3; let c = 3; var i = 8; c ^= 0; for (let c of [a, ((b = (4 * 3 ^ b)) * 3 ^ ((b = a) < 7 ? (b = i) : a))]) { { const b = a; log(i); } log(b); log(8); } log(6); for (const f of fs) log(f(1)); for (const f of fs) log(f(0)); log([a, b, c, i].join("/")); })(call, fs, log); const g = () => { a++; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); })(a, 5, 6)));
    with ({ a: 1, b: 2, c: 3, i: 4 }) out.push(run(function (call, fs, log) { b += a; ((call, fs, log) => { "use strict"; let b = 3; let c = 3; var i = 0; fs.push((c, b) => 5); { for (let c = 0, n0 = 0; n0 < 3; n0++, c += 2) { b ^= ((i = (i = c)) * 3 ^ c); i ^= (0 * 3 ^ 4); } for (let i of [c, 7]) { log(8); log(7); } } log(i); for (const f of fs) log(f(4)); for (const f of fs) log(f(3)); log([b, c, i].join("/")); })(call, fs, log); const g = () => { b += a; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); }) + [a, b, c, i]);
    var a = 1, b = 2, c = 3, i = 4; out.push(run(function (call, fs, log) { c = c + 1; ((call, fs, log) => { var b = 0; let i = 2; log((i++)); function g0(i, c) { let b = ((i + c) < 5 ? (i < i ? (3 * 3 ^ 2) : c) : c); let a = (c++);  return (1 * 3 ^ 3); } log(g0(2)); log(b); for (const f of fs) log(f(1)); for (const f of fs) log(f(3)); log([b, i].join("/")); })(call, fs, log); const g = () => { b += a; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); }) + [a, b, c, i]);
    out.push(((a, b = function (call, fs, log) { i--; ((call, fs, log) => { "use strict"; let c = 0; var i = 2; let b = i; b = (b < 5 ? b : (c + c)); i ^= c; for (const f of fs) log(f(3)); for (const f of fs) log(f(3)); log([b, c, i].join("/")); })(call, fs, log); const g = () => { b += a; return a + b + c + i; }; log.push(g(), a, b); b += a; log.push(g(), c, i); }, c = 3, i = 4) => run(b) + a + c + i)(1));
    out.join("\n");
    """#

private let lazyCaptureExpected = #"""
    10,11,12
    20,21,22
    7
    11
    4
    1
    2
    x!
    y!
    x!!
    2
    3
    2
    5
    6
    7
    5 5 5 5 3 5 0 6 0 5 15 5 0 6 0 5 15 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 6 0 5 15 5 0 6 0 5 15 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 3/5 TypeError3,2,3,4
    5 5 5 5 3 5 0 6 0 5 15 5 0 6 0 5 15 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 6 0 5 15 5 0 6 0 5 15 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 5 0 5 8 3/5 TypeError5,2,3,4
    4 4/11/2/4 TypeError,2,3,3,4
    5 4 1 5 8 14 4 2 4 1 5 8 14 4 2 8 14 4 2 0/7 TypeError
    5 4 1 5 8 14 4 2 4 1 5 8 14 4 2 8 14 4 2 0/7 TypeError
    3 5 4 1 5 4 6 7 2/6 TypeError2,2,3,3
    0 0 6 0 1 6 0 5 0/0 TypeError4,6,3,1
    20 7 7 9/8/1 TypeError234
    8 5 8 13 5 8 13 5/5 TypeError1,4,3,4
    8 5 8 13 5 8 13 5/5 TypeError1,6,3,4
    5 7 5 6/5/8 TypeError,1,3,4,4
    0 4 0 3 3 1 7 5 25 7 6 24 2/3/6 TypeError
    0 4 0 3 3 1 7 5 25 7 6 24 2/3/6 TypeError
    8 8 8 5 5/5/1 TypeError4,2,4,1
    8 37 53/16 TypeError2,2,4,4
    8 6 7 7 10 1 4 7 15 14 7 16 14 14 10/7/2 TypeError133
    7 4 ReferenceError1,2,4,4
    7 4 ReferenceError1,2,5,4
    0 2 3 9 0 0 2 3 9 2 3 0 3 3/11/0/3 TypeError,1,2,3,2
    TypeError
    TypeError
    0 3 7 0 3 3 3 TypeError4,2,3,2
     5 9 7/9 TypeError4,3,3,1
    2 3 4 3 1 3 12 3 2 3 15 2/3 TypeError441
    0 8 4 6 8 4 6 6 4 3 10 7/10/8/1 TypeError2,2,3,3
    0 8 4 6 8 4 6 6 4 3 10 7/10/8/1 TypeError3,2,3,2
    6 8 0 6 8 0 2 7 5/2/12/0 TypeError,5,2,3,1
    TypeError
    TypeError
    8 7 8 7 0 5 5 15/3/0 TypeError1,4,3,4
    2 0 0 0/3 TypeError1,3,4,4
    2/0/2 TypeError133
    """#

// Makes programs with many levels: functions of all kinds, classes, loops, and blocks inside each other, which declare, read,
// and write a few names. From 8 functions on, the analysis uses summaries (`LLP 0007#time-for-nested-code`). The function
// gives the source text. `__result()` gives the number of the values that each program logged, and a hash of them.
private let nestedGenerator = #"""
    (function (seed, count, resumable) {
      let s = seed;
      const r = (n) => { s = (Math.imul(s, 1103515245) + 12345) >>> 0; return (s >>> 16) % n; };
      const pick = (...list) => list[r(list.length)];
      const name = () => pick("a", "b", "c", "d", "e");
      const write = (x) => pick(`${x}++;`, `${x} += ${r(9)};`, `[${x}] = [${r(9)}];`, `({ ${x} } = { ${x}: ${r(9)} });`, `${x} = ${name()};`);
      // `lexical` has the names that the blocks of the same function declare: a `var` with such a name is an error.
      const inner = (depth, exit, lexical) => {
        if (depth === 0) return `log(${name()});`;
        const p = name(), v = r(9), next = () => body(depth - 1, "return;", ""), here = (e, names = lexical) => body(depth - 1, e, names);
        const kinds = [
          () => `((${p}) => { ${next()} })(${v});`,
          () => `((${p} = ${name()}, q = () => ${p}) => { ${next()} log(q()); })();`,
          () => `(function (${p}) { ${next()} })(${v});`,
          () => `(function ${p}(q) { ${next()} log(${p}); })(${v});`,
          () => `fs.push((${p}) => { ${next()} return ${name()}; });`,
          () => `function f${depth}(${p}) { ${next()} } f${depth}(${v});`,
          () => `({ m(${p}) { ${next()} } }).m(${v});`,
          () => `({ get [${p}]() { ${next()} return 1; } })[${p}];`,
          () => `new (class { constructor(${p}) { ${next()} } })(${v});`,
          () => `new (class { x = (() => { ${next()} })(); static y = ${p}; })();`,
          () => `(class { static { ${body(depth - 1, "", "")} } });`,
          () => `for (let ${p} = 0, g = () => ${p}; ${p} < ${1 + (r(4) === 0)} && step(); ${p}++) { fs.push(g); ${here("break;", lexical + p)} }`,
          () => `for (let ${p} = (() => { ${next()} return 0; })(); ${p} < 1 && step(); ${p}++) fs.push(() => ${p}++);`,
          () => `for (let ${p} = 0; ${p} < 1 && step(); ${p}++, (() => { ${next()} })()) log(${p});`,
          () => `for (${pick("let", "let", "const")} ${p} of (() => { ${next()} return [${v}]; })()) fs.push(() => ${p});`,
          () => `for (${p} of [${v}]) { ${here("continue;")} }`,
          () => `for (${pick("let", "let", "const")} ${p} in { x${v}: 1 }) { ${here("break;", lexical + p)} }`,
          () => `try { throw ${v}; } catch (${p}) { ${here(exit)} }`,
          () => `try { ${here(exit)} } finally { ${write(p)} }`,
          () => `switch (${v}) { default: let ${p} = ${v}; ${here("break;", lexical + p)} }`,
          () => `{ { { ${here(exit)} } } ${write(p)} }`,
          () => `for (; step();) { ${lexical.includes(p) ? "" : "var "}${p} = function (n) { ${next()} return n ? typeof ${p} : 0; }; log(${p}(1)); ${pick("break;", exit)} break; }`,
          () => `for (; step();) { { ${p} = function (n) { ${next()} return n ? typeof ${p} : 0; }; fs.push(${p}); } if (${name()}) { ${pick("break;", exit)} } ${exit} break; }`,
          () => `log((((${p}) => (((q) => ((${p} + q)))))(${v})((${name()})))); ${here(exit)}`,
        ];
        if (resumable) kinds.push(
          () => `(async (${p}) => { try { ${next()} await 0; log(${p}); } catch (e) { log(e.name); } })(${v});`,
          () => `(async function (${p}) { try { await 0; ${next()} var ${p}; ${write(p)} log(${p}); } catch (e) { log(e.name); } })(${v});`,
          () => `log([...(function* (${p}) { ${next()} yield ${p}; var ${name()} = ${v}; yield () => ${p}; })(${v})].length);`
        );
        return kinds[r(kinds.length)]();
      };
      const body = (depth, exit, lexical) => {
        const own = name(), form = r(9), names = form > 3 ? lexical + own : lexical;
        const code = `${pick("", write(name()))} ${inner(depth, exit, names)} ${pick("", write(name()))} log(${name()});`;
        if (form < 4) return form > 1 || lexical.includes(own) ? code : `var ${own}${form ? "" : " = " + r(9)}; ${code}`;
        return [`{ let ${own} = ${r(9)}; ${code} }`, `{ let ${own} = ${r(9)}; ${code} fs.push(() => ${own}); }`, `{ ${pick("let", "let", "let", "const")} ${own} = ${r(9)}; ${code} }`,
          `{ class ${own} {} ${code} }`, `{ ${code} function ${own}() {} }`][form - 4];
      };
      const programs = Array.from({ length: count }, () => `(log, fs, step) => { ${pick("", '"use strict";')} let a = 1, b = 2; var c = 3, d = 4, e = 5; ${body(10 + r(7), "return;", "ab")} log([a, b, c, d, e].map(String).join()); }`);
      return `globalThis.__logs = [${programs.join(",\n")}].map((f) => {
        const out = [], fs = [], log = (x) => { if (out.length < 400) out.push(typeof x === "function" ? "f" : String(x)); };
        let steps = 0;
        try { f(log, fs, () => ++steps < 100); } catch (e) { log(e.name); }
        for (let i = 0; i < 20 && i < fs.length; i++) { try { log(fs[i](i)); } catch (e) { log(e.name); } }
        return out;
      });
      globalThis.__result = () => __logs.map((out, i) => {
        let h = 0x811c9dc5;
        for (const c of out.join(" ")) h = Math.imul(h ^ c.charCodeAt(0), 0x01000193) >>> 0;
        return i + ": " + out.length + " " + h.toString(16);
      }).join("\\n");`;
    })
    """#

private let nestedExpected = #"""
    0: 18 3f280d4c
    1: 5 91a85978
    2: 23 b9729cd5
    3: 17 76c270a9
    4: 16 9add3664
    5: 1 3e18a6fc
    6: 43 4b8d75a7
    7: 1 152c8259
    8: 18 c5d0281e
    9: 13 468cd072
    10: 13 325da735
    11: 1 152c8259
    12: 10 64aa36e2
    13: 11 26430a36
    14: 23 955df828
    15: 23 651085b6
    16: 20 7ef9ce14
    17: 10 58e1385b
    18: 3 bc9f06fc
    19: 16 90989e4f
    20: 1 3e18a6fc
    21: 19 f09eea27
    22: 7 5a601227
    23: 16 4d07047e
    24: 16 26e2a598
    25: 7 e5aa821d
    26: 27 f24ec800
    27: 14 f0e31993
    28: 11 40a1b28c
    29: 16 ac5d2930
    30: 2 b060e211
    31: 20 5b72b5bd
    32: 2 b060e211
    33: 2 c1c33934
    34: 6 b08aa8ff
    35: 21 cb972d9c
    36: 22 4483bd66
    37: 11 f88b4378
    38: 22 9738abf7
    39: 1 3e18a6fc
    40: 1 3e18a6fc
    41: 9 81af9775
    42: 19 b589dfc7
    43: 15 da67296b
    44: 1 152c8259
    45: 22 177ac01b
    46: 27 12456d65
    47: 2 c1c33934
    48: 5 355a3675
    49: 4 19f01290
    50: 3 468a51a4
    51: 5 d3c3e1dc
    52: 1 3e18a6fc
    53: 18 6b0f16aa
    54: 7 84dc7830
    55: 1 3e18a6fc
    56: 12 1e0eb18b
    57: 12 29066ad5
    58: 22 30f72b25
    59: 16 8c8f880c
    """#

@Suite("Captured Variables")
struct CapturedVariableTests {
    @Test("captured variables match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan", "debugger statements"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(capturedVariableScript, moduleName: "captured.js", debugStatements: mode == "debugger statements")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "captured.js")
                : try vm.loadModule(bytecode, sourceURL: "captured.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), capturedVariableExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            _ = try vm.evaluate("__async().then((r) => { globalThis.__result = r; }, (e) => { globalThis.__result = String(e); })")
            try vm.drainMicrotasks()
            #expect(vm.readString(try vm.evaluate("__result")) == capturedVariableAsyncExpected, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("functions, loops, and blocks inside each other match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan", "debugger statements"])
    func nestedCodeMatchesNode(mode: String) throws {
        // The C compiler needs much time for the code of all programs.
        let count = mode == "AOT with UBSan" ? 12 : 60
        let generator = JSVM()
        let source = try #require(generator.readString(try generator.evaluate("\(nestedGenerator)(7, \(count), true)")))
        let expected = nestedExpected.split(separator: "\n").prefix(count).joined(separator: "\n")
        let bytecode = try JSCompiler.compile(source, moduleName: "nested.js", debugStatements: mode == "debugger statements")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "nested.js")
                : try vm.loadModule(bytecode, sourceURL: "nested.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            _ = try vm.run(loaded)
            try vm.drainMicrotasks()
            let difference = textDifference(vm.readString(try vm.evaluate("__result()")), expected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("code above the limits of the bytecode gives an error")
    func limits() throws {
        func compile(_ js: String) -> String {
            do {
                _ = try JSCompiler.compile(js, moduleName: "limits.js")
                return "ok"
            } catch {
                return "\(error)"
            }
        }
        // A function can use 256 variables of the functions around it. A second use of a variable above the limit must not stop the process.
        func captured(_ count: Int) -> String {
            let names = (0..<count).map { "v\($0)" }
            return "(function () { let \(names.joined(separator: " = 0, ")) = 0; return () => { \(names.map { "\($0)++; \($0)++;" }.joined(separator: " ")) }; })"
        }
        #expect(compile(captured(256)) == "ok")
        #expect(compile(captured(257)).contains("too many captured variables"))
        // The compiler stops at the first name above the limit, for reads, writes, and names that go through other functions.
        for use in ["%;", "% = 1;", "[%] = [1];", "typeof %;", "(() => %)();", "{ const f = () => () => { % = 2; }; }"] {
            func program(_ count: Int) -> String {
                let names = (0..<count).map { "v\($0)" }
                let uses = names.map { use.split(separator: "%", omittingEmptySubsequences: false).joined(separator: $0) }.joined(separator: " ")
                return "(function () { let \(names.joined(separator: " = 0, ")) = 0; return () => { \(uses) }; })"
            }
            #expect(compile(program(256)) == "ok", "\(use)")
            #expect(compile(program(257)).contains("too many captured variables"), "\(use)")
        }
        // Each `finally` block is in the code two times, so the compiler must stop before it emits 2^40 copies.
        func nestedFinally(_ count: Int) -> String {
            "function f() { \(String(repeating: "try { g(); } finally { ", count: count)) \(String(repeating: "}", count: count)) }"
        }
        #expect(compile(nestedFinally(8)) == "ok")
        #expect(compile(nestedFinally(40)).contains("too many instructions in one jump"))
    }

    @Test("the lazy mode defers no function that uses variables of the code around it", arguments: [false, true])
    func lazyMode(debugStatements: Bool) throws {
        for lazy in [false, true] {
            let bytecode = try JSCompiler.compile(lazyCaptureScript, moduleName: "lazy.js", debugStatements: debugStatements, lazy: lazy)
            #expect(bytecode.functions.filter { $0.lazyDesc != nil }.map(\.name).contains("deferred") == lazy)
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.dynamicCodeCompiler = .javaScript
                vm.heap.gcStress = gcStress
                let difference = textDifference(vm.readString(try vm.run(try vm.loadModule(bytecode, sourceURL: "lazy.js"))), lazyCaptureExpected)
                #expect(difference == nil, "lazy: \(lazy), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("a variable needs no cell when nested functions only have a variable with the same name")
    func noCellForHiddenNames() throws {
        // These opcodes take an extension word (see BytecodeModule.verifyFunction).
        let extOps = Set([CH_OP_GET_PROP, CH_OP_SET_PROP, CH_OP_CALL_METHOD, CH_OP_GET_GLOBAL, CH_OP_SET_GLOBAL].map { UInt32($0.rawValue) })
        func cells(_ js: String) throws -> Int {
            var count = 0
            for fn in try JSCompiler.compile(js, moduleName: "cells.js").functions {
                var pc = 0
                while pc < fn.code.count {
                    let op = fn.code[pc] & 0xff
                    if op == UInt32(CH_OP_NEW_CELL.rawValue) { count += 1 }
                    pc += extOps.contains(op) ? 2 : 1
                }
            }
            return count
        }
        #expect(try cells("(function (list) { const t = list.map((x, i) => x + i); let s = 0; for (let i = 0; i < 9; i++) { let x = i; x += 2; s += x; } return s + t[0]; })") == 0)
        #expect(try cells("(function () { let i = 0; const f = () => { let s = 0; for (let i = 0; i < 9; i++) s += i; try { s++; } catch (i) { i++; } return s; }; i++; return f() + i; })") == 0)
        #expect(try cells("(function () { let i = 0; const f = () => { { let i = 2; i++; } return i; }; i++; return f() + i; })") == 1)
        // The step function of an async function or generator shares names only with its own outer function.
        for kind in ["async () => { var NAME = 1; await 0; NAME++; return NAME; }", "function* () { var NAME = 1; yield 0; NAME++; return NAME; }"] {
            let code = { (name: String) in "(function () { var i = 0; const f = \(kind.replacing("NAME", with: name)); i++; f(); return i; })" }
            #expect(try cells(code("i")) == cells(code("other")))
        }
    }
}
