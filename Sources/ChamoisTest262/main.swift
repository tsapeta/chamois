import CChamoisABI
import Chamois
@_spi(ChamoisInternal) import ChamoisVM
import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(ucrt)
import ucrt
#endif

/// `--debug-statements`: compile each test with debugger markers at each statement. The results
/// must be the same as without them. `--debug-hook`: also turn on the debugger with a hook that
/// continues at each event, so that each marker calls into Swift.
let debugStatementsMode = CommandLine.arguments.contains("--debug-statements")
    || CommandLine.arguments.contains("--debug-hook")
let debugHookMode = CommandLine.arguments.contains("--debug-hook")
let mappedMode = CommandLine.arguments.contains("--mapped")

/// `--nursery-kb <n>`: the nursery size of each test VM, in KiB (the default is 4,096). A small
/// nursery makes minor GCs run at many more points of a test. This finds code that keeps a heap
/// value across an allocation without a root, also where GC stress does not: the fast paths put
/// a boxed double in the nursery without a GC, so only a full nursery reaches their slow paths
/// (`LLP 0002#jit-helper-arguments`). The results must be the same as with the default size.
let nurseryKBOverride: Int? = {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--nursery-kb") else { return nil }
    guard i + 1 < args.count, let kb = Int(args[i + 1]), kb >= 4, kb <= 1_048_576 else {
        FileHandle.standardError.write(Data("Error: --nursery-kb needs a number of KiB from 4 to 1048576\n".utf8))
        exit(2)
    }
    return kb
}()

/// `--vm fork`: fork each test VM from one checkpoint. `--vm snapshot`: restore each test VM from
/// `.chsnap` data. The results must be the same as with new VMs (`--vm new`, the default). This
/// finds state that a checkpoint or a snapshot does not keep.
enum TestVMSource: String {
    case new, fork, snapshot

    static let current: TestVMSource = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--vm") else { return .new }
        guard i + 1 < args.count, let source = TestVMSource(rawValue: args[i + 1]) else {
            FileHandle.standardError.write(Data("Error: --vm needs new, fork, or snapshot\n".utf8))
            exit(2)
        }
        return source
    }()

    private static let sharedCheckpoint = Result { try newVM().checkpoint() }
    private static let sharedSnapshot = Result {
        let vm = newVM()
        // New property names, and built-in groups that are not in the usual order: the restored
        // functions must use the atoms and the roots of this VM (`BuiltinBindings`).
        let warmup = try JSCompiler.compile("""
            (() => {
                const o = {};
                for (let i = 0; i < 300; i++) o["warmup" + i] = i;
                return [typeof Atomics.add, typeof WeakRef, typeof Iterator.from, typeof Reflect.ownKeys, typeof Intl.PluralRules];
            })();
            """, moduleName: "<warmup>")
        _ = try vm.run(vm.loadModule(warmup))
        return try vm.snapshotBytes()
    }

    private static func newVM() -> JSVM {
        JSVM(
            nurseryBytes: testNurseryBytes(default: 4 * 1024 * 1024), oldSemiSpaceBytes: 32 * 1024 * 1024,
            configuration: JSVMConfiguration(skipBytecodeChecksum: mappedMode))
    }

    static func make() throws -> JSVM {
        switch current {
        case .new:
            return newVM()
        case .fork:
            return try sharedCheckpoint.get().fork()
        case .snapshot:
            let vm = try JSVM(unalignedSnapshotBytes: sharedSnapshot.get(), options: .init(verifyChecksum: false))
            vm.dynamicCodeCompiler = .javaScript
            return vm
        }
    }
}

/// Loads a test script or module, from a `.chbc` image when `mapped` is true.
func loadTestCode(_ module: BytecodeModule, sourceURL: String, mapped: Bool, on vm: JSVM) throws -> LoadedModule {
    guard mapped else { return try vm.loadModule(module, sourceURL: sourceURL) }
    let image = try module.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }
    return try vm.loadMappedModule(image, sourceURL: sourceURL)
}

/// The nursery size of a test VM whose default size is `defaultBytes`.
func testNurseryBytes(default defaultBytes: Int) -> Int {
    nurseryKBOverride.map { $0 * 1024 } ?? defaultBytes
}

struct Test262Metadata {
    var includes: [String] = []
    var flags: Set<String> = []
    var features: [String] = []
    var negativePhase: String? = nil
    var negativeType: String? = nil
}

func parseFrontmatter(_ src: String) -> Test262Metadata {
    var meta = Test262Metadata()
    guard let startRange = src.range(of: "/*---"),
          let endRange = src.range(of: "---*/", range: startRange.upperBound..<src.endIndex) else {
        return meta
    }
    let yaml = src[startRange.upperBound..<endRange.lowerBound]
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
    var inSection: String? = nil
    for rawLine in yaml.split(separator: "\n", omittingEmptySubsequences: false) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
        let isIndented = rawLine.first == " " || rawLine.first == "\t"

        if !isIndented {
            inSection = nil
            if trimmed.hasPrefix("includes:") {
                let rest = trimmed.dropFirst("includes:".count).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[") && rest.hasSuffix("]") {
                    let inner = rest.dropFirst().dropLast()
                    meta.includes = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                } else {
                    inSection = "includes"
                }
            } else if trimmed.hasPrefix("flags:") {
                let rest = trimmed.dropFirst("flags:".count).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[") && rest.hasSuffix("]") {
                    let inner = rest.dropFirst().dropLast()
                    for item in inner.split(separator: ",") {
                        let s = item.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty { meta.flags.insert(s) }
                    }
                } else {
                    inSection = "flags"
                }
            } else if trimmed.hasPrefix("features:") {
                let rest = trimmed.dropFirst("features:".count).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[") && rest.hasSuffix("]") {
                    let inner = rest.dropFirst().dropLast()
                    meta.features = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                } else {
                    inSection = "features"
                }
            } else if trimmed.hasPrefix("negative:") {
                inSection = "negative"
            }
        } else if let sec = inSection {
            if sec == "includes", trimmed.hasPrefix("-") {
                let v = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { meta.includes.append(v) }
            } else if sec == "flags", trimmed.hasPrefix("-") {
                let v = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { meta.flags.insert(v) }
            } else if sec == "features", trimmed.hasPrefix("-") {
                let v = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { meta.features.append(v) }
            } else if sec == "negative" {
                if trimmed.hasPrefix("phase:") {
                    meta.negativePhase = trimmed.dropFirst("phase:".count).trimmingCharacters(in: .whitespaces)
                } else if trimmed.hasPrefix("type:") {
                    meta.negativeType = trimmed.dropFirst("type:".count).trimmingCharacters(in: .whitespaces)
                }
            }
        }
    }
    return meta
}

enum TestOutcome: Sendable {
    case pass
    case skip(String)
    case fail(String)
}

final class AsyncTestState: @unchecked Sendable {
    var done: Bool = false
    var error: String? = nil
}

final class Test262TimerQueue {
    private struct Entry {
        let id: Int
        let deadlineNs: UInt64
        let fnRoot: HostRoot
    }

    private var nextId: Int = 1
    private var entries: [Entry] = []

    var hasPending: Bool { !entries.isEmpty }

    func install(on vm: JSVM) throws {
        let setTimeoutFn = try vm.registerNativeFunction({ [weak self] vm, _, args in
            guard let self, let cb = args.first, vm.isCallable(cb) else { return .number(0) }
            let delayMs: Double
            if args.count > 1 {
                let d = (try? vm.toNumberThrowing(args[1])) ?? 0.0
                delayMs = (d.isNaN || d <= 0.0) ? 0.0 : min(d, 30_000.0)
            } else {
                delayMs = 0.0
            }
            let now = ChamoisPlatform.monotonicNanoseconds()
            let dl = now &+ UInt64((delayMs * 1_000_000.0).rounded(.up))
            let id = self.nextId
            self.nextId += 1
            let root = vm.pinRoot(cb)
            self.entries.append(Entry(id: id, deadlineNs: dl, fnRoot: root))
            return .number(Double(id))
        }, name: "setTimeout", length: 2)
        try vm.defineBuiltin(.object(vm.globalObject), name: "setTimeout", value: setTimeoutFn, attrs: .builtinMethod)

        let clearTimeoutFn = try vm.registerNativeFunction({ [weak self] vm, _, args in
            guard let self, let first = args.first else { return .undefined }
            let id = Int((try? vm.toNumberThrowing(first)) ?? 0.0)
            if let idx = self.entries.firstIndex(where: { $0.id == id }) {
                let e = self.entries.remove(at: idx)
                vm.unpinRoot(e.fnRoot)
            }
            return .undefined
        }, name: "clearTimeout", length: 1)
        try vm.defineBuiltin(.object(vm.globalObject), name: "clearTimeout", value: clearTimeoutFn, attrs: .builtinMethod)
    }

    @discardableResult
    func fireDueTimers(on vm: JSVM) throws -> Int {
        guard !entries.isEmpty else { return 0 }
        let now = ChamoisPlatform.monotonicNanoseconds()
        var due: [Entry] = []
        var kept: [Entry] = []
        for e in entries {
            if now >= e.deadlineNs {
                due.append(e)
            } else {
                kept.append(e)
            }
        }
        if due.isEmpty { return 0 }
        entries = kept
        for e in due {
            let fn = vm.getRoot(e.fnRoot)
            vm.unpinRoot(e.fnRoot)
            _ = try vm.call(fn, thisVal: .undefined, args: [])
        }
        return due.count
    }

    func clearAll(on vm: JSVM) {
        for e in entries {
            vm.unpinRoot(e.fnRoot)
        }
        entries.removeAll()
    }
}

