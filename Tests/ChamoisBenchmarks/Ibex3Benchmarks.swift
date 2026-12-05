import Chamois
import Testing

/// Exact `expo/ibex3` JavaScript benchmark suite running under Swift Testing.
extension ChamoisBenchmarks {
    private static func j1Src(_ numShapes: Int) -> String {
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

    private static func microSrc(_ prelude: String, _ step: String, n: Int = 1_000_000) -> String {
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

    @Test("ibex3: j1-1shape (monomorphic object dot)")
    func ibex3J1OneShape() async throws {
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "ibex3/j1-1shape", source: Self.j1Src(1), expected: 82_862_080)
        }
    }

    @Test("ibex3: j1-2shape (2-shape polymorphic dot)")
    func ibex3J1TwoShape() async throws {
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "ibex3/j1-2shape", source: Self.j1Src(2), expected: 82_862_080)
        }
    }

    @Test("ibex3: j1-4shape (4-shape polymorphic dot)")
    func ibex3J1FourShape() async throws {
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "ibex3/j1-4shape", source: Self.j1Src(4), expected: 82_862_080)
        }
    }

    @Test("ibex3: j3-json-1m (1 MiB JSON parse + stringify)")
    func ibex3J3Json1M() async throws {
        let src = """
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
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "ibex3/j3-json-1m", source: src, expected: 4096)
        }
    }

    @Test("ibex3: j4-schema (nested schema validation of 10k records)")
    func ibex3J4Schema() async throws {
        let src = """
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
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "ibex3/j4-schema", source: src, expected: 1_000_050_040_000)
        }
    }

    @Test("ibex3: j7-u8-16m (16 MiB Uint8Array fill + sum)")
    func ibex3J7U816M() async throws {
        let src = """
            function benchMain() {
              const buf = new Uint8Array(16 * 1024 * 1024);
              buf.fill(3);
              buf[12345] = 7;
              let sum = 0;
              for (let i = 0; i < buf.length; i++) sum += buf[i];
              return sum;
            }
            """
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "ibex3/j7-u8-16m", source: src, expected: 50_331_652, samples: 5)
        }
    }

    @Test("ibex3: m-loop (1M counted loop)")
    func ibex3MLoop() async throws {
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "ibex3/m-loop", source: Self.microSrc("", "s += i & 1"), expected: 500_000)
        }
    }

    @Test("ibex3: m-call0 / m-call1 / m-call3 / m-call-method")
    func ibex3MCalls() async throws {
        try await benchmarkCase {
            try benchmarkJSWorkload(
                name: "ibex3/m-call0",
                source: Self.microSrc("const f = opaque(function () { return 1; });", "s += f()"),
                expected: 1_000_000
            )
            try benchmarkJSWorkload(
                name: "ibex3/m-call1",
                source: Self.microSrc("const f = opaque(function (a) { return a; });", "s += f(i & 1)"),
                expected: 500_000
            )
            try benchmarkJSWorkload(
                name: "ibex3/m-call3",
                source: Self.microSrc("const f = opaque(function (a, b, c) { return c; });", "s += f(0, 0, i & 1)"),
                expected: 500_000
            )
            try benchmarkJSWorkload(
                name: "ibex3/m-call-method",
                source: Self.microSrc("class C { m() { return 1; } } const o = opaque(new C());", "s += o.m()"),
                expected: 1_000_000
            )
        }
    }

    @Test("ibex3: m-alloc-obj0 / obj4 / arr4 / closure / concat")
    func ibex3MAllocs() async throws {
        try await benchmarkCase {
            try benchmarkJSWorkload(
                name: "ibex3/m-alloc-obj0",
                source: Self.microSrc("let last = null;", "const o = {}; if (o !== last) s++; last = o"),
                expected: 1_000_000
            )
            try benchmarkJSWorkload(
                name: "ibex3/m-alloc-obj4",
                source: Self.microSrc("let last = null;", "const o = { a: i & 1, b: 1, c: 2, d: 3 }; if (o !== last) s += o.a + o.d - 3; last = o"),
                expected: 500_000
            )
            try benchmarkJSWorkload(
                name: "ibex3/m-alloc-arr4",
                source: Self.microSrc("let last = null;", "const a = [i & 1, 1, 2, 3]; if (a !== last) s += a[0] + a[3] - 3; last = a"),
                expected: 500_000
            )
            try benchmarkJSWorkload(
                name: "ibex3/m-alloc-closure",
                source: Self.microSrc("let last = null;", "const c = () => i & 1; if (c !== last) s += c(); last = c"),
                expected: 500_000
            )
            try benchmarkJSWorkload(
                name: "ibex3/m-alloc-concat",
                source: Self.microSrc("const p = opaque([\"ab\", \"cd\", \"ef\", \"gh\"]);", "s += (p[i & 3] + p[(i + 1) & 3]).length - 3"),
                expected: 1_000_000
            )
        }
    }
}
