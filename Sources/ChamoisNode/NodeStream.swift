@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// Implements `node:stream`, `node:stream/promises`, and `node:stream/consumers`.
/// Pure in-memory (enabled in `NodeBuiltinsOptions.sandboxed`) and 100% snapshot-safe.
enum NodeStream {
    private static let cacheKey = "__ch_node_stream_mod"
    private static let promisesCacheKey = "__ch_node_stream_promises_mod"
    private static let consumersCacheKey = "__ch_node_stream_consumers_mod"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        try ensureStreamModule(on: vm)
    }

    static func buildPromisesModule(on vm: JSVM) throws -> JSValue {
        let mod = try ensureStreamModule(on: vm)
        let mark = vm.pushTempRoot(mod)
        defer { vm.popTempRoots(to: mark) }
        return try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("promises"))
    }

    static func buildConsumersModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(consumersCacheKey)
        if existing.isObject { return existing }
        _ = try ensureStreamModule(on: vm)
        let bufCtor = try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
        let bMark = vm.pushTempRoot(bufCtor)
        defer { vm.popTempRoots(to: bMark) }

        let factory = try vm.evaluate("""
        (function buildStreamConsumers(BufferCtor) {
            async function buffer(stream) {
                var chunks = [];
                for await (var chunk of stream) {
                    if (typeof chunk === "string") {
                        chunks.push(BufferCtor.from(chunk, "utf8"));
                    } else if (BufferCtor.isBuffer(chunk)) {
                        chunks.push(chunk);
                    } else if (ArrayBuffer.isView(chunk)) {
                        chunks.push(BufferCtor.from(chunk.buffer, chunk.byteOffset, chunk.byteLength));
                    } else if (chunk instanceof ArrayBuffer) {
                        chunks.push(BufferCtor.from(chunk));
                    } else {
                        chunks.push(BufferCtor.from(String(chunk), "utf8"));
                    }
                }
                return BufferCtor.concat(chunks);
            }

            async function arrayBuffer(stream) {
                var buf = await buffer(stream);
                return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
            }

            async function text(stream) {
                var buf = await buffer(stream);
                return buf.toString("utf8");
            }

            async function json(stream) {
                var str = await text(stream);
                return JSON.parse(str);
            }

            async function blob(stream) {
                var buf = await buffer(stream);
                if (typeof Blob === "function") return new Blob([buf]);
                return buf;
            }

            return {
                arrayBuffer: arrayBuffer,
                blob: blob,
                buffer: buffer,
                json: json,
                text: text
            };
        })
        """, moduleName: "<node:stream/consumers>")
        let fIdx = vm.pushTempRoot(factory)
        let consumersMod = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [vm.tempRoot(at: bMark)])
        let cIdx = vm.pushTempRoot(consumersMod)
        try vm.defineBuiltin(.object(vm.globalObject), name: consumersCacheKey, value: vm.tempRoot(at: cIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: cIdx)
    }

    @discardableResult
    static func ensureStreamModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject || vm.isCallable(existing) { return existing }

        let eeCtor = try NodeEvents.ensureEventEmitter(on: vm)
        let eeMark = vm.pushTempRoot(eeCtor)
        let bufCtor = try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
        let bufIdx = vm.pushTempRoot(bufCtor)
        let sdMod = try NodeStringDecoder.buildModule(on: vm)
        let sdIdx = vm.pushTempRoot(sdMod)
        let sdCtor = try vm.getPropertyThrowing(vm.tempRoot(at: sdIdx), atomId: vm.internAtom("StringDecoder"))
        let sdCtorIdx = vm.pushTempRoot(sdCtor)
        defer { vm.popTempRoots(to: eeMark) }

        let factory = try vm.evaluate("""
        (function buildStreamModule(EventEmitter, BufferCtor, StringDecoder) {
            function scheduleTick(fn) {
                if (typeof queueMicrotask === "function") {
                    queueMicrotask(fn);
                } else {
                    Promise.resolve().then(fn);
                }
            }

            function makeStreamError(code, message, Ctor) {
                var err = new (Ctor || Error)(message);
                err.code = code;
                return err;
            }

            function toBuf(chunk, encoding) {
                if (BufferCtor.isBuffer(chunk)) return chunk;
                if (typeof chunk === "string") return BufferCtor.from(chunk, encoding || "utf8");
                if (ArrayBuffer.isView(chunk)) {
                    return BufferCtor.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
                }
                if (chunk instanceof ArrayBuffer) return BufferCtor.from(chunk);
                return chunk;
            }

            function chunkByteLen(chunk, objectMode) {
                if (objectMode) return 1;
                if (typeof chunk === "string") return BufferCtor.byteLength(chunk, "utf8");
                if (chunk && typeof chunk.byteLength === "number") return chunk.byteLength;
                if (chunk && typeof chunk.length === "number") return chunk.length;
                return 1;
            }

            // ---------------------------------------------------------------
            // Stream (base EventEmitter subclass with pipe())
            // ---------------------------------------------------------------
            class Stream extends EventEmitter {
                constructor(opts) {
                    super();
                }

                pipe(dest, options) {
                    var src = this;
                    var endOnFinish = !options || options.end !== false;
                    if (!src._pipes) src._pipes = [];

                    var pausedForBackpressure = false;

                    function onData(chunk) {
                        var ok = dest.write(chunk);
                        if (ok === false) {
                            pausedForBackpressure = true;
                            if (typeof src.pause === "function") src.pause();
                        }
                    }

                    function onDrain() {
                        if (pausedForBackpressure) {
                            pausedForBackpressure = false;
                            if (typeof src.resume === "function") src.resume();
                        }
                    }

                    var didEnd = false;
                    function onEnd() {
                        if (didEnd) return;
                        didEnd = true;
                        cleanup();
                        if (endOnFinish && typeof dest.end === "function") {
                            dest.end();
                        }
                    }

                    function onClose() {
                        cleanup();
                    }

                    function cleanup() {
                        src.removeListener("data", onData);
                        src.removeListener("end", onEnd);
                        dest.removeListener("drain", onDrain);
                        dest.removeListener("close", onClose);
                        if (src._pipes) {
                            var idx = -1;
                            for (var i = 0; i < src._pipes.length; i++) {
                                if (src._pipes[i].dest === dest && src._pipes[i].cleanup === cleanup) {
                                    idx = i;
                                    break;
                                }
                            }
                            if (idx >= 0) src._pipes.splice(idx, 1);
                        }
                    }

                    src._pipes.push({ dest: dest, cleanup: cleanup });
                    dest.on("drain", onDrain);
                    dest.once("close", onClose);
                    src.on("end", onEnd);
                    src.on("data", onData);
                    if (typeof src.resume === "function") {
                        src.resume();
                    }
                    if (typeof dest.emit === "function") {
                        dest.emit("pipe", src);
                    }
                    return dest;
                }
            }

            // ---------------------------------------------------------------
            // Readable
            // ---------------------------------------------------------------
            function initReadableState(stream, opts) {
                var o = opts || {};
                var objectMode = Boolean(o.objectMode || o.readableObjectMode);
                var hwm = o.readableHighWaterMark !== undefined ? o.readableHighWaterMark
                    : (o.highWaterMark !== undefined ? o.highWaterMark : (objectMode ? 16 : 16384));
                var rs = {
                    objectMode: objectMode,
                    highWaterMark: hwm,
                    buffer: [],
                    length: 0,
                    flowing: null,
                    ended: false,
                    endEmitted: false,
                    reading: false,
                    sync: false,
                    needReadable: false,
                    emittedReadable: false,
                    readableListening: false,
                    resumeScheduled: false,
                    didRead: false,
                    destroyed: false,
                    errored: null,
                    closed: false,
                    autoDestroy: o.autoDestroy !== false,
                    emitClose: o.emitClose !== false,
                    encoding: null,
                    decoder: null,
                    eofScheduled: false
                };
                stream._readableState = rs;
                if (typeof o.read === "function") stream._read = o.read;
                if (typeof o.destroy === "function") stream._destroy = o.destroy;
                if (o.encoding) stream.setEncoding(o.encoding);
                return rs;
            }

            function maybeEmitEnd(stream) {
                var rs = stream._readableState;
                if (!rs.ended || rs.endEmitted || rs.length > 0 || rs.buffer.length > 0) return;
                if (rs.eofScheduled) return;
                rs.eofScheduled = true;
                scheduleTick(function() {
                    if (rs.endEmitted || rs.length > 0 || rs.buffer.length > 0) {
                        rs.eofScheduled = false;
                        return;
                    }
                    rs.endEmitted = true;
                    rs.flowing = false;
                    stream.emit("end");
                    if (rs.autoDestroy && !stream._writableState) {
                        if (!rs.destroyed) {
                            rs.destroyed = true;
                            if (rs.emitClose && !rs.closed) {
                                rs.closed = true;
                                stream.emit("close");
                            }
                        }
                    } else if (stream._writableState && stream._writableState.finished && rs.autoDestroy) {
                        if (!rs.destroyed) {
                            rs.destroyed = true;
                            stream._writableState.destroyed = true;
                            if (rs.emitClose && !rs.closed) {
                                rs.closed = true;
                                stream._writableState.closed = true;
                                stream.emit("close");
                            }
                        }
                    }
                });
            }

            function flowDrain(stream) {
                var rs = stream._readableState;
                while (rs.flowing === true) {
                    if (rs.buffer.length > 0) {
                        var chunk = rs.buffer.shift();
                        rs.length -= chunkByteLen(chunk, rs.objectMode);
                        if (rs.length < 0) rs.length = 0;
                        rs.didRead = true;
                        stream.emit("data", chunk);
                        if (rs.destroyed) return;
                    } else if (rs.ended) {
                        maybeEmitEnd(stream);
                        return;
                    } else {
                        if (!rs.reading && !rs.destroyed) {
                            callUnderRead(stream);
                        }
                        if (rs.buffer.length === 0) {
                            if (rs.ended) maybeEmitEnd(stream);
                            return;
                        }
                    }
                }
            }

            function callUnderRead(stream) {
                var rs = stream._readableState;
                if (rs.reading || rs.ended || rs.destroyed) return;
                rs.reading = true;
                rs.sync = true;
                try {
                    if (typeof stream._read === "function") {
                        stream._read(rs.highWaterMark);
                    }
                } catch (err) {
                    rs.sync = false;
                    stream.destroy(err);
                    return;
                }
                rs.sync = false;
            }

            function emitReadableSoon(stream) {
                var rs = stream._readableState;
                if (rs.emittedReadable || rs.destroyed) return;
                rs.emittedReadable = true;
                scheduleTick(function() {
                    if (rs.destroyed) return;
                    if (rs.buffer.length > 0 || rs.ended) {
                        rs.needReadable = false;
                        stream.emit("readable");
                    }
                });
            }

            class Readable extends Stream {
                constructor(opts) {
                    super(opts);
                    initReadableState(this, opts);
                }

                _read(size) {
                    this.destroy(makeStreamError("ERR_METHOD_NOT_IMPLEMENTED", "The _read() method is not implemented"));
                }

                _destroy(err, cb) {
                    cb(err);
                }

                setEncoding(enc) {
                    var rs = this._readableState;
                    var normalized = String(enc || "utf8").toLowerCase();
                    rs.encoding = normalized;
                    rs.decoder = new StringDecoder(normalized);
                    if (rs.buffer.length > 0 && !rs.objectMode) {
                        var converted = [];
                        var newLen = 0;
                        for (var i = 0; i < rs.buffer.length; i++) {
                            var item = rs.buffer[i];
                            var str = typeof item === "string" ? item : rs.decoder.write(toBuf(item));
                            if (str.length > 0) {
                                converted.push(str);
                                newLen += chunkByteLen(str, false);
                            }
                        }
                        rs.buffer = converted;
                        rs.length = newLen;
                    }
                    return this;
                }

                push(chunk, encoding) {
                    var rs = this._readableState;
                    if (rs.destroyed) return false;
                    if (chunk === null || chunk === undefined) {
                        rs.reading = false;
                        if (rs.decoder && !rs.objectMode) {
                            var rem = rs.decoder.end();
                            if (rem && rem.length > 0) {
                                rs.buffer.push(rem);
                                rs.length += chunkByteLen(rem, false);
                            }
                        }
                        rs.ended = true;
                        if (rs.flowing === true) {
                            if (!rs.sync) flowDrain(this);
                            else scheduleTick(() => flowDrain(this));
                        } else if (rs.readableListening) {
                            emitReadableSoon(this);
                        } else if (rs.buffer.length === 0 && rs.flowing === true) {
                            maybeEmitEnd(this);
                        }
                        return false;
                    }

                    var item = chunk;
                    if (!rs.objectMode) {
                        if (typeof item === "string") {
                            var buf = BufferCtor.from(item, encoding || "utf8");
                            if (buf.length === 0) {
                                rs.reading = false;
                                return rs.length < rs.highWaterMark;
                            }
                            item = rs.decoder ? rs.decoder.write(buf) : buf;
                            if (typeof item === "string" && item.length === 0) {
                                rs.reading = false;
                                return rs.length < rs.highWaterMark;
                            }
                        } else {
                            var b = toBuf(item, encoding);
                            if (b && b.length === 0) {
                                rs.reading = false;
                                return rs.length < rs.highWaterMark;
                            }
                            item = rs.decoder ? rs.decoder.write(b) : b;
                            if (typeof item === "string" && item.length === 0) {
                                rs.reading = false;
                                return rs.length < rs.highWaterMark;
                            }
                        }
                    }

                    rs.reading = false;
                    if (rs.flowing === true && rs.buffer.length === 0 && !rs.sync) {
                        rs.didRead = true;
                        this.emit("data", item);
                        if (rs.flowing === true && !rs.ended && !rs.destroyed && !rs.reading) {
                            callUnderRead(this);
                        }
                    } else {
                        rs.buffer.push(item);
                        rs.length += chunkByteLen(item, rs.objectMode);
                        if (rs.flowing === true) {
                            if (!rs.sync) flowDrain(this);
                            else scheduleTick(() => flowDrain(this));
                        } else if (rs.needReadable || rs.readableListening) {
                            emitReadableSoon(this);
                        }
                    }
                    return rs.length < rs.highWaterMark;
                }

                unshift(chunk, encoding) {
                    var rs = this._readableState;
                    if (chunk === null || chunk === undefined) return;
                    var item = rs.objectMode ? chunk : (rs.decoder ? (typeof chunk === "string" ? chunk : rs.decoder.write(toBuf(chunk, encoding))) : toBuf(chunk, encoding));
                    if (!rs.objectMode && item && item.length === 0) return;
                    rs.buffer.unshift(item);
                    rs.length += chunkByteLen(item, rs.objectMode);
                    rs.reading = false;
                }

                read(n) {
                    var rs = this._readableState;
                    if (rs.destroyed) return null;
                    rs.emittedReadable = false;

                    if (n === 0) {
                        if (!rs.ended && !rs.reading && rs.length < rs.highWaterMark) {
                            callUnderRead(this);
                        }
                        return null;
                    }

                    var doRead = (!rs.ended && !rs.reading && (rs.length === 0 || rs.length < rs.highWaterMark || (typeof n === "number" && n > rs.length)));
                    if (doRead) {
                        callUnderRead(this);
                    }

                    if (rs.buffer.length === 0) {
                        if (rs.ended) {
                            maybeEmitEnd(this);
                        } else {
                            rs.needReadable = true;
                        }
                        return null;
                    }

                    var ret;
                    if (rs.objectMode) {
                        ret = rs.buffer.shift();
                        rs.length -= 1;
                    } else if (typeof n === "number" && n > 0) {
                        if (n > rs.length && !rs.ended) {
                            rs.needReadable = true;
                            return null;
                        }
                        var take = Math.min(n, rs.length);
                        if (typeof rs.buffer[0] === "string") {
                            var joined = rs.buffer.join("");
                            ret = joined.slice(0, take);
                            var rest = joined.slice(take);
                            rs.buffer = rest.length > 0 ? [rest] : [];
                            rs.length = rest.length > 0 ? chunkByteLen(rest, false) : 0;
                        } else {
                            var all = rs.buffer.length === 1 ? rs.buffer[0] : BufferCtor.concat(rs.buffer);
                            ret = all.subarray(0, take);
                            var rem = all.subarray(take);
                            rs.buffer = rem.length > 0 ? [rem] : [];
                            rs.length = rem.length;
                        }
                    } else {
                        if (rs.buffer.length === 1) {
                            ret = rs.buffer.shift();
                            rs.length = 0;
                        } else if (typeof rs.buffer[0] === "string") {
                            ret = rs.buffer.join("");
                            rs.buffer = [];
                            rs.length = 0;
                        } else {
                            ret = BufferCtor.concat(rs.buffer);
                            rs.buffer = [];
                            rs.length = 0;
                        }
                    }

                    rs.didRead = true;
                    if (rs.buffer.length === 0 && rs.ended) {
                        maybeEmitEnd(this);
                    } else if (!rs.ended && !rs.reading && rs.length < rs.highWaterMark) {
                        callUnderRead(this);
                    }
                    return ret;
                }

                resume() {
                    var rs = this._readableState;
                    if (rs.flowing !== true) {
                        rs.flowing = true;
                        if (!rs.resumeScheduled) {
                            rs.resumeScheduled = true;
                            scheduleTick(() => {
                                rs.resumeScheduled = false;
                                if (rs.flowing === true) {
                                    this.emit("resume");
                                    flowDrain(this);
                                }
                            });
                        }
                    }
                    return this;
                }

                pause() {
                    var rs = this._readableState;
                    if (rs.flowing !== false) {
                        rs.flowing = false;
                        this.emit("pause");
                    }
                    return this;
                }

                isPaused() {
                    return this._readableState.flowing === false;
                }

                unpipe(dest) {
                    if (!this._pipes || this._pipes.length === 0) return this;
                    if (!dest) {
                        var copy = this._pipes.slice();
                        for (var i = 0; i < copy.length; i++) {
                            copy[i].cleanup();
                            if (typeof copy[i].dest.emit === "function") copy[i].dest.emit("unpipe", this);
                        }
                        this.pause();
                        return this;
                    }
                    var copy2 = this._pipes.slice();
                    for (var j = 0; j < copy2.length; j++) {
                        if (copy2[j].dest === dest) {
                            copy2[j].cleanup();
                            if (typeof dest.emit === "function") dest.emit("unpipe", this);
                        }
                    }
                    if (this._pipes.length === 0) this.pause();
                    return this;
                }

                on(ev, fn) {
                    var res = super.on(ev, fn);
                    if (ev === "data") {
                        if (this._readableState.flowing !== false) {
                            this.resume();
                        }
                    } else if (ev === "readable") {
                        var rs = this._readableState;
                        rs.readableListening = true;
                        rs.needReadable = true;
                        rs.emittedReadable = false;
                        if (rs.flowing === true) rs.flowing = false;
                        if (rs.buffer.length > 0 || rs.ended) {
                            emitReadableSoon(this);
                        } else if (!rs.reading) {
                            scheduleTick(() => {
                                if (!rs.reading && !rs.ended && !rs.destroyed) callUnderRead(this);
                            });
                        }
                    }
                    return res;
                }

                addListener(ev, fn) {
                    return this.on(ev, fn);
                }

                prependListener(ev, fn) {
                    var res = super.prependListener(ev, fn);
                    if (ev === "data" && this._readableState.flowing !== false) {
                        this.resume();
                    }
                    return res;
                }

                removeListener(ev, fn) {
                    var res = super.removeListener(ev, fn);
                    if (ev === "readable" && this.listenerCount("readable") === 0) {
                        this._readableState.readableListening = false;
                    }
                    return res;
                }

                off(ev, fn) {
                    return this.removeListener(ev, fn);
                }

                destroy(err) {
                    var rs = this._readableState;
                    var ws = this._writableState;
                    if (rs.destroyed) return this;
                    rs.destroyed = true;
                    rs.flowing = false;
                    rs.buffer = [];
                    rs.length = 0;
                    if (ws) ws.destroyed = true;
                    if (err) {
                        rs.errored = err;
                        if (ws) ws.errored = err;
                    }
                    var self = this;
                    var done = function(cbErr) {
                        var finalErr = cbErr || err;
                        scheduleTick(function() {
                            if (finalErr) {
                                rs.errored = finalErr;
                                if (ws) ws.errored = finalErr;
                                self.emit("error", finalErr);
                            }
                            if (rs.emitClose && !rs.closed) {
                                rs.closed = true;
                                if (ws) ws.closed = true;
                                self.emit("close");
                            }
                        });
                    };
                    if (typeof this._destroy === "function") {
                        this._destroy(err || null, done);
                    } else {
                        done(err || null);
                    }
                    return this;
                }

                get readable() {
                    var rs = this._readableState;
                    return !rs.destroyed && !rs.endEmitted && !rs.errored;
                }
                get readableEnded() { return this._readableState.endEmitted; }
                get readableFlowing() { return this._readableState.flowing; }
                get readableHighWaterMark() { return this._readableState.highWaterMark; }
                get readableLength() { return this._readableState.length; }
                get readableObjectMode() { return this._readableState.objectMode; }
                get readableDidRead() { return this._readableState.didRead; }
                get destroyed() { return this._readableState.destroyed; }
                get errored() { return this._readableState.errored; }
                get closed() { return this._readableState.closed; }

                [Symbol.asyncIterator]() {
                    var stream = this;
                    var queue = [];
                    var waiters = [];
                    var done = false;
                    var error = null;

                    function flushWaiters() {
                        while (waiters.length > 0) {
                            if (queue.length > 0) {
                                var w = waiters.shift();
                                w.resolve({ value: queue.shift(), done: false });
                            } else if (error !== null) {
                                var w2 = waiters.shift();
                                var err = error;
                                error = null;
                                done = true;
                                w2.reject(err);
                            } else if (done) {
                                var w3 = waiters.shift();
                                w3.resolve({ value: undefined, done: true });
                            } else {
                                break;
                            }
                        }
                    }

                    function onData(chunk) {
                        queue.push(chunk);
                        flushWaiters();
                    }
                    function onEnd() {
                        done = true;
                        cleanup();
                        flushWaiters();
                    }
                    function onError(err) {
                        error = err;
                        cleanup();
                        flushWaiters();
                    }
                    function onClose() {
                        done = true;
                        cleanup();
                        flushWaiters();
                    }
                    function cleanup() {
                        stream.removeListener("data", onData);
                        stream.removeListener("end", onEnd);
                        stream.removeListener("error", onError);
                        stream.removeListener("close", onClose);
                    }

                    if (stream._readableState && stream._readableState.endEmitted) {
                        done = true;
                    } else if (stream._readableState && stream._readableState.errored) {
                        error = stream._readableState.errored;
                    } else {
                        stream.on("data", onData);
                        stream.once("end", onEnd);
                        stream.once("error", onError);
                        stream.once("close", onClose);
                    }

                    return {
                        next: function() {
                            if (queue.length > 0) {
                                return Promise.resolve({ value: queue.shift(), done: false });
                            }
                            if (error !== null) {
                                var err = error;
                                error = null;
                                done = true;
                                return Promise.reject(err);
                            }
                            if (done) {
                                return Promise.resolve({ value: undefined, done: true });
                            }
                            return new Promise(function(resolve, reject) {
                                waiters.push({ resolve: resolve, reject: reject });
                            });
                        },
                        return: function(val) {
                            done = true;
                            cleanup();
                            if (typeof stream.destroy === "function" && !stream.destroyed) {
                                stream.destroy();
                            }
                            flushWaiters();
                            return Promise.resolve({ value: val, done: true });
                        },
                        throw: function(err) {
                            done = true;
                            cleanup();
                            if (typeof stream.destroy === "function" && !stream.destroyed) {
                                stream.destroy(err);
                            }
                            return Promise.reject(err);
                        },
                        [Symbol.asyncIterator]: function() { return this; }
                    };
                }

                static from(iterable, opts) {
                    var options = Object.assign({ objectMode: true }, opts || {});
                    var isStr = typeof iterable === "string";
                    var iterator;
                    if (isStr) {
                        var strYielded = false;
                        iterator = {
                            next: function() {
                                if (strYielded) return { value: undefined, done: true };
                                strYielded = true;
                                return { value: iterable, done: false };
                            }
                        };
                    } else if (iterable && typeof iterable[Symbol.asyncIterator] === "function") {
                        iterator = iterable[Symbol.asyncIterator]();
                    } else if (iterable && typeof iterable[Symbol.iterator] === "function") {
                        iterator = iterable[Symbol.iterator]();
                    } else {
                        throw makeStreamError("ERR_INVALID_ARG_TYPE", "The iterable argument must be an iterable or async iterable", TypeError);
                    }

                    var reading = false;
                    var readable = new Readable(options);
                    readable._read = function() {
                        if (reading) return;
                        reading = true;
                        (async function() {
                            try {
                                while (!readable.destroyed) {
                                    var step = await iterator.next();
                                    if (step.done) {
                                        readable.push(null);
                                        break;
                                    }
                                    if (step.value === null) {
                                        throw makeStreamError("ERR_STREAM_NULL_VALUES", "May not write null values to stream", TypeError);
                                    }
                                    if (!readable.push(step.value)) {
                                        break;
                                    }
                                }
                            } catch (err) {
                                readable.destroy(err);
                            } finally {
                                reading = false;
                            }
                        })();
                    };
                    return readable;
                }
            }

            // ---------------------------------------------------------------
            // Writable
            // ---------------------------------------------------------------
            function initWritableState(stream, opts) {
                var o = opts || {};
                var objectMode = Boolean(o.objectMode || o.writableObjectMode);
                var hwm = o.writableHighWaterMark !== undefined ? o.writableHighWaterMark
                    : (o.highWaterMark !== undefined ? o.highWaterMark : (objectMode ? 16 : 16384));
                var ws = {
                    objectMode: objectMode,
                    highWaterMark: hwm,
                    decodeStrings: o.decodeStrings !== false,
                    defaultEncoding: o.defaultEncoding || "utf8",
                    buffered: [],
                    length: 0,
                    writing: false,
                    corked: 0,
                    ending: false,
                    ended: false,
                    prefinished: false,
                    finished: false,
                    needDrain: false,
                    destroyed: false,
                    errored: null,
                    closed: false,
                    autoDestroy: o.autoDestroy !== false,
                    emitClose: o.emitClose !== false,
                    finalCalled: false
                };
                stream._writableState = ws;
                if (typeof o.write === "function") stream._write = o.write;
                if (typeof o.writev === "function") stream._writev = o.writev;
                if (typeof o.final === "function") stream._final = o.final;
                if (typeof o.destroy === "function") stream._destroy = o.destroy;
                return ws;
            }

            function finishWritableMaybe(stream) {
                var ws = stream._writableState;
                if (!ws.ending || ws.writing || ws.buffered.length > 0 || ws.finished || ws.destroyed) return;
                if (typeof stream._final === "function" && !ws.finalCalled) {
                    ws.finalCalled = true;
                    stream._final(function(err) {
                        if (err) {
                            stream.destroy(err);
                            return;
                        }
                        completeFinish(stream);
                    });
                } else {
                    completeFinish(stream);
                }
            }

            function completeFinish(stream) {
                var ws = stream._writableState;
                if (ws.finished || ws.destroyed) return;
                if (!ws.prefinished) {
                    ws.prefinished = true;
                    stream.emit("prefinish");
                }
                ws.finished = true;
                stream.emit("finish");
                var rs = stream._readableState;
                if (ws.autoDestroy && (!rs || rs.endEmitted)) {
                    if (!ws.destroyed) {
                        ws.destroyed = true;
                        if (rs) rs.destroyed = true;
                        if (ws.emitClose && !ws.closed) {
                            ws.closed = true;
                            if (rs) rs.closed = true;
                            scheduleTick(function() { stream.emit("close"); });
                        }
                    }
                }
            }

            function processWriteQueue(stream) {
                var ws = stream._writableState;
                if (ws.writing || ws.corked > 0 || ws.destroyed) return;

                if (ws.buffered.length === 0) {
                    if (ws.needDrain && !ws.ending) {
                        ws.needDrain = false;
                        scheduleTick(function() {
                            if (!ws.destroyed) stream.emit("drain");
                        });
                    }
                    finishWritableMaybe(stream);
                    return;
                }

                if (ws.buffered.length > 1 && typeof stream._writev === "function") {
                    var batch = ws.buffered.slice();
                    ws.buffered = [];
                    ws.writing = true;
                    var batchLen = 0;
                    for (var i = 0; i < batch.length; i++) batchLen += batch[i].len;
                    var batchCalled = false;
                    var onBatchDone = function(err) {
                        if (batchCalled) return;
                        batchCalled = true;
                        ws.writing = false;
                        ws.length -= batchLen;
                        if (ws.length < 0) ws.length = 0;
                        if (err) {
                            for (var j = 0; j < batch.length; j++) {
                                if (batch[j].cb) batch[j].cb(err);
                            }
                            stream.destroy(err);
                            return;
                        }
                        for (var k = 0; k < batch.length; k++) {
                            if (batch[k].cb) batch[k].cb(null);
                        }
                        processWriteQueue(stream);
                    };
                    try {
                        stream._writev(batch, onBatchDone);
                    } catch (e) {
                        onBatchDone(e);
                    }
                    return;
                }

                var entry = ws.buffered.shift();
                ws.writing = true;
                var called = false;
                var onDone = function(err) {
                    if (called) return;
                    called = true;
                    ws.writing = false;
                    ws.length -= entry.len;
                    if (ws.length < 0) ws.length = 0;
                    if (err) {
                        if (entry.cb) entry.cb(err);
                        stream.destroy(err);
                        return;
                    }
                    if (entry.cb) entry.cb(null);
                    processWriteQueue(stream);
                };
                try {
                    stream._write(entry.chunk, entry.encoding, onDone);
                } catch (e2) {
                    onDone(e2);
                }
            }

            class Writable extends Stream {
                constructor(opts) {
                    super(opts);
                    initWritableState(this, opts);
                }

                _write(chunk, encoding, cb) {
                    cb(makeStreamError("ERR_METHOD_NOT_IMPLEMENTED", "The _write() method is not implemented"));
                }

                _destroy(err, cb) {
                    cb(err);
                }

                setDefaultEncoding(enc) {
                    this._writableState.defaultEncoding = String(enc || "utf8").toLowerCase();
                    return this;
                }

                cork() {
                    this._writableState.corked += 1;
                }

                uncork() {
                    var ws = this._writableState;
                    if (ws.corked > 0) {
                        ws.corked -= 1;
                        if (ws.corked === 0) processWriteQueue(this);
                    }
                }

                write(chunk, encoding, cb) {
                    var ws = this._writableState;
                    if (typeof encoding === "function") {
                        cb = encoding;
                        encoding = ws.defaultEncoding;
                    } else if (!encoding) {
                        encoding = ws.defaultEncoding;
                    }

                    if (ws.ended || ws.ending) {
                        var err = makeStreamError("ERR_STREAM_WRITE_AFTER_END", "write after end");
                        if (typeof cb === "function") scheduleTick(function() { cb(err); });
                        scheduleTick(() => this.emit("error", err));
                        return false;
                    }
                    if (ws.destroyed) {
                        var derr = makeStreamError("ERR_STREAM_DESTROYED", "Cannot call write after a stream was destroyed");
                        if (typeof cb === "function") scheduleTick(function() { cb(derr); });
                        return false;
                    }
                    if (chunk === null || chunk === undefined) {
                        throw makeStreamError("ERR_STREAM_NULL_VALUES", "May not write null values to stream", TypeError);
                    }

                    var item = chunk;
                    var enc = encoding;
                    if (!ws.objectMode) {
                        if (typeof item === "string") {
                            if (ws.decodeStrings) {
                                item = BufferCtor.from(item, encoding);
                                enc = "buffer";
                            }
                        } else if (BufferCtor.isBuffer(item)) {
                            enc = "buffer";
                        } else if (ArrayBuffer.isView(item) || item instanceof ArrayBuffer) {
                            item = toBuf(item);
                            enc = "buffer";
                        } else {
                            throw makeStreamError("ERR_INVALID_ARG_TYPE", "The chunk argument must be of type string or an instance of Buffer or Uint8Array", TypeError);
                        }
                    }

                    var len = chunkByteLen(item, ws.objectMode);
                    ws.length += len;
                    ws.buffered.push({ chunk: item, encoding: enc, len: len, cb: typeof cb === "function" ? cb : null });
                    var ret = ws.length < ws.highWaterMark;
                    if (!ret) ws.needDrain = true;

                    if (ws.corked === 0 && !ws.writing) {
                        processWriteQueue(this);
                    }
                    return ret;
                }

                end(chunk, encoding, cb) {
                    var ws = this._writableState;
                    if (typeof chunk === "function") {
                        cb = chunk;
                        chunk = undefined;
                        encoding = undefined;
                    } else if (typeof encoding === "function") {
                        cb = encoding;
                        encoding = undefined;
                    }

                    if (chunk !== undefined && chunk !== null) {
                        this.write(chunk, encoding);
                    }

                    if (typeof cb === "function") {
                        if (ws.finished) {
                            scheduleTick(cb);
                        } else {
                            this.once("finish", cb);
                        }
                    }

                    if (!ws.ending) {
                        ws.ending = true;
                        ws.ended = true;
                        if (ws.corked > 0) {
                            ws.corked = 0;
                        }
                        processWriteQueue(this);
                    }
                    return this;
                }

                destroy(err) {
                    var ws = this._writableState;
                    if (ws.destroyed) return this;
                    ws.destroyed = true;
                    ws.buffered = [];
                    ws.length = 0;
                    if (err) ws.errored = err;
                    var self = this;
                    var done = function(cbErr) {
                        var finalErr = cbErr || err;
                        scheduleTick(function() {
                            if (finalErr) {
                                ws.errored = finalErr;
                                self.emit("error", finalErr);
                            }
                            if (ws.emitClose && !ws.closed) {
                                ws.closed = true;
                                self.emit("close");
                            }
                        });
                    };
                    if (typeof this._destroy === "function") {
                        this._destroy(err || null, done);
                    } else {
                        done(err || null);
                    }
                    return this;
                }

                get writable() {
                    var ws = this._writableState;
                    return !ws.destroyed && !ws.ended && !ws.errored;
                }
                get writableEnded() { return this._writableState.ended; }
                get writableFinished() { return this._writableState.finished; }
                get writableHighWaterMark() { return this._writableState.highWaterMark; }
                get writableLength() { return this._writableState.length; }
                get writableNeedDrain() { return this._writableState.needDrain; }
                get writableObjectMode() { return this._writableState.objectMode; }
                get writableCorked() { return this._writableState.corked; }
                get destroyed() { return this._writableState.destroyed; }
                get errored() { return this._writableState.errored; }
                get closed() { return this._writableState.closed; }
            }

            // ---------------------------------------------------------------
            // Duplex (Readable + Writable)
            // ---------------------------------------------------------------
            class Duplex extends Readable {
                constructor(opts) {
                    super(opts);
                    initWritableState(this, opts);
                    this.allowHalfOpen = !opts || opts.allowHalfOpen !== false;
                }
            }

            // Copy Writable prototype methods and getters onto Duplex.prototype without clobbering Readable ones
            var wProto = Writable.prototype;
            var wKeys = Object.getOwnPropertyNames(wProto);
            for (var wi = 0; wi < wKeys.length; wi++) {
                var wk = wKeys[wi];
                if (wk === "constructor" || wk === "destroy" || wk === "_destroy" || wk === "destroyed" || wk === "errored" || wk === "closed") continue;
                if (!Object.prototype.hasOwnProperty.call(Duplex.prototype, wk)) {
                    var wd = Object.getOwnPropertyDescriptor(wProto, wk);
                    if (wd) Object.defineProperty(Duplex.prototype, wk, wd);
                }
            }

            // Make `new Duplex() instanceof Writable` return true like Node.js
            Object.defineProperty(Writable, Symbol.hasInstance, {
                value: function(instance) {
                    if (Function.prototype[Symbol.hasInstance].call(this, instance)) return true;
                    return Boolean(instance && instance._writableState && typeof instance.write === "function");
                },
                configurable: true
            });

            // ---------------------------------------------------------------
            // Transform & PassThrough
            // ---------------------------------------------------------------
            class Transform extends Duplex {
                constructor(opts) {
                    super(opts);
                    var o = opts || {};
                    if (typeof o.transform === "function") this._transform = o.transform;
                    if (typeof o.flush === "function") this._flush = o.flush;
                }

                _read(size) {
                    // Transform pushes data when _write -> _transform produces output.
                }

                _transform(chunk, encoding, cb) {
                    cb(makeStreamError("ERR_METHOD_NOT_IMPLEMENTED", "The _transform() method is not implemented"));
                }

                _write(chunk, encoding, cb) {
                    var self = this;
                    var done = false;
                    this._transform(chunk, encoding, function(err, data) {
                        if (done) return;
                        done = true;
                        if (err) {
                            cb(err);
                            return;
                        }
                        if (data !== undefined && data !== null) {
                            self.push(data);
                        }
                        cb(null);
                    });
                }

                _final(cb) {
                    var self = this;
                    if (typeof this._flush === "function") {
                        this._flush(function(err, data) {
                            if (err) {
                                cb(err);
                                return;
                            }
                            if (data !== undefined && data !== null) {
                                self.push(data);
                            }
                            self.push(null);
                            cb(null);
                        });
                    } else {
                        self.push(null);
                        cb(null);
                    }
                }
            }

            class PassThrough extends Transform {
                constructor(opts) {
                    super(opts);
                }
                _transform(chunk, encoding, cb) {
                    cb(null, chunk);
                }
            }

            // ---------------------------------------------------------------
            // finished() & pipeline() (callback + promises)
            // ---------------------------------------------------------------
            function finished(stream, opts, callback) {
                if (typeof opts === "function") {
                    callback = opts;
                    opts = {};
                }
                opts = opts || {};
                var done = false;
                var watchReadable = opts.readable !== undefined ? opts.readable : Boolean(stream._readableState || typeof stream.read === "function");
                var watchWritable = opts.writable !== undefined ? opts.writable : Boolean(stream._writableState || typeof stream.write === "function");
                var readableDone = !watchReadable || Boolean(stream.readableEnded);
                var writableDone = !watchWritable || Boolean(stream.writableFinished);

                function finish(err) {
                    if (done) return;
                    done = true;
                    cleanup();
                    if (typeof callback === "function") callback(err || undefined);
                }

                function onEnd() {
                    readableDone = true;
                    if (writableDone) finish();
                }
                function onFinish() {
                    writableDone = true;
                    if (readableDone) finish();
                }
                function onError(err) {
                    finish(err);
                }
                function onClose() {
                    if (readableDone && writableDone) {
                        finish();
                    } else {
                        finish(makeStreamError("ERR_STREAM_PREMATURE_CLOSE", "Premature close"));
                    }
                }
                function cleanup() {
                    if (typeof stream.removeListener === "function") {
                        stream.removeListener("end", onEnd);
                        stream.removeListener("finish", onFinish);
                        stream.removeListener("error", onError);
                        stream.removeListener("close", onClose);
                    }
                }

                if (stream.errored) {
                    scheduleTick(function() { finish(stream.errored); });
                    return cleanup;
                }
                if (readableDone && writableDone) {
                    scheduleTick(function() { finish(); });
                    return cleanup;
                }

                stream.on("end", onEnd);
                stream.on("finish", onFinish);
                if (opts.error !== false) stream.on("error", onError);
                stream.on("close", onClose);
                return cleanup;
            }

            function pipeline() {
                var args = Array.prototype.slice.call(arguments);
                var cb = null;
                if (args.length > 0 && typeof args[args.length - 1] === "function") {
                    cb = args.pop();
                }
                var streams = (args.length === 1 && Array.isArray(args[0])) ? args[0].slice() : args;
                if (streams.length < 2) {
                    var err = makeStreamError("ERR_MISSING_ARGS", "pipeline requires at least 2 streams", TypeError);
                    if (cb) { scheduleTick(function() { cb(err); }); return; }
                    throw err;
                }

                // Support async generator / function stages in the middle
                for (var si = 0; si < streams.length; si++) {
                    var s = streams[si];
                    if (typeof s === "function") {
                        var fn = s;
                        if (si === 0) {
                            streams[si] = Readable.from(fn());
                        } else {
                            var prev = streams[si - 1];
                            streams[si] = Readable.from(fn(prev));
                            streams[si]._chPipeFromAsyncGen = true;
                        }
                    } else if (si === 0 && typeof s.pipe !== "function" && (typeof s[Symbol.iterator] === "function" || typeof s[Symbol.asyncIterator] === "function")) {
                        streams[si] = Readable.from(s);
                    }
                }

                var settled = false;
                function failAll(err) {
                    if (settled) return;
                    settled = true;
                    for (var i = 0; i < streams.length; i++) {
                        if (streams[i] && typeof streams[i].destroy === "function" && !streams[i].destroyed) {
                            streams[i].destroy();
                        }
                    }
                    if (cb) cb(err);
                }

                for (var i = 0; i < streams.length; i++) {
                    if (typeof streams[i].on === "function") {
                        streams[i].on("error", failAll);
                    }
                }

                for (var j = 0; j < streams.length - 1; j++) {
                    if (!streams[j + 1]._chPipeFromAsyncGen) {
                        streams[j].pipe(streams[j + 1]);
                    }
                }

                var last = streams[streams.length - 1];
                finished(last, { readable: false }, function(err) {
                    if (settled) return;
                    settled = true;
                    if (err) {
                        for (var k = 0; k < streams.length; k++) {
                            if (streams[k] && typeof streams[k].destroy === "function" && !streams[k].destroyed) {
                                streams[k].destroy();
                            }
                        }
                    }
                    if (cb) cb(err);
                });

                return last;
            }

            var promisesMod = {
                finished: function(stream, opts) {
                    return new Promise(function(resolve, reject) {
                        finished(stream, opts || {}, function(err) {
                            if (err) reject(err);
                            else resolve();
                        });
                    });
                },
                pipeline: function() {
                    var args = Array.prototype.slice.call(arguments);
                    return new Promise(function(resolve, reject) {
                        args.push(function(err) {
                            if (err) reject(err);
                            else resolve();
                        });
                        pipeline.apply(null, args);
                    });
                }
            };

            function isErrored(stream) {
                return Boolean(stream && (stream.errored || (stream._readableState && stream._readableState.errored) || (stream._writableState && stream._writableState.errored)));
            }
            function isReadable(stream) {
                return Boolean(stream && stream._readableState && !stream._readableState.destroyed && !stream._readableState.endEmitted);
            }
            function isWritable(stream) {
                return Boolean(stream && stream._writableState && !stream._writableState.destroyed && !stream._writableState.ended);
            }
            function addAbortSignal(signal, stream) {
                if (signal && typeof signal === "object") {
                    var onAbort = function() {
                        if (typeof stream.destroy === "function") {
                            stream.destroy(makeStreamError("ABORT_ERR", "The operation was aborted"));
                        }
                    };
                    if (signal.aborted) onAbort();
                    else if (typeof signal.addEventListener === "function") signal.addEventListener("abort", onAbort, { once: true });
                }
                return stream;
            }

            Stream.Stream = Stream;
            Stream.Readable = Readable;
            Stream.Writable = Writable;
            Stream.Duplex = Duplex;
            Stream.Transform = Transform;
            Stream.PassThrough = PassThrough;
            Stream.finished = finished;
            Stream.pipeline = pipeline;
            Stream.promises = promisesMod;
            Stream.isErrored = isErrored;
            Stream.isReadable = isReadable;
            Stream.isWritable = isWritable;
            Stream.addAbortSignal = addAbortSignal;
            return Stream;
        })
        """, moduleName: "<node:stream>")

        let fIdx = vm.pushTempRoot(factory)
        let mod = try vm.call(
            vm.tempRoot(at: fIdx),
            thisVal: .undefined,
            args: [vm.tempRoot(at: eeMark), vm.tempRoot(at: bufIdx), vm.tempRoot(at: sdCtorIdx)]
        )
        let mIdx = vm.pushTempRoot(mod)
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        let prom = try vm.getPropertyThrowing(vm.tempRoot(at: mIdx), atomId: vm.internAtom("promises"))
        let pIdx = vm.pushTempRoot(prom)
        try vm.defineBuiltin(.object(vm.globalObject), name: promisesCacheKey, value: vm.tempRoot(at: pIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }
}
