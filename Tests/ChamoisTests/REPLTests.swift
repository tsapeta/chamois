import Chamois
import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#endif

@Suite("Interactive REPL, Time-Travel Checkpoints, Disassembler, and Inline Benchmarks")
struct REPLTests {
    private func runREPLPiped(
        _ cli: URL,
        commands: [String],
        args: [String] = ["repl"],
        cwd: URL? = nil
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = cli
        proc.arguments = args
        if let cwd { proc.currentDirectoryURL = cwd }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        let payload = commands.joined(separator: "\n") + "\n"
        inPipe.fileHandleForWriting.write(Data(payload.utf8))
        inPipe.fileHandleForWriting.closeFile()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        return (
            proc.terminationStatus,
            String(decoding: outData, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n"),
            String(decoding: errData, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        )
    }

    @Test("REPL /commands, legacy .aliases, regex-literal safety, .save, /bc, /bench, and syntax error carets")
    func testREPLCommandsAndSuperpowers() throws {
        let cli = try #require(ChamoisTests.builtChamoisCLIURL())
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois_repl_\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let saveFile = tmp.appendingPathComponent("session.ts")

        let res = try runREPLPiped(cli, commands: [
            "let count = 10",
            "count += 5",
            "/snap base",
            "count = 999",
            "/undo",
            "count",
            "count = 777",
            "/snaps",
            "/restore base",
            "count",
            // Regex literals starting with `/` must still evaluate as normal JavaScript
            "/help/.test('help')",
            "/hello world/i.test('Hello World')",
            "/^\\d+$/.test('42')",
            "/ts",
            "/bc function add(a: number, b: number): number { return a + b; }",
            "/bench let s = 0; for (let i = 0; i < 150; i++) s += i; return s;",
            "count",
            "const bad = @;",
            "/save \(saveFile.path)",
            // Silent Node-compat dot alias still works
            ".stats",
            "/exit",
        ], cwd: tmp)

        #expect(res.exitCode == 0)
        // Checkpoint capture, undo rollback, snaps listing, and named restore
        #expect(res.stdout.contains("Saved checkpoint 'base'"))
        #expect(res.stdout.contains("Rewound 1 step"))
        #expect(res.stdout.contains("Saved checkpoints:"))
        #expect(res.stdout.contains("Restored checkpoint 'base'"))
        #expect(res.stdout.contains("\n15\n"))
        // All 3 regex literals evaluated to true
        let trueCount = res.stdout.components(separatedBy: "\ntrue\n").count - 1
        #expect(trueCount >= 2) // 3 consecutive `true` lines produce 2+ matches (overlapping newlines)
        #expect(res.stdout.contains("true\ntrue\ntrue"))
        // TypeScript /bc disassembly shows function signature and ADD opcode
        #expect(res.stdout.contains("TypeScript mode: on"))
        #expect(res.stdout.contains("fn #1 add : (number, number) -> number"))
        #expect(res.stdout.contains("ADD"))
        // Inline /bench runs calibrated tiers and reports Result: 11175
        #expect(res.stdout.contains("Benchmark (median of 7 calibrated runs, all times in ns)"))
        #expect(res.stdout.contains("Interpreter"))
        #expect(res.stdout.contains("Result: 11175"))
        // Error caret on stderr for `const bad = @;`
        #expect(res.stderr.contains("const bad = @;"))
        #expect(res.stderr.contains("^"))
        #expect(res.stderr.contains("SyntaxError"))
        // /save keeps transcript synced with /undo and /restore (no `count = 999` or `count = 777`)
        let saved = try String(contentsOf: saveFile, encoding: .utf8)
        #expect(saved.contains("let count = 10"))
        #expect(saved.contains("count += 5"))
        #expect(!saved.contains("count = 999"))
        #expect(!saved.contains("count = 777"))
        // Legacy `.stats` alias reports checkpoints
        #expect(res.stdout.contains("Checkpoints: 1 saved"))
    }

    @Test("REPL multi-line blocks, bare object literals, top-level await, and /reset")
    func testREPLMultilineObjectAndAwait() throws {
        let cli = try #require(ChamoisTests.builtChamoisCLIURL())
        let res = try runREPLPiped(cli, commands: [
            "{ a: 1, b: 2 }",
            "function mul(x, y) {",
            "  return x * y;",
            "}",
            "mul(6, 7)",
            "await Promise.resolve(123)",
            "/reset",
            "typeof mul",
            "/exit",
        ])

        #expect(res.exitCode == 0)
        #expect(res.stderr.isEmpty)
        #expect(res.stdout.contains("{ a: 1, b: 2 }"))
        #expect(res.stdout.contains("42"))
        #expect(res.stdout.contains("123"))
        #expect(res.stdout.contains("VM context cleared."))
        #expect(res.stdout.contains("'undefined'"))
    }

    @Test("REPL require(), require.resolve(), and top-level static import (ESM, CJS, JSON, node:*, TS type erasure, and checkpoint rollback)")
    func testREPLRequireAndStaticImport() throws {
        let cli = try #require(ChamoisTests.builtChamoisCLIURL())
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois_repl_mod_\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        try """
        module.exports = { answer: 42, greet(name) { return "hi " + name; } };
        """.write(to: tmp.appendingPathComponent("helper.cjs"), atomically: false, encoding: .utf8)

        try """
        {"version": 5, "ok": true}
        """.write(to: tmp.appendingPathComponent("data.json"), atomically: false, encoding: .utf8)

        try """
        export type HelperType = { n: number };
        export function double(n: number): number { return n * 2; }
        export function triple(n: number): number { return n * 3; }
        export default "default-ts-export";
        """.write(to: tmp.appendingPathComponent("mod.ts"), atomically: false, encoding: .utf8)

        try """
        globalThis.__sideEffectLoaded = "ran";
        """.write(to: tmp.appendingPathComponent("side.js"), atomically: false, encoding: .utf8)

        let res = try runREPLPiped(cli, commands: [
            // 1. CommonJS require() + require.resolve() + node:* + JSON
            "const p = require('node:path'); p.join('a', 'b')",
            "require('./helper.cjs').greet('chamois')",
            "require.resolve('./helper.cjs').endsWith('helper.cjs')",
            "require('./data.json').version",
            // 2. Checkpoint before static imports so we can test rollback + re-import safety
            "/snap before_imports",
            // 3. Default, named, aliased, namespace, combined, TS type-only, side-effect, and multi-line imports
            "import pathMod from 'node:path'",
            "pathMod.basename('/tmp/demo.ts')",
            "import { join as pjoin } from 'node:path'",
            "pjoin('x', 'y')",
            "import * as modNS from './mod.ts'",
            "modNS.double(21)",
            "/ts",
            "import type { HelperType } from './mod.ts'",
            "import defVal, { double as dbl, type HelperType } from './mod.ts'",
            "defVal + ':' + dbl(5)",
            "import './side.js'",
            "globalThis.__sideEffectLoaded",
            "import {",
            "  triple,",
            "} from './mod.ts'",
            "triple(7)",
            // Trailing expression after static import on same line
            "import { double as d2 } from './mod.ts'; d2(9)",
            // Missing named export throws a clean SyntaxError
            "import { doesNotExist } from './mod.ts'",
            // Rollback past imports, then re-import cleanly (no stale HostRoot in module loader)
            "/restore before_imports",
            "typeof pathMod",
            "import { triple as t2 } from './mod.ts'",
            "t2(4)",
            "require('./helper.cjs').answer",
            "/exit",
        ], cwd: tmp)

        #expect(res.exitCode == 0)
        #expect(res.stdout.contains("'a/b'") || res.stdout.contains("'a\\\\b'"))
        #expect(res.stdout.contains("'hi chamois'"))
        #expect(res.stdout.contains("true"))
        #expect(res.stdout.contains("\n5\n"))
        #expect(res.stdout.contains("'demo.ts'"))
        #expect(res.stdout.contains("'x/y'") || res.stdout.contains("'x\\\\y'"))
        #expect(res.stdout.contains("\n42\n"))
        #expect(res.stdout.contains("'default-ts-export:10'"))
        #expect(res.stdout.contains("'ran'"))
        #expect(res.stdout.contains("\n21\n"))
        #expect(res.stdout.contains("\n18\n"))
        #expect(res.stderr.contains("does not provide an export named doesNotExist")
            || res.stderr.contains("does not provide an export named"))
        #expect(res.stdout.contains("'undefined'"))
        #expect(res.stdout.contains("\n12\n"))
        #expect(res.stdout.contains("Restored checkpoint 'before_imports'"))
    }

    #if os(macOS)
    @Test("Interactive PTY REPL: top header, instant / palette, regex auto-dismiss, live preview rollback, Tab popup, multi-line, ghost accept, and Ctrl+R")
    func testInteractivePTYREPL() throws {
        let cli = try #require(ChamoisTests.builtChamoisCLIURL())
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory.appendingPathComponent("chamois_pty_home_\(UUID().uuidString)")
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fakeHome) }

