@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// Implements `node:http` (`Server`, `IncomingMessage`, `OutgoingMessage`, `ServerResponse`,
/// `ClientRequest`, `Agent`, `globalAgent`, `createServer`, `request`, `get`, `METHODS`,
/// `STATUS_CODES`, `validateHeaderName`, `validateHeaderValue`) on top of `node:net` and `node:stream`.
/// Gated by `NodeBuiltinsOptions.enableNet` (disabled in `.sandboxed`) and 100% snapshot-safe.
enum NodeHTTP {
    private static let cacheKey = "__ch_node_http_mod"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        try ensureHTTPModule(on: vm)
    }

    @discardableResult
    static func ensureHTTPModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject { return existing }

        let eeCtor = try NodeEvents.ensureEventEmitter(on: vm)
        let eeMark = vm.pushTempRoot(eeCtor)
        let streamMod = try NodeStream.ensureStreamModule(on: vm)
        let smIdx = vm.pushTempRoot(streamMod)
        let netMod = try NodeNet.ensureNetModule(on: vm)
        let nmIdx = vm.pushTempRoot(netMod)
        let bufCtor = try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
        let bufIdx = vm.pushTempRoot(bufCtor)
        let urlMod = try NodeURL.buildModule(on: vm)
        let urlIdx = vm.pushTempRoot(urlMod)
        defer { vm.popTempRoots(to: eeMark) }

        let factory = try vm.evaluate("""
        (function buildHTTPModule(EventEmitter, streamMod, netMod, BufferCtor, urlMod) {
            var Readable = streamMod.Readable;
            var Writable = streamMod.Writable;
            var NetServer = netMod.Server;
            var URLCtor = urlMod.URL || (typeof URL === "function" ? URL : null);

            function scheduleTick(fn) {
                if (typeof queueMicrotask === "function") queueMicrotask(fn);
                else Promise.resolve().then(fn);
            }

            function makeHttpError(code, message, Ctor) {
                var err = new (Ctor || Error)(message);
                err.code = code;
                return err;
            }

            var METHODS = [
                "ACL", "BIND", "CHECKOUT", "CONNECT", "COPY", "DELETE", "GET", "HEAD",
                "LINK", "LOCK", "M-SEARCH", "MERGE", "MKACTIVITY", "MKCALENDAR", "MKCOL",
                "MOVE", "NOTIFY", "OPTIONS", "PATCH", "POST", "PROPFIND", "PROPPATCH",
                "PURGE", "PUT", "QUERY", "REBIND", "REPORT", "SEARCH", "SOURCE",
                "SUBSCRIBE", "TRACE", "UNBIND", "UNLINK", "UNLOCK", "UNSUBSCRIBE"
            ];

            var STATUS_CODES = {
                100: "Continue",
                101: "Switching Protocols",
                102: "Processing",
                103: "Early Hints",
                200: "OK",
                201: "Created",
                202: "Accepted",
                203: "Non-Authoritative Information",
                204: "No Content",
                205: "Reset Content",
                206: "Partial Content",
                207: "Multi-Status",
                208: "Already Reported",
                226: "IM Used",
                300: "Multiple Choices",
                301: "Moved Permanently",
                302: "Found",
                303: "See Other",
                304: "Not Modified",
                305: "Use Proxy",
                307: "Temporary Redirect",
                308: "Permanent Redirect",
                400: "Bad Request",
                401: "Unauthorized",
                402: "Payment Required",
                403: "Forbidden",
                404: "Not Found",
                405: "Method Not Allowed",
                406: "Not Acceptable",
                407: "Proxy Authentication Required",
                408: "Request Timeout",
                409: "Conflict",
                410: "Gone",
                411: "Length Required",
                412: "Precondition Failed",
                413: "Payload Too Large",
                414: "URI Too Long",
                415: "Unsupported Media Type",
                416: "Range Not Satisfiable",
                417: "Expectation Failed",
                418: "I'm a Teapot",
                421: "Misdirected Request",
                422: "Unprocessable Entity",
                423: "Locked",
                424: "Failed Dependency",
                425: "Too Early",
                426: "Upgrade Required",
                428: "Precondition Required",
                429: "Too Many Requests",
                431: "Request Header Fields Too Large",
                451: "Unavailable For Legal Reasons",
                500: "Internal Server Error",
                501: "Not Implemented",
                502: "Bad Gateway",
                503: "Service Unavailable",
                504: "Gateway Timeout",
                505: "HTTP Version Not Supported",
                506: "Variant Also Negotiates",
                507: "Insufficient Storage",
                508: "Loop Detected",
                510: "Not Extended",
                511: "Network Authentication Required"
            };

            var MAX_HEADER_SIZE = 16384;
            var HEADER_NAME_RE = /^[!#$%&'*+\\-.^_`|~0-9A-Za-z]+$/;
            var HEADER_VAL_INVALID_RE = /[\\r\\n\\u0000]/;

            function validateHeaderName(name) {
                if (typeof name !== "string" || !name.length || !HEADER_NAME_RE.test(name)) {
                    throw makeHttpError("ERR_INVALID_HTTP_TOKEN", 'Header name must be a valid HTTP token ["' + name + '"]', TypeError);
                }
            }

            function validateHeaderValue(name, value) {
                if (value === undefined) {
                    throw makeHttpError("ERR_HTTP_INVALID_HEADER_VALUE", 'Invalid value "undefined" for header "' + name + '"', TypeError);
                }
                if (Array.isArray(value)) {
                    for (var i = 0; i < value.length; i++) {
                        validateHeaderValue(name, value[i]);
                    }
                    return;
                }
                var s = String(value);
                if (HEADER_VAL_INVALID_RE.test(s)) {
                    throw makeHttpError("ERR_INVALID_CHAR", 'Invalid character in header content ["' + name + '"]', TypeError);
                }
            }

            function indexOfCRLF(buf, from) {
                for (var i = from; i < buf.length - 1; i++) {
                    if (buf[i] === 13 && buf[i + 1] === 10) return i;
                }
                return -1;
            }

            function indexOfHeaderEnd(buf) {
                for (var i = 0; i < buf.length - 3; i++) {
                    if (buf[i] === 13 && buf[i + 1] === 10 && buf[i + 2] === 13 && buf[i + 3] === 10) return i;
                }
                return -1;
            }

            function addParsedHeader(headers, rawHeaders, name, value) {
                rawHeaders.push(name, value);
                var lower = name.toLowerCase();
                if (lower === "set-cookie") {
                    if (!headers[lower]) headers[lower] = [value];
                    else headers[lower].push(value);
                } else if (headers[lower] === undefined) {
                    headers[lower] = value;
                } else if (lower === "cookie") {
                    headers[lower] = headers[lower] + "; " + value;
                } else {
                    headers[lower] = headers[lower] + ", " + value;
                }
            }

            // ---------------------------------------------------------------
            // IncomingMessage (extends Readable)
            // ---------------------------------------------------------------
            class IncomingMessage extends Readable {
                constructor(socket) {
                    super({ autoDestroy: false, emitClose: true });
                    this.socket = socket;
                    this.connection = socket;
                    this.httpVersion = "1.1";
                    this.httpVersionMajor = 1;
                    this.httpVersionMinor = 1;
                    this.complete = false;
                    this.headers = Object.create(null);
                    this.rawHeaders = [];
                    this.trailers = Object.create(null);
                    this.rawTrailers = [];
                    this.aborted = false;
                    this.upgrade = false;
                    this.method = null;
                    this.url = "";
                    this.statusCode = null;
                    this.statusMessage = null;
                }

                _read(size) {
                    if (this.socket && typeof this.socket.resume === "function" && !this.socket.destroyed) {
                        this.socket.resume();
                    }
                }

                setTimeout(ms, cb) {
                    if (cb) this.once("timeout", cb);
                    if (this.socket && typeof this.socket.setTimeout === "function") {
                        this.socket.setTimeout(ms);
                    }
                    return this;
                }
            }

            // ---------------------------------------------------------------
            // OutgoingMessage (extends Writable)
            // ---------------------------------------------------------------
            class OutgoingMessage extends Writable {
                constructor() {
                    super({ autoDestroy: false, emitClose: false });
                    this.socket = null;
                    this.connection = null;
                    this._headers = Object.create(null);
                    this.headersSent = false;
                    this._chunked = false;
                    this._bodyForbidden = false;
                    this._finishedSent = false;
                    this._closeEmitted = false;
                    this._pendingWrites = [];
                }

                setHeader(name, value) {
                    if (this.headersSent) {
                        throw makeHttpError("ERR_HTTP_HEADERS_SENT", "Cannot set headers after they are sent to the client");
                    }
                    validateHeaderName(name);
                    validateHeaderValue(name, value);
                    this._headers[name.toLowerCase()] = { name: name, value: Array.isArray(value) ? value.map(String) : String(value) };
                    return this;
                }

                appendHeader(name, value) {
                    if (this.headersSent) {
                        throw makeHttpError("ERR_HTTP_HEADERS_SENT", "Cannot append headers after they are sent to the client");
                    }
                    validateHeaderName(name);
                    validateHeaderValue(name, value);
                    var key = name.toLowerCase();
                    var existing = this._headers[key];
                    var addList = Array.isArray(value) ? value.map(String) : [String(value)];
                    if (!existing) {
                        this._headers[key] = { name: name, value: addList.length === 1 ? addList[0] : addList };
                    } else {
                        var prev = Array.isArray(existing.value) ? existing.value : [existing.value];
                        existing.value = prev.concat(addList);
                    }
                    return this;
                }

                getHeader(name) {
                    var entry = this._headers[String(name).toLowerCase()];
                    return entry ? entry.value : undefined;
                }

                getHeaderNames() {
                    return Object.keys(this._headers);
                }

                getHeaders() {
                    var out = Object.create(null);
                    var keys = Object.keys(this._headers);
                    for (var i = 0; i < keys.length; i++) {
                        out[keys[i]] = this._headers[keys[i]].value;
                    }
                    return out;
                }

                hasHeader(name) {
                    return this._headers[String(name).toLowerCase()] !== undefined;
                }

                removeHeader(name) {
                    if (this.headersSent) {
                        throw makeHttpError("ERR_HTTP_HEADERS_SENT", "Cannot remove headers after they are sent to the client");
                    }
                    delete this._headers[String(name).toLowerCase()];
                }

                _serializeHeadersBlock(startLine) {
                    var lines = [startLine];
                    var keys = Object.keys(this._headers);
                    for (var i = 0; i < keys.length; i++) {
                        var h = this._headers[keys[i]];
                        if (Array.isArray(h.value)) {
                            for (var j = 0; j < h.value.length; j++) {
                                lines.push(h.name + ": " + h.value[j]);
                            }
                        } else {
                            lines.push(h.name + ": " + h.value);
                        }
                    }
                    return lines.join("\\r\\n") + "\\r\\n\\r\\n";
                }

                setTimeout(ms, cb) {
                    if (typeof cb === "function") this.once("timeout", cb);
                    if (this.socket && typeof this.socket.setTimeout === "function") {
                        this.socket.setTimeout(ms, () => this.emit("timeout"));
                    }
                    return this;
                }
            }

            // ---------------------------------------------------------------
            // ServerResponse (extends OutgoingMessage)
            // ---------------------------------------------------------------
            class ServerResponse extends OutgoingMessage {
                constructor(req, socket, onComplete) {
                    super();
                    this.req = req;
                    this.socket = socket;
                    this.connection = socket;
                    this.statusCode = 200;
                    this.statusMessage = undefined;
                    this.sendDate = true;
                    this.shouldKeepAlive = false;
                    this._onComplete = onComplete;
                    this._strictContentLength = false;
                }

                writeContinue(cb) {
                    if (this.socket && !this.socket.destroyed) {
                        this.socket.write("HTTP/1.1 100 Continue\\r\\n\\r\\n", cb);
                    } else if (typeof cb === "function") {
                        scheduleTick(cb);
                    }
                }

                writeHead(statusCode, statusMessage, headers) {
                    if (this.headersSent) {
                        throw makeHttpError("ERR_HTTP_HEADERS_SENT", "Cannot render headers after they are sent to the client");
                    }
                    var code = Number(statusCode);
                    if (!Number.isInteger(code) || code < 100 || code > 999) {
                        throw makeHttpError("ERR_HTTP_INVALID_STATUS_CODE", "Invalid status code: " + statusCode, RangeError);
                    }
                    if (typeof statusMessage === "object" && statusMessage !== null) {
                        headers = statusMessage;
                        statusMessage = undefined;
                    }
                    this.statusCode = code;
                    if (statusMessage !== undefined) this.statusMessage = String(statusMessage);

                    if (Array.isArray(headers)) {
                        for (var i = 0; i + 1 < headers.length; i += 2) {
                            this.setHeader(String(headers[i]), headers[i + 1]);
                        }
                    } else if (headers && typeof headers === "object") {
                        var hKeys = Object.keys(headers);
                        for (var j = 0; j < hKeys.length; j++) {
                            var k = hKeys[j];
                            if (headers[k] !== undefined) this.setHeader(k, headers[k]);
                        }
                    }
                    return this;
                }

                _prepareHeaders(isEnd, finalLen) {
                    if (this.headersSent) return null;
                    this.headersSent = true;

                    var code = this.statusCode || 200;
                    var msg = this.statusMessage !== undefined ? this.statusMessage : (STATUS_CODES[code] || "unknown");
                    this._bodyForbidden = (this.req && this.req.method === "HEAD") || code === 204 || code === 304 || (code >= 100 && code < 200);

                    if (this.sendDate && !this.hasHeader("date")) {
                        this._headers["date"] = { name: "Date", value: new Date().toUTCString() };
                    }

                    if (!this.hasHeader("connection")) {
                        this._headers["connection"] = {
                            name: "Connection",
                            value: this.shouldKeepAlive ? "keep-alive" : "close"
                        };
                    } else {
                        var connVal = String(this.getHeader("connection")).toLowerCase();
                        if (connVal.indexOf("close") >= 0) this.shouldKeepAlive = false;
                    }

                    var hasCL = this.hasHeader("content-length");
                    var hasTE = this.hasHeader("transfer-encoding");
                    if (hasTE) {
                        var te = String(this.getHeader("transfer-encoding")).toLowerCase();
                        this._chunked = te.indexOf("chunked") >= 0;
                    } else if (!hasCL && !this._bodyForbidden) {
                        if (isEnd) {
                            this._headers["content-length"] = { name: "Content-Length", value: String(finalLen) };
                            this._chunked = false;
                        } else {
                            this._headers["transfer-encoding"] = { name: "Transfer-Encoding", value: "chunked" };
                            this._chunked = true;
                        }
                    }

                    return BufferCtor.from(this._serializeHeadersBlock("HTTP/1.1 " + code + " " + msg), "latin1");
                }

                flushHeaders() {
                    if (this.headersSent) return;
                    var headBuf = this._prepareHeaders(false, 0);
                    if (headBuf && this.socket && !this.socket.destroyed) {
                        this.socket.write(headBuf);
                    }
                }

                _write(chunk, encoding, cb) {
                    var buf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk, encoding || "utf8");
                    if (!this.socket || this.socket.destroyed) {
                        cb(null);
                        return;
                    }
                    var parts = [];
                    if (!this.headersSent) {
                        parts.push(this._prepareHeaders(false, 0));
                    }
                    if (!this._bodyForbidden && buf.length > 0) {
                        if (this._chunked) {
                            parts.push(BufferCtor.from(buf.length.toString(16) + "\\r\\n", "ascii"));
                            parts.push(buf);
                            parts.push(BufferCtor.from("\\r\\n", "ascii"));
                        } else {
                            parts.push(buf);
                        }
                    }
                    if (parts.length === 0) {
                        cb(null);
                        return;
                    }
                    var payload = parts.length === 1 ? parts[0] : BufferCtor.concat(parts);
                    this.socket.write(payload, cb);
                }

                end(chunk, encoding, cb) {
                    if (typeof chunk === "function") {
                        cb = chunk;
                        chunk = undefined;
                        encoding = undefined;
                    } else if (typeof encoding === "function") {
                        cb = encoding;
                        encoding = undefined;
                    }

                    // Fast single-buffer path when headers have not yet been sent: compute Content-Length directly.
                    if (!this.headersSent && !this.writableEnded) {
                        var finalBuf = null;
                        if (chunk !== undefined && chunk !== null) {
                            finalBuf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(String(chunk), encoding || "utf8");
                        }
                        var headBuf = this._prepareHeaders(true, finalBuf ? finalBuf.length : 0);
                        var payload = (!this._bodyForbidden && finalBuf && finalBuf.length > 0)
                            ? BufferCtor.concat([headBuf, finalBuf])
                            : headBuf;
                        this._fastPayload = payload;
                        return super.end(undefined, undefined, cb);
                    }
                    return super.end(chunk, encoding, cb);
                }

                _final(cb) {
                    var self = this;
                    var done = function(err) {
                        self._finishedSent = true;
                        cb(err || null);
                        if (!self._closeEmitted) {
                            self._closeEmitted = true;
                            scheduleTick(function() { self.emit("close"); });
                        }
                        if (typeof self._onComplete === "function") {
                            self._onComplete(self);
                        }
                    };

                    if (!this.socket || this.socket.destroyed) {
                        done(null);
                        return;
                    }
                    if (this._fastPayload) {
                        var p = this._fastPayload;
                        this._fastPayload = null;
                        this.socket.write(p, done);
                        return;
                    }
                    if (!this.headersSent) {
                        var hb = this._prepareHeaders(true, 0);
                        this.socket.write(hb, done);
                        return;
                    }
                    if (this._chunked && !this._bodyForbidden) {
                        this.socket.write(BufferCtor.from("0\\r\\n\\r\\n", "ascii"), done);
                        return;
                    }
                    done(null);
                }
            }

            // ---------------------------------------------------------------
            // Incremental HTTP/1.1 Message Parser
            // ---------------------------------------------------------------
            function createHttpParser(mode, maxHeaderSize, hooks) {
                var state = "headers"; // "headers" | "body_length" | "body_chunk_size" | "body_chunk_data" | "body_chunk_crlf" | "body_chunk_trailers" | "body_eof"
                var buf = BufferCtor.alloc(0);
                var remaining = 0;
                var msg = null;
                var detached = false;

                function appendBuf(chunk) {
                    if (!chunk || chunk.length === 0) return;
                    buf = buf.length === 0 ? chunk : BufferCtor.concat([buf, chunk]);
                }

                function completeMessage() {
                    var finishedMsg = msg;
                    msg = null;
                    state = "headers";
                    remaining = 0;
                    if (finishedMsg) {
                        finishedMsg.complete = true;
                        finishedMsg.push(null);
                    }
                    hooks.onComplete(finishedMsg);
                }

                function fail(code, message) {
                    detached = true;
                    hooks.onError(makeHttpError(code, message));
                }

                function feed(chunk) {
                    if (detached) return;
                    appendBuf(chunk);

                    while (!detached) {
                        if (state === "headers") {
                            var endIdx = indexOfHeaderEnd(buf);
                            if (endIdx < 0) {
                                if (buf.length > maxHeaderSize) {
                                    fail("HPE_HEADER_OVERFLOW", "Header overflow");
                                }
                                return;
                            }
                            var headStr = buf.subarray(0, endIdx).toString("latin1");
                            buf = buf.subarray(endIdx + 4);
                            var lines = headStr.split("\\r\\n");
                            if (lines.length === 0 || !lines[0]) {
                                fail("HPE_INVALID_CONSTANT", "Empty HTTP start line");
                                return;
                            }

                            msg = hooks.createMessage();
                            if (mode === "request") {
                                var rParts = lines[0].split(" ");
                                if (rParts.length !== 3 || rParts[2].indexOf("HTTP/") !== 0) {
                                    fail("HPE_INVALID_METHOD", "Malformed HTTP request line");
                                    return;
                                }
                                msg.method = rParts[0];
                                msg.url = rParts[1];
                                var rVer = rParts[2].slice(5).split(".");
                                msg.httpVersion = rParts[2].slice(5);
                                msg.httpVersionMajor = parseInt(rVer[0], 10) || 1;
                                msg.httpVersionMinor = parseInt(rVer[1], 10) || 0;
                            } else {
                                var firstSp = lines[0].indexOf(" ");
                                if (firstSp < 0 || lines[0].indexOf("HTTP/") !== 0) {
                                    fail("HPE_INVALID_STATUS", "Malformed HTTP status line");
                                    return;
                                }
                                var verStr = lines[0].slice(5, firstSp);
                                var rest = lines[0].slice(firstSp + 1);
                                var secondSp = rest.indexOf(" ");
                                var codeStr = secondSp >= 0 ? rest.slice(0, secondSp) : rest;
                                var reasonStr = secondSp >= 0 ? rest.slice(secondSp + 1) : "";
                                var parsedCode = parseInt(codeStr, 10);
                                if (!Number.isInteger(parsedCode) || parsedCode < 100 || parsedCode > 999) {
                                    fail("HPE_INVALID_STATUS", "Invalid HTTP status code");
                                    return;
                                }
                                var sVer = verStr.split(".");
                                msg.httpVersion = verStr;
                                msg.httpVersionMajor = parseInt(sVer[0], 10) || 1;
                                msg.httpVersionMinor = parseInt(sVer[1], 10) || 0;
                                msg.statusCode = parsedCode;
                                msg.statusMessage = reasonStr;
                            }

                            for (var li = 1; li < lines.length; li++) {
                                var line = lines[li];
                                if (!line) continue;
                                var colon = line.indexOf(":");
                                if (colon <= 0) {
                                    fail("HPE_INVALID_HEADER_TOKEN", "Malformed HTTP header");
                                    return;
                                }
                                var hName = line.slice(0, colon);
                                var hVal = line.slice(colon + 1).trim();
                                addParsedHeader(msg.headers, msg.rawHeaders, hName, hVal);
                            }

                            if (msg.headers["upgrade"]) {
                                msg.upgrade = true;
                            }

                            var shouldPauseAfterHeaders = hooks.onHeaders(msg, buf);
                            if (shouldPauseAfterHeaders === "upgrade") {
                                detached = true;
                                return;
                            }
                            if (detached) return;

                            var te = msg.headers["transfer-encoding"];
                            var cl = msg.headers["content-length"];
                            var isChunked = typeof te === "string" && te.toLowerCase().indexOf("chunked") >= 0;
                            var noBody = false;
                            if (mode === "response") {
                                var reqMethod = hooks.requestMethod ? hooks.requestMethod() : "GET";
                                if (reqMethod === "HEAD" || msg.statusCode === 204 || msg.statusCode === 304 || (msg.statusCode >= 100 && msg.statusCode < 200)) {
                                    noBody = true;
                                }
                            }

                            if (noBody) {
                                completeMessage();
                                if (mode === "response" || buf.length === 0) return;
                                continue;
                            } else if (isChunked) {
                                state = "body_chunk_size";
                            } else if (cl !== undefined) {
                                var clNum = parseInt(String(cl).trim(), 10);
                                if (!Number.isFinite(clNum) || clNum < 0) {
                                    fail("HPE_INVALID_CONTENT_LENGTH", "Invalid Content-Length");
                                    return;
                                }
                                if (clNum === 0) {
                                    completeMessage();
                                    if (buf.length === 0) return;
                                    continue;
                                }
                                remaining = clNum;
                                state = "body_length";
                            } else if (mode === "request") {
                                completeMessage();
                                if (buf.length === 0) return;
                                continue;
                            } else {
                                state = "body_eof";
                            }
                        } else if (state === "body_length") {
                            if (buf.length === 0) return;
                            var take = Math.min(buf.length, remaining);
                            var piece = buf.subarray(0, take);
                            buf = buf.subarray(take);
                            remaining -= take;
                            msg.push(piece);
                            if (remaining === 0) {
                                completeMessage();
                                if (buf.length === 0) return;
                            }
                        } else if (state === "body_chunk_size") {
                            var crlf = indexOfCRLF(buf, 0);
                            if (crlf < 0) {
                                if (buf.length > 4096) fail("HPE_INVALID_CHUNK_SIZE", "Chunk size line too long");
                                return;
                            }
                            var sizeLine = buf.subarray(0, crlf).toString("ascii");
                            buf = buf.subarray(crlf + 2);
                            var semi = sizeLine.indexOf(";");
                            var hexStr = (semi >= 0 ? sizeLine.slice(0, semi) : sizeLine).trim();
                            var chunkSize = parseInt(hexStr, 16);
                            if (!Number.isFinite(chunkSize) || chunkSize < 0) {
                                fail("HPE_INVALID_CHUNK_SIZE", "Invalid chunk size: " + hexStr);
                                return;
                            }
                            if (chunkSize === 0) {
                                state = "body_chunk_trailers";
                            } else {
                                remaining = chunkSize;
                                state = "body_chunk_data";
                            }
                        } else if (state === "body_chunk_data") {
                            if (buf.length === 0) return;
                            var take2 = Math.min(buf.length, remaining);
                            var cPiece = buf.subarray(0, take2);
                            buf = buf.subarray(take2);
                            remaining -= take2;
                            msg.push(cPiece);
                            if (remaining === 0) {
                                state = "body_chunk_crlf";
                            }
                        } else if (state === "body_chunk_crlf") {
                            if (buf.length < 2) return;
                            if (buf[0] !== 13 || buf[1] !== 10) {
                                fail("HPE_INVALID_CHUNK_SIZE", "Expected CRLF after chunk payload");
                                return;
                            }
                            buf = buf.subarray(2);
                            state = "body_chunk_size";
                        } else if (state === "body_chunk_trailers") {
                            if (buf.length >= 2 && buf[0] === 13 && buf[1] === 10) {
                                buf = buf.subarray(2);
                                completeMessage();
                                if (buf.length === 0) return;
                            } else {
                                var tEnd = indexOfHeaderEnd(buf);
                                if (tEnd < 0) return;
                                var tLines = buf.subarray(0, tEnd).toString("latin1").split("\\r\\n");
                                buf = buf.subarray(tEnd + 4);
                                for (var ti = 0; ti < tLines.length; ti++) {
                                    var tLine = tLines[ti];
                                    var tc = tLine.indexOf(":");
                                    if (tc > 0) {
                                        addParsedHeader(msg.trailers, msg.rawTrailers, tLine.slice(0, tc), tLine.slice(tc + 1).trim());
                                    }
                                }
                                completeMessage();
                                if (buf.length === 0) return;
                            }
                        } else if (state === "body_eof") {
                            if (buf.length === 0) return;
                            var allChunk = buf;
                            buf = BufferCtor.alloc(0);
                            msg.push(allChunk);
                            return;
                        }
                    }
                }

                function onEOF() {
                    if (detached) return;
                    if (state === "body_eof" && msg) {
                        completeMessage();
                    } else if (msg && !msg.complete) {
                        msg.aborted = true;
                        msg.emit("aborted");
                        msg.destroy();
                    }
                }

                return {
                    feed: feed,
                    onEOF: onEOF,
                    detach: function() { detached = true; },
                    hasBufferedData: function() { return buf.length > 0; }
                };
            }

            // ---------------------------------------------------------------
            // Server (extends net.Server)
            // ---------------------------------------------------------------
            class Server extends NetServer {
                constructor(options, requestListener) {
                    if (typeof options === "function") {
                        requestListener = options;
                        options = {};
                    }
                    options = options || {};
                    super(options);
                    this.keepAliveTimeout = typeof options.keepAliveTimeout === "number" ? options.keepAliveTimeout : 5000;
                    this.headersTimeout = typeof options.headersTimeout === "number" ? options.headersTimeout : 60000;
                    this.requestTimeout = typeof options.requestTimeout === "number" ? options.requestTimeout : 300000;
                    this.maxHeadersCount = null;
                    this._maxHeaderSize = typeof options.maxHeaderSize === "number" ? options.maxHeaderSize : MAX_HEADER_SIZE;
                    this._idleSockets = new Set();
                    if (typeof requestListener === "function") {
                        this.on("request", requestListener);
                    }
                    this.on("connection", (socket) => this._handleHttpConnection(socket));
                }

                closeIdleConnections() {
                    var list = Array.from(this._idleSockets);
                    for (var i = 0; i < list.length; i++) {
                        list[i].destroy();
                    }
                }

                close(cb) {
                    this.closeIdleConnections();
                    return super.close(cb);
                }

                _handleHttpConnection(socket) {
                    var server = this;
                    var currentReq = null;
                    var currentRes = null;
                    var reqDone = false;
                    var resDone = false;
                    var parser = null;

                    socket.setNoDelay(true);
                    server._idleSockets.add(socket);

                    function maybeFinishExchange() {
                        if (!reqDone || !resDone || !currentRes) return;
                        var keepAlive = currentRes.shouldKeepAlive && !server._closing && !socket.destroyed;
                        currentReq = null;
                        currentRes = null;
                        reqDone = false;
                        resDone = false;
                        if (keepAlive) {
                            server._idleSockets.add(socket);
                            if (server.keepAliveTimeout > 0) {
                                socket.setTimeout(server.keepAliveTimeout, function() {
                                    if (server._idleSockets.has(socket)) {
                                        socket.destroy();
                                    }
                                });
                            }
                        } else if (!socket.destroyed) {
                            // Not end(): a client that keeps the connection in a pool does not answer
                            // the FIN, and then close() of the server never completes.
                            socket.destroySoon();
                        }
                    }

                    parser = createHttpParser("request", server._maxHeaderSize, {
                        createMessage: function() {
                            return new IncomingMessage(socket);
                        },
                        onHeaders: function(req, headBuf) {
                            server._idleSockets.delete(socket);
                            if (req.upgrade && server.listenerCount("upgrade") > 0) {
                                socket.removeListener("data", onSocketData);
                                socket.removeListener("end", onSocketEnd);
                                server.emit("upgrade", req, socket, headBuf);
                                return "upgrade";
                            }

                            currentReq = req;
                            reqDone = false;
                            resDone = false;

                            var res = new ServerResponse(req, socket, function() {
                                resDone = true;
                                maybeFinishExchange();
                            });
                            currentRes = res;

                            var connHdr = typeof req.headers["connection"] === "string" ? req.headers["connection"].toLowerCase() : "";
                            if (req.httpVersionMajor > 1 || (req.httpVersionMajor === 1 && req.httpVersionMinor >= 1)) {
                                res.shouldKeepAlive = connHdr.indexOf("close") < 0;
                            } else {
                                res.shouldKeepAlive = connHdr.indexOf("keep-alive") >= 0;
                            }

                            var expectHdr = typeof req.headers["expect"] === "string" ? req.headers["expect"].toLowerCase() : "";
                            if (expectHdr === "100-continue") {
                                if (server.listenerCount("checkContinue") > 0) {
                                    server.emit("checkContinue", req, res);
                                } else {
                                    res.writeContinue();
                                    server.emit("request", req, res);
                                }
                            } else {
                                server.emit("request", req, res);
                            }
                            return null;
                        },
                        onComplete: function() {
                            reqDone = true;
                            maybeFinishExchange();
                        },
                        onError: function(err) {
                            server._idleSockets.delete(socket);
                            if (server.listenerCount("clientError") > 0) {
                                server.emit("clientError", err, socket);
                            } else if (!socket.destroyed) {
                                socket.end("HTTP/1.1 400 Bad Request\\r\\nConnection: close\\r\\n\\r\\n");
                                socket.destroySoon();
                            }
                        }
                    });

                    function onSocketData(chunk) {
                        parser.feed(chunk);
                    }
                    function onSocketEnd() {
                        server._idleSockets.delete(socket);
                        parser.onEOF();
                    }

                    socket.on("data", onSocketData);
                    socket.on("end", onSocketEnd);
                    socket.on("close", function() {
                        server._idleSockets.delete(socket);
                        parser.detach();
                    });
                    socket.on("error", function() {
                        server._idleSockets.delete(socket);
                        parser.detach();
                    });
                }
            }

            // ---------------------------------------------------------------
            // Agent & globalAgent (optional keep-alive socket pool)
            // ---------------------------------------------------------------
            class Agent extends EventEmitter {
                constructor(opts) {
                    super();
                    var o = opts || {};
                    this.keepAlive = Boolean(o.keepAlive);
                    this.keepAliveMsecs = typeof o.keepAliveMsecs === "number" ? o.keepAliveMsecs : 1000;
                    this.maxSockets = typeof o.maxSockets === "number" ? o.maxSockets : Infinity;
                    this.maxFreeSockets = typeof o.maxFreeSockets === "number" ? o.maxFreeSockets : 256;
                    this.defaultPort = typeof o.defaultPort === "number" ? o.defaultPort : 80;
                    this.protocol = o.protocol || "http:";
                    this._connectFn = typeof o._connectFn === "function" ? o._connectFn : netMod.connect;
                    this._agentOpts = o;
                    this.freeSockets = Object.create(null);
                }

                getName(opts) {
                    var base = (opts.host || opts.hostname || "localhost") + ":" + (opts.port || this.defaultPort);
                    if (this.protocol === "https:") {
                        base += ":" + (opts.servername || "") + ":" + (opts.rejectUnauthorized === false ? "0" : "1");
                    }
                    return base;
                }

                acquireSocket(opts) {
                    var key = this.getName(opts);
                    var pool = this.freeSockets[key];
                    while (pool && pool.length > 0) {
                        var sock = pool.shift();
                        if (!sock.destroyed && sock.writable && sock.readable) {
                            sock.ref();
                            sock.removeAllListeners("close");
                            sock.removeAllListeners("error");
                            sock.removeAllListeners("timeout");
                            return { socket: sock, reused: true };
                        }
                    }
                    var connOpts = Object.assign({}, this._agentOpts, opts, {
                        host: opts.hostname || opts.host || "127.0.0.1",
                        port: opts.port || this.defaultPort,
                        timeout: opts.timeout || 0,
                        noDelay: true
                    });
                    var fresh = this._connectFn(connOpts);
                    return { socket: fresh, reused: false };
                }

                releaseSocket(opts, sock) {
                    if (!this.keepAlive || !sock || sock.destroyed) {
                        if (sock && !sock.destroyed) sock.destroy();
                        return;
                    }
                    var key = this.getName(opts);
                    if (!this.freeSockets[key]) this.freeSockets[key] = [];
                    if (this.freeSockets[key].length >= this.maxFreeSockets) {
                        sock.destroy();
                        return;
                    }
                    var pool = this.freeSockets[key];
                    pool.push(sock);
                    sock.unref();
                    sock.once("close", function() {
                        var idx = pool.indexOf(sock);
                        if (idx >= 0) pool.splice(idx, 1);
                    });
                    sock.once("error", function() {
                        var idx = pool.indexOf(sock);
                        if (idx >= 0) pool.splice(idx, 1);
                    });
                }

                destroy() {
                    var keys = Object.keys(this.freeSockets);
                    for (var i = 0; i < keys.length; i++) {
                        var list = this.freeSockets[keys[i]];
                        for (var j = 0; j < list.length; j++) {
                            list[j].destroy();
                        }
                    }
                    this.freeSockets = Object.create(null);
                }
            }

            var globalAgent = new Agent({ keepAlive: false });

            // ---------------------------------------------------------------
            // ClientRequest (extends OutgoingMessage)
            // ---------------------------------------------------------------
            function normalizeRequestOptions(urlArg, optionsArg, cbArg, expectedProto, defaultPort) {
                var expProto = expectedProto || "http:";
                var defPort = typeof defaultPort === "number" ? defaultPort : 80;
                var opts = {};
                var cb = null;
                if (typeof urlArg === "string" || (urlArg && typeof urlArg === "object" && typeof urlArg.href === "string" && urlArg.protocol !== undefined)) {
                    var parsed = typeof urlArg === "string" ? (URLCtor ? new URLCtor(urlArg) : null) : urlArg;
                    if (!parsed) throw makeHttpError("ERR_INVALID_URL", "Invalid URL: " + urlArg, TypeError);
                    opts.protocol = parsed.protocol;
                    opts.hostname = parsed.hostname;
                    if (parsed.port) opts.port = Number(parsed.port);
                    opts.path = (parsed.pathname || "/") + (parsed.search || "");
                    if (parsed.username || parsed.password) {
                        opts.auth = decodeURIComponent(parsed.username || "") + ":" + decodeURIComponent(parsed.password || "");
                    }
                    if (typeof optionsArg === "function") {
                        cb = optionsArg;
                    } else if (optionsArg && typeof optionsArg === "object") {
                        Object.assign(opts, optionsArg);
                        if (typeof cbArg === "function") cb = cbArg;
                    }
                } else if (urlArg && typeof urlArg === "object") {
                    Object.assign(opts, urlArg);
                    if (typeof optionsArg === "function") cb = optionsArg;
                } else {
                    throw makeHttpError("ERR_INVALID_ARG_TYPE", "The url or options argument is required", TypeError);
                }

                var proto = opts.protocol || expProto;
                if (proto !== expProto) {
                    throw makeHttpError("ERR_INVALID_PROTOCOL", 'Protocol "' + proto + '" not supported. Expected "' + expProto + '"', TypeError);
                }
                opts.protocol = proto;
                var rawHost = opts.hostname || opts.host || "localhost";
                var port = opts.port !== undefined && opts.port !== "" ? Number(opts.port) : defPort;
                if (!opts.hostname && typeof opts.host === "string") {
                    var lastColon = opts.host.lastIndexOf(":");
                    if (lastColon > 0 && opts.host.indexOf("]") < lastColon) {
                        rawHost = opts.host.slice(0, lastColon);
                        if (opts.port === undefined) port = Number(opts.host.slice(lastColon + 1)) || defPort;
                    }
                }
                if (rawHost.startsWith("[") && rawHost.endsWith("]")) {
                    rawHost = rawHost.slice(1, -1);
                }
                opts.hostname = rawHost;
                opts.port = port;
                opts.method = String(opts.method || "GET").toUpperCase();
                opts.path = opts.path || "/";
                return { opts: opts, cb: cb };
            }

            class ClientRequest extends OutgoingMessage {
                constructor(opts, cb, defaultAgent, connectFn) {
                    super();
                    this.method = opts.method || "GET";
                    this.path = opts.path || "/";
                    this.host = opts.hostname || "localhost";
                    this.protocol = opts.protocol || "http:";
                    this._defaultPort = this.protocol === "https:" ? 443 : 80;
                    this.port = opts.port || this._defaultPort;
                    this.aborted = false;
                    this.reusedSocket = false;
                    this._opts = opts;
                    this._connectFn = typeof connectFn === "function" ? connectFn : netMod.connect;
                    this._agent = opts.agent === false ? null : (opts.agent || defaultAgent || globalAgent);
                    this._res = null;
                    this._responseEmitted = false;
                    this._reqErrorEmitted = false;
                    this._parser = null;

                    if (opts.headers && typeof opts.headers === "object") {
                        var hKeys = Object.keys(opts.headers);
                        for (var i = 0; i < hKeys.length; i++) {
                            var k = hKeys[i];
                            if (opts.headers[k] !== undefined) this.setHeader(k, opts.headers[k]);
                        }
                    }
                    if (!this.hasHeader("host")) {
                        var hostHeader = (this.host.indexOf(":") >= 0 ? "[" + this.host + "]" : this.host) + (this.port === this._defaultPort ? "" : ":" + this.port);
                        this._headers["host"] = { name: "Host", value: hostHeader };
                    }
                    if (opts.auth && !this.hasHeader("authorization")) {
                        this._headers["authorization"] = {
                            name: "Authorization",
                            value: "Basic " + BufferCtor.from(String(opts.auth), "utf8").toString("base64")
                        };
                    }
                    if (!this.hasHeader("connection")) {
                        var wantKA = Boolean(this._agent && this._agent.keepAlive);
                        this._headers["connection"] = { name: "Connection", value: wantKA ? "keep-alive" : "close" };
                    }

                    if (typeof cb === "function") {
                        this.once("response", cb);
                    }

                    this._attachSocket();
                }

                _emitErrorOnce(err) {
                    if (this._reqErrorEmitted) return;
                    this._reqErrorEmitted = true;
                    this.emit("error", err);
                }

                _attachSocket() {
                    var req = this;
                    var sock;
                    if (this._agent) {
                        var acq = this._agent.acquireSocket(this._opts);
                        sock = acq.socket;
                        this.reusedSocket = acq.reused;
                    } else {
                        sock = this._connectFn(Object.assign({}, this._opts, {
                            host: this.host,
                            port: this.port,
                            timeout: this._opts.timeout || 0,
                            noDelay: true
                        }));
                    }
                    this.socket = sock;
                    this.connection = sock;

                    var onSockData = function(chunk) {
                        if (req._parser) req._parser.feed(chunk);
                    };
                    var onSockEnd = function() {
                        if (req._parser) req._parser.onEOF();
                    };
                    var onSockError = function(err) {
                        if (req._parser) req._parser.detach();
                        req._emitErrorOnce(err);
                    };
                    var onSockClose = function() {
                        if (req._parser) req._parser.detach();
                        if (!req._closeEmitted) {
                            req._closeEmitted = true;
                            req.emit("close");
                        }
                    };
                    var onSockTimeout = function() {
                        req.emit("timeout");
                    };

                    this._detachSocketListeners = function() {
                        sock.removeListener("data", onSockData);
                        sock.removeListener("end", onSockEnd);
                        sock.removeListener("error", onSockError);
                        sock.removeListener("close", onSockClose);
                        sock.removeListener("timeout", onSockTimeout);
                    };

                    this._parser = createHttpParser("response", MAX_HEADER_SIZE, {
                        requestMethod: function() { return req.method; },
                        createMessage: function() { return new IncomingMessage(sock); },
                        onHeaders: function(res, headBuf) {
                            req._res = res;
                            if (res.statusCode === 101 && req.listenerCount("upgrade") > 0) {
                                req._detachSocketListeners();
                                req.emit("upgrade", res, sock, headBuf);
                                return "upgrade";
                            }
                            req._responseEmitted = true;
                            req.emit("response", res);
                            return null;
                        },
                        onComplete: function(res) {
                            req._detachSocketListeners();
                            var reqConn = String(req.getHeader("connection") || "").toLowerCase();
                            var resConn = res && typeof res.headers["connection"] === "string" ? res.headers["connection"].toLowerCase() : "";
                            var keepAlive = Boolean(req._agent && req._agent.keepAlive)
                                && reqConn.indexOf("close") < 0
                                && resConn.indexOf("close") < 0
                                && res && (res.httpVersionMajor > 1 || (res.httpVersionMajor === 1 && res.httpVersionMinor >= 1));
                            if (keepAlive && !sock.destroyed) {
                                req._agent.releaseSocket(req._opts, sock);
                            } else if (!sock.destroyed) {
                                sock.destroy();
                            }
                            if (!req._closeEmitted) {
                                req._closeEmitted = true;
                                scheduleTick(function() { req.emit("close"); });
                            }
                        },
                        onError: function(err) {
                            sock.destroy();
                            req._emitErrorOnce(err);
                        }
                    });

                    sock.on("data", onSockData);
                    sock.on("end", onSockEnd);
                    sock.on("error", onSockError);
                    sock.on("close", onSockClose);
                    sock.on("timeout", onSockTimeout);

                    if (typeof this._opts.timeout === "number" && this._opts.timeout > 0) {
                        sock.setTimeout(this._opts.timeout);
                    }

                    scheduleTick(function() { req.emit("socket", sock); });
                }

                _prepareRequestHeaders(isEnd, finalLen) {
                    if (this.headersSent) return null;
                    this.headersSent = true;
                    var hasCL = this.hasHeader("content-length");
                    var hasTE = this.hasHeader("transfer-encoding");
                    if (hasTE) {
                        this._chunked = String(this.getHeader("transfer-encoding")).toLowerCase().indexOf("chunked") >= 0;
                    } else if (!hasCL) {
                        if (isEnd) {
                            if (finalLen > 0 || (this.method !== "GET" && this.method !== "HEAD" && this.method !== "DELETE" && this.method !== "OPTIONS")) {
                                this._headers["content-length"] = { name: "Content-Length", value: String(finalLen) };
                            }
                            this._chunked = false;
                        } else {
                            this._headers["transfer-encoding"] = { name: "Transfer-Encoding", value: "chunked" };
                            this._chunked = true;
                        }
                    }
                    return BufferCtor.from(this._serializeHeadersBlock(this.method + " " + this.path + " HTTP/1.1"), "latin1");
                }

                flushHeaders() {
                    if (this.headersSent) return;
                    var hb = this._prepareRequestHeaders(false, 0);
                    if (hb && this.socket && !this.socket.destroyed) {
                        this.socket.write(hb);
                    }
                }

                _write(chunk, encoding, cb) {
                    var buf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk, encoding || "utf8");
                    if (!this.socket || this.socket.destroyed) {
                        cb(makeHttpError("ERR_SOCKET_CLOSED", "Socket is closed"));
                        return;
                    }
                    var parts = [];
                    if (!this.headersSent) {
                        parts.push(this._prepareRequestHeaders(false, 0));
                    }
                    if (buf.length > 0) {
                        if (this._chunked) {
                            parts.push(BufferCtor.from(buf.length.toString(16) + "\\r\\n", "ascii"));
                            parts.push(buf);
                            parts.push(BufferCtor.from("\\r\\n", "ascii"));
                        } else {
                            parts.push(buf);
                        }
                    }
                    if (parts.length === 0) { cb(null); return; }
                    var payload = parts.length === 1 ? parts[0] : BufferCtor.concat(parts);
                    var self = this;
                    this.socket.write(payload, function(err) {
                        if (err && self._reqErrorEmitted) cb(null);
                        else cb(err || null);
                    });
                }

                end(chunk, encoding, cb) {
                    if (typeof chunk === "function") {
                        cb = chunk;
                        chunk = undefined;
                        encoding = undefined;
                    } else if (typeof encoding === "function") {
                        cb = encoding;
                        encoding = undefined;
                    }
                    if (!this.headersSent && !this.writableEnded) {
                        var finalBuf = null;
                        if (chunk !== undefined && chunk !== null) {
                            finalBuf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(String(chunk), encoding || "utf8");
                        }
                        var hb = this._prepareRequestHeaders(true, finalBuf ? finalBuf.length : 0);
                        this._fastPayload = (finalBuf && finalBuf.length > 0) ? BufferCtor.concat([hb, finalBuf]) : hb;
                        return super.end(undefined, undefined, cb);
                    }
                    return super.end(chunk, encoding, cb);
                }

                _final(cb) {
                    if (!this.socket || this.socket.destroyed) {
                        cb(null);
                        return;
                    }
                    var self = this;
                    var wrappedCb = function(err) {
                        if (err && self._reqErrorEmitted) cb(null);
                        else cb(err || null);
                    };
                    if (this._fastPayload) {
                        var p = this._fastPayload;
                        this._fastPayload = null;
                        this.socket.write(p, wrappedCb);
                        return;
                    }
                    if (!this.headersSent) {
                        var hb = this._prepareRequestHeaders(true, 0);
                        this.socket.write(hb, wrappedCb);
                        return;
                    }
                    if (this._chunked) {
                        this.socket.write(BufferCtor.from("0\\r\\n\\r\\n", "ascii"), wrappedCb);
                        return;
                    }
                    cb(null);
                }

                abort() {
                    if (this.aborted) return;
                    this.aborted = true;
                    this.emit("abort");
                    this.destroy();
                }

                destroy(err) {
                    if (err && this._reqErrorEmitted) {
                        return super.destroy();
                    }
                    if (err) {
                        this._reqErrorEmitted = true;
                    }
                    return super.destroy(err);
                }

                _destroy(err, cb) {
                    if (this._parser) this._parser.detach();
                    if (this.socket && !this.socket.destroyed) {
                        this.socket.destroy();
                    }
                    cb(err || null);
                }
            }

            function createServer(options, requestListener) {
                return new Server(options, requestListener);
            }

            function request(urlArg, optionsArg, cbArg) {
                var norm = normalizeRequestOptions(urlArg, optionsArg, cbArg);
                return new ClientRequest(norm.opts, norm.cb);
            }

            function get(urlArg, optionsArg, cbArg) {
                var req = request(urlArg, optionsArg, cbArg);
                req.end();
                return req;
            }

            function buildHttpsModule(tlsMod) {
                var TlsServer = tlsMod.Server;
                class HttpsServer extends TlsServer {
                    constructor(options, requestListener) {
                        if (typeof options === "function") {
                            requestListener = options;
                            options = {};
                        }
                        options = options || {};
                        super(options);
                        this.keepAliveTimeout = typeof options.keepAliveTimeout === "number" ? options.keepAliveTimeout : 5000;
                        this.headersTimeout = typeof options.headersTimeout === "number" ? options.headersTimeout : 60000;
                        this.requestTimeout = typeof options.requestTimeout === "number" ? options.requestTimeout : 300000;
                        this.maxHeadersCount = null;
                        this._maxHeaderSize = typeof options.maxHeaderSize === "number" ? options.maxHeaderSize : MAX_HEADER_SIZE;
                        this._idleSockets = new Set();
                        if (typeof requestListener === "function") {
                            this.on("request", requestListener);
                        }
                        this.on("secureConnection", (socket) => Server.prototype._handleHttpConnection.call(this, socket));
                    }

                    closeIdleConnections() {
                        Server.prototype.closeIdleConnections.call(this);
                    }

                    close(cb) {
                        this.closeIdleConnections();
                        return super.close(cb);
                    }
                }

                class HttpsAgent extends Agent {
                    constructor(opts) {
                        super(Object.assign({}, opts || {}, {
                            defaultPort: 443,
                            protocol: "https:",
                            _connectFn: tlsMod.connect
                        }));
                    }
                }

                var httpsGlobalAgent = new HttpsAgent({ keepAlive: false });

                function httpsCreateServer(options, requestListener) {
                    return new HttpsServer(options, requestListener);
                }

                function httpsRequest(urlArg, optionsArg, cbArg) {
                    var norm = normalizeRequestOptions(urlArg, optionsArg, cbArg, "https:", 443);
                    return new ClientRequest(norm.opts, norm.cb, httpsGlobalAgent, tlsMod.connect);
                }

                function httpsGet(urlArg, optionsArg, cbArg) {
                    var req = httpsRequest(urlArg, optionsArg, cbArg);
                    req.end();
                    return req;
                }

                return {
                    Agent: HttpsAgent,
                    globalAgent: httpsGlobalAgent,
                    Server: HttpsServer,
                    createServer: httpsCreateServer,
                    request: httpsRequest,
                    get: httpsGet
                };
            }

            var httpExports = {
                METHODS: METHODS,
                STATUS_CODES: STATUS_CODES,
                maxHeaderSize: MAX_HEADER_SIZE,
                Agent: Agent,
                globalAgent: globalAgent,
                ClientRequest: ClientRequest,
                IncomingMessage: IncomingMessage,
                OutgoingMessage: OutgoingMessage,
                Server: Server,
                ServerResponse: ServerResponse,
                createServer: createServer,
                request: request,
                get: get,
                validateHeaderName: validateHeaderName,
                validateHeaderValue: validateHeaderValue
            };
            Object.defineProperty(httpExports, "__ch_buildHttpsModule", {
                value: buildHttpsModule,
                enumerable: false,
                configurable: true
            });
            return httpExports;
        })
        """, moduleName: "<node:http>")

        let fIdx = vm.pushTempRoot(factory)
        let mod = try vm.call(
            vm.tempRoot(at: fIdx),
            thisVal: .undefined,
            args: [vm.tempRoot(at: eeMark), vm.tempRoot(at: smIdx), vm.tempRoot(at: nmIdx), vm.tempRoot(at: bufIdx), vm.tempRoot(at: urlIdx)]
        )
        let mIdx = vm.pushTempRoot(mod)
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }
}
