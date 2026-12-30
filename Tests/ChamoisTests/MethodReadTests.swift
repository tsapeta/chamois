import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Calls whose arguments have side effects or branches, in strict code: the method is read before the arguments
// (`LLP 0004#method-reads-before-arguments`). The names are methods of strings, arrays, and collections, and also of
// plain objects and classes. The expected string comes from Node.js.
private let methodReadScript = #"""
    (function () {
    "use strict";
    const out = [], N = 90;
    const show = (v) => Array.isArray(v) ? "[" + v.map(show).join() + "]" : typeof v === "function" ? "function" : typeof v === "object" && v !== null ? "{" + Object.keys(v).join() + "}" : typeof v === "string" ? JSON.stringify(v).slice(1, -1) : Object.is(v, -0) ? "-0" : String(v);
    const attempt = (f, a, b) => { try { return show(f(a, b)); } catch (e) { return e instanceof Error ? "!" + e.name : "!" + show(e); } };
    const runs = (f) => { let last, count = 0; const parts = []; for (let i = 0; i < N; i++) { const v = attempt(f, i); if (v === last) count++; else { if (count) parts.push(last + (count > 1 ? "*" + count : "")); last = v; count = 1; } } parts.push(last + (count > 1 ? "*" + count : "")); return parts.join(" "); };
    const t = (name, f) => { out.push(name + ": " + attempt(f)); };
    const id = (x) => x;
    let calls = 0;
    const next = () => calls++;

    // Strings.
    const ascii = "The quick brown fox jumps over the lazy dog", wide = "zażółć gęślą jaźń 😀 \ud800 x", one = "a", empty = "";
    const codes = (s) => { let i = 0, sum = 0; while (i < s.length) { const c = s.charCodeAt(i++); sum = (sum * 31 + c) % 1000003; } return sum; };
    t("codes", () => runs((i) => codes(i % 4 === 0 ? ascii : i % 4 === 1 ? wide : i % 4 === 2 ? one : empty)));
    const utf8 = (s) => { const n = s.length; let bytes = 0, pos = 0; while (pos < n) { let v = s.charCodeAt(pos++); if ((v & 0xffffff80) === 0) { bytes++; continue; } if ((v & 0xfffff800) === 0) bytes += 2; else { if (v >= 0xd800 && v <= 0xdbff && pos < n) { const e = s.charCodeAt(pos); if ((e & 0xfc00) === 0xdc00) { ++pos; v = ((v & 0x3ff) << 10) + (e & 0x3ff) + 0x10000; } } bytes += (v & 0xffff0000) === 0 ? 3 : 4; } } return bytes; };
    t("utf8", () => [ascii, wide, one, empty, wide + ascii].map(utf8));
    const stringCalls = [
      (s, i) => s.charAt(id(i)), (s, i) => s.at(i ? id(-i) : 0), (s, i) => s.codePointAt(i++), (s, i) => s.slice(i++, i + 3), (s, i) => s.substring(id(i), i < 2 ? 9 : 4),
      (s, i) => s.indexOf(id("o"), i || 3), (s, i) => s.includes(i % 2 ? "x" : "q"), (s, i) => s.startsWith(id("The"), i && 1), (s, i) => s.endsWith(i ? "dog" : "x"),
      (s, i) => s.split(id(" "), i || undefined), (s, i) => s.replace(id("o"), i % 2 ? "0" : (m) => m + i), (s, i) => s.repeat(i ? id(2) : 0).length, (s, i) => s.padStart(id(i), i > 2 ? "ab" : "-"),
      (s, i) => s.concat(id(i), i ? "!" : "?"), (s, i) => s.trim(id(i)), (s, i) => s.toUpperCase(i++), (s, i) => s.lastIndexOf(i > 1 ? "e" : id("u")), (s, i) => s.match(i ? /o./ : /z/)?.[id(0)],
      (s, i) => s.charCodeAt(i++) + s.charCodeAt(i++), (s, i) => s.charCodeAt(), (s, i) => s.charCodeAt(id({ valueOf() { return i; } })), (s, i) => s.nothing(id(i)), (s, i) => s.length(next()),
    ];
    stringCalls.forEach((f, k) => t("string " + k, () => runs((i) => f([ascii, " pad ", wide, "ab"][i >> 3 & 3], i % 5))));

    // Arrays, also with named properties, other prototypes, and holes.
    class List extends Array { push(...v) { return "list" + super.push(...v); } }
    const makers = [() => [3, 1, 2], () => [], () => ["a", , "c"], () => Object.assign([1, 2], { push(x) { return "own" + x; }, extra: 1 }), () => List.of(1, 2), () => Object.setPrototypeOf([5, 6], { push: (x) => "proto" + x, slice: () => "sl", __proto__: Array.prototype }), () => [0.5, 1.5]];
    const arrayCalls = [
      (a, i) => [a.push(id(i)), a.length], (a, i) => [a.push(i % 2 ? i : "e"), a.push(i++, i++), a.length], (a, i) => a.slice(id(1), i ? 2 : 3), (a, i) => a.indexOf(i % 3 ? 2 : id(1)), (a, i) => a.includes(id(i)),
      (a, i) => a.join(i % 2 ? "-" : id("+")), (a, i) => a.concat(id([i]), i ? 1 : 2), (a, i) => [a.unshift(next() < 0 ? 1 : 0), a.length], (a, i) => a.at(i ? -1 : id(0)), (a, i) => a.fill(id(i), i % 2 ? 1 : 0),
      (a, i) => a.map(i % 2 ? (x) => x + "m" : (x) => typeof x), (a, i) => a.filter(id((x) => x !== i)), (a, i) => a.reduce(id((s, x) => s + x), i ? 10 : ""), (a, i) => a.splice(id(0), i % 2 ? 1 : 2), (a, i) => a.sort(i % 2 ? undefined : id((x, y) => y - x)),
      (a, i) => a.pop(id(i)), (a, i) => a.find(id((x) => x > i % 3)), (a, i) => a.push(a.pop(), a.push(i++)), (a, i) => { a.forEach(i % 2 ? (x, k) => { a[k] = k; } : id(() => {})); return a; }, (a, i) => a.push(...(i % 2 ? [1, 2] : "xyz")),
    ];
    arrayCalls.forEach((f, k) => t("array " + k, () => makers.map((make) => { let last; for (let i = 0; i < 12; i++) last = attempt(f, make(), i); return last; }).join(";")));

    // The same names on other values.
    class Reader { constructor(s) { this.s = s; this.pos = 0; this.stack = []; } charCodeAt(i) { return this.s.charCodeAt(i) + 1000; } push(x) { this.stack.push(x); return this; } slice(a, b) { return this.s.slice(a, b) + this.pos; } get(k) { return this[k]; } read() { return this.charCodeAt(this.pos++); } take(n) { return this.s.slice(this.pos, this.pos += n); } peek(c) { return this.s.charCodeAt(c ? this.pos : this.pos + 1); } }
    t("reader", () => { const r = new Reader(ascii); return runs((i) => { if (i % 30 === 0) r.pos = 0; return [r.read() > 1000, r.push(id(i)).slice(i ? 0 : 1, id(2)), r.take(1), r.peek(i % 2), r.get(id("pos"))].join(); }).length; });
    const receivers = [ascii, [7, 8, 9], new Reader("xyz"), { push: (x) => "o" + x, slice: () => "s", indexOf: 5 }, new String("boxed"), Object.assign(function () {}, { push: (x) => "f" + x }), class { static push(x) { return "c" + x; } static slice() { return this.name.length; } }, 12, true, null, undefined, new Uint8Array([1, 2, 3]), new Proxy([1, 2], {}), new Proxy({}, { get: (o, k) => typeof k === "string" ? (x) => k + x : undefined }), Object.create(null), new Map([[1, 2]]), Symbol("s"), 10n, (function () { return arguments; })(1, 2)];
    const sites = [(o, i) => o.push(id(i)), (o, i) => o.slice(i % 2 ? 1 : 0, id(2)), (o, i) => o.indexOf(id(9)), (o, i) => o.charCodeAt(i++ % 3), (o, i) => o.get(id(1)), (o, i) => o.concat(i ? 1 : 2)?.length, (o, i) => o.toString(id(16)).length > 0];
    sites.forEach((f, k) => t("site " + k, () => { const parts = []; for (let r = 0; r < 3; r++) for (const o of receivers) { let last; for (let i = 0; i < 9; i++) { last = attempt(f, o, i); if (Array.isArray(o)) o.length = 3; } if (r === 2) parts.push(last); } return parts.join(" "); }));
    receivers.length = 9;
    t("one receiver at a time", () => sites.map((f, k) => receivers.map((o) => attempt(f, o, k)).join()).join(";"));

    // The order: a receiver without properties throws before the arguments run, a missing method after them.
    t("order", () => { const log = [], say = (x) => (log.push(x), x), use = (o) => { try { o.charCodeAt(say("arg")); } catch (e) { log.push(e.name); } }; for (let i = 0; i < 5; i++) for (const o of ["s", null, undefined, {}, 5, { get charCodeAt() { say("get"); return say; } }]) use(o); return log.join(); });
    // The arguments change the method, the receiver, or the prototype.
    const { charCodeAt, slice } = String.prototype, { push } = Array.prototype;
    t("arguments that change the method of strings", () => { const f = (s, g) => s.charCodeAt(g()); let r = ""; for (let i = 0; i < 40; i++) f("abc", () => 1); r += f("abc", () => { String.prototype.charCodeAt = () => "new"; return 1; }); r += "," + f("abc", () => 1); r += "," + f("abc", () => { String.prototype.charCodeAt = charCodeAt; return 2; }); r += "," + f("abc", () => 2); delete String.prototype.charCodeAt; r += "," + attempt(f, "abc", () => 2); String.prototype.charCodeAt = charCodeAt; return r + "," + f("abc", () => 0); });
    t("arguments that change the method of arrays", () => { const f = (a, g) => a.push(g()); let r = ""; for (let i = 0; i < 40; i++) f([1], () => 1); const a = [1]; r += f(a, () => { Array.prototype.push = () => "new"; return 1; }); r += "," + f(a, () => 1); r += "," + f(a, () => { Array.prototype.push = push; return 2; }); r += "," + f(a, () => { a.push = () => "own"; return 3; }) + "," + f(a, () => 4) + "," + f(a, () => { delete a.push; return 5; }) + "," + f(a, () => { Object.setPrototypeOf(a, null); return 6; }) + "," + attempt(f, a, () => 7); return r + "," + a.length; });
    t("arguments that change the receiver", () => { const f = (s, i) => { let x = s; return x.slice(x = "other", i) + x.charCodeAt((x = "zz", 0)) + x; }; return runs((i) => f("abcdef", i % 4 + 1)); });
    t("getters on prototypes", () => { const log = []; const f = (s) => s.slice(id(1)); for (let i = 0; i < 30; i++) f("abc"); Object.defineProperty(String.prototype, "slice", { get() { log.push(typeof this); return function (x) { return "g" + x + this; }; }, configurable: true }); const r = [f("abc"), f("abc")]; Object.defineProperty(String.prototype, "slice", { value: slice, writable: true, configurable: true }); return r.join() + f("abc") + log.join(); });
    t("arguments that collect garbage", () => { const make = (n) => { let s = ""; for (let i = 0; i < n; i++) s += { a: i, b: [i] }.b[0]; return s; }; return runs((i) => { const text = make(20) + i, list = [text]; return text.charCodeAt(make(30).length % 7) + list.push(make(9), { i }) + text.slice(make(3).length, make(2) ? 9 : 1) + list.length; }); });

    // Functions that branches in the arguments separate from their call.
    const loop = (n, k) => { let s = 0; for (let i = 0; i < 3; i++) s += n ^ k; return s; };
    function Pair(a, b) { this.a = a; this.b = b; }
    Pair.of = (a, b) => new Pair(a, b); Pair.prototype.sum = function (k) { let s = k; for (let i = 0; i < 2; i++) s += this.a; return s + this.b; };
    const branchCalls = [(i) => loop(i % 2 ? 3 : 4, i || 9), (i) => loop(i && 3, i > 5 ? loop(i % 3 ? 1 : 2, 3) : 7), (i) => new Pair(i % 2 ? 1 : 2, i || 5).sum(i > 3 ? 1 : 2), (i) => Pair.of(i % 2 ? 1 : 2, i ?? 5).sum(i && 1), (i) => Math.max(i % 2 ? 1 : 2, i || 5, 3), (i) => (i % 2 ? loop : Math.max)(i % 3 ? 1 : 2, 4), (i) => { let f = loop; return f(i % 2 ? 1 : 2, i > 40 ? (f = Math.min, 3) : 4) + f(5, 6); }, (i) => { let r = 0; for (let k = 0; k < 4; k++) r += loop(k % 2 ? i : k, k && 2); return r; }, (i) => { try { return loop(i % 2 ? 1 : next.x.y, 2); } catch { return loop(i ? 3 : 4, 5); } }, (i) => { switch (i % 3) { case 0: return loop(i ? 1 : 2, 3); case 1: return Pair.of(1, i ? 2 : 3).sum(4); default: return loop(i || 1, i && 2); } }];
    branchCalls.forEach((f, k) => t("branch " + k, () => runs(f)));
    return out.join("\n");
    })()
    """#

private let methodReadExpected = #"""
    codes: 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230 97 0 457062 549230
    utf8: [43,37,1,0,80]
    string 0: T h e   q T h e d  *2 p a d  *2 a ż ó ł z a ż ó  a b *3 a b e   q T h e   q   p a d  *2 p a ó ł z a ż ó ł z b *3 a b *2 q T h e   q T h a d  *2 p a d   z a ż ó ł z a ż *2
    string 1: T g o d   T g o a p  *2 d a p   x   \\ud800   z x   \\ud800 undefined a b a undefined*2 a b o d   T g o d  *3 d a p  *2 d \\ud800   z x   \\ud800   z b a undefined*2 a b a undefined   T g o d   T g d a p  *2 d a p z x   \\ud800   z x   undefined*2
    string 2: 84 104 101 32 113 84 104 101 100 32*2 112 97 100 32*2 97 380 243 322 122 97 380 243 undefined 97 98 undefined*3 97 98 101 32 113 84 104 101 32 113 32 112 97 100 32*2 112 97 243 322 122 97 380 243 322 122 98 undefined*3 97 98 undefined*2 113 84 104 101 32 113 84 104 97 100 32*2 112 97 100 32 122 97 380 243 322 122 97 380 undefined*2
    string 3: The  he q e qu  qui quic The  he q e qu d     pad pad  ad  d     pad ażół żółć ółć  łć g zażó ażół żółć ółć   ab b *3 ab b e qu  qui quic The  he q e qu  qui quic  pad pad  ad  d     pad pad  ad  ółć  łć g zażó ażół żółć ółć  łć g zażó b *3 ab b *2 quic The  he q e qu  qui quic The  he q ad  d     pad pad  ad  d    zażó ażół żółć ółć  łć g zażó ażół żółć *2
    string 4: The quick he quick e     The quick he quick e  d   pad  pad  ad d   pad  ażółć gę żó ó  zażółć gę ażółć gę żó ó  ab b *3 ab b e     The quick he quick e      pad  pad  ad d   pad  pad  ad ó  zażółć gę ażółć gę żó ó  zażółć gę b *3 ab b *3 The quick he quick e     The quick he quick ad d   pad  pad  ad d  zażółć gę ażółć gę żó ó  zażółć gę ażółć gę żó *2
    string 5: 12*8 -1*24 12*8 -1*24 12*8 -1*18
    string 6: true*8 false*8 true false true false*2 true false true false*8 true*8 false*8 true false*2 true false true false*10 true*8 false*9 true false true false*2 true false*3
    string 7: true false*4 true false*29 true false*29 true false*4 true false*19
    string 8: false true*4 false true*2 false*12 true false*11 true*3 false true*4 false*10 true false*4 true false*8 true false true*4 false true false*8 true false*4 true false*4
    string 9: [The,quick,brown,fox,jumps,over,the,lazy,dog] [The] [The,quick] [The,quick,brown] [The,quick,brown,fox] [The,quick,brown,fox,jumps,over,the,lazy,dog] [The] [The,quick] [,pad,]*3 [] [,pad] [,pad,]*3 [zażółć] [zażółć,gęślą] [zażółć,gęślą,jaźń] [zażółć,gęślą,jaźń,😀] [zażółć,gęślą,jaźń,😀,\\ud800,x] [zażółć] [zażółć,gęślą] [zażółć,gęślą,jaźń] [ab]*8 [The,quick] [The,quick,brown] [The,quick,brown,fox] [The,quick,brown,fox,jumps,over,the,lazy,dog] [The] [The,quick] [The,quick,brown] [The,quick,brown,fox] [,pad,] [] [,pad] [,pad,]*3 [] [,pad] [zażółć,gęślą,jaźń] [zażółć,gęślą,jaźń,😀] [zażółć,gęślą,jaźń,😀,\\ud800,x] [zażółć] [zażółć,gęślą] [zażółć,gęślą,jaźń] [zażółć,gęślą,jaźń,😀] [zażółć,gęślą,jaźń,😀,\\ud800,x] [ab]*8 [The,quick,brown,fox] [The,quick,brown,fox,jumps,over,the,lazy,dog] [The] [The,quick] [The,quick,brown] [The,quick,brown,fox] [The,quick,brown,fox,jumps,over,the,lazy,dog] [The] [,pad] [,pad,]*3 [] [,pad] [,pad,]*2 [zażółć,gęślą,jaźń,😀,\\ud800,x] [zażółć] [zażółć,gęślą] [zażółć,gęślą,jaźń] [zażółć,gęślą,jaźń,😀] [zażółć,gęślą,jaźń,😀,\\ud800,x] [zażółć] [zażółć,gęślą] [ab]*2
    string 10: The quick bro0wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog The quick bro2wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog The quick bro4wn fox jumps over the lazy dog The quick bro0wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog The quick bro2wn fox jumps over the lazy dog  pad *8 zażółć gęślą jaźń 😀 \\ud800 x*8 ab*8 The quick bro2wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog The quick bro4wn fox jumps over the lazy dog The quick bro0wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog The quick bro2wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog The quick bro4wn fox jumps over the lazy dog  pad *8 zażółć gęślą jaźń 😀 \\ud800 x*8 ab*8 The quick bro4wn fox jumps over the lazy dog The quick bro0wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog The quick bro2wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog The quick bro4wn fox jumps over the lazy dog The quick bro0wn fox jumps over the lazy dog The quick br0wn fox jumps over the lazy dog  pad *8 zażółć gęślą jaźń 😀 \\ud800 x*8 ab*2
    string 11: 0 86*4 0 86*2 10*2 0 10*4 0 48*4 0 48*3 4 0 4*4 0 4 86*3 0 86*4 0 10*4 0 10*2 48*2 0 48*4 0 4*4 0 4*3 86 0 86*4 0 86 10*3 0 10*4 0 48*4 0 48*2 4*2
    string 12: The quick brown fox jumps over the lazy dog*8  pad *8 zażółć gęślą jaźń 😀 \\ud800 x*8 abab ab*3 aab abab ab*2 The quick brown fox jumps over the lazy dog*8  pad *8 zażółć gęślą jaźń 😀 \\ud800 x*8 ab*2 aab abab ab*3 aab The quick brown fox jumps over the lazy dog*8  pad *8 zażółć gęślą jaźń 😀 \\ud800 x*8 aab abab
    string 13: The quick brown fox jumps over the lazy dog0? The quick brown fox jumps over the lazy dog1! The quick brown fox jumps over the lazy dog2! The quick brown fox jumps over the lazy dog3! The quick brown fox jumps over the lazy dog4! The quick brown fox jumps over the lazy dog0? The quick brown fox jumps over the lazy dog1! The quick brown fox jumps over the lazy dog2!  pad 3!  pad 4!  pad 0?  pad 1!  pad 2!  pad 3!  pad 4!  pad 0? zażółć gęślą jaźń 😀 \\ud800 x1! zażółć gęślą jaźń 😀 \\ud800 x2! zażółć gęślą jaźń 😀 \\ud800 x3! zażółć gęślą jaźń 😀 \\ud800 x4! zażółć gęślą jaźń 😀 \\ud800 x0? zażółć gęślą jaźń 😀 \\ud800 x1! zażółć gęślą jaźń 😀 \\ud800 x2! zażółć gęślą jaźń 😀 \\ud800 x3! ab4! ab0? ab1! ab2! ab3! ab4! ab0? ab1! The quick brown fox jumps over the lazy dog2! The quick brown fox jumps over the lazy dog3! The quick brown fox jumps over the lazy dog4! The quick brown fox jumps over the lazy dog0? The quick brown fox jumps over the lazy dog1! The quick brown fox jumps over the lazy dog2! The quick brown fox jumps over the lazy dog3! The quick brown fox jumps over the lazy dog4!  pad 0?  pad 1!  pad 2!  pad 3!  pad 4!  pad 0?  pad 1!  pad 2! zażółć gęślą jaźń 😀 \\ud800 x3! zażółć gęślą jaźń 😀 \\ud800 x4! zażółć gęślą jaźń 😀 \\ud800 x0? zażółć gęślą jaźń 😀 \\ud800 x1! zażółć gęślą jaźń 😀 \\ud800 x2! zażółć gęślą jaźń 😀 \\ud800 x3! zażółć gęślą jaźń 😀 \\ud800 x4! zażółć gęślą jaźń 😀 \\ud800 x0? ab1! ab2! ab3! ab4! ab0? ab1! ab2! ab3! The quick brown fox jumps over the lazy dog4! The quick brown fox jumps over the lazy dog0? The quick brown fox jumps over the lazy dog1! The quick brown fox jumps over the lazy dog2! The quick brown fox jumps over the lazy dog3! The quick brown fox jumps over the lazy dog4! The quick brown fox jumps over the lazy dog0? The quick brown fox jumps over the lazy dog1!  pad 2!  pad 3!  pad 4!  pad 0?  pad 1!  pad 2!  pad 3!  pad 4! zażółć gęślą jaźń 😀 \\ud800 x0? zażółć gęślą jaźń 😀 \\ud800 x1! zażółć gęślą jaźń 😀 \\ud800 x2! zażółć gęślą jaźń 😀 \\ud800 x3! zażółć gęślą jaźń 😀 \\ud800 x4! zażółć gęślą jaźń 😀 \\ud800 x0? zażółć gęślą jaźń 😀 \\ud800 x1! zażółć gęślą jaźń 😀 \\ud800 x2! ab3! ab4!
    string 14: The quick brown fox jumps over the lazy dog*8 pad*8 zażółć gęślą jaźń 😀 \\ud800 x*8 ab*8 The quick brown fox jumps over the lazy dog*8 pad*8 zażółć gęślą jaźń 😀 \\ud800 x*8 ab*8 The quick brown fox jumps over the lazy dog*8 pad*8 zażółć gęślą jaźń 😀 \\ud800 x*8 ab*2
    string 15: THE QUICK BROWN FOX JUMPS OVER THE LAZY DOG*8  PAD *8 ZAŻÓŁĆ GĘŚLĄ JAŹŃ 😀 \\ud800 X*8 AB*8 THE QUICK BROWN FOX JUMPS OVER THE LAZY DOG*8  PAD *8 ZAŻÓŁĆ GĘŚLĄ JAŹŃ 😀 \\ud800 X*8 AB*8 THE QUICK BROWN FOX JUMPS OVER THE LAZY DOG*8  PAD *8 ZAŻÓŁĆ GĘŚLĄ JAŹŃ 😀 \\ud800 X*8 AB*2
    string 16: 21*2 33*3 21*2 33 -1*24 33*3 21*2 33*3 -1*24 33 21*2 33*3 21*2 -1*18
    string 17: z ow*4 z ow*2 undefined*12 z undefined*11 ow*3 z ow*4 undefined*10 z undefined*4 z undefined*8 ow z ow*4 z ow undefined*8 z undefined*4 z undefined*4
    string 18: 188 205 133 145 230 188 205 133 132 NaN 144 209 197 132 NaN 144 477 623 565 585 219 477 623 565 NaN 195 NaN*4 195 NaN 133 145 230 188 205 133 145 230 144 209 197 132 NaN 144 209 197 565 585 219 477 623 565 585 219 NaN*4 195 NaN*3 230 188 205 133 145 230 188 205 197 132 NaN 144 209 197 132 NaN 219 477 623 565 585 219 477 623 NaN*2
    string 19: 84*8 32*8 122*8 97*8 84*8 32*8 122*8 97*8 84*8 32*8 122*8 97*2
    string 20: 84 104 101 32 113 84 104 101 100 32*2 112 97 100 32*2 97 380 243 322 122 97 380 243 NaN 97 98 NaN*3 97 98 101 32 113 84 104 101 32 113 32 112 97 100 32*2 112 97 243 322 122 97 380 243 322 122 98 NaN*3 97 98 NaN*2 113 84 104 101 32 113 84 104 97 100 32*2 112 97 100 32 122 97 380 243 322 122 97 380 NaN*2
    string 21: !TypeError*90
    string 22: !TypeError*90
    array 0: [4,4];[1,1];[4,4];[own11,2];[list3,3];[proto11,2];[3,3]
    array 1: [4,6,6];[1,3,3];[4,6,6];[own11,own11,2];[list3,list5,5];[proto11,proto11,2];[3,5,5]
    array 2: [1];[];[];[2];[2];sl;[1.5]
    array 3: 2;-1;-1;1;1;-1;-1
    array 4: false;false;false;false;false;false;false
    array 5: 3-1-2;;a--c;1-2;1-2;5-6;0.5-1.5
    array 6: [3,1,2,11,1];[11,1];[a,,c,11,1];[1,2,11,1];[1,2,11,1];[5,6,11,1];[0.5,1.5,11,1]
    array 7: [4,4];[1,1];[4,4];[3,3];[3,3];[3,3];[3,3]
    array 8: 2;undefined;c;2;2;6;1.5
    array 9: [3,11,11];[];[a,11,11];[1,11];[1,11];[5,11];[0.5,11]
    array 10: [3m,1m,2m];[];[am,,cm];[1m,2m];[1m,2m];[5m,6m];[0.5m,1.5m]
    array 11: [3,1,2];[];[a,c];[1,2];[1,2];[5,6];[0.5,1.5]
    array 12: 16;10;10ac;13;13;21;12
    array 13: [3];[];[a];[1];[1];[5];[0.5]
    array 14: [1,2,3];[];[a,c,];[1,2];[1,2];[5,6];[0.5,1.5]
    array 15: 2;undefined;c;2;2;6;1.5
    array 16: 3;undefined;undefined;undefined;undefined;5;undefined
    array 17: 5;3;5;own2;list4;proto6;4
    array 18: [0,1,2];[];[0,,2];[0,1];[0,1];[0,1];[0,1]
    array 19: 5;2;5;own1;list4;proto1;4
    reader: 1660
    site 0: !TypeError 4 {s,pos,stack} o8 !TypeError f8 c8 !TypeError !TypeError !TypeError !TypeError !TypeError 4 push8 !TypeError !TypeError !TypeError !TypeError !TypeError
    site 1: Th [7,8] xy0 s bo !TypeError 0 !TypeError !TypeError !TypeError !TypeError {0,1} [1,2] slice0 !TypeError !TypeError !TypeError !TypeError !TypeError
    site 2: -1 2 !TypeError !TypeError -1 !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError -1 -1 indexOf9 !TypeError !TypeError !TypeError !TypeError !TypeError
    site 3: 101 !TypeError 1122 !TypeError 120 !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError charCodeAt2 !TypeError !TypeError !TypeError !TypeError !TypeError
    site 4: !TypeError !TypeError undefined !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError get1 !TypeError 2 !TypeError !TypeError !TypeError
    site 5: 44 4 !TypeError !TypeError 6 !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError !TypeError 4 7 !TypeError !TypeError !TypeError !TypeError !TypeError
    site 6: true true true true true true true true true !TypeError !TypeError true true true !TypeError true true true true
    one receiver at a time: !TypeError,4,{s,pos,stack},o0,!TypeError,f0,c0,!TypeError,!TypeError;h,[8],y0,s,o,!TypeError,0,!TypeError,!TypeError;-1,2,!TypeError,!TypeError,-1,!TypeError,!TypeError,!TypeError,!TypeError;84,!TypeError,1120,!TypeError,98,!TypeError,!TypeError,!TypeError,!TypeError;!TypeError,!TypeError,undefined,!TypeError,!TypeError,!TypeError,!TypeError,!TypeError,!TypeError;44,5,!TypeError,!TypeError,6,!TypeError,!TypeError,!TypeError,!TypeError;true,true,true,true,true,true,true,true,true
    order: arg,TypeError,TypeError,arg,TypeError,arg,TypeError,get,arg,arg,arg,TypeError,TypeError,arg,TypeError,arg,TypeError,get,arg,arg,arg,TypeError,TypeError,arg,TypeError,arg,TypeError,get,arg,arg,arg,TypeError,TypeError,arg,TypeError,arg,TypeError,get,arg,arg,arg,TypeError,TypeError,arg,TypeError,arg,TypeError,get,arg,arg
    arguments that change the method of strings: 98,new,new,99,!TypeError,97
    arguments that change the method of arrays: 2,new,new,3,own,own,4,!TypeError,4
    arguments that change the receiver: a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz abc111zz abcd111zz a111zz ab111zz
    getters on prototypes: g1abc,g1abcbcstring,string
    arguments that collect garbage: 523456783*90
    branch 0: 39 6 18 0*2 18 6 12 36 30 42 24*2 42 30 36 60 54 66 48*2 66 54 60 84 78 90 72*2 90 78 84 108 102 114 96*2 114 102 108 132 126 138 120*2 138 126 132 156 150 162 144*2 162 150 156 180 174 186 168*2 186 174 180 204 198 210 192*2 210 198 204 228 222 234 216*2 234 222 228 252 246 258 240*2 258 246 252 276 270
    branch 1: 21 12*5 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2 0 15*2
    branch 2: 11 5 8 7 9 8 11 10 13 12 15 14 17 16 19 18 21 20 23 22 25 24 27 26 29 28 31 30 33 32 35 34 37 36 39 38 41 40 43 42 45 44 47 46 49 48 51 50 53 52 55 54 57 56 59 58 61 60 63 62 65 64 67 66 69 68 71 70 73 72 75 74 77 76 79 78 81 80 83 82 85 84 87 86 89 88 91 90 93 92
    branch 3: 4*2 7 6 9 8 11 10 13 12 15 14 17 16 19 18 21 20 23 22 25 24 27 26 29 28 31 30 33 32 35 34 37 36 39 38 41 40 43 42 45 44 47 46 49 48 51 50 53 52 55 54 57 56 59 58 61 60 63 62 65 64 67 66 69 68 71 70 73 72 75 74 77 76 79 78 81 80 83 82 85 84 87 86 89 88 91 90 93 92
    branch 4: 5 3*3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64 65 66 67 68 69 70 71 72 73 74 75 76 77 78 79 80 81 82 83 84 85 86 87 88 89
    branch 5: 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15 4 15 4 18 4 15
    branch 6: 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 24 27 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11 8 11
    branch 7: 12 18 0 6 36 42 24 30 60 66 48 54 84 90 72 78 108 114 96 102 132 138 120 126 156 162 144 150 180 186 168 174 204 210 192 198 228 234 216 222 252 258 240 246 276 282 264 270 300 306 288 294 324 330 312 318 348 354 336 342 372 378 360 366 396 402 384 390 420 426 408 414 444 450 432 438 468 474 456 462 492 498 480 486 516 522 504 510 540 546
    branch 8: 3 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9 18 9
    branch 9: 3 8 0 6 8 21 6 8 30 6 8 27 6 8 36 6 8 57 6 8 66 6 8 63 6 8 72 6 8 93 6 8 102 6 8 99 6 8 108 6 8 129 6 8 138 6 8 135 6 8 144 6 8 165 6 8 174 6 8 171 6 8 180 6 8 201 6 8 210 6 8 207 6 8 216 6 8 237 6 8 246 6 8 243 6 8 252 6 8 273
    """#

@Suite("Method Reads")
struct MethodReadTests {
    @Test("methods that are read before their arguments match Node.js",
          arguments: ["interpreter", "mapped image", "debugger statements", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(methodReadScript, moduleName: "reads.js", debugStatements: mode == "debugger statements")
        let linked = mode == "linked AOT with UBSan"
        let aotLib = linked || mode == "AOT with UBSan"
            ? try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(linked: linked), ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "reads.js")
                : try vm.loadModule(bytecode, sourceURL: "reads.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), methodReadExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("AOT code finds methods of strings and arrays inline before arguments with side effects", arguments: [
        "text.charCodeAt(i++)", "text.slice(f(i))", "list.push(f(i))", "list.push(i > 3 ? 1 : 2)", "list.indexOf(i || 2)",
    ])
    func inlineLookup(call: String) throws {
        let source = "'use strict'; function run(text, list, f, i) { return [\(call)]; } run('abc', [1], (x) => x, 1);"
        let code = try AOTEmitter.emitCModule(JSCompiler.compile(source, moduleName: "reads.js"))
        #expect(code.contains("ch_aot_find_builtin_method(") || code.contains("ch_aot_find_method_"), "\(call)")
    }

    @Test("AOT code knows the function of a call with a branch in the arguments", arguments: [
        ("f", "f(i % 2, 1)", "f(i % 2 ? 1 : 2, 1)"), ("f", "f(i, 1)", "f(i || 3, i && 2)"), ("m", "o.m(i)", "o.m(i > 3 ? 1 : 2)"),
        ("C", "new C(i).v", "new C(i > 3 ? 1 : 2).v"),
    ])
    func callsWithBranches(callee: String, plain: String, branch: String) throws {
        // More than 32 functions: a smaller module tries all of its small functions at each call.
        let filler = (0 ..< 40).map { "function filler\($0)(a) { return [a, \($0)]; }" }.joined(separator: "\n")
        for call in [plain, branch] {
            let bytecode = try JSCompiler.compile("""
                (function () {
                \(filler)
                function f(a, b) { return a + b; }
                class C { constructor(v) { this.v = v; } }
                const o = { m(a) { return a * 2; } };
                function run(i) { return \(call); }
                run(1);
                })();
                """, moduleName: "reads.js")
            let code = try AOTEmitter.emitCModule(bytecode)
            let id = try #require(bytecode.functions.firstIndex { $0.name == callee })
            // The inline form of the function as a normal function or as a constructor.
            #expect(code.contains("(chamois_aot_inl_\(id)(vm, ") || code.contains("(chamois_aot_inlctor_\(id)(vm, "), "\(call)")
        }
    }
}
