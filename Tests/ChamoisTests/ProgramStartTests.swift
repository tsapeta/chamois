@testable import ChamoisCore
@_spi(ChamoisInternal) import ChamoisNode
import Foundation
import Testing
@_spi(ChamoisInternal) import Chamois
@testable import ChamoisVM

/// The parts of a VM that the CLI and standalone programs install at each start (`LLP 0006#program-start`).
@Suite("Program start")
struct ProgramStartTests {
    private static let names = [
        "MessageEvent", "ErrorEvent", "MessagePort", "MessageChannel", "BroadcastChannel", "Worker", "Buffer", "process",
    ]

    private func makeVM(lazy: Bool, gcStress: Bool = false) throws -> (vm: JSVM, loop: JSEventLoop) {
        let vm = JSVM()
        vm.heap.gcStress = gcStress
        let loop = try vm.installWebGlobals()
        if lazy { try JSWorkers.installLazily(on: vm) } else { try vm.installWebWorkers() }
        if lazy { try NodeBuiltins.installLazily(on: vm) } else { try NodeBuiltins.install(on: vm) }
        return (vm, loop)
    }

    private func run(_ source: String, on vm: JSVM, _ loop: JSEventLoop) throws -> String {
        _ = try vm.evaluate("globalThis.out = []; (function () { try { \(source) } catch (e) { out.push(String(e)); } })()")
        try loop.drain(on: vm)
        return vm.toDisplayString(try vm.evaluate("out.join('|')"))
    }

    @Test("The start loads no JavaScript code")
    func noCode() throws {
        let plain = JSVM()
        _ = try plain.installWebGlobals()
        let (vm, loop) = try makeVM(lazy: true)
        #expect(vm.loadedModules.count == plain.loadedModules.count)
        // The first read of a global loads the code of its group only.
        #expect(try run("out.push(typeof MessagePort, typeof ErrorEvent);", on: vm, loop) == "function|function")
        let afterPrimitives = vm.loadedModules.count
        #expect(try run("out.push(typeof BroadcastChannel, typeof MessageEvent);", on: vm, loop) == "function|function")
        // `run` itself loads two modules.
        #expect(vm.loadedModules.count == afterPrimitives + 2)
    }

    /// Each program runs with the lazy globals and with the globals of `install(on:options:)`.
    private static let programs = [
        // Forms of the first read
        "for (const n of NAMES) out.push(n, typeof globalThis[n], n in globalThis, globalThis[n].name, globalThis[n] === globalThis[n]);",
        "out.push(typeof Worker, new MessageChannel().port1 instanceof MessagePort);",
        "for (const n of NAMES) { const d = Object.getOwnPropertyDescriptor(globalThis, n); out.push(typeof d.value, d.writable, d.enumerable, d.configurable); }",
        "out.push(Object.keys(globalThis).filter(k => NAMES.includes(k)).sort());",
        "out.push(NAMES.map(n => Object.hasOwn(globalThis, n)), NAMES.map(n => globalThis.propertyIsEnumerable(n)));",
        "const { MessageChannel: C, ...rest } = globalThis; out.push(typeof C, typeof rest.Worker, 'MessageChannel' in rest);",
        // Writes and deletes before the first read
        "MessageChannel = 1; out.push(MessageChannel, typeof MessagePort, typeof Worker);",
        "delete globalThis.Worker; out.push(typeof Worker, 'Worker' in globalThis, typeof MessageEvent);",
        "Object.defineProperty(globalThis, 'MessagePort', { get() { return 7; } }); out.push(MessagePort, new MessageChannel().port1.constructor.name);",
        // The objects work
        """
        const { port1, port2 } = new MessageChannel(); port2.onmessage = e => { out.push(e instanceof MessageEvent, e.data.a, e.data.p instanceof MessagePort); port1.close(); port2.close(); };
        const c = new MessageChannel(); port1.postMessage({ a: 5, p: c.port1 }, [c.port1]);
        """,
        "const e = new ErrorEvent('error', { message: 'm' }); out.push(e.type, e.message); class X extends MessageEvent {} out.push(new X('message', { data: 3 }).data);",
        "const b = new BroadcastChannel('start-' + Math.random()); out.push(b.name.slice(0, 6)); b.close();",
        // `Buffer` and `process`
        "out.push(Buffer.from('h\u{00E9}j').toString('hex'), Object.getPrototypeOf(Buffer) === Uint8Array, Buffer.concat([Buffer.alloc(2), Buffer.from([7])]).length);",
        "const U = Uint8Array; Uint8Array = class Other {}; out.push(Object.getPrototypeOf(Buffer) === U, Buffer.from([1, 2]) instanceof U);",
        "out.push(Object.keys(process).sort(), process.argv.length, typeof process.env, process.platform, process.emit === process.stdout.emit);",
        "process.on('late', v => out.push('late', v)); process.nextTick(() => process.emit('late', 5)); queueMicrotask(() => out.push('task'));",
        "process = { mine: 1 }; Buffer = 2; out.push(process.mine, Buffer, typeof new MessageChannel().port1.postMessage);",
        "delete globalThis.process; out.push(typeof process, 'process' in globalThis, typeof Buffer.alloc);",
        // `process.stdin` compiles its iterator at the first call
        "const f = process.stdin[Symbol.asyncIterator]; out.push(typeof f, f.length); const it = process.stdin[Symbol.asyncIterator](); out.push(typeof it.next, typeof it[Symbol.asyncIterator]);",
    ].map { $0.replacingOccurrences(of: "NAMES", with: "[" + names.map { "'\($0)'" }.joined(separator: ",") + "]") }

