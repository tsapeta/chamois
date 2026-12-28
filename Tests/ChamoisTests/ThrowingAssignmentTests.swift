import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Assignments in `try` blocks whose value throws after a part of it is ready (LLP 0007, Assignments in Try Blocks): the
// variable must keep its old value. The expected string comes from Node.js.
private let throwingAssignmentsScript = #"""
    const out = [];
    const boom = () => { throw new Error("b"); }, n = null, id = (v) => v;
    const text = (v) => Array.isArray(v) ? "[" + v.map(text).join() + "]" : typeof v === "function" ? "function" : v === globalThis ? "global" : String(v);
    const sym = Symbol("s"), run = (name, f) => { let r; try { r = text(f(sym, { x: sym, 0: sym }, 3, { a: 1, f: id })); } catch (e) { r = "throws " + e.name; } out.push(name + " " + r); };
    // Each expression throws. The variables keep their old values.
    run("(5, n.x)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (5, n.x); } catch (e) { r.push(e.name, l); } try { v = (5, n.x); } catch (e) { r.push(v); } try { p = (5, n.x); } finally { r.push(p, f()); return r; } });
    run("[1, boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [1, boom()]; } catch (e) { r.push(e.name, l); } try { v = [1, boom()]; } catch (e) { r.push(v); } try { p = [1, boom()]; } finally { r.push(p, f()); return r; } });
    run("({ a: 1, b: boom() })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ a: 1, b: boom() }); } catch (e) { r.push(e.name, l); } try { v = ({ a: 1, b: boom() }); } catch (e) { r.push(v); } try { p = ({ a: 1, b: boom() }); } finally { r.push(p, f()); return r; } });
    run("id(5) && n.x", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(5) && n.x; } catch (e) { r.push(e.name, l); } try { v = id(5) && n.x; } catch (e) { r.push(v); } try { p = id(5) && n.x; } finally { r.push(p, f()); return r; } });
    run("id(0) || n.x", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(0) || n.x; } catch (e) { r.push(e.name, l); } try { v = id(0) || n.x; } catch (e) { r.push(v); } try { p = id(0) || n.x; } finally { r.push(p, f()); return r; } });
    run("id(null) ?? n.x", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(null) ?? n.x; } catch (e) { r.push(e.name, l); } try { v = id(null) ?? n.x; } catch (e) { r.push(v); } try { p = id(null) ?? n.x; } finally { r.push(p, f()); return r; } });
    run("id(1) ? n.x : 2", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(1) ? n.x : 2; } catch (e) { r.push(e.name, l); } try { v = id(1) ? n.x : 2; } catch (e) { r.push(v); } try { p = id(1) ? n.x : 2; } finally { r.push(p, f()); return r; } });
    run("id(1) ? [1, boom()] : 2", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(1) ? [1, boom()] : 2; } catch (e) { r.push(e.name, l); } try { v = id(1) ? [1, boom()] : 2; } catch (e) { r.push(v); } try { p = id(1) ? [1, boom()] : 2; } finally { r.push(p, f()); return r; } });
    run("id(0) ? 1 : (id(3) && boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(0) ? 1 : (id(3) && boom()); } catch (e) { r.push(e.name, l); } try { v = id(0) ? 1 : (id(3) && boom()); } catch (e) { r.push(v); } try { p = id(0) ? 1 : (id(3) && boom()); } finally { r.push(p, f()); return r; } });
    run("`${1}${boom()}`", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = `${1}${boom()}`; } catch (e) { r.push(e.name, l); } try { v = `${1}${boom()}`; } catch (e) { r.push(v); } try { p = `${1}${boom()}`; } finally { r.push(p, f()); return r; } });
    run("`a${s2}b${boom()}c`", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = `a${s2}b${boom()}c`; } catch (e) { r.push(e.name, l); } try { v = `a${s2}b${boom()}c`; } catch (e) { r.push(v); } try { p = `a${s2}b${boom()}c`; } finally { r.push(p, f()); return r; } });
    run("`${s2}${boom()}`", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = `${s2}${boom()}`; } catch (e) { r.push(e.name, l); } try { v = `${s2}${boom()}`; } catch (e) { r.push(v); } try { p = `${s2}${boom()}`; } finally { r.push(p, f()); return r; } });
    run("`x` + (s2 && boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = `x` + (s2 && boom()); } catch (e) { r.push(e.name, l); } try { v = `x` + (s2 && boom()); } catch (e) { r.push(v); } try { p = `x` + (s2 && boom()); } finally { r.push(p, f()); return r; } });
    run("'a' + s2 + boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = 'a' + s2 + boom(); } catch (e) { r.push(e.name, l); } try { v = 'a' + s2 + boom(); } catch (e) { r.push(v); } try { p = 'a' + s2 + boom(); } finally { r.push(p, f()); return r; } });
    run("'a' + s2 + n.x + 1", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = 'a' + s2 + n.x + 1; } catch (e) { r.push(e.name, l); } try { v = 'a' + s2 + n.x + 1; } catch (e) { r.push(v); } try { p = 'a' + s2 + n.x + 1; } finally { r.push(p, f()); return r; } });
    run("1 + s2 * boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = 1 + s2 * boom(); } catch (e) { r.push(e.name, l); } try { v = 1 + s2 * boom(); } catch (e) { r.push(v); } try { p = 1 + s2 * boom(); } finally { r.push(p, f()); return r; } });
    run("s2 + 1 + 2 + boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s2 + 1 + 2 + boom(); } catch (e) { r.push(e.name, l); } try { v = s2 + 1 + 2 + boom(); } catch (e) { r.push(v); } try { p = s2 + 1 + 2 + boom(); } finally { r.push(p, f()); return r; } });
    run("(1 + s2) * (2 + boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (1 + s2) * (2 + boom()); } catch (e) { r.push(e.name, l); } try { v = (1 + s2) * (2 + boom()); } catch (e) { r.push(v); } try { p = (1 + s2) * (2 + boom()); } finally { r.push(p, f()); return r; } });
    run("s2 + 0 + s2 + 1 + s2 + 2 + s2 + 3 + s2 + 4 + s2 + 5 + s2 + 6 + s2 + 7 + s2 + 8 + s2 + 9 + s2 + 10 + s2 + 11 + s2 + 12 + s2 + 13 + s2 + 14 + s2 + 15 + s2 + 16 + s2 + 17 + s2 + 18 + s2 + 19 + boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s2 + 0 + s2 + 1 + s2 + 2 + s2 + 3 + s2 + 4 + s2 + 5 + s2 + 6 + s2 + 7 + s2 + 8 + s2 + 9 + s2 + 10 + s2 + 11 + s2 + 12 + s2 + 13 + s2 + 14 + s2 + 15 + s2 + 16 + s2 + 17 + s2 + 18 + s2 + 19 + boom(); } catch (e) { r.push(e.name, l); } try { v = s2 + 0 + s2 + 1 + s2 + 2 + s2 + 3 + s2 + 4 + s2 + 5 + s2 + 6 + s2 + 7 + s2 + 8 + s2 + 9 + s2 + 10 + s2 + 11 + s2 + 12 + s2 + 13 + s2 + 14 + s2 + 15 + s2 + 16 + s2 + 17 + s2 + 18 + s2 + 19 + boom(); } catch (e) { r.push(v); } try { p = s2 + 0 + s2 + 1 + s2 + 2 + s2 + 3 + s2 + 4 + s2 + 5 + s2 + 6 + s2 + 7 + s2 + 8 + s2 + 9 + s2 + 10 + s2 + 11 + s2 + 12 + s2 + 13 + s2 + 14 + s2 + 15 + s2 + 16 + s2 + 17 + s2 + 18 + s2 + 19 + boom(); } finally { r.push(p, f()); return r; } });
    run("s++", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s++; } catch (e) { r.push(e.name, l); } try { v = s++; } catch (e) { r.push(v); } try { p = s++; } finally { r.push(p, f()); return r; } });
    run("--s", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = --s; } catch (e) { r.push(e.name, l); } try { v = --s; } catch (e) { r.push(v); } try { p = --s; } finally { r.push(p, f()); return r; } });
    run("-s", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = -s; } catch (e) { r.push(e.name, l); } try { v = -s; } catch (e) { r.push(v); } try { p = -s; } finally { r.push(p, f()); return r; } });
    run("s--", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s--; } catch (e) { r.push(e.name, l); } try { v = s--; } catch (e) { r.push(v); } try { p = s--; } finally { r.push(p, f()); return r; } });
    run("o.x++", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = o.x++; } catch (e) { r.push(e.name, l); } try { v = o.x++; } catch (e) { r.push(v); } try { p = o.x++; } finally { r.push(p, f()); return r; } });
    run("++o.x", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ++o.x; } catch (e) { r.push(e.name, l); } try { v = ++o.x; } catch (e) { r.push(v); } try { p = ++o.x; } finally { r.push(p, f()); return r; } });
    run("o[0]++", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = o[0]++; } catch (e) { r.push(e.name, l); } try { v = o[0]++; } catch (e) { r.push(v); } try { p = o[0]++; } finally { r.push(p, f()); return r; } });
    run("+s", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = +s; } catch (e) { r.push(e.name, l); } try { v = +s; } catch (e) { r.push(v); } try { p = +s; } finally { r.push(p, f()); return r; } });
    run("~s", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ~s; } catch (e) { r.push(e.name, l); } try { v = ~s; } catch (e) { r.push(v); } try { p = ~s; } finally { r.push(p, f()); return r; } });
    run("s ** 2", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s ** 2; } catch (e) { r.push(e.name, l); } try { v = s ** 2; } catch (e) { r.push(v); } try { p = s ** 2; } finally { r.push(p, f()); return r; } });
    run("s2 ** boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s2 ** boom(); } catch (e) { r.push(e.name, l); } try { v = s2 ** boom(); } catch (e) { r.push(v); } try { p = s2 ** boom(); } finally { r.push(p, f()); return r; } });
    run("2 ** s2 ** boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = 2 ** s2 ** boom(); } catch (e) { r.push(e.name, l); } try { v = 2 ** s2 ** boom(); } catch (e) { r.push(v); } try { p = 2 ** s2 ** boom(); } finally { r.push(p, f()); return r; } });
    run("[...n]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [...n]; } catch (e) { r.push(e.name, l); } try { v = [...n]; } catch (e) { r.push(v); } try { p = [...n]; } finally { r.push(p, f()); return r; } });
    run("[1, ...n]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [1, ...n]; } catch (e) { r.push(e.name, l); } try { v = [1, ...n]; } catch (e) { r.push(v); } try { p = [1, ...n]; } finally { r.push(p, f()); return r; } });
    run("[...[1, 2], boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [...[1, 2], boom()]; } catch (e) { r.push(e.name, l); } try { v = [...[1, 2], boom()]; } catch (e) { r.push(v); } try { p = [...[1, 2], boom()]; } finally { r.push(p, f()); return r; } });
    run("[[1, 2], [3, boom()]]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [[1, 2], [3, boom()]]; } catch (e) { r.push(e.name, l); } try { v = [[1, 2], [3, boom()]]; } catch (e) { r.push(v); } try { p = [[1, 2], [3, boom()]]; } finally { r.push(p, f()); return r; } });
    run("[,, boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [,, boom()]; } catch (e) { r.push(e.name, l); } try { v = [,, boom()]; } catch (e) { r.push(v); } try { p = [,, boom()]; } finally { r.push(p, f()); return r; } });
    run("[boom(), 1]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [boom(), 1]; } catch (e) { r.push(e.name, l); } try { v = [boom(), 1]; } catch (e) { r.push(v); } try { p = [boom(), 1]; } finally { r.push(p, f()); return r; } });
    run("({ ...id({ a: 1 }), b: n.x })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ ...id({ a: 1 }), b: n.x }); } catch (e) { r.push(e.name, l); } try { v = ({ ...id({ a: 1 }), b: n.x }); } catch (e) { r.push(v); } try { p = ({ ...id({ a: 1 }), b: n.x }); } finally { r.push(p, f()); return r; } });
    run("({ a: [1], b: { c: n.x } })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ a: [1], b: { c: n.x } }); } catch (e) { r.push(e.name, l); } try { v = ({ a: [1], b: { c: n.x } }); } catch (e) { r.push(v); } try { p = ({ a: [1], b: { c: n.x } }); } finally { r.push(p, f()); return r; } });
    run("({ a: { ...o2, x: boom() } })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ a: { ...o2, x: boom() } }); } catch (e) { r.push(e.name, l); } try { v = ({ a: { ...o2, x: boom() } }); } catch (e) { r.push(v); } try { p = ({ a: { ...o2, x: boom() } }); } finally { r.push(p, f()); return r; } });
    run("({ [boom()]: 1 })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ [boom()]: 1 }); } catch (e) { r.push(e.name, l); } try { v = ({ [boom()]: 1 }); } catch (e) { r.push(v); } try { p = ({ [boom()]: 1 }); } finally { r.push(p, f()); return r; } });
    run("({ get a() { return 1; }, b: n.x })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ get a() { return 1; }, b: n.x }); } catch (e) { r.push(e.name, l); } try { v = ({ get a() { return 1; }, b: n.x }); } catch (e) { r.push(v); } try { p = ({ get a() { return 1; }, b: n.x }); } finally { r.push(p, f()); return r; } });
    run("({ boom() { }, ...boom() })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ boom() { }, ...boom() }); } catch (e) { r.push(e.name, l); } try { v = ({ boom() { }, ...boom() }); } catch (e) { r.push(v); } try { p = ({ boom() { }, ...boom() }); } finally { r.push(p, f()); return r; } });
    run("({ __proto__: boom() })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ __proto__: boom() }); } catch (e) { r.push(e.name, l); } try { v = ({ __proto__: boom() }); } catch (e) { r.push(v); } try { p = ({ __proto__: boom() }); } finally { r.push(p, f()); return r; } });
    run("({ __proto__: null, a: boom() })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ __proto__: null, a: boom() }); } catch (e) { r.push(e.name, l); } try { v = ({ __proto__: null, a: boom() }); } catch (e) { r.push(v); } try { p = ({ __proto__: null, a: boom() }); } finally { r.push(p, f()); return r; } });
    run("new (id(5))()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = new (id(5))(); } catch (e) { r.push(e.name, l); } try { v = new (id(5))(); } catch (e) { r.push(v); } try { p = new (id(5))(); } finally { r.push(p, f()); return r; } });
    run("new Map([[1, boom()]])", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = new Map([[1, boom()]]); } catch (e) { r.push(e.name, l); } try { v = new Map([[1, boom()]]); } catch (e) { r.push(v); } try { p = new Map([[1, boom()]]); } finally { r.push(p, f()); return r; } });
    run("id(...n)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(...n); } catch (e) { r.push(e.name, l); } try { v = id(...n); } catch (e) { r.push(v); } try { p = id(...n); } finally { r.push(p, f()); return r; } });
    run("id(1, n.x)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(1, n.x); } catch (e) { r.push(e.name, l); } try { v = id(1, n.x); } catch (e) { r.push(v); } try { p = id(1, n.x); } finally { r.push(p, f()); return r; } });
    run("id([1, boom()])", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id([1, boom()]); } catch (e) { r.push(e.name, l); } try { v = id([1, boom()]); } catch (e) { r.push(v); } try { p = id([1, boom()]); } finally { r.push(p, f()); return r; } });
    run("o2.f(...n)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = o2.f(...n); } catch (e) { r.push(e.name, l); } try { v = o2.f(...n); } catch (e) { r.push(v); } try { p = o2.f(...n); } finally { r.push(p, f()); return r; } });
    run("(class { static x = boom(); })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (class { static x = boom(); }); } catch (e) { r.push(e.name, l); } try { v = (class { static x = boom(); }); } catch (e) { r.push(v); } try { p = (class { static x = boom(); }); } finally { r.push(p, f()); return r; } });
    run("(class { static { boom(); } })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (class { static { boom(); } }); } catch (e) { r.push(e.name, l); } try { v = (class { static { boom(); } }); } catch (e) { r.push(v); } try { p = (class { static { boom(); } }); } finally { r.push(p, f()); return r; } });
    run("(class { [boom()]() { } })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (class { [boom()]() { } }); } catch (e) { r.push(e.name, l); } try { v = (class { [boom()]() { } }); } catch (e) { r.push(v); } try { p = (class { [boom()]() { } }); } finally { r.push(p, f()); return r; } });
    run("typeof [boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = typeof [boom()]; } catch (e) { r.push(e.name, l); } try { v = typeof [boom()]; } catch (e) { r.push(v); } try { p = typeof [boom()]; } finally { r.push(p, f()); return r; } });
    run("-[boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = -[boom()]; } catch (e) { r.push(e.name, l); } try { v = -[boom()]; } catch (e) { r.push(v); } try { p = -[boom()]; } finally { r.push(p, f()); return r; } });
    run("[1, boom()].length", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [1, boom()].length; } catch (e) { r.push(e.name, l); } try { v = [1, boom()].length; } catch (e) { r.push(v); } try { p = [1, boom()].length; } finally { r.push(p, f()); return r; } });
    run("[1, boom()][0]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [1, boom()][0]; } catch (e) { r.push(e.name, l); } try { v = [1, boom()][0]; } catch (e) { r.push(v); } try { p = [1, boom()][0]; } finally { r.push(p, f()); return r; } });
    run("!(s2 && boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = !(s2 && boom()); } catch (e) { r.push(e.name, l); } try { v = !(s2 && boom()); } catch (e) { r.push(v); } try { p = !(s2 && boom()); } finally { r.push(p, f()); return r; } });
    run("!!s2 && !boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = !!s2 && !boom(); } catch (e) { r.push(e.name, l); } try { v = !!s2 && !boom(); } catch (e) { r.push(v); } try { p = !!s2 && !boom(); } finally { r.push(p, f()); return r; } });
    run("void (s2 && boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = void (s2 && boom()); } catch (e) { r.push(e.name, l); } try { v = void (s2 && boom()); } catch (e) { r.push(v); } try { p = void (s2 && boom()); } finally { r.push(p, f()); return r; } });
    run("delete o2[boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = delete o2[boom()]; } catch (e) { r.push(e.name, l); } try { v = delete o2[boom()]; } catch (e) { r.push(v); } try { p = delete o2[boom()]; } finally { r.push(p, f()); return r; } });
    run("(r2 = [1, boom()])", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (r2 = [1, boom()]); } catch (e) { r.push(e.name, l); } try { v = (r2 = [1, boom()]); } catch (e) { r.push(v); } try { p = (r2 = [1, boom()]); } finally { r.push(p, f()); return r; } });
    run("(r2 = { ...o2, b: boom() })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (r2 = { ...o2, b: boom() }); } catch (e) { r.push(e.name, l); } try { v = (r2 = { ...o2, b: boom() }); } catch (e) { r.push(v); } try { p = (r2 = { ...o2, b: boom() }); } finally { r.push(p, f()); return r; } });
    run("(r2 ??= boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (r2 ??= boom()); } catch (e) { r.push(e.name, l); } try { v = (r2 ??= boom()); } catch (e) { r.push(v); } try { p = (r2 ??= boom()); } finally { r.push(p, f()); return r; } });
    run("([r2, a1] = [1, boom()])", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ([r2, a1] = [1, boom()]); } catch (e) { r.push(e.name, l); } try { v = ([r2, a1] = [1, boom()]); } catch (e) { r.push(v); } try { p = ([r2, a1] = [1, boom()]); } finally { r.push(p, f()); return r; } });
    run("([r2, a1] = n)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ([r2, a1] = n); } catch (e) { r.push(e.name, l); } try { v = ([r2, a1] = n); } catch (e) { r.push(v); } try { p = ([r2, a1] = n); } finally { r.push(p, f()); return r; } });
    run("({ x: r2 } = { x: boom() })", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ x: r2 } = { x: boom() }); } catch (e) { r.push(e.name, l); } try { v = ({ x: r2 } = { x: boom() }); } catch (e) { r.push(v); } try { p = ({ x: r2 } = { x: boom() }); } finally { r.push(p, f()); return r; } });
    run("({ r2 } = n)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = ({ r2 } = n); } catch (e) { r.push(e.name, l); } try { v = ({ r2 } = n); } catch (e) { r.push(v); } try { p = ({ r2 } = n); } finally { r.push(p, f()); return r; } });
    run("(o.zz = [1, boom()])", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (o.zz = [1, boom()]); } catch (e) { r.push(e.name, l); } try { v = (o.zz = [1, boom()]); } catch (e) { r.push(v); } try { p = (o.zz = [1, boom()]); } finally { r.push(p, f()); return r; } });
    run("(o2.a = id(4)) && boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (o2.a = id(4)) && boom(); } catch (e) { r.push(e.name, l); } try { v = (o2.a = id(4)) && boom(); } catch (e) { r.push(v); } try { p = (o2.a = id(4)) && boom(); } finally { r.push(p, f()); return r; } });
    run("(o2.k ??= [1, boom()])", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (o2.k ??= [1, boom()]); } catch (e) { r.push(e.name, l); } try { v = (o2.k ??= [1, boom()]); } catch (e) { r.push(v); } try { p = (o2.k ??= [1, boom()]); } finally { r.push(p, f()); return r; } });
    run("(o2.a &&= boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (o2.a &&= boom()); } catch (e) { r.push(e.name, l); } try { v = (o2.a &&= boom()); } catch (e) { r.push(v); } try { p = (o2.a &&= boom()); } finally { r.push(p, f()); return r; } });
    run("(s2 += 1) && boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (s2 += 1) && boom(); } catch (e) { r.push(e.name, l); } try { v = (s2 += 1) && boom(); } catch (e) { r.push(v); } try { p = (s2 += 1) && boom(); } finally { r.push(p, f()); return r; } });
    run("s += 1", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s += 1; } catch (e) { r.push(e.name, l); } try { v = s += 1; } catch (e) { r.push(v); } try { p = s += 1; } finally { r.push(p, f()); return r; } });
    run("o2?.a?.[boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = o2?.a?.[boom()]; } catch (e) { r.push(e.name, l); } try { v = o2?.a?.[boom()]; } catch (e) { r.push(v); } try { p = o2?.a?.[boom()]; } finally { r.push(p, f()); return r; } });
    run("o2?.[boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = o2?.[boom()]; } catch (e) { r.push(e.name, l); } try { v = o2?.[boom()]; } catch (e) { r.push(v); } try { p = o2?.[boom()]; } finally { r.push(p, f()); return r; } });
    run("o2?.x.y.z", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = o2?.x.y.z; } catch (e) { r.push(e.name, l); } try { v = o2?.x.y.z; } catch (e) { r.push(v); } try { p = o2?.x.y.z; } finally { r.push(p, f()); return r; } });
    run("id?.(1, boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id?.(1, boom()); } catch (e) { r.push(e.name, l); } try { v = id?.(1, boom()); } catch (e) { r.push(v); } try { p = id?.(1, boom()); } finally { r.push(p, f()); return r; } });
    run("(s2++, boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (s2++, boom()); } catch (e) { r.push(e.name, l); } try { v = (s2++, boom()); } catch (e) { r.push(v); } try { p = (s2++, boom()); } finally { r.push(p, f()); return r; } });
    run("s2++ + boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s2++ + boom(); } catch (e) { r.push(e.name, l); } try { v = s2++ + boom(); } catch (e) { r.push(v); } try { p = s2++ + boom(); } finally { r.push(p, f()); return r; } });
    run("[s2++, boom()]", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = [s2++, boom()]; } catch (e) { r.push(e.name, l); } try { v = [s2++, boom()]; } catch (e) { r.push(v); } try { p = [s2++, boom()]; } finally { r.push(p, f()); return r; } });
    run("s2 < 5 && s2 > boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s2 < 5 && s2 > boom(); } catch (e) { r.push(e.name, l); } try { v = s2 < 5 && s2 > boom(); } catch (e) { r.push(v); } try { p = s2 < 5 && s2 > boom(); } finally { r.push(p, f()); return r; } });
    run("s2 in boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s2 in boom(); } catch (e) { r.push(e.name, l); } try { v = s2 in boom(); } catch (e) { r.push(v); } try { p = s2 in boom(); } finally { r.push(p, f()); return r; } });
    run("s in 5", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s in 5; } catch (e) { r.push(e.name, l); } try { v = s in 5; } catch (e) { r.push(v); } try { p = s in 5; } finally { r.push(p, f()); return r; } });
    run("s2 instanceof 5", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s2 instanceof 5; } catch (e) { r.push(e.name, l); } try { v = s2 instanceof 5; } catch (e) { r.push(v); } try { p = s2 instanceof 5; } finally { r.push(p, f()); return r; } });
    run("id`a${1}b${boom()}`", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id`a${1}b${boom()}`; } catch (e) { r.push(e.name, l); } try { v = id`a${1}b${boom()}`; } catch (e) { r.push(v); } try { p = id`a${1}b${boom()}`; } finally { r.push(p, f()); return r; } });
    run("`${s}`", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = `${s}`; } catch (e) { r.push(e.name, l); } try { v = `${s}`; } catch (e) { r.push(v); } try { p = `${s}`; } finally { r.push(p, f()); return r; } });
    run("id(3).x.y", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = id(3).x.y; } catch (e) { r.push(e.name, l); } try { v = id(3).x.y; } catch (e) { r.push(v); } try { p = id(3).x.y; } finally { r.push(p, f()); return r; } });
    run("o2.b.c", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = o2.b.c; } catch (e) { r.push(e.name, l); } try { v = o2.b.c; } catch (e) { r.push(v); } try { p = o2.b.c; } finally { r.push(p, f()); return r; } });
    run("Math.max(1, boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = Math.max(1, boom()); } catch (e) { r.push(e.name, l); } try { v = Math.max(1, boom()); } catch (e) { r.push(v); } try { p = Math.max(1, boom()); } finally { r.push(p, f()); return r; } });
    run("Math.max(1, s)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = Math.max(1, s); } catch (e) { r.push(e.name, l); } try { v = Math.max(1, s); } catch (e) { r.push(v); } try { p = Math.max(1, s); } finally { r.push(p, f()); return r; } });
    run("JSON.stringify([1, boom()])", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = JSON.stringify([1, boom()]); } catch (e) { r.push(e.name, l); } try { v = JSON.stringify([1, boom()]); } catch (e) { r.push(v); } try { p = JSON.stringify([1, boom()]); } finally { r.push(p, f()); return r; } });
    run("'abc'.repeat(-1)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = 'abc'.repeat(-1); } catch (e) { r.push(e.name, l); } try { v = 'abc'.repeat(-1); } catch (e) { r.push(v); } try { p = 'abc'.repeat(-1); } finally { r.push(p, f()); return r; } });
    run("s < 1", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = s < 1; } catch (e) { r.push(e.name, l); } try { v = s < 1; } catch (e) { r.push(v); } try { p = s < 1; } finally { r.push(p, f()); return r; } });
    run("1n + 1", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = 1n + 1; } catch (e) { r.push(e.name, l); } try { v = 1n + 1; } catch (e) { r.push(v); } try { p = 1n + 1; } finally { r.push(p, f()); return r; } });
    run("notDefined", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = notDefined; } catch (e) { r.push(e.name, l); } try { v = notDefined; } catch (e) { r.push(v); } try { p = notDefined; } finally { r.push(p, f()); return r; } });
    run("later", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = later; } catch (e) { r.push(e.name, l); } try { v = later; } catch (e) { r.push(v); } try { p = later; } finally { r.push(p, f()); return r; } let later = 1, laterCaptured = 2; (() => laterCaptured)(); });
    run("laterCaptured", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = laterCaptured; } catch (e) { r.push(e.name, l); } try { v = laterCaptured; } catch (e) { r.push(v); } try { p = laterCaptured; } finally { r.push(p, f()); return r; } let later = 1, laterCaptured = 2; (() => laterCaptured)(); });
    run("/x/g.exec(boom())", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = /x/g.exec(boom()); } catch (e) { r.push(e.name, l); } try { v = /x/g.exec(boom()); } catch (e) { r.push(v); } try { p = /x/g.exec(boom()); } finally { r.push(p, f()); return r; } });
    run("(() => 1) && boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = (() => 1) && boom(); } catch (e) { r.push(e.name, l); } try { v = (() => 1) && boom(); } catch (e) { r.push(v); } try { p = (() => 1) && boom(); } finally { r.push(p, f()); return r; } });
    run("this || boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = this || boom(); } catch (e) { r.push(e.name, l); } try { v = this || boom(); } catch (e) { r.push(v); } try { p = this || boom(); } finally { r.push(p, f()); return r; } });
    run("new.target || boom()", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = new.target || boom(); } catch (e) { r.push(e.name, l); } try { v = new.target || boom(); } catch (e) { r.push(v); } try { p = new.target || boom(); } finally { r.push(p, f()); return r; } });
    run("Reflect.get(1)", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = Reflect.get(1); } catch (e) { r.push(e.name, l); } try { v = Reflect.get(1); } catch (e) { r.push(v); } try { p = Reflect.get(1); } finally { r.push(p, f()); return r; } });
    run("eval('boom()')", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = eval('boom()'); } catch (e) { r.push(e.name, l); } try { v = eval('boom()'); } catch (e) { r.push(v); } try { p = eval('boom()'); } finally { r.push(p, f()); return r; } });
    run("eval('[1, boom()]')", function (s, o, s2, o2, p) { let l = "let", c = "captured", r2, a1; var v = "var"; const f = () => c; p = "param"; const r = [];
      try { l = eval('[1, boom()]'); } catch (e) { r.push(e.name, l); } try { v = eval('[1, boom()]'); } catch (e) { r.push(v); } try { p = eval('[1, boom()]'); } finally { r.push(p, f()); return r; } });
    run("captured", function (s) { let c = "old"; const f = () => c; try { c = [1, boom()]; } catch (e) { return [c, f()]; } });
    run("var declaration", function () { try { var a = [1, boom()]; } catch (e) { return [a]; } });
    run("second declaration", function () { var a = "old"; try { var a = { a: [2], b: boom() }; } catch (e) { return [a]; } });
    run("after the try", function () { let a = null; try { a = [1, boom()]; } catch { } return a; });
    run("outer try", function () { let a = "old"; try { try { a = id(4) && boom(); } finally { id(a); } } catch (e) { return a; } });
    run("catch block", function () { let a = "old"; try { try { boom(); } catch (e) { a = [e, boom()]; } } catch (e) { return a; } });
    run("finally block", function () { let a = "old"; try { try { id(); } finally { a = [1, boom()]; } } catch (e) { return a; } });
    run("for of", function () { let a = "old"; try { for (const x of [1, 2]) a = [x, x > 1 ? boom() : 5]; } catch (e) { return a; } });
    run("for of target", function () { let a = "old"; try { for (a of [1, 2]) if (a > 1) a = [a, boom()]; } catch (e) { return a; } });
    run("loop", function () { let a = 0; for (let i = 0; i < 6; i++) { try { a = [i, i % 2 ? boom() : a.length]; } catch (e) { a.push("c" + i); } } return a; });
    run("no error", function () { let a = [], b = 1; try { a = [a, b]; b = b && a; a = a.length ? { ...a } : 1; b = b && b.length; } catch (e) { return e.name; } return [Object.keys(a), String(b)]; });
    run("generator return", function () { const seen = []; function* g() { let a = "old"; try { a = [1, yield 1]; } finally { seen.push(a); } } const it = g(); it.next(); it.return(5); return seen; });
    run("generator throw", function () { function* g() { let a = "old"; try { a = [1, yield 1]; } catch (e) { yield [a, e]; } } const it = g(); it.next(); return it.throw(5).value; });
    run("generator value", function () { function* g() { let a = "old"; try { a = [1, yield 1]; } finally { yield a; } } const it = g(); it.next(); return it.next(6).value; });
    run("switch", function () { let a = "old"; try { switch (1) { case 1: a = [1, boom()]; } } catch (e) { } return a; });
    run("label", function () { let a = "old"; b: try { a = [1, boom()]; } catch (e) { break b; } return a; });
    run("two variables", function () { let a = "a", b = "b"; try { a = b = [1, boom()]; } catch (e) { return [a, b]; } });
    run("arguments", function (a) { return (function (x) { try { x = [1, boom()]; } catch (e) { return [x, arguments[0]]; } })("old"); });
    const later = [];
    (async () => { let a = "old"; try { a = [1, await Promise.reject(new Error("r"))]; } catch (e) { later.push(e.message, a); } try { a = { b: await 1, c: boom() }; } catch (e) { later.push(a); } try { a = await 1 && await boom(); } finally { later.push(a); } })().catch((e) => later.push(e.message));
    Promise.resolve().then(() => 0).then(() => 0).then(() => 0).then(() => 0).then(() => 0).then(() => 0).then(() => 0).then(() => 0).then(() => { globalThis.result = out.concat(later.map(text)).join("\n"); });
    """#

private let throwingAssignmentsExpected = #"""
    (5, n.x) [TypeError,let,var,param,captured]
    [1, boom()] [Error,let,var,param,captured]
    ({ a: 1, b: boom() }) [Error,let,var,param,captured]
    id(5) && n.x [TypeError,let,var,param,captured]
    id(0) || n.x [TypeError,let,var,param,captured]
    id(null) ?? n.x [TypeError,let,var,param,captured]
    id(1) ? n.x : 2 [TypeError,let,var,param,captured]
    id(1) ? [1, boom()] : 2 [Error,let,var,param,captured]
    id(0) ? 1 : (id(3) && boom()) [Error,let,var,param,captured]
    `${1}${boom()}` [Error,let,var,param,captured]
    `a${s2}b${boom()}c` [Error,let,var,param,captured]
    `${s2}${boom()}` [Error,let,var,param,captured]
    `x` + (s2 && boom()) [Error,let,var,param,captured]
    'a' + s2 + boom() [Error,let,var,param,captured]
    'a' + s2 + n.x + 1 [TypeError,let,var,param,captured]
    1 + s2 * boom() [Error,let,var,param,captured]
    s2 + 1 + 2 + boom() [Error,let,var,param,captured]
    (1 + s2) * (2 + boom()) [Error,let,var,param,captured]
    s2 + 0 + s2 + 1 + s2 + 2 + s2 + 3 + s2 + 4 + s2 + 5 + s2 + 6 + s2 + 7 + s2 + 8 + s2 + 9 + s2 + 10 + s2 + 11 + s2 + 12 + s2 + 13 + s2 + 14 + s2 + 15 + s2 + 16 + s2 + 17 + s2 + 18 + s2 + 19 + boom() [Error,let,var,param,captured]
    s++ [TypeError,let,var,param,captured]
    --s [TypeError,let,var,param,captured]
    -s [TypeError,let,var,param,captured]
    s-- [TypeError,let,var,param,captured]
    o.x++ [TypeError,let,var,param,captured]
    ++o.x [TypeError,let,var,param,captured]
    o[0]++ [TypeError,let,var,param,captured]
    +s [TypeError,let,var,param,captured]
    ~s [TypeError,let,var,param,captured]
    s ** 2 [TypeError,let,var,param,captured]
    s2 ** boom() [Error,let,var,param,captured]
    2 ** s2 ** boom() [Error,let,var,param,captured]
    [...n] [TypeError,let,var,param,captured]
    [1, ...n] [TypeError,let,var,param,captured]
    [...[1, 2], boom()] [Error,let,var,param,captured]
    [[1, 2], [3, boom()]] [Error,let,var,param,captured]
    [,, boom()] [Error,let,var,param,captured]
    [boom(), 1] [Error,let,var,param,captured]
    ({ ...id({ a: 1 }), b: n.x }) [TypeError,let,var,param,captured]
    ({ a: [1], b: { c: n.x } }) [TypeError,let,var,param,captured]
    ({ a: { ...o2, x: boom() } }) [Error,let,var,param,captured]
    ({ [boom()]: 1 }) [Error,let,var,param,captured]
    ({ get a() { return 1; }, b: n.x }) [TypeError,let,var,param,captured]
    ({ boom() { }, ...boom() }) [Error,let,var,param,captured]
    ({ __proto__: boom() }) [Error,let,var,param,captured]
    ({ __proto__: null, a: boom() }) [Error,let,var,param,captured]
    new (id(5))() [TypeError,let,var,param,captured]
    new Map([[1, boom()]]) [Error,let,var,param,captured]
    id(...n) [TypeError,let,var,param,captured]
    id(1, n.x) [TypeError,let,var,param,captured]
    id([1, boom()]) [Error,let,var,param,captured]
    o2.f(...n) [TypeError,let,var,param,captured]
    (class { static x = boom(); }) [Error,let,var,param,captured]
    (class { static { boom(); } }) [Error,let,var,param,captured]
    (class { [boom()]() { } }) [Error,let,var,param,captured]
    typeof [boom()] [Error,let,var,param,captured]
    -[boom()] [Error,let,var,param,captured]
    [1, boom()].length [Error,let,var,param,captured]
    [1, boom()][0] [Error,let,var,param,captured]
    !(s2 && boom()) [Error,let,var,param,captured]
    !!s2 && !boom() [Error,let,var,param,captured]
    void (s2 && boom()) [Error,let,var,param,captured]
    delete o2[boom()] [Error,let,var,param,captured]
    (r2 = [1, boom()]) [Error,let,var,param,captured]
    (r2 = { ...o2, b: boom() }) [Error,let,var,param,captured]
    (r2 ??= boom()) [Error,let,var,param,captured]
    ([r2, a1] = [1, boom()]) [Error,let,var,param,captured]
    ([r2, a1] = n) [TypeError,let,var,param,captured]
    ({ x: r2 } = { x: boom() }) [Error,let,var,param,captured]
    ({ r2 } = n) [TypeError,let,var,param,captured]
    (o.zz = [1, boom()]) [Error,let,var,param,captured]
    (o2.a = id(4)) && boom() [Error,let,var,param,captured]
    (o2.k ??= [1, boom()]) [Error,let,var,param,captured]
    (o2.a &&= boom()) [Error,let,var,param,captured]
    (s2 += 1) && boom() [Error,let,var,param,captured]
    s += 1 [TypeError,let,var,param,captured]
    o2?.a?.[boom()] [Error,let,var,param,captured]
    o2?.[boom()] [Error,let,var,param,captured]
    o2?.x.y.z [TypeError,let,var,param,captured]
    id?.(1, boom()) [Error,let,var,param,captured]
    (s2++, boom()) [Error,let,var,param,captured]
    s2++ + boom() [Error,let,var,param,captured]
    [s2++, boom()] [Error,let,var,param,captured]
    s2 < 5 && s2 > boom() [Error,let,var,param,captured]
    s2 in boom() [Error,let,var,param,captured]
    s in 5 [TypeError,let,var,param,captured]
    s2 instanceof 5 [TypeError,let,var,param,captured]
    id`a${1}b${boom()}` [Error,let,var,param,captured]
    `${s}` [TypeError,let,var,param,captured]
    id(3).x.y [TypeError,let,var,param,captured]
    o2.b.c [TypeError,let,var,param,captured]
    Math.max(1, boom()) [Error,let,var,param,captured]
    Math.max(1, s) [TypeError,let,var,param,captured]
    JSON.stringify([1, boom()]) [Error,let,var,param,captured]
    'abc'.repeat(-1) [RangeError,let,var,param,captured]
    s < 1 [TypeError,let,var,param,captured]
    1n + 1 [TypeError,let,var,param,captured]
    notDefined [ReferenceError,let,var,param,captured]
    later [ReferenceError,let,var,param,captured]
    laterCaptured [ReferenceError,let,var,param,captured]
    /x/g.exec(boom()) [Error,let,var,param,captured]
    (() => 1) && boom() [Error,let,var,param,captured]
    this || boom() [global,captured]
    new.target || boom() [Error,let,var,param,captured]
    Reflect.get(1) [TypeError,let,var,param,captured]
    eval('boom()') [Error,let,var,param,captured]
    eval('[1, boom()]') [Error,let,var,param,captured]
    captured [old,old]
    var declaration [undefined]
    second declaration [old]
    after the try null
    outer try old
    catch block old
    finally block old
    for of [1,5]
    for of target 2
    loop [4,3,c5]
    no error [[0,1],2]
    generator return [old]
    generator throw [old,5]
    generator value [1,6]
    switch old
    label old
    two variables [a,b]
    arguments [old,old]
    r
    old
    old
    old
    b
    """#

@Suite("Throwing Assignments")
struct ThrowingAssignmentTests {
    @Test("an assignment that throws does not change the variable", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func throwingAssignments(mode: String) throws {
        let bytecode = try JSCompiler.compile(throwingAssignmentsScript, moduleName: "throwingAssignments.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "throwingAssignments.js")
                : try vm.loadModule(bytecode, sourceURL: "throwingAssignments.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            _ = try vm.run(loaded)
            try vm.drainMicrotasks()
            let result = vm.readString(try vm.evaluate("result"))
            let difference = textDifference(result, throwingAssignmentsExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
