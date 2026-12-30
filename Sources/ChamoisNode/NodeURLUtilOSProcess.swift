import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation

// MARK: - node:url

enum NodeURL {
    static func buildModule(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 10))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        // Ensure URL & URLSearchParams globals exist if installWebGlobals was not already called.
        var urlCtor = vm.getGlobal("URL")
        var uspCtor = vm.getGlobal("URLSearchParams")
        if !urlCtor.isObject && !vm.isCallable(urlCtor) {
            _ = try vm.installWebGlobals(options: .sandboxed)
            urlCtor = vm.getGlobal("URL")
            uspCtor = vm.getGlobal("URLSearchParams")
        }
        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.setProp(on: o(), name: "URL", value: urlCtor, vm: vm)
        try NodeHelper.setProp(on: o(), name: "URLSearchParams", value: uspCtor, vm: vm)
        try NodeHelper.defineMethod(on: o(), name: "fileURLToPath", length: 1, snapshotKey: "chamois.node.url.fileURLToPath", vm: vm, fileURLToPathFn)
        try NodeHelper.defineMethod(on: o(), name: "pathToFileURL", length: 1, snapshotKey: "chamois.node.url.pathToFileURL", vm: vm, pathToFileURLFn)
        try NodeHelper.defineMethod(on: o(), name: "format", length: 1, snapshotKey: "chamois.node.url.format", vm: vm, urlFormatFn)
        return vm.tempRoot(at: mark)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.url.fileURLToPath"] = fileURLToPathFn
        map["chamois.node.url.pathToFileURL"] = pathToFileURLFn
        map["chamois.node.url.format"] = urlFormatFn
    }

    private nonisolated(unsafe) static let fileURLToPathFn: NativeFunction = { vm, _, args in
        guard let first = args.first else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"path\" argument must be of type string or an instance of URL", ctorName: "TypeError")
        }
        let href: String
        if first.isString, let s = vm.readString(first) {
            href = s
        } else if first.isObject {
            let hVal = try vm.getPropertyThrowing(first, atomId: vm.internAtom("href"))
            guard hVal.isString, let s = vm.readString(hVal) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"path\" argument must be of type string or an instance of URL", ctorName: "TypeError")
            }
            href = s
        } else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"path\" argument must be of type string or an instance of URL", ctorName: "TypeError")
        }
        guard href.lowercased().hasPrefix("file://") else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_URL_SCHEME", message: "The URL must be of scheme file", ctorName: "TypeError")
        }
        guard let url = URL(string: href) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_URL", message: "Invalid URL: \(href)", ctorName: "TypeError")
        }
        return try vm.allocString(url.path)
    }

    private nonisolated(unsafe) static let pathToFileURLFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let rawPath = vm.readString(first) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"path\" argument must be of type string", ctorName: "TypeError")
        }
        let fileURL = URL(fileURLWithPath: rawPath).standardizedFileURL
        let hrefStr = fileURL.absoluteString
        var urlCtor = vm.getGlobal("URL")
        if !urlCtor.isObject && !vm.isCallable(urlCtor) {
            _ = try vm.installWebGlobals(options: .sandboxed)
            urlCtor = vm.getGlobal("URL")
        }
        let cMark = vm.pushTempRoot(urlCtor)
        defer { vm.popTempRoots(to: cMark) }
        let sVal = try vm.allocString(hrefStr)
        let sIdx = vm.pushTempRoot(sVal)
        return try [vm.tempRoot(at: sIdx)].withUnsafeBufferPointer { buf in
            try vm.constructValue(vm.tempRoot(at: cMark), args: buf)
        }
    }

    private nonisolated(unsafe) static let urlFormatFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return try vm.allocString("") }
        if first.isString { return first }
        if first.isObject {
            let mark = vm.pushTempRoot(first)
            defer { vm.popTempRoots(to: mark) }
            let href = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("href"))
            if href.isString { return href }
        }
        return try vm.allocString(try vm.toJSString(first))
    }
}

// MARK: - node:util

