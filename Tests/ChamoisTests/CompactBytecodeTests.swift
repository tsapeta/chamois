import CChamoisABI
import Chamois
import Foundation
import Testing

@Suite("Compact .chbc v4 Bytecode")
struct CompactBytecodeTests {
    private static let sampleProgram = #"""
        "use strict";

        // Cover LOAD_IMM runs, object literals (SET_PROP c=1), assignments (SET_PROP c=0),
        // GET_PROP, GET_GLOBAL, SET_GLOBAL, CALL, CALL_METHOD, closures, upvalues,
        // try/catch/finally, SWITCH_INT, SWITCH_STR, classes, loops, and stack traces.
        function classifyInt(x) {
            switch (x) {
                case 0: return "zero";
                case 1: return "one";
                case 2: return "two";
                case 3: return "three";
                case 4: return "four";
                case 5: return "five";
                default: return "other:" + x;
            }
        }

        function classifyStr(s) {
            switch (s) {
                case "alpha": return 10;
                case "beta": return 20;
                case "gamma": return 30;
                case "delta": return 40;
                case "epsilon": return 50;
                case "zeta": return 60;
                default: return -1;
            }
        }

        class Counter {
            constructor(base, step) {
                this.base = base;
                this.step = step;
                this.total = 0;
            }
            add(n) {
                this.total += this.base + n * this.step;
                return this.total;
            }
        }

        function makeClosures(seed) {
            let a = seed;
            let b = seed + 1;
            const c = { x: a, y: b, z: seed * 2, label: "item_" + seed };
            const d = [a, b, seed * 3, 1.5, -2.25];
            return {
                step(k) {
                    a += k;
                    b -= 1;
                    c.x = a;
                    return c.x + b + d[2] + d.length;
                },
                info() {
                    return c.label + ":" + classifyInt(a % 7) + ":" + classifyStr(kStr(a % 6));
                }
            };
        }

        function kStr(i) {
            return ["alpha", "beta", "gamma", "delta", "epsilon", "zeta"][i] || "none";
        }

        function recursiveWarmCheck(depth) {
            if (depth <= 0) {
                try {
                    throw new Error("boom");
                } catch (e) {
                    return String(e.stack).includes("recursiveWarmCheck") ? 1 : 0;
                }
            }
            return recursiveWarmCheck(depth - 1) + 1;
        }

        function runAll() {
            const ctr = new Counter(10, 3);
            let sum = 0;
            for (let i = 0; i < 40; i++) {
                sum += ctr.add(i);
            }
            const cl = makeClosures(5);
            let clSum = 0;
            for (let i = 0; i < 12; i++) {
                clSum += cl.step(i);
            }
            const rec = recursiveWarmCheck(8);
            const sw = classifyInt(3) + "|" + classifyStr("epsilon") + "|" + classifyStr("miss");
            return [sum, clSum, cl.info(), rec, sw].join(" / ");
        }

