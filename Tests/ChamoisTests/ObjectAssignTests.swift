import CChamoisABI
import Chamois
import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

// @ref LLP 0003#inline-slot-invariance -- the copy of an object can have a different shape than its source

/// `Object.assign` with targets and sources that have the same properties but a different number of
/// inline slots, in loops that use `assignMergeCache`: each result is
/// compared with a copy that a plain loop makes. Also sources with accessors, index keys, symbols, and
/// 300 properties, and setters that appear on `Object.prototype` after the loop is warm.
private let objectAssignScript = #"""
    (function () {
    const out = [];
    let seed = 7;
    const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff; return (seed >>> 8) % n; };
    const show = (o) => Object.keys(o).map((k) => k + "=" + o[k]).join();
    // Objects with the same properties and different numbers of inline slots.
    const names = Array.from({ length: 40 }, (_, i) => "p" + i);
    const grown = (n, from) => { const o = {}; for (let i = 0; i < n; i++) o[names[from + i]] = i + from; return o; };
    const parsed = (n, from) => JSON.parse(JSON.stringify(grown(n, from)));
    function F6() { this.p0 = 0; this.p1 = 1; this.p2 = 2; this.p3 = 3; this.p4 = 4; this.p5 = 5; }
    const literals = [{ p0: 0 }, { p0: 0, p1: 1, p2: 2, p3: 3, p4: 4 }, { p0: 0, p1: 1, p2: 2, p3: 3, p4: 4, p5: 5, p6: 6, p7: 7, p8: 8, p9: 9 },
      { p3: 3.5, p9: "nine", p1: null, p12: undefined, p0: 1e300, p4: [4] }];
    const sources = [...literals, new F6(), grown(3, 0), grown(5, 2), grown(17, 0), grown(30, 5), parsed(5, 0), parsed(9, 3), parsed(20, 0), {}, null, undefined];
    const targets = [() => ({}), () => new Object(), () => ({ p2: "t" }), () => ({ z: 1, p7: 2 }), () => grown(6, 1), () => parsed(7, 2), () => { const o = { q: 1 }; delete o.q; return o; }, () => Object.create({}), () => new F6()];
    let sum = 0;
    const copies = [];
    for (let round = 0; round < 6; round++) {
      for (let t = 0; t < targets.length; t++) {
        for (let s = 0; s < sources.length; s++) {
          const a = targets[t](), b = sources[(s * 7 + round) % sources.length];
          const r = round % 2 ? Object.assign(a, sources[s]) : Object.assign(a, sources[s], b, { last: round });
          if (r !== a) out.push("target");
          const model = {};
          for (const o of round % 2 ? [targets[t](), sources[s]] : [targets[t](), sources[s], b, { last: round }]) if (o) for (const k of Object.keys(o)) model[k] = o[k];
          if (show(a) !== show(model)) out.push(["differs", round, t, s, show(a), show(model)].join(" "));
          // Later changes of the copy must not change the source or another copy.
          a.extra = s; a.p0 = "new"; a["w" + round] = t; if (s % 3 === 0) delete a.p1;
          sum += Object.keys(a).length + show(a).length;
          copies.push(a);
          if (copies.length > 50) copies.splice(rnd(50), 1);
        }
      }
    }
    out.push(sum, sources.map((o) => o ? show(o) : String(o)).join("|"));
    out.push(copies.slice(0, 9).map(show).join("|"));
    // The same code with random sources.
    let hash = 0;
    for (let i = 0; i < 1500; i++) {
      const n = 1 + rnd(9), from = rnd(6), src = rnd(2) ? grown(n, from) : parsed(n, from), o = Object.assign({}, src, rnd(3) ? literals[rnd(4)] : null);
      o.tail = i;
      for (const k in o) hash = (Math.imul(hash, 31) + k.length + (o[k] | 0)) | 0;
    }
    out.push(hash);
    // Properties that are not plain data, in the middle of a loop that already copied the plain ones.
    const big = {}; for (let i = 0; i < 300; i++) big["b" + i] = i;
    const sym = Symbol("s");
    const special = [{ a: 1, b: 2, c: 3, d: 4, get e() { return "getter"; } }, { a: 1, b: 2, c: 3, d: 4, 7: "seven", 3: "three" }, { a: 1, b: 2, c: 3, d: 4, [sym]: "symbol", e: 5 },
      Object.defineProperty({ a: 1, b: 2, c: 3, d: 4, e: 5 }, "h", { value: "hidden" }), big, Object.freeze({ a: 1, b: 2, c: 3, d: 4, e: 5 }), [1, 2, 3], "text", { __proto__: { inherited: 1 }, a: 1, b: 2, c: 3, d: 4, e: 5 }];
    for (let round = 0; round < 3; round++) {
      for (const s of special) { const r = Object.assign({}, s, { a: round }); out.push(show(r).slice(0, 60) + " " + Object.keys(r).length + String(r[sym]) + String(r.inherited)); r.a = 9; r.e = 10; if (r.e !== 10) out.push("e"); }
    }
    // A setter and a read-only property on Object.prototype appear after the loop is warm.
    const six = { s0: 0, s1: 1, s2: 2, s3: 3, s4: 4, s5: 5 }, copy = () => Object.assign({}, six, { s6: 6 });
    for (let i = 0; i < 20; i++) copy();
    let calls = 0;
    Object.defineProperty(Object.prototype, "s3", { set(v) { calls += v; }, get() { return "proto"; }, configurable: true });
    for (let i = 0; i < 5; i++) { const r = copy(); out.push(show(r) + r.s3 + calls); }
    delete Object.prototype.s3;
    Object.defineProperty(Object.prototype, "s4", { value: "fixed", writable: false, configurable: true });
    for (let i = 0; i < 2; i++) { try { out.push(show(copy())); } catch (e) { out.push(e.name); } }
    delete Object.prototype.s4;
    out.push(show(copy()));
    return out.join("\n");
    })()
    """#

private let objectAssignExpected = #"""
    78969
    p0=0|p0=0,p1=1,p2=2,p3=3,p4=4|p0=0,p1=1,p2=2,p3=3,p4=4,p5=5,p6=6,p7=7,p8=8,p9=9|p3=3.5,p9=nine,p1=null,p12=undefined,p0=1e+300,p4=4|p0=0,p1=1,p2=2,p3=3,p4=4,p5=5|p0=0,p1=1,p2=2|p2=2,p3=3,p4=4,p5=5,p6=6|p0=0,p1=1,p2=2,p3=3,p4=4,p5=5,p6=6,p7=7,p8=8,p9=9,p10=10,p11=11,p12=12,p13=13,p14=14,p15=15,p16=16|p5=5,p6=6,p7=7,p8=8,p9=9,p10=10,p11=11,p12=12,p13=13,p14=14,p15=15,p16=16,p17=17,p18=18,p19=19,p20=20,p21=21,p22=22,p23=23,p24=24,p25=25,p26=26,p27=27,p28=28,p29=29,p30=30,p31=31,p32=32,p33=33,p34=34|p0=0,p1=1,p2=2,p3=3,p4=4|p3=3,p4=4,p5=5,p6=6,p7=7,p8=8,p9=9,p10=10,p11=11|p0=0,p1=1,p2=2,p3=3,p4=4,p5=5,p6=6,p7=7,p8=8,p9=9,p10=10,p11=11,p12=12,p13=13,p14=14,p15=15,p16=16,p17=17,p18=18,p19=19||null|undefined
    p5=5,p6=6,p7=7,p8=8,p9=9,p10=10,p11=11,p12=12,p13=13,p14=14,p15=15,p16=16,p17=17,p18=18,p19=19,p20=20,p21=21,p22=22,p23=23,p24=24,p25=25,p26=26,p27=27,p28=28,p29=29,p30=30,p31=31,p32=32,p33=33,p34=34,p0=new,last=4,extra=8,w4=7|p0=new,p2=2,p3=3,p4=4,p5=5,p6=6,p7=7,p8=8,p9=9,p10=10,p11=11,p12=12,p13=13,p14=14,p15=15,p16=16,last=4,extra=9,w4=7|p0=new,p2=2,p3=3,p4=4,p5=5,p6=6,p7=7,p8=8,p9=9,p10=10,p11=11,p12=12,p13=13,p14=14,p15=15,p16=16,last=4,extra=9,w4=8|p0=new,extra=0,w5=0|extra=12,p0=new,w5=1|p2=2,p0=new,p1=1,p3=3,p4=4,extra=1,w5=2|p2=t,p5=5,p6=6,p7=7,p8=8,p9=9,p10=10,p11=11,p12=12,p13=13,p14=14,p15=15,p16=16,p17=17,p18=18,p19=19,p20=20,p21=21,p22=22,p23=23,p24=24,p25=25,p26=26,p27=27,p28=28,p29=29,p30=30,p31=31,p32=32,p33=33,p34=34,extra=8,p0=new,w5=2|z=1,p7=2,p0=new,p2=2,p3=3,p4=4,extra=9,w5=3|z=1,p7=2,extra=13,p0=new,w5=3
    -2078630071
    a=0,b=2,c=3,d=4,e=getter 5undefinedundefined
    3=three,7=seven,a=0,b=2,c=3,d=4 6undefinedundefined
    a=0,b=2,c=3,d=4,e=5 5symbolundefined
    a=0,b=2,c=3,d=4,e=5 5undefinedundefined
    b0=0,b1=1,b2=2,b3=3,b4=4,b5=5,b6=6,b7=7,b8=8,b9=9,b10=10,b11 301undefinedundefined
    a=0,b=2,c=3,d=4,e=5 5undefinedundefined
    0=1,1=2,2=3,a=0 4undefinedundefined
    0=t,1=e,2=x,3=t,a=0 5undefinedundefined
    a=0,b=2,c=3,d=4,e=5 5undefinedundefined
    a=1,b=2,c=3,d=4,e=getter 5undefinedundefined
    3=three,7=seven,a=1,b=2,c=3,d=4 6undefinedundefined
    a=1,b=2,c=3,d=4,e=5 5symbolundefined
    a=1,b=2,c=3,d=4,e=5 5undefinedundefined
    b0=0,b1=1,b2=2,b3=3,b4=4,b5=5,b6=6,b7=7,b8=8,b9=9,b10=10,b11 301undefinedundefined
    a=1,b=2,c=3,d=4,e=5 5undefinedundefined
    0=1,1=2,2=3,a=1 4undefinedundefined
    0=t,1=e,2=x,3=t,a=1 5undefinedundefined
    a=1,b=2,c=3,d=4,e=5 5undefinedundefined
    a=2,b=2,c=3,d=4,e=getter 5undefinedundefined
    3=three,7=seven,a=2,b=2,c=3,d=4 6undefinedundefined
    a=2,b=2,c=3,d=4,e=5 5symbolundefined
    a=2,b=2,c=3,d=4,e=5 5undefinedundefined
    b0=0,b1=1,b2=2,b3=3,b4=4,b5=5,b6=6,b7=7,b8=8,b9=9,b10=10,b11 301undefinedundefined
    a=2,b=2,c=3,d=4,e=5 5undefinedundefined
    0=1,1=2,2=3,a=2 4undefinedundefined
    0=t,1=e,2=x,3=t,a=2 5undefinedundefined
    a=2,b=2,c=3,d=4,e=5 5undefinedundefined
    s0=0,s1=1,s2=2,s4=4,s5=5,s6=6proto3
    s0=0,s1=1,s2=2,s4=4,s5=5,s6=6proto6
    s0=0,s1=1,s2=2,s4=4,s5=5,s6=6proto9
    s0=0,s1=1,s2=2,s4=4,s5=5,s6=6proto12
    s0=0,s1=1,s2=2,s4=4,s5=5,s6=6proto15
    TypeError
    TypeError
    s0=0,s1=1,s2=2,s3=3,s4=4,s5=5,s6=6
    """#

/// Calls with up to 9 sources, and object literals with several spreads, at sites that see the same shapes many times:
/// numbers that change in the copy or in the source, old targets, constructors, the target as a source, getters that
/// read the target, errors in the middle, and properties of the target that get a setter or are read-only.
private let manySourcesScript = #"""
    (function () {
    const out = [];
    let seed = 11;
    const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff; return (seed >>> 8) % n; };
    const show = (o) => Object.keys(o).map((k) => k + "=" + o[k]).join();
    const hash = (h, text) => { for (let i = 0; i < text.length; i++) h = (Math.imul(h, 31) + text.charCodeAt(i)) | 0; return h; };
    // Each call site sees the same shapes many times, so the copies use the merge cache.
    const s1 = { flex: 1, padding: 8.5, color: "#fff" }, s2 = { padding: 16, radius: 8, opacity: 0.1 }, s3 = { top: 12, alpha: 0.95 };
    const ten = { a0: 0, a1: 1.5, a2: "2", a3: null, a4: 4, a5: [5], a6: 6, a7: undefined, a8: 8, a9: 9 }, over = { a3: 0.25, a9: "x", a12: 1 };
    const seventeen = {}; for (let i = 0; i < 17; i++) seventeen["a" + i] = i + 0.5;
    const dictionary = {}; for (let i = 0; i < 40; i++) dictionary["d" + i] = i; for (let i = 0; i < 36; i++) delete dictionary["d" + i];
    const forms = [
      () => Object.assign({}, s1, s2, s3), () => Object.assign({}, s3, s2, s1), () => Object.assign({}, s1, s1, s1), () => Object.assign({}, null, s1, undefined, s2, null),
      () => Object.assign({}, {}, s1, {}, s3), () => Object.assign({ padding: 1 }, s1, s2, s3), () => Object.assign({}, ten, over, s1, s2, s3), () => Object.assign({}, over, ten, over),
      () => Object.assign({}, s1, seventeen, s2), () => Object.assign({}, seventeen, ten, over), () => Object.assign({}, s1, dictionary, s2), () => Object.assign({}, s1, "ab", s2, [7], s3),
      () => Object.assign({}, s1, s2, s3, ten, over, seventeen, s1), () => Object.assign({}, undefined), () => Object.assign({}, null, s3, undefined),
      () => ({ ...s1, ...s2, ...s3 }), () => ({ ...s1, own: 1, ...s2, ...null, padding: 0.5, ...s3 }), () => ({ ...ten, ...over, ...s1, ...s2 }), () => ({ ...s1, ...seventeen, ..."ab", ...s3 }),
      () => ({ ...{}, ...s1, ...dictionary, ...s2 }), () => ({ flex: 0, ...s1, ...s1, ...s2 }),
    ];
    let sum = 0;
    const kept = [];
    for (let round = 0; round < 40; round++) {
      for (let f = 0; f < forms.length; f++) {
        const r = forms[f]();
        sum = hash(sum, show(r));
        if (round === 0) out.push(show(r));
        // A number with a fraction can have its own cell. A change in the copy must not change the source or the next copy.
        for (const k in r) if (typeof r[k] === "number") r[k] += 0.125;
        r["n" + (round & 3)] = round;
        sum = hash(sum, show(r));
        if (kept.push(r) > 60) kept[rnd(60)] = kept.pop();
      }
      s1.padding += 0.25; s2.opacity *= 1.5; s3.alpha -= 0.125; over.a3 += 1; ten.a1 += 0.5; seventeen["a" + (round % 17)] += 0.25;
      sum = hash(sum, show(kept[rnd(kept.length)]));
    }
    out.push(sum, [s1, s2, s3, ten, over].map(show).join("|"));
    // Warm code changes a number with a fraction in its cell. The copies must not share this cell with the source.
    const price = { value: 0.5, tax: 0.25 }, more = { tax: 0.125, extra: 0.75 };
    const raise = (o) => { o.value += 0.25; }, tax = (o) => { o.tax += 0.5; };
    for (let i = 0; i < 300; i++) {
      raise(price); tax(price); tax(more);
      const a = Object.assign({}, price), b = Object.assign({ first: i }, price), c = Object.assign({}, more, price), d = { ...more, ...price }, e = Object.assign({ tax: 1 }, b, more);
      raise(price); tax(more); if (i % 2) { raise(b); tax(d); tax(e); }
      sum = hash(sum, [a, b, c, d, e].map(show).join());
      if (i === 299) out.push([price, more, a, b, c, d, e].map(show).join("|"));
    }
    // Copies into objects that are old, and that get more properties with each call.
    const old = []; for (let i = 0; i < 20; i++) old.push({ id: i });
    for (let round = 0; round < 12; round++) for (const o of old) Object.assign(o, { text: "t" + round }, s1, { list: [round, { round }] }, round > 6 ? ten : null, round > 9 ? over : s3);
    out.push(old.map((o) => show(o) + o.list[1].round).join("|").length, show(old[3]), old.every((o) => o.list[1].round === 11 && o.text === "t11"));
    // `this` in constructors: later objects get more slots inline.
    class Model { constructor(a, b, c) { Object.assign(this, a, b, c); this.done = true; } }
    function Old(a, b) { this.first = 1; Object.assign(this, a, b, s3); }
    for (let i = 0; i < 30; i++) { const m = new Model(s1, s2, i % 3 ? s3 : ten), o = new Old(i % 2 ? s2 : ten, s1); sum = hash(sum, show(m) + show(o)); }
    out.push(sum, show(new Model(s1, s2, ten)), show(new Old(ten, s1)));
    // Random lists of sources and targets.
    const log = [];
    const getter = { padding: 3, get now() { log.push("get " + show(target)); return 5; }, radius: 4 }, late = { x1: 1, x2: 2 };
    const pool = [s1, s2, s3, ten, over, {}, null, undefined, { padding: 2 }, { b1: [1], b2: 2.5 }, { b2: 3, b1: "b", b3: true }, JSON.parse('{"padding":1.5,"c1":2,"c2":3,"c3":4,"c4":5,"c5":6}'), seventeen, dictionary, late];
    const makers = [() => ({}), () => ({ padding: 0 }), () => ({ b1: 1, b2: 2, b3: 3, b4: 4, b5: 5 }), () => new Model(s3, null, late), () => Object.create({ inherited: 1 }), () => Object.create(null),
      () => { const o = { padding: 1, gone: 2, flex: 3 }; delete o.gone; return o; }, () => ({ get radius() { return "own getter"; }, set radius(v) { log.push("set " + v); }, z: 1 })];
    let target;
    for (let i = 0; i < 2500; i++) {
      const make = makers[rnd(makers.length)], list = Array.from({ length: 1 + rnd(7) }, () => pool[rnd(pool.length)]);
      if (i % 9 === 0) list.splice(rnd(list.length), 0, getter);
      const model = make(); target = make();
      // The target itself is also a source sometimes.
      if (i % 11 === 0) { list.push(target); model.self = 1; target.self = 1; }
      for (const s of list) if (s != null && s !== target) for (const k of Object.keys(s)) model[k] = s === getter && k === "now" ? 5 : s[k];
      const r = Object.assign(target, ...list);
      if (r !== target || show(r) !== show(model)) out.push(["differs", i, show(r), show(model)].join(" "));
      sum = hash(sum, show(r));
    }
    out.push(sum, log.length, hash(0, log.join()), log.slice(0, 4).join("\n"));
    // Errors in the middle: the sources before the error stay in the target.
    const throws = { t1: 1, get t2() { throw new Error("t2"); }, t3: 3 };
    for (let i = 0; i < 4; i++) {
      const o = { flex: 0 };
      try { Object.assign(o, s2, s3, throws, s1); } catch (e) { out.push(e.message + " " + show(o)); }
      const frozen = i < 2 ? Object.freeze({ flex: 0 }) : Object.preventExtensions({ flex: 0, padding: 1 });
      try { Object.assign(frozen, null, i % 2 ? { flex: 5 } : s2); out.push("no error " + show(frozen)); } catch (e) { out.push(e.name + " " + show(frozen)); }
    }
    // A property of the target gets a setter after the site is warm.
    const patch = (o) => Object.assign(o, s2, s3);
    for (let i = 0; i < 10; i++) patch({ radius: 1, opacity: 2 });
    const withSetter = { radius: 1, opacity: 2 }; let set = 0;
    Object.defineProperty(withSetter, "radius", { set(v) { set += v; }, get() { return "r"; }, enumerable: true, configurable: true });
    patch(withSetter); out.push(show(withSetter) + " " + set);
    const readOnly = { radius: 1, opacity: 2 }; Object.defineProperty(readOnly, "opacity", { writable: false });
    try { patch(readOnly); } catch (e) { out.push(e.name + " " + show(readOnly)); }
    return out.join("\n");
    })()
    """#

private let manySourcesExpected = #"""
    flex=1,padding=16,color=#fff,radius=8,opacity=0.1,top=12,alpha=0.95
    top=12,alpha=0.95,padding=8.5,radius=8,opacity=0.1,flex=1,color=#fff
    flex=1,padding=8.5,color=#fff
    flex=1,padding=16,color=#fff,radius=8,opacity=0.1
    flex=1,padding=8.5,color=#fff,top=12,alpha=0.95
    padding=16,flex=1,color=#fff,radius=8,opacity=0.1,top=12,alpha=0.95
    a0=0,a1=1.5,a2=2,a3=0.25,a4=4,a5=5,a6=6,a7=undefined,a8=8,a9=x,a12=1,flex=1,padding=16,color=#fff,radius=8,opacity=0.1,top=12,alpha=0.95
    a3=0.25,a9=x,a12=1,a0=0,a1=1.5,a2=2,a4=4,a5=5,a6=6,a7=undefined,a8=8
    flex=1,padding=16,color=#fff,a0=0.5,a1=1.5,a2=2.5,a3=3.5,a4=4.5,a5=5.5,a6=6.5,a7=7.5,a8=8.5,a9=9.5,a10=10.5,a11=11.5,a12=12.5,a13=13.5,a14=14.5,a15=15.5,a16=16.5,radius=8,opacity=0.1
    a0=0,a1=1.5,a2=2,a3=0.25,a4=4,a5=5,a6=6,a7=undefined,a8=8,a9=x,a10=10.5,a11=11.5,a12=1,a13=13.5,a14=14.5,a15=15.5,a16=16.5
    flex=1,padding=16,color=#fff,d36=36,d37=37,d38=38,d39=39,radius=8,opacity=0.1
    0=7,1=b,flex=1,padding=16,color=#fff,radius=8,opacity=0.1,top=12,alpha=0.95
    flex=1,padding=8.5,color=#fff,radius=8,opacity=0.1,top=12,alpha=0.95,a0=0.5,a1=1.5,a2=2.5,a3=3.5,a4=4.5,a5=5.5,a6=6.5,a7=7.5,a8=8.5,a9=9.5,a12=12.5,a10=10.5,a11=11.5,a13=13.5,a14=14.5,a15=15.5,a16=16.5

    top=12,alpha=0.95
    flex=1,padding=16,color=#fff,radius=8,opacity=0.1,top=12,alpha=0.95
    flex=1,padding=0.5,color=#fff,own=1,radius=8,opacity=0.1,top=12,alpha=0.95
    a0=0,a1=1.5,a2=2,a3=0.25,a4=4,a5=5,a6=6,a7=undefined,a8=8,a9=x,a12=1,flex=1,padding=16,color=#fff,radius=8,opacity=0.1
    0=a,1=b,flex=1,padding=8.5,color=#fff,a0=0.5,a1=1.5,a2=2.5,a3=3.5,a4=4.5,a5=5.5,a6=6.5,a7=7.5,a8=8.5,a9=9.5,a10=10.5,a11=11.5,a12=12.5,a13=13.5,a14=14.5,a15=15.5,a16=16.5,top=12,alpha=0.95
    flex=1,padding=16,color=#fff,d36=36,d37=37,d38=38,d39=39,radius=8,opacity=0.1
    flex=1,padding=16,color=#fff,radius=8,opacity=0.1
    -2003297615
    flex=1,padding=18.5,color=#fff|padding=16,radius=8,opacity=1105733.232094001|top=12,alpha=-4.05|a0=0,a1=21.5,a2=2,a3=null,a4=4,a5=5,a6=6,a7=undefined,a8=8,a9=9|a3=40.25,a9=x,a12=1
    value=150.5,tax=150.25|tax=300.125,extra=0.75|value=150.25,tax=150.25|first=299,value=150.5,tax=150.25|tax=150.25,extra=0.75,value=150.25|tax=150.75,extra=0.75,value=150.25|tax=300.125,first=299,value=150.25,extra=0.75
    3229
    id=3,text=t11,flex=1,padding=18.5,color=#fff,list=11,[object Object],top=12,alpha=-4.05,a0=0,a1=21.5,a2=2,a3=40.25,a4=4,a5=5,a6=6,a7=undefined,a8=8,a9=x,a12=1
    true
    1546569060
    flex=1,padding=16,color=#fff,radius=8,opacity=1105733.232094001,a0=0,a1=21.5,a2=2,a3=null,a4=4,a5=5,a6=6,a7=undefined,a8=8,a9=9,done=true
    first=1,a0=0,a1=21.5,a2=2,a3=null,a4=4,a5=5,a6=6,a7=undefined,a8=8,a9=9,flex=1,padding=18.5,color=#fff,top=12,alpha=-4.05
    -956626994
    479
    -1380274434
    get padding=3,self=1,b2=2.5,b1=1,b3=true,top=12,alpha=-4.05
    set 8
    set 8
    set 8
    t2 flex=0,padding=16,radius=8,opacity=1105733.232094001,top=12,alpha=-4.05,t1=1
    TypeError flex=0
    t2 flex=0,padding=16,radius=8,opacity=1105733.232094001,top=12,alpha=-4.05,t1=1
    TypeError flex=0
    t2 flex=0,padding=16,radius=8,opacity=1105733.232094001,top=12,alpha=-4.05,t1=1
    TypeError flex=0,padding=16
    t2 flex=0,padding=16,radius=8,opacity=1105733.232094001,top=12,alpha=-4.05,t1=1
    no error flex=5,padding=1
    radius=r,opacity=1105733.232094001,padding=16,top=12,alpha=-4.05 8
    TypeError radius=8,opacity=2,padding=16
    """#

@Suite("Object.assign")
struct ObjectAssignTests {
    @Test("copies like Node.js", arguments: ["different inline slots", "many sources"])
    func matchesNode(name: String) throws {
        let (script, expected) = name == "many sources" ? (manySourcesScript, manySourcesExpected) : (objectAssignScript, objectAssignExpected)
        let bytecode = try JSCompiler.compile(script, moduleName: "object-assign.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "object-assign.js")
                    : try vm.loadModule(bytecode, sourceURL: "object-assign.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
                #expect(difference == nil, "\(name), \(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    /// `{}` keeps 4 slots inline and a literal with 10 properties keeps 10, so the copy needs an entry
    /// in the merge cache. Without it, each call runs in Swift.
    @Test("a copy into an empty object with fewer inline slots stays in C")
    func copiesInC() throws {
        let vm = JSVM()
        _ = try vm.evaluate("var o = { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8, i: 9, j: 10 }; function copy(x) { return Object.assign({}, o, { x }); } copy(0);")
        let cache = try #require(vm.statePtr.pointee.assignMergeCache)
        let entries = (0..<Int(CH_ASSIGN_MERGE_CACHE_SIZE)).map { cache[$0] }.filter { $0.valid != 0 && $0.targetShape == 0 }
        #expect(entries.count == 1)
        #expect(entries.first?.targetInlineCap == 4 && entries.first?.srcCount == 10)
        #expect(vm.readString(try vm.evaluate("var r = copy(5); r.a = 'new'; JSON.stringify([r, o])"))
            == #"[{"a":"new","b":2,"c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9,"j":10,"x":5},{"a":1,"b":2,"c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9,"j":10}]"#)
    }
}
