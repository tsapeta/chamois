import CChamoisABI
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Foundation

private enum PreparedBacking {
    case bytecode(BytecodeModule)
    case mapped(MappedBytecodeImage)
}

private final class PreparedScriptBox {
    let backing: PreparedBacking
    let sourceURL: String
    var cachedVmId: UInt32 = 0
    var cachedLoaded: LoadedModule?

    init(backing: PreparedBacking, sourceURL: String) {
        self.backing = backing
        self.sourceURL = sourceURL
    }
}

@inline(__always)
private func unwrapVM(_ ptr: UnsafeMutableRawPointer?) -> JSVM {
    Unmanaged<JSVM>.fromOpaque(ptr!).takeUnretainedValue()
}

@inline(__always)
private func decodeUTF8String(_ ptr: UnsafePointer<UInt8>?, _ len: Int) -> String {
    guard len > 0, let ptr else { return "" }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
}

/// A script buffer holds JavaScript source or a `.chbc` bytecode file (BytecodeFile.swift), which a
/// build step makes with `chamoisc`. `.chbc` v2 files stay zero-copy in place by retaining
/// `bufferOwner` inside `MappedBytecodeImage`; ownership of `bufferOwner` is always consumed and
/// released exactly once (on error, immediately for v1/unaligned buffers, or on image `deinit`).
private func prepareScriptBacking(
    _ ptr: UnsafePointer<UInt8>?,
    _ len: Int,
    moduleName: String,
    bufferOwner: UnsafeMutableRawPointer?,
    bufferRelease: ChJsiReleaseFn?,
    verifyChecksum: Bool
) throws -> PreparedBacking {
    var ownershipTransferred = false
    defer {
        if !ownershipTransferred, let owner = bufferOwner, let rel = bufferRelease {
            rel(owner)
        }
    }
    if let ptr, len > 0 {
        let bytes = UnsafeRawBufferPointer(start: ptr, count: len)
        if BytecodeModule.isSerialized(bytes) {
            if BytecodeModule.serializedVersion(bytes) == BytecodeModule.fileVersion {
                if let owner = bufferOwner, let rel = bufferRelease {
                    ownershipTransferred = true
                    let image = try MappedBytecodeImage(
                        pinnedBase: ptr,
                        count: len,
                        verifyChecksum: verifyChecksum,
                        release: { rel(owner) }
                    )
                    return .mapped(image)
                }
                let image = try MappedBytecodeImage(copying: bytes, verifyChecksum: verifyChecksum)
                return .mapped(image)
            }
            return .bytecode(try BytecodeModule(serialized: bytes))
        }
    }
    return .bytecode(try JSCompiler.compile(decodeUTF8String(ptr, len), moduleName: moduleName))
}

private func loadPreparedBacking(_ backing: PreparedBacking, into vm: JSVM, sourceURL: String) throws -> LoadedModule {
    switch backing {
    case .mapped(let image):
        return try vm.loadMappedModule(image, sourceURL: sourceURL)
    case .bytecode(let module):
        return try vm.loadModule(module, sourceURL: sourceURL)
    }
}

@inline(__always)
private func decodeCStringLen(_ ptr: UnsafePointer<CChar>?, _ len: Int) -> String {
    guard len > 0, let ptr else { return "" }
    return ptr.withMemoryRebound(to: UInt8.self, capacity: len) { u8 in
        String(decoding: UnsafeBufferPointer(start: u8, count: len), as: UTF8.self)
    }
}