final class Test262AgentCoordinator: @unchecked Sendable {
    private let cond = NSCondition()
    private let group = DispatchGroup()
    private var broadcastGen: Int = 0
    private var broadcastBox: ExternalBufferBox? = nil
    private var broadcastExtra: Double? = nil
    private var reports: [String] = []
    private var shuttingDown: Bool = false
    private var activeWorkers: Int = 0
    private var nextWorkerToken: Int = 1
    private var abortCallbacks: [Int: @Sendable () -> Void] = [:]
    let fuelLimit: Int64

    init(fuelLimit: Int64) {
        self.fuelLimit = fuelLimit
    }

    var isShuttingDown: Bool {
        cond.lock()
        defer { cond.unlock() }
        return shuttingDown
    }

    var hasActiveWorkers: Bool {
        cond.lock()
        defer { cond.unlock() }
        return activeWorkers > 0
    }

    func broadcast(box: ExternalBufferBox, extra: Double?) {
        cond.lock()
        broadcastBox = box
        broadcastExtra = extra
        broadcastGen += 1
        cond.broadcast()
        cond.unlock()
    }

    func waitForBroadcast(lastGen: inout Int) -> (box: ExternalBufferBox, extra: Double?)? {
        cond.lock()
        defer { cond.unlock() }
        while broadcastGen == lastGen && !shuttingDown {
            cond.wait()
        }
        if shuttingDown { return nil }
        lastGen = broadcastGen
        guard let box = broadcastBox else { return nil }
        return (box, broadcastExtra)
    }

    func postReport(_ text: String) {
        cond.lock()
        reports.append(text)
        cond.broadcast()
        cond.unlock()
    }

    func popReport() -> String? {
        cond.lock()
        defer { cond.unlock() }
        if reports.isEmpty { return nil }
        return reports.removeFirst()
    }

    private func registerWorkerAbort(_ cb: @escaping @Sendable () -> Void) -> Int {
        cond.lock()
        defer { cond.unlock() }
        let tok = nextWorkerToken
        nextWorkerToken += 1
        abortCallbacks[tok] = cb
        return tok
    }

    private func workerDidFinish(token: Int?) {
        cond.lock()
        if let token { abortCallbacks.removeValue(forKey: token) }
        activeWorkers -= 1
        cond.broadcast()
        cond.unlock()
    }

    func shutdownAndJoin() {
        cond.lock()
        shuttingDown = true
        let aborts = Array(abortCallbacks.values)
        cond.broadcast()
        cond.unlock()
        for abort in aborts {
            abort()
        }
        group.wait()
    }

    func startAgent(script: String) {
        cond.lock()
        if shuttingDown {
            cond.unlock()
            return
        }
        activeWorkers += 1
        cond.unlock()
        group.enter()

        let coord = self
        let thread = Thread {
            var abortToken: Int? = nil
            defer {
                coord.workerDidFinish(token: abortToken)
                coord.group.leave()
            }
            let workerVM = JSVM(nurseryBytes: testNurseryBytes(default: 1 * 1024 * 1024), oldSemiSpaceBytes: 8 * 1024 * 1024)
            // `--fuel 0` runs with no fuel limit, as in the main VM of the test.
            if coord.fuelLimit > 0 { workerVM.setFuelBudget(coord.fuelLimit) }
            workerVM.canBlock = true
            let workerTimers = Test262TimerQueue()
            defer { workerTimers.clearAll(on: workerVM) }
            let workerVmId = workerVM.vmId
            abortToken = coord.registerWorkerAbort {
                JSVM.abortAtomicSyncWaiters(forVmId: workerVmId)
            }

            var workerLeaving = false
            var lastSeenGen = 0

            do {
                _ = try installTest262RealmGlobals(
                    on: workerVM,
                    agentCoordinator: coord,
                    isWorker: true,
                    onLeaving: { workerLeaving = true },
                    onWaitBroadcast: { coord.waitForBroadcast(lastGen: &lastSeenGen) }
                )
                try workerTimers.install(on: workerVM)
                let bc = try JSCompiler.compile(script, moduleName: "<agent>")
                let loaded = try workerVM.loadModule(bc)
                _ = try workerVM.run(loaded)
                try workerVM.drainMicrotasks()

                let deadline = ChamoisPlatform.monotonicNanoseconds() &+ 18_000_000_000
                while !workerLeaving && !coord.isShuttingDown {
                    _ = try workerTimers.fireDueTimers(on: workerVM)
                    _ = try workerVM.pollAtomicAsyncWaiters()
                    try workerVM.drainMicrotasks()
                    if workerLeaving || coord.isShuttingDown { break }
                    if !workerVM.hasPendingAtomicAsyncWaiters && !workerTimers.hasPending {
                        break
                    }
                    if ChamoisPlatform.monotonicNanoseconds() >= deadline { break }
                    ch_sleep_us(1000)
                }
            } catch {
                // Worker script errors do not crash the host runner
            }
        }
        #if canImport(Darwin)
        thread.stackSize = 4 * 1024 * 1024
        #endif
        thread.start()
    }
}

func installTest262AgentObject(
    on vm: JSVM,
    obj262Root: HostRoot,
    coordinator: Test262AgentCoordinator,
    isWorker: Bool,
    onLeaving: (() -> Void)?,
    onWaitBroadcast: (() -> (box: ExternalBufferBox, extra: Double?)?)?
) throws {
    let agentPtr = try vm.allocObjectCell(inlineCap: 16, oldGen: true)
    let agentRoot = vm.pinRoot(.object(agentPtr))
    defer { vm.unpinRoot(agentRoot) }

    let startFn = try vm.registerNativeFunction({ vm, _, args in
        let script = args.isEmpty ? "" : (try vm.toJSString(args[0]))
        coordinator.startAgent(script: script)
        return .undefined
    }, name: "start", length: 1)
    try vm.defineBuiltin(vm.getRoot(agentRoot), name: "start", value: startFn, attrs: .builtinMethod)

    let broadcastFn = try vm.registerNativeFunction({ vm, _, args in
        guard let sabVal = args.first, let box = vm.extractSharedBufferBox(sabVal) else {
            throw VMError.jsException("TypeError: $262.agent.broadcast requires a SharedArrayBuffer")
        }
        let extra: Double? = args.count > 1 ? (try? vm.toNumberThrowing(args[1])) : nil
        coordinator.broadcast(box: box, extra: extra)
        return .undefined
    }, name: "broadcast", length: 2)
    try vm.defineBuiltin(vm.getRoot(agentRoot), name: "broadcast", value: broadcastFn, attrs: .builtinMethod)

    let getReportFn = try vm.registerNativeFunction({ vm, _, _ in
        if let msg = coordinator.popReport() {
            return try vm.allocString(msg)
        }
        return .null
    }, name: "getReport", length: 0)
    try vm.defineBuiltin(vm.getRoot(agentRoot), name: "getReport", value: getReportFn, attrs: .builtinMethod)

    let reportFn = try vm.registerNativeFunction({ vm, _, args in
        let msg = args.isEmpty ? "undefined" : (try vm.toJSString(args[0]))
        coordinator.postReport(msg)
        return .undefined
    }, name: "report", length: 1)
    try vm.defineBuiltin(vm.getRoot(agentRoot), name: "report", value: reportFn, attrs: .builtinMethod)

    let sleepFn = try vm.registerNativeFunction({ vm, _, args in
        let ms = args.isEmpty ? 0.0 : (try vm.toNumberThrowing(args[0]))
        if ms.isFinite && ms > 0.0 {
            let clamped = min(ms, 30_000.0)
            let target = ChamoisPlatform.monotonicNanoseconds() &+ UInt64((clamped * 1_000_000.0).rounded(.up))
            while ChamoisPlatform.monotonicNanoseconds() < target {
                if coordinator.isShuttingDown { break }
                let now = ChamoisPlatform.monotonicNanoseconds()
                if now >= target { break }
                let remUs = (target - now) / 1000
                let stepUs = UInt32(min(max(remUs, 1), 10_000))
                ch_sleep_us(stepUs)
            }
        }
        return .undefined
    }, name: "sleep", length: 1)
    try vm.defineBuiltin(vm.getRoot(agentRoot), name: "sleep", value: sleepFn, attrs: .builtinMethod)

    let monotonicNowFn = try vm.registerNativeFunction({ _, _, _ in
        let ns = ChamoisPlatform.monotonicNanoseconds()
        return .number(Double(ns) / 1_000_000.0)
    }, name: "monotonicNow", length: 0)
    try vm.defineBuiltin(vm.getRoot(agentRoot), name: "monotonicNow", value: monotonicNowFn, attrs: .builtinMethod)

    let leavingFn = try vm.registerNativeFunction({ _, _, _ in
        onLeaving?()
        return .undefined
    }, name: "leaving", length: 0)
    try vm.defineBuiltin(vm.getRoot(agentRoot), name: "leaving", value: leavingFn, attrs: .builtinMethod)

    let receiveBroadcastFn = try vm.registerNativeFunction({ vm, _, args in
        guard isWorker, let cb = args.first, vm.isCallable(cb), let waitFn = onWaitBroadcast else {
            return .undefined
        }
        let cbRoot = vm.pinRoot(cb)
        defer { vm.unpinRoot(cbRoot) }
        guard let payload = waitFn() else { return .undefined }
        let sabVal = try vm.wrapSharedBufferBox(payload.box)
        let sabRoot = vm.pinRoot(sabVal)
        defer { vm.unpinRoot(sabRoot) }
        var callArgs: [JSValue] = [vm.getRoot(sabRoot)]
        if let extra = payload.extra {
            callArgs.append(.number(extra))
        }
        _ = try vm.call(vm.getRoot(cbRoot), thisVal: .undefined, args: callArgs)
        return .undefined
    }, name: "receiveBroadcast", length: 1)
    try vm.defineBuiltin(vm.getRoot(agentRoot), name: "receiveBroadcast", value: receiveBroadcastFn, attrs: .builtinMethod)

    try vm.defineBuiltin(vm.getRoot(obj262Root), name: "agent", value: vm.getRoot(agentRoot), attrs: .builtinMethod)
}

