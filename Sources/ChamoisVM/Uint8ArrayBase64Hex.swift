import CChamoisABI
import ChamoisCore
import Foundation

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

        enum Base64Alphabet { case standard, url }
        enum LastChunkHandling { case loose, strict, stopBeforePartial }

        func parseBase64DecodeOptions(_ vm: JSVM, optVal: JSValue) throws -> (Base64Alphabet, LastChunkHandling) {
            if optVal.isUndefined { return (.standard, .loose) }
            guard optVal.isObject || optVal.isClosure else {
                throw VMError.jsException("TypeError: Options must be an object")
            }
            let mark = vm.pushTempRoot(optVal)
            defer { vm.popTempRoots(to: mark) }
            let alphaVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("alphabet"))
            let alphabet: Base64Alphabet
            if alphaVal.isUndefined {
                alphabet = .standard
            } else if alphaVal.isString && !vm.isSymbolValue(alphaVal), let s = vm.readString(alphaVal) {
                switch s {
                case "base64": alphabet = .standard
                case "base64url": alphabet = .url
                default: throw VMError.jsException("TypeError: Invalid alphabet '\(s)'")
                }
            } else {
                throw VMError.jsException("TypeError: alphabet option must be 'base64' or 'base64url'")
            }

            let lchVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("lastChunkHandling"))
            let handling: LastChunkHandling
            if lchVal.isUndefined {
                handling = .loose
            } else if lchVal.isString && !vm.isSymbolValue(lchVal), let s = vm.readString(lchVal) {
                switch s {
                case "loose": handling = .loose
                case "strict": handling = .strict
                case "stop-before-partial": handling = .stopBeforePartial
                default: throw VMError.jsException("TypeError: Invalid lastChunkHandling '\(s)'")
                }
            } else {
                throw VMError.jsException("TypeError: lastChunkHandling option must be 'loose', 'strict', or 'stop-before-partial'")
            }
            return (alphabet, handling)
        }

        @inline(__always)
        func isAsciiWhitespace(_ u: UInt16) -> Bool {
            u == 0x09 || u == 0x0A || u == 0x0C || u == 0x0D || u == 0x20
        }

        @inline(__always)
        func base64CharValue(_ u: UInt16, alphabet: Base64Alphabet) -> UInt8? {
            if u >= 0x41 && u <= 0x5A { return UInt8(u - 0x41) }      // A-Z -> 0..25
            if u >= 0x61 && u <= 0x7A { return UInt8(u - 0x61 + 26) } // a-z -> 26..51
            if u >= 0x30 && u <= 0x39 { return UInt8(u - 0x30 + 52) } // 0-9 -> 52..61
            if alphabet == .standard {
                if u == 0x2B { return 62 } // '+'
                if u == 0x2F { return 63 } // '/'
            } else {
                if u == 0x2D { return 62 } // '-'
                if u == 0x5F { return 63 } // '_'
            }
            return nil
        }

        func decodeBase64(
            units: [UInt16],
            alphabet: Base64Alphabet,
            handling: LastChunkHandling,
            maxLength: Int,
            emitByte: (UInt8) -> Void
        ) throws -> (read: Int, written: Int) {
            if maxLength == 0 { return (0, 0) }
            let n = units.count
            var read = 0
            var written = 0
            var idx = 0
            var chunkVals: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
            var chunkLen = 0

            func skipWhitespace(_ i: inout Int) {
                while i < n && isAsciiWhitespace(units[i]) { i += 1 }
            }

            while true {
                skipWhitespace(&idx)
                if idx >= n {
                    // End of input
                    if chunkLen == 0 {
                        return (n, written)
                    }
                    if handling == .stopBeforePartial {
                        return (read, written)
                    }
                    if handling == .strict {
                        throw VMError.jsException("SyntaxError: Incomplete base64 chunk in strict mode")
                    }
                    // loose mode
                    if chunkLen == 1 {
                        throw VMError.jsException("SyntaxError: Invalid trailing single base64 character")
                    }
                    if chunkLen == 2 {
                        let b0 = (chunkVals.0 << 2) | (chunkVals.1 >> 4)
                        emitByte(b0)
                        written += 1
                        return (n, written)
                    } else {
                        // chunkLen == 3
                        let b0 = (chunkVals.0 << 2) | (chunkVals.1 >> 4)
                        let b1 = ((chunkVals.1 & 0x0F) << 4) | (chunkVals.2 >> 2)
                        emitByte(b0)
                        emitByte(b1)
                        written += 2
                        return (n, written)
                    }
                }

                let ch = units[idx]
                idx += 1

                if ch == 0x3D { // '='
                    if chunkLen < 2 {
                        throw VMError.jsException("SyntaxError: Unexpected '=' in base64 input")
                    }
                    skipWhitespace(&idx)
                    if chunkLen == 2 {
                        if idx >= n {
                            if handling == .stopBeforePartial {
                                return (read, written)
                            }
                            throw VMError.jsException("SyntaxError: Incomplete base64 padding")
                        }
                        if units[idx] != 0x3D {
                            throw VMError.jsException("SyntaxError: Expected second '=' in base64 padding")
                        }
                        idx += 1
                        skipWhitespace(&idx)
                    }
                    if idx < n {
                        throw VMError.jsException("SyntaxError: Trailing data after base64 padding")
                    }
                    if chunkLen == 2 {
                        if handling == .strict && (chunkVals.1 & 0x0F) != 0 {
                            throw VMError.jsException("SyntaxError: Non-zero trailing bits in strict base64")
                        }
                        let b0 = (chunkVals.0 << 2) | (chunkVals.1 >> 4)
                        emitByte(b0)
                        written += 1
                        return (n, written)
                    } else {
                        // chunkLen == 3
                        if handling == .strict && (chunkVals.2 & 0x03) != 0 {
                            throw VMError.jsException("SyntaxError: Non-zero trailing bits in strict base64")
                        }
                        let b0 = (chunkVals.0 << 2) | (chunkVals.1 >> 4)
                        let b1 = ((chunkVals.1 & 0x0F) << 4) | (chunkVals.2 >> 2)
                        emitByte(b0)
                        emitByte(b1)
                        written += 2
                        return (n, written)
                    }
                }

                guard let v = base64CharValue(ch, alphabet: alphabet) else {
                    throw VMError.jsException("SyntaxError: Invalid base64 character")
                }

                let remaining = maxLength - written
                // Check if the chunk we're about to accumulate can even fit in remaining capacity
                if (remaining == 1 && chunkLen == 2) || (remaining == 2 && chunkLen == 3) {
                    return (read, written)
                }

                switch chunkLen {
                case 0: chunkVals.0 = v
                case 1: chunkVals.1 = v
                case 2: chunkVals.2 = v
                default: chunkVals.3 = v
                }
                chunkLen += 1

                if chunkLen == 4 {
                    let b0 = (chunkVals.0 << 2) | (chunkVals.1 >> 4)
                    let b1 = ((chunkVals.1 & 0x0F) << 4) | (chunkVals.2 >> 2)
                    let b2 = ((chunkVals.2 & 0x03) << 6) | chunkVals.3
                    emitByte(b0)
                    emitByte(b1)
                    emitByte(b2)
                    written += 3
                    read = idx
                    chunkLen = 0
                    if written == maxLength {
                        return (read, written)
                    }
                }
            }
        }

        // Uint8Array.fromBase64(string, options?)
        try defineBuiltin(uint8Ctor, name: "fromBase64", value: try registerNativeFunction({ vm, _, args in
            guard let first = args.first, first.isString, !vm.isSymbolValue(first) else {
                throw VMError.jsException("TypeError: Uint8Array.fromBase64 requires a string argument")
            }
            let mark = vm.pushTempRoot(first)
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let optVal = optIdx >= 0 ? vm.tempRoot(at: optIdx) : .undefined
            let (alphabet, handling) = try parseBase64DecodeOptions(vm, optVal: optVal)
            let units = vm.readStringUTF16(vm.tempRoot(at: mark))
            var outBytes: [UInt8] = []
            outBytes.reserveCapacity((units.count * 3) / 4 + 3)
            _ = try decodeBase64(units: units, alphabet: alphabet, handling: handling, maxLength: Int.max) { b in
                outBytes.append(b)
            }
            let alloc = try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: outBytes.count)
            if !outBytes.isEmpty, let taPtr = alloc.typedArray.asPtr {
                let ta = vm.heap.rawPtr(taPtr).load(as: ChTypedArrayCell.self)
                let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                if let dst = ab.data {
                    _ = outBytes.withUnsafeBufferPointer { src in
                        memcpy(dst, src.baseAddress!, outBytes.count)
                    }
                }
            }
            return alloc.typedArray
        }, name: "fromBase64", length: 1), attrs: .builtinMethod)

        // Uint8Array.prototype.setFromBase64(string, options?)
        try defineBuiltin(u8ProtoVal, name: "setFromBase64", value: try registerNativeFunction({ vm, thisVal, args in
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
            let (alphabet, handling) = try parseBase64DecodeOptions(vm, optVal: optVal)
            let (_, abPtr, byteOffset, liveLen) = try requireUint8Array(vm, vm.tempRoot(at: mark), method: "Uint8Array.prototype.setFromBase64", forWrite: true)
            let units = vm.readStringUTF16(vm.tempRoot(at: strIdx))
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            var writePos = 0
            let (read, written) = try decodeBase64(units: units, alphabet: alphabet, handling: handling, maxLength: liveLen) { b in
                if let base = ab.data {
                    base[byteOffset + writePos] = b
                }
                writePos += 1
            }
            let resPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let resIdx = vm.pushTempRoot(.object(resPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: resIdx), atomId: vm.internAtom("read"), value: .number(Double(read)), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: resIdx), atomId: vm.internAtom("written"), value: .number(Double(written)), attrs: .defaultData)
            return vm.tempRoot(at: resIdx)
        }, name: "setFromBase64", length: 1), attrs: .builtinMethod)

        // Uint8Array.prototype.toBase64(options?)
        let b64StdTable: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        let b64UrlTable: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

        try defineBuiltin(u8ProtoVal, name: "toBase64", value: try registerNativeFunction({ vm, thisVal, args in
            try requireUint8ArrayHeaderOnly(vm, thisVal, method: "Uint8Array.prototype.toBase64")
            let mark = vm.pushTempRoot(thisVal)
            let optIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let optVal = optIdx >= 0 ? vm.tempRoot(at: optIdx) : .undefined
            var alphabet: Base64Alphabet = .standard
            var omitPadding = false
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
                    case "base64": alphabet = .standard
                    case "base64url": alphabet = .url
                    default: throw VMError.jsException("TypeError: Invalid alphabet '\(s)'")
                    }
                }
                let omitVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("omitPadding"))
                omitPadding = vm.isTruthy(omitVal)
            }
            let (_, abPtr, byteOffset, liveLen) = try requireUint8Array(vm, vm.tempRoot(at: mark), method: "Uint8Array.prototype.toBase64")
            if liveLen == 0 { return try vm.allocString("") }
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            guard let data = ab.data else {
                throw VMError.jsException("TypeError: Uint8Array has a detached ArrayBuffer")
            }
            let table = (alphabet == .standard) ? b64StdTable : b64UrlTable
            var out: [UInt8] = []
            out.reserveCapacity(((liveLen + 2) / 3) * 4)
            var i = 0
            while i + 3 <= liveLen {
                let b0 = data[byteOffset + i]
                let b1 = data[byteOffset + i + 1]
                let b2 = data[byteOffset + i + 2]
                out.append(table[Int(b0 >> 2)])
                out.append(table[Int(((b0 & 0x03) << 4) | (b1 >> 4))])
                out.append(table[Int(((b1 & 0x0F) << 2) | (b2 >> 6))])
                out.append(table[Int(b2 & 0x3F)])
                i += 3
            }
            let rem = liveLen - i
            if rem == 1 {
                let b0 = data[byteOffset + i]
                out.append(table[Int(b0 >> 2)])
                out.append(table[Int((b0 & 0x03) << 4)])
                if !omitPadding {
                    out.append(0x3D)
                    out.append(0x3D)
                }
            } else if rem == 2 {
                let b0 = data[byteOffset + i]
                let b1 = data[byteOffset + i + 1]
                out.append(table[Int(b0 >> 2)])
                out.append(table[Int(((b0 & 0x03) << 4) | (b1 >> 4))])
                out.append(table[Int((b1 & 0x0F) << 2)])
                if !omitPadding {
                    out.append(0x3D)
                }
            }
            return try out.withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
        }, name: "toBase64", length: 0), attrs: .builtinMethod)

        @inline(__always)
        func hexNibble(_ u: UInt16) -> UInt8? {
            if u >= 0x30 && u <= 0x39 { return UInt8(u - 0x30) }
            if u >= 0x41 && u <= 0x46 { return UInt8(u - 0x41 + 10) }
            if u >= 0x61 && u <= 0x66 { return UInt8(u - 0x61 + 10) }
            return nil
        }

        // Uint8Array.fromHex(string)
        try defineBuiltin(uint8Ctor, name: "fromHex", value: try registerNativeFunction({ vm, _, args in
            guard let first = args.first, first.isString, !vm.isSymbolValue(first) else {
                throw VMError.jsException("TypeError: Uint8Array.fromHex requires a string argument")
            }
            let units = vm.readStringUTF16(first)
            if (units.count & 1) != 0 {
                throw VMError.jsException("SyntaxError: Hex string must have an even length")
            }
            let outLen = units.count >> 1
            var outBytes = [UInt8](repeating: 0, count: outLen)
            for i in 0..<outLen {
                guard let hi = hexNibble(units[i * 2]), let lo = hexNibble(units[i * 2 + 1]) else {
                    throw VMError.jsException("SyntaxError: Invalid hex character")
                }
                outBytes[i] = (hi << 4) | lo
            }
            let alloc = try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: outLen)
            if outLen > 0, let taPtr = alloc.typedArray.asPtr {
                let ta = vm.heap.rawPtr(taPtr).load(as: ChTypedArrayCell.self)
                let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
                if let dst = ab.data {
                    _ = outBytes.withUnsafeBufferPointer { src in
                        memcpy(dst, src.baseAddress!, outLen)
                    }
                }
            }
            return alloc.typedArray
        }, name: "fromHex", length: 1), attrs: .builtinMethod)

        // Uint8Array.prototype.setFromHex(string)
        try defineBuiltin(u8ProtoVal, name: "setFromHex", value: try registerNativeFunction({ vm, thisVal, args in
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
            let units = vm.readStringUTF16(vm.tempRoot(at: strIdx))
            if (units.count & 1) != 0 {
                throw VMError.jsException("SyntaxError: Hex string must have an even length")
            }
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            let pairs = min(units.count >> 1, liveLen)
            if pairs > 0, let base = ab.data {
                for i in 0..<pairs {
                    guard let hi = hexNibble(units[i * 2]), let lo = hexNibble(units[i * 2 + 1]) else {
                        throw VMError.jsException("SyntaxError: Invalid hex character")
                    }
                    base[byteOffset + i] = (hi << 4) | lo
                }
            }
            let resPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let resIdx = vm.pushTempRoot(.object(resPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: resIdx), atomId: vm.internAtom("read"), value: .number(Double(pairs * 2)), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: resIdx), atomId: vm.internAtom("written"), value: .number(Double(pairs)), attrs: .defaultData)
            return vm.tempRoot(at: resIdx)
        }, name: "setFromHex", length: 1), attrs: .builtinMethod)

        // Uint8Array.prototype.toHex()
        let hexChars: [UInt8] = Array("0123456789abcdef".utf8)
        try defineBuiltin(u8ProtoVal, name: "toHex", value: try registerNativeFunction({ vm, thisVal, _ in
            let (_, abPtr, byteOffset, liveLen) = try requireUint8Array(vm, thisVal, method: "Uint8Array.prototype.toHex")
            if liveLen == 0 { return try vm.allocString("") }
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            guard let data = ab.data else {
                throw VMError.jsException("TypeError: Uint8Array has a detached ArrayBuffer")
            }
            var out = [UInt8](repeating: 0, count: liveLen * 2)
            for i in 0..<liveLen {
                let b = data[byteOffset + i]
                out[i * 2] = hexChars[Int(b >> 4)]
                out[i * 2 + 1] = hexChars[Int(b & 0x0F)]
            }
            return try out.withUnsafeBufferPointer { try vm.allocStringInline(bytes: $0) }
        }, name: "toHex", length: 0), attrs: .builtinMethod)
    }
}
