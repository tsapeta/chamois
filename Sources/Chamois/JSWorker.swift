import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation

// MARK: - Public Worker Configuration & Fork Template

/// Options controlling Web `Worker` and `node:worker_threads` execution and `VMCheckpoint` fork acceleration.
public struct JSWorkerOptions: @unchecked Sendable {
    /// Base directory for resolving relative worker script paths. Defaults to the current working directory.
    public var baseDirectory: String?
    /// Install `WebGlobals` (`setTimeout`, `URL`, `TextEncoder`, `crypto`, `structuredClone`, `fetch`) in worker VMs.
    public var installWebGlobals: Bool
    /// Options passed to `installWebGlobals` in worker VMs.
    public var webGlobalsOptions: WebGlobalsOptions
    /// Allow inline `{ eval: true }` and `data:` URL worker scripts (default: `true`).
    public var allowEval: Bool
    /// Allow loading worker scripts from the host filesystem (default: `true`; set `false` for sandboxed workers).
    public var allowFileAccess: Bool
    /// Fork new workers from a cached pre-warmed `VMCheckpoint` instead of cold-initializing a `JSVM` (default: `true`).
    public var useTemplateFork: Bool
    /// Optional custom pre-warmed `VMCheckpoint` to fork every worker from (overrides the default template cache).
    public var templateCheckpoint: VMCheckpoint?
    /// Optional explicit `JSVMConfiguration` for worker VMs (e.g. custom heap limits).
    public var workerConfiguration: JSVMConfiguration?
    /// Optional cache key distinguishing different template configurations (e.g. Node built-in presets).
    public var templateCacheKey: String?
    /// Optional callback run once when building a template VM (or fresh non-forked worker VM) to install extra APIs.
    public var onConfigureTemplateVM: (@Sendable (JSVM, JSModuleLoader) throws -> Void)?
    /// Optional callback run on every worker VM after fork/boot to wire per-worker loaders or built-in providers.
    public var onAttachWorkerLoader: (@Sendable (JSVM, JSModuleLoader, JSWorkerRuntimeContext) throws -> Void)?

    public init(
        baseDirectory: String? = nil,
        installWebGlobals: Bool = true,
        webGlobalsOptions: WebGlobalsOptions = .default,
        allowEval: Bool = true,
        allowFileAccess: Bool = true,
        useTemplateFork: Bool = true,
        templateCheckpoint: VMCheckpoint? = nil,
        workerConfiguration: JSVMConfiguration? = nil,
        templateCacheKey: String? = nil,
        onConfigureTemplateVM: (@Sendable (JSVM, JSModuleLoader) throws -> Void)? = nil,
        onAttachWorkerLoader: (@Sendable (JSVM, JSModuleLoader, JSWorkerRuntimeContext) throws -> Void)? = nil
    ) {
        self.baseDirectory = baseDirectory
        self.installWebGlobals = installWebGlobals
        self.webGlobalsOptions = webGlobalsOptions
        self.allowEval = allowEval
        self.allowFileAccess = allowFileAccess
        self.useTemplateFork = useTemplateFork
        self.templateCheckpoint = templateCheckpoint
        self.workerConfiguration = workerConfiguration
        self.templateCacheKey = templateCacheKey
        self.onConfigureTemplateVM = onConfigureTemplateVM
        self.onAttachWorkerLoader = onAttachWorkerLoader
    }

    public static let `default` = JSWorkerOptions()

    public static let sandboxed = JSWorkerOptions(
        installWebGlobals: true,
        webGlobalsOptions: .sandboxed,
        allowEval: true,
        allowFileAccess: false,
        useTemplateFork: true
    )
}

/// Per-worker identity and channel context passed to `onAttachWorkerLoader` when booting a worker thread.
public struct JSWorkerRuntimeContext: @unchecked Sendable {
    public let threadId: Int
    public let workerName: String
    public let isNodeWorker: Bool
    public let workerPortId: Int64
    public let workerData: JSStructuredWireValue?
    public let argv: [String]?
    public let env: [String: String]?
    public let envDataSnapshot: [String: JSStructuredWireValue]
    public let forkedFromCheckpoint: Bool
    public let bootDurationNs: UInt64
}

/// Pre-warmed, reusable `VMCheckpoint` template for spawning isolated workers in microseconds.
///
/// Hosts can preload heavy libraries, schemas, or compiled bytecode into a template once and pass
/// `template.checkpoint` via `JSWorkerOptions(templateCheckpoint:)` so every `new Worker(...)`
/// forks from the warmed heap via OS Copy-on-Write (`ch_vm_remap_cow`) instead of re-booting.
public final class JSWorkerTemplate: @unchecked Sendable {
    public let checkpoint: VMCheckpoint

    public init(checkpoint: VMCheckpoint) {
        self.checkpoint = checkpoint
    }

    /// Boots a fresh `JSVM`, installs Web globals and message-channel primitives, runs `setup`,
    /// compacts the heap, and captures an immutable `VMCheckpoint` ready for parallel worker forks.
    public static func warm(
        configuration: JSVMConfiguration = JSVMConfiguration(),
        installWebGlobals: Bool = true,
        webGlobalsOptions: WebGlobalsOptions = .default,
        setup: ((JSVM, JSModuleLoader) throws -> Void)? = nil
    ) throws -> JSWorkerTemplate {
        let vm = JSVM(configuration: configuration)
        let loader = JSModuleLoader()
        loader.attachDynamicImport(to: vm)
        if installWebGlobals {
            try vm.installWebGlobals(options: webGlobalsOptions)
        }
        try JSWorkers.installMessagePrimitives(on: vm)
        if let setup {
            try setup(vm, loader)
        }
        if let loop = vm.attachedEventLoop {
            try loop.drain(on: vm)
        }
        loader.clearCache(on: vm)
        let cp = try vm.checkpoint()
        return JSWorkerTemplate(checkpoint: cp)
    }

    /// Forks a new isolated `JSVM` directly from this pre-warmed checkpoint.
    public func forkVM(configuration: JSVMConfiguration? = nil) throws -> JSVM {
        try checkpoint.fork(configuration: configuration)
    }
}

// MARK: - Worker Spawn Spec & Runtime Engine

public struct JSWorkerSpawnSpec: @unchecked Sendable {
    public enum Mode: Sendable {
        case web
        case node
    }

    public var mode: Mode
    public var specifier: String
    public var isEval: Bool
    public var isModule: Bool
    public var name: String
    public var workerData: JSStructuredWireValue?
    public var argv: [String]?
    public var env: [String: String]?
    public var maxOldGenMb: Int?
    public var maxYoungGenMb: Int?
    public var allowForkOverride: Bool?
    public var propagateGcStress: Bool

    public init(
        mode: Mode,
        specifier: String,
        isEval: Bool = false,
        isModule: Bool = false,
        name: String = "",
        workerData: JSStructuredWireValue? = nil,
        argv: [String]? = nil,
        env: [String: String]? = nil,
        maxOldGenMb: Int? = nil,
        maxYoungGenMb: Int? = nil,
        allowForkOverride: Bool? = nil,
        propagateGcStress: Bool = false
    ) {
        self.mode = mode
        self.specifier = specifier
        self.isEval = isEval
        self.isModule = isModule
        self.name = name
        self.workerData = workerData
        self.argv = argv
        self.env = env
        self.maxOldGenMb = maxOldGenMb
        self.maxYoungGenMb = maxYoungGenMb
        self.allowForkOverride = allowForkOverride
        self.propagateGcStress = propagateGcStress
    }
}

/// Core cross-platform Web `Worker`, `MessageChannel`, `MessagePort`, `BroadcastChannel`,
/// and fork-accelerated worker-thread runtime.
public enum JSWorkers {
    private static let primitivesInstalledKey = "__ch_worker_primitives_installed"
    private static let webWorkerInstalledKey = "__ch_web_worker_installed"

    // MARK: - Process-Wide Worker & Template Registries

