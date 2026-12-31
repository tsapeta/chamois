import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// MARK: - node:crypto

enum NodeCrypto {
    static func buildModule(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.defineMethod(on: o(), name: "randomBytes", length: 1, snapshotKey: "chamois.node.crypto.randomBytes", vm: vm, randomBytesFn)
        try NodeHelper.defineMethod(on: o(), name: "randomFillSync", length: 3, snapshotKey: "chamois.node.crypto.randomFillSync", vm: vm, randomFillSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "randomUUID", length: 0, snapshotKey: "chamois.node.crypto.randomUUID", vm: vm, randomUUIDFn)
        try NodeHelper.defineMethod(on: o(), name: "randomInt", length: 2, snapshotKey: "chamois.node.crypto.randomInt", vm: vm, randomIntFn)
        try NodeHelper.defineMethod(on: o(), name: "createHash", length: 1, snapshotKey: "chamois.node.crypto.createHash", vm: vm, createHashFn)
        try NodeHelper.defineMethod(on: o(), name: "createHmac", length: 2, snapshotKey: "chamois.node.crypto.createHmac", vm: vm, createHmacFn)
        try NodeHelper.defineMethod(on: o(), name: "timingSafeEqual", length: 2, snapshotKey: "chamois.node.crypto.timingSafeEqual", vm: vm, timingSafeEqualFn)
        try NodeHelper.defineMethod(on: o(), name: "getHashes", length: 0, snapshotKey: "chamois.node.crypto.getHashes", vm: vm, getHashesFn)

        let webCrypto = vm.getGlobal("crypto")
        if webCrypto.isObject {
            try NodeHelper.setProp(on: o(), name: "webcrypto", value: webCrypto, vm: vm)
        }
        return vm.tempRoot(at: mark)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.crypto.randomBytes"] = randomBytesFn
        map["chamois.node.crypto.randomFillSync"] = randomFillSyncFn
        map["chamois.node.crypto.randomUUID"] = randomUUIDFn
        map["chamois.node.crypto.randomInt"] = randomIntFn
        map["chamois.node.crypto.createHash"] = createHashFn
        map["chamois.node.crypto.createHmac"] = createHmacFn
        map["chamois.node.crypto.timingSafeEqual"] = timingSafeEqualFn
        map["chamois.node.crypto.getHashes"] = getHashesFn
        map["chamois.node.crypto.hash.update"] = hashUpdateFn
        map["chamois.node.crypto.hash.digest"] = hashDigestFn
        map["chamois.node.crypto.hash.copy"] = hashCopyFn
    }

    private static func parseHashAlgo(_ raw: String) -> (id: Int32, name: String, digestLen: Int)? {
        switch raw.lowercased() {
        case "sha1", "sha-1": return (1, "sha1", 20)
        case "sha256", "sha-256": return (2, "sha256", 32)
        case "sha384", "sha-384": return (3, "sha384", 48)
        case "sha512", "sha-512": return (4, "sha512", 64)
        default: return nil
        }
    }

    private static func computeHash(algoId: Int32, data: [UInt8]) -> [UInt8] {
        switch algoId {
        case 1:
            var out = [UInt8](repeating: 0, count: 20)
            data.withUnsafeBufferPointer { db in
                out.withUnsafeMutableBufferPointer { ob in
                    ch_sha1(db.baseAddress, db.count, ob.baseAddress!)
                }
            }
            return out
        case 2:
            var out = [UInt8](repeating: 0, count: 32)
            data.withUnsafeBufferPointer { db in
                out.withUnsafeMutableBufferPointer { ob in
                    ch_sha256(db.baseAddress, db.count, ob.baseAddress!)
                }
            }
            return out
        case 3:
            var out = [UInt8](repeating: 0, count: 48)
            data.withUnsafeBufferPointer { db in
                out.withUnsafeMutableBufferPointer { ob in
                    ch_sha384(db.baseAddress, db.count, ob.baseAddress!)
                }
            }
            return out
        default:
            var out = [UInt8](repeating: 0, count: 64)
            data.withUnsafeBufferPointer { db in
                out.withUnsafeMutableBufferPointer { ob in
                    ch_sha512(db.baseAddress, db.count, ob.baseAddress!)
                }
            }
            return out
        }
    }

