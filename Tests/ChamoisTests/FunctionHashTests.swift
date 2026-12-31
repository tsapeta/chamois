import CChamoisABI
import Foundation
import Testing
@testable import ChamoisCompile
@testable import ChamoisCore
@testable import ChamoisVM

// The hash of each function in a `.chbc` file (LLP 0004#function-hashes).
@Suite("Function Hashes")
struct FunctionHashTests {
    /// The hashes of the functions of `source` by name.
    private func hashes(_ source: String, debugStatements: Bool = false) throws -> [String: UInt64] {
        let module = try JSCompiler.compile(source, moduleName: "main.js", debugStatements: debugStatements)
        let named = zip(module.functions.map(\.name), module.functionHashes()).filter { $0.0 != "<anonymous>" }
        return Dictionary(uniqueKeysWithValues: named)
    }

    private static let program = """
        function numbers(a, b) { switch (a) { case 1: return 1; case 2: return b; case 3: return 2.5; case 4: return 4; case 5: return 0; } return a + b * 1.25; }
        function names(o) { o.first = o.second; o.third(o.fourth); return globalName; }
        function texts(s) { switch (s) { case "a": return 1; case "b": return "text"; case "c": return 3; case "d": return 4; case "e": return 5; } return `x${s}` + "end"; }
        function literals() { return [{ k: 1, s: "s", d: 1.5, n: null }, [1, "two", 3.5, true], [1.5, 2.5, 3.5], tag`a${1}b`]; }
        function closures(x) { const f = a => a + x, g = function named() { return x; }; return [f, g]; }
        """

    @Test("a hash does not depend on the rest of the module")
    func independent() throws {
        let base = try hashes(Self.program)
        #expect(base.count == 8 && Set(base.values).count == 8 && !base.values.contains(0))
        // More functions, names, strings, and literals before and after, which move all indexes.
        let other = """
            function other1(q) { q.zero = "zero"; q.one("one", 0.125); return [{ zz: "yy", xx: 7.5 }, ["ww", 9], [0.5, 0.25], () => q, () => q.m]; }
            var v1 = tag`other`;
            """
        for source in [other + "\n" + Self.program, Self.program + "\n" + other, Self.program.split(separator: "\n").reversed().joined(separator: "\n")] {
            let changed = try hashes(source)
            for (name, hash) in base where name != "main.js" {
                #expect(changed[name] == hash, "\(name)")
            }
            #expect(changed["main.js"] != base["main.js"])
        }
    }

