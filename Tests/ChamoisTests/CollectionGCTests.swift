import CChamoisABI
import Chamois
import ChamoisCore
@testable import ChamoisVM
import Testing

// Minor GCs look only at the Maps, Sets, WeakMaps, and WeakSets that are new or that can point into
// the nursery (`LLP 0002#collections-in-minor-gcs`). The script compares collections of all ages with
// plain arrays while random operations change them. The expected string comes from Node.js.
private let collectionGCScript = #"""
    (function () {
    // Old and new Maps, Sets, WeakMaps, and WeakSets with random operations. `shadow` has the same data
    // in plain arrays, and every round compares some collections with it.
    let seed = 12345;
    const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff; return (seed >>> 8) % n; };
    const out = [];
    let wrong = 0, checks = 0, garbage = 0;
    const junk = (n) => { for (let i = 0; i < n; i++) garbage += { i, s: "g" + i }.s.length; };
    const makeKey = () => { const k = rnd(6); return k === 0 ? rnd(40) : k === 1 ? "k" + rnd(40) : k === 2 ? { id: rnd(1000) } : k === 3 ? rnd(40) + 0.5 : k === 4 ? Symbol("y") : () => k; };
    const all = [];
    const make = () => {
      const kind = rnd(4);
      const c = [() => new Map(), () => new Set(), () => new WeakMap(), () => new WeakSet()][kind]();
      const e = { kind, c, keys: [], values: [] };
      all.push(e);
      if (all.length > 90) all.splice(rnd(60), 1);
      return e;
    };
    const weakKey = () => { const k = rnd(3); return k === 0 ? { w: rnd(9) } : k === 1 ? () => k : Symbol("w"); };
    const put = (e) => {
      const reuse = e.keys.length > 0 && rnd(3) === 0;
      const key = reuse ? e.keys[rnd(e.keys.length)] : e.kind >= 2 ? weakKey() : makeKey();
      const value = rnd(4) === 0 ? rnd(100) : { v: rnd(1000), n: [rnd(10)] };
      const at = e.keys.indexOf(key);
      if (e.kind === 0 || e.kind === 2) e.c.set(key, value); else e.c.add(key);
      if (at < 0) { e.keys.push(key); e.values.push(value); } else e.values[at] = value;
    };
    const drop = (e) => {
      if (e.keys.length === 0) return;
      const at = rnd(e.keys.length);
      if (!e.c.delete(e.keys[at])) wrong++;
      if (e.c.has(e.keys[at])) wrong++;
      e.keys.splice(at, 1); e.values.splice(at, 1);
    };
    const check = (e) => {
      checks++;
      for (let i = 0; i < e.keys.length; i++) {
        if (!e.c.has(e.keys[i])) wrong++;
        if ((e.kind === 0 || e.kind === 2) && e.c.get(e.keys[i]) !== e.values[i]) wrong++;
      }
      if (e.kind >= 2) { if (e.c.has({})) wrong++; return; }
      if (e.c.size !== e.keys.length) wrong++;
      let n = 0;
      for (const x of e.c) { const k = e.kind === 0 ? x[0] : x; if (e.keys.indexOf(k) < 0) wrong++; n++; }
      if (n !== e.keys.length) wrong++;
    };
    for (let round = 0; round < 3000; round++) {
      const e = rnd(5) === 0 || all.length === 0 ? make() : all[rnd(all.length)];
      const n = rnd(12);
      for (let i = 0; i < n; i++) put(e);
      if (rnd(3) === 0) drop(e);
      if (rnd(40) === 0 && e.kind < 2) { e.c.clear(); e.keys.length = 0; e.values.length = 0; }
      if (rnd(4) === 0) junk(rnd(60));
      check(all[rnd(all.length)]);
    }
    for (const e of all) check(e);
    out.push("random " + wrong + " wrong of " + checks);

    // Collections that are reachable only through other collections.
    const root = new Map(), weak = new WeakMap(), anchors = [];
    for (let i = 0; i < 300; i++) {
      const k = { i };
      if (i % 3 === 0) anchors.push(k);
      const inner = new Map([[k, new Set([k, { i }, "s" + i])]]);
      weak.set(k, new Map([["inner", inner], ["next", new WeakMap([[k, [i]]])]]));
      if (i % 50 === 0) root.set(i, new Map([["deep", new Map([["deeper", new Set([{ i }])]])]]));
      junk(10);
    }
    let sum = 0;
    for (const k of anchors) { const m = weak.get(k); sum += m.get("inner").get(k).size + m.get("next").get(k)[0]; }
    for (const [i, m] of root) for (const o of m.get("deep").get("deeper")) if (o.i === i) sum++;
    out.push("nested " + sum);

    // Many live Maps: more than the first size of the table cache of the interpreter.
    const many = [];
    for (let i = 0; i < 700; i++) many.push(new Map([[1, { i }], ["x", i]]));
    for (let r = 0; r < 4; r++) for (let i = 0; i < many.length; i++) { const m = many[i]; if ((i + r) % 7 === 0) m.set("x", { i }); if (i % 5 === r) many[i] = new Map([[1, { i }], ["x", i]]); if (i % 20 === 0) junk(5); }
    let good = 0;
    for (let i = 0; i < many.length; i++) { const x = many[i].get("x"); if (many[i].get(1).i === i && (x === i || x.i === i)) good++; }
    out.push("many " + good);

    // Keys and values that change during an iteration, with garbage collections between the steps.
    const live = new Map([[{}, 0]]);
    let steps = 0;
    for (const [k, v] of live) { steps++; if (v < 200) { live.set({ v }, v + 1); live.delete(k); live.set("last", { v }); live.delete("last"); } junk(3); }
    out.push("iteration " + steps + " " + live.size);
    const groups = Map.groupBy(Array.from({ length: 200 }, (_, i) => ({ i })), (o) => { junk(2); return o.i % 7; });
    out.push("groupBy " + [...groups].map(([k, l]) => k + ":" + l.length + ":" + l.reduce((a, o) => a + o.i, 0)).join());
    const a = new Set(Array.from({ length: 50 }, (_, i) => "s" + i)), b = new Set(Array.from({ length: 50 }, (_, i) => "s" + (i * 2)));
    out.push("sets " + [a.union(b).size, a.intersection(b).size, a.difference(b).size, a.symmetricDifference(b).size].join());
    return out.join("\n");
    })()
    """#

private let collectionGCExpected = #"""
    random 0 wrong of 3090
    nested 15156
    many 700
    iteration 201 1
    groupBy 0:29:2842,1:29:2871,2:29:2900,3:29:2929,4:28:2758,5:28:2786,6:28:2814
    sets 75,25,25,50
    """#

@Suite("Collections in Minor GCs")
struct CollectionGCTests {
    /// The number of live collections, and the number of tables in the list of the next minor GC.
    private func counts(_ vm: JSVM) -> (live: Int, listed: Int) {
        var listed = 0
        var next = vm.statePtr.pointee.collYoungHead
        while let t = next { listed += 1; next = t.pointee.nextYoung }
        return (vm.collectionCount, listed)
    }

    /// The ids that the next new collections use, in this order.
    private func freeIds(_ vm: JSVM) -> [UInt32] {
        var ids: [UInt32] = []
        var id = vm.statePtr.pointee.collFreeId
        while id != 0, ids.count <= Int(vm.statePtr.pointee.collNextId) {
            ids.append(id)
            #expect(vm.statePtr.pointee.collCache[Int(id)].id == 0 && vm.statePtr.pointee.collCache[Int(id)].table == nil)
            id = vm.statePtr.pointee.collCache[Int(id)].pad
        }
        return ids
    }

    /// The counters that the GC keeps must be equal to a new count over all tables, and no table
    /// outside the list may point into the nursery.
    private func checkTables(_ vm: JSVM, _ label: String) {
        var bytes = 0
        var live: [UInt32] = [0, 0, 0, 0]
        vm.forEachCollectionTable { t in
            let entry = vm.statePtr.pointee.collCache[Int(t.pointee.id)]
            #expect(entry.id == t.pointee.id && entry.table == t, "\(label)")
            live[Int(t.pointee.isSet)] += 1
            if t.pointee.isSet <= CH_COLL_KIND_SET { bytes += Int(t.pointee.countedCap) * Int(CH_COLL_BYTES_PER_ENTRY) }
            if t.pointee.inYoungList == 0 { #expect(!vm.heap.isInNursery(t.pointee.owner), "\(label)") }
            let from = t.pointee.youngFrom == 0 ? Int(t.pointee.count) : Int(t.pointee.youngFrom) - 1
            for i in 0..<min(from, Int(t.pointee.count)) {
                for raw in [t.pointee.entries[i].key, t.pointee.entries[i].value] where raw >= CH_FIRST_PTR_BITS {
                    #expect(!vm.heap.isInNursery(UInt32(truncatingIfNeeded: raw)), "\(label), entry \(i)")
                }
            }
        }
        #expect(bytes == vm.collectionTableLiveBytes, "\(label)")
        let counted = vm.statePtr.pointee.collLive
        #expect(live == [counted.0, counted.1, counted.2, counted.3], "\(label)")
        // Each id is in use or in the list of the free ids, and the list has each id one time.
        let ids = freeIds(vm)
        #expect(Set(ids).count == ids.count, "\(label)")
        #expect(ids.count + vm.collectionCount + 1 == Int(max(vm.statePtr.pointee.collNextId, 1)), "\(label)")
    }

    @Test("collections of all ages keep their contents (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(collectionGCScript, moduleName: "collection-gc.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            // The third number is the size of the marking slices: small slices give many minor GCs
            // in one marking cycle. 0 uses compacting major GCs only.
            for (nurseryBytes, gcStress, slice) in [(2 * 1024 * 1024, false, 65_536), (4096, false, 512), (16_384, false, 0), (32_768, true, 4096)] {
                let label = "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress), slice: \(slice)"
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: gcStress ? 4 * 1024 * 1024 : 256 * 1024, maxOldSemiSpaceBytes: 64 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                vm.heap.incrementalGCEnabled = slice != 0
                vm.heap.debugMarkSliceBudgetOverride = UInt32(slice)
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "collection-gc.js")
                    : try vm.loadModule(bytecode, sourceURL: "collection-gc.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), collectionGCExpected)
                #expect(difference == nil, "\(label)")
                checkTables(vm, label)
                try vm.collectMajorGC()
                checkTables(vm, label)
                #expect(counts(vm).live == 0, "\(label)")
                #expect(counts(vm).listed == 0, "\(label)")
            }
        }
    }

    @Test("a minor GC frees dead new collections, keeps the others, and empties its list")
    func minorGCUsesTheList() throws {
        let vm = JSVM(nurseryBytes: 1024 * 1024, oldSemiSpaceBytes: 16 * 1024 * 1024)
        _ = try vm.evaluate("var kept = []; for (var i = 0; i < 400; i++) { var m = new Map([[i, { i }]]); new WeakMap([[{}, 1]]); if (i % 2) kept.push(m, new Set([{ i }]), new WeakMap([[kept, { i }], [{}, 2]]), new WeakSet([m, {}])); }")
        try vm.collectMinorGC()
        #expect(counts(vm).live == 800)
        #expect(counts(vm).listed == 0)
        checkTables(vm, "first GC")
        // Every WeakMap and WeakSet had one dead key.
        vm.forEachCollectionTable { t in
            #expect(t.pointee.isSet < CH_COLL_KIND_WEAKMAP || t.pointee.liveCount == 1)
        }

        // Only stores of values that can be in the nursery put an old table in the list.
        _ = try vm.evaluate("kept[0].set(1, 5); kept[4].set('n', 1.5); kept[8].get(5); kept[12].delete(7);")
        #expect(counts(vm).listed <= 1) // the key 'n' can be a new string
        _ = try vm.evaluate("kept[16].set('o', { a: 1 }); kept[17].add({}); kept[18].set({}, 1); kept[19].add({});")
        #expect(counts(vm).listed >= 4)
        checkTables(vm, "after stores")
        try vm.collectMinorGC()
        #expect(counts(vm).listed == 0)
        checkTables(vm, "second GC")
        #expect(try vm.evaluate("kept[16].get('o').a + kept[17].size").asNumber == 3)

        // Old collections die in a major GC.
        _ = try vm.evaluate("kept.length = 40; m = null;")
        try vm.collectMinorGC()
        #expect(counts(vm).live == 800)
        try vm.collectMajorGC()
        #expect(counts(vm).live == 40)
        checkTables(vm, "major GC")
    }

    @Test("the directory uses the ids of dead collections again, and grows and shrinks with the live collections")
    func directory() throws {
        let vm = JSVM(nurseryBytes: 1024 * 1024, oldSemiSpaceBytes: 16 * 1024 * 1024)
        let use = "(function () { var s = 0; for (var i = 0; i < maps.length; i++) s += maps[i].get('i'); return s; })()"
        // Short lives: the ids and the tables of the first round serve all later rounds.
        _ = try vm.evaluate("var maps = []; for (var i = 0; i < 20; i++) maps.push(new Map([['i', i]]));")
        #expect(vm.statePtr.pointee.collCacheMask == CH_COLL_CACHE_SIZE - 1)
        for round in 0..<20 {
            _ = try vm.evaluate("(function () { for (var i = 0; i < 100; i++) { var m = new Map(), s = new Set(); m.set(i, s); s.add(m); } })()")
            try vm.collectMinorGC()
            checkTables(vm, "round \(round)")
            #expect(vm.collectionCount == 20)
            #expect(vm.statePtr.pointee.collNextId <= 221)
            #expect(vm.statePtr.pointee.collPoolCount >= 200)
        }
        #expect(try vm.evaluate(use).asNumber == 190)

        _ = try vm.evaluate("for (var i = 20; i < 3000; i++) maps.push(new Map([['i', i]]));")
        try vm.collectMinorGC()
        checkTables(vm, "many")
        #expect(vm.statePtr.pointee.collCacheMask == 4095)
        #expect(try vm.evaluate(use).asNumber == 4_498_500)

        // A major GC gives the memory back. The lowest free id is the next one.
        _ = try vm.evaluate("maps = maps.filter(function (m) { return m.get('i') < 100 && m.get('i') % 2 === 1; });")
        try vm.collectMajorGC()
        checkTables(vm, "few")
        #expect(vm.collectionCount == 50)
        #expect(vm.statePtr.pointee.collPoolCount == 0)
        #expect(vm.statePtr.pointee.collCacheMask < 1024)
        #expect(freeIds(vm) == freeIds(vm).sorted())
        #expect(try vm.evaluate(use).asNumber == 2500)
    }

    @Test("a table of the pool is empty for the next collection, also after a collection of a different kind")
    func tablePool() throws {
        for gcStress in [false, true] {
            let vm = JSVM(nurseryBytes: 1024 * 1024, oldSemiSpaceBytes: 16 * 1024 * 1024)
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate(#"""
                var key = {}, bad = 0;
                function use(n) {
                    for (var i = 0; i < 50; i++) {
                        var all = [new Map(), new Set(), new WeakMap(), new WeakSet()];
                        for (var c of all) if (c.has(key) || c.has("k")) bad++;
                        if (all[0].size || all[1].size || [...all[0], ...all[1]].length || all[0].get(key) !== undefined || all[2].get(key) !== undefined) bad++;
                        all[0].set(key, i); all[1].add(key); all[2].set(key, i); all[3].add(key);
                        for (var j = 0; j < n; j++) { all[0].set("k" + j, j); all[1].add("k" + j); }
                        all[0].delete("k0"); all[1].delete("k0");
                        if (all[0].size !== Math.max(n, 1) || all[1].size !== Math.max(n, 1) || all[2].get(key) !== i) bad++;
                    }
                }
                """#)
            for n in [0, 3, 20, 1, 0, 9, 2] {
                _ = try vm.evaluate("use(\(n))")
                try vm.collectMinorGC()
                checkTables(vm, "\(n) keys, GC stress: \(gcStress)")
            }
            #expect(try vm.evaluate("bad").asNumber == 0)
        }
    }

    @Test("rollback and fork give each VM its own tables, and later GCs keep the contents")
    func checkpoints() throws {
        for gcStress in [false, true] {
            let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate(#"""
                var o = { id: 1 }, m = new Map([[o, { v: 1 }], ["s", o]]), s = new Set([o]), w = new WeakMap([[o, { v: 2 }]]), ws = new WeakSet([o]);
                function text() { return [m.get(o).v, m.get("s") === o, m.size, s.has(o), s.size, w.get(o).v, ws.has(o)].join(); }
                function change(n) { for (var i = 0; i < n; i++) { m.set(o, { v: i }); m.set({ i }, { i }); s.add({ i }); w.set(o, { v: i }); w.set({}, { i }); new Map([[{}, {}]]); } }
                """#)
            let checkpoint = try vm.checkpoint()
            for _ in 0..<3 {
                _ = try vm.evaluate("change(300)")
                #expect(vm.readString(try vm.evaluate("text()")) == "299,true,302,true,301,299,true")
                checkTables(vm, "before rollback")
                try vm.rollback(to: checkpoint)
                checkTables(vm, "after rollback")
                #expect(vm.readString(try vm.evaluate("text()")) == "1,true,2,true,1,2,true")
                let fork = try checkpoint.fork()
                fork.heap.gcStress = gcStress
                _ = try fork.evaluate("change(200)")
                try fork.collectMinorGC()
                checkTables(fork, "fork")
                #expect(fork.readString(try fork.evaluate("text()")) == "199,true,202,true,201,199,true")
                #expect(vm.readString(try vm.evaluate("text()")) == "1,true,2,true,1,2,true")
            }
        }
    }
    @Test("a rollback, a fork, and a snapshot with free ids")
    func freeIdsInCheckpoints() throws {
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 4 * 1024 * 1024)
        _ = try vm.evaluate(#"""
            var all = [];
            for (var i = 0; i < 300; i++) { new Set([i]); all.push(i % 3 ? new Map([["i", i]]) : new Set(["i", i])); }
            all = all.filter(function (c, i) { return i % 5 === 0; });
            var ref = new WeakRef(all[0]);
            function text() { return all.map(function (c, i) { return c instanceof Map ? c.get("i") : [...c][1]; }).join() + "|" + (ref.deref() === all[0]); }
            function more(n) { for (var i = 0; i < n; i++) all.push(new Map([["i", -i]])); }
            """#)
        try vm.collectMajorGC()
        let expected = vm.readString(try vm.evaluate("text()"))
        #expect(expected == (0..<60).map { String($0 * 5) }.joined(separator: ",") + "|true")
        let checkpoint = try vm.checkpoint()
        let snapshot = try vm.serializeSnapshot()
        _ = try vm.evaluate("more(200)")
        checkTables(vm, "after the checkpoint")
        try vm.rollback(to: checkpoint)
        for (label, other) in [("rollback", vm), ("fork", try checkpoint.fork()), ("snapshot", try JSVM(snapshotData: snapshot))] {
            checkTables(other, label)
            #expect(other.collectionCount == 60, "\(label)")
            #expect(other.readString(try other.evaluate("text()")) == expected, "\(label)")
            _ = try other.evaluate("more(400)")
            checkTables(other, label)
            #expect(try other.evaluate("all.length + all[459].get('i') + new Set(all).size").asNumber == 521, "\(label)")
            try other.collectMajorGC()
            checkTables(other, label)
        }
    }
}
