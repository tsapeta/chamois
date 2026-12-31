import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Dispatch

/// Implements `node:child_process` (`spawnSync`, `execFileSync`, `execSync`, `spawn`, `execFile`, `exec`).
/// Disabled in `NodeBuiltinsOptions.sandboxed`.
enum NodeChildProcess {
    private static let streamAsyncIterKey = "__ch_node_cp_streamAsyncIter"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 10))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.defineMethod(on: o(), name: "spawnSync", length: 3, snapshotKey: "chamois.node.cp.spawnSync", vm: vm, spawnSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "execFileSync", length: 3, snapshotKey: "chamois.node.cp.execFileSync", vm: vm, execFileSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "execSync", length: 2, snapshotKey: "chamois.node.cp.execSync", vm: vm, execSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "spawn", length: 3, snapshotKey: "chamois.node.cp.spawn", vm: vm, spawnAsyncFn)

        let customSym = try NodeHelper.symbolFor("nodejs.util.promisify.custom", vm: vm)
        let symIdx = vm.pushTempRoot(customSym)
        let symKey = try vm.toPropertyKey(vm.tempRoot(at: symIdx))
        let symAtom = vm.internAtom(symKey)

        let execFileJs = try NodeHelper.defineMethod(on: o(), name: "execFile", length: 4, snapshotKey: "chamois.node.cp.execFile", vm: vm, execFileAsyncFn)
        let efIdx = vm.pushTempRoot(execFileJs)
        let efProm = try vm.registerNativeFunction(execFilePromisifiedFn, name: "execFile", length: 3, snapshotKey: "chamois.node.cp.execFile.promisified")
        let efpIdx = vm.pushTempRoot(efProm)
        try vm.setProperty(vm.tempRoot(at: efIdx), atomId: symAtom, value: vm.tempRoot(at: efpIdx))
        vm.popTempRoots(to: efIdx)

        let execJs = try NodeHelper.defineMethod(on: o(), name: "exec", length: 3, snapshotKey: "chamois.node.cp.exec", vm: vm, execAsyncFn)
        let exIdx = vm.pushTempRoot(execJs)
        let exProm = try vm.registerNativeFunction(execPromisifiedFn, name: "exec", length: 2, snapshotKey: "chamois.node.cp.exec.promisified")
        let expIdx = vm.pushTempRoot(exProm)
        try vm.setProperty(vm.tempRoot(at: exIdx), atomId: symAtom, value: vm.tempRoot(at: expIdx))
        vm.popTempRoots(to: exIdx)

        return o()
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.cp.spawnSync"] = spawnSyncFn
        map["chamois.node.cp.execFileSync"] = execFileSyncFn
        map["chamois.node.cp.execSync"] = execSyncFn
        map["chamois.node.cp.spawn"] = spawnAsyncFn
        map["chamois.node.cp.execFile"] = execFileAsyncFn
        map["chamois.node.cp.execFile.promisified"] = execFilePromisifiedFn
        map["chamois.node.cp.exec"] = execAsyncFn
        map["chamois.node.cp.exec.promisified"] = execPromisifiedFn
        map["chamois.node.cp.child.kill"] = childKillFn
        map["chamois.node.cp.stdin.write"] = childStdinWriteFn
        map["chamois.node.cp.stdin.end"] = childStdinEndFn
        map["chamois.node.cp.stream.setEncoding"] = childStreamSetEncodingFn
    }

    // MARK: - Options & Executable Resolution

    private enum StdioMode: Sendable {
        case pipe
        case inherit
        case ignore
    }

    private struct SpawnConfig: Sendable {
        let command: String
        let args: [String]
        let cwd: String?
        let env: [String: String]?
        let input: [UInt8]?
        let encoding: NodeEncoding? // nil or "buffer" -> Buffer
        let encodingIsBuffer: Bool
        let shell: String? // nil = no shell, "" = default shell, non-empty = explicit shell path
        let stdinMode: StdioMode
        let stdoutMode: StdioMode
        let stderrMode: StdioMode
        let timeoutMs: Int?
        let maxBuffer: Int?
        let killSignal: Int32
    }

    private static func parseStdioMode(_ val: JSValue, vm: JSVM) throws -> StdioMode {
        if val.isUndefined || val.isNull { return .pipe }
        if val.isString, let s = vm.readString(val) {
            switch s {
            case "inherit": return .inherit
            case "ignore": return .ignore
            case "pipe": return .pipe
            default: return .pipe
            }
        }
        return .pipe
    }

    private static func parseOptions(
        command: String,
        args: [String],
        optVal: JSValue?,
        defaultShell: Bool,
        defaultEncoding: NodeEncoding?,
        defaultMaxBuffer: Int?,
        vm: JSVM
    ) throws -> SpawnConfig {
        var cwd: String? = nil
        var env: [String: String]? = nil
        var input: [UInt8]? = nil
        var encoding: NodeEncoding? = defaultEncoding
        var encodingIsBuffer = (defaultEncoding == nil)
        var shell: String? = defaultShell ? "" : nil
        var stdinMode: StdioMode = .pipe
        var stdoutMode: StdioMode = .pipe
        var stderrMode: StdioMode = .pipe
        var timeoutMs: Int? = nil
        var maxBuffer: Int? = defaultMaxBuffer
        var killSignal: Int32 = 15

        if let optVal, optVal.isObject {
            let mark = vm.pushTempRoot(optVal)
            defer { vm.popTempRoots(to: mark) }
            let opt = { vm.tempRoot(at: mark) }

            let cwdVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("cwd"))
            if cwdVal.isString, let s = vm.readString(cwdVal), !s.isEmpty {
                cwd = s
            } else if cwdVal.isObject {
                let cIdx = vm.pushTempRoot(cwdVal)
                let hrefVal = try vm.getPropertyThrowing(vm.tempRoot(at: cIdx), atomId: vm.internAtom("href"))
                vm.popTempRoots(to: cIdx)
                if hrefVal.isString, let path = vm.readString(hrefVal).flatMap({ HostPath.path(ofFileURL: $0) }) {
                    cwd = path
                }
            }

            let envVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("env"))
            if envVal.isObject {
                let eIdx = vm.pushTempRoot(envVal)
                let keys = try vm.ownEnumerableKeys(vm.tempRoot(at: eIdx))
                var dict: [String: String] = [:]
                dict.reserveCapacity(keys.count)
                for k in keys {
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom(k))
                    if !v.isUndefined {
                        dict[k] = try vm.toJSString(v)
                    }
                }
                vm.popTempRoots(to: eIdx)
                env = dict
            }

            let encVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("encoding"))
            if encVal.isNull {
                encoding = nil
                encodingIsBuffer = true
            } else if encVal.isString, let s = vm.readString(encVal) {
                if s.lowercased() == "buffer" {
                    encoding = nil
                    encodingIsBuffer = true
                } else if let parsed = NodeEncoding.parse(s) {
                    encoding = parsed
                    encodingIsBuffer = false
                } else {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(s)", ctorName: "TypeError")
                }
            }

            let inputVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("input"))
            if !inputVal.isUndefined && !inputVal.isNull {
                let iIdx = vm.pushTempRoot(inputVal)
                if let bytes = try NodeHelper.extractBytes(from: vm.tempRoot(at: iIdx), vm: vm) {
                    input = bytes
                } else {
                    let s = try vm.toJSString(vm.tempRoot(at: iIdx))
                    input = NodeHelper.encodeString(s, encoding: encoding ?? .utf8)
                }
                vm.popTempRoots(to: iIdx)
            }

            let shellVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("shell"))
            if shellVal.isBool {
                shell = (shellVal.asBool == true) ? "" : nil
            } else if shellVal.isString, let s = vm.readString(shellVal) {
                shell = s
            }

            let stdioVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("stdio"))
            if stdioVal.isString {
                let m = try parseStdioMode(stdioVal, vm: vm)
                stdinMode = m; stdoutMode = m; stderrMode = m
            } else if stdioVal.isObject {
                let sIdx = vm.pushTempRoot(stdioVal)
                let m0 = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("0"))
                let m1 = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("1"))
                let m2 = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("2"))
                stdinMode = try parseStdioMode(m0, vm: vm)
                stdoutMode = try parseStdioMode(m1, vm: vm)
                stderrMode = try parseStdioMode(m2, vm: vm)
                vm.popTempRoots(to: sIdx)
            }

            let timeoutVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("timeout"))
            if let t = timeoutVal.asNumber, t.isFinite, t > 0 {
                timeoutMs = Int(t)
            }

            let maxBufVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("maxBuffer"))
            if let mb = maxBufVal.asNumber, mb.isFinite, mb > 0 {
                maxBuffer = Int(mb)
            }

            let ksVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("killSignal"))
            if !ksVal.isUndefined && !ksVal.isNull {
                killSignal = try NodeProcess.parseSignalNumber(ksVal, vm: vm)
            }
        }

        return SpawnConfig(
            command: command,
            args: args,
            cwd: cwd,
            env: env,
            input: input,
            encoding: encoding,
            encodingIsBuffer: encodingIsBuffer,
            shell: shell,
            stdinMode: stdinMode,
            stdoutMode: stdoutMode,
            stderrMode: stderrMode,
            timeoutMs: timeoutMs,
            maxBuffer: maxBuffer,
            killSignal: killSignal
        )
    }

    private static func readStringArray(_ val: JSValue, vm: JSVM) throws -> [String] {
        let mark = vm.pushTempRoot(val)
        defer { vm.popTempRoots(to: mark) }
        let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("length"))
        let n = Int(lenVal.asNumber ?? 0)
        var out: [String] = []
        out.reserveCapacity(max(0, n))
        for i in 0..<max(0, n) {
            let elem = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i)))
            out.append(try vm.toJSString(elem))
        }
        return out
    }

    private static func isArrayObject(_ val: JSValue, vm: JSVM) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let kind = UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
        return kind == CH_CELL_ARRAY
    }

    private static func signalName(from code: Int32) -> String {
        switch code {
        case 1: return "SIGHUP"
        case 2: return "SIGINT"
        case 3: return "SIGQUIT"
        case 4: return "SIGILL"
        case 6: return "SIGABRT"
        case 9: return "SIGKILL"
        case 11: return "SIGSEGV"
        case 13: return "SIGPIPE"
        case 14: return "SIGALRM"
        case 15: return "SIGTERM"
        default: return "SIG\(code)"
        }
    }

    #if os(macOS) || os(Linux) || os(Windows)

    private static func resolveExecutablePath(command: String, env: [String: String], cwd: String?) -> String? {
        #if os(Windows)
        let isExplicitPath = command.contains("\\") || command.contains("/") || command.contains(":")
        let extensions = [""] + (env["PATHEXT"] ?? HostEnvironment["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD").split(separator: ";").map(String.init)
        func find(_ path: String) -> String? { extensions.lazy.map { path + $0 }.first { HostFiles.isFile($0) } }
        let pathVar = env["PATH"] ?? env["Path"] ?? HostEnvironment["PATH"] ?? HostEnvironment["Path"] ?? ""
        let separator: Character = ";"
        #else
        let isExplicitPath = command.contains("/")
        func find(_ path: String) -> String? { HostFiles.isExecutable(path) ? path : nil }
        let pathVar = env["PATH"] ?? HostEnvironment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let separator: Character = ":"
        #endif
        if isExplicitPath { return find(HostPath.isAbsolute(command) ? command : HostPath.resolve(command, in: cwd)) }
        return pathVar.split(separator: separator).lazy.compactMap { find(HostPath.join(String($0), command)) }.first
    }

    private struct SpawnError: Error {
        let code: String
        let message: String

        init(_ command: String, code: String, detail: String = "") {
            self.code = code
            message = "spawn \(command) \(code)\(detail)"
        }
    }

    /// Starts the program of the options. It throws a `SpawnError`.
    private static func start(_ cfg: SpawnConfig) throws -> HostProcess {
        let environment = cfg.env ?? HostEnvironment.all
        var command = cfg.command, arguments = cfg.args
        if let shell = cfg.shell {
            let line = ([cfg.command] + cfg.args).joined(separator: " ")
            #if os(Windows)
            command = shell.isEmpty ? environment["ComSpec"] ?? HostEnvironment["ComSpec"] ?? "cmd.exe" : shell
            arguments = ["/d", "/s", "/c", line]
            #else
            command = shell.isEmpty ? "/bin/sh" : shell
            arguments = ["-c", line]
            #endif
        }
        guard let path = resolveExecutablePath(command: command, env: environment, cwd: cfg.cwd) else { throw SpawnError(command, code: "ENOENT") }
        if let cwd = cfg.cwd, !HostFiles.isDirectory(cwd) {
            throw SpawnError(cfg.command, code: "ENOENT", detail: " (cwd '\(cwd)' does not exist)")
        }
        func stream(_ mode: StdioMode) -> HostProcess.Stream {
            switch mode {
            case .pipe: .pipe
            case .ignore: .null
            case .inherit: .inherit
            }
        }
        do {
            return try HostProcess(
                path: path, arguments: arguments, environment: cfg.env, directory: cfg.cwd,
                input: stream(cfg.stdinMode), output: stream(cfg.stdoutMode), error: stream(cfg.stderrMode))
        } catch let error as HostFileError {
            throw SpawnError(cfg.command, code: error.reason.code)
        }
    }

    private static func kill(_ pid: Int32, _ signal: Int32) {
        var errNo: Int32 = 0
        _ = ch_process_kill(pid, signal, &errNo)
    }

    /// Waits for the end of the process, and kills it after the time limit.
    private static func wait(for process: HostProcess, _ cfg: SpawnConfig, onTimeout: () -> Void) {
        guard let timeoutMs = cfg.timeoutMs else {
            process.wait()
            return
        }
        let end = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            process.wait()
            end.signal()
        }
        guard end.wait(timeout: .now() + .milliseconds(timeoutMs)) == .timedOut else { return }
        onTimeout()
        kill(process.id, cfg.killSignal)
        if end.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
            // Escalate to SIGKILL if a child (for example /bin/sh waiting on a foreground job)
            // defers or ignores the configured killSignal.
            kill(process.id, 9)
            _ = end.wait(timeout: .now() + .seconds(2))
        }
    }

    /// The exit code or the signal of a process after `wait`.
    private static func result(of process: HostProcess, _ cfg: SpawnConfig) -> (status: Int32?, signal: String?) {
        switch process.ended {
        case .code(let code): (code, nil)
        case .signal(let signal): (nil, signalName(from: signal))
        case nil: (nil, signalName(from: cfg.killSignal))
        }
    }

    private struct SyncRunResult: Sendable {
        var pid: Int32 = 0
        var stdout: [UInt8]? = nil
        var stderr: [UInt8]? = nil
        var status: Int32? = nil
        var signal: String? = nil
        var errorCode: String? = nil
        var errorMessage: String? = nil
    }

    private static func readPipeToEnd(_ pipe: HostPipeEnd, maxBytes: Int?, onOverflow: () -> Void) -> ([UInt8], Bool) {
        var acc: [UInt8] = []
        while true {
            let chunk = pipe.read()
            if chunk.isEmpty { return (acc, false) }
            if let maxBytes, acc.count + chunk.count > maxBytes {
                onOverflow()
                return (acc, true)
            }
            acc.append(contentsOf: chunk)
        }
    }

    private static func executeSync(_ cfg: SpawnConfig) -> SyncRunResult {
        var res = SyncRunResult()
        let process: HostProcess
        do {
            process = try start(cfg)
        } catch {
            res.errorCode = (error as? SpawnError)?.code ?? "ENOENT"
            res.errorMessage = (error as? SpawnError)?.message ?? "\(error)"
            return res
        }
        res.pid = process.id

        // Concurrently write stdin and drain stdout/stderr so pipes never deadlock.
        let ioGroup = DispatchGroup()
        let stateLock = ChamoisLock<(stdout: [UInt8], stderr: [UInt8], overflowed: Bool, timedOut: Bool)>(
            initialState: ([], [], false, false)
        )
        if let input = process.input {
            DispatchQueue.global(qos: .userInitiated).async(group: ioGroup) {
                if let bytes = cfg.input { input.write(bytes) }
                input.close()
            }
        }
        func collect(_ pipe: HostPipeEnd?, _ store: @escaping @Sendable (inout (stdout: [UInt8], stderr: [UInt8], overflowed: Bool, timedOut: Bool), [UInt8]) -> Void) {
            guard let pipe else { return }
            DispatchQueue.global(qos: .userInitiated).async(group: ioGroup) {
                let (bytes, over) = readPipeToEnd(pipe, maxBytes: cfg.maxBuffer) { kill(process.id, cfg.killSignal) }
                pipe.close()
                stateLock.withLock { state in
                    store(&state, bytes)
                    if over { state.overflowed = true }
                }
            }
        }
        collect(process.output) { $0.stdout = $1 }
        collect(process.error) { $0.stderr = $1 }

        wait(for: process, cfg) { stateLock.withLock { $0.timedOut = true } }

        let killedEarly = stateLock.withLock { $0.timedOut || $0.overflowed }
        if killedEarly {
            // Bound pipe drain so orphaned grandchildren inheriting stdio cannot hang sync callers.
            _ = ioGroup.wait(timeout: .now() + .milliseconds(500))
        } else {
            ioGroup.wait()
        }

        let finalIO = stateLock.withLock { $0 }
        if cfg.stdoutMode == .pipe { res.stdout = finalIO.stdout }
        if cfg.stderrMode == .pipe { res.stderr = finalIO.stderr }

        if finalIO.timedOut {
            res.errorCode = "ETIMEDOUT"
            res.errorMessage = "spawnSync \(cfg.command) ETIMEDOUT"
        } else if finalIO.overflowed {
            res.errorCode = "ERR_CHILD_PROCESS_STDIO_MAXBUFFER"
            res.errorMessage = "stdout/stderr maxBuffer length exceeded"
        }
        (res.status, res.signal) = result(of: process, cfg)
        return res
    }

    // Active child registry for async ChildProcess `.kill()` and `.stdin.write()`/`.end()`
    private final class ActiveChildBox: @unchecked Sendable {
        let pid: Int32
        let stdin: HostPipeEnd?
        var stdinClosed = false
        init(pid: Int32, stdin: HostPipeEnd?) {
            self.pid = pid
            self.stdin = stdin
        }
    }

    private struct ActiveRegistryState {
        var nextId: Int64 = 1
        var boxes: [Int64: ActiveChildBox] = [:]
    }

    private static let activeRegistry = ChamoisLock<ActiveRegistryState>(initialState: ActiveRegistryState())

    private static func registerActiveChild(pid: Int32, stdin: HostPipeEnd?) -> Int64 {
        activeRegistry.withLock { s in
            let id = s.nextId
            s.nextId += 1
            s.boxes[id] = ActiveChildBox(pid: pid, stdin: stdin)
            return id
        }
    }

    private static func unregisterActiveChild(_ id: Int64) {
        let box = activeRegistry.withLock { $0.boxes.removeValue(forKey: id) }
        if box?.stdinClosed == false { box?.stdin?.close() }
    }

    #endif

    // MARK: - Formatting & Error Construction

    private static func formatOutputBytes(_ bytes: [UInt8]?, cfg: SpawnConfig, vm: JSVM) throws -> JSValue {
        guard let bytes else { return .null }
        if !cfg.encodingIsBuffer, let enc = cfg.encoding {
            let s = bytes.withUnsafeBufferPointer { NodeHelper.decodeBytes($0, encoding: enc) }
            return try vm.allocString(s)
        }
        return try NodeBuffer.makeBuffer(copying: bytes, vm: vm)
    }

    private static func buildErrorObject(
        code: String,
        message: String,
        status: Int32?,
        signal: String?,
        pid: Int32,
        stdoutVal: JSValue,
        stderrVal: JSValue,
        vm: JSVM
    ) throws -> JSValue {
        let sMark = vm.pushTempRoot(stdoutVal)
        let eMark = vm.pushTempRoot(stderrVal)
        let ctor = vm.getGlobal("Error")
        let cMark = vm.pushTempRoot(ctor)
        defer { vm.popTempRoots(to: sMark) }

        let msgVal = try vm.allocString(message)
        let mIdx = vm.pushTempRoot(msgVal)
        let errObj = try [vm.tempRoot(at: mIdx)].withUnsafeBufferPointer { buf in
            try vm.constructValue(vm.tempRoot(at: cMark), args: buf)
        }
        let errIdx = vm.pushTempRoot(errObj)
        let e = { vm.tempRoot(at: errIdx) }
        try NodeHelper.setStringProp(on: e(), name: "code", value: code, vm: vm)
        try NodeHelper.setProp(on: e(), name: "pid", value: .number(Double(pid)), vm: vm)
        try NodeHelper.setProp(on: e(), name: "status", value: status.map { .number(Double($0)) } ?? .null, vm: vm)
        if let signal {
            try NodeHelper.setStringProp(on: e(), name: "signal", value: signal, vm: vm)
        } else {
            try NodeHelper.setProp(on: e(), name: "signal", value: .null, vm: vm)
        }
        try NodeHelper.setProp(on: e(), name: "stdout", value: vm.tempRoot(at: sMark), vm: vm)
        try NodeHelper.setProp(on: e(), name: "stderr", value: vm.tempRoot(at: eMark), vm: vm)

        let outArr = try vm.allocSVArray(capacity: 3)
        let oaIdx = vm.pushTempRoot(outArr)
        try vm.arrayPush(arrayVal: vm.tempRoot(at: oaIdx), element: .null)
        try vm.arrayPush(arrayVal: vm.tempRoot(at: oaIdx), element: vm.tempRoot(at: sMark))
        try vm.arrayPush(arrayVal: vm.tempRoot(at: oaIdx), element: vm.tempRoot(at: eMark))
        try NodeHelper.setProp(on: e(), name: "output", value: vm.tempRoot(at: oaIdx), vm: vm)
        return e()
    }

    // MARK: - Sync Native Functions

    private static func parseCommandArgsOptions(
        args: UnsafeBufferPointer<JSValue>,
        defaultShell: Bool,
        defaultEncoding: NodeEncoding?,
        defaultMaxBuffer: Int?,
        vm: JSVM
    ) throws -> SpawnConfig {
        guard args.count >= 1, args[0].isString, let cmd = vm.readString(args[0]) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"command\" argument must be of type string", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(args[0])
        let a1Idx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        let a2Idx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        var argv: [String] = []
        var optVal: JSValue? = nil
        let a1 = vm.tempRoot(at: a1Idx)
        let a2 = vm.tempRoot(at: a2Idx)
        if !defaultShell && isArrayObject(a1, vm: vm) {
            argv = try readStringArray(a1, vm: vm)
            if a2.isObject { optVal = a2 }
        } else if a1.isObject {
            optVal = a1
        }
        return try parseOptions(
            command: cmd,
            args: argv,
            optVal: optVal,
            defaultShell: defaultShell,
            defaultEncoding: defaultEncoding,
            defaultMaxBuffer: defaultMaxBuffer,
            vm: vm
        )
    }

    private nonisolated(unsafe) static let spawnSyncFn: NativeFunction = { vm, _, args in
        #if os(macOS) || os(Linux) || os(Windows)
        let cfg = try parseCommandArgsOptions(args: args, defaultShell: false, defaultEncoding: nil, defaultMaxBuffer: nil, vm: vm)
        let res = executeSync(cfg)

        let stdoutVal = try formatOutputBytes(res.stdout, cfg: cfg, vm: vm)
        let sMark = vm.pushTempRoot(stdoutVal)
        let stderrVal = try formatOutputBytes(res.stderr, cfg: cfg, vm: vm)
        let eIdx = vm.pushTempRoot(stderrVal)
        defer { vm.popTempRoots(to: sMark) }

        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 10))
        let oIdx = vm.pushTempRoot(obj)
        let o = { vm.tempRoot(at: oIdx) }

        try NodeHelper.setProp(on: o(), name: "pid", value: .number(Double(res.pid)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "stdout", value: vm.tempRoot(at: sMark), vm: vm)
        try NodeHelper.setProp(on: o(), name: "stderr", value: vm.tempRoot(at: eIdx), vm: vm)
        try NodeHelper.setProp(on: o(), name: "status", value: res.status.map { .number(Double($0)) } ?? .null, vm: vm)
        if let sig = res.signal {
            try NodeHelper.setStringProp(on: o(), name: "signal", value: sig, vm: vm)
        } else {
            try NodeHelper.setProp(on: o(), name: "signal", value: .null, vm: vm)
        }

        let outArr = try vm.allocSVArray(capacity: 3)
        let oaIdx = vm.pushTempRoot(outArr)
        try vm.arrayPush(arrayVal: vm.tempRoot(at: oaIdx), element: .null)
        try vm.arrayPush(arrayVal: vm.tempRoot(at: oaIdx), element: vm.tempRoot(at: sMark))
        try vm.arrayPush(arrayVal: vm.tempRoot(at: oaIdx), element: vm.tempRoot(at: eIdx))
        try NodeHelper.setProp(on: o(), name: "output", value: vm.tempRoot(at: oaIdx), vm: vm)

        if let code = res.errorCode, let msg = res.errorMessage {
            let errObj = try buildErrorObject(
                code: code,
                message: msg,
                status: res.status,
                signal: res.signal,
                pid: res.pid,
                stdoutVal: vm.tempRoot(at: sMark),
                stderrVal: vm.tempRoot(at: eIdx),
                vm: vm
            )
            try NodeHelper.setProp(on: o(), name: "error", value: errObj, vm: vm)
        }
        return o()
        #else
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNSUPPORTED_OPERATION", message: "child_process is not supported on this platform", ctorName: "Error")
        #endif
    }

    private static func runExecLikeSync(cfg: SpawnConfig, vm: JSVM) throws -> JSValue {
        #if os(macOS) || os(Linux) || os(Windows)
        let res = executeSync(cfg)
        let stdoutVal = try formatOutputBytes(res.stdout, cfg: cfg, vm: vm)
        let sMark = vm.pushTempRoot(stdoutVal)
        let stderrVal = try formatOutputBytes(res.stderr, cfg: cfg, vm: vm)
        let eIdx = vm.pushTempRoot(stderrVal)
        defer { vm.popTempRoots(to: sMark) }

        if let code = res.errorCode, let msg = res.errorMessage {
            let errObj = try buildErrorObject(
                code: code, message: msg, status: res.status, signal: res.signal,
                pid: res.pid, stdoutVal: vm.tempRoot(at: sMark), stderrVal: vm.tempRoot(at: eIdx), vm: vm
            )
            throw vm.throwJSValue(errObj)
        }
        if let sig = res.signal {
            let errObj = try buildErrorObject(
                code: "ERR_CHILD_PROCESS_SIGNAL",
                message: "Command failed with signal \(sig): \(cfg.command)",
                status: res.status, signal: sig, pid: res.pid,
                stdoutVal: vm.tempRoot(at: sMark), stderrVal: vm.tempRoot(at: eIdx), vm: vm
            )
            throw vm.throwJSValue(errObj)
        }
        if let status = res.status, status != 0 {
            let errObj = try buildErrorObject(
                code: "ERR_CHILD_PROCESS_EXIT",
                message: "Command failed with exit code \(status): \(cfg.command)",
                status: status, signal: nil, pid: res.pid,
                stdoutVal: vm.tempRoot(at: sMark), stderrVal: vm.tempRoot(at: eIdx), vm: vm
            )
            throw vm.throwJSValue(errObj)
        }
        return vm.tempRoot(at: sMark)
        #else
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNSUPPORTED_OPERATION", message: "child_process is not supported on this platform", ctorName: "Error")
        #endif
    }

    private nonisolated(unsafe) static let execFileSyncFn: NativeFunction = { vm, _, args in
        let cfg = try parseCommandArgsOptions(args: args, defaultShell: false, defaultEncoding: nil, defaultMaxBuffer: 1024 * 1024, vm: vm)
        return try runExecLikeSync(cfg: cfg, vm: vm)
    }

    private nonisolated(unsafe) static let execSyncFn: NativeFunction = { vm, _, args in
        let cfg = try parseCommandArgsOptions(args: args, defaultShell: true, defaultEncoding: nil, defaultMaxBuffer: 1024 * 1024, vm: vm)
        return try runExecLikeSync(cfg: cfg, vm: vm)
    }

    // MARK: - Async Spawn / Exec / ExecFile

    private static func ensureStreamAsyncIterFn(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(streamAsyncIterKey)
        if vm.isCallable(existing) { return existing }
        let fn = try vm.evaluate("""
        (function childStreamAsyncIterator() {
            var stream = this;
            var queue = [];
            var waiters = [];
            var ended = Boolean(stream._ended);
            function onData(chunk) {
                if (waiters.length > 0) waiters.shift()({ value: chunk, done: false });
                else queue.push(chunk);
            }
            function onEnd() {
                ended = true;
                while (waiters.length > 0) waiters.shift()({ value: undefined, done: true });
            }
            stream.on("data", onData);
            stream.once("end", onEnd);
            return {
                next: function() {
                    if (queue.length > 0) return Promise.resolve({ value: queue.shift(), done: false });
                    if (ended) return Promise.resolve({ value: undefined, done: true });
                    return new Promise(function(resolve) { waiters.push(resolve); });
                },
                [Symbol.asyncIterator]: function() { return this; }
            };
        })
        """, moduleName: "<node:child_process:streamAsyncIter>")
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: streamAsyncIterKey, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
        return vm.tempRoot(at: mark)
    }

    private static func buildChildReadableStream(eeProtoIdx: Int, vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 8, proto: vm.tempRoot(at: eeProtoIdx).asPtr))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }
        let s = { vm.tempRoot(at: mark) }
        let evMap = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
        try NodeHelper.setProp(on: s(), name: "_events", value: evMap, vm: vm)
        try NodeHelper.setProp(on: s(), name: "_encoding", value: .null, vm: vm)
        try NodeHelper.setProp(on: s(), name: "_ended", value: .bool(false), vm: vm)
        try NodeHelper.defineMethod(on: s(), name: "setEncoding", length: 1, snapshotKey: "chamois.node.cp.stream.setEncoding", vm: vm, childStreamSetEncodingFn)

        let asyncIterSym = try NodeHelper.wellKnownSymbol("asyncIterator", vm: vm)
        let symIdx = vm.pushTempRoot(asyncIterSym)
        let iterFn = try ensureStreamAsyncIterFn(on: vm)
        let fnIdx = vm.pushTempRoot(iterFn)
        let symKey = try vm.toPropertyKey(vm.tempRoot(at: symIdx))
        try vm.setProperty(s(), atomId: vm.internAtom(symKey), value: vm.tempRoot(at: fnIdx))
        return s()
    }

    private static func buildChildStdin(procId: Int64, eeProtoIdx: Int, vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 8, proto: vm.tempRoot(at: eeProtoIdx).asPtr))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }
        let s = { vm.tempRoot(at: mark) }
        let evMap = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
        try NodeHelper.setProp(on: s(), name: "_events", value: evMap, vm: vm)
        try NodeHelper.setProp(on: s(), name: "_procId", value: .number(Double(procId)), vm: vm)
        try NodeHelper.defineMethod(on: s(), name: "write", length: 1, snapshotKey: "chamois.node.cp.stdin.write", vm: vm, childStdinWriteFn)
        try NodeHelper.defineMethod(on: s(), name: "end", length: 1, snapshotKey: "chamois.node.cp.stdin.end", vm: vm, childStdinEndFn)
        return s()
    }

    private nonisolated(unsafe) static let childStreamSetEncodingFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let encIdx = vm.pushTempRoot(args.first ?? .undefined)
        defer { vm.popTempRoots(to: mark) }
        let raw = vm.tempRoot(at: encIdx)
        if raw.isUndefined || raw.isNull {
            try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "_encoding", value: .null, vm: vm)
            return vm.tempRoot(at: mark)
        }
        let s = try vm.toJSString(raw)
        guard let parsed = NodeEncoding.parse(s) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(s)", ctorName: "TypeError")
        }
        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "_encoding", value: parsed.rawValue, vm: vm)
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let childKillFn: NativeFunction = { vm, thisVal, args in
        #if os(macOS) || os(Linux) || os(Windows)
        let mark = vm.pushTempRoot(thisVal)
        let sigIdx = vm.pushTempRoot(args.first ?? .undefined)
        defer { vm.popTempRoots(to: mark) }
        let sig = try NodeProcess.parseSignalNumber(vm.tempRoot(at: sigIdx), vm: vm)
        let pidVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("pid"))
        guard let pidNum = pidVal.asNumber, pidNum.isFinite, pidNum > 0 else { return .bool(false) }
        var errNo: Int32 = 0
        let ok = ch_process_kill(Int32(pidNum), sig, &errNo) != 0
        if ok {
            try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "killed", value: .bool(true), vm: vm)
        }
        return .bool(ok)
        #else
        return .bool(false)
        #endif
    }

    private nonisolated(unsafe) static let childStdinWriteFn: NativeFunction = { vm, thisVal, args in
        #if os(macOS) || os(Linux) || os(Windows)
        guard let first = args.first else { return .bool(true) }
        let mark = vm.pushTempRoot(thisVal)
        let dIdx = vm.pushTempRoot(first)
        let eIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }
        let idVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_procId"))
        guard let idNum = idVal.asNumber, idNum.isFinite else { return .bool(false) }
        let box = activeRegistry.withLock { $0.boxes[Int64(idNum)] }
        guard let box, let stdin = box.stdin, !box.stdinClosed else { return .bool(false) }
        let bytes: [UInt8]
        if let raw = try NodeHelper.extractBytes(from: vm.tempRoot(at: dIdx), vm: vm) {
            bytes = raw
        } else {
            let s = try vm.toJSString(vm.tempRoot(at: dIdx))
            var enc: NodeEncoding = .utf8
            let eVal = vm.tempRoot(at: eIdx)
            if eVal.isString, let es = vm.readString(eVal), let parsed = NodeEncoding.parse(es) { enc = parsed }
            bytes = NodeHelper.encodeString(s, encoding: enc)
        }
        stdin.write(bytes)
        return .bool(true)
        #else
        return .bool(false)
        #endif
    }

    private nonisolated(unsafe) static let childStdinEndFn: NativeFunction = { vm, thisVal, args in
        #if os(macOS) || os(Linux) || os(Windows)
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        if !args.isEmpty && !vm.isCallable(args[0]) {
            _ = try childStdinWriteFn(vm, vm.tempRoot(at: mark), args)
        }
        let idVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_procId"))
        if let idNum = idVal.asNumber, idNum.isFinite {
            let stdin: HostPipeEnd? = activeRegistry.withLock { s in
                guard let box = s.boxes[Int64(idNum)], !box.stdinClosed else { return nil }
                box.stdinClosed = true
                return box.stdin
            }
            stdin?.close()
        }
        return vm.tempRoot(at: mark)
        #else
        return thisVal
        #endif
    }

    private static func emitOnObject(vm: JSVM, target: JSValue, event: String, args eventArgs: [JSValue]) throws {
        let tMark = vm.pushTempRoot(target)
        var argIndices: [Int] = []
        argIndices.reserveCapacity(eventArgs.count)
        for a in eventArgs { argIndices.append(vm.pushTempRoot(a)) }
        defer { vm.popTempRoots(to: tMark) }
        let emitFn = try vm.getPropertyThrowing(vm.tempRoot(at: tMark), atomId: vm.internAtom("emit"))
        guard vm.isCallable(emitFn) else { return }
        let efIdx = vm.pushTempRoot(emitFn)
        let evStr = try vm.allocString(event)
        let evIdx = vm.pushTempRoot(evStr)
        var callArgs: [JSValue] = [vm.tempRoot(at: evIdx)]
        for idx in argIndices { callArgs.append(vm.tempRoot(at: idx)) }
        _ = try vm.call(vm.tempRoot(at: efIdx), thisVal: vm.tempRoot(at: tMark), args: callArgs)
    }

    private static func startAsyncChild(
        cfg: SpawnConfig,
        callback: JSValue?,
        promiseHandle: JSAsyncPromiseHandle?,
        vm: JSVM
    ) throws -> JSValue {
        #if os(macOS) || os(Linux) || os(Windows)
        let cbIdx = vm.pushTempRoot(callback ?? .undefined)
        let eeCtor = try NodeEvents.ensureEventEmitter(on: vm)
        let eeMark = vm.pushTempRoot(eeCtor)
        let eeProto = try vm.getPropertyThrowing(vm.tempRoot(at: eeMark), atomId: vm.internAtom("prototype"))
        let eeProtoIdx = vm.pushTempRoot(eeProto)
        defer { vm.popTempRoots(to: cbIdx) }

        let childObj = JSValue.object(try vm.allocObjectCell(inlineCap: 14, proto: vm.tempRoot(at: eeProtoIdx).asPtr))
        let cIdx = vm.pushTempRoot(childObj)
        let c = { vm.tempRoot(at: cIdx) }
        let evMap = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
        try NodeHelper.setProp(on: c(), name: "_events", value: evMap, vm: vm)
        try NodeHelper.setProp(on: c(), name: "killed", value: .bool(false), vm: vm)
        try NodeHelper.setProp(on: c(), name: "exitCode", value: .null, vm: vm)
        try NodeHelper.setProp(on: c(), name: "signalCode", value: .null, vm: vm)
        try NodeHelper.setStringProp(on: c(), name: "spawnfile", value: cfg.command, vm: vm)
        try NodeHelper.defineMethod(on: c(), name: "kill", length: 1, snapshotKey: "chamois.node.cp.child.kill", vm: vm, childKillFn)

        let stdoutStream: JSValue? = (cfg.stdoutMode == .pipe) ? (try buildChildReadableStream(eeProtoIdx: eeProtoIdx, vm: vm)) : nil
        let outIdx = vm.pushTempRoot(stdoutStream ?? .null)
        try NodeHelper.setProp(on: c(), name: "stdout", value: vm.tempRoot(at: outIdx), vm: vm)

        let stderrStream: JSValue? = (cfg.stderrMode == .pipe) ? (try buildChildReadableStream(eeProtoIdx: eeProtoIdx, vm: vm)) : nil
        let errStreamIdx = vm.pushTempRoot(stderrStream ?? .null)
        try NodeHelper.setProp(on: c(), name: "stderr", value: vm.tempRoot(at: errStreamIdx), vm: vm)

        let loop = vm.ensureEventLoop()
        let process: HostProcess
        do {
            process = try start(cfg)
        } catch let error as SpawnError {
            try NodeHelper.setProp(on: c(), name: "pid", value: .undefined, vm: vm)
            try NodeHelper.setProp(on: c(), name: "stdin", value: .null, vm: vm)
            let code = error.code, msg = error.message
            if let promiseHandle {
                promiseHandle.reject { vm in
                    try buildErrorObject(code: code, message: msg, status: nil, signal: nil, pid: 0, stdoutVal: try vm.allocString(""), stderrVal: try vm.allocString(""), vm: vm)
                }
            } else {
                loop.beginAsyncOp()
                let childPin = vm.pinRoot(c())
                let cbPin = vm.isCallable(vm.tempRoot(at: cbIdx)) ? vm.pinRoot(vm.tempRoot(at: cbIdx)) : nil
                loop.post { vm in
                    defer {
                        vm.unpinRoot(childPin)
                        if let cbPin { vm.unpinRoot(cbPin) }
                        loop.endAsyncOp()
                    }
                    let errObj = try buildErrorObject(code: code, message: msg, status: nil, signal: nil, pid: 0, stdoutVal: try vm.allocString(""), stderrVal: try vm.allocString(""), vm: vm)
                    let eoIdx = vm.pushTempRoot(errObj)
                    defer { vm.popTempRoots(to: eoIdx) }
                    if let cbPin {
                        let emptyOut = try vm.allocString("")
                        let e1 = vm.pushTempRoot(emptyOut)
                        let emptyErr = try vm.allocString("")
                        let e2 = vm.pushTempRoot(emptyErr)
                        _ = try vm.call(vm.getRoot(cbPin), thisVal: .undefined, args: [vm.tempRoot(at: eoIdx), vm.tempRoot(at: e1), vm.tempRoot(at: e2)])
                    } else {
                        try emitOnObject(vm: vm, target: vm.getRoot(childPin), event: "error", args: [vm.tempRoot(at: eoIdx)])
                    }
                }
            }
            return c()
        }

        let pid = process.id
        let procId = registerActiveChild(pid: pid, stdin: process.input)
        try NodeHelper.setProp(on: c(), name: "pid", value: .number(Double(pid)), vm: vm)
        try NodeHelper.setProp(on: c(), name: "_procId", value: .number(Double(procId)), vm: vm)

        if process.input != nil {
            let stdinObj = try buildChildStdin(procId: procId, eeProtoIdx: eeProtoIdx, vm: vm)
            try NodeHelper.setProp(on: c(), name: "stdin", value: stdinObj, vm: vm)
        } else {
            try NodeHelper.setProp(on: c(), name: "stdin", value: .null, vm: vm)
        }

        // For exec/execFile, close child stdin immediately so children waiting on stdin do not hang.
        let isExecBuffered = (callback != nil || promiseHandle != nil)
        if isExecBuffered, let input = process.input {
            activeRegistry.withLock { s in
                s.boxes[procId]?.stdinClosed = true
            }
            input.close()
        }

        loop.beginAsyncOp()
        let childPin = vm.pinRoot(c())
        let outPin = stdoutStream != nil ? vm.pinRoot(vm.tempRoot(at: outIdx)) : nil
        let errPin = stderrStream != nil ? vm.pinRoot(vm.tempRoot(at: errStreamIdx)) : nil
        let cbPin = vm.isCallable(vm.tempRoot(at: cbIdx)) ? vm.pinRoot(vm.tempRoot(at: cbIdx)) : nil

        let ioGroup = DispatchGroup()
        typealias Output = (stdout: [UInt8], stderr: [UInt8], overflowed: Bool, timedOut: Bool, closed: Bool)
        let accLock = ChamoisLock<Output>(initialState: ([], [], false, false, false))

        /// Reads a stream of the child on a thread of its own, and gives its parts to the stream object `pin`.
        func read(_ pipe: HostPipeEnd?, _ pin: HostRoot?, _ bytesOf: @escaping @Sendable (inout Output, (inout [UInt8]) -> Bool) -> Bool) {
            guard let pipe else { return }
            DispatchQueue.global(qos: .userInitiated).async(group: ioGroup) {
                defer { pipe.close() }
                while true {
                    let bytes = pipe.read()
                    if bytes.isEmpty { break }
                    if isExecBuffered {
                        let isOver = accLock.withLock { output in
                            let isOver = bytesOf(&output) { all in
                                if let limit = cfg.maxBuffer, all.count + bytes.count > limit { return true }
                                all.append(contentsOf: bytes)
                                return false
                            }
                            if isOver { output.overflowed = true }
                            return isOver
                        }
                        if isOver {
                            kill(pid, cfg.killSignal)
                            break
                        }
                    }
                    guard let pin else { continue }
                    accLock.withLock { output in
                        guard !output.closed else { return }
                        loop.post { vm in
                            let stream = vm.pushTempRoot(vm.getRoot(pin))
                            defer { vm.popTempRoots(to: stream) }
                            let encVal = try vm.getPropertyThrowing(vm.tempRoot(at: stream), atomId: vm.internAtom("_encoding"))
                            let payload: JSValue
                            if encVal.isString, let es = vm.readString(encVal), let enc = NodeEncoding.parse(es) {
                                let str = bytes.withUnsafeBufferPointer { NodeHelper.decodeBytes($0, encoding: enc) }
                                payload = try vm.allocString(str)
                            } else {
                                payload = try NodeBuffer.makeBuffer(copying: bytes, vm: vm)
                            }
                            try emitOnObject(vm: vm, target: vm.tempRoot(at: stream), event: "data", args: [payload])
                        }
                    }
                }
                guard let pin else { return }
                accLock.withLock { output in
                    guard !output.closed else { return }
                    loop.post { vm in
                        let stream = vm.pushTempRoot(vm.getRoot(pin))
                        defer { vm.popTempRoots(to: stream) }
                        try NodeHelper.setProp(on: vm.tempRoot(at: stream), name: "_ended", value: .bool(true), vm: vm)
                        try emitOnObject(vm: vm, target: vm.tempRoot(at: stream), event: "end", args: [])
                    }
                }
            }
        }
        read(process.output, outPin) { $1(&$0.stdout) }
        read(process.error, errPin) { $1(&$0.stderr) }

        // Wait for process exit (+ optional timeout) and pipe completion on a background thread.
        DispatchQueue.global(qos: .userInitiated).async {
            wait(for: process, cfg) { accLock.withLock { $0.timedOut = true } }

            let killedEarly = accLock.withLock { $0.timedOut || $0.overflowed }
            if killedEarly {
                _ = ioGroup.wait(timeout: .now() + .milliseconds(500))
            } else {
                ioGroup.wait()
            }

            let (exitStatus, exitSignal) = result(of: process, cfg)
            unregisterActiveChild(procId)

            // Mark closed and enqueue the final close/unpin callback under accLock so late
            // reader chunks (if an orphaned grandchild kept a pipe open) cannot use unpinned roots.
            accLock.withLock { s in
                s.closed = true
                let finalStdout = s.stdout
                let finalStderr = s.stderr
                let finalTimedOut = s.timedOut
                let finalOverflowed = s.overflowed
                loop.post { vm in
                    defer {
                        vm.unpinRoot(childPin)
                        if let outPin { vm.unpinRoot(outPin) }
                        if let errPin { vm.unpinRoot(errPin) }
                        if let cbPin { vm.unpinRoot(cbPin) }
                        loop.endAsyncOp()
                    }
                    let childVal = vm.getRoot(childPin)
                    let cm = vm.pushTempRoot(childVal)
                    defer { vm.popTempRoots(to: cm) }

                    let codeVal: JSValue = exitStatus.map { .number(Double($0)) } ?? .null
                    let sigVal: JSValue
                    if let exitSignal {
                        sigVal = try vm.allocString(exitSignal)
                    } else {
                        sigVal = .null
                    }
                    let sigIdx = vm.pushTempRoot(sigVal)
                    try NodeHelper.setProp(on: vm.tempRoot(at: cm), name: "exitCode", value: codeVal, vm: vm)
                    try NodeHelper.setProp(on: vm.tempRoot(at: cm), name: "signalCode", value: vm.tempRoot(at: sigIdx), vm: vm)

                    try emitOnObject(vm: vm, target: vm.tempRoot(at: cm), event: "exit", args: [codeVal, vm.tempRoot(at: sigIdx)])
                    try emitOnObject(vm: vm, target: vm.tempRoot(at: cm), event: "close", args: [codeVal, vm.tempRoot(at: sigIdx)])

                    if isExecBuffered {
                        let outVal = try formatOutputBytes(finalStdout, cfg: cfg, vm: vm)
                        let oIdx = vm.pushTempRoot(outVal)
                        let errVal = try formatOutputBytes(finalStderr, cfg: cfg, vm: vm)
                        let eIdx = vm.pushTempRoot(errVal)

                        let errCode: String?
                        let errMsg: String?
                        if finalTimedOut {
                            errCode = "ETIMEDOUT"
                            errMsg = "Command timed out: \(cfg.command)"
                        } else if finalOverflowed {
                            errCode = "ERR_CHILD_PROCESS_STDIO_MAXBUFFER"
                            errMsg = "stdout/stderr maxBuffer length exceeded"
                        } else if let exitSignal {
                            errCode = "ERR_CHILD_PROCESS_SIGNAL"
                            errMsg = "Command failed with signal \(exitSignal): \(cfg.command)"
                        } else if let exitStatus, exitStatus != 0 {
                            errCode = "ERR_CHILD_PROCESS_EXIT"
                            errMsg = "Command failed with exit code \(exitStatus): \(cfg.command)"
                        } else {
                            errCode = nil
                            errMsg = nil
                        }

                        if let promiseHandle {
                            if let errCode, let errMsg {
                                promiseHandle.reject { vm in
                                    let ov = try formatOutputBytes(finalStdout, cfg: cfg, vm: vm)
                                    let o1 = vm.pushTempRoot(ov)
                                    let ev = try formatOutputBytes(finalStderr, cfg: cfg, vm: vm)
                                    let e1 = vm.pushTempRoot(ev)
                                    defer { vm.popTempRoots(to: o1) }
                                    return try buildErrorObject(
                                        code: errCode, message: errMsg, status: exitStatus, signal: exitSignal,
                                        pid: pid, stdoutVal: vm.tempRoot(at: o1), stderrVal: vm.tempRoot(at: e1), vm: vm
                                    )
                                }
                            } else {
                                promiseHandle.resolve { vm in
                                    let resObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
                                    let rMark = vm.pushTempRoot(resObj)
                                    defer { vm.popTempRoots(to: rMark) }
                                    let ov = try formatOutputBytes(finalStdout, cfg: cfg, vm: vm)
                                    try NodeHelper.setProp(on: vm.tempRoot(at: rMark), name: "stdout", value: ov, vm: vm)
                                    let ev = try formatOutputBytes(finalStderr, cfg: cfg, vm: vm)
                                    try NodeHelper.setProp(on: vm.tempRoot(at: rMark), name: "stderr", value: ev, vm: vm)
                                    return vm.tempRoot(at: rMark)
                                }
                            }
                        } else if let cbPin {
                            if let errCode, let errMsg {
                                let errObj = try buildErrorObject(
                                    code: errCode, message: errMsg, status: exitStatus, signal: exitSignal,
                                    pid: pid, stdoutVal: vm.tempRoot(at: oIdx), stderrVal: vm.tempRoot(at: eIdx), vm: vm
                                )
                                let eoIdx = vm.pushTempRoot(errObj)
                                _ = try vm.call(
                                    vm.getRoot(cbPin),
                                    thisVal: .undefined,
                                    args: [vm.tempRoot(at: eoIdx), vm.tempRoot(at: oIdx), vm.tempRoot(at: eIdx)]
                                )
                            } else {
                                _ = try vm.call(
                                    vm.getRoot(cbPin),
                                    thisVal: .undefined,
                                    args: [.null, vm.tempRoot(at: oIdx), vm.tempRoot(at: eIdx)]
                                )
                            }
                        }
                    }
                }
            }
        }

        return c()
        #else
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNSUPPORTED_OPERATION", message: "child_process is not supported on this platform", ctorName: "Error")
        #endif
    }

    private nonisolated(unsafe) static let spawnAsyncFn: NativeFunction = { vm, _, args in
        let cfg = try parseCommandArgsOptions(args: args, defaultShell: false, defaultEncoding: nil, defaultMaxBuffer: nil, vm: vm)
        return try startAsyncChild(cfg: cfg, callback: nil, promiseHandle: nil, vm: vm)
    }

    private static func parseExecAsyncArgs(
        args: UnsafeBufferPointer<JSValue>,
        isShell: Bool,
        vm: JSVM
    ) throws -> (cfg: SpawnConfig, cb: JSValue?) {
        guard args.count >= 1, args[0].isString, let cmd = vm.readString(args[0]) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"command\" argument must be of type string", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(args[0])
        var idxList: [Int] = []
        for i in 1..<args.count { idxList.append(vm.pushTempRoot(args[i])) }
        defer { vm.popTempRoots(to: mark) }

        var argv: [String] = []
        var optIdx: Int? = nil
        var cbArgIdx: Int? = nil

        var pos = 0
        if !isShell && pos < idxList.count && isArrayObject(vm.tempRoot(at: idxList[pos]), vm: vm) {
            argv = try readStringArray(vm.tempRoot(at: idxList[pos]), vm: vm)
            pos += 1
        }
        if pos < idxList.count {
            let v = vm.tempRoot(at: idxList[pos])
            if vm.isCallable(v) {
                cbArgIdx = idxList[pos]
                pos += 1
            } else if v.isObject {
                optIdx = idxList[pos]
                pos += 1
            } else if v.isUndefined || v.isNull {
                pos += 1
            }
        }
        if cbArgIdx == nil && pos < idxList.count {
            let v = vm.tempRoot(at: idxList[pos])
            if vm.isCallable(v) {
                cbArgIdx = idxList[pos]
            }
        }

        // In Node.js, exec/execFile default to utf8 string output (unless encoding: "buffer" or null).
        let cfg = try parseOptions(
            command: cmd,
            args: argv,
            optVal: optIdx.map { vm.tempRoot(at: $0) },
            defaultShell: isShell,
            defaultEncoding: .utf8,
            defaultMaxBuffer: 1024 * 1024,
            vm: vm
        )
        let finalCb = cbArgIdx.map { vm.tempRoot(at: $0) }
        return (cfg, finalCb)
    }

    private nonisolated(unsafe) static let execFileAsyncFn: NativeFunction = { vm, _, args in
        let (cfg, cb) = try parseExecAsyncArgs(args: args, isShell: false, vm: vm)
        return try startAsyncChild(cfg: cfg, callback: cb, promiseHandle: nil, vm: vm)
    }

    private nonisolated(unsafe) static let execAsyncFn: NativeFunction = { vm, _, args in
        let (cfg, cb) = try parseExecAsyncArgs(args: args, isShell: true, vm: vm)
        return try startAsyncChild(cfg: cfg, callback: cb, promiseHandle: nil, vm: vm)
    }

    private nonisolated(unsafe) static let execFilePromisifiedFn: NativeFunction = { vm, _, args in
        let (cfg, _) = try parseExecAsyncArgs(args: args, isShell: false, vm: vm)
        let loop = vm.ensureEventLoop()
        let (promise, handle) = try loop.makeAsyncPromise(on: vm)
        let pMark = vm.pushTempRoot(promise)
        defer { vm.popTempRoots(to: pMark) }
        let child = try startAsyncChild(cfg: cfg, callback: nil, promiseHandle: handle, vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: pMark), name: "child", value: child, vm: vm)
        return vm.tempRoot(at: pMark)
    }

    private nonisolated(unsafe) static let execPromisifiedFn: NativeFunction = { vm, _, args in
        let (cfg, _) = try parseExecAsyncArgs(args: args, isShell: true, vm: vm)
        let loop = vm.ensureEventLoop()
        let (promise, handle) = try loop.makeAsyncPromise(on: vm)
        let pMark = vm.pushTempRoot(promise)
        defer { vm.popTempRoots(to: pMark) }
        let child = try startAsyncChild(cfg: cfg, callback: nil, promiseHandle: handle, vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: pMark), name: "child", value: child, vm: vm)
        return vm.tempRoot(at: pMark)
    }
}