@discardableResult
func installTest262RealmGlobals(
    on vm: JSVM,
    agentCoordinator: Test262AgentCoordinator? = nil,
    isWorker: Bool = false,
    onLeaving: (() -> Void)? = nil,
    onWaitBroadcast: (() -> (box: ExternalBufferBox, extra: Double?)?)? = nil
) throws -> JSValue {
    // eval and the Function constructors are VM builtins; they use the attached compiler.
    vm.dynamicCodeCompiler = .javaScript

    // Test262 `$262` host harness object
    let obj262 = try vm.allocObjectCell(inlineCap: 8, oldGen: true)
    let r262 = vm.pinRoot(.object(obj262))
    defer { vm.unpinRoot(r262) }

    try vm.defineBuiltin(vm.getRoot(r262), name: "global", value: .object(vm.globalObject), attrs: .builtinMethod)
    let gcFn = try vm.registerNativeFunction({ vm, _, _ in
        vm.clearKeptObjects()
        try vm.collectMinorGC()
        try vm.collectMajorGC()
        return .undefined
    }, name: "gc", length: 0)
    try vm.defineBuiltin(vm.getRoot(r262), name: "gc", value: gcFn, attrs: .builtinMethod)

    let detachFn = try vm.registerNativeFunction({ vm, _, args in
        if !args.isEmpty {
            vm.detachArrayBuffer(args[0])
        }
        return .undefined
    }, name: "detachArrayBuffer", length: 1)
    try vm.defineBuiltin(vm.getRoot(r262), name: "detachArrayBuffer", value: detachFn, attrs: .builtinMethod)

    let evalScriptFn = try vm.registerNativeFunction({ vm, _, args in
        let src = args.isEmpty ? "" : (try vm.toJSString(args[0]))
        let mod: BytecodeModule
        do {
            mod = try JSCompiler.compile(src, moduleName: "<evalScript>")
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let loaded = try vm.loadModule(mod)
        return try vm.run(loaded)
    }, name: "evalScript", length: 1)
    try vm.defineBuiltin(vm.getRoot(r262), name: "evalScript", value: evalScriptFn, attrs: .builtinMethod)

    let createRealmFn = try vm.registerNativeFunction({ vm, _, _ in
        let (newRealmId, _) = try vm.createRealm()
        return try vm.withRealm(newRealmId) {
            try installTest262RealmGlobals(on: vm, agentCoordinator: agentCoordinator)
        }
    }, name: "createRealm", length: 0)
    try vm.defineBuiltin(vm.getRoot(r262), name: "createRealm", value: createRealmFn, attrs: .builtinMethod)
    try vm.defineBuiltin(vm.getRoot(r262), name: "AbstractModuleSource", value: vm.abstractModuleSourceCtor, attrs: .builtinMethod)

    if let agentCoordinator {
        try installTest262AgentObject(
            on: vm,
            obj262Root: r262,
            coordinator: agentCoordinator,
            isWorker: isWorker,
            onLeaving: onLeaving,
            onWaitBroadcast: onWaitBroadcast
        )
    }

    try vm.defineBuiltin(.object(vm.globalObject), name: "$262", value: vm.getRoot(r262), attrs: .builtinMethod)

    let printFn = try vm.registerNativeFunction({ _, _, _ in .undefined }, name: "print", length: 1)
    try vm.defineBuiltin(.object(vm.globalObject), name: "print", value: printFn, attrs: .builtinMethod)

    return vm.getRoot(r262)
}

func installTest262HostHelpers(
    on vm: JSVM,
    asyncState: AsyncTestState,
    isAsync: Bool,
    agentCoordinator: Test262AgentCoordinator? = nil
) throws {
    _ = try installTest262RealmGlobals(on: vm, agentCoordinator: agentCoordinator)

    if isAsync {
        let doneFn = try vm.registerNativeFunction({ vm, _, args in
            let errVal = args.isEmpty ? .undefined : args[0]
            if vm.isTruthy(errVal) {
                let msg: String
                if errVal.isObject || errVal.isClosure {
                    let r = vm.pinRoot(errVal)
                    defer { vm.unpinRoot(r) }
                    let nameV = (try? vm.getPropertyThrowing(vm.getRoot(r), atomId: vm.internAtom("name"))) ?? .undefined
                    let msgV = (try? vm.getPropertyThrowing(vm.getRoot(r), atomId: vm.internAtom("message"))) ?? .undefined
                    if !nameV.isUndefined {
                        let nStr = (try? vm.toJSString(nameV)) ?? "Error"
                        let mStr = msgV.isUndefined ? "" : ((try? vm.toJSString(msgV)) ?? "")
                        msg = mStr.isEmpty ? nStr : "\(nStr): \(mStr)"
                    } else {
                        msg = (try? vm.toJSString(vm.getRoot(r))) ?? "AsyncTestFailure"
                    }
                } else {
                    msg = (try? vm.toJSString(errVal)) ?? "AsyncTestFailure"
                }
                if asyncState.error == nil {
                    asyncState.error = msg
                }
            }
            asyncState.done = true
            return .undefined
        }, name: "$DONE", length: 1)
        try vm.defineBuiltin(.object(vm.globalObject), name: "$DONE", value: doneFn, attrs: .builtinMethod)
    }
}

final class Test262ModuleLoader {
    enum ExportResolution: Equatable {
        case notFound
        case ambiguous
        case local(cacheKey: String, exportName: String)
        case namespace(cacheKey: String)
        case source(cacheKey: String)
    }

    enum ModuleStatus {
        case unlinked
        case linked
        case evaluating
        case evaluatingAsync
        case evaluated
    }

    final class ModuleState {
        let cacheKey: String
        let path: String
        let moduleType: String // "js", "json", "text", "bytes", "source"
        let source: String
        var compiled: CompiledESModule?
        let ownHasTLA: Bool
        var liveGetters: [String: HostRoot] = [:]
        var nsRoot: HostRoot? = nil
        var deferredNsRoot: HostRoot? = nil
        var moduleSourceRoot: HostRoot? = nil
        var status: ModuleStatus = .unlinked
        var linked: Bool {
            get { status != .unlinked }
            set { if newValue && status == .unlinked { status = .linked } }
        }
        var dfsIndex: Int = -1
        var dfsAncestorIndex: Int = -1
        var onStack: Bool = false
        weak var cycleRoot: ModuleState? = nil
        var asyncEvaluation: Bool = false
        var asyncEvalOrder: Int = 0
        var pendingAsyncDependencies: Int = 0
        var asyncParentModules: [ModuleState] = []
        var gatePromiseRoot: HostRoot? = nil
        var evalPromiseRoot: HostRoot? = nil
        var evalError: Error? = nil
        var evalErrorRoot: HostRoot? = nil

        var isAssetModule: Bool { moduleType != "js" }

        init(cacheKey: String, path: String, moduleType: String, source: String, compiled: CompiledESModule?) {
            self.cacheKey = cacheKey
            self.path = path
            self.moduleType = moduleType
            self.source = source
            self.compiled = compiled
            self.ownHasTLA = compiled?.hasTopLevelAwait ?? false
        }
    }

    private var states: [String: ModuleState] = [:]
    private var dfsStack: [ModuleState] = []
    private var nextDfsIndex: Int = 0
    private var nextAsyncEvalOrder: Int = 0

    private func rethrowRecordedError(vm: JSVM, _ st: ModuleState) throws -> Never {
        if let errRoot = st.evalErrorRoot {
            throw vm.throwJSValue(vm.getRoot(errRoot))
        }
        if let err = st.evalError {
            throw err
        }
        throw VMError.jsException("Error: Module evaluation failed")
    }

    func resolvePath(referrer: String, specifier: String) -> String {
        if specifier == "<module source>" {
            return "<module source>"
        }
        if specifier.hasPrefix("/") {
            return URL(fileURLWithPath: specifier).standardizedFileURL.path
        }
        let refURL = URL(fileURLWithPath: referrer)
        let dirURL = refURL.deletingLastPathComponent()
        return dirURL.appendingPathComponent(specifier).standardizedFileURL.path
    }

    private func moduleTypeFromAttributes(_ attrs: [String: String]) throws -> String {
        if let t = attrs["type"] {
            if t == "json" || t == "text" || t == "bytes" { return t }
            throw VMError.jsException("TypeError: Unsupported import attribute type '\(t)'")
        }
        return "js"
    }

    /// Builds the namespace and the deferred namespace of an asset module (JSON, text, bytes)
    /// whose value is `valPin`. Each allocation can run a GC, so the getter and the first
    /// namespace are roots while the next object is built.
    private func assetNamespaces(vm: JSVM, valPin: HostRoot) throws -> (ns: HostRoot, deferred: HostRoot) {
        let getter = try vm.registerNativeFunction({ vm, _, _ in vm.getRoot(valPin) }, name: "", length: 0)
        let getterPin = vm.pinRoot(getter)
        defer { vm.unpinRoot(getterPin) }
        let nsPin = vm.pinRoot(try vm.buildModuleNamespace(exports: [("default", vm.getRoot(getterPin))]))
        let deferredPin = vm.pinRoot(
            try vm.buildModuleNamespace(exports: [("default", vm.getRoot(getterPin))], isDeferred: true))
        return (nsPin, deferredPin)
    }

    private func parseGraph(vm: JSVM, path: String, moduleType: String) throws -> ModuleState {
        if path == "<module source>" {
            let cacheKey = "<module source>"
            if let existing = states[cacheKey] {
                return existing
            }
            let protoVal = try vm.getPropertyThrowing(vm.abstractModuleSourceCtor, atomId: vm.internAtom("prototype"))
            let protoPin = vm.pinRoot(protoVal)
            defer { vm.unpinRoot(protoPin) }
            let sourcePtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.getRoot(protoPin).asPtr ?? vm.objectProto)
            let sourcePin = vm.pinRoot(.object(sourcePtr))
            let nsPin = vm.pinRoot(try vm.buildModuleNamespace(exports: []))
            let defNsPin = vm.pinRoot(try vm.buildModuleNamespace(exports: [], isDeferred: true))
            let st = ModuleState(cacheKey: cacheKey, path: path, moduleType: "source", source: "", compiled: nil)
            st.moduleSourceRoot = sourcePin
            st.nsRoot = nsPin
            st.deferredNsRoot = defNsPin
            st.linked = true
            st.status = .evaluated
            states[cacheKey] = st
            return st
        }
        let canonicalPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let cacheKey = moduleType == "js" ? canonicalPath : "\(moduleType):\(canonicalPath)"
        if let existing = states[cacheKey] {
            return existing
        }
        let path = canonicalPath
        if moduleType == "bytes" {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                throw VMError.jsException("Error: Cannot find module '\(path)'")
            }
            let ab = try vm.allocArrayBuffer(byteLength: data.count, isImmutable: true)
            let abPin = vm.pinRoot(ab)
            defer { vm.unpinRoot(abPin) }
            if data.count > 0 {
                let u8Ctor = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Uint8Array"))
                let u8CtorPin = vm.pinRoot(u8Ctor)
                defer { vm.unpinRoot(u8CtorPin) }
                // Populate immutable backing before exposing via Uint8Array
                let tmpAb = try data.withUnsafeBytes { rawBuf -> JSValue in
                    let u8Ptr = rawBuf.bindMemory(to: UInt8.self)
                    return try vm.allocArrayBuffer(copying: u8Ptr)
                }
                let tmpPin = vm.pinRoot(tmpAb)
                defer { vm.unpinRoot(tmpPin) }
                // Transfer to immutable ArrayBuffer via transferToImmutable()
                let ttiFn = try vm.getPropertyThrowing(vm.getRoot(tmpPin), atomId: vm.internAtom("transferToImmutable"))
                let immAb = try vm.call(ttiFn, thisVal: vm.getRoot(tmpPin), args: [])
                let immPin = vm.pinRoot(immAb)
                defer { vm.unpinRoot(immPin) }
                let reflectObj = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Reflect"))
                let refPin = vm.pinRoot(reflectObj)
                defer { vm.unpinRoot(refPin) }
                let rcFn = try vm.getPropertyThrowing(vm.getRoot(refPin), atomId: vm.internAtom("construct"))
                let rcPin = vm.pinRoot(rcFn)
                defer { vm.unpinRoot(rcPin) }
                let argArr = try vm.allocSVArray(capacity: 1)
                let argArrPin = vm.pinRoot(argArr)
                defer { vm.unpinRoot(argArrPin) }
                try vm.arrayPush(arrayVal: vm.getRoot(argArrPin), element: vm.getRoot(immPin))
                let view = try vm.call(vm.getRoot(rcPin), thisVal: vm.getRoot(refPin), args: [vm.getRoot(u8CtorPin), vm.getRoot(argArrPin)])
                let valPin = vm.pinRoot(view)
                let namespaces = try assetNamespaces(vm: vm, valPin: valPin)
                let st = ModuleState(cacheKey: cacheKey, path: path, moduleType: "bytes", source: "", compiled: nil)
                st.nsRoot = namespaces.ns
                st.deferredNsRoot = namespaces.deferred
                st.linked = true
                st.status = .evaluated
                states[cacheKey] = st
                return st
            } else {
                let u8Ctor = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Uint8Array"))
                let u8CtorPin = vm.pinRoot(u8Ctor)
                defer { vm.unpinRoot(u8CtorPin) }
                let reflectObj = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Reflect"))
                let refPin = vm.pinRoot(reflectObj)
                defer { vm.unpinRoot(refPin) }
                let rcFn = try vm.getPropertyThrowing(vm.getRoot(refPin), atomId: vm.internAtom("construct"))
                let rcPin = vm.pinRoot(rcFn)
                defer { vm.unpinRoot(rcPin) }
                let argArr = try vm.allocSVArray(capacity: 1)
                let argArrPin = vm.pinRoot(argArr)
                defer { vm.unpinRoot(argArrPin) }
                try vm.arrayPush(arrayVal: vm.getRoot(argArrPin), element: vm.getRoot(abPin))
                let view = try vm.call(vm.getRoot(rcPin), thisVal: vm.getRoot(refPin), args: [vm.getRoot(u8CtorPin), vm.getRoot(argArrPin)])
                let valPin = vm.pinRoot(view)
                let namespaces = try assetNamespaces(vm: vm, valPin: valPin)
                let st = ModuleState(cacheKey: cacheKey, path: path, moduleType: "bytes", source: "", compiled: nil)
                st.nsRoot = namespaces.ns
                st.deferredNsRoot = namespaces.deferred
                st.linked = true
                st.status = .evaluated
                states[cacheKey] = st
                return st
            }
        }
        guard let src = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw VMError.jsException("Error: Cannot find module '\(path)'")
        }
        if moduleType == "json" || moduleType == "text" {
            let val: JSValue
            if moduleType == "json" {
                let strVal = try vm.allocString(src)
                val = try vm.jsonParse(strVal)
            } else {
                val = try vm.allocString(src)
            }
            let valPin = vm.pinRoot(val)
            let namespaces = try assetNamespaces(vm: vm, valPin: valPin)
            let st = ModuleState(cacheKey: cacheKey, path: path, moduleType: moduleType, source: src, compiled: nil)
            st.nsRoot = namespaces.ns
            st.deferredNsRoot = namespaces.deferred
            st.linked = true
            st.status = .evaluated
            states[cacheKey] = st
            return st
        }
        let compiled: CompiledESModule
        do {
            compiled = try JSCompiler.compileModule(src, moduleName: path, debugStatements: debugStatementsMode)
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let st = ModuleState(cacheKey: cacheKey, path: path, moduleType: "js", source: src, compiled: compiled)
        states[cacheKey] = st

        for req in compiled.requestedModules {
            let depPath = resolvePath(referrer: path, specifier: req.specifier)
            let depType = try moduleTypeFromAttributes(req.attributes)
            _ = try parseGraph(vm: vm, path: depPath, moduleType: depType)
        }
        return st
    }

    private func depState(for st: ModuleState, specifier: String, attributes: [String: String]) throws -> ModuleState {
        let depPath = resolvePath(referrer: st.path, specifier: specifier)
        if depPath == "<module source>" {
            guard let dep = states["<module source>"] else {
                throw VMError.jsException("Error: Cannot find module '\(specifier)'")
            }
            return dep
        }
        let depType = try moduleTypeFromAttributes(attributes)
        let key = depType == "js" ? depPath : "\(depType):\(depPath)"
        guard let dep = states[key] else {
            throw VMError.jsException("Error: Cannot find module '\(specifier)'")
        }
        return dep
    }

    private func resolveExport(_ st: ModuleState, exportName: String, resolveSet: inout Set<String>) throws -> ExportResolution {
        let visitKey = "\(st.cacheKey)\0\(exportName)"
        if !resolveSet.insert(visitKey).inserted {
            return .notFound
        }
        if st.moduleType == "source" {
            return .notFound
        }
        if st.isAssetModule {
            return exportName == "default" ? .local(cacheKey: st.cacheKey, exportName: "default") : .notFound
        }
        guard let compiled = st.compiled else { return .notFound }
        for ex in compiled.localExports {
            if ex.exportedName == exportName {
                return .local(cacheKey: st.cacheKey, exportName: exportName)
            }
        }
        for re in compiled.reexports {
            if let expName = re.exportedName, expName == exportName {
                let dep = try depState(for: st, specifier: re.specifier, attributes: re.attributes)
                if re.isSourcePhase {
                    return .source(cacheKey: dep.cacheKey)
                } else if let impName = re.importedName {
                    return try resolveExport(dep, exportName: impName, resolveSet: &resolveSet)
                } else {
                    return .namespace(cacheKey: dep.cacheKey)
                }
            }
        }
        if exportName == "default" {
            return .notFound
        }
        var starRes: ExportResolution = .notFound
        for re in compiled.reexports where re.exportedName == nil {
            let dep = try depState(for: st, specifier: re.specifier, attributes: re.attributes)
            let r = try resolveExport(dep, exportName: exportName, resolveSet: &resolveSet)
            if r == .ambiguous { return .ambiguous }
            if r != .notFound {
                if starRes == .notFound {
                    starRes = r
                } else if starRes != r {
                    return .ambiguous
                }
            }
        }
        return starRes
    }

    private func collectExportedNames(_ st: ModuleState, visited: inout Set<String>) throws -> Set<String> {
        if !visited.insert(st.cacheKey).inserted { return [] }
        if st.moduleType == "source" { return [] }
        if st.isAssetModule { return ["default"] }
        guard let compiled = st.compiled else { return [] }
        var names: Set<String> = []
        for ex in compiled.localExports {
            names.insert(ex.exportedName)
        }
        for re in compiled.reexports {
            if let expName = re.exportedName {
                names.insert(expName)
            } else {
                let dep = try depState(for: st, specifier: re.specifier, attributes: re.attributes)
                let starNames = try collectExportedNames(dep, visited: &visited)
                for n in starNames where n != "default" {
                    names.insert(n)
                }
            }
        }
        return names
    }

    private func linkGraph(vm: JSVM, _ st: ModuleState, visited: inout Set<String>) throws {
        if st.linked || !visited.insert(st.cacheKey).inserted { return }
        guard let compiled = st.compiled else {
            st.linked = true
            return
        }
        // Validate all named imports & named re-exports first
        for imp in compiled.imports {
            let dep = try depState(for: st, specifier: imp.specifier, attributes: imp.attributes)
            if imp.phase == "source" {
                if dep.moduleSourceRoot == nil {
                    throw VMError.jsException("SyntaxError: Module '\(imp.specifier)' does not have a source phase representation")
                }
                continue
            }
            for b in imp.bindings {
                if let impName = b.importedName {
                    var rs: Set<String> = []
                    let res = try resolveExport(dep, exportName: impName, resolveSet: &rs)
                    switch res {
                    case .notFound, .ambiguous:
                        throw VMError.jsException("SyntaxError: Module '\(imp.specifier)' does not provide an unambiguous export named '\(impName)'")
                    case .source(let targetKey):
                        if states[targetKey]?.moduleSourceRoot == nil {
                            throw VMError.jsException("SyntaxError: Module '\(imp.specifier)' export '\(impName)' does not have a source phase representation")
                        }
                    case .local, .namespace:
                        break
                    }
                }
            }
        }
        for re in compiled.reexports {
            if let impName = re.importedName {
                let dep = try depState(for: st, specifier: re.specifier, attributes: re.attributes)
                var rs: Set<String> = []
                let res = try resolveExport(dep, exportName: impName, resolveSet: &rs)
                if res == .notFound || res == .ambiguous {
                    throw VMError.jsException("SyntaxError: Module '\(re.specifier)' does not provide an unambiguous export named '\(impName)'")
                }
            }
        }

        // Link dependencies first so their namespaces exist if needed
        for req in compiled.requestedModules {
            let dep = try depState(for: st, specifier: req.specifier, attributes: req.attributes)
            try linkGraph(vm: vm, dep, visited: &visited)
        }

        // Build Module Namespace Object with live getters (sorted keys handled by buildModuleNamespace)
        var visNames: Set<String> = []
        let allNames = try collectExportedNames(st, visited: &visNames)
        var exportGetters: [(name: String, getter: HostRoot)] = []
        for name in allNames.sorted() {
            var rs: Set<String> = []
            let res = try resolveExport(st, exportName: name, resolveSet: &rs)
            switch res {
            case .notFound, .ambiguous:
                continue
            case .local(let targetKey, let targetExportName):
                let g = try vm.registerNativeFunction({ [weak self] vm, _, _ in
                    guard let target = self?.states[targetKey] else {
                        throw VMError.jsException("ReferenceError: Module not linked")
                    }
                    if target.isAssetModule, let nsR = target.nsRoot {
                        return try vm.getPropertyThrowing(vm.getRoot(nsR), atomId: vm.internAtom("default"))
                    }
                    guard let liveGetter = target.liveGetters[targetExportName] else {
                        throw VMError.jsException("ReferenceError: Cannot access '\(name)' before initialization")
                    }
                    return try vm.call(vm.getRoot(liveGetter), thisVal: .undefined, args: [])
                }, name: "", length: 0)
                exportGetters.append((name: name, getter: vm.pinRoot(g)))
            case .namespace(let targetKey):
                let g = try vm.registerNativeFunction({ [weak self] vm, _, _ in
                    guard let target = self?.states[targetKey], let nsR = target.nsRoot else {
                        throw VMError.jsException("ReferenceError: Module namespace not linked")
                    }
                    return vm.getRoot(nsR)
                }, name: "", length: 0)
                exportGetters.append((name: name, getter: vm.pinRoot(g)))
            case .source(let targetKey):
                let g = try vm.registerNativeFunction({ [weak self] vm, _, _ in
                    guard let target = self?.states[targetKey], let srcR = target.moduleSourceRoot else {
                        throw VMError.jsException("ReferenceError: Module source is not available")
                    }
                    return vm.getRoot(srcR)
                }, name: "", length: 0)
                exportGetters.append((name: name, getter: vm.pinRoot(g)))
            }
        }
        // The first namespace is a root before the second one is built, and the second one reads
        // the getters from their roots again: a GC can move all of them.
        let nsObj = try vm.buildModuleNamespace(exports: exportGetters.map { ($0.name, vm.getRoot($0.getter)) })
        st.nsRoot = vm.pinRoot(nsObj)
        let defNsObj = try vm.buildModuleNamespace(
            exports: exportGetters.map { ($0.name, vm.getRoot($0.getter)) },
            isDeferred: true,
            ensureEvaluated: { [weak self] vm in
                guard let self else { return }
                try self.ensureSyncEvaluated(vm: vm, st)
            })
        st.deferredNsRoot = vm.pinRoot(defNsObj)
        for eg in exportGetters { vm.unpinRoot(eg.getter) }
        st.linked = true
    }

    private func isModuleSCCEvaluated(_ st: ModuleState) -> Bool {
        if let root = st.cycleRoot {
            return root.status == .evaluated
        }
        return st.status == .evaluated
    }

    private func gatherAsyncTransitiveDeps(_ st: ModuleState, seen: inout Set<String>) throws -> [ModuleState] {
        var result: [ModuleState] = []
        if !seen.insert(st.cacheKey).inserted { return result }
        if st.isAssetModule || st.moduleType == "source" { return result }
        guard let compiled = st.compiled else { return result }
        if st.status == .evaluating || isModuleSCCEvaluated(st) { return result }
        if st.ownHasTLA {
            result.append(st)
            return result
        }
        var resultKeys: Set<String> = []
        for req in compiled.requestedModules where req.phase != "source" {
            let dep = try depState(for: st, specifier: req.specifier, attributes: req.attributes)
            let additional = try gatherAsyncTransitiveDeps(dep, seen: &seen)
            for m in additional {
                if resultKeys.insert(m.cacheKey).inserted {
                    result.append(m)
                }
            }
        }
        return result
    }

    private func isReadyForSyncExecution(_ st: ModuleState, visited: inout Set<String>) -> Bool {
        if st.isAssetModule || st.moduleType == "source" { return true }
        if !visited.insert(st.cacheKey).inserted { return true }
        if isModuleSCCEvaluated(st) { return true }
        if st.status == .evaluating || st.status == .evaluatingAsync { return false }
        guard let compiled = st.compiled else { return true }
        if st.ownHasTLA { return false }
        for req in compiled.requestedModules where req.phase != "source" {
            if let dep = try? depState(for: st, specifier: req.specifier, attributes: req.attributes) {
                if !isReadyForSyncExecution(dep, visited: &visited) { return false }
            }
        }
        return true
    }

    private func ensureSyncEvaluated(vm: JSVM, _ st: ModuleState) throws {
        let target = st.cycleRoot ?? st
        if target.status == .evaluated && (target.evalError != nil || target.evalErrorRoot != nil) {
            try rethrowRecordedError(vm: vm, target)
        }
        if isModuleSCCEvaluated(st) { return }
        var vis: Set<String> = []
        guard isReadyForSyncExecution(st, visited: &vis) else {
            throw VMError.jsException("TypeError: Deferred module is not ready for synchronous execution")
        }
        _ = try evaluateModule(vm: vm, st)
    }

    private func hasPendingAsyncSubgraph(_ st: ModuleState, visited: inout Set<String>) -> Bool {
        if !visited.insert(st.cacheKey).inserted { return false }
        if isModuleSCCEvaluated(st) { return false }
        if st.status == .evaluatingAsync { return true }
        guard let compiled = st.compiled else { return false }
        if st.ownHasTLA { return true }
        for req in compiled.requestedModules where req.phase != "source" {
            if let dep = try? depState(for: st, specifier: req.specifier, attributes: req.attributes) {
                if hasPendingAsyncSubgraph(dep, visited: &visited) { return true }
            }
        }
        return false
    }

    private func asyncModuleExecutionFulfilled(vm: JSVM, _ st: ModuleState) throws {
        if st.status == .evaluated { return }
        st.status = .evaluated
        if let pRoot = st.evalPromiseRoot {
            try vm.settleIntrinsicPromise(vm.getRoot(pRoot), fulfilled: true, value: .undefined)
        }
        let parents = st.asyncParentModules.sorted { $0.asyncEvalOrder < $1.asyncEvalOrder }
        st.asyncParentModules.removeAll()
        for parent in parents {
            if parent.status == .evaluated { continue }
            parent.pendingAsyncDependencies -= 1
            if parent.pendingAsyncDependencies == 0, let gateRoot = parent.gatePromiseRoot {
                try vm.settleIntrinsicPromise(vm.getRoot(gateRoot), fulfilled: true, value: .undefined)
            }
        }
    }

    private func asyncModuleExecutionRejected(vm: JSVM, _ st: ModuleState, reason: JSValue) throws {
        if st.status == .evaluated { return }
        let rPin = vm.pinRoot(reason)
        st.evalErrorRoot = rPin
        st.status = .evaluated
        if let pRoot = st.evalPromiseRoot {
            try vm.settleIntrinsicPromise(vm.getRoot(pRoot), fulfilled: false, value: vm.getRoot(rPin))
        }
        let parents = st.asyncParentModules
        st.asyncParentModules.removeAll()
        for parent in parents {
            if parent.status == .evaluated { continue }
            try asyncModuleExecutionRejected(vm: vm, parent, reason: vm.getRoot(rPin))
        }
    }

    /// Evaluates `st` and returns either its completion Promise (for async / async-dependent modules)
    /// or `.undefined` (for synchronous completion).
    private func evaluateModule(vm: JSVM, _ st: ModuleState) throws -> JSValue {
        if st.status == .evaluated || st.status == .evaluating || st.status == .evaluatingAsync {
            if st.onStack {
                return .undefined
            }
            let target = st.cycleRoot ?? st
            if target.status == .evaluated && (target.evalError != nil || target.evalErrorRoot != nil) {
                try rethrowRecordedError(vm: vm, target)
            }
            if let ep = target.evalPromiseRoot {
                return vm.getRoot(ep)
            }
            return .undefined
        }
        st.status = .evaluating
        st.dfsIndex = nextDfsIndex
        st.dfsAncestorIndex = nextDfsIndex
        nextDfsIndex += 1
        st.onStack = true
        dfsStack.append(st)

        guard var compiled = st.compiled else {
            st.status = .evaluated
            st.onStack = false
            st.cycleRoot = st
            if let last = dfsStack.last, last === st { dfsStack.removeLast() }
            if dfsStack.isEmpty { nextDfsIndex = 0 }
            return .undefined
        }
        var asyncVis: Set<String> = []
        let needsAsyncWrapper = !st.ownHasTLA && hasPendingAsyncSubgraph(st, visited: &asyncVis)
        if needsAsyncWrapper && !compiled.hasTopLevelAwait {
            compiled = try JSCompiler.compileModule(st.source, moduleName: st.path, forceAsync: true, debugStatements: debugStatementsMode)
            st.compiled = compiled
        }

        // Build importsArr from already-linked dependency namespaces (using deferredNsRoot for `import defer`)
        let importsArr = try vm.allocSVArray(capacity: compiled.imports.count)
        let impArrPin = vm.pinRoot(importsArr)
        defer { vm.unpinRoot(impArrPin) }
        for imp in compiled.imports {
            let dep = try depState(for: st, specifier: imp.specifier, attributes: imp.attributes)
            let nsToPass: HostRoot
            if imp.phase == "source" {
                guard let srcRoot = dep.moduleSourceRoot else {
                    throw VMError.jsException("SyntaxError: Module '\(imp.specifier)' does not have a source phase representation")
                }
                nsToPass = srcRoot
            } else if imp.phase == "defer" {
                nsToPass = dep.deferredNsRoot ?? dep.nsRoot!
            } else {
                nsToPass = dep.nsRoot!
            }
            try vm.arrayPush(arrayVal: vm.getRoot(impArrPin), element: vm.getRoot(nsToPass))
        }

        let loaded = try loadTestCode(compiled.bytecode, sourceURL: st.path, mapped: mappedMode, on: vm)
        let execFn = try vm.run(loaded)
        let execPin = vm.pinRoot(execFn)
        defer { vm.unpinRoot(execPin) }

        let regExportFn = try vm.registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[0]) else { return .undefined }
            st.liveGetters[name] = vm.pinRoot(args[1])
            return .undefined
        }, name: "__ch_mod_export", length: 2)
        let regPin = vm.pinRoot(regExportFn)
        defer { vm.unpinRoot(regPin) }

        let evalDepsFn = try vm.registerNativeFunction({ [weak self] vm, _, _ in
            guard let self else { return .undefined }
            // ES2025 InnerModuleEvaluation: build flattened evaluationList
            var evaluationList: [ModuleState] = []
            var seenEvalKeys: Set<String> = []
            for req in compiled.requestedModules {
                if req.phase == "source" { continue }
                let dep = try self.depState(for: st, specifier: req.specifier, attributes: req.attributes)
                if req.phase == "defer" {
                    var seenGather: Set<String> = []
                    let additional = try self.gatherAsyncTransitiveDeps(dep, seen: &seenGather)
                    for m in additional {
                        if seenEvalKeys.insert(m.cacheKey).inserted {
                            evaluationList.append(m)
                        }
                    }
                } else {
                    if seenEvalKeys.insert(dep.cacheKey).inserted {
                        evaluationList.append(dep)
                    }
                }
            }

            var seenPendingRoots: Set<String> = []
            for dep in evaluationList {
                if dep.status == .linked {
                    _ = try self.evaluateModule(vm: vm, dep)
                }
                if dep.status == .evaluating && dep.onStack {
                    st.dfsAncestorIndex = min(st.dfsAncestorIndex, dep.dfsAncestorIndex)
                } else if dep.status == .evaluatingAsync && dep.onStack {
                    st.dfsAncestorIndex = min(st.dfsAncestorIndex, dep.dfsAncestorIndex)
                    if seenPendingRoots.insert(dep.cacheKey).inserted {
                        st.pendingAsyncDependencies += 1
                        dep.asyncParentModules.append(st)
                    }
                } else {
                    let target = dep.cycleRoot ?? dep
                    if target.status == .evaluated && (target.evalError != nil || target.evalErrorRoot != nil) {
                        try self.rethrowRecordedError(vm: vm, target)
                    }
                    if target.status == .evaluatingAsync {
                        if seenPendingRoots.insert(target.cacheKey).inserted {
                            st.pendingAsyncDependencies += 1
                            target.asyncParentModules.append(st)
                        }
                    }
                }
            }
            if st.pendingAsyncDependencies > 0 {
                let gateP = try vm.createIntrinsicPromise()
                st.gatePromiseRoot = vm.pinRoot(gateP)
                return vm.getRoot(st.gatePromiseRoot!)
            }
            return .undefined
        }, name: "__ch_mod_eval_deps", length: 0)
        let evalDepsPin = vm.pinRoot(evalDepsFn)
        defer { vm.unpinRoot(evalDepsPin) }

        do {
            let evalResult = try vm.call(vm.getRoot(execPin), thisVal: .undefined, args: [
                vm.getRoot(impArrPin),
                vm.getRoot(regPin),
                vm.getRoot(evalDepsPin)
            ])
            let resPin = vm.pinRoot(evalResult)
            defer { vm.unpinRoot(resPin) }

            let isAsyncEval = st.ownHasTLA || st.pendingAsyncDependencies > 0
            if isAsyncEval {
                st.asyncEvaluation = true
                st.asyncEvalOrder = nextAsyncEvalOrder
                nextAsyncEvalOrder += 1
                st.status = .evaluatingAsync
                let capPromise = try vm.createIntrinsicPromise()
                st.evalPromiseRoot = vm.pinRoot(capPromise)

                let onFul = try vm.registerNativeFunction({ [weak self] vm, _, _ in
                    guard let self else { return .undefined }
                    try self.asyncModuleExecutionFulfilled(vm: vm, st)
                    return .undefined
                }, name: "", length: 1)
                let fulPin = vm.pinRoot(onFul)
                defer { vm.unpinRoot(fulPin) }
                let onRej = try vm.registerNativeFunction({ [weak self] vm, _, args in
                    guard let self else { return .undefined }
                    let reason = args.first ?? .undefined
                    try self.asyncModuleExecutionRejected(vm: vm, st, reason: reason)
                    return .undefined
                }, name: "", length: 1)
                let rejPin = vm.pinRoot(onRej)
                defer { vm.unpinRoot(rejPin) }
                _ = try vm.performPromiseThen(
                    vm.getRoot(resPin),
                    onFulfilled: vm.getRoot(fulPin),
                    onRejected: vm.getRoot(rejPin)
                )
            } else if let pState = vm.inspectPromiseState(vm.getRoot(resPin)), pState.state == 2 {
                // Synchronous body compiled with `forceAsync` threw synchronously: propagate it.
                throw vm.throwJSValue(pState.value)
            }

            if st.dfsAncestorIndex == st.dfsIndex {
                while let top = dfsStack.popLast() {
                    top.onStack = false
                    top.cycleRoot = st
                    if !top.asyncEvaluation {
                        top.status = .evaluated
                    }
                    if top === st { break }
                }
                if dfsStack.isEmpty { nextDfsIndex = 0 }
            }

            if let ep = st.evalPromiseRoot {
                return vm.getRoot(ep)
            }
            return .undefined
        } catch {
            let rawErrRoot: HostRoot? = vm.peekPendingExceptionValue().map { vm.pinRoot($0) }
            st.evalError = error
            st.evalErrorRoot = rawErrRoot
            st.status = .evaluated
            if st.onStack {
                while let top = dfsStack.popLast() {
                    top.onStack = false
                    top.status = .evaluated
                    top.cycleRoot = st
                    if top.evalError == nil { top.evalError = error }
                    if top.evalErrorRoot == nil, let r = rawErrRoot {
                        top.evalErrorRoot = (top === st) ? r : vm.pinRoot(vm.getRoot(r))
                    }
                    if top === st { break }
                }
                if dfsStack.isEmpty { nextDfsIndex = 0 }
            }
            throw error
        }
    }

    func loadAndEvaluate(vm: JSVM, path: String, options: JSValue, phase: String) throws -> JSValue {
        // Check import attributes (`with { type: "json" | "text" | "bytes" }`)
        var moduleType = "js"
        if options.isObject || options.isClosure {
            let withVal = try vm.getPropertyThrowing(options, atomId: vm.internAtom("with"))
            if withVal.isObject || withVal.isClosure {
                let typeVal = try vm.getPropertyThrowing(withVal, atomId: vm.internAtom("type"))
                if let t = vm.readString(typeVal) {
                    if t == "json" || t == "text" || t == "bytes" {
                        moduleType = t
                    } else {
                        throw VMError.jsException("TypeError: Unsupported import attribute type '\(t)'")
                    }
                }
            }
        }
        let st = try parseGraph(vm: vm, path: path, moduleType: moduleType)
        if phase == "source" {
            if let srcR = st.moduleSourceRoot {
                return vm.getRoot(srcR)
            }
            throw VMError.jsException("SyntaxError: Source phase import is not available for JS source text modules")
        }
        var linkVis: Set<String> = []
        try linkGraph(vm: vm, st, visited: &linkVis)
        if phase == "defer" {
            var vis: Set<String> = []
            let evaluationList = try gatherAsyncTransitiveDeps(st, seen: &vis)
            let defNsPin = st.deferredNsRoot ?? st.nsRoot!
            if evaluationList.isEmpty {
                return vm.getRoot(defNsPin)
            }
            var asyncDeps: [HostRoot] = []
            defer {
                for p in asyncDeps { vm.unpinRoot(p) }
            }
            for dep in evaluationList {
                let r = try evaluateModule(vm: vm, dep)
                if vm.inspectPromiseState(r) != nil {
                    asyncDeps.append(vm.pinRoot(r))
                }
            }
            if asyncDeps.isEmpty {
                return vm.getRoot(defNsPin)
            }
            let allP = try vm.safePerformPromiseAll(asyncDeps)
            let allPin = vm.pinRoot(allP)
            defer { vm.unpinRoot(allPin) }
            let retDef = try vm.registerNativeFunction({ vm, _, _ in vm.getRoot(defNsPin) }, name: "", length: 0)
            let retPin = vm.pinRoot(retDef)
            defer { vm.unpinRoot(retPin) }
            return try vm.performPromiseThen(vm.getRoot(allPin), onFulfilled: vm.getRoot(retPin))
        }
        let evalRes = try evaluateModule(vm: vm, st)
        if vm.inspectPromiseState(evalRes) != nil, let nsPin = st.nsRoot {
            let resPin = vm.pinRoot(evalRes)
            defer { vm.unpinRoot(resPin) }
            let retNsFn = try vm.registerNativeFunction({ vm, _, _ in
                vm.getRoot(nsPin)
            }, name: "", length: 0)
            let rPin = vm.pinRoot(retNsFn)
            defer { vm.unpinRoot(rPin) }
            return try vm.performPromiseThen(vm.getRoot(resPin), onFulfilled: vm.getRoot(rPin))
        }
        return vm.getRoot(st.nsRoot!)
    }
}

