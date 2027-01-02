import CChamoisABI
import ChamoisCompile
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisInspector
import ChamoisVM

/// The state that the JSI bridge keeps with each VM (`JSVM.embedderData`).
private final class JSIVMState {
    /// Compile JavaScript source with a debugger marker at each statement.
    var debugStatements = false
    /// With `debugStatements`: the source text of each script by URL, for the debugger clients.
    /// JS thread only.
    var scriptSources: [String: String] = [:]
    private let inspectorStorage = ChamoisLock<JSIInspector?>(initialState: nil)

    /// The debugger session of the VM. Safe on all threads.
    func inspector(create: Bool) -> JSIInspector? {
        inspectorStorage.withLock { storage in
            if storage == nil && create {
                let inspector = JSIInspector()
                // Runs on the JS thread.
                inspector.session.scriptSourceProvider = { [weak self] url in self?.scriptSources[url] }
                storage = inspector
            }
            return storage
        }
    }
}

/// One client of the debugger session of a VM (one debugger frontend). The object keeps `ctx`
/// until its last reference goes away, so a send that started before `disconnect` stays valid.
private final class JSIInspectorClient: @unchecked Sendable {
    let inspector: JSIInspector
    let id: Int64
    let ctx: UnsafeMutableRawPointer?
    let sendFn: ChJsiInspectorSendFn?
    let releaseFn: ChJsiReleaseFn?

    init(inspector: JSIInspector, id: Int64, ctx: UnsafeMutableRawPointer?,
         sendFn: ChJsiInspectorSendFn?, releaseFn: ChJsiReleaseFn?) {
        self.inspector = inspector
        self.id = id
        self.ctx = ctx
        self.sendFn = sendFn
        self.releaseFn = releaseFn
    }

    deinit {
        if let release = releaseFn, let ctx { release(ctx) }
    }
}

/// The debugger session of one VM and its clients.
private final class JSIInspector: @unchecked Sendable {
    private struct ClientsState {
        var clients: [Int64: JSIInspectorClient] = [:]
        var nextClientId: Int64 = 1
    }
    let session = CDPSession(title: "Chamois", scriptURL: "")
    /// Guards `clients`. No send runs with the lock held.
    private let state = ChamoisLock(initialState: ClientsState())
    /// JS thread only.
    var isAttached = false

    init() {
        session.evaluatesTypeScript = false
        session.sendBytes = { [unowned self] clientId, bytes in
            let found = self.state.withLock { $0.clients[clientId] }
            guard let client = found, let send = client.sendFn else { return }
            bytes.withUnsafeBufferPointer { buf in
                send(client.ctx, buf.baseAddress, buf.count)
            }
        }
    }

    func addClient(ctx: UnsafeMutableRawPointer?, sendFn: ChJsiInspectorSendFn?, releaseFn: ChJsiReleaseFn?) -> JSIInspectorClient {
        let client = state.withLock { s -> JSIInspectorClient in
            let client = JSIInspectorClient(inspector: self, id: s.nextClientId, ctx: ctx, sendFn: sendFn, releaseFn: releaseFn)
            s.nextClientId += 1
            s.clients[client.id] = client
            return client
        }
        session.clientConnected(client.id)
        return client
    }

    func removeClient(_ client: JSIInspectorClient) {
        let known = state.withLock { $0.clients.removeValue(forKey: client.id) != nil }
        guard known else { return }
        session.clientDisconnected(client.id)
    }

    /// JS thread. Connects the session to the VM the first time, then runs the queued requests.
    func drain(vm: JSVM) {
        if !isAttached {
            isAttached = true
            // React Native has its own console, which reports with chamois_jsi_inspector_console.
            session.attach(to: vm, hookConsole: false)
        }
        session.drainPendingCommands(vm: vm)
    }

    /// JS thread, when the VM is destroyed.
    func shutDown() {
        session.stop()
        if isAttached {
            session.detach()
            isAttached = false
        }
    }
}

@inline(__always)
private func jsiState(_ vm: JSVM) -> JSIVMState? {
    vm.embedderData as? JSIVMState
}

/// With debug statements on: keeps the text of a JavaScript source buffer, so that a debugger
/// client can show it (`Debugger.getScriptSource`). A `.chbc` buffer has no source text.
private func rememberScriptSource(_ vm: JSVM, _ ptr: UnsafePointer<UInt8>?, _ len: Int, url: String) {
    guard let state = jsiState(vm), state.debugStatements, !url.isEmpty, let ptr, len > 0 else { return }
    if BytecodeModule.isSerialized(UnsafeRawBufferPointer(start: ptr, count: len)) { return }
    state.scriptSources[url] = decodeUTF8String(ptr, len)
}

@_cdecl("chamois_jsi_inspector_connect")
public func chamoisJsiInspectorConnect(
    _ swiftVm: UnsafeMutableRawPointer?,
    _ config: UnsafePointer<ChJsiInspectorClientConfig>?,
    _ ctx: UnsafeMutableRawPointer?,
    _ sendFn: ChJsiInspectorSendFn?,
    _ releaseFn: ChJsiReleaseFn?
) -> UnsafeMutableRawPointer? {
    guard let swiftVm,
          let inspector = jsiState(Unmanaged<JSVM>.fromOpaque(swiftVm).takeUnretainedValue())?.inspector(create: true)
    else { return nil }
    let cfg = config?.pointee ?? ChJsiInspectorClientConfig()
    let session = inspector.session
    let client = inspector.addClient(ctx: ctx, sendFn: sendFn, releaseFn: releaseFn)
    // The VM thread applies these before the commands that follow.
    session.queueExecutionContext(
        id: cfg.executionContextId != 0 ? Int(cfg.executionContextId) : nil,
        name: (cfg.executionContextName ?? cfg.title).map { String(cString: $0) },
        origin: cfg.executionContextOrigin.map { String(cString: $0) },
        for: client.id)
    if cfg.enableRuntimeDomain != 0 { session.queueHostCommand("Runtime.enable", for: client.id) }
    if cfg.enableDebuggerDomain != 0 { session.queueHostCommand("Debugger.enable", for: client.id) }
    if let state = cfg.importedState, cfg.importedStateLen > 0 {
        session.importState(json: Array(UnsafeBufferPointer(start: state, count: Int(cfg.importedStateLen))), for: client.id)
    }
    return Unmanaged.passRetained(client).toOpaque()
}

