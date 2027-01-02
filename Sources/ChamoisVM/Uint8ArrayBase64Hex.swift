import CChamoisABI
import ChamoisCore

extension JSVM {
    // MARK: - ES2025 Uint8Array Base64 & Hex Methods

    func installUint8ArrayBase64Hex(uint8Ctor: JSValue) throws {
        let u8ProtoVal = JSValue.object(uint8ArrayProto)

        func requireUint8Array(_ vm: JSVM, _ thisVal: JSValue, method: String, forWrite: Bool = false) throws -> (ptr: HeapPtr32, abPtr: HeapPtr32, byteOffset: Int, liveLen: Int) {
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method \(method) requires a Uint8Array receiver")
            }
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard UInt32(ta.header.kind) == CH_CELL_TYPED_ARRAY && UInt32(ta.header.aux) == CH_TA_UINT8 else {
                throw VMError.jsException("TypeError: Method \(method) requires a Uint8Array receiver")
            }
            guard ta.buffer != 0 else {
                throw VMError.jsException("TypeError: Uint8Array has a detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: ta.buffer)
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Uint8Array has a detached ArrayBuffer")
            }
            if (ab.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0 {
                let abLen = Int(ab.header.extra)
                let off = Int(ta.byteOffset)
                if off > abLen {
                    throw VMError.jsException("TypeError: Uint8Array is out of bounds")
                }
                if (ta.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) == 0 && off + Int(ta.header.extra) > abLen {
                    throw VMError.jsException("TypeError: Uint8Array is out of bounds")
                }
            }
            if forWrite && (ab.header.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                throw VMError.jsException("TypeError: Cannot write to a Uint8Array backed by an immutable ArrayBuffer")
            }
            let liveLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            return (ptr, abPtr, Int(ta.byteOffset), liveLen)
        }

        func requireUint8ArrayHeaderOnly(_ vm: JSVM, _ thisVal: JSValue, method: String, forWrite: Bool = false) throws {
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: Method \(method) requires a Uint8Array receiver")
            }
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard UInt32(ta.header.kind) == CH_CELL_TYPED_ARRAY && UInt32(ta.header.aux) == CH_TA_UINT8 else {
                throw VMError.jsException("TypeError: Method \(method) requires a Uint8Array receiver")
            }
            if forWrite && ta.buffer != 0 {
                let abHdr = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChCellHeader.self)
                if (abHdr.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                    throw VMError.jsException("TypeError: Cannot write to a Uint8Array backed by an immutable ArrayBuffer")
                }
            }
        }

        func parseBase64DecodeOptions(_ vm: JSVM, optVal: JSValue) throws -> (isUrl: Int32, handling: Int32) {
            if optVal.isUndefined { return (0, Int32(CH_B64_LOOSE.rawValue)) }
            guard optVal.isObject || optVal.isClosure else {
                throw VMError.jsException("TypeError: Options must be an object")
            }
            let mark = vm.pushTempRoot(optVal)
            defer { vm.popTempRoots(to: mark) }
            let alphaVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("alphabet"))
            let isUrl: Int32
            if alphaVal.isUndefined {
                isUrl = 0
            } else if alphaVal.isString && !vm.isSymbolValue(alphaVal), let s = vm.readString(alphaVal) {
                switch s {
                case "base64": isUrl = 0
                case "base64url": isUrl = 1
                default: throw VMError.jsException("TypeError: Invalid alphabet '\(s)'")
                }
            } else {
                throw VMError.jsException("TypeError: alphabet option must be 'base64' or 'base64url'")
            }

