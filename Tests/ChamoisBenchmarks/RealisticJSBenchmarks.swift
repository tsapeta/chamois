import Chamois
import Testing

/// Realistic application JavaScript workloads beyond `ibex3`, runnable identically on
/// Chamois, Bun (JSC FTL), Node.js (V8 TurboFan), and Static Hermes.
extension ChamoisBenchmarks {
    @Test("realistic: r1-fib30 (recursive numeric compute)")
    func realisticFib30() async throws {
        let src = """
            function fib(n) {
              if (n <= 1) return n;
              return fib(n - 1) + fib(n - 2);
            }
            function benchMain() {
              return fib(30);
            }
            """
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "realistic/r1-fib30", source: src, expected: 832_040)
        }
    }

    @Test("realistic: r2-u8-frame-sum (4 MiB binary frame checksum)")
    func realisticBinaryFrameChecksum() async throws {
        let src = """
            const FRAME = new Uint8Array(4 * 1024 * 1024);
            for (let i = 0; i < FRAME.length; i++) FRAME[i] = (i * 13 + 7) & 255;
            function benchMain() {
              let sum = 0;
              for (let i = 0; i < FRAME.length; i++) sum += FRAME[i];
              return sum;
            }
            """
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "realistic/r2-u8-frame-sum", source: src, expected: 534_773_760)
        }
    }

    @Test("realistic: r3-json-api-feed (parse + filter + aggregate + stringify)")
    func realisticJsonApiFeed() async throws {
        let src = """
            "use strict";
            const FEED = [];
            for (let i = 0; i < 2048; i++) {
              FEED.push({
                id: i,
                title: "release_note_" + i + "_mobile_sdk",
                published: (i & 1) === 0,
                priority: (i * 7) % 100,
                labels: ["ios", "android", "tier_" + (i & 3)],
                metrics: { views: (i * 13) % 5000, likes: (i * 3) % 500 }
              });
            }
            const FEED_JSON = JSON.stringify(FEED);
            function benchMain() {
              const items = JSON.parse(FEED_JSON);
              const top = [];
              let totalViews = 0;
              for (let i = 0; i < items.length; i++) {
                const it = items[i];
                if (it.published && it.priority >= 50) {
                  totalViews += it.metrics.views;
                  top.push({ id: it.id, title: it.title, score: it.priority + it.metrics.likes });
                }
              }
              const payload = JSON.stringify({ count: top.length, totalViews: totalViews, items: top });
              return payload.length;
            }
            """
        let expected = try JSVM().evaluate(src + "\nbenchMain();").asNumber!
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "realistic/r3-json-api-feed", source: src, expected: expected)
        }
    }

    @Test("realistic: r4-particle-energy (8k polymorphic 3D particle energy pass)")
    func realisticParticleEnergy() async throws {
        let src = """
            function makeParticles(n) {
              const arr = new Array(n);
              for (let i = 0; i < n; i++) {
                const vx = ((i * 3) & 31) - 16;
                const vy = ((i * 5) & 31) - 16;
                const vz = ((i * 7) & 31) - 16;
                if ((i & 1) === 0) arr[i] = { vx: vx, vy: vy, vz: vz, mass: (i & 7) + 1 };
                else arr[i] = { tag: 1, vx: vx, vy: vy, vz: vz, mass: (i & 7) + 1 };
              }
              return arr;
            }
            const PARTICLES = makeParticles(8192);
            function kinetic(p) {
              return p.mass * (p.vx * p.vx + p.vy * p.vy + p.vz * p.vz);
            }
            function benchMain() {
              let total = 0;
              for (let step = 0; step < 10; step++) {
                for (let i = 0; i < PARTICLES.length; i++) {
                  total += kinetic(PARTICLES[i]);
                }
              }
              return total;
            }
            """
        let expected = try JSVM().evaluate(src + "\nbenchMain();").asNumber!
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "realistic/r4-particle-energy", source: src, expected: expected)
        }
    }

    @Test("realistic: r5-config-validator (deeply nested DTO schema validation)")
    func realisticConfigValidator() async throws {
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
            const AppConfig = vObj({
              appId: vStr(4, 64),
              retries: vNum(0, 10),
              debug: vBool(),
              net: vObj({
                host: vStr(3, 64),
                port: vNum(1, 65535),
                tls: vBool(),
                limits: vObj({ maxConn: vNum(1, 1024), timeoutMs: vNum(100, 60000) })
              })
            });
            const CONFIGS = new Array(5000);
            for (let i = 0; i < 5000; i++) {
              CONFIGS[i] = {
                appId: "com.expo.app" + (i & 31),
                retries: i % 5,
                debug: (i & 1) === 0,
                net: {
                  host: "api" + (i & 7) + ".expo.dev",
                  port: 443,
                  tls: true,
                  limits: { maxConn: 16 + (i & 63), timeoutMs: 5000 + (i & 255) }
                }
              };
            }
            function benchMain() {
              let valid = 0;
              let connSum = 0;
              for (let i = 0; i < CONFIGS.length; i++) {
                const r = AppConfig(CONFIGS[i], "cfg");
                if (r.ok) {
                  valid++;
                  connSum += r.value.net.limits.maxConn + r.value.retries;
                }
              }
              return valid * 1000000 + connSum;
            }
            """
        let expected = try JSVM().evaluate(src + "\nbenchMain();").asNumber!
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "realistic/r5-config-validator", source: src, expected: expected)
        }
    }

    @Test("realistic: r6-bitwise-hash (1M FNV-like integer mixing loop)")
    func realisticBitwiseHash() async throws {
        let src = """
            function benchMain() {
              let h = 216613626;
              for (let i = 0; i < 1000000; i++) {
                h = (h ^ (i & 255)) + ((i & 7) + 1);
              }
              return h;
            }
            """
        let expected = try JSVM().evaluate(src + "\nbenchMain();").asNumber!
        try await benchmarkCase {
            try benchmarkJSWorkload(name: "realistic/r6-bitwise-hash", source: src, expected: expected)
        }
    }
}
