import CChamoisABI
import Chamois
import Foundation
import Testing

// Objects with a dictionary shape (LLP 0003#dictionary-shapes) and arrays with more than 65,536
// elements. The expected strings are the output of Node.js for the same scripts.

private let wideObjectScript = #"""
    function wide() {
        var o = {};
        var n = 66000;
        for (var i = 0; i < n; i++) o["p" + i] = i;
        var sum = 0, bad = 0;
        for (var i = 0; i < n; i++) { var v = o["p" + i]; if (v !== i) bad++; sum += v; }
        var keys = Object.keys(o);
        o.p65535 = "edge"; o.p65536 = "next";
        delete o.p3;
        o.added = 1;
        var cnt = 0, last = "";
        for (var k in o) { cnt++; last = k; }
        var copy = Object.assign({}, o);
        var spread = { ...o };
        var { p0, p1, ...rest } = o;
        var js = JSON.stringify(o);
        var back = JSON.parse(js);
        return [bad, sum, keys.length, keys[0], keys[65999], o.p65535, o.p65536, o.p3, cnt, last,
            Object.keys(copy).length, copy.p65999, Object.keys(spread).length, spread.p65537,
            Object.keys(rest).length, rest.p2, p0 + p1, js.length, Object.keys(back).length, back.p65999,
            back.added, "p65534" in o, o.hasOwnProperty("p3")].join("|");
    }
    wide();
    """#

private let wideObjectExpected = #"""
    0|2177967000|66000|p0|p65999|edge|next||66000|added|66000|65999|66000|65537|65998|2|1|967786|66000|65999|1|true|false
    """#

private let dictionaryChurnScript = #"""
    function churn() {
        var out = [];
        var cache = {};
        for (var i = 0; i < 400; i++) {
            cache["id" + i] = { v: i };
            if (i >= 8) delete cache["id" + (i - 8)];
        }
        out.push(Object.keys(cache).join(","));
        var s = 0; for (var k in cache) s += cache[k].v; out.push(s);
        var o = {};
        for (var i = 0; i < 40; i++) o["k" + i] = i;
        for (var i = 0; i < 30; i++) delete o["k" + i];
        o.z = "z"; o[7] = "seven"; o[2] = "two"; o.k35 = "upd"; o.a = "a";
        out.push(Object.keys(o).join(","));
        out.push(JSON.stringify(o));
        out.push(Object.entries(o).length + ":" + Object.values(o).join(""));
        var c = Object.assign({ pre: 1 }, o); var sp = { ...o, post: 2 }; var { z, ...rest } = o;
        out.push(Object.keys(c).join(",") + "/" + Object.keys(sp).length + "/" + z + "/" + Object.keys(rest).length);
        Object.defineProperty(o, "hidden", { value: 5, enumerable: false, writable: false, configurable: true });
        Object.defineProperty(o, "acc", { get: function () { return this.k35 + "!"; }, enumerable: true, configurable: true });
        o.hidden = 9;
        out.push(o.hidden + ":" + o.acc + ":" + Object.keys(o).length + ":" + JSON.stringify(Object.getOwnPropertyDescriptor(o, "hidden")));
        delete o.acc;
        var child = Object.create(o); child.own = 1;
        out.push(child.z + ":" + child.k35 + ":" + ("a" in child) + ":" + Object.keys(child).join());
        o.late = "L"; delete o.z;
        out.push(child.late + ":" + child.z);
        var f = {}; for (var i = 0; i < 30; i++) f["f" + i] = i; for (var i = 0; i < 20; i++) delete f["f" + i];
        Object.freeze(f); f.f25 = "no"; f.newp = 1; delete f.f26;
        out.push(Object.isFrozen(f) + ":" + f.f25 + ":" + f.newp + ":" + Object.keys(f).length);
        var sym = Symbol("s"); function P() { for (var i = 0; i < 30; i++) this["m" + i] = i; }
        var p = new P(); for (var i = 0; i < 20; i++) delete p["m" + i]; p[sym] = "sv"; p.m25++;
        out.push(p[sym] + ":" + p.m25 + ":" + (p instanceof P) + ":" + Object.getOwnPropertySymbols(p).length + ":" + Object.keys(p).length);
        var list = [];
        for (var j = 0; j < 50; j++) {
            var d = {}; for (var i = 0; i < 24; i++) d["q" + i] = i + j; for (var i = 0; i < 18; i++) delete d["q" + i];
            list.push(d);
        }
        var js = JSON.stringify(list); var back = JSON.parse(js);
        out.push(js.length + ":" + back[49].q23 + ":" + Object.keys(back[0]).join(""));
        var tj = {}; for (var i = 0; i < 24; i++) tj["t" + i] = i; for (var i = 0; i < 18; i++) delete tj["t" + i];
        tj.child = { toJSON: function () { delete tj.t20; tj.fresh = 1; return "T"; } }; tj.tail = "end";
        out.push(JSON.stringify(tj) + JSON.stringify({ a: [tj] }, null, 1).length);
        var h = {}; for (var i = 0; i < 30; i++) h["h" + i] = i; for (var i = 0; i < 20; i++) delete h["h" + i];
        h.x = 1; h.y = 2; var t = 0;
        for (var i = 0; i < 2000; i++) { h.x = h.x + 1; t += h.x + h.y + h.h25; if (i == 1000) { delete h.y; h.y = 5; } }
        out.push(t + ":" + h.x);
        var g = {}; for (var i = 0; i < 20; i++) g["g" + i] = i; for (var i = 0; i < 16; i++) delete g["g" + i];
        var m = new Map(); m.set(g, 1); var ws = new WeakMap(); ws.set(g, "w");
        g.more = 1; delete g.g17;
        out.push(m.get(g) + ":" + ws.get(g) + ":" + Object.keys(g).join() + ":" + Object.getOwnPropertyNames(g).length + ":" + Reflect.ownKeys(g).length);
        return out.join("\n");
    }
    churn();
    """#

private let dictionaryChurnExpected = #"""
    id392,id393,id394,id395,id396,id397,id398,id399
    3164
    2,7,k30,k31,k32,k33,k34,k35,k36,k37,k38,k39,z,a
    {"2":"two","7":"seven","k30":30,"k31":31,"k32":32,"k33":33,"k34":34,"k35":"upd","k36":36,"k37":37,"k38":38,"k39":39,"z":"z","a":"a"}
    14:twoseven3031323334upd36373839za
    2,7,pre,k30,k31,k32,k33,k34,k35,k36,k37,k38,k39,z,a/15/z/13
    5:upd!:15:{"value":5,"writable":false,"enumerable":false,"configurable":true}
    z:upd:true:own
    L:undefined
    true:25:undefined:10
    sv:26:true:1:10
    2801:72:q18q19q20q21q22q23
    {"t18":18,"t19":19,"t20":20,"t21":21,"t22":22,"t23":23,"child":"T","tail":"end"}141
    2059997:2001
    1:w:g16,g18,g19,more:4:4
    """#

private let largeArrayScript = #"""
    function arrays(N) {
        var out = [];
        var a = []; for (var i = 0; i < N; i++) a.push(i);
        var b = []; for (var i = 0; i < N; i++) b[i] = i * 2;
        var c = new Array(N); for (var i = 0; i < N; i++) c[i] = i + 0.5;
        var s = 0; for (var i = 0; i < N; i++) s += a[i] + b[i] + c[i];
        out.push(a.length + ":" + b.length + ":" + c.length + ":" + s);
        out.push(Object.keys(a).length + ":" + a[N - 1] + ":" + b[N - 1] + ":" + c[N - 1]);
        var m = a.map(function (x) { return x + 1; }); var f = a.filter(function (x) { return x % 3 === 0; });
        out.push(m.length + ":" + m[N - 1] + ":" + f.length + ":" + f[f.length - 1] + ":" + a.reduce(function (p, x) { return p + x; }, 0));
        var sl = a.slice(5); var cc = a.concat(b); var sp = [...a, ...b];
        out.push(sl.length + ":" + sl[sl.length - 1] + ":" + cc.length + ":" + cc[cc.length - 1] + ":" + sp.length + ":" + sp[N]);
        out.push(a.indexOf(N - 1) + ":" + a.lastIndexOf(0) + ":" + a.includes(N - 2) + ":" + a.join("").length);
        var r = a.slice(); r.reverse(); r.sort(function (x, y) { return x - y; });
        out.push(r[0] + ":" + r[N - 1]);
        var d = a.splice(10, N - 20); out.push(a.length + ":" + d.length + ":" + a[10] + ":" + d[d.length - 1]);
        var g = [1]; g[N * 3] = 2; g[4] = 4; g.length = N * 3 + 5; g.push(9);
        out.push(g.length + ":" + Object.keys(g).join() + ":" + g[N * 3]);
        var h = [1.5, 2.5]; h.length = 6; out.push(JSON.stringify(h) + JSON.stringify([h]));
        var hs = ["a", 1]; hs.length = 5; hs[1] = "x"; out.push(JSON.stringify(hs));
        var dl = [1.5]; dl.length = 4000000000; dl[1] = "x"; out.push(dl.length + ":" + dl[1] + ":" + Object.keys(dl).join());
        var big = new Array(N * 20); big[0] = "x"; big[1] = "y"; out.push(big.length + ":" + Object.keys(big).join() + ":" + big[1]);
        var holes = new Array(N); for (var i = 0; i < N; i += 2) holes[i] = i; var hc = 0; holes.forEach(function () { hc++; });
        out.push(hc + ":" + (1 in holes) + ":" + holes[N - 2]);
        var ta = Array.prototype.map.call(new Uint8Array(N).fill(3), function (x) { return x + 1; });
        var tn = 0; Array.prototype.forEach.call(new Uint8Array(N), function () { tn++; });
        out.push(ta.length + ":" + ta[N - 1] + ":" + tn);
        return out.join("\n");
    }
    arrays(N);
    """#

private let largeArrayExpected200k = #"""
    200000:200000:200000:79999700000
    200000:199999:399998:199999.5
    200000:200000:66667:199998:19999900000
    199995:199999:400000:399998:400000:0
    199999:0:true:1088890
    0:199999
    20:199980:199990:199989
    600006:0,4,600000,600005:2
    [1.5,2.5,null,null,null,null][[1.5,2.5,null,null,null,null]]
    ["a","x",null,null,null]
    4000000000:x:0,1
    4000000:0,1:y
    100000:false:199998
    200000:4:200000
    """#

private let largeArrayExpected70k = #"""
    70000:70000:70000:9799895000
    70000:69999:139998:69999.5
    70000:70000:23334:69999:2449965000
    69995:69999:140000:139998:140000:0
    69999:0:true:338890
    0:69999
    20:69980:69990:69989
    210006:0,4,210000,210005:2
    [1.5,2.5,null,null,null,null][[1.5,2.5,null,null,null,null]]
    ["a","x",null,null,null]
    4000000000:x:0,1
    1400000:0,1:y
    35000:false:69998
    70000:4:70000
    """#

@Suite("Dictionary Shapes and Large Arrays")
struct DictionaryShapeTests {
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

    @Test("an object with more than 65,535 properties keeps each value (interpreter, AOT with UBSan)")
    func objectWithMoreThan65535Properties() throws {
        #expect(try interpret(wideObjectScript) == wideObjectExpected)
        #expect(try runAOT(wideObjectScript, ubsan: true) == wideObjectExpected)

        // The object has a dictionary shape, and a shared shape never has more than 65,535 slots.
        let vm = JSVM()
        let obj = try vm.evaluate("var w = {}; for (var i = 0; i < 65535; i++) w['p' + i] = i; w;")
        let ptr = try #require(obj.asPtr)
        #expect(!ShapeTable.isDictionary(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).extra))
        _ = try vm.evaluate("w.one_more = 1;")
        let ptr2 = try #require(try vm.evaluate("w;").asPtr)
        #expect(ShapeTable.isDictionary(vm.heap.rawPtr(ptr2).load(as: ChCellHeader.self).extra))
        let wideTotal = try vm.evaluate("w.p65534 + w.one_more + Object.keys(w).length;").asNumber
        #expect(wideTotal == 131_071.0)
    }

    @Test("dictionary objects after delete churn match Node (interpreter, AOT with UBSan, GC stress, JIT)")
    func dictionaryObjectsAfterDeleteChurn() throws {
        #expect(try interpret(dictionaryChurnScript) == dictionaryChurnExpected)
        #expect(try runAOT(dictionaryChurnScript, ubsan: true) == dictionaryChurnExpected)
        #expect(try interpret(dictionaryChurnScript, gcStress: true) == dictionaryChurnExpected)
        #expect(try runAOT(dictionaryChurnScript, ubsan: false, gcStress: true) == dictionaryChurnExpected)
        #expect(try interpret(dictionaryChurnScript, jit: true) == dictionaryChurnExpected)
    }

    @Test("a delete gives an object a dictionary shape only after many deletes, and slots are used again")
    func deleteConversionAndSlotReuse() throws {
        let vm = JSVM()
        func shape(_ expr: String) throws -> UInt32 {
            let ptr = try #require(try vm.evaluate(expr).asPtr)
            return vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).extra
        }
        _ = try vm.evaluate("var few = {}; for (var i = 0; i < 20; i++) few['k' + i] = i; for (var i = 0; i < 5; i++) delete few['k' + i];")
        #expect(!ShapeTable.isDictionary(try shape("few;")))
        _ = try vm.evaluate("var many = {}; for (var i = 0; i < 40; i++) many['k' + i] = i; for (var i = 0; i < 30; i++) delete many['k' + i];")
        let before = try shape("many;")
        #expect(ShapeTable.isDictionary(before))
        // Each change gives the dictionary shape a new id, and the number of slots does not grow
        // while adds use the slots of deleted properties.
        let slotsBefore = vm.shapes.propCount(of: before)
        _ = try vm.evaluate("for (var r = 0; r < 500; r++) { many['t' + r] = r; delete many['t' + r]; } many.kept = 1;")
        let after = try shape("many;")
        #expect(ShapeTable.isDictionary(after))
        #expect(after != before)
        #expect(vm.shapes.propCount(of: after) <= slotsBefore + 2)
        #expect(vm.readString(try vm.evaluate("Object.keys(many).join();")) == "k30,k31,k32,k33,k34,k35,k36,k37,k38,k39,kept")
        // The global object keeps shared shapes.
        _ = try vm.evaluate("for (var i = 0; i < 40; i++) globalThis['gv' + i] = i; for (var i = 0; i < 40; i++) delete globalThis['gv' + i];")
        #expect(!ShapeTable.isDictionary(try shape("globalThis;")))
    }

    @Test("a major GC removes the dictionary shapes of dead objects")
    func majorGCSweepsDictionaryShapes() throws {
        let vm = JSVM()
        _ = try vm.evaluate("""
            function mk(n) { var o = {}; for (var i = 0; i < 24; i++) o['k' + i] = i + n; for (var i = 0; i < 18; i++) delete o['k' + i]; return o; }
            var keep = mk(1);
            for (var j = 0; j < 3000; j++) mk(j);
            """)
        #expect(vm.shapes.dictionaryCount >= 3000)
        try vm.collectMajorGC()
        #expect(vm.shapes.dictionaryCount < 16)
        #expect(vm.readString(try vm.evaluate("JSON.stringify(keep);")) == #"{"k18":19,"k19":20,"k20":21,"k21":22,"k22":23,"k23":24}"#)

        // Without an explicit collection, the shape table asks for a major GC before the number
        // of dictionary shapes becomes large.
        _ = try vm.evaluate("for (var j = 0; j < 40000; j++) mk(j); keep.k18 = 'still';")
        #expect(vm.shapes.dictionaryCount < 20000)
        #expect(vm.readString(try vm.evaluate("keep.k18 + keep.k23;")) == "still24")
    }

    @Test("caches stay correct when dictionary shape ids start again")
    func dictionaryIdWrap() throws {
        let script = """
            function mk(n) { var o = {}; for (var i = 0; i < 24; i++) o['k' + i] = i + n; for (var i = 0; i < 18; i++) delete o['k' + i]; return o; }
            var live = []; for (var i = 0; i < 8; i++) live.push(mk(i * 100));
            function read(o) { return o.k20 + o.k23 + (o.extra || 0); }
            function round(r) {
                var t = 0;
                for (var i = 0; i < 8; i++) {
                    var o = live[i];
                    o['x' + r] = r; delete o['x' + r];
                    if (r % 3 == 0) o.extra = r; else delete o.extra;
                    t += read(o) + Object.keys(o).length + JSON.stringify(o).length;
                    for (var k in o) t += k.length;
                    var key = 'k' + (18 + (r % 6)); t += o[key];
                    t += ('extra' in o ? 1 : 0) + (o.hasOwnProperty('k19') ? 1 : 0);
                }
                for (var j = 0; j < 40; j++) mk(j);
                return t;
            }
            0;
            """
        let reference = JSVM()
        let wrapping = JSVM()
        wrapping.shapes.dictionaryIdLimit = ShapeTable.dictionaryBase + 2048
        _ = try reference.evaluate(script)
        _ = try wrapping.evaluate(script)
        for r in 0..<60 {
            let expected = try reference.evaluate("round(\(r));").asNumber
            let actual = try wrapping.evaluate("round(\(r));").asNumber
            #expect(actual == expected)
            if r % 4 == 3 {
                try reference.collectMajorGC()
                try wrapping.collectMajorGC()
            }
        }
        #expect(wrapping.shapes.dictionaryIdWraps > 0)
        #expect(reference.shapes.dictionaryIdWraps == 0)
    }

    @Test("checkpoint and rollback keep dictionary objects")
    func checkpointRollbackWithDictionaryObjects() throws {
        let vm = JSVM()
        _ = try vm.evaluate("""
            var d = {}; for (var i = 0; i < 40; i++) d['k' + i] = i; for (var i = 0; i < 30; i++) delete d['k' + i];
            d.name = 'before';
            """)
        let before = vm.readString(try vm.evaluate("JSON.stringify(d);"))
        let cp = try vm.checkpoint()
        for round in 0..<3 {
            _ = try vm.evaluate("for (var i = 0; i < 50; i++) { d['n' + i] = i; } delete d.k35; d.name = 'after\(round)'; var e = {}; for (var i = 0; i < 30; i++) e['e' + i] = i; for (var i = 0; i < 20; i++) delete e['e' + i];")
            #expect(vm.readString(try vm.evaluate("JSON.stringify(d);")) != before)
            try vm.rollback(to: cp)
            #expect(vm.readString(try vm.evaluate("JSON.stringify(d);")) == before)
            #expect(vm.readString(try vm.evaluate("Object.keys(d).join();")) == "k30,k31,k32,k33,k34,k35,k36,k37,k38,k39,name")
        }
        _ = try vm.evaluate("d.z = 1; delete d.k30;")
        #expect(vm.readString(try vm.evaluate("Object.keys(d).join();")) == "k31,k32,k33,k34,k35,k36,k37,k38,k39,name,z")
    }

    @Test("rollback keeps the dictionary objects that stay after most of them are dead")
    func rollbackAfterMostDictionariesDied() throws {
        let vm = JSVM()
        // 200 dictionary objects make the id table large. 16 of them stay, with ids far apart.
        _ = try vm.evaluate("""
            var all = [];
            for (var n = 0; n < 200; n++) {
              var o = {}; for (var i = 0; i < 40; i++) o['k' + i] = n * 100 + i;
              for (var i = 0; i < 30; i++) delete o['k' + i];
              all.push(o);
            }
            var kept = []; for (var n = 0; n < 200; n += 13) kept.push(all[n]);
            all = null; o = null;
            function sum() { var t = 0; for (var j = 0; j < kept.length; j++) { var ks = Object.keys(kept[j]); for (var m = 0; m < ks.length; m++) t += kept[j][ks[m]]; } return t + ':' + kept.length; }
            """)
        try vm.collectMajorGC()
        let before = vm.readString(try vm.evaluate("sum();"))
        #expect(before == "1565520:16")
        let cp = try vm.checkpoint()
        for _ in 0..<2 {
            _ = try vm.evaluate("for (var j = 0; j < kept.length; j++) { kept[j].extra = j; delete kept[j].k35; }")
            #expect(vm.readString(try vm.evaluate("sum();")) != before)
            try vm.rollback(to: cp)
            #expect(vm.readString(try vm.evaluate("sum();")) == before)
        }
        let fork = try cp.fork()
        #expect(fork.readString(try fork.evaluate("for (var j = 0; j < kept.length; j++) { kept[j].extra = 1; } sum();")) == "1565536:16")
    }

    @Test("arrays with more than 65,536 elements match Node (interpreter, AOT with UBSan, GC stress, JIT)")
    func largeArrays() throws {
        let big = "var N = 200000;\n" + largeArrayScript
        let small = "var N = 70000;\n" + largeArrayScript
        #expect(try interpret(big) == largeArrayExpected200k)
        #expect(try runAOT(big, ubsan: true) == largeArrayExpected200k)
        #expect(try interpret(small, gcStress: true) == largeArrayExpected70k)
        #expect(try interpret(big, jit: true) == largeArrayExpected200k)
    }

    @Test("an array that script code fills from index 0 keeps its elements in dense storage")
    func largeArraysStayDense() throws {
        let vm = JSVM()
        func cell(_ expr: String) throws -> (cell: ChArrayCell, storageLen: UInt32) {
            let ptr = try #require(try vm.evaluate(expr).asPtr)
            let ac = vm.heap.rawPtr(ptr).load(as: ChArrayCell.self)
            guard ac.storage != 0 else { return (ac, 0) }
            let len = vm.heap.rawPtr(HeapPtr32(unchecked: ac.storage)).load(as: ChSmallValueArrayCell.self).len
            return (ac, len)
        }
        _ = try vm.evaluate("""
            var pushed = []; for (var i = 0; i < 300000; i++) pushed.push(i);
            var indexed = []; for (var i = 0; i < 300000; i++) indexed[i] = 'v' + (i & 7);
            var sized = new Array(300000); for (var i = 0; i < 300000; i++) sized[i] = i;
            var lazy = new Array(3000000); for (var i = 0; i < 100000; i++) lazy[i] = i;
            var sparse = [1]; sparse[5000000] = 2;
            """)
        for name in ["pushed", "indexed", "sized"] {
            let (ac, storageLen) = try cell("\(name);")
            #expect((ac.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0, "\(name) has an expando")
            #expect(ac.header.extra == 300_000)
            #expect(storageLen == 300_000)
        }
        // `new Array(n)` for a very large n has no storage at first. Stores from index 0 give it
        // dense storage for the elements only.
        let (lazyCell, lazyLen) = try cell("lazy;")
        #expect((lazyCell.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0)
        #expect(lazyCell.header.extra == 3_000_000)
        #expect(lazyLen == 100_000)
        // A store far after the dense elements makes a property, not 5,000,000 holes.
        let (sparseCell, sparseLen) = try cell("sparse;")
        #expect((sparseCell.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0)
        #expect(sparseCell.header.extra == 5_000_001)
        #expect(sparseLen == 1)
        let total = try vm.evaluate("pushed[299999] + sized[150000] + lazy[99999] + sparse[5000000] + lazy.length;").asNumber
        #expect(total == 3_550_000.0)
    }

    @Test("a call with more than 65,535 arguments throws a RangeError")
    func tooManyArguments() throws {
        let vm = JSVM()
        let result = try vm.evaluate("""
            function count() { return arguments.length; }
            var ok = count.apply(null, new Array(65535).fill(0));
            var err = '';
            try { count.apply(null, new Array(70000).fill(0)); } catch (e) { err = e instanceof RangeError ? 'RangeError' : String(e); }
            ok + ':' + err;
            """)
        #expect(vm.readString(result) == "65535:RangeError")
    }
}