@_cdecl("chamois_jsi_compile_bytecode")
public func chamoisJsiCompileBytecode(
    _ src: UnsafePointer<UInt8>?,
    _ len: Int,
    _ moduleName: UnsafePointer<CChar>?,
    _ outBytes: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
    _ outLen: UnsafeMutablePointer<Int>?
) -> Int32 {
    func give(_ bytes: [UInt8]) {
        let buf = malloc(max(bytes.count, 1))!.assumingMemoryBound(to: UInt8.self)
        bytes.withUnsafeBufferPointer { buf.update(from: $0.baseAddress!, count: bytes.count) }
        outBytes?.pointee = buf
        outLen?.pointee = bytes.count
    }
    let name = moduleName.map { String(cString: $0) } ?? "<main>"
    do {
        give(try JSCompiler.compile(decodeUTF8String(src, len), moduleName: name).serialized())
        return 1
    } catch {
        give(Array(String(describing: error).utf8) + [0])
        return 0
    }
}

@_cdecl("chamois_jsi_get_bridge_ops")
public func chamoisJsiGetBridgeOps(_ outOps: UnsafeMutablePointer<ChJsiBridgeOps>?) {
    guard let outOps else { return }
    var ops = ChJsiBridgeOps()

    // MARK: Lifecycle & GC

    ops.vmCreate = { configPtr in
        let cfg = configPtr?.pointee ?? ChJsiRuntimeConfig()
        let nursery = cfg.nurseryBytes > 0 ? cfg.nurseryBytes : 4 * 1024 * 1024
        let oldSpace = cfg.oldSemiSpaceBytes > 0 ? cfg.oldSemiSpaceBytes : 64 * 1024 * 1024
        let mode = VMThreadSafetyMode(rawValue: cfg.threadSafetyMode) ?? .unchecked
        let vmConfig = JSVMConfiguration(
            threadSafety: mode,
            validateForeignValues: cfg.validateForeignValues != 0,
            skipBytecodeChecksum: cfg.skipBytecodeChecksum != 0
        )
        let vm = JSVM(
            nurseryBytes: nursery,
            oldSemiSpaceBytes: oldSpace,
            configuration: vmConfig
        )
        // Install globalThis.eval using ChamoisCompile (kept out of core ChamoisVM for modularity)
        if let evalFn = try? vm.registerNativeFunction({ innerVm, _, args in
            guard let first = args.first else { return .undefined }
            guard let code = innerVm.readString(first) else { return first }
            let bc: BytecodeModule
            do {
                bc = try JSCompiler.compile(code, moduleName: "<eval>")
            } catch {
                throw VMError.jsException("SyntaxError: \(error)")
            }
            let loaded = try innerVm.loadModule(bc, sourceURL: "<eval>")
            return try innerVm.run(loaded)
        }, name: "eval", length: 1) {
            try? vm.defineBuiltin(.object(vm.globalObject), name: "eval", value: evalFn, attrs: .builtinMethod)
        }
        if cfg.gcStress != 0 {
            vm.heap.gcStress = true
        }
        return Unmanaged.passRetained(vm).toOpaque()
    }

    ops.vmDestroy = { swiftVm in
        guard let swiftVm else { return }
        Unmanaged<JSVM>.fromOpaque(swiftVm).release()
    }

    ops.vmGetState = { swiftVm in
        unwrapVM(swiftVm).statePtr
    }

    ops.collectMinor = { swiftVm in
        let vm = unwrapVM(swiftVm)
        do {
            try vm.collectMinorGC()
            return CH_DISPATCH_OK
        } catch {
            return CH_DISPATCH_OOM
        }
    }

    ops.collectMajor = { swiftVm in
        let vm = unwrapVM(swiftVm)
        do {
            try vm.collectMajorGC()
            return CH_DISPATCH_OK
        } catch {
            return CH_DISPATCH_OOM
        }
    }

    ops.getHeapInfo = { swiftVm, outInfo in
        guard let outInfo else { return }
        outInfo.pointee = unwrapVM(swiftVm).jsiHeapInfo()
    }

    ops.setExternalMemoryPressure = { swiftVm, bytes in
        unwrapVM(swiftVm).setExternalMemoryPressure(Int(bytes))
    }

    // MARK: Compilation, evaluation, microtasks

    ops.compileScript = { swiftVm, utf8, len, sourceUrl, sourceUrlLen, bufferOwner, bufferRelease, outPrepared in
        let vm = unwrapVM(swiftVm)
        let url = decodeCStringLen(sourceUrl, Int(sourceUrlLen))
        do {
            let backing = try prepareScriptBacking(
                utf8,
                Int(len),
                moduleName: url.isEmpty ? "<main>" : url,
                bufferOwner: bufferOwner,
                bufferRelease: bufferRelease,
                verifyChecksum: !vm.configuration.skipBytecodeChecksum
            )
            let box = PreparedScriptBox(backing: backing, sourceURL: url)
            outPrepared?.pointee = Unmanaged.passRetained(box).toOpaque()
            return CH_DISPATCH_OK
        } catch {
            vm.jsiSetSyntaxError(String(describing: error))
            return CH_DISPATCH_THROW
        }
    }

    ops.freePreparedScript = { prepared in
        guard let prepared else { return }
        Unmanaged<PreparedScriptBox>.fromOpaque(prepared).release()
    }

    ops.evalScript = { swiftVm, utf8, len, sourceUrl, sourceUrlLen, bufferOwner, bufferRelease, outVal in
        let vm = unwrapVM(swiftVm)
        let url = decodeCStringLen(sourceUrl, Int(sourceUrlLen))
        do {
            let backing = try prepareScriptBacking(
                utf8,
                Int(len),
                moduleName: url.isEmpty ? "<main>" : url,
                bufferOwner: bufferOwner,
                bufferRelease: bufferRelease,
                verifyChecksum: !vm.configuration.skipBytecodeChecksum
            )
            let loaded = try loadPreparedBacking(backing, into: vm, sourceURL: url)
            let (st, res) = vm.jsiRunLoadedModule(loaded)
            outVal?.pointee = res.raw
            return st
        } catch {
            vm.jsiSetSyntaxError(String(describing: error))
            outVal?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
    }

    ops.evalPrepared = { swiftVm, prepared, outVal in
        guard let prepared else {
            outVal?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let vm = unwrapVM(swiftVm)
        let box = Unmanaged<PreparedScriptBox>.fromOpaque(prepared).takeUnretainedValue()
        let loaded: LoadedModule
        if box.cachedVmId == vm.vmId, let cached = box.cachedLoaded {
            loaded = cached
        } else {
            do {
                let l = try loadPreparedBacking(box.backing, into: vm, sourceURL: box.sourceURL)
                box.cachedVmId = vm.vmId
                box.cachedLoaded = l
                loaded = l
            } catch {
                vm.jsiSetSyntaxError(String(describing: error))
                outVal?.pointee = CH_ETAG_UNDEFINED
                return CH_DISPATCH_THROW
            }
        }
        let (st, res) = vm.jsiRunLoadedModule(loaded)
        outVal?.pointee = res.raw
        return st
    }

    ops.queueMicrotask = { swiftVm, fnRaw in
        unwrapVM(swiftVm).queueMicrotask(JSValue(raw: fnRaw))
    }

    ops.drainMicrotasks = { swiftVm, maxTasks, outDone in
        let (st, done) = unwrapVM(swiftVm).jsiDrainMicrotasks(maxTasks: Int(maxTasks))
        outDone?.pointee = done ? 1 : 0
        return st
    }

    // MARK: Atoms / PropNameID

    ops.internAtomUtf8 = { swiftVm, bytes, len in
        unwrapVM(swiftVm).jsiInternAtom(utf8: UnsafeBufferPointer(start: bytes, count: Int(len)))
    }

    ops.internAtomUtf16 = { swiftVm, units, len in
        unwrapVM(swiftVm).jsiInternAtom(utf16: UnsafeBufferPointer(start: units, count: Int(len)))
    }

    ops.internAtomFromString = { swiftVm, strRaw in
        unwrapVM(swiftVm).jsiInternAtom(fromString: JSValue(raw: strRaw))
    }

    ops.internAtomFromSymbol = { swiftVm, symRaw in
        unwrapVM(swiftVm).jsiInternAtom(fromSymbol: JSValue(raw: symRaw))
    }

    ops.readAtomUtf8 = { swiftVm, atomId, ctx, sink in
        guard let sink else { return CH_DISPATCH_OK }
        var s = unwrapVM(swiftVm).jsiReadAtomUTF8(atomId)
        s.withUTF8 { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
        return CH_DISPATCH_OK
    }

    ops.readAtomUtf16 = { swiftVm, atomId, ctx, sink in
        guard let sink else { return CH_DISPATCH_OK }
        let units = unwrapVM(swiftVm).jsiReadAtomUTF16(atomId)
        units.withUnsafeBufferPointer { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
        return CH_DISPATCH_OK
    }

    // MARK: Strings, Symbols, BigInts, JSON

    ops.allocStringUtf8 = { swiftVm, bytes, len, outVal in
        let (st, val) = unwrapVM(swiftVm).jsiAllocStringUTF8(UnsafeBufferPointer(start: bytes, count: Int(len)))
        outVal?.pointee = val.raw
        return st
    }

    ops.allocStringUtf16 = { swiftVm, units, len, outVal in
        let (st, val) = unwrapVM(swiftVm).jsiAllocStringUTF16(units, count: Int(len))
        outVal?.pointee = val.raw
        return st
    }

    ops.readStringUtf16 = { swiftVm, strRaw, ctx, sink in
        guard let sink else { return CH_DISPATCH_OK }
        let units = unwrapVM(swiftVm).readStringUTF16(JSValue(raw: strRaw))
        units.withUnsafeBufferPointer { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
        return CH_DISPATCH_OK
    }

    ops.symbolToString = { swiftVm, symRaw, ctx, sink in
        guard let sink else { return CH_DISPATCH_OK }
        var s = unwrapVM(swiftVm).jsiSymbolToString(JSValue(raw: symRaw))
        s.withUTF8 { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
        return CH_DISPATCH_OK
    }

    ops.allocBigIntI64 = { swiftVm, val, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiAllocBigInt(int64: val)
        outVal?.pointee = res.raw
        return st
    }

    ops.allocBigIntU64 = { swiftVm, val, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiAllocBigInt(uint64: val)
        outVal?.pointee = res.raw
        return st
    }

    ops.bigIntIsI64 = { swiftVm, biRaw in
        unwrapVM(swiftVm).bigIntIsInt64(JSValue(raw: biRaw)) ? 1 : 0
    }

    ops.bigIntIsU64 = { swiftVm, biRaw in
        unwrapVM(swiftVm).bigIntIsUInt64(JSValue(raw: biRaw)) ? 1 : 0
    }

    ops.bigIntTruncateU64 = { swiftVm, biRaw in
        unwrapVM(swiftVm).bigIntToUInt64Truncating(JSValue(raw: biRaw))
    }

    ops.bigIntToString = { swiftVm, biRaw, radix, outStrRaw in
        let (st, res) = unwrapVM(swiftVm).jsiBigIntToString(JSValue(raw: biRaw), radix: radix)
        outStrRaw?.pointee = res.raw
        return st
    }

    ops.bigIntEquals = { swiftVm, aRaw, bRaw in
        unwrapVM(swiftVm).bigIntEquals(JSValue(raw: aRaw), JSValue(raw: bRaw)) ? 1 : 0
    }

    ops.jsonParseUtf8 = { swiftVm, bytes, len, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiJsonParse(utf8: UnsafeBufferPointer(start: bytes, count: Int(len)))
        outVal?.pointee = res.raw
        return st
    }

    // MARK: Objects, prototypes, HostObject, NativeState, WeakObject

    ops.getGlobal = { swiftVm in
        JSValue.object(unwrapVM(swiftVm).globalObject).raw
    }

    ops.allocObject = { swiftVm, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiAllocObject()
        outVal?.pointee = res.raw
        return st
    }

    ops.allocObjectWithProto = { swiftVm, protoRaw, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiAllocObjectWithProto(JSValue(raw: protoRaw))
        outVal?.pointee = res.raw
        return st
    }

    ops.allocHostObject = { swiftVm, ctx, getFn, setFn, keysFn, releaseFn, outVal in
        guard let ctx, let getFn, let setFn, let keysFn, let releaseFn else {
            outVal?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let (st, res) = unwrapVM(swiftVm).jsiAllocHostObject(
            context: ctx,
            get: unsafeBitCast(getFn, to: JsiHostObjectGetFn.self),
            set: unsafeBitCast(setFn, to: JsiHostObjectSetFn.self),
            keys: unsafeBitCast(keysFn, to: JsiHostObjectKeysFn.self),
            release: unsafeBitCast(releaseFn, to: JsiHostObjectReleaseFn.self)
        )
        outVal?.pointee = res.raw
        return st
    }

    ops.getHostObjectCtx = { swiftVm, objRaw in
        unwrapVM(swiftVm).getJsiHostObjectContext(JSValue(raw: objRaw))
    }

    ops.hasNativeState = { swiftVm, objRaw in
        unwrapVM(swiftVm).hasNativeState(JSValue(raw: objRaw)) ? 1 : 0
    }

    ops.getNativeStateCtx = { swiftVm, objRaw in
        unwrapVM(swiftVm).getNativeStateContext(JSValue(raw: objRaw))
    }

    ops.setNativeState = { swiftVm, objRaw, ctx, releaseFn in
        let rel: JsiNativeStateReleaseFn? = releaseFn.map { unsafeBitCast($0, to: JsiNativeStateReleaseFn.self) }
        return unwrapVM(swiftVm).jsiSetNativeState(JSValue(raw: objRaw), context: ctx, release: rel)
    }

    ops.setPrototypeOf = { swiftVm, objRaw, protoRaw in
        unwrapVM(swiftVm).jsiSetPrototypeOf(JSValue(raw: objRaw), JSValue(raw: protoRaw))
    }

    ops.getPrototypeOf = { swiftVm, objRaw, outProtoRaw in
        let (st, res) = unwrapVM(swiftVm).jsiGetPrototypeOf(JSValue(raw: objRaw))
        outProtoRaw?.pointee = res.raw
        return st
    }

    ops.getPropAtom = { swiftVm, objRaw, atomId, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiGetProperty(JSValue(raw: objRaw), atomId: atomId)
        outVal?.pointee = res.raw
        return st
    }

    ops.getPropVal = { swiftVm, objRaw, nameRaw, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiGetProperty(JSValue(raw: objRaw), nameVal: JSValue(raw: nameRaw))
        outVal?.pointee = res.raw
        return st
    }

    ops.hasPropAtom = { swiftVm, objRaw, atomId, outHas in
        let (st, has) = unwrapVM(swiftVm).jsiHasProperty(JSValue(raw: objRaw), atomId: atomId)
        outHas?.pointee = has ? 1 : 0
        return st
    }

    ops.hasPropVal = { swiftVm, objRaw, nameRaw, outHas in
        let (st, has) = unwrapVM(swiftVm).jsiHasProperty(JSValue(raw: objRaw), nameVal: JSValue(raw: nameRaw))
        outHas?.pointee = has ? 1 : 0
        return st
    }

    ops.setPropAtom = { swiftVm, objRaw, atomId, valRaw in
        unwrapVM(swiftVm).jsiSetProperty(JSValue(raw: objRaw), atomId: atomId, value: JSValue(raw: valRaw))
    }

    ops.setPropVal = { swiftVm, objRaw, nameRaw, valRaw in
        unwrapVM(swiftVm).jsiSetProperty(JSValue(raw: objRaw), nameVal: JSValue(raw: nameRaw), value: JSValue(raw: valRaw))
    }

    ops.deletePropAtom = { swiftVm, objRaw, atomId in
        unwrapVM(swiftVm).jsiDeleteProperty(JSValue(raw: objRaw), atomId: atomId)
    }

    ops.deletePropVal = { swiftVm, objRaw, nameRaw in
        unwrapVM(swiftVm).jsiDeleteProperty(JSValue(raw: objRaw), nameVal: JSValue(raw: nameRaw))
    }

    ops.getPropertyNames = { swiftVm, objRaw, outArrRaw in
        let (st, res) = unwrapVM(swiftVm).jsiGetPropertyNames(JSValue(raw: objRaw))
        outArrRaw?.pointee = res.raw
        return st
    }

    ops.lookupShapeSlot = { swiftVm, shapeId, atomId, outWritable in
        let (slot, writable) = unwrapVM(swiftVm).jsiLookupShapeSlot(shapeId: shapeId, atomId: atomId)
        outWritable?.pointee = writable ? 1 : 0
        return slot
    }

    ops.readShapeEnumerableKeys = { swiftVm, shapeId, ctx, sink in
        guard let sink else { return }
        let atoms = unwrapVM(swiftVm).jsiReadShapeEnumerableKeys(shapeId: shapeId)
        atoms.withUnsafeBufferPointer { buf in
            sink(ctx, buf.baseAddress, buf.count)
        }
    }

    ops.allocWeakObject = { swiftVm, objRaw in
        let handle = unwrapVM(swiftVm).allocWeakObject(JSValue(raw: objRaw))
        return UInt64(handle.slot) | (UInt64(handle.generation) << 32)
    }

    ops.lockWeakObject = { swiftVm, packed in
        let handle = WeakObjectHandle(slot: UInt32(truncatingIfNeeded: packed), generation: UInt32(packed >> 32))
        return unwrapVM(swiftVm).lockWeakObject(handle).raw
    }

    ops.releaseWeakObject = { swiftVm, packed in
        let handle = WeakObjectHandle(slot: UInt32(truncatingIfNeeded: packed), generation: UInt32(packed >> 32))
        unwrapVM(swiftVm).releaseWeakObject(handle)
    }

    // MARK: Arrays, ArrayBuffer, TypedArray

    ops.isArray = { swiftVm, objRaw in
        unwrapVM(swiftVm).jsiIsArray(JSValue(raw: objRaw)) ? 1 : 0
    }

    ops.allocArray = { swiftVm, length, outArrRaw in
        let (st, res) = unwrapVM(swiftVm).jsiAllocArray(length: Int(length))
        outArrRaw?.pointee = res.raw
        return st
    }

    ops.arraySize = { swiftVm, arrRaw, outLen in
        let (st, len) = unwrapVM(swiftVm).jsiArraySize(JSValue(raw: arrRaw))
        outLen?.pointee = size_t(len)
        return st
    }

    ops.arrayGetIndex = { swiftVm, arrRaw, index, outVal in
        let (st, res) = unwrapVM(swiftVm).jsiArrayGetIndex(JSValue(raw: arrRaw), index: Int(index))
        outVal?.pointee = res.raw
        return st
    }

    ops.arraySetIndex = { swiftVm, arrRaw, index, valRaw in
        unwrapVM(swiftVm).jsiArraySetIndex(JSValue(raw: arrRaw), index: Int(index), value: JSValue(raw: valRaw))
    }

    ops.arrayPushMany = { swiftVm, arrRaw, elems, count, outNewLen in
        let buf = UnsafeBufferPointer(start: elems, count: Int(count))
        let (st, newLen) = unwrapVM(swiftVm).jsiArrayPushMany(JSValue(raw: arrRaw), elements: buf)
        outNewLen?.pointee = size_t(newLen)
        return st
    }

    ops.allocExternalArrayBuffer = { swiftVm, data, byteLength, owner, deallocFn, outAbRaw in
        guard let owner, let deallocFn else {
            outAbRaw?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let dealloc = unsafeBitCast(deallocFn, to: (@convention(c) (UnsafeMutableRawPointer) -> Void).self)
        let (st, res) = unwrapVM(swiftVm).jsiAllocExternalArrayBuffer(
            data: data,
            byteLength: Int(byteLength),
            owner: owner,
            dealloc: dealloc
        )
        outAbRaw?.pointee = res.raw
        return st
    }

    ops.tryGetExternalBufferOwner = { swiftVm, abRaw in
        unwrapVM(swiftVm).tryGetExternalBufferOwner(JSValue(raw: abRaw))
    }

    ops.allocUint8Array = { swiftVm, length, outTaRaw in
        let (st, res) = unwrapVM(swiftVm).jsiAllocUint8Array(length: Int(length))
        outTaRaw?.pointee = res.raw
        return st
    }

    ops.allocUint8ArrayFromBuffer = { swiftVm, abRaw, byteOffset, length, outTaRaw in
        let (st, res) = unwrapVM(swiftVm).jsiAllocUint8Array(
            buffer: JSValue(raw: abRaw),
            byteOffset: Int(byteOffset),
            length: Int(length)
        )
        outTaRaw?.pointee = res.raw
        return st
    }

    // MARK: Functions, HostFunction, Call, Construct, InstanceOf, Errors

    ops.isFunction = { swiftVm, objRaw in
        unwrapVM(swiftVm).jsiIsFunction(JSValue(raw: objRaw)) ? 1 : 0
    }

    ops.allocHostFunction = { swiftVm, nameAtomId, paramCount, ctx, callFn, releaseFn, outFnRaw in
        guard let ctx, let callFn, let releaseFn else {
            outFnRaw?.pointee = CH_ETAG_UNDEFINED
            return CH_DISPATCH_THROW
        }
        let (st, res) = unwrapVM(swiftVm).jsiAllocHostFunction(
            nameAtomId: nameAtomId,
            paramCount: Int(paramCount),
            context: ctx,
            call: unsafeBitCast(callFn, to: JsiHostFunctionCallFn.self),
            release: unsafeBitCast(releaseFn, to: JsiHostFunctionReleaseFn.self)
        )
        outFnRaw?.pointee = res.raw
        return st
    }

    ops.getHostFunctionCtx = { swiftVm, fnRaw in
        unwrapVM(swiftVm).getJsiHostFunctionContext(JSValue(raw: fnRaw))
    }

    ops.call = { swiftVm, fnRaw, thisRaw, args, argc, outVal in
        let buf = UnsafeBufferPointer(start: args, count: Int(argc))
        let (st, res) = unwrapVM(swiftVm).jsiCall(
            JSValue(raw: fnRaw),
            thisVal: JSValue(raw: thisRaw),
            args: buf
        )
        outVal?.pointee = res.raw
        return st
    }

    ops.callAsConstructor = { swiftVm, fnRaw, args, argc, outVal in
        let buf = UnsafeBufferPointer(start: args, count: Int(argc))
        let (st, res) = unwrapVM(swiftVm).jsiConstruct(JSValue(raw: fnRaw), args: buf)
        outVal?.pointee = res.raw
        return st
    }

    ops.instanceOf = { swiftVm, objRaw, ctorRaw, outResult in
        let (st, res) = unwrapVM(swiftVm).jsiInstanceOf(JSValue(raw: objRaw), JSValue(raw: ctorRaw))
        outResult?.pointee = res ? 1 : 0
        return st
    }

    ops.createError = { swiftVm, kind, msgStrRaw, outErrRaw in
        let (st, res) = unwrapVM(swiftVm).jsiCreateError(kind: kind, messageVal: JSValue(raw: msgStrRaw))
        outErrRaw?.pointee = res.raw
        return st
    }

    ops.createErrorFromUtf8 = { swiftVm, kind, msg, len, outErrRaw in
        let buf = UnsafeBufferPointer(start: msg, count: Int(len))
        let (st, res) = unwrapVM(swiftVm).jsiCreateError(kind: kind, utf8: buf)
        outErrRaw?.pointee = res.raw
        return st
    }

    outOps.pointee = ops
}