enum NodeUtil {
    private static let promisifyFactoryKey = "__ch_node_util_promisifyFactory"
    private static let callbackifyFactoryKey = "__ch_node_util_callbackifyFactory"
    private static let deepEqKey = "__ch_node_util_deepEq"
    private static let parseArgsKey = "__ch_node_util_parseArgs"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 20))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        var te = vm.getGlobal("TextEncoder")
        var td = vm.getGlobal("TextDecoder")
        if !te.isObject && !vm.isCallable(te) {
            _ = try vm.installWebGlobals(options: .sandboxed)
            te = vm.getGlobal("TextEncoder")
            td = vm.getGlobal("TextDecoder")
        }

        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.setProp(on: o(), name: "TextEncoder", value: te, vm: vm)
        try NodeHelper.setProp(on: o(), name: "TextDecoder", value: td, vm: vm)
        try NodeHelper.defineMethod(on: o(), name: "format", length: 1, snapshotKey: "chamois.node.util.format", vm: vm, utilFormatFn)
        try NodeHelper.defineMethod(on: o(), name: "inspect", length: 1, snapshotKey: "chamois.node.util.inspect", vm: vm, utilInspectFn)
        let promFn = try NodeHelper.defineMethod(on: o(), name: "promisify", length: 1, snapshotKey: "chamois.node.util.promisify", vm: vm, utilPromisifyFn)
        let pIdx = vm.pushTempRoot(promFn)
        let customSym = try NodeHelper.symbolFor("nodejs.util.promisify.custom", vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: pIdx), name: "custom", value: customSym, vm: vm)
        vm.popTempRoots(to: pIdx)

        try NodeHelper.defineMethod(on: o(), name: "callbackify", length: 1, snapshotKey: "chamois.node.util.callbackify", vm: vm, utilCallbackifyFn)
        try NodeHelper.defineMethod(on: o(), name: "inherits", length: 2, snapshotKey: "chamois.node.util.inherits", vm: vm, utilInheritsFn)
        try NodeHelper.defineMethod(on: o(), name: "deprecate", length: 2, snapshotKey: "chamois.node.util.deprecate", vm: vm, utilDeprecateFn)
        try NodeHelper.defineMethod(on: o(), name: "isDeepStrictEqual", length: 2, snapshotKey: "chamois.node.util.isDeepStrictEqual", vm: vm, utilIsDeepStrictEqualFn)
        try NodeHelper.defineMethod(on: o(), name: "stripVTControlCharacters", length: 1, snapshotKey: "chamois.node.util.stripVTControlCharacters", vm: vm, utilStripVTFn)
        try NodeHelper.defineMethod(on: o(), name: "styleText", length: 2, snapshotKey: "chamois.node.util.styleText", vm: vm, utilStyleTextFn)

        let parseArgsFn = try ensureParseArgsFn(on: vm)
        try NodeHelper.setProp(on: o(), name: "parseArgs", value: parseArgsFn, vm: vm)

        // util.types
        let typesObj = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
        let tIdx = vm.pushTempRoot(typesObj)
        let t = { vm.tempRoot(at: tIdx) }
        try NodeHelper.defineMethod(on: t(), name: "isArrayBuffer", length: 1, snapshotKey: "chamois.node.util.types.isArrayBuffer", vm: vm, typesIsArrayBufferFn)
        try NodeHelper.defineMethod(on: t(), name: "isTypedArray", length: 1, snapshotKey: "chamois.node.util.types.isTypedArray", vm: vm, typesIsTypedArrayFn)
        try NodeHelper.defineMethod(on: t(), name: "isUint8Array", length: 1, snapshotKey: "chamois.node.util.types.isUint8Array", vm: vm, typesIsUint8ArrayFn)
        try NodeHelper.defineMethod(on: t(), name: "isDataView", length: 1, snapshotKey: "chamois.node.util.types.isDataView", vm: vm, typesIsDataViewFn)
        try NodeHelper.defineMethod(on: t(), name: "isAnyArrayBuffer", length: 1, snapshotKey: "chamois.node.util.types.isAnyArrayBuffer", vm: vm, typesIsArrayBufferFn)
        try NodeHelper.defineMethod(on: t(), name: "isDate", length: 1, snapshotKey: "chamois.node.util.types.isDate", vm: vm, typesIsDateFn)
        try NodeHelper.defineMethod(on: t(), name: "isRegExp", length: 1, snapshotKey: "chamois.node.util.types.isRegExp", vm: vm, typesIsRegExpFn)
        try NodeHelper.defineMethod(on: t(), name: "isPromise", length: 1, snapshotKey: "chamois.node.util.types.isPromise", vm: vm, typesIsPromiseFn)
        try NodeHelper.defineMethod(on: t(), name: "isMap", length: 1, snapshotKey: "chamois.node.util.types.isMap", vm: vm, typesIsMapFn)
        try NodeHelper.defineMethod(on: t(), name: "isSet", length: 1, snapshotKey: "chamois.node.util.types.isSet", vm: vm, typesIsSetFn)
        try NodeHelper.defineMethod(on: t(), name: "isNativeError", length: 1, snapshotKey: "chamois.node.util.types.isNativeError", vm: vm, typesIsNativeErrorFn)
        try NodeHelper.setProp(on: o(), name: "types", value: vm.tempRoot(at: tIdx), vm: vm)
        return vm.tempRoot(at: mark)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.util.format"] = utilFormatFn
        map["chamois.node.util.inspect"] = utilInspectFn
        map["chamois.node.util.promisify"] = utilPromisifyFn
        map["chamois.node.util.callbackify"] = utilCallbackifyFn
        map["chamois.node.util.inherits"] = utilInheritsFn
        map["chamois.node.util.deprecate"] = utilDeprecateFn
        map["chamois.node.util.isDeepStrictEqual"] = utilIsDeepStrictEqualFn
        map["chamois.node.util.stripVTControlCharacters"] = utilStripVTFn
        map["chamois.node.util.styleText"] = utilStyleTextFn
        map["chamois.node.util.types.isArrayBuffer"] = typesIsArrayBufferFn
        map["chamois.node.util.types.isTypedArray"] = typesIsTypedArrayFn
        map["chamois.node.util.types.isUint8Array"] = typesIsUint8ArrayFn
        map["chamois.node.util.types.isDataView"] = typesIsDataViewFn
        map["chamois.node.util.types.isAnyArrayBuffer"] = typesIsArrayBufferFn
        map["chamois.node.util.types.isDate"] = typesIsDateFn
        map["chamois.node.util.types.isRegExp"] = typesIsRegExpFn
        map["chamois.node.util.types.isPromise"] = typesIsPromiseFn
        map["chamois.node.util.types.isMap"] = typesIsMapFn
        map["chamois.node.util.types.isSet"] = typesIsSetFn
        map["chamois.node.util.types.isNativeError"] = typesIsNativeErrorFn
    }

    private static func ensureCachedJSFn(on vm: JSVM, key: String, source: String, moduleName: String) throws -> JSValue {
        let existing = vm.getGlobal(key)
        if vm.isCallable(existing) { return existing }
        let fn = try vm.evaluate(source, moduleName: moduleName)
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: key, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
        return vm.tempRoot(at: mark)
    }

    static func ensureDeepStrictEqualFn(on vm: JSVM) throws -> JSValue {
        try ensureCachedJSFn(on: vm, key: deepEqKey, source: """
        (function deepEq(a, b, seen) {
            if (Object.is(a, b)) return true;
            if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
            if (Object.getPrototypeOf(a) !== Object.getPrototypeOf(b)) return false;
            if (a instanceof Date) return Object.is(a.getTime(), b.getTime());
            if (a instanceof RegExp) return a.source === b.source && a.flags === b.flags;
            if (a instanceof Number || a instanceof String || a instanceof Boolean) {
                if (!Object.is(a.valueOf(), b.valueOf())) return false;
            }
            if (a instanceof Error) {
                if (a.name !== b.name || a.message !== b.message) return false;
            }
            if (a instanceof ArrayBuffer && b instanceof ArrayBuffer) {
                if (a.byteLength !== b.byteLength) return false;
                var ba = new Uint8Array(a), bb = new Uint8Array(b);
                for (var i = 0; i < ba.length; i++) if (ba[i] !== bb[i]) return false;
                return true;
            }
            if (ArrayBuffer.isView(a) && ArrayBuffer.isView(b)) {
                if (a.byteLength !== b.byteLength) return false;
                var ua = new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
                var ub = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
                for (var i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
                return true;
            }
            if (!seen) seen = new Map();
            if (seen.get(a) === b) return true;
            seen.set(a, b);
            if (a instanceof Set) {
                if (a.size !== b.size) return false;
                var bArr = Array.from(b);
                var used = new Array(bArr.length);
                for (var item of a) {
                    if (b.has(item)) continue;
                    var matched = false;
                    for (var si = 0; si < bArr.length; si++) {
                        if (!used[si] && deepEq(item, bArr[si], seen)) {
                            used[si] = true;
                            matched = true;
                            break;
                        }
                    }
                    if (!matched) return false;
                }
                return true;
            }
            if (a instanceof Map) {
                if (a.size !== b.size) return false;
                for (var entry of a) {
                    if (!b.has(entry[0]) || !deepEq(entry[1], b.get(entry[0]), seen)) return false;
                }
                return true;
            }
            var ka = Object.keys(a), kb = Object.keys(b);
            if (ka.length !== kb.length) return false;
            for (var k = 0; k < ka.length; k++) {
                var key = ka[k];
                if (!Object.prototype.hasOwnProperty.call(b, key)) return false;
                if (!deepEq(a[key], b[key], seen)) return false;
            }
            var sa = Object.getOwnPropertySymbols(a).filter(function(s) { return Object.prototype.propertyIsEnumerable.call(a, s); });
            var sb = Object.getOwnPropertySymbols(b).filter(function(s) { return Object.prototype.propertyIsEnumerable.call(b, s); });
            if (sa.length !== sb.length) return false;
            for (var j = 0; j < sa.length; j++) {
                var sym = sa[j];
                if (!Object.prototype.propertyIsEnumerable.call(b, sym)) return false;
                if (!deepEq(a[sym], b[sym], seen)) return false;
            }
            return true;
        })
        """, moduleName: "<node:util:deepEq>")
    }

    private static func ensureParseArgsFn(on vm: JSVM) throws -> JSValue {
        try ensureCachedJSFn(on: vm, key: parseArgsKey, source: """
        (function parseArgs(config) {
            function makeErr(code, message, Ctor) {
                var e = new (Ctor || TypeError)(message);
                e.code = code;
                return e;
            }
            if (config === undefined) config = {};
            if (typeof config !== "object" || config === null) {
                throw makeErr("ERR_INVALID_ARG_TYPE", 'The "config" argument must be of type object', TypeError);
            }
            var args;
            if (config.args !== undefined) {
                if (!Array.isArray(config.args)) {
                    throw makeErr("ERR_INVALID_ARG_TYPE", 'The "config.args" property must be an instance of Array', TypeError);
                }
                args = config.args;
            } else if (typeof process !== "undefined" && Array.isArray(process.argv)) {
                args = process.argv.slice(2);
            } else {
                args = [];
            }
            var strict = config.strict !== undefined ? Boolean(config.strict) : true;
            var allowPositionals = config.allowPositionals !== undefined ? Boolean(config.allowPositionals) : !strict;
            var allowNegative = config.allowNegative !== undefined ? Boolean(config.allowNegative) : false;
            var returnTokens = config.tokens !== undefined ? Boolean(config.tokens) : false;
            var options = config.options !== undefined ? config.options : {};
            if (typeof options !== "object" || options === null) {
                throw makeErr("ERR_INVALID_ARG_TYPE", 'The "config.options" property must be of type object', TypeError);
            }

            var shortToLong = Object.create(null);
            var optKeys = Object.keys(options);
            for (var oi = 0; oi < optKeys.length; oi++) {
                var longName = optKeys[oi];
                var spec = options[longName];
                if (typeof spec !== "object" || spec === null) {
                    throw makeErr("ERR_INVALID_ARG_TYPE", 'options.' + longName + ' must be an object', TypeError);
                }
                if (spec.type !== "boolean" && spec.type !== "string") {
                    throw makeErr("ERR_INVALID_ARG_VALUE", 'options.' + longName + '.type must be "boolean" or "string"', TypeError);
                }
                if (spec.short !== undefined) {
                    if (typeof spec.short !== "string" || spec.short.length !== 1) {
                        throw makeErr("ERR_INVALID_ARG_VALUE", 'options.' + longName + '.short must be a single character', TypeError);
                    }
                    shortToLong[spec.short] = longName;
                }
            }

            var values = Object.create(null);
            var positionals = [];
            var tokens = [];

            function storeOption(name, val, rawName, index, inlineValue) {
                var spec = options[name];
                if (spec && spec.multiple) {
                    if (!Array.isArray(values[name])) values[name] = [];
                    values[name].push(val);
                } else {
                    values[name] = val;
                }
                if (returnTokens) {
                    var tok = { kind: "option", name: name, rawName: rawName, index: index, value: spec && spec.type === "string" ? val : undefined, inlineValue: inlineValue };
                    if (!spec) tok.value = typeof val === "string" ? val : undefined;
                    tokens.push(tok);
                }
            }

            var i = 0;
            while (i < args.length) {
                var arg = String(args[i]);
                if (arg === "--") {
                    if (returnTokens) tokens.push({ kind: "option-terminator", index: i });
                    i++;
                    while (i < args.length) {
                        if (!allowPositionals) {
                            throw makeErr("ERR_PARSE_ARGS_UNEXPECTED_POSITIONAL", "Unexpected argument '" + args[i] + "'. This command does not take positional arguments", TypeError);
                        }
                        positionals.push(String(args[i]));
                        if (returnTokens) tokens.push({ kind: "positional", index: i, value: String(args[i]) });
                        i++;
                    }
                    break;
                }
                if (arg.length > 2 && arg.charCodeAt(0) === 45 && arg.charCodeAt(1) === 45) {
                    var body = arg.slice(2);
                    var eqIdx = body.indexOf("=");
                    var hasInline = eqIdx !== -1;
                    var rawOpt = hasInline ? body.slice(0, eqIdx) : body;
                    var inlineVal = hasInline ? body.slice(eqIdx + 1) : undefined;
                    var rawName = "--" + rawOpt;

                    var isNegated = false;
                    var targetName = rawOpt;
                    if (allowNegative && !Object.prototype.hasOwnProperty.call(options, rawOpt) && rawOpt.indexOf("no-") === 0) {
                        var posName = rawOpt.slice(3);
                        if (Object.prototype.hasOwnProperty.call(options, posName) && options[posName].type === "boolean") {
                            isNegated = true;
                            targetName = posName;
                        }
                    }

                    var spec = Object.prototype.hasOwnProperty.call(options, targetName) ? options[targetName] : null;
                    if (!spec) {
                        if (strict) {
                            throw makeErr("ERR_PARSE_ARGS_UNKNOWN_OPTION", "Unknown option '" + rawName + "'", TypeError);
                        }
                        storeOption(targetName, hasInline ? inlineVal : true, rawName, i, hasInline ? true : undefined);
                        i++;
                        continue;
                    }
                    if (spec.type === "boolean") {
                        if (hasInline) {
                            if (strict) {
                                throw makeErr("ERR_PARSE_ARGS_INVALID_OPTION_VALUE", "Option '" + rawName + "' does not take an argument", TypeError);
                            }
                            storeOption(targetName, inlineVal, rawName, i, true);
                        } else {
                            storeOption(targetName, !isNegated, rawName, i, undefined);
                        }
                        i++;
                        continue;
                    }
                    // string option
                    if (hasInline) {
                        storeOption(targetName, inlineVal, rawName, i, true);
                        i++;
                        continue;
                    }
                    if (i + 1 >= args.length) {
                        throw makeErr("ERR_PARSE_ARGS_INVALID_OPTION_VALUE", "Option '" + rawName + " <value>' argument missing", TypeError);
                    }
                    var nextArg = String(args[i + 1]);
                    if (strict && nextArg.length > 1 && nextArg.charCodeAt(0) === 45 && nextArg !== "--") {
                        // Allow negative numbers like -1 only if non-strict? Node rejects option-like values unless inline; actually Node accepts nextArg directly for string options unless missing!
                    }
                    storeOption(targetName, nextArg, rawName, i, false);
                    i += 2;
                    continue;
                }
                if (arg.length >= 2 && arg.charCodeAt(0) === 45 && arg !== "-") {
                    var chars = arg.slice(1);
                    var consumedNext = false;
                    for (var ci = 0; ci < chars.length; ci++) {
                        var ch = chars[ci];
                        var sRaw = "-" + ch;
                        var longName = shortToLong[ch];
                        var sSpec = longName ? options[longName] : null;
                        if (!sSpec) {
                            if (strict) {
                                throw makeErr("ERR_PARSE_ARGS_UNKNOWN_OPTION", "Unknown option '" + sRaw + "'", TypeError);
                            }
                            storeOption(ch, true, sRaw, i, undefined);
                            continue;
                        }
                        if (sSpec.type === "boolean") {
                            storeOption(longName, true, sRaw, i, undefined);
                        } else {
                            var rest = chars.slice(ci + 1);
                            if (rest.length > 0) {
                                storeOption(longName, rest, sRaw, i, true);
                                break;
                            }
                            if (i + 1 >= args.length) {
                                throw makeErr("ERR_PARSE_ARGS_INVALID_OPTION_VALUE", "Option '" + sRaw + ", --" + longName + " <value>' argument missing", TypeError);
                            }
                            storeOption(longName, String(args[i + 1]), sRaw, i, false);
                            consumedNext = true;
                            break;
                        }
                    }
                    i += consumedNext ? 2 : 1;
                    continue;
                }
                if (!allowPositionals) {
                    throw makeErr("ERR_PARSE_ARGS_UNEXPECTED_POSITIONAL", "Unexpected argument '" + arg + "'. This command does not take positional arguments", TypeError);
                }
                positionals.push(arg);
                if (returnTokens) tokens.push({ kind: "positional", index: i, value: arg });
                i++;
            }

            // Apply defaults
            for (var di = 0; di < optKeys.length; di++) {
                var dName = optKeys[di];
                var dSpec = options[dName];
                if (dSpec.default !== undefined && values[dName] === undefined) {
                    if (dSpec.multiple) {
                        values[dName] = Array.isArray(dSpec.default) ? dSpec.default.slice() : [dSpec.default];
                    } else {
                        values[dName] = dSpec.default;
                    }
                }
            }

            if (returnTokens) {
                return { values: values, positionals: positionals, tokens: tokens };
            }
            return { values: values, positionals: positionals };
        })
        """, moduleName: "<node:util:parseArgs>")
    }

    private nonisolated(unsafe) static let utilFormatFn: NativeFunction = { vm, _, args in
        if args.isEmpty { return try vm.allocString("") }
        var roots: [Int] = []
        let mark = vm.pushTempRoot(args[0])
        roots.append(mark)
        for i in 1..<args.count { roots.append(vm.pushTempRoot(args[i])) }
        defer { vm.popTempRoots(to: mark) }

        let first = vm.tempRoot(at: roots[0])
        guard first.isString, let fmt = vm.readString(first) else {
            let parts = roots.map { vm.toDisplayString(vm.tempRoot(at: $0)) }
            return try vm.allocString(parts.joined(separator: " "))
        }
        var out = ""
        var argIdx = 1
        let chars = Array(fmt)
        var i = 0
        while i < chars.count {
            if chars[i] == "%" && i + 1 < chars.count {
                let spec = chars[i + 1]
                if spec == "%" {
                    out.append("%")
                    i += 2
                    continue
                }
                if argIdx < roots.count {
                    let v = vm.tempRoot(at: roots[argIdx])
                    switch spec {
                    case "s":
                        out.append(try vm.toJSString(v))
                        argIdx += 1; i += 2; continue
                    case "d":
                        out.append(vm.toDisplayString(.number(try vm.toNumberThrowing(v))))
                        argIdx += 1; i += 2; continue
                    case "i":
                        let n = try vm.toNumberThrowing(v)
                        out.append(n.isFinite ? vm.toDisplayString(.number(n.rounded(.towardZero))) : "NaN")
                        argIdx += 1; i += 2; continue
                    case "f":
                        out.append(vm.toDisplayString(.number(try vm.toNumberThrowing(v))))
                        argIdx += 1; i += 2; continue
                    case "j":
                        let jsonObj = vm.getGlobal("JSON")
                        let jIdx = vm.pushTempRoot(jsonObj)
                        let sFn = try vm.getPropertyThrowing(vm.tempRoot(at: jIdx), atomId: vm.internAtom("stringify"))
                        let sfIdx = vm.pushTempRoot(sFn)
                        if let res = try? vm.call(vm.tempRoot(at: sfIdx), thisVal: vm.tempRoot(at: jIdx), args: [vm.tempRoot(at: roots[argIdx])]),
                           let s = vm.readString(res) {
                            out.append(s)
                        } else {
                            out.append("[Circular]")
                        }
                        vm.popTempRoots(to: jIdx)
                        argIdx += 1; i += 2; continue
                    case "o", "O":
                        out.append(vm.toDisplayString(v))
                        argIdx += 1; i += 2; continue
                    default:
                        break
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        while argIdx < roots.count {
            if !out.isEmpty { out.append(" ") }
            out.append(vm.toDisplayString(vm.tempRoot(at: roots[argIdx])))
            argIdx += 1
        }
        return try vm.allocString(out)
    }

    private nonisolated(unsafe) static let utilInspectFn: NativeFunction = { vm, _, args in
        guard let v = args.first else { return try vm.allocString("undefined") }
        if v.isString, let s = vm.readString(v) {
            return try vm.allocString("'\(s)'")
        }
        return try vm.allocString(vm.toDisplayString(v))
    }

    private nonisolated(unsafe) static let utilPromisifyFn: NativeFunction = { vm, _, args in
        guard let fn = args.first, vm.isCallable(fn) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"original\" argument must be of type function", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        // Respect Symbol.for("nodejs.util.promisify.custom")
        let customSym = try NodeHelper.symbolFor("nodejs.util.promisify.custom", vm: vm)
        let customKey = try vm.toPropertyKey(customSym)
        let customVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(customKey))
        if !customVal.isUndefined {
            guard vm.isCallable(customVal) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"util.promisify.custom\" property must be of type function", ctorName: "TypeError")
            }
            return customVal
        }
        let wrapperFactory = try ensureCachedJSFn(on: vm, key: promisifyFactoryKey, source: """
        (function(orig) {
            return function promisified() {
                var self = this;
                var callArgs = Array.prototype.slice.call(arguments);
                return new Promise(function(resolve, reject) {
                    callArgs.push(function(err, val) {
                        if (err) reject(err);
                        else resolve(val);
                    });
                    try { orig.apply(self, callArgs); } catch (e) { reject(e); }
                });
            };
        })
        """, moduleName: "<node:util:promisify>")
        let wfIdx = vm.pushTempRoot(wrapperFactory)
        return try vm.call(vm.tempRoot(at: wfIdx), thisVal: .undefined, args: [vm.tempRoot(at: mark)])
    }

    private nonisolated(unsafe) static let utilCallbackifyFn: NativeFunction = { vm, _, args in
        guard let fn = args.first, vm.isCallable(fn) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"original\" argument must be of type function", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        let wrapperFactory = try ensureCachedJSFn(on: vm, key: callbackifyFactoryKey, source: """
        (function(orig) {
            return function callbackified() {
                var cb = arguments[arguments.length - 1];
                if (typeof cb !== "function") throw new TypeError("The last argument must be of type function");
                var callArgs = Array.prototype.slice.call(arguments, 0, arguments.length - 1);
                Promise.resolve(orig.apply(this, callArgs)).then(
                    function(val) { cb(null, val); },
                    function(err) { cb(err || new Error("Promise rejected")); }
                );
            };
        })
        """, moduleName: "<node:util:callbackify>")
        let wfIdx = vm.pushTempRoot(wrapperFactory)
        return try vm.call(vm.tempRoot(at: wfIdx), thisVal: .undefined, args: [vm.tempRoot(at: mark)])
    }

    private nonisolated(unsafe) static let utilInheritsFn: NativeFunction = { vm, _, args in
        guard args.count >= 2, vm.isCallable(args[0]), vm.isCallable(args[1]) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "ctor and superCtor must be functions", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(args[0])
        let sIdx = vm.pushTempRoot(args[1])
        defer { vm.popTempRoots(to: mark) }
        let ctorProto = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("prototype"))
        let cpIdx = vm.pushTempRoot(ctorProto)
        let superProto = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: vm.internAtom("prototype"))
        let spIdx = vm.pushTempRoot(superProto)
        try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "super_", value: vm.tempRoot(at: sIdx), vm: vm)
        _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: cpIdx), vm.tempRoot(at: spIdx))
        return .undefined
    }

    private nonisolated(unsafe) static let utilDeprecateFn: NativeFunction = { _, _, args in
        args.first ?? .undefined
    }

    private nonisolated(unsafe) static let utilIsDeepStrictEqualFn: NativeFunction = { vm, _, args in
        let a = args.count >= 1 ? args[0] : .undefined
        let b = args.count >= 2 ? args[1] : .undefined
        let mark = vm.pushTempRoot(a)
        let bIdx = vm.pushTempRoot(b)
        defer { vm.popTempRoots(to: mark) }
        let eqFn = try ensureDeepStrictEqualFn(on: vm)
        let eqIdx = vm.pushTempRoot(eqFn)
        return try vm.call(vm.tempRoot(at: eqIdx), thisVal: .undefined, args: [vm.tempRoot(at: mark), vm.tempRoot(at: bIdx)])
    }

    private nonisolated(unsafe) static let utilStripVTFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let str = vm.readString(first) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"str\" argument must be of type string", ctorName: "TypeError")
        }
        let scalars = Array(str.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            let u = scalars[i].value
            if u == 0x1B && i + 1 < scalars.count {
                let next = scalars[i + 1].value
                if next == 0x5B { // CSI: ESC [
                    i += 2
                    while i < scalars.count && (scalars[i].value >= 0x30 && scalars[i].value <= 0x3F) { i += 1 }
                    while i < scalars.count && (scalars[i].value >= 0x20 && scalars[i].value <= 0x2F) { i += 1 }
                    if i < scalars.count && (scalars[i].value >= 0x40 && scalars[i].value <= 0x7E) { i += 1 }
                    continue
                } else if next == 0x5D { // OSC: ESC ] ... (BEL | ST)
                    i += 2
                    while i < scalars.count {
                        if scalars[i].value == 0x07 { i += 1; break }
                        if scalars[i].value == 0x1B && i + 1 < scalars.count && scalars[i + 1].value == 0x5C {
                            i += 2; break
                        }
                        i += 1
                    }
                    continue
                } else if next == 0x50 || next == 0x58 || next == 0x5E || next == 0x5F { // DCS/SOS/PM/APC ... ST
                    i += 2
                    while i < scalars.count {
                        if scalars[i].value == 0x1B && i + 1 < scalars.count && scalars[i + 1].value == 0x5C {
                            i += 2; break
                        }
                        i += 1
                    }
                    continue
                } else if next >= 0x20 && next <= 0x2F {
                    i += 2
                    while i < scalars.count && scalars[i].value >= 0x20 && scalars[i].value <= 0x2F { i += 1 }
                    if i < scalars.count && scalars[i].value >= 0x30 && scalars[i].value <= 0x7E { i += 1 }
                    continue
                } else if next >= 0x40 && next <= 0x5F {
                    i += 2
                    continue
                }
            } else if u == 0x9B { // 8-bit C1 CSI
                i += 1
                while i < scalars.count && (scalars[i].value >= 0x30 && scalars[i].value <= 0x3F) { i += 1 }
                while i < scalars.count && (scalars[i].value >= 0x20 && scalars[i].value <= 0x2F) { i += 1 }
                if i < scalars.count && (scalars[i].value >= 0x40 && scalars[i].value <= 0x7E) { i += 1 }
                continue
            }
            out.append(scalars[i])
            i += 1
        }
        return try vm.allocString(String(out))
    }

    private static let ansiStyleCodes: [String: (Int, Int)] = [
        "reset": (0, 0), "bold": (1, 22), "dim": (2, 22), "italic": (3, 23),
        "underline": (4, 24), "blink": (5, 25), "inverse": (7, 27), "hidden": (8, 28),
        "strikethrough": (9, 29), "doubleunderline": (21, 24), "framed": (51, 54), "overlined": (53, 55),
        "black": (30, 39), "red": (31, 39), "green": (32, 39), "yellow": (33, 39),
        "blue": (34, 39), "magenta": (35, 39), "cyan": (36, 39), "white": (37, 39),
        "gray": (90, 39), "grey": (90, 39), "blackBright": (90, 39), "redBright": (91, 39),
        "greenBright": (92, 39), "yellowBright": (93, 39), "blueBright": (94, 39),
        "magentaBright": (95, 39), "cyanBright": (96, 39), "whiteBright": (97, 39),
        "bgBlack": (40, 49), "bgRed": (41, 49), "bgGreen": (42, 49), "bgYellow": (43, 49),
        "bgBlue": (44, 49), "bgMagenta": (45, 49), "bgCyan": (46, 49), "bgWhite": (47, 49),
        "bgGray": (100, 49), "bgGrey": (100, 49), "bgBlackBright": (100, 49), "bgRedBright": (101, 49),
        "bgGreenBright": (102, 49), "bgYellowBright": (103, 49), "bgBlueBright": (104, 49),
        "bgMagentaBright": (105, 49), "bgCyanBright": (106, 49), "bgWhiteBright": (107, 49),
    ]

    private nonisolated(unsafe) static let utilStyleTextFn: NativeFunction = { vm, _, args in
        guard args.count >= 2 else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"format\" and \"text\" arguments are required", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(args[0])
        let textIdx = vm.pushTempRoot(args[1])
        let optIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let textVal = vm.tempRoot(at: textIdx)
        guard textVal.isString, let text = vm.readString(textVal) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"text\" argument must be of type string", ctorName: "TypeError")
        }

        // Collect format list
        var formats: [String] = []
        let fmtVal = vm.tempRoot(at: mark)
        if fmtVal.isString, let s = vm.readString(fmtVal) {
            formats.append(s)
        } else if fmtVal.isObject {
            let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("length"))
            if let lenNum = lenVal.asNumber, lenNum.isFinite, lenNum >= 0 {
                let n = Int(lenNum)
                for i in 0..<n {
                    let elem = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(String(i)))
                    guard elem.isString, let fs = vm.readString(elem) else {
                        try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"format\" array elements must be of type string", ctorName: "TypeError")
                    }
                    formats.append(fs)
                }
            } else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"format\" argument must be a string or an array of strings", ctorName: "TypeError")
            }
        } else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"format\" argument must be a string or an array of strings", ctorName: "TypeError")
        }

        // Validate format names eagerly (matches Node.js even when stream does not support color)
        var pairs: [(Int, Int)] = []
        pairs.reserveCapacity(formats.count)
        for name in formats {
            guard let pair = ansiStyleCodes[name] else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_VALUE", message: "The argument 'format' must be a valid format. Received '\(name)'", ctorName: "TypeError")
            }
            pairs.append(pair)
        }

        var validateStream = true
        var streamVal: JSValue = .undefined
        let optVal = vm.tempRoot(at: optIdx)
        if optVal.isObject {
            let vs = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("validateStream"))
            if !vs.isUndefined { validateStream = vm.isTruthy(vs) }
            streamVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("stream"))
        }

        if validateStream {
            let sIdx = vm.pushTempRoot(streamVal)
            var targetStream = vm.tempRoot(at: sIdx)
            if targetStream.isUndefined {
                let proc = vm.getGlobal("process")
                if proc.isObject {
                    let pIdx = vm.pushTempRoot(proc)
                    targetStream = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("stdout"))
                }
            }
            let shouldColor = try NodeProcess.streamSupportsColors(stream: targetStream, envOverride: nil, vm: vm)
            if !shouldColor {
                return try vm.allocString(text)
            }
        }

        var result = text
        for (openCode, closeCode) in pairs.reversed() {
            result = "\u{001B}[\(openCode)m\(result)\u{001B}[\(closeCode)m"
        }
        return try vm.allocString(result)
    }

    private static func cellKind(_ val: JSValue?, vm: JSVM) -> UInt32? {
        guard let val, val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        return UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
    }

    private static func checkInstanceOf(_ val: JSValue?, ctorName: String, vm: JSVM) -> Bool {
        guard let val, val.isObject else { return false }
        let mark = vm.pushTempRoot(val)
        defer { vm.popTempRoots(to: mark) }
        let ctor = vm.getGlobal(ctorName)
        guard ctor.isObject || vm.isCallable(ctor) else { return false }
        let cIdx = vm.pushTempRoot(ctor)
        guard let proto = try? vm.getPropertyThrowing(vm.tempRoot(at: cIdx), atomId: vm.internAtom("prototype")),
              proto.isObject else { return false }
        let pIdx = vm.pushTempRoot(proto)
        var cur = (try? vm.getPrototypeOfThrowing(vm.tempRoot(at: mark))) ?? .null
        var hops = 0
        while cur.isObject && hops < 32 {
            if cur == vm.tempRoot(at: pIdx) { return true }
            let kIdx = vm.pushTempRoot(cur)
            cur = (try? vm.getPrototypeOfThrowing(vm.tempRoot(at: kIdx))) ?? .null
            vm.popTempRoots(to: kIdx)
            hops += 1
        }
        return false
    }

    private nonisolated(unsafe) static let typesIsArrayBufferFn: NativeFunction = { vm, _, args in
        .bool(cellKind(args.first, vm: vm) == CH_CELL_ARRAY_BUFFER)
    }
    private nonisolated(unsafe) static let typesIsTypedArrayFn: NativeFunction = { vm, _, args in
        .bool(cellKind(args.first, vm: vm) == CH_CELL_TYPED_ARRAY)
    }
    private nonisolated(unsafe) static let typesIsUint8ArrayFn: NativeFunction = { vm, _, args in
        guard let v = args.first, v.isObject, let ptr = v.asPtr, !ptr.isNull else { return .bool(false) }
        let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return .bool(UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY && UInt32(hdr.aux) == CH_TA_UINT8)
    }
    private nonisolated(unsafe) static let typesIsDataViewFn: NativeFunction = { vm, _, args in
        .bool(cellKind(args.first, vm: vm) == CH_CELL_DATA_VIEW)
    }
    private nonisolated(unsafe) static let typesIsDateFn: NativeFunction = { vm, _, args in
        .bool(checkInstanceOf(args.first, ctorName: "Date", vm: vm))
    }
    private nonisolated(unsafe) static let typesIsRegExpFn: NativeFunction = { vm, _, args in
        .bool(checkInstanceOf(args.first, ctorName: "RegExp", vm: vm))
    }
    private nonisolated(unsafe) static let typesIsPromiseFn: NativeFunction = { vm, _, args in
        .bool(checkInstanceOf(args.first, ctorName: "Promise", vm: vm))
    }
    private nonisolated(unsafe) static let typesIsMapFn: NativeFunction = { vm, _, args in
        .bool(checkInstanceOf(args.first, ctorName: "Map", vm: vm))
    }
    private nonisolated(unsafe) static let typesIsSetFn: NativeFunction = { vm, _, args in
        .bool(checkInstanceOf(args.first, ctorName: "Set", vm: vm))
    }
    private nonisolated(unsafe) static let typesIsNativeErrorFn: NativeFunction = { vm, _, args in
        .bool(checkInstanceOf(args.first, ctorName: "Error", vm: vm))
    }
}