    @Test("each change of a function changes its hash")
    func changes() throws {
        let base = try hashes(Self.program)
        let changes: [(from: String, to: String, function: String)] = [
            ("case 3: return 2.5", "case 3: return 2.25", "numbers"),
            ("case 1: return 1", "case 6: return 1", "numbers"),
            ("b * 1.25", "b / 1.25", "numbers"),
            ("numbers(a, b)", "numbers(a, b, c)", "numbers"),
            ("numbers(a, b)", "numbers(a, b = 1)", "numbers"),
            ("o.second", "o.secund", "names"),
            ("o.first", "o.firsd", "names"),
            ("o.third(", "o.thirt(", "names"),
            ("globalName", "globalNama", "names"),
            (#"case "b""#, #"case "f""#, "texts"),
            (#"return "text""#, #"return "tekst""#, "texts"),
            (#""end""#, #""and""#, "texts"),
            ("k: 1", "l: 1", "literals"),
            ("k: 1", "k: 2", "literals"),
            (#"s: "s""#, #"s: "t""#, "literals"),
            ("d: 1.5", "d: 1.75", "literals"),
            ("n: null", "n: false", "literals"),
            (#""two""#, #""too""#, "literals"),
            ("3.5, true", "3.25, true", "literals"),
            ("2.5, 3.5]", "2.5, 3.75]", "literals"),
            ("tag`a", "tag`b", "literals"),
            ("x) { const f", "x) { 'use strict'; const f", "closures"),
        ]
        for change in changes {
            let source = Self.program.replacingOccurrences(of: change.from, with: change.to)
            #expect(source != Self.program)
            let changed = try hashes(source)
            let different = Set(base.keys.filter { base[$0] != changed[$0] })
            // A function with "use strict" makes strict closures, and the parameters and flags of a
            // function are in the hash of the function that creates it.
            var expected: Set = [change.function]
            if change.function == "closures" { expected.formUnion(["f", "named", "main.js"]) }
            if change.from.hasPrefix("numbers(") { expected.insert("main.js") }
            #expect(different == expected, "\(change)")
        }
        // The function that makes a closure depends on the kind and on the captured variables of the
        // closure, not on its code.
        let code = try hashes(Self.program.replacingOccurrences(of: "a => a + x", with: "a => a - x"))
        #expect(code["f"] != base["f"] && code["closures"] == base["closures"])
        for form in ["(a, b) => a + x", "function (a) { return a + x; }", "a => a + 1", "async a => a + x"] {
            let changed = try hashes(Self.program.replacingOccurrences(of: "a => a + x", with: form))
            #expect(changed["closures"] != base["closures"], "\(form)")
        }
    }

    @Test("names, comments, and lines do not change a hash")
    func namesAndPositions() throws {
        let a = try JSCompiler.compile("function first(a) { return a + 1; } var o = { m(b) { return b.x; } };", moduleName: "main.js")
        let b = try JSCompiler.compile("\n\n// text\nfunction second(q) {\n  return q + 1;\n}\nvar p;\nvar o = { n(c) { /* text */ return c.x; } };", moduleName: "main.js")
        let hashesA = a.functionHashes(), hashesB = b.functionHashes()
        func hash(_ module: BytecodeModule, _ hashes: [UInt64], _ name: String) -> UInt64? {
            module.functions.firstIndex { $0.name == name }.map { hashes[$0] }
        }
        #expect(hash(a, hashesA, "first") == hash(b, hashesB, "second") && hash(a, hashesA, "first") != nil)
        #expect(hash(a, hashesA, "m") == hash(b, hashesB, "n") && hash(a, hashesA, "m") != nil)
        #expect(a.withoutSourcePositions().functionHashes() == hashesA)
        // Code for the debugger has other instructions.
        let debug = try JSCompiler.compile("function first(a) { return a + 1; }", moduleName: "main.js", debugStatements: true)
        #expect(hash(debug, debug.functionHashes(), "first") != hash(a, hashesA, "first"))
    }

    @Test("the section of a .chbc file", arguments: [false, true])
    func section(debug: Bool) throws {
        let module = try JSCompiler.compile(Self.program, moduleName: "main.js", debugStatements: debug)
        let hashes = module.functionHashes()
        var data = module.serialized()
        func image(verifyChecksum: Bool = true) throws -> MappedBytecodeImage {
            try data.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: verifyChecksum) }
        }
        let mapped = try image()
        let stored = try #require(mapped.functionHashesPtr)
        #expect(Array(UnsafeBufferPointer(start: stored, count: mapped.functionCount)) == hashes)
        #expect(mapped.hasDebugLocals == debug)
        // A module that was read from a file has the same hashes and gives the same file.
        let read = try mapped.materializeBytecodeModule()
        #expect(read.functionHashes() == hashes)
        #expect(read.serialized() == data)

        // The writer can leave the section out. All other bytes are the same, except the checksum.
        let small = module.serialized(functionHashes: [])
        #expect(small.count == data.count - hashes.count * 8 - 16)
        #expect(small.dropLast(8).elementsEqual(data.prefix(small.count - 8)))
        let smallImage = try small.withUnsafeBytes { try MappedBytecodeImage(copying: $0) }
        #expect(smallImage.functionHashesPtr == nil && smallImage.hasDebugLocals == debug)
        #expect(try smallImage.materializeBytecodeModule().serialized() == data)

        // A reader that does not find the section, or finds a section of a different size, works without it.
        let offset = data.count - 8 - hashes.count * 8 - 16
        #expect(data[offset..<offset + 8].elementsEqual("CHBCFNH\u{1}".utf8))
        for byte in [offset, offset + 8] {
            data[byte] ^= 1
            let damaged = try image(verifyChecksum: false)
            #expect(damaged.functionHashesPtr == nil && damaged.functionCount == hashes.count)
            #expect(throws: BytecodeFileError.checksumMismatch) { try image() }
            data[byte] ^= 1
        }
    }

    @Test("functions without code have no hash")
    func functionsWithoutHash() throws {
        let lazy = try JSCompiler.compile("function later() { return 1; }\nvar now = () => 2;", moduleName: "main.js", lazy: true)
        for (fn, hash) in zip(lazy.functions, lazy.functionHashes()) {
            #expect((hash == 0) == (fn.lazyDesc != nil), "\(fn.name)")
        }
        #expect(lazy.functions.contains { $0.lazyDesc != nil })

        // Operands that point outside the tables.
        let bad: [UInt32] = [
            Insn.abx(CH_OP_LOAD_STR, bx: 9), Insn.abx(CH_OP_NEW_CLOSURE, bx: 9), Insn.abx(CH_OP_NEW_OBJ_BUF, bx: 9), Insn.abx(CH_OP_NEW_ARR_BUF, bx: 9),
            Insn.abc(CH_OP_GET_PROP), Insn.abx(CH_OP_SWITCH_INT, bx: 9), Insn.abx(CH_OP_SWITCH_STR, bx: 40), Insn.abx(CH_OP_SWITCH_STR, bx: 4),
        ]
        let functions = bad.map { FunctionBytecode(name: "f", numRegs: 1, numParams: 0, numUpvalues: 0, numICs: 0, code: [$0], consts: []) }
        #expect(BytecodeModule(functions: functions, strings: [], atoms: []).functionHashes() == Array(repeating: 0, count: bad.count))
    }
}
