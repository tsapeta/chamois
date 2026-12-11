import Chamois
import CChamoisABI
import Foundation
import Testing

/// React Native bundle startup benchmarks measuring `.chbc` v2 zero-copy `mmap(2)` loading,
/// lazy per-function IC/code/string/atom allocation, and startup execution against full decode.
extension ChamoisBenchmarks {
    @Test("startup: RN-scale 4,000-function .chbc v2 mmap load + 5% boot vs full decode")
    func rnScaleBundleStartup() async throws {
        // Synthesize a realistic RN-scale bundle (~4,000 functions, 8,000+ strings including large
        // literals, 4,000+ unique property atoms, ~52,000 ICs) where startup runs 5% (200 functions).
        let longChunk = String(repeating: "react_native_bundle_component_template_payload_", count: 4) // 188 bytes
        var lines: [String] = []
        lines.reserveCapacity(4_050)
        lines.append("var __mods = []; function __d(fn, id) { __mods[id] = fn; }")
        for i in 0..<4_000 {
            lines.append(
                """
                __d(function mod_\(i)(env) {
                    var label = "mod_label_\(i)";
                    var tpl = "\(longChunk)\(i)";
                    var v = (env.seed || 1) + \(i) + (typeof label === "string" ? 1 : 0);
                    env.k_\(i) = v + tpl.length;
                    return env.k_\(i) + (env.bias || 0);
                }, \(i));
                """
            )
        }
        lines.append(
            """
            function bootApp() {
                var env = { seed: 3, bias: 2 };
                var sum = 0;
                for (var i = 0; i < 200; i++) {
                    sum += __mods[i](env);
                }
                return sum;
            }
            bootApp();
            """
        )
        let source = lines.joined(separator: "\n")
        let compiled = try JSCompiler.compile(source, moduleName: "rn_bundle.js")
        let chbcBytes = compiled.serialized()

        var eagerICCount = 0
        for fn in compiled.functions { eagerICCount += Int(fn.numICs) }
        let eagerICBytes = eagerICCount * MemoryLayout<ChPic4>.stride

        let tmpPath = NSTemporaryDirectory() + "chamois_bench_rn_\(UUID().uuidString).chbc"
        try Data(chbcBytes).write(to: URL(fileURLWithPath: tmpPath))
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }

        let refVm = JSVM()
        let refLoaded = try refVm.loadBytecodeFile(path: tmpPath)
        let expected = try refVm.run(refLoaded).asNumber!

        try await benchmarkCase {
            // 1. Old-style full decode + verify into BytecodeModule (Swift arrays + full verify,
            //    not even counting JSVM.loadModule copying/string-interning/IC allocation).
            try benchmark("startup/chbc-full-decode-and-verify", samples: 5) { iterations in
                for _ in 0..<iterations {
                    let mod = try chbcBytes.withUnsafeBytes { try BytecodeModule(serialized: $0, verify: true) }
                    #expect(mod.functions.count == compiled.functions.count)
                }
            }

            // 2. Pure zero-copy mmap load (isolated from JSVM init, with full 4-way C checksum)
            try benchmark("startup/chbc-v2-mmap-load (checksum=on)", samples: 7) { iterations in
                let vm = JSVM()
                for _ in 0..<iterations {
                    let loaded = try vm.loadBytecodeFile(path: tmpPath, verifyChecksum: true)
                    #expect(loaded.allocatedICBytes == 0)
                }
            }

            // 3. Pure zero-copy mmap load (isolated from JSVM init, verifyChecksum=false for code-signed bundles)
            try benchmark("startup/chbc-v2-mmap-load (checksum=off)", samples: 7) { iterations in
                let vm = JSVM()
                for _ in 0..<iterations {
                    let loaded = try vm.loadBytecodeFile(path: tmpPath, verifyChecksum: false)
                    #expect(loaded.allocatedICBytes == 0)
                }
            }

            // 4. End-to-end: fresh JSVM + mmap load + bootApp() running 5% of bundle (200/4,000 functions)
            var lastLoaded: LoadedModule?
            try benchmark("startup/chbc-v2-vm+mmap-load+boot-5% (checksum=on)", samples: 7) { iterations in
                for _ in 0..<iterations {
                    let vm = JSVM()
                    let loaded = try vm.loadBytecodeFile(path: tmpPath, verifyChecksum: true)
                    let out = try vm.run(loaded)
                    #expect(out.asNumber == expected)
                    lastLoaded = loaded
                }
            }

            try benchmark("startup/chbc-v2-vm+mmap-load+boot-5% (checksum=off)", samples: 7) { iterations in
                for _ in 0..<iterations {
                    let vm = JSVM()
                    let loaded = try vm.loadBytecodeFile(path: tmpPath, verifyChecksum: false)
                    let out = try vm.run(loaded)
                    #expect(out.asNumber == expected)
                }
            }

            if let loaded = lastLoaded {
                print(
                    "[benchmark] startup/footprint: file=\(chbcBytes.count) B, "
                        + "funcs=\(loaded.preparedFunctionCount)/\(loaded.functionCount) prepared, "
                        + "ICs=\(loaded.allocatedICBytes) B (vs \(eagerICBytes) B eager), "
                        + "codeSlabs=\(loaded.allocatedCodeBytes) B, "
                        + "strings=\(loaded.materializedStringCount)/\(loaded.stringCount), "
                        + "atoms=\(loaded.internedAtomCount)/\(loaded.atomCount)"
                )
            }
        }
    }
}
