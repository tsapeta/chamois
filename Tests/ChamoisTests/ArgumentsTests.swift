import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// `arguments` and rest parameters: calls of all kinds with more arguments than parameters (also in functions with
// `try`), the links between the parameters and the elements of `arguments` in sloppy functions (LLP 0007, Links of
// Arguments), and random sloppy functions. The expected string comes from Node.js.
private let argumentsObjectsScript = #"""
    const out = [];
    const str = (v) => typeof v === "function" ? "function" : Array.isArray(v) || Object.prototype.toString.call(v) === "[object Arguments]" ? "[" + Array.prototype.map.call(v, str).join() + "]" : v && typeof v === "object" ? "{" + Object.keys(v).join() + "}" : typeof v === "string" ? JSON.stringify(v) : String(v);
    const show = (f) => { try { return str(f()); } catch (e) { return e && e.name || "thrown " + str(e); } };
    const j = (x) => str(Array.prototype.slice.call(x));

    // Arguments after the last parameter, in functions with and without `try`, for each kind of call.
    function r1(a, ...rest) { try { a; } catch (e) { } return j(rest); }
    function r2(...rest) { try { rest; } catch (e) { } return j(rest); }
    function r3(a, ...rest) { return j(rest) + "/" + j(arguments); }
    function r4(a, ...rest) { try { a; } catch (e) { return e; } return j(rest) + "/" + j(arguments); }
    function r5(a, b = 7, ...rest) { try { a; } catch (e) { return e; } return b + "/" + j(rest) + "/" + j(arguments); }
    function r6({ x }, [y, z = 5], ...rest) { try { x; } catch (e) { return e; } return [x, y, z] + "/" + j(rest) + "/" + arguments.length + "/" + arguments[2] + "/" + arguments[3]; }
    function r7(a, b) { var c = 1, d = 2; try { c++; d++; } catch (e) { return e; } return c + d + "/" + j(arguments); }
    function r8() { var c = 1, d = 2; try { c++; d++; } catch (e) { return e; } return c + d + "/" + j(arguments); }
    function r9(a) { var g = () => arguments[2] + a; try { a++; } catch (e) { return e; } return g() + "/" + j(arguments); }
    function r10(a, b) { "use strict"; var c = 1; try { c++; a = 5; } catch (e) { return e; } return c + "/" + arguments[2] + "/" + arguments[0] + "/" + arguments.length; }
    function r11() { var c = 1, d = 2, e = 3, f = 4; c += d; e += f; return arguments[0] + "/" + arguments[1] + "/" + arguments[2] + "/" + arguments[arguments.length - 1] + "/" + (c + e); }
    function* r12(a, ...rest) { try { yield a; } catch (e) { } yield j(rest) + "/" + j(arguments); }
    class K { constructor(a, ...rest) { try { this.a = a; } catch (e) { } this.r = j(rest) + "/" + j(arguments); } }
    class L extends K { constructor(a, ...rest) { super(a, ...rest); try { this.b = a; } catch (e) { } this.s = j(rest) + "/" + j(arguments); } }
    class M extends K { }
    function P(a, b) { try { this.a = a; } catch (e) { } this.r = j(arguments); }
    for (const f of [r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11]) {
      for (const n of [2, 3, 4, 5, 6, 7, 9, 12, 20]) {
        const args = [{ x: 1 }, [2]]; for (let i = 2; i < n; i++) args.push(i * 10);
        const all = [() => f(...args), () => f.apply(null, args), () => Reflect.apply(f, null, args), () => f.call(null, ...args), () => f.bind(null, args[0])(...args.slice(1)), () => ({ get m() { return f; } }).m(...args)].map(show);
        out.push(f.name + " " + n + " " + all[0] + " " + all.map((v) => v === all[0] ? "=" : v).join(" "));
      }
      out.push(f.name + " " + show(() => [[1]].map(f)) + show(() => "ab".replace(/(a)(b)/, f)) + show(() => [3, 1, 2].sort(f)) + show(() => [1, 2, 3].reduce(f)) + show(() => Reflect.get(new Proxy({ q: 1 }, { get: f }), "q", 5)) + show(() => JSON.stringify({ a: 1 }, f)));
    }
    for (const C of [K, L, M, P]) for (const n of [1, 2, 3, 5, 8, 13]) {
      const args = []; for (let i = 0; i < n; i++) args.push(i * 3);
      const a = new C(...args), b = Reflect.construct(C, args), c = new (C.bind(null, 1))(...args);
      out.push(C.name + " " + n + " " + [a.a, a.r, a.s, b.r, b.s, c.r, c.s].join(" "));
    }
    for (const n of [1, 2, 3, 5, 8, 13]) { const args = []; for (let i = 0; i < n; i++) args.push(i * 3); out.push("r12 " + n + " " + [...r12.apply(null, args)].join(" ") + " " + [...r12(...args)].join(" ")); }

    // Links between parameters and elements: each function reads one side after a write of the other side.
    function set0(o, v) { o[0] = v; return o; }
    function sum() { let s = 0; for (let i = 0; i < arguments.length; i++) s += Number(arguments[i]); return s; }
    let kept;
    const keep = (o) => { kept = o; return o.length; };
    const links = {
      writeParam(a, b) { a = 9; return [a, arguments[0], arguments.length]; },
      writeElement(a, b) { arguments[0] = 9; return [a, arguments[0], b]; },
      writeBoth(a, b) { a = 8; arguments[1] = 7; return [a, b, arguments[0], arguments[1]]; },
      update(a, b) { a++; b -= 2; return [arguments[0], arguments[1], a, b]; },
      updateElement(a, b) { arguments[0]++; arguments[1] += 5; return [a, b, arguments[0]]; },
      extra(a, b) { arguments[2] = 5; arguments[1] = 6; return [arguments[2], b, arguments.length]; },
      deleted(a, b) { delete arguments[0]; arguments[0] = 4; a = 3; return [a, arguments[0]]; },
      lengthWrite(a, b) { arguments.length = 1; a = 5; return [sum.apply(null, arguments), arguments.length]; },
      callAfter(a, b) { const s = sum.apply(null, arguments); return [s, a, b]; },
      callBefore(a, b) { const x = a + b; return [x, sum.apply(null, arguments)]; },
      escape(a, b) { set0(arguments, 6); return [a, b]; },
      escapeReturn(a, b) { if (a) return keep(arguments); return a; },
      escapeStore(a, b) { keep(arguments); kept[0] = 12; return [a, b, arguments[0]]; },
      escapeLoop(a, b) { const r = []; for (let i = 0; i < 3; i++) { r.push(a); set0(arguments, i); } return r; },
      escapeWhile(a, b) { let n = 0; const r = []; while (n < 3) { r.push(a); if (n === 1) set0(arguments, 5); n++; } return r; },
      escapeTry(a, b) { try { set0(arguments, 5); null.x; } catch (e) { return [a, b]; } },
      escapeFinally(a, b) { try { return a; } finally { set0(arguments, 5); b = a; keep(b); } },
      escapeSwitch(a, b) { switch (b) { case 2: set0(arguments, 3); case 3: return a; default: return b; } },
      escapeLabel(a, b) { out1: { if (b) { set0(arguments, 3); break out1; } return 0; } return a; },
      escapeContinue(a, b) { const r = []; for (let i = 0; i < 3; i++) { if (i === 1) { set0(arguments, i + 5); continue; } r.push(a); } return r; },
      escapeCondition(a, b) { return (b ? set0(arguments, 4) : 0, a); },
      escapeDefault(a, b) { const { q = set0(arguments, 7) } = {}; return [a, q.length]; },
      closureRead(a, b) { const f = () => a; set0(arguments, 4); return f(); },
      closureWrite(a, b) { const f = () => { a = 6; }; f(); return arguments[0]; },
      closureArguments(a, b) { const f = () => arguments; f()[0] = 3; return a; },
      functionWrite(a, b) { function f() { b = 6; } f(); return arguments[1]; },
      innerArguments(a, b) { function f(c) { c = 5; return arguments[0]; } a = 3; return [f(1), arguments[0]]; },
      classRead(a, b) { class Q { m() { return a; } } set0(arguments, 8); return new Q().m(); },
      destructured(a, b) { [a, b] = [b, a]; return [arguments[0], arguments[1]]; },
      destructuredObject(a, b) { ({ a, z: b = 4 } = { a: 7 }); return [arguments[0], arguments[1]]; },
      forIn(a, b) { for (a in { k: 1 }); return arguments[0]; },
      forOf(a, b) { for (b of [4, 5]); return arguments[1]; },
      varAgain(a, b) { var a; var b = 5; return [a, arguments[0], arguments[1]]; },
      functionParam(a, b) { function a() { } return [arguments[0], b]; },
      sameNames: Function("a", "a", "a = 5; return [arguments[0], arguments[1], a];"),
      direct(a, b) { eval("a = 5"); return arguments[0]; },
      directRead(a, b) { arguments[0] = 5; return eval("a"); },
      withRead(a, b) { with ({ arguments: [1, 2, 3] }) { a = arguments[2]; } return [a, arguments[0]]; },
      ownArguments(a, b) { var arguments = [7]; a = 5; return [arguments[0], a]; },
      ownArgumentsNoValue(a, b) { var arguments; a = 5; return [arguments[0], a]; },
      strictMode(a, b) { "use strict"; a = 9; return [a, arguments[0]]; },
      notSimple(a, b = 2) { a = 9; return [a, arguments[0]]; },
      *generator(a, b) { a = 9; yield arguments[0]; arguments[1] = 4; yield b; },
      assigned(a, b) { arguments = [1]; a = 4; return [arguments[0], a]; },
      typeOf(a, b) { a = 4; return [typeof arguments, typeof arguments[0], "0" in arguments, "7" in arguments]; },
      iterated(a, b) { a = 4; return [...arguments]; },
      spread(a, b) { return [sum(...arguments), a, Math.max(...arguments)]; },
      callee(a, b) { return [arguments.callee === links.callee, a]; },
      computed(a, b) { const k = "len" + "gth"; b = 8; return [arguments[k], arguments["1"], arguments[-1], arguments[1.5], arguments[a]]; },
      joined(a, b) { a = 6; return Array.prototype.join.call(arguments, "-"); },
      negative(a, b) { if (!a) arguments[0] = 3; return a; },
    };
    for (const k in links) for (const args of [[1, 2], [1], [1, 2, 3], [], [0, 5, 6, 7]]) {
      const f = links[k], first = show(() => { const v = f.apply(null, args); return v && v.next ? [...v] : v; });
      let same = true;
      for (let i = 0; i < 4; i++) if (show(() => { const v = f(...args); return v && v.next ? [...v] : v; }) !== first) same = false;
      out.push(k + " " + args.length + " " + first + (same ? "" : " changes"));
    }
    // An element that is out of range comes from the prototype.
    Object.prototype[3] = "proto"; Object.defineProperty(Object.prototype, "4", { get() { return typeof this; }, configurable: true });
    function far(a, b) { return [arguments[2], arguments[3], arguments[4], a]; }
    out.push(j(far(1, 2)), j(far.apply(null, [1, 2, 3, 4])), j(far(...[1, 2, 3, 4, 5, 6])));
    delete Object.prototype[3]; delete Object.prototype[4];
    out.push(j(far(1, 2)), j(far(1, 2, 3, 4)));
    // Random functions with parameters, `arguments`, updates, and functions in blocks.
    out.push(...(function () {
    var lines = [];
    var out = [], steps = 0, saved = null;
    function show(x) { return typeof x === "object" && x ? "o" : typeof x === "function" ? "f" : String(x); }
    function log(x) { if (out.length < 400) out.push(show(x)); return x; }
    function sum() { var r = 0; for (var k = 0; k < arguments.length; k++) r += typeof arguments[k] === "number" ? arguments[k] : 1; return r; }
    function poke(x, y) { if (x && typeof x === "object") { x[0] = 70; x[1] = 71; if (y > 3) x[2] = 72; } return 1; }
    var fake = { apply: function (t, x) { x = typeof x === "object" && x ? x : t; if (x && typeof x === "object") { x[0] = 80; x[2] = 82; saved = x; } return 2; } };
    function kick() { if (saved) { saved[0] = 90; saved[1] = 91; } return 3; }
    function f0(a, b) { var c; var i = 1, v = undefined, cnt = 0, n = 3, ob = { x: null, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; let h1 = 8; function inner() { a = 8; }
      for (var i = 0; i < 3; i++) { if (++steps > 200) break; for (var i = 0; i < 3; i++) { if (++steps > 200) break; try { var v = fake.apply(null, arguments); log(v);var v = (c ?? a); log(v); null.x; } catch (e) { log(b); }log(b); if (((() => arguments.length)() - b)) continue; for (var i = 0; i < 3; i++) { if (++steps > 200) break; log(arguments[arguments.length - 1]);log((arguments.length ?? typeof arguments[0])); if (a) break; (arguments[-1] += typeof a);var v = a; log(v); }if ((poke(arguments, b) ? c : a)) { log(sum(...arguments));log(i++); } }var v = typeof a; log(v); if ([typeof a, a].length) break; a; }
      try {  throw 1; } catch (h0) { { function h0() { return 8; } } log(typeof h0); }
      switch (7) { case (saved && saved[0]): { log(typeof g1); function g1() { return 6; } var v = c; log(v);log(arguments[arguments.length - 1]); }try { if (b) { var v = 8; log(v); } null.x; } catch (e) { sum.apply(null, arguments);log((function () { return b; })()); }  case 1: for (var i = 0; i < 3; i++) { if (++steps > 200) break; log(sum(c++, c++));do { if (++steps > 200) break; log(arguments[arguments.length - 1]);log((function (x) { return x + 1; })(([arguments[5], arguments.length].length | sum(c++, a--)))); if (v--) continue; } while (steps % 3 && typeof a);  log(c); }for (;;) { if (++steps > 200) break; try { continue; } finally { try { return (a = a++);var v = ob.x++; log(v); null.x; } catch (e) { log(b); } } break; } break; default: switch (b) { case [(function (x) { return x + 1; })(b), ([c--, a, b][0] < c)].length: log(sum(typeof h0, (cnt++ + v)));switch (c) { case a: return (5 + c);log(typeof b);  case 1: log(inner());var v = ob.x++; log(v);  default: b;log(((sum(5, arguments[arguments.length - 1]) || c) ? (b ||= 5) : b)); } break; case 1: a++;try { typeof b++; } finally { return a;log(ob.x++); }  default: for (var i = 0; i < 3; i++) { if (++steps > 200) break; log((v++ , sum(c, (arguments[2] | arguments.length))));  b; } }return arguments[3]--; }
      for (var i = 0; i < 3; i++) { if (++steps > 200) break; try { log(sum.apply(null, arguments)); } finally { var v = poke(arguments, sum.apply(null, arguments)); log(v); }  switch (kick()) { case b: log((sum(...arguments) , 0));log((() => arguments[1] = 5)());  case 1: log((inner() ? sum(...arguments) : arguments.length));typeof a; break; default: if (sum(...arguments)) { arguments.length;(function (x) { return x + 1; })(arguments[2]); }try { h2 = (b = a++); throw 1; } catch (e) { { function h2() { return 5; } } log(typeof h2); } } }
      return [a, (() => (b = 7))()].length;
      log("e"); return sum.apply(null, arguments); }
    function f1(a) { var b;var c; var i = 1, v = 2.5, cnt = 0, n = 3, ob = { x: "7", 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } };  function inner() { return 1; }
      do { if (++steps > 200) break; if (a) { log(b);{ let g2 = arguments[i]; { function g2() { return 6; }  } log(g2); } }try { try { b;log(c); null.x; } catch (e) { var v = b; log(v); }[(function (x) { return x + arguments.length; })(arguments.length), (sum(7, 7) ? typeof a : ob[0]++)].length; } finally { if (typeof a) { var v = (cnt-- + v); log(v);log((sum(b, c) ? (cnt++ + v) : a)); }L2: { log(c);var v = arguments[5]; log(v); if ((sum(sum(arguments[-1], arguments[i]), (arguments["1"] ? c : arguments[i])) - c)) break L2; log(a);log(a); } }  } while (steps % 3 && arguments[-1]);
      log(c);
      switch (sum(...arguments)) { case c: do { if (++steps > 200) break; if (arguments[0.5]) { return a;log(c); }  } while (steps % 3 && ((a ? a : c) + 6));if (v--) function h1() { return 3; }  case 1: L1: { a;arguments["1"]; if (arguments[0]) break L1; for (var i = 0; i < 3; i++) { if (++steps > 200) break; log(a);  log(c);log(typeof a); } }  default: for (var i = 0; i < 3; i++) { if (++steps > 200) break; for (var i = 0; i < 3; i++) { if (++steps > 200) break; log(v--);var v = ((function (x) { return x + 1; })(c) || a); log(v);  c;c; }  for (var i = 0; i < 3; i++) { if (++steps > 200) break; log((a ? i++ : b));  sum(sum.apply(null, arguments), b);b; } } }
      do { if (++steps > 200) break; do { if (++steps > 200) break; log((8 + arguments[arguments.length - 1]));var v = typeof b; log(v);  } while (steps % 3 && b); if (ob["1"]--) continue; } while (steps % 3 && i++);
      log("e"); return a; }
    function f2(a) { var b;var c; var i = 1, v = 1, cnt = 0, n = 3, ob = { x: "7", 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; var h0; function inner() { return 1; }
      while (n-- > 0) { function g0() { return 3; } if (a) break; }
      if (c) { if (b) { L2: { log(arguments[arguments.length - 1]); if (b) break L2; log(b); } } else { log((() => { log(typeof g2); { function g2() { return 1; } } return typeof g2; })());log(sum.apply(null, arguments)); } } else { do { if (++steps > 200) break; if (a) { b;log(([typeof h2, i--].length ? a : typeof a)); }log(b); if (b) continue; } while (steps % 3 && typeof arguments); }
      arguments.length;
      log("e"); return (cnt-- + v); }
    function f3(a, b) { var c; var i = 1, v = "4", cnt = 0, n = 3, ob = { x: "7", 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; var h0; function inner() { return 1; }
      for (;;) { if (++steps > 200) break; try { for (var i = 0; i < 3; i++) { if (++steps > 200) break; do { if (++steps > 200) break; return a; if (b++) continue; } while (steps % 3 && c); if (a) continue; a; } } finally { log((c--, 2));var v = fake.apply(null, arguments); log(v); } break; }
      try { log((function (x) { return x + 1; })(a));log(sum((sum(c--, b++) && v++), b)); } finally { for (var b of [1, 2]) { if (++steps > 200) break; for (var i = 0; i < 3; i++) { if (++steps > 200) break; arguments[2]++;  return (4 , delete arguments[2]); } }{ log(typeof g1); function g1() { return 7; } for (var q of [1, 2]) { if (++steps > 200) break; return [fake.apply(null, arguments), 1].length; } } }
      L0: { for (var i = 0; i < 3; i++) { if (++steps > 200) break; if (ob.x++) function g2() { return 7; }  return sum((() => (b = 7))(), (arguments[0.5] += typeof h0)); }log(i--); if (typeof a) break L0; log(arguments[2]--); }
      try { log((b--, 2)); throw 1; } catch (e) { for (;;) { if (++steps > 200) break; try { { let g2 = sum.apply(null, arguments); { function g2() { return 6; } g2 = arguments[a]--; } log(g2); } } finally { for (var q of [1, 2]) { if (++steps > 200) break; return typeof g0; }try { sum(...arguments);sum(...arguments); null.x; } catch (e) { log(arguments.length); } } break; } }
      log("e"); return [(function (x) { return x + arguments.length; })(sum.apply(null, arguments)), a].length; }
    function f4(a) { var b;var c; var i = 1, v = ob, cnt = 0, n = 3, ob = { x: 1, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; var h0; function inner() { a = 8; }
      log(arguments[0.5]);
      log("e"); return arguments.length; }
    function f5(a) { var b;var c; var i = 1, v = "4", cnt = 0, n = 3, ob = { x: 1, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; function g1() { return 78; } var h0 = 5; function inner() { return b; }
      log((arguments[a] += (a--, 2)));
      switch ((() => b++)()) { case 1:  function c() { return 8; } case 0: if ([c--, a, b][0]) { log((function (x) { return x + 1; })(typeof c++));if (delete arguments[1]) { log((c--, 2)); } }var v = (() => arguments[0])(); log(v); }
      if (ob.x--) { for (;;) { if (++steps > 200) break; try { break; } finally { L2: { (cnt-- + v); if (sum((arguments[0.5] = [c++, a, b][0]), ((c = c++) | [arguments[-1], 4].length))) break L2; log((() => a++)());log(typeof h1); }for (var i = 0; i < 3; i++) { if (++steps > 200) break; log(ob.x--);sum.apply(null, arguments);  log(c); } } break; } }
      L0: { return (() => arguments.length)();switch (fake.apply(arguments, (cnt++ + v))) { case a: if (delete arguments[1]) { b; } break; case 1: for (;;) { if (++steps > 200) break; try { (saved && saved[0]);log(arguments[a]); } finally { log(b); } break; }return a; break; default: for (;;) { if (++steps > 200) break; try { continue; } finally { log(sum.apply(null, arguments)); } break; }try { log(c); throw 1; } catch (e) { var v = (function () { return b; })(); log(v); } } if ((() => a++)()) break L0; try { log(typeof h1); throw 1; } catch (h1) { { function h1() { return 0; } } log(typeof h1); } }
      log("e"); return (function () { var a = 3; return a; })(); }
    function f6(a) { var b;var c; var i = 1, v = 1, cnt = 0, n = 3, ob = { x: null, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } };  function inner() { return 1; }
      if (a) { for (var i = 0; i < 3; i++) { if (++steps > 200) break; if (b) { log(((typeof g0 + b) | (function (x) { return x + 1; })(c))); } if (c) continue; for (var q of [1, 2]) { if (++steps > 200) break; log(arguments[5]); } } }
      log("e"); return 1; }
    function f7(a, b, c) {  var i = 1, v = ob, cnt = 0, n = 3, ob = { x: null, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; function g1() { return 78; } var h0 = 5; function inner() { return 1; }
      b;
      for (;;) { if (++steps > 200) break; try { continue; } finally { L1: { log(a); if (a) break L1; log(c); } } break; }
      log(c);
      for (var q of arguments) { if (++steps > 200) break; do { if (++steps > 200) break; for (var i = 0; i < 3; i++) { if (++steps > 200) break; var v = (c | a); log(v);  arguments[i]; }  } while (steps % 3 && a);return b; }
      log(c);
      log("e"); return c; }
    function f8(a, b) { var c; var i = 1, v = 1, cnt = 0, n = 3, ob = { x: null, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; function g0() { return 77; } function inner() { return b; }
      log(a);
      if (arguments[1]) function c() { return 5; }
      for (let g0 of [1, 2]) { { function g0() { return 4; } } log(typeof g0); }
      for (var i = 0; i < 3; i++) { if (++steps > 200) break; var b = (7 - (function (x) { return x + 1; })(sum(7, a)));with ({ a: 1, z: 2 }) { log(a); a = 3; } if (typeof a++) continue; for (var b of arguments) { if (++steps > 200) break; for (var g2 of [1, 2]) { { function g2() { return 7; } } log(typeof g2); }try { log(c);log((saved = arguments, 1));  } catch (e) { var v = c; log(v);c; } } }
      for (var a of arguments) { if (++steps > 200) break; try { log(arguments.length);var a; } finally { log(b);(function (x) { return x + 1; })(a); } }
      log("e"); return c; }
    function f9(a, b, c) {  var i = 1, v = 2.5, cnt = 0, n = 3, ob = { x: null, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } };  function inner() { return 1; }
      v--;
      if (b) function g0() { return 4; }
      if (arguments["1"]) { switch (sum(b, [c, (arguments.length - arguments[a])].length)) { case 1:  function g1() { return 0; } case 2: for (var q of arguments) { if (++steps > 200) break; log(a); } }{ function h1() { return 8; } log((() => h1)()()); } } else { log(i++); }
      do { if (++steps > 200) break; for (var i = 0; i < 3; i++) { if (++steps > 200) break; log(c);  a; } if ([arguments[2], [arguments[1], a].length].length) continue; } while (steps % 3 && (c ??= (() => a)()));
      log("e"); return [a, ((function () { return a; })() ? sum(arguments[1], a) : b)].length; }
    function f10(a, b, c) {  var i = 1, v = ob, cnt = 0, n = 3, ob = { x: 1, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; let h1 = 8; function inner() { return b; }
      log((() => {  { function c() { return 8; } } return typeof c; })());
      do { if (++steps > 200) break; L1: { if (c) { log(c); } else { typeof arguments[0];var v = typeof arguments; log(v); } if (b) break L1; do { if (++steps > 200) break; b; if (b) continue; } while (steps % 3 && (ob.x++ ? ((arguments[3] || b) ? b : (c = b--)) : sum.apply(null, arguments)));log(a); }log(a); if (0) continue; } while (steps % 3 && arguments[-1]);
      if ((() => b++)()) function c() { return 7; }
      log((() => { log(typeof h0); { function h0() { return 3; } } return typeof h0; })());
      if ((saved && saved[0])) { for (var q of [1, 2]) { if (++steps > 200) break; for (;;) { if (++steps > 200) break; try { log(sum(b++, c++));return v++; } finally { var v = sum(...arguments); log(v);(cnt++ + v); } break; } }var v = sum(...arguments); log(v); }
      log("e"); return b; }
    function f11(a) { var b;var c; var i = 1, v = undefined, cnt = 0, n = 3, ob = { x: null, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; let h1 = 8; function inner() { return 1; }
      log(arguments[2]);
      arguments[-1];
      for (var i = 0; i < 3; i++) { if (++steps > 200) break; if (delete arguments[1]) { log(delete arguments[0]); function g1() { return 5; } } else {  }  log((() => {  { function h1() { return 0; } } return typeof h1; })()); }
      var v = b; log(v);
      do { if (++steps > 200) break; if ((() => c--)()) { (arguments[3] = a);if (fake.apply(null, arguments)) { var v = delete arguments[0]; log(v);log(b); } else { log(typeof arguments[0]);(arguments["1"] = (c = (() => arguments[1] = 5)())); } } else { switch ((8 && sum(...arguments))) { case 1:  function h2() { return 3; } case 3: log((c && a)); }for (var i = 0; i < 3; i++) { if (++steps > 200) break; var v = a; log(v); if (delete arguments[0]) continue; log(c);return [a--, a, b][0]; } }log(c);  } while (steps % 3 && poke.apply(null, arguments));
      log("e"); return arguments.length; }
    function f12(a, b) { var c; var i = 1, v = undefined, cnt = 0, n = 3, ob = { x: null, 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } }; function g0() { return 77; } function inner() { return 1; }
      { function a() { return 8; } log((() => a)()()); }
      for (;;) { if (++steps > 200) break; try { continue; } finally { L1: { {  function h2() { return 7; } log((arguments[1] ? fake.apply(arguments, 5) : (fake.apply(null, arguments) ? delete arguments[0] : poke.apply(a, arguments)))); }for (var i = 0; i < 3; i++) { if (++steps > 200) break; var v = typeof a; log(v);  var v = [delete arguments[0], sum(a--, b++)].length; log(v);(kick() | [(() => arguments.length)(), fake.apply(null, arguments)].length); } if ((arguments.length ? arguments[2] : typeof a)) break L1; for (var i = 0; i < 3; i++) { if (++steps > 200) break; log(ob[a]--);inner();  log(sum.apply(null, arguments)); } }log((function (x) { return x + arguments.length; })(a)); } break; }
      log("e"); return sum(c, (() => (b = 7))()); }
    function f13(a) { var b;var c; var i = 1, v = ob, cnt = 0, n = 3, ob = { x: "7", 0: 5, 1: '6', valueOf: function () { cnt++; return 3; } };  function inner() { return a + 1; }
      for (;;) { if (++steps > 200) break; try { continue; } finally { switch ((() => arguments[0])()) { case (() => b--)(): do { if (++steps > 200) break; fake.apply(null, arguments);var v = ob.x++; log(v);  } while (steps % 3 && (function (x) { return x + 1; })(ob.x++)); break; case 1: L2: { b;arguments.length; if ((a ??= poke.apply(this, arguments))) break L2; log(sum(a--, a--));c; } break; default: function a() { return 1; }for (var i = 0; i < 3; i++) { if (++steps > 200) break; log(poke(arguments, fake.apply(null, arguments))); if ((function () { return b; })()) break; log(((function (x) { return x + arguments.length; })((b && arguments[a])) + arguments.length)); } } } break; }
      log(arguments[i]);
      log("e"); return b; }
    var sets = [[], [1], [1, 2], [3, 4, 5], [6, 7, 8, 9, 10], ["12", { q: 1, valueOf: function () { return 21; } }], [undefined, null, 2.5]];
    for (var fi = 0; fi < 14; fi++) { var fn = eval("f" + fi), row = []; for (var round = 0; round < (typeof ROUNDS === "number" ? ROUNDS : 3); round++) for (var si = 0; si < sets.length; si++) { out = []; steps = 0; saved = null; var v; try { v = show(fn.apply(si % 2 ? { t: 1 } : null, sets[si].slice())); } catch (e) { v = e && e.name || show(e); }
      try { if (si === 3) v += show(new fn(3, 4, 5)); } catch (e) { v += e && e.name || show(e); }
      var line = v + ":" + out.join(",").slice(0, 3000); if (round === 0) row.push(line); else if (row[si] !== line) row.push("ROUND " + round + " set " + si + " " + line); } lines.push((fi + " " + row.join(" | ")).replace(/function [a-z0-9]*\(\) \{[^}]*\}/g, "function")); }
    return lines;
    })());
    out.join("\n")
    """#

private let argumentsObjectsExpected = #"""
    r1 2 "[[2]]" = = = = = =
    r1 3 "[[2],20]" = = = = = =
    r1 4 "[[2],20,30]" = = = = = =
    r1 5 "[[2],20,30,40]" = = = = = =
    r1 6 "[[2],20,30,40,50]" = = = = = =
    r1 7 "[[2],20,30,40,50,60]" = = = = = =
    r1 9 "[[2],20,30,40,50,60,70,80]" = = = = = =
    r1 12 "[[2],20,30,40,50,60,70,80,90,100,110]" = = = = = =
    r1 20 "[[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]" = = = = = =
    r1 ["[0,[[1]]]"]"[\"a\",\"b\",0,\"ab\"]"[3,1,2]"[3,2,[1,2,3]]""[\"q\",5]""\"[{a}]\""
    r2 2 "[{x},[2]]" = = = = = =
    r2 3 "[{x},[2],20]" = = = = = =
    r2 4 "[{x},[2],20,30]" = = = = = =
    r2 5 "[{x},[2],20,30,40]" = = = = = =
    r2 6 "[{x},[2],20,30,40,50]" = = = = = =
    r2 7 "[{x},[2],20,30,40,50,60]" = = = = = =
    r2 9 "[{x},[2],20,30,40,50,60,70,80]" = = = = = =
    r2 12 "[{x},[2],20,30,40,50,60,70,80,90,100,110]" = = = = = =
    r2 20 "[{x},[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]" = = = = = =
    r2 ["[[1],0,[[1]]]"]"[\"ab\",\"a\",\"b\",0,\"ab\"]"[3,1,2]"[\"[1,2,1,[1,2,3]]\",3,2,[1,2,3]]""[{q},\"q\",5]""\"[\\\"\\\",{a}]\""
    r3 2 "[[2]]/[{x},[2]]" = = = = = =
    r3 3 "[[2],20]/[{x},[2],20]" = = = = = =
    r3 4 "[[2],20,30]/[{x},[2],20,30]" = = = = = =
    r3 5 "[[2],20,30,40]/[{x},[2],20,30,40]" = = = = = =
    r3 6 "[[2],20,30,40,50]/[{x},[2],20,30,40,50]" = = = = = =
    r3 7 "[[2],20,30,40,50,60]/[{x},[2],20,30,40,50,60]" = = = = = =
    r3 9 "[[2],20,30,40,50,60,70,80]/[{x},[2],20,30,40,50,60,70,80]" = = = = = =
    r3 12 "[[2],20,30,40,50,60,70,80,90,100,110]/[{x},[2],20,30,40,50,60,70,80,90,100,110]" = = = = = =
    r3 20 "[[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]/[{x},[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]" = = = = = =
    r3 ["[0,[[1]]]/[[1],0,[[1]]]"]"[\"a\",\"b\",0,\"ab\"]/[\"ab\",\"a\",\"b\",0,\"ab\"]"[3,1,2]"[3,2,[1,2,3]]/[\"[2,1,[1,2,3]]/[1,2,1,[1,2,3]]\",3,2,[1,2,3]]""[\"q\",5]/[{q},\"q\",5]""\"[{a}]/[\\\"\\\",{a}]\""
    r4 2 "[[2]]/[{x},[2]]" = = = = = =
    r4 3 "[[2],20]/[{x},[2],20]" = = = = = =
    r4 4 "[[2],20,30]/[{x},[2],20,30]" = = = = = =
    r4 5 "[[2],20,30,40]/[{x},[2],20,30,40]" = = = = = =
    r4 6 "[[2],20,30,40,50]/[{x},[2],20,30,40,50]" = = = = = =
    r4 7 "[[2],20,30,40,50,60]/[{x},[2],20,30,40,50,60]" = = = = = =
    r4 9 "[[2],20,30,40,50,60,70,80]/[{x},[2],20,30,40,50,60,70,80]" = = = = = =
    r4 12 "[[2],20,30,40,50,60,70,80,90,100,110]/[{x},[2],20,30,40,50,60,70,80,90,100,110]" = = = = = =
    r4 20 "[[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]/[{x},[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]" = = = = = =
    r4 ["[0,[[1]]]/[[1],0,[[1]]]"]"[\"a\",\"b\",0,\"ab\"]/[\"ab\",\"a\",\"b\",0,\"ab\"]"[3,1,2]"[3,2,[1,2,3]]/[\"[2,1,[1,2,3]]/[1,2,1,[1,2,3]]\",3,2,[1,2,3]]""[\"q\",5]/[{q},\"q\",5]""\"[{a}]/[\\\"\\\",{a}]\""
    r5 2 "2/[]/[{x},[2]]" = = = = = =
    r5 3 "2/[20]/[{x},[2],20]" = = = = = =
    r5 4 "2/[20,30]/[{x},[2],20,30]" = = = = = =
    r5 5 "2/[20,30,40]/[{x},[2],20,30,40]" = = = = = =
    r5 6 "2/[20,30,40,50]/[{x},[2],20,30,40,50]" = = = = = =
    r5 7 "2/[20,30,40,50,60]/[{x},[2],20,30,40,50,60]" = = = = = =
    r5 9 "2/[20,30,40,50,60,70,80]/[{x},[2],20,30,40,50,60,70,80]" = = = = = =
    r5 12 "2/[20,30,40,50,60,70,80,90,100,110]/[{x},[2],20,30,40,50,60,70,80,90,100,110]" = = = = = =
    r5 20 "2/[20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]/[{x},[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]" = = = = = =
    r5 ["0/[[[1]]]/[[1],0,[[1]]]"]"a/[\"b\",0,\"ab\"]/[\"ab\",\"a\",\"b\",0,\"ab\"]"[3,1,2]"3/[2,[1,2,3]]/[\"2/[1,[1,2,3]]/[1,2,1,[1,2,3]]\",3,2,[1,2,3]]""q/[5]/[{q},\"q\",5]""\"[object Object]/[]/[\\\"\\\",{a}]\""
    r6 2 "1,2,5/[]/2/undefined/undefined" = = = = = =
    r6 3 "1,2,5/[20]/3/20/undefined" = = = = = =
    r6 4 "1,2,5/[20,30]/4/20/30" = = = = = =
    r6 5 "1,2,5/[20,30,40]/5/20/30" = = = = = =
    r6 6 "1,2,5/[20,30,40,50]/6/20/30" = = = = = =
    r6 7 "1,2,5/[20,30,40,50,60]/7/20/30" = = = = = =
    r6 9 "1,2,5/[20,30,40,50,60,70,80]/9/20/30" = = = = = =
    r6 12 "1,2,5/[20,30,40,50,60,70,80,90,100,110]/12/20/30" = = = = = =
    r6 20 "1,2,5/[20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]/20/20/30" = = = = = =
    r6 TypeError",a,5/[\"b\",0,\"ab\"]/5/b/0"TypeErrorTypeError",q,5/[5]/3/5/undefined"TypeError
    r7 2 "5/[{x},[2]]" = = = = = =
    r7 3 "5/[{x},[2],20]" = = = = = =
    r7 4 "5/[{x},[2],20,30]" = = = = = =
    r7 5 "5/[{x},[2],20,30,40]" = = = = = =
    r7 6 "5/[{x},[2],20,30,40,50]" = = = = = =
    r7 7 "5/[{x},[2],20,30,40,50,60]" = = = = = =
    r7 9 "5/[{x},[2],20,30,40,50,60,70,80]" = = = = = =
    r7 12 "5/[{x},[2],20,30,40,50,60,70,80,90,100,110]" = = = = = =
    r7 20 "5/[{x},[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]" = = = = = =
    r7 ["5/[[1],0,[[1]]]"]"5/[\"ab\",\"a\",\"b\",0,\"ab\"]"[3,1,2]"5/[\"5/[1,2,1,[1,2,3]]\",3,2,[1,2,3]]""5/[{q},\"q\",5]""\"5/[\\\"\\\",{a}]\""
    r8 2 "5/[{x},[2]]" = = = = = =
    r8 3 "5/[{x},[2],20]" = = = = = =
    r8 4 "5/[{x},[2],20,30]" = = = = = =
    r8 5 "5/[{x},[2],20,30,40]" = = = = = =
    r8 6 "5/[{x},[2],20,30,40,50]" = = = = = =
    r8 7 "5/[{x},[2],20,30,40,50,60]" = = = = = =
    r8 9 "5/[{x},[2],20,30,40,50,60,70,80]" = = = = = =
    r8 12 "5/[{x},[2],20,30,40,50,60,70,80,90,100,110]" = = = = = =
    r8 20 "5/[{x},[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]" = = = = = =
    r8 ["5/[[1],0,[[1]]]"]"5/[\"ab\",\"a\",\"b\",0,\"ab\"]"[3,1,2]"5/[\"5/[1,2,1,[1,2,3]]\",3,2,[1,2,3]]""5/[{q},\"q\",5]""\"5/[\\\"\\\",{a}]\""
    r9 2 "NaN/[NaN,[2]]" = = = = = =
    r9 3 "NaN/[NaN,[2],20]" = = = = = =
    r9 4 "NaN/[NaN,[2],20,30]" = = = = = =
    r9 5 "NaN/[NaN,[2],20,30,40]" = = = = = =
    r9 6 "NaN/[NaN,[2],20,30,40,50]" = = = = = =
    r9 7 "NaN/[NaN,[2],20,30,40,50,60]" = = = = = =
    r9 9 "NaN/[NaN,[2],20,30,40,50,60,70,80]" = = = = = =
    r9 12 "NaN/[NaN,[2],20,30,40,50,60,70,80,90,100,110]" = = = = = =
    r9 20 "NaN/[NaN,[2],20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190]" = = = = = =
    r9 ["12/[2,0,[[1]]]"]"bNaN/[NaN,\"a\",\"b\",0,\"ab\"]"[3,1,2]"NaN/[NaN,3,2,[1,2,3]]""NaN/[NaN,\"q\",5]""\"NaN/[1,{a}]\""
    r10 2 "2/undefined/[object Object]/2" = = = = = =
    r10 3 "2/20/[object Object]/3" = = = = = =
    r10 4 "2/20/[object Object]/4" = = = = = =
    r10 5 "2/20/[object Object]/5" = = = = = =
    r10 6 "2/20/[object Object]/6" = = = = = =
    r10 7 "2/20/[object Object]/7" = = = = = =
    r10 9 "2/20/[object Object]/9" = = = = = =
    r10 12 "2/20/[object Object]/12" = = = = = =
    r10 20 "2/20/[object Object]/20" = = = = = =
    r10 ["2/1/1/3"]"2/b/ab/5"[3,1,2]"2/2/2/1/1/4/4""2/5/[object Object]/3""\"2/undefined//2\""
    r11 2 "[object Object]/2/undefined/2/10" = = = = = =
    r11 3 "[object Object]/2/20/20/10" = = = = = =
    r11 4 "[object Object]/2/20/30/10" = = = = = =
    r11 5 "[object Object]/2/20/40/10" = = = = = =
    r11 6 "[object Object]/2/20/50/10" = = = = = =
    r11 7 "[object Object]/2/20/60/10" = = = = = =
    r11 9 "[object Object]/2/20/80/10" = = = = = =
    r11 12 "[object Object]/2/20/110/10" = = = = = =
    r11 20 "[object Object]/2/20/190/10" = = = = = =
    r11 ["1/0/1/1/10"]"ab/a/b/ab/10"[3,1,2]"1/2/1/1,2,3/10/3/2/1,2,3/10""[object Object]/q/5/5/10""\"/[object Object]/undefined/[object Object]/10\""
    K 1 0 []/[0]  []/[0]  [0]/[1,0] 
    K 2 0 [3]/[0,3]  [3]/[0,3]  [0,3]/[1,0,3] 
    K 3 0 [3,6]/[0,3,6]  [3,6]/[0,3,6]  [0,3,6]/[1,0,3,6] 
    K 5 0 [3,6,9,12]/[0,3,6,9,12]  [3,6,9,12]/[0,3,6,9,12]  [0,3,6,9,12]/[1,0,3,6,9,12] 
    K 8 0 [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21]  [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21]  [0,3,6,9,12,15,18,21]/[1,0,3,6,9,12,15,18,21] 
    K 13 0 [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36]  [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36]  [0,3,6,9,12,15,18,21,24,27,30,33,36]/[1,0,3,6,9,12,15,18,21,24,27,30,33,36] 
    L 1 0 []/[0] []/[0] []/[0] []/[0] [0]/[1,0] [0]/[1,0]
    L 2 0 [3]/[0,3] [3]/[0,3] [3]/[0,3] [3]/[0,3] [0,3]/[1,0,3] [0,3]/[1,0,3]
    L 3 0 [3,6]/[0,3,6] [3,6]/[0,3,6] [3,6]/[0,3,6] [3,6]/[0,3,6] [0,3,6]/[1,0,3,6] [0,3,6]/[1,0,3,6]
    L 5 0 [3,6,9,12]/[0,3,6,9,12] [3,6,9,12]/[0,3,6,9,12] [3,6,9,12]/[0,3,6,9,12] [3,6,9,12]/[0,3,6,9,12] [0,3,6,9,12]/[1,0,3,6,9,12] [0,3,6,9,12]/[1,0,3,6,9,12]
    L 8 0 [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21] [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21] [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21] [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21] [0,3,6,9,12,15,18,21]/[1,0,3,6,9,12,15,18,21] [0,3,6,9,12,15,18,21]/[1,0,3,6,9,12,15,18,21]
    L 13 0 [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36] [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36] [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36] [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36] [0,3,6,9,12,15,18,21,24,27,30,33,36]/[1,0,3,6,9,12,15,18,21,24,27,30,33,36] [0,3,6,9,12,15,18,21,24,27,30,33,36]/[1,0,3,6,9,12,15,18,21,24,27,30,33,36]
    M 1 0 []/[0]  []/[0]  [0]/[1,0] 
    M 2 0 [3]/[0,3]  [3]/[0,3]  [0,3]/[1,0,3] 
    M 3 0 [3,6]/[0,3,6]  [3,6]/[0,3,6]  [0,3,6]/[1,0,3,6] 
    M 5 0 [3,6,9,12]/[0,3,6,9,12]  [3,6,9,12]/[0,3,6,9,12]  [0,3,6,9,12]/[1,0,3,6,9,12] 
    M 8 0 [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21]  [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21]  [0,3,6,9,12,15,18,21]/[1,0,3,6,9,12,15,18,21] 
    M 13 0 [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36]  [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36]  [0,3,6,9,12,15,18,21,24,27,30,33,36]/[1,0,3,6,9,12,15,18,21,24,27,30,33,36] 
    P 1 0 [0]  [0]  [1,0] 
    P 2 0 [0,3]  [0,3]  [1,0,3] 
    P 3 0 [0,3,6]  [0,3,6]  [1,0,3,6] 
    P 5 0 [0,3,6,9,12]  [0,3,6,9,12]  [1,0,3,6,9,12] 
    P 8 0 [0,3,6,9,12,15,18,21]  [0,3,6,9,12,15,18,21]  [1,0,3,6,9,12,15,18,21] 
    P 13 0 [0,3,6,9,12,15,18,21,24,27,30,33,36]  [0,3,6,9,12,15,18,21,24,27,30,33,36]  [1,0,3,6,9,12,15,18,21,24,27,30,33,36] 
    r12 1 0 []/[0] 0 []/[0]
    r12 2 0 [3]/[0,3] 0 [3]/[0,3]
    r12 3 0 [3,6]/[0,3,6] 0 [3,6]/[0,3,6]
    r12 5 0 [3,6,9,12]/[0,3,6,9,12] 0 [3,6,9,12]/[0,3,6,9,12]
    r12 8 0 [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21] 0 [3,6,9,12,15,18,21]/[0,3,6,9,12,15,18,21]
    r12 13 0 [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36] 0 [3,6,9,12,15,18,21,24,27,30,33,36]/[0,3,6,9,12,15,18,21,24,27,30,33,36]
    writeParam 2 [9,9,2]
    writeParam 1 [9,9,1]
    writeParam 3 [9,9,3]
    writeParam 0 [9,undefined,0]
    writeParam 4 [9,9,4]
    writeElement 2 [9,9,2]
    writeElement 1 [9,9,undefined]
    writeElement 3 [9,9,2]
    writeElement 0 [undefined,9,undefined]
    writeElement 4 [9,9,5]
    writeBoth 2 [8,7,8,7]
    writeBoth 1 [8,undefined,8,7]
    writeBoth 3 [8,7,8,7]
    writeBoth 0 [8,undefined,undefined,7]
    writeBoth 4 [8,7,8,7]
    update 2 [2,0,2,0]
    update 1 [2,undefined,2,NaN]
    update 3 [2,0,2,0]
    update 0 [undefined,undefined,NaN,NaN]
    update 4 [1,3,1,3]
    updateElement 2 [2,7,2]
    updateElement 1 [2,undefined,2]
    updateElement 3 [2,7,2]
    updateElement 0 [undefined,undefined,NaN]
    updateElement 4 [1,10,1]
    extra 2 [5,6,2]
    extra 1 [5,undefined,1]
    extra 3 [5,6,3]
    extra 0 [5,undefined,0]
    extra 4 [5,6,4]
    deleted 2 [3,4]
    deleted 1 [3,4]
    deleted 3 [3,4]
    deleted 0 [3,4]
    deleted 4 [3,4]
    lengthWrite 2 [5,1]
    lengthWrite 1 [5,1]
    lengthWrite 3 [5,1]
    lengthWrite 0 [NaN,1]
    lengthWrite 4 [5,1]
    callAfter 2 [3,1,2]
    callAfter 1 [1,1,undefined]
    callAfter 3 [6,1,2]
    callAfter 0 [0,undefined,undefined]
    callAfter 4 [18,0,5]
    callBefore 2 [3,3]
    callBefore 1 [NaN,1]
    callBefore 3 [3,6]
    callBefore 0 [NaN,0]
    callBefore 4 [5,18]
    escape 2 [6,2]
    escape 1 [6,undefined]
    escape 3 [6,2]
    escape 0 [undefined,undefined]
    escape 4 [6,5]
    escapeReturn 2 2
    escapeReturn 1 1
    escapeReturn 3 3
    escapeReturn 0 undefined
    escapeReturn 4 0
    escapeStore 2 [12,2,12]
    escapeStore 1 [12,undefined,12]
    escapeStore 3 [12,2,12]
    escapeStore 0 [undefined,undefined,12]
    escapeStore 4 [12,5,12]
    escapeLoop 2 [1,0,1]
    escapeLoop 1 [1,0,1]
    escapeLoop 3 [1,0,1]
    escapeLoop 0 [undefined,undefined,undefined]
    escapeLoop 4 [0,0,1]
    escapeWhile 2 [1,1,5]
    escapeWhile 1 [1,1,5]
    escapeWhile 3 [1,1,5]
    escapeWhile 0 [undefined,undefined,undefined]
    escapeWhile 4 [0,0,5]
    escapeTry 2 [5,2]
    escapeTry 1 [5,undefined]
    escapeTry 3 [5,2]
    escapeTry 0 [undefined,undefined]
    escapeTry 4 [5,5]
    escapeFinally 2 1
    escapeFinally 1 1
    escapeFinally 3 1
    escapeFinally 0 TypeError
    escapeFinally 4 0
    escapeSwitch 2 3
    escapeSwitch 1 undefined
    escapeSwitch 3 3
    escapeSwitch 0 undefined
    escapeSwitch 4 5
    escapeLabel 2 3
    escapeLabel 1 0
    escapeLabel 3 3
    escapeLabel 0 0
    escapeLabel 4 3
    escapeContinue 2 [1,6]
    escapeContinue 1 [1,6]
    escapeContinue 3 [1,6]
    escapeContinue 0 [undefined,undefined]
    escapeContinue 4 [0,6]
    escapeCondition 2 4
    escapeCondition 1 1
    escapeCondition 3 4
    escapeCondition 0 undefined
    escapeCondition 4 4
    escapeDefault 2 [7,2]
    escapeDefault 1 [7,1]
    escapeDefault 3 [7,3]
    escapeDefault 0 [undefined,0]
    escapeDefault 4 [7,4]
    closureRead 2 4
    closureRead 1 4
    closureRead 3 4
    closureRead 0 undefined
    closureRead 4 4
    closureWrite 2 6
    closureWrite 1 6
    closureWrite 3 6
    closureWrite 0 undefined
    closureWrite 4 6
    closureArguments 2 3
    closureArguments 1 3
    closureArguments 3 3
    closureArguments 0 undefined
    closureArguments 4 3
    functionWrite 2 6
    functionWrite 1 undefined
    functionWrite 3 6
    functionWrite 0 undefined
    functionWrite 4 6
    innerArguments 2 [5,3]
    innerArguments 1 [5,3]
    innerArguments 3 [5,3]
    innerArguments 0 [5,undefined]
    innerArguments 4 [5,3]
    classRead 2 8
    classRead 1 8
    classRead 3 8
    classRead 0 undefined
    classRead 4 8
    destructured 2 [2,1]
    destructured 1 [undefined,undefined]
    destructured 3 [2,1]
    destructured 0 [undefined,undefined]
    destructured 4 [5,0]
    destructuredObject 2 [7,4]
    destructuredObject 1 [7,undefined]
    destructuredObject 3 [7,4]
    destructuredObject 0 [undefined,undefined]
    destructuredObject 4 [7,4]
    forIn 2 "k"
    forIn 1 "k"
    forIn 3 "k"
    forIn 0 undefined
    forIn 4 "k"
    forOf 2 5
    forOf 1 undefined
    forOf 3 5
    forOf 0 undefined
    forOf 4 5
    varAgain 2 [1,1,5]
    varAgain 1 [1,1,undefined]
    varAgain 3 [1,1,5]
    varAgain 0 [undefined,undefined,undefined]
    varAgain 4 [0,0,5]
    functionParam 2 [function,2]
    functionParam 1 [function,undefined]
    functionParam 3 [function,2]
    functionParam 0 [undefined,undefined]
    functionParam 4 [function,5]
    sameNames 2 [1,5,5]
    sameNames 1 [1,undefined,5]
    sameNames 3 [1,5,5]
    sameNames 0 [undefined,undefined,5]
    sameNames 4 [0,5,5]
    direct 2 5
    direct 1 5
    direct 3 5
    direct 0 undefined
    direct 4 5
    directRead 2 5
    directRead 1 5
    directRead 3 5
    directRead 0 undefined
    directRead 4 5
    withRead 2 [3,3]
    withRead 1 [3,3]
    withRead 3 [3,3]
    withRead 0 [3,undefined]
    withRead 4 [3,3]
    ownArguments 2 [7,5]
    ownArguments 1 [7,5]
    ownArguments 3 [7,5]
    ownArguments 0 [7,5]
    ownArguments 4 [7,5]
    ownArgumentsNoValue 2 [5,5]
    ownArgumentsNoValue 1 [5,5]
    ownArgumentsNoValue 3 [5,5]
    ownArgumentsNoValue 0 [undefined,5]
    ownArgumentsNoValue 4 [5,5]
    strictMode 2 [9,1]
    strictMode 1 [9,1]
    strictMode 3 [9,1]
    strictMode 0 [9,undefined]
    strictMode 4 [9,0]
    notSimple 2 [9,1]
    notSimple 1 [9,1]
    notSimple 3 [9,1]
    notSimple 0 [9,undefined]
    notSimple 4 [9,0]
    generator 2 [9,4]
    generator 1 [9,undefined]
    generator 3 [9,4]
    generator 0 [undefined,undefined]
    generator 4 [9,4]
    assigned 2 [1,4]
    assigned 1 [1,4]
    assigned 3 [1,4]
    assigned 0 [1,4]
    assigned 4 [1,4]
    typeOf 2 ["object","number",true,false]
    typeOf 1 ["object","number",true,false]
    typeOf 3 ["object","number",true,false]
    typeOf 0 ["object","undefined",false,false]
    typeOf 4 ["object","number",true,false]
    iterated 2 [4,2]
    iterated 1 [4]
    iterated 3 [4,2,3]
    iterated 0 []
    iterated 4 [4,5,6,7]
    spread 2 [3,1,2]
    spread 1 [1,1,1]
    spread 3 [6,1,3]
    spread 0 [0,undefined,-Infinity]
    spread 4 [18,0,7]
    callee 2 [true,1]
    callee 1 [true,1]
    callee 3 [true,1]
    callee 0 [true,undefined]
    callee 4 [true,0]
    computed 2 [2,8,undefined,undefined,8]
    computed 1 [1,undefined,undefined,undefined,undefined]
    computed 3 [3,8,undefined,undefined,8]
    computed 0 [0,undefined,undefined,undefined,undefined]
    computed 4 [4,8,undefined,undefined,0]
    joined 2 "6-2"
    joined 1 "6"
    joined 3 "6-2-3"
    joined 0 ""
    joined 4 "6-5-6-7"
    negative 2 1
    negative 1 1
    negative 3 1
    negative 0 undefined
    negative 4 3
    [undefined,"proto","object",1]
    [3,4,"object",1]
    [3,4,5,1]
    [undefined,undefined,undefined,1]
    [3,4,undefined,1]
    0 NaN:2,undefined,undefined,undefined,undefined,0,undefined,undefinedundefined,0,undefined,undefinedundefinedundefined,0,undefined,undefined,number,NaN,NaN,NaN | NaN:2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined,80,1,2,80,undefined,undefined | NaN:2,80,2,2,2,2,2,80,71,71,2,80,71,71,number,number,NaN,NaN,NaN | NaNo:2,80,4,4,2,80,4,4,2,80,4,4,number,number,NaN,NaN,NaN,2,80,4,4,2,80,4,4,2,80,4,4,number,number,NaN,NaN,NaN | 9:2,80,7,7,2,80,7,7,2,80,7,7,number,number,NaN,NaN,NaN | NaN:2,80,o,o,2,80,o,o,2,80,o,o,number,number,NaN,NaN,NaN | NaN:2,80,null,null,2,80,null,null,2,80,null,null,number,number,NaN,NaN,NaN
    1 undefined:undefined,undefined,NaN,NaN,undefined,undefined,undefined,undefined,undefined,NaN,undefined,NaN,undefined,NaN,undefined,undefined,undefined,undefined,NaN,undefined,NaN,undefined,e | 1:undefined,undefined,undefined,undefined,NaN,NaN,undefined,undefined,1,1,undefined,NaN,1,1,1,1,1,0,2,9,undefined,e | 1:undefined,2,undefined,undefined,NaN,NaN,undefined,undefined,1,1,undefined,NaN,1,1,1,1,1,0,2,10,undefined,e | 3o:undefined,4,undefined,undefined,NaN,NaN,undefined,undefined,3,3,undefined,NaN,3,3,3,3,3,0,2,13,undefined,e,undefined,4,undefined,undefined,NaN,NaN,undefined,undefined,3,3,undefined,NaN,3,3,3,3,3,0,2,13,undefined,e | 6:undefined,7,undefined,undefined,NaN,NaN,undefined,undefined,6,6,undefined,NaN,6,6,6,6,6,0,2,18,undefined,e | 12:undefined,o,undefined,undefined,NaN,NaN,undefined,undefined,12,12,undefined,NaN,12,12,12,12,12,0,2,29,undefined,e | undefined:undefined,undefined,NaN,NaN,undefined,undefined,undefined,undefined,undefined,NaN,undefined,NaN,undefined,NaN,undefined,undefined,undefined,undefined,10.5,undefined,10.5,undefined,e
    2 1:undefined,undefined,undefined,e | 1:1,undefined,1,undefined,1,undefined,e | 1:1,undefined,1,undefined,1,undefined,e | 1o:3,undefined,3,undefined,3,undefined,e,3,undefined,3,undefined,3,undefined,e | 1:6,undefined,6,undefined,6,undefined,e | 1:12,undefined,12,undefined,12,undefined,e | 1:undefined,undefined,undefined,e
    3 undefined:2,2 | 1:2,2 | 1:2,2 | 3o:2,2,2,2 | 6:2,2 | 12:2,2 | undefined:2,2
    4 0:undefined,e | 1:undefined,e | 2:undefined,e | 3o:undefined,e,undefined,e | 5:undefined,e | 2:undefined,e | 3:undefined,e
    5 0:NaN,NaN,undefined,0,NaN,-1,NaN,-2,NaN | 1:NaN,0,undefined,0,NaN,-1,NaN,-2,NaN | 2:4,0,undefined,0,NaN,-1,NaN,-2,NaN | 3o:NaN,2,undefined,0,NaN,-1,NaN,-2,NaN,NaN,2,undefined,0,NaN,-1,NaN,-2,NaN | 5:NaN,5,undefined,0,NaN,-1,NaN,-2,NaN | 2:NaN,11,undefined,0,NaN,-1,NaN,-2,NaN | 3:NaN,NaN,undefined,0,NaN,-1,NaN,-2,NaN
    6 1:e | 1:undefined,undefined,undefined,undefined,undefined,undefined,e | 1:undefined,undefined,undefined,undefined,undefined,undefined,e | 1o:undefined,undefined,undefined,undefined,undefined,undefined,e,undefined,undefined,undefined,undefined,undefined,undefined,e | 1:undefined,undefined,undefined,undefined,undefined,undefined,e | 1:undefined,undefined,undefined,undefined,undefined,undefined,e | 1:e
    7 undefined:undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined, | undefined:1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,undefined,undefined,e | undefined:1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,undefined,undefined,e | 5o:3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,5,5,e,5,5,e | 8:6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,8,8,e | undefined:12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,12,undefined,undefined,e | 2.5:undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5,undefined,2.5
    8 undefined:undefined,number,number,1,1,1,e | undefined:1,number,number,1,1,1,1,-4,e | f:1,number,number,1,1,1,2,-4,2,-4,e | ff:3,number,number,1,1,1,3,-6,3,-6,3,-6,e,3,number,number,1,1,1,3,-6,3,-6,3,-6,e | f:6,number,number,1,1,1,5,-9,5,-9,5,-9,5,-9,5,-9,e | f:12,number,number,1,1,1,2,-15,2,-15,e | undefined:undefined,number,number,1,1,1,3,NaN,3,NaN,3,NaN,e
    9 2:1,undefined,undefined,undefined,e | 2:1,undefined,undefined,undefined,1,1,1,1,1,1,e | 2:8,undefined,undefined,undefined,1,1,1,1,1,1,e | 2o:8,5,5,5,5,5,5,5,5,5,e,8,5,5,5,5,5,5,5,5,5,e | 2:8,8,8,8,8,8,8,8,8,8,e | 2:8,undefined,undefined,undefined,12,12,12,12,12,12,e | 2:1,2.5,2.5,2.5,2.5,2.5,2.5,2.5,2.5,2.5,e
    10 NaN:function,object,undefined,undefined,undefined,function,e | NaN:function,object,1,1,undefined,function,e | 3:function,object,1,undefined,function,e | 5o:function,5,3,undefined,function,e,function,5,3,undefined,function,e | 8:function,8,6,undefined,function,e | 22:function,object,12,undefined,function,e | 0:function,2.5,undefined,undefined,undefined,function,e
    11 0:undefined,true,function,true,function,true,function,undefined,undefined,undefined,undefined,NaN,undefined,undefined,undefined,NaN,undefined,undefined,undefined,NaN,e | 1:undefined,true,function,true,function,true,function,undefined,NaN,1,1,1,NaN,NaN,1,1,1,NaN,NaN,1,1,1,NaN,e | 2:undefined,true,function,true,function,true,function,undefined,1,1,1,NaN,1,1,1,NaN,1,1,1,NaN,e | 3o:5,true,function,true,function,true,function,undefined,3,3,3,NaN,3,3,3,NaN,3,3,3,NaN,e,5,true,function,true,function,true,function,undefined,3,3,3,NaN,3,3,3,NaN,3,3,3,NaN,e | 5:8,true,function,true,function,true,function,undefined,6,6,6,NaN,6,6,6,NaN,6,6,6,NaN,e | 2:undefined,true,function,true,function,true,function,undefined,12,12,12,NaN,12,12,12,NaN,12,12,12,NaN,e | 3:2.5,true,function,true,function,true,function,undefined,undefined,undefined,undefined,NaN,undefined,undefined,undefined,NaN,undefined,undefined,undefined,NaN,e
    12 8:8,true,undefined,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2,NaN,2,number,2,number,2,number,2 | 8:8,true,number,2,number,2,number,2,78,2,number,2,number,2,number,2,75,2,number,2,number,2,number,2,72,2,number,2,number,2,number,2,69,2,number,2,number,2,number,2,66,2,number,2,number,2,number,2,63,2,number,2,number,2,number,2,60,2,number,2,number,2,number,2,57,2,number,2,number,2,number,2,54,2,number,2,number,2,number,2,51,2,number,2,number,2,number,2,48,2,number,2,number,2,number,2,45,2,number,2,number,2,number,2,42,2,number,2,number,2,number,2,39,2,number,2,number,2,number,2,36,2,number,2,number,2,number,2,33,2,number,2,number,2,number,2,30,2,number,2,number,2,number,2,27,2,number,2,number,2,number,2,24,2,number,2,number,2,number,2,21,2,number,2,number,2,number,2,18,2,number,2,number,2,number,2,15,2,number,2,number,2,number,2,12,2,number,2,number,2,number,2,9,2,number,2,number,2,number,2,6,2,number,2,number,2,number,2,3,2,number,2,number,2,number,2,0,2,number,2,number,2,number,2,-3,2,number,2,number,2,number,2,-6,2,number,2,number,2,number,2,-9,2,number,2,number,2,number,2,-12,2,number,2,number,2,number,2,-15,2,number,2,number,2,number,2,-18,2,number,2,number,2,number,2,-21,2,number,2,number,2,number,2,-24,2,number,2,number,2,number,2,-27,2,number,2,number,2,number,2,-30,2,number,2,number,2,number,2,-33,2,number,2,number,2,number,2,-36,2,number,2,number,2,number,2,-39,2,number,2,number,2,number,2,-42,2,number,2,number,2,number,2,-45,2,number,2,number,2,number,2,-48,2,number,2,number,2,number,2,-51,2,number,2,number,2,number,2,-54,2,number,2,number,2,number,2,-57,2,number,2,number,2,number,2,-60,2,number,2,number,2,number,2,-63,2,number,2,number,2,number,2,-66,2,number,2,number,2,number,2 | 8:8,2,number,2,number,2,number,2,78,2,number,2,number,2,number,2,75,2,number,2,number,2,number,2,72,2,number,2,number,2,number,2,69,2,number,2,number,2,number,2,66,2,number,2,number,2,number,2,63,2,number,2,number,2,number,2,60,2,number,2,number,2,number,2,57,2,number,2,number,2,number,2,54,2,number,2,number,2,number,2,51,2,number,2,number,2,number,2,48,2,number,2,number,2,number,2,45,2,number,2,number,2,number,2,42,2,number,2,number,2,number,2,39,2,number,2,number,2,number,2,36,2,number,2,number,2,number,2,33,2,number,2,number,2,number,2,30,2,number,2,number,2,number,2,27,2,number,2,number,2,number,2,24,2,number,2,number,2,number,2,21,2,number,2,number,2,number,2,18,2,number,2,number,2,number,2,15,2,number,2,number,2,number,2,12,2,number,2,number,2,number,2,9,2,number,2,number,2,number,2,6,2,number,2,number,2,number,2,3,2,number,2,number,2,number,2,0,2,number,2,number,2,number,2,-3,2,number,2,number,2,number,2,-6,2,number,2,number,2,number,2,-9,2,number,2,number,2,number,2,-12,2,number,2,number,2,number,2,-15,2,number,2,number,2,number,2,-18,2,number,2,number,2,number,2,-21,2,number,2,number,2,number,2,-24,2,number,2,number,2,number,2,-27,2,number,2,number,2,number,2,-30,2,number,2,number,2,number,2,-33,2,number,2,number,2,number,2,-36,2,number,2,number,2,number,2,-39,2,number,2,number,2,number,2,-42,2,number,2,number,2,number,2,-45,2,number,2,number,2,number,2,-48,2,number,2,number,2,number,2,-51,2,number,2,number,2,number,2,-54,2,number,2,number,2,number,2,-57,2,number,2,number,2,number,2,-60,2,number,2,number,2,number,2,-63,2,number,2,number,2,number,2,-66,2,number,2,number,2,number,2 | 8o:8,2,number,2,number,2,number,2,78,2,number,2,number,2,number,2,75,2,number,2,number,2,number,2,72,2,number,2,number,2,number,2,69,2,number,2,number,2,number,2,66,2,number,2,number,2,number,2,63,2,number,2,number,2,number,2,60,2,number,2,number,2,number,2,57,2,number,2,number,2,number,2,54,2,number,2,number,2,number,2,51,2,number,2,number,2,number,2,48,2,number,2,number,2,number,2,45,2,number,2,number,2,number,2,42,2,number,2,number,2,number,2,39,2,number,2,number,2,number,2,36,2,number,2,number,2,number,2,33,2,number,2,number,2,number,2,30,2,number,2,number,2,number,2,27,2,number,2,number,2,number,2,24,2,number,2,number,2,number,2,21,2,number,2,number,2,number,2,18,2,number,2,number,2,number,2,15,2,number,2,number,2,number,2,12,2,number,2,number,2,number,2,9,2,number,2,number,2,number,2,6,2,number,2,number,2,number,2,3,2,number,2,number,2,number,2,0,2,number,2,number,2,number,2,-3,2,number,2,number,2,number,2,-6,2,number,2,number,2,number,2,-9,2,number,2,number,2,number,2,-12,2,number,2,number,2,number,2,-15,2,number,2,number,2,number,2,-18,2,number,2,number,2,number,2,-21,2,number,2,number,2,number,2,-24,2,number,2,number,2,number,2,-27,2,number,2,number,2,number,2,-30,2,number,2,number,2,number,2,-33,2,number,2,number,2,number,2,-36,2,number,2,number,2,number,2,-39,2,number,2,number,2,number,2,-42,2,number,2,number,2,number,2,-45,2,number,2,number,2,number,2,-48,2,number,2,number,2,number,2,-51,2,number,2,number,2,number,2,-54,2,number,2,number,2,number,2,-57,2,number,2,number,2,number,2,-60,2,number,2,number,2,number,2,-63,2,number,2,number,2,number,2,-66,2,number,2,number,2,number,2 | 8:8,2,number,2,number,2,number,2,78,2,number,2,number,2,number,2,75,2,number,2,number,2,number,2,72,2,number,2,number,2,number,2,69,2,number,2,number,2,number,2,66,2,number,2,number,2,number,2,63,2,number,2,number,2,number,2,60,2,number,2,number,2,number,2,57,2,number,2,number,2,number,2,54,2,number,2,number,2,number,2,51,2,number,2,number,2,number,2,48,2,number,2,number,2,number,2,45,2,number,2,number,2,number,2,42,2,number,2,number,2,number,2,39,2,number,2,number,2,number,2,36,2,number,2,number,2,number,2,33,2,number,2,number,2,number,2,30,2,number,2,number,2,number,2,27,2,number,2,number,2,number,2,24,2,number,2,number,2,number,2,21,2,number,2,number,2,number,2,18,2,number,2,number,2,number,2,15,2,number,2,number,2,number,2,12,2,number,2,number,2,number,2,9,2,number,2,number,2,number,2,6,2,number,2,number,2,number,2,3,2,number,2,number,2,number,2,0,2,number,2,number,2,number,2,-3,2,number,2,number,2,number,2,-6,2,number,2,number,2,number,2,-9,2,number,2,number,2,number,2,-12,2,number,2,number,2,number,2,-15,2,number,2,number,2,number,2,-18,2,number,2,number,2,number,2,-21,2,number,2,number,2,number,2,-24,2,number,2,number,2,number,2,-27,2,number,2,number,2,number,2,-30,2,number,2,number,2,number,2,-33,2,number,2,number,2,number,2,-36,2,number,2,number,2,number,2,-39,2,number,2,number,2,number,2,-42,2,number,2,number,2,number,2,-45,2,number,2,number,2,number,2,-48,2,number,2,number,2,number,2,-51,2,number,2,number,2,number,2,-54,2,number,2,number,2,number,2,-57,2,number,2,number,2,number,2,-60,2,number,2,number,2,number,2,-63,2,number,2,number,2,number,2,-66,2,number,2,number,2,number,2 | 8:8,2,number,2,number,2,number,2,78,2,number,2,number,2,number,2,75,2,number,2,number,2,number,2,72,2,number,2,number,2,number,2,69,2,number,2,number,2,number,2,66,2,number,2,number,2,number,2,63,2,number,2,number,2,number,2,60,2,number,2,number,2,number,2,57,2,number,2,number,2,number,2,54,2,number,2,number,2,number,2,51,2,number,2,number,2,number,2,48,2,number,2,number,2,number,2,45,2,number,2,number,2,number,2,42,2,number,2,number,2,number,2,39,2,number,2,number,2,number,2,36,2,number,2,number,2,number,2,33,2,number,2,number,2,number,2,30,2,number,2,number,2,number,2,27,2,number,2,number,2,number,2,24,2,number,2,number,2,number,2,21,2,number,2,number,2,number,2,18,2,number,2,number,2,number,2,15,2,number,2,number,2,number,2,12,2,number,2,number,2,number,2,9,2,number,2,number,2,number,2,6,2,number,2,number,2,number,2,3,2,number,2,number,2,number,2,0,2,number,2,number,2,number,2,-3,2,number,2,number,2,number,2,-6,2,number,2,number,2,number,2,-9,2,number,2,number,2,number,2,-12,2,number,2,number,2,number,2,-15,2,number,2,number,2,number,2,-18,2,number,2,number,2,number,2,-21,2,number,2,number,2,number,2,-24,2,number,2,number,2,number,2,-27,2,number,2,number,2,number,2,-30,2,number,2,number,2,number,2,-33,2,number,2,number,2,number,2,-36,2,number,2,number,2,number,2,-39,2,number,2,number,2,number,2,-42,2,number,2,number,2,number,2,-45,2,number,2,number,2,number,2,-48,2,number,2,number,2,number,2,-51,2,number,2,number,2,number,2,-54,2,number,2,number,2,number,2,-57,2,number,2,number,2,number,2,-60,2,number,2,number,2,number,2,-63,2,number,2,number,2,number,2,-66,2,number,2,number,2,number,2 | 8:8,true,number,2,number,2,number,2,78,2,number,2,number,2,number,2,75,2,number,2,number,2,number,2,72,2,number,2,number,2,number,2,69,2,number,2,number,2,number,2,66,2,number,2,number,2,number,2,63,2,number,2,number,2,number,2,60,2,number,2,number,2,number,2,57,2,number,2,number,2,number,2,54,2,number,2,number,2,number,2,51,2,number,2,number,2,number,2,48,2,number,2,number,2,number,2,45,2,number,2,number,2,number,2,42,2,number,2,number,2,number,2,39,2,number,2,number,2,number,2,36,2,number,2,number,2,number,2,33,2,number,2,number,2,number,2,30,2,number,2,number,2,number,2,27,2,number,2,number,2,number,2,24,2,number,2,number,2,number,2,21,2,number,2,number,2,number,2,18,2,number,2,number,2,number,2,15,2,number,2,number,2,number,2,12,2,number,2,number,2,number,2,9,2,number,2,number,2,number,2,6,2,number,2,number,2,number,2,3,2,number,2,number,2,number,2,0,2,number,2,number,2,number,2,-3,2,number,2,number,2,number,2,-6,2,number,2,number,2,number,2,-9,2,number,2,number,2,number,2,-12,2,number,2,number,2,number,2,-15,2,number,2,number,2,number,2,-18,2,number,2,number,2,number,2,-21,2,number,2,number,2,number,2,-24,2,number,2,number,2,number,2,-27,2,number,2,number,2,number,2,-30,2,number,2,number,2,number,2,-33,2,number,2,number,2,number,2,-36,2,number,2,number,2,number,2,-39,2,number,2,number,2,number,2,-42,2,number,2,number,2,number,2,-45,2,number,2,number,2,number,2,-48,2,number,2,number,2,number,2,-51,2,number,2,number,2,number,2,-54,2,number,2,number,2,number,2,-57,2,number,2,number,2,number,2,-60,2,number,2,number,2,number,2,-63,2,number,2,number,2,number,2,-66,2,number,2,number,2,number,2
    13 NaN:1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,undefined,e | NaN:undefined,e | NaN:2,e | NaNo:1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,undefined,e,4,e | NaN:1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,9,e | NaN:1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,undefined,e | NaN:1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,1,NaN,undefined,e
    """#

@Suite("Arguments")
struct ArgumentsTests {
    @Test("arguments, rest parameters, and links match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func argumentsObjects(mode: String) throws {
        let bytecode = try JSCompiler.compile(argumentsObjectsScript, moduleName: "argumentsObjects.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "argumentsObjects.js")
                : try vm.loadModule(bytecode, sourceURL: "argumentsObjects.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let result = vm.readString(try vm.run(loaded))
            let difference = textDifference(result, argumentsObjectsExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
