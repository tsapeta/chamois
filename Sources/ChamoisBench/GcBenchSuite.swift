import Chamois
import Foundation

/// GC pause and heap growth suite (`chamois-bench --gc`).
///
/// Each workload runs in a new VM. `HeapCage.onGCPause` records the time of each minor and major
/// collection, so the tables show the pause distribution, not only the total time.
/// Options: `--filter <id>`, `--nursery-mb <n>`, `--old-mb <n>` (initial), `--max-old-mb <n>`, `--jit`.
func runGcBenchSuite() throws {
    struct GcCase {
        let id: String
        let source: String
        let expected: Double
    }

    let cases: [GcCase] = [
        // Short-lived objects with a very small live set: minor GC pauses only.
        GcCase(
            id: "churn-small-live",
            source: """
            function run() {
              const ring = new Array(1024).fill(null);
              let sum = 0;
              for (let i = 0; i < 4000000; i++) {
                const o = { id: i, pair: [i, i + 1], label: "n" + (i & 255) };
                ring[i & 1023] = o;
                sum += o.pair[1] - o.id;
              }
              return sum;
            }
            run();
            """,
            expected: 4_000_000
        ),
        // A retained graph that becomes many times larger than the initial old generation.
        // Each array has 50,000 elements at most, so that all elements are in dense storage.
        GcCase(
            id: "grow-retained",
            source: """
            function run() {
              const CHUNKS = 24, PER = 50000;
              const keep = [];
              let prev = null, first = null;
              for (let c = 0; c < CHUNKS; c++) {
                const chunk = [];
                for (let i = 0; i < PER; i++) {
                  const id = c * PER + i;
                  const node = { id: id, name: "item" + id, pair: [id, id * 2], next: null };
                  if (prev !== null) prev.next = node; else first = node;
                  prev = node;
                  chunk.push(node);
                }
                keep.push(chunk);
              }
              let n = 0, ok = 0;
              for (let p = first; p !== null; p = p.next) n++;
              for (let c = 0; c < CHUNKS; c++) {
                const chunk = keep[c];
                for (let i = 0; i < PER; i++) if (chunk[i].id === c * PER + i && chunk[i].pair[1] === chunk[i].id * 2) ok++;
              }
              globalThis.keep = keep;
              return n + ok;
            }
            run();
            """,
            expected: 2_400_000
        ),
        // A large live set where old objects die at a constant rate: major GC pauses.
        GcCase(
            id: "steady-large-live",
            source: """
            function run() {
              const BUCKETS = 8, PER = 50000, N = BUCKETS * PER;
              const cache = [];
              for (let b = 0; b < BUCKETS; b++) {
                const bucket = [];
                for (let i = 0; i < PER; i++) bucket.push({ key: b * PER + i, value: "v" + i, hits: [0, 0, 0, 0] });
                cache.push(bucket);
              }
              let x = 12345, live = 0;
              for (let i = 0; i < 3000000; i++) {
                x = (x * 1103515245 + 12345) & 0x7fffffff;
                const slot = x % N;
                cache[(slot / PER) | 0][slot % PER] = { key: slot, value: "v" + i, hits: [i, 0, 0, 0] };
              }
              for (let b = 0; b < BUCKETS; b++) {
                const bucket = cache[b];
                for (let i = 0; i < PER; i++) if (bucket[i].key === b * PER + i) live++;
              }
              globalThis.cache = cache;
              return live;
            }
            run();
            """,
            expected: 400_000
        ),
        // 600 UI frames: each frame makes a new view model and replaces 1% of a retained store.
        GcCase(
            id: "ui-frames",
            source: """
            function run() {
              const PER = 50000, N = 2 * PER;
              const store = [[], []];
              for (let i = 0; i < N; i++) store[(i / PER) | 0].push({ id: i, title: "row " + i, tags: ["a", "b"], style: { w: i, h: 44 } });
              let checksum = 0, x = 99;
              for (let frame = 0; frame < 600; frame++) {
                for (let k = 0; k < 1000; k++) {
                  x = (x * 1103515245 + 12345) & 0x7fffffff;
                  const i = x % N;
                  store[(i / PER) | 0][i % PER] = { id: i, title: "row " + i + ":" + frame, tags: ["a", "b"], style: { w: i, h: 44 } };
                }
                const visible = [];
                for (let k = 0; k < 20000; k++) {
                  const i = (frame * 31 + k) % N;
                  const row = store[(i / PER) | 0][i % PER];
                  if (row.id !== i) throw "bad row " + i;
                  visible.push({ key: row.id, text: row.title, frame: { x: 0, y: k * 44, w: 390, h: row.style.h } });
                }
                checksum += visible.length;
              }
              globalThis.store = store;
              return checksum;
            }
            run();
            """,
            expected: 12_000_000
        ),
    ]

    func intOption(_ name: String, default value: Int) -> Int {
        if let idx = CommandLine.arguments.firstIndex(of: name), idx + 1 < CommandLine.arguments.count,
           let v = Int(CommandLine.arguments[idx + 1]), v > 0 {
            return v
        }
        return value
    }
    let nurseryMB = intOption("--nursery-mb", default: 4)
    let oldMB = intOption("--old-mb", default: 16)
    let maxOldMB = max(oldMB, intOption("--max-old-mb", default: 512))
    let useJIT = CommandLine.arguments.contains("--jit")
    let filter: String? = {
        if let idx = CommandLine.arguments.firstIndex(of: "--filter"), idx + 1 < CommandLine.arguments.count {
            return CommandLine.arguments[idx + 1]
        }
        return nil
    }()

    func fmt(_ n: UInt64) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        f.usesGroupingSeparator = true
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }
    func percentile(_ sorted: [UInt64], _ p: Double) -> UInt64 {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((Double(sorted.count) * p).rounded(.up)) - 1
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }

    struct Row {
        let id: String
        let totalNs: UInt64
        let minor: [UInt64]
        let major: [UInt64]
        let oldUsedKiB: Int
        let oldCapKiB: Int
        let peakCapKiB: Int
        let growths: Int
    }
    var rows: [Row] = []

    for c in cases {
        if let filter, !c.id.contains(filter) { continue }
        let bc = try JSCompiler.compile(c.source, moduleName: c.id)
        let vm = JSVM(
            nurseryBytes: nurseryMB * 1024 * 1024,
            oldSemiSpaceBytes: oldMB * 1024 * 1024,
            maxOldSemiSpaceBytes: maxOldMB * 1024 * 1024
        )
        vm.jitEnabled = useJIT
        var minor: [UInt64] = []
        var major: [UInt64] = []
        var peakCap = vm.heap.oldCapacityBytes
        let heap = vm.heap
        heap.onGCPause = { [unowned heap] isMajor, ns in
            if isMajor { major.append(ns) } else { minor.append(ns) }
            peakCap = max(peakCap, heap.oldCapacityBytes)
        }
        let loaded = try vm.loadModule(bc)
        let t0 = ChamoisPlatform.monotonicNanoseconds()
        let result = try vm.run(loaded)
        let total = ChamoisPlatform.monotonicNanoseconds() &- t0
        heap.onGCPause = nil
        precondition(result.asNumber == c.expected, "\(c.id): wrong result \(String(describing: result.asNumber))")
        minor.sort()
        major.sort()
        rows.append(Row(
            id: c.id,
            totalNs: total,
            minor: minor,
            major: major,
            oldUsedKiB: heap.oldUsedBytes / 1024,
            oldCapKiB: heap.oldCapacityBytes / 1024,
            peakCapKiB: peakCap / 1024,
            growths: heap.oldGrowths
        ))
    }

    let mode = useJIT ? "JIT" : "interpreter"
    print("Chamois GC pauses (\(mode), nursery \(nurseryMB) MiB, old gen \(oldMB) MiB initial / \(maxOldMB) MiB max, all timings in ns)")
    print("| Workload          |       Total run |  Minor GCs |   Minor p50 |   Minor p99 |   Minor max | Major GCs |    Major p50 |    Major max |  GC share |")
    print("| :---------------- | --------------: | ---------: | ----------: | ----------: | ----------: | --------: | -----------: | -----------: | --------: |")
    for r in rows {
        let gcNs = r.minor.reduce(0, &+) &+ r.major.reduce(0, &+)
        let share = r.totalNs > 0 ? Double(gcNs) * 100.0 / Double(r.totalNs) : 0
        print("| \(padRight(r.id, 17)) | \(padLeft(fmt(r.totalNs), 15)) | \(padLeft(fmt(UInt64(r.minor.count)), 10)) | \(padLeft(fmt(percentile(r.minor, 0.50)), 11)) | \(padLeft(fmt(percentile(r.minor, 0.99)), 11)) | \(padLeft(fmt(r.minor.last ?? 0), 11)) | \(padLeft(fmt(UInt64(r.major.count)), 9)) | \(padLeft(fmt(percentile(r.major, 0.50)), 12)) | \(padLeft(fmt(r.major.last ?? 0), 12)) | \(padLeft(String(format: "%.1f %%", share), 9)) |")
    }
    print("")
    print("Old generation at the end of each workload (all sizes in KiB)")
    print("| Workload          |  Used at end |  Soft limit |  Peak limit | Limit increases |")
    print("| :---------------- | -----------: | ----------: | ----------: | --------------: |")
    for r in rows {
        print("| \(padRight(r.id, 17)) | \(padLeft(fmt(UInt64(r.oldUsedKiB)), 12)) | \(padLeft(fmt(UInt64(r.oldCapKiB)), 11)) | \(padLeft(fmt(UInt64(r.peakCapKiB)), 11)) | \(padLeft(fmt(UInt64(r.growths)), 15)) |")
    }
}