        var master: Int32 = -1
        var slave: Int32 = -1
        var ws = winsize(ws_row: 30, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            Issue.record("openpty failed")
            return
        }
        defer {
            if master >= 0 { close(master) }
        }

        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        let proc = Process()
        proc.executableURL = cli
        proc.arguments = ["repl"]
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["HOME"] = fakeHome.path
        env.removeValue(forKey: "NO_COLOR")
        proc.environment = env
        proc.standardInput = slaveHandle
        proc.standardOutput = slaveHandle
        proc.standardError = slaveHandle

        try proc.run()
        try slaveHandle.close()

        func readUntil(contains needles: [String], timeoutMs: Int32 = 60_000) -> String {
            var collected: [UInt8] = []
            var buf = [UInt8](repeating: 0, count: 8192)
            let deadline = ChamoisPlatform.monotonicNanoseconds() &+ UInt64(timeoutMs) * 1_000_000
            while ChamoisPlatform.monotonicNanoseconds() < deadline {
                let text = String(decoding: collected, as: UTF8.self)
                if !needles.isEmpty && needles.allSatisfy({ text.contains($0) }) {
                    // Drain any trailing escape bytes from the same render burst.
                    var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
                    if poll(&pfd, 1, 20) > 0 {
                        let n = read(master, &buf, buf.count)
                        if n > 0 {
                            collected.append(contentsOf: buf[0..<n])
                            continue
                        }
                    }
                    return text
                }
                var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
                let rc = poll(&pfd, 1, 40)
                if rc > 0 {
                    let n = read(master, &buf, buf.count)
                    if n > 0 {
                        collected.append(contentsOf: buf[0..<n])
                    } else {
                        break
                    }
                } else if needles.isEmpty && !collected.isEmpty {
                    break
                }
            }
            return String(decoding: collected, as: UTF8.self)
        }