func runSingleTest(
    path: String,
    relPath: String,
    compiledHarness: [String: BytecodeModule],
    useAOT: Bool,
    linkedAOT: Bool,
    useJIT: Bool,
    fuelLimit: Int64
) -> TestOutcome {
    guard let src = try? String(contentsOfFile: path, encoding: .utf8) else {
        return .fail("IOError: failed to read file")
    }
    let meta = parseFrontmatter(src)
    let isModuleTest = meta.flags.contains("module")

    let isAsync = meta.flags.contains("async")
    let testSource = (!isModuleTest && meta.flags.contains("onlyStrict")) ? "\"use strict\";\n" + src : src
    let expectParseError = (meta.negativePhase == "parse" || meta.negativePhase == "early")
    let expectResolutionError = (meta.negativePhase == "resolution")
    let expectRuntimeError = (meta.negativePhase == "runtime")

    let bc: BytecodeModule?
    if isModuleTest {
        do {
            _ = try JSCompiler.compileModule(testSource, moduleName: path)
            bc = nil
        } catch {
            if expectParseError {
                return .pass
            }
            return .fail("CompileError: \(error)")
        }
    } else {
        do {
            bc = try JSCompiler.compile(testSource, moduleName: path, debugStatements: debugStatementsMode)
        } catch {
            if expectParseError {
                return .pass
            }
            return .fail("CompileError: \(error)")
        }
    }

    if expectParseError {
        return .fail("Expected parse/early \(meta.negativeType ?? "Error"), but compiled cleanly")
    }

    let vm: JSVM
    do {
        vm = try TestVMSource.make()
    } catch {
        return .fail("Cannot make the test VM: \(error)")
    }
    if debugHookMode {
        vm.onDebugEvent = { _, _, _, _ in true }
        vm.setDebuggerEnabled(true)
    }
    if useJIT {
        vm.jitThreshold = 1
        vm.jitEnabled = true
    }
    if fuelLimit > 0 {
        vm.setFuelBudget(fuelLimit)
    }
    let asyncState = AsyncTestState()
    let moduleLoader = Test262ModuleLoader()
    let agentCoordinator = Test262AgentCoordinator(fuelLimit: fuelLimit)
    let mainTimers = Test262TimerQueue()
    defer {
        agentCoordinator.shutdownAndJoin()
        mainTimers.clearAll(on: vm)
    }
    vm.canBlock = !meta.flags.contains("CanBlockIsFalse")
    vm.onRealmCreated = { vm in
        vm.dynamicCodeCompiler = .javaScript
    }
    vm.evalSourceHandler = { vm, src in
        let mod: BytecodeModule
        do {
            let ctx = EvalCompileContext(isDirect: false, isGlobalVarEnv: true)
            mod = try JSCompiler.compileEval(src, moduleName: "<ShadowRealm>", context: ctx)
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let loaded = try vm.loadModule(mod)
        return try vm.runEval(loaded, thisVal: .object(vm.globalObject), envObj: .undefined)
    }

    vm.dynamicImportHandler = { vm, referrer, specifier, options, phase in
        let resolved = moduleLoader.resolvePath(referrer: referrer, specifier: specifier)
        return try moduleLoader.loadAndEvaluate(vm: vm, path: resolved, options: options, phase: phase)
    }

    do {
        try installTest262HostHelpers(on: vm, asyncState: asyncState, isAsync: isAsync, agentCoordinator: agentCoordinator)
        if meta.includes.contains("atomicsHelper.js") {
            try mainTimers.install(on: vm)
        }
        if !meta.flags.contains("raw") {
            if let staMod = compiledHarness["sta.js"] {
                let l = try vm.loadModule(staMod)
                _ = try vm.run(l)
            }
            if let assertMod = compiledHarness["assert.js"] {
                let l = try vm.loadModule(assertMod)
                _ = try vm.run(l)
            }
            for inc in meta.includes {
                if inc == "sta.js" || inc == "assert.js" { continue }
                if let hMod = compiledHarness[inc] {
                    let l = try vm.loadModule(hMod)
                    _ = try vm.run(l)
                } else {
                    return .fail("Missing harness file: \(inc)")
                }
            }
        }
        var keepAotLib: CompiledAOTLibrary? = nil
        defer { withExtendedLifetime(keepAotLib) {} }
        var topModuleRejection: String? = nil
        if isModuleTest {
            let modRes = try moduleLoader.loadAndEvaluate(vm: vm, path: path, options: .undefined, phase: "eval")
            if vm.inspectPromiseState(modRes) != nil {
                let modPin = vm.pinRoot(modRes)
                defer { vm.unpinRoot(modPin) }
                let onReject = try vm.registerNativeFunction({ vm, _, args in
                    let reason = args.first ?? .undefined
                    topModuleRejection = (try? vm.toJSString(reason)) ?? "Error"
                    return .undefined
                }, name: "", length: 1)
                let rejPin = vm.pinRoot(onReject)
                defer { vm.unpinRoot(rejPin) }
                _ = try vm.performPromiseThen(vm.getRoot(modPin), onFulfilled: .undefined, onRejected: vm.getRoot(rejPin))
            }
        } else if let bc {
            let canonicalPath = URL(fileURLWithPath: path).standardizedFileURL.path
            // Linked AOT code attaches only to file-mapped modules.
            let loaded = try loadTestCode(bc, sourceURL: canonicalPath, mapped: linkedAOT || mappedMode, on: vm)
            if useAOT {
                let sym = "t262_" + String(abs(relPath.hashValue))
                let lib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: sym, linked: linkedAOT))
                keepAotLib = lib
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                _ = try vm.run(loaded)
            } else {
                _ = try vm.run(loaded)
            }
        }
        try vm.drainMicrotasks()
        if isAsync && !asyncState.done && (agentCoordinator.hasActiveWorkers || vm.hasPendingAtomicAsyncWaiters || mainTimers.hasPending) {
            let asyncDeadline = ChamoisPlatform.monotonicNanoseconds() &+ 20_000_000_000
            while !asyncState.done {
                _ = try mainTimers.fireDueTimers(on: vm)
                _ = try vm.pollAtomicAsyncWaiters()
                try vm.drainMicrotasks()
                if asyncState.done { break }
                if !agentCoordinator.hasActiveWorkers && !vm.hasPendingAtomicAsyncWaiters && !mainTimers.hasPending {
                    break
                }
                if ChamoisPlatform.monotonicNanoseconds() >= asyncDeadline { break }
                ch_sleep_us(1000)
            }
        }
        try vm.drainFinalizerJobs()
        if let rejMsg = topModuleRejection {
            throw VMError.jsException(rejMsg)
        }
        if isAsync {
            if let asyncErr = asyncState.error {
                if expectRuntimeError {
                    if let expectedType = meta.negativeType {
                        return asyncErr.contains(expectedType)
                            ? .pass
                            : .fail("Wrong async error (expected \(expectedType)): \(asyncErr)")
                    }
                    return .pass
                }
                return .fail("VMError: JSException: \(asyncErr)")
            }
            if !asyncState.done {
                return .fail("AsyncError: $DONE was never called")
            }
        }
        if expectRuntimeError || expectResolutionError {
            return .fail("Expected \(meta.negativePhase ?? "runtime") \(meta.negativeType ?? "Error"), but finished cleanly")
        }
        return .pass
    } catch let err as VMError {
        if expectRuntimeError || expectResolutionError {
            if let expectedType = meta.negativeType {
                if case .jsException(let msg) = err, msg.contains(expectedType) {
                    return .pass
                }
                return .fail("Wrong runtime error (expected \(expectedType)): \(err)")
            }
            return .pass
        }
        return .fail("VMError: \(err)")
    } catch {
        return .fail("Error: \(error)")
    }
}