    private final class WorkerHandle: @unchecked Sendable {
        struct State {
            var terminated: Bool = false
            var selfClosed: Bool = false
            var exited: Bool = false
            var exitCode: Int32 = 0
            var refed: Bool = true
            var workerVM: JSVM? = nil
            var workerLoop: JSEventLoop? = nil
            var onLifecyclePin: HostRoot? = nil
            var parentLoop: JSEventLoop? = nil
            var mainPortId: Int64 = 0
            var workerPortId: Int64 = 0
            var terminateWaiters: [(@Sendable (Int32) -> Void)] = []
        }
        let id: Int64
        let threadId: Int
        let state: ChamoisLock<State>

        init(id: Int64, threadId: Int) {
            self.id = id
            self.threadId = threadId
            self.state = ChamoisLock(initialState: State())
        }
    }

    private struct GlobalWorkerState {
        var nextWorkerId: Int64 = 1
        var nextThreadId: Int = 1
        var workers: [Int64: WorkerHandle] = [:]
        var vmOptionsByVmId: [UInt32: JSWorkerOptions] = [:]
        var vmActiveWorkerHandle: [UInt32: WorkerHandle] = [:]
        var templateCheckpoints: [String: VMCheckpoint] = [:]
        var envData: [String: JSStructuredWireValue] = [:]
    }

    private static let globalState = ChamoisLock<GlobalWorkerState>(initialState: GlobalWorkerState())

    /// Shared `worker_threads` environment data (`getEnvironmentData` / `setEnvironmentData`).
    public static func setEnvironmentData(key: String, value: JSStructuredWireValue?) {
        globalState.withLock { s in
            if let value { s.envData[key] = value }
            else { s.envData.removeValue(forKey: key) }
        }
    }

    public static func getEnvironmentData(key: String) -> JSStructuredWireValue? {
        globalState.withLock { $0.envData[key] }
    }

    /// Associates `options` with `vm` so `new Worker(...)` and `node:worker_threads` spawn
    /// workers inheriting this VM's configuration and optional `VMCheckpoint` template.
    public static func setWorkerOptions(_ options: JSWorkerOptions, for vm: JSVM) {
        globalState.withLock { $0.vmOptionsByVmId[vm.vmId] = options }
    }

    public static func workerOptions(for vm: JSVM) -> JSWorkerOptions {
        globalState.withLock { $0.vmOptionsByVmId[vm.vmId] } ?? .default
    }

    // MARK: - Snapshot Key Registration

    public static func snapshotFunctions() -> [String: NativeFunction] {
        [
            "chamois.worker.portCreateChannel": portCreateChannelFn,
            "chamois.worker.portAttach": portAttachFn,
            "chamois.worker.portStart": portStartFn,
            "chamois.worker.portPost": portPostFn,
            "chamois.worker.portReceiveSync": portReceiveSyncFn,
            "chamois.worker.portClose": portCloseFn,
            "chamois.worker.portCloseAfterDrain": portCloseAfterDrainFn,
            "chamois.worker.portSetRef": portSetRefFn,
            "chamois.worker.bcOpen": bcOpenFn,
            "chamois.worker.bcPost": bcPostFn,
            "chamois.worker.bcClose": bcCloseFn,
            "chamois.worker.bcSetRef": bcSetRefFn,
            "chamois.worker.webSpawn": webWorkerSpawnFn,
            "chamois.worker.terminate": workerTerminateFn,
            "chamois.worker.setRef": workerSetRefFn,
            "chamois.worker.selfClose": workerSelfCloseFn,
            "chamois.worker.importScripts": workerImportScriptsFn,
        ]
    }

    // MARK: - Public Installers

    /// Installs `MessageEvent`, `ErrorEvent`, `MessagePort`, `MessageChannel`, `BroadcastChannel`,
    /// and the Web `Worker` constructor on `vm`.
    public static func install(on vm: JSVM, options: JSWorkerOptions = .default) throws {
        setWorkerOptions(options, for: vm)
        try vm.withBoundary {
            try installMessagePrimitives(on: vm)
            try installWebWorkerGlobal(on: vm)
        }
    }

    /// Installs the same globals as `install(on:options:)`, but as lazy properties of the global
    /// object. The first read of a global compiles and runs the code of its group (the message
    /// primitives, or `Worker`).
    ///
    /// A VM with such a global that no code has read cannot be written to a `.chsnap` file, because
    /// host resolvers of lazy properties are not serializable. Use `install(on:options:)` for it.
    // @ref LLP 0006#program-start -- the CLI must not compile JavaScript at each start
    @_spi(ChamoisInternal)
    public static func installLazily(on vm: JSVM, options: JSWorkerOptions = .default) throws {
        setWorkerOptions(options, for: vm)
        try vm.withBoundary {
            var names: [String] = []
            if !vm.isTruthy(vm.getGlobal(primitivesInstalledKey)) { names += primitiveGlobalNames }
            if !vm.isTruthy(vm.getGlobal(webWorkerInstalledKey)) { names += workerGlobalNames }
            if names.isEmpty { return }
            try vm.defineLazyProperties(
                on: .object(vm.globalObject),
                descriptors: names.map { LazyPropertyDescriptor(name: $0) }
            ) { vm, _, atomId in
                try vm.withBoundary {
                    let exports = workerGlobalNames.contains(vm.atomName(atomId))
                        ? try webWorkerExports(on: vm)
                        : try messagePrimitiveExports(on: vm)
                    return try vm.getPropertyThrowing(exports, atomId: atomId)
                }
            }
            // The globals exist now, so a later call of the other installers must not write them.
            for key in [primitivesInstalledKey, webWorkerInstalledKey] {
                try vm.defineBuiltin(.object(vm.globalObject), name: key, value: .bool(true), attrs: .builtinMeta)
            }
        }
    }

    private static let primitiveExportsKey = "__ch_worker_primitive_exports"
    private static let webWorkerExportsKey = "__ch_web_worker_exports"
    private static let primitiveGlobalNames = [
        "MessageEvent", "ErrorEvent", "MessagePort", "MessageChannel", "BroadcastChannel",
        "__ch_attachMessagePort", "__ch_receiveMessageOnPort",
    ]
    private static let workerGlobalNames = ["Worker"]

    /// Assigns each property of `exports` in `names` to the global of the same name.
    private static func assignGlobals(_ names: [String], from exports: JSValue, on vm: JSVM) throws {
        let eMark = vm.pushTempRoot(exports)
        defer { vm.popTempRoots(to: eMark) }
        for name in names {
            let value = try vm.getPropertyThrowing(vm.tempRoot(at: eMark), atomId: vm.internAtom(name))
            let vMark = vm.pushTempRoot(value)
            try vm.setGlobal(name, vm.tempRoot(at: vMark))
            vm.popTempRoots(to: vMark)
        }
    }

    /// Installs `MessageEvent`, `ErrorEvent`, `MessagePort`, `MessageChannel`, `BroadcastChannel`,
    /// and internal `__ch_attachMessagePort` on `vm` (safe to call multiple times; snapshot-safe).
    public static func installMessagePrimitives(on vm: JSVM) throws {
        let existing = vm.getGlobal(primitivesInstalledKey)
        if vm.isTruthy(existing) { return }
        try assignGlobals(primitiveGlobalNames, from: try messagePrimitiveExports(on: vm), on: vm)
        try vm.defineBuiltin(.object(vm.globalObject), name: primitivesInstalledKey, value: .bool(true), attrs: .builtinMeta)
    }

