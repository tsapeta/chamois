import CChamoisABI
import ChamoisCore
import Foundation

final class JSTextEncoderBox {}

final class JSTextDecoderBox {
    enum EncodingKind {
        case utf8
        case windows1252
        case utf16le
        case utf16be
    }
    let encodingName: String
    let kind: EncodingKind
    let fatal: Bool
    let ignoreBOM: Bool

    init(encodingName: String, kind: EncodingKind, fatal: Bool, ignoreBOM: Bool) {
        self.encodingName = encodingName
        self.kind = kind
        self.fatal = fatal
        self.ignoreBOM = ignoreBOM
    }

    var decodeError: VMError {
        .jsException("TypeError: The encoded data was not valid for encoding \(encodingName)")
    }

    /// The code points of the bytes 0x80 to 0x9F in windows-1252. All other bytes are their own code point.
    static let windows1252: [UInt16] = [
        0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F,
        0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178,
    ]
}

/// The state of a `TextDecoder` between two calls of `decode` with `stream: true`.
struct TextDecoderStream {
    /// The bytes at the end of the last chunk that are not a complete code point.
    var pending: [UInt8] = []
    /// The text has its first code point already, so a byte order mark is a normal character now.
    var isPastStart = false
}

// MARK: - TextEncoder and TextDecoder

extension JSVM {
    static let textCodingGroupKey = "chamois.lazy.text"

    /// Makes `TextEncoder` and `TextDecoder` lazy globals, without the other Web globals. React Native
    /// has neither, and Expo and other libraries expect them from the engine.
    // @ref LLP 0008#text-coding-globals -- the JSI runtime calls this for each VM
    public func installTextCodingGlobalsLazily() throws {
        try withBoundary {
            _ = try defineLazyGroup(
                on: .object(globalObject),
                keys: [("TextEncoder", .builtinMethod), ("TextDecoder", .builtinMethod)],
                keyPrefix: Self.textCodingGroupKey
            ) { vm, _ in
                try vm.installTextEncoderDecoderGlobals()
            }
        }
    }

    @_spi(ChamoisInternal)
    public func installTextEncoderDecoderGlobals() throws {
        try installTextEncoder()
        try installTextDecoder()
    }

    private func installTextEncoder() throws {
        let protoRoot = pinOldIntrinsicRoot(.object(try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)))
        let shapeId = makeUniqueWebShape(tag: "TextEncoder")

        func check(_ vm: JSVM, _ thisVal: JSValue, _ name: String) throws {
            guard vm.unwrapHostObject(thisVal, as: JSTextEncoderBox.self) != nil else {
                throw VMError.jsException("TypeError: TextEncoder.prototype.\(name) called on incompatible receiver")
            }
        }

        try defineAccessor(on: getOldIntrinsicRoot(protoRoot).asPtr!, name: "encoding", getter: { vm, thisVal, _ in
            try check(vm, thisVal, "encoding")
            return try vm.allocString("utf-8")
        }, setter: nil)