func normalizeReason(_ msg: String) -> String {
    // Group similar parse/runtime errors by stripping line/col numbers and test-specific payloads
    if msg.hasPrefix("CompileError: ParseError(") {
        if let close = msg.range(of: "): ") {
            return "ParseError: " + String(msg[close.upperBound...])
        }
    }
    if msg.hasPrefix("CompileError: LexError(") {
        if let close = msg.range(of: "): ") {
            return "LexError: " + String(msg[close.upperBound...])
        }
    }
    if msg.hasPrefix("VMError: JSException: ") {
        let rest = String(msg.dropFirst("VMError: JSException: ".count))
        if rest.count > 90 { return "JSException: " + String(rest.prefix(90)) + "..." }
        return "JSException: " + rest
    }
    if msg.count > 100 { return String(msg.prefix(100)) + "..." }
    return msg
}

// MARK: - CLI

/// A test path with `/` separators on all platforms, so one expectation file serves all of them.
func portableTestPath(_ rel: String) -> String {
    rel.replacingOccurrences(of: "\\", with: "/")
}

var test262Root = ".test262"
var suites: [String] = []
var filterSubstr: String? = nil
var showTopFailures = 15
var showSampleFails = 0
var useAOT = false
var linkedAOT = false
var useJIT = false
var fuelLimit: Int64 = 80_000_000
var excludeSubstrs: [String] = []
var expectFailuresPath: String? = nil
var writeFailuresPath: String? = nil