    /// Compiles and runs the message primitives code once for each VM. The result is an object
    /// with one property for each name in `primitiveGlobalNames`.
    private static func messagePrimitiveExports(on vm: JSVM) throws -> JSValue {
        let cached = vm.getGlobal(primitiveExportsKey)
        if cached.isObject { return cached }

        let bridge = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
        let bMark = vm.pushTempRoot(bridge)
        defer { vm.popTempRoots(to: bMark) }
        let b = { vm.tempRoot(at: bMark) }

        func def(_ name: String, _ len: Int, _ key: String, _ fn: @escaping NativeFunction) throws {
            let f = try vm.registerNativeFunction(fn, name: name, length: len, snapshotKey: key)
            let fIdx = vm.pushTempRoot(f)
            try vm.setProperty(b(), atomId: vm.internAtom(name), value: vm.tempRoot(at: fIdx))
            vm.popTempRoots(to: fIdx)
        }

        try def("portCreateChannel", 0, "chamois.worker.portCreateChannel", portCreateChannelFn)
        try def("portAttach", 3, "chamois.worker.portAttach", portAttachFn)
        try def("portStart", 2, "chamois.worker.portStart", portStartFn)
        try def("portPost", 3, "chamois.worker.portPost", portPostFn)
        try def("portReceiveSync", 1, "chamois.worker.portReceiveSync", portReceiveSyncFn)
        try def("portClose", 1, "chamois.worker.portClose", portCloseFn)
        try def("portCloseAfterDrain", 1, "chamois.worker.portCloseAfterDrain", portCloseAfterDrainFn)
        try def("portSetRef", 2, "chamois.worker.portSetRef", portSetRefFn)
        try def("bcOpen", 2, "chamois.worker.bcOpen", bcOpenFn)
        try def("bcPost", 2, "chamois.worker.bcPost", bcPostFn)
        try def("bcClose", 1, "chamois.worker.bcClose", bcCloseFn)
        try def("bcSetRef", 2, "chamois.worker.bcSetRef", bcSetRefFn)

        let factory = try vm.evaluate("""
        (function installMessagePrimitives(native) {
            class MessageEvent {
                constructor(type, init) {
                    var o = init || {};
                    this.type = String(type || "message");
                    this.data = o.data !== undefined ? o.data : null;
                    this.origin = o.origin !== undefined ? String(o.origin) : "";
                    this.lastEventId = o.lastEventId !== undefined ? String(o.lastEventId) : "";
                    this.source = o.source !== undefined ? o.source : null;
                    this.ports = Array.isArray(o.ports) ? o.ports.slice() : [];
                }
            }

            class ErrorEvent {
                constructor(type, init) {
                    var o = init || {};
                    this.type = String(type || "error");
                    this.message = o.message !== undefined ? String(o.message) : "";
                    this.filename = o.filename !== undefined ? String(o.filename) : "";
                    this.lineno = typeof o.lineno === "number" ? o.lineno : 0;
                    this.colno = typeof o.colno === "number" ? o.colno : 0;
                    this.error = o.error !== undefined ? o.error : null;
                }
            }

            // Lightweight dual EventTarget + Node EventEmitter-compatible MessagePort.
            class MessagePort {
                constructor(portId) {
                    this.__ch_portId = typeof portId === "number" ? portId : 0;
                    this._started = false;
                    this._closed = false;
                    this._refed = false;
                    this._onmessage = null;
                    this._onmessageerror = null;
                    this._domListeners = Object.create(null);
                    this._nodeListeners = Object.create(null);
                    if (this.__ch_portId > 0) {
                        var self = this;
                        native.portAttach(this.__ch_portId, function(payload, isErr) {
                            self._deliver(payload, isErr);
                        }, false);
                    }
                }

                _deliver(payload, isErr) {
                    if (this._closed || !this.__ch_portId) return;
                    if (isErr) {
                        var evErr = new MessageEvent("messageerror", { data: payload });
                        if (typeof this._onmessageerror === "function") {
                            this._onmessageerror.call(this, evErr);
                        }
                        this._dispatchDom("messageerror", evErr);
                        this._emitNode("messageerror", payload);
                        return;
                    }
                    var ev = new MessageEvent("message", { data: payload });
                    if (typeof this._onmessage === "function") {
                        this._onmessage.call(this, ev);
                    }
                    this._dispatchDom("message", ev);
                    this._emitNode("message", payload);
                }

                _dispatchDom(type, ev) {
                    var list = this._domListeners[type];
                    if (!list || list.length === 0) return;
                    var snap = list.slice();
                    for (var i = 0; i < snap.length; i++) {
                        var item = snap[i];
                        if (item.once) this.removeEventListener(type, item.fn);
                        item.fn.call(this, ev);
                    }
                }

                _emitNode(type, arg) {
                    var list = this._nodeListeners[type];
                    if (!list || list.length === 0) return false;
                    var snap = list.slice();
                    for (var i = 0; i < snap.length; i++) {
                        var item = snap[i];
                        if (item.once) this.off(type, item.fn);
                        item.fn.call(this, arg);
                    }
                    return true;
                }

                get onmessage() { return this._onmessage; }
                set onmessage(fn) {
                    this._onmessage = typeof fn === "function" ? fn : null;
                    if (this._onmessage) this.start();
                }

                get onmessageerror() { return this._onmessageerror; }
                set onmessageerror(fn) {
                    this._onmessageerror = typeof fn === "function" ? fn : null;
                }

                start() {
                    if (this._closed || !this.__ch_portId) return;
                    if (!this._started) {
                        this._started = true;
                        this._refed = true;
                        native.portStart(this.__ch_portId, true);
                    }
                }

                postMessage(value, transferList) {
                    if (this._closed || !this.__ch_portId) return;
                    var list = transferList;
                    if (list && !Array.isArray(list) && typeof list === "object" && list.transfer !== undefined) {
                        list = list.transfer;
                    }
                    native.portPost(this.__ch_portId, value, list);
                }

                close() {
                    if (this._closed) return;
                    this._closed = true;
                    var pid = this.__ch_portId;
                    this.__ch_portId = 0;
                    if (pid > 0) native.portClose(pid);
                    this._dispatchDom("close", { type: "close" });
                    this._emitNode("close");
                }

                _closeAfterDrain() {
                    if (this._closed) return;
                    var pid = this.__ch_portId;
                    if (pid > 0) native.portCloseAfterDrain(pid);
                }

                ref() {
                    if (!this._closed && this.__ch_portId > 0) {
                        this._refed = true;
                        native.portSetRef(this.__ch_portId, true);
                    }
                    return this;
                }

                unref() {
                    if (!this._closed && this.__ch_portId > 0) {
                        this._refed = false;
                        native.portSetRef(this.__ch_portId, false);
                    }
                    return this;
                }

                addEventListener(type, fn, opts) {
                    if (typeof fn !== "function") return;
                    var t = String(type);
                    var once = Boolean(opts && typeof opts === "object" && opts.once);
                    if (!this._domListeners[t]) this._domListeners[t] = [];
                    this._domListeners[t].push({ fn: fn, once: once });
                }

                removeEventListener(type, fn) {
                    var t = String(type);
                    var list = this._domListeners[t];
                    if (!list) return;
                    for (var i = list.length - 1; i >= 0; i--) {
                        if (list[i].fn === fn) { list.splice(i, 1); break; }
                    }
                }

                on(type, fn) {
                    if (typeof fn !== "function") return this;
                    var t = String(type);
                    if (!this._nodeListeners[t]) this._nodeListeners[t] = [];
                    this._nodeListeners[t].push({ fn: fn, once: false });
                    if (t === "message") this.start();
                    return this;
                }

                addListener(type, fn) { return this.on(type, fn); }

                once(type, fn) {
                    if (typeof fn !== "function") return this;
                    var t = String(type);
                    if (!this._nodeListeners[t]) this._nodeListeners[t] = [];
                    this._nodeListeners[t].push({ fn: fn, once: true });
                    if (t === "message") this.start();
                    return this;
                }

                off(type, fn) {
                    var t = String(type);
                    var list = this._nodeListeners[t];
                    if (!list) return this;
                    for (var i = list.length - 1; i >= 0; i--) {
                        if (list[i].fn === fn) { list.splice(i, 1); break; }
                    }
                    return this;
                }

                removeListener(type, fn) { return this.off(type, fn); }

                removeAllListeners(type) {
                    if (type === undefined) {
                        this._nodeListeners = Object.create(null);
                    } else {
                        delete this._nodeListeners[String(type)];
                    }
                    return this;
                }

                listenerCount(type) {
                    var list = this._nodeListeners[String(type)];
                    return list ? list.length : 0;
                }

                emit(type, arg) {
                    return this._emitNode(String(type), arg);
                }
            }

            class MessageChannel {
                constructor() {
                    var pair = native.portCreateChannel();
                    this.port1 = new MessagePort(pair[0]);
                    this.port2 = new MessagePort(pair[1]);
                }
            }

            class BroadcastChannel {
                constructor(name) {
                    this.name = String(name);
                    this._closed = false;
                    this._onmessage = null;
                    this._listeners = Object.create(null);
                    var self = this;
                    this._bcId = native.bcOpen(this.name, function(data) {
                        if (self._closed) return;
                        var ev = new MessageEvent("message", { data: data });
                        if (typeof self._onmessage === "function") self._onmessage.call(self, ev);
                        var list = self._listeners["message"];
                        if (list && list.length > 0) {
                            var snap = list.slice();
                            for (var i = 0; i < snap.length; i++) {
                                if (snap[i].once) self.removeEventListener("message", snap[i].fn);
                                snap[i].fn.call(self, ev);
                            }
                        }
                    });
                }

                get onmessage() { return this._onmessage; }
                set onmessage(fn) {
                    this._onmessage = typeof fn === "function" ? fn : null;
                    if (this._onmessage && !this._closed && this._bcId) {
                        native.bcSetRef(this._bcId, true);
                    }
                }

                postMessage(msg) {
                    if (this._closed || !this._bcId) {
                        var err = new Error("BroadcastChannel is closed");
                        err.code = "ERR_INVALID_STATE";
                        throw err;
                    }
                    native.bcPost(this._bcId, msg);
                }

                close() {
                    if (this._closed) return;
                    this._closed = true;
                    var id = this._bcId;
                    this._bcId = 0;
                    if (id) native.bcClose(id);
                }

                ref() {
                    if (!this._closed && this._bcId) native.bcSetRef(this._bcId, true);
                    return this;
                }

                unref() {
                    if (!this._closed && this._bcId) native.bcSetRef(this._bcId, false);
                    return this;
                }

                addEventListener(type, fn, opts) {
                    if (typeof fn !== "function") return;
                    var t = String(type);
                    var once = Boolean(opts && typeof opts === "object" && opts.once);
                    if (!this._listeners[t]) this._listeners[t] = [];
                    this._listeners[t].push({ fn: fn, once: once });
                    if (t === "message" && !this._closed && this._bcId) native.bcSetRef(this._bcId, true);
                }

                removeEventListener(type, fn) {
                    var t = String(type);
                    var list = this._listeners[t];
                    if (!list) return;
                    for (var i = list.length - 1; i >= 0; i--) {
                        if (list[i].fn === fn) { list.splice(i, 1); break; }
                    }
                }
            }

            [MessageEvent, ErrorEvent, MessagePort, MessageChannel, BroadcastChannel].forEach(function (cls) {
                Object.defineProperty(cls.prototype, Symbol.toStringTag, { value: cls.name, configurable: true });
            });

            var exports = {};
            exports.MessageEvent = MessageEvent;
            exports.ErrorEvent = ErrorEvent;
            exports.MessagePort = MessagePort;
            exports.MessageChannel = MessageChannel;
            exports.BroadcastChannel = BroadcastChannel;
            exports.__ch_attachMessagePort = function(portId) {
                return new MessagePort(portId);
            };
            exports.__ch_receiveMessageOnPort = function(port) {
                if (!port || typeof port.__ch_portId !== "number" || port.__ch_portId <= 0) {
                    return undefined;
                }
                return native.portReceiveSync(port.__ch_portId);
            };
            return exports;
        })
        """, moduleName: "<chamois:message-primitives>")
        let fIdx = vm.pushTempRoot(factory)
        let exports = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [b()])
        let eIdx = vm.pushTempRoot(exports)
        try vm.defineBuiltin(.object(vm.globalObject), name: primitiveExportsKey, value: vm.tempRoot(at: eIdx), attrs: .builtinMeta)
        return vm.tempRoot(at: eIdx)
    }

    private static func installWebWorkerGlobal(on vm: JSVM) throws {
        let existing = vm.getGlobal(webWorkerInstalledKey)
        if vm.isTruthy(existing) { return }
        try assignGlobals(workerGlobalNames, from: try webWorkerExports(on: vm), on: vm)
        try vm.defineBuiltin(.object(vm.globalObject), name: webWorkerInstalledKey, value: .bool(true), attrs: .builtinMeta)
    }

    /// Compiles and runs the `Worker` code once for each VM. The result is an object with one
    /// property for each name in `workerGlobalNames`.
    private static func webWorkerExports(on vm: JSVM) throws -> JSValue {
        let cached = vm.getGlobal(webWorkerExportsKey)
        if cached.isObject { return cached }

        let bridge = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
        let bMark = vm.pushTempRoot(bridge)
        defer { vm.popTempRoots(to: bMark) }
        let b = { vm.tempRoot(at: bMark) }

        func def(_ name: String, _ len: Int, _ key: String, _ fn: @escaping NativeFunction) throws {
            let f = try vm.registerNativeFunction(fn, name: name, length: len, snapshotKey: key)
            let fIdx = vm.pushTempRoot(f)
            try vm.setProperty(b(), atomId: vm.internAtom(name), value: vm.tempRoot(at: fIdx))
            vm.popTempRoots(to: fIdx)
        }

        try def("spawn", 3, "chamois.worker.webSpawn", webWorkerSpawnFn)
        try def("terminate", 2, "chamois.worker.terminate", workerTerminateFn)
        try def("setRef", 2, "chamois.worker.setRef", workerSetRefFn)

        let factory = try vm.evaluate("""
        (function installWebWorker(native) {
            class Worker {
                constructor(scriptURL, options) {
                    var o = options || {};
                    var spec = (scriptURL && typeof scriptURL === "object" && typeof scriptURL.href === "string")
                        ? scriptURL.href
                        : String(scriptURL);
                    this.onmessage = null;
                    this.onerror = null;
                    this.onmessageerror = null;
                    this._listeners = Object.create(null);
                    this._terminated = false;
                    this._exited = false;
                    this._port = null;
                    var self = this;

                    var info = native.spawn(spec, o, function(kind, a, b, c) {
                        if (kind === "error") {
                            var errObj = new Error(b || "Worker error");
                            errObj.name = a || "Error";
                            if (c) errObj.stack = c;
                            var ev = new ErrorEvent("error", { message: errObj.message, error: errObj });
                            if (typeof self.onerror === "function") {
                                self.onerror.call(self, ev);
                            }
                            self._dispatch("error", ev);
                        } else if (kind === "exit") {
                            self._exited = true;
                            if (self._port) self._port._closeAfterDrain();
                        }
                    });

                    this._workerId = info.workerId;
                    this.threadId = info.threadId;
                    this._forkedFromCheckpoint = Boolean(info.forkedFromCheckpoint);
                    this._port = globalThis.__ch_attachMessagePort(info.mainPortId);
                    this._port.onmessage = function(ev) {
                        if (self._terminated) return;
                        if (typeof self.onmessage === "function") {
                            self.onmessage.call(self, ev);
                        }
                        self._dispatch("message", ev);
                    };
                    this._port.onmessageerror = function(ev) {
                        if (typeof self.onmessageerror === "function") {
                            self.onmessageerror.call(self, ev);
                        }
                        self._dispatch("messageerror", ev);
                    };
                    // Main port does not keep parent alive separately; the Worker handle itself refs parentLoop.
                    this._port.unref();
                }

                _dispatch(type, ev) {
                    var list = this._listeners[type];
                    if (!list || list.length === 0) return;
                    var snap = list.slice();
                    for (var i = 0; i < snap.length; i++) {
                        if (snap[i].once) this.removeEventListener(type, snap[i].fn);
                        snap[i].fn.call(this, ev);
                    }
                }

                postMessage(message, transfer) {
                    if (this._terminated || this._exited || !this._port) return;
                    this._port.postMessage(message, transfer);
                }

                terminate() {
                    if (this._terminated) return;
                    this._terminated = true;
                    if (this._port) this._port.close();
                    if (this._workerId) {
                        native.terminate(this._workerId, null);
                    }
                }

                addEventListener(type, fn, opts) {
                    if (typeof fn !== "function") return;
                    var t = String(type);
                    var once = Boolean(opts && typeof opts === "object" && opts.once);
                    if (!this._listeners[t]) this._listeners[t] = [];
                    this._listeners[t].push({ fn: fn, once: once });
                }

                removeEventListener(type, fn) {
                    var t = String(type);
                    var list = this._listeners[t];
                    if (!list) return;
                    for (var i = list.length - 1; i >= 0; i--) {
                        if (list[i].fn === fn) { list.splice(i, 1); break; }
                    }
                }

                ref() {
                    if (this._workerId) native.setRef(this._workerId, true);
                    return this;
                }

                unref() {
                    if (this._workerId) native.setRef(this._workerId, false);
                    return this;
                }
            }
            Object.defineProperty(Worker.prototype, Symbol.toStringTag, { value: "Worker", configurable: true });

            var exports = {};
            exports.Worker = Worker;
            return exports;
        })
        """, moduleName: "<chamois:web-worker>")
        let fIdx = vm.pushTempRoot(factory)
        let exports = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [b()])
        let eIdx = vm.pushTempRoot(exports)
        try vm.defineBuiltin(.object(vm.globalObject), name: webWorkerExportsKey, value: vm.tempRoot(at: eIdx), attrs: .builtinMeta)
        return vm.tempRoot(at: eIdx)
    }

    // MARK: - Fork-Accelerated Template Provisioning

    private static func acquireTemplateCheckpoint(for options: JSWorkerOptions) throws -> VMCheckpoint {
        if let custom = options.templateCheckpoint {
            return custom
        }
        let cacheKey = options.templateCacheKey ?? "web:\(options.installWebGlobals):\(options.webGlobalsOptions.installTimers):\(options.webGlobalsOptions.enableFetch)"
        if let hit = globalState.withLock({ $0.templateCheckpoints[cacheKey] }) {
            return hit
        }

        // Build and warm the template VM once, then cache its immutable VMCheckpoint.
        let cfg = options.workerConfiguration ?? JSVMConfiguration()
        let templateVM = JSVM(configuration: cfg)
        let templateLoader = JSModuleLoader()
        templateLoader.attachDynamicImport(to: templateVM)
        if options.installWebGlobals {
            try templateVM.installWebGlobals(options: options.webGlobalsOptions)
        }
        try installMessagePrimitives(on: templateVM)
        if let configure = options.onConfigureTemplateVM {
            try configure(templateVM, templateLoader)
        }
        if let loop = templateVM.attachedEventLoop {
            try loop.drain(on: templateVM)
        }
        templateLoader.clearCache(on: templateVM)
        let cp = try templateVM.checkpoint()

        return globalState.withLock { s in
            if let existing = s.templateCheckpoints[cacheKey] {
                return existing
            }
            s.templateCheckpoints[cacheKey] = cp
            return cp
        }
    }

    private static func bootWorkerVM(
        spec: JSWorkerSpawnSpec,
        options: JSWorkerOptions
    ) throws -> (vm: JSVM, forked: Bool, bootNs: UInt64) {
        let t0 = ChamoisPlatform.monotonicNanoseconds()
        let hasCustomHeapLimits = (spec.maxOldGenMb != nil || spec.maxYoungGenMb != nil)
        let wantFork = (spec.allowForkOverride ?? options.useTemplateFork) && !hasCustomHeapLimits

        if wantFork {
            let cp = try acquireTemplateCheckpoint(for: options)
            let vm = try cp.fork(configuration: options.workerConfiguration)
            if spec.propagateGcStress { vm.heap.gcStress = true }
            let elapsed = ChamoisPlatform.monotonicNanoseconds() &- t0
            return (vm, true, elapsed)
        }

        let cfg = options.workerConfiguration ?? JSVMConfiguration()
        let nurseryBytes = spec.maxYoungGenMb.map { max(64 * 1024, $0 * 1024 * 1024) } ?? (2 * 1024 * 1024)
        let maxOldBytes = spec.maxOldGenMb.map { max(256 * 1024, $0 * 1024 * 1024) }
        let oldSemiBytes = maxOldBytes.map { min(8 * 1024 * 1024, max(256 * 1024, $0 / 2)) } ?? (4 * 1024 * 1024)
        let vm = JSVM(
            nurseryBytes: nurseryBytes,
            oldSemiSpaceBytes: oldSemiBytes,
            maxOldSemiSpaceBytes: maxOldBytes,
            configuration: cfg
        )
        if spec.propagateGcStress { vm.heap.gcStress = true }
        let loader = JSModuleLoader()
        loader.attachDynamicImport(to: vm)
        if options.installWebGlobals {
            try vm.installWebGlobals(options: options.webGlobalsOptions)
        }
        try installMessagePrimitives(on: vm)
        if let configure = options.onConfigureTemplateVM {
            try configure(vm, loader)
        }
        loader.clearCache(on: vm)
        let elapsed = ChamoisPlatform.monotonicNanoseconds() &- t0
        return (vm, false, elapsed)
    }

    // MARK: - Script Loading Helpers (data: URL, file://, path, inline eval)

    private static func resolveWorkerScript(
        spec: JSWorkerSpawnSpec,
        options: JSWorkerOptions
    ) throws -> (source: String, virtualPath: String, isModule: Bool, isDataURL: Bool) {
        if spec.isEval {
            guard options.allowEval else {
                throw VMError.jsException("Error: Worker eval scripts are disabled")
            }
            let base = options.baseDirectory ?? FileManager.default.currentDirectoryPath
            let vp = URL(fileURLWithPath: base).appendingPathComponent("[worker eval]").path
            let autoModule = spec.isModule || (spec.mode == .node && ModuleResolver.containsESModuleSyntax(spec.specifier))
            return (spec.specifier, vp, autoModule, false)
        }

        let raw = spec.specifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.lowercased().hasPrefix("data:") {
            guard options.allowEval else {
                throw VMError.jsException("Error: data: URL workers are disabled")
            }
            guard let comma = raw.firstIndex(of: ",") else {
                throw VMError.jsException("SyntaxError: Invalid data: URL for Worker")
            }
            let meta = String(raw[raw.index(raw.startIndex, offsetBy: 5)..<comma]).lowercased()
            let payload = String(raw[raw.index(after: comma)...])
            let decoded: String
            if meta.contains(";base64") {
                guard let data = Data(base64Encoded: payload) else {
                    throw VMError.jsException("SyntaxError: Invalid base64 payload in data: URL")
                }
                decoded = String(decoding: data, as: UTF8.self)
            } else {
                decoded = payload.removingPercentEncoding ?? payload
            }
            let base = options.baseDirectory ?? FileManager.default.currentDirectoryPath
            let vp = URL(fileURLWithPath: base).appendingPathComponent("[worker data].mjs").path
            return (decoded, vp, spec.isModule, true)
        }

        guard options.allowFileAccess else {
            throw VMError.jsException("Error: Worker filesystem access is disabled in sandboxed mode")
        }

        let resolvedPath: String
        if raw.lowercased().hasPrefix("file://"), let u = URL(string: raw) {
            resolvedPath = u.path
        } else if raw.hasPrefix("/") || raw.hasPrefix("\\") || (raw.count >= 2 && raw[raw.index(after: raw.startIndex)] == ":") {
            resolvedPath = raw
        } else {
            let base = options.baseDirectory ?? FileManager.default.currentDirectoryPath
            resolvedPath = URL(fileURLWithPath: base).appendingPathComponent(raw).standardizedFileURL.path
        }

        let content: String
        do {
            content = try String(contentsOfFile: resolvedPath, encoding: .utf8)
        } catch {
            throw VMError.jsException("Error: Cannot load worker script '\(resolvedPath)': \(error.localizedDescription)")
        }

        let ext = URL(fileURLWithPath: resolvedPath).pathExtension.lowercased()
        let autoModule = spec.isModule || ext == "mjs" || ext == "mts" || ModuleResolver.containsESModuleSyntax(content)
        return (content, resolvedPath, autoModule, false)
    }

    // MARK: - Core Worker Spawner (shared by Web Worker & node:worker_threads)

    public struct SpawnResult: Sendable {
        public let workerId: Int64
        public let threadId: Int
        public let mainPortId: Int64
        public let forkedFromCheckpoint: Bool
    }

    public static func spawnWorker(
        parentVM: JSVM,
        spec: JSWorkerSpawnSpec,
        options: JSWorkerOptions,
        onLifecycle: JSValue
    ) throws -> SpawnResult {
        let parentLoop = parentVM.ensureEventLoop()
        let (mainPortId, workerPortId) = JSMessagePortRegistry.shared.createChannel()
        let envDataSnap = globalState.withLock { $0.envData }

        // Pre-resolve script source synchronously if it's a data:/eval/missing file error or do it in worker?
        // Resolving file/data URL in the worker matches Node & Web spec (emits 'error' event asynchronously on missing file),
        // except explicit security denials for sandboxed eval/file are cleanly surfaced via 'error'.
        let onLifecyclePin = parentVM.pinRoot(onLifecycle)
        parentLoop.beginAsyncOp()

        let handle = globalState.withLock { s -> WorkerHandle in
            let wid = s.nextWorkerId
            s.nextWorkerId += 1
            let tid = s.nextThreadId
            s.nextThreadId += 1
            let h = WorkerHandle(id: wid, threadId: tid)
            s.workers[wid] = h
            return h
        }
        handle.state.withLock { s in
            s.parentLoop = parentLoop
            s.onLifecyclePin = onLifecyclePin
            s.mainPortId = mainPortId
            s.workerPortId = workerPortId
        }

        // Pre-warm or check fork availability: boot happens on the worker thread so spawning never blocks parent!
        let willUseFork = (spec.allowForkOverride ?? options.useTemplateFork) && spec.maxOldGenMb == nil && spec.maxYoungGenMb == nil

        let thread = Thread {
            Self.runWorkerThread(
                handle: handle,
                spec: spec,
                options: options,
                workerPortId: workerPortId,
                envDataSnap: envDataSnap
            )
        }
        thread.name = spec.name.isEmpty ? "chamois.worker.\(handle.threadId)" : "chamois.worker.\(spec.name)"
        #if canImport(Darwin)
        // Give worker threads a generous stack (8 MiB) on Darwin (default secondary pthread stack is 512 KiB).
        thread.stackSize = 8 * 1024 * 1024
        #endif
        thread.start()

        return SpawnResult(
            workerId: handle.id,
            threadId: handle.threadId,
            mainPortId: mainPortId,
            forkedFromCheckpoint: willUseFork
        )
    }

    public static func terminateWorker(id: Int64, onComplete: (@Sendable (Int32) -> Void)? = nil) {
        guard let handle = globalState.withLock({ $0.workers[id] }) else {
            onComplete?(0)
            return
        }
        var vmToInterrupt: JSVM? = nil
        var loopToWake: JSEventLoop? = nil
        var alreadyExitedCode: Int32? = nil

        handle.state.withLock { s in
            if s.exited {
                alreadyExitedCode = s.exitCode
                return
            }
            s.terminated = true
            if let onComplete { s.terminateWaiters.append(onComplete) }
            vmToInterrupt = s.workerVM
            loopToWake = s.workerLoop
        }

        if let code = alreadyExitedCode {
            onComplete?(code)
            return
        }

        if let vmToInterrupt {
            vmToInterrupt.requestDebuggerPauseAsync()
        }
        if let loopToWake {
            loopToWake.post { _ in }
        }
    }

    public static func setWorkerRef(id: Int64, refed: Bool) {
        guard let handle = globalState.withLock({ $0.workers[id] }) else { return }
        handle.state.withLock { s in
            guard !s.exited, let parentLoop = s.parentLoop else { return }
            if refed && !s.refed {
                s.refed = true
                parentLoop.beginAsyncOp()
            } else if !refed && s.refed {
                s.refed = false
                parentLoop.endAsyncOp()
            }
        }
    }

    private static func postParentLifecycle(
        handle: WorkerHandle,
        kind: String,
        arg1: String? = nil,
        arg2: String? = nil,
        arg3: String? = nil,
        exitCode: Int32? = nil,
        finalize: Bool = false
    ) {
        var waitersToNotify: [(@Sendable (Int32) -> Void)] = []
        let finalCode: Int32 = exitCode ?? 0

        handle.state.withLock { s in
            guard let parentLoop = s.parentLoop else { return }
            let pin = s.onLifecyclePin
            let wasRefed = s.refed
            let mainPortId = s.mainPortId
            if finalize {
                s.exited = true
                s.exitCode = finalCode
                s.onLifecyclePin = nil
                s.refed = false
                waitersToNotify = s.terminateWaiters
                s.terminateWaiters.removeAll(keepingCapacity: false)
            }
            parentLoop.post { vm in
                defer {
                    if finalize {
                        if let pin { vm.unpinRoot(pin) }
                        if wasRefed { parentLoop.endAsyncOp() }
                    }
                }
                if finalize && mainPortId > 0 {
                    JSMessagePortRegistry.shared.drainNow(portId: mainPortId, on: vm)
                }
                guard let pin else { return }
                let cb = vm.getRoot(pin)
                let mark = vm.pushTempRoot(cb)
                defer { vm.popTempRoots(to: mark) }
                let kVal = try vm.allocString(kind)
                let kIdx = vm.pushTempRoot(kVal)
                var strArgIndices: [Int] = []
                if exitCode == nil {
                    if let arg1 {
                        let a1 = try vm.allocString(arg1)
                        strArgIndices.append(vm.pushTempRoot(a1))
                    }
                    if let arg2 {
                        let a2 = try vm.allocString(arg2)
                        strArgIndices.append(vm.pushTempRoot(a2))
                    }
                    if let arg3 {
                        let a3 = try vm.allocString(arg3)
                        strArgIndices.append(vm.pushTempRoot(a3))
                    }
                }
                var callArgs: [JSValue] = [vm.tempRoot(at: kIdx)]
                if let exitCode {
                    callArgs.append(.number(Double(exitCode)))
                } else {
                    for idx in strArgIndices {
                        callArgs.append(vm.tempRoot(at: idx))
                    }
                }
                _ = try vm.call(vm.tempRoot(at: mark), thisVal: .undefined, args: callArgs)
            }
        }

        if finalize {
            globalState.withLock { _ = $0.workers.removeValue(forKey: handle.id) }
            for w in waitersToNotify { w(finalCode) }
        }
    }

    private static func runWorkerThread(
        handle: WorkerHandle,
        spec: JSWorkerSpawnSpec,
        options: JSWorkerOptions,
        workerPortId: Int64,
        envDataSnap: [String: JSStructuredWireValue]
    ) {
        var exitCode: Int32 = 0
        var workerVM: JSVM? = nil
        var workerLoop: JSEventLoop? = nil

        defer {
            if let vm = workerVM {
                globalState.withLock {
                    _ = $0.vmActiveWorkerHandle.removeValue(forKey: vm.vmId)
                    _ = $0.vmOptionsByVmId.removeValue(forKey: vm.vmId)
                }
                if let loop = workerLoop {
                    JSMessagePortRegistry.shared.closeAllOwned(by: loop, on: vm)
                    JSBroadcastChannelRegistry.shared.closeAllOwned(by: loop, on: vm)
                    loop.clearAll(on: vm, markStopped: true)
                }
            } else {
                JSMessagePortRegistry.shared.close(portId: workerPortId, ownerVM: nil)
            }
            handle.state.withLock { s in
                s.workerVM = nil
                s.workerLoop = nil
            }
            postParentLifecycle(handle: handle, kind: "exit", exitCode: exitCode, finalize: true)
        }

        do {
            // Check if terminated before we even started.
            if handle.state.withLock({ $0.terminated }) {
                exitCode = 1
                return
            }

            let (vm, forked, bootNs) = try bootWorkerVM(spec: spec, options: options)
            let loop = vm.ensureEventLoop()
            workerVM = vm
            workerLoop = loop

            // Install zero-overhead cross-thread termination hook (debugFlags remains 0 until terminate() is called).
            vm.onDebugEvent = { activeVM, _, _, _ in
                if handle.state.withLock({ $0.terminated }) {
                    activeVM.setFuelBudget(1)
                    return false
                }
                return true
            }

            handle.state.withLock { s in
                s.workerVM = vm
                s.workerLoop = loop
            }
            globalState.withLock { s in
                s.vmActiveWorkerHandle[vm.vmId] = handle
                s.vmOptionsByVmId[vm.vmId] = options
            }

            // If terminated right during boot, interrupt immediately.
            if handle.state.withLock({ $0.terminated }) {
                exitCode = 1
                return
            }

            let loader = JSModuleLoader()
            loader.attachDynamicImport(to: vm)
            loader.setAsActiveLoader(on: vm)

            let ctx = JSWorkerRuntimeContext(
                threadId: handle.threadId,
                workerName: spec.name,
                isNodeWorker: spec.mode == .node,
                workerPortId: workerPortId,
                workerData: spec.workerData,
                argv: spec.argv,
                env: spec.env,
                envDataSnapshot: envDataSnap,
                forkedFromCheckpoint: forked,
                bootDurationNs: bootNs
            )

            if let attach = options.onAttachWorkerLoader {
                try attach(vm, loader, ctx)
            }

            // Install nested Web Worker constructor inside workers too.
            try installWebWorkerGlobal(on: vm)

            if spec.mode == .web {
                try installWebWorkerSelfScope(on: vm, workerPortId: workerPortId, name: spec.name)
            }

            let resolved = try resolveWorkerScript(spec: spec, options: options)

            // Update worker baseDirectory for nested relative workers/importScripts.
            if !resolved.isDataURL && !spec.isEval {
                var childOpts = options
                childOpts.baseDirectory = URL(fileURLWithPath: resolved.virtualPath).deletingLastPathComponent().path
                setWorkerOptions(childOpts, for: vm)
            }

            // Emit 'online' to parent before running user script (matches Node.js worker_threads).
            postParentLifecycle(handle: handle, kind: "online")

            let language = SourceLanguage.infer(fromPath: resolved.virtualPath)
            try vm.runHostTask {
                if resolved.isModule {
                    let evalRes = try vm.evaluateModule(
                        resolved.source,
                        virtualPath: resolved.virtualPath,
                        language: language,
                        loader: loader,
                        format: .esm
                    )
                    try observeWorkerPromiseIfAny(evalRes, on: vm, handle: handle)
                } else if spec.mode == .node {
                    _ = try vm.evaluateModule(
                        resolved.source,
                        virtualPath: resolved.virtualPath,
                        language: language,
                        loader: loader,
                        format: .commonJS
                    )
                } else {
                    _ = try vm.evaluate(resolved.source, moduleName: resolved.virtualPath, language: language)
                }
            }

            try loop.drain(on: vm, shouldStop: {
                handle.state.withLock { $0.terminated || $0.selfClosed }
            })

            if handle.state.withLock({ $0.terminated }) {
                exitCode = 1
            } else {
                exitCode = 0
            }
            loader.clearCache(on: vm)
        } catch {
            if handle.state.withLock({ $0.terminated }) {
                exitCode = 1
                return
            }
            if handle.state.withLock({ $0.selfClosed }) {
                exitCode = 0
                return
            }
            exitCode = 1
            let (errName, errMsg, errStack) = extractErrorInfo(error, vm: workerVM)
            postParentLifecycle(handle: handle, kind: "error", arg1: errName, arg2: errMsg, arg3: errStack)
        }
    }

    private static func observeWorkerPromiseIfAny(_ val: JSValue, on vm: JSVM, handle: WorkerHandle) throws {
        guard val.isObject else { return }
        let mark = vm.pushTempRoot(val)
        defer { vm.popTempRoots(to: mark) }
        let thenFn = (try? vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("then"))) ?? .undefined
        guard vm.isCallable(thenFn) else { return }
        let thenIdx = vm.pushTempRoot(thenFn)
        let onReject = try vm.registerNativeFunction({ vm, _, args in
            let reason = args.first ?? .undefined
            let msg = vm.toDisplayString(reason)
            throw VMError.jsException(msg)
        }, name: "", length: 1)
        let rejIdx = vm.pushTempRoot(onReject)
        _ = try vm.call(vm.tempRoot(at: thenIdx), thisVal: vm.tempRoot(at: mark), args: [.undefined, vm.tempRoot(at: rejIdx)])
    }

    private static func extractErrorInfo(_ error: Error, vm: JSVM?) -> (String, String, String) {
        if case VMError.jsException(let msg) = error {
            if let colon = msg.firstIndex(of: ":") {
                let prefix = String(msg[..<colon]).trimmingCharacters(in: .whitespaces)
                if prefix.hasSuffix("Error") {
                    let body = String(msg[msg.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    return (prefix, body, msg)
                }
            }
            return ("Error", msg, msg)
        }
        if let error = error as? UncaughtScriptError {
            return (error.name, error.message, error.stack)
        }
        let desc = String(describing: error)
        return ("Error", desc, desc)
    }

    private static func installWebWorkerSelfScope(on vm: JSVM, workerPortId: Int64, name: String) throws {
        let closeFn = try vm.registerNativeFunction(workerSelfCloseFn, name: "close", length: 0, snapshotKey: "chamois.worker.selfClose")
        let closeIdx = vm.pushTempRoot(closeFn)
        let importFn = try vm.registerNativeFunction(workerImportScriptsFn, name: "importScripts", length: 0, snapshotKey: "chamois.worker.importScripts")
        let impIdx = vm.pushTempRoot(importFn)
        let nameVal = try vm.allocString(name)
        let nameIdx = vm.pushTempRoot(nameVal)
        defer { vm.popTempRoots(to: closeIdx) }

        let setup = try vm.evaluate("""
        (function setupWebWorkerSelf(portId, workerName, nativeClose, nativeImportScripts) {
            var port = globalThis.__ch_attachMessagePort(portId);
            var onMsg = null;
            var onMsgErr = null;
            var listeners = Object.create(null);

            port.addEventListener("message", function(ev) {
                if (typeof onMsg === "function") onMsg.call(globalThis, ev);
                var list = listeners["message"];
                if (list && list.length > 0) {
                    var snap = list.slice();
                    for (var i = 0; i < snap.length; i++) {
                        if (snap[i].once) globalThis.removeEventListener("message", snap[i].fn);
                        snap[i].fn.call(globalThis, ev);
                    }
                }
            });
            port.addEventListener("messageerror", function(ev) {
                if (typeof onMsgErr === "function") onMsgErr.call(globalThis, ev);
            });

            globalThis.self = globalThis;
            globalThis.name = workerName;
            globalThis.postMessage = function(msg, transfer) {
                port.postMessage(msg, transfer);
            };
            globalThis.close = function() {
                port.close();
                nativeClose();
            };
            globalThis.importScripts = function() {
                for (var i = 0; i < arguments.length; i++) {
                    nativeImportScripts(String(arguments[i]));
                }
            };
            Object.defineProperty(globalThis, "onmessage", {
                get: function() { return onMsg; },
                set: function(fn) {
                    onMsg = typeof fn === "function" ? fn : null;
                    if (onMsg) { port.start(); port.ref(); }
                },
                configurable: true,
                enumerable: true
            });
            Object.defineProperty(globalThis, "onmessageerror", {
                get: function() { return onMsgErr; },
                set: function(fn) { onMsgErr = typeof fn === "function" ? fn : null; },
                configurable: true,
                enumerable: true
            });
            globalThis.addEventListener = function(type, fn, opts) {
                if (typeof fn !== "function") return;
                var t = String(type);
                var once = Boolean(opts && typeof opts === "object" && opts.once);
                if (!listeners[t]) listeners[t] = [];
                listeners[t].push({ fn: fn, once: once });
                if (t === "message") { port.start(); port.ref(); }
            };
            globalThis.removeEventListener = function(type, fn) {
                var t = String(type);
                var list = listeners[t];
                if (!list) return;
                for (var i = list.length - 1; i >= 0; i--) {
                    if (list[i].fn === fn) { list.splice(i, 1); break; }
                }
            };
        })
        """, moduleName: "<chamois:worker-self>")
        let sIdx = vm.pushTempRoot(setup)
        _ = try vm.call(
            vm.tempRoot(at: sIdx),
            thisVal: .undefined,
            args: [.number(Double(workerPortId)), vm.tempRoot(at: nameIdx), vm.tempRoot(at: closeIdx), vm.tempRoot(at: impIdx)]
        )
    }

    // MARK: - Stateless Native Functions (snapshot-safe)

    private nonisolated(unsafe) static let portCreateChannelFn: NativeFunction = { vm, _, _ in
        let (id1, id2) = JSMessagePortRegistry.shared.createChannel()
        let arr = try vm.allocSVArray(capacity: 2)
        let mark = vm.pushTempRoot(arr)
        defer { vm.popTempRoots(to: mark) }
        try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: .number(Double(id1)))
        try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: .number(Double(id2)))
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let portAttachFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let startNow = args.count >= 3 ? vm.isTruthy(args[2]) : false
        JSMessagePortRegistry.shared.attach(
            portId: Int64(idNum),
            on: vm,
            onDeliver: args[1],
            startImmediately: startNow,
            refEventLoop: startNow
        )
        return .undefined
    }

    private nonisolated(unsafe) static let portStartFn: NativeFunction = { vm, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        let refLoop = args.count >= 2 ? vm.isTruthy(args[1]) : true
        JSMessagePortRegistry.shared.start(portId: Int64(idNum), refEventLoop: refLoop)
        return .undefined
    }

    private nonisolated(unsafe) static let portPostFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let transferVal: JSValue? = args.count >= 3 ? args[2] : nil
        let wire = try JSStructuredWireValue.serialize(args[1], from: vm, transferList: transferVal)
        JSMessagePortRegistry.shared.postMessage(fromPortId: Int64(idNum), wire: wire)
        return .undefined
    }

    private nonisolated(unsafe) static let portReceiveSyncFn: NativeFunction = { vm, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        guard let wire = JSMessagePortRegistry.shared.receiveSync(portId: Int64(idNum)) else {
            return .undefined
        }
        let val = try wire.deserialize(into: vm)
        let vMark = vm.pushTempRoot(val)
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 2))
        let oIdx = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: vMark) }
        try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("message"), value: vm.tempRoot(at: vMark))
        return vm.tempRoot(at: oIdx)
    }

    private nonisolated(unsafe) static let portCloseFn: NativeFunction = { vm, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        JSMessagePortRegistry.shared.close(portId: Int64(idNum), ownerVM: vm)
        return .undefined
    }

    private nonisolated(unsafe) static let portCloseAfterDrainFn: NativeFunction = { vm, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        JSMessagePortRegistry.shared.closeAfterDrain(portId: Int64(idNum), ownerVM: vm)
        return .undefined
    }

    private nonisolated(unsafe) static let portSetRefFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        JSMessagePortRegistry.shared.setRef(portId: Int64(idNum), refed: vm.isTruthy(args[1]))
        return .undefined
    }

    private nonisolated(unsafe) static let bcOpenFn: NativeFunction = { vm, _, args in
        guard args.count >= 2 else { return .number(0) }
        let name = try vm.toJSString(args[0])
        let id = JSBroadcastChannelRegistry.shared.open(name: name, on: vm, onMessage: args[1])
        return .number(Double(id))
    }

    private nonisolated(unsafe) static let bcPostFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        let wire = try JSStructuredWireValue.serialize(args[1], from: vm, transferList: nil)
        JSBroadcastChannelRegistry.shared.post(fromId: Int64(idNum), wire: wire)
        return .undefined
    }

    private nonisolated(unsafe) static let bcCloseFn: NativeFunction = { vm, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        JSBroadcastChannelRegistry.shared.close(id: Int64(idNum), on: vm)
        return .undefined
    }

    private nonisolated(unsafe) static let bcSetRefFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        JSBroadcastChannelRegistry.shared.setRef(id: Int64(idNum), refed: vm.isTruthy(args[1]))
        return .undefined
    }

    private nonisolated(unsafe) static let webWorkerSpawnFn: NativeFunction = { vm, _, args in
        guard args.count >= 3 else {
            throw VMError.jsException("TypeError: Worker requires a script URL")
        }
        let specMark = vm.pushTempRoot(args[0])
        let optIdx = vm.pushTempRoot(args[1])
        let cbIdx = vm.pushTempRoot(args[2])
        defer { vm.popTempRoots(to: specMark) }

        let specifier = try vm.toJSString(vm.tempRoot(at: specMark))
        var isModule = false
        var isEval = false
        var name = ""
        var allowForkOverride: Bool? = nil
        let optVal = vm.tempRoot(at: optIdx)
        if optVal.isObject {
            let typeVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("type"))
            if typeVal.isString, vm.readString(typeVal) == "module" { isModule = true }
            let evalVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("eval"))
            if vm.isTruthy(evalVal) { isEval = true }
            let nameVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("name"))
            if !nameVal.isUndefined && !nameVal.isNull { name = try vm.toJSString(nameVal) }
            let forkVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("fork"))
            if !forkVal.isUndefined { allowForkOverride = vm.isTruthy(forkVal) }
        }

        let opts = workerOptions(for: vm)
        let spawnSpec = JSWorkerSpawnSpec(
            mode: .web,
            specifier: specifier,
            isEval: isEval,
            isModule: isModule,
            name: name,
            allowForkOverride: allowForkOverride,
            propagateGcStress: vm.heap.gcStress
        )
        let res = try spawnWorker(parentVM: vm, spec: spawnSpec, options: opts, onLifecycle: vm.tempRoot(at: cbIdx))

        let outObj = JSValue.object(try vm.allocObjectCell(inlineCap: 6))
        let oIdx = vm.pushTempRoot(outObj)
        try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("workerId"), value: .number(Double(res.workerId)))
        try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("threadId"), value: .number(Double(res.threadId)))
        try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("mainPortId"), value: .number(Double(res.mainPortId)))
        try vm.setProperty(vm.tempRoot(at: oIdx), atomId: vm.internAtom("forkedFromCheckpoint"), value: .bool(res.forkedFromCheckpoint))
        return vm.tempRoot(at: oIdx)
    }

    private nonisolated(unsafe) static let workerTerminateFn: NativeFunction = { vm, _, args in
        guard let idNum = args.first?.asNumber, idNum.isFinite else { return .undefined }
        let wid = Int64(idNum)
        let cbVal = args.count >= 2 ? args[1] : .undefined
        if vm.isCallable(cbVal) {
            let loop = vm.ensureEventLoop()
            loop.beginAsyncOp()
            let cbPin = vm.pinRoot(cbVal)
            terminateWorker(id: wid) { exitCode in
                loop.post { vm in
                    defer {
                        vm.unpinRoot(cbPin)
                        loop.endAsyncOp()
                    }
                    let fn = vm.getRoot(cbPin)
                    let mark = vm.pushTempRoot(fn)
                    defer { vm.popTempRoots(to: mark) }
                    _ = try vm.call(vm.tempRoot(at: mark), thisVal: .undefined, args: [.number(Double(exitCode))])
                }
            }
        } else {
            terminateWorker(id: wid)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let workerSetRefFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, let idNum = args[0].asNumber, idNum.isFinite else { return .undefined }
        setWorkerRef(id: Int64(idNum), refed: vm.isTruthy(args[1]))
        return .undefined
    }

    private nonisolated(unsafe) static let workerSelfCloseFn: NativeFunction = { vm, _, _ in
        if let handle = globalState.withLock({ $0.vmActiveWorkerHandle[vm.vmId] }) {
            handle.state.withLock { $0.selfClosed = true }
            if let loop = vm.attachedEventLoop {
                loop.post { _ in }
            }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let workerImportScriptsFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return .undefined }
        let urlStr = try vm.toJSString(first)
        let opts = workerOptions(for: vm)
        let spec = JSWorkerSpawnSpec(mode: .web, specifier: urlStr, isEval: false, isModule: false)
        let resolved = try resolveWorkerScript(spec: spec, options: opts)
        let lang = SourceLanguage.infer(fromPath: resolved.virtualPath)
        _ = try vm.evaluate(resolved.source, moduleName: resolved.virtualPath, language: lang)
        return .undefined
    }
}

public extension JSVM {
    /// Installs Web `Worker`, `MessageChannel`, `MessagePort`, `BroadcastChannel`, `MessageEvent`,
    /// and `ErrorEvent` globals on this VM with fork-accelerated worker startup enabled by default.
    func installWebWorkers(options: JSWorkerOptions = .default) throws {
        try JSWorkers.install(on: self, options: options)
    }
}
