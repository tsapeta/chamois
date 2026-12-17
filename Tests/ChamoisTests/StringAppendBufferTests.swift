import CChamoisABI
import Chamois
import Testing

// A long result of `s + x` is a view of an append buffer in the host string arena
// (LLP 0002#string-append-buffers): the next `s += x` copies only the bytes of `x`.
// The views are nursery cells, and each GC copies the live views inline and clears the arena.
// These tests run one script with nurseries of many sizes, with `gcStress`, with the JIT, and
// as AOT code, so that a GC runs between the steps of a chain at many different points.
// `appendBufferMinBytes` is small in some runs: then short strings use append buffers too.
// The expected strings come from Node.js.

private let appendChecksScript = #"""
    function appendChecks() {
        const out = [];
        function hash(s) {
            let h = 0;
            for (let i = 0; i < s.length; i++) { h = (h * 31 + s.charCodeAt(i)) | 0; }
            return h;
        }

        // One chain: each step is the tail view of the buffer.
        let chain = "";
        for (let i = 0; i < 6000; i++) { chain += "," + i; }
        out.push("chain: " + chain.length + " " + hash(chain) + " " + chain.slice(0, 8) + " " + chain.slice(-10));

        // The older, shorter views stay correct while the chain grows.
        let grow = "x".repeat(1500);
        const kept = [];
        for (let i = 0; i < 40; i++) { kept.push(grow); grow += "ab" + i; }
        out.push("kept: " + kept[0].length + " " + kept[39].length + " " + hash(kept[20]) + " " + hash(kept[39]) + " " + hash(grow));

        // Two chains that grow in turn, one with characters that are not ASCII.
        let p = "p".repeat(1200), q = "q".repeat(1200);
        for (let i = 0; i < 1500; i++) { p += i; q += "é中" + i; }
        out.push("two chains: " + p.length + " " + q.length + " " + hash(p) + " " + hash(q));

        // Two results from one view: only the first can use the buffer.
        const base = "b".repeat(2500);
        const b1 = base + "one", b2 = base + "two", b3 = b1 + "!", b4 = b1 + "?", b5 = b3 + b4;
        out.push("branch: " + b1.slice(-5) + " " + b2.slice(-5) + " " + b3.slice(-5) + " " + b4.slice(-5) + " " + b5.length + " " + hash(b5));

        // A surrogate pair that the two operands make together.
        const hi = "z".repeat(1800) + "\uD83D";
        const pair = hi + "\uDE00", pair2 = hi + "\uDE01";
        let hiChain = "y".repeat(1800);
        hiChain += "\uD83D";
        const hiKept = hiChain;
        hiChain += "\uDE02";
        hiChain += "\uD83D";
        hiChain += "x";
        out.push("surrogates: " + pair.length + " " + pair.codePointAt(1800).toString(16) + " " + pair2.codePointAt(1800).toString(16)
            + " " + hi.charCodeAt(1800).toString(16) + " " + encodeURIComponent(pair.slice(1800))
            + " " + hiChain.length + " " + hiChain.codePointAt(1800).toString(16) + " " + hiChain.charCodeAt(1802).toString(16)
            + " " + hiKept.length + " " + hiKept.charCodeAt(1800).toString(16) + " " + (pair === hi + "\uDE00") + " " + (pair === pair2));

        // The right operand is a view of the same buffer.
        let dbl = "d".repeat(1100) + "X";
        dbl += dbl;
        dbl += dbl;
        out.push("self: " + dbl.length + " " + dbl.indexOf("X") + " " + dbl.lastIndexOf("X") + " " + hash(dbl));

        // Numbers on the right.
        let num = "n".repeat(1100);
        for (let i = -5; i < 900; i++) { num += i; }
        num += 1.5; num += -0; num += 1e21; num += 0.1 + 0.2; num += NaN; num += 4294967296; num += -9007199254740991;
        out.push("numbers: " + num.length + " " + hash(num) + " " + num.slice(-44));

        // Other values on the right, and a view on the right.
        let mixed = "m".repeat(1100);
        mixed += null; mixed += undefined; mixed += true; mixed += [1, 2]; mixed += { toString() { return "<obj>"; } }; mixed += 10n;
        const left = "L" + mixed, both = mixed + mixed.slice(0, 3);
        out.push("mixed: " + mixed.slice(1100) + " " + left.length + " " + both.slice(-6));

        // Views as property keys, in comparisons, and in builtins.
        const k1 = "k".repeat(1500) + "1", k2 = "k".repeat(1500) + "1";
        const obj = {};
        obj[k1] = 7;
        const map = new Map([[k1, "m"]]);
        out.push("uses: " + obj[k2] + " " + (k1 === k2) + " " + (k1 < k2 + "a") + " " + JSON.stringify(k1).length + " " + k1.split("1").length
            + " " + new Set([k1, k2]).size + " " + map.get(k2) + " " + k1.toUpperCase().slice(-3) + " " + k1.indexOf("1") + " " + (k1 + "").at(-1)
            + " " + JSON.parse(JSON.stringify({ v: k1 })).v.length + " " + /k1$/.test(k1) + " " + k1.replace(/k+/, "K") + " " + Object.keys(obj)[0].length);

        // Views in objects and arrays stay correct after many allocations, and grow again later.
        const holder = { s: "h".repeat(1300), list: [] };
        for (let round = 0; round < 30; round++) {
            holder.s += "#" + round;
            holder.list.push(holder.s);
            const junk = [];
            for (let j = 0; j < 200; j++) { junk.push({ j, t: "junk" + j }); }
        }
        out.push("held: " + holder.s.length + " " + hash(holder.s) + " " + holder.list.map((v) => v.length % 100).join("") + " " + hash(holder.list[15]));

        // `concat` and template literals use the same path.
        let viaConcat = "", viaTemplate = "";
        for (let i = 0; i < 1200; i++) { viaConcat = viaConcat.concat(";", i); viaTemplate = `${viaTemplate};${i}`; }
        out.push("concat: " + viaConcat.length + " " + (viaConcat === viaTemplate) + " " + hash(viaConcat)
            + " " + "\uD83D".concat("\uDE00").codePointAt(0).toString(16) + " " + "a".concat(1, null, [2, 3]));

        // A string much longer than a small nursery, built from long parts.
        let big = "";
        const part = "0123456789abcdef".repeat(64);
        for (let i = 0; i < 300; i++) { big += part; big += i; }
        out.push("big: " + big.length + " " + hash(big) + " " + big.slice(-8));

        // Many live views of one buffer: a GC copies each of them.
        let many = "v".repeat(4000);
        const views = [];
        for (let i = 0; i < 250; i++) { many += "w"; views.push(many); }
        let total = 0;
        for (const v of views) { total += v.length; }
        out.push("views: " + total + " " + hash(views[0]) + " " + hash(views[249]) + " " + (views[100] === views[101].slice(0, -1)));

        // A closure appends to a captured variable.
        let captured = "c".repeat(1100);
        const add = (x) => { captured += x; };
        for (let i = 0; i < 2000; i++) { add(i % 7 === 0 ? "ü" : "-" + i); }
        out.push("captured: " + captured.length + " " + hash(captured));

        return out.join("\n");
    }
    appendChecks();
    """#

private let appendChecksExpected = """
    chain: 28890 -199195894 ,0,1,2,3 ,5998,5999
    kept: 1500 1646 -2141092526 1037291271 -2115730994
    two chains: 6090 9090 482796398 1071878950
    branch: bbone bbtwo bone! bone? 5008 340503316
    surrogates: 1802 1f600 1f601 d83d %F0%9F%98%80 1804 1f602 d83d 1801 d83d true false
    self: 4404 1100 4403 -1492410880
    numbers: 3758 546032257 00000000000004NaN4294967296-9007199254740991
    mixed: nullundefinedtrue1,2<obj>10 1128 >10mmm
    uses: 7 true true 1503 2 1 m KK1 1500 1 1501 true K1 1501
    held: 1380 6424729 24681012141618202326293235384144475053565962656871747780 -527187278
    concat: 4890 true 1362889080 1f600 a1null2,3
    big: 307990 -562468548 bcdef299
    views: 1031375 -389233545 1488170848 true
    captured: 9006 908634201
    """

@Suite("String Append Buffers")
struct StringAppendBufferTests {
    private func makeVM(nurseryBytes: Int?, gcStress: Bool, minBytes: Int?, jit: Bool) -> JSVM {
        let vm = nurseryBytes.map { JSVM(nurseryBytes: $0, oldSemiSpaceBytes: 4 * 1024 * 1024) } ?? JSVM()
        vm.heap.gcStress = gcStress
        if let minBytes { vm.appendBufferMinBytes = minBytes }
        if jit {
            vm.jitEnabled = true
            vm.jitThreshold = 2
        }
        return vm
    }

    private func run(nurseryBytes: Int? = nil, gcStress: Bool = false, minBytes: Int? = nil, jit: Bool = false) throws -> (output: String, vm: JSVM) {
        let vm = makeVM(nurseryBytes: nurseryBytes, gcStress: gcStress, minBytes: minBytes, jit: jit)
        let output = vm.readString(try vm.evaluate(appendChecksScript)) ?? "<not a string>"
        return (output, vm)
    }

    @Test func interpreterMatchesNode() throws {
        #expect(try run().output == appendChecksExpected)
        #expect(try run(minBytes: 16).output == appendChecksExpected)
    }

    @Test(arguments: [4096, 5632, 8192, 12_288, 20_480, 65_536, 262_144])
    func smallNursery(nurseryBytes: Int) throws {
        let result = try run(nurseryBytes: nurseryBytes)
        #expect(result.output == appendChecksExpected)
        #expect(result.vm.heap.minorGCs > 0)
        #expect(try run(nurseryBytes: nurseryBytes, minBytes: 16).output == appendChecksExpected)
    }

    @Test func underGCStress() throws {
        #expect(try run(nurseryBytes: 32_768, gcStress: true).output == appendChecksExpected)
        #expect(try run(nurseryBytes: 32_768, gcStress: true, minBytes: 16).output == appendChecksExpected)
    }

    @Test(arguments: [nil, 4096, 8192, 65_536] as [Int?])
    func jitMatchesNode(nurseryBytes: Int?) throws {
        #expect(try run(nurseryBytes: nurseryBytes, jit: true).output == appendChecksExpected)
        #expect(try run(nurseryBytes: nurseryBytes, minBytes: 16, jit: true).output == appendChecksExpected)
    }

    @Test func jitUnderGCStress() throws {
        #expect(try run(nurseryBytes: 32_768, gcStress: true, jit: true).output == appendChecksExpected)
    }

    @Test func aotMatchesNode() throws {
        let bytecode = try JSCompiler.compile(appendChecksScript, moduleName: "append_checks")
        let lib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        try withExtendedLifetime(lib) {
            for (nurseryBytes, gcStress, minBytes) in [(2 * 1024 * 1024, false, 1024), (4096, false, 1024), (8192, false, 16), (32_768, true, 1024)] {
                let vm = makeVM(nurseryBytes: nurseryBytes, gcStress: gcStress, minBytes: minBytes, jit: false)
                let loaded = try vm.loadModule(bytecode)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                let value = try vm.run(loaded)
                #expect(vm.readString(value) == appendChecksExpected)
            }
        }
    }

    /// The steps of a chain copy only the new bytes: the arena holds much less than the sum of
    /// the lengths of all results, and a result is a view until a GC copies it.
    @Test func chainUsesOneBuffer() throws {
        let vm = JSVM(nurseryBytes: 4 * 1024 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        let value = try vm.evaluate(#"let s = "x".repeat(2000); for (let i = 0; i < 20000; i++) { s += "ab"; } s"#)
        #expect(vm.heap.minorGCs == 0)
        #expect(vm.readStringBytes(value)?.count == 42_000)
        let cell = vm.heap.rawPtr(value.asPtr!).load(as: ChStringExternalCell.self)
        #expect(UInt32(cell.header.kind) == CH_CELL_STRING_EXT)
        #expect((cell.header.flags & UInt8(CH_FLAG_HOST_ARENA)) != 0)
        #expect(cell.arenaId == UInt32(CH_STRING_ARENA_APPEND))
        // Inline results need about 440 MB for this loop. The buffers need less than 200 KB.
        #expect(vm.heap.hostArena.allocatedBytes < 200_000)

        // A GC copies the view inline and clears the arena.
        let root = vm.pinRoot(value)
        try vm.collectMinorGC()
        let promoted = vm.getRoot(root)
        vm.unpinRoot(root)
        let header = vm.heap.rawPtr(promoted.asPtr!).load(as: ChCellHeader.self)
        #expect(UInt32(header.kind) == CH_CELL_STRING_INLINE)
        #expect(vm.heap.hostArena.allocatedBytes == 0)
        #expect(vm.readString(promoted) == String(repeating: "x", count: 2000) + String(repeating: "ab", count: 20_000))
    }

    /// The inline copies of many live views are much larger than the nursery. The collector
    /// did not reserve room for them, so the old generation grows during the GC.
    @Test func manyLiveViewsGrowTheOldGeneration() throws {
        let vm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 1024 * 1024, maxOldSemiSpaceBytes: 64 * 1024 * 1024)
        let script = #"""
            let s = "v".repeat(20000);
            const views = [];
            for (let i = 0; i < 400; i++) { s += "w"; views.push(s); }
            let total = 0, ok = true;
            for (let i = 0; i < views.length; i++) {
                total += views[i].length;
                ok = ok && views[i].charCodeAt(20000 + i) === 119 && views[i].charCodeAt(19999) === 118;
            }
            total + ":" + ok;
            """#
        let value = try vm.evaluate(script)
        #expect(vm.readString(value) == "8080200:true")
        try vm.collectMajorGC()
        #expect(vm.heap.oldGrowths > 0)
        #expect(vm.heap.hostArena.allocatedBytes == 0)
    }

    /// Arena bytes do not fill the nursery. A new buffer starts a GC when the arena is large.
    @Test func arenaBytesStartAGC() throws {
        let vm = JSVM(nurseryBytes: 1024 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
        let script = #"""
            const prefix = "p".repeat(100000);
            let n = 0;
            for (let i = 0; i < 400; i++) { const t = prefix + i; n += t.length; }
            n;
            """#
        let value = try vm.evaluate(script)
        #expect(value.asNumber == 40_001_090)
        #expect(vm.heap.minorGCs + vm.heap.majorGCs >= 20)
        #expect(vm.heap.hostArena.allocatedBytes <= 2 * 1024 * 1024)
    }
}
