import CChamoisABI
import Chamois
import Foundation
import Testing

// `Array.prototype.sort`, `toSorted`, and the typed array `sort` and `toSorted` (ArraySort.swift).
// The expected strings are the output of Node.js for the same script. `sortChecks(true)` uses
// small arrays, for the runs where each allocation starts a GC.

private let sortChecksScript = #"""
    function sortChecks(small) {
    const out = [];
    function log(name, v) { out.push(name + ": " + v); }
    let seed = 12345;
    function rnd() { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed; }
    function hash(a) { let h = 0; for (let i = 0; i < a.length; i++) { const s = String(a[i]); for (let j = 0; j < s.length; j++) h = (h * 31 + s.charCodeAt(j)) | 0; h = (h * 31 + 44) | 0; } return h; }
    function isSorted(a, cmp) { for (let i = 1; i < a.length; i++) if (cmp(a[i - 1], a[i]) > 0) return false; return true; }
    const num = (x, y) => x - y;

    // 1. Sizes and shapes with a comparator: the result must equal a reference insertion-free check.
    const sizes = small ? [0, 1, 2, 3, 4, 5, 7, 8, 16, 17, 31, 32, 33, 63, 64, 65, 100, 129, 257] : [0, 1, 2, 3, 4, 5, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65, 100, 127, 128, 129, 255, 256, 257, 1000, 1023, 1024, 1025, 4097, 10000, 65537, 100000];
    const shapes = {
      random: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(rnd() % 1000003); return a; },
      fewValues: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(rnd() % 7); return a; },
      sorted: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(i); return a; },
      reversed: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(n - i); return a; },
      equal: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(5); return a; },
      sawtooth: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(i % 37); return a; },
      organ: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(i < n / 2 ? i : n - i); return a; },
      sortedTail: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(i); for (let i = 0; i < Math.min(10, n); i++) a[n - 1 - i] = rnd() % (n + 1); return a; },
      blocks: (n) => { const a = []; for (let i = 0; i < n; i++) a.push(((i / 50) | 0) % 2 ? i : -i); return a; },
      doubles: (n) => { const a = []; for (let i = 0; i < n; i++) a.push((rnd() % 100003) / 7); return a; },
    };
    for (const sname in shapes) {
      let h = 0, ok = true;
      for (const n of sizes) {
        const a = shapes[sname](n);
        const sum0 = a.reduce((s, x) => s + x, 0);
        a.sort(num);
        if (!isSorted(a, num) || a.length !== n) ok = false;
        const sum1 = a.reduce((s, x) => s + x, 0);
        if (Math.abs(sum0 - sum1) > 1e-6 * Math.abs(sum0)) ok = false;
        h = (h * 31 + hash(a)) | 0;
      }
      log("cmp " + sname, ok + " " + h);
    }

    // 2. Stability: sort objects by a key with few values, check the original order within a key.
    for (const n of small ? [2, 10, 33, 64, 65, 200] : [2, 10, 33, 64, 65, 500, 5000, 70000]) {
      for (const mod of [1, 2, 3, 10, 1000]) {
        const a = []; for (let i = 0; i < n; i++) a.push({ k: rnd() % mod, i });
        a.sort((x, y) => x.k - y.k);
        let ok = true;
        for (let i = 1; i < n; i++) { if (a[i - 1].k > a[i].k || (a[i - 1].k === a[i].k && a[i - 1].i > a[i].i)) ok = false; }
        const b = a.slice().sort((x, y) => y.k - x.k);
        for (let i = 1; i < n; i++) { if (b[i - 1].k < b[i].k || (b[i - 1].k === b[i].k && b[i - 1].i > b[i].i)) ok = false; }
        if (!ok) log("stability n=" + n + " mod=" + mod, "FAILED");
      }
    }
    log("stability", "done");

    // 3. Default order.
    log("default numbers", [10, 9, 1, 100, 25, -1, -10, 0, 1e21, 1.5, NaN, Infinity, -Infinity, -0].sort().join("|"));
    log("default mixed", [3, "3", true, null, "b", "a", 10n, 2n, "true", false, "null", 1, "1", 1.0, "10"].sort().map((x) => typeof x + ":" + String(x)).join("|"));
    log("default undefined and holes", JSON.stringify([3, undefined, 1, , 2, undefined, , "x"].sort()) + " " + [3, undefined, 1, , 2].sort().length + " " + (4 in [3, undefined, 1, , 2].sort()) + " " + (3 in [3, undefined, 1, , 2].sort()));
    log("default strings", ["b", "a", "", "ab", "aa", "B", "A", "~", " ", "a\u0000", "a\u0001"].sort().map((s) => JSON.stringify(s)).join("|"));
    const uni = ["é", "e", "z", "中", "😀", "￿", "", "\ud800", "\udc00", "퟿", "\ud83d", "😀x", "\ud83dx", "ﬁ", "𐀀", "􏿿", "￿a", "a😀", "a￿", "a", "a퟿", "\u0080", "߿", "ࠀ", "🤣", "😁"];
    log("default unicode", uni.slice().sort().map((s) => { let r = ""; for (let i = 0; i < s.length; i++) r += s.charCodeAt(i).toString(16) + "."; return r; }).join("|"));
    let uniOk = true;
    for (let i = 0; i < uni.length; i++) for (let j = 0; j < uni.length; j++) {
      const two = [uni[i], uni[j]].sort();
      const want = uni[j] < uni[i] ? uni[j] : uni[i];
      if (two[0] !== want) uniOk = false;
    }
    log("default unicode pairs match <", uniOk);
    {
      const a = []; for (let i = 0; i < (small ? 300 : 30000); i++) a.push(rnd() % 100003);
      const viaDefault = a.slice().sort();
      const viaCmp = a.slice().sort((x, y) => { const sx = String(x), sy = String(y); return sx < sy ? -1 : sx > sy ? 1 : 0; });
      log("default numbers == String compare", viaDefault.join() === viaCmp.join());
      const s = a.map((x) => "k" + x + (x % 3 ? "é" : "😀"));
      const d2 = s.slice().sort(), c2 = s.slice().sort((x, y) => (x < y ? -1 : x > y ? 1 : 0));
      log("default strings == < compare", d2.join() === c2.join());
    }
    {
      // Objects: ToString runs for each comparison. Only the result order is checked.
      const objs = [{ toString() { return "b"; } }, { toString() { return "a"; } }, "c", 1, { valueOf() { return 5; }, toString() { return "0"; } }];
      log("default objects", objs.sort().map(String).join("|"));
      try { [1, Symbol("s"), 2].sort(); log("default symbol", "no error"); } catch (e) { log("default symbol", e.constructor.name); }
      log("default one symbol", [Symbol.iterator].sort().length);
      log("default stable", [{ n: 1, toString() { return "x"; } }, { n: 2, toString() { return "x"; } }, { n: 3, toString() { return "a"; } }].sort().map((o) => o.n).join());
    }

    // 4. Comparator results that are not numbers.
    log("cmp boolean (order is not defined)", [3, 1, 2].sort((a, b) => a > b).slice().sort(num).join());
    log("cmp undefined", [3, 1, 2].sort(() => undefined).join());
    log("cmp null", [3, 1, 2].sort(() => null).join());
    log("cmp NaN", [3, 1, 2].sort(() => NaN).join());
    log("cmp string", [3, 1, 2, 10].sort((a, b) => String(a - b)).join());
    log("cmp object", [3, 1, 2, 10].sort((a, b) => ({ valueOf() { return a - b; } })).join());
    log("cmp bigint throws", (() => { try { [3, 1, 2].sort(() => 1n); return "no error"; } catch (e) { return e.constructor.name; } })());
    log("cmp symbol throws", (() => { try { [3, 1, 2].sort(() => Symbol()); return "no error"; } catch (e) { return e.constructor.name; } })());
    log("cmp Infinity", [3, 1, 2].sort((a, b) => (a < b ? -Infinity : Infinity)).join());

    // 5. Errors and the state of the array after an error.
    {
      const a = [5, 4, 3, 2, 1]; let calls = 0;
      try { a.sort((x, y) => { if (++calls === 3) throw new RangeError("stop"); return x - y; }); } catch (e) { log("throw", e.constructor.name + " " + e.message + " " + a.join()); }
      const big = []; for (let i = 0; i < (small ? 300 : 5000); i++) big.push(rnd() % 1000);
      const copy = big.slice(); calls = 0;
      try { big.sort((x, y) => { if (++calls === (small ? 1500 : 20000)) throw new Error("late"); return x - y; }); } catch (e) { log("throw late", e.message + " " + (big.join() === copy.join())); }
      for (const bad of [1, "x", {}, null, [], true]) { try { [1, 2].sort(bad); log("bad comparator " + typeof bad, "no error"); } catch (e) { log("bad comparator " + typeof bad, e.constructor.name); } }
      class C {}
      try { [2, 1].sort(C); log("class comparator", "no error"); } catch (e) { log("class comparator", e.constructor.name); }
      log("no comparator call for 1 element", (() => { let c = 0; [1].sort(() => { c++; return 0; }); [].sort(() => { c++; return 0; }); return c; })());
    }

    // 6. Comparators that are not plain closures.
    {
      const base = function (dir, x, y) { return dir * (x - y); };
      log("bound comparator", [3, 1, 2, 10].sort(base.bind(null, -1)).join());
      log("native comparator", [3, 1, 2, 10].sort(Math.min).slice().sort(num).join() + " " + [3, 1, 2, 10].sort(Object).length + " " + [3, 1, 2, 10].sort(Math.atan2.bind(null, 0)).length + " " + ["b", "a", "c"].sort(String.prototype.localeCompare.call.bind(String.prototype.localeCompare)).join());
      log("proxy comparator", [3, 1, 2, 10].sort(new Proxy(num, {})).join() + " " + [3, 1, 2, 10].sort(new Proxy(num, { apply(t, th, args) { return args[1] - args[0]; } })).join());
      const self = { f(x, y) { return this === undefined ? x - y : y - x; } };
      log("this is undefined", [3, 1, 2].sort(self.f).join() + " " + [3, 1, 2].sort(function (x, y) { "use strict"; return this === undefined ? x - y : 0; }).join());
      log("sloppy this", [3, 1, 2].sort(function (x, y) { return this === globalThis ? x - y : y - x; }).join());
      log("arguments", [3, 1, 2].sort(function () { return arguments.length === 2 ? arguments[0] - arguments[1] : 0; }).join());
      log("rest and defaults", [3, 1, 2].sort((...r) => r[0] - r[1]).join() + " " + [3, 1, 2].sort((x, y, z = 7) => (z === 7 ? x - y : 0)).join());
      log("generator comparator", [3, 1, 2].sort(function* () {}).join());
      log("async comparator", [3, 1, 2].sort(async (x, y) => x - y).join());
      log("many locals", [3, 1, 2, 9, 4].sort((x, y) => { let a1 = x, a2 = y, a3 = a1 + a2, a4 = a3 * 2, a5 = a4 - a3, a6 = [a5], a7 = { a6 }, a8 = a7.a6[0]; return a1 - a2 + (a8 - a8); }).join());
    }

    // 7. Comparators that change the array or sort again.
    {
      const a = [5, 3, 9, 1, 7, 2, 8]; let once = true;
      a.sort((x, y) => { if (once) { once = false; a.push(100); a[0] = -1; a.length = 3; } return x - y; });
      log("mutation in comparator", a.join() + " len " + a.length);
      const nested = [[3, 1, 2], [9, 8], [5, 4, 6, 0]];
      nested.sort((x, y) => { x.sort(num); y.sort(num); return x[0] - y[0]; });
      log("nested sort", JSON.stringify(nested));
      let depth = 0;
      const maxDeep = 12;
      function deep(n) { const b = [2, 1, 3]; let first = true; b.sort((x, y) => { if (first && n > 0) { first = false; deep(n - 1); } depth = Math.max(depth, maxDeep - n); return x - y; }); return b.join(); }
      log("recursive sort", (() => { try { return deep(maxDeep) + " " + depth; } catch (e) { return e.constructor.name; } })());
      function infinite() { return [2, 1].sort(() => infinite()); }
      log("infinite recursion", (() => { try { infinite(); return "no error"; } catch (e) { return e.constructor.name; } })());
      log("after recursion error", [3, 1, 2].sort(num).join());
    }

    // 8. Garbage in the comparator (moves the values while they are sorted).
    {
      const a = []; for (let i = 0; i < (small ? 150 : 20000); i++) a.push({ v: rnd() % 5000, s: "s" + i });
      let junk = 0;
      a.sort((x, y) => { const t = [x.s + y.s, { p: x }, { q: y }]; junk += t.length; return x.v - y.v; });
      let ok = true; for (let i = 1; i < a.length; i++) if (a[i - 1].v > a[i].v) ok = false;
      const seen = new Set(a.map((o) => o.s));
      log("allocating comparator", ok + " " + seen.size + " " + (junk > 0));
      const strs = []; for (let i = 0; i < (small ? 150 : 20000); i++) strs.push("v" + (rnd() % 100000) + "-" + i);
      strs.sort((x, y) => { const kx = x.split("-")[0], ky = y.split("-")[0]; return kx < ky ? -1 : kx > ky ? 1 : 0; });
      let ok2 = true; for (let i = 1; i < strs.length; i++) if (strs[i - 1].split("-")[0] > strs[i].split("-")[0]) ok2 = false;
      log("string keys with garbage", ok2 + " " + new Set(strs).size);
    }

    // 9. Inconsistent comparators: the result must be a permutation, with no crash.
    {
      const savedSeed = seed;
      for (const f of [() => 1, () => -1, () => 0, (x, y) => (rnd() % 3) - 1, (x, y) => y - x + (rnd() % 5), (x, y) => (x % 2) - (y % 3)]) {
        for (const n of small ? [5, 64, 200] : [5, 64, 1000, 20001]) {
          const a = []; for (let i = 0; i < n; i++) a.push(i);
          a.sort(f);
          const b = a.slice().sort(num); let ok = a.length === n; for (let i = 0; i < n; i++) if (b[i] !== i) ok = false;
          if (!ok) log("inconsistent comparator n=" + n, "NOT A PERMUTATION");
        }
      }
      seed = savedSeed;
      log("inconsistent comparators", "done");
    }

    // 10. Array-likes, sparse arrays, accessors, frozen and proxies.
    {
      const al = { length: 5, 0: "d", 1: "b", 3: "a", 4: undefined };
      Array.prototype.sort.call(al);
      log("array-like", JSON.stringify(al) + " " + Object.keys(al).join());
      const sp = []; sp[100000] = 1; sp[5] = 3; sp[70000] = 2; sp.sort(num);
      log("sparse", sp.slice(0, 4).join() + " " + sp.length + " " + Object.keys(sp).length);
      const order = []; const acc = [3, 1, 2];
      Object.defineProperty(acc, 1, { get() { order.push("get1"); return 1; }, set(v) { order.push("set1=" + v); }, configurable: true, enumerable: true });
      acc.sort(num); log("accessor", order.join());
      try { Object.freeze([2, 1]).sort(); log("frozen", "no error"); } catch (e) { log("frozen", e.constructor.name); }
      const trace = []; const px = new Proxy([3, 1, 2], { get(t, k, r) { if (typeof k === "string") trace.push("get " + k); return Reflect.get(t, k, r); }, set(t, k, v, r) { trace.push("set " + k + "=" + v); return Reflect.set(t, k, v, r); }, has(t, k) { trace.push("has " + String(k)); return Reflect.has(t, k); }, deleteProperty(t, k) { trace.push("del " + k); return Reflect.deleteProperty(t, k); } });
      px.sort(num); log("proxy trace", trace.join(";"));
      log("string object", (() => { try { Array.prototype.sort.call("cba"); return "no error"; } catch (e) { return e.constructor.name; } })());
      log("number receiver", typeof Array.prototype.sort.call(5));
      const hole = [3, , 1, undefined, 2]; Object.prototype[1] = "proto"; hole.sort(); delete Object.prototype[1];
      log("hole with prototype value", JSON.stringify(hole) + " " + Object.keys(hole).join());
    }

    // 11. toSorted.
    {
      const a = [3, undefined, 1, , 2];
      const b = a.toSorted();
      log("toSorted", JSON.stringify(b) + " " + b.length + " " + Object.keys(b).join() + " src " + JSON.stringify(a) + " " + (3 in a));
      log("toSorted cmp", [3, 1, 10, 2].toSorted((x, y) => y - x).join() + " " + ["b", undefined, "a"].toSorted((x, y) => (x < y ? 1 : -1)).join());
      const c = []; for (let i = 0; i < (small ? 300 : 50000); i++) c.push(rnd() % 99991);
      const d = c.toSorted(num); log("toSorted many", isSorted(d, num) + " " + (d !== c) + " " + hash(d) + " " + (hash(c.slice().sort(num)) === hash(d)));
      log("toSorted array-like", JSON.stringify(Array.prototype.toSorted.call({ length: 3, 0: "b", 2: "a" })));
      try { [1].toSorted("x"); log("toSorted bad", "no error"); } catch (e) { log("toSorted bad", e.constructor.name); }
      const st = []; for (let i = 0; i < (small ? 200 : 3000); i++) st.push({ k: i % 4, i });
      const st2 = st.toSorted((x, y) => x.k - y.k); let ok = true; for (let i = 1; i < st2.length; i++) if (st2[i - 1].k === st2[i].k && st2[i - 1].i > st2[i].i) ok = false;
      log("toSorted stable", ok);
    }

    // 12. Typed arrays.
    {
      const f = new Float64Array([3, -0, 0, NaN, -Infinity, 1.5, Infinity, -1, 0, -0, NaN, 2]);
      f.sort(); log("Float64Array default", Array.from(f).map((x) => (Object.is(x, -0) ? "-0" : String(x))).join());
      log("Float32Array", Array.from(new Float32Array([1.5, -2.25, 0, 100, NaN, -0]).sort()).map((x) => (Object.is(x, -0) ? "-0" : String(x))).join());
      for (const T of [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array]) { log(T.name, new T([5, 250, -3, 0, 70000, 1, 128, -129]).sort().join()); }
      log("BigInt64Array", new BigInt64Array([5n, -3n, 0n, 9007199254740993n, -9007199254740993n, 1n]).sort().join());
      log("BigUint64Array", new BigUint64Array([5n, 18446744073709551615n, 0n, 9007199254740993n, 1n]).sort().join());
      log("typed cmp", new Int32Array([5, 3, 9, 1]).sort((x, y) => y - x).join() + " " + new BigInt64Array([5n, 3n, 9n]).sort((x, y) => (x < y ? 1 : x > y ? -1 : 0)).join());
      log("typed toSorted", new Uint8Array([5, 3, 9, 1]).toSorted().join() + " " + new Float64Array([5, 3, 9, 1]).toSorted((x, y) => y - x).join());
      const big = new Float64Array(small ? 300 : 100000); for (let i = 0; i < big.length; i++) big[i] = (rnd() % 1000003) / 3 - 1000;
      const viaArr = Array.from(big).sort(num); big.sort();
      let ok = true; for (let i = 0; i < big.length; i++) if (big[i] !== viaArr[i]) ok = false;
      log("Float64Array many", ok);
      const big2 = new Int32Array(small ? 300 : 100000); for (let i = 0; i < big2.length; i++) big2[i] = rnd() - 1000000000;
      const viaArr2 = Array.from(big2).sort(num); big2.sort((x, y) => x - y);
      ok = true; for (let i = 0; i < big2.length; i++) if (big2[i] !== viaArr2[i]) ok = false;
      log("Int32Array many cmp", ok);
      try { new Int8Array(2).sort("x"); log("typed bad comparator", "no error"); } catch (e) { log("typed bad comparator", e.constructor.name); }
      const sub = new Uint8Array([9, 8, 7, 6, 5, 4]).subarray(1, 5); sub.sort(); log("subarray", sub.join() + " " + new Uint8Array(sub.buffer).join());
      let t1 = 0; const thr = new Int16Array([3, 2, 1, 0]);
      try { thr.sort(() => { if (++t1 === 2) throw new TypeError("t"); return 1; }); } catch (e) { log("typed throw", e.message + " " + thr.join()); }
    }

    // 13. Error stack from the comparator names the comparator and the caller.
    {
      function myComparator(x, y) { throw new Error("from comparator"); }
      function caller() { [2, 1].sort(myComparator); }
      try { caller(); } catch (e) { const st = String(e.stack); log("stack", st.includes("myComparator") + " " + st.includes("caller")); }
    }
    return out.join("\n");
    }
    """#

private let sortChecksExpected = #"""
    cmp random: true 975084909
    cmp fewValues: true 1943479490
    cmp sorted: true 1064487085
    cmp reversed: true 1630174796
    cmp equal: true -1135497614
    cmp sawtooth: true 613975420
    cmp organ: true -1514749924
    cmp sortedTail: true 1096890890
    cmp blocks: true -836642853
    cmp doubles: true -1211157558
    stability: done
    default numbers: -1|-10|-Infinity|0|0|1|1.5|10|100|1e+21|25|9|Infinity|NaN
    default mixed: number:1|string:1|number:1|bigint:10|string:10|bigint:2|number:3|string:3|string:a|string:b|boolean:false|object:null|string:null|boolean:true|string:true
    default undefined and holes: [1,2,3,"x",null,null,null,null] 5 false true
    default strings: ""|" "|"A"|"B"|"a"|"a\u0000"|"a\u0001"|"aa"|"ab"|"b"|"~"
    default unicode: 61.d7ff.|61.d83d.de00.|61.e000.|61.ffff.|65.|7a.|80.|e9.|7ff.|800.|4e2d.|d7ff.|d800.|d800.dc00.|d83d.|d83d.78.|d83d.de00.|d83d.de00.78.|d83d.de01.|d83e.dd23.|dbff.dfff.|dc00.|e000.|fb01.|ffff.|ffff.61.
    default unicode pairs match <: true
    default numbers == String compare: true
    default strings == < compare: true
    default objects: 0|1|a|b|c
    default symbol: TypeError
    default one symbol: 1
    default stable: 3,1,2
    cmp boolean (order is not defined): 1,2,3
    cmp undefined: 3,1,2
    cmp null: 3,1,2
    cmp NaN: 3,1,2
    cmp string: 1,2,3,10
    cmp object: 1,2,3,10
    cmp bigint throws: TypeError
    cmp symbol throws: TypeError
    cmp Infinity: 1,2,3
    throw: RangeError stop 5,4,3,2,1
    throw late: late true
    bad comparator number: TypeError
    bad comparator string: TypeError
    bad comparator object: TypeError
    bad comparator object: TypeError
    bad comparator object: TypeError
    bad comparator boolean: TypeError
    class comparator: TypeError
    no comparator call for 1 element: 0
    bound comparator: 10,3,2,1
    native comparator: 1,2,3,10 4 4 a,b,c
    proxy comparator: 1,2,3,10 10,3,2,1
    this is undefined: 3,2,1 1,2,3
    sloppy this: 1,2,3
    arguments: 1,2,3
    rest and defaults: 1,2,3 1,2,3
    generator comparator: 3,1,2
    async comparator: 3,1,2
    many locals: 1,2,3,4,9
    mutation in comparator: 1,2,3,5,7,8,9 len 7
    nested sort: [[0,4,5,6],[1,2,3],[8,9]]
    recursive sort: 1,2,3 12
    infinite recursion: RangeError
    after recursion error: 1,2,3
    allocating comparator: true 20000 true
    string keys with garbage: true 20000
    inconsistent comparators: done
    array-like: {"0":"a","1":"b","2":"d","length":5} 0,1,2,3,length
    sparse: 1,2,3, 100001 3
    accessor: get1,set1=2
    frozen: TypeError
    proxy trace: get sort;get length;has 0;get 0;has 1;get 1;has 2;get 2;set 0=1;set 1=2;set 2=3
    string object: TypeError
    number receiver: object
    hole with prototype value: [1,2,3,"proto",null] 0,1,2,3,4
    toSorted: [1,2,3,null,null] 5 0,1,2,3,4 src [3,null,1,null,2] false
    toSorted cmp: 10,3,2,1 b,a,
    toSorted many: true true -1830598392 true
    toSorted array-like: ["a","b",null]
    toSorted bad: TypeError
    toSorted stable: true
    Float64Array default: -Infinity,-1,-0,-0,0,0,1.5,2,3,Infinity,NaN,NaN
    Float32Array: -2.25,-0,0,1.5,100,NaN
    Int8Array: -128,-6,-3,0,1,5,112,127
    Uint8Array: 0,1,5,112,127,128,250,253
    Uint8ClampedArray: 0,0,0,1,5,128,250,255
    Int16Array: -129,-3,0,1,5,128,250,4464
    Uint16Array: 0,1,5,128,250,4464,65407,65533
    Int32Array: -129,-3,0,1,5,128,250,70000
    Uint32Array: 0,1,5,128,250,70000,4294967167,4294967293
    BigInt64Array: -9007199254740993,-3,0,1,5,9007199254740993
    BigUint64Array: 0,1,5,9007199254740993,18446744073709551615
    typed cmp: 9,5,3,1 9,5,3
    typed toSorted: 1,3,5,9 9,5,3,1
    Float64Array many: true
    Int32Array many cmp: true
    typed bad comparator: TypeError
    subarray: 5,6,7,8 9,5,6,7,8,4
    typed throw: t 3,2,1,0
    stack: true true
    """#

private let sortChecksExpectedSmall = #"""
    cmp random: true -736804937
    cmp fewValues: true -1610248182
    cmp sorted: true 680904300
    cmp reversed: true -965002883
    cmp equal: true -87593399
    cmp sawtooth: true 698068267
    cmp organ: true 1274559770
    cmp sortedTail: true -717395302
    cmp blocks: true -1553149936
    cmp doubles: true 52902596
    stability: done
    default numbers: -1|-10|-Infinity|0|0|1|1.5|10|100|1e+21|25|9|Infinity|NaN
    default mixed: number:1|string:1|number:1|bigint:10|string:10|bigint:2|number:3|string:3|string:a|string:b|boolean:false|object:null|string:null|boolean:true|string:true
    default undefined and holes: [1,2,3,"x",null,null,null,null] 5 false true
    default strings: ""|" "|"A"|"B"|"a"|"a\u0000"|"a\u0001"|"aa"|"ab"|"b"|"~"
    default unicode: 61.d7ff.|61.d83d.de00.|61.e000.|61.ffff.|65.|7a.|80.|e9.|7ff.|800.|4e2d.|d7ff.|d800.|d800.dc00.|d83d.|d83d.78.|d83d.de00.|d83d.de00.78.|d83d.de01.|d83e.dd23.|dbff.dfff.|dc00.|e000.|fb01.|ffff.|ffff.61.
    default unicode pairs match <: true
    default numbers == String compare: true
    default strings == < compare: true
    default objects: 0|1|a|b|c
    default symbol: TypeError
    default one symbol: 1
    default stable: 3,1,2
    cmp boolean (order is not defined): 1,2,3
    cmp undefined: 3,1,2
    cmp null: 3,1,2
    cmp NaN: 3,1,2
    cmp string: 1,2,3,10
    cmp object: 1,2,3,10
    cmp bigint throws: TypeError
    cmp symbol throws: TypeError
    cmp Infinity: 1,2,3
    throw: RangeError stop 5,4,3,2,1
    throw late: late true
    bad comparator number: TypeError
    bad comparator string: TypeError
    bad comparator object: TypeError
    bad comparator object: TypeError
    bad comparator object: TypeError
    bad comparator boolean: TypeError
    class comparator: TypeError
    no comparator call for 1 element: 0
    bound comparator: 10,3,2,1
    native comparator: 1,2,3,10 4 4 a,b,c
    proxy comparator: 1,2,3,10 10,3,2,1
    this is undefined: 3,2,1 1,2,3
    sloppy this: 1,2,3
    arguments: 1,2,3
    rest and defaults: 1,2,3 1,2,3
    generator comparator: 3,1,2
    async comparator: 3,1,2
    many locals: 1,2,3,4,9
    mutation in comparator: 1,2,3,5,7,8,9 len 7
    nested sort: [[0,4,5,6],[1,2,3],[8,9]]
    recursive sort: 1,2,3 12
    infinite recursion: RangeError
    after recursion error: 1,2,3
    allocating comparator: true 150 true
    string keys with garbage: true 150
    inconsistent comparators: done
    array-like: {"0":"a","1":"b","2":"d","length":5} 0,1,2,3,length
    sparse: 1,2,3, 100001 3
    accessor: get1,set1=2
    frozen: TypeError
    proxy trace: get sort;get length;has 0;get 0;has 1;get 1;has 2;get 2;set 0=1;set 1=2;set 2=3
    string object: TypeError
    number receiver: object
    hole with prototype value: [1,2,3,"proto",null] 0,1,2,3,4
    toSorted: [1,2,3,null,null] 5 0,1,2,3,4 src [3,null,1,null,2] false
    toSorted cmp: 10,3,2,1 b,a,
    toSorted many: true true -1840551384 true
    toSorted array-like: ["a","b",null]
    toSorted bad: TypeError
    toSorted stable: true
    Float64Array default: -Infinity,-1,-0,-0,0,0,1.5,2,3,Infinity,NaN,NaN
    Float32Array: -2.25,-0,0,1.5,100,NaN
    Int8Array: -128,-6,-3,0,1,5,112,127
    Uint8Array: 0,1,5,112,127,128,250,253
    Uint8ClampedArray: 0,0,0,1,5,128,250,255
    Int16Array: -129,-3,0,1,5,128,250,4464
    Uint16Array: 0,1,5,128,250,4464,65407,65533
    Int32Array: -129,-3,0,1,5,128,250,70000
    Uint32Array: 0,1,5,128,250,70000,4294967167,4294967293
    BigInt64Array: -9007199254740993,-3,0,1,5,9007199254740993
    BigUint64Array: 0,1,5,9007199254740993,18446744073709551615
    typed cmp: 9,5,3,1 9,5,3
    typed toSorted: 1,3,5,9 9,5,3,1
    Float64Array many: true
    Int32Array many cmp: true
    typed bad comparator: TypeError
    subarray: 5,6,7,8 9,5,6,7,8,4
    typed throw: t 3,2,1,0
    stack: true true
    """#

@Suite("Array Sort")
struct ArraySortTests {
    private func interpret(_ script: String, gcStress: Bool = false, jit: Bool = false) throws -> String {
        let vm = JSVM()
        vm.heap.gcStress = gcStress
        if jit {
            vm.jitEnabled = true
            vm.jitThreshold = 2
        }
        return vm.readString(try vm.evaluate(script)) ?? "<not a string>"
    }

    private func runAOT(_ script: String, ubsan: Bool, gcStress: Bool = false) throws -> String {
        let vm = JSVM()
        vm.heap.gcStress = gcStress
        let (value, lib) = try vm.evaluateAOT(script, ubsan: ubsan)
        _ = lib
        return vm.readString(value) ?? "<not a string>"
    }

    /// The lines of `actual` that are not the same as in `expected` (empty when all are the same).
    private func differences(_ actual: String, _ expected: String) -> String {
        let a = actual.split(separator: "\n", omittingEmptySubsequences: false)
        let e = expected.split(separator: "\n", omittingEmptySubsequences: false)
        var out: [String] = []
        for i in 0..<max(a.count, e.count) {
            let x = i < a.count ? String(a[i]) : "<no line>"
            let y = i < e.count ? String(e[i]) : "<no line>"
            if x != y { out.append("line \(i + 1): got \(x.prefix(300)) | expected \(y.prefix(300))") }
        }
        return out.joined(separator: "\n")
    }

    @Test("sort gives the results of Node.js (interpreter, AOT with UBSan, JIT)")
    func sortMatchesNode() throws {
        let script = sortChecksScript + "\nsortChecks(false);"
        let interpreted = differences(try interpret(script), sortChecksExpected)
        #expect(interpreted == "")
        let compiled = differences(try runAOT(script, ubsan: true), sortChecksExpected)
        #expect(compiled == "")
        let jitted = differences(try interpret(script, jit: true), sortChecksExpected)
        #expect(jitted == "")
    }

    @Test("sort keeps each value when the GC moves it during the comparisons (GC stress)")
    func sortUnderGCStress() throws {
        let script = sortChecksScript + "\nsortChecks(true);"
        let plain = differences(try interpret(script), sortChecksExpectedSmall)
        #expect(plain == "")
        let stressed = differences(try interpret(script, gcStress: true), sortChecksExpectedSmall)
        #expect(stressed == "")
        let compiledStressed = differences(try runAOT(script, ubsan: true, gcStress: true), sortChecksExpectedSmall)
        #expect(compiledStressed == "")
    }

    @Test("ordered input takes one comparison for each adjacent pair")
    func orderedInputComparisonCount() throws {
        let script = #"""
            function count(a) { var c = 0; a.sort(function (x, y) { c++; return x - y; }); return c; }
            function make(n, f) { var a = []; for (var i = 0; i < n; i++) a.push(f(i)); return a; }
            var n = 5000;
            var seed = 7;
            function rnd() { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed; }
            [count(make(n, function (i) { return i; })),
             count(make(n, function (i) { return n - i; })),
             count(make(n, function (i) { return 1; })),
             count(make(n, function (i) { return rnd(); })) < n * 13,
             count(new Int32Array(make(n, function (i) { return i; }))),
             (function () { var c = 0; make(n, function (i) { return i; }).toSorted(function (x, y) { c++; return x - y; }); return c; })()].join();
            """#
        #expect(try interpret(script) == "4999,4999,4999,true,4999,4999")
    }

    @Test("a host call of sort with no JS frame below uses the Swift call path")
    func sortFromHostCall() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            let sortFn = vm.pinRoot(try vm.evaluate("Array.prototype.sort;"))
            let arr = vm.pinRoot(try vm.evaluate("var hostArr = []; for (var i = 0; i < 300; i++) hostArr.push({ v: (i * 7919) % 301 }); hostArr;"))
            let cmp = vm.pinRoot(try vm.evaluate("(function (x, y) { var junk = [x, y]; return x.v - y.v + (junk.length - 2); });"))
            let sorted = try vm.call(vm.getRoot(sortFn), thisVal: vm.getRoot(arr), args: [vm.getRoot(cmp)])
            #expect(sorted == vm.getRoot(arr))
            let check = try vm.evaluate("var ok = hostArr.length === 300; for (var i = 1; i < 300; i++) if (hostArr[i - 1].v > hostArr[i].v) ok = false; ok + ':' + hostArr[0].v + ':' + hostArr[299].v;")
            #expect(vm.readString(check) == "true:0:300")

            // No comparator, and a comparator that throws: the error comes out of the host call.
            let nums = vm.pinRoot(try vm.evaluate("var hostNums = [10, 9, 1, 100]; hostNums;"))
            _ = try vm.call(vm.getRoot(sortFn), thisVal: vm.getRoot(nums))
            #expect(vm.readString(try vm.evaluate("hostNums.join();")) == "1,10,100,9")
            let thrower = vm.pinRoot(try vm.evaluate("(function () { throw new TypeError('host'); });"))
            #expect(throws: VMError.self) {
                _ = try vm.call(vm.getRoot(sortFn), thisVal: vm.getRoot(nums), args: [vm.getRoot(thrower)])
            }
            #expect(vm.readString(try vm.evaluate("hostNums.join();")) == "1,10,100,9")
            for root in [sortFn, arr, cmp, nums, thrower] { vm.unpinRoot(root) }
        }
    }

    @Test("sort runs under a fuel budget, and stops when the budget ends")
    func sortWithFuelBudget() throws {
        let vm = JSVM()
        vm.setFuelBudget(2_000_000_000)
        let script = sortChecksScript + "\nsortChecks(true);"
        #expect(vm.readString(try vm.evaluate(script)) == sortChecksExpectedSmall)

        let bounded = JSVM()
        _ = try bounded.evaluate("var fuelArr = []; for (var i = 0; i < 20000; i++) fuelArr.push((i * 7919) % 20011); var fuelCopy = fuelArr.join();")
        // Fuel is spent on backward jumps, so the comparator has a loop.
        bounded.setFuelBudget(20_000)
        #expect(throws: VMError.self) {
            _ = try bounded.evaluate("fuelArr.sort(function (x, y) { for (var k = 0; k < 2; k++) {} return x - y; });")
        }
        bounded.setFuelBudget(nil)
        // The sort did not write to the array, and the VM runs the next script.
        #expect(bounded.readString(try bounded.evaluate("(fuelArr.join() === fuelCopy) + ':' + fuelArr.sort(function (x, y) { return x - y; })[19999];")) == "true:20010")
    }

    // Each level of a sort that sorts again uses much native stack, so the depth limit of host
    // calls alone does not protect a thread with a small stack (the test threads on Windows
    // have 1 MiB). The sort must throw before the stack ends.
    @Test("a sort that sorts again without end throws a RangeError on a thread with a small stack")
    func nestedSortOnSmallStack() throws {
        final class Box: @unchecked Sendable {
            let vm = JSVM()
            var output: String?
            var error: String?
        }
        let script = """
            function infinite() { return [2, 1].sort(() => infinite()); }
            let nestedResult = "";
            try { infinite(); nestedResult = "no error"; } catch (e) { nestedResult = e.constructor.name; }
            nestedResult + " " + [3, 1, 2].sort((x, y) => x - y).join();
            """
        for jit in [false, true] {
            let box = Box()
            if jit {
                box.vm.jitEnabled = true
                box.vm.jitThreshold = 2
            }
            // Only the script runs on the small stack. The VM is made on the test thread.
            let ran = ChamoisPlatform.runOnLargeStack(stackBytes: 256 << 10) {
                do { box.output = box.vm.readString(try box.vm.evaluate(script)) } catch { box.error = "\(error)" }
            }
            #expect(ran)
            #expect(box.error == nil)
            #expect(box.output == "RangeError 1,2,3")
        }
    }

    @Test("numeric radix sort handles >= 128 SMIs and doubles ascending/descending plus -0, NaN, and Infinity")
    func numericRadixSortEdgeCases() throws {
        let script = #"""
            const out = [];
            // 1. Dense all-SMI ascending and descending across negative and SMI boundary values.
            const smi = [];
            for (let i = 0; i < 300; i++) {
              smi.push(((i * 7919) % 1000) - 500);
            }
            smi[0] = -268435456;
            smi[1] = 268435455;
            smi[2] = 0;
            smi[3] = -1;
            const smiAsc = smi.slice().sort((a, b) => a - b);
            const smiDesc = smi.slice().sort((a, b) => b - a);
            let ok = smiAsc[0] === -268435456 && smiAsc[299] === 268435455 &&
                     smiDesc[0] === 268435455 && smiDesc[299] === -268435456;
            for (let i = 1; i < smiAsc.length; i++) {
              if (smiAsc[i - 1] > smiAsc[i]) ok = false;
              if (smiDesc[i - 1] < smiDesc[i]) ok = false;
              if (smiAsc[i] !== smiDesc[smiDesc.length - 1 - i]) ok = false;
            }
            out.push("smi:" + ok);

            // 2. Dense PACKED_DOUBLE ascending and descending with +/-Infinity and negative fractions.
            const dbl = [];
            for (let i = 0; i < 300; i++) {
              dbl.push((((i * 7919) % 1000) - 500) * 0.375);
            }
            dbl[0] = Infinity;
            dbl[1] = -Infinity;
            dbl[2] = 0.0;
            const dblAsc = dbl.slice().sort((a, b) => a - b);
            const dblDesc = dbl.slice().sort((a, b) => b - a);
            let dok = dblAsc[0] === -Infinity && dblAsc[299] === Infinity &&
                      dblDesc[0] === Infinity && dblDesc[299] === -Infinity;
            for (let i = 1; i < dblAsc.length; i++) {
              if (dblAsc[i - 1] > dblAsc[i]) dok = false;
              if (dblDesc[i - 1] < dblDesc[i]) dok = false;
              if (dblAsc[i] !== dblDesc[dblDesc.length - 1 - i]) dok = false;
            }
            out.push("dbl:" + dok);

            // 3. -0.0 stability and NaN fallback to merge sort on >= 128 elements.
            const zeros = [];
            for (let i = 0; i < 200; i++) zeros.push((i & 1) ? -0.0 : 0.0);
            zeros.sort((a, b) => a - b);
            let zok = true;
            for (let i = 0; i < 200; i++) {
              if (Object.is(zeros[i], -0) !== ((i & 1) === 1)) zok = false;
            }
            out.push("negzero:" + zok);

            const withNan = [];
            for (let i = 0; i < 200; i++) withNan.push(i === 50 ? NaN : (200 - i) * 0.5);
            withNan.sort((a, b) => a - b);
            out.push("nan:" + withNan.filter((x) => Number.isNaN(x)).length + ":" + withNan.length);

            out.join(" ");
            """#
        #expect(try interpret(script) == "smi:true dbl:true negzero:true nan:1:200")
    }
}