    private static func computeHmac(algoId: Int32, key: [UInt8], data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 64)
        var outLen: Int = 0
        key.withUnsafeBufferPointer { kb in
            data.withUnsafeBufferPointer { db in
                out.withUnsafeMutableBufferPointer { ob in
                    _ = ch_hmac(algoId, kb.baseAddress, kb.count, db.baseAddress, db.count, ob.baseAddress!, &outLen)
                }
            }
        }
        return Array(out.prefix(outLen))
    }

    private nonisolated(unsafe) static let randomBytesFn: NativeFunction = { vm, _, args in
        guard let first = args.first, let sizeNum = first.asNumber, sizeNum.isFinite else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"size\" argument must be of type number", ctorName: "TypeError")
        }
        let size = Int(sizeNum)
        if size < 0 || size > Int(Int32.max) {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"size\" is out of range", ctorName: "RangeError")
        }
        var bytes = [UInt8](repeating: 0, count: size)
        if size > 0 {
            let ok = bytes.withUnsafeMutableBytes { ptr in
                ch_random_bytes(ptr.baseAddress, ptr.count)
            }
            if ok == 0 {
                throw VMError.jsException("Error: Failed to generate cryptographic random bytes")
            }
        }
        return try NodeBuffer.makeBuffer(copying: bytes, vm: vm)
    }

    private nonisolated(unsafe) static let randomFillSyncFn: NativeFunction = { vm, _, args in
        guard let bufVal = args.first else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"buffer\" argument must be an instance of Buffer, TypedArray, or DataView", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(bufVal)
        let offArg = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        let sizeArg = args.count >= 3 ? vm.pushTempRoot(args[2]) : -1
        defer { vm.popTempRoots(to: mark) }

        let offset = (offArg >= 0 && !vm.tempRoot(at: offArg).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: offArg))) : 0
        let sizeOpt: Int? = (sizeArg >= 0 && !vm.tempRoot(at: sizeArg).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: sizeArg))) : nil

        try NodeHelper.withMutableBytes(of: vm.tempRoot(at: mark), vm: vm, requireWritable: true) { buf in
            if offset < 0 || offset > buf.count {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"offset\" is out of range", ctorName: "RangeError")
            }
            let sz = sizeOpt ?? (buf.count - offset)
            if sz < 0 || offset + sz > buf.count {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"size\" is out of range", ctorName: "RangeError")
            }
            if sz > 0, let base = buf.baseAddress {
                if ch_random_bytes(base.advanced(by: offset), sz) == 0 {
                    throw VMError.jsException("Error: Failed to generate cryptographic random bytes")
                }
            }
        }
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let randomUUIDFn: NativeFunction = { vm, _, _ in
        var b = [UInt8](repeating: 0, count: 16)
        _ = b.withUnsafeMutableBytes { ch_random_bytes($0.baseAddress, $0.count) }
        b[6] = (b[6] & 0x0F) | 0x40
        b[8] = (b[8] & 0x3F) | 0x80
        let hex: [UInt8] = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(36)
        for i in 0..<16 {
            if i == 4 || i == 6 || i == 8 || i == 10 { out.append(0x2D) }
            out.append(hex[Int(b[i] >> 4)])
            out.append(hex[Int(b[i] & 0x0F)])
        }
        return try vm.allocString(String(decoding: out, as: UTF8.self))
    }

    private nonisolated(unsafe) static let randomIntFn: NativeFunction = { vm, _, args in
        let minVal: Int64
        let maxVal: Int64
        if args.count == 1 {
            minVal = 0
            maxVal = Int64(try vm.toNumberThrowing(args[0]))
        } else if args.count >= 2 {
            minVal = Int64(try vm.toNumberThrowing(args[0]))
            maxVal = Int64(try vm.toNumberThrowing(args[1]))
        } else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "randomInt requires a max argument", ctorName: "TypeError")
        }
        guard maxVal > minVal else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "max must be greater than min", ctorName: "RangeError")
        }
        let range = UInt64(maxVal - minVal)
        // Rejection sampling for unbiased uniform distribution
        let limit = UInt64.max - (UInt64.max % range)
        var randVal: UInt64 = 0
        repeat {
            _ = withUnsafeMutableBytes(of: &randVal) { ch_random_bytes($0.baseAddress, $0.count) }
        } while randVal >= limit
        return .number(Double(minVal + Int64(randVal % range)))
    }

    private static func makeHashOrHmacObject(algoId: Int32, keyBytes: [UInt8]?, vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 10))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let chunks = try vm.allocSVArray(capacity: 4)
        let cIdx = vm.pushTempRoot(chunks)
        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.setProp(on: o(), name: "_algo", value: .number(Double(algoId)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "_chunks", value: vm.tempRoot(at: cIdx), vm: vm)
        try NodeHelper.setProp(on: o(), name: "_finalized", value: .bool(false), vm: vm)
        if let keyBytes {
            let keyBuf = try NodeBuffer.makeBuffer(copying: keyBytes, vm: vm)
            let kIdx = vm.pushTempRoot(keyBuf)
            try NodeHelper.setProp(on: o(), name: "_key", value: vm.tempRoot(at: kIdx), vm: vm)
        }
        try NodeHelper.defineMethod(on: o(), name: "update", length: 2, snapshotKey: "chamois.node.crypto.hash.update", vm: vm, hashUpdateFn)
        try NodeHelper.defineMethod(on: o(), name: "digest", length: 1, snapshotKey: "chamois.node.crypto.hash.digest", vm: vm, hashDigestFn)
        if keyBytes == nil {
            try NodeHelper.defineMethod(on: o(), name: "copy", length: 0, snapshotKey: "chamois.node.crypto.hash.copy", vm: vm, hashCopyFn)
        }
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let createHashFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let algoStr = vm.readString(first) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"algorithm\" argument must be of type string", ctorName: "TypeError")
        }
        guard let algo = parseHashAlgo(algoStr) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_CRYPTO_HASH_UNKNOWN", message: "Digest method '\(algoStr)' not supported", ctorName: "Error")
        }
        return try makeHashOrHmacObject(algoId: algo.id, keyBytes: nil, vm: vm)
    }

    private nonisolated(unsafe) static let createHmacFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let algoStr = vm.readString(first) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"algorithm\" argument must be of type string", ctorName: "TypeError")
        }
        guard let algo = parseHashAlgo(algoStr) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_CRYPTO_HASH_UNKNOWN", message: "Digest method '\(algoStr)' not supported", ctorName: "Error")
        }
        guard args.count >= 2 else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"key\" argument is required", ctorName: "TypeError")
        }
        let keyBytes: [UInt8]
        if let bs = try NodeHelper.extractBytes(from: args[1], vm: vm) {
            keyBytes = bs
        } else if args[1].isString, let s = vm.readString(args[1]) {
            keyBytes = Array(s.utf8)
        } else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"key\" argument must be of type string or an instance of Buffer or TypedArray", ctorName: "TypeError")
        }
        return try makeHashOrHmacObject(algoId: algo.id, keyBytes: keyBytes, vm: vm)
    }

    private nonisolated(unsafe) static let hashUpdateFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let dataIdx = args.count >= 1 ? vm.pushTempRoot(args[0]) : -1
        let encIdx = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        defer { vm.popTempRoots(to: mark) }

        let finVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_finalized"))
        if vm.isTruthy(finVal) {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_CRYPTO_HASH_FINALIZED", message: "Digest already called", ctorName: "Error")
        }
        guard dataIdx >= 0 else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"data\" argument is required", ctorName: "TypeError")
        }
        let dVal = vm.tempRoot(at: dataIdx)
        let bytes: [UInt8]
        if let bs = try NodeHelper.extractBytes(from: dVal, vm: vm) {
            bytes = bs
        } else if dVal.isString, let s = vm.readString(dVal) {
            let encStr: String? = (encIdx >= 0 && !vm.tempRoot(at: encIdx).isUndefined) ? try vm.toJSString(vm.tempRoot(at: encIdx)) : nil
            guard let enc = NodeEncoding.parse(encStr) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(encStr ?? "")", ctorName: "TypeError")
            }
            bytes = NodeHelper.encodeString(s, encoding: enc)
        } else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"data\" argument must be of type string or an instance of Buffer or TypedArray", ctorName: "TypeError")
        }

        let chunkBuf = try NodeBuffer.makeBuffer(copying: bytes, vm: vm)
        let cbIdx = vm.pushTempRoot(chunkBuf)
        let chunksArr = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_chunks"))
        let caIdx = vm.pushTempRoot(chunksArr)
        try vm.arrayPush(arrayVal: vm.tempRoot(at: caIdx), element: vm.tempRoot(at: cbIdx))
        return vm.tempRoot(at: mark)
    }

    private static func collectChunks(_ thisVal: JSValue, vm: JSVM) throws -> [UInt8] {
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        let chunksArr = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_chunks"))
        let caIdx = vm.pushTempRoot(chunksArr)
        let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: caIdx), atomId: vm.internAtom("length"))
        let count = max(0, Int(lenVal.asNumber ?? 0))
        var out: [UInt8] = []
        for i in 0..<count {
            let item = try vm.getPropertyThrowing(vm.tempRoot(at: caIdx), atomId: vm.internAtom("\(i)"))
            if let bs = try NodeHelper.extractBytes(from: item, vm: vm) {
                out.append(contentsOf: bs)
            }
        }
        return out
    }

    private nonisolated(unsafe) static let hashDigestFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let encIdx = args.count >= 1 ? vm.pushTempRoot(args[0]) : -1
        defer { vm.popTempRoots(to: mark) }

        let finVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_finalized"))
        if vm.isTruthy(finVal) {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_CRYPTO_HASH_FINALIZED", message: "Digest already called", ctorName: "Error")
        }
        try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "_finalized", value: .bool(true), vm: vm)

        let algoId = Int32((try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_algo"))).asNumber ?? 2)
        let data = try collectChunks(vm.tempRoot(at: mark), vm: vm)
        let keyVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_key"))
        let digest: [UInt8]
        if let keyBytes = try NodeHelper.extractBytes(from: keyVal, vm: vm) {
            digest = computeHmac(algoId: algoId, key: keyBytes, data: data)
        } else {
            digest = computeHash(algoId: algoId, data: data)
        }

        if encIdx >= 0 && !vm.tempRoot(at: encIdx).isUndefined {
            let encStr = try vm.toJSString(vm.tempRoot(at: encIdx))
            if encStr != "buffer" {
                guard let enc = NodeEncoding.parse(encStr) else {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(encStr)", ctorName: "TypeError")
                }
                let decoded = digest.withUnsafeBufferPointer { NodeHelper.decodeBytes($0, encoding: enc) }
                return try vm.allocString(decoded)
            }
        }
        return try NodeBuffer.makeBuffer(copying: digest, vm: vm)
    }

    private nonisolated(unsafe) static let hashCopyFn: NativeFunction = { vm, thisVal, _ in
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        let finVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_finalized"))
        if vm.isTruthy(finVal) {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_CRYPTO_HASH_FINALIZED", message: "Digest already called", ctorName: "Error")
        }
        let algoId = Int32((try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_algo"))).asNumber ?? 2)
        let data = try collectChunks(vm.tempRoot(at: mark), vm: vm)
        let clone = try makeHashOrHmacObject(algoId: algoId, keyBytes: nil, vm: vm)
        let clIdx = vm.pushTempRoot(clone)
        if !data.isEmpty {
            let buf = try NodeBuffer.makeBuffer(copying: data, vm: vm)
            let bIdx = vm.pushTempRoot(buf)
            let chunksArr = try vm.getPropertyThrowing(vm.tempRoot(at: clIdx), atomId: vm.internAtom("_chunks"))
            let caIdx = vm.pushTempRoot(chunksArr)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: caIdx), element: vm.tempRoot(at: bIdx))
        }
        return vm.tempRoot(at: clIdx)
    }

    private nonisolated(unsafe) static let timingSafeEqualFn: NativeFunction = { vm, _, args in
        guard args.count >= 2,
              let a = try NodeHelper.extractBytes(from: args[0], vm: vm),
              let b = try NodeHelper.extractBytes(from: args[1], vm: vm) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "Arguments must be Buffer, TypedArray, or DataView instances", ctorName: "TypeError")
        }
        guard a.count == b.count else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_CRYPTO_TIMING_SAFE_EQUAL_LENGTH", message: "Input buffers must have the same byte length", ctorName: "RangeError")
        }
        let eq = a.withUnsafeBufferPointer { ab in
            b.withUnsafeBufferPointer { bb in
                ch_timing_safe_equal(ab.baseAddress, bb.baseAddress, a.count) != 0
            }
        }
        return .bool(eq)
    }

    private nonisolated(unsafe) static let getHashesFn: NativeFunction = { vm, _, _ in
        let names = ["sha1", "sha256", "sha384", "sha512"]
        let arr = try vm.allocSVArray(capacity: names.count)
        let mark = vm.pushTempRoot(arr)
        defer { vm.popTempRoots(to: mark) }
        for n in names {
            let s = try vm.allocString(n)
            let sIdx = vm.pushTempRoot(s)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: vm.tempRoot(at: sIdx))
            vm.popTempRoots(to: sIdx)
        }
        return vm.tempRoot(at: mark)
    }
}

