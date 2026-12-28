import CChamoisABI
import Chamois
import Foundation
import Testing

// The table of a Map or Set is C heap memory that the GC does not count, and the GC frees the
// table of a dead Map or Set only when it runs (`LLP 0002#collection-table-memory`). These tests
// make many Maps and Sets in a loop that fills the nursery slowly. The expected strings are the
// output of Node.js for the same script.

/// Each round makes a Map with 664 entries and a Set with 600 entries (1,024 entries of capacity
/// each, so 65,536 counted bytes for the two). Each 16th round keeps its Map and Set. The script
/// has 320 rounds, so the tables get about 20 MiB, and the 20 Maps and Sets that stay hold about
/// 1.3 MiB. The keys are numbers, strings, and objects: a GC moves the objects, so the kept Maps
/// need current address hashes at the end.
private let manyCollectionsScript = #"""
    (function () {
      var keys = [];
      for (var i = 0; i < 64; i++) keys.push(i % 2 ? { id: i } : "s" + i);
      var kept = [];
      var sum = 0;
      for (var n = 0; n < 320; n++) {
        var m = new Map();
        for (var i = 0; i < 600; i++) m.set(i, n + i);
        for (var k = 0; k < keys.length; k++) m.set(keys[k], n * 100 + k);
        var s = new Set();
        for (var i = 0; i < 600; i++) s.add(i * 2 + (n & 1));
        sum += m.get(keys[n % 64]) + m.get(n % 600) + m.size + s.size + (s.has(n) ? 1 : 0);
        if (n % 16 === 0) kept.push([n, m, s]);
      }
      var ok = 0;
      for (var j = 0; j < kept.length; j++) {
        var n = kept[j][0], m = kept[j][1], s = kept[j][2];
        for (var k = 0; k < keys.length; k++) if (m.get(keys[k]) === n * 100 + k) ok++;
        for (var i = 0; i < 600; i++) if (m.get(i) === n + i && s.has(i * 2 + (n & 1)) && !s.has(i * 2 + 1 - (n & 1))) ok++;
        if (m.size === 664 && s.size === 600) ok++;
      }
      return sum + "|" + kept.length + "|" + ok;
    })();
    """#

private let manyCollectionsExpected = "5620960|20|13300"

@Suite("Map and Set Table Memory Starts GCs")
struct CollectionTableMemoryTests {
    @Test("A loop that makes many Maps and Sets starts minor GCs (interpreter, AOT with UBSan, GC stress)")
    func manyShortLivedCollectionsStartMinorGCs() throws {
        let bytecode = try JSCompiler.compile(manyCollectionsScript, moduleName: "collections.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }

        for useAOT in [false, true] {
            // The script puts less than 256 KiB in the nursery, so each minor GC of this run comes
            // from the table memory: about 20 MiB of tables against a nursery of 1 MiB.
            let vm = JSVM(nurseryBytes: 1024 * 1024, oldSemiSpaceBytes: 16 * 1024 * 1024)
            let loaded = try vm.loadModule(bytecode, sourceURL: "collections.js")
            if useAOT { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let gcsBefore = vm.heap.minorGCs
            let difference = textDifference(vm.readString(try vm.run(loaded)), manyCollectionsExpected)
            #expect(difference == nil)
            let gcs = vm.heap.minorGCs - gcsBefore
            #expect(gcs >= 10, "minor GCs: \(gcs), AOT: \(useAOT)")
            #expect(gcs <= 40, "minor GCs: \(gcs), AOT: \(useAOT)")
            // The kept tables (about 1.3 MiB) stay below the old generation size (16 MiB).
            #expect(vm.heap.majorGCs == 0)

            let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 4 * 1024 * 1024)
            stressVm.heap.gcStress = true
            let stressLoaded = try stressVm.loadModule(bytecode, sourceURL: "collections.js")
            if useAOT { try stressVm.registerAOTModule(aotLib.modulePointer, for: stressLoaded) }
            #expect(stressVm.readString(try stressVm.run(stressLoaded)) == manyCollectionsExpected)
        }
    }

    @Test("Tables that stay above the old generation size start major GCs, and the limit follows the live tables")
    func liveTablesAboveTheLimitStartMajorGCs() throws {
        let bytecode = try JSCompiler.compile(manyCollectionsScript, moduleName: "collections.js")
        // The old generation starts at 512 KiB, and the kept tables pass that size (about 1.3 MiB
        // at the end). Each minor GC also moves the Map and Set of the current round to the old
        // generation, where only a major GC frees their tables. After a major GC the limit is two
        // times the live tables, so the run has some major GCs, but far fewer than minor GCs.
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 512 * 1024, maxOldSemiSpaceBytes: 64 * 1024 * 1024)
        let loaded = try vm.loadModule(bytecode, sourceURL: "collections.js")
        let majorBefore = vm.heap.majorGCs
        let minorBefore = vm.heap.minorGCs
        let difference = textDifference(vm.readString(try vm.run(loaded)), manyCollectionsExpected)
        #expect(difference == nil)
        let majors = vm.heap.majorGCs - majorBefore
        let minors = vm.heap.minorGCs - minorBefore
        #expect(majors >= 2, "major GCs: \(majors), minor GCs: \(minors)")
        #expect(majors * 4 <= minors, "major GCs: \(majors), minor GCs: \(minors)")
    }
}
