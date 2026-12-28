import CChamoisABI
import Chamois
import Testing

// `String.prototype.replace` with a RegExp (`ch_re_find_matches`, `JSVM.replaceRegExpMatches`): functions
// that allocate, throw, or use the RegExp again, `lastIndex`, and strings that are not ASCII, also with
// code points above U+FFFF and lone surrogates. Also `test` and `exec` on such strings. The random
// patterns make one hash of all calls and results. The expected string comes from Node.js.
private let regExpReplaceScript = #"""
    (function () {
    const out = [];
    const str = (v) => typeof v === "string" ? JSON.stringify(v) : Array.isArray(v) ? "[" + v.map(str).join() + "]" : v !== null && typeof v === "object" ? "{" + Object.keys(v).map((k) => k + ":" + str(v[k])).join() + "}" : Object.is(v, -0) ? "-0" : typeof v === "symbol" ? "symbol" : String(v);
    const t = (f) => { try { return str(f()); } catch (e) { return e && e.name || "thrown " + str(e); } };
    const section = (name, list) => { out.push(name + " " + list.map(t).join(" | ")); };
    const junk = (n) => { let s = ""; for (let i = 0; i < n; i++) { s = [i, { i }, "x" + i].join() + s.length; } return s; };
    const log = (list, ret) => (...a) => { list.push(a); return typeof ret === "function" ? ret(...a) : ret; };
    const run = (s, re, ret) => { const calls = []; const r = s.replace(re, log(calls, ret)); return [r, calls, re.lastIndex]; };

    section("basic", [
      () => run("a<b>&c", /[&<>"']/g, (c) => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;" })[c]),
      () => run("plain text", /[&<>"']/g, "x"), () => run("", /x/g, "y"), () => run("", /(?:)/g, "y"), () => run("abc", /(?:)/g, "-"), () => run("abc", /(?:)/, "-"),
      () => run("camelCaseString", /[A-Z]/g, (c) => "-" + c.toLowerCase()), () => run("margin-top-left", /-(.)/g, (_, c) => c.toUpperCase()),
      () => run("aaa", /a/, "b"), () => run("aaa", /a*/g, "b"), () => run("baaac", /a*/g, "<>"), () => run("abcabc", /(b)|(c)/g, (m, b, c, i) => String(b) + c + i),
      () => run("x1y22", /(\d)(\d)?/g, (m, a, b, i, s) => [a, b, i, s.length].join("/")), () => run("/a/b/", /\/([^]*?)\//, (m, a) => a + a),
      () => run("The Cat", /the|cat/gi, (m) => m.length), () => run("  trim  ", /^\s+|\s+$/g, ""), () => run("a\nb\nc", /^/gm, "> "), () => run("ab", /b$/, () => "$&$1$$"),
      () => "abab".replaceAll(/a/g, (m, i) => i), () => "abab".replaceAll(/a/, () => 1), () => run("k=v;k2=v2", /(\w+)=(\w+)/g, (m, k, v) => v + "=" + k),
    ]);

    section("results", [
      () => run("aaaaaaa", /a/g, (() => { const v = [1, null, undefined, true, 1.5, { toString: () => "obj" }, ["p", "q"]]; let i = 0; return () => v[i++]; })()),
      () => "a".replace(/a/, () => Symbol("s")), () => "a".replace(/a/, () => 10n), () => "a".replace(/a/, () => ({ toString() { throw new RangeError("r"); } })),
      () => "a".replace(/a/, () => ({ toString: () => ({}), valueOf: () => 7 })), () => "a".replace(/a/, () => -0), () => "abc".replace(/b/, () => "é"), () => "abc".replace(/b/, () => "😀"), () => "aé".replace(/a/, () => "\ud83d"),
      () => "x\ude00".replace(/x/, () => "\ud83d") === "😀", () => "\ud83dx".replace(/x/, () => "\ude00").length, () => "abab".replace(/a|b/g, (c) => c === "a" ? "\ud83d" : "\ude00") === "😀😀",
      () => "aXb".replace(/X/, () => ""), () => "X".replace(/X/, () => ""), () => "a".replace(/a/, function () { "use strict"; return String(this); }), () => "a".replace(/a/, function () { return arguments.length + typeof this; }),
    ]);

    section("callables", [
      () => "a1".replace(/\d/, String), () => "a1b2".replace(/\d/g, Number), () => "a1".replace(/\d/, Math.max), () => "abc".replace(/b/, ((p, m) => p + m).bind(null, "p")), () => "abc".replace(/b/, new Proxy(() => "px", {})),
      () => "abc".replace(/b/, class A {}), () => "abc".replace(/z/, class A {}), () => str("abc".replace(/b/, function* () {})), () => "abc".replace(/b/, async () => 1), () => "abc".replace(/b/, Array), () => "abc".replace(/b/, function (a, b, c, d) { return [a, b, c, d].join(); }),
      () => "abc".replace(/b/, (...r) => r.length), () => "abc".replace(/(a)(b)(c)/, () => 1), () => "abcdefghij".replace(/(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)/, (...a) => a.reverse().join()), () => "abc".replace(/b/, (m, i = 9, s = 8, u = 7) => [m, i, s, u].join()),
    ]);

    section("lastIndex", [
      () => { const re = /a/g; re.lastIndex = 2; return run("aaa", re, "b"); }, () => { const re = /a/y; re.lastIndex = 1; return [run("aab", re, "x"), run("aab", re, "x"), run("aab", re, "x")]; },
      () => { const re = /a/gy; re.lastIndex = 1; return run("aaba", re, "x"); }, () => { const re = /a/y; re.lastIndex = 9; return run("aa", re, "x"); }, () => { const re = /a/; re.lastIndex = 1; return run("aa", re, "x"); },
      () => { const re = /a/; re.lastIndex = "7"; return run("aa", re, "x"); }, () => { const re = /a/y; re.lastIndex = "1"; return run("aab", re, "x"); }, () => { const re = /a/y; re.lastIndex = 1.9; return run("aab", re, "x"); }, () => { const re = /a/y; re.lastIndex = -3; return run("aab", re, "x"); }, () => { const re = /a/y; re.lastIndex = NaN; return run("aab", re, "x"); },
      () => { const re = /a/g; return ["aaa".replace(re, () => re.lastIndex++), re.lastIndex]; }, () => { const re = /a/y; return ["aaa".replace(re, () => (re.lastIndex = 5)), re.lastIndex]; }, () => { const re = /é/y; re.lastIndex = 1; return run("éé", re, "x"); }, () => { const re = /é/y; return run("ééa", re, "x"); },
      () => { const re = Object.freeze(/a/g); return "a".replace(re, () => "b"); }, () => { const re = Object.freeze(/z/y); return "a".replace(re, () => "b"); }, () => { const re = /a/g; Object.defineProperty(re, "lastIndex", { writable: false, value: 0 }); return "a".replace(re, () => "b"); },
      () => { const re = /z/g; re.lastIndex = 4; "abc".replace(re, () => 1); return re.lastIndex; }, () => { const re = /z/; re.lastIndex = 4; "abc".replace(re, () => 1); return re.lastIndex; }, () => { const re = /z/y; re.lastIndex = { valueOf() { return 1; } }; return ["azz".replace(re, () => 1), re.lastIndex]; },
    ]);

    section("nested", [
      () => { const re = /\w/g; return "abc".replace(re, (c) => "xy".replace(re, (d) => c + d)); }, () => { const re = /(\d)(\d)/g; return "12 34 56".replace(re, (m, a, b) => { re.exec("78"); return b + a + "9".replace(/\d/g, (d) => +d + 1); }); },
      () => { const f = (n) => "ab".replace(/b/, (m) => n === 0 ? "!" : f(n - 1)); return f(12); }, () => { const f = (n) => "b".replace(/b/, () => f(n + 1)); f(0); }, () => { let n = 0; try { "aaa".replace(/a/g, () => { if (++n === 2) throw new TypeError("t"); return ""; }); } catch (e) { return e.message + n; } },
      () => { const re = /a/g; let r = "a a a a".replace(re, (m, i) => { re.compile && re.compile("b", "g"); return i; }); return [r, re.source]; }, () => { const l = []; for (let i = 0; i < 40; i++) l.push("k" + i + "=v".replace(new RegExp("[" + String.fromCharCode(97 + i % 26) + "-z]", i % 2 ? "g" : ""), (m) => m + i)); return l.join().length + l[21] + l[39]; },
      () => { let s = "x".repeat(50) + "<" + "y".repeat(50) + ">"; for (let i = 0; i < 5; i++) s = s.replace(/[<>]/g, (c) => c + junk(6).length + c.charCodeAt()); return s; }, () => { const parts = []; "p1 p2 p3 p4 p5 p6".replace(/(\w)(\d)/g, (...a) => { junk(5); parts.push(a); return ""; }); return parts; },
      () => { let s = ""; for (let i = 0; i < 30; i++) s += "<" + i + ">"; return s.replace(/<(\d+)>/g, (m, d) => +d % 7 ? "" : d + ","); }, () => { const s = "ab".repeat(300); let n = 0; const r = s.replace(/a|b/g, (c, i) => { n += i; return c === "a" ? "" : "c"; }); return [r.length, n]; },
    ]);

    section("text", [
      () => run("é<ü>", /[<>]/g, (c, i) => i), () => run("naïve café", /\w+/g, (m) => m.toUpperCase()), () => run("naïve café", /[ïé]/g, (m) => m.charCodeAt()), () => run("日本<語>", /<(.)>/g, (m, c, i) => c + i), () => run("éa", /(?:)/g, "-"), () => run("日本", /./g, (c) => "(" + c + ")"), () => run("ÀÉ", /[^a-z]/gi, (c) => c.toLowerCase()),
      () => run("😀<b>", /[<>]/g, (c, i) => i), () => run("a😀b", /./g, "."), () => run("a😀b", /(?:)/g, "-"), () => run("a😀b", /[^a]/g, (c) => c.length), () => run("a😀b", /./gu, (c) => c.length), () => run("a😀b", /(?:)/gu, "-"), () => run("a😀b", /b/, (c, i) => i), () => run("x😀y😀z", /[xyz]/g, (c, i) => i), () => run("😀", /\ud83d/g, "h"), () => run("😀", /\ude00/, "l"),
      () => run("\ud83dx\ude00", /x/, ""), () => run("\ud83dx\ude00", /[^x]/g, (c) => c.charCodeAt().toString(16)), () => run("é\u2028b", /^b/gm, "c"), () => run("é b\u00a0c\ufeffd", /\s/g, "_"), () => run("éb", /b$/, "c"), () => run("ab é", /\b/g, "|"), () => run("éé", /\W/g, (m, i) => i), () => run("ſK", /s|k/gi, "x"), () => run("ſK", /s|k/giu, "x"),
      () => run("k: é, l: ü", /(\w): (.)/g, (m, k, v, i) => v + k + i), () => run("<é><ü>", /<([^]*?)>/g, (m, a, i) => a + i), () => run("日本語テキスト", /本(語)(x)?/, (m, a, b, i) => a + b + i), () => run("é\u0301", /\u0301/g, ""), () => run("\0é\0", /\0/g, "0"),
    ]);

    section("other", [
      () => "a-b".replace(/(?<l>a)-(?<r>b)/, (...a) => str(a)), () => "a-b".replace(/(?<l>a)|(?<r>b)/g, (...a) => str(a.at(-1))), () => "aXbX".replace(/(?<=a)X/g, (m, i) => i), () => "aXbX".replace(/(?<!a)X/g, (m, i) => i), () => "éXbX".replace(/(?<=é)X/g, (m, i) => i), () => "abcabc".replace(/(a)(?=b)/g, (m, a, i) => a + i), () => "aabb".replace(/(.)\1/g, (m, c) => c), () => "ééüü".replace(/(.)\1/g, (m, c, i) => c + i),
      () => String.prototype.replace.call(12321, /2/g, (c, i) => i), () => String.prototype.replace.call({ toString: () => "obj" }, /b/, () => 1), () => String.prototype.replace.call(null, /b/, () => 1), () => String.prototype.replace.call(Symbol("a"), /b/, () => 1), () => RegExp.prototype[Symbol.replace].call(/b/g, "abcb", (m, i) => i), () => /b/[Symbol.replace]("abc", () => "x"), () => /1/g[Symbol.replace](121, (m, i) => i), () => /u/g[Symbol.replace](undefined, () => "x"),
      () => { class R extends RegExp { exec(s) { const m = super.exec(s); if (m) m[0] = m[0] + "!"; return m; } } return "aXbX".replace(new R("X"), (m) => m); }, () => { const re = /a/g; re.exec = () => null; return "aaa".replace(re, () => 1); }, () => { const re = /a/g; re.flags; Object.defineProperty(re, "flags", { value: "" }); return "aaa".replace(re, () => 1); }, () => { const re = /a/; re[Symbol.replace] = () => "own"; return "a".replace(re, () => 1); },
      () => { const o = { [Symbol.replace]: (s, r) => s + typeof r }; return "a".replace(o, () => 1); }, () => "a.b.c".replace(".", (m, i, s) => m + i + s), () => "abc".replace("z", () => 1), () => "a.b.c".replaceAll(".", (m, i, s) => m + i),
    ]);

    const TRIM = /^\s+|\s+$/g;
    section("strings", [
      () => ["\u00a0x\u00a0", "\u3000 \u2003é \ufeff", "é", "  é", "é  ", "\u00a0", "\u00a0 \u2028", "😀 ", " 😀", "\u00a0😀\u00a0", "\ud83d ", "日本"].map((s) => s.replace(TRIM, "")),
      () => ["ééaéé", "é😀a😀", "a", "éa"].map((s) => s.replace(/^[^a]+|[^a]+$/g, "")), () => "éaé".replace(/^[a]*|[a]*$/g, ""), () => "\u00a0 x \u00a0".replace(/^\s+|[ \t\n\v\f\r]+$/g, ""),
      () => ["éx".replace(/[^a]x/g, "_"), "éxbx".replace(/[^a]x/g, "_"), "éx1".replace(/.x\d/g, "_"), "日 b".replace(/\W b/g, "_"), "é1é".replace(/\D1/g, "_"), "a\u00a0b".replace(/\sb/g, "_"), "éx".replace(/[^\0-`b-\x7f]x/, "_")],
      () => ["éaxé".replace(/x*/g, "-"), "éabé".replace(/ab|b/g, "_"), "éabé".replace(/(a)(b)/g, "$2$1"), "éaab".replace(/a*$|b/g, "-"), "é\nab".replace(/ab$/g, "-"), "éa".replaceAll(/a/g, "$`|$'")],
      () => ["a😀b".replace(/[^a]/g, "_"), "a😀b".replace(/./g, "_"), "a😀b".replace(/(?:)/g, "_"), "a😀b".replace(/[^\w]+/g, "_"), "a😀b".replace(/(.)/g, "$1,"), "a😀b😀".replace(/(\w)(x)?/g, "[$1$2$3$$$&$`]"), "a😀b".replace(/\ud83d/g, "x"), "a😀b".replace(/\ude00/, "$'")],
      () => { const re = /é/y; re.lastIndex = 1; const r = ["éé😀".replace(re, "x"), re.lastIndex]; re.lastIndex = 5; return [...r, "éé".replace(re, "x"), re.lastIndex]; }, () => /[^a]/g[Symbol.replace]("a😀", "é"), () => "Zürich, Łódź".replace(/[^\w ]/g, "_"), () => "naïve \"x\" & <y>".replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/"/g, "&quot;"),
    ]);

    section("test and exec", [
      () => ["é", "é1", "😀1", "1😀", "", "日本", "\ud83d", "a1é"].map((s) => [/\d/.test(s), /[^\d]/.test(s), /\d$/.test(s), /^\W/.test(s), /é?\d/.test(s), /\d+/.exec(s), /(\w)(\d)/.exec(s), /./.exec(s), /\s|\d/i.test(s)]),
      () => { const re = /\d/g, r = []; for (const s of ["é1é2", "é", "é1"]) for (let i = 0; i < 3; i++) r.push(re.test(s), re.lastIndex); return r; }, () => { const re = /é/y; return [re.test("éa"), re.lastIndex, re.test("éa"), re.lastIndex, re.exec("aé"), re.lastIndex]; },
      () => { const re = /x/g; re.lastIndex = 3; return [re.exec("é"), re.lastIndex, re.test("éx"), re.lastIndex, re.exec("éx"), re.lastIndex]; }, () => { const re = Object.freeze(/x/g); return re.test("é"); }, () => { const re = Object.freeze(/x/); return [re.test("é"), re.test("éx")]; },
    ]);

    // Random patterns against short strings. All calls of the function go into one hash.
    let seed = 12345;
    const rnd = (n) => (seed = (seed * 1103515245 + 12345) & 0x7fffffff, (seed >> 8) % n);
    const pick = (l) => l[rnd(l.length)];
    const atom = (d, wide) => { const k = rnd(d > 0 ? 9 : 5); return k < 2 ? pick("abc1") : k === 2 ? pick(["[ab]", "[^a]", "\\d", "\\w", ".", "[b-c1]"]) : k === 3 ? (wide ? pick(wide) : pick(["\\W", "-", "\\s"])) : k === 4 ? pick(["\\b", "^", "$", "a", "b"]) : k < 7 ? "(" + alt(d - 1, wide) + ")" : k === 7 ? "(?:" + alt(d - 1, wide) + ")" : pick(["(?=", "(?!"]) + seq(d - 1, wide) + ")"; };
    const seq = (d, wide) => { let s = ""; for (let i = 1 + rnd(3); i > 0; i--) { const a = atom(d, wide); s += a; if (!/^(\\b|\^|\$|\(\?[=!].*)$/.test(a) && a.length < 8 && rnd(3) === 0) s += pick(["*", "+", "?", "{1,2}", "+?", "*?"]); } return s; };
    const alt = (d, wide) => rnd(3) === 0 ? seq(d, wide) + "|" + seq(d, wide) : seq(d, wide);
    for (const [name, letters, wide] of [["ascii", ["a", "b", "c", "1", "-", " ", "ab", "\n"], null], ["bmp", ["a", "b", "é", "1", "ü", "-", "日", "ab"], ["é", "[éb]", "[^é]", "\\u00fc", "\\W"]], ["astral", ["a", "b", "é", "1", "😀", "-", "\ud83d", "\ude00"], ["\\u00e9", "[\\u00e9b]", "\\ud83d", "\\ude00", "\\W"]]]) {
      let hash = 0, calls = 0, same = 0;
      const add = (v) => { const s = str(v); for (let i = 0; i < s.length; i++) hash = (hash * 31 + s.charCodeAt(i)) | 0; };
      for (let i = 0; i < 130; i++) {
        const src = alt(2, wide), flags = pick(["g", "g", "g", "", name === "astral" ? "g" : "gi", "gm", "y"]);
        const re = new RegExp(src, flags);
        for (let j = 0; j < 3; j++) {
          let s = ""; for (let n = rnd(9); n > 0; n--) s += pick(letters);
          if (re.sticky && name === "ascii") re.lastIndex = rnd(4); else re.lastIndex = 0;
          const r = s.replace(re, (...a) => { calls++; add(a.slice(0, -1)); return pick(["", "x", "é", "<" + a[0] + ">", calls, "\ud83d"]); });
          if (r === s) same++;
          add([r, re.lastIndex]);
          re.lastIndex = 0;
          add([re.test(s), re.lastIndex, re.exec(s), re.lastIndex]);
          re.lastIndex = 0;
          add([s.replace(re, "_"), re.lastIndex, s.replace(re, "<$1$&>"), re.lastIndex]);
        }
      }
      out.push(name + " " + [hash, calls, same].join());
    }
    return out.join("\n");
    })()
    """#

private let regExpReplaceExpected = #"""
    basic ["a&lt;b&gt;&amp;c",[["<",1,"a<b>&c"],[">",3,"a<b>&c"],["&",4,"a<b>&c"]],0] | ["plain text",[],0] | ["",[],0] | ["y",[["",0,""]],0] | ["-a-b-c-",[["",0,"abc"],["",1,"abc"],["",2,"abc"],["",3,"abc"]],0] | ["-abc",[["",0,"abc"]],0] | ["camel-case-string",[["C",5,"camelCaseString"],["S",9,"camelCaseString"]],0] | ["marginTopLeft",[["-t","t",6,"margin-top-left"],["-l","l",10,"margin-top-left"]],0] | ["baa",[["a",0,"aaa"]],0] | ["bb",[["aaa",0,"aaa"],["",3,"aaa"]],0] | ["<>b<><>c<>",[["",0,"baaac"],["aaa",1,"baaac"],["",4,"baaac"],["",5,"baaac"]],0] | ["abundefined1undefinedc2abundefined4undefinedc5",[["b","b",undefined,1,"abcabc"],["c",undefined,"c",2,"abcabc"],["b","b",undefined,4,"abcabc"],["c",undefined,"c",5,"abcabc"]],0] | ["x1//1/5y2/2/3/5",[["1","1",undefined,1,"x1y22"],["22","2","2",3,"x1y22"]],0] | ["aab/",[["/a/","a",0,"/a/b/"]],0] | ["3 3",[["The",0,"The Cat"],["Cat",4,"The Cat"]],0] | ["trim",[["  ",0,"  trim  "],["  ",6,"  trim  "]],0] | ["> a\n> b\n> c",[["",0,"a\nb\nc"],["",2,"a\nb\nc"],["",4,"a\nb\nc"]],0] | ["a$&$1$$",[["b",1,"ab"]],0] | "0b2b" | TypeError | ["v=k;v2=k2",[["k=v","k","v",0,"k=v;k2=v2"],["k2=v2","k2","v2",4,"k=v;k2=v2"]],0]
    results ["1nullundefinedtrue1.5objp,q",[["a",0,"aaaaaaa"],["a",1,"aaaaaaa"],["a",2,"aaaaaaa"],["a",3,"aaaaaaa"],["a",4,"aaaaaaa"],["a",5,"aaaaaaa"],["a",6,"aaaaaaa"]],0] | TypeError | "10" | RangeError | "7" | "0" | "aéc" | "a😀c" | "\ud83dé" | true | 2 | true | "ab" | "" | "undefined" | "3object"
    callables "a1" | "a1b2" | "aNaN" | "apbc" | "apxc" | TypeError | "abc" | "\"a[object Generator]c\"" | "a[object Promise]c" | "ab,1,abcc" | "ab,1,abc,c" | "a3c" | "1" | "abcdefghij,0,j,i,h,g,f,e,d,c,b,a,abcdefghij" | "ab,1,abc,7c"
    lastIndex ["bbb",[["a",0,"aaa"],["a",1,"aaa"],["a",2,"aaa"]],0] | [["axb",[["a",1,"aab"]],2],["aab",[],0],["xab",[["a",0,"aab"]],1]] | ["xxba",[["a",0,"aaba"],["a",1,"aaba"]],0] | ["aa",[],0] | ["xa",[["a",0,"aa"]],1] | ["xa",[["a",0,"aa"]],"7"] | ["axb",[["a",1,"aab"]],2] | ["axb",[["a",1,"aab"]],2] | ["xab",[["a",0,"aab"]],1] | ["xab",[["a",0,"aab"]],1] | ["012",3] | ["5aa",5] | ["éx",[["é",1,"éé"]],2] | ["xéa",[["é",0,"ééa"]],1] | TypeError | TypeError | TypeError | 0 | 4 | ["a1z",2]
    nested "axaybxbycxcy" | "2110 4310 6510" | "aaaaaaaaaaaaa!" | RangeError | "t2" | ["0 2 4 6","b"] | "291k21=v21k39=v39" | "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx<22602260226022602260yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy>22622262226222622262" | [["p1","p","1",0,"p1 p2 p3 p4 p5 p6"],["p2","p","2",3,"p1 p2 p3 p4 p5 p6"],["p3","p","3",6,"p1 p2 p3 p4 p5 p6"],["p4","p","4",9,"p1 p2 p3 p4 p5 p6"],["p5","p","5",12,"p1 p2 p3 p4 p5 p6"],["p6","p","6",15,"p1 p2 p3 p4 p5 p6"]] | "0,7,14,21,28," | [300,179700]
    text ["é1ü3",[["<",1,"é<ü>"],[">",3,"é<ü>"]],0] | ["NAïVE CAFé",[["na",0,"naïve café"],["ve",3,"naïve café"],["caf",6,"naïve café"]],0] | ["na239ve caf233",[["ï",2,"naïve café"],["é",9,"naïve café"]],0] | ["日本語2",[["<語>","語",2,"日本<語>"]],0] | ["-é-a-",[["",0,"éa"],["",1,"éa"],["",2,"éa"]],0] | ["(日)(本)",[["日",0,"日本"],["本",1,"日本"]],0] | ["àé",[["À",0,"ÀÉ"],["É",1,"ÀÉ"]],0] | ["😀2b4",[["<",2,"😀<b>"],[">",4,"😀<b>"]],0] | ["....",[["a",0,"a😀b"],["\ud83d",1,"a😀b"],["\ude00",2,"a😀b"],["b",3,"a😀b"]],0] | ["-a-\ud83d-\ude00-b-",[["",0,"a😀b"],["",1,"a😀b"],["",2,"a😀b"],["",3,"a😀b"],["",4,"a😀b"]],0] | ["a111",[["\ud83d",1,"a😀b"],["\ude00",2,"a😀b"],["b",3,"a😀b"]],0] | ["121",[["a",0,"a😀b"],["😀",1,"a😀b"],["b",3,"a😀b"]],0] | ["-a-😀-b-",[["",0,"a😀b"],["",1,"a😀b"],["",3,"a😀b"],["",4,"a😀b"]],0] | ["a😀3",[["b",3,"a😀b"]],0] | ["0😀3😀6",[["x",0,"x😀y😀z"],["y",3,"x😀y😀z"],["z",6,"x😀y😀z"]],0] | ["h\ude00",[["\ud83d",0,"😀"]],0] | ["\ud83dl",[["\ude00",1,"😀"]],0] | ["😀",[["x",1,"\ud83dx\ude00"]],0] | ["d83dxde00",[["\ud83d",0,"\ud83dx\ude00"],["\ude00",2,"\ud83dx\ude00"]],0] | ["é c",[["b",2,"é b"]],0] | ["é_b_c_d",[[" ",1,"é b c﻿d"],[" ",3,"é b c﻿d"],["﻿",5,"é b c﻿d"]],0] | ["éc",[["b",1,"éb"]],0] | ["|ab| é",[["",0,"ab é"],["",2,"ab é"]],0] | ["01",[["é",0,"éé"],["é",1,"éé"]],0] | ["ſx",[["K",1,"ſK"]],0] | ["xx",[["ſ",0,"ſK"],["K",1,"ſK"]],0] | ["ék0, ül6",[["k: é","k","é",0,"k: é, l: ü"],["l: ü","l","ü",6,"k: é, l: ü"]],0] | ["é0ü3",[["<é>","é",0,"<é><ü>"],["<ü>","ü",3,"<é><ü>"]],0] | ["日語undefined1テキスト",[["本語","語",undefined,1,"日本語テキスト"]],0] | ["é",[["́",1,"é́"]],0] | ["0é0",[["\u0000",0,"\u0000é\u0000"],["\u0000",2,"\u0000é\u0000"]],0]
    other "[\"a-b\",\"a\",\"b\",0,\"a-b\",{l:\"a\",r:\"b\"}]" | "{l:\"a\",r:undefined}-{l:undefined,r:\"b\"}" | "a1bX" | "aXb3" | "é1bX" | "a0bca3bc" | "ab" | "é0ü2" | "11331" | "o1j" | TypeError | TypeError | "a1c3" | "axc" | "022" | "xndefined" | "aX!X" | "aaa" | "1aa" | "own" | "afunction" | "a.1a.b.cb.c" | "abc" | "a.1b.3c"
    strings ["x","é","é","é","é","","","😀","😀","😀","\ud83d","日本"] | ["a","a","a","a"] | "éaé" | "x  " | ["_","__","_","_","_é","a_","_"] | ["-é-a--é-","é_é","ébaé","éaa--","é\n-","éé|"] | ["a___","____","_a_\ud83d_\ude00_b_","a_b","a,\ud83d,\ude00,b,","[a$3$a]😀[b$3$ba😀]😀","ax\ude00b","a\ud83dbb"] | ["éx😀",2,"éé",0] | "aéé" | "Z_rich_ __d_" | "naïve &quot;x&quot; &amp; &lt;y>"
    test and exec [[false,true,false,true,false,null,null,["é"],false],[true,true,true,true,true,["1"],null,["é"],true],[true,true,true,true,true,["1"],null,["\ud83d"],true],[true,true,false,false,true,["1"],null,["1"],true],[false,false,false,false,false,null,null,null,false],[false,true,false,true,false,null,null,["日"],false],[false,true,false,true,false,null,null,["\ud83d"],false],[true,true,false,false,true,["1"],["a1","a","1"],["a"],true]] | [true,2,true,4,false,0,false,0,false,0,false,0,true,2,false,0,true,2] | [true,1,false,0,null,0] | [null,0,true,2,null,0] | TypeError | [false,true]
    ascii 62260735,366,260
    bmp 462287908,268,269
    astral 2143510837,294,293
    """#

@Suite("RegExp Replace")
struct RegExpReplaceTests {
    @Test("replace with functions and strings (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(regExpReplaceScript, moduleName: "regexpreplace.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "regexpreplace.js")
                    : try vm.loadModule(bytecode, sourceURL: "regexpreplace.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), regExpReplaceExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
