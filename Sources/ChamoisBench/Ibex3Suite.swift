import Chamois
import Foundation

func runIbex3Suite() throws {
    func j1Src(_ numShapes: Int) -> String {
        """
        function makeList(n) {
          const arr = new Array(n);
          for (let i = 0; i < n; i++) {
            const m = i % \(numShapes);
            if (m === 0) arr[i] = { x: (i & 31) + 1, y: ((i + 1) & 31) + 1, z: ((i + 2) & 31) + 1 };
            else if (m === 1) arr[i] = { a: 1, x: (i & 31) + 1, y: ((i + 1) & 31) + 1, z: ((i + 2) & 31) + 1 };
            else if (m === 2) arr[i] = { a: 1, b: 2, x: (i & 31) + 1, y: ((i + 1) & 31) + 1, z: ((i + 2) & 31) + 1 };
            else arr[i] = { a: 1, b: 2, c: 3, x: (i & 31) + 1, y: ((i + 1) & 31) + 1, z: ((i + 2) & 31) + 1 };
          }
          return arr;
        }
        const ITEMS = makeList(8192);
        function dot(o) { return o.x * o.y + o.y * o.z + o.z * o.x; }
        function benchMain() {
          let sum = 0;
          for (let r = 0; r < 10; r++) {
            for (let i = 0; i < ITEMS.length; i++) {
              sum += dot(ITEMS[i]);
            }
          }
          return sum;
        }
        """
    }

    let j3JsonSrc = """
        "use strict";
        const SEED_ROWS = [];
        for (let i = 0; i < 4096; i++) {
          SEED_ROWS.push({
            id: i,
            name: "station_entry_" + i + "_caltrain_express",
            active: (i & 1) === 0,
            score: (i * 17) % 1000,
            tags: ["north", "local", "zone_" + (i & 7)],
            meta: { platform: (i & 3) + 1, minute: i % 60 }
          });
        }
        const SEED_JSON = JSON.stringify(SEED_ROWS);
        function benchMain() {
          const parsed = JSON.parse(SEED_JSON);
          const out = JSON.stringify(parsed);
          return out.length === SEED_JSON.length ? parsed.length : -1;
        }
        """

    let j4SchemaSrc = """
        function vStr(min, max) {
          return (v, path) => {
            if (typeof v !== "string" || v.length < min || v.length > max) return { ok: false, path };
            return { ok: true, value: v };
          };
        }
        function vNum(min, max) {
          return (v, path) => {
            if (typeof v !== "number" || v < min || v > max) return { ok: false, path };
            return { ok: true, value: v };
          };
        }
        function vBool() {
          return (v, path) => {
            if (typeof v !== "boolean") return { ok: false, path };
            return { ok: true, value: v };
          };
        }
        function vObj(shape) {
          const keys = Object.keys(shape);
          return (v, path) => {
            if (typeof v !== "object" || v === null) return { ok: false, path };
            const out = {};
            for (let i = 0; i < keys.length; i++) {
              const k = keys[i];
              const r = shape[k](v[k], path + "." + k);
              if (!r.ok) return r;
              out[k] = r.value;
            }
            return { ok: true, value: out };
          };
        }
        const Schema = vObj({
          id: vNum(0, 1000000),
          name: vStr(3, 64),
          active: vBool(),
          meta: vObj({ platform: vNum(1, 16), minute: vNum(0, 59), code: vStr(2, 16) }),
        });
        const RECORDS = new Array(10000);
        for (let i = 0; i < 10000; i++) {
          RECORDS[i] = {
            id: i,
            name: "train_" + i,
            active: (i & 1) === 0,
            meta: { platform: (i & 7) + 1, minute: i % 60, code: "CT" + (i & 15) },
          };
        }
        function benchMain() {
          let okCount = 0;
          let idSum = 0;
          for (let i = 0; i < RECORDS.length; i++) {
            const r = Schema(RECORDS[i], "root");
            if (r.ok) {
              okCount++;
              idSum += r.value.id + r.value.meta.platform;
            }
          }
          return okCount * 100000000 + idSum;
        }
        """

    let j5GenSrc = """
        "use strict";
        function* pipeline(n) {
          let acc = 0;
          for (let i = 0; i < n; i++) {
            const step = yield { tag: "inc", delta: (i & 7) + 1, idx: i };
            acc += step;
          }
          return acc;
        }
        function runEffect(gen) {
          let nextVal = 0;
          while (true) {
            const res = gen.next(nextVal);
            if (res.done) return res.value;
            nextVal = res.value.delta + (res.value.idx & 1);
          }
        }
        function benchMain() {
          return runEffect(pipeline(10000));
        }
        """

    let j6MarkedSrc = #"""
        "use strict";
        const DOC_LINES = [];
        for (let i = 0; i < 400; i++) {
          DOC_LINES.push("## Section " + i + " \u2014 Overview");
          DOC_LINES.push("This has **bold_" + i + "** and *italic_" + i + "* and `code_" + i + "` plus [link](https://expo.dev/" + i + ").");
          DOC_LINES.push("- item " + i + " value=" + (i * 7));
        }
        const MD = DOC_LINES.join("\n");
        const RE_HEADING = /^##\s+(.+)$/gm;
        const RE_BOLD = /\*\*([^*]+)\*\*/g;
        const RE_ITALIC = /\*([^*]+)\*/g;
        const RE_CODE = /`([^`]+)`/g;
        const RE_LINK = /\[([^\]]+)\]\(([^)]+)\)/g;
        function benchMain() {
          let html = MD.replace(RE_HEADING, "<h2>$1</h2>");
          html = html.replace(RE_BOLD, "<strong>$1</strong>");
          html = html.replace(RE_ITALIC, "<em>$1</em>");
          html = html.replace(RE_CODE, "<code>$1</code>");
          html = html.replace(RE_LINK, '<a href="$2">$1</a>');
          return html.length;
        }
        """#

    let j7Src = """
        function benchMain() {
          const buf = new Uint8Array(16 * 1024 * 1024);
          buf.fill(3);
          buf[12345] = 7;
          let sum = 0;
          for (let i = 0; i < buf.length; i++) sum += buf[i];
          return sum;
        }
        """

    func microSrc(_ prelude: String, _ step: String, n: Int = 1_000_000) -> String {
        """
        const _hold = [];
        function opaque(x) { _hold.push(x); return _hold[_hold.length - 1]; }
        \(prelude)
        function benchMain() {
          let s = 0;
          for (let i = 0; i < \(n); i++) { \(step); }
          return s;
        }
        """
    }

    let workloads: [(id: String, src: String, expected: Double)] = [
        ("j1-1shape", j1Src(1), 82_862_080),
        ("j1-2shape", j1Src(2), 82_862_080),
        ("j1-4shape", j1Src(4), 82_862_080),
        ("j3-json-1m", j3JsonSrc, 4096),
        ("j4-schema", j4SchemaSrc, 1_000_050_040_000),
        ("j5-gen", j5GenSrc, 50_000),
        ("j6-marked", j6MarkedSrc, 73_179),
        ("j7-u8-16m", j7Src, 50_331_652),
        ("m-loop", microSrc("", "s += i & 1"), 500_000),
        ("m-call0", microSrc("const f = opaque(function () { return 1; });", "s += f()"), 1_000_000),
        ("m-call1", microSrc("const f = opaque(function (a) { return a; });", "s += f(i & 1)"), 500_000),
        ("m-call3", microSrc("const f = opaque(function (a, b, c) { return c; });", "s += f(0, 0, i & 1)"), 500_000),
        ("m-call-method", microSrc("class C { m() { return 1; } } const o = opaque(new C());", "s += o.m()"), 1_000_000),
        ("m-alloc-obj0", microSrc("let last = null;", "const o = {}; if (o !== last) s++; last = o"), 1_000_000),
        ("m-alloc-obj4", microSrc("let last = null;", "const o = { a: i & 1, b: 1, c: 2, d: 3 }; if (o !== last) s += o.a + o.d - 3; last = o"), 500_000),
        ("m-alloc-arr4", microSrc("let last = null;", "const a = [i & 1, 1, 2, 3]; if (a !== last) s += a[0] + a[3] - 3; last = a"), 500_000),
        ("m-alloc-closure", microSrc("let last = null;", "const c = () => i & 1; if (c !== last) s += c(); last = c"), 500_000),
        ("m-alloc-concat", microSrc("const p = opaque([\"ab\", \"cd\", \"ef\", \"gh\"]);", "s += (p[i & 3] + p[(i + 1) & 3]).length - 3"), 1_000_000),
    ]

    if let dumpIdx = CommandLine.arguments.firstIndex(of: "--dump"), dumpIdx + 1 < CommandLine.arguments.count {
        let target = CommandLine.arguments[dumpIdx + 1]
        if let w = workloads.first(where: { $0.id == target }) {
            let bc = try JSCompiler.compile(w.src, moduleName: w.id)
            let sym = "ibx_" + w.id.replacingOccurrences(of: "-", with: "_")
            print(try AOTEmitter.emitCModule(bc, options: AOTEmitOptions(symbolPrefix: sym)))
        }
        return
    }

    let useMedian = CommandLine.arguments.contains("--median")
    func measureMatch(_ id: String, _ runOnce: () throws -> Void, postSample: () throws -> Void = {}) throws -> UInt64 {
        if !useMedian {
            return try measureNs(iterations: 5) {
                try runOnce()
                try postSample()
            }
        }
        let warmup = (id == "j7-u8-16m") ? 1 : 2
        let innerRuns = id.hasPrefix("m-") ? 3 : (id.hasPrefix("j1-") ? 5 : 3)
        let warmStart = ChamoisPlatform.monotonicNanoseconds()
        for _ in 0..<warmup {
            try runOnce()
            try postSample()
        }
        // Keep short sub-millisecond workloads warming briefly (~20ms) so macOS migrates
        // the thread back onto a P-core after Clang AOT compilation returns.
        if id != "j7-u8-16m" {
            var extraWarm = 0
            while extraWarm < 120 && (ChamoisPlatform.monotonicNanoseconds() &- warmStart) < 20_000_000 {
                try runOnce()
                try postSample()
                extraWarm += 1
            }
        }
        var samples: [UInt64] = []
        samples.reserveCapacity(5)
        for _ in 0..<5 {
            let t0 = ChamoisPlatform.monotonicNanoseconds()
            for _ in 0..<innerRuns {
                try runOnce()
            }
            let dt = (ChamoisPlatform.monotonicNanoseconds() &- t0) / UInt64(innerRuns)
            samples.append(dt)
            try postSample()
        }
        samples.sort()
        return samples[samples.count / 2]
    }

    let useJIT = CommandLine.arguments.contains("--jit")
    print("Exact ibex3 Benchmark Suite on Chamois (\(useMedian ? "median of 5 samples matching bench/run.mjs" : "best of 5 runs"), all timings in ns)")
    if useJIT {
        print("| Workload         |      Chamois Interp |         Chamois JIT |     Chamois C11 AOT | JIT/Int | AOT/Int |")
        print("| :--------------- | ------------------: | ------------------: | ------------------: | ------: | ------: |")
    } else {
        print("| Workload         |      Chamois Interp |     Chamois C11 AOT | Speedup |")
        print("| :--------------- | ------------------: | ------------------: | ------: |")
    }

    let filter: String? = {
        if let idx = CommandLine.arguments.firstIndex(of: "--filter"), idx + 1 < CommandLine.arguments.count {
            return CommandLine.arguments[idx + 1]
        }
        return nil
    }()

    for w in workloads {
        if let filter, !w.id.contains(filter) { continue }
        let bc = try JSCompiler.compile(w.src, moduleName: w.id)
        let sym = "ibx_" + w.id.replacingOccurrences(of: "-", with: "_")

        // Interpreter
        let ivm = JSVM(nurseryBytes: 4 * 1024 * 1024, oldSemiSpaceBytes: 32 * 1024 * 1024)
        let iloaded = try ivm.loadModule(bc)
        try ivm.run(iloaded)
        let ifnRoot = ivm.pinRoot(ivm.getGlobal("benchMain"))
        var ires = JSValue.undefined
        let ins = try measureMatch(w.id, {
            ires = try ivm.call(ivm.getRoot(ifnRoot))
        }, postSample: {
            if w.id == "j7-u8-16m" { try ivm.collectMajorGC() }
        })
        ivm.unpinRoot(ifnRoot)
        precondition(ires.asNumber == w.expected, "Interp mismatch on \(w.id): got \(ires.asNumber ?? -1), expected \(w.expected)")

        // Runtime JIT (when --jit is passed)
        var jns: UInt64 = 0
        if useJIT {
            let jvm = JSVM(nurseryBytes: 4 * 1024 * 1024, oldSemiSpaceBytes: 32 * 1024 * 1024)
            jvm.jitEnabled = true
            let jloaded = try jvm.loadModule(bc)
            try jvm.run(jloaded)
            let jfnRoot = jvm.pinRoot(jvm.getGlobal("benchMain"))
            var jres = JSValue.undefined
            jns = try measureMatch(w.id, {
                jres = try jvm.call(jvm.getRoot(jfnRoot))
            }, postSample: {
                if w.id == "j7-u8-16m" { try jvm.collectMajorGC() }
            })
            jvm.unpinRoot(jfnRoot)
            precondition(jres.asNumber == w.expected, "JIT mismatch on \(w.id): got \(jres.asNumber ?? -1), expected \(w.expected)")
        }

        // C11 AOT
        let avm = JSVM(nurseryBytes: 4 * 1024 * 1024, oldSemiSpaceBytes: 32 * 1024 * 1024)
        let aloaded = try avm.loadModule(bc)
        let lib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: sym))
        try avm.registerAOTModule(lib.modulePointer, for: aloaded)
        try avm.run(aloaded)
        let afnRoot = avm.pinRoot(avm.getGlobal("benchMain"))
        var ares = JSValue.undefined
        let ans = try measureMatch(w.id, {
            ares = try avm.call(avm.getRoot(afnRoot))
        }, postSample: {
            if w.id == "j7-u8-16m" { try avm.collectMajorGC() }
        })
        avm.unpinRoot(afnRoot)
        _ = lib
        precondition(ares.asNumber == w.expected, "AOT mismatch on \(w.id): got \(ares.asNumber ?? -1), expected \(w.expected)")

        let sp = Double(ins) / Double(max(ans, 1))
        if useJIT {
            let jsp = Double(ins) / Double(max(jns, 1))
            print("| \(padRight(w.id, 16)) | \(padLeft(fmt(ins), 19)) | \(padLeft(fmt(jns), 19)) | \(padLeft(fmt(ans), 19)) | \(String(format: "%6.2fx", jsp)) | \(String(format: "%6.2fx", sp)) |")
        } else {
            print("| \(padRight(w.id, 16)) | \(padLeft(fmt(ins), 19)) | \(padLeft(fmt(ans), 19)) | \(String(format: "%6.2fx", sp)) |")
        }
        if CommandLine.arguments.contains("--profile") {
            print("  profile \(w.id): interp GC=\(ivm.heap.minorGCs)/\(ivm.heap.majorGCs), aot GC=\(avm.heap.minorGCs)/\(avm.heap.majorGCs)")
        }

        if w.id == "j3-json-1m" && CommandLine.arguments.contains("--profile") {
            let pvm = JSVM(nurseryBytes: 16 * 1024 * 1024, oldSemiSpaceBytes: 32 * 1024 * 1024)
            let pl = try pvm.loadModule(bc)
            try pvm.run(pl)
            let seedJson = pvm.pinRoot(pvm.getGlobal("SEED_JSON"))
            // Warmup caches
            let wParsed = try pvm.jsonParse(pvm.getRoot(seedJson))
            _ = try pvm.jsonStringify(wParsed)
            try pvm.collectMinorGC()
            let gc0 = (pvm.heap.minorGCs, pvm.heap.majorGCs)
            let tParse0 = ChamoisPlatform.monotonicNanoseconds()
            let parsed = try pvm.jsonParse(pvm.getRoot(seedJson))
            let tParse1 = ChamoisPlatform.monotonicNanoseconds()
            let parsedRoot = pvm.pinRoot(parsed)
            let tStr0 = ChamoisPlatform.monotonicNanoseconds()
            _ = try pvm.jsonStringify(pvm.getRoot(parsedRoot))
            let tStr1 = ChamoisPlatform.monotonicNanoseconds()
            let gc1 = (pvm.heap.minorGCs, pvm.heap.majorGCs)
            pvm.unpinRoot(parsedRoot); pvm.unpinRoot(seedJson)
            print("  warm profile (no GC): parse=\(fmt(tParse1 - tParse0)), stringify=\(fmt(tStr1 - tStr0)), total=\(fmt((tParse1 - tParse0) + (tStr1 - tStr0))) (GC \(gc1.0 - gc0.0)/\(gc1.1 - gc0.1))")
        }
    }
}
