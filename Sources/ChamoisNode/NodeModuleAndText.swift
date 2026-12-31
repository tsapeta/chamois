import Chamois
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// MARK: - node:module

enum NodeModule {
    private static let reqFactoryKey = "__ch_node_module_reqFactory"

    static func buildModule(on vm: JSVM, options: NodeBuiltinsOptions) throws -> JSValue {
        let ctor = try vm.registerNativeFunction(
            moduleCtorFn,
            name: "Module",
            length: 2,
            isConstructor: true,
            constructor: moduleCtorFn,
            snapshotKey: "chamois.node.module.Module"
        )
        let mark = vm.pushTempRoot(ctor)
        defer { vm.popTempRoots(to: mark) }
        let m = { vm.tempRoot(at: mark) }

        try NodeHelper.setProp(on: m(), name: "Module", value: m(), vm: vm)
        try NodeHelper.defineMethod(
            on: m(),
            name: "createRequire",
            length: 1,
            snapshotKey: options.enableFS ? "chamois.node.module.createRequire" : "chamois.node.module.createRequireSandboxed",
            vm: vm,
            options.enableFS ? createRequireFn : createRequireSandboxedFn
        )
        try NodeHelper.defineMethod(
            on: m(),
            name: "isBuiltin",
            length: 1,
            snapshotKey: options.enableFS ? "chamois.node.module.isBuiltin" : "chamois.node.module.isBuiltinSandboxed",
            vm: vm,
            options.enableFS ? isBuiltinFn : isBuiltinSandboxedFn
        )

        let enabledNames = enabledBuiltinBareNames(options: options)
        let arr = try vm.allocSVArray(capacity: enabledNames.count)
        let aIdx = vm.pushTempRoot(arr)
        for name in enabledNames {
            let s = try vm.allocString(name)
            let sIdx = vm.pushTempRoot(s)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: vm.tempRoot(at: sIdx))
            vm.popTempRoots(to: sIdx)
        }
        try NodeHelper.setProp(on: m(), name: "builtinModules", value: vm.tempRoot(at: aIdx), vm: vm)
        return m()
    }

    static func enabledBuiltinBareNames(options: NodeBuiltinsOptions) -> [String] {
        var names: [String] = [
            "assert",
            "assert/strict",
            "async_hooks",
            "buffer",
            "crypto",
            "events",
            "module",
            "path",
            "path/posix",
            "path/win32",
            "querystring",
            "stream",
            "stream/consumers",
            "stream/promises",
            "string_decoder",
            "url",
            "util",
            "zlib",
        ]
        if options.enableChildProcess { names.append("child_process") }
        if options.enableFS {
            names.append("fs")
            names.append("fs/promises")
        }
        if options.enableNet {
            names.append("http")
            names.append("https")
            names.append("net")
            names.append("tls")
        }
        if options.enableOS { names.append("os") }
        if options.enableProcess { names.append("process") }
        if options.enableWorkers { names.append("worker_threads") }
        return names.sorted()
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.module.Module"] = moduleCtorFn
        map["chamois.node.module.createRequire"] = createRequireFn
        map["chamois.node.module.createRequireSandboxed"] = createRequireSandboxedFn
        map["chamois.node.module.isBuiltin"] = isBuiltinFn
        map["chamois.node.module.isBuiltinSandboxed"] = isBuiltinSandboxedFn
        map["chamois.node.module.requireImpl"] = requireImplFn
        map["chamois.node.module.requireImplSandboxed"] = requireImplSandboxedFn
        map["chamois.node.module.resolveImpl"] = resolveImplFn
        map["chamois.node.module.resolveImplSandboxed"] = resolveImplSandboxedFn
    }

    static func registerSnapshotConstructors(into map: inout [String: NativeFunction]) {
        map["chamois.node.module.Module"] = moduleCtorFn
    }

    private nonisolated(unsafe) static let moduleCtorFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let idIdx = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let parentIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .null)
        defer { vm.popTempRoots(to: mark) }
        let target: JSValue
        if thisVal.isObject {
            target = vm.tempRoot(at: mark)
        } else {
            target = JSValue.object(try vm.allocObjectCell(inlineCap: 6))
        }
        let tIdx = vm.pushTempRoot(target)
        let expObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        try NodeHelper.setProp(on: vm.tempRoot(at: tIdx), name: "id", value: vm.tempRoot(at: idIdx), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: tIdx), name: "exports", value: expObj, vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: tIdx), name: "parent", value: vm.tempRoot(at: parentIdx), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: tIdx), name: "loaded", value: .bool(false), vm: vm)
        return vm.tempRoot(at: tIdx)
    }

    private static func resolveReferrerFilename(_ val: JSValue?, vm: JSVM) throws -> String {
        guard let val else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_VALUE", message: "The argument 'filename' must be a file URL object, file URL string, or absolute path string", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(val)
        defer { vm.popTempRoots(to: mark) }
        let v = vm.tempRoot(at: mark)
        let raw: String
        if v.isString, let s = vm.readString(v) {
            raw = s
        } else if v.isObject {
            let hrefVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("href"))
            if hrefVal.isString, let href = vm.readString(hrefVal) {
                raw = href
            } else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_VALUE", message: "The argument 'filename' must be a file URL object, file URL string, or absolute path string", ctorName: "TypeError")
            }
        } else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_VALUE", message: "The argument 'filename' must be a file URL object, file URL string, or absolute path string", ctorName: "TypeError")
        }
        if raw.lowercased().hasPrefix("file://") {
            guard let path = HostPath.path(ofFileURL: raw) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_URL", message: "Invalid file URL: \(raw)", ctorName: "TypeError")
            }
            return path
        }
        guard !raw.isEmpty else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_VALUE", message: "The argument 'filename' must be a non-empty path or file URL", ctorName: "TypeError")
        }
        return raw
    }

    private static func ensureRequireFactory(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(reqFactoryKey)
        if vm.isCallable(existing) { return existing }
        let fn = try vm.evaluate("""
        (function(requireImpl, resolveImpl, referrer) {
            function require(id) {
                return requireImpl(referrer, id);
            }
            require.resolve = function resolve(id, options) {
                return resolveImpl(referrer, id, options);
            };
            require.cache = Object.create(null);
            require.extensions = Object.create(null);
            return require;
        })
        """, moduleName: "<node:module:createRequire>")
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: reqFactoryKey, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
        return vm.tempRoot(at: mark)
    }

    private static func buildCreatedRequire(vm: JSVM, args: UnsafeBufferPointer<JSValue>, allowFS: Bool) throws -> JSValue {
        let referrer = try resolveReferrerFilename(args.first, vm: vm)
        let factory = try ensureRequireFactory(on: vm)
        let fMark = vm.pushTempRoot(factory)
        defer { vm.popTempRoots(to: fMark) }

        let reqFn = try vm.registerNativeFunction(
            allowFS ? requireImplFn : requireImplSandboxedFn,
            name: "requireImpl",
            length: 2,
            snapshotKey: allowFS ? "chamois.node.module.requireImpl" : "chamois.node.module.requireImplSandboxed"
        )
        let reqIdx = vm.pushTempRoot(reqFn)
        let resFn = try vm.registerNativeFunction(
            allowFS ? resolveImplFn : resolveImplSandboxedFn,
            name: "resolveImpl",
            length: 3,
            snapshotKey: allowFS ? "chamois.node.module.resolveImpl" : "chamois.node.module.resolveImplSandboxed"
        )
        let resIdx = vm.pushTempRoot(resFn)
        let refStr = try vm.allocString(referrer)
        let refIdx = vm.pushTempRoot(refStr)
        return try vm.call(
            vm.tempRoot(at: fMark),
            thisVal: .undefined,
            args: [vm.tempRoot(at: reqIdx), vm.tempRoot(at: resIdx), vm.tempRoot(at: refIdx)]
        )
    }

    private static func activeLoader(for vm: JSVM) -> JSModuleLoader {
        if let existing = vm.moduleLoaderStorage as? JSModuleLoader {
            return existing
        }
        return vm.defaultModuleLoader
    }

    private static func doRequireImpl(vm: JSVM, args: UnsafeBufferPointer<JSValue>, allowFS: Bool) throws -> JSValue {
        guard args.count >= 2, args[0].isString, let referrer = vm.readString(args[0]),
              args[1].isString, let spec = vm.readString(args[1]), !spec.isEmpty else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"id\" argument must be a non-empty string", ctorName: "TypeError")
        }
        let loader = activeLoader(for: vm)
        if !allowFS && !loader.hasBuiltinModule(spec) {
            try NodeHelper.throwNodeError(vm: vm, code: "MODULE_NOT_FOUND", message: "Cannot find module '\(spec)' (filesystem access disabled in sandboxed mode)", ctorName: "Error")
        }
        return try loader.requireModule(on: vm, specifier: spec, from: referrer)
    }

    private static func doResolveImpl(vm: JSVM, args: UnsafeBufferPointer<JSValue>, allowFS: Bool) throws -> JSValue {
        guard args.count >= 2, args[0].isString, let referrer = vm.readString(args[0]),
              args[1].isString, let spec = vm.readString(args[1]), !spec.isEmpty else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"id\" argument must be a non-empty string", ctorName: "TypeError")
        }
        let loader = activeLoader(for: vm)
        if !allowFS && !loader.hasBuiltinModule(spec) {
            try NodeHelper.throwNodeError(vm: vm, code: "MODULE_NOT_FOUND", message: "Cannot find module '\(spec)' (filesystem access disabled in sandboxed mode)", ctorName: "Error")
        }
        let resolved = try loader.resolve(specifier: spec, from: referrer, isRequire: true)
        return try vm.allocString(resolved.path)
    }

    private nonisolated(unsafe) static let createRequireFn: NativeFunction = { vm, _, args in
        try buildCreatedRequire(vm: vm, args: args, allowFS: true)
    }

    private nonisolated(unsafe) static let createRequireSandboxedFn: NativeFunction = { vm, _, args in
        try buildCreatedRequire(vm: vm, args: args, allowFS: false)
    }

    private nonisolated(unsafe) static let requireImplFn: NativeFunction = { vm, _, args in
        try doRequireImpl(vm: vm, args: args, allowFS: true)
    }

    private nonisolated(unsafe) static let requireImplSandboxedFn: NativeFunction = { vm, _, args in
        try doRequireImpl(vm: vm, args: args, allowFS: false)
    }

    private nonisolated(unsafe) static let resolveImplFn: NativeFunction = { vm, _, args in
        try doResolveImpl(vm: vm, args: args, allowFS: true)
    }

    private nonisolated(unsafe) static let resolveImplSandboxedFn: NativeFunction = { vm, _, args in
        try doResolveImpl(vm: vm, args: args, allowFS: false)
    }

    private nonisolated(unsafe) static let isBuiltinFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let spec = vm.readString(first) else {
            return .bool(false)
        }
        let loader = activeLoader(for: vm)
        if loader.hasBuiltinModule(spec) { return .bool(true) }
        return .bool(NodeBuiltins.canonicalModuleName(for: spec) != nil)
    }

    private nonisolated(unsafe) static let isBuiltinSandboxedFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let spec = vm.readString(first) else {
            return .bool(false)
        }
        let loader = activeLoader(for: vm)
        return .bool(loader.hasBuiltinModule(spec))
    }
}