let args = CommandLine.arguments
var argIdx = 1
while argIdx < args.count {
    switch args[argIdx] {
    case "--root":
        argIdx += 1; if argIdx < args.count { test262Root = args[argIdx] }
    case "--suite":
        argIdx += 1; if argIdx < args.count { suites.append(args[argIdx]) }
    case "--filter":
        argIdx += 1; if argIdx < args.count { filterSubstr = args[argIdx] }
    case "--failures":
        argIdx += 1; if argIdx < args.count { showTopFailures = Int(args[argIdx]) ?? 15 }
    case "--samples":
        argIdx += 1; if argIdx < args.count { showSampleFails = Int(args[argIdx]) ?? 10 }
    case "--aot":
        useAOT = true
    case "--aot-linked":
        useAOT = true
        linkedAOT = true
    case "--mapped":
        // Loads the test scripts and modules from `.chbc` images with trusted bytecode, like a release
        // app. Read by `mappedMode`.
        break
    case "--jit":
        useJIT = true
    case "--fuel":
        // 0 gives no fuel limit. Many C fast paths are off while a VM has a fuel limit (array
        // callbacks, nested calls of builtins), so only a run with `--fuel 0` tests them.
        argIdx += 1; if argIdx < args.count { fuelLimit = Int64(args[argIdx]) ?? 5_000_000 }
    case "--debug-statements", "--debug-hook":
        break
    case "--nursery-kb":
        // Read by `nurseryKBOverride`.
        argIdx += 1
    case "--vm":
        // Read by `TestVMSource.current`.
        argIdx += 1
    case "--exclude":
        // Skips the tests whose path (relative to `test/`) contains the text. Repeatable.
        argIdx += 1; if argIdx < args.count { excludeSubstrs.append(args[argIdx]) }
    case "--expect-failures":
        // A file with one test path per line (`#` starts a comment): the tests that are known to
        // fail. The runner exits with status 1 when a test that is not in the file fails.
        argIdx += 1; if argIdx < args.count { expectFailuresPath = args[argIdx] }
    case "--write-failures":
        // Writes the paths of the failed tests to a file, in the `--expect-failures` format.
        argIdx += 1; if argIdx < args.count { writeFailuresPath = args[argIdx] }
    default:
        suites.append(args[argIdx])
    }
    argIdx += 1
}