// MARK: - node:os

enum NodeOS {
    static var nodePlatform: String {
        #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        return "darwin"
        #elseif os(Android)
        return "android"
        #elseif os(Linux)
        return "linux"
        #elseif os(Windows)
        return "win32"
        #else
        return "unknown"
        #endif
    }

    static var nodeArch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x64"
        #elseif arch(arm)
        return "arm"
        #elseif arch(i386)
        return "ia32"
        #else
        return "unknown"
        #endif
    }

    static var eol: String {
        #if os(Windows)
        return "\r\n"
        #else
        return "\n"
        #endif
    }

    static var devNull: String {
        #if os(Windows)
        return "\\\\.\\nul"
        #else
        return "/dev/null"
        #endif
    }

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.setStringProp(on: o(), name: "EOL", value: eol, vm: vm)
        try NodeHelper.setStringProp(on: o(), name: "devNull", value: devNull, vm: vm)
        try NodeHelper.defineMethod(on: o(), name: "platform", length: 0, snapshotKey: "chamois.node.os.platform", vm: vm, osPlatformFn)
        try NodeHelper.defineMethod(on: o(), name: "arch", length: 0, snapshotKey: "chamois.node.os.arch", vm: vm, osArchFn)
        try NodeHelper.defineMethod(on: o(), name: "type", length: 0, snapshotKey: "chamois.node.os.type", vm: vm, osTypeFn)
        try NodeHelper.defineMethod(on: o(), name: "release", length: 0, snapshotKey: "chamois.node.os.release", vm: vm, osReleaseFn)
        try NodeHelper.defineMethod(on: o(), name: "tmpdir", length: 0, snapshotKey: "chamois.node.os.tmpdir", vm: vm, osTmpdirFn)
        try NodeHelper.defineMethod(on: o(), name: "homedir", length: 0, snapshotKey: "chamois.node.os.homedir", vm: vm, osHomedirFn)
        try NodeHelper.defineMethod(on: o(), name: "hostname", length: 0, snapshotKey: "chamois.node.os.hostname", vm: vm, osHostnameFn)
        try NodeHelper.defineMethod(on: o(), name: "cpus", length: 0, snapshotKey: "chamois.node.os.cpus", vm: vm, osCpusFn)
        try NodeHelper.defineMethod(on: o(), name: "endianness", length: 0, snapshotKey: "chamois.node.os.endianness", vm: vm, osEndiannessFn)
        try NodeHelper.defineMethod(on: o(), name: "availableParallelism", length: 0, snapshotKey: "chamois.node.os.availableParallelism", vm: vm, osParallelismFn)
        return vm.tempRoot(at: mark)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.os.platform"] = osPlatformFn
        map["chamois.node.os.arch"] = osArchFn
        map["chamois.node.os.type"] = osTypeFn
        map["chamois.node.os.release"] = osReleaseFn
        map["chamois.node.os.tmpdir"] = osTmpdirFn
        map["chamois.node.os.homedir"] = osHomedirFn
        map["chamois.node.os.hostname"] = osHostnameFn
        map["chamois.node.os.cpus"] = osCpusFn
        map["chamois.node.os.endianness"] = osEndiannessFn
        map["chamois.node.os.availableParallelism"] = osParallelismFn
    }

    private nonisolated(unsafe) static let osPlatformFn: NativeFunction = { vm, _, _ in
        try vm.allocString(nodePlatform)
    }
    private nonisolated(unsafe) static let osArchFn: NativeFunction = { vm, _, _ in
        try vm.allocString(nodeArch)
    }
    private nonisolated(unsafe) static let osTypeFn: NativeFunction = { vm, _, _ in
        #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        return try vm.allocString("Darwin")
        #elseif os(Linux) || os(Android)
        return try vm.allocString("Linux")
        #elseif os(Windows)
        return try vm.allocString("Windows_NT")
        #else
        return try vm.allocString("Unknown")
        #endif
    }
    private nonisolated(unsafe) static let osReleaseFn: NativeFunction = { vm, _, _ in
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return try vm.allocString("\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
    }
    private nonisolated(unsafe) static let osTmpdirFn: NativeFunction = { vm, _, _ in
        var path = NSTemporaryDirectory()
        while path.count > 1 && (path.hasSuffix("/") || path.hasSuffix("\\")) {
            path.removeLast()
        }
        return try vm.allocString(path)
    }
    private nonisolated(unsafe) static let osHomedirFn: NativeFunction = { vm, _, _ in
        let env = ProcessInfo.processInfo.environment
        #if os(Windows)
        let home = env["USERPROFILE"] ?? ((env["HOMEDRIVE"] ?? "") + (env["HOMEPATH"] ?? ""))
        #else
        let home = env["HOME"] ?? NSHomeDirectory()
        #endif
        return try vm.allocString(home)
    }
    private nonisolated(unsafe) static let osHostnameFn: NativeFunction = { vm, _, _ in
        var buf = [CChar](repeating: 0, count: 256)
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            Int(ch_hostname(ptr.baseAddress!, ptr.count))
        }
        guard n > 0 else { return try vm.allocString("localhost") }
        let name = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return try vm.allocString(name)
    }
    private nonisolated(unsafe) static let osCpusFn: NativeFunction = { vm, _, _ in
        let count = Int(max(1, ch_cpu_count()))
        let arr = try vm.allocSVArray(capacity: count)
        let mark = vm.pushTempRoot(arr)
        defer { vm.popTempRoots(to: mark) }
        for _ in 0..<count {
            let item = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let iIdx = vm.pushTempRoot(item)
            try NodeHelper.setStringProp(on: vm.tempRoot(at: iIdx), name: "model", value: nodeArch, vm: vm)
            try NodeHelper.setProp(on: vm.tempRoot(at: iIdx), name: "speed", value: .number(0), vm: vm)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: vm.tempRoot(at: iIdx))
            vm.popTempRoots(to: iIdx)
        }
        return vm.tempRoot(at: mark)
    }
    private nonisolated(unsafe) static let osEndiannessFn: NativeFunction = { vm, _, _ in
        try vm.allocString(ch_is_little_endian() != 0 ? "LE" : "BE")
    }
    private nonisolated(unsafe) static let osParallelismFn: NativeFunction = { _, _, _ in
        .number(Double(max(1, ch_cpu_count())))
    }
}

