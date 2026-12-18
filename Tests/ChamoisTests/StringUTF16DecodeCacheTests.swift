import CChamoisABI
import Chamois
import Foundation
import Testing

// Index and length reads of non-ASCII strings. The expected strings are the output of Node.js for
// the same scripts.
//
// - `JSVM.readStringUTF16` keeps the UTF-16 code units of the two non-ASCII strings that it
//   decoded last (`LLP 0001#string-utf-16-decode-cache`). The key of an entry is the cage offset
//   of the string, so each GC must drop the entries.
// - A view of an append buffer has no field for its UTF-16 length, so the header of the buffer
//   keeps the length of one prefix (`LLP 0002#string-append-buffers`).

private let utf16IndexScript = #"""
    (function () {
      function make(n, seed) {
        var s = "";
        for (var i = 0; i < n; i++) s += String.fromCharCode(0xc0 + ((i * 7 + seed) % 64));
        return s;
      }
      var out = [];
      // 1. Reads of one string in a loop. The string has a surrogate pair and a lone surrogate.
      var a = make(300, 1) + "😀" + "\ud800" + "z";
      var h = 0, hits = 0;
      for (var i = 0; i < a.length; i++) h = (h * 31 + a.charCodeAt(i)) | 0;
      for (var i = 0; i < a.length; i++) if (a[i] === "È") hits++;
      out.push(a.length, h, hits, a.charCodeAt(300), a.charCodeAt(301), a.charCodeAt(302), a.codePointAt(300),
        a[303], a.charAt(299) === "Ü", a.at(-1), String(a.charCodeAt(304)), a.indexOf("\ud800z"));
      // 2. Three strings in one loop: the cache has two entries.
      var b = make(200, 2), c = make(200, 3), d = make(200, 5), x = 0;
      for (var i = 0; i < 200; i++) x = (x + b.charCodeAt(i) * 3 + c.charCodeAt(199 - i) * 5 + d.charCodeAt(i) * 7) | 0;
      out.push(x);
      // 3. A new string of the same length in each round, with allocations between the reads. After
      // a GC, a new string can get the cage offset of a dead string.
      var y = 0;
      for (var r = 0; r < 60; r++) {
        var s = make(100, r);
        var first = s.charCodeAt(r % 100);
        var junk = [];
        for (var j = 0; j < 20; j++) junk.push({ r: r, j: j }, "t" + j);
        y = (y * 33 + first + s.charCodeAt(99) + s[50].charCodeAt(0) + junk.length) | 0;
      }
      out.push(y);
      return out.join(",");
    })();
    """#

private let utf16IndexExpected = "304,-1088431561,5,55357,56832,55296,128512,z,false,z,NaN,302,670108,-2128721416"

private let viewLengthScript = #"""
    (function () {
      var out = [];
      // 1. Six views of one chain, each a prefix of the next. Read the lengths in an order that
      // goes to a shorter prefix and to a longer prefix.
      var s = "";
      var views = [];
      for (var i = 0; i < 1500; i++) {
        s += i % 5 === 0 ? "é" : i % 11 === 0 ? "😀" : i % 13 === 0 ? "中" : "a";
        if (i % 250 === 249) views.push(s);
      }
      out.push(s.length, views[5].length, views[0].length, views[3].length, views[1].length, views[4].length, views[2].length, views[0].length);
      // 2. The length of each step of a chain while the chain grows.
      var t = "é";
      var acc = 0;
      for (var i = 0; i < 3000; i++) {
        t += (i & 1) ? "ü" : "x";
        acc = (acc + t.length) | 0;
      }
      out.push(t.length, acc);
      // 3. Two surrogate halves that meet, and a lone surrogate.
      var u = "";
      for (var i = 0; i < 700; i++) u += "é";
      var before = u.length;
      u += "\ud83d";
      var mid = u.length;
      u += "\ude00";
      var after = u.length;
      u += "\ud800";
      u += "z";
      out.push(before, mid, after, u.length, u.charCodeAt(700), u.charCodeAt(701), u.codePointAt(700), u.charCodeAt(702));
      // 4. The length in the condition of a loop.
      var n = 0;
      for (var i = 0; i < t.length; i++) if (t.charCodeAt(i) === 0xfc) n++;
      out.push(n);
      return out.join(",");
    })();
    """#

private let viewLengthExpected = "1609,1609,268,1072,536,1341,805,268,3001,4504500,700,701,702,704,55357,56832,128512,55296,1500"

@Suite("Non-ASCII String Index and Length Reads")
struct StringUTF16DecodeCacheTests {
    /// Runs `script` in the interpreter and in AOT code with UBSan: with the default nursery, with
    /// small nurseries (GCs at different points of the script), and with GC stress.
    private func expectEverywhere(_ script: String, _ expected: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let bytecode = try JSCompiler.compile(script, moduleName: "utf16.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for useAOT in [false, true] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (8192, false), (65_536, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 4 * 1024 * 1024)
                vm.heap.gcStress = gcStress
                let loaded = try vm.loadModule(bytecode, sourceURL: "utf16.js")
                if useAOT { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                #expect(
                    vm.readString(try vm.run(loaded)) == expected,
                    "AOT: \(useAOT), nursery: \(nurseryBytes), GC stress: \(gcStress)",
                    sourceLocation: sourceLocation
                )
            }
        }
    }

    @Test("The lengths of the views of a non-ASCII append buffer match Node.js (interpreter, AOT with UBSan, small nurseries, GC stress)")
    func viewLengthsMatchNode() throws {
        try expectEverywhere(viewLengthScript, viewLengthExpected)
    }

    @Test("A loop with the length of a non-ASCII view in its condition counts the bytes one time")
    func viewLengthLoopIsLinear() throws {
        // 300,000 steps over a view of 450,000 bytes. A count of all the bytes in each step is
        // 135,000,000,000 bytes of work; with the length in the buffer header the loop is short.
        let script = #"""
            (function () {
              var s = "";
              for (var i = 0; i < 300000; i++) s += (i & 1) ? "\u00e9" : "a";
              var n = 0;
              for (var i = 0; i < s.length; i++) n++;
              return String(n) + "," + s.length;
            })();
            """#
        let vm = JSVM(nurseryBytes: 16 * 1024 * 1024, oldSemiSpaceBytes: 32 * 1024 * 1024)
        let start = Date()
        #expect(vm.readString(try vm.evaluate(script)) == "300000,300000")
        #expect(Date().timeIntervalSince(start) < 20)
    }

    @Test("Index reads of non-ASCII strings match Node.js (interpreter, AOT with UBSan, small nurseries, GC stress)")
    func indexReadsOfNonASCIIStringsMatchNode() throws {
        // With GC stress, each allocation runs a GC, so a new string gets the offset of a dead
        // string in each round of the last loop of the script.
        try expectEverywhere(utf16IndexScript, utf16IndexExpected)
    }

    @Test("A loop that reads each code unit of a non-ASCII string decodes the string one time")
    func indexLoopIsLinear() throws {
        // 200,000 code units. One decode for each read is 40,000,000,000 code units of work
        // (minutes); one decode for the loop is far below the limit of this test.
        let script = #"""
            (function () {
              var parts = [];
              for (var i = 0; i < 200000; i++) parts.push(String.fromCharCode(i % 7 === 0 ? 0xe9 : 65 + (i % 26)));
              var s = parts.join("");
              var h = 0;
              for (var i = 0, n = s.length; i < n; i++) h = (h + s.charCodeAt(i)) | 0;
              for (var i = 0, n = s.length; i < n; i++) if (s[i] === "\u00e9") h++;
              return String(h);
            })();
            """#
        let vm = JSVM()
        let start = Date()
        let result = vm.readString(try vm.evaluate(script))
        #expect(result == "19971452")
        #expect(Date().timeIntervalSince(start) < 20)
    }
}
