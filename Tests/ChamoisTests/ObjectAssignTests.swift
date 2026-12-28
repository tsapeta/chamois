import CChamoisABI
import Chamois
import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

// @ref LLP 0003#inline-slot-invariance -- the copy of an object can have a different shape than its source

/// `Object.assign` with targets and sources that have the same properties but a different number of
/// inline slots, in loops that use the caches of `ch_interp_object_assign_multi`: each result is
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

@Suite("Object.assign")
struct ObjectAssignTests {
    @Test("copies of objects with different inline slots, like Node.js")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(objectAssignScript, moduleName: "object-assign.js")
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
                let difference = textDifference(vm.readString(try vm.run(loaded)), objectAssignExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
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