        runAll();
        """#

    @Test("v4 compact serialization roundtrips bit-for-bit identical code across all opcodes")
    func bitExactRoundtrip() throws {
        let mod = try JSCompiler.compile(Self.sampleProgram, moduleName: "compact_roundtrip.js")
        let v4Bytes = mod.serialized()

        let rawCodeBytes = mod.functions.reduce(0) { $0 + $1.code.count * 4 }
        let v4Img = try v4Bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
        #expect(v4Img.isCompactCode)
        #expect(v4Img.totalCodeBytes < rawCodeBytes)
        let v4Ver = v4Bytes.withUnsafeBytes { BytecodeModule.serializedVersion($0) }
        #expect(v4Ver == BytecodeModule.fileVersion)

        let decodedV4 = try v4Bytes.withUnsafeBytes { try BytecodeModule(serialized: $0, verify: true) }
        #expect(decodedV4.functions.count == mod.functions.count)
        #expect(decodedV4.strings == mod.strings)
        #expect(decodedV4.atoms == mod.atoms)
        #expect(decodedV4.entryFunctionId == mod.entryFunctionId)
        for i in 0..<mod.functions.count {
            #expect(decodedV4.functions[i].code == mod.functions[i].code, "code mismatch in function \(i) (\(mod.functions[i].name))")
            #expect(decodedV4.functions[i].consts == mod.functions[i].consts)
            #expect(decodedV4.functions[i].numRegs == mod.functions[i].numRegs)
            #expect(decodedV4.functions[i].numICs == mod.functions[i].numICs)
            #expect(decodedV4.functions[i].closureBase == mod.functions[i].closureBase)
        }
        #expect(decodedV4.functionHashes() == mod.functionHashes())
    }

    @Test("v4 compact raw escape preserves non-sequential icIdx and wide operands bit-for-bit")
    func losslessRawEscapeRoundtrip() throws {
        // Synthetic bytecode exercising non-sequential icIdx, non-zero unused fields, and all LOAD_IMM runs.
        var words: [UInt32] = []
        // 35 consecutive LOAD_IMM undefined (tests 32-run split into 32 + 3)
        for r in 0..<35 {
            words.append(UInt32(CH_OP_LOAD_IMM.rawValue) | (UInt32(r) << 8) | (0 << 16))
        }
        // Single LOAD_IMM TDZ (kind 4)
        words.append(UInt32(CH_OP_LOAD_IMM.rawValue) | (40 << 8) | (4 << 16))
        // GET_PROP with sequential icIdx = 0 (compact)
        words.append(UInt32(CH_OP_GET_PROP.rawValue) | (1 << 8) | (2 << 16))
        words.append((0 << 16) | 7)
        // GET_PROP with NON-sequential icIdx = 5 (raw escape)
        words.append(UInt32(CH_OP_GET_PROP.rawValue) | (1 << 8) | (2 << 16))
        words.append((5 << 16) | 7)
        // SET_PROP define (c = 1) with sequential icIdx = 1 and atom >= 256
        words.append(UInt32(CH_OP_SET_PROP.rawValue) | (20 << 8) | (21 << 16) | (1 << 24))
        words.append((1 << 16) | 300)
        // Debugger NOP marker (a = CH_NOP_STATEMENT)
        words.append(UInt32(CH_OP_NOP.rawValue) | (UInt32(CH_NOP_STATEMENT) << 8))
        // Plain NOP + RET
        words.append(UInt32(CH_OP_NOP.rawValue))
        words.append(UInt32(CH_OP_RET.rawValue) | (1 << 8))

        var enc = [UInt8](repeating: 0, count: words.count * 5 + 1)
        let encLen = words.withUnsafeBufferPointer { src in
            enc.withUnsafeMutableBufferPointer { dst in
                chamois_chbc_encode_func(src.baseAddress!, UInt32(src.count), dst.baseAddress!, dst.count)
            }
        }
        #expect(encLen > 0 && encLen < words.count * 4)

        var dec = [UInt32](repeating: 0xDEAD_BEEF, count: words.count)
        let ok = enc.withUnsafeBufferPointer { src in
            dec.withUnsafeMutableBufferPointer { dst in
                chamois_chbc_decode_func(src.baseAddress!, encLen, dst.baseAddress!, UInt32(dst.count))
            }
        }
        #expect(ok == 1)
        #expect(dec == words)

        // Truncated input must return 0 cleanly.
        let badOk = enc.withUnsafeBufferPointer { src in
            dec.withUnsafeMutableBufferPointer { dst in
                chamois_chbc_decode_func(src.baseAddress!, encLen - 1, dst.baseAddress!, UInt32(dst.count))
            }
        }
        #expect(badOk == 0)
    }

    @Test("v4 MappedBytecodeImage executes identically across verified, trusted C-cold, JIT, fork, and .chsnap")
    func v4ExecutionModesAndSnapshots() throws {
        let mod = try JSCompiler.compile(Self.sampleProgram, moduleName: "compact_exec.js")
        let v4Bytes = mod.serialized()

        // Reference result from in-memory BytecodeModule
        let refVM = JSVM()
        let refLoaded = try refVM.loadModule(mod, sourceURL: "compact_exec.js")
        let expected = try #require(refVM.readString(try refVM.run(refLoaded)))

        // 1. Verified v4 mapped execution
        do {
            let vm = JSVM()
            let img = try v4Bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
            #expect(img.isCompactCode)
            let loaded = try vm.loadMappedModule(img, sourceURL: "compact_exec.js")
            let out = try #require(vm.readString(try vm.run(loaded)))
            #expect(out == expected)
        }

        // 2. Trusted v4 mapped execution (exercises pure-C ch_interp_materialize_cold_mapped decode!)
        do {
            var cfg = JSVMConfiguration()
            cfg.skipBytecodeChecksum = true
            let vm = JSVM(configuration: cfg)
            let img = try v4Bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }
            let loaded = try vm.loadMappedModule(img, sourceURL: "compact_exec.js")
            let out = try #require(vm.readString(try vm.run(loaded)))
            #expect(out == expected)

            // 3. VMCheckpoint fork + rollback from warmed compact v4 VM
            let cp = try vm.checkpoint()
            let forked = try cp.fork()
            let forkOut = try #require(forked.readString(try forked.evaluate("runAll();")))
            #expect(forkOut == expected)
            try vm.rollback(to: cp)
            let rbOut = try #require(vm.readString(try vm.evaluate("runAll();")))
            #expect(rbOut == expected)

            // 4. Disk .chsnap save + restore backed by v4 MappedBytecodeImage
            let snapData = try vm.serializeSnapshot()
            let restored = try JSVM(
                snapshotData: snapData,
                options: SnapshotLoadOptions(mappedModules: [img])
            )
            let snapOut = try #require(restored.readString(try restored.evaluate("runAll();")))
            #expect(snapOut == expected)
        }

        // 5. JIT + gcStress on v4 mapped image
        do {
            let vm = JSVM()
            vm.jitEnabled = true
            vm.jitThreshold = 2
            let img = try v4Bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
            let loaded = try vm.loadMappedModule(img, sourceURL: "compact_exec.js")
            let out = try #require(vm.readString(try vm.run(loaded)))
            #expect(out == expected)
        }

        // 6. loadSerializedModule & BytecodeModule(serialized:) roundtrip
        do {
            let vm = JSVM()
            let loaded = try v4Bytes.withUnsafeBytes { try vm.loadSerializedModule($0, sourceURL: "compact_exec.js") }
            let out = try #require(vm.readString(try vm.run(loaded)))
            #expect(out == expected)
            let decoded = try v4Bytes.withUnsafeBytes { try BytecodeModule(serialized: $0, verify: true) }
            #expect(decoded.functions.count == mod.functions.count)
        }
    }

    @Test("v4 cold-decode slabs reclaim to zero at quiescent boundaries and re-decode cleanly on demand")
    func coldSlabReclamationAndReDecode() throws {
        var lines = ["\"use strict\";", "let total = 0;"]
        for i in 0..<40 {
            lines.append("function coldFn\(i)(x) { const o = { a: x + \(i), b: \(i) }; return o.a + o.b; }")
        }
        lines.append("function warmFn(x) { let s = 0; for (let i = 0; i < 20; i++) s += x + i; return s; }")
        lines.append("for (let i = 0; i < 10; i++) total += warmFn(i);")
        for i in 0..<20 {
            lines.append("total += coldFn\(i)(1);")
        }
        lines.append("total;")
        let src = lines.joined(separator: "\n")
        let bc = try JSCompiler.compile(src, moduleName: "cold_reclaim.js")
        let bytes = bc.serialized() // default is now v4 compact

        for trusted in [false, true] {
            let cfg = JSVMConfiguration(skipBytecodeChecksum: trusted)
            let vm = JSVM(configuration: cfg)
            let img = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: !trusted) }
            #expect(img.isCompactCode)
            let loaded = try vm.loadMappedModule(img, sourceURL: "cold_reclaim.js")
            let first = try vm.run(loaded).asNumber
            #expect(first != nil && first! > 0)
            #expect(loaded.allocatedColdCodeBytes > 0)

            // Explicit reclamation drops all cold-tier dirty slabs back to 0 while keeping warm functions alive.
            vm.reclaimColdDecodedCode()
            #expect(loaded.allocatedColdCodeBytes == 0)

            // Re-calling previously reclaimed cold functions re-decodes cleanly and produces exact results.
            let r0 = try vm.evaluate("coldFn0(10) + coldFn19(10) + coldFn39(10) + warmFn(3);").asNumber
            #expect(r0 == 396.0)

            // collectMajorGC also reclaims cold slabs cleanly.
            try vm.collectMajorGC()
            #expect(loaded.allocatedColdCodeBytes == 0)
            let r1 = try vm.evaluate("coldFn5(2) + warmFn(1);").asNumber
            #expect(r1 == 222.0)
        }
    }

    @Test("v4 compact decoder safely rejects malformed, truncated, and fuzzed byte streams without OOB writes")
    func malformedAndFuzzedStreams() throws {
        let canary: UInt32 = 0xA5A5_5A5A
        var out = [UInt32](repeating: canary, count: 72)

        func runDecode(_ bytes: [UInt8], expectedWords: Int) -> Int32 {
            for i in 0..<out.count { out[i] = canary }
            let res: Int32 = bytes.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    let ptr = src.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
                    return chamois_chbc_decode_func(ptr, bytes.count, dst.baseAddress!, UInt32(expectedWords))
                }
            }
            for i in expectedWords..<out.count {
                #expect(out[i] == canary, "decoder wrote past expectedWords=\(expectedWords) at index \(i)")
            }
            return res
        }

        // 1. Adversarial LOAD_IMM_RUN with register overflow (startA=250, run=32 -> 282 > 256) must fail.
        #expect(runDecode([0x80, 250, 0x1F], expectedWords: 32) == 0)
        // 2. Empty stream with expectedWords > 0 must fail; expectedWords == 0 succeeds.
        #expect(runDecode([], expectedWords: 1) == 0)
        #expect(runDecode([], expectedWords: 0) == 1)
        // 3. Every single 1-byte tag 0x00..0xFF with expectedWords = 4 must never OOB.
        for tag in 0..<256 {
            _ = runDecode([UInt8(tag)], expectedWords: 4)
        }
        // 4. Deterministic 2,000-case fuzz across lengths 0..48 and expectedWords 1..64.
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextByte() -> UInt8 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        }
        for _ in 0..<2000 {
            let len = Int(nextByte()) % 49
            let exp = (Int(nextByte()) % 64) + 1
            var buf = [UInt8](repeating: 0, count: len)
            for j in 0..<len { buf[j] = nextByte() }
            _ = runDecode(buf, expectedWords: exp)
        }
    }

    @Test("v4 images with a function that is longer than the file throw an error before they allocate its code")
    func codeLengthPastTheFile() throws {
        var bytes = try JSCompiler.compile("function f() { return 1; } f();", moduleName: "damaged.js").serialized()
        let functionTable = Int(bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 48, as: UInt64.self) })
        // The low half of the second word of a small descriptor is the number of instructions.
        for function in 0..<2 {
            let field = functionTable + function * 16 + 4
            bytes[field] = 0xFF
            bytes[field + 1] = 0xFF
        }
        for trusted in [false, true] {
            let image = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }
            #expect(throws: BytecodeFileError.self) { try image.materializeBytecodeModule(verify: false) }
            let vm = JSVM(configuration: JSVMConfiguration(skipBytecodeChecksum: trusted))
            #expect(throws: (any Error).self) { try vm.run(vm.loadMappedModule(image, sourceURL: "damaged.js")) }
        }
    }

    @Test("v4 default mapped image supports debugStatements and breakpoint resolution")
    func v4DebugStatementsAndBreakpoints() throws {
        let src = """
            function alpha(x) {
                const y = x + 1;
                return y * 2;
            }
            alpha(21);
            """
        let bc = try JSCompiler.compile(src, moduleName: "dbg_v4.js", debugStatements: true)
        let bytes = bc.serialized()
        #expect(bytes.withUnsafeBytes { BytecodeModule.serializedVersion($0) } == BytecodeModule.fileVersion)

        let vm = JSVM()
        let img = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0) }
        #expect(img.isCompactCode)
        let loaded = try vm.loadMappedModule(img, sourceURL: "dbg_v4.js")
        let locs = vm.resolveBreakpointLocations(url: "dbg_v4.js", lineNumber: 1)
        #expect(!locs.isEmpty)
        let out = try vm.run(loaded).asNumber
        #expect(out == 44)
    }
}