@_cdecl("chamois_jsi_inspector_dispatch")
public func chamoisJsiInspectorDispatch(
    _ clientPtr: UnsafeMutableRawPointer?, _ json: UnsafePointer<UInt8>?, _ len: Int
) -> Int32 {
    guard let clientPtr, let json, len > 0 else { return 0 }
    let client = Unmanaged<JSIInspectorClient>.fromOpaque(clientPtr).takeUnretainedValue()
    return client.inspector.session.receive(bytes: Array(UnsafeBufferPointer(start: json, count: len)), from: client.id) ? 1 : 0
}

@_cdecl("chamois_jsi_inspector_drain")
public func chamoisJsiInspectorDrain(_ swiftVm: UnsafeMutableRawPointer?) {
    guard let swiftVm else { return }
    let vm = Unmanaged<JSVM>.fromOpaque(swiftVm).takeUnretainedValue()
    jsiState(vm)?.inspector(create: false)?.drain(vm: vm)
}

@_cdecl("chamois_jsi_inspector_console")
public func chamoisJsiInspectorConsole(
    _ swiftVm: UnsafeMutableRawPointer?,
    _ type: UnsafePointer<CChar>?,
    _ args: UnsafePointer<UInt64>?,
    _ argc: Int,
    _ timestampMs: Double
) {
    guard let swiftVm else { return }
    let vm = Unmanaged<JSVM>.fromOpaque(swiftVm).takeUnretainedValue()
    // With debug statements on (a development runtime), the session keeps the messages that come
    // before the first debugger client connects.
    guard let state = jsiState(vm), let inspector = state.inspector(create: state.debugStatements) else { return }
    // A session that no client drained yet is connected here, so that it keeps the message.
    if !inspector.isAttached { inspector.drain(vm: vm) }
    var values: [JSValue] = []
    if let args, argc > 0 {
        values.reserveCapacity(argc)
        for i in 0..<argc { values.append(JSValue(raw: args[i])) }
    }
    // The caller keeps the values alive (JSI handles); the session pins the objects it reports.
    inspector.session.addConsoleMessage(
        type: type.map { String(cString: $0) } ?? "log", args: values, timestampMs: timestampMs > 0 ? timestampMs : nil)
}

@_cdecl("chamois_jsi_inspector_export_state")
public func chamoisJsiInspectorExportState(
    _ clientPtr: UnsafeMutableRawPointer?, _ ctx: UnsafeMutableRawPointer?, _ sink: ChJsiUtf8SinkFn?
) {
    guard let clientPtr, let sink else { return }
    let client = Unmanaged<JSIInspectorClient>.fromOpaque(clientPtr).takeUnretainedValue()
    let bytes = client.inspector.session.exportedStateJSON
    bytes.withUnsafeBufferPointer { buf in
        sink(ctx, buf.baseAddress, buf.count)
    }
}

@_cdecl("chamois_jsi_inspector_disconnect")
public func chamoisJsiInspectorDisconnect(_ clientPtr: UnsafeMutableRawPointer?) {
    guard let clientPtr else { return }
    let client = Unmanaged<JSIInspectorClient>.fromOpaque(clientPtr).takeRetainedValue()
    client.inspector.removeClient(client)
}

private enum PreparedBacking {
    case bytecode(BytecodeModule)
    case mapped(MappedBytecodeImage)
}

private final class PreparedScriptBox {
    let backing: PreparedBacking
    let sourceURL: String
    var cachedVmId: UInt32 = 0
    var cachedLoaded: LoadedModule?

    init(backing: PreparedBacking, sourceURL: String) {
        self.backing = backing
        self.sourceURL = sourceURL
    }
}

@inline(__always)
private func unwrapVM(_ ptr: UnsafeMutableRawPointer?) -> JSVM {
    Unmanaged<JSVM>.fromOpaque(ptr!).takeUnretainedValue()
}

@inline(__always)
private func decodeUTF8String(_ ptr: UnsafePointer<UInt8>?, _ len: Int) -> String {
    guard len > 0, let ptr else { return "" }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
}

/// The bundle of an app that was built for Hermes.
private struct HermesBytecodeError: Error, CustomStringConvertible {
    static let magic: [UInt8] = [0xC6, 0x1F, 0xBC, 0x03, 0xC1, 0x03, 0x19, 0x1F]
    let sourceURL: String

    var description: String {
        "\(sourceURL) is Hermes bytecode, but this app runs on Chamois. Compile the bundle with `chamois compile`"
    }
}

