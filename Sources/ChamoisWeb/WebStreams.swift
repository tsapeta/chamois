import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// MARK: - WHATWG Streams (Pure Swift inside ChamoisVM, zero ChamoisCompile dependency)

/// Pure-Swift WHATWG Streams implementation using heap-allocated JS objects for all stream state
/// and shared bound native functions (`JSVM.bindFunction`), so:
/// - works in compiler-free `ChamoisRuntime` (iOS/embedded) and under `allowsDynamicCode = false`,
/// - allocates zero permanent `nativeFunctions` entries per stream/read/write operation,
/// - traces all queues, readers, writers, and promises directly through the moving GC,
/// - stays 100% compatible with `VMCheckpoint` rollback/fork and `.chsnap` snapshots.
extension JSVM {
    /// The first use of one of these names defines all of them. `fetch` and `Blob` use the functions `__ch_...`.
    func installWebStreamsGlobals() throws {
        let names = [
            "ReadableStream", "ReadableStreamDefaultController", "ReadableStreamDefaultReader", "WritableStream", "WritableStreamDefaultController",
            "WritableStreamDefaultWriter", "TransformStream", "TransformStreamDefaultController", "TextEncoderStream", "TextDecoderStream",
            "ByteLengthQueuingStrategy", "CountQueuingStrategy", "__ch_body_streams", "__ch_is_readable_stream", "__ch_stream_collect_bytes",
            "__ch_stream_create_push_task", "__ch_stream_from_bytes", "__ch_stream_is_used", "__ch_stream_read_array_buffer", "__ch_stream_read_json",
            "__ch_stream_read_text",
        ]
        try defineLazyGlobals(names, key: "chamois.lazy.web.streams") { try $0.defineWebStreamsClasses() }
    }

