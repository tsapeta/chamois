import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation
#if canImport(Compression)
import Compression
#endif

/// Implements `node:zlib` (`gzip`/`gunzip`, `deflate`/`inflate`, `deflateRaw`/`inflateRaw`,
/// `unzip`, `brotliCompress`/`brotliDecompress`, `crc32`, and `constants`).
/// Pure in-memory (enabled in `NodeBuiltinsOptions.sandboxed`) and 100% snapshot-safe.
enum NodeZlib {
    static func buildModule(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 32))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let o = { vm.tempRoot(at: mark) }

        // Sync APIs
        try NodeHelper.defineMethod(on: o(), name: "gzipSync", length: 2, snapshotKey: "chamois.node.zlib.gzipSync", vm: vm, gzipSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "gunzipSync", length: 2, snapshotKey: "chamois.node.zlib.gunzipSync", vm: vm, gunzipSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "deflateSync", length: 2, snapshotKey: "chamois.node.zlib.deflateSync", vm: vm, deflateSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "inflateSync", length: 2, snapshotKey: "chamois.node.zlib.inflateSync", vm: vm, inflateSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "deflateRawSync", length: 2, snapshotKey: "chamois.node.zlib.deflateRawSync", vm: vm, deflateRawSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "inflateRawSync", length: 2, snapshotKey: "chamois.node.zlib.inflateRawSync", vm: vm, inflateRawSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "unzipSync", length: 2, snapshotKey: "chamois.node.zlib.unzipSync", vm: vm, unzipSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "brotliCompressSync", length: 2, snapshotKey: "chamois.node.zlib.brotliCompressSync", vm: vm, brotliCompressSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "brotliDecompressSync", length: 2, snapshotKey: "chamois.node.zlib.brotliDecompressSync", vm: vm, brotliDecompressSyncFn)

        // Callback APIs (compatible with util.promisify)
        try NodeHelper.defineMethod(on: o(), name: "gzip", length: 3, snapshotKey: "chamois.node.zlib.gzip", vm: vm, callbackWrap(gzipSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "gunzip", length: 3, snapshotKey: "chamois.node.zlib.gunzip", vm: vm, callbackWrap(gunzipSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "deflate", length: 3, snapshotKey: "chamois.node.zlib.deflate", vm: vm, callbackWrap(deflateSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "inflate", length: 3, snapshotKey: "chamois.node.zlib.inflate", vm: vm, callbackWrap(inflateSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "deflateRaw", length: 3, snapshotKey: "chamois.node.zlib.deflateRaw", vm: vm, callbackWrap(deflateRawSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "inflateRaw", length: 3, snapshotKey: "chamois.node.zlib.inflateRaw", vm: vm, callbackWrap(inflateRawSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "unzip", length: 3, snapshotKey: "chamois.node.zlib.unzip", vm: vm, callbackWrap(unzipSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "brotliCompress", length: 3, snapshotKey: "chamois.node.zlib.brotliCompress", vm: vm, callbackWrap(brotliCompressSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "brotliDecompress", length: 3, snapshotKey: "chamois.node.zlib.brotliDecompress", vm: vm, callbackWrap(brotliDecompressSyncFn))

        // CRC-32 (Node.js v22.2+)
        try NodeHelper.defineMethod(on: o(), name: "crc32", length: 2, snapshotKey: "chamois.node.zlib.crc32", vm: vm, crc32Fn)

        // Transform stream factories (backed by node:stream)
        try NodeHelper.defineMethod(on: o(), name: "createGzip", length: 1, snapshotKey: "chamois.node.zlib.createGzip", vm: vm, createGzipFn)
        try NodeHelper.defineMethod(on: o(), name: "createGunzip", length: 1, snapshotKey: "chamois.node.zlib.createGunzip", vm: vm, createGunzipFn)
        try NodeHelper.defineMethod(on: o(), name: "createDeflate", length: 1, snapshotKey: "chamois.node.zlib.createDeflate", vm: vm, createDeflateFn)
        try NodeHelper.defineMethod(on: o(), name: "createInflate", length: 1, snapshotKey: "chamois.node.zlib.createInflate", vm: vm, createInflateFn)
        try NodeHelper.defineMethod(on: o(), name: "createDeflateRaw", length: 1, snapshotKey: "chamois.node.zlib.createDeflateRaw", vm: vm, createDeflateRawFn)
        try NodeHelper.defineMethod(on: o(), name: "createInflateRaw", length: 1, snapshotKey: "chamois.node.zlib.createInflateRaw", vm: vm, createInflateRawFn)
        try NodeHelper.defineMethod(on: o(), name: "createUnzip", length: 1, snapshotKey: "chamois.node.zlib.createUnzip", vm: vm, createUnzipFn)
        try NodeHelper.defineMethod(on: o(), name: "createBrotliCompress", length: 1, snapshotKey: "chamois.node.zlib.createBrotliCompress", vm: vm, createBrotliCompressFn)
        try NodeHelper.defineMethod(on: o(), name: "createBrotliDecompress", length: 1, snapshotKey: "chamois.node.zlib.createBrotliDecompress", vm: vm, createBrotliDecompressFn)

        // Constants object + legacy top-level constants
        let constants = try buildConstants(on: vm)
        let cIdx = vm.pushTempRoot(constants)
        try NodeHelper.setProp(on: o(), name: "constants", value: vm.tempRoot(at: cIdx), vm: vm)
        for (k, v) in legacyTopLevelConstants {
            try NodeHelper.setProp(on: o(), name: k, value: .number(Double(v)), vm: vm)
        }
        return o()
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.zlib.gzipSync"] = gzipSyncFn
        map["chamois.node.zlib.gunzipSync"] = gunzipSyncFn
        map["chamois.node.zlib.deflateSync"] = deflateSyncFn
        map["chamois.node.zlib.inflateSync"] = inflateSyncFn
        map["chamois.node.zlib.deflateRawSync"] = deflateRawSyncFn
        map["chamois.node.zlib.inflateRawSync"] = inflateRawSyncFn
        map["chamois.node.zlib.unzipSync"] = unzipSyncFn
        map["chamois.node.zlib.brotliCompressSync"] = brotliCompressSyncFn
        map["chamois.node.zlib.brotliDecompressSync"] = brotliDecompressSyncFn
        map["chamois.node.zlib.gzip"] = callbackWrap(gzipSyncFn)
        map["chamois.node.zlib.gunzip"] = callbackWrap(gunzipSyncFn)
        map["chamois.node.zlib.deflate"] = callbackWrap(deflateSyncFn)
        map["chamois.node.zlib.inflate"] = callbackWrap(inflateSyncFn)
        map["chamois.node.zlib.deflateRaw"] = callbackWrap(deflateRawSyncFn)
        map["chamois.node.zlib.inflateRaw"] = callbackWrap(inflateRawSyncFn)
        map["chamois.node.zlib.unzip"] = callbackWrap(unzipSyncFn)
        map["chamois.node.zlib.brotliCompress"] = callbackWrap(brotliCompressSyncFn)
        map["chamois.node.zlib.brotliDecompress"] = callbackWrap(brotliDecompressSyncFn)
        map["chamois.node.zlib.crc32"] = crc32Fn
        map["chamois.node.zlib.createGzip"] = createGzipFn
        map["chamois.node.zlib.createGunzip"] = createGunzipFn
        map["chamois.node.zlib.createDeflate"] = createDeflateFn
        map["chamois.node.zlib.createInflate"] = createInflateFn
        map["chamois.node.zlib.createDeflateRaw"] = createDeflateRawFn
        map["chamois.node.zlib.createInflateRaw"] = createInflateRawFn
        map["chamois.node.zlib.createUnzip"] = createUnzipFn
        map["chamois.node.zlib.createBrotliCompress"] = createBrotliCompressFn
        map["chamois.node.zlib.createBrotliDecompress"] = createBrotliDecompressFn
    }

    private static let legacyTopLevelConstants: [(String, Int)] = [
        ("Z_NO_FLUSH", 0), ("Z_PARTIAL_FLUSH", 1), ("Z_SYNC_FLUSH", 2),
        ("Z_FULL_FLUSH", 3), ("Z_FINISH", 4), ("Z_BLOCK", 5),
        ("Z_OK", 0), ("Z_STREAM_END", 1), ("Z_NEED_DICT", 2),
        ("Z_ERRNO", -1), ("Z_STREAM_ERROR", -2), ("Z_DATA_ERROR", -3),
        ("Z_MEM_ERROR", -4), ("Z_BUF_ERROR", -5), ("Z_VERSION_ERROR", -6),
        ("Z_NO_COMPRESSION", 0), ("Z_BEST_SPEED", 1), ("Z_BEST_COMPRESSION", 9),
        ("Z_DEFAULT_COMPRESSION", -1),
        ("Z_FILTERED", 1), ("Z_HUFFMAN_ONLY", 2), ("Z_RLE", 3), ("Z_FIXED", 4), ("Z_DEFAULT_STRATEGY", 0),
        ("Z_DEFAULT_WINDOWBITS", 15), ("Z_MIN_WINDOWBITS", 8), ("Z_MAX_WINDOWBITS", 15),
    ]

    private static let brotliConstants: [(String, Int)] = [
        ("BROTLI_OPERATION_PROCESS", 0), ("BROTLI_OPERATION_FLUSH", 1), ("BROTLI_OPERATION_FINISH", 2), ("BROTLI_OPERATION_EMIT_METADATA", 3),
        ("BROTLI_PARAM_MODE", 0), ("BROTLI_MODE_GENERIC", 0), ("BROTLI_MODE_TEXT", 1), ("BROTLI_MODE_FONT", 2),
        ("BROTLI_PARAM_QUALITY", 1), ("BROTLI_MIN_QUALITY", 0), ("BROTLI_MAX_QUALITY", 11), ("BROTLI_DEFAULT_QUALITY", 11),
        ("BROTLI_PARAM_LGWIN", 2), ("BROTLI_MIN_WINDOW_BITS", 10), ("BROTLI_MAX_WINDOW_BITS", 24), ("BROTLI_DEFAULT_WINDOW", 22),
    ]

    private static func buildConstants(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 32))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }
        let o = { vm.tempRoot(at: mark) }
        for (k, v) in legacyTopLevelConstants {
            try NodeHelper.setProp(on: o(), name: k, value: .number(Double(v)), vm: vm)
        }
        for (k, v) in brotliConstants {
            try NodeHelper.setProp(on: o(), name: k, value: .number(Double(v)), vm: vm)
        }
        return o()
    }

    // MARK: - Input, Options, Output, & Error Helpers

    private struct ZlibOptions {
        var level: Int32 = -1
        var maxOutputLength: Int = 0
        var info: Bool = false
    }

    private static func extractInputBytes(_ val: JSValue?, vm: JSVM) throws -> [UInt8] {
        guard let val else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"buffer\" argument must be of type string or an instance of Buffer, TypedArray, DataView, or ArrayBuffer", ctorName: "TypeError")
        }
        if let bytes = try NodeHelper.extractBytes(from: val, vm: vm) {
            return bytes
        }
        if val.isString, let s = vm.readString(val) {
            return Array(s.utf8)
        }
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"buffer\" argument must be of type string or an instance of Buffer, TypedArray, DataView, or ArrayBuffer", ctorName: "TypeError")
    }

    private static func parseOptions(_ optVal: JSValue?, vm: JSVM) throws -> ZlibOptions {
        var opts = ZlibOptions()
        guard let optVal, optVal.isObject else { return opts }
        let mark = vm.pushTempRoot(optVal)
        defer { vm.popTempRoots(to: mark) }
        let o = { vm.tempRoot(at: mark) }

        let lvlVal = try vm.getPropertyThrowing(o(), atomId: vm.internAtom("level"))
        if !lvlVal.isUndefined {
            guard let n = lvlVal.asNumber, n.isFinite, n >= -1, n <= 9 else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"options.level\" is out of range. It must be >= -1 && <= 9", ctorName: "RangeError")
            }
            opts.level = Int32(n)
        }

        let maxVal = try vm.getPropertyThrowing(o(), atomId: vm.internAtom("maxOutputLength"))
        if !maxVal.isUndefined {
            guard let n = maxVal.asNumber, n.isFinite, n >= 0, n <= Double(Int.max) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"options.maxOutputLength\" is out of range", ctorName: "RangeError")
            }
            opts.maxOutputLength = Int(n)
        }

        let infoVal = try vm.getPropertyThrowing(o(), atomId: vm.internAtom("info"))
        if !infoVal.isUndefined {
            opts.info = vm.isTruthy(infoVal)
        }
        return opts
    }

    private static func throwZlibStatus(_ status: Int32, vm: JSVM) throws -> Never {
        switch status {
        case Int32(CH_ZLIB_ERR_LIMIT.rawValue):
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_BUFFER_TOO_LARGE", message: "Cannot create a Buffer larger than maxOutputLength", ctorName: "RangeError")
        case Int32(CH_ZLIB_ERR_MEM.rawValue):
            try NodeHelper.throwNodeError(vm: vm, code: "Z_MEM_ERROR", message: "zlib memory allocation failed", errnoVal: 4)
        case Int32(CH_ZLIB_ERR_UNSUP.rawValue):
            try NodeHelper.throwNodeError(vm: vm, code: "Z_NEED_DICT", message: "preset dictionary is not supported", errnoVal: 2)
        case Int32(CH_ZLIB_ERR_PARAM.rawValue):
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_VALUE", message: "invalid zlib parameter", ctorName: "TypeError")
        default:
            try NodeHelper.throwNodeError(vm: vm, code: "Z_DATA_ERROR", message: "incorrect header check or corrupt compressed data", errnoVal: 3)
        }
    }

    private static func wrapOutput(bytes: [UInt8], info: Bool, vm: JSVM) throws -> JSValue {
        let buf = try NodeBuffer.makeBuffer(copying: bytes, vm: vm)
        if !info { return buf }
        let bMark = vm.pushTempRoot(buf)
        defer { vm.popTempRoots(to: bMark) }
        let wrapper = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        let wIdx = vm.pushTempRoot(wrapper)
        let engine = JSValue.object(try vm.allocObjectCell(inlineCap: 2))
        try NodeHelper.setProp(on: vm.tempRoot(at: wIdx), name: "buffer", value: vm.tempRoot(at: bMark), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: wIdx), name: "engine", value: engine, vm: vm)
        return vm.tempRoot(at: wIdx)
    }

    private static func runCompress(format: ChZlibFormat, args: UnsafeBufferPointer<JSValue>, vm: JSVM) throws -> JSValue {
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let input = try extractInputBytes(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let opts = try parseOptions(vm.tempRoot(at: optIdx), vm: vm)

        var outPtr: UnsafeMutablePointer<UInt8>? = nil
        var outLen: Int = 0
        let status: Int32 = input.withUnsafeBufferPointer { buf in
            ch_zlib_compress(Int32(format.rawValue), opts.level, buf.baseAddress, buf.count, &outPtr, &outLen, opts.maxOutputLength)
        }
        defer { if let p = outPtr { ch_zlib_free(p) } }
        if status != Int32(CH_ZLIB_OK.rawValue) {
            try throwZlibStatus(status, vm: vm)
        }
        let resultBytes: [UInt8]
        if let p = outPtr, outLen > 0 {
            resultBytes = Array(UnsafeBufferPointer(start: p, count: outLen))
        } else {
            resultBytes = []
        }
        return try wrapOutput(bytes: resultBytes, info: opts.info, vm: vm)
    }

    private static func runDecompress(format: ChZlibFormat, args: UnsafeBufferPointer<JSValue>, vm: JSVM) throws -> JSValue {
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let input = try extractInputBytes(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let opts = try parseOptions(vm.tempRoot(at: optIdx), vm: vm)

        var outPtr: UnsafeMutablePointer<UInt8>? = nil
        var outLen: Int = 0
        let status: Int32 = input.withUnsafeBufferPointer { buf in
            ch_zlib_decompress(Int32(format.rawValue), buf.baseAddress, buf.count, &outPtr, &outLen, opts.maxOutputLength)
        }
        defer { if let p = outPtr { ch_zlib_free(p) } }
        if status != Int32(CH_ZLIB_OK.rawValue) {
            try throwZlibStatus(status, vm: vm)
        }
        let resultBytes: [UInt8]
        if let p = outPtr, outLen > 0 {
            resultBytes = Array(UnsafeBufferPointer(start: p, count: outLen))
        } else {
            resultBytes = []
        }
        return try wrapOutput(bytes: resultBytes, info: opts.info, vm: vm)
    }

    // MARK: - Brotli (Apple Compression framework on macOS/iOS, optional runtime libbrotli on Linux)

    #if canImport(Compression)
    private static func runAppleBrotli(encode: Bool, input: [UInt8], maxOutputLength: Int, vm: JSVM) throws -> [UInt8] {
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        let op: compression_stream_operation = encode ? COMPRESSION_STREAM_ENCODE : COMPRESSION_STREAM_DECODE
        let initSt = compression_stream_init(&stream, op, COMPRESSION_BROTLI)
        guard initSt == COMPRESSION_STATUS_OK else {
            try NodeHelper.throwNodeError(vm: vm, code: "Z_MEM_ERROR", message: "brotli stream init failed", errnoVal: 4)
        }
        defer { compression_stream_destroy(&stream) }

        var output: [UInt8] = []
        var limitExceeded = false
        let chunkSize = 65536
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        var emptyByte: UInt8 = 0
        let status: compression_status = input.withUnsafeBufferPointer { inBuf in
            withUnsafePointer(to: &emptyByte) { emptyPtr in
                stream.src_ptr = inBuf.baseAddress ?? emptyPtr
                stream.src_size = inBuf.count
                while true {
                    let stepStatus: compression_status = chunk.withUnsafeMutableBufferPointer { dstBuf in
                        stream.dst_ptr = dstBuf.baseAddress!
                        stream.dst_size = dstBuf.count
                        let st = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                        let produced = dstBuf.count - stream.dst_size
                        if produced > 0 {
                            if maxOutputLength > 0 && output.count + produced > maxOutputLength {
                                limitExceeded = true
                                return COMPRESSION_STATUS_ERROR
                            }
                            output.append(contentsOf: dstBuf[0..<produced])
                        }
                        return st
                    }
                    if stepStatus == COMPRESSION_STATUS_END {
                        return COMPRESSION_STATUS_END
                    }
                    if stepStatus != COMPRESSION_STATUS_OK {
                        return COMPRESSION_STATUS_ERROR
                    }
                }
            }
        }

        if status != COMPRESSION_STATUS_END {
            if limitExceeded {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_BUFFER_TOO_LARGE", message: "Cannot create a Buffer larger than maxOutputLength", ctorName: "RangeError")
            }
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_ZLIB_BROTLI", message: "brotli \(encode ? "compression" : "decompression") failed", errnoVal: 3)
        }
        return output
    }
    #endif

    // MARK: - Callback Wrapper

    private static func callbackWrap(_ syncFn: @escaping NativeFunction) -> NativeFunction {
        return { vm, thisVal, args in
            guard args.count >= 1, vm.isCallable(args[args.count - 1]) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"callback\" argument must be of type function", ctorName: "TypeError")
            }
            let cbMark = vm.pushTempRoot(args[args.count - 1])
            let thisMark = vm.pushTempRoot(thisVal)
            var leadIndices: [Int] = []
            leadIndices.reserveCapacity(args.count - 1)
            for i in 0..<(args.count - 1) {
                leadIndices.append(vm.pushTempRoot(args[i]))
            }
            defer { vm.popTempRoots(to: cbMark) }

            let leadVals = leadIndices.map { vm.tempRoot(at: $0) }
            do {
                let res = try leadVals.withUnsafeBufferPointer { buf in
                    try syncFn(vm, vm.tempRoot(at: thisMark), buf)
                }
                let resIdx = vm.pushTempRoot(res)
                try NodeHelper.queueBoundMicrotask(vm: vm, callback: vm.tempRoot(at: cbMark), args: [.null, vm.tempRoot(at: resIdx)])
            } catch {
                let errVal = try NodeHelper.extractErrorValue(vm: vm, error: error)
                let errIdx = vm.pushTempRoot(errVal)
                try NodeHelper.queueBoundMicrotask(vm: vm, callback: vm.tempRoot(at: cbMark), args: [vm.tempRoot(at: errIdx)])
            }
            return .undefined
        }
    }

    // MARK: - Sync Native Functions

    private nonisolated(unsafe) static let gzipSyncFn: NativeFunction = { vm, _, args in
        try runCompress(format: CH_ZLIB_GZIP, args: args, vm: vm)
    }

    private nonisolated(unsafe) static let gunzipSyncFn: NativeFunction = { vm, _, args in
        try runDecompress(format: CH_ZLIB_GZIP, args: args, vm: vm)
    }

    private nonisolated(unsafe) static let deflateSyncFn: NativeFunction = { vm, _, args in
        try runCompress(format: CH_ZLIB_ZLIB, args: args, vm: vm)
    }

    private nonisolated(unsafe) static let inflateSyncFn: NativeFunction = { vm, _, args in
        try runDecompress(format: CH_ZLIB_ZLIB, args: args, vm: vm)
    }

    private nonisolated(unsafe) static let deflateRawSyncFn: NativeFunction = { vm, _, args in
        try runCompress(format: CH_ZLIB_RAW, args: args, vm: vm)
    }

    private nonisolated(unsafe) static let inflateRawSyncFn: NativeFunction = { vm, _, args in
        try runDecompress(format: CH_ZLIB_RAW, args: args, vm: vm)
    }

    private nonisolated(unsafe) static let unzipSyncFn: NativeFunction = { vm, _, args in
        try runDecompress(format: CH_ZLIB_AUTO, args: args, vm: vm)
    }

    private nonisolated(unsafe) static let brotliCompressSyncFn: NativeFunction = { vm, _, args in
        #if canImport(Compression)
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }
        let input = try extractInputBytes(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let opts = try parseOptions(vm.tempRoot(at: optIdx), vm: vm)
        let bytes = try runAppleBrotli(encode: true, input: input, maxOutputLength: opts.maxOutputLength, vm: vm)
        return try wrapOutput(bytes: bytes, info: opts.info, vm: vm)
        #else
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNSUPPORTED_OPERATION", message: "Brotli compression is not available on this platform", ctorName: "Error")
        #endif
    }

    private nonisolated(unsafe) static let brotliDecompressSyncFn: NativeFunction = { vm, _, args in
        #if canImport(Compression)
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }
        let input = try extractInputBytes(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let opts = try parseOptions(vm.tempRoot(at: optIdx), vm: vm)
        let bytes = try runAppleBrotli(encode: false, input: input, maxOutputLength: opts.maxOutputLength, vm: vm)
        return try wrapOutput(bytes: bytes, info: opts.info, vm: vm)
        #else
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNSUPPORTED_OPERATION", message: "Brotli decompression is not available on this platform", ctorName: "Error")
        #endif
    }

    private nonisolated(unsafe) static let crc32Fn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let valIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }
        let input = try extractInputBytes(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        var initial: UInt32 = 0
        let vArg = vm.tempRoot(at: valIdx)
        if !vArg.isUndefined {
            guard let n = vArg.asNumber, n.isFinite, n >= 0, n <= Double(UInt32.max), n.rounded() == n else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"value\" is out of range. It must be >= 0 && <= 4294967295", ctorName: "RangeError")
            }
            initial = UInt32(n)
        }
        let crc = input.withUnsafeBufferPointer { buf in
            ch_zlib_crc32(initial, buf.baseAddress, buf.count)
        }
        return .number(Double(crc))
    }

    // MARK: - Streaming Transform Factories

    private static let streamFactoryKey = "__ch_node_zlib_streamFactory"

    private static func ensureStreamFactory(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(streamFactoryKey)
        if vm.isCallable(existing) { return existing }
        let fn = try vm.evaluate("""
        (function makeZlibTransform(Transform, BufferCtor, syncFn, opts) {
            var chunks = [];
            var tr = new Transform(opts);
            tr._transform = function(chunk, encoding, cb) {
                if (typeof chunk === "string") {
                    chunks.push(BufferCtor.from(chunk, encoding || "utf8"));
                } else if (BufferCtor.isBuffer(chunk)) {
                    chunks.push(chunk);
                } else if (ArrayBuffer.isView(chunk)) {
                    chunks.push(BufferCtor.from(chunk.buffer, chunk.byteOffset, chunk.byteLength));
                } else {
                    chunks.push(BufferCtor.from(chunk));
                }
                cb(null);
            };
            tr._flush = function(cb) {
                try {
                    var input = chunks.length === 0 ? BufferCtor.alloc(0) : (chunks.length === 1 ? chunks[0] : BufferCtor.concat(chunks));
                    chunks = [];
                    var out = opts !== undefined ? syncFn(input, opts) : syncFn(input);
                    if (out && out.buffer && !BufferCtor.isBuffer(out)) {
                        cb(null, out.buffer);
                    } else {
                        cb(null, out);
                    }
                } catch (err) {
                    cb(err);
                }
            };
            return tr;
        })
        """, moduleName: "<node:zlib:stream>")
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: streamFactoryKey, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
        return vm.tempRoot(at: mark)
    }

    private static func makeZlibStream(
        syncName: String,
        syncSnapshotKey: String,
        syncFn: @escaping NativeFunction,
        optsVal: JSValue,
        vm: JSVM
    ) throws -> JSValue {
        let optMark = vm.pushTempRoot(optsVal)
        defer { vm.popTempRoots(to: optMark) }
        let streamMod = try NodeStream.ensureStreamModule(on: vm)
        let smIdx = vm.pushTempRoot(streamMod)
        let transformCtor = try vm.getPropertyThrowing(vm.tempRoot(at: smIdx), atomId: vm.internAtom("Transform"))
        let trIdx = vm.pushTempRoot(transformCtor)
        let bufCtor = try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
        let bIdx = vm.pushTempRoot(bufCtor)
        let factory = try ensureStreamFactory(on: vm)
        let fIdx = vm.pushTempRoot(factory)
        let fnVal = try vm.registerNativeFunction(syncFn, name: syncName, length: 2, snapshotKey: syncSnapshotKey)
        let fnIdx = vm.pushTempRoot(fnVal)
        return try vm.call(
            vm.tempRoot(at: fIdx),
            thisVal: .undefined,
            args: [vm.tempRoot(at: trIdx), vm.tempRoot(at: bIdx), vm.tempRoot(at: fnIdx), vm.tempRoot(at: optMark)]
        )
    }

    private nonisolated(unsafe) static let createGzipFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "gzipSync", syncSnapshotKey: "chamois.node.zlib.gzipSync", syncFn: gzipSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
    private nonisolated(unsafe) static let createGunzipFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "gunzipSync", syncSnapshotKey: "chamois.node.zlib.gunzipSync", syncFn: gunzipSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
    private nonisolated(unsafe) static let createDeflateFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "deflateSync", syncSnapshotKey: "chamois.node.zlib.deflateSync", syncFn: deflateSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
    private nonisolated(unsafe) static let createInflateFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "inflateSync", syncSnapshotKey: "chamois.node.zlib.inflateSync", syncFn: inflateSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
    private nonisolated(unsafe) static let createDeflateRawFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "deflateRawSync", syncSnapshotKey: "chamois.node.zlib.deflateRawSync", syncFn: deflateRawSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
    private nonisolated(unsafe) static let createInflateRawFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "inflateRawSync", syncSnapshotKey: "chamois.node.zlib.inflateRawSync", syncFn: inflateRawSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
    private nonisolated(unsafe) static let createUnzipFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "unzipSync", syncSnapshotKey: "chamois.node.zlib.unzipSync", syncFn: unzipSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
    private nonisolated(unsafe) static let createBrotliCompressFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "brotliCompressSync", syncSnapshotKey: "chamois.node.zlib.brotliCompressSync", syncFn: brotliCompressSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
    private nonisolated(unsafe) static let createBrotliDecompressFn: NativeFunction = { vm, _, args in
        try makeZlibStream(syncName: "brotliDecompressSync", syncSnapshotKey: "chamois.node.zlib.brotliDecompressSync", syncFn: brotliDecompressSyncFn, optsVal: args.first ?? .undefined, vm: vm)
    }
}