// MARK: - node:string_decoder

enum NodeStringDecoder {
    private static let cacheKey = "__ch_node_string_decoder_mod"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject { return existing }

        _ = try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
        let bufCtor = vm.getGlobal("__ch_node_Buffer")
        let bMark = vm.pushTempRoot(bufCtor)
        defer { vm.popTempRoots(to: bMark) }

        let factory = try vm.evaluate("""
        (function buildStringDecoder(Buf) {
            function normalizeEncoding(enc) {
                if (enc === undefined || enc === null) return "utf8";
                var s = String(enc).toLowerCase();
                if (s === "utf8" || s === "utf-8" || s === "") return "utf8";
                if (s === "utf16le" || s === "utf-16le" || s === "ucs2" || s === "ucs-2") return "utf16le";
                if (s === "latin1" || s === "binary") return "latin1";
                if (s === "ascii") return "ascii";
                if (s === "base64") return "base64";
                if (s === "base64url") return "base64url";
                if (s === "hex") return "hex";
                var e = new TypeError("Unknown encoding: " + enc);
                e.code = "ERR_UNKNOWN_ENCODING";
                throw e;
            }

            function toUint8Array(buf) {
                if (typeof buf === "string") return Buf.from(buf, "utf8");
                if (buf instanceof Uint8Array) return buf;
                if (ArrayBuffer.isView(buf)) return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
                var e = new TypeError('The "buf" argument must be an instance of Buffer or TypedArray');
                e.code = "ERR_INVALID_ARG_TYPE";
                throw e;
            }

            function utf8IncompleteTail(bytes) {
                var len = bytes.length;
                if (len === 0) return 0;
                // Walk back at most 3 bytes to check for an incomplete multi-byte lead sequence
                var maxBack = len < 3 ? len : 3;
                for (var back = 1; back <= maxBack; back++) {
                    var b = bytes[len - back];
                    if ((b & 0x80) === 0) return 0; // ASCII terminates
                    if ((b & 0xC0) === 0xC0) {
                        // Lead byte at index (len - back)
                        var needed = 0;
                        if (b >= 0xC2 && b <= 0xDF) needed = 2;
                        else if (b >= 0xE0 && b <= 0xEF) needed = 3;
                        else if (b >= 0xF0 && b <= 0xF4) needed = 4;
                        else return 0; // Invalid lead byte: emit immediately
                        if (back < needed) {
                            // Verify any following bytes are valid continuations (0x80..0xBF)
                            var valid = true;
                            for (var k = len - back + 1; k < len; k++) {
                                if ((bytes[k] & 0xC0) !== 0x80) { valid = false; break; }
                            }
                            if (!valid) return 0;
                            // Reject invalid overlong / surrogate 2nd byte early
                            if (back >= 2) {
                                var b1 = bytes[len - back + 1];
                                if (b === 0xE0 && b1 < 0xA0) return 0;
                                if (b === 0xED && b1 >= 0xA0) return 0;
                                if (b === 0xF0 && b1 < 0x90) return 0;
                                if (b === 0xF4 && b1 >= 0x90) return 0;
                            }
                            return back;
                        }
                        return 0;
                    }
                }
                return 0;
            }

            function StringDecoder(encoding) {
                if (!(this instanceof StringDecoder)) return new StringDecoder(encoding);
                this.encoding = normalizeEncoding(encoding);
                this._pending = null;
            }

            StringDecoder.prototype.write = function write(buf) {
                if (typeof buf === "string") return buf;
                var input = toUint8Array(buf);
                if (input.length === 0) return "";
                var enc = this.encoding;
                if (enc === "latin1" || enc === "ascii" || enc === "hex") {
                    return Buf.from(input.buffer, input.byteOffset, input.byteLength).toString(enc);
                }
                var data;
                if (this._pending && this._pending.length > 0) {
                    data = new Uint8Array(this._pending.length + input.length);
                    data.set(this._pending, 0);
                    data.set(input, this._pending.length);
                    this._pending = null;
                } else {
                    data = input;
                }
                if (enc === "utf8") {
                    var tail = utf8IncompleteTail(data);
                    if (tail > 0) {
                        this._pending = data.slice(data.length - tail);
                        var head = data.subarray(0, data.length - tail);
                        return head.length > 0 ? Buf.from(head.buffer, head.byteOffset, head.byteLength).toString("utf8") : "";
                    }
                    return Buf.from(data.buffer, data.byteOffset, data.byteLength).toString("utf8");
                }
                if (enc === "utf16le") {
                    var rem = data.length & 1;
                    var evenLen = data.length - rem;
                    // Also hold a trailing lone high surrogate (0xD800..0xDBFF)
                    if (evenLen >= 2) {
                        var lastUnit = data[evenLen - 2] | (data[evenLen - 1] << 8);
                        if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF) {
                            evenLen -= 2;
                        }
                    }
                    if (evenLen < data.length) {
                        this._pending = data.slice(evenLen);
                    }
                    if (evenLen === 0) return "";
                    return Buf.from(data.buffer, data.byteOffset, evenLen).toString("utf16le");
                }
                if (enc === "base64" || enc === "base64url") {
                    var rem3 = data.length % 3;
                    var completeLen = data.length - rem3;
                    if (rem3 > 0) {
                        this._pending = data.slice(completeLen);
                    }
                    if (completeLen === 0) return "";
                    return Buf.from(data.buffer, data.byteOffset, completeLen).toString(enc);
                }
                return Buf.from(data.buffer, data.byteOffset, data.byteLength).toString(enc);
            };

            StringDecoder.prototype.end = function end(buf) {
                var out = "";
                if (buf !== undefined) {
                    out += this.write(buf);
                }
                if (this._pending && this._pending.length > 0) {
                    var left = this._pending;
                    this._pending = null;
                    var enc = this.encoding;
                    if (enc === "utf8") {
                        out += Buf.from(left.buffer, left.byteOffset, left.byteLength).toString("utf8");
                    } else if (enc === "utf16le") {
                        var evenLen = left.length & ~1;
                        if (evenLen > 0) {
                            out += Buf.from(left.buffer, left.byteOffset, evenLen).toString("utf16le");
                        }
                    } else {
                        out += Buf.from(left.buffer, left.byteOffset, left.byteLength).toString(enc);
                    }
                }
                return out;
            };

            return { StringDecoder: StringDecoder };
        })
        """, moduleName: "<node:string_decoder>")
        let fIdx = vm.pushTempRoot(factory)
        let mod = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [vm.tempRoot(at: bMark)])
        let mIdx = vm.pushTempRoot(mod)
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }
}

