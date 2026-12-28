import CChamoisABI
import Chamois
import Foundation
import Testing

// Async functions, generators, and async generators (`LLP 0007#resumable-functions`): the code after an
// `await` or `yield` uses the same registers as other code, so these tests look at all that can be alive
// there: local variables, captured variables, operands, active `try` blocks, and open iterators.
// `generatorScript` has the cases of `asyncScript` in the form that TypeScript writes for ES2016. The
// expected strings come from Node.js.
private let asyncScript = #"""
    const out = [], log = [];
    const tick = (v) => Promise.resolve(v);
    async function runCases(name, cases) {
      for (const k of Object.keys(cases)) {
        log.length = 0;
        let r, done = false;
        const hang = new Promise((res) => { let n = 0; (function go() { if (!done) n++ < 2000 ? queueMicrotask(go) : res("HANG"); })(); });
        try { r = JSON.stringify(await Promise.race([cases[k](), hang])); } catch (e) { r = "throws " + e; }
        done = true;
        out.push(name + " " + k + ": " + r + " " + JSON.stringify(log));
      }
    }
    const cases = {
      async switchReturnFinally() { const f = async (y) => { try { await 0; switch (y) { case 1: return "one"; default: log.push("d"); } } finally { log.push("fin"); } return "end"; }; return [await f(1), await f(2)]; },
      async switchContinue() { let n = 0; for (let i = 0; i < 3; i++) { await 0; if (n++ > 20) break; switch (i) { case 1: continue; default: log.push(i); } log.push("after" + i); } },
      async switchBreakLoop() { outer: for (let i = 0; i < 3; i++) { await 0; switch (i) { case 1: break outer; default: log.push(i); } } },
      async switchLabeledContinue() { let n = 0; outer: for (let i = 0; i < 3; i++) { await 0; for (let j = 0; j < 2; j++) { if (n++ > 20) return "loop"; switch (j) { case 1: continue outer; default: log.push(i + ":" + j); } } } },
      async forLetClosure() { const fs = []; for (let i = 0; i < 3; i++) { await 0; fs.push(() => i); } return fs.map((f) => f()); },
      async forLetClosureNoAwait() { await 0; const fs = []; for (let i = 0; i < 3; i++) { fs.push(() => i); } return fs.map((f) => f()); },
      async forLetClosureUpdate() { const fs = []; for (let i = 0; i < 3; i++) { await 0; fs.push(() => i++); } return fs.map((f) => f() + ":" + f()); },
      async whileLetClosure() { const fs = []; let k = 0; while (k < 3) { const q = k; await 0; fs.push(() => q); k++; } return fs.map((f) => f()); },
      async arrayOrder() { let i = 0; const f = () => ++i; return [f(), await tick(f()), f()]; },
      async arrayOrder2() { let x = 1; const g = async () => { x = 5; return 2; }; return [x, await g(), x]; },
      async objectOrder() { let x = 1; const g = async () => { x = 5; return 2; }; return { a: x, b: await g(), c: x }; },
      async newOrder() { let x = 1; const g = async () => { x = 5; return 2; }; class P { constructor(...a) { this.a = a; } } return new P(x, await g(), x).a; },
      async compoundAssign() { let x = 1; const g = async () => { x = 5; return 2; }; x += await g(); return x; },
      async compoundMember() { const o = { x: 1 }; const g = async () => { o.x = 5; return 2; }; o.x += await g(); return o.x; },
      async memberTarget() { let o = { n: "a" }; const first = o; const g = async () => { o = { n: "b" }; return 2; }; o.v = await g(); return [first.v, o.v]; },
      async indexTarget() { let i = 0; const a = []; const g = async () => { i = 3; return 2; }; a[i] = await g(); return a.length; },
      async indexTarget2() { let i = 0; const a = []; a[i++] = await tick(i++); a[i++] = await tick(i); return [a.length, a[0], a[2]]; },
      async templ() { let x = 1; const g = async () => { x = 5; return 2; }; return `${x}-${await g()}-${x}`; },
      async binaryOrder() { let x = 1; const g = async () => { x = 5; return 2; }; return x + await g() + x; },
      async seq() { let x = 1; return (x = 2, await tick(3), x); },
      async callOrder() { let x = 1; const g = async () => { x = 5; return 2; }; const f = (...a) => a; return f(x, await g(), x); },
      async methodOrder() { let o = { f(...a) { return this.n + a; }, n: 1 }; const g = async () => { o = { f() { return "bad"; } }; return 2; }; return o.f(o.n, await g()); },
      async spreadOrder() { let a = [1]; const g = async () => { a = [9]; return 2; }; return [...a, await g(), ...a]; },
      async superCallOrder() { class A { m(v) { return "A" + v + this.k; } } class B extends A { k = 1; async m(v) { return super.m(await tick(v)) + super.m(1); } } return await new B().m(3); },
      async logicalAssign() { let x = 0, y = { v: null }; x ||= await tick(4); y.v ??= await tick(5); let z = 1; z &&= await tick(0); let k = 7; k ||= await tick(log.push("no")); return [x, y.v, z, k]; },
      async logicalAssignShort() { let c = 0; const g = async () => { c++; return 1; }; let k = 7; k ||= await g(); k ??= await g(); let n = 0; n &&= await g(); return [k, n, c]; },
      async destruct() { const { a, b: [c, d = await tick(9)], ...r } = await tick({ a: 1, b: [2], e: 3, f: 4 }); return [a, c, d, r]; },
      async destructAssign() { let a, b; [a, b = await tick(2)] = [1]; ({ a, b } = await tick({ a: b, b: a })); return [a, b]; },
      async deflt() { const f = async (x = 5, y = x + 1) => { await 0; x++; return [x, y, arguments.length]; }; return f(); },
      async tdz() { try { await 0; q; let q = 1; } catch (e) { return e.name; } },
      async constAssign() { const c = 1; await 0; try { c = 2; } catch (e) { return e.name + c; } },
      async shadow() { let x = 1; { let x = 2; await 0; log.push(x); { let x = 3; await 0; log.push(x); } log.push(x); } log.push(x); for (let x = 9; x < 10; x++) { await 0; log.push(x); } return x; },
      async catchVar() { const e = "outer"; try { await Promise.reject("in"); } catch (e) { await 0; log.push(e); } log.push(e); try { throw "p"; } catch (e) { log.push(e); } return e; },
      async catchVarClosure() { const fs = []; for (let i = 0; i < 2; i++) { try { await Promise.reject("in" + i); } catch (e) { await 0; fs.push(() => e); } } return fs.map((f) => f()); },
      async finallyOverride() { const f = async () => { try { return await tick("t"); } finally { await 0; return "f"; } }; return f(); },
      async finallyBreak() { for (let i = 0; i < 3; i++) { try { await 0; if (i === 1) break; log.push(i); } finally { await 0; log.push("f" + i); } } },
      async nestedFinally() { const f = async () => { try { try { await 0; return "r"; } finally { log.push("a"); await 0; } } finally { log.push("b"); } }; return f(); },
      async returnInFor() { const f = async (a) => { await 0; for (let i = 0; i < a.length; i++) { if (a[i] === 3) return i; } return -1; }; return [await f([1, 2, 3]), await f([1])]; },
      async returnInForFinally() { const f = async (a) => { try { await 0; for (const x of a) { if (x === 3) return x; } return -1; } finally { log.push("cleanup"); } }; return [await f([1, 2, 3]), await f([1])]; },
      async forOfReturnCloses() { const it = { [Symbol.iterator]() { return { next: () => ({ value: 1, done: false }), return() { log.push("closed"); return {}; } }; } }; const f = async () => { await 0; for (const x of it) return x; }; const g = async () => { for (const x of it) { await 0; return x; } }; const h = async () => { for (const x of it) { await 0; break; } }; const t = async () => { for (const x of it) { await Promise.reject("E"); } }; await f(); await g(); await h(); try { await t(); } catch (e) { log.push(e); } },
      async doWhile() { let i = 0; do { i++; if (i === 2) continue; await 0; log.push(i); } while (i < await tick(4)); return i; },
      async forNoParts() { let i = 0; for (;;) { await 0; if (++i > 3) break; } return i; },
      async condAwait() { let i = 0; for (; await tick(i < 3); i += await tick(1)) log.push(i); return i; },
      async innerFn() { await 0; function g() { return h() + 1; } function h() { return 1; } return g(); },
      async varHoist() { log.push(v); await 0; if (true) { var v = 1; } log.push(v); for (var w = 0; w < 2; w++) { } return [v, w]; },
      async argsAlias() { const f = async function (a, b) { await 0; arguments[0] = 9; return [a, arguments.length, arguments[1]]; }; return f(1, 2, 3); },
      async thisUse() { const o = { k: 5, async m() { await 0; const f = () => this.k; return f() + this.k; } }; return o.m(); },
      async labeledBlock() { a: { await 0; if (log.length === 0) break a; log.push("no"); } b: { log.push("x"); break b; } return "ok"; },
      async evalUse() { let x = 1; await 0; return (0, eval)("1+1") + x; },
      async optional() { let o = null; const r = [o?.x[await tick(1)], o?.f(await tick(2))]; o = { f(v) { return this === o ? v : "bad"; }, x: [1, 2] }; return [r, o?.x[await tick(1)], o?.f(await tick(2)), o.g?.(await tick(3))]; },
      async throwInLoop() { let s = ""; for (let i = 0; i < 3; i++) { try { if (i === 1) throw "e" + i; await 0; s += i; } catch (e) { s += e; } } return s; },
      async manyVars() { let a = 1, b = 2, c = 3, d = 4; await 0; a += b; await 0; c += d; await 0; const e = a * c; for (let i = 0; i < 100; i++) { a += i; } await 0; return [a, b, c, d, e]; },
      async updateCond() { let i = 0; const a = [10, 20, 30]; let s = 0; while (i < a.length) s += a[i++] * await tick(2); return s; },
      async delOp() { const o = { a: 1, b: 2 }; await 0; return [delete o[await tick("a")], Object.keys(o)]; },
      async typeofUndecl() { await 0; return typeof notDefined + typeof (await tick(1)); },
      async classIn() { class A { static x = 1; async f() { return A.x + await tick(1); } } await 0; return new A().f(); },
      async forInAwait() { const o = { a: 1, b: 2, c: 3 }; let s = ""; for (const k in o) { await 0; if (k === "b") continue; s += k; } for (const k in o) { if (k === "b") break; s += k; } return s; },
      async switchAwait() { let s = ""; for (let i = 0; i < 5; i++) { switch (i) { case 0: s += "z"; case await tick(1): s += "o"; break; case 2: { let q = await tick("t"); s += q; continue; } case 3: if (await tick(true)) break; s += "bad"; default: s += "d"; } s += "|"; } return s; },
      async ternaryAwait() { let x = 1; const g = async () => { x = 5; return 2; }; return [x ? await g() : 3, x ? 4 : await g(), x]; },
      async asyncArrowArgs() { const f = async (...r) => { await 0; r.push(1); return r; }; return f(4, 5); },
      async genDelegateNo() { async function* g() { for (let i = 0; i < 3; i++) { yield i; await 0; } } const out = []; for await (const v of g()) { if (v === 1) continue; out.push(v); } return out; },
    };
    var result = "";
    runCases("async", cases).then(() => { result = out.join("\n"); });
    """#

private let asyncExpected = #"""
    async switchReturnFinally: ["one","end"] ["fin","d","fin"]
    async switchContinue: undefined [0,"after0",2,"after2"]
    async switchBreakLoop: undefined [0]
    async switchLabeledContinue: undefined ["0:0","1:0","2:0"]
    async forLetClosure: [0,1,2] []
    async forLetClosureNoAwait: [0,1,2] []
    async forLetClosureUpdate: ["0:1","1:2","2:3"] []
    async whileLetClosure: [0,1,2] []
    async arrayOrder: [1,2,3] []
    async arrayOrder2: [1,2,5] []
    async objectOrder: {"a":1,"b":2,"c":5} []
    async newOrder: [1,2,5] []
    async compoundAssign: 3 []
    async compoundMember: 3 []
    async memberTarget: [2,null] []
    async indexTarget: 1 []
    async indexTarget2: [3,1,3] []
    async templ: "1-2-5" []
    async binaryOrder: 8 []
    async seq: 2 []
    async callOrder: [1,2,5] []
    async methodOrder: "11,2" []
    async spreadOrder: [1,2,9] []
    async superCallOrder: "A31A11" []
    async logicalAssign: [4,5,0,7] []
    async logicalAssignShort: [7,0,0] []
    async destruct: [1,2,9,{"e":3,"f":4}] []
    async destructAssign: [2,1] []
    async deflt: [6,6,0] []
    async tdz: "ReferenceError" []
    async constAssign: "TypeError1" []
    async shadow: 1 [2,3,2,1,9]
    async catchVar: "outer" ["in","outer","p"]
    async catchVarClosure: ["in0","in1"] []
    async finallyOverride: "f" []
    async finallyBreak: undefined [0,"f0","f1"]
    async nestedFinally: "r" ["a","b"]
    async returnInFor: [2,-1] []
    async returnInForFinally: [3,-1] ["cleanup","cleanup"]
    async forOfReturnCloses: undefined ["closed","closed","closed","closed","E"]
    async doWhile: 4 [1,3,4]
    async forNoParts: 4 []
    async condAwait: 3 [0,1,2]
    async innerFn: 2 []
    async varHoist: [1,2] [null,1]
    async argsAlias: [9,3,2] []
    async thisUse: 10 []
    async labeledBlock: "ok" ["x"]
    async evalUse: 3 []
    async optional: [[null,null],2,2,null] []
    async throwInLoop: "0e12" []
    async manyVars: [4953,2,7,4,21] []
    async updateCond: 120 []
    async delOp: [true,["b"]] []
    async typeofUndecl: "undefinednumber" []
    async classIn: 2 []
    async forInAwait: "aca" []
    async switchAwait: "zo|o|t|d|" []
    async ternaryAwait: [2,4,5] []
    async asyncArrowArgs: [4,5,1] []
    async genDelegateNo: [0,2] []
    """#

private let generatorScript = #"""
    const out = [], log = [];
    const tick = (v) => Promise.resolve(v);
    async function runCases(name, cases) {
      for (const k of Object.keys(cases)) {
        log.length = 0;
        let r, done = false;
        const hang = new Promise((res) => { let n = 0; (function go() { if (!done) n++ < 2000 ? queueMicrotask(go) : res("HANG"); })(); });
        try { r = JSON.stringify(await Promise.race([cases[k](), hang])); } catch (e) { r = "throws " + e; }
        done = true;
        out.push(name + " " + k + ": " + r + " " + JSON.stringify(log));
      }
    }
    const run = (self, args, f) => new Promise((resolve, reject) => {
      const g = f.apply(self, args || []);
      const step = (r) => r.done ? resolve(r.value) : Promise.resolve(r.value).then((v) => next("next", v), (e) => next("throw", e));
      const next = (m, v) => { try { step(g[m](v)); } catch (e) { reject(e); } };
      next("next");
    });
    const __rest = (s, e) => { const t = {}; for (const p in s) if (!e.includes(p)) t[p] = s[p]; return t; };
    const cases = { switchReturnFinally() { return run(this, void 0, function* () { const f = (y) => run(this, void 0, function* () { try { yield 0; switch (y) { case 1: return "one";
    default: log.push("d"); } } finally { log.push("fin"); } return "end"; }); return [yield f(1), yield f(2)]; }); }, switchContinue() {
    return run(this, void 0, function* () { let n = 0; for (let i = 0; i < 3; i++) { yield 0; if (n++ > 20) break; switch (i) { case 1: continue; default: log.push(i); } log.push("after" + i); } }); },
    switchBreakLoop() { return run(this, void 0, function* () { outer: for (let i = 0; i < 3; i++) { yield 0; switch (i) { case 1: break outer; default: log.push(i); } } }); }, switchLabeledContinue() {
    return run(this, void 0, function* () { let n = 0; outer: for (let i = 0; i < 3; i++) { yield 0; for (let j = 0; j < 2; j++) { if (n++ > 20) return "loop"; switch (j) { case 1: continue outer;
    default: log.push(i + ":" + j); } } } }); }, forLetClosure() { return run(this, void 0, function* () { const fs = []; for (let i = 0; i < 3; i++) { yield 0; fs.push(() => i);
    } return fs.map((f) => f()); }); }, forLetClosureNoAwait() { return run(this, void 0, function* () { yield 0; const fs = []; for (let i = 0; i < 3; i++) { fs.push(() => i);
    } return fs.map((f) => f()); }); }, forLetClosureUpdate() { return run(this, void 0, function* () { const fs = []; for (let i = 0; i < 3; i++) { yield 0; fs.push(() => i++);
    } return fs.map((f) => f() + ":" + f()); }); }, whileLetClosure() { return run(this, void 0, function* () { const fs = []; let k = 0; while (k < 3) { const q = k; yield 0; fs.push(() => q); k++;
    } return fs.map((f) => f()); }); }, arrayOrder() { return run(this, void 0, function* () { let i = 0; const f = () => ++i; return [f(), yield tick(f()), f()]; }); }, arrayOrder2() {
    return run(this, void 0, function* () { let x = 1; const g = () => run(this, void 0, function* () { x = 5; return 2; }); return [x, yield g(), x]; }); }, objectOrder() {
    return run(this, void 0, function* () { let x = 1; const g = () => run(this, void 0, function* () { x = 5; return 2; }); return { a: x, b: yield g(), c: x }; }); }, newOrder() {
    return run(this, void 0, function* () { let x = 1; const g = () => run(this, void 0, function* () { x = 5; return 2; }); class P { constructor(...a) { this.a = a; }
    } return new P(x, yield g(), x).a; }); }, compoundAssign() {
    return run(this, void 0, function* () { let x = 1; const g = () => run(this, void 0, function* () { x = 5; return 2; }); x += yield g(); return x; }); }, compoundMember() {
    return run(this, void 0, function* () { const o = { x: 1 }; const g = () => run(this, void 0, function* () { o.x = 5; return 2; }); o.x += yield g(); return o.x; }); }, memberTarget() {
    return run(this, void 0, function* () { let o = { n: "a" }; const first = o; const g = () => run(this, void 0, function* () { o = { n: "b" }; return 2; }); o.v = yield g(); return [first.v, o.v]; });
    }, indexTarget() { return run(this, void 0, function* () { let i = 0; const a = []; const g = () => run(this, void 0, function* () { i = 3; return 2; }); a[i] = yield g(); return a.length; }); },
    indexTarget2() { return run(this, void 0, function* () { let i = 0; const a = []; a[i++] = yield tick(i++); a[i++] = yield tick(i); return [a.length, a[0], a[2]]; }); }, templ() {
    return run(this, void 0, function* () { let x = 1; const g = () => run(this, void 0, function* () { x = 5; return 2; }); return `${x}-${yield g()}-${x}`; }); }, binaryOrder() {
    return run(this, void 0, function* () { let x = 1; const g = () => run(this, void 0, function* () { x = 5; return 2; }); return x + (yield g()) + x; }); }, seq() {
    return run(this, void 0, function* () { let x = 1; return (x = 2, yield tick(3), x); }); }, callOrder() {
    return run(this, void 0, function* () { let x = 1; const g = () => run(this, void 0, function* () { x = 5; return 2; }); const f = (...a) => a; return f(x, yield g(), x); }); }, methodOrder() {
    return run(this, void 0, function* () { let o = { f(...a) { return this.n + a; }, n: 1 }; const g = () => run(this, void 0, function* () { o = { f() { return "bad"; } }; return 2; }); return o.f(o.n, yield g()); });
    }, spreadOrder() { return run(this, void 0, function* () { let a = [1]; const g = () => run(this, void 0, function* () { a = [9]; return 2; }); return [...a, yield g(), ...a]; }); }, superCallOrder() {
    return run(this, void 0, function* () { class A { m(v) { return "A" + v + this.k; } } class B extends A { constructor() { super(...arguments); this.k = 1; } m(v) { const _super = Object.create(null, {
    m: { get: () => super.m } }); return run(this, void 0, function* () { return _super.m.call(this, yield tick(v)) + _super.m.call(this, 1); }); } } return yield new B().m(3); }); }, logicalAssign() {
    return run(this, void 0, function* () { var _a; let x = 0, y = { v: null }; x || (x = yield tick(4)); (_a = y.v) !== null && _a !== void 0 ? _a : (y.v = yield tick(5)); let z = 1; z && (z = yield tick(0)); let k = 7; k || (k = yield tick(log.push("no"))); return [x, y.v, z, k]; });
    }, logicalAssignShort() {
    return run(this, void 0, function* () { let c = 0; const g = () => run(this, void 0, function* () { c++; return 1; }); let k = 7; k || (k = yield g()); k !== null && k !== void 0 ? k : (k = yield g()); let n = 0; n && (n = yield g()); return [k, n, c]; });
    }, destruct() { return run(this, void 0, function* () { const _a = yield tick({ a: 1, b: [2], e: 3, f: 4 }), { a, b: [c, d = yield tick(9)] } = _a, r = __rest(_a, ["a", "b"]); return [a, c, d, r]; });
    }, destructAssign() { return run(this, void 0, function* () { let a, b; [a, b = yield tick(2)] = [1]; ({ a, b } = yield tick({ a: b, b: a })); return [a, b]; }); }, deflt() {
    var arguments_1 = arguments;
    return run(this, void 0, function* () { const f = (...args_1) => run(this, [...args_1], function* (x = 5, y = x + 1) { yield 0; x++; return [x, y, arguments_1.length]; }); return f(); }); }, tdz() {
    return run(this, void 0, function* () { try { yield 0; q; let q = 1; } catch (e) { return e.name; } }); }, constAssign() { return run(this, void 0, function* () { const c = 1; yield 0; try { c = 2; }
    catch (e) { return e.name + c; } }); }, shadow() { return run(this, void 0, function* () { let x = 1; { let x = 2; yield 0; log.push(x); { let x = 3; yield 0; log.push(x); } log.push(x);
    } log.push(x); for (let x = 9; x < 10; x++) { yield 0; log.push(x); } return x; }); }, catchVar() { return run(this, void 0, function* () { const e = "outer"; try { yield Promise.reject("in"); }
    catch (e) { yield 0; log.push(e); } log.push(e); try { throw "p"; } catch (e) { log.push(e); } return e; }); }, catchVarClosure() {
    return run(this, void 0, function* () { const fs = []; for (let i = 0; i < 2; i++) { try { yield Promise.reject("in" + i); } catch (e) { yield 0; fs.push(() => e); } } return fs.map((f) => f()); }); },
    finallyOverride() { return run(this, void 0, function* () { const f = () => run(this, void 0, function* () { try { return yield tick("t"); } finally { yield 0; return "f"; } }); return f(); }); },
    finallyBreak() { return run(this, void 0, function* () { for (let i = 0; i < 3; i++) { try { yield 0; if (i === 1) break; log.push(i); } finally { yield 0; log.push("f" + i); } } }); },
    nestedFinally() { return run(this, void 0, function* () { const f = () => run(this, void 0, function* () { try { try { yield 0; return "r"; } finally { log.push("a"); yield 0; } } finally {
    log.push("b"); } }); return f(); }); }, returnInFor() { return run(this, void 0, function* () { const f = (a) => run(this, void 0, function* () { yield 0; for (let i = 0; i < a.length; i++) {
    if (a[i] === 3) return i; } return -1; }); return [yield f([1, 2, 3]), yield f([1])]; }); }, returnInForFinally() {
    return run(this, void 0, function* () { const f = (a) => run(this, void 0, function* () { try { yield 0; for (const x of a) { if (x === 3) return x; } return -1; } finally { log.push("cleanup");
    } }); return [yield f([1, 2, 3]), yield f([1])]; }); }, forOfReturnCloses() {
    return run(this, void 0, function* () { const it = { [Symbol.iterator]() { return { next: () => ({ value: 1, done: false }), return() { log.push("closed"); return {}; } }; } }; const f = () => run(this, void 0, function* () { yield 0; for (const x of it)
    return x; }); const g = () => run(this, void 0, function* () { for (const x of it) { yield 0; return x; } }); const h = () => run(this, void 0, function* () { for (const x of it) { yield 0; break;
    } }); const t = () => run(this, void 0, function* () { for (const x of it) { yield Promise.reject("E"); } }); yield f(); yield g(); yield h(); try { yield t(); } catch (e) { log.push(e); } }); },
    doWhile() { return run(this, void 0, function* () { let i = 0; do { i++; if (i === 2) continue; yield 0; log.push(i); } while (i < (yield tick(4))); return i; }); }, forNoParts() {
    return run(this, void 0, function* () { let i = 0; for (;;) { yield 0; if (++i > 3) break; } return i; }); }, condAwait() {
    return run(this, void 0, function* () { let i = 0; for (; yield tick(i < 3); i += yield tick(1)) log.push(i); return i; }); }, innerFn() {
    return run(this, void 0, function* () { yield 0; function g() { return h() + 1; } function h() { return 1; } return g(); }); }, varHoist() {
    return run(this, void 0, function* () { log.push(v); yield 0; if (true) { var v = 1; } log.push(v); for (var w = 0; w < 2; w++) { } return [v, w]; }); }, argsAlias() {
    return run(this, void 0, function* () { const f = function (a, b) { var arguments_2 = arguments;
    return run(this, void 0, function* () { yield 0; arguments_2[0] = 9; return [a, arguments_2.length, arguments_2[1]]; }); }; return f(1, 2, 3); }); }, thisUse() {
    return run(this, void 0, function* () { const o = { k: 5, m() { return run(this, void 0, function* () { yield 0; const f = () => this.k; return f() + this.k; }); } }; return o.m(); }); },
    labeledBlock() { return run(this, void 0, function* () { a: { yield 0; if (log.length === 0) break a; log.push("no"); } b: { log.push("x"); break b; } return "ok"; }); }, evalUse() {
    return run(this, void 0, function* () { let x = 1; yield 0; return (0, eval)("1+1") + x; }); }, optional() {
    return run(this, void 0, function* () { var _a; let o = null; const r = [o === null || o === void 0 ? void 0 : o.x[yield tick(1)], o === null || o === void 0 ? void 0 : o.f(yield tick(2))]; o = { f(v) { return this === o ? v : "bad"; }, x: [1, 2] }; return [r, o === null || o === void 0 ? void 0 : o.x[yield tick(1)], o === null || o === void 0 ? void 0 : o.f(yield tick(2)), (_a = o.g) === null || _a === void 0 ? void 0 : _a.call(o, yield tick(3))]; });
    }, throwInLoop() { return run(this, void 0, function* () { let s = ""; for (let i = 0; i < 3; i++) { try { if (i === 1) throw "e" + i; yield 0; s += i; } catch (e) { s += e; } } return s; }); },
    manyVars() { return run(this, void 0, function* () { let a = 1, b = 2, c = 3, d = 4; yield 0; a += b; yield 0; c += d; yield 0; const e = a * c; for (let i = 0; i < 100; i++) { a += i;
    } yield 0; return [a, b, c, d, e]; }); }, updateCond() { return run(this, void 0, function* () { let i = 0; const a = [10, 20, 30]; let s = 0; while (i < a.length)
    s += a[i++] * (yield tick(2)); return s; }); }, delOp() { return run(this, void 0, function* () { const o = { a: 1, b: 2 }; yield 0; return [delete o[yield tick("a")], Object.keys(o)]; }); },
    typeofUndecl() { return run(this, void 0, function* () { yield 0; return typeof notDefined + typeof (yield tick(1)); }); }, classIn() { return run(this, void 0, function* () { class A { f() {
    return run(this, void 0, function* () { return A.x + (yield tick(1)); }); } } A.x = 1; yield 0; return new A().f(); }); }, forInAwait() {
    return run(this, void 0, function* () { const o = { a: 1, b: 2, c: 3 }; let s = ""; for (const k in o) { yield 0; if (k === "b") continue; s += k; } for (const k in o) { if (k === "b") break; s += k;
    } return s; }); }, switchAwait() { return run(this, void 0, function* () { let s = ""; for (let i = 0; i < 5; i++) { switch (i) { case 0: s += "z"; case yield tick(1): s += "o"; break; case 2: {
    let q = yield tick("t"); s += q; continue; } case 3: if (yield tick(true)) break; s += "bad"; default: s += "d"; } s += "|"; } return s; }); }, ternaryAwait() {
    return run(this, void 0, function* () { let x = 1; const g = () => run(this, void 0, function* () { x = 5; return 2; }); return [x ? yield g() : 3, x ? 4 : yield g(), x]; }); }, asyncArrowArgs() {
    return run(this, void 0, function* () { const f = (...r) => run(this, void 0, function* () { yield 0; r.push(1); return r; }); return f(4, 5); }); }, };
    var result = "";
    runCases("gen", cases).then(() => { result = out.join("\n"); });
    """#

private let generatorExpected = #"""
    gen switchReturnFinally: ["one","end"] ["fin","d","fin"]
    gen switchContinue: undefined [0,"after0",2,"after2"]
    gen switchBreakLoop: undefined [0]
    gen switchLabeledContinue: undefined ["0:0","1:0","2:0"]
    gen forLetClosure: [0,1,2] []
    gen forLetClosureNoAwait: [0,1,2] []
    gen forLetClosureUpdate: ["0:1","1:2","2:3"] []
    gen whileLetClosure: [0,1,2] []
    gen arrayOrder: [1,2,3] []
    gen arrayOrder2: [1,2,5] []
    gen objectOrder: {"a":1,"b":2,"c":5} []
    gen newOrder: [1,2,5] []
    gen compoundAssign: 3 []
    gen compoundMember: 3 []
    gen memberTarget: [2,null] []
    gen indexTarget: 1 []
    gen indexTarget2: [3,1,3] []
    gen templ: "1-2-5" []
    gen binaryOrder: 8 []
    gen seq: 2 []
    gen callOrder: [1,2,5] []
    gen methodOrder: "11,2" []
    gen spreadOrder: [1,2,9] []
    gen superCallOrder: "A31A11" []
    gen logicalAssign: [4,5,0,7] []
    gen logicalAssignShort: [7,0,0] []
    gen destruct: [1,2,9,{"e":3,"f":4}] []
    gen destructAssign: [2,1] []
    gen deflt: [6,6,0] []
    gen tdz: "ReferenceError" []
    gen constAssign: "TypeError1" []
    gen shadow: 1 [2,3,2,1,9]
    gen catchVar: "outer" ["in","outer","p"]
    gen catchVarClosure: ["in0","in1"] []
    gen finallyOverride: "f" []
    gen finallyBreak: undefined [0,"f0","f1"]
    gen nestedFinally: "r" ["a","b"]
    gen returnInFor: [2,-1] []
    gen returnInForFinally: [3,-1] ["cleanup","cleanup"]
    gen forOfReturnCloses: undefined ["closed","closed","closed","closed","E"]
    gen doWhile: 4 [1,3,4]
    gen forNoParts: 4 []
    gen condAwait: 3 [0,1,2]
    gen innerFn: 2 []
    gen varHoist: [1,2] [null,1]
    gen argsAlias: [9,3,2] []
    gen thisUse: 10 []
    gen labeledBlock: "ok" ["x"]
    gen evalUse: 3 []
    gen optional: [[null,null],2,2,null] []
    gen throwInLoop: "0e12" []
    gen manyVars: [4953,2,7,4,21] []
    gen updateCond: 120 []
    gen delOp: [true,["b"]] []
    gen typeofUndecl: "undefinednumber" []
    gen classIn: 2 []
    gen forInAwait: "aca" []
    gen switchAwait: "zo|o|t|d|" []
    gen ternaryAwait: [2,4,5] []
    gen asyncArrowArgs: [4,5,1] []
    """#

private let patternScript = #"""
    const L = [], out = [];
    function run(g, ...vals) { const out = []; let r = g.next(); let i = 0; while (!r.done && i < 50) { out.push(r.value); r = g.next(vals[i++]); } out.push("=>", r.value); return JSON.stringify(out); }
    function* p1() { const { a = yield 1, b: [c = yield 2, ...d] = yield 3 } = {}; return [a, c, d]; }
    function* p2() { let a, b, o = {}; [a = yield 1, o[yield 2] = yield 3, ...o.rest] = [undefined, undefined, 7, 8]; return [a, o]; }
    function* p3() { let k; ({ [yield 1]: k = yield 2, ...o } = { x: 1, y: 2 }); return [k, o]; } var o;
    function* p4() { for (const [a = yield 1, b = yield 2] of [[], [5], [6, 7]]) L.push(a, b); return L.splice(0); }
    function* p5() { for (const { x = yield 0 } of [{}, { x: 4 }]) { L.push(x); if (x === "s") continue; yield x; } return L.splice(0); }
    function* p6() { let x = 1; x += yield x; x *= (yield x) + (yield x); return x; }
    function* p7() { const f = (a) => a + x; let x = yield 1; return [f(1), `${yield 2}-${x}-${yield 3}`, (yield 4) ? yield 5 : yield 6]; }
    function* p8() { const a = [1, 2, 3]; a[yield 0] = yield 1; a[(yield 2)]++; delete a[yield 3]; return [a, (yield 4) in a, typeof (yield 5), (yield, yield)]; }
    function* p9() { return new (yield 1)(yield 2, ...(yield 3)); }
    function* p10() { label: for (const a of [1, 2, 3]) { for (const b of [1, 2]) { const c = yield a * b; if (c === 1) continue label; if (c === 2) break label; L.push([a, b, c]); } } return L.splice(0); }
    function* p11() { try { yield 1; } finally { L.push("f"); yield 2; } return L.splice(0); }
    function* p12() { switch (yield 1) { case yield 2: L.push("a"); case 9: L.push(yield 3); break; default: L.push("d"); } return L.splice(0); }
    function* p13(a, b = 2, ...c) { yield a; arguments[0] = 5; yield a; return [a, b, c, arguments.length]; }
    function* p14() { const o = { a: yield 1, [yield 2]: yield 3, get z() { return 5; }, ...(yield 4), m() { return super.toString === Object.prototype.toString; } }; return [o, o.m()]; }
    function* p15() { class A { static x = 1; [yield 1]() { return 7; } static [yield 2] = 3; } return [new A().k(), A.s]; }
    function* p16() { return yield* (function* () { const r = yield 1; return r + (yield 2); })(); }
    function* p17() { let i = 0; const fs = []; while (i < 3) { let j = i++; fs.push(() => j); yield j; j += 10; } for (let k = 0; k < 2; k++) { fs.push(() => k); yield; k += 0; } return fs.map((f) => f()); }
    function* p18() { const x = yield 1 ?? 2; const y = (yield x)?.b?.[yield 3]?.(yield 4); return y; }
    out.push(run(p1(), 1, [undefined, 4, 5], 9)); out.push(run(p1(), undefined, [1, 2]));
    out.push(run(p2(), "A", "k", "V")); out.push(run(p3(), "x", 5)); out.push(run(p3(), "q", 5));
    out.push(run(p4(), 1, 2, 3)); out.push(run(p5(), "s", 1, 2)); out.push(run(p6(), 2, 3, 4)); out.push(run(p7(), 2, 3, 4, 0, 5, 6));
    out.push(run(p8(), 1, 9, 0, 2, 0, "s", 1, 2)); out.push(run(p9(), Array, 1, [2, 3])); out.push(run(p10(), 0, 1, 0, 0, 2)); out.push(run(p11()));
    out.push(run(p12(), 3, 3, 8)); out.push(run(p12(), 3, 4)); out.push(run(p12(), 9, 4)); out.push(run(p13(1, undefined, 3, 4)));
    out.push(run(p14(), 1, "b", 3, { q: 1 })); out.push(run(p15(), "k", "s")); out.push(run(p16(), 1, 2)); out.push(run(p17())); out.push(run(p18(), 1, { b: { c: (x) => x * 2 } }, "c", 21));
    async function ua() { try { L.push("a"); await 0; L.push("b"); L.push(x); let x = 1; L.push("no"); } catch (e) { L.push(e.name + ":" + e.message); } }
    async function ub(n) { for (let i = 0; i < 3; i++) { try { await 0; if (i === n) L.push(x); let x = i; await 0; L.push(x); } catch (e) { L.push(e.name); } } }
    async function uc(n) { try { await 0; L.push("s"); const g = () => y; if (n) g(); await 0; L.push("t"); let y = 4; await 0; L.push(g()); } catch (e) { L.push(e.name); } }
    async function ud(n) { try { switch (n) { case 0: let z = 1; await 0; L.push(z); break; case 1: await 0; L.push("in1"); L.push(z); } } catch (e) { L.push(e.name); } }
    async function ue(n) { try { await 0; x = 5; let x; L.push("no"); } catch (e) { L.push(e.name); } try { await 0; class A extends A {} } catch (e) { L.push(e.name); } try { await 0; let q = await q; } catch (e) { L.push(e.name); } }
    function* ug(n) { try { yield 1; L.push(typeof w); let w = 1; } catch (e) { L.push(e.name); } }
    async function* ag() { try { const x = yield 1; L.push(x); yield* [Promise.resolve(2), 3]; yield* (async function* () { yield 4; return 5; })(); } finally { L.push("fin"); } }
    (async () => {
      for await (const v of ag()) L.push(v); out.push(L.splice(0).join());
      for await (const v of ag()) { L.push(v); if (v === 2) break; } out.push(L.splice(0).join());
      const g = ag(); out.push(JSON.stringify(await Promise.all([g.next(), g.next("q"), g.return(8), g.next()])), L.splice(0).join());
      const h = ag(); await h.next(); try { await h.throw(new Error("t")); } catch (e) { out.push(e.message, L.splice(0).join()); }
      for await (const { a = await 5, b: [c] = await [6] } of [{}, { a: 1, b: [2] }]) L.push(a, c); out.push(L.splice(0).join());
      await ua(); await ub(1); await uc(0); await uc(1); await ud(0); await ud(1); await ue(); [...ug()]; out.push(L.splice(0).join());
      result = out.join("\n");
    })();
    var result = "";
    """#

private let patternExpected = #"""
    [1,3,2,"=>",[1,9,[4,5]]]
    [1,3,"=>",[null,1,[2]]]
    [1,2,3,"=>",["A",{"k":"V","rest":[7,8]}]]
    [1,"=>",[1,{"y":2}]]
    [1,2,"=>",[5,{"x":1,"y":2}]]
    [1,2,2,"=>",[1,2,5,3,6,7]]
    [0,4,"=>",["s",4]]
    [1,3,3,"=>",21]
    [1,2,3,4,6,"=>",[3,"3-2-4",5]]
    [0,1,2,3,4,5,null,null,"=>",[[2,9,null],true,"string",2]]
    [1,2,3,"=>",[1,2,3]]
    [1,2,2,4,3,"=>",[[1,1,0],[2,1,0],[2,2,0]]]
    [1,2,"=>",["f"]]
    [1,2,3,"=>",["a",8]]
    [1,2,"=>",["d"]]
    [1,2,3,"=>",[null]]
    [1,1,"=>",[1,2,[3,4],4]]
    [1,2,3,4,"=>",[{"a":1,"b":3,"z":5,"q":1},true]]
    [1,2,"=>",[7,3]]
    [1,2,"=>",3]
    [0,1,2,null,null,"=>",[10,11,12,0,1]]
    [1,1,3,4,"=>",42]
    1,,2,3,4,fin
    1,,2,fin
    [{"value":1,"done":false},{"value":2,"done":false},{"value":8,"done":true},{"done":true}]
    q,fin
    t
    fin
    5,6,1,2
    a,b,ReferenceError:Cannot access 'x' before initialization,0,ReferenceError,2,s,t,4,s,ReferenceError,1,in1,ReferenceError,ReferenceError,ReferenceError,ReferenceError,ReferenceError
    """#

private let finallyScript = #"""
    const out = [], L = [];
    const t = (name, f) => { let r; try { r = JSON.stringify(f()); } catch (e) { r = "throws " + (e && e.name || e); } out.push(name + ": " + r + " " + L.splice(0).join()); };
    const iter = (n) => ({ [Symbol.iterator]() { let i = 0; return { next: () => ({ done: i >= n, value: i++ }), return() { L.push("close"); return {}; } }; } });
    t("copy sees the outer scope", () => { let x = 1; try { let x = 2; return x; } finally { L.push(x); } });
    t("iterator closes before finally", () => { try { for (const x of iter(3)) { return x; } } finally { L.push("fin"); } });
    t("iterator around finally", () => { for (const x of iter(3)) { try { if (x) return x; continue; } finally { L.push("fin" + x); } } });
    t("break in finally", () => { a: for (;;) { try { return 1; } finally { for (;;) { break; } L.push("after"); break a; } } return 2; });
    t("labels in finally", () => { l: { try { l2: { return 1; } } finally { l2: { break l2; } l3: for (;;) { break l3; } } } });
    t("declarations in finally", () => { try { return 1; } finally { function q() { return 7; } let z = () => w; let w = 5; L.push(q(), z()); } });
    t("labels in finally at break", () => { o: for (let i = 0; i < 2; i++) { try { l: { continue o; } } finally { l: { L.push(i); break l; } } } });
    t("nested finally", () => { try { try { return L.push("r"); } finally { let r = "a"; L.push(r); } } finally { let r = "b"; L.push(r); } });
    t("finally throws", () => { try { try { return 1; } finally { throw new RangeError("x"); } } catch (e) { return e.name; } finally { L.push("fin"); } });
    t("finally returns", () => { for (const x of iter(3)) { try { throw 1; } finally { return "f" + x; } } });
    t("throw in for of in finally", () => { try { return "r"; } finally { for (const x of iter(2)) L.push(x); try { for (const x of iter(2)) throw "t"; } catch (e) { L.push(e); } } });
    t("switch in try", () => { const f = (y) => { try { switch (y) { case 1: return "one"; case 2: { let q = 4; return q; } default: L.push("d"); } } finally { let q = "fin"; L.push(q); } return "end"; }; return [f(1), f(2), f(3)]; });
    t("closures", () => { const fs = []; for (let i = 0; i < 3; i++) { try { if (i === 1) continue; fs.push(() => i); } finally { let k = i * 2; fs.push(() => k); } } return fs.map((f) => f()); });
    const key = { toString() { L.push("ts"); return "k1"; } }, s = Symbol("q"), l = (x) => { L.push(x); return x; };
    class A { [l("a")]() {} static [l("b")] = L.push("vb"); [l("c")]() {} [l("d")] = 1; static { L.push("block"); } get [l("e")]() { return 1; } static [l("f")]() {} static g = L.push("vg"); }
    t("computed class names", () => [Object.getOwnPropertyNames(A.prototype), Object.getOwnPropertyNames(A), A.prototype.a.name, new A().d]);
    class B { static x = 1; [key]() { return 1; } [s] = 2; get [key + "g"]() { return this[s]; } set [key + "g"](v) { this[s] = v; } [1 + 1] = 5; async *[l("ag")]() { yield 1; } }
    t("computed class names 2", () => { const b = new B(); b.k1g = 9; return [b.k1(), b.k1g, b[2], b[s], Object.getOwnPropertyNames(B.prototype), B.prototype.k1.name]; });
    var result = out.join("\n");
    """#

private let finallyExpected = #"""
    copy sees the outer scope: 2 1
    iterator closes before finally: 0 close,fin
    iterator around finally: 1 fin0,fin1,close
    break in finally: 2 after
    labels in finally: 1 
    declarations in finally: 1 7,5
    labels in finally at break: undefined 0,1
    nested finally: 1 r,a,b
    finally throws: "RangeError" fin
    finally returns: "f0" close
    throw in for of in finally: "r" 0,1,close,t
    switch in try: ["one",4,"end"] fin,fin,d,fin
    closures: [0,0,2,2,4] 
    computed class names: [["constructor","a","c","e"],["length","name","prototype","f","b","g"],"a",1] a,b,c,d,e,f,vb,block,vg
    computed class names 2: [1,9,5,9,["constructor","k1","k1g","ag"],"k1"] ts,ts,ts,ag
    """#

private let tickScript = #"""
    const out = [];
    let now = 0, stop = false;
    const clock = (n) => { now = 0; let k = 0; (function go() { now = k; if (k++ < n) queueMicrotask(go); })(); };
    const log = (x) => out.push(now + ":" + x);
    const wait = async (n) => { while (n--) await null; };
    async function* a() { log("a1"); yield 1; log("a2"); await null; log("a3"); yield Promise.resolve(2); log("a4"); return 3; }
    async function* b() { try { const r = yield* a(); log("r" + r); yield r; } finally { log("bf"); await 0; log("bf2"); } }
    async function* c() { yield* [1, Promise.resolve(2)]; yield* (function* () { try { yield 3; } finally { log("cf"); } })(); }
    async function* d() { try { yield 1; } catch (e) { log("de" + e); yield "caught"; } return Promise.resolve("ret"); }
    async function* e() { yield Promise.reject("rej"); }
    async function* f() { const s = { [Symbol.asyncIterator]() { let i = 0; return { next(v) { log("n" + v); return { value: i, done: i++ > 1 }; }, return(v) { log("ret" + v); return { value: v, done: true }; }, throw(v) { log("thr" + v); return { value: v, done: false }; } }; } }; return yield* s; }
    const drain = async (name, g) => { try { for await (const v of g) log(name + v); log(name + "end"); } catch (e) { log(name + "err" + e); } };
    const step = (name, p) => p.then((r) => log(name + JSON.stringify(r)), (e) => log(name + "E" + (e && e.name || e)));
    async function g1() { try { await wait(2); return log("g"); } finally { await null; log("gf"); } }
    async function g2() { for (const x of [1, Promise.resolve(2), { then(r) { r(3); } }]) log("x" + await x); for await (const x of [4, Promise.resolve(5)]) log("y" + x); }
    async function g3() { try { await Promise.reject("p"); } catch (e) { log("c" + e); try { await { then(_, r) { r("q"); } }; } catch (e) { log("c" + e); } } return Promise.reject("last"); }
    const h = async (x = log("param"), { y } = { y: 2 }) => { log("body" + y); return y; };
    const tests = [
      () => drain("a", a()), () => drain("b", b()), () => drain("c", c()), () => drain("d", d()), () => drain("e", e()), () => drain("f", f()),
      () => { const g = b(); step("1", g.next()); step("2", g.next()); step("3", g.return("R")); step("4", g.next()); },
      () => { const g = d(); step("1", g.next()); step("2", g.throw("T")); step("3", g.next()); step("4", g.next()); step("5", g.throw("U")); },
      () => { const g = f(); step("1", g.next("i")); step("2", g.next("j")); step("3", g.throw("k")); step("4", g.return("l")); },
      () => { const g = c(); step("1", g.next()); step("2", g.return(Promise.resolve("z"))); }, () => { const g = a(); step("1", g.return(Promise.reject("nr"))); step("2", g.next()); },
      () => (async () => { for await (const x of b()) { log("v" + x); if (x === 2) break; } log("out"); })(),
      () => step("g1", g1()), () => step("g2", g2()), () => step("g3", g3()), () => { step("h", h()); step("h", h(1, { y: 5 })); step("h", h(1, null)); },
    ];
    var result = "";
    (async () => { for (const t of tests) { clock(40); t(); await wait(60); out.push("/"); } result = out.join(" "); })();
    """#

private let tickExpected = #"""
    0:a1 2:a1 2:a2 3:a3 5:a2 5:a4 7:aend / 0:a1 3:b1 3:a2 4:a3 7:b2 7:a4 9:r3 11:b3 11:bf 12:bf2 13:bend / 3:c1 6:c2 11:c3 11:cf 14:cend / 2:d1 4:dend / 2:eerrrej / 0:nundefined 2:f0 2:nundefined 4:f1 4:nundefined 7:fend / 0:a1 2:a2 3:1{"value":1,"done":false} 3:a3 6:2{"value":2,"done":false} 8:bf 9:bf2 10:3{"value":"R","done":true} 10:4{"done":true} / 1:deT 2:1{"value":1,"done":false} 3:2{"value":"caught","done":false} 4:3{"value":"ret","done":true} 4:4{"done":true} 4:5EU / 0:nundefined 1:nj 2:1{"value":0,"done":false} 2:thrk 3:2{"value":1,"done":false} 4:3{"value":"k","done":false} 4:retl 6:4{"value":"l","done":true} / 3:1{"value":1,"done":false} 5:2{"value":"z","done":true} / 2:1Enr 2:2{"done":true} / 0:a1 3:v1 3:a2 4:a3 7:v2 10:bf 11:bf2 12:out / 3:g 4:gf 5:g180 / 1:x1 2:x2 4:x3 6:y4 8:y5 11:g2undefined / 1:cp 3:cq 6:g3Elast / 0:param 0:body2 0:body5 1:h2 1:h5 1:hETypeError /
    """#

private let evalScript = #"""
    const log = [], out = [];
    async function a1(p) { let x = 1; await 0; eval("x = x + p; var y = 7;"); await 0; return x + y; }
    async function a2() { let x = 1; const r = eval("(async () => { await 0; return ++x; })()"); return [await r, x]; }
    async function a3() { for (let i = 0; i < 3; i++) { await 0; log.push(eval("i * 2")); } try { throw 5 } catch (e) { await 0; log.push(eval("e")); } return log.join(); }
    function* g1(p) { let x = 1; yield eval("x + p"); eval("x = 10; var q = 4"); yield x; yield q; return eval("typeof arguments") + arguments.length; }
    async function a4() { "use strict"; let x = 2; eval("var x = 9; x"); await 0; return x + typeof eval("this"); }
    async function a5(a, b = eval("a + 1")) { await 0; return a + b; }
    const o = { v: 3, async m() { await 0; return eval("this.v"); }, *g() { yield eval("this.v"); yield* [1, eval("this.v + 1")]; } };
    class B { hi() { return "B" + this.n; } } class C extends B { n = 1; async hi() { await 0; return eval("super.hi()") + super.hi(); } }
    (async () => {
      for (const f of [() => a1(5), a2, a3, a4, () => a5(1), () => o.m(), () => new C().hi()]) { try { out.push(String(await f())); } catch (e) { out.push("E " + e); } }
      out.push([...g1(3)].join(), (() => { const g = g1(3); g.next(); g.next(); g.next(); return g.next().value; })(), [...o.g()].join());
      try { out.push(await eval("(async function* () { yield 1; yield await 2; })()").next().then(x => x.value)); } catch (e) { out.push("E " + e); }
      result = out.join("\n");
    })();
    var result = "";
    """#

private let evalExpected = #"""
    13
    2,2
    0,2,4,5
    2undefined
    3
    3
    B1B1
    4,10,4
    object1
    3,1,4
    1
    """#

@Suite("Resumable Functions")
struct ResumableFunctionTests {
    private static let scripts = [
        ("async", asyncScript, asyncExpected), ("generator", generatorScript, generatorExpected),
        ("pattern", patternScript, patternExpected), ("finally", finallyScript, finallyExpected),
        ("tick", tickScript, tickExpected), ("eval", evalScript, evalExpected),
    ]

    private func check(_ name: String, _ bytecode: BytecodeModule, _ expected: String, mode: String, nurseryBytes: Int, gcStress: Bool, aot: UnsafePointer<ChAotModule>? = nil) throws {
        let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.jitEnabled = mode == "JIT"
        vm.heap.gcStress = gcStress
        vm.dynamicCodeCompiler = .javaScript
        let loaded = mode == "mapped image"
            ? try vm.loadMappedModule(bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "\(name).js")
            : try vm.loadModule(bytecode, sourceURL: "\(name).js")
        if let aot { try vm.registerAOTModule(aot, for: loaded) }
        _ = try vm.run(loaded)
        #expect(try vm.drainMicrotasks())
        #expect(vm.readString(try vm.evaluate("result")) == expected, "\(name), \(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
    }

    @Test("results are the results of Node.js (interpreter, mapped image, JIT, GC stress)", arguments: 0..<6)
    func matchesNode(index: Int) throws {
        let (name, script, expected) = Self.scripts[index]
        let bytecode = try JSCompiler.compile(script, moduleName: "\(name).js")
        for mode in ["interpreter", "mapped image", "JIT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                try check(name, bytecode, expected, mode: mode, nurseryBytes: nurseryBytes, gcStress: gcStress)
            }
        }
    }

    @Test("results are the results of Node.js (AOT with UBSan)", arguments: 0..<6)
    func matchesNodeAOT(index: Int) throws {
        let (name, script, expected) = Self.scripts[index]
        let bytecode = try JSCompiler.compile(script, moduleName: "\(name).js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            try check(name, bytecode, expected, mode: "AOT", nurseryBytes: nurseryBytes, gcStress: gcStress, aot: aotLib.modulePointer)
        }
    }

    @Test("code with debugger statements gives the same results", arguments: 0..<6)
    func debugStatements(index: Int) throws {
        let (name, script, expected) = Self.scripts[index]
        let bytecode = try JSCompiler.compile(script, moduleName: "\(name).js", debugStatements: true)
        for mode in ["interpreter", "JIT"] {
            try check(name, bytecode, expected, mode: mode, nurseryBytes: 32_768, gcStress: false)
        }
    }

    @Test("functions with many suspension points, many variables, and much code")
    func largeFunctions() throws {
        // More than 1,024 states, more than 250 live variables (these are in an array), and more code
        // than one jump can cross.
        let manyAwaits = (0..<1500).map { "s = (s * 31 + await v(\($0))) | 0;" }.joined(separator: "\n")
        let manyYields = (0..<1500).map { "s = (s * 31 + (yield \($0))) | 0;" }.joined(separator: "\n")
        func variables(_ n: Int) -> (declarations: String, sum: String) {
            ((0..<n).map { "const c\($0) = \($0) + z;" }.joined(separator: " "), (0..<n).map { "c\($0)" }.joined(separator: "+"))
        }
        let few = variables(120), many = variables(300)
        let filler = (0..<700).map { "s = (s ^ (o.a\($0 % 7) + \($0) * s)) | 0; if (s === \($0)) s += o.b;" }.joined(separator: "\n")
        let long = (0..<9).map { "for (let i = 0; i < 2; i++) { try { s += await \($0); \(filler) if (i === 1) continue; s += await i; } finally { s ^= 5; await 0; } }" }.joined(separator: "\n")
        let script = """
            const out = {}, v = async (x) => x;
            async function f1() { let s = 0; \(manyAwaits) out.f1 = s; }
            function* f2() { let s = 0; \(manyYields) return s; }
            async function f3(z) { \(few.declarations) await 0; let t = 0; for (let i = 0; i < 3; i++) { t += \(few.sum); await 0; } out.f3 = [t, (() => c5 + c119)()]; }
            async function f4(z) { \(many.declarations) await 0; let t = 0; for (let i = 0; i < 3; i++) { t += \(many.sum); await 0; } out.f4 = [t, (() => c5 + c299)()]; }
            async function f5() { let s = 0; const o = { a0: 1, a1: 2, a2: 3, a3: 4, a4: 5, a5: 6, a6: 7, b: 1 }; \(long) out.f5 = s; }
            f1(); f3(2); f4(2); f5();
            const g = f2(); let r = g.next(); while (!r.done) r = g.next(r.value); out.f2 = r.value;
            """
        for jit in [false, true] {
            let vm = JSVM()
            vm.jitEnabled = jit
            _ = try vm.evaluate(script)
            #expect(try vm.drainMicrotasks())
            #expect(vm.readString(try vm.evaluate("JSON.stringify([out.f1 === out.f2, out.f1, out.f3, out.f4, out.f5])")) == #"[true,563654382,[22140,128],[136350,308],813129510]"#, "JIT: \(jit)")
        }
    }

    @Test("more try blocks than the VM can keep give a compile error")
    func nestedTryLimit() throws {
        func nested(_ n: Int) -> String { n == 0 ? "throw 0;" : "try { \(nested(n - 1)) } catch (e) { throw e + 1; }" }
        for prefix in ["", "async "] {
            let vm = JSVM()
            _ = try vm.evaluate("var r = ''; \(prefix)function f() { \(nested(31)) } try { const p = f(); if (p) p.catch((e) => { r = e; }); } catch (e) { r = e; }")
            #expect(try vm.drainMicrotasks())
            #expect(vm.readString(try vm.evaluate("String(r)")) == "31")
            #expect(throws: (any Error).self) { try JSCompiler.compile("\(prefix)function f() { \(nested(33)) }", moduleName: "try.js") }
        }
    }

    @Test("suspended functions continue in forks, after a rollback, and in VMs from snapshot data")
    func suspendedState() throws {
        let script = """
            var log = [];
            function* g(n) { const o = { n }; let s = 0.5; for (let i = 0; i < n; i++) { try { s += (yield "y" + i + ":" + s + o.n) * i; } finally { o.n++; } } return [s, o.n]; }
            async function a(p) { let t = "t"; for (const k of [1, 2]) { const u = t + k; t = u + await p; } log.push(t); }
            var it = g(4), wake; it.next(); it.next(1);
            a(new Promise((r) => { wake = r; }));
            """
        let rest = "wake('w'); var res = [it.next(2), it.next(3), it.next(4)]; void 0"
        let expected = #"[[{"value":"y2:2.56","done":false},{"value":"y3:8.57","done":false},{"value":[20.5,8],"done":true}],["t1w2w"]]"#
        func finish(_ vm: JSVM) throws -> String? {
            _ = try vm.evaluate(rest)
            #expect(try vm.drainMicrotasks())
            return vm.readString(try vm.evaluate("JSON.stringify([res, log])"))
        }
        let vm = JSVM()
        _ = try vm.evaluate(script)
        #expect(try vm.drainMicrotasks())
        let checkpoint = try vm.checkpoint()
        let data = try vm.serializeSnapshot()
        #expect(try finish(vm) == expected)
        try vm.rollback(to: checkpoint)
        #expect(try finish(vm) == expected)
        #expect(try finish(try checkpoint.fork()) == expected)
        #expect(try finish(try JSVM(snapshotData: data)) == expected)
    }
}
