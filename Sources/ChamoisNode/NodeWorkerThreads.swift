import CChamoisABI
import Chamois
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// Implements `node:worker_threads` (`Worker`, `isMainThread`, `threadId`, `workerData`,
/// `parentPort`, `MessageChannel`, `MessagePort`, `BroadcastChannel`, `receiveMessageOnPort`,
/// `markAsUntransferable`, `getEnvironmentData`, `setEnvironmentData`, `SHARE_ENV`, `resourceLimits`)
/// backed by `JSWorkers` and `VMCheckpoint.fork()` template acceleration.
/// Gated by `NodeBuiltinsOptions.enableWorkers` (disabled in `.sandboxed`) and 100% snapshot-safe.
enum NodeWorkerThreads {
    private static let cacheKey = "__ch_node_worker_threads_mod"
    private static let ctxThreadIdKey = "__ch_wt_threadId"
    private static let ctxParentPortIdKey = "__ch_wt_parentPortId"
    private static let ctxWorkerDataKey = "__ch_wt_workerData"
    private static let ctxForkedKey = "__ch_wt_forked"
    private static let ctxBootNsKey = "__ch_wt_bootNs"

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        for (k, v) in JSWorkers.snapshotFunctions() {
            map[k] = v
        }
        map["chamois.node.wt.spawn"] = nodeWorkerSpawnFn
        map["chamois.node.wt.getEnvData"] = getEnvDataFn
        map["chamois.node.wt.setEnvData"] = setEnvDataFn
    }

    /// Configures fork-accelerated `JSWorkerOptions` for a VM that has `ChamoisNode` installed,
    /// preserving any custom `templateCheckpoint` or `baseDirectory` already set by the host.
    static func configureWorkerOptions(for vm: JSVM, nodeOptions: NodeBuiltinsOptions) {
        let existing = JSWorkers.workerOptions(for: vm)
        var opts = existing
        let cacheSig = "node:\(nodeOptions.enableFS):\(nodeOptions.enableOS):\(nodeOptions.enableProcess):\(nodeOptions.enableChildProcess):\(nodeOptions.enableNet):\(nodeOptions.enableWorkers):\(nodeOptions.installGlobals):\(nodeOptions.allowBareSpecifiers):\(existing.installWebGlobals):\(existing.webGlobalsOptions.enableFetch)"
        if opts.templateCacheKey == nil {
            opts.templateCacheKey = cacheSig
        }
        opts.allowFileAccess = nodeOptions.enableFS
        let capturedNodeOpts = nodeOptions
        let prevConfigure = existing.onConfigureTemplateVM
        let prevAttach = existing.onAttachWorkerLoader

        opts.onConfigureTemplateVM = { templateVM, templateLoader in
            if let prevConfigure {
                try prevConfigure(templateVM, templateLoader)
            }
            var tplOpts = capturedNodeOpts
            tplOpts.allowProcessExit = false
            try NodeBuiltins.install(on: templateVM, loader: templateLoader, options: tplOpts)
        }

        opts.onAttachWorkerLoader = { workerVM, workerLoader, ctx in
            if let prevAttach {
                try prevAttach(workerVM, workerLoader, ctx)
            }
            var workerNodeOpts = capturedNodeOpts
            workerNodeOpts.allowProcessExit = false
            if let argv = ctx.argv { workerNodeOpts.argv = argv }
            if let env = ctx.env { workerNodeOpts.env = env }
            NodeBuiltins.registerModules(on: workerLoader, options: workerNodeOpts)
            // Refresh process.argv / process.env overrides when provided per worker.
            if capturedNodeOpts.enableProcess && (ctx.argv != nil || ctx.env != nil) {
                try updateWorkerProcessOverrides(on: workerVM, argv: ctx.argv, env: ctx.env)
            }
            try installWorkerContext(on: workerVM, ctx: ctx)
            // The parent gets the event `error` for errors that no code of the worker handles.
            if ctx.isNodeWorker { workerVM.uncaughtErrorHandler = NodeUncaughtErrorHandler() }
            // Ensure nested workers spawned by this worker also inherit ChamoisNode options.
            configureWorkerOptions(for: workerVM, nodeOptions: workerNodeOpts)
        }

        JSWorkers.setWorkerOptions(opts, for: vm)
    }

    private static func updateWorkerProcessOverrides(on vm: JSVM, argv: [String]?, env: [String: String]?) throws {
        let proc = vm.getGlobal("process")
        guard proc.isObject else { return }
        let pMark = vm.pushTempRoot(proc)
        defer { vm.popTempRoots(to: pMark) }
        if let argv {
            let arr = try vm.allocSVArray(capacity: argv.count)
            let aIdx = vm.pushTempRoot(arr)
            for item in argv {
                let s = try vm.allocString(item)
                let sIdx = vm.pushTempRoot(s)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: vm.tempRoot(at: sIdx))
                vm.popTempRoots(to: sIdx)
            }
            try NodeHelper.setProp(on: vm.tempRoot(at: pMark), name: "argv", value: vm.tempRoot(at: aIdx), vm: vm)
            vm.popTempRoots(to: aIdx)
        }
        if let env {
            let envObj = JSValue.object(try vm.allocObjectCell(inlineCap: UInt16(max(4, min(env.count, 32)))))
            let eIdx = vm.pushTempRoot(envObj)
            for (k, v) in env {
                try NodeHelper.setStringProp(on: vm.tempRoot(at: eIdx), name: k, value: v, vm: vm)
            }
            try NodeHelper.setProp(on: vm.tempRoot(at: pMark), name: "env", value: vm.tempRoot(at: eIdx), vm: vm)
            vm.popTempRoots(to: eIdx)
        }
    }

    private static func installWorkerContext(on vm: JSVM, ctx: JSWorkerRuntimeContext) throws {
        try vm.defineBuiltin(.object(vm.globalObject), name: ctxThreadIdKey, value: .number(Double(ctx.threadId)), attrs: .builtinMeta)
        try vm.defineBuiltin(.object(vm.globalObject), name: ctxParentPortIdKey, value: .number(Double(ctx.workerPortId)), attrs: .builtinMeta)
        try vm.defineBuiltin(.object(vm.globalObject), name: ctxForkedKey, value: .bool(ctx.forkedFromCheckpoint), attrs: .builtinMeta)
        try vm.defineBuiltin(.object(vm.globalObject), name: ctxBootNsKey, value: .number(Double(ctx.bootDurationNs)), attrs: .builtinMeta)
        let wdVal: JSValue
        if let wire = ctx.workerData {
            wdVal = try wire.deserialize(into: vm)
        } else {
            wdVal = .null
        }
        let wdMark = vm.pushTempRoot(wdVal)
        defer { vm.popTempRoots(to: wdMark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: ctxWorkerDataKey, value: vm.tempRoot(at: wdMark), attrs: .builtinMeta)
    }

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject { return existing }

        try JSWorkers.installMessagePrimitives(on: vm)
        let eeCtor = try NodeEvents.ensureEventEmitter(on: vm)
        let eeMark = vm.pushTempRoot(eeCtor)
        defer { vm.popTempRoots(to: eeMark) }

        let bridge = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
        let bIdx = vm.pushTempRoot(bridge)
        let b = { vm.tempRoot(at: bIdx) }
        try NodeHelper.defineMethod(on: b(), name: "spawn", length: 3, snapshotKey: "chamois.node.wt.spawn", vm: vm, nodeWorkerSpawnFn)
        try NodeHelper.defineMethod(on: b(), name: "terminate", length: 2, snapshotKey: "chamois.worker.terminate", vm: vm, JSWorkers.snapshotFunctions()["chamois.worker.terminate"]!)
        try NodeHelper.defineMethod(on: b(), name: "setRef", length: 2, snapshotKey: "chamois.worker.setRef", vm: vm, JSWorkers.snapshotFunctions()["chamois.worker.setRef"]!)
        try NodeHelper.defineMethod(on: b(), name: "getEnvData", length: 1, snapshotKey: "chamois.node.wt.getEnvData", vm: vm, getEnvDataFn)
        try NodeHelper.defineMethod(on: b(), name: "setEnvData", length: 2, snapshotKey: "chamois.node.wt.setEnvData", vm: vm, setEnvDataFn)

        let shareEnvSym = try NodeHelper.symbolFor("nodejs.worker_threads.SHARE_ENV", vm: vm)
        let symIdx = vm.pushTempRoot(shareEnvSym)

        let factory = try vm.evaluate("""
        (function buildWorkerThreads(EventEmitter, native, SHARE_ENV) {
            var threadId = typeof globalThis.__ch_wt_threadId === "number" ? globalThis.__ch_wt_threadId : 0;
            var isMainThread = (threadId === 0);
            var workerData = isMainThread ? null : (globalThis.__ch_wt_workerData !== undefined ? globalThis.__ch_wt_workerData : null);
            var parentPort = null;
            if (!isMainThread && typeof globalThis.__ch_wt_parentPortId === "number" && globalThis.__ch_wt_parentPortId > 0) {
                parentPort = globalThis.__ch_attachMessagePort(globalThis.__ch_wt_parentPortId);
            }

            class Worker extends EventEmitter {
                constructor(filename, options) {
                    super();
                    var o = options || {};
                    var spec = (filename && typeof filename === "object" && typeof filename.href === "string")
                        ? filename.href
                        : String(filename);
                    this._terminated = false;
                    this._exited = false;
                    this._exitCode = null;
                    this._port = null;
                    this.resourceLimits = o.resourceLimits ? Object.assign({}, o.resourceLimits) : {};
                    var self = this;

                    var info = native.spawn(spec, o, function(kind, a, b, c) {
                        if (kind === "online") {
                            self.emit("online");
                        } else if (kind === "error") {
                            var errObj = new Error(b || "Worker error");
                            errObj.name = a || "Error";
                            if (c) errObj.stack = c;
                            self.emit("error", errObj);
                        } else if (kind === "exit") {
                            self._exited = true;
                            self._exitCode = typeof a === "number" ? a : 0;
                            if (self._port) self._port._closeAfterDrain();
                            self.emit("exit", self._exitCode);
                        }
                    });

                    this._workerId = info.workerId;
                    this.threadId = info.threadId;
                    this._forkedFromCheckpoint = Boolean(info.forkedFromCheckpoint);
                    this._port = globalThis.__ch_attachMessagePort(info.mainPortId);
                    this._port.on("message", function(data) {
                        if (!self._terminated) self.emit("message", data);
                    });
                    this._port.on("messageerror", function(err) {
                        if (!self._terminated) self.emit("messageerror", err);
                    });
                    // Worker handle refs parent loop directly; avoid double-reffing via main port.
                    this._port.unref();
                }

                postMessage(value, transferList) {
                    if (this._terminated || this._exited || !this._port) return;
                    this._port.postMessage(value, transferList);
                }

                terminate() {
                    var self = this;
                    if (this._exited) {
                        return Promise.resolve(this._exitCode !== null ? this._exitCode : 0);
                    }
                    this._terminated = true;
                    var result = new Promise(function(resolve) {
                        if (!self._workerId) { resolve(0); return; }
                        native.terminate(self._workerId, function(code) {
                            resolve(typeof code === "number" ? code : 1);
                        });
                    });
                    // After the call above: the port can be the only reason that the worker runs.
                    if (this._port) this._port.close();
                    return result;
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

            function receiveMessageOnPort(port) {
                return globalThis.__ch_receiveMessageOnPort(port);
            }

            function markAsUntransferable(obj) {
                if (obj && (typeof obj === "object" || typeof obj === "function")) {
                    Object.defineProperty(obj, "__ch_untransferable", {
                        value: true,
                        enumerable: false,
                        configurable: true,
                        writable: false
                    });
                }
                return obj;
            }

            function getEnvironmentData(key) {
                return native.getEnvData(String(key));
            }

            function setEnvironmentData(key, value) {
                native.setEnvData(String(key), value);
            }

            return {
                isMainThread: isMainThread,
                threadId: threadId,
                workerData: workerData,
                parentPort: parentPort,
                Worker: Worker,
                MessageChannel: globalThis.MessageChannel,
                MessagePort: globalThis.MessagePort,
                BroadcastChannel: globalThis.BroadcastChannel,
                receiveMessageOnPort: receiveMessageOnPort,
                markAsUntransferable: markAsUntransferable,
                getEnvironmentData: getEnvironmentData,
                setEnvironmentData: setEnvironmentData,
                SHARE_ENV: SHARE_ENV,
                resourceLimits: {}
            };
        })
        """, moduleName: "<node:worker_threads>")

        let fIdx = vm.pushTempRoot(factory)
        let mod = try vm.call(
            vm.tempRoot(at: fIdx),
            thisVal: .undefined,
            args: [vm.tempRoot(at: eeMark), b(), vm.tempRoot(at: symIdx)]
        )
        let mIdx = vm.pushTempRoot(mod)
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }

    // MARK: - Native Bridges

    private nonisolated(unsafe) static let nodeWorkerSpawnFn: NativeFunction = { vm, _, args in
        guard args.count >= 3 else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "Worker requires a filename or script string", ctorName: "TypeError")
        }
        let specMark = vm.pushTempRoot(args[0])
        let optIdx = vm.pushTempRoot(args[1])
        let cbIdx = vm.pushTempRoot(args[2])
        defer { vm.popTempRoots(to: specMark) }

        let specifier = try vm.toJSString(vm.tempRoot(at: specMark))
        var isEval = false
        var name = ""
        var workerDataWire: JSStructuredWireValue? = nil
        var argvOverride: [String]? = nil
        var envOverride: [String: String]? = nil
        var maxOldMb: Int? = nil
        var maxYoungMb: Int? = nil
        var allowForkOverride: Bool? = nil

        if vm.tempRoot(at: optIdx).isObject {
            let opt = { vm.tempRoot(at: optIdx) }
            if vm.isTruthy(try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("eval"))) {
                isEval = true
            }
            let nameVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("name"))
            if !nameVal.isUndefined && !nameVal.isNull {
                name = try vm.toJSString(nameVal)
            }
            let forkVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("fork"))
            if !forkVal.isUndefined {
                allowForkOverride = vm.isTruthy(forkVal)
            }

            let wdVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("workerData"))
            let wdIdx = vm.pushTempRoot(wdVal)
            let tlVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("transferList"))
            let tlIdx = vm.pushTempRoot(tlVal)
            if !vm.tempRoot(at: wdIdx).isUndefined || !vm.tempRoot(at: tlIdx).isUndefined {
                workerDataWire = try JSStructuredWireValue.serialize(
                    vm.tempRoot(at: wdIdx),
                    from: vm,
                    transferList: vm.tempRoot(at: tlIdx).isUndefined ? nil : vm.tempRoot(at: tlIdx)
                )
            }
            vm.popTempRoots(to: wdIdx)

            let argvVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("argv"))
            if argvVal.isObject {
                let aIdx = vm.pushTempRoot(argvVal)
                let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: aIdx), atomId: vm.internAtom("length"))
                let count = max(0, Int(lenVal.asNumber ?? 0))
                var list: [String] = ["chamois", isEval ? "[worker eval]" : specifier]
                for i in 0..<count {
                    let elem = try vm.getPropertyThrowing(vm.tempRoot(at: aIdx), atomId: vm.internAtom("\(i)"))
                    list.append(try vm.toJSString(elem))
                }
                argvOverride = list
                vm.popTempRoots(to: aIdx)
            }

            let envVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("env"))
            if envVal.isObject {
                let eIdx = vm.pushTempRoot(envVal)
                let objCtor = vm.getGlobal("Object")
                let ocIdx = vm.pushTempRoot(objCtor)
                let keysFn = try vm.getPropertyThrowing(vm.tempRoot(at: ocIdx), atomId: vm.internAtom("keys"))
                let kfIdx = vm.pushTempRoot(keysFn)
                let keysArr = try vm.call(vm.tempRoot(at: kfIdx), thisVal: vm.tempRoot(at: ocIdx), args: [vm.tempRoot(at: eIdx)])
                let kaIdx = vm.pushTempRoot(keysArr)
                let kLen = max(0, Int((try vm.getPropertyThrowing(vm.tempRoot(at: kaIdx), atomId: vm.internAtom("length"))).asNumber ?? 0))
                var dict: [String: String] = [:]
                for i in 0..<kLen {
                    let kv = try vm.getPropertyThrowing(vm.tempRoot(at: kaIdx), atomId: vm.internAtom("\(i)"))
                    let ks = try vm.toJSString(kv)
                    let vv = try vm.getPropertyThrowing(vm.tempRoot(at: eIdx), atomId: vm.internAtom(ks))
                    if !vv.isUndefined {
                        dict[ks] = try vm.toJSString(vv)
                    }
                }
                envOverride = dict
                vm.popTempRoots(to: eIdx)
            }

            let limVal = try vm.getPropertyThrowing(opt(), atomId: vm.internAtom("resourceLimits"))
            if limVal.isObject {
                let lIdx = vm.pushTempRoot(limVal)
                let oldVal = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("maxOldGenerationSizeMb"))
                if let n = oldVal.asNumber, n.isFinite, n > 0 { maxOldMb = Int(n) }
                let youngVal = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("maxYoungGenerationSizeMb"))
                if let n = youngVal.asNumber, n.isFinite, n > 0 { maxYoungMb = Int(n) }
                vm.popTempRoots(to: lIdx)
            }
        }

        let workerOpts = JSWorkers.workerOptions(for: vm)
        let spawnSpec = JSWorkerSpawnSpec(
            mode: .node,
            specifier: specifier,
            isEval: isEval,
            isModule: false,
            name: name,
            workerData: workerDataWire,
            argv: argvOverride,
            env: envOverride,
            maxOldGenMb: maxOldMb,
            maxYoungGenMb: maxYoungMb,
            allowForkOverride: allowForkOverride,
            propagateGcStress: vm.heap.gcStress
        )

        let res = try JSWorkers.spawnWorker(parentVM: vm, spec: spawnSpec, options: workerOpts, onLifecycle: vm.tempRoot(at: cbIdx))
        let outObj = JSValue.object(try vm.allocObjectCell(inlineCap: 6))
        let oIdx = vm.pushTempRoot(outObj)
        try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "workerId", value: .number(Double(res.workerId)), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "threadId", value: .number(Double(res.threadId)), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "mainPortId", value: .number(Double(res.mainPortId)), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: oIdx), name: "forkedFromCheckpoint", value: .bool(res.forkedFromCheckpoint), vm: vm)
        return vm.tempRoot(at: oIdx)
    }

    private nonisolated(unsafe) static let getEnvDataFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return .undefined }
        let key = try vm.toJSString(first)
        guard let wire = JSWorkers.getEnvironmentData(key: key) else { return .undefined }
        return try wire.deserialize(into: vm)
    }

    private nonisolated(unsafe) static let setEnvDataFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return .undefined }
        let key = try vm.toJSString(first)
        if args.count < 2 || args[1].isUndefined {
            JSWorkers.setEnvironmentData(key: key, value: nil)
        } else {
            let wire = try JSStructuredWireValue.serialize(args[1], from: vm, transferList: nil)
            JSWorkers.setEnvironmentData(key: key, value: wire)
        }
        return .undefined
    }
}
