import Chamois
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// MARK: - node:async_hooks

/// Implements `node:async_hooks` (`AsyncLocalStorage`, `AsyncResource`, `executionAsyncId`,
/// `triggerAsyncId`, `executionAsyncResource`, `createHook`) purely in-memory, with automatic
/// context propagation across `Promise.prototype.then`, `queueMicrotask`, `setTimeout`,
/// `setInterval`, and `process.nextTick` when at least one store is active.
enum NodeAsyncHooks {
    private static let cacheKey = "__ch_node_async_hooks_mod"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject { return existing }

        let mod = try vm.evaluate("""
        (function buildAsyncHooks() {
            "use strict";
            var currentStores = new Map();
            var activeCount = 0;
            var nextAsyncId = 2;
            var currentAsyncId = 1;
            var currentTriggerAsyncId = 0;
            var currentResource = Object.create(null);
            var hooksInstalled = false;

            function captureSnapshot() {
                if (activeCount === 0) return null;
                return new Map(currentStores);
            }

            function runWithSnapshot(snap, fn, thisArg, args) {
                var prevStores = currentStores;
                var prevCount = activeCount;
                if (snap === null) {
                    currentStores = new Map();
                    activeCount = 0;
                } else {
                    currentStores = new Map(snap);
                    activeCount = currentStores.size;
                }
                try {
                    return fn.apply(thisArg, args);
                } finally {
                    currentStores = prevStores;
                    activeCount = prevCount;
                }
            }

            function wrapCallback(fn) {
                if (typeof fn !== "function" || activeCount === 0) return fn;
                var snap = new Map(currentStores);
                return function asyncContextWrapper() {
                    return runWithSnapshot(snap, fn, this, arguments);
                };
            }

            function installPropagationHooks() {
                if (hooksInstalled) return;
                hooksInstalled = true;

                if (typeof Promise === "function" && Promise.prototype && typeof Promise.prototype.then === "function") {
                    var origThen = Promise.prototype.then;
                    Object.defineProperty(Promise.prototype, "then", {
                        value: function then(onFulfilled, onRejected) {
                            if (activeCount === 0) {
                                return origThen.call(this, onFulfilled, onRejected);
                            }
                            return origThen.call(
                                this,
                                typeof onFulfilled === "function" ? wrapCallback(onFulfilled) : onFulfilled,
                                typeof onRejected === "function" ? wrapCallback(onRejected) : onRejected
                            );
                        },
                        writable: true,
                        configurable: true,
                        enumerable: false
                    });
                }

                if (typeof globalThis.__ch_await_then === "function") {
                    var origAwaitThen = globalThis.__ch_await_then;
                    globalThis.__ch_await_then = function __ch_await_then(awaited, stepFn) {
                        if (activeCount === 0 || typeof stepFn !== "function") {
                            return origAwaitThen.call(this, awaited, stepFn);
                        }
                        return origAwaitThen.call(this, awaited, wrapCallback(stepFn));
                    };
                }

                if (typeof globalThis.queueMicrotask === "function") {
                    var origQM = globalThis.queueMicrotask;
                    globalThis.queueMicrotask = function queueMicrotask(cb) {
                        return origQM.call(this, wrapCallback(cb));
                    };
                }

                if (typeof globalThis.setTimeout === "function") {
                    var origST = globalThis.setTimeout;
                    globalThis.setTimeout = function setTimeout(cb) {
                        if (activeCount === 0 || typeof cb !== "function") {
                            return origST.apply(this, arguments);
                        }
                        var args = Array.prototype.slice.call(arguments);
                        args[0] = wrapCallback(cb);
                        return origST.apply(this, args);
                    };
                }

                if (typeof globalThis.setInterval === "function") {
                    var origSI = globalThis.setInterval;
                    globalThis.setInterval = function setInterval(cb) {
                        if (activeCount === 0 || typeof cb !== "function") {
                            return origSI.apply(this, arguments);
                        }
                        var args = Array.prototype.slice.call(arguments);
                        args[0] = wrapCallback(cb);
                        return origSI.apply(this, args);
                    };
                }

                if (globalThis.process && typeof globalThis.process.nextTick === "function") {
                    var origNT = globalThis.process.nextTick;
                    globalThis.process.nextTick = function nextTick(cb) {
                        if (activeCount === 0 || typeof cb !== "function") {
                            return origNT.apply(this, arguments);
                        }
                        var args = Array.prototype.slice.call(arguments);
                        args[0] = wrapCallback(cb);
                        return origNT.apply(this, args);
                    };
                }
            }

            class AsyncLocalStorage {
                constructor(options) {
                    this._enabled = true;
                    this._hasDefault = false;
                    this._defaultValue = undefined;
                    this.name = "";
                    if (options && typeof options === "object") {
                        if ("defaultValue" in options) {
                            this._hasDefault = true;
                            this._defaultValue = options.defaultValue;
                        }
                        if (options.name !== undefined) {
                            this.name = String(options.name);
                        }
                    }
                    installPropagationHooks();
                }

                getStore() {
                    if (!this._enabled) return undefined;
                    if (currentStores.has(this)) {
                        return currentStores.get(this);
                    }
                    return this._hasDefault ? this._defaultValue : undefined;
                }

                enterWith(store) {
                    this._enabled = true;
                    installPropagationHooks();
                    var next = new Map(currentStores);
                    next.set(this, store);
                    currentStores = next;
                    activeCount = currentStores.size;
                }

                run(store, callback) {
                    this._enabled = true;
                    installPropagationHooks();
                    var args = arguments.length > 2 ? Array.prototype.slice.call(arguments, 2) : [];
                    var prevStores = currentStores;
                    var prevCount = activeCount;
                    var next = new Map(currentStores);
                    next.set(this, store);
                    currentStores = next;
                    activeCount = currentStores.size;
                    try {
                        return callback.apply(undefined, args);
                    } finally {
                        currentStores = prevStores;
                        activeCount = prevCount;
                    }
                }

                exit(callback) {
                    var args = arguments.length > 1 ? Array.prototype.slice.call(arguments, 1) : [];
                    var prevStores = currentStores;
                    var prevCount = activeCount;
                    if (currentStores.has(this)) {
                        var next = new Map(currentStores);
                        next.delete(this);
                        currentStores = next;
                        activeCount = currentStores.size;
                    }
                    try {
                        return callback.apply(undefined, args);
                    } finally {
                        currentStores = prevStores;
                        activeCount = prevCount;
                    }
                }

                disable() {
                    this._enabled = false;
                    if (currentStores.has(this)) {
                        var next = new Map(currentStores);
                        next.delete(this);
                        currentStores = next;
                        activeCount = currentStores.size;
                    }
                }

                static snapshot() {
                    installPropagationHooks();
                    var snap = captureSnapshot();
                    return function runSnapshot(fn) {
                        var args = arguments.length > 1 ? Array.prototype.slice.call(arguments, 1) : [];
                        return runWithSnapshot(snap, fn, this, args);
                    };
                }

                static bind(fn) {
                    if (typeof fn !== "function") {
                        throw new TypeError("The \\"fn\\" argument must be of type function");
                    }
                    var runner = AsyncLocalStorage.snapshot();
                    return function boundAsyncLocalStorage() {
                        var args = [fn];
                        for (var i = 0; i < arguments.length; i++) args.push(arguments[i]);
                        return runner.apply(this, args);
                    };
                }
            }

            class AsyncResource {
                constructor(type, triggerAsyncId) {
                    if (typeof type !== "string" || type.length === 0) {
                        throw new TypeError("AsyncResource requires a non-empty string type");
                    }
                    installPropagationHooks();
                    this._type = type;
                    this._asyncId = nextAsyncId++;
                    if (typeof triggerAsyncId === "number") {
                        this._triggerAsyncId = triggerAsyncId;
                    } else if (triggerAsyncId && typeof triggerAsyncId === "object" && typeof triggerAsyncId.triggerAsyncId === "number") {
                        this._triggerAsyncId = triggerAsyncId.triggerAsyncId;
                    } else {
                        this._triggerAsyncId = currentAsyncId;
                    }
                    this._snapshot = captureSnapshot();
                    this._destroyed = false;
                }

                asyncId() {
                    return this._asyncId;
                }

                triggerAsyncId() {
                    return this._triggerAsyncId;
                }

                runInAsyncScope(fn, thisArg) {
                    if (typeof fn !== "function") {
                        throw new TypeError("The \\"fn\\" argument must be of type function");
                    }
                    var args = arguments.length > 2 ? Array.prototype.slice.call(arguments, 2) : [];
                    var prevId = currentAsyncId;
                    var prevTrigger = currentTriggerAsyncId;
                    var prevRes = currentResource;
                    currentAsyncId = this._asyncId;
                    currentTriggerAsyncId = this._triggerAsyncId;
                    currentResource = this;
                    try {
                        return runWithSnapshot(this._snapshot, fn, thisArg, args);
                    } finally {
                        currentAsyncId = prevId;
                        currentTriggerAsyncId = prevTrigger;
                        currentResource = prevRes;
                    }
                }

                bind(fn, thisArg) {
                    if (typeof fn !== "function") {
                        throw new TypeError("The \\"fn\\" argument must be of type function");
                    }
                    var self = this;
                    var hasThisArg = arguments.length >= 2;
                    var bound = function boundAsyncResource() {
                        var args = [fn, hasThisArg ? thisArg : this];
                        for (var i = 0; i < arguments.length; i++) args.push(arguments[i]);
                        return self.runInAsyncScope.apply(self, args);
                    };
                    bound.asyncResource = this;
                    return bound;
                }

                emitDestroy() {
                    this._destroyed = true;
                    return this;
                }

                static bind(fn, type, thisArg) {
                    var res = new AsyncResource(type || fn.name || "bound-anonymous-fn");
                    return arguments.length >= 3 ? res.bind(fn, thisArg) : res.bind(fn);
                }
            }

            function executionAsyncId() {
                return currentAsyncId;
            }

            function triggerAsyncId() {
                return currentTriggerAsyncId;
            }

            function executionAsyncResource() {
                return currentResource;
            }

            function createHook(callbacks) {
                var enabled = false;
                return {
                    enable: function enable() { enabled = true; return this; },
                    disable: function disable() { enabled = false; return this; },
                    _enabled: function () { return enabled; },
                    _callbacks: callbacks || {}
                };
            }

            return {
                AsyncLocalStorage: AsyncLocalStorage,
                AsyncResource: AsyncResource,
                executionAsyncId: executionAsyncId,
                triggerAsyncId: triggerAsyncId,
                executionAsyncResource: executionAsyncResource,
                createHook: createHook
            };
        })()
        """, moduleName: "<node:async_hooks>")
        let mIdx = vm.pushTempRoot(mod)
        defer { vm.popTempRoots(to: mIdx) }
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }
}