// MARK: - node:events

enum NodeEvents {
    private static let internalCtorName = "__ch_node_EventEmitter"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let ctor = try ensureEventEmitter(on: vm)
        let mark = vm.pushTempRoot(ctor)
        defer { vm.popTempRoots(to: mark) }
        // In Node.js, `require("events")` returns EventEmitter itself, with `.EventEmitter` and `.once` attached.
        try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "EventEmitter", value: vm.tempRoot(at: mark), vm: vm)
        return vm.tempRoot(at: mark)
    }

    @discardableResult
    static func ensureEventEmitter(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(internalCtorName)
        if existing.isObject || vm.isCallable(existing) { return existing }

        let protoPtr = try vm.allocObjectCell(inlineCap: 20)
        let protoMark = vm.pushTempRoot(.object(protoPtr))
        defer { vm.popTempRoots(to: protoMark) }

        let ctor = try vm.registerNativeFunction(
            eeConstructFn,
            name: "EventEmitter",
            length: 0,
            isConstructor: true,
            constructor: eeConstructFn,
            prototype: vm.tempRoot(at: protoMark).asPtr!,
            snapshotKey: "chamois.node.events.EventEmitter"
        )
        let ctorIdx = vm.pushTempRoot(ctor)
        try NodeHelper.setProp(on: vm.tempRoot(at: protoMark), name: "constructor", value: vm.tempRoot(at: ctorIdx), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: ctorIdx), name: "defaultMaxListeners", value: .number(10), vm: vm)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: ctorIdx), name: "once", length: 2, snapshotKey: "chamois.node.events.staticOnce", vm: vm, eeStaticOnceFn)

        let p = { vm.tempRoot(at: protoMark) }
        try NodeHelper.defineMethod(on: p(), name: "on", length: 2, snapshotKey: "chamois.node.events.on", vm: vm, eeOnFn)
        try NodeHelper.defineMethod(on: p(), name: "addListener", length: 2, snapshotKey: "chamois.node.events.addListener", vm: vm, eeOnFn)
        try NodeHelper.defineMethod(on: p(), name: "prependListener", length: 2, snapshotKey: "chamois.node.events.prependListener", vm: vm, eePrependFn)
        try NodeHelper.defineMethod(on: p(), name: "once", length: 2, snapshotKey: "chamois.node.events.once", vm: vm, eeOnceFn)
        try NodeHelper.defineMethod(on: p(), name: "prependOnceListener", length: 2, snapshotKey: "chamois.node.events.prependOnceListener", vm: vm, eePrependOnceFn)
        try NodeHelper.defineMethod(on: p(), name: "off", length: 2, snapshotKey: "chamois.node.events.off", vm: vm, eeRemoveFn)
        try NodeHelper.defineMethod(on: p(), name: "removeListener", length: 2, snapshotKey: "chamois.node.events.removeListener", vm: vm, eeRemoveFn)
        try NodeHelper.defineMethod(on: p(), name: "removeAllListeners", length: 1, snapshotKey: "chamois.node.events.removeAllListeners", vm: vm, eeRemoveAllFn)
        try NodeHelper.defineMethod(on: p(), name: "emit", length: 1, snapshotKey: "chamois.node.events.emit", vm: vm, eeEmitFn)
        try NodeHelper.defineMethod(on: p(), name: "listeners", length: 1, snapshotKey: "chamois.node.events.listeners", vm: vm, eeListenersFn)
        try NodeHelper.defineMethod(on: p(), name: "rawListeners", length: 1, snapshotKey: "chamois.node.events.rawListeners", vm: vm, eeRawListenersFn)
        try NodeHelper.defineMethod(on: p(), name: "listenerCount", length: 1, snapshotKey: "chamois.node.events.listenerCount", vm: vm, eeListenerCountFn)
        try NodeHelper.defineMethod(on: p(), name: "eventNames", length: 0, snapshotKey: "chamois.node.events.eventNames", vm: vm, eeEventNamesFn)
        try NodeHelper.defineMethod(on: p(), name: "setMaxListeners", length: 1, snapshotKey: "chamois.node.events.setMaxListeners", vm: vm, eeSetMaxFn)
        try NodeHelper.defineMethod(on: p(), name: "getMaxListeners", length: 0, snapshotKey: "chamois.node.events.getMaxListeners", vm: vm, eeGetMaxFn)

        try vm.defineBuiltin(.object(vm.globalObject), name: internalCtorName, value: vm.tempRoot(at: ctorIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: ctorIdx)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.events.EventEmitter"] = eeConstructFn
        map["chamois.node.events.staticOnce"] = eeStaticOnceFn
        map["chamois.node.events.on"] = eeOnFn
        map["chamois.node.events.addListener"] = eeOnFn
        map["chamois.node.events.prependListener"] = eePrependFn
        map["chamois.node.events.once"] = eeOnceFn
        map["chamois.node.events.prependOnceListener"] = eePrependOnceFn
        map["chamois.node.events.off"] = eeRemoveFn
        map["chamois.node.events.removeListener"] = eeRemoveFn
        map["chamois.node.events.removeAllListeners"] = eeRemoveAllFn
        map["chamois.node.events.emit"] = eeEmitFn
        map["chamois.node.events.listeners"] = eeListenersFn
        map["chamois.node.events.rawListeners"] = eeRawListenersFn
        map["chamois.node.events.listenerCount"] = eeListenerCountFn
        map["chamois.node.events.eventNames"] = eeEventNamesFn
        map["chamois.node.events.setMaxListeners"] = eeSetMaxFn
        map["chamois.node.events.getMaxListeners"] = eeGetMaxFn
        map["chamois.node.events.onceWrapper"] = eeOnceWrapperFn
    }

    static func registerSnapshotConstructors(into map: inout [String: NativeFunction]) {
        map["chamois.node.events.EventEmitter"] = eeConstructFn
    }

    private nonisolated(unsafe) static let eeConstructFn: NativeFunction = { vm, thisVal, _ in
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        let target: JSValue
        if thisVal.isObject {
            target = vm.tempRoot(at: mark)
        } else {
            let ctor = try ensureEventEmitter(on: vm)
            let cIdx = vm.pushTempRoot(ctor)
            let proto = try vm.getPropertyThrowing(vm.tempRoot(at: cIdx), atomId: vm.internAtom("prototype"))
            let pIdx = vm.pushTempRoot(proto)
            target = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: vm.tempRoot(at: pIdx).asPtr))
        }
        let tIdx = vm.pushTempRoot(target)
        let eventsObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
        let eIdx = vm.pushTempRoot(eventsObj)
        try NodeHelper.setProp(on: vm.tempRoot(at: tIdx), name: "_events", value: vm.tempRoot(at: eIdx), vm: vm)
        return vm.tempRoot(at: tIdx)
    }

    private static func ensureEventsMap(_ thisVal: JSValue, vm: JSVM) throws -> JSValue {
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        let existing = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_events"))
        if existing.isObject { return existing }
        let fresh = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
        let fIdx = vm.pushTempRoot(fresh)
        try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "_events", value: vm.tempRoot(at: fIdx), vm: vm)
        return vm.tempRoot(at: fIdx)
    }

    private static func addEventListener(vm: JSVM, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>, prepend: Bool, once: Bool) throws -> JSValue {
        guard args.count >= 2, vm.isCallable(args[1]) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"listener\" argument must be of type function", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(thisVal)
        let evArg = vm.pushTempRoot(args[0])
        let fnArg = vm.pushTempRoot(args[1])
        defer { vm.popTempRoots(to: mark) }

        let key = try vm.toPropertyKey(vm.tempRoot(at: evArg))
        let evAtom = vm.internAtom(key)

        var toStoreIdx = fnArg
        if once {
            // Create a snapshot-safe wrapper carrying `.listener`, `._emitter`, `._eventKey`
            let wrapFn = try vm.registerNativeFunction(eeOnceWrapperFn, name: "bound onceWrapper", length: 0, snapshotKey: "chamois.node.events.onceWrapper")
            let wIdx = vm.pushTempRoot(wrapFn)
            try NodeHelper.setProp(on: vm.tempRoot(at: wIdx), name: "listener", value: vm.tempRoot(at: fnArg), vm: vm)
            try NodeHelper.setProp(on: vm.tempRoot(at: wIdx), name: "_emitter", value: vm.tempRoot(at: mark), vm: vm)
            try NodeHelper.setStringProp(on: vm.tempRoot(at: wIdx), name: "_eventKey", value: key, vm: vm)
            try NodeHelper.setProp(on: vm.tempRoot(at: wIdx), name: "_self", value: vm.tempRoot(at: wIdx), vm: vm)
            // Bind `this` of wrapper to itself via a closure? Even simpler: eeEmitFn passes wrapper via `_curWrap` or calls directly!
            // Store a small descriptor `{ fn, listener, once: true }`? No, Node's `rawListeners` returns callable wrappers.
            // `eeEmitFn` handles `entry.listener != undefined` directly so we don't need closure state!
            toStoreIdx = wIdx
        }

        let mapObj = try ensureEventsMap(vm.tempRoot(at: mark), vm: vm)
        let mIdx = vm.pushTempRoot(mapObj)
        let existing = try vm.getPropertyThrowing(vm.tempRoot(at: mIdx), atomId: evAtom)
        if existing.isObject {
            let listIdx = vm.pushTempRoot(existing)
            if prepend {
                let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: listIdx), atomId: vm.internAtom("length"))
                let len = max(0, Int(lenVal.asNumber ?? 0))
                let newArr = try vm.allocSVArray(capacity: len + 1)
                let naIdx = vm.pushTempRoot(newArr)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: naIdx), element: vm.tempRoot(at: toStoreIdx))
                for i in 0..<len {
                    let item = try vm.getPropertyThrowing(vm.tempRoot(at: listIdx), atomId: vm.internAtom("\(i)"))
                    let itIdx = vm.pushTempRoot(item)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: naIdx), element: vm.tempRoot(at: itIdx))
                    vm.popTempRoots(to: itIdx)
                }
                try vm.setProperty(vm.tempRoot(at: mIdx), atomId: evAtom, value: vm.tempRoot(at: naIdx))
            } else {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: listIdx), element: vm.tempRoot(at: toStoreIdx))
            }
        } else {
            let newArr = try vm.allocSVArray(capacity: 2)
            let naIdx = vm.pushTempRoot(newArr)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: naIdx), element: vm.tempRoot(at: toStoreIdx))
            try vm.setProperty(vm.tempRoot(at: mIdx), atomId: evAtom, value: vm.tempRoot(at: naIdx))
        }
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let eeOnceWrapperFn: NativeFunction = { vm, thisVal, args in
        // Fallback if invoked manually via `rawListeners()[0](...)`
        return .undefined
    }

    private nonisolated(unsafe) static let eeOnFn: NativeFunction = { vm, thisVal, args in
        try addEventListener(vm: vm, thisVal: thisVal, args: args, prepend: false, once: false)
    }
    private nonisolated(unsafe) static let eePrependFn: NativeFunction = { vm, thisVal, args in
        try addEventListener(vm: vm, thisVal: thisVal, args: args, prepend: true, once: false)
    }
    private nonisolated(unsafe) static let eeOnceFn: NativeFunction = { vm, thisVal, args in
        try addEventListener(vm: vm, thisVal: thisVal, args: args, prepend: false, once: true)
    }
    private nonisolated(unsafe) static let eePrependOnceFn: NativeFunction = { vm, thisVal, args in
        try addEventListener(vm: vm, thisVal: thisVal, args: args, prepend: true, once: true)
    }

    private nonisolated(unsafe) static let eeRemoveFn: NativeFunction = { vm, thisVal, args in
        guard args.count >= 2 else { return thisVal }
        let mark = vm.pushTempRoot(thisVal)
        let evArg = vm.pushTempRoot(args[0])
        let fnArg = vm.pushTempRoot(args[1])
        defer { vm.popTempRoots(to: mark) }

        let key = try vm.toPropertyKey(vm.tempRoot(at: evArg))
        let evAtom = vm.internAtom(key)
        let mapObj = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_events"))
        guard mapObj.isObject else { return vm.tempRoot(at: mark) }
        let mIdx = vm.pushTempRoot(mapObj)
        let list = try vm.getPropertyThrowing(vm.tempRoot(at: mIdx), atomId: evAtom)
        guard list.isObject else { return vm.tempRoot(at: mark) }
        let lIdx = vm.pushTempRoot(list)

        let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("length"))
        let len = max(0, Int(lenVal.asNumber ?? 0))
        let targetFn = vm.tempRoot(at: fnArg)
        var removeIndex = -1
        for i in (0..<len).reversed() {
            let item = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("\(i)"))
            let itIdx = vm.pushTempRoot(item)
            let directMatch = vm.tempRoot(at: itIdx) == targetFn
            var wrapMatch = false
            if !directMatch {
                let inner = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: vm.internAtom("listener"))
                wrapMatch = (inner == targetFn)
            }
            vm.popTempRoots(to: itIdx)
            if directMatch || wrapMatch {
                removeIndex = i
                break
            }
        }
        if removeIndex >= 0 {
            if len == 1 {
                try vm.setProperty(vm.tempRoot(at: mIdx), atomId: evAtom, value: .undefined)
            } else {
                let newArr = try vm.allocSVArray(capacity: len - 1)
                let naIdx = vm.pushTempRoot(newArr)
                for i in 0..<len where i != removeIndex {
                    let item = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("\(i)"))
                    let itIdx = vm.pushTempRoot(item)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: naIdx), element: vm.tempRoot(at: itIdx))
                    vm.popTempRoots(to: itIdx)
                }
                try vm.setProperty(vm.tempRoot(at: mIdx), atomId: evAtom, value: vm.tempRoot(at: naIdx))
            }
        }
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let eeRemoveAllFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let evArg = args.count >= 1 ? vm.pushTempRoot(args[0]) : -1
        defer { vm.popTempRoots(to: mark) }

        if evArg < 0 || vm.tempRoot(at: evArg).isUndefined {
            let fresh = JSValue.object(try vm.allocObjectCell(inlineCap: 4, proto: .null))
            let fIdx = vm.pushTempRoot(fresh)
            try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "_events", value: vm.tempRoot(at: fIdx), vm: vm)
            return vm.tempRoot(at: mark)
        }
        let key = try vm.toPropertyKey(vm.tempRoot(at: evArg))
        let mapObj = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_events"))
        if mapObj.isObject {
            let mIdx = vm.pushTempRoot(mapObj)
            try vm.setProperty(vm.tempRoot(at: mIdx), atomId: vm.internAtom(key), value: .undefined)
        }
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let eeEmitFn: NativeFunction = { vm, thisVal, args in
        guard let evVal = args.first else { return .bool(false) }
        let mark = vm.pushTempRoot(thisVal)
        let evIdx = vm.pushTempRoot(evVal)
        var callArgIndices: [Int] = []
        for i in 1..<args.count {
            callArgIndices.append(vm.pushTempRoot(args[i]))
        }
        defer { vm.popTempRoots(to: mark) }

        let key = try vm.toPropertyKey(vm.tempRoot(at: evIdx))
        let evAtom = vm.internAtom(key)
        let mapObj = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_events"))
        var hasListeners = false
        var snapshotIndices: [Int] = []

        if mapObj.isObject {
            let mIdx = vm.pushTempRoot(mapObj)
            let list = try vm.getPropertyThrowing(vm.tempRoot(at: mIdx), atomId: evAtom)
            if list.isObject {
                let lIdx = vm.pushTempRoot(list)
                let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("length"))
                let len = max(0, Int(lenVal.asNumber ?? 0))
                if len > 0 {
                    hasListeners = true
                    for i in 0..<len {
                        let item = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("\(i)"))
                        snapshotIndices.append(vm.pushTempRoot(item))
                    }
                }
            }
        }

        if !hasListeners {
            if key == "error" {
                if let firstErr = callArgIndices.first {
                    throw vm.throwJSValue(vm.tempRoot(at: firstErr))
                }
                throw VMError.jsException("Error: Unhandled error event")
            }
            return .bool(false)
        }

        for idx in snapshotIndices {
            let entry = vm.tempRoot(at: idx)
            let inner = try vm.getPropertyThrowing(entry, atomId: vm.internAtom("listener"))
            if vm.isCallable(inner) {
                let innerIdx = vm.pushTempRoot(inner)
                _ = try [vm.tempRoot(at: evIdx), vm.tempRoot(at: innerIdx)].withUnsafeBufferPointer {
                    try eeRemoveFn(vm, vm.tempRoot(at: mark), $0)
                }
                let liveArgs = callArgIndices.map { vm.tempRoot(at: $0) }
                _ = try vm.call(vm.tempRoot(at: innerIdx), thisVal: vm.tempRoot(at: mark), args: liveArgs)
                vm.popTempRoots(to: innerIdx)
            } else if vm.isCallable(entry) {
                let liveArgs = callArgIndices.map { vm.tempRoot(at: $0) }
                _ = try vm.call(vm.tempRoot(at: idx), thisVal: vm.tempRoot(at: mark), args: liveArgs)
            }
        }
        return .bool(true)
    }

    private static func copyListeners(vm: JSVM, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>, unwrapOnce: Bool) throws -> JSValue {
        let out = try vm.allocSVArray(capacity: 4)
        let outMark = vm.pushTempRoot(out)
        let thisIdx = vm.pushTempRoot(thisVal)
        let evArg = args.count >= 1 ? vm.pushTempRoot(args[0]) : -1
        defer { vm.popTempRoots(to: outMark) }

        guard evArg >= 0 else { return vm.tempRoot(at: outMark) }
        let key = try vm.toPropertyKey(vm.tempRoot(at: evArg))
        let mapObj = try vm.getPropertyThrowing(vm.tempRoot(at: thisIdx), atomId: vm.internAtom("_events"))
        guard mapObj.isObject else { return vm.tempRoot(at: outMark) }
        let mIdx = vm.pushTempRoot(mapObj)
        let list = try vm.getPropertyThrowing(vm.tempRoot(at: mIdx), atomId: vm.internAtom(key))
        guard list.isObject else { return vm.tempRoot(at: outMark) }
        let lIdx = vm.pushTempRoot(list)
        let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("length"))
        let len = max(0, Int(lenVal.asNumber ?? 0))
        for i in 0..<len {
            let item = try vm.getPropertyThrowing(vm.tempRoot(at: lIdx), atomId: vm.internAtom("\(i)"))
            let itIdx = vm.pushTempRoot(item)
            if unwrapOnce {
                let inner = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: vm.internAtom("listener"))
                let valToPush = vm.isCallable(inner) ? inner : vm.tempRoot(at: itIdx)
                let pIdx = vm.pushTempRoot(valToPush)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outMark), element: vm.tempRoot(at: pIdx))
            } else {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outMark), element: vm.tempRoot(at: itIdx))
            }
            vm.popTempRoots(to: itIdx)
        }
        return vm.tempRoot(at: outMark)
    }

    private nonisolated(unsafe) static let eeListenersFn: NativeFunction = { vm, thisVal, args in
        try copyListeners(vm: vm, thisVal: thisVal, args: args, unwrapOnce: true)
    }
    private nonisolated(unsafe) static let eeRawListenersFn: NativeFunction = { vm, thisVal, args in
        try copyListeners(vm: vm, thisVal: thisVal, args: args, unwrapOnce: false)
    }

    private nonisolated(unsafe) static let eeListenerCountFn: NativeFunction = { vm, thisVal, args in
        guard let evVal = args.first else { return .number(0) }
        let mark = vm.pushTempRoot(thisVal)
        let evIdx = vm.pushTempRoot(evVal)
        defer { vm.popTempRoots(to: mark) }
        let key = try vm.toPropertyKey(vm.tempRoot(at: evIdx))
        let mapObj = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_events"))
        guard mapObj.isObject else { return .number(0) }
        let mIdx = vm.pushTempRoot(mapObj)
        let list = try vm.getPropertyThrowing(vm.tempRoot(at: mIdx), atomId: vm.internAtom(key))
        guard list.isObject else { return .number(0) }
        let lenVal = try vm.getPropertyThrowing(list, atomId: vm.internAtom("length"))
        return .number(Double(max(0, Int(lenVal.asNumber ?? 0))))
    }

    private nonisolated(unsafe) static let eeEventNamesFn: NativeFunction = { vm, thisVal, _ in
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        let arr = try vm.allocSVArray(capacity: 4)
        let aIdx = vm.pushTempRoot(arr)
        let mapObj = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_events"))
        guard mapObj.isObject else { return vm.tempRoot(at: aIdx) }
        let mIdx = vm.pushTempRoot(mapObj)
        let keys = try vm.ownEnumerableKeys(vm.tempRoot(at: mIdx))
        for k in keys {
            let list = try vm.getPropertyThrowing(vm.tempRoot(at: mIdx), atomId: vm.internAtom(k))
            if list.isObject {
                let len = Int((try vm.getPropertyThrowing(list, atomId: vm.internAtom("length"))).asNumber ?? 0)
                if len > 0 {
                    let s = try vm.allocString(k)
                    let sIdx = vm.pushTempRoot(s)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: aIdx), element: vm.tempRoot(at: sIdx))
                    vm.popTempRoots(to: sIdx)
                }
            }
        }
        return vm.tempRoot(at: aIdx)
    }

    private nonisolated(unsafe) static let eeSetMaxFn: NativeFunction = { vm, thisVal, args in
        let n = Int(try vm.toNumberThrowing(args.first ?? .number(10)))
        if n < 0 {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"n\" is out of range", ctorName: "RangeError")
        }
        try NodeHelper.setProp(on: thisVal, name: "_maxListeners", value: .number(Double(n)), vm: vm)
        return thisVal
    }

    private nonisolated(unsafe) static let eeGetMaxFn: NativeFunction = { vm, thisVal, _ in
        let mark = vm.pushTempRoot(thisVal)
        defer { vm.popTempRoots(to: mark) }
        let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("_maxListeners"))
        if let n = v.asNumber { return .number(n) }
        let ctor = vm.getGlobal(internalCtorName)
        if ctor.isObject || vm.isCallable(ctor) {
            let defVal = try vm.getPropertyThrowing(ctor, atomId: vm.internAtom("defaultMaxListeners"))
            if let d = defVal.asNumber { return .number(d) }
        }
        return .number(10)
    }

    private nonisolated(unsafe) static let eeStaticOnceFn: NativeFunction = { vm, _, args in
        guard args.count >= 2 else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "events.once requires emitter and event name", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(args[0])
        let evIdx = vm.pushTempRoot(args[1])
        defer { vm.popTempRoots(to: mark) }

        let helperCode = """
        (function(emitter, name) {
            return new Promise(function(resolve, reject) {
                function onEvent() {
                    if (name !== "error" && typeof emitter.off === "function") emitter.off("error", onError);
                    resolve(Array.prototype.slice.call(arguments));
                }
                function onError(err) {
                    if (typeof emitter.off === "function") emitter.off(name, onEvent);
                    reject(err);
                }
                emitter.once(name, onEvent);
                if (name !== "error") emitter.once("error", onError);
            });
        })
        """
        let fn = try vm.evaluate(helperCode, moduleName: "<node:events:once>")
        let fnIdx = vm.pushTempRoot(fn)
        return try vm.call(vm.tempRoot(at: fnIdx), thisVal: .undefined, args: [vm.tempRoot(at: mark), vm.tempRoot(at: evIdx)])
    }
}
