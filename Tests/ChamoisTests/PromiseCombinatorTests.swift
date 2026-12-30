import CChamoisABI
import Chamois
@testable import ChamoisVM
import Testing

// Promise.all, allSettled, any, and race (`LLP 0007#promise-combinators`): programs with all kinds of elements and
// iterables, and with changed built-in objects, and 150 random calls. Each log has the order of the jobs.
private let combinatorScript = #"""
    var sections = [], log = [], result = "";
    function L(x) { log.push(String(x)); }
    function show(v) {
      if (typeof v === "string") return JSON.stringify(v);
      if (Object.is(v, -0)) return "-0";
      if (v instanceof Error) return v.name + (v.errors ? ":" + v.message + show(v.errors) : "");
      if (Array.isArray(v)) return "[" + Array.from(v, show).join(",") + "]";
      if (v && typeof v === "object") return "{" + Reflect.ownKeys(v).map(function (k) { return String(k) + ":" + show(v[k]); }).join(",") + "}";
      return typeof v === "function" ? "fn" : String(v);
    }
    function ticks(tag, n) { var i = 0; (function t() { L(tag + i); if (++i < n) queueMicrotask(t); })(); }
    var kinds = ["all", "allSettled", "any", "race"];
    function sleep(n, v, bad) { return new Promise(function (r, j) { (function go(k) { k ? queueMicrotask(function () { go(k - 1); }) : bad ? j(v) : r(v); })(n); }); }
    function each(f) { kinds.forEach(function (k) { try { f(k); } catch (e) { L(k + " threw " + show(e)); } }); }
    function watch(tag, p) { p.then(function (v) { L(tag + " ok " + show(v)); }, function (e) { L(tag + " no " + show(e)); }); return p; }
    var tests = {
      empty: function () { each(function (k) { watch(k, Promise[k]([])); }); },
      notIterable: function () { each(function (k) { [undefined, null, 5, {}, { [Symbol.iterator]: 1 }, { [Symbol.iterator]: function () { return 1; } }, { [Symbol.iterator]: function () { return {}; } }].forEach(function (x, i) { Promise[k](x).then(L, function (e) { L(k + i + e.name); }); }); }); },
      strings: function () { each(function (k) { watch(k, Promise[k]("ab")); }); },
      duplicates: function () { each(function (k) { var p = sleep(2, 1), q = sleep(1, 2, true); watch(k, Promise[k]([p, p, q, p, q, q, p])); watch(k + "2", Promise[k](new Array(40).fill(p))); }); },
      existing: function () { each(function (k) { var p = sleep(2, "v"); for (var i = 0; i < 7; i++) (function (i) { p.then(function () { L(k + i); }); })(i); watch(k, Promise[k]([p, p])); p.then(function () { L(k + "z"); }); (async function () { L("aw" + await p); })(); }); },
      holes: function () { each(function (k) { var a = [1, , 3]; a.length = 5; watch(k, Promise[k](a)); Array.prototype[1] = "P"; try { watch(k + "p", Promise[k](a)); } finally { delete Array.prototype[1]; } }); },
      doubles: function () { each(function (k) { watch(k, Promise[k]([1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5, NaN, -0])); }); },
      long: function () { [300, 600].forEach(function (n) { each(function (k) { var l = []; for (var i = 0; i < n; i++) l.push(i % 3 === 0 ? sleep(i % 5, i, k === "any") : i % 3 === 1 ? (k === "any" ? Promise.reject(i) : i) : Promise[k === "any" ? "reject" : "resolve"](i + 0.5));
        Promise[k](l).then(function (v) { L(k + n + (v.length || 0) + show(Array.isArray(v) ? [v[0], v[1], v[2], v[n - 1]] : v)); }, function (e) { L(k + n + e.name + e.errors.length + show([e.errors[0], e.errors[1], e.errors[2], e.errors[n - 1]])); }); }); }); },
      results: function () {
        Promise.all([sleep(1, 1), 2]).then(function (v) { L(Object.getPrototypeOf(v) === Array.prototype); L(JSON.stringify(Object.getOwnPropertyDescriptors(v))); v.push(3); v.x = 1; L(show(v)); });
        Promise.allSettled([sleep(1, 1), sleep(1, 2, true), 3, Promise.reject(4)]).then(function (v) { v.forEach(function (e) { L(JSON.stringify(Object.getOwnPropertyDescriptors(e)) + (Object.getPrototypeOf(e) === Object.prototype)); e.extra = 1; delete e.status; L(show(e)); }); });
        Promise.any([sleep(1, 1, true), Promise.reject(2)]).catch(function (e) { L(Object.getOwnPropertyNames(e).filter(function (n) { return n !== "stack"; }) + JSON.stringify(Object.getOwnPropertyDescriptor(e, "errors")) + JSON.stringify(Object.getOwnPropertyDescriptor(e, "message")) + (e instanceof AggregateError) + (e.constructor === AggregateError)); e.errors.push(1); L(show(e)); });
      },
      self: function () { each(function (k) { var res, p = new Promise(function (r) { res = r; }), q = Promise[k]([p]); watch(k, q); res(q); }); },
      nested: function () { each(function (k) { each(function (m) { watch(k + "/" + m, Promise[k]([Promise[m]([sleep(1, 1), sleep(2, 2)]), Promise[m]([3]), Promise[m]([sleep(1, 4, true)])])); }); }); },
      // Values that get a method `then` after they were the result of a promise.
      lateThen: function () { each(function (k) { var o = { n: k }, p = Promise.resolve(o); var q = watch(k, Promise[k]([p, sleep(3, "late")])); watch(k + "x", Promise[k]([sleep(1, 0, k === "any"), p])); o.then = function (r) { L("then " + this.n); r("T" + this.n); }; }); },
      lateThenPending: function () { each(function (k) { var o = { n: k }, p = sleep(1, o); watch(k, Promise[k]([p, sleep(1, "second"), sleep(2, "third", true)])); p.then(function () { o.then = function (r) { L("then " + this.n); r("T" + this.n); }; }); }); },
      neverThen: function () { ["any", "race"].forEach(function (k) { var o = {}, p = Promise.resolve(o); watch(k, Promise[k]([p, sleep(2, "x")])); o.then = function () { L("never"); }; }); },
      otherProto: function () { each(function (k) {
        var a = Promise.resolve("a"); Object.setPrototypeOf(a, {}); watch(k + "a", Promise[k]([a]).then(function (v) { return v === a || v[0] === a || (v[0] && v[0].value === a); }));
        var b = Promise.resolve("b"); Object.setPrototypeOf(b, { constructor: Promise }); watch(k + "b", Promise[k]([b]));
        var c = Promise.resolve("c"); Object.setPrototypeOf(c, Object.prototype); c.constructor = Promise; watch(k + "c", Promise[k]([1, c]));
        var d = Promise.resolve("d"); d.extra = 1; watch(k + "d", Promise[k]([d, sleep(1, 5)]));
        var e = sleep(1, "e"); e.then = function (f, r) { L("own then " + typeof f + f.length + JSON.stringify(f.name) + typeof r + r.length); return Promise.prototype.then.call(this, f, r); }; watch(k + "e", Promise[k]([e, sleep(2, 6), e]));
        var g = sleep(1, "g"); g.constructor = null; watch(k + "g", Promise[k]([g]));
      }); },
      callTwice: function () { each(function (k) { var fs = []; var p = Promise.resolve(0); p.then = function (f, r) { fs.push([f, r]); }; var q = Promise.resolve(0); q.then = function (f, r) { fs.push([f, r]); };
        watch(k, Promise[k]([p, q, sleep(1, "s")])); L(k + (fs[0][0] === fs[1][0]) + (fs[0][1] === fs[1][1]));
        queueMicrotask(function () { fs[0][0]("one"); fs[0][0]("two"); fs[0][1]("bad"); queueMicrotask(function () { fs[1][1]("three"); fs[1][0]("four"); }); }); }); },
      syncThen: function () { each(function (k) { var p = Promise.resolve(0); p.then = function (f, r) { f("now"); r("then"); }; watch(k, Promise[k]([p, 2])); watch(k + "p", Promise[k]([sleep(1, 1), p])); }); },
      throwingThen: function () { each(function (k) { var closed = 0; var p = Promise.resolve(0); p.then = function () { throw "TH"; }; var it = { i: 0, [Symbol.iterator]: function () { return this; }, next: function () { return { value: this.i++ ? p : sleep(1, "x"), done: false }; }, return: function () { closed++; return {}; } }; watch(k, Promise[k](it)); L(k + closed); }); },
      iterators: function () { each(function (k) {
        var mk = function (bad) { return { i: 0, [Symbol.iterator]: function () { L("iter"); return this; }, get next() { L("get next"); return function () { L("next" + this.i); if (this.i === bad) throw "N" + bad; return { get done() { L("done"); return false; }, get value() { L("value"); return ++this.o; }, o: this.i++ }; }; }, return: function () { L("return"); return {}; } }; };
        watch(k, Promise[k](mk(2)));
        watch(k + "g", Promise[k]((function* () { try { yield sleep(1, 1); L("between"); yield 2; throw "gen"; } finally { L("finally"); } })()));
        watch(k + "d", Promise[k]({ [Symbol.iterator]: function () { return { next: function () { return { get done() { throw "D"; } }; }, return: function () { L("no return"); } }; } }));
        watch(k + "n", Promise[k]({ [Symbol.iterator]: function () { return { next: function () { return 7; }, return: function () { L("no return"); } }; } }));
        watch(k + "v", Promise[k]({ [Symbol.iterator]: function () { return { next: function () { return { get value() { throw "V"; }, done: false }; }, return: function () { L("no return"); } }; } }));
      }); },
      subclass: function () { each(function (k) {
        class S extends Promise { static resolve(v) { L("S.resolve"); return super.resolve(v); } then(a, b) { L("S.then"); return super.then(a, b); } }
        var p = S[k]([1, S.resolve(2), sleep(1, 3), Promise.reject(4)]); L(p instanceof S); L(p.constructor === S); watch(k, p);
        watch(k + "i", Promise[k]([S.resolve(5), S.reject(6)]));
      }); },
      custom: function () { each(function (k) {
        function C(ex) { var self = this; ex(function (v) { L("C.res " + show(v)); self.v = v; }, function (v) { L("C.rej " + show(v)); }); }
        C.resolve = function (v) { L("C.resolve"); return Promise.resolve(v); };
        var r = Promise[k].call(C, [1, sleep(1, 2), sleep(2, 3, true)]); L(r instanceof C);
        C.resolve = undefined; Promise[k].call(C, [1]);
        [undefined, 1, {}, function () {}, function (ex) { ex(1, 2); }, () => 1].forEach(function (X) { try { Promise[k].call(X, []); L("fine"); } catch (e) { L(e.name); } });
      }); },
      customThrows: function () { each(function (k) { function C(ex) { ex(function (v) { throw "R" + show(v); }, function (v) { L("rej " + show(v)); }); } C.resolve = function (v) { return Promise.resolve(v); }; try { Promise[k].call(C, []); L("fine"); } catch (e) { L("caught " + show(e)); } Promise[k].call(C, [Promise.resolve(1)]); }); },
      counts: function () { var gets = 0, d = Object.getOwnPropertyDescriptor(Promise, "resolve"); Object.defineProperty(Promise, "resolve", { configurable: true, get: function () { gets++; return d.value; } }); each(function (k) { watch(k, Promise[k]([1, 2, sleep(1, 3)])); }); Object.defineProperty(Promise, "resolve", d); L("gets " + gets); },
      resolveChange: function () { var d = Promise.resolve; Promise.resolve = function (v) { L("res " + show(v)); return d.call(this, v); }; each(function (k) { watch(k, Promise[k]([1, sleep(1, 2)])); }); Promise.resolve = d; each(function (k) { watch(k + "b", Promise[k]([1, sleep(1, 2)])); }); },
      resolveBad: function () { var d = Promise.resolve; [1, undefined, function () { return 1; }, function () { return {}; }, function () { throw "RT"; }].forEach(function (f, i) { Promise.resolve = f; each(function (k) { Promise[k]([1]).then(function (v) { L("v" + show(v)); }, function (e) { L(k + i + (e && e.name || e)); }); }); }); Promise.resolve = d; },
      thenChange: function () { var t = Promise.prototype.then, c = 0; Promise.prototype.then = function (a, b) { c++; return t.call(this, a, b); }; var ps = kinds.map(function (k) { return Promise[k]([1, sleep(1, 2), Promise.resolve(3)]); }); Promise.prototype.then = t; L("then " + c); ps.forEach(function (p, i) { watch(kinds[i], p); }); },
      thenChangeInside: function () { var t = Promise.prototype.then; each(function (k) { var n = 0; watch(k, Promise[k]((function* () { yield sleep(1, 1); Promise.prototype.then = function (a, b) { n++; return t.call(this, a, b); }; yield sleep(1, 2); yield 3; Promise.prototype.then = t; yield sleep(1, 4); })())); L(k + n); }); },
      iteratorChange: function () { var it = Array.prototype[Symbol.iterator]; Array.prototype[Symbol.iterator] = function () { L("iter " + this.length); return it.call(this); }; try { each(function (k) { watch(k, Promise[k]([1, sleep(1, 2, k === "any")])); }); } finally { queueMicrotask(function () { queueMicrotask(function () { queueMicrotask(function () { queueMicrotask(function () { Array.prototype[Symbol.iterator] = it; }); }); }); }); } },
      arrayThen: function () { Array.prototype.then = function (r) { L("array then " + this.length); r("AT" + this.length); }; try { each(function (k) { watch(k + "0", Promise[k]([])); }); } finally { delete Array.prototype.then; }
        each(function (k) { watch(k, Promise[k]([sleep(1, 1), 2])); }); queueMicrotask(function () { Array.prototype.then = function (r) { r("late" + this.length); }; queueMicrotask(function () { queueMicrotask(function () { queueMicrotask(function () { queueMicrotask(function () { delete Array.prototype.then; }); }); }); }); }); },
      setters: function () { ["status", "value", "reason", "errors", "message"].forEach(function (n) { Object.defineProperty(Object.prototype, n, { __proto__: null, configurable: true, set: function () { L("setter " + n); }, get: function () { return "G"; } }); });
        watch("s", Promise.allSettled([1, sleep(1, 2), sleep(1, 3, true)])); watch("a", Promise.any([sleep(1, 4, true)])); var k = 0; (function wait() { if (k++ < 12) queueMicrotask(wait); else ["status", "value", "reason", "errors", "message"].forEach(function (n) { delete Object.prototype[n]; }); })(); },
      globalPromise: function () { var P = Promise; class X extends P {} globalThis.Promise = X; try { each(function (k) { L(X[k]([1]).constructor === X); L(P[k]([1]).constructor === P); watch(k, X[k]([1, sleep(1, 2)])); }); L(X.withResolvers().promise instanceof X); L(X.reject(1).catch(function () {}) instanceof X); L(P.withResolvers().promise.constructor === P); } finally { globalThis.Promise = P; } },
      names: function () { each(function (k) { L(Promise[k].name + Promise[k].length + JSON.stringify(Object.getOwnPropertyDescriptor(Promise, k)) + Promise[k].hasOwnProperty("prototype")); try { new Promise[k]([]); } catch (e) { L(e.name); } }); },
      raceLoop: async function () { var forever = new Promise(function () {}), s = 0; for (var i = 0; i < 300; i++) s += await Promise.race([forever, sleep(i % 3, i)]); L(s); var late, p = new Promise(function (r) { late = r; }); for (i = 0; i < 50; i++) s += await Promise.race([p, i]); late(1); L(s); }
    };
    var elems = [
      function () { return 1; }, function () { return 2.5; }, function () { return "s"; }, function () { return undefined; }, function () { return null; },
      function () { return { a: 1 }; }, function () { return [1, 2]; }, function () { return function () {}; },
      function () { return Promise.resolve("r"); }, function () { return Promise.resolve(1.5); }, function () { return Promise.reject("x"); }, function () { return Promise.reject(-0.5); },
      function () { return sleep(1, "p1"); }, function () { return sleep(3, 3.25); }, function () { return sleep(2, "e2", true); }, function () { return sleep(4, { o: 1 }, true); },
      function () { return { then: function (r) { L("th"); r("T"); } }; }, function () { return { then: function (r, j) { j("TJ"); r("no"); } }; },
      function () { return { then: function (r, j) { throw "TT"; } }; },
      function () { return new Promise(function () {}); },
    ];
    var seed = 7; function rnd(n) { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 8) % n; }
    async function drain(n) { for (var i = 0; i < n; i++) await null; }
    async function fixedTests() {
      for (var round = 0; round < 3; round++) for (var name in tests) {
        log = [];
        var r = tests[name]();
        await drain(40);
        await r;
        var text = name + ": " + log.join("|");
        if (round === 0) sections.push(text); else if (sections.indexOf(text) < 0) sections.push("ROUND " + round + " " + text);
      }
    }
    async function randomTests() {
      for (var round = 0; round < 150; round++) {
        log = [];
        var n = rnd(6), pick = [], list = [];
        for (var i = 0; i < n; i++) { var e = rnd(elems.length); pick.push(e); list.push(elems[e]()); }
        if (n > 1 && rnd(3) === 0) list.push(list[0]);
        var listen = function (names) { list.forEach(function (p, i) { if (p instanceof Promise) p.then(function (v) { L(names[0] + i); }, function () { L(names[1] + i); }); }); };
        if (rnd(3) === 0) listen("ab");
        if (rnd(4) === 0) { listen("cd"); listen("ef"); }
        var source = rnd(5) === 0 ? new Set(list) : rnd(5) === 0 ? (function* (l) { yield* l; })(list) : list;
        var kind = kinds[rnd(4)];
        ticks("t", 9);
        var q = Promise[kind](source);
        L("sync");
        q.then(function (v) { L("ok " + show(v)); }, function (e) { L("no " + show(e)); });
        if (rnd(2)) (async function () { try { L("aw " + show(await q)); } catch (e) { L("ca " + show(e)); } })();
        if (rnd(3) === 0) listen("gh");
        await drain(14);
        sections.push(kind + " " + pick + ": " + log.join("|"));
      }
    }
    (async function () { await fixedTests(); await randomTests(); result = sections.join("\n"); })();
    """#

private let combinatorExpected = #"""
    empty: all ok []|allSettled ok []|any no AggregateError:All promises were rejected[]
    notIterable: all0TypeError|all1TypeError|all2TypeError|all3TypeError|all4TypeError|all5TypeError|all6TypeError|allSettled0TypeError|allSettled1TypeError|allSettled2TypeError|allSettled3TypeError|allSettled4TypeError|allSettled5TypeError|allSettled6TypeError|any0TypeError|any1TypeError|any2TypeError|any3TypeError|any4TypeError|any5TypeError|any6TypeError|race0TypeError|race1TypeError|race2TypeError|race3TypeError|race4TypeError|race5TypeError|race6TypeError
    strings: all ok ["a","b"]|allSettled ok [{status:"fulfilled",value:"a"},{status:"fulfilled",value:"b"}]|any ok "a"|race ok "a"
    duplicates: all no 2|race no 2|all2 ok [1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1]|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"rejected",reason:2},{status:"fulfilled",value:1},{status:"rejected",reason:2},{status:"rejected",reason:2},{status:"fulfilled",value:1}]|allSettled2 ok [{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1},{status:"fulfilled",value:1}]|any ok 1|any2 ok 1|race2 ok 1
    existing: all0|all1|all2|all3|all4|all5|all6|allz|awv|allSettled0|allSettled1|allSettled2|allSettled3|allSettled4|allSettled5|allSettled6|allSettledz|awv|any0|any1|any2|any3|any4|any5|any6|anyz|awv|race0|race1|race2|race3|race4|race5|race6|racez|awv|all ok ["v","v"]|allSettled ok [{status:"fulfilled",value:"v"},{status:"fulfilled",value:"v"}]|any ok "v"|race ok "v"
    holes: all ok [1,undefined,3,undefined,undefined]|allp ok [1,"P",3,undefined,undefined]|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:undefined},{status:"fulfilled",value:3},{status:"fulfilled",value:undefined},{status:"fulfilled",value:undefined}]|allSettledp ok [{status:"fulfilled",value:1},{status:"fulfilled",value:"P"},{status:"fulfilled",value:3},{status:"fulfilled",value:undefined},{status:"fulfilled",value:undefined}]|any ok 1|anyp ok 1|race ok 1|racep ok 1
    doubles: all ok [1.5,2.5,3.5,4.5,5.5,6.5,7.5,8.5,9.5,NaN,-0]|allSettled ok [{status:"fulfilled",value:1.5},{status:"fulfilled",value:2.5},{status:"fulfilled",value:3.5},{status:"fulfilled",value:4.5},{status:"fulfilled",value:5.5},{status:"fulfilled",value:6.5},{status:"fulfilled",value:7.5},{status:"fulfilled",value:8.5},{status:"fulfilled",value:9.5},{status:"fulfilled",value:NaN},{status:"fulfilled",value:-0}]|any ok 1.5|race ok 1.5
    long: race30000|race60000|all300300[0,1,2.5,299.5]|allSettled300300[{status:"fulfilled",value:0},{status:"fulfilled",value:1},{status:"fulfilled",value:2.5},{status:"fulfilled",value:299.5}]|any300AggregateError300[0,1,2.5,299.5]|all600600[0,1,2.5,599.5]|allSettled600600[{status:"fulfilled",value:0},{status:"fulfilled",value:1},{status:"fulfilled",value:2.5},{status:"fulfilled",value:599.5}]|any600AggregateError600[0,1,2.5,599.5]
    results: true|{"0":{"value":1,"writable":true,"enumerable":true,"configurable":true},"1":{"value":2,"writable":true,"enumerable":true,"configurable":true},"length":{"value":2,"writable":true,"enumerable":false,"configurable":false}}|[1,2,3]|{"status":{"value":"fulfilled","writable":true,"enumerable":true,"configurable":true},"value":{"value":1,"writable":true,"enumerable":true,"configurable":true}}true|{value:1,extra:1}|{"status":{"value":"rejected","writable":true,"enumerable":true,"configurable":true},"reason":{"value":2,"writable":true,"enumerable":true,"configurable":true}}true|{reason:2,extra:1}|{"status":{"value":"fulfilled","writable":true,"enumerable":true,"configurable":true},"value":{"value":3,"writable":true,"enumerable":true,"configurable":true}}true|{value:3,extra:1}|{"status":{"value":"rejected","writable":true,"enumerable":true,"configurable":true},"reason":{"value":4,"writable":true,"enumerable":true,"configurable":true}}true|{reason:4,extra:1}|message,errors{"value":[1,2],"writable":true,"enumerable":false,"configurable":true}{"value":"All promises were rejected","writable":true,"enumerable":false,"configurable":true}truetrue|AggregateError:All promises were rejected[1,2,1]
    self: 
    nested: any/all ok [3]|any/allSettled ok [{status:"fulfilled",value:3}]|any/any ok 3|any/race ok 3|race/all ok [3]|race/allSettled ok [{status:"fulfilled",value:3}]|race/any ok 3|race/race ok 3|all/all no 4|all/any no AggregateError:All promises were rejected[4]|all/race no 4|allSettled/any ok [{status:"fulfilled",value:1},{status:"fulfilled",value:3},{status:"rejected",reason:AggregateError:All promises were rejected[4]}]|allSettled/race ok [{status:"fulfilled",value:1},{status:"fulfilled",value:3},{status:"rejected",reason:4}]|all/allSettled ok [[{status:"fulfilled",value:1},{status:"fulfilled",value:2}],[{status:"fulfilled",value:3}],[{status:"rejected",reason:4}]]|allSettled/all ok [{status:"fulfilled",value:[1,2]},{status:"fulfilled",value:[3]},{status:"rejected",reason:4}]|allSettled/allSettled ok [{status:"fulfilled",value:[{status:"fulfilled",value:1},{status:"fulfilled",value:2}]},{status:"fulfilled",value:[{status:"fulfilled",value:3}]},{status:"fulfilled",value:[{status:"rejected",reason:4}]}]
    lateThen: then any|then any|then race|then race|allx ok [0,{n:"all",then:fn}]|allSettledx ok [{status:"fulfilled",value:0},{status:"fulfilled",value:{n:"allSettled",then:fn}}]|any ok "Tany"|anyx ok "Tany"|race ok "Trace"|racex ok "Trace"|all ok [{n:"all",then:fn},"late"]|allSettled ok [{status:"fulfilled",value:{n:"allSettled",then:fn}},{status:"fulfilled",value:"late"}]
    lateThenPending: any ok {n:"any",then:fn}|race ok {n:"race",then:fn}|all no "third"|allSettled ok [{status:"fulfilled",value:{n:"allSettled",then:fn}},{status:"fulfilled",value:"second"},{status:"rejected",reason:"third"}]
    neverThen: never|never
    otherProto: own then function1""function1|own then function1""function1|own then function1""function1|own then function1""function1|own then function1""function1|own then function1""function1|own then function1""function1|own then function1""function1|allb no TypeError|allc no TypeError|allSettledb no TypeError|allSettledc no TypeError|anyb no TypeError|anyc no TypeError|raceb no TypeError|racec no TypeError|anyd ok "d"|raced ok "d"|alla ok true|alld ok ["d",5]|allg no TypeError|allSettleda ok true|allSettledd ok [{status:"fulfilled",value:"d"},{status:"fulfilled",value:5}]|allSettledg ok [{status:"rejected",reason:TypeError}]|anya ok true|anye ok "e"|anyg no AggregateError:All promises were rejected[TypeError]|racea ok true|racee ok "e"|raceg no TypeError|alle ok ["e",6,"e"]|allSettlede ok [{status:"fulfilled",value:"e"},{status:"fulfilled",value:6},{status:"fulfilled",value:"e"}]
    callTwice: allfalsetrue|allSettledfalsefalse|anytruefalse|racetruetrue|all no "bad"|any ok "one"|race ok "one"|allSettled ok [{status:"fulfilled",value:"one"},{status:"rejected",reason:"three"},{status:"fulfilled",value:"s"}]
    syncThen: all no "then"|allp no "then"|any ok "now"|anyp ok "now"|race ok "now"|racep ok "now"|allSettled ok [{status:"fulfilled",value:"now"},{status:"fulfilled",value:2}]|allSettledp ok [{status:"fulfilled",value:1},{status:"fulfilled",value:"now"}]
    throwingThen: all1|allSettled1|any1|race1|all no "TH"|allSettled no "TH"|any no "TH"|race no "TH"
    iterators: iter|get next|next0|done|value|next1|done|value|next2|between|finally|iter|get next|next0|done|value|next1|done|value|next2|between|finally|iter|get next|next0|done|value|next1|done|value|next2|between|finally|iter|get next|next0|done|value|next1|done|value|next2|between|finally|all no "N2"|allg no "gen"|alld no "D"|alln no TypeError|allv no "V"|allSettled no "N2"|allSettledg no "gen"|allSettledd no "D"|allSettledn no TypeError|allSettledv no "V"|any no "N2"|anyg no "gen"|anyd no "D"|anyn no TypeError|anyv no "V"|race no "N2"|raceg no "gen"|raced no "D"|racen no TypeError|racev no "V"
    subclass: S.resolve|S.resolve|S.then|S.resolve|S.then|S.resolve|S.then|S.resolve|S.then|true|true|S.then|S.resolve|S.resolve|S.resolve|S.then|S.resolve|S.then|S.resolve|S.then|S.resolve|S.then|true|true|S.then|S.resolve|S.resolve|S.resolve|S.then|S.resolve|S.then|S.resolve|S.then|S.resolve|S.then|true|true|S.then|S.resolve|S.resolve|S.resolve|S.then|S.resolve|S.then|S.resolve|S.then|S.resolve|S.then|true|true|S.then|S.resolve|S.then|S.then|S.then|S.then|S.then|S.then|S.then|S.then|any ok 1|race ok 1|all no 4|alli no 6|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2},{status:"fulfilled",value:3},{status:"rejected",reason:4}]|allSettledi ok [{status:"fulfilled",value:5},{status:"rejected",reason:6}]|anyi ok 5|racei ok 5
    custom: C.resolve|C.resolve|C.resolve|true|C.rej TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|C.resolve|C.resolve|C.resolve|true|C.rej TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|C.resolve|C.resolve|C.resolve|true|C.rej TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|C.resolve|C.resolve|C.resolve|true|C.rej TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|TypeError|C.res 1|C.res 1|C.res 2|C.res 2|C.rej 3|C.res [{status:"fulfilled",value:1},{status:"fulfilled",value:2},{status:"rejected",reason:3}]|C.rej 3
    customThrows: rej "R[]"|fine|rej "R[]"|fine|rej AggregateError:All promises were rejected[]|fine|fine
    counts: gets 4|any ok 1|race ok 1|all ok [1,2,3]|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2},{status:"fulfilled",value:3}]
    resolveChange: res 1|res {}|res 1|res {}|res 1|res {}|res 1|res {}|any ok 1|race ok 1|anyb ok 1|raceb ok 1|all ok [1,2]|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2}]|allb ok [1,2]|allSettledb ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2}]
    resolveBad: all0TypeError|allSettled0TypeError|any0TypeError|race0TypeError|all1TypeError|allSettled1TypeError|any1TypeError|race1TypeError|all2TypeError|allSettled2TypeError|any2TypeError|race2TypeError|all3TypeError|allSettled3TypeError|any3TypeError|race3TypeError|all4RT|allSettled4RT|any4RT|race4RT
    thenChange: then 12|any ok 1|race ok 1|all ok [1,2,3]|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2},{status:"fulfilled",value:3}]
    thenChangeInside: all2|allSettled2|any2|race2|any ok 3|race ok 3|all ok [1,2,3,4]|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2},{status:"fulfilled",value:3},{status:"fulfilled",value:4}]
    iteratorChange: iter 2|iter 2|iter 2|iter 2|any ok 1|race ok 1|iter 2|all ok [1,2]|iter 2|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2}]
    arrayThen: array then 0|array then 0|any0 no AggregateError:All promises were rejected[]|all0 ok "AT0"|allSettled0 ok "AT0"|any ok 2|race ok 2|all ok "late2"|allSettled ok "late2"
    setters: s ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2},{status:"rejected",reason:3}]|a no AggregateError:All promises were rejected[4]
    globalPromise: true|true|true|true|true|true|true|true|true|true|true|any ok 1|race ok 1|all ok [1,2]|allSettled ok [{status:"fulfilled",value:1},{status:"fulfilled",value:2}]
    names: all1{"writable":true,"enumerable":false,"configurable":true}false|TypeError|allSettled1{"writable":true,"enumerable":false,"configurable":true}false|TypeError|any1{"writable":true,"enumerable":false,"configurable":true}false|TypeError|race1{"writable":true,"enumerable":false,"configurable":true}false|TypeError
    raceLoop: 44850|46075
    all 15: t0|sync|t1|t2|t3|t4|h0|t5|no {o:1}|t6|t7|t8
    allSettled : t0|sync|t1|ok []|t2|t3|t4|t5|t6|t7|t8
    race 5,14,13,17,5: t0|sync|t1|t2|ok {a:1}|t3|t4|t5|t6|t7|t8
    all 3: t0|sync|t1|t2|ok [undefined]|aw [undefined]|t3|t4|t5|t6|t7|t8
    allSettled 13: t0|sync|t1|t2|t3|a0|g0|t4|ok [{status:"fulfilled",value:3.25}]|t5|t6|t7|t8
    allSettled : t0|sync|t1|ok []|t2|t3|t4|t5|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    race 5,3,9,5,15: t0|sync|t1|g2|t2|ok {a:1}|t3|t4|h4|t5|t6|t7|t8
    race 16,19,11,16,12: t0|sync|t1|th|th|th|t2|no -0.5|ca -0.5|t3|t4|t5|t6|t7|t8
    race 10,11,7,10,14: t0|sync|t1|t2|no "x"|t3|t4|t5|t6|t7|t8
    all 3,11,6,1: t0|sync|b1|t1|h1|t2|no -0.5|t3|t4|t5|t6|t7|t8
    any 6,4: t0|sync|t1|t2|ok [1,2]|aw [1,2]|t3|t4|t5|t6|t7|t8
    race 14: t0|sync|t1|t2|b0|t3|no "e2"|ca "e2"|t4|t5|t6|t7|t8
    all 16,5,13,13: t0|sync|t1|th|t2|t3|a2|c2|e2|g2|a3|c3|e3|g3|t4|ok ["T",{a:1},3.25,3.25]|aw ["T",{a:1},3.25,3.25]|t5|t6|t7|t8
    race 18: t0|sync|t1|t2|t3|no "TT"|t4|t5|t6|t7|t8
    allSettled 5: t0|sync|t1|t2|ok [{status:"fulfilled",value:{a:1}}]|t3|t4|t5|t6|t7|t8
    allSettled : t0|sync|t1|ok []|aw []|t2|t3|t4|t5|t6|t7|t8
    allSettled 6,9,10: t0|sync|t1|t2|ok [{status:"fulfilled",value:[1,2]},{status:"fulfilled",value:1.5},{status:"rejected",reason:"x"}]|t3|t4|t5|t6|t7|t8
    allSettled 15,2: t0|sync|t1|t2|t3|t4|b0|t5|ok [{status:"rejected",reason:{o:1}},{status:"fulfilled",value:"s"}]|t6|t7|t8
    allSettled 12: t0|sync|t1|t2|ok [{status:"fulfilled",value:"p1"}]|aw [{status:"fulfilled",value:"p1"}]|t3|t4|t5|t6|t7|t8
    all 16: t0|sync|t1|th|t2|t3|ok ["T"]|aw ["T"]|t4|t5|t6|t7|t8
    all 5,18,12,19,5: t0|sync|t1|t2|t3|no "TT"|t4|t5|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    any 14: t0|sync|t1|t2|h0|t3|no AggregateError:All promises were rejected["e2"]|t4|t5|t6|t7|t8
    all 6,17,17,19,3: t0|sync|t1|t2|t3|no "TJ"|t4|t5|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    race 13: t0|sync|t1|t2|t3|c0|e0|t4|ok 3.25|t5|t6|t7|t8
    all 8,12,8,11,10: t0|sync|a0|a2|b3|b4|t1|g0|g2|h3|h4|a1|g1|t2|no -0.5|t3|t4|t5|t6|t7|t8
    any : t0|sync|t1|no AggregateError:All promises were rejected[]|t2|t3|t4|t5|t6|t7|t8
    allSettled 18,12,2: t0|sync|t1|g1|t2|t3|ok [{status:"rejected",reason:"TT"},{status:"fulfilled",value:"p1"},{status:"fulfilled",value:"s"}]|t4|t5|t6|t7|t8
    all 16,7,15,9: t0|sync|t1|th|g3|t2|t3|t4|h2|t5|no {o:1}|t6|t7|t8
    race 16,4: t0|sync|t1|th|t2|ok null|t3|t4|t5|t6|t7|t8
    race 0: t0|sync|t1|t2|ok 1|t3|t4|t5|t6|t7|t8
    allSettled 5,14: t0|sync|t1|t2|b1|t3|ok [{status:"fulfilled",value:{a:1}},{status:"rejected",reason:"e2"}]|t4|t5|t6|t7|t8
    all 17: t0|sync|t1|t2|t3|no "TJ"|t4|t5|t6|t7|t8
    allSettled 9: t0|sync|t1|t2|ok [{status:"fulfilled",value:1.5}]|aw [{status:"fulfilled",value:1.5}]|t3|t4|t5|t6|t7|t8
    all 3,15,3,4,11: t0|sync|d4|f4|t1|h4|t2|no -0.5|t3|t4|d1|f1|h1|t5|t6|t7|t8
    race 18,18,5,17: t0|sync|t1|t2|ok {a:1}|aw {a:1}|t3|t4|t5|t6|t7|t8
    race 12,12: t0|sync|t1|t2|ok "p1"|t3|t4|t5|t6|t7|t8
    all 17,14,15,4: t0|sync|t1|t2|t3|no "TJ"|t4|t5|t6|t7|t8
    all 8,4,15,5: t0|sync|t1|t2|t3|t4|t5|no {o:1}|t6|t7|t8
    race 6,13: t0|sync|t1|t2|ok [1,2]|t3|t4|t5|t6|t7|t8
    all 0,15,6,5,18: t0|sync|t1|t2|t3|no "TT"|ca "TT"|t4|b1|h1|t5|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    race 8: t0|sync|c0|e0|t1|t2|ok "r"|aw "r"|t3|t4|t5|t6|t7|t8
    any : t0|sync|t1|no AggregateError:All promises were rejected[]|t2|t3|t4|t5|t6|t7|t8
    all 0,18: t0|sync|t1|t2|t3|no "TT"|ca "TT"|t4|t5|t6|t7|t8
    all : t0|sync|t1|ok []|aw []|t2|t3|t4|t5|t6|t7|t8
    any 2,13,11,9,12: t0|sync|d2|c3|f2|e3|t1|c4|e4|t2|ok "s"|t3|c1|e1|t4|t5|t6|t7|t8
    any : t0|sync|t1|no AggregateError:All promises were rejected[]|ca AggregateError:All promises were rejected[]|t2|t3|t4|t5|t6|t7|t8
    any 10,10,16,19: t0|sync|t1|th|h0|h1|h4|t2|t3|ok "T"|aw "T"|t4|t5|t6|t7|t8
    race 7,15: t0|sync|t1|t2|ok fn|aw fn|t3|t4|t5|t6|t7|t8
    allSettled 7,17: t0|sync|t1|t2|t3|ok [{status:"fulfilled",value:fn},{status:"rejected",reason:"TJ"},{status:"fulfilled",value:fn}]|aw [{status:"fulfilled",value:fn},{status:"rejected",reason:"TJ"},{status:"fulfilled",value:fn}]|t4|t5|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    any 8,13: t0|sync|t1|g0|g2|t2|ok "r"|t3|g1|t4|t5|t6|t7|t8
    race 0,5,13,3,17: t0|sync|t1|t2|ok 1|aw 1|t3|t4|t5|t6|t7|t8
    any 6,5,16,0: t0|sync|t1|th|t2|ok [1,2]|aw [1,2]|t3|t4|t5|t6|t7|t8
    all 4,9,5,5,1: t0|sync|a1|t1|t2|ok [null,1.5,{a:1},{a:1},2.5]|t3|t4|t5|t6|t7|t8
    any : t0|sync|t1|no AggregateError:All promises were rejected[]|t2|t3|t4|t5|t6|t7|t8
    all 17: t0|sync|t1|t2|t3|no "TJ"|ca "TJ"|t4|t5|t6|t7|t8
    all : t0|sync|t1|ok []|t2|t3|t4|t5|t6|t7|t8
    all 10,11,9,0: t0|sync|b0|b1|a2|b4|t1|t2|no "x"|ca "x"|t3|t4|t5|t6|t7|t8
    race 15: t0|sync|t1|t2|t3|t4|b0|h0|t5|no {o:1}|ca {o:1}|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    allSettled 9,10,7,11: t0|sync|a0|b1|b3|t1|g0|h1|h3|t2|ok [{status:"fulfilled",value:1.5},{status:"rejected",reason:"x"},{status:"fulfilled",value:fn},{status:"rejected",reason:-0.5}]|aw [{status:"fulfilled",value:1.5},{status:"rejected",reason:"x"},{status:"fulfilled",value:fn},{status:"rejected",reason:-0.5}]|t3|t4|t5|t6|t7|t8
    allSettled 2,0,8: t0|sync|a2|t1|g2|t2|ok [{status:"fulfilled",value:"s"},{status:"fulfilled",value:1},{status:"fulfilled",value:"r"},{status:"fulfilled",value:"s"}]|aw [{status:"fulfilled",value:"s"},{status:"fulfilled",value:1},{status:"fulfilled",value:"r"},{status:"fulfilled",value:"s"}]|t3|t4|t5|t6|t7|t8
    race 15,16: t0|sync|t1|th|t2|t3|ok "T"|t4|b0|h0|t5|t6|t7|t8
    all 17,4,5,12: t0|sync|t1|g3|t2|t3|no "TJ"|ca "TJ"|t4|t5|t6|t7|t8
    race 19,4: t0|sync|t1|t2|ok null|t3|t4|t5|t6|t7|t8
    race 0,6,10,17,15: t0|sync|b2|d2|f2|t1|h2|t2|ok 1|t3|t4|b4|d4|f4|h4|t5|t6|t7|t8
    allSettled 13,19,6,6,19: t0|sync|t1|t2|t3|a0|c0|e0|t4|t5|t6|t7|t8
    all 7,16: t0|sync|t1|th|t2|t3|ok [fn,"T"]|aw [fn,"T"]|t4|t5|t6|t7|t8
    race 19: t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    allSettled : t0|sync|t1|ok []|aw []|t2|t3|t4|t5|t6|t7|t8
    allSettled 18: t0|sync|t1|t2|t3|ok [{status:"rejected",reason:"TT"}]|aw [{status:"rejected",reason:"TT"}]|t4|t5|t6|t7|t8
    allSettled 3,18,18,2: t0|sync|t1|t2|t3|ok [{status:"fulfilled",value:undefined},{status:"rejected",reason:"TT"},{status:"rejected",reason:"TT"},{status:"fulfilled",value:"s"}]|aw [{status:"fulfilled",value:undefined},{status:"rejected",reason:"TT"},{status:"rejected",reason:"TT"},{status:"fulfilled",value:"s"}]|t4|t5|t6|t7|t8
    any 14,14: t0|sync|t1|t2|b0|b2|h0|h2|b1|h1|t3|no AggregateError:All promises were rejected["e2","e2","e2"]|ca AggregateError:All promises were rejected["e2","e2","e2"]|t4|t5|t6|t7|t8
    any 4,10,7,13: t0|sync|b1|d1|f1|t1|h1|t2|ok null|aw null|t3|a3|c3|e3|g3|t4|t5|t6|t7|t8
    any 6,4,11,16,12: t0|sync|t1|th|h2|g4|t2|ok [1,2]|t3|t4|t5|t6|t7|t8
    allSettled 11,15: t0|sync|t1|t2|t3|t4|t5|ok [{status:"rejected",reason:-0.5},{status:"rejected",reason:{o:1}}]|t6|t7|t8
    race 13,12,14,6,3: t0|sync|t1|c1|e1|t2|ok [1,2]|d2|f2|t3|c0|e0|t4|t5|t6|t7|t8
    allSettled 3,10,3: t0|sync|t1|t2|ok [{status:"fulfilled",value:undefined},{status:"rejected",reason:"x"},{status:"fulfilled",value:undefined},{status:"fulfilled",value:undefined}]|aw [{status:"fulfilled",value:undefined},{status:"rejected",reason:"x"},{status:"fulfilled",value:undefined},{status:"fulfilled",value:undefined}]|t3|t4|t5|t6|t7|t8
    allSettled 19,14,11,19: t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    all 5,10,1: t0|sync|b1|d1|f1|t1|t2|no "x"|t3|t4|t5|t6|t7|t8
    allSettled 3: t0|sync|t1|t2|ok [{status:"fulfilled",value:undefined}]|aw [{status:"fulfilled",value:undefined}]|t3|t4|t5|t6|t7|t8
    allSettled : t0|sync|t1|ok []|aw []|t2|t3|t4|t5|t6|t7|t8
    all 2,8,6: t0|sync|a1|t1|t2|ok ["s","r",[1,2]]|aw ["s","r",[1,2]]|t3|t4|t5|t6|t7|t8
    any : t0|sync|t1|no AggregateError:All promises were rejected[]|ca AggregateError:All promises were rejected[]|t2|t3|t4|t5|t6|t7|t8
    race 19,9,10: t0|sync|c1|d2|e1|f2|t1|t2|ok 1.5|t3|t4|t5|t6|t7|t8
    allSettled 17,18: t0|sync|t1|t2|t3|ok [{status:"rejected",reason:"TJ"},{status:"rejected",reason:"TT"}]|t4|t5|t6|t7|t8
    allSettled 11,4,0,17: t0|sync|t1|t2|t3|ok [{status:"rejected",reason:-0.5},{status:"fulfilled",value:null},{status:"fulfilled",value:1},{status:"rejected",reason:"TJ"},{status:"rejected",reason:-0.5}]|t4|t5|t6|t7|t8
    all 2,6,19,2,1: t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    allSettled 11,5,16,10: t0|sync|t1|th|t2|t3|ok [{status:"rejected",reason:-0.5},{status:"fulfilled",value:{a:1}},{status:"fulfilled",value:"T"},{status:"rejected",reason:"x"}]|aw [{status:"rejected",reason:-0.5},{status:"fulfilled",value:{a:1}},{status:"fulfilled",value:"T"},{status:"rejected",reason:"x"}]|t4|t5|t6|t7|t8
    any 14,15,18: t0|sync|t1|t2|t3|t4|t5|no AggregateError:All promises were rejected["e2",{o:1},"TT"]|ca AggregateError:All promises were rejected["e2",{o:1},"TT"]|t6|t7|t8
    all 8,11,17,7,18: t0|sync|t1|t2|no -0.5|t3|t4|t5|t6|t7|t8
    allSettled : t0|sync|t1|ok []|t2|t3|t4|t5|t6|t7|t8
    allSettled 16,2: t0|sync|t1|th|t2|t3|ok [{status:"fulfilled",value:"T"},{status:"fulfilled",value:"s"}]|t4|t5|t6|t7|t8
    allSettled 17,2,17: t0|sync|t1|t2|t3|ok [{status:"rejected",reason:"TJ"},{status:"fulfilled",value:"s"},{status:"rejected",reason:"TJ"}]|aw [{status:"rejected",reason:"TJ"},{status:"fulfilled",value:"s"},{status:"rejected",reason:"TJ"}]|t4|t5|t6|t7|t8
    allSettled 9,3: t0|sync|a0|c0|e0|t1|g0|t2|ok [{status:"fulfilled",value:1.5},{status:"fulfilled",value:undefined}]|aw [{status:"fulfilled",value:1.5},{status:"fulfilled",value:undefined}]|t3|t4|t5|t6|t7|t8
    any 2: t0|sync|t1|t2|ok "s"|t3|t4|t5|t6|t7|t8
    all : t0|sync|t1|ok []|t2|t3|t4|t5|t6|t7|t8
    race 19,6,15,11,1: t0|sync|t1|t2|ok [1,2]|aw [1,2]|t3|t4|t5|t6|t7|t8
    all 6,4: t0|sync|t1|t2|ok [[1,2],null]|aw [[1,2],null]|t3|t4|t5|t6|t7|t8
    race 16,7: t0|sync|t1|th|t2|ok fn|aw fn|t3|t4|t5|t6|t7|t8
    allSettled 19,11,10,18: t0|sync|t1|h1|h2|t2|t3|t4|t5|t6|t7|t8
    allSettled 2,19: t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    all : t0|sync|t1|ok []|aw []|t2|t3|t4|t5|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    all 18,5: t0|sync|t1|t2|t3|no "TT"|t4|t5|t6|t7|t8
    allSettled 9: t0|sync|t1|g0|t2|ok [{status:"fulfilled",value:1.5}]|t3|t4|t5|t6|t7|t8
    all 9,10,3: t0|sync|t1|t2|no "x"|ca "x"|t3|t4|t5|t6|t7|t8
    any 11: t0|sync|b0|t1|h0|t2|no AggregateError:All promises were rejected[-0.5]|t3|t4|t5|t6|t7|t8
    race 5,1,3: t0|sync|t1|t2|ok {a:1}|t3|t4|t5|t6|t7|t8
    all : t0|sync|t1|ok []|aw []|t2|t3|t4|t5|t6|t7|t8
    allSettled 6,11,7,12,13: t0|sync|t1|t2|t3|t4|ok [{status:"fulfilled",value:[1,2]},{status:"rejected",reason:-0.5},{status:"fulfilled",value:fn},{status:"fulfilled",value:"p1"},{status:"fulfilled",value:3.25},{status:"fulfilled",value:[1,2]}]|t5|t6|t7|t8
    all 1,10,9: t0|sync|t1|t2|no "x"|ca "x"|t3|t4|t5|t6|t7|t8
    all 13,18,12,11,9: t0|sync|t1|t2|no -0.5|t3|t4|t5|t6|t7|t8
    allSettled 17,6: t0|sync|t1|t2|t3|ok [{status:"rejected",reason:"TJ"},{status:"fulfilled",value:[1,2]}]|t4|t5|t6|t7|t8
    allSettled : t0|sync|t1|ok []|t2|t3|t4|t5|t6|t7|t8
    all 19,19,19,7,1: t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    all 11,9,12,19,17: t0|sync|t1|h0|g1|g2|t2|no -0.5|ca -0.5|t3|t4|t5|t6|t7|t8
    any 4,19,14,13: t0|sync|t1|t2|ok null|b2|h2|t3|a3|g3|t4|t5|t6|t7|t8
    allSettled 3,12,18,2,4: t0|sync|t1|c1|e1|t2|t3|ok [{status:"fulfilled",value:undefined},{status:"fulfilled",value:"p1"},{status:"rejected",reason:"TT"},{status:"fulfilled",value:"s"},{status:"fulfilled",value:null}]|aw [{status:"fulfilled",value:undefined},{status:"fulfilled",value:"p1"},{status:"rejected",reason:"TT"},{status:"fulfilled",value:"s"},{status:"fulfilled",value:null}]|t4|t5|t6|t7|t8
    any 18,1,12: t0|sync|t1|t2|ok 2.5|aw 2.5|t3|t4|t5|t6|t7|t8
    allSettled 16,10,4,2: t0|sync|b1|t1|th|t2|t3|ok [{status:"fulfilled",value:"T"},{status:"rejected",reason:"x"},{status:"fulfilled",value:null},{status:"fulfilled",value:"s"}]|aw [{status:"fulfilled",value:"T"},{status:"rejected",reason:"x"},{status:"fulfilled",value:null},{status:"fulfilled",value:"s"}]|t4|t5|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    any 11,18,12: t0|sync|t1|h0|g2|t2|ok "p1"|t3|t4|t5|t6|t7|t8
    all 18,17: t0|sync|t1|t2|t3|no "TT"|t4|t5|t6|t7|t8
    allSettled 13,6,2: t0|sync|t1|t2|t3|t4|ok [{status:"fulfilled",value:3.25},{status:"fulfilled",value:[1,2]},{status:"fulfilled",value:"s"}]|aw [{status:"fulfilled",value:3.25},{status:"fulfilled",value:[1,2]},{status:"fulfilled",value:"s"}]|t5|t6|t7|t8
    any 16,11,9: t0|sync|b1|a2|t1|th|th|h1|g2|t2|ok 1.5|aw 1.5|t3|t4|t5|t6|t7|t8
    all 2,17: t0|sync|t1|t2|t3|no "TJ"|ca "TJ"|t4|t5|t6|t7|t8
    race 4,16,0: t0|sync|t1|th|t2|ok null|t3|t4|t5|t6|t7|t8
    all 5,14,19,16: t0|sync|t1|th|t2|b1|t3|no "e2"|t4|t5|t6|t7|t8
    all 4,8,15,1: t0|sync|t1|g1|t2|t3|t4|h2|t5|no {o:1}|t6|t7|t8
    all 17,16,9,2: t0|sync|t1|th|t2|t3|no "TJ"|ca "TJ"|t4|t5|t6|t7|t8
    all 10,9,14,13,10: t0|sync|d0|c1|d4|f0|e1|f4|t1|t2|no "x"|ca "x"|d2|f2|t3|c3|e3|t4|t5|t6|t7|t8
    allSettled 1,15,0,12: t0|sync|t1|g3|t2|t3|t4|h1|t5|ok [{status:"fulfilled",value:2.5},{status:"rejected",reason:{o:1}},{status:"fulfilled",value:1},{status:"fulfilled",value:"p1"},{status:"fulfilled",value:2.5}]|aw [{status:"fulfilled",value:2.5},{status:"rejected",reason:{o:1}},{status:"fulfilled",value:1},{status:"fulfilled",value:"p1"},{status:"fulfilled",value:2.5}]|t6|t7|t8
    race : t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    all 2,12,2,4,11: t0|sync|t1|t2|no -0.5|t3|t4|t5|t6|t7|t8
    all 15,8,9,5: t0|sync|t1|g1|g2|t2|t3|t4|h0|t5|no {o:1}|ca {o:1}|t6|t7|t8
    race 2,10: t0|sync|d1|f1|t1|t2|ok "s"|aw "s"|t3|t4|t5|t6|t7|t8
    allSettled 18,10,14: t0|sync|t1|t2|t3|ok [{status:"rejected",reason:"TT"},{status:"rejected",reason:"x"},{status:"rejected",reason:"e2"},{status:"rejected",reason:"TT"}]|aw [{status:"rejected",reason:"TT"},{status:"rejected",reason:"x"},{status:"rejected",reason:"e2"},{status:"rejected",reason:"TT"}]|t4|t5|t6|t7|t8
    any 5,11: t0|sync|t1|h1|t2|ok {a:1}|aw {a:1}|t3|t4|t5|t6|t7|t8
    race 9: t0|sync|a0|c0|e0|t1|t2|ok 1.5|aw 1.5|t3|t4|t5|t6|t7|t8
    all : t0|sync|t1|ok []|aw []|t2|t3|t4|t5|t6|t7|t8
    any 7,4,18,12,0: t0|sync|t1|a3|t2|ok fn|t3|t4|t5|t6|t7|t8
    race 12: t0|sync|t1|t2|ok "p1"|aw "p1"|t3|t4|t5|t6|t7|t8
    all 5,3,19: t0|sync|t1|t2|t3|t4|t5|t6|t7|t8
    allSettled 9,10,18,1,3: t0|sync|t1|t2|t3|ok [{status:"fulfilled",value:1.5},{status:"rejected",reason:"x"},{status:"rejected",reason:"TT"},{status:"fulfilled",value:2.5},{status:"fulfilled",value:undefined},{status:"fulfilled",value:1.5}]|aw [{status:"fulfilled",value:1.5},{status:"rejected",reason:"x"},{status:"rejected",reason:"TT"},{status:"fulfilled",value:2.5},{status:"fulfilled",value:undefined},{status:"fulfilled",value:1.5}]|t4|t5|t6|t7|t8
    race 13: t0|sync|t1|t2|t3|c0|e0|t4|ok 3.25|t5|t6|t7|t8
    """#

private nonisolated(unsafe) var combinatorOps = ChSlowOps()
private nonisolated(unsafe) var combinatorSwiftCalls = 0

@Suite("Promise combinators")
struct PromiseCombinatorTests {
    @Test("the results and the order of the jobs are those of Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)", arguments: ["interpreter", "mapped image", "JIT", "AOT"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(combinatorScript, moduleName: "combinators.js")
        let aotLib = mode == "AOT" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "combinators.js")
                : try vm.loadModule(bytecode, sourceURL: "combinators.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            _ = try vm.run(loaded)
            #expect(try vm.drainMicrotasks())
            let difference = textDifference(vm.readString(try vm.evaluate("result")) ?? "", combinatorExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress): \(difference ?? "")")
        }
    }

    private static let workScript = """
        var out = [], open = [];
        function deferred() { var d = {}; d.p = new Promise(function (r, j) { d.res = r; d.rej = j; }); open.push(d); return d.p; }
        async function wait(i, bad) { await null; if (bad) throw i; return i; }
        function show(name) { return function (v) { out.push(name + JSON.stringify(v)); }; }
        function add(kind, list) { Promise[kind](list).then(show(kind + " "), function (e) { out.push(kind + " no " + (e.errors ? "[" + e.errors + "]" : e)); }); }
        function take() { var s = out.join("|"); out = []; return s; }
        """

    private func take(_ vm: JSVM) throws -> String? {
        #expect(try vm.drainMicrotasks())
        return vm.readString(try vm.evaluate("take()"))
    }

    @Test("combinators of arrays with values and promises do not call Swift")
    func staysInC() throws {
        let vm = JSVM()
        _ = try vm.evaluate(Self.workScript + """
            ;function noop() {}
            var works = {
              all: function () { return Promise.all([wait(1), 2, wait(3.5), Promise.resolve(4), { a: 1 }, [5]]); },
              rejected: function () { return Promise.all([wait(1), wait(2, true), wait(3)]).catch(noop); },
              reactions: function () { var p = wait(1); p.then(noop); p.then(noop); (async function () { await p; })(); return Promise.all([p, p]); },
              allSettled: function () { return Promise.allSettled([wait(1), wait(2, true), 3, wait(0.5)]); },
              any: function () { return Promise.any([wait(1, true), wait(2), wait(3)]); },
              race: function () { return Promise.race([wait(1), wait(2, true)]); },
              empty: function () { return Promise.all([]); }
            };
            async function work(name) { for (var i = 0; i < 50; i++) await works[name](); }
            """)
        let names = ["all", "rejected", "reactions", "allSettled", "any", "race", "empty"]
        for name in names {
            for _ in 0..<2 {
                _ = try vm.evaluate("work('\(name)')")
                #expect(try vm.drainMicrotasks())
            }
        }
        combinatorOps = vm.statePtr.pointee.ops
        vm.statePtr.pointee.ops.callNative = { state, callee, receiver, arguments, count, result in
            combinatorSwiftCalls += 1
            return combinatorOps.callNative(state, callee, receiver, arguments, count, result)
        }
        let settle = vm.settlePromiseHook, react = vm.runReactionHook
        vm.settlePromiseHook = { combinatorSwiftCalls += 1; try settle?($0, $1, $2, $3) }
        vm.runReactionHook = { combinatorSwiftCalls += 1; try react?($0, $1, $2, $3) }
        for name in names {
            combinatorSwiftCalls = 0
            _ = try vm.evaluate("work('\(name)')")
            #expect(try vm.drainMicrotasks())
            #expect(combinatorSwiftCalls < 5, "\(name): \(combinatorSwiftCalls) calls")
        }
    }

    @Test("checkpoints, forks, and snapshots keep combinators that wait")
    func savedState() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate(Self.workScript + """
                ;var a = deferred(), b = deferred();
                ["all", "allSettled", "any", "race"].forEach(function (kind) { add(kind, [a, 1.5, b, a].filter(function (x) { return x !== 1.5 || kind[0] === "a" && kind !== "any"; })); });
                add("all", new Set([a, b])); add("allSettled", (function* () { yield b; yield "g"; })());
                function finish(bad) { open[0].res({ x: 1 }); bad ? open[1].rej("B") : open[1].res("B"); }
                """)
            #expect(try vm.drainMicrotasks())
            let snapshot = try vm.serializeSnapshot()
            // The next checkpoint has the first element of each combinator, and jobs in the queue.
            _ = try vm.evaluate("add('all', [wait(7), wait(8)]); add('allSettled', [Promise.reject(9), 10]);")
            let checkpoint = try vm.checkpoint(drainMicrotasks: false)
            let early = #"allSettled [{"status":"rejected","reason":9},{"status":"fulfilled","value":10}]|all [7,8]"#
            let good = #"any {"x":1}|race {"x":1}|all [{"x":1},1.5,"B",{"x":1}]|allSettled [{"status":"fulfilled","value":{"x":1}},{"status":"fulfilled","value":1.5},{"status":"fulfilled","value":"B"},{"status":"fulfilled","value":{"x":1}}]|all [{"x":1},"B"]|allSettled [{"status":"fulfilled","value":"B"},{"status":"fulfilled","value":"g"}]"#
            let bad = #"any {"x":1}|race {"x":1}|all no B|allSettled [{"status":"fulfilled","value":{"x":1}},{"status":"fulfilled","value":1.5},{"status":"rejected","reason":"B"},{"status":"fulfilled","value":{"x":1}}]|all no B|allSettled [{"status":"rejected","reason":"B"},{"status":"fulfilled","value":"g"}]"#
            for round in 0..<4 {
                let isBad = round % 2 == 1
                let restored = try JSVM(snapshotData: snapshot)
                _ = try restored.evaluate("add('all', [wait(7), wait(8)]); add('allSettled', [Promise.reject(9), 10]);")
                for (label, other) in [("VM", vm), ("fork", try checkpoint.fork()), ("snapshot", restored)] {
                    other.heap.gcStress = gcStress
                    if round < 2 { #expect(try take(other) == early, "\(label), GC stress: \(gcStress)") }
                    _ = try other.evaluate("finish(\(isBad))")
                    let expected = (isBad ? bad : good).split(separator: "|").sorted()
                    let found = (try take(other) ?? "").split(separator: "|").filter { round < 2 || !early.contains($0) }.sorted()
                    #expect(found == expected, "\(label), round \(round), GC stress: \(gcStress)")
                }
                try vm.rollback(to: checkpoint)
            }
        }
    }

    @Test("old promises and combinators with young results")
    func oldAndYoung() throws {
        let script = Self.workScript + """
            ;var kept = [], sum = 0;
            function garbage(n) { var a = []; for (var i = 0; i < n; i++) a.push({ i: i, s: "g" + i }); return a.length; }
            async function rounds() {
              for (var r = 0; r < 12; r++) {
                open = [];
                var ps = []; for (var i = 0; i < 30; i++) ps.push(deferred());
                var qs = [Promise.all(ps), Promise.allSettled(ps), Promise.race(ps), Promise.any(ps), Promise.all(new Set(ps))];
                garbage(2000);
                // Reactions from different times on old promises
                for (var k = 0; k < 6; k++) { qs.push(Promise.all(ps.slice(k))); garbage(300); }
                for (i = 0; i < 30; i++) { open[i].res({ v: i + 0.5, t: "t" + i }); if (i % 7 === 0) { garbage(400); await null; } }
                for (var q of qs) { var v = await q; sum += Array.isArray(v) ? v.reduce(function (s, x) { return s + (x.value || x).v; }, 0) : v.v; if (r % 3 === 0) kept.push(v); }
              }
              for (v of kept) sum += Array.isArray(v) ? (v[v.length - 1].value || v[v.length - 1]).t.length : 1000;
              return sum;
            }
            var result; rounds().then(function (v) { result = v; });
            """
        // The sum from Node.js
        let expected = 56390.0
        let bytecode = try JSCompiler.compile(script, moduleName: "old.js")
        for (nurseryBytes, gcStress, jit) in [(2 * 1024 * 1024, false, false), (4096, false, false), (16_384, false, true), (65_536, false, false), (32_768, true, false)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.heap.gcStress = gcStress
            vm.jitEnabled = jit
            _ = try vm.run(try vm.loadModule(bytecode, sourceURL: "old.js"))
            #expect(try vm.drainMicrotasks())
            #expect(try vm.evaluate("result").asNumber == expected, "nursery: \(nurseryBytes), GC stress: \(gcStress), JIT: \(jit)")
        }
    }

    // Node.js does not have these functions. Each result must be that of the function for iterables with the same
    // values, and the microtask must be the same.
    @Test("allKeyed and allSettledKeyed do the steps of all and allSettled", arguments: [false, true])
    func keyed(gcStress: Bool) throws {
        let vm = JSVM()
        vm.heap.gcStress = gcStress
        _ = try vm.evaluate(Self.workScript + #"""
            ;var keys = ["a", "b", "c", "d"], bad = [];
            var makers = [
              function () { return [1, wait(2), Promise.resolve(3), wait(4.5)]; },
              function () { return [wait(1), wait(2, true), Promise.reject(3), 4]; },
              function () { return [{ then: function (r) { r("t"); } }, { then: function (r, j) { j("u"); } }, wait(5), {}]; },
              function () { var p = wait(6); p.then = function (f, r) { f("own"); r("late"); f("again"); }; return [p, p, wait(7), "x"]; },
              function () { return []; },
            ];
            function text(v) { return JSON.stringify(v && typeof v === "object" && !Array.isArray(v) ? keys.filter(function (k) { return k in v; }).map(function (k) { return v[k]; }) : v); }
            async function run(kind, input) {
              var steps = 0, done = false;
              (function tick() { if (!done && steps++ < 50) queueMicrotask(tick); })();
              var r; try { r = text(await Promise[kind](input)); } catch (e) { r = "no " + e; }
              done = true; return r + " " + steps;
            }
            async function main() {
              for (var i = 0; i < makers.length; i++) for (var kind of ["all", "allSettled"]) {
                var list = makers[i](), object = {};
                list.forEach(function (v, k) { object[keys[k]] = v; });
                var first = await run(kind, list), second = await run(kind + "Keyed", (list = makers[i](), list.forEach(function (v, k) { object[keys[k]] = v; }), object));
                out.push(first); if (first !== second) bad.push(i + kind + ": " + first + " / " + second);
              }
              var r = await Promise.allKeyed({ z: wait(1), get y() { return wait(2); } });
              out.push(Object.getPrototypeOf(r) === null, Object.keys(r).join());
              class S extends Promise {}
              out.push(S.allKeyed({ a: 1 }) instanceof S, (await S.allSettledKeyed({ a: S.reject(1) })).a.reason);
            }
            main().catch(function (e) { bad.push("threw " + e); });
            """#)
        #expect(try vm.drainMicrotasks())
        #expect(vm.readString(try vm.evaluate("bad.join('\\n')")) == "")
        #expect(vm.readString(try vm.evaluate("take()"))?.hasSuffix("|true|z,y|true|1") == true)
    }

    @Test("combinators of a second realm, alone and with promises of the first realm")
    func secondRealm() throws {
        let vm = JSVM()
        let (realmId, otherGlobal) = try vm.createRealm()
        try vm.setProperty(.object(vm.globalObject), atomId: vm.internAtom("other"), value: otherGlobal)
        let script = Self.workScript + #"""
            ;function run(P, Q) {
              function wait(C, v, bad) { return new C(function (r, j) { queueMicrotask(function () { bad ? j(v) : r(v); }); }); }
              ["all", "allSettled", "any", "race"].forEach(function (kind) {
                var q = P[kind]([wait(P, 1, true), wait(Q, 2), wait(P, 3)]), a = P[kind]([wait(Q, 4), Q.resolve(5), 6]);
                out.push(kind + (q instanceof P) + (a.constructor === P));
                q.then(show(kind), function (e) { out.push(kind + " no " + e); }); a.then(show(kind));
              });
              P.any([wait(P, 1, true), Q.reject(2)]).catch(function (e) { out.push(e.name + e.errors); });
            }
            """#
        _ = try vm.evaluate(script)
        try vm.withRealm(realmId) { _ = try vm.evaluate(script) }
        let settled = { (list: String) in "allSettled[" + list + "]" }
        let expected = ["alltruetrue", "allSettledtruetrue", "anytruetrue", "racetruetrue", "all no 1", "all[4,5,6]",
            settled(#"{"status":"rejected","reason":1},{"status":"fulfilled","value":2},{"status":"fulfilled","value":3}"#),
            settled(#"{"status":"fulfilled","value":4},{"status":"fulfilled","value":5},{"status":"fulfilled","value":6}"#), "AggregateError1,2"]
        for _ in 0..<2 {
            for call in ["run(Promise, Promise)", "run(Promise, other.Promise)", "run(other.Promise, Promise)", "run(other.Promise, other.Promise)"] {
                _ = try vm.evaluate(call)
                let found = Set((try take(vm) ?? "").split(separator: "|").map(String.init))
                #expect(found.isSuperset(of: expected), "\(call): \(Set(expected).subtracting(found))")
            }
            try vm.withRealm(realmId) {
                _ = try vm.evaluate("run(Promise, Promise)")
                let found = Set((try take(vm) ?? "").split(separator: "|").map(String.init))
                #expect(found.isSuperset(of: expected), "second realm: \(Set(expected).subtracting(found))")
            }
        }
    }
}
