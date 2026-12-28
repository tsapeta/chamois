import CChamoisABI
import Chamois
import ChamoisCore
@testable import ChamoisVM
import Foundation
import Testing

// A deleted entry stays in the table of a Map or Set until the table removes all dead entries at once
// (`LLP 0002#deleted-entries-of-maps-and-sets`). The live entries move then, so an open iterator keeps an
// order number. The script compares Maps and Sets with a model that never moves an entry. The expected
// string comes from Node.js.
private let collectionCompactionScript = #"""
    (function () {
    // Random operations on Maps and Sets with many open iterators, compared with a model that never
    // removes an entry: a deleted entry stays in its arrays, and an iterator is a position in them.
    let seed = 1;
    const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff; return (seed >>> 8) % n; };
    const out = [];
    const same = (a, b) => a === b || (a !== a && b !== b);
    class Model {
      constructor(n) { this.key = []; this.value = []; this.live = []; this.at = new Array(n).fill(-1); this.size = 0; }
      set(k, key, value) {
        if (this.at[k] >= 0) { this.value[this.at[k]] = value; return; }
        this.at[k] = this.key.length; this.key.push(key); this.value.push(value); this.live.push(true); this.size++;
      }
      delete(k) { const i = this.at[k]; if (i < 0) return false; this.live[i] = false; this.at[k] = -1; this.size--; return true; }
      clear() { this.live.fill(false); this.at.fill(-1); this.size = 0; }
      next(it) {
        if (it.at < 0) return -1;
        while (it.at < this.live.length && !this.live[it.at]) it.at++;
        if (it.at === this.live.length) { it.at = -1; return -1; }
        return it.at++;
      }
    }
    const makeKeys = (type, n) => Array.from({ length: n }, (_, i) => {
      const t = type === "mixed" ? i % 7 : type;
      switch (t) {
        case "number": case 0: return i * 3 - 5;
        case "string": case 1: return "key" + i;
        case "object": case 2: return { i };
        case 3: return i + 0.25;
        case 4: return i === 4 ? NaN : i === 11 ? undefined : i === 18 ? null : i === 25 ? true : () => i;
        case 5: return BigInt(i) * 12345678901234567890n;
        default: return i === 6 ? -0 : Symbol("s" + i);
      }
    });
    let checks = 0, steps = 0;
    const run = (type, n, count, isMap) => {
      const keys = makeKeys(type, n), real = isMap ? new Map() : new Set(), model = new Model(n), its = [];
      const fail = (what) => { throw new Error([what, type, n, isMap, checks, steps].join(" ")); };
      const check = (ok, what) => { checks++; if (!ok) fail(what); };
      const norm = (k) => Object.is(k, -0) ? 0 : k;
      const equal = (got, i, kind) => {
        const k = norm(model.key[i]), v = isMap ? model.value[i] : k;
        return kind === 0 ? same(got, k) : kind === 1 ? same(got, v) : got.length === 2 && same(got[0], k) && same(got[1], v);
      };
      const all = () => {
        const kind = rnd(3), got = [...(kind === 0 ? real.keys() : kind === 1 ? real.values() : real.entries())], it = { at: 0 };
        check(got.length === model.size && real.size === model.size, "size");
        for (const g of got) check(equal(g, model.next(it), kind), "spread");
        check(model.next(it) === -1, "spread end");
      };
      let serial = 0, grow = true, depth = 0;
      const change = () => {
        const k = rnd(n), what = rnd(100);
        if (what < (grow ? 60 : 20)) {
          serial++;
          if (isMap) real.set(keys[k], serial % 3 ? serial : { serial }.serial); else real.add(keys[k]);
          model.set(k, keys[k], serial);
        } else if (what < 97) {
          check(real.delete(keys[k]) === model.delete(k), "delete");
        } else if (what === 97 && rnd(4) === 0) {
          real.clear(); model.clear();
        } else {
          check(real.has(keys[k]) === model.at[k] >= 0, "has");
          if (isMap) check(real.get(keys[k]) === (model.at[k] >= 0 ? model.value[model.at[k]] : undefined), "get");
        }
      };
      const step = (j) => {
        const it = its[j], r = it.real.next(), i = model.next(it);
        steps++;
        check(r.done === (i < 0) && (i < 0 ? r.value === undefined : equal(r.value, i, it.kind)), "next");
        if (r.done && rnd(3)) its.splice(j, 1);
      };
      for (let o = 0; o < count; o++) {
        if (o % 211 === 0) grow = rnd(3) !== 0;
        const what = rnd(60);
        if (what < 40) change();
        else if (what < 55) { if (its.length) step(rnd(its.length)); }
        else if (what === 55) {
          const kind = rnd(3);
          its.push({ kind, at: 0, real: kind === 0 ? real.keys() : kind === 1 ? real.values() : real.entries() });
          if (its.length > 7) its.splice(rnd(7), 1);
        } else if (what === 56 && rnd(8) === 0) {
          const it = { at: 0 }, stop = rnd(n + 5);
          let c = 0;
          real.forEach((v, k) => { const i = model.next(it); check(equal(v, i, 1) && equal(k, i, 0), "forEach"); if (c++ < stop) change(); if (c === 3 && rnd(2)) real.forEach(() => { if (depth++ < 20) change(); }), depth = 0; });
          // The nested loop has its own position, so only the end of the outer loop is compared.
          check(model.next(it) === -1, "forEach end");
        } else if (what === 57 && rnd(4) === 0) {
          const it = { at: 0 }, stop = rnd(n);
          let c = 0;
          for (const e of real) { check(equal(e, model.next(it), isMap ? 2 : 1), "for of"); change(); if (c++ > stop) break; }
        } else if (what === 58 && its.length && rnd(3) === 0) {
          // The rest of an iterator that is in the middle.
          const it = its.splice(rnd(its.length), 1)[0], rest = [...it.real];
          for (const g of rest) check(equal(g, model.next(it), it.kind), "rest");
          check(model.next(it) === -1, "rest end");
        } else if (what === 59 && rnd(6) === 0) all();
      }
      all();
      while (its.length) step(0);
    };
    const scale = globalThis.scale || 1;
    for (const type of ["number", "string", "object", "mixed"]) {
      for (const [n, count] of [[3, 600], [12, 1200], [60, 1500], [400, 3000]]) {
        for (const isMap of [true, false]) { seed = n * 7 + count + (isMap ? 1 : 0) + (globalThis.moreSeed || 0); run(type, n, Math.ceil(count / scale), isMap); }
      }
    }
    out.push("random " + checks + " " + steps);

    // An LRU cache and a queue: a delete and a new entry for each operation.
    const lru = new Map(), order = [];
    let hits = 0;
    for (let i = 0; i < 6000 / scale; i++) {
      const k = "p" + rnd(80);
      if (lru.has(k)) { const v = lru.get(k); lru.delete(k); lru.set(k, v + 1); hits++; }
      else { if (lru.size >= 50) { const oldest = lru.keys().next().value; lru.delete(oldest); } lru.set(k, 0); }
    }
    out.push("lru " + hits + " " + lru.size + " " + [...lru].slice(0, 3).join(";") + " " + [...lru.keys()].slice(-2));
    const queue = new Set([0]);
    let sum = 0, turns = 0;
    while (queue.size && turns < 3000 / scale) { const [x] = queue; queue.delete(x); sum += x; turns++; if (turns < 2000 / scale) { queue.add(turns); if (turns % 3 === 0) queue.add(-turns); } }
    out.push("queue " + sum + " " + turns + " " + queue.size);

    // An iterator that waits while the entries move, and that sees new entries after a clear.
    const m = new Map(Array.from({ length: 100 }, (_, i) => [i, "v" + i])), a = m.entries(), b = m.keys(), c = m.values();
    for (let i = 0; i < 40; i++) b.next();
    c.next();
    for (let i = 0; i < 95; i++) if (i !== 50) m.delete(i);
    out.push("moved " + a.next().value + " " + b.next().value + " " + c.next().value + " " + b.next().value);
    for (let i = 0; i < 95; i++) m.set(i, "w" + i);
    for (let i = 95; i < 100; i++) m.delete(i);
    out.push("again " + a.next().value + " " + b.next().value + " " + c.next().value + " " + [...b].length + " " + m.size);
    m.clear();
    out.push("clear " + a.next().done + " " + m.size);
    const s = new Set([1, 2, 3]), si = s.values(), sj = s.values();
    si.next(); s.clear(); s.add(7); s.add(8);
    out.push("new " + [...si] + " " + JSON.stringify(si.next()) + " " + sj.next().value + " " + [...sj]);
    const t = new Set([1, 2, 3]), ti = t.values();
    [...ti]; t.add(4);
    out.push("done " + ti.next().done + " " + [...t]);

    // Changes of the receiver in methods of Set.
    const like = (size, has, list) => ({ size, has, keys: () => list[Symbol.iterator]() });
    const numbers = () => new Set(Array.from({ length: 60 }, (_, i) => i));
    let r = numbers();
    out.push("intersection " + [...r.intersection(like(100, (x) => { r.delete(x); r.delete(x + 1); if (x % 9 === 0) r.add(x + 100); return x % 2 === 0; }, []))]);
    r = numbers();
    out.push("difference " + [...r.difference(like(100, (x) => { if (x < 50) { r.delete(x); r.delete(59 - x); } return x % 3 === 0; }, []))].length + " " + r.size);
    r = numbers();
    out.push("subset " + r.isSubsetOf(like(100, (x) => { r.clear(); r.add(x + 1); return x < 30; }, [])) + " " + [...r]);
    r = numbers();
    let seen = 0;
    out.push("disjoint " + r.isDisjointFrom(like(100, (x) => { seen++; for (let i = 0; i < 8; i++) r.delete(x + i); r.add(x + 60); return x > 300; }, [])) + " " + seen + " " + [...r]);

    // Subclasses, copies, and grouped Maps of tables with deleted entries.
    class Bag extends Map { set(k, v) { return super.set(k, v + 1); } }
    const bag = new Bag();
    for (let i = 0; i < 200; i++) { bag.set(i, i); if (i > 4) bag.delete(i - 5); }
    out.push("copy " + [...new Map(bag)] + " " + [...new Bag(bag).values()] + " " + [...new Set(bag.keys())] + " " + Array.from(bag, ([k, v]) => k * v));
    const w = new WeakMap(), ks = Array.from({ length: 300 }, (_, i) => ({ i }));
    let ws = 0;
    for (let j = 0; j < 4; j++) { for (const k of ks) w.set(k, k.i + j); for (const k of ks) if (k.i % 50) w.delete(k); for (const k of ks) ws += w.get(k) || 0; }
    out.push("weak " + ws);
    return out.join("\n");
    })()
    """#

private let collectionCompactionExpected = #"""
    random 80428 21116
    lru 3758 50 p20,2;p30,1;p21,1 p31,p64
    queue 1332667 2666 0
    moved 50,v50 50 v50 95
    again 0,w0 0 w0 93 95
    clear true 0
    new 7,8 {"done":true} 7 8
    done true 1,2,3,4
    intersection 0,2,4,6,8,10,12,14,16,18,20,22,24,26,28,30,32,34,36,38,40,42,44,46,48,50,52,54,56,58,100,118,136,154
    difference 40 0
    subset false 31
    disjoint false 37 316,324,332,340,348,356,368
    copy 195,196,196,197,197,198,198,199,199,200 197,198,199,200,201 195,196,197,198,199 38220,38612,39006,39402,39800
    weak 3036
    """#

@Suite("Deleted Entries of Maps and Sets")
struct CollectionCompactionTests {
    /// The fields of each table must agree with its entries.
    private func checkTables(_ vm: JSVM, _ label: String) {
        vm.forEachCollectionTable { t in
            let count = Int(t.pointee.count)
            var live = 0, first = count, order: UInt64 = 0
            for i in 0..<count {
                let next = ch_coll_order(t, UInt32(i))
                #expect(i == 0 || next > order, "\(label)")
                order = next
                guard t.pointee.entries[i].alive != 0 else { continue }
                live += 1
                first = min(first, i)
                #expect(Int(ch_coll_seek(t, order)) == i, "\(label)")
            }
            #expect(live == Int(t.pointee.liveCount), "\(label)")
            #expect(Int(t.pointee.firstLive) <= first, "\(label)")
            #expect(Int(t.pointee.orders?.pointee.packed ?? 0) <= count, "\(label)")
            #expect(count == 0 || ch_coll_order(t, UInt32(count)) > order, "\(label)")
            var used = 0, indexed = 0
            for i in 0..<Int(t.pointee.slotCount) where t.pointee.slots[i] != CH_COLL_EMPTY_SLOT {
                used += 1
                let slot = t.pointee.slots[i]
                if slot != CH_COLL_DELETED_SLOT {
                    indexed += 1
                    #expect(slot <= t.pointee.count && t.pointee.entries[Int(slot) - 1].alive != 0, "\(label)")
                }
            }
            #expect(used == Int(t.pointee.used), "\(label)")
            #expect(indexed == live || t.pointee.isSet >= CH_COLL_KIND_WEAKMAP, "\(label)")
        }
    }

    /// The capacity of the table of the collection that `expression` gives.
    private func capacity(_ vm: JSVM, _ expression: String) throws -> Int {
        let id = try #require(vm.collectionIdOf(try vm.evaluate(expression)))
        return Int(vm.statePtr.pointee.collCache[Int(id)].table.pointee.cap)
    }

    @Test("random operations with open iterators (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(collectionCompactionScript, moduleName: "collection-compaction.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (16_384, false), (32_768, true)] {
                let label = "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)"
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: gcStress ? 4 * 1024 * 1024 : 256 * 1024, maxOldSemiSpaceBytes: 64 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "collection-compaction.js")
                    : try vm.loadModule(bytecode, sourceURL: "collection-compaction.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), collectionCompactionExpected)
                #expect(difference == nil, "\(label)")
                checkTables(vm, label)
            }
        }
    }

    @Test("a table with entries that come and go stays small")
    func tableSizes() throws {
        for gcStress in [false, true] {
            let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate("var n = \(gcStress ? 2_000 : 50_000);")
            _ = try vm.evaluate(#"""
                var lru = new Map(), queue = new Set([0]), objects = new Set(), big = new Map(), weak = new WeakMap(), keys = [];
                for (var i = 0; i < 100; i++) lru.set("k" + i, i);
                for (var i = 0; i < n; i++) {
                  var k = lru.keys().next().value; // an iterator that stays open
                  lru.delete(k); lru.set(k, i);
                  var o = { i }; objects.add(o); keys.push(o);
                  if (keys.length > 20) objects.delete(keys.shift());
                  queue.add(i + 1); queue.delete(i);
                }
                for (var i = 0; i < 5000; i++) big.set(i, i);
                var last = big.entries();
                for (var i = 0; i < 4000; i++) last.next();
                for (var i = 0; i < 4999; i++) big.delete(i);
                """#)
            checkTables(vm, "churn")
            #expect(try capacity(vm, "lru") <= 512)
            #expect(try capacity(vm, "objects") <= 128)
            #expect(try capacity(vm, "queue") <= 32)
            #expect(try capacity(vm, "big") <= 256)
            #expect(try vm.evaluate("lru.size * 1000 + objects.size + queue.size + big.size").asNumber == 100_022)
            #expect(vm.readString(try vm.evaluate("String(last.next().value) + last.next().done + big.set(1, 2).size + [...big.keys()]")) == "4999,4999true24999,1")
            _ = try vm.evaluate("for (var i = 0; i < 5000; i++) big.set(i, i); big.clear(); big.set(5, 6);")
            #expect(try capacity(vm, "big") <= 8)
        }
    }

    @Test("iterators of moved entries in a rollback, a fork, and a snapshot")
    func checkpoints() throws {
        for gcStress in [false, true] {
            let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate(#"""
                var m = new Map(), s = new Set();
                for (var i = 0; i < 300; i++) { m.set({ i }, i); s.add("e" + i); }
                var its = [m.values(), m.values(), s.values(), s.values(), m.entries()];
                for (var i = 0; i < 100; i++) { its[0].next(); its[2].next(); }
                m.forEach(function (v, k) { if (v % 25) m.delete(k); });
                for (var i = 0; i < 300; i++) if (i % 30) s.delete("e" + i);
                m.set("new", 1000); s.add("new");
                function rest() { return its.map(function (it) { return [...it].map(function (v) { return Array.isArray(v) ? v[1] : v; }); }).join("|") + "|" + m.size + "|" + s.has("e270") + m.get("new"); }
                function change() { m.clear(); s.delete("e120"); for (var i = 0; i < 500; i++) { s.add(i); s.delete(i - 3); m.set(i, i); m.delete(i - 1); } }
                """#)
            checkTables(vm, "before the checkpoint")
            #expect(vm.statePtr.pointee.collLive.0 == 1)
            let expected = "100,125,150,175,200,225,250,275,1000|0,25,50,75,100,125,150,175,200,225,250,275,1000|"
                + "e120,e150,e180,e210,e240,e270,new|e0,e30,e60,e90,e120,e150,e180,e210,e240,e270,new|"
                + "0,25,50,75,100,125,150,175,200,225,250,275,1000|13|true1000"
            let changed = "499|499|e150,e180,e210,e240,e270,new,497,498,499|e0,e30,e60,e90,e150,e180,e210,e240,e270,new,497,498,499|499|1|trueundefined"
            let checkpoint = try vm.checkpoint()
            let snapshot = try vm.serializeSnapshot()
            for round in 0..<3 {
                _ = try vm.evaluate(round == 1 ? "rest()" : "change()")
                if round == 2 { #expect(vm.readString(try vm.evaluate("rest()")) == changed) }
                checkTables(vm, "round \(round)")
                try vm.rollback(to: checkpoint)
                for (label, other) in [("fork", try checkpoint.fork()), ("snapshot", try JSVM(snapshotData: snapshot))] {
                    other.heap.gcStress = gcStress
                    checkTables(other, label)
                    if round == 1 { _ = try other.evaluate("change()") }
                    #expect(other.readString(try other.evaluate("rest()")) == (round == 1 ? changed : expected), "\(label)")
                    checkTables(other, label)
                }
            }
            #expect(vm.readString(try vm.evaluate("rest()")) == expected)
        }
    }

    @Test("snapshot data with a damaged table gives an error")
    func damagedSnapshots() throws {
        let vm = JSVM()
        _ = try vm.evaluate("var m = new Map(); for (var i = 0; i < 40; i++) m.set(i, i); var it = m.keys(); for (var i = 0; i < 36; i++) m.delete(i);")
        let id = try #require(vm.collectionIdOf(try vm.evaluate("m")))
        let t = try #require(vm.statePtr.pointee.collCache[Int(id)].table)
        let slots = t.pointee.slots!, block = try #require(t.pointee.orders), orders = try #require(JSCollTables.orderNumbers(t))
        #expect(block.pointee.packed == 4)
        let slot = try #require((0..<Int(t.pointee.slotCount)).first { slots[$0] == 1 })
        func expectError(_ change: () -> Void, _ undo: () -> Void) throws {
            change()
            let data = try vm.serializeSnapshot()
            undo()
            #expect(throws: SnapshotError.self) { try JSVM(snapshotData: data) }
        }
        try expectError({ slots[slot] = 41 }, { slots[slot] = 1 })
        try expectError({ orders[1] = orders[0] }, { orders[1] = 37 })
        try expectError({ orders[3] = block.pointee.tail }, { orders[3] = 39 })
        let restored = try JSVM(snapshotData: try vm.serializeSnapshot())
        #expect(restored.readString(try restored.evaluate("[...it] + ''")) == "36,37,38,39")
    }
}