    @Test("Lazy worker globals are the same as the other ones")
    func sameGlobals() throws {
        for program in Self.programs {
            let (eager, eagerLoop) = try makeVM(lazy: false)
            let expected = try run(program, on: eager, eagerLoop)
            #expect(!expected.isEmpty && !expected.contains("Error:"), "\(program): \(expected)")
            for gcStress in [false, true] {
                let (vm, loop) = try makeVM(lazy: true, gcStress: gcStress)
                #expect(try run(program, on: vm, loop) == expected, "\(program)")
            }
            // A fork from a checkpoint before the first read
            let (source, _) = try makeVM(lazy: true)
            let fork = try source.checkpoint().fork()
            let forkLoop = try fork.installWebGlobals()
            #expect(try run(program, on: fork, forkLoop) == expected, "fork: \(program)")
        }
    }

    @Test("The iterator of process.stdin does not read before the first next()")
    func stdinIterator() throws {
        // The input of the test process can be a pipe that stays open: then a read does not end.
        let (vm, loop) = try makeVM(lazy: true)
        #expect(try run("""
            const it = process.stdin[Symbol.asyncIterator](); out.push(Boolean(process.stdin._reading), process.stdin.listenerCount('data'));
            it.return().then(r => { out.push(r.done); return it.next(); }).then(r => out.push(r.done, Boolean(process.stdin._reading)));
            """, on: vm, loop) == "false|0|true|true|false")
    }

    @Test("Node.js modules and the lazy globals are the same objects")
    func nodeModules() throws {
        let program = """
            import nodeProcess from 'node:process'; import { Buffer as B, constants } from 'node:buffer'; import { readFileSync } from 'node:fs';
            const lines = [typeof constants, B === Buffer, nodeProcess === process, process.argv.join(), process.env.A];
            lines.push(readFileSync(process.argv[1]).constructor === Buffer); globalThis.lines = lines.join('|');
            """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("program-start-\(UUID().uuidString).txt")
        try Data("text".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        for lazy in [false, true] {
            for gcStress in [false, true] {
                let vm = JSVM()
                vm.heap.gcStress = gcStress
                _ = try vm.installWebGlobals()
                let options = NodeBuiltinsOptions(argv: ["chamois", file.path], env: ["A": "value"])
                if lazy { try NodeBuiltins.installLazily(on: vm, options: options) } else { try NodeBuiltins.install(on: vm, options: options) }
                _ = try vm.evaluateModule(program)
                #expect(vm.toDisplayString(vm.getGlobal("lines")) == "object|true|true|chamois,\(file.path)|value|true", "lazy: \(lazy)")
            }
        }
    }

    @Test("A host object with a lazy property becomes the lazy process")
    func hostProcess() throws {
        let vm = JSVM()
        _ = try vm.installWebGlobals()
        nonisolated(unsafe) var reads = 0
        try vm.withBoundary {
            let object = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 24)))
            defer { vm.popTempRoots(to: object) }
            try vm.setProperty(vm.tempRoot(at: object), atomId: vm.internAtom("argv"), value: try vm.evaluate("['host', 'file']"))
            try vm.defineLazyProperty(on: vm.tempRoot(at: object), name: "env") { vm, _, _ in
                reads += 1
                return try vm.evaluate("({ HOST: 'yes' })")
            }
            try NodeBuiltins.installLazily(on: vm, process: vm.tempRoot(at: object))
        }
        #expect(vm.toDisplayString(try vm.evaluate("process.argv.join() + process.pid.constructor.name")) == "host,fileNumber")
        #expect(reads == 0)
        #expect(vm.toDisplayString(try vm.evaluate("process.env.HOST + Object.keys(process.env)")) == "yesHOST")
        #expect(reads == 1)
    }

    @Test("The end of a program does not make a process object, and the last tasks can use it")
    func finish() throws {
        for lazy in [false, true] {
            for (program, code, output) in [
                ("var out = [];", Int32(0), ""),
                ("var out = []; setTimeout(() => { process.exitCode = 4; process.on('exit', (c) => out.push('exit', c)); }, 1);", 4, "exit,4"),
                ("var out = []; process.exitCode = 5; process.once('beforeExit', () => setTimeout(() => out.push('more'), 1));", 5, "more"),
            ] {
                let (vm, loop) = try makeVM(lazy: lazy)
                _ = try vm.evaluate(program)
                let functions = vm.nativeFunctions.count
                #expect(try NodeBuiltins.finishProcess(on: vm, timers: loop.timers) == code, "\(program), lazy: \(lazy)")
                #expect(vm.toDisplayString(try vm.evaluate("out.join()")) == output, "\(program), lazy: \(lazy)")
                if code == 0 { #expect(vm.nativeFunctions.count == functions) }
            }
        }
    }

    @Test("Both functions can run more than one time and in each order")
    func repeatedInstall() throws {
        for order in [[true, true], [true, false], [false, true]] {
            let vm = JSVM()
            let loop = try vm.installWebGlobals()
            for lazy in order {
                if lazy { try JSWorkers.installLazily(on: vm) } else { try vm.installWebWorkers() }
            }
            let kept = "globalThis.C = MessageChannel; out.push(new MessageChannel().port1 instanceof MessagePort, typeof Worker);"
            #expect(try run(kept, on: vm, loop) == "true|function")
            if order[1] { try JSWorkers.installLazily(on: vm) } else { try vm.installWebWorkers() }
            #expect(try run("out.push(C === MessageChannel);", on: vm, loop) == "true")
            for lazy in order {
                if lazy { try NodeBuiltins.installLazily(on: vm) } else { try NodeBuiltins.install(on: vm) }
            }
            #expect(try run("globalThis.P = process; globalThis.B = Buffer; out.push(typeof P.pid, typeof B.from);", on: vm, loop) == "number|function")
            if order[1] { try NodeBuiltins.installLazily(on: vm) } else { try NodeBuiltins.install(on: vm) }
            #expect(try run("out.push(P === process, B === Buffer);", on: vm, loop) == "true|true")
        }
    }

    @Test("The CLI makes Chamois and process at the first read")
    func commandLine() throws {
        let cli = try #require(ChamoisTests.builtChamoisCLIURL())
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("program-start-\(UUID().uuidString).js")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("""
            console.log([Chamois.args, process.argv.slice(2), typeof Chamois.version, Chamois.isStandalone, typeof Chamois.cwd()].join('|'));
            console.log([Chamois.env === process.env, process.env.CHAMOIS_START_TEST, process.argv[1].endsWith('.js')].join('|'));
            console.log(Object.keys(Chamois).sort().join());
            process.on('exit', (code) => console.log('exit', code));
            process.exitCode = 3;
            """.utf8).write(to: file)
        let program = Process()
        program.executableURL = cli
        program.arguments = [file.path, "a", "b"]
        program.environment = ProcessInfo.processInfo.environment.merging(["CHAMOIS_START_TEST": "yes"]) { $1 }
        let output = Pipe()
        program.standardOutput = output
        try program.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        program.waitUntilExit()
        #expect(text.replacingOccurrences(of: "\r\n", with: "\n") == """
            a,b|a,b|string|false|string
            true|yes|true
            args,cwd,env,exit,isStandalone,version
            exit 3

            """)
        #expect(program.terminationStatus == 3)
    }

    @Test("The check of the system locale does not change the result")
    func systemLocale() throws {
        let vm = JSVM()
        let locale = IntlTagEngine.systemDefaultLocale
        #expect(IntlTagEngine.availableLocales.contains(locale))
        #expect(IntlTagEngine.bestAvailableLocale(locale) == locale)
        #expect(IntlTagEngine.bestAvailableLocale(locale + "-u-nu-latn") == locale)
        #expect(vm.toDisplayString(try vm.evaluate("new Intl.Collator().resolvedOptions().locale")) == locale)
    }
}