// MARK: - node:process

private let nodeProcessStartNs: UInt64 = ch_monotonic_ns()

enum NodeProcess {
    static let internalObjName = "__ch_node_process"
    /// The plain object that becomes `process` when the global is lazy.
    private static let pendingObjName = "__ch_node_process_pending"
    private static let stdinAsyncIterKey = "__ch_node_process_stdinAsyncIter"

    /// Keeps `process` (or a new object) for the first call of `ensureInstalled`.
    static func prepareLazily(on vm: JSVM, process: JSValue) throws {
        let object = process.isObject ? process : .object(try vm.allocObjectCell(inlineCap: 24))
        try vm.defineBuiltin(.object(vm.globalObject), name: pendingObjName, value: object, attrs: .builtinMeta)
    }

    @discardableResult
    static func ensureInstalled(
        on vm: JSVM,
        options: NodeBuiltinsOptions,
        installGlobal: Bool
    ) throws -> JSValue {
        let existing = vm.getGlobal(internalObjName)
        if existing.isObject {
            if installGlobal {
                let mark = vm.pushTempRoot(existing)
                defer { vm.popTempRoots(to: mark) }
                try vm.setGlobal("process", vm.tempRoot(at: mark))
            }
            return existing
        }

        // Ensure EventEmitter exists so `process`, `stdin`, `stdout`, `stderr` inherit from EventEmitter.prototype.
        let eeCtor = try NodeEvents.ensureEventEmitter(on: vm)
        let eeMark = vm.pushTempRoot(eeCtor)
        let eeProto = try vm.getPropertyThrowing(vm.tempRoot(at: eeMark), atomId: vm.internAtom("prototype"))
        let eeProtoIdx = vm.pushTempRoot(eeProto)

        // Reuse any existing globalThis.process (e.g. created by CLI) or allocate a fresh one. A lazy global has its
        // own object: a read of `process` here would call this function again, or find a variable of the program.
        let pending = vm.getGlobal(pendingObjName)
        let existingGlobal = pending.isObject ? pending : vm.getGlobal("process")
        let procObj: JSValue
        if existingGlobal.isObject {
            procObj = existingGlobal
        } else {
            procObj = JSValue.object(try vm.allocObjectCell(inlineCap: 24))
        }
        let mark = vm.pushTempRoot(procObj)
        defer { vm.popTempRoots(to: eeMark) }

        let p = { vm.tempRoot(at: mark) }
        _ = try vm.setPrototypeOfThrowing(p(), vm.tempRoot(at: eeProtoIdx))
        let existingEvents = try vm.getPropertyThrowing(p(), atomId: vm.internAtom("_events"))
        if !existingEvents.isObject {
            let evMap = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
            try NodeHelper.setProp(on: p(), name: "_events", value: evMap, vm: vm)
        }

        let execPath = ChamoisPlatform.currentExecutablePath() ?? (CommandLine.arguments.first ?? "chamois")
        let argvList = options.argv ?? [execPath]

        // argv (preserve if already set on existing global process and options.argv is nil)
        let curArgv = try vm.getPropertyThrowing(p(), atomId: vm.internAtom("argv"))
        if options.argv != nil || !curArgv.isObject {
            let argvArr = try vm.allocSVArray(capacity: argvList.count)
            let aIdx = vm.pushTempRoot(argvArr)
            for a in argvList {
                let s = try vm.allocString(a)
                let sIdx = vm.pushTempRoot(s)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: vm.tempRoot(at: sIdx))
                vm.popTempRoots(to: sIdx)
            }
            try NodeHelper.setProp(on: p(), name: "argv", value: vm.tempRoot(at: aIdx), vm: vm)
            vm.popTempRoots(to: aIdx)
        }
        try NodeHelper.setStringProp(on: p(), name: "argv0", value: argvList.first ?? "chamois", vm: vm)
        try NodeHelper.setStringProp(on: p(), name: "execPath", value: execPath, vm: vm)

