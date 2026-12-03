import Chamois
import Foundation

func runJsonBenchSuite() throws {
    struct JsonCase {
        let id: String
        let seedSrc: String
        let runs: Int
    }

    let cases: [JsonCase] = [
        JsonCase(
            id: "api-rows-650kb",
            seedSrc: """
            const SEED = [];
            for (let i = 0; i < 4096; i++) {
              SEED.push({
                id: i,
                name: "station_entry_" + i + "_caltrain_express",
                active: (i & 1) === 0,
                score: (i * 17) % 1000,
                tags: ["north", "local", "zone_" + (i & 7)],
                meta: { platform: (i & 3) + 1, minute: i % 60 }
              });
            }
            const SEED_JSON = JSON.stringify(SEED);
            """,
            runs: 20
        ),
        JsonCase(
            id: "page-rows-40kb",
            seedSrc: """
            const SEED = [];
            for (let i = 0; i < 256; i++) {
              SEED.push({
                id: i,
                name: "station_entry_" + i + "_caltrain_express",
                active: (i & 1) === 0,
                score: (i * 17) % 1000,
                tags: ["north", "local", "zone_" + (i & 7)],
                meta: { platform: (i & 3) + 1, minute: i % 60 }
              });
            }
            const SEED_JSON = JSON.stringify(SEED);
            """,
            runs: 200
        ),
        JsonCase(
            id: "numbers-4k",
            seedSrc: """
            const SEED = [];
            for (let i = 0; i < 4096; i++) {
              if ((i & 3) === 0) SEED.push(i * 17 - 20000);
              else if ((i & 3) === 1) SEED.push(i * 0.125 + 0.5);
              else if ((i & 3) === 2) SEED.push((i % 97) * 3.14159265);
              else SEED.push(i);
            }
            const SEED_JSON = JSON.stringify(SEED);
            """,
            runs: 100
        ),
        JsonCase(
            id: "escaped-text-120kb",
            seedSrc: """
            const SEED = [];
            for (let i = 0; i < 1024; i++) {
              SEED.push({
                id: i,
                author: "user_" + (i & 31),
                body: "Line 1: \\"hello\\" from café \\u2014 item #" + i + "\\n\\tpath=C:\\\\tmp\\\\data_" + i + " 🚀"
              });
            }
            const SEED_JSON = JSON.stringify(SEED);
            """,
            runs: 100
        ),
    ]

    print("Plain JSON.parse & JSON.stringify Benchmarks on Chamois (median of 5 samples, all in ns)")
    print("| Workload | Bytes | JSON.parse | JSON.stringify |")
    print("| :------- | ----: | ---------: | -------------: |")

    for c in cases {
        let src = """
            \(c.seedSrc)
            const PARSED_OBJ = JSON.parse(SEED_JSON);
            function benchParse() {
              const p = JSON.parse(SEED_JSON);
              return p.length;
            }
            function benchStringify() {
              const s = JSON.stringify(PARSED_OBJ);
              return s.length;
            }
            """
        let bc = try JSCompiler.compile(src, moduleName: c.id)

        func measureOp(_ fnName: String) throws -> (ns: UInt64, jsonBytes: Int) {
            var samples: [UInt64] = []
            var jsonBytes = 0
            for _ in 0..<5 {
                let vm = JSVM(nurseryBytes: 4 * 1024 * 1024, oldSemiSpaceBytes: 32 * 1024 * 1024)
                let loaded = try vm.loadModule(bc)
                try vm.run(loaded)
                if jsonBytes == 0 {
                    jsonBytes = vm.readStringBytes(vm.getGlobal("SEED_JSON"))?.count ?? 0
                }
                let fnRoot = vm.pinRoot(vm.getGlobal(fnName))
                for _ in 0..<3 {
                    _ = try vm.call(vm.getRoot(fnRoot))
                }
                let t0 = DispatchTime.now().uptimeNanoseconds
                var last = JSValue.undefined
                for _ in 0..<c.runs {
                    last = try vm.call(vm.getRoot(fnRoot))
                }
                let dt = (DispatchTime.now().uptimeNanoseconds - t0) / UInt64(c.runs)
                precondition((last.asNumber ?? -1) > 0)
                vm.unpinRoot(fnRoot)
                samples.append(dt)
            }
            samples.sort()
            return (samples[samples.count / 2], jsonBytes)
        }

        let (parseNs, bytes) = try measureOp("benchParse")
        let (strNs, _) = try measureOp("benchStringify")
        print(String(format: "| %-18s | %6d | %14s | %14s |",
                     (c.id as NSString).utf8String!,
                     bytes,
                     (fmt(parseNs) as NSString).utf8String!,
                     (fmt(strNs) as NSString).utf8String!))
    }
}