        func send(_ s: String, waitFor needles: [String] = [], timeoutMs: Int32 = 60_000) -> String {
            let bytes = Array(s.utf8)
            bytes.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    _ = write(master, base, raw.count)
                }
            }
            if needles.isEmpty {
                ChamoisPlatform.sleepMicroseconds(120_000)
                return readUntil(contains: [], timeoutMs: 250)
            }
            return readUntil(contains: needles, timeoutMs: timeoutMs)
        }

        let banner = readUntil(contains: ["Chamois v", "JavaScript", "Interpreter", "/ commands", ">\u{1B}[0m "], timeoutMs: 60_000)
        #expect(banner.contains("Chamois v"))
        #expect(banner.contains("JavaScript"))
        #expect(banner.contains("Interpreter"))
        #expect(banner.contains("\u{2500}\u{2500}"))
        #expect(banner.contains("/ commands"))
        // Pinned top header sets DECSTBM scroll region starting at row 3 (`\e[3;30r`)
        #expect(banner.contains("\u{1B}[3;30r"))
        if let titleRange = banner.range(of: "JavaScript"),
           let ruleRange = banner.range(of: "\u{2500}\u{2500}"),
           let promptRange = banner.range(of: ">\u{1B}[0m ") {
            #expect(titleRange.lowerBound < ruleRange.lowerBound)
            #expect(ruleRange.lowerBound < promptRange.lowerBound)
        }

        // 0. Toggling `/ts` updates the pinned top headline in place to `TypeScript`
        let tsOut = send("/ts\r", waitFor: ["TypeScript mode:", "\u{1B}[1;1H", "TypeScript"])
        #expect(tsOut.contains("TypeScript mode:"))
        #expect(tsOut.contains("\u{1B}[1;1H"))
        #expect(tsOut.contains("TypeScript"))
        _ = send("/ts\r", waitFor: ["TypeScript mode:"])

        // 1. Instant `/` command palette auto-opens without Tab; `/hel` + Enter runs `/help` in one Enter
        let slashOut = send("/", waitFor: ["[cmd]", "/bench"])
        #expect(slashOut.contains("[cmd]"))
        #expect(slashOut.contains("/bench"))
        let helpRun = send("hel\r", waitFor: ["Time-Travel Checkpoints"])
        #expect(helpRun.contains("Time-Travel Checkpoints"))

        // 2. Typing a JS regex literal `/foo/g.test('foo')` auto-dismisses the `/` palette and evaluates to true
        let regexRun = send("/foo/g.test('foo')\r", waitFor: ["true"])
        #expect(regexRun.contains("true"))

        // 3. Live DevTools-style preview BEFORE pressing Enter
        let prevOut = send("21 * 2", waitFor: ["=>", "42"])
        #expect(prevOut.contains("=>"))
        #expect(prevOut.contains("42"))
        let evalOut = send("\r", waitFor: ["42", ")"])
        #expect(evalOut.contains("42"))
        #expect(!evalOut.contains(" us)"))
        #expect(evalOut.contains("ns)") || evalOut.contains("μs)") || evalOut.contains("ms)"))

        // 4. Interactive Tab completion popup (`[fn]` + `sqrt`) and rapid Esc + Ctrl+U
        let tabOut = send("Math.s\t", waitFor: ["[fn]", "sqrt"])
        #expect(tabOut.contains("[fn]"))
        #expect(tabOut.contains("sqrt"))
        _ = send("\u{1B}\u{15}")

        // 5. Multi-line auto-indent + auto-dedent `}` + live preview on `sq(9)`
        _ = send("function sq(n) {\r")
        _ = send("return n * n;\r")
        _ = send("}\r", waitFor: ["undefined"])
        let sqPrev = send("sq(9)", waitFor: ["=>", "81"])
        #expect(sqPrev.contains("=>"))
        #expect(sqPrev.contains("81"))
        let sqEval = send("\r", waitFor: ["81"])
        #expect(sqEval.contains("81"))

        // 6. Fish-style ghost autosuggestion (`sq(` -> `9)`) accepted via Right arrow
        let ghostOut = send("sq(", waitFor: ["9)"])
        #expect(ghostOut.contains("9)"))
        let ghostEval = send("\u{1B}[C\r", waitFor: ["81"])
        #expect(ghostEval.contains("81"))

        // 7. Ctrl+R reverse history search for `21` -> Enter evaluates `21 * 2` -> 42
        let searchOut = send("\u{12}21", waitFor: ["search:", "21 * 2"])
        #expect(searchOut.contains("search:"))
        #expect(searchOut.contains("21 * 2"))
        let searchRun = send("\r", waitFor: ["42"])
        #expect(searchRun.contains("42"))

        // 8. Speculative preview rollback isolation: mutating function preview MUST NOT leak state
        _ = send("let counter = 0\r", waitFor: ["undefined"])
        _ = send("function bump() { return ++counter; }\r", waitFor: ["undefined"])
        let bumpPrev = send("bump()", waitFor: ["=>", "1"])
        #expect(bumpPrev.contains("=>"))
        #expect(bumpPrev.contains("1"))
        _ = send("\u{15}") // Ctrl+U without submitting
        let checkCounter = send("counter\r", waitFor: ["\u{1B}[33m0\u{1B}[0m"])
        #expect(checkCounter.contains("\u{1B}[33m0\u{1B}[0m"))

        // 9. Clean Ctrl+D exit
        _ = send("\u{04}")
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
    }
    #endif

    @Test("Small in-memory modules cap code/IC slabs and prepareEntry warms before run")
    func testSmallModuleSlabsAndPrepareEntry() throws {
        let vm = JSVM()
        let addBC = try JSCompiler.compile("21 + 37", moduleName: "<repl:1>")
        let addLoaded = try vm.loadModule(addBC, sourceURL: "<repl:1>")
        #expect(addLoaded.allocatedCodeBytes == 0)
        #expect(addLoaded.allocatedICBytes == 0)
        try vm.prepareEntry(addLoaded)
        #expect(addLoaded.preparedFunctionCount == 1)
        #expect(addLoaded.allocatedCodeBytes > 0 && addLoaded.allocatedCodeBytes < 1024)
        #expect(addLoaded.allocatedICBytes == 0)
        let addRes = try vm.run(addLoaded)
        #expect(addRes.asNumber == 58)

        let propBC = try JSCompiler.compile("const o = { a: 41 }; o.a + 1", moduleName: "<repl:2>")
        let propLoaded = try vm.loadModule(propBC, sourceURL: "<repl:2>")
        try vm.prepareEntry(propLoaded)
        #expect(propLoaded.allocatedCodeBytes > 0 && propLoaded.allocatedCodeBytes < 1024)
        #expect(propLoaded.allocatedICBytes > 0 && propLoaded.allocatedICBytes < 1024)
        let propRes = try vm.run(propLoaded)
        #expect(propRes.asNumber == 42)
    }

    @Test("REPL /fuel command sets, replenishes, enforces, and clears per-eval fuel budgets")
    func testREPLFuelCommand() throws {
        let cli = try #require(ChamoisTests.builtChamoisCLIURL())
        let res = try runREPLPiped(cli, commands: [
            "/fuel",
            "/fuel 2000",
            "/stats",
            "while (true) {}",
            "21 + 37",
            "/fuel",
            "/fuel 1.5k",
            "/fuel badvalue",
            "/fuel off",
            "let s = 0; for (let i = 0; i < 5000; i++) s += i; s",
            "/exit",
        ])

        #expect(res.exitCode == 0)
        #expect(res.stdout.contains("Fuel limit: unlimited"))
        #expect(res.stdout.contains("Fuel limit: 2,000 ticks / eval"))
        #expect(res.stdout.contains("Fuel limit:  2,000 ticks / eval"))
        #expect(res.stderr.contains("OutOfFuel"))
        #expect(res.stdout.contains("58"))
        #expect(res.stdout.contains("Fuel limit: 1,500 ticks / eval"))
        #expect(res.stderr.contains("Usage: /fuel <n|10k|1m|off>"))
        #expect(res.stdout.contains("Fuel limit: off (unlimited)"))
        #expect(res.stdout.contains("12497500"))
    }

    @Test("REPL /heap-limit enforces managed and external limits and rolls back cleanly on OOM")
    func testREPLHeapLimitCommand() throws {
        let cli = try #require(ChamoisTests.builtChamoisCLIURL())
        let res = try runREPLPiped(cli, commands: [
            "/heap-limit",
            "/heap-limit 1m",
            "/stats",
            "const kept = 123",
            "const big = []; while (true) big.push(new Array(500));",
            "kept",
            "21 + 37",
            "new Uint8Array(2 * 1024 * 1024).byteLength",
            "/heap-limit nope",
            "/heap-limit off",
            "new Uint8Array(2 * 1024 * 1024).byteLength",
            "/exit",
        ])

        #expect(res.exitCode == 0)
        #expect(res.stdout.contains("default reservation"))
        #expect(res.stdout.contains("Heap limit: 1.00 MiB"))
        #expect(res.stdout.contains("(limit 1.00 MiB)"))
        #expect(res.stderr.contains("OutOfMemory: Heap limit reached"))
        #expect(res.stderr.contains("rolled back to pre-eval state"))
        #expect(res.stdout.contains("\n123\n"))
        #expect(res.stdout.contains("\n58\n"))
        #expect(res.stderr.contains("Usage: /heap-limit <512k|4m|64m|off>"))
        #expect(res.stdout.contains("\n2097152\n"))
    }
}
