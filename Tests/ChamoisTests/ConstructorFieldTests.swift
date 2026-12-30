import CChamoisABI
import Chamois
import Foundation
import Testing

private let constructorScript = #"""
    "use strict";
    const rounds = globalThis.shortRun ? 6 : 40, out = [];
    const write = (n, v) => Array.from({ length: n }, (_, i) => v + i);
    class Many { constructor(o) { this.a = o; this.b = 1; this.c = [2]; this.d = "3"; this.e = 4.5; this.f = 5; this.g = 6; this.h = 7; this.i = 8; this.pos = 0; this.k = 1; this.l = { o }; }
      step() { this.pos++; return this.pos; } set(v) { this.l = v; } get sum() { return this.b + this.e + this.i + this.pos + this.k; } }
    class Fields { a = 1; b = "2"; c = 3; d = 4; e = 5; f = 6; g = 7; h = 8; i = 9; j = [this.a, this.i]; ["k" + 1] = 11; }
    class Parent { p0 = 0; constructor(n) { this.p1 = n; this.p2 = n + 0.5; this.p3 = "p" + n; this.p4 = null; } get kind() { return "parent" + this.p1; } }
    class Child extends Parent { c0 = this.p1; c1 = 1; constructor(n) { super(n * 2); this.c2 = n; this.c3 = [n]; this.c4 = this.kind; this.p4 = this.c0; this.c5 = () => this.c2; } }
    class Grandchild extends Child { g0 = this.c5(); g1; g2 = "g"; constructor(n) { if (n % 2) super(n); else { super(n + 1); this.even = true; } this.g3 = n; this.g4 = new.target.name; } }
    class Implicit extends Grandchild { }
    function Old(a, b) { this.x0 = a; this.x1 = b; this.x2 = a + b; this.x3 = 3; this.x4 = 4; this.x5 = 5; this.x6 = 6; this.x7 = 7; this.x8 = "" + a; this.x9 = b * 1.5; }
    Old.prototype.total = function () { return this.x2 + this.x9; };
    function Sub(a) { Old.call(this, a, 1); this.y0 = a; this.y1 = this.total(); }
    Sub.prototype = Object.create(Old.prototype, { constructor: { value: Sub } });
    function Wrapper() { this.initialize.apply(this, arguments); }
    Wrapper.prototype.initialize = function (a, b, c) { this.w0 = a; this.w1 = b; this.w2 = c; this.w3 = 3; this.w4 = 4; this.w5 = 5; this.w6 = 6; this.w7 = 7; this.w8 = 8; this.w9 = a + b; };
    class Branches { constructor(k) { this.k = k; if (k & 1) { this.b1 = 1; this.b2 = 2; this.b3 = 3; } else { this.b3 = 3; this.b2 = 2; this.b1 = 1; } if (k & 2) for (let i = 0; i < k; i++) this["n" + i] = i; this.last = k; if (k & 4) return { other: this }; } }
    class Privates { #a = 1; #b = [2]; #c; #d = 4; #e = 5; #f = 6; #g = 7; #h = 8; #i = 9; pub = 10; constructor(c) { this.#c = c; this.after = this.#i + c; } bump() { this.#i++; this.#b.push(this.#i); return this.#a + this.#b.length + this.#c + this.#d + this.#e + this.#f + this.#g + this.#h + this.#i; } }
    class Setter { constructor() { this.a = 1; this.b = 2; this.c = 3; this.d = 4; this.e = 5; this.f = 6; this.g = 7; this.h = 8; this.i = 9; this.j = 10; } set e(v) { this.stored = v; } get e() { return "e" + this.stored; } get i() { return "own"; } set i(v) { Object.defineProperty(this, "i", { value: v, configurable: true }); } }
    class Init { constructor(n) { this.reset(n); } reset(n) { this.r0 = n; this.r1 = 1; this.r2 = 2; this.r3 = 3; this.r4 = 4; this.r5 = 5; this.r6 = 6; this.r7 = 7; this.r8 = 8; this.r9 = [n]; } }
    class List extends Array { constructor(...items) { super(); this.m0 = 0; this.m1 = 1; this.m2 = 2; this.m3 = 3; this.m4 = 4; this.m5 = 5; this.m6 = 6; this.m7 = 7; this.m8 = 8; this.push(...items); } }
    class Fault extends Error { constructor(m) { super(m); this.q0 = 0; this.q1 = 1; this.q2 = 2; this.q3 = 3; this.q4 = 4; this.q5 = 5; this.q6 = 6; this.q7 = 7; this.q8 = m.length; } }
    class Frozen { constructor(n) { this.z0 = 0; this.z1 = 1; this.z2 = 2; this.z3 = 3; this.z4 = 4; this.z5 = 5; this.z6 = 6; this.z7 = 7; this.z8 = 8; Object.freeze(this); if (n === 2) this.z9 = 9; } }
    class Throws { constructor(n) { this.t0 = n; if (n === 1) throw new RangeError("t" + n); this.t1 = 1; this.t2 = 2; this.t3 = 3; this.t4 = 4; this.t5 = 5; this.t6 = 6; this.t7 = 7; this.t8 = 8; this.t9 = 9; } }
    class Escapes { static all = []; constructor(n) { Escapes.all.push(this); this.s0 = n; this.s1 = write(3, n); this.s2 = write(2, "s"); this.s3 = Escapes.all.length; this.s4 = 4; this.s5 = 5; this.s6 = 6; this.s7 = 7; this.s8 = { me: this }; this.s9 = 9; } }
    const mixin = (Base) => class extends Base { mix0 = 1; mix1 = 2; mix2 = 3; mix3 = 4; mix4 = 5; };
    class Mixed extends mixin(mixin(Parent)) { last = this.p1; }
    class Late { constructor() { this.a = 1; } }
    const show = (o) => { const seen = []; const text = JSON.stringify(o, (k, v) => { if (v && typeof v === "object") { if (seen.includes(v)) return "again"; seen.push(v); } return typeof v === "function" ? "fn:" + v.call(o) : v; }); return (o && o.constructor ? o.constructor.name : "?") + text + (o instanceof Error ? Object.keys(o) : Object.getOwnPropertyNames(o)).length; };
    const make = {
      many: (i) => new Many(i), fields: () => new Fields(), parent: (i) => new Parent(i), child: (i) => new Child(i), grandchild: (i) => new Grandchild(i), implicit: (i) => new Implicit(i),
      old: (i) => new Old(i, 2), sub: (i) => new Sub(i), wrapper: (i) => new Wrapper(i, "b", [i]), branches: (i) => new Branches(i % 8), setter: () => new Setter(), init: (i) => new Init(i),
      list: (i) => new List(i, i + 1), fault: (i) => new Fault("m" + i), frozen: (i) => new Frozen(i % 4), throws: (i) => new Throws(i % 3), escapes: (i) => new Escapes(i), mixed: (i) => new Mixed(i),
      reflect: (i) => Reflect.construct(Old, [i, 3], Many), reflectSame: (i) => Reflect.construct(Many, [i]), reflectChild: (i) => Reflect.construct(Child, [i], Late), bound: (i) => new (Old.bind(null, i))(4), spread: (i) => new Old(...[i, 5]),
    };
    for (const [name, f] of Object.entries(make)) {
      let hash = 0, text = "";
      for (let i = 0; i < rounds; i++) {
        let line;
        try { line = show(f(i)); } catch (e) { line = e.name + ": " + (e instanceof RangeError ? e.message : ""); }
        if (i < 3 || i === 5) text += "\n  " + line;
        if (i < 6) for (let k = 0; k < line.length; k++) hash = (hash * 31 + line.charCodeAt(k)) | 0;
      }
      out.push(name + " " + hash + text);
    }
    const first = new Many({ v: 1 }), later = [];
    for (let i = 0; i < rounds; i++) { const m = new Many(i); m.set({ v: i }); later.push(m); first.step(); first.set([i]); if (i % 3 === 0) m.extra = i; }
    out.push((first.sum - first.pos) + "," + (first.pos === rounds) + "," + (first.l[0] === rounds - 1) + "," + later.slice(0, 6).map((m) => m.sum + m.l.v + (m.extra ?? "-")).join());
    const priv = [new Privates(1), new Privates(2)];
    for (let i = 0; i < 6; i++) out.push(priv.map((x) => x.bump() + ":" + x.after + ":" + Object.keys(x)).join(" "));
    const lates = [];
    for (let i = 0; i < 6; i++) { const o = new Late(); for (let k = 0; k < i * 4; k++) o["k" + k] = k; lates.push(o); }
    out.push(lates.map((o) => Object.keys(o).length + ":" + o.k11).join());
    let made = 0;
    for (let i = 0; i < rounds * 20; i++) { const o = i % 2 ? new Many(i) : new Child(i); if (o.d === "3" && o.l.o === i && o.c[0] === 2) made++; else if (o.c5 && o.c5() === i && o.c3[0] === i) made += 2; }
    out.push(made === rounds * 30);
    out.join("\n");
    """#

/// The output of Node.js.
private let constructorExpected = #"""
    many -39325120
      Many{"a":0,"b":1,"c":[2],"d":"3","e":4.5,"f":5,"g":6,"h":7,"i":8,"pos":0,"k":1,"l":{"o":0}}12
      Many{"a":1,"b":1,"c":[2],"d":"3","e":4.5,"f":5,"g":6,"h":7,"i":8,"pos":0,"k":1,"l":{"o":1}}12
      Many{"a":2,"b":1,"c":[2],"d":"3","e":4.5,"f":5,"g":6,"h":7,"i":8,"pos":0,"k":1,"l":{"o":2}}12
      Many{"a":5,"b":1,"c":[2],"d":"3","e":4.5,"f":5,"g":6,"h":7,"i":8,"pos":0,"k":1,"l":{"o":5}}12
    fields 308988768
      Fields{"a":1,"b":"2","c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9,"j":[1,9],"k1":11}11
      Fields{"a":1,"b":"2","c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9,"j":[1,9],"k1":11}11
      Fields{"a":1,"b":"2","c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9,"j":[1,9],"k1":11}11
      Fields{"a":1,"b":"2","c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9,"j":[1,9],"k1":11}11
    parent -928747939
      Parent{"p0":0,"p1":0,"p2":0.5,"p3":"p0","p4":null}5
      Parent{"p0":0,"p1":1,"p2":1.5,"p3":"p1","p4":null}5
      Parent{"p0":0,"p1":2,"p2":2.5,"p3":"p2","p4":null}5
      Parent{"p0":0,"p1":5,"p2":5.5,"p3":"p5","p4":null}5
    child -1518259053
      Child{"p0":0,"p1":0,"p2":0.5,"p3":"p0","p4":0,"c0":0,"c1":1,"c2":0,"c3":[0],"c4":"parent0","c5":"fn:0"}11
      Child{"p0":0,"p1":2,"p2":2.5,"p3":"p2","p4":2,"c0":2,"c1":1,"c2":1,"c3":[1],"c4":"parent2","c5":"fn:1"}11
      Child{"p0":0,"p1":4,"p2":4.5,"p3":"p4","p4":4,"c0":4,"c1":1,"c2":2,"c3":[2],"c4":"parent4","c5":"fn:2"}11
      Child{"p0":0,"p1":10,"p2":10.5,"p3":"p10","p4":10,"c0":10,"c1":1,"c2":5,"c3":[5],"c4":"parent10","c5":"fn:5"}11
    grandchild 378985880
      Grandchild{"p0":0,"p1":2,"p2":2.5,"p3":"p2","p4":2,"c0":2,"c1":1,"c2":1,"c3":[1],"c4":"parent2","c5":"fn:1","g0":1,"g2":"g","even":true,"g3":0,"g4":"Grandchild"}17
      Grandchild{"p0":0,"p1":2,"p2":2.5,"p3":"p2","p4":2,"c0":2,"c1":1,"c2":1,"c3":[1],"c4":"parent2","c5":"fn:1","g0":1,"g2":"g","g3":1,"g4":"Grandchild"}16
      Grandchild{"p0":0,"p1":6,"p2":6.5,"p3":"p6","p4":6,"c0":6,"c1":1,"c2":3,"c3":[3],"c4":"parent6","c5":"fn:3","g0":3,"g2":"g","even":true,"g3":2,"g4":"Grandchild"}17
      Grandchild{"p0":0,"p1":10,"p2":10.5,"p3":"p10","p4":10,"c0":10,"c1":1,"c2":5,"c3":[5],"c4":"parent10","c5":"fn:5","g0":5,"g2":"g","g3":5,"g4":"Grandchild"}16
    implicit 423576920
      Implicit{"p0":0,"p1":2,"p2":2.5,"p3":"p2","p4":2,"c0":2,"c1":1,"c2":1,"c3":[1],"c4":"parent2","c5":"fn:1","g0":1,"g2":"g","even":true,"g3":0,"g4":"Implicit"}17
      Implicit{"p0":0,"p1":2,"p2":2.5,"p3":"p2","p4":2,"c0":2,"c1":1,"c2":1,"c3":[1],"c4":"parent2","c5":"fn:1","g0":1,"g2":"g","g3":1,"g4":"Implicit"}16
      Implicit{"p0":0,"p1":6,"p2":6.5,"p3":"p6","p4":6,"c0":6,"c1":1,"c2":3,"c3":[3],"c4":"parent6","c5":"fn:3","g0":3,"g2":"g","even":true,"g3":2,"g4":"Implicit"}17
      Implicit{"p0":0,"p1":10,"p2":10.5,"p3":"p10","p4":10,"c0":10,"c1":1,"c2":5,"c3":[5],"c4":"parent10","c5":"fn:5","g0":5,"g2":"g","g3":5,"g4":"Implicit"}16
    old 1340267149
      Old{"x0":0,"x1":2,"x2":2,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"0","x9":3}10
      Old{"x0":1,"x1":2,"x2":3,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"1","x9":3}10
      Old{"x0":2,"x1":2,"x2":4,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"2","x9":3}10
      Old{"x0":5,"x1":2,"x2":7,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"5","x9":3}10
    sub -281088811
      Sub{"x0":0,"x1":1,"x2":1,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"0","x9":1.5,"y0":0,"y1":2.5}12
      Sub{"x0":1,"x1":1,"x2":2,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"1","x9":1.5,"y0":1,"y1":3.5}12
      Sub{"x0":2,"x1":1,"x2":3,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"2","x9":1.5,"y0":2,"y1":4.5}12
      Sub{"x0":5,"x1":1,"x2":6,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"5","x9":1.5,"y0":5,"y1":7.5}12
    wrapper 567348413
      Wrapper{"w0":0,"w1":"b","w2":[0],"w3":3,"w4":4,"w5":5,"w6":6,"w7":7,"w8":8,"w9":"0b"}10
      Wrapper{"w0":1,"w1":"b","w2":[1],"w3":3,"w4":4,"w5":5,"w6":6,"w7":7,"w8":8,"w9":"1b"}10
      Wrapper{"w0":2,"w1":"b","w2":[2],"w3":3,"w4":4,"w5":5,"w6":6,"w7":7,"w8":8,"w9":"2b"}10
      Wrapper{"w0":5,"w1":"b","w2":[5],"w3":3,"w4":4,"w5":5,"w6":6,"w7":7,"w8":8,"w9":"5b"}10
    branches 674947111
      Branches{"k":0,"b3":3,"b2":2,"b1":1,"last":0}5
      Branches{"k":1,"b1":1,"b2":2,"b3":3,"last":1}5
      Branches{"k":2,"b3":3,"b2":2,"b1":1,"n0":0,"n1":1,"last":2}7
      Object{"other":{"k":5,"b1":1,"b2":2,"b3":3,"last":5}}1
    setter -1000247520
      Setter{"a":1,"b":2,"c":3,"d":4,"stored":5,"f":6,"g":7,"h":8,"j":10}10
      Setter{"a":1,"b":2,"c":3,"d":4,"stored":5,"f":6,"g":7,"h":8,"j":10}10
      Setter{"a":1,"b":2,"c":3,"d":4,"stored":5,"f":6,"g":7,"h":8,"j":10}10
      Setter{"a":1,"b":2,"c":3,"d":4,"stored":5,"f":6,"g":7,"h":8,"j":10}10
    init 1899541638
      Init{"r0":0,"r1":1,"r2":2,"r3":3,"r4":4,"r5":5,"r6":6,"r7":7,"r8":8,"r9":[0]}10
      Init{"r0":1,"r1":1,"r2":2,"r3":3,"r4":4,"r5":5,"r6":6,"r7":7,"r8":8,"r9":[1]}10
      Init{"r0":2,"r1":1,"r2":2,"r3":3,"r4":4,"r5":5,"r6":6,"r7":7,"r8":8,"r9":[2]}10
      Init{"r0":5,"r1":1,"r2":2,"r3":3,"r4":4,"r5":5,"r6":6,"r7":7,"r8":8,"r9":[5]}10
    list -1052082246
      List[0,1]12
      List[1,2]12
      List[2,3]12
      List[5,6]12
    fault 717314980
      Fault{"q0":0,"q1":1,"q2":2,"q3":3,"q4":4,"q5":5,"q6":6,"q7":7,"q8":2}9
      Fault{"q0":0,"q1":1,"q2":2,"q3":3,"q4":4,"q5":5,"q6":6,"q7":7,"q8":2}9
      Fault{"q0":0,"q1":1,"q2":2,"q3":3,"q4":4,"q5":5,"q6":6,"q7":7,"q8":2}9
      Fault{"q0":0,"q1":1,"q2":2,"q3":3,"q4":4,"q5":5,"q6":6,"q7":7,"q8":2}9
    frozen -2059999261
      Frozen{"z0":0,"z1":1,"z2":2,"z3":3,"z4":4,"z5":5,"z6":6,"z7":7,"z8":8}9
      Frozen{"z0":0,"z1":1,"z2":2,"z3":3,"z4":4,"z5":5,"z6":6,"z7":7,"z8":8}9
      TypeError: 
      Frozen{"z0":0,"z1":1,"z2":2,"z3":3,"z4":4,"z5":5,"z6":6,"z7":7,"z8":8}9
    throws 1252111464
      Throws{"t0":0,"t1":1,"t2":2,"t3":3,"t4":4,"t5":5,"t6":6,"t7":7,"t8":8,"t9":9}10
      RangeError: t1
      Throws{"t0":2,"t1":1,"t2":2,"t3":3,"t4":4,"t5":5,"t6":6,"t7":7,"t8":8,"t9":9}10
      Throws{"t0":2,"t1":1,"t2":2,"t3":3,"t4":4,"t5":5,"t6":6,"t7":7,"t8":8,"t9":9}10
    escapes -1272806409
      Escapes{"s0":0,"s1":[0,1,2],"s2":["s0","s1"],"s3":1,"s4":4,"s5":5,"s6":6,"s7":7,"s8":{"me":"again"},"s9":9}10
      Escapes{"s0":1,"s1":[1,2,3],"s2":["s0","s1"],"s3":2,"s4":4,"s5":5,"s6":6,"s7":7,"s8":{"me":"again"},"s9":9}10
      Escapes{"s0":2,"s1":[2,3,4],"s2":["s0","s1"],"s3":3,"s4":4,"s5":5,"s6":6,"s7":7,"s8":{"me":"again"},"s9":9}10
      Escapes{"s0":5,"s1":[5,6,7],"s2":["s0","s1"],"s3":6,"s4":4,"s5":5,"s6":6,"s7":7,"s8":{"me":"again"},"s9":9}10
    mixed -1672588096
      Mixed{"p0":0,"p1":0,"p2":0.5,"p3":"p0","p4":null,"mix0":1,"mix1":2,"mix2":3,"mix3":4,"mix4":5,"last":0}11
      Mixed{"p0":0,"p1":1,"p2":1.5,"p3":"p1","p4":null,"mix0":1,"mix1":2,"mix2":3,"mix3":4,"mix4":5,"last":1}11
      Mixed{"p0":0,"p1":2,"p2":2.5,"p3":"p2","p4":null,"mix0":1,"mix1":2,"mix2":3,"mix3":4,"mix4":5,"last":2}11
      Mixed{"p0":0,"p1":5,"p2":5.5,"p3":"p5","p4":null,"mix0":1,"mix1":2,"mix2":3,"mix3":4,"mix4":5,"last":5}11
    reflect 1922835843
      Many{"x0":0,"x1":3,"x2":3,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"0","x9":4.5}10
      Many{"x0":1,"x1":3,"x2":4,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"1","x9":4.5}10
      Many{"x0":2,"x1":3,"x2":5,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"2","x9":4.5}10
      Many{"x0":5,"x1":3,"x2":8,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"5","x9":4.5}10
    reflectSame -39325120
      Many{"a":0,"b":1,"c":[2],"d":"3","e":4.5,"f":5,"g":6,"h":7,"i":8,"pos":0,"k":1,"l":{"o":0}}12
      Many{"a":1,"b":1,"c":[2],"d":"3","e":4.5,"f":5,"g":6,"h":7,"i":8,"pos":0,"k":1,"l":{"o":1}}12
      Many{"a":2,"b":1,"c":[2],"d":"3","e":4.5,"f":5,"g":6,"h":7,"i":8,"pos":0,"k":1,"l":{"o":2}}12
      Many{"a":5,"b":1,"c":[2],"d":"3","e":4.5,"f":5,"g":6,"h":7,"i":8,"pos":0,"k":1,"l":{"o":5}}12
    reflectChild -1720720408
      Late{"p0":0,"p1":0,"p2":0.5,"p3":"p0","p4":0,"c0":0,"c1":1,"c2":0,"c3":[0],"c5":"fn:0"}11
      Late{"p0":0,"p1":2,"p2":2.5,"p3":"p2","p4":2,"c0":2,"c1":1,"c2":1,"c3":[1],"c5":"fn:1"}11
      Late{"p0":0,"p1":4,"p2":4.5,"p3":"p4","p4":4,"c0":4,"c1":1,"c2":2,"c3":[2],"c5":"fn:2"}11
      Late{"p0":0,"p1":10,"p2":10.5,"p3":"p10","p4":10,"c0":10,"c1":1,"c2":5,"c3":[5],"c5":"fn:5"}11
    bound 593282683
      Old{"x0":0,"x1":4,"x2":4,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"0","x9":6}10
      Old{"x0":1,"x1":4,"x2":5,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"1","x9":6}10
      Old{"x0":2,"x1":4,"x2":6,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"2","x9":6}10
      Old{"x0":5,"x1":4,"x2":9,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"5","x9":6}10
    spread -1294064586
      Old{"x0":0,"x1":5,"x2":5,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"0","x9":7.5}10
      Old{"x0":1,"x1":5,"x2":6,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"1","x9":7.5}10
      Old{"x0":2,"x1":5,"x2":7,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"2","x9":7.5}10
      Old{"x0":5,"x1":5,"x2":10,"x3":3,"x4":4,"x5":5,"x6":6,"x7":7,"x8":"5","x9":7.5}10
    14.5,true,true,14.5,15.5-,16.5-,20.5,18.5-,19.5-
    44:10:pub,after 45:11:pub,after
    46:10:pub,after 47:11:pub,after
    48:10:pub,after 49:11:pub,after
    50:10:pub,after 51:11:pub,after
    52:10:pub,after 53:11:pub,after
    54:10:pub,after 55:11:pub,after
    1:undefined,5:undefined,9:undefined,13:11,17:11,21:11
    true
    """#

/// The inline slots of the objects that constructors make (LLP 0003#inline-slots-of-constructors).
@Suite("Constructor fields")
struct ConstructorFieldTests {
    private func inlineSlots(_ vm: JSVM, _ code: String) throws -> Int {
        let ptr = try #require(try vm.evaluate(code).asPtr)
        return Int(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).aux)
    }

    /// `this.<name>0 = 0; this.<name>1 = 1; ...`
    private static func writes(_ count: Int, _ name: String = "a", from: Int = 0) -> String {
        (from..<(from + count)).map { "this.\(name)\($0) = \($0);" }.joined(separator: " ")
    }

    /// Programs that end with the first object of a constructor, with the number of its inline slots.
    private static let firstObjects: [(slots: Int, code: String)] = [
        (8, "new (class { constructor() { \(writes(3)) } })"),
        (8, "new (class { constructor() { \(writes(8)) } })"),
        (12, "new (class { constructor() { \(writes(9)) } })"),
        (12, "new (class { constructor() { \(writes(12)) } })"),
        (24, "new (class { constructor(x) { this.x = x; if (x) { \(writes(20)) } else { \(writes(20)) } } })(1)"),
        (64, "new (class { constructor() { \(writes(90)) } })"),
        (16, "function F(o) { \(writes(13)) this.a0 = o; } new F({})"),
        (16, "var F = function () { var self = this; \(writes(13).replacingOccurrences(of: "this", with: "self")) }; new F"),
        (12, "class A { a = 1; b = 2; c = 3; d = 4; e = 5; 'f' = 6; g; h; i; j = [10] } new A"),
        (12, "class A { a = 1; b = 2; c = 3; d = 4; e = 5; constructor() { this.a = 0; this.f = 6; this.g = 7; this.h = 8; this.i = 9; } } new A"),
        // Parent classes.
        (12, "class A { constructor() { \(writes(5)) } } class B extends A { constructor() { super(); \(writes(5, "b")) } } new B"),
        (8, "class A { constructor() { \(writes(5)) } } class B extends A { constructor() { super(); \(writes(5)) } } new B"),
        (16, "class A { a0 = 0; constructor() { \(writes(5)) } } class B extends A {} class C extends B { \((0..<8).map { "c\($0) = \($0);" }.joined(separator: " ")) } new C"),
        (12, "class A { constructor() { \(writes(5)) } } class B extends A { constructor() { super(); this.f = () => this.b0; \(writes(5, "b")) } } new B"),
        (12, "class A { constructor() { \(writes(5)) } } new A; class B extends A { constructor() { super(); \(writes(5, "b")) } } new B"),
        (12, "class A { constructor() { \(writes(10)) } } Reflect.construct(A, [])"),
        (8, "class A { constructor() { \(writes(10)) } } class B { } Reflect.construct(A, [], B)"),
        (12, "class A { constructor() { this.f = () => this.a0; \(writes(10)) } } new A"),
        (12, "class A { constructor() { this.f = () => this.a0; } } class B extends A { x = 1; constructor(o) { if (o) { super(); } else { super(1); } \(writes(8)) } } new B"),
        (12, "function g(a, b) { return a; } class A { } class B extends A { constructor() { super(); this.a0 = g({}, this); \(writes(10)) } } new B"),
        // Writes to other objects do not count.
        (8, "class A { constructor() { var o = {}; \(writes(12).replacingOccurrences(of: "this", with: "o")) this.o = o; } } new A"),
        (8, "class A { constructor() { this.f = function () { \(writes(12)) }; } } new A"),
    ]

    @Test("The first object of a class has inline slots for the fields that the code of the class shows")
    func firstObject() throws {
        for gcStress in [false, true] {
            for (index, (slots, code)) in Self.firstObjects.enumerated() {
                let vm = JSVM()
                vm.heap.gcStress = gcStress
                let found = try inlineSlots(vm, code)
                #expect(found == slots, "program \(index), GC stress: \(gcStress)")
            }
        }
    }

    /// Fields that the code of the constructor does not show: computed names, and functions that write the fields.
    private static let laterObjects = """
        function define(o, k, v) { Object.defineProperty(o, k, { value: v, writable: true, enumerable: true, configurable: true }); return o; }
        class Computed { constructor(n) { for (var i = 0; i < n; i++) this['k' + i] = i; } }
        class Init { constructor() { this.reset(); } reset() { \(writes(20)) } }
        class Defined { constructor() { for (var i = 0; i < 12; i++) define(this, 'd' + i, i); } }
        function Parent() { \(writes(14)) }
        function Child() { Parent.call(this); this.last = 1; }
        class Derived extends Computed { constructor(n) { super(n); this.last = 1; } }
        class Private { \((0..<10).map { "#p\($0) = \($0);" }.joined(separator: " ")) sum() { return this.#p0 + this.#p9; } }
        """

    @Test("Later objects have inline slots for the fields that other functions write")
    func laterObject() throws {
        let vm = JSVM()
        _ = try vm.evaluate(Self.laterObjects)
        for (code, first, second) in [
            ("new Computed(17)", 8, 20), ("new Init", 8, 20), ("new Defined", 8, 12), ("new Child", 8, 16),
            ("new Derived(9)", 8, 12), ("new Private", 8, 12), ("new Computed(90)", 20, 64),
        ] {
            #expect(try inlineSlots(vm, code) == first, "first object: \(code)")
            #expect(try inlineSlots(vm, code) == second, "second object: \(code)")
        }
        // Properties that code adds after the constructor do not change the class.
        _ = try vm.evaluate("class Late { constructor() { this.a = 1; } }; function add(o) { for (var i = 0; i < 20; i++) o['k' + i] = i; } add(new Late);")
        #expect(try inlineSlots(vm, "new Late") == 8)
    }

    @Test("Constructors of all kinds make the same objects as Node.js", arguments: [
        "interpreter", "mapped image", "JIT", "AOT with UBSan", "linked AOT with UBSan", "debugger statements",
    ])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(constructorScript, moduleName: "constructors.js", debugStatements: mode == "debugger statements")
        let linked = mode == "linked AOT with UBSan"
        let aotLib = linked || mode == "AOT with UBSan"
            ? try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(linked: linked), ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (16_384, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            if gcStress { _ = try vm.evaluate("globalThis.shortRun = true") }
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "constructors.js")
                : try vm.loadModule(bytecode, sourceURL: "constructors.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), constructorExpected)
            #expect(difference == nil, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