    private func defineWebStreamsClasses() throws {
        // Internal hidden property atoms (internalPrefix keeps them out of Object.keys / JSON / structuredClone)
        let kStream = internAtom("\(JSVM.internalPrefix)ws_stream")
        let kState = internAtom("\(JSVM.internalPrefix)ws_state")
        let kStoredError = internAtom("\(JSVM.internalPrefix)ws_err")
        let kController = internAtom("\(JSVM.internalPrefix)ws_ctrl")
        let kReader = internAtom("\(JSVM.internalPrefix)ws_reader")
        let kWriter = internAtom("\(JSVM.internalPrefix)ws_writer")
        let kDisturbed = internAtom("\(JSVM.internalPrefix)ws_dist")
        let kSource = internAtom("\(JSVM.internalPrefix)ws_src")
        let kSink = internAtom("\(JSVM.internalPrefix)ws_sink")
        let kSizeFn = internAtom("\(JSVM.internalPrefix)ws_size")
        let kHWM = internAtom("\(JSVM.internalPrefix)ws_hwm")
        let kQueue = internAtom("\(JSVM.internalPrefix)ws_q")
        let kQueueTotal = internAtom("\(JSVM.internalPrefix)ws_qtot")
        let kStarted = internAtom("\(JSVM.internalPrefix)ws_started")
        let kCloseReq = internAtom("\(JSVM.internalPrefix)ws_closereq")
        let kPulling = internAtom("\(JSVM.internalPrefix)ws_pulling")
        let kPullAgain = internAtom("\(JSVM.internalPrefix)ws_pullagain")
        let kReadReqs = internAtom("\(JSVM.internalPrefix)ws_rreqs")
        let kClosedDef = internAtom("\(JSVM.internalPrefix)ws_cdef")
        let kReadyDef = internAtom("\(JSVM.internalPrefix)ws_rdef")
        let kReadySettled = internAtom("\(JSVM.internalPrefix)ws_rset")
        let kInFlight = internAtom("\(JSVM.internalPrefix)ws_inflight")
        let kCloseQueued = internAtom("\(JSVM.internalPrefix)ws_cq")
        let kDefP = internAtom("\(JSVM.internalPrefix)ws_dp")
        let kDefRes = internAtom("\(JSVM.internalPrefix)ws_dres")
        let kDefRej = internAtom("\(JSVM.internalPrefix)ws_drej")
        let kItemVal = internAtom("\(JSVM.internalPrefix)ws_iv")
        let kItemSize = internAtom("\(JSVM.internalPrefix)ws_is")
        let kItemType = internAtom("\(JSVM.internalPrefix)ws_it")
        let kItemDef = internAtom("\(JSVM.internalPrefix)ws_id")
        let kAux0 = internAtom("\(JSVM.internalPrefix)ws_a0")
        let kAux1 = internAtom("\(JSVM.internalPrefix)ws_a1")
        let kAux2 = internAtom("\(JSVM.internalPrefix)ws_a2")
        let kAux3 = internAtom("\(JSVM.internalPrefix)ws_a3")
        let kAux4 = internAtom("\(JSVM.internalPrefix)ws_a4")
        let kAux5 = internAtom("\(JSVM.internalPrefix)ws_a5")
        let kAux6 = internAtom("\(JSVM.internalPrefix)ws_a6")
        let kAux7 = internAtom("\(JSVM.internalPrefix)ws_a7")
        let kAux8 = internAtom("\(JSVM.internalPrefix)ws_a8")
        let kAux9 = internAtom("\(JSVM.internalPrefix)ws_a9")
        let kSignal = internAtom("\(JSVM.internalPrefix)ws_signal")

        let aValue = internAtom("value")
        let aDone = internAtom("done")
        let aThen = internAtom("then")
        let aRead = internAtom("read")
        let aWrite = internAtom("write")
        let aClose = internAtom("close")
        let aCancel = internAtom("cancel")
        let aAbort = internAtom("abort")
        let aStart = internAtom("start")
        let aPull = internAtom("pull")
        let aTransform = internAtom("transform")
        let aFlush = internAtom("flush")
        let aSize = internAtom("size")
        let aHighWaterMark = internAtom("highWaterMark")
        let aByteLength = internAtom("byteLength")
        let aReadable = internAtom("readable")
        let aWritable = internAtom("writable")
        let aReady = internAtom("ready")
        let aClosed = internAtom("closed")
        let aGetWriter = internAtom("getWriter")
        let aReleaseLock = internAtom("releaseLock")
        let aEnqueue = internAtom("enqueue")
        let aError = internAtom("error")
        let aPipeTo = internAtom("pipeTo")
        let aNext = internAtom("next")
        let aReturn = internAtom("return")
        let aShift = internAtom("shift")
        let aPreventClose = internAtom("preventClose")
        let aPreventAbort = internAtom("preventAbort")
        let aPreventCancel = internAtom("preventCancel")
        let aSignal = internAtom("signal")
        let aEncoding = internAtom("encoding")
        let aFatal = internAtom("fatal")
        let aIgnoreBOM = internAtom("ignoreBOM")
        let aDecode = internAtom("decode")
        let aStream = internAtom("stream")
        let aResolve = internAtom("resolve")
        let aReject = internAtom("reject")
        let symAsyncIteratorKey = "\(JSVM.symPrefix)asyncIterator"
        let aSymIter = internAtom(JSVM.symIterator)
        let aSymAsyncIter = internAtom(symAsyncIteratorKey)

        // State numeric codes: 0 = readable/writable, 1 = closed, 2 = errored
        let STATE_OPEN: Double = 0
        let STATE_CLOSED: Double = 1
        let STATE_ERRORED: Double = 2

        // --- Tiny GC-safe helpers ---
        @inline(__always)
        func wsSet(_ vm: JSVM, _ objIdx: Int, _ atom: UInt32, _ val: JSValue) throws {
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: vIdx) }
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: atom, value: vm.tempRoot(at: vIdx), attrs: .defaultData)
        }

        @inline(__always)
        func wsGet(_ vm: JSVM, _ objIdx: Int, _ atom: UInt32) -> JSValue {
            vm.getProperty(vm.tempRoot(at: objIdx), atomId: atom)
        }

        func wsBind(_ vm: JSVM, _ fn: JSValue, thisArg: JSValue, args: [JSValue] = []) throws -> JSValue {
            let mark = vm.pushTempRoot(fn)
            let thisIdx = vm.pushTempRoot(thisArg)
            var extraIndices: [Int] = []
            extraIndices.reserveCapacity(args.count)
            for a in args { extraIndices.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            var allArgs: [JSValue] = [vm.tempRoot(at: thisIdx)]
            for idx in extraIndices { allArgs.append(vm.tempRoot(at: idx)) }
            return try allArgs.withUnsafeBufferPointer { buf in
                try vm.bindFunction(vm.tempRoot(at: mark), args: buf)
            }
        }

        func wsPromiseResolve(_ vm: JSVM, _ val: JSValue) throws -> JSValue {
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: vIdx) }
            let pCtor = vm.getGlobal("Promise")
            let pIdx = vm.pushTempRoot(pCtor)
            let resFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: aResolve)
            return try vm.call(resFn, thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: vIdx)])
        }

        func wsPromiseReject(_ vm: JSVM, _ err: JSValue) throws -> JSValue {
            let eIdx = vm.pushTempRoot(err)
            defer { vm.popTempRoots(to: eIdx) }
            let pCtor = vm.getGlobal("Promise")
            let pIdx = vm.pushTempRoot(pCtor)
            let rejFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: aReject)
            return try vm.call(rejFn, thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: eIdx)])
        }

        func wsPromiseRejectError(_ vm: JSVM, _ err: Error) throws -> JSValue {
            let jsErr = try vm.errorToJSValue(err)
            return try wsPromiseReject(vm, jsErr)
        }

        // Reusable no-op rejection swallower so internal `closed`/`ready` deferreds never leak unhandled rejections.
        let noopFn = try registerNativeFunction({ _, _, _ in .undefined }, name: "wsNoop", length: 0)
        let noopRoot = pinOldIntrinsicRoot(noopFn)

        func wsThen(_ vm: JSVM, _ promise: JSValue, onF: JSValue, onR: JSValue = .undefined) throws -> JSValue {
            let pIdx = vm.pushTempRoot(promise)
            let fIdx = vm.pushTempRoot(onF)
            let rIdx = vm.pushTempRoot(onR)
            defer { vm.popTempRoots(to: pIdx) }
            let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: aThen)
            return try vm.call(thenFn, thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: fIdx), vm.tempRoot(at: rIdx)])
        }

        func wsMakeDeferred(_ vm: JSVM, swallowRejection: Bool = false) throws -> JSValue {
            let cap = try vm.createPromiseCapability()
            let pIdx = vm.pushTempRoot(vm.getRoot(cap.promiseRoot))
            let resIdx = vm.pushTempRoot(vm.getRoot(cap.resolveRoot))
            let rejIdx = vm.pushTempRoot(vm.getRoot(cap.rejectRoot))
            defer { vm.popTempRoots(to: pIdx) }
            cap.release(in: vm)
            let boxPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let boxIdx = vm.pushTempRoot(.object(boxPtr))
            try wsSet(vm, boxIdx, kDefP, vm.tempRoot(at: pIdx))
            try wsSet(vm, boxIdx, kDefRes, vm.tempRoot(at: resIdx))
            try wsSet(vm, boxIdx, kDefRej, vm.tempRoot(at: rejIdx))
            if swallowRejection {
                _ = try? wsThen(vm, vm.tempRoot(at: pIdx), onF: .undefined, onR: vm.getOldIntrinsicRoot(noopRoot))
            }
            return vm.tempRoot(at: boxIdx)
        }

        func wsResolveDeferred(_ vm: JSVM, _ defVal: JSValue, _ val: JSValue = .undefined) throws {
            let dIdx = vm.pushTempRoot(defVal)
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: dIdx) }
            let resFn = wsGet(vm, dIdx, kDefRes)
            if vm.isCallable(resFn) {
                _ = try vm.call(resFn, thisVal: .undefined, args: [vm.tempRoot(at: vIdx)])
            }
        }

        func wsRejectDeferred(_ vm: JSVM, _ defVal: JSValue, _ err: JSValue) throws {
            let dIdx = vm.pushTempRoot(defVal)
            let eIdx = vm.pushTempRoot(err)
            defer { vm.popTempRoots(to: dIdx) }
            let rejFn = wsGet(vm, dIdx, kDefRej)
            if vm.isCallable(rejFn) {
                _ = try vm.call(rejFn, thisVal: .undefined, args: [vm.tempRoot(at: eIdx)])
            }
        }

        func wsMakeIterResult(_ vm: JSVM, value: JSValue, done: Bool) throws -> JSValue {
            let vIdx = vm.pushTempRoot(value)
            defer { vm.popTempRoots(to: vIdx) }
            let oPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let oIdx = vm.pushTempRoot(.object(oPtr))
            try wsSet(vm, oIdx, aValue, vm.tempRoot(at: vIdx))
            try wsSet(vm, oIdx, aDone, .bool(done))
            return vm.tempRoot(at: oIdx)
        }

        func wsShift(_ vm: JSVM, _ arrIdx: Int) throws -> JSValue {
            let shiftFn = try vm.getPropertyThrowing(vm.tempRoot(at: arrIdx), atomId: aShift)
            return try vm.call(shiftFn, thisVal: vm.tempRoot(at: arrIdx), args: [])
        }

        func wsExtractHWM(_ vm: JSVM, _ strategy: JSValue, defaultHWM: Double) throws -> Double {
            if strategy.isUndefined || strategy.isNull { return defaultHWM }
            let sIdx = vm.pushTempRoot(strategy)
            defer { vm.popTempRoots(to: sIdx) }
            let v = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: aHighWaterMark)
            if v.isUndefined { return defaultHWM }
            let d = try vm.toNumberThrowing(v)
            if d.isNaN || d < 0 {
                throw VMError.jsException("RangeError: highWaterMark must be a non-negative number")
            }
            return d
        }

        func wsExtractSizeFn(_ vm: JSVM, _ strategy: JSValue) throws -> JSValue {
            if strategy.isUndefined || strategy.isNull { return .undefined }
            let sIdx = vm.pushTempRoot(strategy)
            defer { vm.popTempRoots(to: sIdx) }
            let fn = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: aSize)
            if fn.isUndefined { return .undefined }
            guard vm.isCallable(fn) else {
                throw VMError.jsException("TypeError: strategy.size must be a function")
            }
            return fn
        }

        func wsComputeSize(_ vm: JSVM, sizeFn: JSValue, chunk: JSValue) throws -> Double {
            if sizeFn.isUndefined { return 1.0 }
            let fIdx = vm.pushTempRoot(sizeFn)
            let cIdx = vm.pushTempRoot(chunk)
            defer { vm.popTempRoots(to: fIdx) }
            let res = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [vm.tempRoot(at: cIdx)])
            let d = try vm.toNumberThrowing(res)
            if !d.isFinite || d < 0 {
                throw VMError.jsException("RangeError: Invalid chunk size")
            }
            return d
        }

        // Convert Uint8Array / ArrayBufferView / ArrayBuffer / string to Uint8Array
        func wsToUint8Array(_ vm: JSVM, _ chunk: JSValue, allowString: Bool) throws -> JSValue {
            let cIdx = vm.pushTempRoot(chunk)
            defer { vm.popTempRoots(to: cIdx) }
            let c = vm.tempRoot(at: cIdx)
            if allowString && c.isString {
                let s = try vm.toJSString(c)
                let bytes = Array(s.utf8)
                return try bytes.withUnsafeBufferPointer { try vm.allocTypedArray(copying: $0).typedArray }
            }
            if c.isObject, let ptr = c.asPtr, !ptr.isNull {
                vm.syncFromC()
                let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY && hdr.aux == UInt16(CH_TA_UINT8) {
                    return c
                }
                if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY || UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER || UInt32(hdr.kind) == CH_CELL_DATA_VIEW {
                    let bytes = try vm.extractBufferSourceBytes(c)
                    return try bytes.withUnsafeBufferPointer { try vm.allocTypedArray(copying: $0).typedArray }
                }
            }
            throw VMError.jsException("TypeError: Stream chunk must be a BufferSource")
        }

        // =========================================================================
        // 1. ByteLengthQueuingStrategy & CountQueuingStrategy
        // =========================================================================
        let blqsProtoPtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let blqsProtoRoot = pinOldIntrinsicRoot(.object(blqsProtoPtr))
        let blqsSizeFn = try registerNativeFunction({ vm, _, args in
            let chunk = args.first ?? .undefined
            return try vm.getPropertyThrowing(chunk, atomId: aByteLength)
        }, name: "size", length: 1)
        try defineBuiltin(getOldIntrinsicRoot(blqsProtoRoot), name: "size", value: blqsSizeFn, attrs: .builtinMethod)
        let blqsCtor = try registerNativeFunction({ vm, _, args in
            guard let initObj = args.first, initObj.isObject || initObj.isClosure else {
                throw VMError.jsException("TypeError: ByteLengthQueuingStrategy requires an object with highWaterMark")
            }
            let iIdx = vm.pushTempRoot(initObj)
            defer { vm.popTempRoots(to: iIdx) }
            let hwmVal = try vm.getPropertyThrowing(vm.tempRoot(at: iIdx), atomId: aHighWaterMark)
            if hwmVal.isUndefined {
                throw VMError.jsException("TypeError: ByteLengthQueuingStrategy requires highWaterMark")
            }
            let hwm = try vm.toNumberThrowing(hwmVal)
            let objPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.getOldIntrinsicRoot(blqsProtoRoot).asPtr!)
            let oIdx = vm.pushTempRoot(.object(objPtr))
            try wsSet(vm, oIdx, aHighWaterMark, .number(hwm))
            return vm.tempRoot(at: oIdx)
        }, name: "ByteLengthQueuingStrategy", length: 1, isConstructor: true, prototype: getOldIntrinsicRoot(blqsProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(blqsProtoRoot), name: "constructor", value: blqsCtor, attrs: .builtinMethod)
        try defineWebTag("ByteLengthQueuingStrategy", on: getOldIntrinsicRoot(blqsProtoRoot))
        try defineBuiltin(.object(globalObject), name: "ByteLengthQueuingStrategy", value: blqsCtor, attrs: .builtinMethod)

        let cqsProtoPtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let cqsProtoRoot = pinOldIntrinsicRoot(.object(cqsProtoPtr))
        let cqsSizeFn = try registerNativeFunction({ _, _, _ in .number(1) }, name: "size", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(cqsProtoRoot), name: "size", value: cqsSizeFn, attrs: .builtinMethod)
        let cqsCtor = try registerNativeFunction({ vm, _, args in
            guard let initObj = args.first, initObj.isObject || initObj.isClosure else {
                throw VMError.jsException("TypeError: CountQueuingStrategy requires an object with highWaterMark")
            }
            let iIdx = vm.pushTempRoot(initObj)
            defer { vm.popTempRoots(to: iIdx) }
            let hwmVal = try vm.getPropertyThrowing(vm.tempRoot(at: iIdx), atomId: aHighWaterMark)
            if hwmVal.isUndefined {
                throw VMError.jsException("TypeError: CountQueuingStrategy requires highWaterMark")
            }
            let hwm = try vm.toNumberThrowing(hwmVal)
            let objPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.getOldIntrinsicRoot(cqsProtoRoot).asPtr!)
            let oIdx = vm.pushTempRoot(.object(objPtr))
            try wsSet(vm, oIdx, aHighWaterMark, .number(hwm))
            return vm.tempRoot(at: oIdx)
        }, name: "CountQueuingStrategy", length: 1, isConstructor: true, prototype: getOldIntrinsicRoot(cqsProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(cqsProtoRoot), name: "constructor", value: cqsCtor, attrs: .builtinMethod)
        try defineWebTag("CountQueuingStrategy", on: getOldIntrinsicRoot(cqsProtoRoot))
        try defineBuiltin(.object(globalObject), name: "CountQueuingStrategy", value: cqsCtor, attrs: .builtinMethod)

        // =========================================================================
        // 2. ReadableStream, ReadableStreamDefaultController, ReadableStreamDefaultReader
        // =========================================================================
        let rsProtoPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let rsProtoRoot = pinOldIntrinsicRoot(.object(rsProtoPtr))
        let rsCtrlProtoPtr = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        let rsCtrlProtoRoot = pinOldIntrinsicRoot(.object(rsCtrlProtoPtr))
        let rsReaderProtoPtr = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        let rsReaderProtoRoot = pinOldIntrinsicRoot(.object(rsReaderProtoPtr))

        let wsProtoPtr = try allocObjectCell(inlineCap: 12, proto: objectProto, oldGen: true)
        let wsProtoRoot = pinOldIntrinsicRoot(.object(wsProtoPtr))
        let wsCtrlProtoPtr = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        let wsCtrlProtoRoot = pinOldIntrinsicRoot(.object(wsCtrlProtoPtr))
        let wsWriterProtoPtr = try allocObjectCell(inlineCap: 12, proto: objectProto, oldGen: true)
        let wsWriterProtoRoot = pinOldIntrinsicRoot(.object(wsWriterProtoPtr))

        let tsProtoPtr = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        let tsProtoRoot = pinOldIntrinsicRoot(.object(tsProtoPtr))
        let tsCtrlProtoPtr = try allocObjectCell(inlineCap: 8, proto: objectProto, oldGen: true)
        let tsCtrlProtoRoot = pinOldIntrinsicRoot(.object(tsCtrlProtoPtr))

        // Forward-declared reusable callback roots for ReadableStream
        var rsPullDoneRoot = -1
        var rsPullErrRoot = -1
        var rsStartDoneRoot = -1
        var rsStartErrRoot = -1

        func rsDesiredSize(_ vm: JSVM, ctrlIdx: Int) -> Double? {
            let streamVal = wsGet(vm, ctrlIdx, kStream)
            let sIdx = vm.pushTempRoot(streamVal)
            defer { vm.popTempRoots(to: sIdx) }
            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_ERRORED { return nil }
            if st == STATE_CLOSED { return 0 }
            let hwm = wsGet(vm, ctrlIdx, kHWM).asNumber ?? 1.0
            let qtot = wsGet(vm, ctrlIdx, kQueueTotal).asNumber ?? 0.0
            return hwm - qtot
        }

        func rsCloseStream(_ vm: JSVM, streamIdx: Int) throws {
            let st = wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN
            if st != STATE_OPEN { return }
            try wsSet(vm, streamIdx, kState, .number(STATE_CLOSED))
            let readerVal = wsGet(vm, streamIdx, kReader)
            if readerVal.isObject {
                let rIdx = vm.pushTempRoot(readerVal)
                let reqsVal = wsGet(vm, rIdx, kReadReqs)
                let qIdx = vm.pushTempRoot(reqsVal)
                while vm.getArrayLikeLength(vm.tempRoot(at: qIdx)) > 0 {
                    let def = try wsShift(vm, qIdx)
                    let dIdx = vm.pushTempRoot(def)
                    let resObj = try wsMakeIterResult(vm, value: .undefined, done: true)
                    try wsResolveDeferred(vm, vm.tempRoot(at: dIdx), resObj)
                    vm.popTempRoots(to: dIdx)
                }
                let cdef = wsGet(vm, rIdx, kClosedDef)
                try wsResolveDeferred(vm, cdef, .undefined)
                vm.popTempRoots(to: rIdx)
            }
        }

        func rsErrorStream(_ vm: JSVM, streamIdx: Int, err: JSValue) throws {
            let eIdx = vm.pushTempRoot(err)
            defer { vm.popTempRoots(to: eIdx) }
            let st = wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN
            if st != STATE_OPEN { return }
            try wsSet(vm, streamIdx, kState, .number(STATE_ERRORED))
            try wsSet(vm, streamIdx, kStoredError, vm.tempRoot(at: eIdx))
            let ctrlVal = wsGet(vm, streamIdx, kController)
            if ctrlVal.isObject {
                let cIdx = vm.pushTempRoot(ctrlVal)
                let emptyQ = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                try wsSet(vm, cIdx, kQueue, emptyQ)
                try wsSet(vm, cIdx, kQueueTotal, .number(0))
                vm.popTempRoots(to: cIdx)
            }
            let readerVal = wsGet(vm, streamIdx, kReader)
            if readerVal.isObject {
                let rIdx = vm.pushTempRoot(readerVal)
                let reqsVal = wsGet(vm, rIdx, kReadReqs)
                let qIdx = vm.pushTempRoot(reqsVal)
                while vm.getArrayLikeLength(vm.tempRoot(at: qIdx)) > 0 {
                    let def = try wsShift(vm, qIdx)
                    try wsRejectDeferred(vm, def, vm.tempRoot(at: eIdx))
                }
                let cdef = wsGet(vm, rIdx, kClosedDef)
                try wsRejectDeferred(vm, cdef, vm.tempRoot(at: eIdx))
                vm.popTempRoots(to: rIdx)
            }
        }

        func rsShouldCallPull(_ vm: JSVM, ctrlIdx: Int) -> Bool {
            let streamVal = wsGet(vm, ctrlIdx, kStream)
            let sIdx = vm.pushTempRoot(streamVal)
            defer { vm.popTempRoots(to: sIdx) }
            if (wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN) != STATE_OPEN { return false }
            if vm.isTruthy(wsGet(vm, ctrlIdx, kCloseReq)) || !vm.isTruthy(wsGet(vm, ctrlIdx, kStarted)) { return false }
            let readerVal = wsGet(vm, sIdx, kReader)
            if readerVal.isObject {
                let rIdx = vm.pushTempRoot(readerVal)
                let reqs = wsGet(vm, rIdx, kReadReqs)
                let hasReqs = vm.getArrayLikeLength(reqs) > 0
                vm.popTempRoots(to: rIdx)
                if hasReqs { return true }
            }
            if let ds = rsDesiredSize(vm, ctrlIdx: ctrlIdx), ds > 0 { return true }
            return false
        }

        func rsCallPullIfNeeded(_ vm: JSVM, ctrlIdx: Int) throws {
            if !rsShouldCallPull(vm, ctrlIdx: ctrlIdx) { return }
            if vm.isTruthy(wsGet(vm, ctrlIdx, kPulling)) {
                try wsSet(vm, ctrlIdx, kPullAgain, .bool(true))
                return
            }
            let srcVal = wsGet(vm, ctrlIdx, kSource)
            let srcIdx = vm.pushTempRoot(srcVal)
            defer { vm.popTempRoots(to: srcIdx) }
            let pullFn = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: aPull)
            guard vm.isCallable(pullFn) else { return }
            let pullIdx = vm.pushTempRoot(pullFn)
            try wsSet(vm, ctrlIdx, kPulling, .bool(true))
            let pullResult: JSValue
            do {
                pullResult = try vm.call(vm.tempRoot(at: pullIdx), thisVal: vm.tempRoot(at: srcIdx), args: [vm.tempRoot(at: ctrlIdx)])
            } catch {
                try wsSet(vm, ctrlIdx, kPulling, .bool(false))
                try wsSet(vm, ctrlIdx, kPullAgain, .bool(false))
                let jsErr = try vm.errorToJSValue(error)
                let streamIdx = vm.pushTempRoot(wsGet(vm, ctrlIdx, kStream))
                try rsErrorStream(vm, streamIdx: streamIdx, err: jsErr)
                vm.popTempRoots(to: streamIdx)
                return
            }
            let pRes = try wsPromiseResolve(vm, pullResult)
            let pIdx = vm.pushTempRoot(pRes)
            let onOk = try wsBind(vm, vm.getOldIntrinsicRoot(rsPullDoneRoot), thisArg: vm.tempRoot(at: ctrlIdx))
            let okIdx = vm.pushTempRoot(onOk)
            let onErr = try wsBind(vm, vm.getOldIntrinsicRoot(rsPullErrRoot), thisArg: vm.tempRoot(at: ctrlIdx))
            _ = try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: onErr)
        }

        func rsEnqueue(_ vm: JSVM, ctrlIdx: Int, chunk: JSValue) throws {
            let cIdx = vm.pushTempRoot(chunk)
            let streamVal = wsGet(vm, ctrlIdx, kStream)
            let sIdx = vm.pushTempRoot(streamVal)
            defer { vm.popTempRoots(to: cIdx) }

            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if vm.isTruthy(wsGet(vm, ctrlIdx, kCloseReq)) || st != STATE_OPEN {
                throw VMError.jsException("TypeError: Cannot enqueue into a closed or errored ReadableStream")
            }
            let readerVal = wsGet(vm, sIdx, kReader)
            if readerVal.isObject {
                let rIdx = vm.pushTempRoot(readerVal)
                let reqsVal = wsGet(vm, rIdx, kReadReqs)
                let rqIdx = vm.pushTempRoot(reqsVal)
                if vm.getArrayLikeLength(vm.tempRoot(at: rqIdx)) > 0 {
                    let def = try wsShift(vm, rqIdx)
                    let dIdx = vm.pushTempRoot(def)
                    let resObj = try wsMakeIterResult(vm, value: vm.tempRoot(at: cIdx), done: false)
                    try wsResolveDeferred(vm, vm.tempRoot(at: dIdx), resObj)
                    vm.popTempRoots(to: rIdx)
                    try rsCallPullIfNeeded(vm, ctrlIdx: ctrlIdx)
                    return
                }
                vm.popTempRoots(to: rIdx)
            }
            let sizeFn = wsGet(vm, ctrlIdx, kSizeFn)
            let chunkSize: Double
            do {
                chunkSize = try wsComputeSize(vm, sizeFn: sizeFn, chunk: vm.tempRoot(at: cIdx))
            } catch {
                let jsErr = try vm.errorToJSValue(error)
                try rsErrorStream(vm, streamIdx: sIdx, err: jsErr)
                throw error
            }
            let entryPtr = try vm.allocObjectCell(inlineCap: 2, proto: .null)
            let eIdx = vm.pushTempRoot(.object(entryPtr))
            try wsSet(vm, eIdx, kItemVal, vm.tempRoot(at: cIdx))
            try wsSet(vm, eIdx, kItemSize, .number(chunkSize))
            let qVal = wsGet(vm, ctrlIdx, kQueue)
            let qIdx = vm.pushTempRoot(qVal)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: qIdx), element: vm.tempRoot(at: eIdx))
            let curTot = wsGet(vm, ctrlIdx, kQueueTotal).asNumber ?? 0.0
            try wsSet(vm, ctrlIdx, kQueueTotal, .number(curTot + chunkSize))
            try rsCallPullIfNeeded(vm, ctrlIdx: ctrlIdx)
        }

        func rsCloseController(_ vm: JSVM, ctrlIdx: Int) throws {
            let streamVal = wsGet(vm, ctrlIdx, kStream)
            let sIdx = vm.pushTempRoot(streamVal)
            defer { vm.popTempRoots(to: sIdx) }
            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if vm.isTruthy(wsGet(vm, ctrlIdx, kCloseReq)) || st != STATE_OPEN {
                throw VMError.jsException("TypeError: Cannot close a closed or errored ReadableStream")
            }
            try wsSet(vm, ctrlIdx, kCloseReq, .bool(true))
            let qVal = wsGet(vm, ctrlIdx, kQueue)
            if vm.getArrayLikeLength(qVal) == 0 {
                try rsCloseStream(vm, streamIdx: sIdx)
            }
        }

        func rsCancelStream(_ vm: JSVM, streamIdx: Int, reason: JSValue) throws -> JSValue {
            let rIdx = vm.pushTempRoot(reason)
            defer { vm.popTempRoots(to: rIdx) }
            try wsSet(vm, streamIdx, kDisturbed, .bool(true))
            let st = wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_CLOSED { return try wsPromiseResolve(vm, .undefined) }
            if st == STATE_ERRORED { return try wsPromiseReject(vm, wsGet(vm, streamIdx, kStoredError)) }
            let ctrlVal = wsGet(vm, streamIdx, kController)
            let cIdx = vm.pushTempRoot(ctrlVal)
            let emptyQ = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            try wsSet(vm, cIdx, kQueue, emptyQ)
            try wsSet(vm, cIdx, kQueueTotal, .number(0))
            try rsCloseStream(vm, streamIdx: streamIdx)
            let srcVal = wsGet(vm, cIdx, kSource)
            let srcIdx = vm.pushTempRoot(srcVal)
            let cancelFn = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: aCancel)
            if vm.isCallable(cancelFn) {
                let cfIdx = vm.pushTempRoot(cancelFn)
                do {
                    let res = try vm.call(vm.tempRoot(at: cfIdx), thisVal: vm.tempRoot(at: srcIdx), args: [vm.tempRoot(at: rIdx)])
                    let pRes = try wsPromiseResolve(vm, res)
                    return try wsThen(vm, pRes, onF: vm.getOldIntrinsicRoot(noopRoot))
                } catch {
                    return try wsPromiseRejectError(vm, error)
                }
            }
            return try wsPromiseResolve(vm, .undefined)
        }

        // Bindable ReadableStream lifecycle callbacks (registered once per VM)
        rsPullDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            try wsSet(vm, cIdx, kPulling, .bool(false))
            if vm.isTruthy(wsGet(vm, cIdx, kPullAgain)) {
                try wsSet(vm, cIdx, kPullAgain, .bool(false))
                try rsCallPullIfNeeded(vm, ctrlIdx: cIdx)
            }
            return .undefined
        }, name: "wsPullDone", length: 0))

        rsPullErrRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            try wsSet(vm, cIdx, kPulling, .bool(false))
            try wsSet(vm, cIdx, kPullAgain, .bool(false))
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            try rsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "wsPullErr", length: 1))

        rsStartDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            try wsSet(vm, cIdx, kStarted, .bool(true))
            try rsCallPullIfNeeded(vm, ctrlIdx: cIdx)
            return .undefined
        }, name: "wsStartDone", length: 0))

        rsStartErrRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            try rsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "wsStartErr", length: 1))

        // ReadableStreamDefaultController prototype
        try defineAccessor(on: rsCtrlProtoPtr, name: "desiredSize", getter: { vm, thisVal, _ in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            guard let ds = rsDesiredSize(vm, ctrlIdx: cIdx) else { return .null }
            return .number(ds)
        }, setter: nil)
        try defineBuiltin(getOldIntrinsicRoot(rsCtrlProtoRoot), name: "enqueue", value: try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            try rsEnqueue(vm, ctrlIdx: cIdx, chunk: args.first ?? .undefined)
            return .undefined
        }, name: "enqueue", length: 1), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(rsCtrlProtoRoot), name: "close", value: try registerNativeFunction({ vm, thisVal, _ in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            try rsCloseController(vm, ctrlIdx: cIdx)
            return .undefined
        }, name: "close", length: 0), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(rsCtrlProtoRoot), name: "error", value: try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            try rsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "error", length: 1), attrs: .builtinMethod)
        let rsCtrlCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Illegal constructor")
        }, name: "ReadableStreamDefaultController", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(rsCtrlProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(rsCtrlProtoRoot), name: "constructor", value: rsCtrlCtor, attrs: .builtinMethod)
        try defineWebTag("ReadableStreamDefaultController", on: getOldIntrinsicRoot(rsCtrlProtoRoot))
        try defineBuiltin(.object(globalObject), name: "ReadableStreamDefaultController", value: rsCtrlCtor, attrs: .builtinMethod)

        // ReadableStreamDefaultReader prototype
        try defineAccessor(on: rsReaderProtoPtr, name: "closed", getter: { vm, thisVal, _ in
            let rIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: rIdx) }
            let cdef = wsGet(vm, rIdx, kClosedDef)
            let cdIdx = vm.pushTempRoot(cdef)
            return wsGet(vm, cdIdx, kDefP)
        }, setter: nil)

        try defineBuiltin(getOldIntrinsicRoot(rsReaderProtoRoot), name: "read", value: try registerNativeFunction({ vm, thisVal, _ in
            let rIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: rIdx) }
            let streamVal = wsGet(vm, rIdx, kStream)
            guard streamVal.isObject else {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Reader is not attached to a stream"))
            }
            let sIdx = vm.pushTempRoot(streamVal)
            try wsSet(vm, sIdx, kDisturbed, .bool(true))
            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_CLOSED {
                return try wsPromiseResolve(vm, try wsMakeIterResult(vm, value: .undefined, done: true))
            }
            if st == STATE_ERRORED {
                return try wsPromiseReject(vm, wsGet(vm, sIdx, kStoredError))
            }
            let ctrlVal = wsGet(vm, sIdx, kController)
            let cIdx = vm.pushTempRoot(ctrlVal)
            let qVal = wsGet(vm, cIdx, kQueue)
            let qIdx = vm.pushTempRoot(qVal)
            if vm.getArrayLikeLength(vm.tempRoot(at: qIdx)) > 0 {
                let entry = try wsShift(vm, qIdx)
                let eIdx = vm.pushTempRoot(entry)
                let val = wsGet(vm, eIdx, kItemVal)
                let vIdx = vm.pushTempRoot(val)
                let sz = wsGet(vm, eIdx, kItemSize).asNumber ?? 0.0
                let curTot = max(0.0, (wsGet(vm, cIdx, kQueueTotal).asNumber ?? 0.0) - sz)
                try wsSet(vm, cIdx, kQueueTotal, .number(curTot))
                if vm.isTruthy(wsGet(vm, cIdx, kCloseReq)) && vm.getArrayLikeLength(vm.tempRoot(at: qIdx)) == 0 {
                    try rsCloseStream(vm, streamIdx: sIdx)
                } else {
                    try rsCallPullIfNeeded(vm, ctrlIdx: cIdx)
                }
                return try wsPromiseResolve(vm, try wsMakeIterResult(vm, value: vm.tempRoot(at: vIdx), done: false))
            }
            let def = try wsMakeDeferred(vm)
            let dIdx = vm.pushTempRoot(def)
            let reqs = wsGet(vm, rIdx, kReadReqs)
            let rqIdx = vm.pushTempRoot(reqs)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: rqIdx), element: vm.tempRoot(at: dIdx))
            try rsCallPullIfNeeded(vm, ctrlIdx: cIdx)
            return wsGet(vm, dIdx, kDefP)
        }, name: "read", length: 0), attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(rsReaderProtoRoot), name: "cancel", value: try registerNativeFunction({ vm, thisVal, args in
            let rIdx = vm.pushTempRoot(thisVal)
            let argIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: rIdx) }
            let streamVal = wsGet(vm, rIdx, kStream)
            guard streamVal.isObject else {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Reader is not attached to a stream"))
            }
            let sIdx = vm.pushTempRoot(streamVal)
            return try rsCancelStream(vm, streamIdx: sIdx, reason: vm.tempRoot(at: argIdx))
        }, name: "cancel", length: 1), attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(rsReaderProtoRoot), name: "releaseLock", value: try registerNativeFunction({ vm, thisVal, _ in
            let rIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: rIdx) }
            let streamVal = wsGet(vm, rIdx, kStream)
            guard streamVal.isObject else { return .undefined }
            let sIdx = vm.pushTempRoot(streamVal)
            let err = try vm.makeError(name: "TypeError", message: "Reader lock was released")
            let errIdx = vm.pushTempRoot(err)
            let reqs = wsGet(vm, rIdx, kReadReqs)
            let rqIdx = vm.pushTempRoot(reqs)
            while vm.getArrayLikeLength(vm.tempRoot(at: rqIdx)) > 0 {
                let def = try wsShift(vm, rqIdx)
                try wsRejectDeferred(vm, def, vm.tempRoot(at: errIdx))
            }
            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_OPEN {
                try wsRejectDeferred(vm, wsGet(vm, rIdx, kClosedDef), vm.tempRoot(at: errIdx))
            } else {
                let freshDef = try wsMakeDeferred(vm, swallowRejection: true)
                let fIdx = vm.pushTempRoot(freshDef)
                try wsRejectDeferred(vm, vm.tempRoot(at: fIdx), vm.tempRoot(at: errIdx))
                try wsSet(vm, rIdx, kClosedDef, vm.tempRoot(at: fIdx))
            }
            try wsSet(vm, sIdx, kReader, .null)
            try wsSet(vm, rIdx, kStream, .null)
            return .undefined
        }, name: "releaseLock", length: 0), attrs: .builtinMethod)

        func makeReader(_ vm: JSVM, streamIdx: Int) throws -> JSValue {
            guard wsGet(vm, streamIdx, kController).isObject else {
                throw VMError.jsException("TypeError: ReadableStreamDefaultReader requires a ReadableStream")
            }
            if wsGet(vm, streamIdx, kReader).isObject {
                throw VMError.jsException("TypeError: ReadableStream is already locked to a reader")
            }
            let rPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.getOldIntrinsicRoot(rsReaderProtoRoot).asPtr!)
            let rIdx = vm.pushTempRoot(.object(rPtr))
            defer { vm.popTempRoots(to: rIdx) }
            try wsSet(vm, rIdx, kStream, vm.tempRoot(at: streamIdx))
            let reqArr = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            try wsSet(vm, rIdx, kReadReqs, reqArr)
            let cdef = try wsMakeDeferred(vm, swallowRejection: true)
            let cdIdx = vm.pushTempRoot(cdef)
            try wsSet(vm, rIdx, kClosedDef, vm.tempRoot(at: cdIdx))
            try wsSet(vm, streamIdx, kReader, vm.tempRoot(at: rIdx))
            let st = wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_CLOSED {
                try wsResolveDeferred(vm, vm.tempRoot(at: cdIdx), .undefined)
            } else if st == STATE_ERRORED {
                try wsRejectDeferred(vm, vm.tempRoot(at: cdIdx), wsGet(vm, streamIdx, kStoredError))
            }
            return vm.tempRoot(at: rIdx)
        }

        let rsReaderCtor = try registerNativeFunction({ vm, _, args in
            let sIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: sIdx) }
            return try makeReader(vm, streamIdx: sIdx)
        }, name: "ReadableStreamDefaultReader", length: 1, isConstructor: true, prototype: getOldIntrinsicRoot(rsReaderProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(rsReaderProtoRoot), name: "constructor", value: rsReaderCtor, attrs: .builtinMethod)
        try defineWebTag("ReadableStreamDefaultReader", on: getOldIntrinsicRoot(rsReaderProtoRoot))
        try defineBuiltin(.object(globalObject), name: "ReadableStreamDefaultReader", value: rsReaderCtor, attrs: .builtinMethod)

        // Helper to construct a ReadableStream from a source object and optional strategy
        func makeReadableStream(_ vm: JSVM, source: JSValue, strategy: JSValue) throws -> JSValue {
            let srcArgIdx = vm.pushTempRoot(source)
            let stratIdx = vm.pushTempRoot(strategy)
            defer { vm.popTempRoots(to: srcArgIdx) }
            let rawSrc = vm.tempRoot(at: srcArgIdx)
            let srcVal: JSValue
            if rawSrc.isUndefined || rawSrc.isNull {
                srcVal = .object(try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto))
            } else if rawSrc.isObject || rawSrc.isClosure {
                srcVal = rawSrc
            } else {
                throw VMError.jsException("TypeError: underlyingSource must be an object")
            }
            let srcIdx = vm.pushTempRoot(srcVal)
            let hwm = try wsExtractHWM(vm, vm.tempRoot(at: stratIdx), defaultHWM: 1.0)
            let sizeFn = try wsExtractSizeFn(vm, vm.tempRoot(at: stratIdx))
            let sizeIdx = vm.pushTempRoot(sizeFn)

            let sPtr = try vm.allocObjectCell(inlineCap: 8, proto: vm.getOldIntrinsicRoot(rsProtoRoot).asPtr!)
            let sIdx = vm.pushTempRoot(.object(sPtr))
            let cPtr = try vm.allocObjectCell(inlineCap: 12, proto: vm.getOldIntrinsicRoot(rsCtrlProtoRoot).asPtr!)
            let cIdx = vm.pushTempRoot(.object(cPtr))

            try wsSet(vm, sIdx, kState, .number(STATE_OPEN))
            try wsSet(vm, sIdx, kStoredError, .undefined)
            try wsSet(vm, sIdx, kReader, .null)
            try wsSet(vm, sIdx, kDisturbed, .bool(false))
            try wsSet(vm, sIdx, kController, vm.tempRoot(at: cIdx))

            try wsSet(vm, cIdx, kStream, vm.tempRoot(at: sIdx))
            try wsSet(vm, cIdx, kSource, vm.tempRoot(at: srcIdx))
            try wsSet(vm, cIdx, kSizeFn, vm.tempRoot(at: sizeIdx))
            try wsSet(vm, cIdx, kHWM, .number(hwm))
            let qArr = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            try wsSet(vm, cIdx, kQueue, qArr)
            try wsSet(vm, cIdx, kQueueTotal, .number(0))
            try wsSet(vm, cIdx, kStarted, .bool(false))
            try wsSet(vm, cIdx, kCloseReq, .bool(false))
            try wsSet(vm, cIdx, kPulling, .bool(false))
            try wsSet(vm, cIdx, kPullAgain, .bool(false))

            let startFn = try vm.getPropertyThrowing(vm.tempRoot(at: srcIdx), atomId: aStart)
            var startResult: JSValue = .undefined
            if vm.isCallable(startFn) {
                let sfIdx = vm.pushTempRoot(startFn)
                startResult = try vm.call(vm.tempRoot(at: sfIdx), thisVal: vm.tempRoot(at: srcIdx), args: [vm.tempRoot(at: cIdx)])
            }
            let pRes = try wsPromiseResolve(vm, startResult)
            let pIdx = vm.pushTempRoot(pRes)
            let onOk = try wsBind(vm, vm.getOldIntrinsicRoot(rsStartDoneRoot), thisArg: vm.tempRoot(at: cIdx))
            let okIdx = vm.pushTempRoot(onOk)
            let onErr = try wsBind(vm, vm.getOldIntrinsicRoot(rsStartErrRoot), thisArg: vm.tempRoot(at: cIdx))
            _ = try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: onErr)
            return vm.tempRoot(at: sIdx)
        }

        // Reusable tee() callbacks
        // Tee state object: aux0=reader, aux1=reading(bool), aux2=readAgain(bool), aux3=canceled1(bool), aux4=canceled2(bool),
        // aux5=reason1, aux6=reason2, aux7=ctrl1, aux8=ctrl2, aux9=cancelDef
        var teePullFnRoot = -1
        let teeReadDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let resIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            try wsSet(vm, stIdx, kAux1, .bool(false))
            let done = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: resIdx), atomId: aDone))
            let c1 = vm.isTruthy(wsGet(vm, stIdx, kAux3))
            let c2 = vm.isTruthy(wsGet(vm, stIdx, kAux4))
            if done {
                if !c1 {
                    let ctrl1 = wsGet(vm, stIdx, kAux7)
                    if ctrl1.isObject {
                        let i1 = vm.pushTempRoot(ctrl1)
                        try? rsCloseController(vm, ctrlIdx: i1)
                        vm.popTempRoots(to: i1)
                    }
                }
                if !c2 {
                    let ctrl2 = wsGet(vm, stIdx, kAux8)
                    if ctrl2.isObject {
                        let i2 = vm.pushTempRoot(ctrl2)
                        try? rsCloseController(vm, ctrlIdx: i2)
                        vm.popTempRoots(to: i2)
                    }
                }
                if !c1 || !c2 {
                    try wsResolveDeferred(vm, wsGet(vm, stIdx, kAux9), .undefined)
                }
                return .undefined
            }
            let val = try vm.getPropertyThrowing(vm.tempRoot(at: resIdx), atomId: aValue)
            let vIdx = vm.pushTempRoot(val)
            if !c1 {
                let ctrl1 = wsGet(vm, stIdx, kAux7)
                let i1 = vm.pushTempRoot(ctrl1)
                try rsEnqueue(vm, ctrlIdx: i1, chunk: vm.tempRoot(at: vIdx))
                vm.popTempRoots(to: i1)
            }
            if !c2 {
                let ctrl2 = wsGet(vm, stIdx, kAux8)
                let i2 = vm.pushTempRoot(ctrl2)
                try rsEnqueue(vm, ctrlIdx: i2, chunk: vm.tempRoot(at: vIdx))
                vm.popTempRoots(to: i2)
            }
            if vm.isTruthy(wsGet(vm, stIdx, kAux2)) {
                try wsSet(vm, stIdx, kAux2, .bool(false))
                return try vm.call(vm.getOldIntrinsicRoot(teePullFnRoot), thisVal: vm.tempRoot(at: stIdx), args: [])
            }
            return .undefined
        }, name: "wsTeeReadDone", length: 1))

        let teeReadErrRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            try wsSet(vm, stIdx, kAux1, .bool(false))
            if !vm.isTruthy(wsGet(vm, stIdx, kAux3)) {
                let c1 = wsGet(vm, stIdx, kAux7)
                if c1.isObject {
                    let i1 = vm.pushTempRoot(c1)
                    let s1 = vm.pushTempRoot(wsGet(vm, i1, kStream))
                    try rsErrorStream(vm, streamIdx: s1, err: vm.tempRoot(at: eIdx))
                    vm.popTempRoots(to: i1)
                }
            }
            if !vm.isTruthy(wsGet(vm, stIdx, kAux4)) {
                let c2 = wsGet(vm, stIdx, kAux8)
                if c2.isObject {
                    let i2 = vm.pushTempRoot(c2)
                    let s2 = vm.pushTempRoot(wsGet(vm, i2, kStream))
                    try rsErrorStream(vm, streamIdx: s2, err: vm.tempRoot(at: eIdx))
                    vm.popTempRoots(to: i2)
                }
            }
            try wsResolveDeferred(vm, wsGet(vm, stIdx, kAux9), .undefined)
            return .undefined
        }, name: "wsTeeReadErr", length: 1))

        teePullFnRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            if vm.isTruthy(wsGet(vm, stIdx, kAux1)) {
                try wsSet(vm, stIdx, kAux2, .bool(true))
                return try wsPromiseResolve(vm, .undefined)
            }
            try wsSet(vm, stIdx, kAux1, .bool(true))
            let reader = wsGet(vm, stIdx, kAux0)
            let rIdx = vm.pushTempRoot(reader)
            let readFn = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aRead)
            let p = try vm.call(readFn, thisVal: vm.tempRoot(at: rIdx), args: [])
            let pIdx = vm.pushTempRoot(p)
            let ok = try wsBind(vm, vm.getOldIntrinsicRoot(teeReadDoneRoot), thisArg: vm.tempRoot(at: stIdx))
            let okIdx = vm.pushTempRoot(ok)
            let err = try wsBind(vm, vm.getOldIntrinsicRoot(teeReadErrRoot), thisArg: vm.tempRoot(at: stIdx))
            return try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: err)
        }, name: "wsTeePull", length: 0))

        let teeStart1Root = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            try wsSet(vm, stIdx, kAux7, args.first ?? .undefined)
            return .undefined
        }, name: "wsTeeStart1", length: 1))
        let teeStart2Root = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            try wsSet(vm, stIdx, kAux8, args.first ?? .undefined)
            return .undefined
        }, name: "wsTeeStart2", length: 1))
        let teeCancelBranchRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            // args[0] = branchNumber (1 or 2), args[1] = reason
            let stIdx = vm.pushTempRoot(thisVal)
            let branchNum = Int(args.first?.asNumber ?? 1)
            let reasonIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            if branchNum == 1 {
                try wsSet(vm, stIdx, kAux3, .bool(true))
                try wsSet(vm, stIdx, kAux5, vm.tempRoot(at: reasonIdx))
            } else {
                try wsSet(vm, stIdx, kAux4, .bool(true))
                try wsSet(vm, stIdx, kAux6, vm.tempRoot(at: reasonIdx))
            }
            if vm.isTruthy(wsGet(vm, stIdx, kAux3)) && vm.isTruthy(wsGet(vm, stIdx, kAux4)) {
                let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let pIdx = vm.pushTempRoot(pair)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: wsGet(vm, stIdx, kAux5))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: wsGet(vm, stIdx, kAux6))
                let reader = wsGet(vm, stIdx, kAux0)
                let rIdx = vm.pushTempRoot(reader)
                let cancelFn = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aCancel)
                let cp = try vm.call(cancelFn, thisVal: vm.tempRoot(at: rIdx), args: [vm.tempRoot(at: pIdx)])
                try wsResolveDeferred(vm, wsGet(vm, stIdx, kAux9), cp)
            }
            let cdef = wsGet(vm, stIdx, kAux9)
            let cdIdx = vm.pushTempRoot(cdef)
            return wsGet(vm, cdIdx, kDefP)
        }, name: "wsTeeCancel", length: 2))

        // Reusable pipeTo() state machine callbacks
        // Pipe state object: aux0=reader, aux1=writer, aux2=destStream, aux3=preventClose, aux4=preventAbort, aux5=preventCancel, aux6=deferred,
        // aux7=true at the end, aux8=signal, aux9=its abort step
        var pipeLoopRoot = -1
        /// The signal of a pipe does not keep it any more.
        func releasePipeSignal(_ vm: JSVM, _ stIdx: Int) throws {
            let signal = vm.pushTempRoot(wsGet(vm, stIdx, kAux8))
            defer { vm.popTempRoots(to: signal) }
            guard vm.tempRoot(at: signal).isObject else { return }
            try vm.removeAbortStep(wsGet(vm, stIdx, kAux9), fromSignalAt: signal)
            try wsSet(vm, stIdx, kAux8, .undefined)
        }
        let pipeCleanup: (JSVM, Int) -> Void = { vm, stIdx in
            let r = wsGet(vm, stIdx, kAux0)
            if r.isObject {
                let rIdx = vm.pushTempRoot(r)
                if let rel = try? vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aReleaseLock), vm.isCallable(rel) {
                    _ = try? vm.call(rel, thisVal: vm.tempRoot(at: rIdx), args: [])
                }
                vm.popTempRoots(to: rIdx)
            }
            let w = wsGet(vm, stIdx, kAux1)
            if w.isObject {
                let wIdx = vm.pushTempRoot(w)
                if let rel = try? vm.getPropertyThrowing(vm.tempRoot(at: wIdx), atomId: aReleaseLock), vm.isCallable(rel) {
                    _ = try? vm.call(rel, thisVal: vm.tempRoot(at: wIdx), args: [])
                }
                vm.popTempRoots(to: wIdx)
            }
        }
        let pipeFailRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let errIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            // The end of the pipe also rejects the read that waits, so this function can run two times.
            if vm.isTruthy(wsGet(vm, stIdx, kAux7)) { return .undefined }
            try wsSet(vm, stIdx, kAux7, .bool(true))
            try releasePipeSignal(vm, stIdx)
            let preventAbort = vm.isTruthy(wsGet(vm, stIdx, kAux4))
            let preventCancel = vm.isTruthy(wsGet(vm, stIdx, kAux5))
            if !preventAbort {
                let dst = wsGet(vm, stIdx, kAux2)
                let dIdx = vm.pushTempRoot(dst)
                if (wsGet(vm, dIdx, kState).asNumber ?? STATE_OPEN) == STATE_OPEN {
                    let w = wsGet(vm, stIdx, kAux1)
                    let wIdx = vm.pushTempRoot(w)
                    if let ab = try? vm.getPropertyThrowing(vm.tempRoot(at: wIdx), atomId: aAbort), vm.isCallable(ab) {
                        if let ap = try? vm.call(ab, thisVal: vm.tempRoot(at: wIdx), args: [vm.tempRoot(at: errIdx)]) {
                            _ = try? wsThen(vm, ap, onF: .undefined, onR: vm.getOldIntrinsicRoot(noopRoot))
                        }
                    }
                    vm.popTempRoots(to: wIdx)
                }
                vm.popTempRoots(to: dIdx)
            }
            if !preventCancel {
                let r = wsGet(vm, stIdx, kAux0)
                let rIdx = vm.pushTempRoot(r)
                let s = wsGet(vm, rIdx, kStream)
                if s.isObject {
                    let sIdx = vm.pushTempRoot(s)
                    if (wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN) == STATE_OPEN {
                        if let cf = try? vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aCancel), vm.isCallable(cf) {
                            if let cp = try? vm.call(cf, thisVal: vm.tempRoot(at: rIdx), args: [vm.tempRoot(at: errIdx)]) {
                                _ = try? wsThen(vm, cp, onF: .undefined, onR: vm.getOldIntrinsicRoot(noopRoot))
                            }
                        }
                    }
                    vm.popTempRoots(to: sIdx)
                }
                vm.popTempRoots(to: rIdx)
            }
            pipeCleanup(vm, stIdx)
            try wsRejectDeferred(vm, wsGet(vm, stIdx, kAux6), vm.tempRoot(at: errIdx))
            return .undefined
        }, name: "wsPipeFail", length: 1))

        let pipeCloseDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            pipeCleanup(vm, stIdx)
            try wsResolveDeferred(vm, wsGet(vm, stIdx, kAux6), .undefined)
            return .undefined
        }, name: "wsPipeCloseDone", length: 0))

        let pipeReadDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let stepIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            if vm.isTruthy(wsGet(vm, stIdx, kAux7)) { return .undefined }
            let done = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: stepIdx), atomId: aDone))
            if done {
                try releasePipeSignal(vm, stIdx)
                if !vm.isTruthy(wsGet(vm, stIdx, kAux3)) {
                    let w = wsGet(vm, stIdx, kAux1)
                    let wIdx = vm.pushTempRoot(w)
                    let closeFn = try vm.getPropertyThrowing(vm.tempRoot(at: wIdx), atomId: aClose)
                    let cp = try vm.call(closeFn, thisVal: vm.tempRoot(at: wIdx), args: [])
                    let cpIdx = vm.pushTempRoot(cp)
                    let ok = try wsBind(vm, vm.getOldIntrinsicRoot(pipeCloseDoneRoot), thisArg: vm.tempRoot(at: stIdx))
                    let okIdx = vm.pushTempRoot(ok)
                    let fail = try wsBind(vm, vm.getOldIntrinsicRoot(pipeFailRoot), thisArg: vm.tempRoot(at: stIdx))
                    _ = try wsThen(vm, vm.tempRoot(at: cpIdx), onF: vm.tempRoot(at: okIdx), onR: fail)
                } else {
                    pipeCleanup(vm, stIdx)
                    try wsResolveDeferred(vm, wsGet(vm, stIdx, kAux6), .undefined)
                }
                return .undefined
            }
            let val = try vm.getPropertyThrowing(vm.tempRoot(at: stepIdx), atomId: aValue)
            let vIdx = vm.pushTempRoot(val)
            let w = wsGet(vm, stIdx, kAux1)
            let wIdx = vm.pushTempRoot(w)
            let writeFn = try vm.getPropertyThrowing(vm.tempRoot(at: wIdx), atomId: aWrite)
            let wp = try vm.call(writeFn, thisVal: vm.tempRoot(at: wIdx), args: [vm.tempRoot(at: vIdx)])
            let wpIdx = vm.pushTempRoot(wp)
            let nextLoop = try wsBind(vm, vm.getOldIntrinsicRoot(pipeLoopRoot), thisArg: vm.tempRoot(at: stIdx))
            let nlIdx = vm.pushTempRoot(nextLoop)
            let fail = try wsBind(vm, vm.getOldIntrinsicRoot(pipeFailRoot), thisArg: vm.tempRoot(at: stIdx))
            _ = try wsThen(vm, vm.tempRoot(at: wpIdx), onF: vm.tempRoot(at: nlIdx), onR: fail)
            return .undefined
        }, name: "wsPipeReadDone", length: 1))

        let pipeReadyRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            if vm.isTruthy(wsGet(vm, stIdx, kAux7)) { return .undefined }
            let r = wsGet(vm, stIdx, kAux0)
            let rIdx = vm.pushTempRoot(r)
            let readFn = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aRead)
            let rp = try vm.call(readFn, thisVal: vm.tempRoot(at: rIdx), args: [])
            let rpIdx = vm.pushTempRoot(rp)
            let onRead = try wsBind(vm, vm.getOldIntrinsicRoot(pipeReadDoneRoot), thisArg: vm.tempRoot(at: stIdx))
            let orIdx = vm.pushTempRoot(onRead)
            let fail = try wsBind(vm, vm.getOldIntrinsicRoot(pipeFailRoot), thisArg: vm.tempRoot(at: stIdx))
            _ = try wsThen(vm, vm.tempRoot(at: rpIdx), onF: vm.tempRoot(at: orIdx), onR: fail)
            return .undefined
        }, name: "wsPipeReady", length: 0))

        pipeLoopRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            if vm.isTruthy(wsGet(vm, stIdx, kAux7)) { return .undefined }
            let w = wsGet(vm, stIdx, kAux1)
            let wIdx = vm.pushTempRoot(w)
            let readyP = try vm.getPropertyThrowing(vm.tempRoot(at: wIdx), atomId: aReady)
            let rpIdx = vm.pushTempRoot(readyP)
            let onReady = try wsBind(vm, vm.getOldIntrinsicRoot(pipeReadyRoot), thisArg: vm.tempRoot(at: stIdx))
            let orIdx = vm.pushTempRoot(onReady)
            let fail = try wsBind(vm, vm.getOldIntrinsicRoot(pipeFailRoot), thisArg: vm.tempRoot(at: stIdx))
            _ = try wsThen(vm, vm.tempRoot(at: rpIdx), onF: vm.tempRoot(at: orIdx), onR: fail)
            return .undefined
        }, name: "wsPipeLoop", length: 0))

        // Reusable async-iterator callbacks for ReadableStream.prototype.values / [Symbol.asyncIterator]
        let iterNextDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let itIdx = vm.pushTempRoot(thisVal)
            let resIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: itIdx) }
            if vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: resIdx), atomId: aDone)) {
                let r = wsGet(vm, itIdx, kAux0)
                let rIdx = vm.pushTempRoot(r)
                let rel = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aReleaseLock)
                _ = try vm.call(rel, thisVal: vm.tempRoot(at: rIdx), args: [])
            }
            return vm.tempRoot(at: resIdx)
        }, name: "wsIterNextDone", length: 1))

        let iterNextErrRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let itIdx = vm.pushTempRoot(thisVal)
            let errIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: itIdx) }
            let r = wsGet(vm, itIdx, kAux0)
            let rIdx = vm.pushTempRoot(r)
            let rel = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aReleaseLock)
            _ = try vm.call(rel, thisVal: vm.tempRoot(at: rIdx), args: [])
            return try wsPromiseReject(vm, vm.tempRoot(at: errIdx))
        }, name: "wsIterNextErr", length: 1))

        let iterReturnDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            // bound arg0 = returnVal
            let itIdx = vm.pushTempRoot(thisVal)
            let valIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: itIdx) }
            let r = wsGet(vm, itIdx, kAux0)
            let rIdx = vm.pushTempRoot(r)
            let rel = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aReleaseLock)
            _ = try vm.call(rel, thisVal: vm.tempRoot(at: rIdx), args: [])
            return try wsMakeIterResult(vm, value: vm.tempRoot(at: valIdx), done: true)
        }, name: "wsIterReturnDone", length: 1))

        let iterNextFnRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let itIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: itIdx) }
            let r = wsGet(vm, itIdx, kAux0)
            let rIdx = vm.pushTempRoot(r)
            let readFn = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aRead)
            let p = try vm.call(readFn, thisVal: vm.tempRoot(at: rIdx), args: [])
            let pIdx = vm.pushTempRoot(p)
            let ok = try wsBind(vm, vm.getOldIntrinsicRoot(iterNextDoneRoot), thisArg: vm.tempRoot(at: itIdx))
            let okIdx = vm.pushTempRoot(ok)
            let err = try wsBind(vm, vm.getOldIntrinsicRoot(iterNextErrRoot), thisArg: vm.tempRoot(at: itIdx))
            return try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: err)
        }, name: "next", length: 0))

        let iterReturnFnRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let itIdx = vm.pushTempRoot(thisVal)
            let valIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: itIdx) }
            let preventCancel = vm.isTruthy(wsGet(vm, itIdx, kAux1))
            let r = wsGet(vm, itIdx, kAux0)
            let rIdx = vm.pushTempRoot(r)
            if !preventCancel {
                let cancelFn = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aCancel)
                let cp = try vm.call(cancelFn, thisVal: vm.tempRoot(at: rIdx), args: [vm.tempRoot(at: valIdx)])
                let cpIdx = vm.pushTempRoot(cp)
                let doneCb = try wsBind(vm, vm.getOldIntrinsicRoot(iterReturnDoneRoot), thisArg: vm.tempRoot(at: itIdx), args: [vm.tempRoot(at: valIdx)])
                return try wsThen(vm, vm.tempRoot(at: cpIdx), onF: doneCb)
            }
            let rel = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aReleaseLock)
            _ = try vm.call(rel, thisVal: vm.tempRoot(at: rIdx), args: [])
            return try wsPromiseResolve(vm, try wsMakeIterResult(vm, value: vm.tempRoot(at: valIdx), done: true))
        }, name: "return", length: 1))

        let iterSelfFnRoot = pinOldIntrinsicRoot(try registerNativeFunction({ _, thisVal, _ in thisVal }, name: "[Symbol.asyncIterator]", length: 0))

        // Reusable ReadableStream.from() callbacks
        let fromPullStepRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let ctrlIdx = vm.pushTempRoot(thisVal)
            let stepIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: ctrlIdx) }
            if vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: stepIdx), atomId: aDone)) {
                try rsCloseController(vm, ctrlIdx: ctrlIdx)
            } else {
                let val = try vm.getPropertyThrowing(vm.tempRoot(at: stepIdx), atomId: aValue)
                try rsEnqueue(vm, ctrlIdx: ctrlIdx, chunk: val)
            }
            return .undefined
        }, name: "wsFromPullStep", length: 1))

        let fromPullFnRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            // thisVal = iterator, args[0] = controller
            let itIdx = vm.pushTempRoot(thisVal)
            let ctrlIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: itIdx) }
            let nextFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: aNext)
            let res = try vm.call(nextFn, thisVal: vm.tempRoot(at: itIdx), args: [])
            let pRes = try wsPromiseResolve(vm, res)
            let pIdx = vm.pushTempRoot(pRes)
            let cb = try wsBind(vm, vm.getOldIntrinsicRoot(fromPullStepRoot), thisArg: vm.tempRoot(at: ctrlIdx))
            return try wsThen(vm, vm.tempRoot(at: pIdx), onF: cb)
        }, name: "pull", length: 1))

        let fromCancelFnRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let itIdx = vm.pushTempRoot(thisVal)
            let rIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: itIdx) }
            let retFn = try vm.getPropertyThrowing(vm.tempRoot(at: itIdx), atomId: aReturn)
            if vm.isCallable(retFn) {
                let rfIdx = vm.pushTempRoot(retFn)
                return try vm.call(vm.tempRoot(at: rfIdx), thisVal: vm.tempRoot(at: itIdx), args: [vm.tempRoot(at: rIdx)])
            }
            return .undefined
        }, name: "cancel", length: 1))

        // ReadableStream.prototype methods
        try defineAccessor(on: rsProtoPtr, name: "locked", getter: { vm, thisVal, _ in
            let sIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: sIdx) }
            return .bool(wsGet(vm, sIdx, kReader).isObject)
        }, setter: nil)

        try defineBuiltin(getOldIntrinsicRoot(rsProtoRoot), name: "getReader", value: try registerNativeFunction({ vm, thisVal, _ in
            let sIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: sIdx) }
            return try makeReader(vm, streamIdx: sIdx)
        }, name: "getReader", length: 0), attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(rsProtoRoot), name: "cancel", value: try registerNativeFunction({ vm, thisVal, args in
            let sIdx = vm.pushTempRoot(thisVal)
            let rIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: sIdx) }
            if wsGet(vm, sIdx, kReader).isObject {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Cannot cancel a locked ReadableStream"))
            }
            return try rsCancelStream(vm, streamIdx: sIdx, reason: vm.tempRoot(at: rIdx))
        }, name: "cancel", length: 1), attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(rsProtoRoot), name: "tee", value: try registerNativeFunction({ vm, thisVal, _ in
            let sIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: sIdx) }
            if wsGet(vm, sIdx, kReader).isObject {
                throw VMError.jsException("TypeError: Cannot tee a locked ReadableStream")
            }
            let reader = try makeReader(vm, streamIdx: sIdx)
            let rIdx = vm.pushTempRoot(reader)
            let stPtr = try vm.allocObjectCell(inlineCap: 12, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            try wsSet(vm, stIdx, kAux0, vm.tempRoot(at: rIdx))
            try wsSet(vm, stIdx, kAux1, .bool(false))
            try wsSet(vm, stIdx, kAux2, .bool(false))
            try wsSet(vm, stIdx, kAux3, .bool(false))
            try wsSet(vm, stIdx, kAux4, .bool(false))
            try wsSet(vm, stIdx, kAux5, .undefined)
            try wsSet(vm, stIdx, kAux6, .undefined)
            try wsSet(vm, stIdx, kAux7, .null)
            try wsSet(vm, stIdx, kAux8, .null)
            try wsSet(vm, stIdx, kAux9, try wsMakeDeferred(vm, swallowRejection: true))

            let pullBound = try wsBind(vm, vm.getOldIntrinsicRoot(teePullFnRoot), thisArg: vm.tempRoot(at: stIdx))
            let pbIdx = vm.pushTempRoot(pullBound)

            let src1Ptr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let src1Idx = vm.pushTempRoot(.object(src1Ptr))
            try wsSet(vm, src1Idx, aStart, try wsBind(vm, vm.getOldIntrinsicRoot(teeStart1Root), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, src1Idx, aPull, vm.tempRoot(at: pbIdx))
            try wsSet(vm, src1Idx, aCancel, try wsBind(vm, vm.getOldIntrinsicRoot(teeCancelBranchRoot), thisArg: vm.tempRoot(at: stIdx), args: [.number(1)]))
            let b1 = try makeReadableStream(vm, source: vm.tempRoot(at: src1Idx), strategy: .undefined)
            let b1Idx = vm.pushTempRoot(b1)

            let src2Ptr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let src2Idx = vm.pushTempRoot(.object(src2Ptr))
            try wsSet(vm, src2Idx, aStart, try wsBind(vm, vm.getOldIntrinsicRoot(teeStart2Root), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, src2Idx, aPull, vm.tempRoot(at: pbIdx))
            try wsSet(vm, src2Idx, aCancel, try wsBind(vm, vm.getOldIntrinsicRoot(teeCancelBranchRoot), thisArg: vm.tempRoot(at: stIdx), args: [.number(2)]))
            let b2 = try makeReadableStream(vm, source: vm.tempRoot(at: src2Idx), strategy: .undefined)
            let b2Idx = vm.pushTempRoot(b2)

            let closedP = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aClosed)
            let cpIdx = vm.pushTempRoot(closedP)
            let onClosedErr = try wsBind(vm, vm.getOldIntrinsicRoot(teeReadErrRoot), thisArg: vm.tempRoot(at: stIdx))
            _ = try wsThen(vm, vm.tempRoot(at: cpIdx), onF: .undefined, onR: onClosedErr)

            let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let pIdx = vm.pushTempRoot(pair)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: b1Idx))
            try vm.arrayPush(arrayVal: vm.tempRoot(at: pIdx), element: vm.tempRoot(at: b2Idx))
            return vm.tempRoot(at: pIdx)
        }, name: "tee", length: 0), attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(rsProtoRoot), name: "pipeTo", value: try registerNativeFunction({ vm, thisVal, args in
            let sIdx = vm.pushTempRoot(thisVal)
            let dstIdx = vm.pushTempRoot(args.first ?? .undefined)
            let optIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: sIdx) }

            guard vm.tempRoot(at: dstIdx).isObject && wsGet(vm, dstIdx, kSink).isObject || wsGet(vm, dstIdx, kController).isObject else {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "pipeTo destination must be a WritableStream"))
            }
            if wsGet(vm, sIdx, kReader).isObject {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Cannot pipe a locked ReadableStream"))
            }
            if wsGet(vm, dstIdx, kWriter).isObject {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Cannot pipe to a locked WritableStream"))
            }
            var preventClose = false
            var preventAbort = false
            var preventCancel = false
            var signalVal: JSValue = .undefined
            let opts = vm.tempRoot(at: optIdx)
            if opts.isObject || opts.isClosure {
                preventClose = vm.isTruthy(try vm.getPropertyThrowing(opts, atomId: aPreventClose))
                preventAbort = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: aPreventAbort))
                preventCancel = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: aPreventCancel))
                signalVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: aSignal)
            }
            let sigIdx = vm.pushTempRoot(signalVal)
            guard signalVal.isUndefined || vm.isWebObject(signalVal, .abortSignal) else {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "The signal of pipeTo must be an AbortSignal"))
            }

            let reader = try makeReader(vm, streamIdx: sIdx)
            let rIdx = vm.pushTempRoot(reader)
            let getW = try vm.getPropertyThrowing(vm.tempRoot(at: dstIdx), atomId: aGetWriter)
            let writer = try vm.call(getW, thisVal: vm.tempRoot(at: dstIdx), args: [])
            let wIdx = vm.pushTempRoot(writer)

            let stPtr = try vm.allocObjectCell(inlineCap: 10, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            try wsSet(vm, stIdx, kAux0, vm.tempRoot(at: rIdx))
            try wsSet(vm, stIdx, kAux1, vm.tempRoot(at: wIdx))
            try wsSet(vm, stIdx, kAux2, vm.tempRoot(at: dstIdx))
            try wsSet(vm, stIdx, kAux3, .bool(preventClose))
            try wsSet(vm, stIdx, kAux4, .bool(preventAbort))
            try wsSet(vm, stIdx, kAux5, .bool(preventCancel))
            let def = try wsMakeDeferred(vm)
            let defIdx = vm.pushTempRoot(def)
            try wsSet(vm, stIdx, kAux6, vm.tempRoot(at: defIdx))

            if vm.tempRoot(at: sigIdx).isObject {
                if let reason = try vm.abortReason(ofSignalAt: sigIdx) {
                    _ = try vm.call(vm.getOldIntrinsicRoot(pipeFailRoot), thisVal: vm.tempRoot(at: stIdx), args: [reason])
                    return wsGet(vm, defIdx, kDefP)
                }
                try wsSet(vm, stIdx, kAux8, vm.tempRoot(at: sigIdx))
                try wsSet(vm, stIdx, kAux9, try wsBind(vm, vm.getOldIntrinsicRoot(pipeFailRoot), thisArg: vm.tempRoot(at: stIdx)))
                try vm.addAbortStep(wsGet(vm, stIdx, kAux9), toSignalAt: sigIdx)
            }

            _ = try vm.call(vm.getOldIntrinsicRoot(pipeLoopRoot), thisVal: vm.tempRoot(at: stIdx), args: [])
            return wsGet(vm, defIdx, kDefP)
        }, name: "pipeTo", length: 1), attrs: .builtinMethod)

        try defineBuiltin(getOldIntrinsicRoot(rsProtoRoot), name: "pipeThrough", value: try registerNativeFunction({ vm, thisVal, args in
            let sIdx = vm.pushTempRoot(thisVal)
            let trIdx = vm.pushTempRoot(args.first ?? .undefined)
            let optIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: sIdx) }
            let tr = vm.tempRoot(at: trIdx)
            guard tr.isObject else {
                throw VMError.jsException("TypeError: pipeThrough requires an object with readable and writable streams")
            }
            let readable = try vm.getPropertyThrowing(tr, atomId: aReadable)
            let rIdx = vm.pushTempRoot(readable)
            let writable = try vm.getPropertyThrowing(vm.tempRoot(at: trIdx), atomId: aWritable)
            let wIdx = vm.pushTempRoot(writable)
            let pipeToFn = try vm.getPropertyThrowing(vm.tempRoot(at: sIdx), atomId: aPipeTo)
            let p = try vm.call(pipeToFn, thisVal: vm.tempRoot(at: sIdx), args: [vm.tempRoot(at: wIdx), vm.tempRoot(at: optIdx)])
            _ = try? wsThen(vm, p, onF: .undefined, onR: vm.getOldIntrinsicRoot(noopRoot))
            return vm.tempRoot(at: rIdx)
        }, name: "pipeThrough", length: 1), attrs: .builtinMethod)

        let rsValuesFn = try registerNativeFunction({ vm, thisVal, args in
            let sIdx = vm.pushTempRoot(thisVal)
            let optIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: sIdx) }
            var preventCancel = false
            let opts = vm.tempRoot(at: optIdx)
            if opts.isObject || opts.isClosure {
                preventCancel = vm.isTruthy(try vm.getPropertyThrowing(opts, atomId: aPreventCancel))
            }
            let reader = try makeReader(vm, streamIdx: sIdx)
            let rIdx = vm.pushTempRoot(reader)
            let itPtr = try vm.allocObjectCell(inlineCap: 6, proto: vm.objectProto)
            let itIdx = vm.pushTempRoot(.object(itPtr))
            try wsSet(vm, itIdx, kAux0, vm.tempRoot(at: rIdx))
            try wsSet(vm, itIdx, kAux1, .bool(preventCancel))
            try wsSet(vm, itIdx, aNext, vm.getOldIntrinsicRoot(iterNextFnRoot))
            try wsSet(vm, itIdx, aReturn, vm.getOldIntrinsicRoot(iterReturnFnRoot))
            try wsSet(vm, itIdx, aSymAsyncIter, vm.getOldIntrinsicRoot(iterSelfFnRoot))
            return vm.tempRoot(at: itIdx)
        }, name: "values", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(rsProtoRoot), name: "values", value: rsValuesFn, attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(rsProtoRoot), name: symAsyncIteratorKey, value: rsValuesFn, attrs: .builtinMethod)

        let rsCtor = try registerNativeFunction({ vm, _, args in
            let src = args.first ?? .undefined
            let strat = args.count > 1 ? args[1] : .undefined
            return try makeReadableStream(vm, source: src, strategy: strat)
        }, name: "ReadableStream", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(rsProtoRoot).asPtr!)
        let rsCtorPin = pinRoot(rsCtor)
        defer { unpinRoot(rsCtorPin) }

        let rsFromFn = try registerNativeFunction({ vm, _, args in
            guard let iterable = args.first, !iterable.isNull && !iterable.isUndefined else {
                throw VMError.jsException("TypeError: ReadableStream.from requires an iterable or async iterable")
            }
            let itArgIdx = vm.pushTempRoot(iterable)
            defer { vm.popTempRoots(to: itArgIdx) }
            let asyncIterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: itArgIdx), atomId: aSymAsyncIter)
            let iterObj: JSValue
            if vm.isCallable(asyncIterMethod) {
                let mIdx = vm.pushTempRoot(asyncIterMethod)
                iterObj = try vm.call(vm.tempRoot(at: mIdx), thisVal: vm.tempRoot(at: itArgIdx), args: [])
            } else {
                let syncIterMethod = try vm.getPropertyThrowing(vm.tempRoot(at: itArgIdx), atomId: aSymIter)
                guard vm.isCallable(syncIterMethod) else {
                    throw VMError.jsException("TypeError: ReadableStream.from argument is not iterable")
                }
                let mIdx = vm.pushTempRoot(syncIterMethod)
                iterObj = try vm.call(vm.tempRoot(at: mIdx), thisVal: vm.tempRoot(at: itArgIdx), args: [])
            }
            let ioIdx = vm.pushTempRoot(iterObj)
            let srcPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let srcIdx = vm.pushTempRoot(.object(srcPtr))
            try wsSet(vm, srcIdx, aPull, try wsBind(vm, vm.getOldIntrinsicRoot(fromPullFnRoot), thisArg: vm.tempRoot(at: ioIdx)))
            try wsSet(vm, srcIdx, aCancel, try wsBind(vm, vm.getOldIntrinsicRoot(fromCancelFnRoot), thisArg: vm.tempRoot(at: ioIdx)))
            return try makeReadableStream(vm, source: vm.tempRoot(at: srcIdx), strategy: .undefined)
        }, name: "from", length: 1)
        try defineBuiltin(getRoot(rsCtorPin), name: "from", value: rsFromFn, attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(rsProtoRoot), name: "constructor", value: getRoot(rsCtorPin), attrs: .builtinMethod)
        try defineWebTag("ReadableStream", on: getOldIntrinsicRoot(rsProtoRoot))
        try defineBuiltin(.object(globalObject), name: "ReadableStream", value: getRoot(rsCtorPin), attrs: .builtinMethod)

        // =========================================================================
        // 3. WritableStream, WritableStreamDefaultController, WritableStreamDefaultWriter
        // =========================================================================
        var wsWriteDoneRoot = -1
        var wsWriteErrRoot = -1
        var wsCloseDoneRoot = -1
        var wsCloseErrRoot = -1
        var wsStartDoneRoot = -1
        var wsStartErrRoot = -1

        func wsWriterDesiredSize(_ vm: JSVM, ctrlIdx: Int) -> Double? {
            let sIdx = vm.pushTempRoot(wsGet(vm, ctrlIdx, kStream))
            defer { vm.popTempRoots(to: sIdx) }
            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_ERRORED { return nil }
            if st == STATE_CLOSED { return 0 }
            let hwm = wsGet(vm, ctrlIdx, kHWM).asNumber ?? 1.0
            let qtot = wsGet(vm, ctrlIdx, kQueueTotal).asNumber ?? 0.0
            return hwm - qtot
        }

        func wsWriterResolveReady(_ vm: JSVM, writerIdx: Int) throws {
            if vm.isTruthy(wsGet(vm, writerIdx, kReadySettled)) { return }
            try wsSet(vm, writerIdx, kReadySettled, .bool(true))
            try wsResolveDeferred(vm, wsGet(vm, writerIdx, kReadyDef), .undefined)
        }

        func wsWriterRejectReady(_ vm: JSVM, writerIdx: Int, err: JSValue) throws {
            let eIdx = vm.pushTempRoot(err)
            defer { vm.popTempRoots(to: eIdx) }
            if vm.isTruthy(wsGet(vm, writerIdx, kReadySettled)) {
                let fresh = try wsMakeDeferred(vm, swallowRejection: true)
                try wsSet(vm, writerIdx, kReadyDef, fresh)
            }
            try wsSet(vm, writerIdx, kReadySettled, .bool(true))
            try wsRejectDeferred(vm, wsGet(vm, writerIdx, kReadyDef), vm.tempRoot(at: eIdx))
        }

        func wsWriterResetReady(_ vm: JSVM, writerIdx: Int) throws {
            if !vm.isTruthy(wsGet(vm, writerIdx, kReadySettled)) { return }
            let fresh = try wsMakeDeferred(vm, swallowRejection: true)
            try wsSet(vm, writerIdx, kReadyDef, fresh)
            try wsSet(vm, writerIdx, kReadySettled, .bool(false))
        }

        func wsUpdateReady(_ vm: JSVM, ctrlIdx: Int) throws {
            let sIdx = vm.pushTempRoot(wsGet(vm, ctrlIdx, kStream))
            defer { vm.popTempRoots(to: sIdx) }
            let wVal = wsGet(vm, sIdx, kWriter)
            guard wVal.isObject else { return }
            let wIdx = vm.pushTempRoot(wVal)
            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_ERRORED {
                try wsWriterRejectReady(vm, writerIdx: wIdx, err: wsGet(vm, sIdx, kStoredError))
            } else if st == STATE_CLOSED {
                try wsWriterResolveReady(vm, writerIdx: wIdx)
            } else if let ds = wsWriterDesiredSize(vm, ctrlIdx: ctrlIdx), ds > 0 {
                try wsWriterResolveReady(vm, writerIdx: wIdx)
            } else {
                try wsWriterResetReady(vm, writerIdx: wIdx)
            }
        }

        func wsFinishClose(_ vm: JSVM, streamIdx: Int) throws {
            if (wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN) != STATE_OPEN { return }
            try wsSet(vm, streamIdx, kState, .number(STATE_CLOSED))
            let wVal = wsGet(vm, streamIdx, kWriter)
            if wVal.isObject {
                let wIdx = vm.pushTempRoot(wVal)
                try wsResolveDeferred(vm, wsGet(vm, wIdx, kClosedDef), .undefined)
                try wsWriterResolveReady(vm, writerIdx: wIdx)
                vm.popTempRoots(to: wIdx)
            }
        }

        func wsErrorStream(_ vm: JSVM, streamIdx: Int, err: JSValue) throws {
            let eIdx = vm.pushTempRoot(err)
            defer { vm.popTempRoots(to: eIdx) }
            let st = wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN
            if st != STATE_OPEN { return }
            try wsSet(vm, streamIdx, kState, .number(STATE_ERRORED))
            try wsSet(vm, streamIdx, kStoredError, vm.tempRoot(at: eIdx))
            let ctrlVal = wsGet(vm, streamIdx, kController)
            if ctrlVal.isObject {
                let cIdx = vm.pushTempRoot(ctrlVal)
                let qVal = wsGet(vm, cIdx, kQueue)
                let qIdx = vm.pushTempRoot(qVal)
                while vm.getArrayLikeLength(vm.tempRoot(at: qIdx)) > 0 {
                    let item = try wsShift(vm, qIdx)
                    let itIdx = vm.pushTempRoot(item)
                    try wsRejectDeferred(vm, wsGet(vm, itIdx, kItemDef), vm.tempRoot(at: eIdx))
                    vm.popTempRoots(to: itIdx)
                }
                try wsSet(vm, cIdx, kQueueTotal, .number(0))
                vm.popTempRoots(to: cIdx)
            }
            let wVal = wsGet(vm, streamIdx, kWriter)
            if wVal.isObject {
                let wIdx = vm.pushTempRoot(wVal)
                try wsRejectDeferred(vm, wsGet(vm, wIdx, kClosedDef), vm.tempRoot(at: eIdx))
                try wsWriterRejectReady(vm, writerIdx: wIdx, err: vm.tempRoot(at: eIdx))
                vm.popTempRoots(to: wIdx)
            }
        }

        func wsAdvanceQueue(_ vm: JSVM, ctrlIdx: Int) throws {
            if !vm.isTruthy(wsGet(vm, ctrlIdx, kStarted)) || vm.isTruthy(wsGet(vm, ctrlIdx, kInFlight)) { return }
            let sIdx = vm.pushTempRoot(wsGet(vm, ctrlIdx, kStream))
            defer { vm.popTempRoots(to: sIdx) }
            if (wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN) != STATE_OPEN { return }
            let qVal = wsGet(vm, ctrlIdx, kQueue)
            let qIdx = vm.pushTempRoot(qVal)
            if vm.getArrayLikeLength(vm.tempRoot(at: qIdx)) == 0 { return }
            let item = try wsShift(vm, qIdx)
            let itIdx = vm.pushTempRoot(item)
            try wsSet(vm, ctrlIdx, kInFlight, .bool(true))

            let sinkVal = wsGet(vm, ctrlIdx, kSink)
            let sinkIdx = vm.pushTempRoot(sinkVal)
            let itemType = Int(wsGet(vm, itIdx, kItemType).asNumber ?? 0)
            if itemType == 1 {
                // close
                let closeFn = try vm.getPropertyThrowing(vm.tempRoot(at: sinkIdx), atomId: aClose)
                let pRes: JSValue
                do {
                    if vm.isCallable(closeFn) {
                        let cfIdx = vm.pushTempRoot(closeFn)
                        let r = try vm.call(vm.tempRoot(at: cfIdx), thisVal: vm.tempRoot(at: sinkIdx), args: [])
                        pRes = try wsPromiseResolve(vm, r)
                    } else {
                        pRes = try wsPromiseResolve(vm, .undefined)
                    }
                } catch {
                    pRes = try wsPromiseRejectError(vm, error)
                }
                let pIdx = vm.pushTempRoot(pRes)
                let ok = try wsBind(vm, vm.getOldIntrinsicRoot(wsCloseDoneRoot), thisArg: vm.tempRoot(at: ctrlIdx), args: [vm.tempRoot(at: itIdx)])
                let okIdx = vm.pushTempRoot(ok)
                let err = try wsBind(vm, vm.getOldIntrinsicRoot(wsCloseErrRoot), thisArg: vm.tempRoot(at: ctrlIdx), args: [vm.tempRoot(at: itIdx)])
                _ = try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: err)
                return
            }
            // write
            let writeFn = try vm.getPropertyThrowing(vm.tempRoot(at: sinkIdx), atomId: aWrite)
            let pRes: JSValue
            do {
                if vm.isCallable(writeFn) {
                    let wfIdx = vm.pushTempRoot(writeFn)
                    let chunk = wsGet(vm, itIdx, kItemVal)
                    let chIdx = vm.pushTempRoot(chunk)
                    let r = try vm.call(vm.tempRoot(at: wfIdx), thisVal: vm.tempRoot(at: sinkIdx), args: [vm.tempRoot(at: chIdx), vm.tempRoot(at: ctrlIdx)])
                    pRes = try wsPromiseResolve(vm, r)
                } else {
                    pRes = try wsPromiseResolve(vm, .undefined)
                }
            } catch {
                pRes = try wsPromiseRejectError(vm, error)
            }
            let pIdx = vm.pushTempRoot(pRes)
            let ok = try wsBind(vm, vm.getOldIntrinsicRoot(wsWriteDoneRoot), thisArg: vm.tempRoot(at: ctrlIdx), args: [vm.tempRoot(at: itIdx)])
            let okIdx = vm.pushTempRoot(ok)
            let err = try wsBind(vm, vm.getOldIntrinsicRoot(wsWriteErrRoot), thisArg: vm.tempRoot(at: ctrlIdx), args: [vm.tempRoot(at: itIdx)])
            _ = try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: err)
        }

        wsWriteDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let itIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            try wsSet(vm, cIdx, kInFlight, .bool(false))
            let sz = wsGet(vm, itIdx, kItemSize).asNumber ?? 0.0
            let curTot = max(0.0, (wsGet(vm, cIdx, kQueueTotal).asNumber ?? 0.0) - sz)
            try wsSet(vm, cIdx, kQueueTotal, .number(curTot))
            try wsResolveDeferred(vm, wsGet(vm, itIdx, kItemDef), .undefined)
            try wsUpdateReady(vm, ctrlIdx: cIdx)
            try wsAdvanceQueue(vm, ctrlIdx: cIdx)
            return .undefined
        }, name: "wsWriteDone", length: 1))

        wsWriteErrRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let itIdx = vm.pushTempRoot(args.first ?? .undefined)
            let eIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            try wsSet(vm, cIdx, kInFlight, .bool(false))
            let sz = wsGet(vm, itIdx, kItemSize).asNumber ?? 0.0
            let curTot = max(0.0, (wsGet(vm, cIdx, kQueueTotal).asNumber ?? 0.0) - sz)
            try wsSet(vm, cIdx, kQueueTotal, .number(curTot))
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            try wsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: eIdx))
            try wsRejectDeferred(vm, wsGet(vm, itIdx, kItemDef), vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "wsWriteErr", length: 2))

        wsCloseDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let itIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            try wsSet(vm, cIdx, kInFlight, .bool(false))
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            try wsFinishClose(vm, streamIdx: sIdx)
            try wsResolveDeferred(vm, wsGet(vm, itIdx, kItemDef), .undefined)
            return .undefined
        }, name: "wsCloseDone", length: 1))

        wsCloseErrRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let itIdx = vm.pushTempRoot(args.first ?? .undefined)
            let eIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            try wsSet(vm, cIdx, kInFlight, .bool(false))
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            try wsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: eIdx))
            try wsRejectDeferred(vm, wsGet(vm, itIdx, kItemDef), vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "wsCloseErr", length: 2))

        wsStartDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            try wsSet(vm, cIdx, kStarted, .bool(true))
            try wsAdvanceQueue(vm, ctrlIdx: cIdx)
            return .undefined
        }, name: "wsSinkStartDone", length: 0))

        wsStartErrRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            try wsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "wsSinkStartErr", length: 1))

        func wsEnqueueWrite(_ vm: JSVM, ctrlIdx: Int, chunk: JSValue) throws -> JSValue {
            let chIdx = vm.pushTempRoot(chunk)
            let sIdx = vm.pushTempRoot(wsGet(vm, ctrlIdx, kStream))
            defer { vm.popTempRoots(to: chIdx) }
            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_ERRORED { return try wsPromiseReject(vm, wsGet(vm, sIdx, kStoredError)) }
            if st == STATE_CLOSED || vm.isTruthy(wsGet(vm, sIdx, kCloseQueued)) {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Cannot write to a closing or closed WritableStream"))
            }
            let sizeFn = wsGet(vm, ctrlIdx, kSizeFn)
            let chunkSize: Double
            do {
                chunkSize = try wsComputeSize(vm, sizeFn: sizeFn, chunk: vm.tempRoot(at: chIdx))
            } catch {
                let jsErr = try vm.errorToJSValue(error)
                let jeIdx = vm.pushTempRoot(jsErr)
                try wsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: jeIdx))
                return try wsPromiseReject(vm, vm.tempRoot(at: jeIdx))
            }
            let def = try wsMakeDeferred(vm)
            let dIdx = vm.pushTempRoot(def)
            let itemPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let itIdx = vm.pushTempRoot(.object(itemPtr))
            try wsSet(vm, itIdx, kItemType, .number(0))
            try wsSet(vm, itIdx, kItemVal, vm.tempRoot(at: chIdx))
            try wsSet(vm, itIdx, kItemSize, .number(chunkSize))
            try wsSet(vm, itIdx, kItemDef, vm.tempRoot(at: dIdx))
            let qIdx = vm.pushTempRoot(wsGet(vm, ctrlIdx, kQueue))
            try vm.arrayPush(arrayVal: vm.tempRoot(at: qIdx), element: vm.tempRoot(at: itIdx))
            let curTot = wsGet(vm, ctrlIdx, kQueueTotal).asNumber ?? 0.0
            try wsSet(vm, ctrlIdx, kQueueTotal, .number(curTot + chunkSize))
            try wsUpdateReady(vm, ctrlIdx: ctrlIdx)
            try wsAdvanceQueue(vm, ctrlIdx: ctrlIdx)
            return wsGet(vm, dIdx, kDefP)
        }

        func wsEnqueueClose(_ vm: JSVM, ctrlIdx: Int) throws -> JSValue {
            let sIdx = vm.pushTempRoot(wsGet(vm, ctrlIdx, kStream))
            defer { vm.popTempRoots(to: sIdx) }
            let st = wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_ERRORED { return try wsPromiseReject(vm, wsGet(vm, sIdx, kStoredError)) }
            if st == STATE_CLOSED || vm.isTruthy(wsGet(vm, sIdx, kCloseQueued)) {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "WritableStream is already closing or closed"))
            }
            try wsSet(vm, sIdx, kCloseQueued, .bool(true))
            let def = try wsMakeDeferred(vm)
            let dIdx = vm.pushTempRoot(def)
            let itemPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let itIdx = vm.pushTempRoot(.object(itemPtr))
            try wsSet(vm, itIdx, kItemType, .number(1))
            try wsSet(vm, itIdx, kItemSize, .number(0))
            try wsSet(vm, itIdx, kItemDef, vm.tempRoot(at: dIdx))
            let qIdx = vm.pushTempRoot(wsGet(vm, ctrlIdx, kQueue))
            try vm.arrayPush(arrayVal: vm.tempRoot(at: qIdx), element: vm.tempRoot(at: itIdx))
            try wsAdvanceQueue(vm, ctrlIdx: ctrlIdx)
            return wsGet(vm, dIdx, kDefP)
        }

        /// The attribute `signal` of the controller at the temp root.
        func controllerSignal(_ vm: JSVM, _ cIdx: Int) throws -> JSValue {
            if !wsGet(vm, cIdx, kSignal).isObject { try wsSet(vm, cIdx, kSignal, try vm.makeAbortSignal(following: nil)) }
            return wsGet(vm, cIdx, kSignal)
        }

        func wsAbortStream(_ vm: JSVM, streamIdx: Int, reason: JSValue) throws -> JSValue {
            let rIdx = vm.pushTempRoot(reason)
            defer { vm.popTempRoots(to: rIdx) }
            let st = wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN
            if st != STATE_OPEN { return try wsPromiseResolve(vm, .undefined) }
            // The signal of the controller tells the sink about the abort. A listener can also change the stream.
            let signal = vm.pushTempRoot(try controllerSignal(vm, vm.pushTempRoot(wsGet(vm, streamIdx, kController))))
            try vm.abortSignal(at: signal, reason: rIdx)
            if (wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN) != STATE_OPEN { return try wsPromiseResolve(vm, .undefined) }
            try wsErrorStream(vm, streamIdx: streamIdx, err: vm.tempRoot(at: rIdx))
            let cIdx = vm.pushTempRoot(wsGet(vm, streamIdx, kController))
            let sinkIdx = vm.pushTempRoot(wsGet(vm, cIdx, kSink))
            let abortFn = try vm.getPropertyThrowing(vm.tempRoot(at: sinkIdx), atomId: aAbort)
            if vm.isCallable(abortFn) {
                let afIdx = vm.pushTempRoot(abortFn)
                do {
                    let res = try vm.call(vm.tempRoot(at: afIdx), thisVal: vm.tempRoot(at: sinkIdx), args: [vm.tempRoot(at: rIdx)])
                    let pRes = try wsPromiseResolve(vm, res)
                    return try wsThen(vm, pRes, onF: vm.getOldIntrinsicRoot(noopRoot))
                } catch {
                    return try wsPromiseRejectError(vm, error)
                }
            }
            return try wsPromiseResolve(vm, .undefined)
        }

        // WritableStreamDefaultController prototype
        try defineBuiltin(getOldIntrinsicRoot(wsCtrlProtoRoot), name: "error", value: try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            try wsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "error", length: 1), attrs: .builtinMethod)
        try defineAccessor(on: getOldIntrinsicRoot(wsCtrlProtoRoot).asPtr!, name: "signal", getter: { vm, thisVal, _ in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            guard vm.tempRoot(at: cIdx).isObject, wsGet(vm, cIdx, kSink).isObject else {
                throw VMError.jsException("TypeError: WritableStreamDefaultController.prototype.signal called on incompatible receiver")
            }
            return try controllerSignal(vm, cIdx)
        }, setter: nil)
        let wsCtrlCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Illegal constructor")
        }, name: "WritableStreamDefaultController", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(wsCtrlProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(wsCtrlProtoRoot), name: "constructor", value: wsCtrlCtor, attrs: .builtinMethod)
        try defineWebTag("WritableStreamDefaultController", on: getOldIntrinsicRoot(wsCtrlProtoRoot))
        try defineBuiltin(.object(globalObject), name: "WritableStreamDefaultController", value: wsCtrlCtor, attrs: .builtinMethod)

        // WritableStreamDefaultWriter prototype
        try defineAccessor(on: wsWriterProtoPtr, name: "closed", getter: { vm, thisVal, _ in
            let wIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: wIdx) }
            let cdIdx = vm.pushTempRoot(wsGet(vm, wIdx, kClosedDef))
            return wsGet(vm, cdIdx, kDefP)
        }, setter: nil)
        try defineAccessor(on: wsWriterProtoPtr, name: "ready", getter: { vm, thisVal, _ in
            let wIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: wIdx) }
            let rdIdx = vm.pushTempRoot(wsGet(vm, wIdx, kReadyDef))
            return wsGet(vm, rdIdx, kDefP)
        }, setter: nil)
        try defineAccessor(on: wsWriterProtoPtr, name: "desiredSize", getter: { vm, thisVal, _ in
            let wIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: wIdx) }
            let sVal = wsGet(vm, wIdx, kStream)
            guard sVal.isObject else {
                throw VMError.jsException("TypeError: Writer is not attached to a stream")
            }
            let sIdx = vm.pushTempRoot(sVal)
            let cIdx = vm.pushTempRoot(wsGet(vm, sIdx, kController))
            guard let ds = wsWriterDesiredSize(vm, ctrlIdx: cIdx) else { return .null }
            return .number(ds)
        }, setter: nil)
        try defineBuiltin(getOldIntrinsicRoot(wsWriterProtoRoot), name: "write", value: try registerNativeFunction({ vm, thisVal, args in
            let wIdx = vm.pushTempRoot(thisVal)
            let chIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: wIdx) }
            let sVal = wsGet(vm, wIdx, kStream)
            guard sVal.isObject else {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Writer is not attached to a stream"))
            }
            let sIdx = vm.pushTempRoot(sVal)
            let cIdx = vm.pushTempRoot(wsGet(vm, sIdx, kController))
            return try wsEnqueueWrite(vm, ctrlIdx: cIdx, chunk: vm.tempRoot(at: chIdx))
        }, name: "write", length: 1), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(wsWriterProtoRoot), name: "close", value: try registerNativeFunction({ vm, thisVal, _ in
            let wIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: wIdx) }
            let sVal = wsGet(vm, wIdx, kStream)
            guard sVal.isObject else {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Writer is not attached to a stream"))
            }
            let sIdx = vm.pushTempRoot(sVal)
            let cIdx = vm.pushTempRoot(wsGet(vm, sIdx, kController))
            return try wsEnqueueClose(vm, ctrlIdx: cIdx)
        }, name: "close", length: 0), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(wsWriterProtoRoot), name: "abort", value: try registerNativeFunction({ vm, thisVal, args in
            let wIdx = vm.pushTempRoot(thisVal)
            let rIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: wIdx) }
            let sVal = wsGet(vm, wIdx, kStream)
            guard sVal.isObject else {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Writer is not attached to a stream"))
            }
            let sIdx = vm.pushTempRoot(sVal)
            return try wsAbortStream(vm, streamIdx: sIdx, reason: vm.tempRoot(at: rIdx))
        }, name: "abort", length: 1), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(wsWriterProtoRoot), name: "releaseLock", value: try registerNativeFunction({ vm, thisVal, _ in
            let wIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: wIdx) }
            let sVal = wsGet(vm, wIdx, kStream)
            guard sVal.isObject else { return .undefined }
            let sIdx = vm.pushTempRoot(sVal)
            if (wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN) == STATE_OPEN {
                let err = try vm.makeError(name: "TypeError", message: "Writer lock was released")
                let eIdx = vm.pushTempRoot(err)
                try wsRejectDeferred(vm, wsGet(vm, wIdx, kClosedDef), vm.tempRoot(at: eIdx))
                try wsWriterRejectReady(vm, writerIdx: wIdx, err: vm.tempRoot(at: eIdx))
            }
            try wsSet(vm, sIdx, kWriter, .null)
            try wsSet(vm, wIdx, kStream, .null)
            return .undefined
        }, name: "releaseLock", length: 0), attrs: .builtinMethod)

        func makeWriter(_ vm: JSVM, streamIdx: Int) throws -> JSValue {
            guard wsGet(vm, streamIdx, kController).isObject else {
                throw VMError.jsException("TypeError: WritableStreamDefaultWriter requires a WritableStream")
            }
            if wsGet(vm, streamIdx, kWriter).isObject {
                throw VMError.jsException("TypeError: WritableStream is already locked to a writer")
            }
            let wPtr = try vm.allocObjectCell(inlineCap: 6, proto: vm.getOldIntrinsicRoot(wsWriterProtoRoot).asPtr!)
            let wIdx = vm.pushTempRoot(.object(wPtr))
            defer { vm.popTempRoots(to: wIdx) }
            try wsSet(vm, wIdx, kStream, vm.tempRoot(at: streamIdx))
            let cdef = try wsMakeDeferred(vm, swallowRejection: true)
            let cdIdx = vm.pushTempRoot(cdef)
            let rdef = try wsMakeDeferred(vm, swallowRejection: true)
            let rdIdx = vm.pushTempRoot(rdef)
            try wsSet(vm, wIdx, kClosedDef, vm.tempRoot(at: cdIdx))
            try wsSet(vm, wIdx, kReadyDef, vm.tempRoot(at: rdIdx))
            try wsSet(vm, wIdx, kReadySettled, .bool(false))
            try wsSet(vm, streamIdx, kWriter, vm.tempRoot(at: wIdx))

            let st = wsGet(vm, streamIdx, kState).asNumber ?? STATE_OPEN
            if st == STATE_CLOSED {
                try wsResolveDeferred(vm, vm.tempRoot(at: cdIdx), .undefined)
                try wsWriterResolveReady(vm, writerIdx: wIdx)
            } else if st == STATE_ERRORED {
                let err = wsGet(vm, streamIdx, kStoredError)
                let eIdx = vm.pushTempRoot(err)
                try wsRejectDeferred(vm, vm.tempRoot(at: cdIdx), vm.tempRoot(at: eIdx))
                try wsWriterRejectReady(vm, writerIdx: wIdx, err: vm.tempRoot(at: eIdx))
            } else {
                let cIdx = vm.pushTempRoot(wsGet(vm, streamIdx, kController))
                if let ds = wsWriterDesiredSize(vm, ctrlIdx: cIdx), ds > 0 {
                    try wsWriterResolveReady(vm, writerIdx: wIdx)
                }
            }
            return vm.tempRoot(at: wIdx)
        }

        let wsWriterCtor = try registerNativeFunction({ vm, _, args in
            let sIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: sIdx) }
            return try makeWriter(vm, streamIdx: sIdx)
        }, name: "WritableStreamDefaultWriter", length: 1, isConstructor: true, prototype: getOldIntrinsicRoot(wsWriterProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(wsWriterProtoRoot), name: "constructor", value: wsWriterCtor, attrs: .builtinMethod)
        try defineWebTag("WritableStreamDefaultWriter", on: getOldIntrinsicRoot(wsWriterProtoRoot))
        try defineBuiltin(.object(globalObject), name: "WritableStreamDefaultWriter", value: wsWriterCtor, attrs: .builtinMethod)

        func makeWritableStream(_ vm: JSVM, sink: JSValue, strategy: JSValue) throws -> JSValue {
            let sinkArgIdx = vm.pushTempRoot(sink)
            let stratIdx = vm.pushTempRoot(strategy)
            defer { vm.popTempRoots(to: sinkArgIdx) }
            let rawSink = vm.tempRoot(at: sinkArgIdx)
            let sinkVal: JSValue
            if rawSink.isUndefined || rawSink.isNull {
                sinkVal = .object(try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto))
            } else if rawSink.isObject || rawSink.isClosure {
                sinkVal = rawSink
            } else {
                throw VMError.jsException("TypeError: underlyingSink must be an object")
            }
            let sinkIdx = vm.pushTempRoot(sinkVal)
            let hwm = try wsExtractHWM(vm, vm.tempRoot(at: stratIdx), defaultHWM: 1.0)
            let sizeFn = try wsExtractSizeFn(vm, vm.tempRoot(at: stratIdx))
            let sizeIdx = vm.pushTempRoot(sizeFn)

            let sPtr = try vm.allocObjectCell(inlineCap: 8, proto: vm.getOldIntrinsicRoot(wsProtoRoot).asPtr!)
            let sIdx = vm.pushTempRoot(.object(sPtr))
            let cPtr = try vm.allocObjectCell(inlineCap: 10, proto: vm.getOldIntrinsicRoot(wsCtrlProtoRoot).asPtr!)
            let cIdx = vm.pushTempRoot(.object(cPtr))

            try wsSet(vm, sIdx, kState, .number(STATE_OPEN))
            try wsSet(vm, sIdx, kStoredError, .undefined)
            try wsSet(vm, sIdx, kWriter, .null)
            try wsSet(vm, sIdx, kCloseQueued, .bool(false))
            try wsSet(vm, sIdx, kController, vm.tempRoot(at: cIdx))

            try wsSet(vm, cIdx, kStream, vm.tempRoot(at: sIdx))
            try wsSet(vm, cIdx, kSink, vm.tempRoot(at: sinkIdx))
            try wsSet(vm, cIdx, kSizeFn, vm.tempRoot(at: sizeIdx))
            try wsSet(vm, cIdx, kHWM, .number(hwm))
            let qArr = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            try wsSet(vm, cIdx, kQueue, qArr)
            try wsSet(vm, cIdx, kQueueTotal, .number(0))
            try wsSet(vm, cIdx, kStarted, .bool(false))
            try wsSet(vm, cIdx, kInFlight, .bool(false))

            let startFn = try vm.getPropertyThrowing(vm.tempRoot(at: sinkIdx), atomId: aStart)
            var startResult: JSValue = .undefined
            if vm.isCallable(startFn) {
                let sfIdx = vm.pushTempRoot(startFn)
                startResult = try vm.call(vm.tempRoot(at: sfIdx), thisVal: vm.tempRoot(at: sinkIdx), args: [vm.tempRoot(at: cIdx)])
            }
            let pRes = try wsPromiseResolve(vm, startResult)
            let pIdx = vm.pushTempRoot(pRes)
            let onOk = try wsBind(vm, vm.getOldIntrinsicRoot(wsStartDoneRoot), thisArg: vm.tempRoot(at: cIdx))
            let okIdx = vm.pushTempRoot(onOk)
            let onErr = try wsBind(vm, vm.getOldIntrinsicRoot(wsStartErrRoot), thisArg: vm.tempRoot(at: cIdx))
            _ = try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: onErr)
            return vm.tempRoot(at: sIdx)
        }

        // WritableStream.prototype methods
        try defineAccessor(on: wsProtoPtr, name: "locked", getter: { vm, thisVal, _ in
            let sIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: sIdx) }
            return .bool(wsGet(vm, sIdx, kWriter).isObject)
        }, setter: nil)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "getWriter", value: try registerNativeFunction({ vm, thisVal, _ in
            let sIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: sIdx) }
            return try makeWriter(vm, streamIdx: sIdx)
        }, name: "getWriter", length: 0), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "abort", value: try registerNativeFunction({ vm, thisVal, args in
            let sIdx = vm.pushTempRoot(thisVal)
            let rIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: sIdx) }
            if wsGet(vm, sIdx, kWriter).isObject {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Cannot abort a locked WritableStream"))
            }
            return try wsAbortStream(vm, streamIdx: sIdx, reason: vm.tempRoot(at: rIdx))
        }, name: "abort", length: 1), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "close", value: try registerNativeFunction({ vm, thisVal, _ in
            let sIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: sIdx) }
            if wsGet(vm, sIdx, kWriter).isObject {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Cannot close a locked WritableStream"))
            }
            let cIdx = vm.pushTempRoot(wsGet(vm, sIdx, kController))
            return try wsEnqueueClose(vm, ctrlIdx: cIdx)
        }, name: "close", length: 0), attrs: .builtinMethod)

        let wsCtor = try registerNativeFunction({ vm, _, args in
            let sink = args.first ?? .undefined
            let strat = args.count > 1 ? args[1] : .undefined
            return try makeWritableStream(vm, sink: sink, strategy: strat)
        }, name: "WritableStream", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(wsProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(wsProtoRoot), name: "constructor", value: wsCtor, attrs: .builtinMethod)
        try defineWebTag("WritableStream", on: getOldIntrinsicRoot(wsProtoRoot))
        try defineBuiltin(.object(globalObject), name: "WritableStream", value: wsCtor, attrs: .builtinMethod)

        // =========================================================================
        // 4. TransformStream & TransformStreamDefaultController
        // =========================================================================
        // Transform state object: aux0=transformer, aux1=readableCtrl, aux2=writableCtrl, aux3=tsCtrl, aux4=startDef
        try defineAccessor(on: tsCtrlProtoPtr, name: "desiredSize", getter: { vm, thisVal, _ in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            let rcIdx = vm.pushTempRoot(wsGet(vm, cIdx, kAux1))
            guard let ds = rsDesiredSize(vm, ctrlIdx: rcIdx) else { return .null }
            return .number(ds)
        }, setter: nil)
        try defineBuiltin(getOldIntrinsicRoot(tsCtrlProtoRoot), name: "enqueue", value: try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let chIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            let rcIdx = vm.pushTempRoot(wsGet(vm, cIdx, kAux1))
            try rsEnqueue(vm, ctrlIdx: rcIdx, chunk: vm.tempRoot(at: chIdx))
            return .undefined
        }, name: "enqueue", length: 1), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(tsCtrlProtoRoot), name: "error", value: try registerNativeFunction({ vm, thisVal, args in
            let cIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: cIdx) }
            let rcIdx = vm.pushTempRoot(wsGet(vm, cIdx, kAux1))
            let rsIdx = vm.pushTempRoot(wsGet(vm, rcIdx, kStream))
            try rsErrorStream(vm, streamIdx: rsIdx, err: vm.tempRoot(at: eIdx))
            let wcIdx = vm.pushTempRoot(wsGet(vm, cIdx, kAux2))
            let wsIdx = vm.pushTempRoot(wsGet(vm, wcIdx, kStream))
            try wsErrorStream(vm, streamIdx: wsIdx, err: vm.tempRoot(at: eIdx))
            return .undefined
        }, name: "error", length: 1), attrs: .builtinMethod)
        try defineBuiltin(getOldIntrinsicRoot(tsCtrlProtoRoot), name: "terminate", value: try registerNativeFunction({ vm, thisVal, _ in
            let cIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: cIdx) }
            let rcIdx = vm.pushTempRoot(wsGet(vm, cIdx, kAux1))
            try? rsCloseController(vm, ctrlIdx: rcIdx)
            let wcIdx = vm.pushTempRoot(wsGet(vm, cIdx, kAux2))
            let wsIdx = vm.pushTempRoot(wsGet(vm, wcIdx, kStream))
            let err = try vm.makeError(name: "TypeError", message: "TransformStream has been terminated")
            try wsErrorStream(vm, streamIdx: wsIdx, err: err)
            return .undefined
        }, name: "terminate", length: 0), attrs: .builtinMethod)
        let tsCtrlCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Illegal constructor")
        }, name: "TransformStreamDefaultController", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(tsCtrlProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(tsCtrlProtoRoot), name: "constructor", value: tsCtrlCtor, attrs: .builtinMethod)
        try defineWebTag("TransformStreamDefaultController", on: getOldIntrinsicRoot(tsCtrlProtoRoot))
        try defineBuiltin(.object(globalObject), name: "TransformStreamDefaultController", value: tsCtrlCtor, attrs: .builtinMethod)

        // Reusable TransformStream callbacks
        let tsRStartRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            try wsSet(vm, stIdx, kAux1, args.first ?? .undefined)
            let sdIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux4))
            return wsGet(vm, sdIdx, kDefP)
        }, name: "wsTsRStart", length: 1))

        let tsRCancelRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let rIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let wcVal = wsGet(vm, stIdx, kAux2)
            if wcVal.isObject {
                let wcIdx = vm.pushTempRoot(wcVal)
                let wsIdx = vm.pushTempRoot(wsGet(vm, wcIdx, kStream))
                try wsErrorStream(vm, streamIdx: wsIdx, err: vm.tempRoot(at: rIdx))
            }
            return .undefined
        }, name: "wsTsRCancel", length: 1))

        let tsWStartRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            try wsSet(vm, stIdx, kAux2, args.first ?? .undefined)
            let sdIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux4))
            return wsGet(vm, sdIdx, kDefP)
        }, name: "wsTsWStart", length: 1))

        let tsErrBothRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let rcVal = wsGet(vm, stIdx, kAux1)
            if rcVal.isObject {
                let rcIdx = vm.pushTempRoot(rcVal)
                let rsIdx = vm.pushTempRoot(wsGet(vm, rcIdx, kStream))
                try rsErrorStream(vm, streamIdx: rsIdx, err: vm.tempRoot(at: eIdx))
            }
            let wcVal = wsGet(vm, stIdx, kAux2)
            if wcVal.isObject {
                let wcIdx = vm.pushTempRoot(wcVal)
                let wsIdx = vm.pushTempRoot(wsGet(vm, wcIdx, kStream))
                try wsErrorStream(vm, streamIdx: wsIdx, err: vm.tempRoot(at: eIdx))
            }
            return try wsPromiseReject(vm, vm.tempRoot(at: eIdx))
        }, name: "wsTsErrBoth", length: 1))

        let tsWWriteRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let chIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let trIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux0))
            let trFn = try vm.getPropertyThrowing(vm.tempRoot(at: trIdx), atomId: aTransform)
            if vm.isCallable(trFn) {
                let tfIdx = vm.pushTempRoot(trFn)
                do {
                    let r = try vm.call(vm.tempRoot(at: tfIdx), thisVal: vm.tempRoot(at: trIdx), args: [vm.tempRoot(at: chIdx), wsGet(vm, stIdx, kAux3)])
                    let pRes = try wsPromiseResolve(vm, r)
                    let pIdx = vm.pushTempRoot(pRes)
                    let onErr = try wsBind(vm, vm.getOldIntrinsicRoot(tsErrBothRoot), thisArg: vm.tempRoot(at: stIdx))
                    return try wsThen(vm, vm.tempRoot(at: pIdx), onF: .undefined, onR: onErr)
                } catch {
                    let jsErr = try vm.errorToJSValue(error)
                    return try vm.call(vm.getOldIntrinsicRoot(tsErrBothRoot), thisVal: vm.tempRoot(at: stIdx), args: [jsErr])
                }
            }
            let rcIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux1))
            try rsEnqueue(vm, ctrlIdx: rcIdx, chunk: vm.tempRoot(at: chIdx))
            return .undefined
        }, name: "wsTsWWrite", length: 1))

        let tsFlushDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            let rcVal = wsGet(vm, stIdx, kAux1)
            if rcVal.isObject {
                let rcIdx = vm.pushTempRoot(rcVal)
                let rsIdx = vm.pushTempRoot(wsGet(vm, rcIdx, kStream))
                if (wsGet(vm, rsIdx, kState).asNumber ?? STATE_OPEN) == STATE_OPEN && !vm.isTruthy(wsGet(vm, rcIdx, kCloseReq)) {
                    try rsCloseController(vm, ctrlIdx: rcIdx)
                }
            }
            return .undefined
        }, name: "wsTsFlushDone", length: 0))

        let tsWCloseRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            let trIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux0))
            let flushFn = try vm.getPropertyThrowing(vm.tempRoot(at: trIdx), atomId: aFlush)
            let pRes: JSValue
            do {
                if vm.isCallable(flushFn) {
                    let ffIdx = vm.pushTempRoot(flushFn)
                    let r = try vm.call(vm.tempRoot(at: ffIdx), thisVal: vm.tempRoot(at: trIdx), args: [wsGet(vm, stIdx, kAux3)])
                    pRes = try wsPromiseResolve(vm, r)
                } else {
                    pRes = try wsPromiseResolve(vm, .undefined)
                }
            } catch {
                pRes = try wsPromiseRejectError(vm, error)
            }
            let pIdx = vm.pushTempRoot(pRes)
            let ok = try wsBind(vm, vm.getOldIntrinsicRoot(tsFlushDoneRoot), thisArg: vm.tempRoot(at: stIdx))
            let okIdx = vm.pushTempRoot(ok)
            let err = try wsBind(vm, vm.getOldIntrinsicRoot(tsErrBothRoot), thisArg: vm.tempRoot(at: stIdx))
            return try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: err)
        }, name: "wsTsWClose", length: 0))

        let tsWAbortRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let rIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let rcVal = wsGet(vm, stIdx, kAux1)
            if rcVal.isObject {
                let rcIdx = vm.pushTempRoot(rcVal)
                let rsIdx = vm.pushTempRoot(wsGet(vm, rcIdx, kStream))
                try rsErrorStream(vm, streamIdx: rsIdx, err: vm.tempRoot(at: rIdx))
            }
            return .undefined
        }, name: "wsTsWAbort", length: 1))

        let tsStartOkRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            try wsResolveDeferred(vm, wsGet(vm, stIdx, kAux4), .undefined)
            return .undefined
        }, name: "wsTsStartOk", length: 0))

        let tsStartFailRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            try wsRejectDeferred(vm, wsGet(vm, stIdx, kAux4), vm.tempRoot(at: eIdx))
            _ = try? vm.call(vm.getOldIntrinsicRoot(tsErrBothRoot), thisVal: vm.tempRoot(at: stIdx), args: [vm.tempRoot(at: eIdx)])
            return .undefined
        }, name: "wsTsStartFail", length: 1))

        func makeTransformStream(_ vm: JSVM, transformer: JSValue, wStrat: JSValue, rStrat: JSValue) throws -> JSValue {
            let trArgIdx = vm.pushTempRoot(transformer)
            let wsArgIdx = vm.pushTempRoot(wStrat)
            let rsArgIdx = vm.pushTempRoot(rStrat)
            defer { vm.popTempRoots(to: trArgIdx) }
            let rawTr = vm.tempRoot(at: trArgIdx)
            let trVal: JSValue = (rawTr.isUndefined || rawTr.isNull)
                ? .object(try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto))
                : rawTr
            let trIdx = vm.pushTempRoot(trVal)

            let stPtr = try vm.allocObjectCell(inlineCap: 8, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            try wsSet(vm, stIdx, kAux0, vm.tempRoot(at: trIdx))
            try wsSet(vm, stIdx, kAux1, .null)
            try wsSet(vm, stIdx, kAux2, .null)
            try wsSet(vm, stIdx, kAux4, try wsMakeDeferred(vm, swallowRejection: true))

            let rSrcPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let rSrcIdx = vm.pushTempRoot(.object(rSrcPtr))
            try wsSet(vm, rSrcIdx, aStart, try wsBind(vm, vm.getOldIntrinsicRoot(tsRStartRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, rSrcIdx, aCancel, try wsBind(vm, vm.getOldIntrinsicRoot(tsRCancelRoot), thisArg: vm.tempRoot(at: stIdx)))
            let effRStrat: JSValue
            if vm.tempRoot(at: rsArgIdx).isUndefined {
                let oPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
                let oIdx = vm.pushTempRoot(.object(oPtr))
                try wsSet(vm, oIdx, aHighWaterMark, .number(0))
                effRStrat = vm.tempRoot(at: oIdx)
            } else {
                effRStrat = vm.tempRoot(at: rsArgIdx)
            }
            let readable = try makeReadableStream(vm, source: vm.tempRoot(at: rSrcIdx), strategy: effRStrat)
            let rStreamIdx = vm.pushTempRoot(readable)

            let wSinkPtr = try vm.allocObjectCell(inlineCap: 6, proto: vm.objectProto)
            let wSinkIdx = vm.pushTempRoot(.object(wSinkPtr))
            try wsSet(vm, wSinkIdx, aStart, try wsBind(vm, vm.getOldIntrinsicRoot(tsWStartRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, wSinkIdx, aWrite, try wsBind(vm, vm.getOldIntrinsicRoot(tsWWriteRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, wSinkIdx, aClose, try wsBind(vm, vm.getOldIntrinsicRoot(tsWCloseRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, wSinkIdx, aAbort, try wsBind(vm, vm.getOldIntrinsicRoot(tsWAbortRoot), thisArg: vm.tempRoot(at: stIdx)))
            let writable = try makeWritableStream(vm, sink: vm.tempRoot(at: wSinkIdx), strategy: vm.tempRoot(at: wsArgIdx))
            let wStreamIdx = vm.pushTempRoot(writable)

            let tcPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.getOldIntrinsicRoot(tsCtrlProtoRoot).asPtr!)
            let tcIdx = vm.pushTempRoot(.object(tcPtr))
            try wsSet(vm, tcIdx, kAux1, wsGet(vm, stIdx, kAux1))
            try wsSet(vm, tcIdx, kAux2, wsGet(vm, stIdx, kAux2))
            try wsSet(vm, stIdx, kAux3, vm.tempRoot(at: tcIdx))

            let startFn = try vm.getPropertyThrowing(vm.tempRoot(at: trIdx), atomId: aStart)
            var startRes: JSValue = .undefined
            if vm.isCallable(startFn) {
                let sfIdx = vm.pushTempRoot(startFn)
                do {
                    startRes = try vm.call(vm.tempRoot(at: sfIdx), thisVal: vm.tempRoot(at: trIdx), args: [vm.tempRoot(at: tcIdx)])
                } catch {
                    let jsErr = try vm.errorToJSValue(error)
                    _ = try? vm.call(vm.getOldIntrinsicRoot(tsStartFailRoot), thisVal: vm.tempRoot(at: stIdx), args: [jsErr])
                    throw error
                }
            }
            let pRes = try wsPromiseResolve(vm, startRes)
            let pIdx = vm.pushTempRoot(pRes)
            let ok = try wsBind(vm, vm.getOldIntrinsicRoot(tsStartOkRoot), thisArg: vm.tempRoot(at: stIdx))
            let okIdx = vm.pushTempRoot(ok)
            let fail = try wsBind(vm, vm.getOldIntrinsicRoot(tsStartFailRoot), thisArg: vm.tempRoot(at: stIdx))
            _ = try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: fail)

            let tsPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.getOldIntrinsicRoot(tsProtoRoot).asPtr!)
            let tsIdx = vm.pushTempRoot(.object(tsPtr))
            try wsSet(vm, tsIdx, aReadable, vm.tempRoot(at: rStreamIdx))
            try wsSet(vm, tsIdx, aWritable, vm.tempRoot(at: wStreamIdx))
            return vm.tempRoot(at: tsIdx)
        }

        let tsCtor = try registerNativeFunction({ vm, _, args in
            return try makeTransformStream(
                vm,
                transformer: args.first ?? .undefined,
                wStrat: args.count > 1 ? args[1] : .undefined,
                rStrat: args.count > 2 ? args[2] : .undefined
            )
        }, name: "TransformStream", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(tsProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(tsProtoRoot), name: "constructor", value: tsCtor, attrs: .builtinMethod)
        try defineWebTag("TransformStream", on: getOldIntrinsicRoot(tsProtoRoot))
        try defineBuiltin(.object(globalObject), name: "TransformStream", value: tsCtor, attrs: .builtinMethod)

        // =========================================================================
        // 5. TextEncoderStream & TextDecoderStream
        // =========================================================================
        let encStreamTransformRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            // thisVal = { aux0: pendingHighSurrogateCodeUnit (0 if none) }
            let stIdx = vm.pushTempRoot(thisVal)
            let chIdx = vm.pushTempRoot(args.first ?? .undefined)
            let ctrlIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let prevHigh = UInt16(wsGet(vm, stIdx, kAux0).asNumber ?? 0)
            let rawChunk = vm.tempRoot(at: chIdx)
            let strVal: JSValue = rawChunk.isString ? rawChunk : try vm.allocString(try vm.toJSString(rawChunk))
            let strIdx = vm.pushTempRoot(strVal)
            var units: [UInt16] = []
            if prevHigh != 0 { units.append(prevHigh) }
            units.append(contentsOf: vm.readStringUTF16(vm.tempRoot(at: strIdx)))
            try wsSet(vm, stIdx, kAux0, .number(0))
            if let last = units.last, last >= 0xD800 && last <= 0xDBFF {
                units.removeLast()
                try wsSet(vm, stIdx, kAux0, .number(Double(last)))
            }
            if !units.isEmpty {
                let s = String(decoding: units, as: UTF16.self)
                let bytes = Array(s.utf8)
                let u8 = try bytes.withUnsafeBufferPointer { try vm.allocTypedArray(copying: $0).typedArray }
                let u8Idx = vm.pushTempRoot(u8)
                let enq = try vm.getPropertyThrowing(vm.tempRoot(at: ctrlIdx), atomId: aEnqueue)
                _ = try vm.call(enq, thisVal: vm.tempRoot(at: ctrlIdx), args: [vm.tempRoot(at: u8Idx)])
            }
            return .undefined
        }, name: "transform", length: 2))

        let encStreamFlushRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let ctrlIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let prevHigh = UInt16(wsGet(vm, stIdx, kAux0).asNumber ?? 0)
            if prevHigh != 0 {
                try wsSet(vm, stIdx, kAux0, .number(0))
                let bytes: [UInt8] = [0xEF, 0xBF, 0xBD] // U+FFFD
                let u8 = try bytes.withUnsafeBufferPointer { try vm.allocTypedArray(copying: $0).typedArray }
                let u8Idx = vm.pushTempRoot(u8)
                let enq = try vm.getPropertyThrowing(vm.tempRoot(at: ctrlIdx), atomId: aEnqueue)
                _ = try vm.call(enq, thisVal: vm.tempRoot(at: ctrlIdx), args: [vm.tempRoot(at: u8Idx)])
            }
            return .undefined
        }, name: "flush", length: 1))

        let tesProtoPtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let tesProtoRoot = pinOldIntrinsicRoot(.object(tesProtoPtr))
        let tesCtor = try registerNativeFunction({ vm, _, _ in
            let stPtr = try vm.allocObjectCell(inlineCap: 2, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            defer { vm.popTempRoots(to: stIdx) }
            try wsSet(vm, stIdx, kAux0, .number(0))
            let trPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let trIdx = vm.pushTempRoot(.object(trPtr))
            try wsSet(vm, trIdx, aTransform, try wsBind(vm, vm.getOldIntrinsicRoot(encStreamTransformRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, trIdx, aFlush, try wsBind(vm, vm.getOldIntrinsicRoot(encStreamFlushRoot), thisArg: vm.tempRoot(at: stIdx)))
            let ts = try makeTransformStream(vm, transformer: vm.tempRoot(at: trIdx), wStrat: .undefined, rStrat: .undefined)
            let tsIdx = vm.pushTempRoot(ts)
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.getOldIntrinsicRoot(tesProtoRoot).asPtr!)
            let oIdx = vm.pushTempRoot(.object(objPtr))
            try wsSet(vm, oIdx, aEncoding, try vm.allocString("utf-8"))
            try wsSet(vm, oIdx, aReadable, try vm.getPropertyThrowing(vm.tempRoot(at: tsIdx), atomId: aReadable))
            try wsSet(vm, oIdx, aWritable, try vm.getPropertyThrowing(vm.tempRoot(at: tsIdx), atomId: aWritable))
            return vm.tempRoot(at: oIdx)
        }, name: "TextEncoderStream", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(tesProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(tesProtoRoot), name: "constructor", value: tesCtor, attrs: .builtinMethod)
        try defineWebTag("TextEncoderStream", on: getOldIntrinsicRoot(tesProtoRoot))
        try defineBuiltin(.object(globalObject), name: "TextEncoderStream", value: tesCtor, attrs: .builtinMethod)

        func utf8IncompleteTailCount(_ bytes: [UInt8]) -> Int {
            let len = bytes.count
            var back = 1
            while back <= 3 && back <= len {
                let b = bytes[len - back]
                if (b & 0x80) == 0 { return 0 }
                if (b & 0xC0) == 0xC0 {
                    let needed: Int
                    if b >= 0xC2 && b <= 0xDF { needed = 2 }
                    else if b >= 0xE0 && b <= 0xEF { needed = 3 }
                    else if b >= 0xF0 && b <= 0xF4 { needed = 4 }
                    else { return 0 }
                    if back < needed {
                        var k = len - back + 1
                        while k < len {
                            if (bytes[k] & 0xC0) != 0x80 { return 0 }
                            k += 1
                        }
                        return back
                    }
                    return 0
                }
                back += 1
            }
            return 0
        }

        let decStreamTransformRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            // thisVal = { aux0: decoder, aux1: pendingUint8ArrayOrNull, aux2: isUtf8 }
            let stIdx = vm.pushTempRoot(thisVal)
            let chIdx = vm.pushTempRoot(args.first ?? .undefined)
            let ctrlIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let u8Val = try wsToUint8Array(vm, vm.tempRoot(at: chIdx), allowString: false)
            var data = try vm.extractBufferSourceBytes(u8Val)
            if data.isEmpty { return .undefined }
            let pendingVal = wsGet(vm, stIdx, kAux1)
            if pendingVal.isObject {
                let prev = try vm.extractBufferSourceBytes(pendingVal)
                if !prev.isEmpty {
                    var combined = prev
                    combined.append(contentsOf: data)
                    data = combined
                }
                try wsSet(vm, stIdx, kAux1, .null)
            }
            if vm.isTruthy(wsGet(vm, stIdx, kAux2)) {
                let tail = utf8IncompleteTailCount(data)
                if tail > 0 {
                    let tailBytes = Array(data[(data.count - tail)...])
                    let pendingU8 = try tailBytes.withUnsafeBufferPointer { try vm.allocTypedArray(copying: $0).typedArray }
                    try wsSet(vm, stIdx, kAux1, pendingU8)
                    data.removeLast(tail)
                }
            }
            if !data.isEmpty {
                let sliceU8 = try data.withUnsafeBufferPointer { try vm.allocTypedArray(copying: $0).typedArray }
                let suIdx = vm.pushTempRoot(sliceU8)
                let decIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux0))
                let decFn = try vm.getPropertyThrowing(vm.tempRoot(at: decIdx), atomId: aDecode)
                let text = try vm.call(decFn, thisVal: vm.tempRoot(at: decIdx), args: [vm.tempRoot(at: suIdx)])
                let tIdx = vm.pushTempRoot(text)
                if let s = vm.readString(vm.tempRoot(at: tIdx)), !s.isEmpty {
                    let enq = try vm.getPropertyThrowing(vm.tempRoot(at: ctrlIdx), atomId: aEnqueue)
                    _ = try vm.call(enq, thisVal: vm.tempRoot(at: ctrlIdx), args: [vm.tempRoot(at: tIdx)])
                }
            }
            return .undefined
        }, name: "transform", length: 2))

        let decStreamFlushRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let ctrlIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let pendingVal = wsGet(vm, stIdx, kAux1)
            if pendingVal.isObject {
                let pIdx = vm.pushTempRoot(pendingVal)
                try wsSet(vm, stIdx, kAux1, .null)
                let decIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux0))
                let decFn = try vm.getPropertyThrowing(vm.tempRoot(at: decIdx), atomId: aDecode)
                let text = try vm.call(decFn, thisVal: vm.tempRoot(at: decIdx), args: [vm.tempRoot(at: pIdx)])
                let tIdx = vm.pushTempRoot(text)
                if let s = vm.readString(vm.tempRoot(at: tIdx)), !s.isEmpty {
                    let enq = try vm.getPropertyThrowing(vm.tempRoot(at: ctrlIdx), atomId: aEnqueue)
                    _ = try vm.call(enq, thisVal: vm.tempRoot(at: ctrlIdx), args: [vm.tempRoot(at: tIdx)])
                }
            }
            return .undefined
        }, name: "flush", length: 1))

        let tdsProtoPtr = try allocObjectCell(inlineCap: 6, proto: objectProto, oldGen: true)
        let tdsProtoRoot = pinOldIntrinsicRoot(.object(tdsProtoPtr))
        let tdsCtor = try registerNativeFunction({ vm, _, args in
            let a0 = args.count > 0 ? args[0] : .undefined
            let a1 = args.count > 1 ? args[1] : .undefined
            let m0 = vm.pushTempRoot(a0)
            let m1 = vm.pushTempRoot(a1)
            defer { vm.popTempRoots(to: m0) }
            let decCtor = vm.getGlobal("TextDecoder")
            let dcIdx = vm.pushTempRoot(decCtor)
            let decArgs = [vm.tempRoot(at: m0), vm.tempRoot(at: m1)]
            let decoder = try decArgs.withUnsafeBufferPointer { try vm.constructValue(vm.tempRoot(at: dcIdx), args: $0) }
            let dIdx = vm.pushTempRoot(decoder)
            let encVal = try vm.getPropertyThrowing(vm.tempRoot(at: dIdx), atomId: aEncoding)
            let encStr = vm.readString(encVal) ?? "utf-8"

            let stPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            try wsSet(vm, stIdx, kAux0, vm.tempRoot(at: dIdx))
            try wsSet(vm, stIdx, kAux1, .null)
            try wsSet(vm, stIdx, kAux2, .bool(encStr == "utf-8"))

            let trPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let trIdx = vm.pushTempRoot(.object(trPtr))
            try wsSet(vm, trIdx, aTransform, try wsBind(vm, vm.getOldIntrinsicRoot(decStreamTransformRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, trIdx, aFlush, try wsBind(vm, vm.getOldIntrinsicRoot(decStreamFlushRoot), thisArg: vm.tempRoot(at: stIdx)))
            let ts = try makeTransformStream(vm, transformer: vm.tempRoot(at: trIdx), wStrat: .undefined, rStrat: .undefined)
            let tsIdx = vm.pushTempRoot(ts)

            let objPtr = try vm.allocObjectCell(inlineCap: 6, proto: vm.getOldIntrinsicRoot(tdsProtoRoot).asPtr!)
            let oIdx = vm.pushTempRoot(.object(objPtr))
            try wsSet(vm, oIdx, aEncoding, try vm.getPropertyThrowing(vm.tempRoot(at: dIdx), atomId: aEncoding))
            try wsSet(vm, oIdx, aFatal, try vm.getPropertyThrowing(vm.tempRoot(at: dIdx), atomId: aFatal))
            try wsSet(vm, oIdx, aIgnoreBOM, try vm.getPropertyThrowing(vm.tempRoot(at: dIdx), atomId: aIgnoreBOM))
            try wsSet(vm, oIdx, aReadable, try vm.getPropertyThrowing(vm.tempRoot(at: tsIdx), atomId: aReadable))
            try wsSet(vm, oIdx, aWritable, try vm.getPropertyThrowing(vm.tempRoot(at: tsIdx), atomId: aWritable))
            return vm.tempRoot(at: oIdx)
        }, name: "TextDecoderStream", length: 0, isConstructor: true, prototype: getOldIntrinsicRoot(tdsProtoRoot).asPtr!)
        try defineBuiltin(getOldIntrinsicRoot(tdsProtoRoot), name: "constructor", value: tdsCtor, attrs: .builtinMethod)
        try defineWebTag("TextDecoderStream", on: getOldIntrinsicRoot(tdsProtoRoot))
        try defineBuiltin(.object(globalObject), name: "TextDecoderStream", value: tdsCtor, attrs: .builtinMethod)

        // =========================================================================
        // 6. Internal Fetch Body Stream Helpers (non-enumerable on globalThis)
        // =========================================================================
        let wmCtor = getGlobal("WeakMap")
        let bodyStreamsMap = try constructValue(wmCtor, args: UnsafeBufferPointer(start: nil, count: 0))
        try defineBuiltin(.object(globalObject), name: "__ch_body_streams", value: bodyStreamsMap, attrs: .builtinMethod)

        let isRSFn = try registerNativeFunction({ vm, _, args in
            guard let v = args.first, v.isObject else { return .bool(false) }
            let vIdx = vm.pushTempRoot(v)
            defer { vm.popTempRoots(to: vIdx) }
            let ctrl = wsGet(vm, vIdx, kController)
            if !ctrl.isObject { return .bool(false) }
            // Distinguish ReadableStream (has kDisturbed bool) from WritableStream (has kCloseQueued bool)
            return .bool(wsGet(vm, vIdx, kDisturbed).isBool)
        }, name: "__ch_is_readable_stream", length: 1)
        try defineBuiltin(.object(globalObject), name: "__ch_is_readable_stream", value: isRSFn, attrs: .builtinMethod)

        let isUsedFn = try registerNativeFunction({ vm, _, args in
            guard let s = args.first, s.isObject else { return .bool(false) }
            let sIdx = vm.pushTempRoot(s)
            defer { vm.popTempRoots(to: sIdx) }
            return .bool(vm.isTruthy(wsGet(vm, sIdx, kDisturbed)) || wsGet(vm, sIdx, kReader).isObject)
        }, name: "__ch_stream_is_used", length: 1)
        try defineBuiltin(.object(globalObject), name: "__ch_stream_is_used", value: isUsedFn, attrs: .builtinMethod)

        // Collect all chunks of a ReadableStream into a single Uint8Array (mode: 0=bytes, 1=arrayBuffer, 2=text, 3=json)
        var collectStepRoot = -1
        let collectErrRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let errIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let r = wsGet(vm, stIdx, kAux0)
            let rIdx = vm.pushTempRoot(r)
            if let rel = try? vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aReleaseLock), vm.isCallable(rel) {
                _ = try? vm.call(rel, thisVal: vm.tempRoot(at: rIdx), args: [])
            }
            try wsRejectDeferred(vm, wsGet(vm, stIdx, kAux3), vm.tempRoot(at: errIdx))
            return .undefined
        }, name: "wsCollectErr", length: 1))

        let collectDoneRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            // thisVal = { aux0: reader, aux1: chunksArr, aux2: mode, aux3: deferred }
            let stIdx = vm.pushTempRoot(thisVal)
            let stepIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            do {
                let done = vm.isTruthy(try vm.getPropertyThrowing(vm.tempRoot(at: stepIdx), atomId: aDone))
                if !done {
                    let rawVal = try vm.getPropertyThrowing(vm.tempRoot(at: stepIdx), atomId: aValue)
                    let u8 = try wsToUint8Array(vm, rawVal, allowString: true)
                    let uIdx = vm.pushTempRoot(u8)
                    let arrIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux1))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: uIdx))
                    _ = try vm.call(vm.getOldIntrinsicRoot(collectStepRoot), thisVal: vm.tempRoot(at: stIdx), args: [])
                    return .undefined
                }
                let r = wsGet(vm, stIdx, kAux0)
                let rIdx = vm.pushTempRoot(r)
                let rel = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aReleaseLock)
                _ = try vm.call(rel, thisVal: vm.tempRoot(at: rIdx), args: [])

                let arrIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux1))
                let count = vm.getArrayLikeLength(vm.tempRoot(at: arrIdx))
                var allBytes: [UInt8] = []
                for i in 0..<count {
                    let elem = vm.getIndexedElement(vm.tempRoot(at: arrIdx), index: i)
                    let part = try vm.extractBufferSourceBytes(elem)
                    allBytes.append(contentsOf: part)
                }
                let mode = Int(wsGet(vm, stIdx, kAux2).asNumber ?? 0)
                let result: JSValue
                switch mode {
                case 1: // arrayBuffer
                    result = try allBytes.withUnsafeBufferPointer { try vm.allocArrayBuffer(copying: $0) }
                case 2: // text
                    result = try vm.allocString(String(decoding: allBytes, as: UTF8.self))
                case 3: // json
                    let strVal = try vm.allocString(String(decoding: allBytes, as: UTF8.self))
                    let sIdx = vm.pushTempRoot(strVal)
                    let jsonObj = vm.getGlobal("JSON")
                    let parseFn = vm.getProperty(jsonObj, atomId: vm.internAtom("parse"))
                    result = try vm.call(parseFn, thisVal: jsonObj, args: [vm.tempRoot(at: sIdx)])
                default: // bytes (Uint8Array)
                    result = try allBytes.withUnsafeBufferPointer { try vm.allocTypedArray(copying: $0).typedArray }
                }
                try wsResolveDeferred(vm, wsGet(vm, stIdx, kAux3), result)
            } catch {
                let jsErr = try vm.errorToJSValue(error)
                _ = try vm.call(vm.getOldIntrinsicRoot(collectErrRoot), thisVal: vm.tempRoot(at: stIdx), args: [jsErr])
            }
            return .undefined
        }, name: "wsCollectDone", length: 1))

        collectStepRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            let rIdx = vm.pushTempRoot(wsGet(vm, stIdx, kAux0))
            let readFn = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: aRead)
            let p = try vm.call(readFn, thisVal: vm.tempRoot(at: rIdx), args: [])
            let pIdx = vm.pushTempRoot(p)
            let ok = try wsBind(vm, vm.getOldIntrinsicRoot(collectDoneRoot), thisArg: vm.tempRoot(at: stIdx))
            let okIdx = vm.pushTempRoot(ok)
            let err = try wsBind(vm, vm.getOldIntrinsicRoot(collectErrRoot), thisArg: vm.tempRoot(at: stIdx))
            _ = try wsThen(vm, vm.tempRoot(at: pIdx), onF: vm.tempRoot(at: okIdx), onR: err)
            return .undefined
        }, name: "wsCollectStep", length: 0))

        func startCollect(_ vm: JSVM, streamVal: JSValue, mode: Int) throws -> JSValue {
            let sIdx = vm.pushTempRoot(streamVal)
            defer { vm.popTempRoots(to: sIdx) }
            if wsGet(vm, sIdx, kReader).isObject {
                return try wsPromiseReject(vm, try vm.makeError(name: "TypeError", message: "Body stream is locked"))
            }
            let reader = try makeReader(vm, streamIdx: sIdx)
            let rIdx = vm.pushTempRoot(reader)
            let stPtr = try vm.allocObjectCell(inlineCap: 6, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            let chunks = try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let chArrIdx = vm.pushTempRoot(chunks)
            let def = try wsMakeDeferred(vm)
            let dIdx = vm.pushTempRoot(def)
            try wsSet(vm, stIdx, kAux0, vm.tempRoot(at: rIdx))
            try wsSet(vm, stIdx, kAux1, vm.tempRoot(at: chArrIdx))
            try wsSet(vm, stIdx, kAux2, .number(Double(mode)))
            try wsSet(vm, stIdx, kAux3, vm.tempRoot(at: dIdx))
            _ = try vm.call(vm.getOldIntrinsicRoot(collectStepRoot), thisVal: vm.tempRoot(at: stIdx), args: [])
            return wsGet(vm, dIdx, kDefP)
        }

        try defineBuiltin(.object(globalObject), name: "__ch_stream_collect_bytes", value: try registerNativeFunction({ vm, _, args in
            try startCollect(vm, streamVal: args.first ?? .undefined, mode: 0)
        }, name: "__ch_stream_collect_bytes", length: 1), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "__ch_stream_read_array_buffer", value: try registerNativeFunction({ vm, _, args in
            try startCollect(vm, streamVal: args.first ?? .undefined, mode: 1)
        }, name: "__ch_stream_read_array_buffer", length: 1), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "__ch_stream_read_text", value: try registerNativeFunction({ vm, _, args in
            try startCollect(vm, streamVal: args.first ?? .undefined, mode: 2)
        }, name: "__ch_stream_read_text", length: 1), attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "__ch_stream_read_json", value: try registerNativeFunction({ vm, _, args in
            try startCollect(vm, streamVal: args.first ?? .undefined, mode: 3)
        }, name: "__ch_stream_read_json", length: 1), attrs: .builtinMethod)

        // __ch_stream_from_bytes(u8)
        let bytesPullRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let cIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            if !vm.isTruthy(wsGet(vm, stIdx, kAux1)) {
                try wsSet(vm, stIdx, kAux1, .bool(true))
                let u8 = wsGet(vm, stIdx, kAux0)
                if u8.isObject {
                    let uIdx = vm.pushTempRoot(u8)
                    let bl = (try? vm.getPropertyThrowing(vm.tempRoot(at: uIdx), atomId: aByteLength).asNumber) ?? 0
                    if bl > 0 {
                        try rsEnqueue(vm, ctrlIdx: cIdx, chunk: vm.tempRoot(at: uIdx))
                    }
                }
                try rsCloseController(vm, ctrlIdx: cIdx)
            }
            return .undefined
        }, name: "pull", length: 1))

        try defineBuiltin(.object(globalObject), name: "__ch_stream_from_bytes", value: try registerNativeFunction({ vm, _, args in
            let uIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: uIdx) }
            let stPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            try wsSet(vm, stIdx, kAux0, vm.tempRoot(at: uIdx))
            try wsSet(vm, stIdx, kAux1, .bool(false))
            let srcPtr = try vm.allocObjectCell(inlineCap: 2, proto: vm.objectProto)
            let srcIdx = vm.pushTempRoot(.object(srcPtr))
            try wsSet(vm, srcIdx, aPull, try wsBind(vm, vm.getOldIntrinsicRoot(bytesPullRoot), thisArg: vm.tempRoot(at: stIdx)))
            return try makeReadableStream(vm, source: vm.tempRoot(at: srcIdx), strategy: .undefined)
        }, name: "__ch_stream_from_bytes", length: 1), attrs: .builtinMethod)

        // __ch_stream_create_push_task(cancelFn, taskId) -> { stream, enqueue, close, error }
        let pushStartRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            try wsSet(vm, stIdx, kAux0, args.first ?? .undefined)
            return .undefined
        }, name: "start", length: 1))

        let pushCancelRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            let fn = wsGet(vm, stIdx, kAux1)
            if vm.isCallable(fn) {
                let fIdx = vm.pushTempRoot(fn)
                _ = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [wsGet(vm, stIdx, kAux2)])
            }
            return .undefined
        }, name: "cancel", length: 1))

        let pushEnqueueRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let chIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let cVal = wsGet(vm, stIdx, kAux0)
            guard cVal.isObject else { return .undefined }
            let cIdx = vm.pushTempRoot(cVal)
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            if (wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN) == STATE_OPEN && !vm.isTruthy(wsGet(vm, cIdx, kCloseReq)) {
                try rsEnqueue(vm, ctrlIdx: cIdx, chunk: vm.tempRoot(at: chIdx))
            }
            return .undefined
        }, name: "enqueue", length: 1))

        let pushCloseRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, _ in
            let stIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: stIdx) }
            let cVal = wsGet(vm, stIdx, kAux0)
            guard cVal.isObject else { return .undefined }
            let cIdx = vm.pushTempRoot(cVal)
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            if (wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN) == STATE_OPEN && !vm.isTruthy(wsGet(vm, cIdx, kCloseReq)) {
                try rsCloseController(vm, ctrlIdx: cIdx)
            }
            return .undefined
        }, name: "close", length: 0))

        let pushErrorRoot = pinOldIntrinsicRoot(try registerNativeFunction({ vm, thisVal, args in
            let stIdx = vm.pushTempRoot(thisVal)
            let eIdx = vm.pushTempRoot(args.first ?? .undefined)
            defer { vm.popTempRoots(to: stIdx) }
            let cVal = wsGet(vm, stIdx, kAux0)
            guard cVal.isObject else { return .undefined }
            let cIdx = vm.pushTempRoot(cVal)
            let sIdx = vm.pushTempRoot(wsGet(vm, cIdx, kStream))
            if (wsGet(vm, sIdx, kState).asNumber ?? STATE_OPEN) == STATE_OPEN {
                try rsErrorStream(vm, streamIdx: sIdx, err: vm.tempRoot(at: eIdx))
            }
            return .undefined
        }, name: "error", length: 1))

        try defineBuiltin(.object(globalObject), name: "__ch_stream_create_push_task", value: try registerNativeFunction({ vm, _, args in
            let fnIdx = vm.pushTempRoot(args.first ?? .undefined)
            let idIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: fnIdx) }
            let stPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let stIdx = vm.pushTempRoot(.object(stPtr))
            try wsSet(vm, stIdx, kAux0, .null)
            try wsSet(vm, stIdx, kAux1, vm.tempRoot(at: fnIdx))
            try wsSet(vm, stIdx, kAux2, vm.tempRoot(at: idIdx))

            let srcPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let srcIdx = vm.pushTempRoot(.object(srcPtr))
            try wsSet(vm, srcIdx, aStart, try wsBind(vm, vm.getOldIntrinsicRoot(pushStartRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, srcIdx, aCancel, try wsBind(vm, vm.getOldIntrinsicRoot(pushCancelRoot), thisArg: vm.tempRoot(at: stIdx)))
            let stream = try makeReadableStream(vm, source: vm.tempRoot(at: srcIdx), strategy: .undefined)
            let sIdx = vm.pushTempRoot(stream)

            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let oIdx = vm.pushTempRoot(.object(outPtr))
            try wsSet(vm, oIdx, aStream, vm.tempRoot(at: sIdx))
            try wsSet(vm, oIdx, aEnqueue, try wsBind(vm, vm.getOldIntrinsicRoot(pushEnqueueRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, oIdx, aClose, try wsBind(vm, vm.getOldIntrinsicRoot(pushCloseRoot), thisArg: vm.tempRoot(at: stIdx)))
            try wsSet(vm, oIdx, aError, try wsBind(vm, vm.getOldIntrinsicRoot(pushErrorRoot), thisArg: vm.tempRoot(at: stIdx)))
            return vm.tempRoot(at: oIdx)
        }, name: "__ch_stream_create_push_task", length: 2), attrs: .builtinMethod)
    }

    /// The state of a stream for `util.inspect`.
    func inspectedStream(_ value: JSValue) -> InspectedWebObject? {
        func field(_ name: String) -> JSValue { internalProperty(value, atom: internAtom("\(JSVM.internalPrefix)ws_\(name)")) ?? .undefined }
        guard field("ctrl").isObject, let code = field("state").asNumber else { return nil }
        if field("dist").isBool { return .readableStream(isLocked: field("reader").isObject, state: ["readable", "closed", "errored"][Int(code)]) }
        return .writableStream(isLocked: field("writer").isObject, state: ["writable", "closed", "errored"][Int(code)])
    }

    /// Converts a Swift `Error` thrown inside a host helper into a catchable JS Error object.
    private func errorToJSValue(_ error: Error) throws -> JSValue {
        if hasPendingJSException {
            hasPendingJSException = false
            let exc = JSValue(raw: statePtr.pointee.exception)
            statePtr.pointee.exception = CH_ETAG_UNDEFINED
            return exc
        }
        if case VMError.jsException(let msg) = error {
            return try makeErrorFromExceptionMessage(msg)
        }
        return try makeError(name: "Error", message: "\(error)")
    }
}