/// A script buffer holds JavaScript source or a `.chbc` bytecode file (BytecodeFile.swift), which a
/// build step makes with `chamoisc`. `.chbc` v2 files stay zero-copy in place by retaining
/// `bufferOwner` inside `MappedBytecodeImage`; ownership of `bufferOwner` is always consumed and
/// released exactly once (on error, immediately for v1/unaligned buffers, or on image `deinit`).
private func prepareScriptBacking(
    _ ptr: UnsafePointer<UInt8>?,
    _ len: Int,
    moduleName: String,
    bufferOwner: UnsafeMutableRawPointer?,
    bufferRelease: ChJsiReleaseFn?,
    verifyChecksum: Bool,
    debugStatements: Bool = false
) throws -> PreparedBacking {
    var ownershipTransferred = false
    defer {
        if !ownershipTransferred, let owner = bufferOwner, let rel = bufferRelease {
            rel(owner)
        }
    }
    if let ptr, len > 0 {
        let bytes = UnsafeRawBufferPointer(start: ptr, count: len)
        if BytecodeModule.isSerialized(bytes) {
            if BytecodeModule.isMappedVersion(BytecodeModule.serializedVersion(bytes)) {
                if let owner = bufferOwner, let rel = bufferRelease {
                    ownershipTransferred = true
                    let image = try MappedBytecodeImage(
                        pinnedBase: ptr,
                        count: len,
                        verifyChecksum: verifyChecksum,
                        release: { rel(owner) }
                    )
                    return .mapped(image)
                }
                let image = try MappedBytecodeImage(copying: bytes, verifyChecksum: verifyChecksum)
                return .mapped(image)
            }
            return .bytecode(try BytecodeModule(serialized: bytes))
        }
        if bytes.starts(with: HermesBytecodeError.magic) { throw HermesBytecodeError(sourceURL: moduleName) }
    }
    return .bytecode(try JSCompiler.compile(
        decodeUTF8String(ptr, len),
        moduleName: moduleName,
        debugStatements: debugStatements,
        lazy: len >= 16_384))
}

private func loadPreparedBacking(_ backing: PreparedBacking, into vm: JSVM, sourceURL: String) throws -> LoadedModule {
    switch backing {
    case .mapped(let image):
        return try vm.loadMappedModule(image, sourceURL: sourceURL)
    case .bytecode(let module):
        return try vm.loadModule(module, sourceURL: sourceURL)
    }
}

@inline(__always)
private func decodeCStringLen(_ ptr: UnsafePointer<CChar>?, _ len: Int) -> String {
    guard len > 0, let ptr else { return "" }
    return ptr.withMemoryRebound(to: UInt8.self, capacity: len) { u8 in
        String(decoding: UnsafeBufferPointer(start: u8, count: len), as: UTF8.self)
    }
}

@_cdecl("chamois_jsi_compile_bytecode")
public func chamoisJsiCompileBytecode(
    _ src: UnsafePointer<UInt8>?,
    _ len: Int,
    _ moduleName: UnsafePointer<CChar>?,
    _ outBytes: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
    _ outLen: UnsafeMutablePointer<Int>?
) -> Int32 {
    func give(_ bytes: [UInt8]) {
        let buf = malloc(max(bytes.count, 1))!.assumingMemoryBound(to: UInt8.self)
        bytes.withUnsafeBufferPointer { buf.update(from: $0.baseAddress!, count: bytes.count) }
        outBytes?.pointee = buf
        outLen?.pointee = bytes.count
    }
    let name = moduleName.map { String(cString: $0) } ?? "<main>"
    do {
        give(try JSCompiler.compile(decodeUTF8String(src, len), moduleName: name).serialized())
        return 1
    } catch {
        give(Array(String(describing: error).utf8) + [0])
        return 0
    }
}

