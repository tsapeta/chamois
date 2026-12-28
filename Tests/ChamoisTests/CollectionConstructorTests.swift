import CChamoisABI
import Chamois
import Testing

// The constructors of Map, Set, WeakMap, and WeakSet: without a value (`ch_coll_construct_empty`), with
// arrays, collections, and other iterables, in subclasses, and with changed prototypes. The ids of
// dead collections are used again (`LLP 0002#collection-directory`), so the script also uses many
// collections with short lives. The expected string comes from Node.js.
private let collectionConstructorScript = #"""
    (function () {
    const out = [];
    const junk = (n) => { let s = 0; for (let i = 0; i < n; i++) { const m = new Map(); m.set(i, { i }); const t = new Set(); t.add(m); new WeakMap().set(m, t); s += m.size + t.size; } return s; };
    const show = (c) => c instanceof Map ? "M{" + [...c].map(([k, v]) => str(k) + ":" + str(v)).join() + "}" : c instanceof Set ? "S{" + [...c].map(str).join() + "}" : String(c);
    const str = (v) => typeof v === "string" ? "'" + v + "'" : Object.is(v, -0) ? "-0" : v instanceof Map || v instanceof Set ? show(v) : Array.isArray(v) ? "[" + v.map(str).join() + "]" : v !== null && typeof v === "object" ? "{" + Object.keys(v).join() + "}" : String(v);
    const t = (f) => { try { const r = f(); return typeof r === "string" ? r : show(r); } catch (e) { return e && e.name || "thrown " + e; } };
    const section = (name, list) => { out.push(name + " " + list.map(t).join(" | ")); };

    // Constructors without a value.
    section("empty", [
      () => new Map, () => new Map(), () => new Map(undefined), () => new Map(null), () => new Map(undefined, [[1, 2]]), () => new Map(null, 1, 2, 3),
      () => new Set, () => new Set(), () => new Set(undefined), () => new Set(null), () => new Set(null, [1]),
      () => typeof new WeakMap() + typeof new WeakMap(null) + typeof new WeakSet() + typeof new WeakSet(undefined),
      () => Map(), () => Set(), () => Map.call(new Map()), () => Set.call({}), () => WeakMap(), () => WeakSet(),
      () => new Map(1), () => new Map({}), () => new Map(true), () => new Set(5), () => new Set({}), () => new WeakSet([1]), () => new WeakMap([[1, 2]]), () => new Map(""), () => new Map("ab"),
    ]);

    // Subclasses, and prototypes from new.target.
    class M extends Map { constructor(...a) { super(...a); this.n = this.size; } get(k) { return "m" + super.get(k); } }
    class S extends Set { extra = [1]; has(v) { return !super.has(v); } }
    class Counted extends Map { set(k, v) { return super.set(k, v + 1); } }
    class Upper extends Set { add(v) { return super.add(String(v).toUpperCase()); } }
    function F() {}
    function G() {}
    G.prototype = 5;
    section("classes", [
      () => { const m = new M([[1, 2], [3, 4]]); return [m.n, m.get(1), m instanceof M, m instanceof Map, m.constructor === M, Object.keys(m).join()].join(); },
      () => { const m = new M(); m.set(1, 2); return [m.n, m.size, m.get(1)].join(); },
      () => { const s = new S([1, 2, 2]); return [s.extra.length, s.size, s.has(1), s instanceof S].join(); },
      () => new Counted([[1, 2], ["a", 5]]), () => new Counted(new Map([[1, 2], ["a", 5]])), () => new Upper(["a", "b", "A"]), () => new Upper(new Set(["a", "b"])),
      () => { const m = Reflect.construct(Map, [[[1, 2]]], Set); return [m instanceof Set, m instanceof Map, Map.prototype.get.call(m, 1), Map.prototype.has.call(m, 2)].join(); },
      () => { const m = Reflect.construct(Map, [], F); return [m instanceof F, m instanceof Map, Map.prototype.set.call(m, 1, 2) === m, Object.getPrototypeOf(m) === F.prototype].join(); },
      () => { const s = Reflect.construct(Set, [[1]], G); return [s instanceof Set, s.size].join(); },
      () => Reflect.construct(Map, [], () => 1), () => { class X { constructor() { return Reflect.construct(Set, [[7]], new.target); } } return String(Set.prototype.has.call(new X(), 7)); },
    ]);

    // Receivers of a different kind. The ids of a WeakRef and of a Map must not be equal.
    const kinds = [new Map([[1, 1]]), new Set([1]), new WeakMap(), new WeakSet(), new WeakRef({}), new FinalizationRegistry(() => {}), { 0: 1 }, [1], new Date(0), Promise.resolve(1), 5, "s", null];
    const calls = [[Map.prototype.get, 1], [Map.prototype.set, {}, 2], [Map.prototype.has, 1], [Map.prototype.delete, 9], [Map.prototype.forEach, () => 1], [Map.prototype.entries], [Set.prototype.add, {}], [Set.prototype.has, 1], [Set.prototype.delete, 9], [Set.prototype.values], [WeakMap.prototype.get, {}], [WeakMap.prototype.set, {}, 1], [WeakSet.prototype.add, {}], [WeakSet.prototype.has, {}], [WeakRef.prototype.deref]];
    for (let round = 0; round < 3; round++) {
      const table = calls.map(([f, ...a]) => kinds.map((k) => { try { f.apply(k, a); return "1"; } catch (e) { return e instanceof TypeError ? "0" : "?"; } }).join("")).join(" ");
      if (round === 0) out.push("receivers " + table); else if (!out.includes("receivers " + table)) out.push("receivers differ");
      const refs = []; for (let i = 0; i < 40; i++) { refs.push(new WeakRef(kinds)); new Map([[i, i]]); }
      for (const r of refs) { let ok = false; try { Map.prototype.get.call(r, 1); } catch { ok = true; } if (!ok || r.deref() !== kinds) out.push("weak reference used as a map"); }
    }

    // Properties of collections.
    section("properties", [
      () => { const m = new Map(); for (let i = 0; i < 9; i++) m["p" + i] = i; m.set(1, 2); delete m.p3; return Object.keys(m).join() + m.get(1) + m.p8; },
      () => { const s = new Set(); s.a = 1; s.b = 2; s.c = 3; s.add(4); return Object.entries(s).join() + s.size; },
      () => { const m = Object.freeze(new Map()); m.set(1, 2); m.x = 1; return m.size + "" + m.x; },
      () => { const m = new Map([[1, 2]]); Object.setPrototypeOf(m, null); return Map.prototype.get.call(m, 1) + "," + (m instanceof Map); },
      () => JSON.stringify([new Map([[1, 2]]), new Set([1])]) + Object.prototype.toString.call(new Map()) + Object.prototype.toString.call(new Set()),
    ]);

    // Arrays of pairs, and arrays of values.
    const o = { a: 1, b: { c: 2 } }, sym = Symbol.iterator;
    const holes = [1, , 3], sparsePairs = [[1, 2], , [3, 4]];
    const long = []; for (let i = 0; i < 40; i++) long.push([i % 25, { i }]);
    const closing = (values) => { const log = []; const it = { [sym]() { let i = 0; return { next() { log.push("n"); return { value: values[i], done: i++ >= values.length }; }, return() { log.push("r"); return {}; } }; }, log }; return it; };
    section("map from", [
      () => new Map([]), () => new Map([[1, 2]]), () => new Map([["a", 1], ["b", 2], ["a", 3]]), () => new Map([[NaN, 1], [-0, 2], [0, 3], [NaN, 4]]),
      () => new Map([[1], []]), () => new Map([[1, 2, 3], [1.5, -0]]), () => new Map([[, 2], [3, ,]]), () => new Map([{ 0: "k", 1: "v" }, ["x", "y"]]), () => new Map([new Map([[1, 2]])]),
      () => new Map([[1, 2], 3]), () => new Map([[1, 2], "ab"]), () => new Map([null]), () => new Map(sparsePairs), () => new Map(Object.entries(o)),
      () => { const m = new Map(long); return m.size + "," + [...m.values()].reduce((a, v) => a + v.i, 0); },
      () => new Map([[1, 2]].values()), () => new Map([5, 6].entries()), () => new Map((function* () { yield [1, 2]; yield [3, 4]; })()), () => new Map([Object.freeze([1, 2]), new Array(2), new Float64Array([1.5, 2.5])]),
      () => { const c = closing([[1, 2], [3, 4]]); const m = new Map(c); return show(m) + c.log.join(""); }, () => { const c = closing([[1, 2], 4, 5]); try { new Map(c); } catch (e) { return e.name + c.log.join(""); } },
      () => { const a = [[1, 2]]; const p = { get 0() { if (a.length < 4) a.push([a.length, "new"]); return "g"; }, 1: 5 }; a.push(p); return new Map(a); },
      () => { const a = [[1, 2], null, [3, 4], [5, 6]]; a[1] = { get 0() { a.length = 3; a[2] = ["late", 1]; junk(3); return "g"; }, get 1() { junk(3); return {}; } }; return new Map(a); },
      () => { const e = new Error("x"); e.name = "Mine"; return new Map([[1, 2], { get 0() { throw e; } }]); },
      () => (function () { return new Map(arguments); })([1, 2], [3, 4]), () => new Map(new Proxy([[1, 2]], {})), () => { class A extends Array {} return new Map(A.of([1, 2])); },
    ]);
    section("set from", [
      () => new Set([]), () => new Set([1, "a", 1, NaN, NaN, 0, -0, null, undefined, true]), () => new Set(holes), () => new Set([1.5, 2.5, 1.5]), () => new Set("hello wörld 💩💩"), () => new Set(new String("aab")),
      () => new Set(new Uint8Array([3, 1, 3])), () => new Set(new Float64Array([NaN, -0, 0])), () => new Set([o, o, {}]), () => new Set(Object.keys(o)), () => new Set((function* () { yield 1; yield 1; yield 2; })()),
      () => { const c = closing([1, 2, 2]); const s = new Set(c); return show(s) + c.log.join(""); }, () => new Set([1, 2].entries()), () => (function () { return new Set(arguments); })(4, 5, 4), () => String(new Set(long).size),
      () => { const a = new Array(100); a[70] = 1; return new Set(a); }, () => new Set(["x".repeat(3), "xx" + "x", "a" + 1, "a1"]),
    ]);

    // Copies of collections.
    const m1 = new Map([[1, "one"], ["two", 2], [o, o], [NaN, 0]]); m1.delete("two"); m1.set("three", 3);
    const s1 = new Set([1, "b", o, NaN, 2]); s1.delete(1); s1.add(1);
    section("copy", [
      () => new Map(m1), () => new Map(m1.entries()), () => new Map(new Map()), () => new Set(s1), () => new Set(s1.values()), () => new Set(s1.entries()), () => new Set(m1.keys()), () => new Set(m1.values()), () => new Set(m1), () => new Map(s1), () => new Map(new Set([[1, 2], [3, 4]])), () => new Set(new Set()),
      () => { const c = new Map(m1); c.set(1, "changed"); c.delete(o); return show(c) + show(m1); }, () => { const c = new Set(s1); c.add("new"); c.delete("b"); return show(c) + show(s1); },
      () => { const it = m1.entries(); it.next(); return show(new Map(it)) + it.next().done; }, () => { const it = s1.values(); it.next(); it.next(); return new Set(it); },
      () => { const big = new Map(); for (let i = 0; i < 300; i++) big.set("k" + i, { i }); for (let i = 0; i < 300; i += 3) big.delete("k" + i); const c = new Map(big); let sum = 0; for (const [k, v] of c) sum += v === big.get(k) ? v.i : 1e9; return c.size + "," + sum + "," + c.has("k3") + c.has("k4"); },
      () => { const big = new Set(); for (let i = 0; i < 300; i++) big.add(i / 2); for (let i = 0; i < 300; i += 7) big.delete(i / 2); const c = new Set(big); let sum = 0; for (const v of c) sum += v; return c.size + "," + sum + "," + c.has(0) + c.has(0.5); },
      () => { const m = new M([[1, 2]]); return show(new Map(m)) + show(new M(m1)); }, () => { const m = new Map(m1); m[sym] = function* () { yield ["own", 1]; }; return new Map(m); }, () => { const s = new Set(s1); s[sym] = () => [8, 9][sym](); return new Set(s); },
    ]);
    const keys = Array.from({ length: 30 }, () => ({}));
    section("weak from", [
      () => { const w = new WeakMap(keys.map((k, i) => [k, { i }])); junk(20); return keys.reduce((a, k) => a + w.get(k).i, 0) + "," + w.has({}); }, () => { const w = new WeakSet(keys); junk(20); return keys.every((k) => w.has(k)) + "," + w.has({}); },
      () => { const w = new WeakMap(new Map(keys.map((k, i) => [k, i]))); return String(w.get(keys[7])); }, () => { const w = new WeakSet(new Set(keys)); return String(w.has(keys[7])); }, () => new WeakMap([[{}, 1], [1, 1]]), () => new WeakSet([{}, "a"]),
    ]);

    // Iterators of collections that nothing else keeps, with new collections between the steps.
    section("iterators", [
      () => { const it = new Map([[1, { v: 1 }], [2, { v: 2 }], [3, { v: 3 }]]).entries(); let s = ""; for (let i = 0; i < 4; i++) { junk(60); const r = it.next(); s += r.done ? "end" : r.value[0] + "" + r.value[1].v; } junk(60); return s + it.next().done; },
      () => { const it = new Set(["a", "b"]).values(); let s = ""; for (let i = 0; i < 3; i++) { junk(60); s += it.next().value; } return s; },
      () => { let s = 0; new Map([[1, {}], [2, {}]]).forEach((v, k, m) => { junk(60); if (k < 5) m.set(k + 2, {}); s += k; }); return String(s); },
      () => { let n = 0; for (const x of new Set([1, 2, 3])) { junk(60); n += x; } return String(n); },
    ]);
    let good = 0;
    for (let i = 0; i < 1200; i++) {
      const m = new Map(), s = new Set(), w = i % 3 ? null : new WeakMap([[m, i]]);
      if (m.size === 0 && s.size === 0 && !m.has(i - 1) && !s.has(i - 1) && m.get("k") === undefined) good++;
      m.set(i, s); m.set("k", i); s.add(i); s.add(m);
      if (m.get(i) === s && m.get("k") === i && s.has(m) && s.size === 2 && (w === null || w.get(m) === i)) good++;
    }
    out.push("short lives " + good + " " + junk(500));

    // Changed prototypes: the constructors must call the new methods.
    const patch = (target, key, value, f) => { const d = Object.getOwnPropertyDescriptor(target, key); try { Object.defineProperty(target, key, { ...d, value }); return t(f); } finally { Object.defineProperty(target, key, d); } };
    const log = [], pairs = [[1, 2], [3, 4]], set = Map.prototype.set, add = Set.prototype.add;
    const mapIterator = Object.getPrototypeOf(new Map().entries()), setIterator = Object.getPrototypeOf(new Set().values()), arrayIterator = Object.getPrototypeOf([][sym]());
    const first = (next) => function () { const r = next.call(this); return r.done ? r : { done: false, value: Array.isArray(r.value) ? [r.value[0], "patched"] : "p" + String(r.value) }; };
    const all = () => [new Map(pairs), new Set([1, 2]), new Map(new Map(pairs)), new Set(new Set([1, 2])), new Map(), new Set()].map(show).join("");
    for (let i = 0; i < 2; i++) {
      section("patched", [
        all, () => patch(Map.prototype, "set", function (k, v) { log.push(k); return set.call(this, k, v * 2); }, all), () => patch(Set.prototype, "add", function (v) { log.push(v); return add.call(this, v * 3); }, all),
        () => patch(Map.prototype, "set", 5, () => new Map(pairs)), () => patch(Map.prototype, "set", 5, () => new Map()), () => patch(Set.prototype, "add", null, () => new Set([1])), () => patch(Set.prototype, "add", null, () => new Set(null)),
        all, () => patch(Array.prototype, sym, function* () { yield [7, 8]; }, all), () => patch(Map.prototype, sym, function* () { yield [7, 8]; }, all), () => patch(Set.prototype, sym, function* () { yield [7, 8]; }, all),
        all, () => patch(mapIterator, "next", first(mapIterator.next), all), () => patch(setIterator, "next", first(setIterator.next), all), () => patch(arrayIterator, "next", first(arrayIterator.next), all),
        all, () => patch(WeakMap.prototype, "set", function () { log.push("w"); }, () => String(new WeakMap([[o, 1]]).has(o))), () => patch(WeakSet.prototype, "add", function () { log.push("x"); }, () => String(new WeakSet([o]).has(o))), () => log.splice(0).join(),
      ]);
    }
    return out.join("\n");
    })()
    """#

private let collectionConstructorExpected = #"""
    empty M{} | M{} | M{} | M{} | M{} | M{} | S{} | S{} | S{} | S{} | S{} | objectobjectobjectobject | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | TypeError | M{} | TypeError
    classes 2,m2,true,true,true,n | 0,1,m2 | 1,2,false,true | M{1:3,'a':6} | M{1:3,'a':6} | S{'A','B'} | S{'A','B'} | TypeError | true,false,true,true | true,1 | TypeError | TypeError
    receivers 1000000000000 1000000000000 1000000000000 1000000000000 1000000000000 1000000000000 0100000000000 0100000000000 0100000000000 0100000000000 0010000000000 0010000000000 0001000000000 0001000000000 0000100000000
    properties p0,p1,p2,p4,p5,p6,p7,p828 | a,1,b,2,c,31 | 1undefined | 2,false | [{},{}][object Map][object Set]
    map from M{} | M{1:2} | M{'a':3,'b':2} | M{NaN:4,0:3} | M{1:undefined,undefined:undefined} | M{1:2,1.5:-0} | M{undefined:2,3:undefined} | M{'k':'v','x':'y'} | M{undefined:undefined} | TypeError | TypeError | TypeError | TypeError | M{'a':1,'b':{c}} | 25,675 | M{1:2} | M{0:5,1:6} | M{1:2,3:4} | M{1:2,undefined:undefined,1.5:2.5} | M{1:2,3:4}nnn | TypeErrornnr | M{1:2,'g':5,2:'new'} | M{1:2,'g':{},'late':1} | Mine | M{1:2,3:4} | M{1:2} | M{1:2}
    set from S{} | S{1,'a',NaN,0,null,undefined,true} | S{1,undefined,3} | S{1.5,2.5} | S{'h','e','l','o',' ','w','ö','r','d','💩'} | S{'a','b'} | S{3,1} | S{NaN,0} | S{{a,b},{}} | S{'a','b'} | S{1,2} | S{1,2}nnnn | S{[0,1],[1,2]} | S{4,5} | 40 | S{undefined,1} | S{'xxx','a1'}
    copy M{1:'one',{a,b}:{a,b},NaN:0,'three':3} | M{1:'one',{a,b}:{a,b},NaN:0,'three':3} | M{} | S{'b',{a,b},NaN,2,1} | S{'b',{a,b},NaN,2,1} | S{['b','b'],[{a,b},{a,b}],[NaN,NaN],[2,2],[1,1]} | S{1,{a,b},NaN,'three'} | S{'one',{a,b},0,3} | S{[1,'one'],[{a,b},{a,b}],[NaN,0],['three',3]} | TypeError | M{1:2,3:4} | S{} | M{1:'changed',NaN:0,'three':3}M{1:'one',{a,b}:{a,b},NaN:0,'three':3} | S{{a,b},NaN,2,1,'new'}S{'b',{a,b},NaN,2,1} | M{{a,b}:{a,b},NaN:0,'three':3}true | S{NaN,2,1} | 200,30000,falsetrue | 257,19264.5,falsetrue | M{1:2}M{1:'one',{a,b}:{a,b},NaN:0,'three':3} | M{'own':1} | S{8,9}
    weak from 435,false | true,false | 7 | true | TypeError | TypeError
    iterators 112233endtrue | abundefined | 21 | 6
    short lives 2400 1000
    patched M{1:2,3:4}S{1,2}M{1:2,3:4}S{1,2}M{}S{} | M{1:4,3:8}S{1,2}M{1:8,3:16}S{1,2}M{}S{} | M{1:2,3:4}S{3,6}M{1:2,3:4}S{9,18}M{}S{} | TypeError | M{} | TypeError | S{} | M{1:2,3:4}S{1,2}M{1:2,3:4}S{1,2}M{}S{} | M{[7,8]:undefined}S{[7,8]}M{[7,8]:undefined}S{[7,8]}M{}S{} | M{7:8}S{1,2}M{7:8}S{1,2}M{7:8}S{} | M{1:2,3:4}S{[7,8]}M{1:2,3:4}S{[7,8]}M{}S{[7,8]} | M{1:2,3:4}S{1,2}M{1:2,3:4}S{1,2}M{}S{} | M{1:'patched',3:'patched'}S{1,2}M{1:'patched',3:'patched'}S{1,2}M{}S{} | M{1:2,3:4}S{'p1','p2'}M{1:2,3:4}S{'pp1','pp2'}M{}S{} | M{'p1':'ppatched','p3':'ppatched'}S{'p1','p2'}M{'p1':'ppatched','p3':'ppatched'}S{'p1','p2'}M{}S{} | M{1:2,3:4}S{1,2}M{1:2,3:4}S{1,2}M{}S{} | false | false | 1,3,1,3,1,3,1,2,1,2,3,6,w,x
    patched M{1:2,3:4}S{1,2}M{1:2,3:4}S{1,2}M{}S{} | M{1:4,3:8}S{1,2}M{1:8,3:16}S{1,2}M{}S{} | M{1:2,3:4}S{3,6}M{1:2,3:4}S{9,18}M{}S{} | TypeError | M{} | TypeError | S{} | M{1:2,3:4}S{1,2}M{1:2,3:4}S{1,2}M{}S{} | M{[7,8]:undefined}S{[7,8]}M{[7,8]:undefined}S{[7,8]}M{}S{} | M{7:8}S{1,2}M{7:8}S{1,2}M{7:8}S{} | M{1:2,3:4}S{[7,8]}M{1:2,3:4}S{[7,8]}M{}S{[7,8]} | M{1:2,3:4}S{1,2}M{1:2,3:4}S{1,2}M{}S{} | M{1:'patched',3:'patched'}S{1,2}M{1:'patched',3:'patched'}S{1,2}M{}S{} | M{1:2,3:4}S{'p1','p2'}M{1:2,3:4}S{'pp1','pp2'}M{}S{} | M{'p1':'ppatched','p3':'ppatched'}S{'p1','p2'}M{'p1':'ppatched','p3':'ppatched'}S{'p1','p2'}M{}S{} | M{1:2,3:4}S{1,2}M{1:2,3:4}S{1,2}M{}S{} | false | false | 1,3,1,3,1,3,1,2,1,2,3,6,w,x
    """#

@Suite("Collection Constructors")
struct CollectionConstructorTests {
    @Test("constructors, receivers, and iterators of collections (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(collectionConstructorScript, moduleName: "collectionconstructor.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "collectionconstructor.js")
                    : try vm.loadModule(bytecode, sourceURL: "collectionconstructor.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), collectionConstructorExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