if suites.isEmpty {
    suites = ["built-ins/JSON", "language/types", "built-ins/Math"]
}

// An absolute root gives each module one path. With a relative root, a module that imports
// itself gets a second path, and 28 module tests fail.
test262Root = URL(fileURLWithPath: test262Root).standardizedFileURL.path

let fm = FileManager.default
let harnessDir = (test262Root as NSString).appendingPathComponent("harness")
guard fm.fileExists(atPath: harnessDir) else {
    FileHandle.standardError.write(Data("Error: test262 not found at '\(test262Root)'. Run scripts/fetch-test262.sh first.\n".utf8))
    ChamoisPlatform.exitProcess(1)
}

var compiledHarness: [String: BytecodeModule] = [:]
if let hFiles = try? fm.contentsOfDirectory(atPath: harnessDir) {
    for f in hFiles where f.hasSuffix(".js") {
        let p = (harnessDir as NSString).appendingPathComponent(f)
        if let txt = try? String(contentsOfFile: p, encoding: .utf8),
           let mod = try? JSCompiler.compile(txt, moduleName: "harness/\(f)", debugStatements: debugStatementsMode) {
            compiledHarness[f] = mod
        }
    }
}

let testBase = (test262Root as NSString).appendingPathComponent("test")
let finalHarness = compiledHarness
let finalUseAOT = useAOT
let finalLinkedAOT = linkedAOT
let finalUseJIT = useJIT
let finalFuel = fuelLimit

