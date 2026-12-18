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
    static func buildModule(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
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
        try NodeHelper.defineMethod(on: o(), name: "promisify", length: 1, snapshotKey: "chamois.node.util.promisify", vm: vm, utilPromisifyFn)
        try NodeHelper.defineMethod(on: o(), name: "callbackify", length: 1, snapshotKey: "chamois.node.util.callbackify", vm: vm, utilCallbackifyFn)
        try NodeHelper.defineMethod(on: o(), name: "inherits", length: 2, snapshotKey: "chamois.node.util.inherits", vm: vm, utilInheritsFn)
        try NodeHelper.defineMethod(on: o(), name: "deprecate", length: 2, snapshotKey: "chamois.node.util.deprecate", vm: vm, utilDeprecateFn)
        try NodeHelper.defineMethod(on: o(), name: "isDeepStrictEqual", length: 2, snapshotKey: "chamois.node.util.isDeepStrictEqual", vm: vm, utilIsDeepStrictEqualFn)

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
                        out.append(n.isFinite ? String(Int64(n)) : "NaN")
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
        let wrapperFactory = try vm.evaluate("""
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
        let wrapperFactory = try vm.evaluate("""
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
        let eqFn = try vm.evaluate("""
        (function deepEq(a, b, seen) {
            if (Object.is(a, b)) return true;
            if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
            if (Object.getPrototypeOf(a) !== Object.getPrototypeOf(b)) return false;
            if (a instanceof Date) return Object.is(a.getTime(), b.getTime());
            if (a instanceof RegExp) return a.source === b.source && a.flags === b.flags;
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
                for (var item of a) if (!b.has(item)) return false;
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
            return true;
        })
        """, moduleName: "<node:util:deepEq>")
        let eqIdx = vm.pushTempRoot(eqFn)
        return try vm.call(vm.tempRoot(at: eqIdx), thisVal: .undefined, args: [vm.tempRoot(at: mark), vm.tempRoot(at: bIdx)])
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

enum NodeProcess {
    private static let internalObjName = "__ch_node_process"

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

        // Reuse any existing globalThis.process (e.g. created by CLI) or allocate a fresh one.
        let existingGlobal = vm.getGlobal("process")
        let procObj: JSValue
        if existingGlobal.isObject {
            procObj = existingGlobal
        } else {
            procObj = JSValue.object(try vm.allocObjectCell(inlineCap: 20))
        }
        let mark = vm.pushTempRoot(procObj)
        defer { vm.popTempRoots(to: mark) }

        let p = { vm.tempRoot(at: mark) }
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

        // env
        let curEnv = try vm.getPropertyThrowing(p(), atomId: vm.internAtom("env"))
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

        // hrtime + hrtime.bigint
        let hrFn = try NodeHelper.defineMethod(on: p(), name: "hrtime", length: 1, snapshotKey: "chamois.node.process.hrtime", vm: vm, processHrtimeFn)
        let hrIdx = vm.pushTempRoot(hrFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: hrIdx), name: "bigint", length: 0, snapshotKey: "chamois.node.process.hrtime.bigint", vm: vm, processHrtimeBigIntFn)
        vm.popTempRoots(to: hrIdx)

        // stdout / stderr minimal writable stream objects
        let stdoutObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        let soIdx = vm.pushTempRoot(stdoutObj)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: soIdx), name: "write", length: 1, snapshotKey: "chamois.node.process.stdout.write", vm: vm, processStdoutWriteFn)
        try NodeHelper.setProp(on: p(), name: "stdout", value: vm.tempRoot(at: soIdx), vm: vm)
        vm.popTempRoots(to: soIdx)

        let stderrObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        let seIdx = vm.pushTempRoot(stderrObj)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: seIdx), name: "write", length: 1, snapshotKey: "chamois.node.process.stderr.write", vm: vm, processStderrWriteFn)
        try NodeHelper.setProp(on: p(), name: "stderr", value: vm.tempRoot(at: seIdx), vm: vm)
        vm.popTempRoots(to: seIdx)

        try vm.defineBuiltin(.object(vm.globalObject), name: internalObjName, value: p(), attrs: .builtinMethod)
        if installGlobal {
            try vm.setGlobal("process", p())
        }
        return p()
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction], allowProcessExit: Bool) {
        map["chamois.node.process.cwd"] = processCwdFn
        map["chamois.node.process.chdir"] = processChdirFn
        map["chamois.node.process.exit"] = allowProcessExit ? processExitHardFn : processExitSoftFn
        map["chamois.node.process.nextTick"] = processNextTickFn
        map["chamois.node.process.emitWarning"] = processEmitWarningFn
        map["chamois.node.process.hrtime"] = processHrtimeFn
        map["chamois.node.process.hrtime.bigint"] = processHrtimeBigIntFn
        map["chamois.node.process.stdout.write"] = processStdoutWriteFn
        map["chamois.node.process.stderr.write"] = processStderrWriteFn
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

    private nonisolated(unsafe) static let processExitHardFn: NativeFunction = { _, _, args in
        let code: Int32
        if let first = args.first, let num = first.asNumber, num.isFinite {
            code = Int32(truncatingIfNeeded: Int(num))
        } else {
            code = 0
        }
        ChamoisPlatform.flushStdout()
        ChamoisPlatform.flushStderr()
        ChamoisPlatform.exitProcess(code)
    }

    private nonisolated(unsafe) static let processExitSoftFn: NativeFunction = { vm, _, args in
        let code = (args.first?.asNumber).map { $0.isFinite ? Int($0) : 0 } ?? 0
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_PROCESS_EXIT", message: "process.exit(\(code))", ctorName: "Error")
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
        // Bind arguments via Function.prototype.bind so queued job is 100% snapshot-safe and GC-rooted.
        let bindFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("bind"))
        let bIdx = vm.pushTempRoot(bindFn)
        var bindArgs: [JSValue] = [.undefined]
        for idx in extraIndices { bindArgs.append(vm.tempRoot(at: idx)) }
        let bound = try vm.call(vm.tempRoot(at: bIdx), thisVal: vm.tempRoot(at: mark), args: bindArgs)
        vm.queueMicrotask(bound)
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

    private nonisolated(unsafe) static let processStdoutWriteFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return .bool(true) }
        let text: String
        if let bytes = try NodeHelper.extractBytes(from: first, vm: vm) {
            text = String(decoding: bytes, as: UTF8.self)
        } else {
            text = try vm.toJSString(first)
        }
        FileHandle.standardOutput.write(Data(text.utf8))
        ChamoisPlatform.flushStdout()
        return .bool(true)
    }

    private nonisolated(unsafe) static let processStderrWriteFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return .bool(true) }
        let text: String
        if let bytes = try NodeHelper.extractBytes(from: first, vm: vm) {
            text = String(decoding: bytes, as: UTF8.self)
        } else {
            text = try vm.toJSString(first)
        }
        FileHandle.standardError.write(Data(text.utf8))
        ChamoisPlatform.flushStderr()
        return .bool(true)
    }
}