        // env (the object of a lazy `process` can have a lazy `env`, which a read would make)
        let keepsLazyEnv = pending.isObject && vm.hasPropertyIn(p(), key: "env")
        let curEnv = keepsLazyEnv ? p() : try vm.getPropertyThrowing(p(), atomId: vm.internAtom("env"))
        if options.env != nil || !curEnv.isObject {
            let envSource = options.env ?? ProcessInfo.processInfo.environment
            let envObj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
            let eIdx = vm.pushTempRoot(envObj)
            for (k, v) in envSource {
                let vs = try vm.allocString(v)
                let vIdx = vm.pushTempRoot(vs)
                try vm.setProperty(vm.tempRoot(at: eIdx), atomId: vm.internAtom(k), value: vm.tempRoot(at: vIdx))
                vm.popTempRoots(to: vIdx)
            }
            try NodeHelper.setProp(on: p(), name: "env", value: vm.tempRoot(at: eIdx), vm: vm)
            vm.popTempRoots(to: eIdx)
        }

        try NodeHelper.setStringProp(on: p(), name: "platform", value: NodeOS.nodePlatform, vm: vm)
        try NodeHelper.setStringProp(on: p(), name: "arch", value: NodeOS.nodeArch, vm: vm)
        try NodeHelper.setStringProp(on: p(), name: "version", value: "v22.0.0", vm: vm)
        try NodeHelper.setProp(on: p(), name: "pid", value: .number(Double(ch_getpid())), vm: vm)
        try NodeHelper.setProp(on: p(), name: "exitCode", value: .undefined, vm: vm)

