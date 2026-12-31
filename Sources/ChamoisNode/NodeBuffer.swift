import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// Implements `node:buffer` and `globalThis.Buffer` (a true `Uint8Array` subclass).
enum NodeBuffer {
    private static let internalCtorName = "__ch_node_Buffer"

    /// Ensures the `Buffer` constructor and `Buffer.prototype` exist on `vm`.
    @discardableResult
    static func ensureInstalled(on vm: JSVM, installGlobal: Bool) throws -> JSValue {
        let existing = vm.getGlobal(internalCtorName)
        if existing.isObject || vm.isCallable(existing) {
            if installGlobal {
                let mark = vm.pushTempRoot(existing)
                defer { vm.popTempRoots(to: mark) }
                try vm.setGlobal("Buffer", vm.tempRoot(at: mark))
            }
            return existing
        }

        // A lazy `Buffer` can run after the program changed the global `Uint8Array`, so this does not read the global.
        let emptyArray = try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: 0).typedArray
        let u8ProtoIdx = vm.pushTempRoot(try vm.getPrototypeOfThrowing(emptyArray))
        defer { vm.popTempRoots(to: u8ProtoIdx) }
        let u8Mark = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: u8ProtoIdx), atomId: vm.internAtom("constructor")))

        guard let u8ProtoPtr = vm.tempRoot(at: u8ProtoIdx).asPtr else {
            throw VMError.jsException("Error: Uint8Array.prototype is unavailable")
        }
        let bufProtoPtr = try vm.allocObjectCell(inlineCap: 16, proto: u8ProtoPtr)
        let bufProtoIdx = vm.pushTempRoot(.object(bufProtoPtr))

        let bufCtor = try vm.registerNativeFunction(
            bufferCallFn,
            name: "Buffer",
            length: 1,
            isConstructor: true,
            constructor: bufferConstructFn,
            prototype: vm.tempRoot(at: bufProtoIdx).asPtr!,
            snapshotKey: "chamois.node.buffer.Buffer"
        )
        let bufCtorIdx = vm.pushTempRoot(bufCtor)

        // Set Buffer.[[Prototype]] = Uint8Array so static inheritance works cleanly.
        _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: bufCtorIdx), vm.tempRoot(at: u8Mark))
        try NodeHelper.setProp(on: vm.tempRoot(at: bufProtoIdx), name: "constructor", value: vm.tempRoot(at: bufCtorIdx), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: bufCtorIdx), name: "poolSize", value: .number(8192), vm: vm)

        // Static methods on Buffer
        let c = { vm.tempRoot(at: bufCtorIdx) }
        try NodeHelper.defineMethod(on: c(), name: "from", length: 3, snapshotKey: "chamois.node.buffer.from", vm: vm, bufferFromFn)
        try NodeHelper.defineMethod(on: c(), name: "alloc", length: 3, snapshotKey: "chamois.node.buffer.alloc", vm: vm, bufferAllocFn)
        try NodeHelper.defineMethod(on: c(), name: "allocUnsafe", length: 1, snapshotKey: "chamois.node.buffer.allocUnsafe", vm: vm, bufferAllocUnsafeFn)
        try NodeHelper.defineMethod(on: c(), name: "allocUnsafeSlow", length: 1, snapshotKey: "chamois.node.buffer.allocUnsafeSlow", vm: vm, bufferAllocUnsafeFn)
        try NodeHelper.defineMethod(on: c(), name: "concat", length: 2, snapshotKey: "chamois.node.buffer.concat", vm: vm, bufferConcatFn)
        try NodeHelper.defineMethod(on: c(), name: "isBuffer", length: 1, snapshotKey: "chamois.node.buffer.isBuffer", vm: vm, bufferIsBufferFn)
        try NodeHelper.defineMethod(on: c(), name: "isEncoding", length: 1, snapshotKey: "chamois.node.buffer.isEncoding", vm: vm, bufferIsEncodingFn)
        try NodeHelper.defineMethod(on: c(), name: "byteLength", length: 2, snapshotKey: "chamois.node.buffer.byteLength", vm: vm, bufferByteLengthFn)
        try NodeHelper.defineMethod(on: c(), name: "compare", length: 2, snapshotKey: "chamois.node.buffer.compareStatic", vm: vm, bufferCompareStaticFn)

        // Prototype methods on Buffer.prototype
        let p = { vm.tempRoot(at: bufProtoIdx) }
        try NodeHelper.defineMethod(on: p(), name: "toString", length: 3, snapshotKey: "chamois.node.buffer.proto.toString", vm: vm, protoToStringFn)
        try NodeHelper.defineMethod(on: p(), name: "toJSON", length: 0, snapshotKey: "chamois.node.buffer.proto.toJSON", vm: vm, protoToJSONFn)
        try NodeHelper.defineMethod(on: p(), name: "write", length: 4, snapshotKey: "chamois.node.buffer.proto.write", vm: vm, protoWriteFn)
        try NodeHelper.defineMethod(on: p(), name: "slice", length: 2, snapshotKey: "chamois.node.buffer.proto.slice", vm: vm, protoSubarrayFn)
        try NodeHelper.defineMethod(on: p(), name: "subarray", length: 2, snapshotKey: "chamois.node.buffer.proto.subarray", vm: vm, protoSubarrayFn)
        try NodeHelper.defineMethod(on: p(), name: "copy", length: 4, snapshotKey: "chamois.node.buffer.proto.copy", vm: vm, protoCopyFn)
        try NodeHelper.defineMethod(on: p(), name: "fill", length: 4, snapshotKey: "chamois.node.buffer.proto.fill", vm: vm, protoFillFn)
        try NodeHelper.defineMethod(on: p(), name: "indexOf", length: 3, snapshotKey: "chamois.node.buffer.proto.indexOf", vm: vm, protoIndexOfFn)
        try NodeHelper.defineMethod(on: p(), name: "lastIndexOf", length: 3, snapshotKey: "chamois.node.buffer.proto.lastIndexOf", vm: vm, protoLastIndexOfFn)
        try NodeHelper.defineMethod(on: p(), name: "includes", length: 3, snapshotKey: "chamois.node.buffer.proto.includes", vm: vm, protoIncludesFn)
        try NodeHelper.defineMethod(on: p(), name: "equals", length: 1, snapshotKey: "chamois.node.buffer.proto.equals", vm: vm, protoEqualsFn)
        try NodeHelper.defineMethod(on: p(), name: "compare", length: 5, snapshotKey: "chamois.node.buffer.proto.compare", vm: vm, protoCompareFn)
        try NodeHelper.defineMethod(on: p(), name: "swap16", length: 0, snapshotKey: "chamois.node.buffer.proto.swap16", vm: vm, protoSwap16Fn)
        try NodeHelper.defineMethod(on: p(), name: "swap32", length: 0, snapshotKey: "chamois.node.buffer.proto.swap32", vm: vm, protoSwap32Fn)
        try NodeHelper.defineMethod(on: p(), name: "swap64", length: 0, snapshotKey: "chamois.node.buffer.proto.swap64", vm: vm, protoSwap64Fn)

        // Binary readers & writers
        for (name, fn) in binaryProtoMethods {
            try NodeHelper.defineMethod(on: p(), name: name, length: 1, snapshotKey: "chamois.node.buffer.proto.\(name)", vm: vm, fn)
        }

        // Store on non-enumerable internal global so stateless snapshot functions can always find Buffer.prototype.
        try vm.defineBuiltin(.object(vm.globalObject), name: internalCtorName, value: vm.tempRoot(at: bufCtorIdx), attrs: .builtinMethod)
        if installGlobal {
            try vm.setGlobal("Buffer", vm.tempRoot(at: bufCtorIdx))
        }
        return vm.tempRoot(at: bufCtorIdx)
    }

    static func buildModule(on vm: JSVM) throws -> JSValue {
        let ctor = try ensureInstalled(on: vm, installGlobal: false)
        let ctorMark = vm.pushTempRoot(ctor)
        defer { vm.popTempRoots(to: ctorMark) }

        let mod = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
        let modIdx = vm.pushTempRoot(mod)
        try NodeHelper.setProp(on: vm.tempRoot(at: modIdx), name: "Buffer", value: vm.tempRoot(at: ctorMark), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: modIdx), name: "SlowBuffer", value: vm.tempRoot(at: ctorMark), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: modIdx), name: "kMaxLength", value: .number(Double(Int32.max)), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: modIdx), name: "kStringMaxLength", value: .number(536_870_888), vm: vm)

        let constants = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        let constIdx = vm.pushTempRoot(constants)
        try NodeHelper.setProp(on: vm.tempRoot(at: constIdx), name: "MAX_LENGTH", value: .number(Double(Int32.max)), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: constIdx), name: "MAX_STRING_LENGTH", value: .number(536_870_888), vm: vm)
        try NodeHelper.setProp(on: vm.tempRoot(at: modIdx), name: "constants", value: vm.tempRoot(at: constIdx), vm: vm)
        // The VM makes the classes of the Web globals at their first use.
        let getters: [(String, NativeFunction)] = [("Blob", blobGetter), ("File", fileGetter)]
        for (name, getter) in getters where vm.hasPropertyIn(.object(vm.globalObject), key: name) {
            try NodeHelper.defineGetter(
                on: vm.tempRoot(at: modIdx), name: name, snapshotKey: "chamois.node.buffer.\(name)", vm: vm, getter)
        }
        return vm.tempRoot(at: modIdx)
    }

    private static func blobGetter(vm: JSVM, this: JSValue, arguments: UnsafeBufferPointer<JSValue>) throws -> JSValue { vm.getGlobal("Blob") }
    private static func fileGetter(vm: JSVM, this: JSValue, arguments: UnsafeBufferPointer<JSValue>) throws -> JSValue { vm.getGlobal("File") }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.buffer.Blob"] = blobGetter
        map["chamois.node.buffer.File"] = fileGetter
        map["chamois.node.buffer.Buffer"] = bufferCallFn
        map["chamois.node.buffer.from"] = bufferFromFn
        map["chamois.node.buffer.alloc"] = bufferAllocFn
        map["chamois.node.buffer.allocUnsafe"] = bufferAllocUnsafeFn
        map["chamois.node.buffer.allocUnsafeSlow"] = bufferAllocUnsafeFn
        map["chamois.node.buffer.concat"] = bufferConcatFn
        map["chamois.node.buffer.isBuffer"] = bufferIsBufferFn
        map["chamois.node.buffer.isEncoding"] = bufferIsEncodingFn
        map["chamois.node.buffer.byteLength"] = bufferByteLengthFn
        map["chamois.node.buffer.compareStatic"] = bufferCompareStaticFn

        map["chamois.node.buffer.proto.toString"] = protoToStringFn
        map["chamois.node.buffer.proto.toJSON"] = protoToJSONFn
        map["chamois.node.buffer.proto.write"] = protoWriteFn
        map["chamois.node.buffer.proto.slice"] = protoSubarrayFn
        map["chamois.node.buffer.proto.subarray"] = protoSubarrayFn
        map["chamois.node.buffer.proto.copy"] = protoCopyFn
        map["chamois.node.buffer.proto.fill"] = protoFillFn
        map["chamois.node.buffer.proto.indexOf"] = protoIndexOfFn
        map["chamois.node.buffer.proto.lastIndexOf"] = protoLastIndexOfFn
        map["chamois.node.buffer.proto.includes"] = protoIncludesFn
        map["chamois.node.buffer.proto.equals"] = protoEqualsFn
        map["chamois.node.buffer.proto.compare"] = protoCompareFn
        map["chamois.node.buffer.proto.swap16"] = protoSwap16Fn
        map["chamois.node.buffer.proto.swap32"] = protoSwap32Fn
        map["chamois.node.buffer.proto.swap64"] = protoSwap64Fn

        for (name, fn) in binaryProtoMethods {
            map["chamois.node.buffer.proto.\(name)"] = fn
        }
    }

    static func registerSnapshotConstructors(into map: inout [String: NativeFunction]) {
        map["chamois.node.buffer.Buffer"] = bufferConstructFn
    }

    // MARK: - Buffer Allocation Helpers

    static func bufferPrototype(on vm: JSVM) throws -> JSValue {
        let ctor = vm.getGlobal(internalCtorName)
        if ctor.isObject || vm.isCallable(ctor) {
            return try vm.getPropertyThrowing(ctor, atomId: vm.internAtom("prototype"))
        }
        let installed = try ensureInstalled(on: vm, installGlobal: false)
        let mark = vm.pushTempRoot(installed)
        defer { vm.popTempRoots(to: mark) }
        return try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("prototype"))
    }

    static func makeBuffer(copying bytes: [UInt8], vm: JSVM) throws -> JSValue {
        let (ta, _) = try bytes.withUnsafeBufferPointer { buf in
            try vm.allocTypedArray(copying: buf)
        }
        let taMark = vm.pushTempRoot(ta)
        defer { vm.popTempRoots(to: taMark) }
        let proto = try bufferPrototype(on: vm)
        let protoIdx = vm.pushTempRoot(proto)
        _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: taMark), vm.tempRoot(at: protoIdx))
        return vm.tempRoot(at: taMark)
    }

    static func makeZeroedBuffer(length: Int, vm: JSVM) throws -> JSValue {
        let (ta, _) = try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: length)
        let taMark = vm.pushTempRoot(ta)
        defer { vm.popTempRoots(to: taMark) }
        let proto = try bufferPrototype(on: vm)
        let protoIdx = vm.pushTempRoot(proto)
        _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: taMark), vm.tempRoot(at: protoIdx))
        return vm.tempRoot(at: taMark)
    }

    static func makeBufferView(buffer abVal: JSValue, byteOffset: Int, byteLength: Int, vm: JSVM) throws -> JSValue {
        let abMark = vm.pushTempRoot(abVal)
        defer { vm.popTempRoots(to: abMark) }
        let u8Ctor = vm.getGlobal("Uint8Array")
        let u8Idx = vm.pushTempRoot(u8Ctor)
        let view = try [vm.tempRoot(at: abMark), .number(Double(byteOffset)), .number(Double(byteLength))].withUnsafeBufferPointer { buf in
            try vm.constructValue(vm.tempRoot(at: u8Idx), args: buf)
        }
        let vIdx = vm.pushTempRoot(view)
        let proto = try bufferPrototype(on: vm)
        let pIdx = vm.pushTempRoot(proto)
        _ = try vm.setPrototypeOfThrowing(vm.tempRoot(at: vIdx), vm.tempRoot(at: pIdx))
        return vm.tempRoot(at: vIdx)
    }

    static func isBufferValue(_ val: JSValue, vm: JSVM) throws -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY && UInt32(hdr.aux) == CH_TA_UINT8 else { return false }
        let vMark = vm.pushTempRoot(val)
        defer { vm.popTempRoots(to: vMark) }
        let targetProto = try bufferPrototype(on: vm)
        guard targetProto.isObject else { return false }
        let tIdx = vm.pushTempRoot(targetProto)
        var cur = try vm.getPrototypeOfThrowing(vm.tempRoot(at: vMark))
        var hops = 0
        while cur.isObject && hops < 32 {
            if cur == vm.tempRoot(at: tIdx) { return true }
            let cIdx = vm.pushTempRoot(cur)
            cur = try vm.getPrototypeOfThrowing(vm.tempRoot(at: cIdx))
            vm.popTempRoots(to: cIdx)
            hops += 1
        }
        return false
    }

    // MARK: - Constructor & Static Methods

    private nonisolated(unsafe) static let bufferCallFn: NativeFunction = { vm, _, args in
        try bufferConstructFn(vm, .undefined, args)
    }

    private nonisolated(unsafe) static let bufferConstructFn: NativeFunction = { vm, _, args in
        guard let first = args.first else {
            return try makeZeroedBuffer(length: 0, vm: vm)
        }
        if let n = first.asNumber, n.isFinite {
            let len = max(0, Int(n))
            return try makeZeroedBuffer(length: len, vm: vm)
        }
        return try bufferFromFn(vm, .undefined, args)
    }

    private nonisolated(unsafe) static let bufferFromFn: NativeFunction = { vm, _, args in
        guard let first = args.first else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The first argument must be of type string or an instance of Buffer, ArrayBuffer, or Array", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(first)
        var arg1Idx = -1
        var arg2Idx = -1
        if args.count >= 2 { arg1Idx = vm.pushTempRoot(args[1]) }
        if args.count >= 3 { arg2Idx = vm.pushTempRoot(args[2]) }
        defer { vm.popTempRoots(to: mark) }

        let v0 = vm.tempRoot(at: mark)
        if v0.isString, let str = vm.readString(v0) {
            let encStr: String? = (arg1Idx >= 0 && !vm.tempRoot(at: arg1Idx).isUndefined) ? try vm.toJSString(vm.tempRoot(at: arg1Idx)) : nil
            guard let enc = NodeEncoding.parse(encStr) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(encStr ?? "")", ctorName: "TypeError")
            }
            let bytes = NodeHelper.encodeString(str, encoding: enc)
            return try makeBuffer(copying: bytes, vm: vm)
        }

        if v0.isObject, let ptr = v0.asPtr, !ptr.isNull {
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            let kind = UInt32(hdr.kind)
            if kind == CH_CELL_ARRAY_BUFFER {
                let ab = vm.heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
                if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                    throw VMError.jsException("TypeError: Cannot create Buffer from detached ArrayBuffer")
                }
                let abLen = Int(ab.header.extra)
                let byteOffset: Int
                if arg1Idx >= 0 && !vm.tempRoot(at: arg1Idx).isUndefined {
                    byteOffset = Int(try vm.toNumberThrowing(vm.tempRoot(at: arg1Idx)))
                } else {
                    byteOffset = 0
                }
                if byteOffset < 0 || byteOffset > abLen {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_BUFFER_OUT_OF_BOUNDS", message: "\"offset\" is outside of buffer bounds", ctorName: "RangeError")
                }
                let byteLength: Int
                if arg2Idx >= 0 && !vm.tempRoot(at: arg2Idx).isUndefined {
                    byteLength = Int(try vm.toNumberThrowing(vm.tempRoot(at: arg2Idx)))
                } else {
                    byteLength = abLen - byteOffset
                }
                if byteLength < 0 || byteOffset + byteLength > abLen {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_BUFFER_OUT_OF_BOUNDS", message: "\"length\" is outside of buffer bounds", ctorName: "RangeError")
                }
                return try makeBufferView(buffer: vm.tempRoot(at: mark), byteOffset: byteOffset, byteLength: byteLength, vm: vm)
            }
            if kind == CH_CELL_TYPED_ARRAY {
                // Node.js copies element values (converting each element to byte) for TypedArrays / Buffers
                if UInt32(hdr.aux) == CH_TA_UINT8 || UInt32(hdr.aux) == CH_TA_UINT8_CLAMPED {
                    let bytes = (try NodeHelper.extractBytes(from: v0, vm: vm)) ?? []
                    return try makeBuffer(copying: bytes, vm: vm)
                }
                let len = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
                var bytes = [UInt8](repeating: 0, count: len)
                for i in 0..<len {
                    let elem = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("\(i)"))
                    let num = try elem.asNumber ?? vm.toNumberThrowing(elem)
                    bytes[i] = num.isFinite ? UInt8(truncatingIfNeeded: Int64(num)) : 0
                }
                return try makeBuffer(copying: bytes, vm: vm)
            }
            // Array or array-like (or `{ type: 'Buffer', data: [...] }`)
            let typeProp = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("type"))
            if vm.readString(typeProp) == "Buffer" {
                let dataProp = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("data"))
                if dataProp.isObject {
                    return try [dataProp].withUnsafeBufferPointer { try bufferFromFn(vm, .undefined, $0) }
                }
            }
            let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("length"))
            if !lenVal.isUndefined {
                let n = max(0, Int(try vm.toNumberThrowing(lenVal)))
                var bytes = [UInt8](repeating: 0, count: n)
                for i in 0..<n {
                    let elem = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("\(i)"))
                    let num = try elem.asNumber ?? vm.toNumberThrowing(elem)
                    bytes[i] = num.isFinite ? UInt8(truncatingIfNeeded: Int64(num)) : 0
                }
                return try makeBuffer(copying: bytes, vm: vm)
            }
        }
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The first argument must be of type string or an instance of Buffer, ArrayBuffer, or Array", ctorName: "TypeError")
    }

    private nonisolated(unsafe) static let bufferAllocFn: NativeFunction = { vm, _, args in
        guard let first = args.first, let sizeNum = first.asNumber, sizeNum.isFinite else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"size\" argument must be of type number", ctorName: "TypeError")
        }
        let size = Int(sizeNum)
        if size < 0 || size > Int(Int32.max) {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"size\" is out of range", ctorName: "RangeError")
        }
        var fillIdx = -1
        var encIdx = -1
        let mark = vm.pushTempRoot(first)
        if args.count >= 2 { fillIdx = vm.pushTempRoot(args[1]) }
        if args.count >= 3 { encIdx = vm.pushTempRoot(args[2]) }
        defer { vm.popTempRoots(to: mark) }

        let buf = try makeZeroedBuffer(length: size, vm: vm)
        let bufIdx = vm.pushTempRoot(buf)
        if fillIdx >= 0 && !vm.tempRoot(at: fillIdx).isUndefined && size > 0 {
            var fillArgs: [JSValue] = [vm.tempRoot(at: fillIdx), .number(0), .number(Double(size))]
            if encIdx >= 0 && !vm.tempRoot(at: encIdx).isUndefined {
                fillArgs.append(vm.tempRoot(at: encIdx))
            }
            _ = try fillArgs.withUnsafeBufferPointer { try protoFillFn(vm, vm.tempRoot(at: bufIdx), $0) }
        }
        return vm.tempRoot(at: bufIdx)
    }

    private nonisolated(unsafe) static let bufferAllocUnsafeFn: NativeFunction = { vm, _, args in
        guard let first = args.first, let sizeNum = first.asNumber, sizeNum.isFinite else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"size\" argument must be of type number", ctorName: "TypeError")
        }
        let size = Int(sizeNum)
        if size < 0 || size > Int(Int32.max) {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"size\" is out of range", ctorName: "RangeError")
        }
        return try makeZeroedBuffer(length: size, vm: vm)
    }

    private nonisolated(unsafe) static let bufferConcatFn: NativeFunction = { vm, _, args in
        guard let listVal = args.first, listVal.isObject else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"list\" argument must be an instance of Array", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(listVal)
        let totalArgIdx = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        defer { vm.popTempRoots(to: mark) }

        let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("length"))
        let count = max(0, Int(try vm.toNumberThrowing(lenVal)))
        var chunks: [[UInt8]] = []
        chunks.reserveCapacity(count)
        var computedTotal = 0
        for i in 0..<count {
            let item = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("\(i)"))
            guard let bytes = try NodeHelper.extractBytes(from: item, vm: vm) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"list[\(i)]\" argument must be an instance of Buffer or Uint8Array", ctorName: "TypeError")
            }
            chunks.append(bytes)
            computedTotal += bytes.count
        }
        let targetLen: Int
        if totalArgIdx >= 0 && !vm.tempRoot(at: totalArgIdx).isUndefined {
            let n = Int(try vm.toNumberThrowing(vm.tempRoot(at: totalArgIdx)))
            if n < 0 {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"totalLength\" is out of range", ctorName: "RangeError")
            }
            targetLen = n
        } else {
            targetLen = computedTotal
        }
        var out = [UInt8](repeating: 0, count: targetLen)
        var pos = 0
        for c in chunks {
            if pos >= targetLen { break }
            let toCopy = min(c.count, targetLen - pos)
            if toCopy > 0 {
                out.replaceSubrange(pos..<(pos + toCopy), with: c[0..<toCopy])
                pos += toCopy
            }
        }
        return try makeBuffer(copying: out, vm: vm)
    }

    private nonisolated(unsafe) static let bufferIsBufferFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return .bool(false) }
        return .bool(try isBufferValue(first, vm: vm))
    }

    private nonisolated(unsafe) static let bufferIsEncodingFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let s = vm.readString(first), !s.isEmpty else {
            return .bool(false)
        }
        return .bool(NodeEncoding.parse(s) != nil)
    }

    private nonisolated(unsafe) static let bufferByteLengthFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return .number(0) }
        if first.isString, let s = vm.readString(first) {
            let encStr: String? = (args.count >= 2 && !args[1].isUndefined) ? try vm.toJSString(args[1]) : nil
            let enc = NodeEncoding.parse(encStr) ?? .utf8
            return .number(Double(NodeHelper.encodeString(s, encoding: enc).count))
        }
        if let bytes = try NodeHelper.extractBytes(from: first, vm: vm) {
            return .number(Double(bytes.count))
        }
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"string\" argument must be of type string or an instance of Buffer or ArrayBuffer", ctorName: "TypeError")
    }

    private static func compareByteSlices(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Int {
        let minLen = min(a.count, b.count)
        if minLen > 0, let ap = a.baseAddress, let bp = b.baseAddress {
            let cmp = memcmp(ap, bp, minLen)
            if cmp < 0 { return -1 }
            if cmp > 0 { return 1 }
        }
        if a.count < b.count { return -1 }
        if a.count > b.count { return 1 }
        return 0
    }

    private nonisolated(unsafe) static let bufferCompareStaticFn: NativeFunction = { vm, _, args in
        guard args.count >= 2,
              let a = try NodeHelper.extractBytes(from: args[0], vm: vm),
              let b = try NodeHelper.extractBytes(from: args[1], vm: vm) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "Arguments must be Buffer or Uint8Array instances", ctorName: "TypeError")
        }
        let cmp = a.withUnsafeBufferPointer { ab in
            b.withUnsafeBufferPointer { bb in
                compareByteSlices(ab, bb)
            }
        }
        return .number(Double(cmp))
    }

    // MARK: - Prototype Methods

    private nonisolated(unsafe) static let protoToStringFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let encArg = args.count >= 1 ? vm.pushTempRoot(args[0]) : -1
        let startArg = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        let endArg = args.count >= 3 ? vm.pushTempRoot(args[2]) : -1
        defer { vm.popTempRoots(to: mark) }

        let encStr: String? = (encArg >= 0 && !vm.tempRoot(at: encArg).isUndefined)
            ? try vm.toJSString(vm.tempRoot(at: encArg))
            : nil
        guard let enc = NodeEncoding.parse(encStr) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(encStr ?? "")", ctorName: "TypeError")
        }
        var start = (startArg >= 0 && !vm.tempRoot(at: startArg).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: startArg))) : 0
        var end = (endArg >= 0 && !vm.tempRoot(at: endArg).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: endArg))) : Int.max

        let decoded: String = try NodeHelper.withMutableBytes(of: vm.tempRoot(at: mark), vm: vm, requireWritable: false) { buf in
            let len = buf.count
            if start < 0 { start = 0 }
            if start >= len { return "" }
            if end > len { end = len }
            if end <= start { return "" }
            let slice = UnsafeBufferPointer(start: buf.baseAddress?.advanced(by: start), count: end - start)
            return NodeHelper.decodeBytes(slice, encoding: enc)
        }
        return try vm.allocString(decoded)
    }

    private nonisolated(unsafe) static let protoToJSONFn: NativeFunction = { vm, thisVal, _ in
        let bytes = (try NodeHelper.extractBytes(from: thisVal, vm: vm)) ?? []
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }
        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "type", value: "Buffer", vm: vm)
        let arr = try vm.allocSVArray(capacity: bytes.count)
        let arrIdx = vm.pushTempRoot(arr)
        for b in bytes {
            try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: .number(Double(b)))
        }
        try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: "data", value: vm.tempRoot(at: arrIdx), vm: vm)
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let protoWriteFn: NativeFunction = { vm, thisVal, args in
        guard let first = args.first, first.isString, let str = vm.readString(first) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"string\" argument must be of type string", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(thisVal)
        let a1 = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        let a2 = args.count >= 3 ? vm.pushTempRoot(args[2]) : -1
        let a3 = args.count >= 4 ? vm.pushTempRoot(args[3]) : -1
        defer { vm.popTempRoots(to: mark) }

        var offset = 0
        var length = Int.max
        var encStr: String? = nil

        if a1 >= 0 && !vm.tempRoot(at: a1).isUndefined {
            if vm.tempRoot(at: a1).isString {
                encStr = vm.readString(vm.tempRoot(at: a1))
            } else {
                offset = Int(try vm.toNumberThrowing(vm.tempRoot(at: a1)))
                if a2 >= 0 && !vm.tempRoot(at: a2).isUndefined {
                    if vm.tempRoot(at: a2).isString {
                        encStr = vm.readString(vm.tempRoot(at: a2))
                    } else {
                        length = Int(try vm.toNumberThrowing(vm.tempRoot(at: a2)))
                        if a3 >= 0 && !vm.tempRoot(at: a3).isUndefined {
                            encStr = try vm.toJSString(vm.tempRoot(at: a3))
                        }
                    }
                }
            }
        }
        guard let enc = NodeEncoding.parse(encStr) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(encStr ?? "")", ctorName: "TypeError")
        }
        let bytes = NodeHelper.encodeString(str, encoding: enc)
        let written: Int = try NodeHelper.withMutableBytes(of: vm.tempRoot(at: mark), vm: vm, requireWritable: true) { buf in
            if offset < 0 || offset > buf.count {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"offset\" is out of range", ctorName: "RangeError")
            }
            let maxWrite = min(length, buf.count - offset)
            let n = min(bytes.count, max(0, maxWrite))
            if n > 0, let dst = buf.baseAddress {
                bytes.withUnsafeBufferPointer { src in
                    _ = memcpy(dst.advanced(by: offset), src.baseAddress!, n)
                }
            }
            return n
        }
        return .number(Double(written))
    }

    private nonisolated(unsafe) static let protoSubarrayFn: NativeFunction = { vm, thisVal, args in
        guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
            throw VMError.jsException("TypeError: Incompatible receiver for Buffer.prototype.subarray")
        }
        let mark = vm.pushTempRoot(thisVal)
        let a0 = args.count >= 1 ? vm.pushTempRoot(args[0]) : -1
        let a1 = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        defer { vm.popTempRoots(to: mark) }

        let ta0 = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
        guard UInt32(ta0.header.kind) == CH_CELL_TYPED_ARRAY, ta0.buffer != 0 else {
            throw VMError.jsException("TypeError: Incompatible receiver for Buffer.prototype.subarray")
        }
        let len = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
        var start = (a0 >= 0 && !vm.tempRoot(at: a0).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: a0))) : 0
        var end = (a1 >= 0 && !vm.tempRoot(at: a1).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: a1))) : len
        if start < 0 { start = max(0, len + start) } else if start > len { start = len }
        if end < 0 { end = max(0, len + end) } else if end > len { end = len }
        let newLen = max(0, end - start)

        // Re-read after any toNumberThrowing allocations.
        let movedPtr = vm.tempRoot(at: mark).asPtr!
        let ta = vm.heap.rawPtr(movedPtr).load(as: ChTypedArrayCell.self)
        let abVal = JSValue.object(HeapPtr32(unchecked: ta.buffer))
        let newByteOffset = Int(ta.byteOffset) + start
        return try makeBufferView(buffer: abVal, byteOffset: newByteOffset, byteLength: newLen, vm: vm)
    }

    private nonisolated(unsafe) static let protoCopyFn: NativeFunction = { vm, thisVal, args in
        guard let targetVal = args.first else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"target\" argument must be an instance of Buffer or Uint8Array", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(thisVal)
        let tgtIdx = vm.pushTempRoot(targetVal)
        let tsIdx = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        let ssIdx = args.count >= 3 ? vm.pushTempRoot(args[2]) : -1
        let seIdx = args.count >= 4 ? vm.pushTempRoot(args[3]) : -1
        defer { vm.popTempRoots(to: mark) }

        let targetStart = (tsIdx >= 0 && !vm.tempRoot(at: tsIdx).isUndefined) ? max(0, Int(try vm.toNumberThrowing(vm.tempRoot(at: tsIdx)))) : 0
        let sourceStart = (ssIdx >= 0 && !vm.tempRoot(at: ssIdx).isUndefined) ? max(0, Int(try vm.toNumberThrowing(vm.tempRoot(at: ssIdx)))) : 0
        let sourceEndOpt: Int? = (seIdx >= 0 && !vm.tempRoot(at: seIdx).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: seIdx))) : nil

        let srcBytes = (try NodeHelper.extractBytes(from: vm.tempRoot(at: mark), vm: vm)) ?? []
        let sEnd = min(srcBytes.count, sourceEndOpt ?? srcBytes.count)
        if sourceStart >= sEnd { return .number(0) }

        let copied: Int = try NodeHelper.withMutableBytes(of: vm.tempRoot(at: tgtIdx), vm: vm, requireWritable: true) { dst in
            if targetStart >= dst.count { return 0 }
            let n = min(sEnd - sourceStart, dst.count - targetStart)
            if n > 0, let dp = dst.baseAddress {
                srcBytes.withUnsafeBufferPointer { sp in
                    _ = memmove(dp.advanced(by: targetStart), sp.baseAddress!.advanced(by: sourceStart), n)
                }
            }
            return n
        }
        return .number(Double(copied))
    }

    private nonisolated(unsafe) static let protoFillFn: NativeFunction = { vm, thisVal, args in
        let mark = vm.pushTempRoot(thisVal)
        let vIdx = args.count >= 1 ? vm.pushTempRoot(args[0]) : -1
        let a1 = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        let a2 = args.count >= 3 ? vm.pushTempRoot(args[2]) : -1
        let a3 = args.count >= 4 ? vm.pushTempRoot(args[3]) : -1
        defer { vm.popTempRoots(to: mark) }

        var offset = 0
        var end = Int.max
        var encStr: String? = nil
        if a1 >= 0 && !vm.tempRoot(at: a1).isUndefined {
            if vm.tempRoot(at: a1).isString {
                encStr = vm.readString(vm.tempRoot(at: a1))
            } else {
                offset = Int(try vm.toNumberThrowing(vm.tempRoot(at: a1)))
                if a2 >= 0 && !vm.tempRoot(at: a2).isUndefined {
                    if vm.tempRoot(at: a2).isString {
                        encStr = vm.readString(vm.tempRoot(at: a2))
                    } else {
                        end = Int(try vm.toNumberThrowing(vm.tempRoot(at: a2)))
                        if a3 >= 0 && !vm.tempRoot(at: a3).isUndefined {
                            encStr = try vm.toJSString(vm.tempRoot(at: a3))
                        }
                    }
                }
            }
        }
        guard let enc = NodeEncoding.parse(encStr) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(encStr ?? "")", ctorName: "TypeError")
        }

        var pattern: [UInt8] = [0]
        if vIdx >= 0 {
            let fv = vm.tempRoot(at: vIdx)
            if fv.isString, let s = vm.readString(fv) {
                pattern = NodeHelper.encodeString(s, encoding: enc)
                if pattern.isEmpty { pattern = [0] }
            } else if let bs = try NodeHelper.extractBytes(from: fv, vm: vm) {
                pattern = bs.isEmpty ? [0] : bs
            } else if let n = fv.asNumber, n.isFinite {
                pattern = [UInt8(truncatingIfNeeded: Int64(n))]
            } else if fv.isBool {
                pattern = [fv.asBool == true ? 1 : 0]
            } else if !fv.isUndefined && !fv.isNull {
                let n = try vm.toNumberThrowing(fv)
                pattern = [n.isFinite ? UInt8(truncatingIfNeeded: Int64(n)) : 0]
            }
        }

        try NodeHelper.withMutableBytes(of: vm.tempRoot(at: mark), vm: vm, requireWritable: true) { buf in
            let len = buf.count
            let s = max(0, min(offset, len))
            let e = max(s, min(end, len))
            guard e > s, let base = buf.baseAddress else { return }
            if pattern.count == 1 {
                memset(base.advanced(by: s), Int32(pattern[0]), e - s)
            } else {
                var pos = s
                while pos < e {
                    let n = min(pattern.count, e - pos)
                    pattern.withUnsafeBufferPointer { sp in
                        _ = memcpy(base.advanced(by: pos), sp.baseAddress!, n)
                    }
                    pos += n
                }
            }
        }
        return vm.tempRoot(at: mark)
    }

    private static func resolveNeedle(_ val: JSValue, encoding: NodeEncoding, vm: JSVM) throws -> [UInt8] {
        if val.isString, let s = vm.readString(val) {
            return NodeHelper.encodeString(s, encoding: encoding)
        }
        if let bs = try NodeHelper.extractBytes(from: val, vm: vm) {
            return bs
        }
        if let n = val.asNumber, n.isFinite {
            return [UInt8(truncatingIfNeeded: Int64(n))]
        }
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"value\" argument must be of type number, string, Buffer, or Uint8Array", ctorName: "TypeError")
    }

    private static func findIndex(vm: JSVM, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>, reverse: Bool) throws -> Int {
        guard let needleVal = args.first else { return -1 }
        let mark = vm.pushTempRoot(thisVal)
        let nIdx = vm.pushTempRoot(needleVal)
        let a1 = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        let a2 = args.count >= 3 ? vm.pushTempRoot(args[2]) : -1
        defer { vm.popTempRoots(to: mark) }

        var byteOffsetOpt: Int? = nil
        var encStr: String? = nil
        if a1 >= 0 && !vm.tempRoot(at: a1).isUndefined {
            if vm.tempRoot(at: a1).isString {
                encStr = vm.readString(vm.tempRoot(at: a1))
            } else {
                byteOffsetOpt = Int(try vm.toNumberThrowing(vm.tempRoot(at: a1)))
                if a2 >= 0 && !vm.tempRoot(at: a2).isUndefined {
                    encStr = try vm.toJSString(vm.tempRoot(at: a2))
                }
            }
        }
        guard let enc = NodeEncoding.parse(encStr) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(encStr ?? "")", ctorName: "TypeError")
        }
        let needle = try resolveNeedle(vm.tempRoot(at: nIdx), encoding: enc, vm: vm)

        return try NodeHelper.withMutableBytes(of: vm.tempRoot(at: mark), vm: vm, requireWritable: false) { hay in
            let len = hay.count
            if needle.isEmpty {
                let off = byteOffsetOpt ?? (reverse ? len : 0)
                let resolved = off < 0 ? max(0, len + off) : min(len, off)
                return resolved
            }
            if needle.count > len { return -1 }
            guard let base = hay.baseAddress else { return -1 }
            if !reverse {
                var start = byteOffsetOpt ?? 0
                if start < 0 { start = max(0, len + start) }
                if start + needle.count > len { return -1 }
                return needle.withUnsafeBufferPointer { np in
                    guard let hit = ch_memmem(base.advanced(by: start), len - start, np.baseAddress!, needle.count) else {
                        return -1
                    }
                    return hit.assumingMemoryBound(to: UInt8.self) - UnsafePointer(base)
                }
            } else {
                var fromIdx = byteOffsetOpt ?? (len - 1)
                if fromIdx < 0 { fromIdx = len + fromIdx }
                if fromIdx < 0 { return -1 }
                let searchEnd = min(len, fromIdx + needle.count)
                if searchEnd < needle.count { return -1 }
                return needle.withUnsafeBufferPointer { np in
                    guard let hit = ch_memrmem(base, searchEnd, np.baseAddress!, needle.count) else {
                        return -1
                    }
                    return hit.assumingMemoryBound(to: UInt8.self) - UnsafePointer(base)
                }
            }
        }
    }

    private nonisolated(unsafe) static let protoIndexOfFn: NativeFunction = { vm, thisVal, args in
        .number(Double(try findIndex(vm: vm, thisVal: thisVal, args: args, reverse: false)))
    }
    private nonisolated(unsafe) static let protoLastIndexOfFn: NativeFunction = { vm, thisVal, args in
        .number(Double(try findIndex(vm: vm, thisVal: thisVal, args: args, reverse: true)))
    }
    private nonisolated(unsafe) static let protoIncludesFn: NativeFunction = { vm, thisVal, args in
        .bool(try findIndex(vm: vm, thisVal: thisVal, args: args, reverse: false) >= 0)
    }

    private nonisolated(unsafe) static let protoEqualsFn: NativeFunction = { vm, thisVal, args in
        guard let other = args.first,
              let a = try NodeHelper.extractBytes(from: thisVal, vm: vm),
              let b = try NodeHelper.extractBytes(from: other, vm: vm) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"otherBuffer\" argument must be an instance of Buffer or Uint8Array", ctorName: "TypeError")
        }
        return .bool(a == b)
    }

    private nonisolated(unsafe) static let protoCompareFn: NativeFunction = { vm, thisVal, args in
        guard let targetVal = args.first else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"target\" argument must be an instance of Buffer or Uint8Array", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(thisVal)
        let tIdx = vm.pushTempRoot(targetVal)
        let a1 = args.count >= 2 ? vm.pushTempRoot(args[1]) : -1
        let a2 = args.count >= 3 ? vm.pushTempRoot(args[2]) : -1
        let a3 = args.count >= 4 ? vm.pushTempRoot(args[3]) : -1
        let a4 = args.count >= 5 ? vm.pushTempRoot(args[4]) : -1
        defer { vm.popTempRoots(to: mark) }

        guard let src = try NodeHelper.extractBytes(from: vm.tempRoot(at: mark), vm: vm),
              let tgt = try NodeHelper.extractBytes(from: vm.tempRoot(at: tIdx), vm: vm) else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"target\" argument must be an instance of Buffer or Uint8Array", ctorName: "TypeError")
        }
        let tStart = max(0, min(tgt.count, (a1 >= 0 && !vm.tempRoot(at: a1).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: a1))) : 0))
        let tEnd = max(tStart, min(tgt.count, (a2 >= 0 && !vm.tempRoot(at: a2).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: a2))) : tgt.count))
        let sStart = max(0, min(src.count, (a3 >= 0 && !vm.tempRoot(at: a3).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: a3))) : 0))
        let sEnd = max(sStart, min(src.count, (a4 >= 0 && !vm.tempRoot(at: a4).isUndefined) ? Int(try vm.toNumberThrowing(vm.tempRoot(at: a4))) : src.count))

        let cmp = src[sStart..<sEnd].withUnsafeBufferPointer { sb in
            tgt[tStart..<tEnd].withUnsafeBufferPointer { tb in
                compareByteSlices(sb, tb)
            }
        }
        return .number(Double(cmp))
    }

    private nonisolated(unsafe) static let protoSwap16Fn: NativeFunction = { vm, thisVal, _ in
        try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
            guard buf.count % 2 == 0 else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_BUFFER_SIZE", message: "Buffer size must be a multiple of 16-bits", ctorName: "RangeError")
            }
            var i = 0
            while i < buf.count {
                buf.swapAt(i, i + 1)
                i += 2
            }
        }
        return thisVal
    }

    private nonisolated(unsafe) static let protoSwap32Fn: NativeFunction = { vm, thisVal, _ in
        try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
            guard buf.count % 4 == 0 else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_BUFFER_SIZE", message: "Buffer size must be a multiple of 32-bits", ctorName: "RangeError")
            }
            var i = 0
            while i < buf.count {
                buf.swapAt(i, i + 3)
                buf.swapAt(i + 1, i + 2)
                i += 4
            }
        }
        return thisVal
    }

    private nonisolated(unsafe) static let protoSwap64Fn: NativeFunction = { vm, thisVal, _ in
        try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
            guard buf.count % 8 == 0 else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_BUFFER_SIZE", message: "Buffer size must be a multiple of 64-bits", ctorName: "RangeError")
            }
            var i = 0
            while i < buf.count {
                buf.swapAt(i, i + 7)
                buf.swapAt(i + 1, i + 6)
                buf.swapAt(i + 2, i + 5)
                buf.swapAt(i + 3, i + 4)
                i += 8
            }
        }
        return thisVal
    }

    // MARK: - Binary Readers & Writers

    private static func readOffset(_ args: UnsafeBufferPointer<JSValue>, index: Int, width: Int, length: Int, vm: JSVM) throws -> Int {
        let off: Int
        if index < args.count && !args[index].isUndefined {
            off = Int(try vm.toNumberThrowing(args[index]))
        } else {
            off = 0
        }
        if off < 0 || off + width > length {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "Attempt to access memory outside buffer bounds", ctorName: "RangeError")
        }
        return off
    }

    private nonisolated(unsafe) static let binaryProtoMethods: [(String, NativeFunction)] = [
        ("readUInt8", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 1, length: buf.count, vm: vm)
                return .number(Double(buf[o]))
            }
        }),
        ("readInt8", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 1, length: buf.count, vm: vm)
                return .number(Double(Int8(bitPattern: buf[o])))
            }
        }),
        ("readUInt16BE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 2, length: buf.count, vm: vm)
                return .number(Double((UInt16(buf[o]) << 8) | UInt16(buf[o + 1])))
            }
        }),
        ("readUInt16LE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 2, length: buf.count, vm: vm)
                return .number(Double(UInt16(buf[o]) | (UInt16(buf[o + 1]) << 8)))
            }
        }),
        ("readInt16BE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 2, length: buf.count, vm: vm)
                return .number(Double(Int16(bitPattern: (UInt16(buf[o]) << 8) | UInt16(buf[o + 1]))))
            }
        }),
        ("readInt16LE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 2, length: buf.count, vm: vm)
                return .number(Double(Int16(bitPattern: UInt16(buf[o]) | (UInt16(buf[o + 1]) << 8))))
            }
        }),
        ("readUInt32BE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 4, length: buf.count, vm: vm)
                let v = (UInt32(buf[o]) << 24) | (UInt32(buf[o + 1]) << 16) | (UInt32(buf[o + 2]) << 8) | UInt32(buf[o + 3])
                return .number(Double(v))
            }
        }),
        ("readUInt32LE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 4, length: buf.count, vm: vm)
                let v = UInt32(buf[o]) | (UInt32(buf[o + 1]) << 8) | (UInt32(buf[o + 2]) << 16) | (UInt32(buf[o + 3]) << 24)
                return .number(Double(v))
            }
        }),
        ("readInt32BE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 4, length: buf.count, vm: vm)
                let v = (UInt32(buf[o]) << 24) | (UInt32(buf[o + 1]) << 16) | (UInt32(buf[o + 2]) << 8) | UInt32(buf[o + 3])
                return .number(Double(Int32(bitPattern: v)))
            }
        }),
        ("readInt32LE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 4, length: buf.count, vm: vm)
                let v = UInt32(buf[o]) | (UInt32(buf[o + 1]) << 8) | (UInt32(buf[o + 2]) << 16) | (UInt32(buf[o + 3]) << 24)
                return .number(Double(Int32(bitPattern: v)))
            }
        }),
        ("readFloatBE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 4, length: buf.count, vm: vm)
                let bits = (UInt32(buf[o]) << 24) | (UInt32(buf[o + 1]) << 16) | (UInt32(buf[o + 2]) << 8) | UInt32(buf[o + 3])
                return .number(Double(Float(bitPattern: bits)))
            }
        }),
        ("readFloatLE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 4, length: buf.count, vm: vm)
                let bits = UInt32(buf[o]) | (UInt32(buf[o + 1]) << 8) | (UInt32(buf[o + 2]) << 16) | (UInt32(buf[o + 3]) << 24)
                return .number(Double(Float(bitPattern: bits)))
            }
        }),
        ("readDoubleBE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 8, length: buf.count, vm: vm)
                var bits: UInt64 = 0
                for i in 0..<8 { bits = (bits << 8) | UInt64(buf[o + i]) }
                return .number(Double(bitPattern: bits))
            }
        }),
        ("readDoubleLE", { vm, thisVal, args in
            try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 8, length: buf.count, vm: vm)
                var bits: UInt64 = 0
                for i in (0..<8).reversed() { bits = (bits << 8) | UInt64(buf[o + i]) }
                return .number(Double(bitPattern: bits))
            }
        }),
        ("readBigUInt64BE", { vm, thisVal, args in
            let bits: UInt64 = try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 8, length: buf.count, vm: vm)
                var v: UInt64 = 0
                for i in 0..<8 { v = (v << 8) | UInt64(buf[o + i]) }
                return v
            }
            let biFn = vm.getGlobal("BigInt")
            let biMark = vm.pushTempRoot(biFn)
            defer { vm.popTempRoots(to: biMark) }
            let sVal = try vm.allocString(String(bits))
            let sIdx = vm.pushTempRoot(sVal)
            return try vm.call(vm.tempRoot(at: biMark), thisVal: .undefined, args: [vm.tempRoot(at: sIdx)])
        }),
        ("readBigUInt64LE", { vm, thisVal, args in
            let bits: UInt64 = try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 8, length: buf.count, vm: vm)
                var v: UInt64 = 0
                for i in (0..<8).reversed() { v = (v << 8) | UInt64(buf[o + i]) }
                return v
            }
            let biFn = vm.getGlobal("BigInt")
            let biMark = vm.pushTempRoot(biFn)
            defer { vm.popTempRoots(to: biMark) }
            let sVal = try vm.allocString(String(bits))
            let sIdx = vm.pushTempRoot(sVal)
            return try vm.call(vm.tempRoot(at: biMark), thisVal: .undefined, args: [vm.tempRoot(at: sIdx)])
        }),
        ("readBigInt64BE", { vm, thisVal, args in
            let bits: UInt64 = try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 8, length: buf.count, vm: vm)
                var v: UInt64 = 0
                for i in 0..<8 { v = (v << 8) | UInt64(buf[o + i]) }
                return v
            }
            let biFn = vm.getGlobal("BigInt")
            let biMark = vm.pushTempRoot(biFn)
            defer { vm.popTempRoots(to: biMark) }
            let sVal = try vm.allocString(String(Int64(bitPattern: bits)))
            let sIdx = vm.pushTempRoot(sVal)
            return try vm.call(vm.tempRoot(at: biMark), thisVal: .undefined, args: [vm.tempRoot(at: sIdx)])
        }),
        ("readBigInt64LE", { vm, thisVal, args in
            let bits: UInt64 = try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: false) { buf in
                let o = try readOffset(args, index: 0, width: 8, length: buf.count, vm: vm)
                var v: UInt64 = 0
                for i in (0..<8).reversed() { v = (v << 8) | UInt64(buf[o + i]) }
                return v
            }
            let biFn = vm.getGlobal("BigInt")
            let biMark = vm.pushTempRoot(biFn)
            defer { vm.popTempRoots(to: biMark) }
            let sVal = try vm.allocString(String(Int64(bitPattern: bits)))
            let sIdx = vm.pushTempRoot(sVal)
            return try vm.call(vm.tempRoot(at: biMark), thisVal: .undefined, args: [vm.tempRoot(at: sIdx)])
        }),
        ("writeUInt8", { vm, thisVal, args in
            let v = Int(try vm.toNumberThrowing(args.first ?? .number(0)))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 1, length: buf.count, vm: vm)
                buf[o] = UInt8(truncatingIfNeeded: v)
                return .number(Double(o + 1))
            }
        }),
        ("writeInt8", { vm, thisVal, args in
            let v = Int(try vm.toNumberThrowing(args.first ?? .number(0)))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 1, length: buf.count, vm: vm)
                buf[o] = UInt8(bitPattern: Int8(truncatingIfNeeded: v))
                return .number(Double(o + 1))
            }
        }),
        ("writeUInt16BE", { vm, thisVal, args in
            let v = UInt16(truncatingIfNeeded: Int64(try vm.toNumberThrowing(args.first ?? .number(0))))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 2, length: buf.count, vm: vm)
                buf[o] = UInt8((v >> 8) & 0xFF)
                buf[o + 1] = UInt8(v & 0xFF)
                return .number(Double(o + 2))
            }
        }),
        ("writeUInt16LE", { vm, thisVal, args in
            let v = UInt16(truncatingIfNeeded: Int64(try vm.toNumberThrowing(args.first ?? .number(0))))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 2, length: buf.count, vm: vm)
                buf[o] = UInt8(v & 0xFF)
                buf[o + 1] = UInt8((v >> 8) & 0xFF)
                return .number(Double(o + 2))
            }
        }),
        ("writeInt16BE", { vm, thisVal, args in
            let v = UInt16(bitPattern: Int16(truncatingIfNeeded: Int64(try vm.toNumberThrowing(args.first ?? .number(0)))))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 2, length: buf.count, vm: vm)
                buf[o] = UInt8((v >> 8) & 0xFF)
                buf[o + 1] = UInt8(v & 0xFF)
                return .number(Double(o + 2))
            }
        }),
        ("writeInt16LE", { vm, thisVal, args in
            let v = UInt16(bitPattern: Int16(truncatingIfNeeded: Int64(try vm.toNumberThrowing(args.first ?? .number(0)))))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 2, length: buf.count, vm: vm)
                buf[o] = UInt8(v & 0xFF)
                buf[o + 1] = UInt8((v >> 8) & 0xFF)
                return .number(Double(o + 2))
            }
        }),
        ("writeUInt32BE", { vm, thisVal, args in
            let v = UInt32(truncatingIfNeeded: Int64(try vm.toNumberThrowing(args.first ?? .number(0))))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 4, length: buf.count, vm: vm)
                buf[o] = UInt8((v >> 24) & 0xFF)
                buf[o + 1] = UInt8((v >> 16) & 0xFF)
                buf[o + 2] = UInt8((v >> 8) & 0xFF)
                buf[o + 3] = UInt8(v & 0xFF)
                return .number(Double(o + 4))
            }
        }),
        ("writeUInt32LE", { vm, thisVal, args in
            let v = UInt32(truncatingIfNeeded: Int64(try vm.toNumberThrowing(args.first ?? .number(0))))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 4, length: buf.count, vm: vm)
                buf[o] = UInt8(v & 0xFF)
                buf[o + 1] = UInt8((v >> 8) & 0xFF)
                buf[o + 2] = UInt8((v >> 16) & 0xFF)
                buf[o + 3] = UInt8((v >> 24) & 0xFF)
                return .number(Double(o + 4))
            }
        }),
        ("writeInt32BE", { vm, thisVal, args in
            let v = UInt32(bitPattern: Int32(truncatingIfNeeded: Int64(try vm.toNumberThrowing(args.first ?? .number(0)))))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 4, length: buf.count, vm: vm)
                buf[o] = UInt8((v >> 24) & 0xFF)
                buf[o + 1] = UInt8((v >> 16) & 0xFF)
                buf[o + 2] = UInt8((v >> 8) & 0xFF)
                buf[o + 3] = UInt8(v & 0xFF)
                return .number(Double(o + 4))
            }
        }),
        ("writeInt32LE", { vm, thisVal, args in
            let v = UInt32(bitPattern: Int32(truncatingIfNeeded: Int64(try vm.toNumberThrowing(args.first ?? .number(0)))))
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 4, length: buf.count, vm: vm)
                buf[o] = UInt8(v & 0xFF)
                buf[o + 1] = UInt8((v >> 8) & 0xFF)
                buf[o + 2] = UInt8((v >> 16) & 0xFF)
                buf[o + 3] = UInt8((v >> 24) & 0xFF)
                return .number(Double(o + 4))
            }
        }),
        ("writeFloatBE", { vm, thisVal, args in
            let bits = Float(try vm.toNumberThrowing(args.first ?? .number(0))).bitPattern
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 4, length: buf.count, vm: vm)
                buf[o] = UInt8((bits >> 24) & 0xFF)
                buf[o + 1] = UInt8((bits >> 16) & 0xFF)
                buf[o + 2] = UInt8((bits >> 8) & 0xFF)
                buf[o + 3] = UInt8(bits & 0xFF)
                return .number(Double(o + 4))
            }
        }),
        ("writeFloatLE", { vm, thisVal, args in
            let bits = Float(try vm.toNumberThrowing(args.first ?? .number(0))).bitPattern
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 4, length: buf.count, vm: vm)
                buf[o] = UInt8(bits & 0xFF)
                buf[o + 1] = UInt8((bits >> 8) & 0xFF)
                buf[o + 2] = UInt8((bits >> 16) & 0xFF)
                buf[o + 3] = UInt8((bits >> 24) & 0xFF)
                return .number(Double(o + 4))
            }
        }),
        ("writeDoubleBE", { vm, thisVal, args in
            let bits = (try vm.toNumberThrowing(args.first ?? .number(0))).bitPattern
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 8, length: buf.count, vm: vm)
                for i in 0..<8 { buf[o + i] = UInt8((bits >> UInt64((7 - i) * 8)) & 0xFF) }
                return .number(Double(o + 8))
            }
        }),
        ("writeDoubleLE", { vm, thisVal, args in
            let bits = (try vm.toNumberThrowing(args.first ?? .number(0))).bitPattern
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 8, length: buf.count, vm: vm)
                for i in 0..<8 { buf[o + i] = UInt8((bits >> UInt64(i * 8)) & 0xFF) }
                return .number(Double(o + 8))
            }
        }),
        ("writeBigUInt64BE", { vm, thisVal, args in
            let s = try vm.toJSString(args.first ?? .number(0))
            guard let v = UInt64(s) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value is out of range for BigUInt64", ctorName: "RangeError")
            }
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 8, length: buf.count, vm: vm)
                for i in 0..<8 { buf[o + i] = UInt8((v >> UInt64((7 - i) * 8)) & 0xFF) }
                return .number(Double(o + 8))
            }
        }),
        ("writeBigUInt64LE", { vm, thisVal, args in
            let s = try vm.toJSString(args.first ?? .number(0))
            guard let v = UInt64(s) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value is out of range for BigUInt64", ctorName: "RangeError")
            }
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 8, length: buf.count, vm: vm)
                for i in 0..<8 { buf[o + i] = UInt8((v >> UInt64(i * 8)) & 0xFF) }
                return .number(Double(o + 8))
            }
        }),
        ("writeBigInt64BE", { vm, thisVal, args in
            let s = try vm.toJSString(args.first ?? .number(0))
            guard let iv = Int64(s) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value is out of range for BigInt64", ctorName: "RangeError")
            }
            let v = UInt64(bitPattern: iv)
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 8, length: buf.count, vm: vm)
                for i in 0..<8 { buf[o + i] = UInt8((v >> UInt64((7 - i) * 8)) & 0xFF) }
                return .number(Double(o + 8))
            }
        }),
        ("writeBigInt64LE", { vm, thisVal, args in
            let s = try vm.toJSString(args.first ?? .number(0))
            guard let iv = Int64(s) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value is out of range for BigInt64", ctorName: "RangeError")
            }
            let v = UInt64(bitPattern: iv)
            return try NodeHelper.withMutableBytes(of: thisVal, vm: vm, requireWritable: true) { buf in
                let o = try readOffset(args, index: 1, width: 8, length: buf.count, vm: vm)
                for i in 0..<8 { buf[o + i] = UInt8((v >> UInt64(i * 8)) & 0xFF) }
                return .number(Double(o + 8))
            }
        }),
    ]
}
