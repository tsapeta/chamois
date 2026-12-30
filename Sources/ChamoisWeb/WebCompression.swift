import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// `CompressionStream` and `DecompressionStream`. The state of the C code is in an ArrayBuffer that script code cannot see,
// so a fork and a snapshot have a copy of it.

extension JSVM {
    static let webCompressionGroupKey = "chamois.lazy.web.compression"
    /// The most bytes in one chunk of the output of a `DecompressionStream`, about.
    private static let decompressedChunkSize = 65_536

    /// Makes both classes lazy globals.
    func installWebCompressionGlobals() throws {
        try defineLazyGlobals(["CompressionStream", "DecompressionStream"], key: JSVM.webCompressionGroupKey) { vm in
            try vm.defineCompressionClass("CompressionStream", .compression, isInflate: false)
            try vm.defineCompressionClass("DecompressionStream", .decompression, isInflate: true)
        }
    }

    private func defineCompressionClass(_ name: String, _ brand: WebBrand, isInflate: Bool) throws {
        let readable = internAtom("readable"), writable = internAtom("writable"), enqueue = internAtom("enqueue")

        // `this` of both functions is the ArrayBuffer with the state.
        func push(_ vm: JSVM, state: Int, _ input: JSValue?, controller: Int) throws {
            let source = vm.pushTempRoot(input ?? .undefined)
            defer { vm.popTempRoots(to: source) }
            var offset = 0, isDone = false
            while !isDone {
                var output: UnsafeMutablePointer<UInt8>?, count = 0
                let status = try vm.withOptionalBytes(at: source) { bytes in
                    let memory = UnsafeMutableRawPointer(vm.arrayBufferBytes(vm.tempRoot(at: state)).baseAddress!)
                    let rest = UnsafeBufferPointer(rebasing: bytes[min(offset, bytes.count)...])
                    if !isInflate {
                        isDone = true
                        return ch_deflate_stream_push(memory, rest.baseAddress, rest.count, input == nil ? 1 : 0, &output, &count)
                    }
                    var consumed = 0
                    let status = ch_inflate_stream_push(memory, rest.baseAddress, rest.count, JSVM.decompressedChunkSize, &consumed, &output, &count)
                    offset += consumed
                    isDone = count < JSVM.decompressedChunkSize
                    return status
                }
                defer { ch_zlib_free(output) }
                guard status == CH_ZLIB_OK.rawValue else {
                    throw VMError.jsException("TypeError: " + (isInflate ? "The compressed data was not valid" : "The data could not be compressed"))
                }
                if count > 0 {
                    let chunk = vm.pushTempRoot(try vm.allocTypedArray(copying: UnsafeBufferPointer(start: output, count: count)).typedArray)
                    let method = try vm.getPropertyThrowing(vm.tempRoot(at: controller), atomId: enqueue)
                    _ = try vm.call(method, thisVal: vm.tempRoot(at: controller), args: [vm.tempRoot(at: chunk)])
                    vm.popTempRoots(to: chunk)
                }
            }
        }
        let transform = pinOldIntrinsicRoot(try registerNativeFunction({ vm, this, arguments in
            let state = vm.pushTempRoot(this)
            defer { vm.popTempRoots(to: state) }
            let chunk = vm.pushTempRoot(arguments.first ?? .undefined), controller = vm.pushTempRoot(arguments.count > 1 ? arguments[1] : .undefined)
            guard vm.isBufferSource(vm.tempRoot(at: chunk)) else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"chunk\" argument must be an instance of ArrayBuffer or ArrayBufferView.")
            }
            try push(vm, state: state, vm.tempRoot(at: chunk), controller: controller)
            return .undefined
        }, name: "transform", length: 2))
        let flush = pinOldIntrinsicRoot(try registerNativeFunction({ vm, this, arguments in
            let state = vm.pushTempRoot(this)
            defer { vm.popTempRoots(to: state) }
            let controller = vm.pushTempRoot(arguments.first ?? .undefined)
            if !isInflate {
                try push(vm, state: state, nil, controller: controller)
            } else if ch_inflate_stream_is_complete(vm.arrayBufferBytes(vm.tempRoot(at: state)).baseAddress) == 0 {
                throw VMError.jsException("TypeError: The compressed data ended too early")
            }
            return .undefined
        }, name: "flush", length: 1))

        let webClass = try defineWebClass(name, length: 1, brand, fields: 2) { call in
            let vm = call.vm
            try call.requireArguments("format")
            let format = try vm.toJSString(call.argument(0))
            guard let code = ["deflate-raw": CH_ZLIB_RAW, "deflate": CH_ZLIB_ZLIB, "gzip": CH_ZLIB_GZIP][format] else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_ARG_VALUE", "The argument 'format' is invalid. Received '\(format)'")
            }
            let state = vm.pushTempRoot(try vm.allocArrayBuffer(byteLength: isInflate ? ch_inflate_stream_size() : ch_deflate_stream_size()))
            let memory = UnsafeMutableRawPointer(vm.arrayBufferBytes(vm.tempRoot(at: state)).baseAddress!)
            if isInflate { ch_inflate_stream_init(memory, Int32(code.rawValue)) } else { ch_deflate_stream_init(memory, Int32(code.rawValue), -1) }

            let transformer = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 2)))
            for (name, function) in [("transform", transform), ("flush", flush)] {
                let bound = try [vm.tempRoot(at: state)].withUnsafeBufferPointer { try vm.bindFunction(vm.getOldIntrinsicRoot(function), args: $0) }
                try vm.setProperty(vm.tempRoot(at: transformer), atomId: vm.internAtom(name), value: bound)
            }
            let constructor = vm.getGlobal("TransformStream")
            let stream = vm.pushTempRoot(try [vm.tempRoot(at: transformer)].withUnsafeBufferPointer { try vm.constructValue(constructor, args: $0) })
            for side in [readable, writable] {
                try vm.setWebField(call.state, side, try vm.getPropertyThrowing(vm.tempRoot(at: stream), atomId: side))
            }
        }
        try defineWebFields(webClass, "readable", "writable")
        try defineWebGlobal(webClass)
    }

    /// Calls `body` with the bytes of the buffer at the temp root, or with no bytes when the value is undefined.
    private func withOptionalBytes<T>(at root: Int, _ body: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        tempRoot(at: root).isUndefined ? try body(UnsafeBufferPointer(start: nil, count: 0)) : try withBufferSourceBytes(tempRoot(at: root), body)
    }
}