        let versionsObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        let verIdx = vm.pushTempRoot(versionsObj)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: verIdx), name: "node", value: "22.0.0", vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: verIdx), name: "chamois", value: "0.6.0", vm: vm)
        try NodeHelper.setProp(on: p(), name: "versions", value: vm.tempRoot(at: verIdx), vm: vm)
        vm.popTempRoots(to: verIdx)

        try NodeHelper.defineMethod(on: p(), name: "cwd", length: 0, snapshotKey: "chamois.node.process.cwd", vm: vm, processCwdFn)
        try NodeHelper.defineMethod(on: p(), name: "chdir", length: 1, snapshotKey: "chamois.node.process.chdir", vm: vm, processChdirFn)
        try NodeHelper.defineMethod(
            on: p(),
            name: "exit",
            length: 1,
            snapshotKey: "chamois.node.process.exit",
            vm: vm,
            options.allowProcessExit ? processExitHardFn : processExitSoftFn
        )
        try NodeHelper.defineMethod(on: p(), name: "nextTick", length: 1, snapshotKey: "chamois.node.process.nextTick", vm: vm, processNextTickFn)
        try NodeHelper.defineMethod(on: p(), name: "emitWarning", length: 1, snapshotKey: "chamois.node.process.emitWarning", vm: vm, processEmitWarningFn)
        try NodeHelper.defineMethod(on: p(), name: "uptime", length: 0, snapshotKey: "chamois.node.process.uptime", vm: vm, processUptimeFn)
        try NodeHelper.defineMethod(on: p(), name: "kill", length: 2, snapshotKey: "chamois.node.process.kill", vm: vm, processKillFn)

        // memoryUsage + memoryUsage.rss
        let memFn = try NodeHelper.defineMethod(on: p(), name: "memoryUsage", length: 0, snapshotKey: "chamois.node.process.memoryUsage", vm: vm, processMemoryUsageFn)
        let memIdx = vm.pushTempRoot(memFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: memIdx), name: "rss", length: 0, snapshotKey: "chamois.node.process.memoryUsage.rss", vm: vm, processMemoryUsageRssFn)
        vm.popTempRoots(to: memIdx)

        // hrtime + hrtime.bigint
        let hrFn = try NodeHelper.defineMethod(on: p(), name: "hrtime", length: 1, snapshotKey: "chamois.node.process.hrtime", vm: vm, processHrtimeFn)
        let hrIdx = vm.pushTempRoot(hrFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: hrIdx), name: "bigint", length: 0, snapshotKey: "chamois.node.process.hrtime.bigint", vm: vm, processHrtimeBigIntFn)
        vm.popTempRoots(to: hrIdx)

        // stdout / stderr writable stream objects with live TTY getters
        let stdoutObj = try buildStdWriteStream(fd: 1, eeProtoIdx: eeProtoIdx, vm: vm)
        try NodeHelper.setProp(on: p(), name: "stdout", value: stdoutObj, vm: vm)

        let stderrObj = try buildStdWriteStream(fd: 2, eeProtoIdx: eeProtoIdx, vm: vm)
        try NodeHelper.setProp(on: p(), name: "stderr", value: stderrObj, vm: vm)

        // stdin readable stream object (EventEmitter + sync read + async resume/Symbol.asyncIterator)
        let stdinObj = try buildStdinStream(eeProtoIdx: eeProtoIdx, vm: vm)
        try NodeHelper.setProp(on: p(), name: "stdin", value: stdinObj, vm: vm)

        try vm.defineBuiltin(.object(vm.globalObject), name: internalObjName, value: p(), attrs: .builtinMethod)
        if installGlobal {
            try vm.setGlobal("process", p())
        }
        return p()
    }

    private static func buildStdWriteStream(fd: Int32, eeProtoIdx: Int, vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 12, proto: vm.tempRoot(at: eeProtoIdx).asPtr))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }
        let s = { vm.tempRoot(at: mark) }
        let evMap = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
        try NodeHelper.setProp(on: s(), name: "_events", value: evMap, vm: vm)
        try NodeHelper.setProp(on: s(), name: "fd", value: .number(Double(fd)), vm: vm)
        try NodeHelper.defineGetter(on: s(), name: "isTTY", snapshotKey: "chamois.node.process.stream.getIsTTY", vm: vm, streamGetIsTTYFn)
        try NodeHelper.defineGetter(on: s(), name: "columns", snapshotKey: "chamois.node.process.stream.getColumns", vm: vm, streamGetColumnsFn)
        try NodeHelper.defineGetter(on: s(), name: "rows", snapshotKey: "chamois.node.process.stream.getRows", vm: vm, streamGetRowsFn)
        try NodeHelper.defineMethod(on: s(), name: "getWindowSize", length: 0, snapshotKey: "chamois.node.process.stream.getWindowSize", vm: vm, streamGetWindowSizeFn)
        try NodeHelper.defineMethod(on: s(), name: "hasColors", length: 2, snapshotKey: "chamois.node.process.stream.hasColors", vm: vm, streamHasColorsFn)
        try NodeHelper.defineMethod(on: s(), name: "write", length: 1, snapshotKey: fd == 1 ? "chamois.node.process.stdout.write" : "chamois.node.process.stderr.write", vm: vm, fd == 1 ? processStdoutWriteFn : processStderrWriteFn)
        try NodeHelper.defineMethod(on: s(), name: "end", length: 1, snapshotKey: "chamois.node.process.stream.end", vm: vm, streamEndFn)
        return s()
    }

    private static func buildStdinStream(eeProtoIdx: Int, vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 16, proto: vm.tempRoot(at: eeProtoIdx).asPtr))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }
        let s = { vm.tempRoot(at: mark) }
        let evMap = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
        try NodeHelper.setProp(on: s(), name: "_events", value: evMap, vm: vm)
        try NodeHelper.setProp(on: s(), name: "fd", value: .number(0), vm: vm)
        try NodeHelper.setProp(on: s(), name: "_encoding", value: .null, vm: vm)
        try NodeHelper.setProp(on: s(), name: "_paused", value: .bool(true), vm: vm)
        try NodeHelper.setProp(on: s(), name: "_ended", value: .bool(false), vm: vm)
        try NodeHelper.setProp(on: s(), name: "_reading", value: .bool(false), vm: vm)
        try NodeHelper.defineGetter(on: s(), name: "isTTY", snapshotKey: "chamois.node.process.stream.getIsTTY", vm: vm, streamGetIsTTYFn)
        try NodeHelper.defineMethod(on: s(), name: "setEncoding", length: 1, snapshotKey: "chamois.node.process.stdin.setEncoding", vm: vm, stdinSetEncodingFn)
        try NodeHelper.defineMethod(on: s(), name: "isPaused", length: 0, snapshotKey: "chamois.node.process.stdin.isPaused", vm: vm, stdinIsPausedFn)
        try NodeHelper.defineMethod(on: s(), name: "pause", length: 0, snapshotKey: "chamois.node.process.stdin.pause", vm: vm, stdinPauseFn)
        try NodeHelper.defineMethod(on: s(), name: "resume", length: 0, snapshotKey: "chamois.node.process.stdin.resume", vm: vm, stdinResumeFn)
        try NodeHelper.defineMethod(on: s(), name: "read", length: 1, snapshotKey: "chamois.node.process.stdin.read", vm: vm, stdinReadFn)
        try NodeHelper.defineMethod(on: s(), name: "on", length: 2, snapshotKey: "chamois.node.process.stdin.on", vm: vm, stdinOnFn)
        try NodeHelper.defineMethod(on: s(), name: "addListener", length: 2, snapshotKey: "chamois.node.process.stdin.on", vm: vm, stdinOnFn)

        // [Symbol.asyncIterator]
        let asyncIterSym = try NodeHelper.wellKnownSymbol("asyncIterator", vm: vm)
        let symIdx = vm.pushTempRoot(asyncIterSym)
        // The iterator is JavaScript code, and this native function compiles it at the first call.
        // @ref LLP 0006#program-start -- the CLI must not compile JavaScript at each start
        let asyncIterFn = try vm.registerNativeFunction(
            stdinAsyncIteratorFn, name: "[Symbol.asyncIterator]", length: 0,
            snapshotKey: "chamois.node.process.stdin.asyncIterator")
        let fnIdx = vm.pushTempRoot(asyncIterFn)
        let symKey = try vm.toPropertyKey(vm.tempRoot(at: symIdx))
        try vm.setProperty(s(), atomId: vm.internAtom(symKey), value: vm.tempRoot(at: fnIdx))
        return s()
    }

    private nonisolated(unsafe) static let stdinAsyncIteratorFn: NativeFunction = { vm, thisVal, args in
        let thisIdx = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: thisIdx) }
        let fn = try ensureStdinAsyncIteratorFn(on: vm)
        let fnIdx = vm.pushTempRoot(fn)
        return try vm.call(vm.tempRoot(at: fnIdx), thisVal: vm.tempRoot(at: thisIdx), args: [])
    }

    private static func ensureStdinAsyncIteratorFn(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(stdinAsyncIterKey)
        if vm.isCallable(existing) { return existing }
        let fn = try vm.evaluate("""
        (function stdinAsyncIterator() {
            var stream = this;
            var queue = [];
            var waiters = [];
            var started = false;
            var ended = false;
            var errObj = null;

            function onData(chunk) {
                if (waiters.length > 0) {
                    var w = waiters.shift();
                    w.resolve({ value: chunk, done: false });
                } else {
                    queue.push(chunk);
                }
            }
            function onEnd() {
                ended = true;
                while (waiters.length > 0) {
                    waiters.shift().resolve({ value: undefined, done: true });
                }
            }
            function onError(err) {
                ended = true;
                errObj = err;
                while (waiters.length > 0) {
                    waiters.shift().reject(err);
                }
            }
            // The first `next()` starts to read, as in Node.js. A program that only makes the iterator
            // must not wait for the end of the input.
            function start() {
                started = true;
                if (stream._ended) { ended = true; return; }
                stream.on("data", onData);
                stream.once("end", onEnd);
                stream.once("error", onError);
            }

            return {
                next: function() {
                    if (!started) start();
                    if (queue.length > 0) {
                        return Promise.resolve({ value: queue.shift(), done: false });
                    }
                    if (errObj !== null) {
                        var e = errObj; errObj = null;
                        return Promise.reject(e);
                    }
                    if (ended) {
                        return Promise.resolve({ value: undefined, done: true });
                    }
                    return new Promise(function(resolve, reject) {
                        waiters.push({ resolve: resolve, reject: reject });
                    });
                },
                return: function() {
                    stream.off("data", onData);
                    stream.off("end", onEnd);
                    stream.off("error", onError);
                    started = ended = true;
                    return Promise.resolve({ value: undefined, done: true });
                },
                [Symbol.asyncIterator]: function() { return this; }
            };
        })
        """, moduleName: "<node:process:stdinAsyncIter>")
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: stdinAsyncIterKey, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
        return vm.tempRoot(at: mark)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction], allowProcessExit: Bool) {
        map["chamois.node.process.cwd"] = processCwdFn
        map["chamois.node.process.chdir"] = processChdirFn
        map["chamois.node.process.exit"] = allowProcessExit ? processExitHardFn : processExitSoftFn
        map["chamois.node.process.nextTick"] = processNextTickFn
        map["chamois.node.process.emitWarning"] = processEmitWarningFn
        map["chamois.node.process.uptime"] = processUptimeFn
        map["chamois.node.process.kill"] = processKillFn
        map["chamois.node.process.memoryUsage"] = processMemoryUsageFn
        map["chamois.node.process.memoryUsage.rss"] = processMemoryUsageRssFn
        map["chamois.node.process.hrtime"] = processHrtimeFn
        map["chamois.node.process.hrtime.bigint"] = processHrtimeBigIntFn
        map["chamois.node.process.stdout.write"] = processStdoutWriteFn
        map["chamois.node.process.stderr.write"] = processStderrWriteFn
        map["chamois.node.process.stream.getIsTTY"] = streamGetIsTTYFn
        map["chamois.node.process.stream.getColumns"] = streamGetColumnsFn
        map["chamois.node.process.stream.getRows"] = streamGetRowsFn
        map["chamois.node.process.stream.getWindowSize"] = streamGetWindowSizeFn
        map["chamois.node.process.stream.hasColors"] = streamHasColorsFn
        map["chamois.node.process.stream.end"] = streamEndFn
        map["chamois.node.process.stdin.setEncoding"] = stdinSetEncodingFn
        map["chamois.node.process.stdin.isPaused"] = stdinIsPausedFn
        map["chamois.node.process.stdin.pause"] = stdinPauseFn
        map["chamois.node.process.stdin.resume"] = stdinResumeFn
        map["chamois.node.process.stdin.read"] = stdinReadFn
        map["chamois.node.process.stdin.on"] = stdinOnFn
        map["chamois.node.process.stdin.asyncIterator"] = stdinAsyncIteratorFn
    }

    /// Emits `beforeExit` (draining any newly scheduled work) and `exit` on `process`,
    /// returning the final exit code from `process.exitCode` (default `0`).
    /// Runs the timers and tasks that are left. Returns `false` when there were none.
    private static func drain(_ vm: JSVM, _ timers: JSTimerScheduler?) throws -> Bool {
        guard let timers else { return try vm.drainMicrotasks() }
        let pending = timers.hasPending || (vm.attachedEventLoop?.hasPendingWork ?? false)
        try timers.drain(on: vm)
        return pending
    }

    static func finishProcess(on vm: JSVM, timers: JSTimerScheduler? = nil) throws -> Int32 {
        try vm.withBoundary {
            var procVal = vm.getGlobal(internalObjName)
            if !procVal.isObject, vm.getGlobal(pendingObjName).isObject {
                // No code has read the lazy `process`, so nothing listens to its events. The work that is left can read it.
                for _ in 0..<8 where !procVal.isObject {
                    guard try drain(vm, timers) else { break }
                    procVal = vm.getGlobal(internalObjName)
                }
                guard procVal.isObject else {
                    ChamoisPlatform.flushStdout()
                    ChamoisPlatform.flushStderr()
                    return 0
                }
            }
            let proc = procVal.isObject ? procVal : vm.getGlobal("process")
            guard proc.isObject else { return 0 }
            let pMark = vm.pushTempRoot(proc)
            defer { vm.popTempRoots(to: pMark) }

            func currentExitCode() -> Int32 {
                if let ec = try? vm.getPropertyThrowing(vm.tempRoot(at: pMark), atomId: vm.internAtom("exitCode")),
                   let n = ec.asNumber, n.isFinite {
                    return Int32(truncatingIfNeeded: Int(n))
                }
                return 0
            }

            let emitFn = try vm.getPropertyThrowing(vm.tempRoot(at: pMark), atomId: vm.internAtom("emit"))
            if vm.isCallable(emitFn) {
                let emitIdx = vm.pushTempRoot(emitFn)
                // Emit beforeExit; if listeners schedule async work, drain and re-check (bounded).
                var rounds = 0
                while rounds < 8 {
                    rounds += 1
                    let evStr = try vm.allocString("beforeExit")
                    let evIdx = vm.pushTempRoot(evStr)
                    let code = currentExitCode()
                    try vm.runHostTask {
                        _ = try vm.call(
                            vm.tempRoot(at: emitIdx),
                            thisVal: vm.tempRoot(at: pMark),
                            args: [vm.tempRoot(at: evIdx), .number(Double(code))]
                        )
                    }
                    vm.popTempRoots(to: evIdx)
                    if try !drain(vm, timers) { break }
                }

                // Emit exit once
                let alreadyExiting = (try? vm.getPropertyThrowing(vm.tempRoot(at: pMark), atomId: vm.internAtom("_exiting")))?.asBool ?? false
                if !alreadyExiting {
                    try NodeHelper.setProp(on: vm.tempRoot(at: pMark), name: "_exiting", value: .bool(true), vm: vm)
                    let evStr = try vm.allocString("exit")
                    let evIdx = vm.pushTempRoot(evStr)
                    let finalCode = currentExitCode()
                    try vm.runHostTask {
                        _ = try vm.call(
                            vm.tempRoot(at: emitIdx),
                            thisVal: vm.tempRoot(at: pMark),
                            args: [vm.tempRoot(at: evIdx), .number(Double(finalCode))]
                        )
                    }
                    vm.popTempRoots(to: evIdx)
                }
            }

            ChamoisPlatform.flushStdout()
            ChamoisPlatform.flushStderr()
            return currentExitCode()
        }
    }

    static func streamSupportsColors(stream: JSValue, envOverride: JSValue?, vm: JSVM) throws -> Bool {
        let sMark = vm.pushTempRoot(stream)
        let eMark = vm.pushTempRoot(envOverride ?? .undefined)
        defer { vm.popTempRoots(to: sMark) }

        func readEnvStr(_ key: String) -> String? {
            let envObj: JSValue
            if vm.tempRoot(at: eMark).isObject {
                envObj = vm.tempRoot(at: eMark)
            } else {
                let proc = vm.getGlobal("process")
                if proc.isObject,
                   let ev = try? vm.getPropertyThrowing(proc, atomId: vm.internAtom("env")),
                   ev.isObject {
                    envObj = ev
                } else {
                    return nil
                }
            }
            if let v = try? vm.getPropertyThrowing(envObj, atomId: vm.internAtom(key)),
               v.isString, let s = vm.readString(v) {
                return s
            }
            return nil
        }

        if let fc = readEnvStr("FORCE_COLOR") {
            let trimmed = fc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "0" || trimmed == "false" { return false }
            return true
        }
        if let nc = readEnvStr("NO_COLOR"), !nc.isEmpty {
            return false
        }
        if let ndc = readEnvStr("NODE_DISABLE_COLORS"), !ndc.isEmpty {
            return false
        }
        if let term = readEnvStr("TERM"), term.lowercased() == "dumb" {
            return false
        }
        let sVal = vm.tempRoot(at: sMark)
        if sVal.isObject {
            let tty = try vm.getPropertyThrowing(sVal, atomId: vm.internAtom("isTTY"))
            return vm.isTruthy(tty)
        }
        return false
    }

    private static func streamFD(from thisVal: JSValue, vm: JSVM) -> Int32 {
        if thisVal.isObject,
           let fdVal = try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("fd")),
           let n = fdVal.asNumber, n.isFinite {
            return Int32(n)
        }
        return -1
    }

    private nonisolated(unsafe) static let streamGetIsTTYFn: NativeFunction = { vm, thisVal, _ in
        let fd = streamFD(from: thisVal, vm: vm)
        return ch_fd_isatty(fd) != 0 ? .bool(true) : .undefined
    }

    private nonisolated(unsafe) static let streamGetColumnsFn: NativeFunction = { vm, thisVal, _ in
        let fd = streamFD(from: thisVal, vm: vm)
        guard ch_fd_isatty(fd) != 0 else { return .undefined }
        var cols: Int32 = 0
        var rows: Int32 = 0
        guard ch_tty_size(fd, &cols, &rows) != 0, cols > 0 else { return .undefined }
        return .number(Double(cols))
    }

    private nonisolated(unsafe) static let streamGetRowsFn: NativeFunction = { vm, thisVal, _ in
        let fd = streamFD(from: thisVal, vm: vm)
        guard ch_fd_isatty(fd) != 0 else { return .undefined }
        var cols: Int32 = 0
        var rows: Int32 = 0
        guard ch_tty_size(fd, &cols, &rows) != 0, rows > 0 else { return .undefined }
        return .number(Double(rows))
    }

    private nonisolated(unsafe) static let streamGetWindowSizeFn: NativeFunction = { vm, thisVal, _ in
        let fd = streamFD(from: thisVal, vm: vm)
        var cols: Int32 = 0
        var rows: Int32 = 0
        _ = ch_tty_size(fd, &cols, &rows)
        let arr = try vm.allocSVArray(capacity: 2)
        let mark = vm.pushTempRoot(arr)
        defer { vm.popTempRoots(to: mark) }
        try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: .number(Double(cols)))
        try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: .number(Double(rows)))
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let streamHasColorsFn: NativeFunction = { vm, thisVal, args in
        var envOverride: JSValue? = nil
        if args.count >= 2 && args[1].isObject {
            envOverride = args[1]
        } else if args.count >= 1 && args[0].isObject {
            envOverride = args[0]
        }
        return .bool(try streamSupportsColors(stream: thisVal, envOverride: envOverride, vm: vm))
    }

    private nonisolated(unsafe) static let streamEndFn: NativeFunction = { vm, thisVal, args in
        if !args.isEmpty && !vm.isCallable(args[0]) {
            let fd = streamFD(from: thisVal, vm: vm)
            _ = try writeStdStream(fd: fd >= 0 ? fd : 1, vm: vm, args: args)
        } else if let cb = args.first, vm.isCallable(cb) {
            try NodeHelper.queueBoundMicrotask(vm: vm, callback: cb, args: [])
        }
        return thisVal
    }

    private nonisolated(unsafe) static let stdinSetEncodingFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let encArg = vm.pushTempRoot(args.first ?? .undefined)
        defer { vm.popTempRoots(to: mark) }
        let raw = vm.tempRoot(at: encArg)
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

    private nonisolated(unsafe) static let stdinIsPausedFn: NativeFunction = { vm, thisVal, _ in
        let v = (try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("_paused"))) ?? .bool(true)
        return .bool(vm.isTruthy(v))
    }

    private nonisolated(unsafe) static let stdinPauseFn: NativeFunction = { vm, thisVal, _ in
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "_paused", value: .bool(true), vm: vm)
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let stdinReadFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let sizeIdx = vm.pushTempRoot(args.first ?? .undefined)
        defer { vm.popTempRoots(to: mark) }

        let endedVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_ended"))
        if vm.isTruthy(endedVal) { return .null }

        var cap = 65536
        let sizeArg = vm.tempRoot(at: sizeIdx)
        if let n = sizeArg.asNumber, n.isFinite, n > 0 {
            cap = min(Int(n), 16 * 1024 * 1024)
        }
        var buf = [UInt8](repeating: 0, count: cap)
        var errNo: Int32 = 0
        let n = buf.withUnsafeMutableBytes { raw in
            ch_fd_read(0, raw.baseAddress, raw.count, &errNo)
        }
        if n < 0 {
            try NodeHelper.throwNodeError(vm: vm, code: "EIO", message: "EIO: i/o error, read stdin", syscall: "read", errnoVal: errNo)
        }
        if n == 0 {
            try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "_ended", value: .bool(true), vm: vm)
            return .null
        }
        let slice = Array(buf[0..<Int(n)])
        let encVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_encoding"))
        if encVal.isString, let encStr = vm.readString(encVal), let enc = NodeEncoding.parse(encStr) {
            let decoded = slice.withUnsafeBufferPointer { NodeHelper.decodeBytes($0, encoding: enc) }
            return try vm.allocString(decoded)
        }
        return try NodeBuffer.makeBuffer(copying: slice, vm: vm)
    }

    private nonisolated(unsafe) static let stdinResumeFn: NativeFunction = { vm, thisVal, _ in
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "_paused", value: .bool(false), vm: vm)
        let ended = (try? vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_ended")))?.asBool ?? false
        let reading = (try? vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_reading")))?.asBool ?? false
        if ended || reading { return vm.tempRoot(at: mark) }

        try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "_reading", value: .bool(true), vm: vm)
        let loop = vm.ensureEventLoop()
        loop.beginAsyncOp()
        let stdinPin = vm.pinRoot(vm.tempRoot(at: mark))

        let readerThread = Thread {
            var buf = [UInt8](repeating: 0, count: 16384)
            while true {
                var errNo: Int32 = 0
                let n = buf.withUnsafeMutableBytes { raw in
                    ch_fd_read(0, raw.baseAddress, raw.count, &errNo)
                }
                if n > 0 {
                    let bytes = Array(buf[0..<Int(n)])
                    loop.post { vm in
                        let sObj = vm.getRoot(stdinPin)
                        let sMark = vm.pushTempRoot(sObj)
                        defer { vm.popTempRoots(to: sMark) }
                        let encVal = try vm.getPropertyThrowing(vm.tempRoot(at: sMark), atomId: vm.internAtom("_encoding"))
                        let payload: JSValue
                        if encVal.isString, let encStr = vm.readString(encVal), let enc = NodeEncoding.parse(encStr) {
                            let decoded = bytes.withUnsafeBufferPointer { NodeHelper.decodeBytes($0, encoding: enc) }
                            payload = try vm.allocString(decoded)
                        } else {
                            payload = try NodeBuffer.makeBuffer(copying: bytes, vm: vm)
                        }
                        let pIdx = vm.pushTempRoot(payload)
                        let emitFn = try vm.getPropertyThrowing(vm.tempRoot(at: sMark), atomId: vm.internAtom("emit"))
                        if vm.isCallable(emitFn) {
                            let eIdx = vm.pushTempRoot(emitFn)
                            let evStr = try vm.allocString("data")
                            let evIdx = vm.pushTempRoot(evStr)
                            _ = try vm.call(vm.tempRoot(at: eIdx), thisVal: vm.tempRoot(at: sMark), args: [vm.tempRoot(at: evIdx), vm.tempRoot(at: pIdx)])
                        }
                    }
                } else {
                    let finalErr = n < 0 ? errNo : 0
                    loop.post { vm in
                        defer {
                            vm.unpinRoot(stdinPin)
                            loop.endAsyncOp()
                        }
                        let sObj = vm.getRoot(stdinPin)
                        let sMark = vm.pushTempRoot(sObj)
                        defer { vm.popTempRoots(to: sMark) }
                        try NodeHelper.setProp(on: vm.tempRoot(at: sMark), name: "_reading", value: .bool(false), vm: vm)
                        try NodeHelper.setProp(on: vm.tempRoot(at: sMark), name: "_ended", value: .bool(true), vm: vm)
                        let emitFn = try vm.getPropertyThrowing(vm.tempRoot(at: sMark), atomId: vm.internAtom("emit"))
                        if vm.isCallable(emitFn) {
                            let eIdx = vm.pushTempRoot(emitFn)
                            if finalErr != 0 {
                                let evStr = try vm.allocString("error")
                                let evIdx = vm.pushTempRoot(evStr)
                                let errCtor = vm.getGlobal("Error")
                                let ecIdx = vm.pushTempRoot(errCtor)
                                let msgVal = try vm.allocString("EIO: stdin read failed (errno \(finalErr))")
                                let mIdx = vm.pushTempRoot(msgVal)
                                let errObj = try [vm.tempRoot(at: mIdx)].withUnsafeBufferPointer { b in
                                    try vm.constructValue(vm.tempRoot(at: ecIdx), args: b)
                                }
                                let eoIdx = vm.pushTempRoot(errObj)
                                _ = try vm.call(vm.tempRoot(at: eIdx), thisVal: vm.tempRoot(at: sMark), args: [vm.tempRoot(at: evIdx), vm.tempRoot(at: eoIdx)])
                            } else {
                                let evStr = try vm.allocString("end")
                                let evIdx = vm.pushTempRoot(evStr)
                                _ = try vm.call(vm.tempRoot(at: eIdx), thisVal: vm.tempRoot(at: sMark), args: [vm.tempRoot(at: evIdx)])
                            }
                        }
                    }
                    break
                }
            }
        }
        readerThread.name = "chamois.node.stdin"
        readerThread.start()
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let stdinOnFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let evIdx = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let fnIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let eeCtor = try NodeEvents.ensureEventEmitter(on: vm)
        let cIdx = vm.pushTempRoot(eeCtor)
        let eeProto = try vm.getPropertyThrowing(vm.tempRoot(at: cIdx), atomId: vm.internAtom("prototype"))
        let pIdx = vm.pushTempRoot(eeProto)
        let protoOn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("on"))
        let onIdx = vm.pushTempRoot(protoOn)
        var callArgs: [JSValue] = []
        if args.count >= 1 { callArgs.append(vm.tempRoot(at: evIdx)) }
        if args.count >= 2 { callArgs.append(vm.tempRoot(at: fnIdx)) }
        _ = try vm.call(vm.tempRoot(at: onIdx), thisVal: vm.tempRoot(at: mark), args: callArgs)

        if args.count >= 1, vm.tempRoot(at: evIdx).isString, vm.readString(vm.tempRoot(at: evIdx)) == "data" {
            let resumeFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("resume"))
            if vm.isCallable(resumeFn) {
                let rIdx = vm.pushTempRoot(resumeFn)
                _ = try vm.call(vm.tempRoot(at: rIdx), thisVal: vm.tempRoot(at: mark), args: [])
            }
        }
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let processCwdFn: NativeFunction = { vm, _, _ in
        try vm.allocString(FileManager.default.currentDirectoryPath)
    }

    private nonisolated(unsafe) static let processChdirFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let dir = vm.readString(first) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"directory\" argument must be of type string", ctorName: "TypeError")
        }
        guard FileManager.default.changeCurrentDirectoryPath(dir) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ENOENT", message: "ENOENT: no such file or directory, chdir '\(dir)'", syscall: "chdir", path: dir, errnoVal: 2)
        }
        return .undefined
    }

    static func resolveAndEmitExit(vm: JSVM, thisVal: JSValue, arg: JSValue?) -> Int32 {
        let code: Int32
        if let arg, let num = arg.asNumber, num.isFinite {
            code = Int32(truncatingIfNeeded: Int(num))
        } else if thisVal.isObject,
                  let ec = try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("exitCode")),
                  let num = ec.asNumber, num.isFinite {
            code = Int32(truncatingIfNeeded: Int(num))
        } else {
            code = 0
        }
        let proc = thisVal.isObject ? thisVal : vm.getGlobal("process")
        if proc.isObject {
            let pMark = vm.pushTempRoot(proc)
            defer { vm.popTempRoots(to: pMark) }
            try? NodeHelper.setProp(on: vm.tempRoot(at: pMark), name: "exitCode", value: .number(Double(code)), vm: vm)
            let alreadyExiting = (try? vm.getPropertyThrowing(vm.tempRoot(at: pMark), atomId: vm.internAtom("_exiting")))?.asBool ?? false
            if !alreadyExiting {
                try? NodeHelper.setProp(on: vm.tempRoot(at: pMark), name: "_exiting", value: .bool(true), vm: vm)
                if let emitFn = try? vm.getPropertyThrowing(vm.tempRoot(at: pMark), atomId: vm.internAtom("emit")),
                   vm.isCallable(emitFn) {
                    let eIdx = vm.pushTempRoot(emitFn)
                    if let evStr = try? vm.allocString("exit") {
                        let evIdx = vm.pushTempRoot(evStr)
                        _ = try? vm.call(vm.tempRoot(at: eIdx), thisVal: vm.tempRoot(at: pMark), args: [vm.tempRoot(at: evIdx), .number(Double(code))])
                    }
                }
            }
        }
        return code
    }

    private nonisolated(unsafe) static let processExitHardFn: NativeFunction = { vm, thisVal, args in
        let code = resolveAndEmitExit(vm: vm, thisVal: thisVal, arg: args.first)
        ChamoisPlatform.flushStdout()
        ChamoisPlatform.flushStderr()
        ChamoisPlatform.exitProcess(code)
    }

    private nonisolated(unsafe) static let processExitSoftFn: NativeFunction = { vm, thisVal, args in
        let code = resolveAndEmitExit(vm: vm, thisVal: thisVal, arg: args.first)
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_PROCESS_EXIT", message: "process.exit(\(code))", ctorName: "Error")
    }

    private nonisolated(unsafe) static let processUptimeFn: NativeFunction = { _, _, _ in
        let now = ch_monotonic_ns()
        let delta = now >= nodeProcessStartNs ? (now - nodeProcessStartNs) : 0
        return .number(Double(delta) / 1_000_000_000.0)
    }

    private nonisolated(unsafe) static let processMemoryUsageFn: NativeFunction = { vm, _, _ in
        let rss = Double(ch_process_rss_bytes())
        let heapTotal = Double(vm.heap.oldCapacityBytes + Int(vm.heap.nurseryEnd &- vm.heap.nurseryStart))
        let heapUsed = Double(vm.heap.oldUsedBytes + vm.heap.nurseryUsedBytes)
        let arrayBuffers = Double(vm.heap.externalBytes)
        let external = arrayBuffers

        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 6))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }
        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.setProp(on: o(), name: "rss", value: .number(rss), vm: vm)
        try NodeHelper.setProp(on: o(), name: "heapTotal", value: .number(heapTotal), vm: vm)
        try NodeHelper.setProp(on: o(), name: "heapUsed", value: .number(heapUsed), vm: vm)
        try NodeHelper.setProp(on: o(), name: "external", value: .number(external), vm: vm)
        try NodeHelper.setProp(on: o(), name: "arrayBuffers", value: .number(arrayBuffers), vm: vm)
        return o()
    }

    private nonisolated(unsafe) static let processMemoryUsageRssFn: NativeFunction = { _, _, _ in
        .number(Double(ch_process_rss_bytes()))
    }

    static func parseSignalNumber(_ val: JSValue?, vm: JSVM) throws -> Int32 {
        guard let val, !val.isUndefined else { return 15 } // SIGTERM
        if let n = val.asNumber, n.isFinite {
            return Int32(n)
        }
        let s = (try vm.toJSString(val)).uppercased()
        switch s {
        case "SIGHUP", "HUP": return 1
        case "SIGINT", "INT": return 2
        case "SIGQUIT", "QUIT": return 3
        case "SIGILL", "ILL": return 4
        case "SIGTRAP", "TRAP": return 5
        case "SIGABRT", "ABRT": return 6
        case "SIGKILL", "KILL": return 9
        case "SIGSEGV", "SEGV": return 11
        case "SIGPIPE", "PIPE": return 13
        case "SIGALRM", "ALRM": return 14
        case "SIGTERM", "TERM": return 15
        #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        case "SIGSTOP", "STOP": return 17
        case "SIGTSTP", "TSTP": return 18
        case "SIGCONT", "CONT": return 19
        case "SIGUSR1", "USR1": return 30
        case "SIGUSR2", "USR2": return 31
        #else
        case "SIGUSR1", "USR1": return 10
        case "SIGUSR2", "USR2": return 12
        case "SIGCONT", "CONT": return 18
        case "SIGSTOP", "STOP": return 19
        case "SIGTSTP", "TSTP": return 20
        #endif
        default:
            if let num = Int32(s) { return num }
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_SIGNAL", message: "Unknown signal: \(s)", ctorName: "TypeError")
        }
    }

    private nonisolated(unsafe) static let processKillFn: NativeFunction = { vm, _, args in
        guard args.count >= 1, let pidNum = args[0].asNumber, pidNum.isFinite else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"pid\" argument must be of type number", ctorName: "TypeError")
        }
        let pid = Int32(pidNum)
        let sig = try parseSignalNumber(args.count >= 2 ? args[1] : nil, vm: vm)
        var errNo: Int32 = 0
        if ch_process_kill(pid, sig, &errNo) == 0 {
            let code: String
            switch errNo {
            case 1: code = "EPERM"
            case 3: code = "ESRCH"
            case 22: code = "EINVAL"
            default: code = "EPERM"
            }
            try NodeHelper.throwNodeError(vm: vm, code: code, message: "kill \(code)", syscall: "kill", errnoVal: errNo)
        }
        return .bool(true)
    }

    private nonisolated(unsafe) static let processNextTickFn: NativeFunction = { vm, _, args in
        guard let cb = args.first, vm.isCallable(cb) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"callback\" argument must be of type function", ctorName: "TypeError")
        }
        if args.count == 1 {
            vm.queueMicrotask(cb)
            return .undefined
        }
        let mark = vm.pushTempRoot(cb)
        var extraIndices: [Int] = []
        for i in 1..<args.count { extraIndices.append(vm.pushTempRoot(args[i])) }
        defer { vm.popTempRoots(to: mark) }
        try NodeHelper.queueBoundMicrotask(vm: vm, callback: vm.tempRoot(at: mark), args: extraIndices.map { vm.tempRoot(at: $0) })
        return .undefined
    }

    private nonisolated(unsafe) static let processEmitWarningFn: NativeFunction = { vm, _, args in
        let msg = args.first.map { vm.toDisplayString($0) } ?? "Warning"
        if let warnHandler = vm.onConsoleWarn {
            warnHandler("Warning: \(msg)")
        }
        return .undefined
    }

    private nonisolated(unsafe) static let processHrtimeFn: NativeFunction = { vm, _, args in
        var ns = ChamoisPlatform.monotonicNanoseconds()
        if let prev = args.first, prev.isObject {
            let mark = vm.pushTempRoot(prev)
            defer { vm.popTempRoots(to: mark) }
            let prevSec = Int64((try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("0"))).asNumber ?? 0)
            let prevNsec = Int64((try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("1"))).asNumber ?? 0)
            let prevTotal = UInt64(max(0, prevSec)) &* 1_000_000_000 &+ UInt64(max(0, prevNsec))
            ns = ns >= prevTotal ? (ns - prevTotal) : 0
        }
        let sec = ns / 1_000_000_000
        let rem = ns % 1_000_000_000
        let arr = try vm.allocSVArray(capacity: 2)
        let mark = vm.pushTempRoot(arr)
        defer { vm.popTempRoots(to: mark) }
        try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: .number(Double(sec)))
        try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: .number(Double(rem)))
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let processHrtimeBigIntFn: NativeFunction = { vm, _, _ in
        let ns = ChamoisPlatform.monotonicNanoseconds()
        let biFn = vm.getGlobal("BigInt")
        let mark = vm.pushTempRoot(biFn)
        defer { vm.popTempRoots(to: mark) }
        let sVal = try vm.allocString(String(ns))
        let sIdx = vm.pushTempRoot(sVal)
        return try vm.call(vm.tempRoot(at: mark), thisVal: .undefined, args: [vm.tempRoot(at: sIdx)])
    }

    private static func writeStdStream(fd: Int32, vm: JSVM, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        guard let first = args.first else { return .bool(true) }
        let mark = vm.pushTempRoot(first)
        let arg1Idx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        let arg2Idx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        var enc: NodeEncoding = .utf8
        var cbVal: JSValue = .undefined
        let a1 = vm.tempRoot(at: arg1Idx)
        let a2 = vm.tempRoot(at: arg2Idx)
        if vm.isCallable(a1) {
            cbVal = a1
        } else {
            if a1.isString, let s = vm.readString(a1), let parsed = NodeEncoding.parse(s) {
                enc = parsed
            }
            if vm.isCallable(a2) {
                cbVal = a2
            }
        }
        let cbIdx = vm.pushTempRoot(cbVal)

        let bytes: [UInt8]
        if let raw = try NodeHelper.extractBytes(from: vm.tempRoot(at: mark), vm: vm) {
            bytes = raw
        } else {
            let str = try vm.toJSString(vm.tempRoot(at: mark))
            bytes = NodeHelper.encodeString(str, encoding: enc)
        }
        var offset = 0
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < bytes.count {
                var errNo: Int32 = 0
                let n = ch_fd_write(fd, base.advanced(by: offset), bytes.count - offset, &errNo)
                if n <= 0 { break }
                offset += Int(n)
            }
        }
        if fd == 1 { ChamoisPlatform.flushStdout() }
        else if fd == 2 { ChamoisPlatform.flushStderr() }

        let finalCb = vm.tempRoot(at: cbIdx)
        if vm.isCallable(finalCb) {
            try NodeHelper.queueBoundMicrotask(vm: vm, callback: finalCb, args: [])
        }
        return .bool(true)
    }

    private nonisolated(unsafe) static let processStdoutWriteFn: NativeFunction = { vm, _, args in
        try writeStdStream(fd: 1, vm: vm, args: args)
    }

    private nonisolated(unsafe) static let processStderrWriteFn: NativeFunction = { vm, _, args in
        try writeStdStream(fd: 2, vm: vm, args: args)
    }
}