            let lchVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("lastChunkHandling"))
            let handling: Int32
            if lchVal.isUndefined {
                handling = Int32(CH_B64_LOOSE.rawValue)
            } else if lchVal.isString && !vm.isSymbolValue(lchVal), let s = vm.readString(lchVal) {
                switch s {
                case "loose": handling = Int32(CH_B64_LOOSE.rawValue)
                case "strict": handling = Int32(CH_B64_STRICT.rawValue)
                case "stop-before-partial": handling = Int32(CH_B64_STOP_BEFORE_PARTIAL.rawValue)
                default: throw VMError.jsException("TypeError: Invalid lastChunkHandling '\(s)'")
                }
            } else {
                throw VMError.jsException("TypeError: lastChunkHandling option must be 'loose', 'strict', or 'stop-before-partial'")
            }
            return (isUrl, handling)
        }

        // Uint8Array.fromBase64(string, options?)
        try defineMethod(uint8Ctor, "fromBase64", length: 1) { vm, _, args in
            guard let first = args.first, first.isString, !vm.isSymbolValue(first) else {
                throw VMError.jsException("TypeError: Uint8Array.fromBase64 requires a string argument")
            }
            let mark = vm.pushTempRoot(first)
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let optVal = optIdx >= 0 ? vm.tempRoot(at: optIdx) : .undefined
            let (isUrl, handling) = try parseBase64DecodeOptions(vm, optVal: optVal)
            guard let srcBytes = vm.readStringBytes(vm.tempRoot(at: mark)) else {
                return (try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: 0)).typedArray
            }
            let maxOut = ((srcBytes.count + 3) / 4) * 3 + 3
            let tmpBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: max(maxOut, 1))
            defer { tmpBuf.deallocate() }
            var readUnits = 0
            var written = 0
            let status = ch_codec_base64_decode(
                srcBytes.baseAddress, srcBytes.count, isUrl, handling,
                tmpBuf, maxOut, &readUnits, &written
            )
            if status != CH_CODEC_OK {
                throw VMError.jsException("SyntaxError: Invalid base64 input")
            }
            let alloc = try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: written)
            if written > 0, let taPtr = alloc.typedArray.asPtr {
                let ta = vm.heap.rawPtr(taPtr).load(as: ChTypedArrayCell.self)
                let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                if let dst = ab.data {
                    memcpy(dst, tmpBuf, written)
                }
            }
            return alloc.typedArray
        }

        // Uint8Array.prototype.setFromBase64(string, options?)
        try defineMethod(u8ProtoVal, "setFromBase64", length: 1) { vm, thisVal, args in
            try requireUint8ArrayHeaderOnly(vm, thisVal, method: "Uint8Array.prototype.setFromBase64", forWrite: true)
            let mark = vm.pushTempRoot(thisVal)
            let strIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            guard strIdx >= 0 else {
                throw VMError.jsException("TypeError: Uint8Array.prototype.setFromBase64 requires a string argument")
            }
            let strVal = vm.tempRoot(at: strIdx)
            guard strVal.isString, !vm.isSymbolValue(strVal) else {
                throw VMError.jsException("TypeError: Uint8Array.prototype.setFromBase64 requires a string argument")
            }
            let optVal = optIdx >= 0 ? vm.tempRoot(at: optIdx) : .undefined
            let (isUrl, handling) = try parseBase64DecodeOptions(vm, optVal: optVal)
            let (_, abPtr, byteOffset, liveLen) = try requireUint8Array(vm, vm.tempRoot(at: mark), method: "Uint8Array.prototype.setFromBase64", forWrite: true)
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            var readUnits = 0
            var written = 0
            if let srcBytes = vm.readStringBytes(vm.tempRoot(at: strIdx)) {
                let dst = ab.data?.advanced(by: byteOffset)
                let status = ch_codec_base64_decode(
                    srcBytes.baseAddress, srcBytes.count, isUrl, handling,
                    dst, dst != nil ? liveLen : 0, &readUnits, &written
                )
                if status != CH_CODEC_OK {
                    throw VMError.jsException("SyntaxError: Invalid base64 input")
                }
            }
            let resPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let resIdx = vm.pushTempRoot(.object(resPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: resIdx), atomId: vm.internAtom("read"), value: .number(Double(readUnits)), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: resIdx), atomId: vm.internAtom("written"), value: .number(Double(written)), attrs: .defaultData)
            return vm.tempRoot(at: resIdx)
        }

        // Uint8Array.prototype.toBase64(options?)
        try defineMethod(u8ProtoVal, "toBase64", length: 0) { vm, thisVal, args in
            try requireUint8ArrayHeaderOnly(vm, thisVal, method: "Uint8Array.prototype.toBase64")
            let mark = vm.pushTempRoot(thisVal)
            let optIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let optVal = optIdx >= 0 ? vm.tempRoot(at: optIdx) : .undefined
            var isUrl: Int32 = 0
            var omitPadding: Int32 = 0
            if !optVal.isUndefined {
                guard optVal.isObject || optVal.isClosure else {
                    throw VMError.jsException("TypeError: Options must be an object")
                }
                let alphaVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("alphabet"))
                if !alphaVal.isUndefined {
                    guard alphaVal.isString && !vm.isSymbolValue(alphaVal), let s = vm.readString(alphaVal) else {
                        throw VMError.jsException("TypeError: alphabet option must be 'base64' or 'base64url'")
                    }
                    switch s {
                    case "base64": isUrl = 0
                    case "base64url": isUrl = 1
                    default: throw VMError.jsException("TypeError: Invalid alphabet '\(s)'")
                    }
                }
                let omitVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("omitPadding"))
                omitPadding = vm.isTruthy(omitVal) ? 1 : 0
            }
            let (_, abPtr, byteOffset, liveLen) = try requireUint8Array(vm, vm.tempRoot(at: mark), method: "Uint8Array.prototype.toBase64")
            if liveLen == 0 { return try vm.allocString("") }
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            guard let data = ab.data else {
                throw VMError.jsException("TypeError: Uint8Array has a detached ArrayBuffer")
            }
            let maxOut = ((liveLen + 2) / 3) * 4
            return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maxOut) { outBuf in
                let outLen = ch_codec_base64_encode(data.advanced(by: byteOffset), liveLen, isUrl, omitPadding, outBuf.baseAddress!)
                return try vm.allocStringInline(bytes: UnsafeBufferPointer(start: outBuf.baseAddress, count: outLen))
            }
        }

        // Uint8Array.fromHex(string)
        try defineMethod(uint8Ctor, "fromHex", length: 1) { vm, _, args in
            guard let first = args.first, first.isString, !vm.isSymbolValue(first), let sPtr = first.asPtr else {
                throw VMError.jsException("TypeError: Uint8Array.fromHex requires a string argument")
            }
            let utf16Len = Int(ch_string_utf16_len(vm.statePtr.pointee.cageBase, sPtr.raw))
            if (utf16Len & 1) != 0 {
                throw VMError.jsException("SyntaxError: Hex string must have an even length")
            }
            let outLen = utf16Len >> 1
            if outLen == 0 {
                return (try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: 0)).typedArray
            }
            guard let srcBytes = vm.readStringBytes(first) else {
                throw VMError.jsException("SyntaxError: Invalid hex character")
            }
            let tmpBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outLen)
            defer { tmpBuf.deallocate() }
            var readUnits = 0
            var written = 0
            let status = ch_codec_hex_decode(srcBytes.baseAddress, srcBytes.count, utf16Len, tmpBuf, outLen, &readUnits, &written)
            if status != CH_CODEC_OK {
                throw VMError.jsException("SyntaxError: Invalid hex character")
            }
            let alloc = try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: written)
            if written > 0, let taPtr = alloc.typedArray.asPtr {
                let ta = vm.heap.rawPtr(taPtr).load(as: ChTypedArrayCell.self)
                let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                if let dst = ab.data {
                    memcpy(dst, tmpBuf, written)
                }
            }
            return alloc.typedArray
        }

        // Uint8Array.prototype.setFromHex(string)
        try defineMethod(u8ProtoVal, "setFromHex", length: 1) { vm, thisVal, args in
            try requireUint8ArrayHeaderOnly(vm, thisVal, method: "Uint8Array.prototype.setFromHex", forWrite: true)
            let mark = vm.pushTempRoot(thisVal)
            let strIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            guard strIdx >= 0 else {
                throw VMError.jsException("TypeError: Uint8Array.prototype.setFromHex requires a string argument")
            }
            let strVal = vm.tempRoot(at: strIdx)
            guard strVal.isString, !vm.isSymbolValue(strVal) else {
                throw VMError.jsException("TypeError: Uint8Array.prototype.setFromHex requires a string argument")
            }
            let (_, abPtr, byteOffset, liveLen) = try requireUint8Array(vm, vm.tempRoot(at: mark), method: "Uint8Array.prototype.setFromHex", forWrite: true)
            let curStr = vm.tempRoot(at: strIdx)
            let utf16Len = curStr.asPtr.map { Int(ch_string_utf16_len(vm.statePtr.pointee.cageBase, $0.raw)) } ?? 0
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            var readUnits = 0
            var written = 0
            if let srcBytes = vm.readStringBytes(curStr) {
                let dst = ab.data?.advanced(by: byteOffset)
                let status = ch_codec_hex_decode(
                    srcBytes.baseAddress, srcBytes.count, utf16Len,
                    dst, dst != nil ? liveLen : 0, &readUnits, &written
                )
                if status == CH_CODEC_ERR_ODD_HEX {
                    throw VMError.jsException("SyntaxError: Hex string must have an even length")
                } else if status != CH_CODEC_OK {
                    throw VMError.jsException("SyntaxError: Invalid hex character")
                }
            } else if (utf16Len & 1) != 0 {
                throw VMError.jsException("SyntaxError: Hex string must have an even length")
            }
            let resPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let resIdx = vm.pushTempRoot(.object(resPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: resIdx), atomId: vm.internAtom("read"), value: .number(Double(readUnits)), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: resIdx), atomId: vm.internAtom("written"), value: .number(Double(written)), attrs: .defaultData)
            return vm.tempRoot(at: resIdx)
        }

        // Uint8Array.prototype.toHex()
        try defineMethod(u8ProtoVal, "toHex", length: 0) { vm, thisVal, _ in
            let (_, abPtr, byteOffset, liveLen) = try requireUint8Array(vm, thisVal, method: "Uint8Array.prototype.toHex")
            if liveLen == 0 { return try vm.allocString("") }
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            guard let data = ab.data else {
                throw VMError.jsException("TypeError: Uint8Array has a detached ArrayBuffer")
            }
            return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: liveLen * 2) { outBuf in
                let outLen = ch_codec_hex_encode(data.advanced(by: byteOffset), liveLen, outBuf.baseAddress!)
                return try vm.allocStringInline(bytes: UnsafeBufferPointer(start: outBuf.baseAddress, count: outLen))
            }
        }
    }
}