var grandTotal = 0
var grandPass = 0
var grandSkip = 0
var grandFail = 0
var globalReasons: [String: Int] = [:]
var sampleFailures: [(String, String)] = []
var failedTests: [String] = []
var passedTests: Set<String> = []

let tStart = ChamoisPlatform.monotonicNanoseconds()

for suite in suites {
    let suiteDir = (testBase as NSString).appendingPathComponent(suite)
    var files: [(full: String, rel: String)] = []
    if let enumerator = fm.enumerator(atPath: suiteDir) {
        for case let rel as String in enumerator {
            guard rel.hasSuffix(".js"), !rel.contains("_FIXTURE") else { continue }
            let fullRel = (suite as NSString).appendingPathComponent(rel)
            if let filterSubstr, !fullRel.contains(filterSubstr) { continue }
            if excludeSubstrs.contains(where: { fullRel.contains($0) }) { continue }
            files.append(((suiteDir as NSString).appendingPathComponent(rel), fullRel))
        }
    }
    files.sort { $0.rel < $1.rel }

    struct OutcomeBuffer: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<TestOutcome>
    }

    let count = files.count
    let results = UnsafeMutablePointer<TestOutcome>.allocate(capacity: max(count, 1))
    results.initialize(repeating: .skip(""), count: max(count, 1))
    defer {
        results.deinitialize(count: max(count, 1))
        results.deallocate()
    }
    let outBuf = OutcomeBuffer(ptr: results)

    let snapshotFiles = files
    DispatchQueue.concurrentPerform(iterations: count) { i in
        outBuf.ptr[i] = runSingleTest(
            path: snapshotFiles[i].full,
            relPath: snapshotFiles[i].rel,
            compiledHarness: finalHarness,
            useAOT: finalUseAOT,
            linkedAOT: finalLinkedAOT,
            useJIT: finalUseJIT,
            fuelLimit: finalFuel
        )
    }

    var pass = 0, skip = 0, fail = 0
    for i in 0..<count {
        switch results[i] {
        case .pass:
            pass += 1
            passedTests.insert(portableTestPath(files[i].rel))
        case .skip:
            skip += 1
        case .fail(let reason):
            fail += 1
            failedTests.append(portableTestPath(files[i].rel))
            let key = normalizeReason(reason)
            globalReasons[key, default: 0] += 1
            if sampleFailures.count < showSampleFails {
                sampleFailures.append((files[i].rel, reason))
            }
        }
    }

    let executed = pass + fail
    let pct = executed > 0 ? (Double(pass) * 100.0 / Double(executed)) : 0.0
    let paddedSuite = suite.count >= 28 ? suite : suite + String(repeating: " ", count: 28 - suite.count)
    print("\(paddedSuite)  \(String(format: "pass=%4d  fail=%4d  skip=%3d  (%.1f%% of %d)", pass, fail, skip, pct, executed))")
    grandTotal += count
    grandPass += pass
    grandSkip += skip
    grandFail += fail
}

let elapsedMs = Double(ChamoisPlatform.monotonicNanoseconds() - tStart) / 1_000_000.0
let grandExec = grandPass + grandFail
let grandPct = grandExec > 0 ? (Double(grandPass) * 100.0 / Double(grandExec)) : 0.0
print(String(format: "TOTAL: pass=%d fail=%d skip=%d (%.1f%% of %d) in %.0f ms",
             grandPass, grandFail, grandSkip, grandPct, grandExec, elapsedMs))

if showTopFailures > 0 && !globalReasons.isEmpty {
    print("\nTop failure reasons:")
    for (reason, cnt) in globalReasons.sorted(by: { $0.value > $1.value }).prefix(showTopFailures) {
        print("  \(String(format: "%5d", cnt))  \(reason)")
    }
}

if !sampleFailures.isEmpty {
    print("\nSample failures:")
    for (rel, reason) in sampleFailures {
        print("  \(rel): \(reason)")
    }
}

failedTests.sort()

if let writeFailuresPath {
    let header = "# Test262 tests that are known to fail (one path per line, relative to test/).\n"
        + "# Update: swift run -c release chamois-test262 <suites> --write-failures <this file>\n"
    let body = failedTests.isEmpty ? "" : failedTests.joined(separator: "\n") + "\n"
    do {
        try Data((header + body).utf8).write(to: URL(fileURLWithPath: writeFailuresPath))
        print("\nWrote \(failedTests.count) failing test paths to \(writeFailuresPath)")
    } catch {
        FileHandle.standardError.write(Data("Error: cannot write '\(writeFailuresPath)': \(error.localizedDescription)\n".utf8))
        ChamoisPlatform.exitProcess(1)
    }
}

if let expectFailuresPath {
    guard let text = try? String(contentsOfFile: expectFailuresPath, encoding: .utf8) else {
        FileHandle.standardError.write(Data("Error: cannot read '\(expectFailuresPath)'\n".utf8))
        ChamoisPlatform.exitProcess(1)
    }
    var expected: Set<String> = []
    for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
        let entry = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map {
            $0.trimmingCharacters(in: .whitespaces)
        } ?? ""
        if !entry.isEmpty { expected.insert(entry) }
    }
    let unexpected = failedTests.filter { !expected.contains($0) }
    let nowPassing = expected.filter { passedTests.contains($0) }.sorted()
    if !nowPassing.isEmpty {
        print("\nNote: \(nowPassing.count) tests in \(expectFailuresPath) pass now. Remove them from the file:")
        for rel in nowPassing { print("  \(rel)") }
    }
    if grandExec == 0 {
        FileHandle.standardError.write(Data("Error: no test ran\n".utf8))
        ChamoisPlatform.exitProcess(1)
    }
    if !unexpected.isEmpty {
        print("\nFAILED: \(unexpected.count) tests fail that are not in \(expectFailuresPath):")
        for rel in unexpected { print("  \(rel)") }
        ChamoisPlatform.exitProcess(1)
    }
    print("\nOK: no failures other than the \(expected.count) in \(expectFailuresPath)")
}