        let encodeFn = try registerNativeFunction({ vm, thisVal, args in
            try check(vm, thisVal, "encode")
            let input = args.first ?? .undefined
            let mark = vm.pushTempRoot(input.isUndefined ? try vm.allocString("") : try vm.toJSStringValue(input))
            defer { vm.popTempRoots(to: mark) }
            // UTF-8 has as many bytes as the WTF-8 of the string: U+FFFD is as long as a lone surrogate.
            let count = vm.readStringBytes(vm.tempRoot(at: mark))?.count ?? 0
            let result = try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: count)
            // The allocation can move the string.
            if let source = vm.readStringBytes(vm.tempRoot(at: mark)), let base = source.baseAddress, count > 0 {
                let buffer = vm.heap.rawPtr(result.arrayBuffer.asPtr!).load(as: ChArrayBufferCell.self)
                var units = 0
                _ = ch_wtf8_encode_into(base, count, buffer.data, count, &units)
            }
            return result.typedArray
        }, name: "encode", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(protoRoot), name: "encode", value: encodeFn, attrs: .builtinMethod)

        let encodeIntoFn = try registerNativeFunction({ vm, thisVal, args in
            try check(vm, thisVal, "encodeInto")
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: TextEncoder.prototype.encodeInto requires 2 arguments")
            }
            let mark = vm.pushTempRoot(args[0])
            let targetIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            vm.tempRoots[mark] = try vm.toJSStringValue(vm.tempRoot(at: mark))

            let target = vm.tempRoot(at: targetIdx)
            vm.syncFromC()
            guard target.isObject, let ptr = target.asPtr, !ptr.isNull else {
                throw VMError.jsException("TypeError: destination must be a Uint8Array")
            }
            let array = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard UInt32(array.header.kind) == CH_CELL_TYPED_ARRAY && UInt32(array.header.aux) == CH_TA_UINT8 else {
                throw VMError.jsException("TypeError: destination must be a Uint8Array")
            }
            let buffer = array.buffer == 0
                ? nil : vm.heap.rawPtr(HeapPtr32(unchecked: array.buffer)).load(as: ChArrayBufferCell.self)
            guard let buffer, (buffer.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.jsException("TypeError: destination Uint8Array is detached")
            }
            var written = 0
            var read = 0
            if let source = vm.readStringBytes(vm.tempRoot(at: mark)), let base = source.baseAddress,
               let data = buffer.data {
                let capacity = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
                written = ch_wtf8_encode_into(base, source.count, data.advanced(by: Int(array.byteOffset)), capacity, &read)
            }

            let resultIdx = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 4)))
            try vm.setProperty(vm.tempRoot(at: resultIdx), atomId: vm.internAtom("read"), value: .number(Double(read)))
            try vm.setProperty(vm.tempRoot(at: resultIdx), atomId: vm.internAtom("written"), value: .number(Double(written)))
            return vm.tempRoot(at: resultIdx)
        }, name: "encodeInto", length: 2)
        try defineBuiltin(getOldIntrinsicRoot(protoRoot), name: "encodeInto", value: encodeIntoFn, attrs: .builtinMethod)

        let ctor = try registerNativeFunction({ vm, _, _ in
            try vm.allocHostObject(JSTextEncoderBox(), shapeId: shapeId, proto: vm.getOldIntrinsicRoot(protoRoot).asPtr!)
        }, name: "TextEncoder", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(protoRoot).asPtr!)
        try defineTextCodingClass("TextEncoder", ctor: ctor, protoRoot: protoRoot)
    }

    private func installTextDecoder() throws {
        let protoRoot = pinOldIntrinsicRoot(.object(try allocObjectCell(inlineCap: 12, proto: objectProto, oldGen: true)))
        let shapeId = makeUniqueWebShape(tag: "TextDecoder")

        func box(_ vm: JSVM, _ thisVal: JSValue, _ name: String) throws -> JSTextDecoderBox {
            guard let box = vm.unwrapHostObject(thisVal, as: JSTextDecoderBox.self) else {
                throw VMError.jsException("TypeError: TextDecoder.prototype.\(name) called on incompatible receiver")
            }
            return box
        }

        try defineAccessor(on: getOldIntrinsicRoot(protoRoot).asPtr!, name: "encoding", getter: { vm, thisVal, _ in
            try vm.allocString(try box(vm, thisVal, "encoding").encodingName)
        }, setter: nil)
        try defineAccessor(on: getOldIntrinsicRoot(protoRoot).asPtr!, name: "fatal", getter: { vm, thisVal, _ in
            .bool(try box(vm, thisVal, "fatal").fatal)
        }, setter: nil)
        try defineAccessor(on: getOldIntrinsicRoot(protoRoot).asPtr!, name: "ignoreBOM", getter: { vm, thisVal, _ in
            .bool(try box(vm, thisVal, "ignoreBOM").ignoreBOM)
        }, setter: nil)

        let decodeFn = try registerNativeFunction({ vm, thisVal, args in
            let decoder = try box(vm, thisVal, "decode")
            let hostId = vm.heap.rawPtr(thisVal.asPtr!).load(as: ChHostObjectCell.self).hostId
            let mark = vm.pushTempRoot(args.first ?? .undefined)
            _ = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            var stream = false
            if args.count > 1, !args[1].isUndefined, !args[1].isNull {
                guard args[1].isObject || args[1].isClosure else {
                    throw VMError.jsException("TypeError: TextDecoder.prototype.decode options must be an object")
                }
                stream = vm.isTruthy(try vm.getPropertyThrowing(args[1], atomId: vm.internAtom("stream")))
            }
            // Forks share `decoder`, so the state of a stream is in the VM.
            var state = vm.textDecoderStreams.removeValue(forKey: hostId) ?? TextDecoderStream()
            let text = try vm.decodeText(bufferRootIdx: mark, decoder: decoder, state: &state, stream: stream)
            if stream { vm.textDecoderStreams[hostId] = state }
            return text
        }, name: "decode", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(protoRoot), name: "decode", value: decodeFn, attrs: .builtinMethod)

        let ctor = try registerNativeFunction({ vm, _, args in
            let mark = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }

            var label = "utf-8"
            if let labelArg = args.first, !labelArg.isUndefined {
                label = try vm.toJSString(labelArg).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            let name: String
            let kind: JSTextDecoderBox.EncodingKind
            switch label {
            case "utf-8", "utf8", "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "x-unicode20utf8":
                name = "utf-8"; kind = .utf8
            case "windows-1252", "ansi_x3.4-1968", "ascii", "cp1252", "cp819", "csisolatin1", "ibm819", "iso-8859-1",
                 "iso-ir-100", "iso8859-1", "iso88591", "iso_8859-1", "iso_8859-1:1987", "l1", "latin1", "us-ascii",
                 "x-cp1252":
                name = "windows-1252"; kind = .windows1252
            case "utf-16", "utf-16le", "ucs-2", "unicode", "csunicode", "iso-10646-ucs-2", "unicodefeff":
                name = "utf-16le"; kind = .utf16le
            case "utf-16be", "unicodefffe":
                name = "utf-16be"; kind = .utf16be
            default:
                throw VMError.jsException("RangeError: The encoding label provided ('\(label)') is invalid")
            }

            var fatal = false
            var ignoreBOM = false
            let options = vm.tempRoot(at: mark)
            if !options.isUndefined && !options.isNull {
                guard options.isObject || options.isClosure else {
                    throw VMError.jsException("TypeError: TextDecoder options must be an object")
                }
                fatal = vm.isTruthy(try vm.getPropertyThrowing(options, atomId: vm.internAtom("fatal")))
                ignoreBOM = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("ignoreBOM")))
            }
            let box = JSTextDecoderBox(encodingName: name, kind: kind, fatal: fatal, ignoreBOM: ignoreBOM)
            let decoder = try vm.allocHostObject(box, shapeId: shapeId, proto: vm.getOldIntrinsicRoot(protoRoot).asPtr!)
            // A dead decoder can have had the same id.
            vm.textDecoderStreams[vm.heap.rawPtr(decoder.asPtr!).load(as: ChHostObjectCell.self).hostId] = nil
            return decoder
        }, name: "TextDecoder", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(protoRoot).asPtr!)
        try defineTextCodingClass("TextDecoder", ctor: ctor, protoRoot: protoRoot)
    }

    private func defineTextCodingClass(_ name: String, ctor: JSValue, protoRoot: Int) throws {
        let mark = pushTempRoot(ctor)
        defer { popTempRoots(to: mark) }
        try defineBuiltin(getOldIntrinsicRoot(protoRoot), name: "constructor", value: tempRoot(at: mark), attrs: .builtinMethod)
        try defineBuiltin(
            getOldIntrinsicRoot(protoRoot), name: "\(JSVM.symPrefix)toStringTag",
            value: try allocString(name, oldGen: true), attrs: .configurable
        )
        try defineBuiltin(.object(globalObject), name: name, value: tempRoot(at: mark), attrs: .builtinMethod)
    }

    // MARK: - Decoding

    /// Decodes the bytes of the buffer or view at `bufferRootIdx` (`undefined` has no bytes).
    private func decodeText(
        bufferRootIdx: Int, decoder: JSTextDecoderBox, state: inout TextDecoderStream, stream: Bool
    ) throws -> JSValue {
        let source = tempRoot(at: bufferRootIdx)
        // A chunk of UTF-8 without errors needs no copy before the string: these bytes are not in the heap.
        if decoder.kind == .utf8, state.pending.isEmpty, !source.isUndefined, !bufferHasInlineBytes(source) {
            return try withBufferSourceBytes(source) {
                try decodeUTF8($0, decoder: decoder, state: &state, stream: stream)
            }
        }
        var bytes = state.pending
        if !source.isUndefined { try withBufferSourceBytes(source) { bytes.append(contentsOf: $0) } }
        return try bytes.withUnsafeBufferPointer { bytes in
            switch decoder.kind {
            case .utf8: try decodeUTF8(bytes, decoder: decoder, state: &state, stream: stream)
            case .windows1252: try decodeWindows1252(bytes)
            case .utf16le, .utf16be: try decodeUTF16(bytes, decoder: decoder, state: &state, stream: stream)
            }
        }
    }

    /// The bytes of a small buffer are in the heap, and a GC can move them.
    private func bufferHasInlineBytes(_ value: JSValue) -> Bool {
        syncFromC()
        guard value.isObject, let ptr = value.asPtr, !ptr.isNull else { return false }
        let raw = heap.rawPtr(ptr)
        let buffer: UInt32
        switch UInt32(raw.load(as: ChCellHeader.self).kind) {
        case CH_CELL_ARRAY_BUFFER: buffer = ptr.raw
        case CH_CELL_TYPED_ARRAY: buffer = raw.load(as: ChTypedArrayCell.self).buffer
        case CH_CELL_DATA_VIEW: buffer = raw.load(as: ChDataViewCell.self).buffer
        default: return false
        }
        guard buffer != 0 else { return false }
        let aux = heap.rawPtr(HeapPtr32(unchecked: buffer)).load(as: ChCellHeader.self).aux
        return (UInt32(aux) & UInt32(CH_AB_AUX_INLINE)) != 0
    }

    private func decodeUTF8(
        _ bytes: UnsafeBufferPointer<UInt8>, decoder: JSTextDecoderBox, state: inout TextDecoderStream, stream: Bool
    ) throws -> JSValue {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return try allocString("") }
        let end = stream ? ch_utf8_complete_length(base, bytes.count) : bytes.count
        state.pending = Array(bytes[end...])
        var start = 0
        if !state.isPastStart, end > 0 {
            state.isPastStart = true
            if !decoder.ignoreBOM, end >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { start = 3 }
        }
        let text = UnsafeBufferPointer(rebasing: bytes[start..<end])
        if text.isEmpty || ch_utf8_is_valid(text.baseAddress, text.count) != 0 {
            return try allocStringInline(bytes: text)
        }
        if decoder.fatal { throw decoder.decodeError }
        return try allocString(String(decoding: text, as: UTF8.self))
    }

    private func decodeWindows1252(_ bytes: UnsafeBufferPointer<UInt8>) throws -> JSValue {
        let units = bytes.map { byte in
            byte >= 0x80 && byte < 0xA0 ? JSTextDecoderBox.windows1252[Int(byte - 0x80)] : UInt16(byte)
        }
        return try units.withUnsafeBufferPointer { try allocStringFromUTF16($0.baseAddress, count: $0.count) }
    }

    private func decodeUTF16(
        _ bytes: UnsafeBufferPointer<UInt8>, decoder: JSTextDecoderBox, state: inout TextDecoderStream, stream: Bool
    ) throws -> JSValue {
        let high = decoder.kind == .utf16le ? 1 : 0
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2 + 1)
        for i in stride(from: 0, to: bytes.count - 1, by: 2) {
            units.append(UInt16(bytes[i + high]) << 8 | UInt16(bytes[i + 1 - high]))
        }
        if stream {
            // The next chunk can have the other byte, or the second half of a surrogate pair.
            var held = bytes.count % 2
            if let last = units.last, last & 0xFC00 == 0xD800 {
                units.removeLast()
                held += 2
            }
            state.pending = Array(bytes[(bytes.count - held)...])
        } else if bytes.count % 2 != 0 {
            if decoder.fatal { throw decoder.decodeError }
            // One U+FFFD for the incomplete end, also after the first half of a surrogate pair.
            if let last = units.last, last & 0xFC00 == 0xD800 { units.removeLast() }
            units.append(0xFFFD)
        }
        var i = 0
        while i < units.count {
            if units[i] & 0xF800 == 0xD800 {
                if units[i] & 0xFC00 == 0xD800, i + 1 < units.count, units[i + 1] & 0xFC00 == 0xDC00 {
                    i += 1
                } else if decoder.fatal {
                    throw decoder.decodeError
                } else {
                    units[i] = 0xFFFD
                }
            }
            i += 1
        }
        var start = 0
        if !state.isPastStart, let first = units.first {
            state.isPastStart = true
            if !decoder.ignoreBOM, first == 0xFEFF { start = 1 }
        }
        return try units[start...].withUnsafeBufferPointer { try allocStringFromUTF16($0.baseAddress, count: $0.count) }
    }

    /// Extracts raw bytes from an `ArrayBuffer`, `SharedArrayBuffer`, `TypedArray`, or `DataView`.
    @_spi(ChamoisInternal)
    public func extractBufferSourceBytes(_ val: JSValue) throws -> [UInt8] {
        try withBufferSourceBytes(val) { Array($0) }
    }

    /// Calls `body` with the bytes of an ArrayBuffer or of a view. The pointer is valid only until the
    /// next allocation: a small buffer has its bytes in the heap (`CH_AB_AUX_INLINE`).
    @_spi(ChamoisInternal)
    public func withBufferSourceBytes<T>(_ val: JSValue, _ body: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        syncFromC()
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else {
            throw VMError.jsException("TypeError: Argument must be an ArrayBuffer or ArrayBufferView")
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_ARRAY_BUFFER:
            let ab = raw.load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: ArrayBuffer is detached")
            }
            let len = Int(ab.header.extra)
            guard len > 0, let data = ab.data else { return try body(UnsafeBufferPointer(start: nil, count: 0)) }
            let buf = UnsafeBufferPointer<UInt8>(start: data, count: len)
            return try body(buf)

        case CH_CELL_TYPED_ARRAY:
            let ta = raw.load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else {
                throw VMError.jsException("TypeError: TypedArray has a detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: ta.buffer)
            let ab = heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: TypedArray has a detached ArrayBuffer")
            }
            let elemSize = Int(ch_typed_array_elem_size(ta.header.aux))
            let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
            let byteLen = liveLen * elemSize
            let byteOff = Int(ta.byteOffset)
            guard byteLen > 0, let data = ab.data, byteOff + byteLen <= Int(ab.header.extra) else {
                return try body(UnsafeBufferPointer(start: nil, count: 0))
            }
            let buf = UnsafeBufferPointer<UInt8>(start: data.advanced(by: byteOff), count: byteLen)
            return try body(buf)

        case CH_CELL_DATA_VIEW:
            let dv = raw.load(as: ChDataViewCell.self)
            guard dv.buffer != 0 else {
                throw VMError.jsException("TypeError: DataView has a detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: dv.buffer)
            let ab = heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: DataView has a detached ArrayBuffer")
            }
            let byteOff = Int(dv.byteOffset)
            let abLen = Int(ab.header.extra)
            let byteLen: Int
            if (dv.header.flags & UInt8(CH_FLAG_VIEW_AUTO_LEN)) != 0 {
                guard byteOff <= abLen else {
                    throw VMError.jsException("TypeError: DataView is out of bounds")
                }
                byteLen = abLen - byteOff
            } else {
                byteLen = Int(dv.header.extra)
                guard byteOff + byteLen <= abLen else {
                    throw VMError.jsException("TypeError: DataView is out of bounds")
                }
            }
            guard byteLen > 0, let data = ab.data else { return try body(UnsafeBufferPointer(start: nil, count: 0)) }
            let buf = UnsafeBufferPointer<UInt8>(start: data.advanced(by: byteOff), count: byteLen)
            return try body(buf)

        default:
            throw VMError.jsException("TypeError: Argument must be an ArrayBuffer or ArrayBufferView")
        }
    }

    @_spi(ChamoisInternal)
    public func makeUniqueWebShape(tag: String) -> UInt32 {
        if let known = webShapeIds[tag] { return known }
        let markerAtom = internAtom("\(JSVM.internalPrefix)web_\(tag)")
        let shape = shapes.transitionAdd(
            from: shapes.rootShapeId,
            atomId: markerAtom,
            inlineCap: ShapeTable.allInline,
            unique: true
        ).nextShape
        webShapeIds[tag] = shape
        return shape
    }
}

extension JSTextEncoderBox: InspectableHostObject {
    var inspectedHostObject: InspectedHostObject { .textEncoder }
}

extension JSTextDecoderBox: InspectableHostObject {
    var inspectedHostObject: InspectedHostObject { .textDecoder }
}