@_cdecl("chamois_jsi_get_bridge_ops")
public func chamoisJsiGetBridgeOps(_ outOps: UnsafeMutablePointer<ChJsiBridgeOps>?) {
    guard let outOps else { return }
    var ops = ChJsiBridgeOps()

    // MARK: Lifecycle & GC

    ops.vmCreate = { configPtr in
        let cfg = configPtr?.pointee ?? ChJsiRuntimeConfig()
        let nursery = cfg.nurseryBytes > 0 ? cfg.nurseryBytes : 4 * 1024 * 1024
        let oldSpace = cfg.oldSemiSpaceBytes > 0 ? cfg.oldSemiSpaceBytes : 32 * 1024 * 1024
        // The old generation starts at `oldSpace` and can grow to `maxOldSpace`.
        let maxOldSpace = cfg.maxOldSemiSpaceBytes > 0
            ? max(cfg.maxOldSemiSpaceBytes, oldSpace)
            : max(oldSpace, 512 * 1024 * 1024)
        let maxNursery: Int? = cfg.maxNurseryBytes > 0 ? cfg.maxNurseryBytes : nil
        let mode = VMThreadSafetyMode(rawValue: cfg.threadSafetyMode) ?? .unchecked
        let vmConfig = JSVMConfiguration(
            threadSafety: mode,
            validateForeignValues: cfg.validateForeignValues != 0,
            skipBytecodeChecksum: cfg.skipBytecodeChecksum != 0,
            allowsDynamicCode: cfg.disallowDynamicCode == 0
        )
        let vm = JSVM(
            nurseryBytes: nursery,
            oldSemiSpaceBytes: oldSpace,
            maxOldSemiSpaceBytes: maxOldSpace,
            launchNurseryBytes: cfg.launchNurseryBytes,
            maxNurseryBytes: maxNursery,
            configuration: vmConfig
        )
        // eval and Function compile with ChamoisCompile (JSVMConfiguration.allowsDynamicCode).
        vm.dynamicCodeCompiler = .javaScript
        do {
            // Before `gcStress`. This does not run JavaScript code.
            try vm.installTextCodingGlobalsLazily()
        } catch {
            assertionFailure("Chamois: no TextEncoder and TextDecoder: \(error)")
        }
        if cfg.gcStress != 0 {
            vm.heap.gcStress = true
        }
        let state = JSIVMState()
        state.debugStatements = cfg.debugStatements != 0
        vm.embedderData = state
        return Unmanaged.passRetained(vm).toOpaque()
    }

    ops.vmDestroy = { swiftVm in
        guard let swiftVm else { return }
        let vm = Unmanaged<JSVM>.fromOpaque(swiftVm).takeUnretainedValue()
        // A debugger session must not keep the VM paused or call into it after this point.
        jsiState(vm)?.inspector(create: false)?.shutDown()
        Unmanaged<JSVM>.fromOpaque(swiftVm).release()
    }

    ops.vmGetState = { swiftVm in
        unwrapVM(swiftVm).statePtr
    }

    ops.nurseryLimit = { swiftVm in
        unwrapVM(swiftVm).heap.nurseryLimit
    }

    ops.collectMinor = { swiftVm in
        let vm = unwrapVM(swiftVm)
        do {
            try vm.collectMinorGC()
            return CH_DISPATCH_OK
        } catch {
            return CH_DISPATCH_OOM
        }
    }

    ops.collectMajor = { swiftVm in
        let vm = unwrapVM(swiftVm)
        do {
            try vm.collectMajorGC()
            return CH_DISPATCH_OK
        } catch {
            return CH_DISPATCH_OOM
        }
    }

    ops.getHeapInfo = { swiftVm, outInfo in
        guard let outInfo else { return }
        outInfo.pointee = unwrapVM(swiftVm).jsiHeapInfo()
    }

    ops.setExternalMemoryPressure = { swiftVm, objRaw, bytes in
        unwrapVM(swiftVm).jsiSetExternalMemoryPressure(JSValue(raw: objRaw), bytes: Int(bytes))
    }

    ops.setFinalizeCallbacks = { swiftVm, ctx, willFinalize, didFinalize in
        let vm = unwrapVM(swiftVm)
        if let willFinalize {
            vm.heap.onWillFinalize = { willFinalize(ctx) }
        } else {
            vm.heap.onWillFinalize = nil
        }
        if let didFinalize {
            vm.heap.onDidFinalize = { didFinalize(ctx) }
        } else {
            vm.heap.onDidFinalize = nil
        }
    }

    // MARK: Compilation, evaluation, microtasks

    ops.compileScript = { swiftVm, utf8, len, sourceUrl, sourceUrlLen, bufferOwner, bufferRelease, outPrepared in
        let vm = unwrapVM(swiftVm)
        let url = decodeCStringLen(sourceUrl, Int(sourceUrlLen))
        do {
            // Before the call below, which can release the buffer.
            rememberScriptSource(vm, utf8, Int(len), url: url)
            let backing = try prepareScriptBacking(
                utf8,
                Int(len),
                moduleName: url.isEmpty ? "<main>" : url,
                bufferOwner: bufferOwner,
                bufferRelease: bufferRelease,
                verifyChecksum: !vm.configuration.skipBytecodeChecksum,
                debugStatements: jsiState(vm)?.debugStatements ?? false
            )
            let box = PreparedScriptBox(backing: backing, sourceURL: url)
            outPrepared?.pointee = Unmanaged.passRetained(box).toOpaque()
            return CH_DISPATCH_OK
        } catch {
            vm.jsiSetSyntaxError(String(describing: error))
            return CH_DISPATCH_THROW
        }
    }

    ops.freePreparedScript = { prepared in
        guard let prepared else { return }
        Unmanaged<PreparedScriptBox>.fromOpaque(prepared).release()
    }

    ops.evalScript = { swiftVm, utf8, len, sourceUrl, sourceUrlLen, bufferOwner, bufferRelease, outVal in
        let vm = unwrapVM(swiftVm)
        let url = decodeCStringLen(sourceUrl, Int(sourceUrlLen))
        do {
            // Before the call below, which can release the buffer.
            rememberScriptSource(vm, utf8, Int(len), url: url)
            let backing = try prepareScriptBacking(
                utf8,
                Int(len),
                moduleName: url.isEmpty ? "<main>" : url,
                bufferOwner: bufferOwner,
                bufferRelease: bufferRelease,
                verifyChecksum: !vm.configuration.skipBytecodeChecksum,
                debugStatements: jsiState(vm)?.debugStatements ?? false
            )
            let loaded = try loadPreparedBacking(backing, into: vm, sourceURL: url)
            let (st, res) = vm.jsiRunLoadedModule(loaded)
            outVal?.pointee = res.raw
            return st
        } catch {
            vm.jsiSetSyntaxError(String(describing: error))
            outVal?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
    }

    ops.evalPrepared = { swiftVm, prepared, outVal in
        guard let prepared else {
            outVal?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let vm = unwrapVM(swiftVm)
        let box = Unmanaged<PreparedScriptBox>.fromOpaque(prepared).takeUnretainedValue()
        let loaded: LoadedModule
        if box.cachedVmId == vm.vmId, let cached = box.cachedLoaded {
            loaded = cached
        } else {
            do {
                let l = try loadPreparedBacking(box.backing, into: vm, sourceURL: box.sourceURL)
                box.cachedVmId = vm.vmId
                box.cachedLoaded = l
                loaded = l
            } catch {
                vm.jsiSetSyntaxError(String(describing: error))
                outVal?.pointee = CH_ETAG_UNDEFINED
                return CH_DISPATCH_THROW
            }
        }
        let (st, res) = vm.jsiRunLoadedModule(loaded)
        outVal?.pointee = res.raw
        return st
    }

    ops.queueMicrotask = { swiftVm, fnRaw in
        unwrapVM(swiftVm).queueMicrotask(JSValue(raw: fnRaw))
    }

    ops.drainMicrotasks = { swiftVm, maxTasks, outDone in
        let (st, done) = unwrapVM(swiftVm).jsiDrainMicrotasks(maxTasks: Int(maxTasks))
        outDone?.pointee = done ? 1 : 0
        return st
    }

    // MARK: Atoms / PropNameID

    ops.internAtomUtf8 = { swiftVm, bytes, len in
        unwrapVM(swiftVm).jsiInternAtom(utf8: UnsafeBufferPointer(start: bytes, count: Int(len)))
    }

    ops.internAtomUtf16 = { swiftVm, units, len in
        unwrapVM(swiftVm).jsiInternAtom(utf16: UnsafeBufferPointer(start: units, count: Int(len)))
    }

    ops.internAtomFromString = { swiftVm, strRaw in
        unwrapVM(swiftVm).jsiInternAtom(fromString: JSValue(raw: strRaw))
    }

    ops.internAtomFromSymbol = { swiftVm, symRaw in
        unwrapVM(swiftVm).jsiInternAtom(fromSymbol: JSValue(raw: symRaw))
    }

    ops.readAtomUtf8 = { swiftVm, atomId, ctx, sink in
        guard let sink else { return CH_DISPATCH_OK }
        let vm = unwrapVM(swiftVm)
        if vm.configuration.threadSafety == .unchecked {
            var ptr: UnsafePointer<UInt8>? = nil
            var len: Int = 0
            if ch_jsi_read_atom_utf8(vm.statePtr, atomId, &ptr, &len) != 0 {
                sink(ctx, ptr, len)
                return CH_DISPATCH_OK
            }
        }
        var s = vm.jsiReadAtomUTF8(atomId)
        s.withUTF8 { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
        return CH_DISPATCH_OK
    }

    ops.readAtomUtf16 = { swiftVm, atomId, ctx, sink in
        guard let sink else { return CH_DISPATCH_OK }
        let units = unwrapVM(swiftVm).jsiReadAtomUTF16(atomId)
        units.withUnsafeBufferPointer { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
        return CH_DISPATCH_OK
    }

    // MARK: Strings, Symbols, BigInts, JSON

    ops.allocStringUtf8 = { swiftVm, bytes, len, outVal in
        let (st, val) = unwrapVM(swiftVm).jsiAllocStringUTF8(UnsafeBufferPointer(start: bytes, count: Int(len)))
        outVal?.pointee = val.raw
        return st
    }

    ops.allocStringUtf16 = { swiftVm, units, len, outVal in
        let (st, val) = unwrapVM(swiftVm).jsiAllocStringUTF16(units, count: Int(len))
        outVal?.pointee = val.raw
        return st
    }

    ops.readStringUtf16 = { swiftVm, strRaw, ctx, sink in
        guard let sink else { return CH_DISPATCH_OK }
        let units = unwrapVM(swiftVm).readStringUTF16(JSValue(raw: strRaw))
        units.withUnsafeBufferPointer { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
        return CH_DISPATCH_OK
    }

    ops.symbolToString = { swiftVm, symRaw, ctx, sink in
        guard let sink else { return CH_DISPATCH_OK }
        var s = unwrapVM(swiftVm).jsiSymbolToString(JSValue(raw: symRaw))
        s.withUTF8 { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
        return CH_DISPATCH_OK
    }

    ops.allocBigIntI64 = { swiftVm, val, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiAllocBigInt(int64: val)
        outVal?.pointee = res.raw
        return st
    }

    ops.allocBigIntU64 = { swiftVm, val, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiAllocBigInt(uint64: val)
        outVal?.pointee = res.raw
        return st
    }

    ops.bigIntIsI64 = { swiftVm, biRaw in
        unwrapVM(swiftVm).bigIntIsInt64(JSValue(raw: biRaw)) ? 1 : 0
    }

    ops.bigIntIsU64 = { swiftVm, biRaw in
        unwrapVM(swiftVm).bigIntIsUInt64(JSValue(raw: biRaw)) ? 1 : 0
    }

    ops.bigIntTruncateU64 = { swiftVm, biRaw in
        unwrapVM(swiftVm).bigIntToUInt64Truncating(JSValue(raw: biRaw))
    }

    ops.bigIntToString = { swiftVm, biRaw, radix, outStrRaw in
        let (st, res) = unwrapVM(swiftVm).jsiBigIntToString(JSValue(raw: biRaw), radix: radix)
        outStrRaw?.pointee = res.raw
        return st
    }

    ops.bigIntEquals = { swiftVm, aRaw, bRaw in
        unwrapVM(swiftVm).bigIntEquals(JSValue(raw: aRaw), JSValue(raw: bRaw)) ? 1 : 0
    }

    ops.jsonParseUtf8 = { swiftVm, bytes, len, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiJsonParse(utf8: UnsafeBufferPointer(start: bytes, count: Int(len)))
        outVal?.pointee = res.raw
        return st
    }

    // MARK: Objects, prototypes, HostObject, NativeState, WeakObject

    ops.getGlobal = { swiftVm in
        JSValue.object(unwrapVM(swiftVm).globalObject).raw
    }

    ops.allocObject = { swiftVm, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiAllocObject()
        outVal?.pointee = res.raw
        return st
    }

    ops.allocObjectWithProto = { swiftVm, protoRaw, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiAllocObjectWithProto(JSValue(raw: protoRaw))
        outVal?.pointee = res.raw
        return st
    }

    ops.allocHostObject = { swiftVm, ctx, getFn, setFn, keysFn, releaseFn, outVal in
        guard let ctx, let getFn, let setFn, let keysFn, let releaseFn else {
            outVal?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let (st, res) = unwrapVM(swiftVm).jsiAllocHostObject(
            context: ctx,
            get: unsafeBitCast(getFn, to: JsiHostObjectGetFn.self),
            set: unsafeBitCast(setFn, to: JsiHostObjectSetFn.self),
            keys: unsafeBitCast(keysFn, to: JsiHostObjectKeysFn.self),
            release: unsafeBitCast(releaseFn, to: JsiHostObjectReleaseFn.self)
        )
        outVal?.pointee = res.raw
        return st
    }

    ops.getHostObjectCtx = { swiftVm, objRaw in
        unwrapVM(swiftVm).getJsiHostObjectContext(JSValue(raw: objRaw))
    }

    ops.hasNativeState = { swiftVm, objRaw in
        unwrapVM(swiftVm).hasNativeState(JSValue(raw: objRaw)) ? 1 : 0
    }

    ops.getNativeStateCtx = { swiftVm, objRaw in
        unwrapVM(swiftVm).getNativeStateContext(JSValue(raw: objRaw))
    }

    ops.setNativeState = { swiftVm, objRaw, ctx, releaseFn in
        let rel: JsiNativeStateReleaseFn? = releaseFn.map { unsafeBitCast($0, to: JsiNativeStateReleaseFn.self) }
        return unwrapVM(swiftVm).jsiSetNativeState(JSValue(raw: objRaw), context: ctx, release: rel)
    }

    ops.setPrototypeOf = { swiftVm, objRaw, protoRaw in
        unwrapVM(swiftVm).jsiSetPrototypeOf(JSValue(raw: objRaw), JSValue(raw: protoRaw))
    }

    ops.getPrototypeOf = { swiftVm, objRaw, outProtoRaw in
        let (st, res) = unwrapVM(swiftVm).jsiGetPrototypeOf(JSValue(raw: objRaw))
        outProtoRaw?.pointee = res.raw
        return st
    }

    ops.getPropAtom = { swiftVm, objRaw, atomId, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiGetProperty(JSValue(raw: objRaw), atomId: atomId)
        outVal?.pointee = res.raw
        return st
    }

    ops.getPropVal = { swiftVm, objRaw, nameRaw, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiGetProperty(JSValue(raw: objRaw), nameVal: JSValue(raw: nameRaw))
        outVal?.pointee = res.raw
        return st
    }

    ops.hasPropAtom = { swiftVm, objRaw, atomId, outHas in
        let (st, has) = unwrapVM(swiftVm).jsiHasProperty(JSValue(raw: objRaw), atomId: atomId)
        outHas?.pointee = has ? 1 : 0
        return st
    }

    ops.hasPropVal = { swiftVm, objRaw, nameRaw, outHas in
        let (st, has) = unwrapVM(swiftVm).jsiHasProperty(JSValue(raw: objRaw), nameVal: JSValue(raw: nameRaw))
        outHas?.pointee = has ? 1 : 0
        return st
    }

    ops.setPropAtom = { swiftVm, objRaw, atomId, valRaw in
        unwrapVM(swiftVm).jsiSetProperty(JSValue(raw: objRaw), atomId: atomId, value: JSValue(raw: valRaw))
    }

    ops.setPropVal = { swiftVm, objRaw, nameRaw, valRaw in
        unwrapVM(swiftVm).jsiSetProperty(JSValue(raw: objRaw), nameVal: JSValue(raw: nameRaw), value: JSValue(raw: valRaw))
    }

    ops.deletePropAtom = { swiftVm, objRaw, atomId in
        unwrapVM(swiftVm).jsiDeleteProperty(JSValue(raw: objRaw), atomId: atomId)
    }

    ops.deletePropVal = { swiftVm, objRaw, nameRaw in
        unwrapVM(swiftVm).jsiDeleteProperty(JSValue(raw: objRaw), nameVal: JSValue(raw: nameRaw))
    }

    ops.getPropertyNames = { swiftVm, objRaw, outArrRaw in
        let (st, res) = unwrapVM(swiftVm).jsiGetPropertyNames(JSValue(raw: objRaw))
        outArrRaw?.pointee = res.raw
        return st
    }

    ops.lookupShapeSlot = { swiftVm, shapeId, atomId, outWritable in
        let vm = unwrapVM(swiftVm)
        if vm.configuration.threadSafety == .unchecked {
            var flags: UInt8 = 0
            let slot = ch_jsi_lookup_shape_slot(vm.statePtr, shapeId, atomId, &flags)
            outWritable?.pointee = flags
            return slot
        }
        let (slot, writable, hasLazyProps) = vm.jsiLookupShapeSlot(shapeId: shapeId, atomId: atomId)
        outWritable?.pointee = (writable ? 1 : 0) | (hasLazyProps ? 2 : 0)
        return slot
    }

    ops.readShapeEnumerableKeys = { swiftVm, shapeId, ctx, sink in
        guard let sink else { return }
        let vm = unwrapVM(swiftVm)
        if vm.configuration.threadSafety == .unchecked {
            withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { stack in
                var heapBuf: UnsafeMutablePointer<UInt32>? = nil
                var count: Int = 0
                let res = ch_jsi_read_shape_enum_keys(vm.statePtr, shapeId, stack.baseAddress, 64, &heapBuf, &count)
                defer { if let h = heapBuf { free(h) } }
                if res <= 0 {
                    sink(ctx, nil, Int.max)
                } else {
                    let base: UnsafePointer<UInt32>? = heapBuf.map { UnsafePointer($0) } ?? UnsafePointer(stack.baseAddress)
                    sink(ctx, base, count)
                }
            }
            return
        }
        guard let atoms = vm.jsiReadShapeEnumerableKeys(shapeId: shapeId) else {
            sink(ctx, nil, Int.max)
            return
        }
        atoms.withUnsafeBufferPointer { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
    }

    ops.defineLazyProperties = { swiftVm, objRaw, atomsPtr, attrsPtr, count, ctx, resolveFn, releaseFn, outOk in
        guard let ctx, let resolveFn, let releaseFn else {
            outOk?.pointee = 0
            return CH_DISPATCH_THROW
        }
        let atomsBuf = UnsafeBufferPointer(start: atomsPtr, count: Int(count))
        let attrsBuf = UnsafeBufferPointer(start: attrsPtr, count: Int(count))
        let (st, ok) = unwrapVM(swiftVm).jsiDefineLazyProperties(
            JSValue(raw: objRaw),
            atoms: atomsBuf,
            attrs: attrsBuf,
            context: ctx,
            resolve: resolveFn,
            release: releaseFn
        )
        outOk?.pointee = ok ? 1 : 0
        return st
    }

    ops.defineProperties = { swiftVm, objRaw, specsPtr, count, hostFnCall, hostFnRelease, lazyCtx, lazyResolve, lazyRelease, outOk in
        let vm = unwrapVM(swiftVm)
        if hostFnCall == nil && lazyCtx == nil &&
           ch_jsi_define_value_properties(vm.statePtr, objRaw, specsPtr, UInt32(count)) != 0 {
            outOk?.pointee = 1
            return CH_DISPATCH_OK
        }
        let specsBuf = UnsafeMutableBufferPointer(start: specsPtr, count: Int(count))
        let callCb: JsiHostFunctionCallFn? = hostFnCall.map { unsafeBitCast($0, to: JsiHostFunctionCallFn.self) }
        let releaseCb: JsiHostFunctionReleaseFn? = hostFnRelease.map { unsafeBitCast($0, to: JsiHostFunctionReleaseFn.self) }
        let (st, ok) = vm.jsiDefineProperties(
            JSValue(raw: objRaw),
            specs: specsBuf,
            hostFnCall: callCb,
            hostFnRelease: releaseCb,
            lazyCtx: lazyCtx,
            lazyResolve: lazyResolve,
            lazyRelease: lazyRelease
        )
        outOk?.pointee = ok ? 1 : 0
        return st
    }

    ops.createObjectWithProperties = { swiftVm, protoRaw, specsPtr, count, hostFnCall, hostFnRelease, lazyCtx, lazyResolve, lazyRelease, outObjRaw in
        let vm = unwrapVM(swiftVm)
        if hostFnCall == nil && lazyCtx == nil &&
           ch_jsi_create_object_with_values(vm.statePtr, protoRaw, specsPtr, UInt32(count), outObjRaw) != 0 {
            return CH_DISPATCH_OK
        }
        let specsBuf = UnsafeMutableBufferPointer(start: specsPtr, count: Int(count))
        let callCb: JsiHostFunctionCallFn? = hostFnCall.map { unsafeBitCast($0, to: JsiHostFunctionCallFn.self) }
        let releaseCb: JsiHostFunctionReleaseFn? = hostFnRelease.map { unsafeBitCast($0, to: JsiHostFunctionReleaseFn.self) }
        let (st, res) = vm.jsiCreateObjectWithProperties(
            prototype: JSValue(raw: protoRaw),
            specs: specsBuf,
            hostFnCall: callCb,
            hostFnRelease: releaseCb,
            lazyCtx: lazyCtx,
            lazyResolve: lazyResolve,
            lazyRelease: lazyRelease
        )
        outObjRaw?.pointee = res.raw
        return st
    }

    ops.allocWeakObject = { swiftVm, objRaw in
        let handle = unwrapVM(swiftVm).allocWeakObject(JSValue(raw: objRaw))
        return UInt64(handle.slot) | (UInt64(handle.generation) << 32)
    }

    ops.lockWeakObject = { swiftVm, packed in
        let handle = WeakObjectHandle(slot: UInt32(truncatingIfNeeded: packed), generation: UInt32(packed >> 32))
        return unwrapVM(swiftVm).lockWeakObject(handle).raw
    }

    ops.releaseWeakObject = { swiftVm, packed in
        let handle = WeakObjectHandle(slot: UInt32(truncatingIfNeeded: packed), generation: UInt32(packed >> 32))
        unwrapVM(swiftVm).releaseWeakObject(handle)
    }

    // MARK: Arrays, ArrayBuffer, TypedArray

    ops.isArray = { swiftVm, objRaw in
        unwrapVM(swiftVm).jsiIsArray(JSValue(raw: objRaw)) ? 1 : 0
    }

    ops.allocArray = { swiftVm, length, outArrRaw in
        let (st, res) = unwrapVM(swiftVm).jsiAllocArray(length: Int(length))
        outArrRaw?.pointee = res.raw
        return st
    }

    ops.arraySize = { swiftVm, arrRaw, outLen in
        let (st, len) = unwrapVM(swiftVm).jsiArraySize(JSValue(raw: arrRaw))
        outLen?.pointee = size_t(len)
        return st
    }

    ops.arrayGetIndex = { swiftVm, arrRaw, index, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiArrayGetIndex(JSValue(raw: arrRaw), index: Int(index))
        outVal?.pointee = res.raw
        return st
    }

    ops.arraySetIndex = { swiftVm, arrRaw, index, valRaw in
        unwrapVM(swiftVm).jsiArraySetIndex(JSValue(raw: arrRaw), index: Int(index), value: JSValue(raw: valRaw))
    }

    ops.arrayPushMany = { swiftVm, arrRaw, elems, count, outNewLen in
        let buf = UnsafeBufferPointer(start: elems, count: Int(count))
        let (st, newLen) = unwrapVM(swiftVm).jsiArrayPushMany(JSValue(raw: arrRaw), elements: buf)
        outNewLen?.pointee = size_t(newLen)
        return st
    }

    ops.allocExternalArrayBuffer = { swiftVm, data, byteLength, owner, deallocFn, outAbRaw in
        guard let owner, let deallocFn else {
            outAbRaw?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let dealloc = unsafeBitCast(deallocFn, to: (@convention(c) (UnsafeMutableRawPointer) -> Void).self)
        let (st, res) = unwrapVM(swiftVm).jsiAllocExternalArrayBuffer(
            data: data,
            byteLength: Int(byteLength),
            owner: owner,
            dealloc: dealloc
        )
        outAbRaw?.pointee = res.raw
        return st
    }

    ops.tryGetExternalBufferOwner = { swiftVm, abRaw in
        unwrapVM(swiftVm).tryGetExternalBufferOwner(JSValue(raw: abRaw))
    }

    ops.allocUint8Array = { swiftVm, length, outTaRaw in
        let (st, res) = unwrapVM(swiftVm).jsiAllocUint8Array(length: Int(length))
        outTaRaw?.pointee = res.raw
        return st
    }

    ops.allocUint8ArrayFromBuffer = { swiftVm, abRaw, byteOffset, length, outTaRaw in
        let (st, res) = unwrapVM(swiftVm).jsiAllocUint8Array(
            buffer: JSValue(raw: abRaw),
            byteOffset: Int(byteOffset),
            length: Int(length)
        )
        outTaRaw?.pointee = res.raw
        return st
    }

    // MARK: Functions, HostFunction, Call, Construct, InstanceOf, Errors

    ops.isFunction = { swiftVm, objRaw in
        unwrapVM(swiftVm).jsiIsFunction(JSValue(raw: objRaw)) ? 1 : 0
    }

    ops.allocHostFunction = { swiftVm, nameAtomId, paramCount, ctx, callFn, releaseFn, outFnRaw in
        guard let ctx, let callFn, let releaseFn else {
            outFnRaw?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let (st, res) = unwrapVM(swiftVm).jsiAllocHostFunction(
            nameAtomId: nameAtomId,
            paramCount: Int(paramCount),
            context: ctx,
            call: unsafeBitCast(callFn, to: JsiHostFunctionCallFn.self),
            release: unsafeBitCast(releaseFn, to: JsiHostFunctionReleaseFn.self)
        )
        outFnRaw?.pointee = res.raw
        return st
    }

    ops.allocClass = { swiftVm, nameAtomId, paramCount, superClassRaw, flags, ctx, ctorFn, releaseFn, outClassRaw in
        guard let ctx, let ctorFn, let releaseFn else {
            outClassRaw?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let (st, res) = unwrapVM(swiftVm).jsiAllocClass(
            nameAtomId: nameAtomId,
            paramCount: Int(paramCount),
            superClass: JSValue(raw: superClassRaw),
            flags: flags,
            context: ctx,
            constructor: unsafeBitCast(ctorFn, to: JsiHostFunctionCallFn.self),
            release: unsafeBitCast(releaseFn, to: JsiHostFunctionReleaseFn.self)
        )
        outClassRaw?.pointee = res.raw
        return st
    }

    ops.getHostFunctionCtx = { swiftVm, fnRaw in
        unwrapVM(swiftVm).getJsiHostFunctionContext(JSValue(raw: fnRaw))
    }

    ops.call = { swiftVm, fnRaw, thisRaw, args, argc, outVal in
        let buf = UnsafeBufferPointer(start: args, count: Int(argc))
        let (st, res) = unwrapVM(swiftVm).jsiCall(
            JSValue(raw: fnRaw),
            thisVal: JSValue(raw: thisRaw),
            args: buf
        )
        outVal?.pointee = res.raw
        return st
    }

    ops.callAsConstructor = { swiftVm, fnRaw, args, argc, outVal in
        let buf = UnsafeBufferPointer(start: args, count: Int(argc))
        let (st, res) = unwrapVM(swiftVm).jsiConstruct(JSValue(raw: fnRaw), args: buf)
        outVal?.pointee = res.raw
        return st
    }

    ops.instanceOf = { swiftVm, objRaw, ctorRaw, outResult in
        let (st, res) = unwrapVM(swiftVm).jsiInstanceOf(JSValue(raw: objRaw), JSValue(raw: ctorRaw))
        outResult?.pointee = res ? 1 : 0
        return st
    }

    ops.createError = { swiftVm, kind, msgStrRaw, outErrRaw in
        let (st, res) = unwrapVM(swiftVm).jsiCreateError(kind: kind, messageVal: JSValue(raw: msgStrRaw))
        outErrRaw?.pointee = res.raw
        return st
    }

    ops.createErrorFromUtf8 = { swiftVm, kind, msg, len, outErrRaw in
        let buf = UnsafeBufferPointer(start: msg, count: Int(len))
        let (st, res) = unwrapVM(swiftVm).jsiCreateError(kind: kind, utf8: buf)
        outErrRaw?.pointee = res.raw
        return st
    }

    outOps.pointee = ops
}