// MARK: - node:querystring

enum NodeQueryString {
    private static let cacheKey = "__ch_node_querystring_mod"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject { return existing }

        let mod = try vm.evaluate("""
        (function buildQueryString() {
            function escape(str) {
                return encodeURIComponent(String(str));
            }

            function unescape(str) {
                var s = String(str).replace(/\\+/g, " ");
                try {
                    return decodeURIComponent(s);
                } catch (_) {
                    // Fallback: decode valid %XX sequences without throwing on malformed percent escapes
                    return s.replace(/%[0-9a-fA-F]{2}/g, function(m) {
                        try { return decodeURIComponent(m); } catch (__) { return m; }
                    });
                }
            }

            function stringifyPrimitive(v) {
                if (typeof v === "string") return v;
                if (typeof v === "number") return isFinite(v) ? String(v) : "";
                if (typeof v === "bigint") return String(v);
                if (typeof v === "boolean") return v ? "true" : "false";
                return "";
            }

            function stringify(obj, sep, eq, options) {
                sep = sep || "&";
                eq = eq || "=";
                var encode = escape;
                if (options && typeof options.encodeURIComponent === "function") {
                    encode = options.encodeURIComponent;
                }
                if (obj === null || typeof obj !== "object") return "";
                var keys = Object.keys(obj);
                var parts = [];
                for (var i = 0; i < keys.length; i++) {
                    var k = keys[i];
                    var ks = encode(stringifyPrimitive(k)) + eq;
                    var v = obj[k];
                    if (Array.isArray(v)) {
                        for (var j = 0; j < v.length; j++) {
                            parts.push(ks + encode(stringifyPrimitive(v[j])));
                        }
                    } else {
                        parts.push(ks + encode(stringifyPrimitive(v)));
                    }
                }
                return parts.join(sep);
            }

            function parse(qs, sep, eq, options) {
                var out = Object.create(null);
                if (typeof qs !== "string" || qs.length === 0) return out;
                sep = sep || "&";
                eq = eq || "=";
                var decode = unescape;
                var maxKeys = 1000;
                if (options) {
                    if (typeof options.decodeURIComponent === "function") decode = options.decodeURIComponent;
                    if (typeof options.maxKeys === "number") maxKeys = options.maxKeys;
                }
                var pairs = qs.split(sep);
                var limit = (maxKeys > 0 && pairs.length > maxKeys) ? maxKeys : pairs.length;
                for (var i = 0; i < limit; i++) {
                    var pair = pairs[i];
                    if (pair.length === 0) continue;
                    var idx = pair.indexOf(eq);
                    var rawK, rawV;
                    if (idx >= 0) {
                        rawK = pair.slice(0, idx);
                        rawV = pair.slice(idx + eq.length);
                    } else {
                        rawK = pair;
                        rawV = "";
                    }
                    var k = decode(rawK);
                    var v = decode(rawV);
                    if (!Object.prototype.hasOwnProperty.call(out, k)) {
                        out[k] = v;
                    } else if (Array.isArray(out[k])) {
                        out[k].push(v);
                    } else {
                        out[k] = [out[k], v];
                    }
                }
                return out;
            }

            return {
                parse: parse,
                decode: parse,
                stringify: stringify,
                encode: stringify,
                escape: escape,
                unescape: unescape
            };
        })()
        """, moduleName: "<node:querystring>")
        let mark = vm.pushTempRoot(mod)
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
        return vm.tempRoot(at: mark)
    }
}
