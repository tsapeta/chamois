import CChamoisABI
import Chamois
@testable import ChamoisVM
import Testing

// Promise jobs (`LLP 0007#promise-jobs`): the order of microtasks, promises and thenables as results,
// rejections, handlers of all kinds, combinators, async functions, long queues, old promises with
// young reactions, and changed built-in objects (these tests are last). Each test runs three times
// in one VM, so that the caches are warm. The expected string comes from Node.js.
private let promiseScript = #"""
    var log = [], sections = [];
    function L(x) { log.push(x); }
    function show(v) {
      if (v instanceof Error) return v.name + ":" + v.message;
      if (Array.isArray(v)) return "[" + v.map(show).join(",") + "]";
      if (typeof v === "object" && v !== null) return "{" + Object.keys(v).map(function (k) { return k + ":" + show(v[k]); }).join(",") + "}";
      if (Object.is(v, -0)) return "-0";
      return typeof v === "string" ? JSON.stringify(v) : String(v);
    }
    function garbage(n) { var a = []; for (var i = 0; i < n; i++) a.push({ i: i, s: "g" + i }); return a.length; }
    // Ticks: a chain that logs its number in each microtask, to compare the order of other jobs with it.
    function ticks(name, n) { var p = Promise.resolve(); for (var i = 0; i < n; i++) (function (i) { p = p.then(function () { L(name + i); }); })(i); }
    var tests = {
      order: function () {
        ticks("t", 8);
        var p = Promise.resolve(1);
        p.then(function (v) { L("a" + v); return v + 1; }).then(function (v) { L("b" + v); throw v; }).then(function () { L("no"); }).catch(function (e) { L("c" + e); return "x"; }).finally(function () { L("f"); }).then(function (v) { L("d" + v); });
        Promise.reject(7).catch(function (v) { L("r" + v); }).then(function (v) { L("u" + v); });
        Promise.reject(8).then(function () { L("no"); }).then(1, 2).catch(function (v) { L("s" + v); });
        queueMicrotask(function () { L("q"); });
        L("sync");
      },
      adopt: function () {
        ticks("t", 9);
        new Promise(function (r) { r(Promise.resolve("in")); }).then(function (v) { L("adopt " + v); });
        Promise.resolve(0).then(function () { return Promise.resolve("ret"); }).then(function (v) { L("ret " + v); });
        Promise.resolve(0).then(function () { return Promise.reject("rej"); }).catch(function (v) { L("rej " + v); });
        var res, q = new Promise(function (r) { res = r; });
        new Promise(function (r) { r(q); }).then(function (v) { L("late " + v); });
        Promise.resolve().then(function () { res("ok"); res("again"); });
        (async function () { return Promise.resolve("async"); })().then(function (v) { L(v); });
        (async function () { throw "asyncErr"; })().catch(function (v) { L(v); });
      },
      thenables: function () {
        ticks("t", 6);
        var t = { then: function (r, j) { L("then called " + (this === t) + " " + typeof r + " " + typeof j + r.length + j.length + JSON.stringify(r.name)); r("v1"); r("v2"); j("v3"); throw "ignored"; } };
        Promise.resolve(t).then(function (v) { L("t " + v); });
        Promise.resolve(1).then(function () { return t; }).then(function (v) { L("t2 " + v); });
        Promise.resolve(1).then(function () { return { then: function () { throw "boom"; } }; }).catch(function (v) { L("t3 " + v); });
        Promise.resolve(1).then(function () { return { get then() { L("getter"); throw "gboom"; } }; }).catch(function (v) { L("t4 " + v); });
        Promise.resolve(1).then(function () { return { then: 5 }; }).then(function (v) { L("t5 " + show(v)); });
        var f = function () {}; f.then = function (r) { r("fn"); };
        Promise.resolve(1).then(function () { return f; }).then(function (v) { L("t6 " + v); });
        Promise.resolve(1).then(function () { return function g() {}; }).then(function (v) { L("t7 " + v.name); });
      },
      self: function () {
        var p = Promise.resolve(1).then(function () { return p; });
        p.catch(function (e) { L(e.name + " " + (e instanceof TypeError)); });
        var r, q = new Promise(function (x) { r = x; }); r(q); q.catch(function (e) { L("q " + e.name); });
      },
      values: function () {
        var vs = [undefined, null, true, false, 0, -0, 1.5, -2.25e300, NaN, Infinity, 1e10, "s", "", [1, 2.5], { a: 1 }, 2 ** 28, -(2 ** 28) - 1];
        vs.forEach(function (v, i) {
          Promise.resolve(v).then(function (x) { return x; }).then(function (x) { L(i + show(x)); });
          Promise.reject(v).catch(function (x) { L("j" + show(x)); return x; }).then(function (x) { L("k" + show(x)); });
          new Promise(function (r, j) { i % 2 ? r(v) : j(v); }).then(function (x) { L("n" + show(x)); }, function (x) { L("m" + show(x)); });
          (async function () { return v; })().then(function (x) { L("y" + show(x)); });
        });
      },
      many: function () {
        var res, p = new Promise(function (r) { res = r; });
        for (var i = 0; i < 6; i++) (function (i) { p.then(function (v) { L(i + ":" + v); return i; }).then(function (v) { L("+" + v); }); })(i);
        (async function () { L("aw " + await p); })();
        p.then(null, function () { L("no"); }).then(function (v) { L("pass " + v); });
        p.catch(1).then(function (v) { L("pass2 " + v); });
        p.finally(function () { L("fin"); return 99; }).then(function (v) { L("fin " + v); });
        garbage(300); res(1.25); res(2);
        var rej, q = new Promise(function (_, j) { rej = j; });
        q.then(function () { L("no"); }, function (e) { L("e1 " + e); }); q.catch(function (e) { L("e2 " + e); }); q.then(function () {}).catch(function (e) { L("e3 " + e); });
        (async function () { try { await q; } catch (e) { L("e4 " + e); } })();
        rej("R");
      },
      executor: function () {
        var a = new Promise(function (r, j) { L("run " + (this === undefined || this === globalThis) + arguments.length + r.length + j.length + r.hasOwnProperty("prototype") + JSON.stringify(r.name)); throw "thrown"; });
        a.catch(function (e) { L("a " + e); });
        new Promise(function (r) { r("first"); throw "late"; }).then(function (v) { L("b " + v); });
        new Promise(function (r, j) { j("jfirst"); r("late"); }).catch(function (v) { L("c " + v); });
        L(typeof new Promise(function () { return { x: 1 }; }).then);
        [undefined, 1, {}, "f"].forEach(function (x) { try { new Promise(x); L("no"); } catch (e) { L(e.name); } });
        try { Promise(function () {}); L("no"); } catch (e) { L(e.name); }
        new Promise(Object.bind ? function (r) { r(1); }.bind(null) : 0).then(function (v) { L("bound " + v); });
        var out; new Promise(function (r) { out = r; garbage(500); }); out(5); L(String(out(6)));
        function deep(n) { return n === 0 ? Promise.resolve("deep") : new Promise(function (r) { r(deep(n - 1)); }); }
        deep(12).then(function (v) { L(v); });
        var c = new (class X extends Promise { constructor(f) { super(f); this.tag = "X"; } })(function (r) { r("sub"); });
        c.then(function (v) { L(v); }).constructor === c.constructor && L("species " + c.then(function () {}).tag);
      },
      handlers: function () {
        Promise.resolve(4).then(Math.sqrt).then(function (v) { L("sqrt " + v); });
        Promise.resolve("[1,2]").then(JSON.parse).then(function (v) { L("json " + show(v)); });
        Promise.resolve("{").then(JSON.parse).catch(function (e) { L("json " + e.name); });
        Promise.resolve(5).then(function (a) { return this === undefined || this === globalThis ? a + arguments.length : "bad"; }).then(function (v) { L("this " + v); });
        Promise.resolve(5).then(String.prototype.trim.bind("  b ")).then(function (v) { L("bound " + v); });
        var o = { k: 3 }; Promise.resolve(2).then(function (v) { return this.k * v; }.bind(o)).then(function (v) { L("bound2 " + v); });
        Promise.resolve(3).then(new Proxy(function (v) { return v * 2; }, {})).then(function (v) { L("proxy " + v); });
        Promise.resolve(1).then({}, []).then("x").then(function (v) { L("skip " + v); });
        Promise.resolve(1).then(class A {}).catch(function (e) { L("class " + e.name); });
        var r, d = new Promise(function (x) { r = x; }); Promise.resolve("piped").then(r); d.then(function (v) { L(v); });
        var j, e = new Promise(function (_, x) { j = x; }); Promise.resolve("pipedj").then(j); e.catch(function (v) { L(v); });
      },
      combos: function () {
        ticks("t", 10);
        var p1 = Promise.resolve(1), p2 = new Promise(function (r) { queueMicrotask(function () { r(2); }); }), bad = Promise.reject("B");
        Promise.all([p1, p2, 3]).then(function (v) { L("all " + show(v)); });
        Promise.all([1, 2]).then(function (v) { L("all2 " + show(v)); });
        Promise.all([]).then(function (v) { L("all0 " + show(v)); });
        Promise.all([p1, bad]).catch(function (v) { L("allB " + v); });
        Promise.allSettled([p1, bad, 4]).then(function (v) { L("st " + show(v)); });
        Promise.race([p2, p1]).then(function (v) { L("race " + v); });
        Promise.any([bad, p2]).then(function (v) { L("any " + v); });
        Promise.any([bad]).catch(function (v) { L("anyB " + v.name + show(v.errors)); });
        Promise.withResolvers && (function () { var w = Promise.withResolvers(); w.promise.then(function (v) { L("wr " + v); }); w.resolve("W"); })();
      },
      finallys: function () {
        ticks("t", 10);
        Promise.resolve(1).finally(function () { L("f1 " + arguments.length); return 5; }).then(function (v) { L("v1 " + v); });
        Promise.reject(2).finally(function () { L("f2"); }).catch(function (v) { L("v2 " + v); });
        Promise.resolve(3).finally(function () { throw "f3"; }).catch(function (v) { L("v3 " + v); });
        Promise.resolve(4).finally(function () { return Promise.reject("f4"); }).catch(function (v) { L("v4 " + v); });
        Promise.resolve(5).finally(function () { return new Promise(function (r) { queueMicrotask(r); }); }).then(function (v) { L("v5 " + v); });
        Promise.resolve(6).finally(7).then(function (v) { L("v6 " + v); });
        Promise.resolve(8).finally(function () { return { then: function (r) { L("th"); r(); } }; }).then(function (v) { L("v8 " + v); });
      },
      asyncMix: function () {
        ticks("t", 10);
        var sleep = function (n) { return new Promise(function (r) { (function go(k) { k ? Promise.resolve().then(function () { go(k - 1); }) : r("s" + n); })(n); }); };
        (async function () { for (var i = 0; i < 4; i++) { L("i" + i + await sleep(i)); } return "done"; })().then(L, L);
        (async function () { try { await (async function () { await null; throw new RangeError("in"); })(); } catch (e) { L(show(e)); return [1]; } finally { L("fin"); } })().then(function (v) { L(show(v)); });
        (async function () { L(show(await Promise.all([sleep(1), sleep(2), Promise.resolve([1])]))); })();
        (async function () { for await (var x of [sleep(1), 2, Promise.resolve(3)]) L("fa " + x); })();
        (async function* () { yield 1; yield sleep(1); return 3; })().next().then(function (v) { L(show(v)); });
      },
      bigQueue: function () {
        var n = 0, p = Promise.resolve(1), order = 0;
        for (var i = 0; i < 700; i++) (function (i) { p.then(function (v) { n += v; if (order++ !== i) L("bad order"); return p; }).then(function () { n++; }, function () { L("no"); }); })(i);
        var q = p; for (var k = 0; k < 600; k++) q = q.then(function (v) { return v + 1; });
        q.then(function (v) { L("chain " + v + " " + n); });
        var c = 0; (function again() { if (c++ < 400) Promise.resolve(c).then(again); else L("again " + c); })();
      },
      live: function () {
        // Old promises that get young reactions and results.
        var ds = [], out = 0;
        for (var i = 0; i < 40; i++) { var d = {}; d.p = new Promise(function (r, j) { d.r = r; d.j = j; }); ds.push(d); }
        garbage(3000);
        ds.forEach(function (d, i) { d.p.then(function (v) { garbage(20); return { v: v.v + i }; }).then(function (v) { out += v.v; }, function (e) { out += e.v * 1000; }); });
        garbage(3000);
        ds.forEach(function (d, i) { i % 4 ? d.r({ v: i * 1.5 }) : d.j({ v: i }); garbage(50); });
        Promise.all(ds.map(function (d) { return d.p.catch(function (e) { return e; }); })).then(function (a) { L(out + " " + a.length + " " + a.reduce(function (s, x) { return s + x.v; }, 0)); });
      },
      throwing: function () {
        Promise.resolve(1).then(function () { null.x; }).catch(function (e) { L(e.name); return Promise.resolve(1).then(function () { throw { deep: [1, { a: 2 }] }; }); }).catch(function (e) { L(show(e)); });
        Promise.resolve(1).then(function f() { return f(); }).catch(function (e) { L(e.name); }).then(function (v) { L("after " + v); });
        Promise.resolve(1).then(function () { try { throw 1; } catch (e) { return "caught" + e; } finally { L("in"); } }).then(L);
      },
      arrays: function () {
        var a = [1, 2]; a.then = function (r) { r("arr then"); };
        Promise.resolve(1).then(function () { return a; }).then(L);
        Promise.resolve(1).then(function () { return [3, 4]; }).then(function (v) { L(show(v)); });
        Promise.resolve(1).then(function () { return new (class A extends Array {})(3); }).then(function (v) { L(v.length); });
        Promise.resolve(1).then(function () { return Object.create({ then: function (r) { r("inherited"); } }); }).then(L);
        Promise.resolve(1).then(function () { return Object.create(null); }).then(function (v) { L(typeof v); });
      },
      // From here on the tests change built-in objects.
      arrayThen: function () {
        Array.prototype.then = function (r) { delete Array.prototype.then; L("array then " + this.length); r("AT"); };
        Promise.resolve(1).then(function () { return [1, 2, 3]; }).then(function (v) { L(show(v)); });
        Promise.resolve(1).then(function () { return 0; }).then(function () { return [4]; }).then(function (v) { L(show(v)); });
      },
      arrayThenAll: function () {
        Array.prototype.then = function (r) { delete Array.prototype.then; L("all then " + this.length); r("AT"); };
        Promise.all([1, 2]).then(function (v) { L(show(v)); });
      },
      objectThen: function () {
        Promise.resolve(1).then(function () { return { a: 1 }; }).then(function (v) { L(show(v)); return { a: 2 }; }).then(function (v) {
          L(show(v)); Object.prototype.then = function (r) { delete Object.prototype.then; r("OT" + this.a); }; return { a: 3 };
        }).then(function (v) { L(show(v)); });
      },
      ownProps: function () {
        var p = Promise.resolve(1); p.extra = 5; p.then(function (v) { L("own " + v + p.extra); });
        var q = Promise.resolve(2); q.constructor = undefined; q.then(function (v) { L("ctor " + v); });
        var s = Promise.resolve(3); s.then = function (r) { L("own then"); r("OWN"); };
        Promise.resolve(1).then(function () { return s; }).then(L);
        (async function () { L("aw " + await s); })();
        var z = Promise.resolve(4); Object.setPrototypeOf(z, { then: function (r) { r("proto then"); } });
        Promise.resolve(1).then(function () { return z; }).then(L);
        try { Promise.prototype.then.call({}, L); } catch (e) { L(e.name); }
        Promise.prototype.catch.call({ then: function (a, b) { L("generic catch " + a + typeof b); } }, L);
      },
      adoptChange: function () {
        // The prototype changes between the resolve call and the job.
        var inner = Promise.resolve("inner"), saved = Promise.prototype.then, p = new Promise(function (r) { r(inner); });
        Promise.prototype.then = function (a, b) { L("patched"); return saved.call(this, a, b); };
        p.then(function (v) { L("x " + v); }).catch(L);
        Promise.resolve(1).then(function () { Promise.prototype.then = saved; }).then(function () { L("restored"); });
      },
      species: function () {
        var d = Object.getOwnPropertyDescriptor(Promise, Symbol.species), n = 0;
        Object.defineProperty(Promise, Symbol.species, { configurable: true, get: function () { n++; return class S extends Promise {}; } });
        var p = Promise.resolve(1).then(function (v) { return v + 1; });
        L(p.constructor.name + n + (p instanceof Promise));
        p.then(function (v) { L("sp " + v); });
        Promise.resolve(2).catch(L).then(function (v) { L("sp2 " + v); });
        Object.defineProperty(Promise, Symbol.species, d);
        L(Promise.resolve(1).then(L).constructor.name);
      },
      protoCtor: function () {
        var C = Promise.prototype.constructor;
        Promise.prototype.constructor = function Fake(f) { L("fake"); var s = this; f(function (v) { L("fr " + v); }, function (v) { L("fj " + v); }); };
        Promise.resolve; var p = new Promise(function (r) { r(1); }); var q = p.then(function (v) { return v + 1; }); L(q instanceof Promise);
        Promise.prototype.constructor = C; p.then(function (v) { L("ok " + v); });
      },
      patchedThen: function () {
        var saved = Promise.prototype.then, c = 0;
        Promise.prototype.then = function (a, b) { c++; return saved.call(this, a, b); };
        var p = Promise.resolve(1).then(function (v) { return Promise.resolve(v + 1); });
        p.catch(L).then(function (v) { L("v" + v); }); (async function () { L("aw" + await p); return p; })().then(function (v) { L("as" + v); });
        Promise.resolve().then(function () {}).then(function () {}).then(function () {}).then(function () {}).then(function () { Promise.prototype.then = saved; L("count " + c); });
      },
      protoProp: function () {
        Promise.prototype.done = function (f) { this.then(f); return this; };
        Promise.resolve("done").done(L).then(function (v) { return Promise.resolve(v); }).then(L);
        new Promise(function (r) { r(Promise.resolve("n")); }).done(L);
      }
    };
    var names = Object.keys(tests), round = 0, ROUNDS = 3, at = 0;
    var finish = function () { result = sections.join("\n"); };
    function runNext() {
      if (at === names.length) { at = 0; if (++round === ROUNDS) return finish(); }
      var name = names[at++]; log = [];
      try { tests[name](); } catch (e) { L("ERR " + show(e)); }
      // Let all jobs of the test finish: await many ticks.
      var k = 0; (function wait() { if (k++ < 1500) queueMicrotask(wait); else {
        var text = name + ": " + log.join("|");
        if (round === 0) sections.push(text); else if (sections[at - 1] !== text) sections.push("ROUND " + round + " " + text);
        runNext();
      } })();
    }
    var result = "";
    runNext();
    """#

private let promiseExpected = #"""
    order: sync|t0|a1|r7|q|t1|b2|uundefined|t2|s8|t3|c2|t4|f|t5|t6|t7|dx
    adopt: t0|asyncErr|t1|t2|adopt in|late ok|async|t3|ret ret|rej rej|t4|t5|t6|t7|t8
    thenables: t0|then called true function function11""|getter|t1|t v1|then called true function function11""|t4 gboom|t5 {then:5}|t7 g|t2|t2 v1|t3 boom|t6 fn|t3|t4|t5
    self: q TypeError|TypeError true
    values: jundefined|mundefined|yundefined|jnull|nnull|ynull|jtrue|mtrue|ytrue|jfalse|nfalse|yfalse|j0|m0|y0|j-0|n-0|y-0|j1.5|m1.5|y1.5|j-2.25e+300|n-2.25e+300|y-2.25e+300|jNaN|mNaN|yNaN|jInfinity|nInfinity|yInfinity|j10000000000|m10000000000|y10000000000|j"s"|n"s"|y"s"|j""|m""|y""|j[1,2.5]|n[1,2.5]|y[1,2.5]|j{a:1}|m{a:1}|y{a:1}|j268435456|n268435456|y268435456|j-268435457|m-268435457|y-268435457|0undefined|kundefined|1null|knull|2true|ktrue|3false|kfalse|40|k0|5-0|k-0|61.5|k1.5|7-2.25e+300|k-2.25e+300|8NaN|kNaN|9Infinity|kInfinity|1010000000000|k10000000000|11"s"|k"s"|12""|k""|13[1,2.5]|k[1,2.5]|14{a:1}|k{a:1}|15268435456|k268435456|16-268435457|k-268435457
    many: 0:1.25|1:1.25|2:1.25|3:1.25|4:1.25|5:1.25|aw 1.25|fin|e1 R|e2 R|e4 R|+0|+1|+2|+3|+4|+5|pass 1.25|pass2 1.25|e3 R|fin 1.25
    executor: run true211false""|function|TypeError|TypeError|TypeError|TypeError|TypeError|undefined|species X|a thrown|b first|c jfirst|bound 1|sub|deep
    handlers: sqrt 2|json [1,2]|json SyntaxError|this 6|bound b|bound2 6|proxy 6|class TypeError|piped|pipedj|skip 1
    combos: t0|all0 []|wr W|t1|all2 [1,2]|allB B|st [{status:"fulfilled",value:1},{status:"rejected",reason:"B"},{status:"fulfilled",value:4}]|race 1|anyB AggregateError["B"]|t2|all [1,2,3]|any 2|t3|t4|t5|t6|t7|t8|t9
    finallys: t0|f1 0|f2|t1|v3 f3|v6 6|th|t2|t3|v1 1|v2 2|v4 f4|t4|v5 5|v8 8|t5|t6|t7|t8|t9
    asyncMix: t0|i0s0|t1|RangeError:in|fin|{value:1,done:false}|t2|i1s1|[1]|fa s1|t3|["s1","s2",[1]]|t4|fa 2|t5|i2s2|t6|fa 3|t7|t8|t9|i3s3|done
    bigQueue: again 401|chain 601 1400
    live: 181500 40 1080
    throwing: in|TypeError|RangeError|caught1|after undefined|{deep:[1,{a:2}]}
    arrays: [3,4]|3|object|arr then|inherited
    arrayThen: array then 3|"AT"|[4]
    arrayThenAll: all then 2|"AT"
    objectThen: {a:1}|{a:2}|"OT3"
    ownProps: TypeError|generic catch undefinedfunction|own 15|ctor 2|aw 3|own then|OWN|proto then
    adoptChange: patched|patched|patched|patched|restored|x inner
    species: S1true|Promise|1|sp 2|sp2 2
    protoCtor: true|ok 1
    patchedThen: aw2|v2|count 11|as2
    protoProp: done|n|done
    """#

// Changes of Promise and Promise.prototype after the fast paths know them. New properties do not matter
// for the fast paths (React Native adds a symbol to Promise.prototype), but new functions do.
private let promiseChangesScript = #"""
    var log = [], thenBuiltin = Promise.prototype.then, resolveBuiltin = Promise.resolve;
    function L(x) { log.push(x); }
    function warm(n) {
      for (var i = 0; i < n; i++) {
        Promise.resolve(i).then(function (v) { return v; }).catch(function () {});
        Promise.all([1, Promise.resolve(2)]);
        (async function () { await Promise.resolve(3); })();
      }
    }
    async function use(name) {
      L(name);
      L(await Promise.resolve(1).then(function (v) { return Promise.resolve(v + 1); }));
      L((await Promise.all([1, Promise.resolve(2), 3])).join(""));
      L((await Promise.all([4, 5])).join(""));
      L(await new Promise(function (r) { r(Promise.resolve("adopted")); }));
      L(await Promise.reject(4).catch(function (e) { return "caught " + e; }));
    }
    var steps = [
      function () { Promise.prototype[Symbol("mark")] = true; },
      function () { Promise.prototype.extra = 1; Promise.extra = 2; Promise.other = 3; },
      function () { Object.defineProperty(Promise.prototype, "getter", { get: function () { return 1; }, configurable: true }); },
      function () { Promise.prototype.then = function (f, r) { L("then"); return thenBuiltin.call(this, f, r); }; },
      function () { Promise.prototype.more = 1; },
      function () { Promise.prototype.then = thenBuiltin; },
      function () { Promise.resolve = function (v) { L("resolve"); return resolveBuiltin.call(this, v); }; },
      function () { Promise.another = 1; },
      function () { Promise.resolve = resolveBuiltin; },
      function () { delete Promise.prototype.then; Promise.prototype.then = function (f, r) { L("new then"); return thenBuiltin.call(this, f, r); }; },
      function () { Promise.prototype.then = thenBuiltin; delete Promise.prototype.extra; },
      function () { Object.defineProperty(Promise.prototype, "constructor", { get: function () { L("constructor"); return Promise; }, configurable: true }); },
      function () { Promise.prototype.last = 1; },
      function () { Object.defineProperty(Promise.prototype, "constructor", { value: Promise, writable: true, configurable: true }); },
      function () { Object.defineProperty(Promise, Symbol.species, { get: function () { L("species"); return Promise; }, configurable: true }); },
      function () { for (var i = 0; i < 40; i++) delete Promise.prototype[(Promise.prototype["p" + i] = i, "p" + i)]; },
    ];
    async function main() {
      await use("start");
      for (var i = 0; i < steps.length; i++) {
        var n = log.length;
        warm(20);
        for (var k = 0; k < 9; k++) await null;
        steps[i]();
        warm(3);
        for (var k = 0; k < 9; k++) await null;
        log.length = n;
        await use("step " + i);
      }
      // Equal entries in a row: one entry with a count.
      var out = [];
      for (var i = 0, n = 1; i < log.length; i++, n++) if (log[i] !== log[i + 1]) { out.push(log[i] + (n > 1 ? "*" + n : "")); n = 0; }
      result = out.join("|").replace(/\|step/g, "\nstep");
    }
    var result = "";
    main();
    """#

private let promiseChangesExpected = #"""
    start|2|123|45|adopted|caught 4
    step 0|2|123|45|adopted|caught 4
    step 1|2|123|45|adopted|caught 4
    step 2|2|123|45|adopted|caught 4
    step 3|then*2|2|then*3|123|then*2|45|then|adopted|then|caught 4
    step 4|then*2|2|then*3|123|then*2|45|then|adopted|then|caught 4
    step 5|2|123|45|adopted|caught 4
    step 6|resolve*2|2|resolve*4|123|resolve*2|45|resolve|adopted|caught 4
    step 7|resolve*2|2|resolve*4|123|resolve*2|45|resolve|adopted|caught 4
    step 8|2|123|45|adopted|caught 4
    step 9|new then*2|2|new then*3|123|new then*2|45|new then|adopted|new then|caught 4
    step 10|2|123|45|adopted|caught 4
    step 11|constructor*4|2|constructor*5|123|constructor*3|45|constructor*2|adopted|constructor*2|caught 4
    step 12|constructor*4|2|constructor*5|123|constructor*3|45|constructor*2|adopted|constructor*2|caught 4
    step 13|2|123|45|adopted|caught 4
    step 14|species*2|2|species*3|123|species*2|45|species|adopted|species|caught 4
    step 15|species*2|2|species*3|123|species*2|45|species|adopted|species|caught 4
    """#

private nonisolated(unsafe) var promiseOps = ChSlowOps()
private nonisolated(unsafe) var promiseSwiftCalls = 0

@Suite("Promise Reactions")
struct PromiseReactionTests {
    @Test("promise jobs run in the order of Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(promiseScript, moduleName: "promises.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "promises.js")
                    : try vm.loadModule(bytecode, sourceURL: "promises.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                _ = try vm.run(loaded)
                #expect(try vm.drainMicrotasks())
                #expect(
                    vm.readString(try vm.evaluate("result")) == promiseExpected,
                    "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)"
                )
            }
        }
    }

    @Test("changes of Promise and its prototype", arguments: ["interpreter", "mapped image", "JIT", "AOT"])
    func changedBuiltins(mode: String) throws {
        let bytecode = try JSCompiler.compile(promiseChangesScript, moduleName: "changes.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            let start = try vm.checkpoint()
            // After the rollback, the shapes of the first run have other meanings.
            for run in ["first", "rollback", "fork"] {
                if run == "rollback" { try vm.rollback(to: start) }
                let target = run == "fork" ? try start.fork() : vm
                target.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try target.loadMappedModule(bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "changes.js")
                    : try target.loadModule(bytecode, sourceURL: "changes.js")
                if let aotLib { try target.registerAOTModule(aotLib.modulePointer, for: loaded) }
                _ = try target.run(loaded)
                #expect(try target.drainMicrotasks())
                let difference = textDifference(target.readString(try target.evaluate("result")), promiseChangesExpected)
                #expect(difference == nil, "\(mode), \(run), nursery: \(nurseryBytes), GC stress: \(gcStress): \(difference ?? "")")
            }
        }
    }

    @Test("new properties of Promise and its prototype keep the paths in C")
    func newPropertiesStayInC() throws {
        let vm = JSVM()
        _ = try vm.evaluate("""
            var sum = 0;
            function add(v) { sum += v; }
            function work() {
              for (var i = 0; i < 100; i++) {
                Promise.resolve(1).then(add).catch(add);
                Promise.all([1, Promise.resolve(2)]).then(function (v) { add(v.length); });
                (async function () { add(await Promise.resolve(3)); })();
              }
            }
            work();
            """)
        #expect(try vm.drainMicrotasks())
        promiseOps = vm.statePtr.pointee.ops
        vm.statePtr.pointee.ops.callNative = { state, callee, receiver, arguments, count, result in
            promiseSwiftCalls += 1
            return promiseOps.callNative(state, callee, receiver, arguments, count, result)
        }
        for change in ["", "Promise.prototype[Symbol('mark')] = true", "Promise.extra = 1", "Object.defineProperty(Promise.prototype, 'x', { get() { return 1; } })"] {
            _ = try vm.evaluate(change + "; work()")
            #expect(try vm.drainMicrotasks())
            promiseSwiftCalls = 0
            _ = try vm.call(vm.getGlobal("work"))
            #expect(try vm.drainMicrotasks())
            #expect(promiseSwiftCalls < 20, "\(change): \(promiseSwiftCalls) calls")
        }
        #expect(try vm.evaluate("sum").asNumber == 5400)
    }

    // The first GC gave these facts to C before, so the fast paths for promises did not run at the start of a program.
    @Test("a new VM gives C the facts of Promise")
    func factsOfNewVM() throws {
        for vm in [JSVM(), try JSVM().checkpoint().fork()] {
            _ = try vm.evaluate("1")
            #expect(vm.heap.minorGCs == 0)
            #expect(vm.statePtr.pointee.promiseCtor == vm.getGlobal("Promise").raw)
            #expect(vm.statePtr.pointee.promiseShapeId == vm.promiseShapeId)
            #expect(vm.statePtr.pointee.promiseProtoPristineShape != 0)
        }
    }

    @Test("a limit of tasks for each drain, and a fuel budget, do not change the order")
    func limits() throws {
        for (limit, fuel) in [(1, nil), (3, nil), (200, nil), (200, 4_000_000_000), (nil, 4_000_000_000)] as [(Int?, Int64?)] {
            let vm = JSVM()
            vm.setFuelBudget(fuel)
            _ = try vm.evaluate(promiseScript)
            var drains = 0
            while vm.hasPendingMicrotasks, drains < 1_000_000 {
                _ = try vm.drainMicrotasks(maxTasks: limit ?? -1)
                drains += 1
            }
            #expect(vm.readString(try vm.evaluate("result")) == promiseExpected, "limit: \(String(describing: limit)), fuel: \(String(describing: fuel))")
        }
    }

    @Test("an async function returns a new promise, and settles it after the promise that it returns")
    func asyncReturnValues() throws {
        let script = #"""
            var out = [], p = Promise.resolve(1);
            function ticks(name, f) {
              return new Promise(function (finish) {
                var n = 0, done = false;
                (function go() { if (!done && n < 20) { n++; queueMicrotask(go); } })();
                f().then(function () { done = true; out.push(name + " " + n); setTimeoutLike(finish); });
              });
            }
            function setTimeoutLike(f) { var k = 0; (function go() { k++ < 30 ? queueMicrotask(go) : f(); })(); }
            async function same() { return p; }
            var arrow = async () => p;
            out.push([same() === p, arrow() === p, same() instanceof Promise, Promise.resolve(p) === p].join());
            var cases = [
              ["return p", same], ["arrow", arrow],
              ["after await", async function () { await 1; return p; }],
              ["return await", async function () { return await p; }],
              ["in try", async function () { try { return p; } catch (e) {} }],
              ["new promise", async function () { return new Promise(r => r(1)); }],
              ["thenable", async function () { return { then(r) { r(1); } }; }],
              ["async call", async function () { return (async function () { return 1; })(); }],
              ["value", async function () { return 1; }],
              ["conditional", async function (x) { return x ? 1 : p; }],
            ];
            (async function () { for (var round = 0; round < 2; round++) for (var c of cases) await ticks(c[0], c[1]); result = out.join("|"); })();
            var result = "";
            """#
        let round = "return p 4|arrow 4|after await 5|return await 3|in try 4|new promise 4|thenable 3|async call 4|value 2|conditional 4"
        let bytecode = try JSCompiler.compile(script, moduleName: "asyncreturn.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for run in ["interpreter", "GC stress", "JIT", "AOT"] {
            let vm = JSVM()
            vm.heap.gcStress = run == "GC stress"
            vm.jitEnabled = run == "JIT"
            let loaded = try vm.loadModule(bytecode, sourceURL: "asyncreturn.js")
            if run == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            _ = try vm.run(loaded)
            #expect(try vm.drainMicrotasks())
            #expect(vm.readString(try vm.evaluate("result")) == "false,false,true,true|\(round)|\(round)", "\(run)")
        }
    }

    @Test("checkpoints, forks, and snapshots keep pending promises and waiting jobs")
    func savedState() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            // Before the checkpoint: jobs of each kind in the queue, and pending promises with reactions.
            _ = try vm.evaluate(#"""
                var log = [], d = {};
                d.p = new Promise(function (r, j) { d.res = r; d.rej = j; });
                d.p.then(function (v) { log.push("one " + v); return Promise.resolve("inner"); }).then(function (v) { log.push(v); }, function (e) { log.push("E" + e); });
                d.p.catch(function (e) { log.push("caught " + e); });
                (async function () { try { log.push("await " + await d.p); } catch (e) { log.push("threw " + e); } })();
                for (var i = 0; i < 100; i++) Promise.resolve(i).then(function (v) { return v; });
                function jobs() {
                  Promise.resolve(1).then(function (v) { log.push("job " + v); return v + 0.5; }).then(function (v) { log.push("next " + v); });
                  Promise.reject(2).catch(function (v) { log.push("rejected " + v); });
                  new Promise(function (r) { r(Promise.resolve("adopted")); }).then(function (v) { log.push(v); });
                  (async function () { log.push("a" + await 3); })();
                }
                function text() { return log.join("|"); }
                """#)
            #expect(try vm.drainMicrotasks())
            let snapshot = try vm.serializeSnapshot()
            _ = try vm.evaluate("jobs()")
            let checkpoint = try vm.checkpoint(drainMicrotasks: false)
            let first = "job 1|rejected 2|a3|next 1.5|adopted"
            let resolved = "one R|await R|inner", rejected = "caught R|threw R|ER"
            for round in 0..<3 {
                let call = round % 2 == 0 ? "d.res('R')" : "d.rej('R')", rest = round % 2 == 0 ? resolved : rejected
                let fork = try checkpoint.fork()
                let restored = try JSVM(snapshotData: snapshot)
                _ = try restored.evaluate("jobs()")
                for (label, other) in [("VM", vm), ("fork", fork), ("snapshot", restored)] {
                    other.heap.gcStress = gcStress
                    #expect(other.hasPendingMicrotasks)
                    #expect(try other.drainMicrotasks())
                    _ = try other.evaluate(call)
                    #expect(try other.drainMicrotasks())
                    #expect(other.readString(try other.evaluate("text()")) == first + "|" + rest, "\(label), round \(round), GC stress: \(gcStress)")
                }
                try vm.rollback(to: checkpoint)
            }
        }
    }

    @Test("promises of a second realm, alone and with promises of the first realm")
    func secondRealm() throws {
        let vm = JSVM()
        let (realmId, otherGlobal) = try vm.createRealm()
        try vm.setProperty(.object(vm.globalObject), atomId: vm.internAtom("other"), value: otherGlobal)
        let script = #"""
            var log = [];
            function run(P, Q) {
              log.length = 0;
              P.resolve(1).then(function (v) { log.push("a" + v); return Q.resolve(v + 1); }).then(function (v) { log.push("b" + v); throw v; }).catch(function (e) { log.push("c" + e); });
              new P(function (r) { r(Q.reject("x")); }).catch(function (e) { log.push("d" + e); return [1]; }).then(function (v) { log.push("e" + v.length); });
              P.all([1, Q.resolve(2), P.resolve(3)]).then(function (v) { log.push("f" + v.join("")); });
              var p = P.resolve(5).then(function () {}); log.push([p instanceof P, p.constructor === P, Q.resolve(p) === p].join());
              (async function () { log.push("g" + await Q.resolve(4) + await P.resolve(5)); })();
            }
            function text() { return log.join("|"); }
            """#
        _ = try vm.evaluate(script)
        try vm.withRealm(realmId) { _ = try vm.evaluate(script) }
        let own = "true,true,true|a1|f123|dx|e1|b2|c2|g45", mixed = "true,true,false|a1|f123|dx|b2|c2|e1|g45"
        func sorted(_ s: String?) -> [Substring] { (s ?? "").split(separator: "|").sorted() }
        for _ in 0..<3 {
            for (call, expected) in [("run(Promise, Promise)", own), ("run(Promise, other.Promise)", mixed), ("run(other.Promise, Promise)", mixed), ("run(other.Promise, other.Promise)", own)] {
                _ = try vm.evaluate(call)
                #expect(try vm.drainMicrotasks())
                #expect(sorted(vm.readString(try vm.evaluate("text()"))) == sorted(expected), "\(call)")
            }
            try vm.withRealm(realmId) {
                _ = try vm.evaluate("run(Promise, Promise)")
                #expect(try vm.drainMicrotasks())
                #expect(sorted(vm.readString(try vm.evaluate("text()"))) == sorted(own))
            }
        }
    }
}
