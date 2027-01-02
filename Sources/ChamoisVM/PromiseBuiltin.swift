import CChamoisABI
import ChamoisCore

/// Immutable per-realm Promise metadata shared across all Promise built-in closures,
/// forks, checkpoints, and `.chsnap` snapshot restores.
final class PromiseRealmContext {
    let isMainRealm: Bool
    let stateAtom: UInt32
    let resultAtom: UInt32
    let reactionsAtom: UInt32
    let atomS: UInt32
    let atomV: UInt32
    let atomF: UInt32
    let atomR: UInt32
    let atomChild: UInt32
    let atomP: UInt32
    let atomDone: UInt32
    let thenAtom: UInt32
    let constructorAtom: UInt32
    let resolveAtom: UInt32
    let speciesAtom: UInt32
    let atomCapRes: UInt32
    let atomCapRej: UInt32
    let atomCalled: UInt32
    let iterSymAtom: UInt32

    let resolveFnId: UInt32
    let rejectFnId: UInt32
    let capExecFnId: UInt32
    let item4FnId: UInt32
    let valueThunkFnId: UInt32
    let throwerFnId: UInt32

    let promiseShapeId: UInt32
    let boxShapeId: UInt32
    let recShapeId: UInt32

    // Populated once during `installPromiseBuiltin()` before any closure runs.
    var promiseCtorRoot: Int = 0
    var settleBoxRoot: Int = 0
    var reactionRunnerRoot: Int = 0
    var thenableRunnerRoot: Int = 0
    var capExecRoot: Int = 0
    var combItemRoot: Int = 0
    var finallyExecRoot: Int = 0
    var defaultThenFnRoot: Int = -1

    var realmPristinePromiseProtoShape: UInt32 = 0
    var realmPromiseProtoCtorSlot: UInt32 = .max
    var realmPromiseProtoThenSlot: UInt32 = .max
    var realmPristinePromiseCtorShape: UInt32 = 0
    var realmPromiseCtorSpeciesSlot: UInt32 = .max
    var realmPromiseCtorSpeciesGetterId: UInt32 = CH_NO_ACCESSOR_FN

    init(
        isMainRealm: Bool,
        stateAtom: UInt32,
        resultAtom: UInt32,
        reactionsAtom: UInt32,
        atomS: UInt32,
        atomV: UInt32,
        atomF: UInt32,
        atomR: UInt32,
        atomChild: UInt32,
        atomP: UInt32,
        atomDone: UInt32,
        thenAtom: UInt32,
        constructorAtom: UInt32,
        resolveAtom: UInt32,
        speciesAtom: UInt32,
        atomCapRes: UInt32,
        atomCapRej: UInt32,
        atomCalled: UInt32,
        iterSymAtom: UInt32,
        resolveFnId: UInt32,
        rejectFnId: UInt32,
        capExecFnId: UInt32,
        item4FnId: UInt32,
        valueThunkFnId: UInt32,
        throwerFnId: UInt32,
        promiseShapeId: UInt32,
        boxShapeId: UInt32,
        recShapeId: UInt32
    ) {
        self.isMainRealm = isMainRealm
        self.stateAtom = stateAtom
        self.resultAtom = resultAtom
        self.reactionsAtom = reactionsAtom
        self.atomS = atomS
        self.atomV = atomV
        self.atomF = atomF
        self.atomR = atomR
        self.atomChild = atomChild
        self.atomP = atomP
        self.atomDone = atomDone
        self.thenAtom = thenAtom
        self.constructorAtom = constructorAtom
        self.resolveAtom = resolveAtom
        self.speciesAtom = speciesAtom
        self.atomCapRes = atomCapRes
        self.atomCapRej = atomCapRej
        self.atomCalled = atomCalled
        self.iterSymAtom = iterSymAtom
        self.resolveFnId = resolveFnId
        self.rejectFnId = rejectFnId
        self.capExecFnId = capExecFnId
        self.item4FnId = item4FnId
        self.valueThunkFnId = valueThunkFnId
        self.throwerFnId = throwerFnId
        self.promiseShapeId = promiseShapeId
        self.boxShapeId = boxShapeId
        self.recShapeId = recShapeId
    }
}

private struct PromiseCombinator {
    var kind: UInt32
    var ctorIdx: Int
    var promiseIdx: Int
    var boxIdx: Int
    var resolveIdx: Int
    var rejectIdx: Int
    var isIntrinsic: Bool
    var promiseResolveIdx: Int = -1
    var callsPromiseResolve: Bool = true
}

extension JSVM {
    // MARK: - Low-level Promise Slot & Allocation Helpers (backed by Promises.c)

    @inline(__always)
    private func promiseReadSlot(_ objVal: JSValue, expectedShape: UInt32, slot: Int) -> JSValue? {
        var out: UInt64 = CH_ETAG_UNDEFINED
        guard ch_promise_read_slot(statePtr, objVal.raw, expectedShape, UInt32(slot), &out) != 0 else {
            return nil
        }
        return JSValue(raw: out)
    }

    private func promiseWriteSlot(objRootIdx: Int, expectedShape: UInt32, slot: Int, value: JSValue) throws -> Bool {
        let cur = tempRoot(at: objRootIdx)
        if !heap.gcStress && statePtr.pointee.nurseryPtr == heap.nurseryPtr {
            if ch_promise_write_slot_fast(statePtr, cur.raw, expectedShape, UInt32(slot), value.raw) != 0 {
                syncFromC()
                return true
            }
        }
        guard cur.isObject, let ptr = cur.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT && hdr.extra == expectedShape && slot < Int(hdr.aux) else { return false }
        syncFromC()
        let sv = try heap.packSmallValue(value, roots: self)
        let movedPtr = tempRoot(at: objRootIdx).asPtr!
        let raw = heap.rawPtr(movedPtr)
        raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[slot] = sv.raw
        heap.writeBarrier(container: movedPtr.raw, stored: sv)
        syncToC()
        return true
    }

    @inline(__always)
    private func promiseReadObjSlotRaw(objPtr: HeapPtr32, slot: UInt32) -> UInt32? {
        var sv: UInt32 = 0
        guard ch_promise_read_obj_slot_raw(statePtr, objPtr.raw, slot, &sv) != 0 else { return nil }
        return sv
    }

    private func promiseAllocClosureWithUpvalues(fnId: UInt32, upvalues: [JSValue]) throws -> JSValue {
        let mark = tempRoots.count
        var uvRoots: [Int] = []
        uvRoots.reserveCapacity(upvalues.count)
        for u in upvalues { uvRoots.append(pushTempRoot(u)) }
        defer { popTempRoots(to: mark) }
        let clVal = try allocClosure(fnId: fnId)
        let clIdx = pushTempRoot(clVal)
        syncFromC()
        for (i, rIdx) in uvRoots.enumerated() {
            let sv = try heap.packSmallValue(tempRoot(at: rIdx), roots: self)
            let curClPtr = tempRoot(at: clIdx).asPtr!
            let slots = heap.rawPtr(curClPtr)
                .advanced(by: MemoryLayout<ChClosureCell>.stride)
                .assumingMemoryBound(to: UInt32.self)
            slots[i] = sv.raw
            heap.writeBarrier(container: curClPtr.raw, stored: sv)
        }
        syncToC()
        return tempRoot(at: clIdx)
    }

    private func promiseAllocClosure2(fnId: UInt32, uv0: JSValue, uv1: JSValue) throws -> JSValue {
        let mark = tempRoots.count
        let u0Idx = pushTempRoot(uv0)
        let u1Idx = pushTempRoot(uv1)
        defer { popTempRoots(to: mark) }
        let clVal = try allocClosure(fnId: fnId)
        let clIdx = pushTempRoot(clVal)
        syncFromC()
        let sv0 = try heap.packSmallValue(tempRoot(at: u0Idx), roots: self)
        let sv1 = try heap.packSmallValue(tempRoot(at: u1Idx), roots: self)
        let curClPtr = tempRoot(at: clIdx).asPtr!
        let slots = heap.rawPtr(curClPtr)
            .advanced(by: MemoryLayout<ChClosureCell>.stride)
            .assumingMemoryBound(to: UInt32.self)
        slots[0] = sv0.raw
        slots[1] = sv1.raw
        heap.writeBarrier(container: curClPtr.raw, stored: sv0)
        heap.writeBarrier(container: curClPtr.raw, stored: sv1)
        syncToC()
        return tempRoot(at: clIdx)
    }

    /// True when the slots that the fast paths read are the same in `shape`, the shape of Promise.prototype.
    // @ref LLP 0007#promise-jobs -- React Native adds a symbol to Promise.prototype in each app
    private func promiseKeepsPrototypeSlots(_ ctx: PromiseRealmContext, _ shape: UInt32) -> Bool {
        guard ctx.isMainRealm else { return shape == ctx.realmPristinePromiseProtoShape }
        if shape == pristinePromiseProtoShape { return true }
        guard !ShapeTable.isDictionary(shape),
              shapes.lookupSlot(shapeId: shape, atomId: ctx.constructorAtom) == ctx.realmPromiseProtoCtorSlot,
              shapes.lookupSlot(shapeId: shape, atomId: ctx.thenAtom) == ctx.realmPromiseProtoThenSlot else {
            return false
        }
        pristinePromiseProtoShape = shape
        statePtr.pointee.promiseProtoPristineShape = shape
        return true
    }

    private func promiseKeepsConstructorSlots(_ ctx: PromiseRealmContext, _ shape: UInt32) -> Bool {
        guard ctx.isMainRealm else { return shape == ctx.realmPristinePromiseCtorShape }
        if shape == pristinePromiseCtorShape { return true }
        guard !ShapeTable.isDictionary(shape),
              shapes.lookupSlot(shapeId: shape, atomId: ctx.resolveAtom) == pristinePromiseCtorResolveSlot,
              shapes.lookupSlot(shapeId: shape, atomId: ctx.speciesAtom) == ctx.realmPromiseCtorSpeciesSlot else {
            return false
        }
        pristinePromiseCtorShape = shape
        cStateDirty = true
        return true
    }

    private func promiseIsPristineIntrinsic(_ ctx: PromiseRealmContext, _ val: JSValue, defaultCtor: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let oc = heap.rawPtr(ptr).load(as: ChObjectCell.self)
        guard UInt32(oc.header.kind) == CH_CELL_OBJECT,
              oc.header.extra == ctx.promiseShapeId,
              oc.proto == promiseProto.raw,
              !promiseProto.isNull,
              ctx.realmPristinePromiseProtoShape != 0,
              ctx.realmPromiseProtoCtorSlot != .max else { return false }
        let ppHdr = heap.rawPtr(promiseProto).load(as: ChCellHeader.self)
        guard promiseKeepsPrototypeSlots(ctx, ppHdr.extra),
              let ctorSv = promiseReadObjSlotRaw(objPtr: promiseProto, slot: ctx.realmPromiseProtoCtorSlot) else {
            return false
        }
        return heap.unpackSmallValue(SmallValue(raw: ctorSv)) == defaultCtor
    }

    private func promiseIsPristineWithDefaultThen(_ ctx: PromiseRealmContext, _ val: JSValue, defaultCtor: JSValue) -> Bool {
        guard promiseIsPristineIntrinsic(ctx, val, defaultCtor: defaultCtor),
              ctx.defaultThenFnRoot >= 0,
              ctx.realmPromiseProtoThenSlot != .max,
              ctx.realmPristinePromiseCtorShape != 0,
              ctx.realmPromiseCtorSpeciesSlot != .max,
              ctx.realmPromiseCtorSpeciesGetterId != CH_NO_ACCESSOR_FN,
              let thenSv = promiseReadObjSlotRaw(objPtr: promiseProto, slot: ctx.realmPromiseProtoThenSlot),
              heap.unpackSmallValue(SmallValue(raw: thenSv)) == getOldIntrinsicRoot(ctx.defaultThenFnRoot),
              let ctorPtr = defaultCtor.asPtr, !ctorPtr.isNull else { return false }
        let nf = heap.rawPtr(ctorPtr).load(as: ChNativeFnCell.self)
        guard nf.hostId != 0 else { return false }
        let propsPtr = HeapPtr32(unchecked: nf.hostId)
        let propsHdr = heap.rawPtr(propsPtr).load(as: ChCellHeader.self)
        guard promiseKeepsConstructorSlots(ctx, propsHdr.extra),
              let spSv = promiseReadObjSlotRaw(objPtr: propsPtr, slot: ctx.realmPromiseCtorSpeciesSlot),
              (spSv & CH_STAG_MASK) == CH_STAG_OBJECT else { return false }
        let accOff = spSv & ~UInt32(7)
        guard accOff != 0 else { return false }
        let acc = heap.rawPtr(HeapPtr32(unchecked: accOff)).load(as: ChAccessorCell.self)
        return UInt32(acc.header.kind) == CH_CELL_ACCESSOR &&
            (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) == 0 &&
            acc.getterFnId == ctx.realmPromiseCtorSpeciesGetterId
    }

    @inline(__always)
    private func promiseIsNative(_ ctx: PromiseRealmContext, _ val: JSValue) -> Bool {
        ch_promise_is_native(statePtr, val.raw, ctx.promiseShapeId, ctx.stateAtom) != 0
    }

    private func promiseAlloc(_ ctx: PromiseRealmContext, proto: HeapPtr32? = nil, state: UInt32 = 0, result: JSValue = .undefined) throws -> JSValue {
        let pProto = proto ?? promiseProto
        if !heap.gcStress && statePtr.pointee.nurseryPtr == heap.nurseryPtr {
            var out: UInt64 = CH_ETAG_UNDEFINED
            if ch_promise_alloc_fast(statePtr, ctx.promiseShapeId, pProto.raw, state, result.raw, &out) != 0 {
                syncFromC()
                return JSValue(raw: out)
            }
        }
        let vIdx = pushTempRoot(result)
        defer { popTempRoots(to: vIdx) }
        let p = try allocObjectCell(inlineCap: 4, proto: pProto)
        let pIdx = pushTempRoot(.object(p))
        syncFromC()
        let sv = state == 0 ? SmallValue(raw: CH_SV_UNDEFINED) : try heap.packSmallValue(tempRoot(at: vIdx), roots: self)
        let movedP = tempRoot(at: pIdx).asPtr!
        let raw = heap.rawPtr(movedP)
        raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = ctx.promiseShapeId
        let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        slots[0] = SmallValue.smi(Int32(state))!.raw
        slots[1] = sv.raw
        slots[2] = CH_SV_UNDEFINED
        if state != 0 { heap.writeBarrier(container: movedP.raw, stored: sv) }
        syncToC()
        return tempRoot(at: pIdx)
    }

    private func promiseAllocBox(_ ctx: PromiseRealmContext, promiseIdx: Int, inlineCap: UInt16) throws -> Int {
        if !heap.gcStress && statePtr.pointee.nurseryPtr == heap.nurseryPtr {
            var out: UInt64 = CH_ETAG_UNDEFINED
            if ch_promise_alloc_box_fast(statePtr, ctx.boxShapeId, inlineCap, tempRoot(at: promiseIdx).raw, &out) != 0 {
                syncFromC()
                return pushTempRoot(JSValue(raw: out))
            }
        }
        let boxPtr = try allocObjectCell(inlineCap: inlineCap, proto: .null)
        let boxIdx = pushTempRoot(.object(boxPtr))
        syncFromC()
        let svP = try heap.packSmallValue(tempRoot(at: promiseIdx), roots: self)
        let curBoxPtr = tempRoot(at: boxIdx).asPtr!
        let raw = heap.rawPtr(curBoxPtr)
        raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = ctx.boxShapeId
        let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        slots[0] = svP.raw
        slots[1] = CH_SV_FALSE
        heap.writeBarrier(container: curBoxPtr.raw, stored: svP)
        syncToC()
        return boxIdx
    }

    private func promiseMakeResolveRejectPair(_ ctx: PromiseRealmContext, promise: JSValue) throws -> (JSValue, JSValue) {
        let mark = pushTempRoot(promise)
        defer { popTempRoots(to: mark) }
        return try promiseMakeResolveRejectPair(ctx, boxIdx: try promiseAllocBox(ctx, promiseIdx: mark, inlineCap: 2))
    }

    private func promiseMakeResolveRejectPair(_ ctx: PromiseRealmContext, boxIdx: Int) throws -> (JSValue, JSValue) {
        let resFn = try promiseAllocClosure2(fnId: ctx.resolveFnId, uv0: tempRoot(at: boxIdx), uv1: getOldIntrinsicRoot(ctx.settleBoxRoot))
        let rIdx = pushTempRoot(resFn)
        defer { popTempRoots(to: rIdx) }
        let rejFn = try promiseAllocClosure2(fnId: ctx.rejectFnId, uv0: tempRoot(at: boxIdx), uv1: getOldIntrinsicRoot(ctx.settleBoxRoot))
        if ctx.isMainRealm, statePtr.pointee.promiseResolveFnId == 0 {
            let res = heap.rawPtr(tempRoot(at: rIdx).asPtr!).load(as: ChCellHeader.self)
            let rej = heap.rawPtr(rejFn.asPtr!).load(as: ChCellHeader.self)
            statePtr.pointee.promiseResolveFnId = res.extra &+ 1
            statePtr.pointee.promiseRejectFnId = rej.extra &+ 1
            statePtr.pointee.promiseResolveFlags = UInt32(res.flags) & UInt32(CH_FLAG_NON_CTOR)
        }
        return (tempRoot(at: rIdx), rejFn)
    }

    // MARK: - Reactions, Settling, and Rejection Tracking

    private func promiseReactionSlot(_ ctx: PromiseRealmContext, _ rec: JSValue, _ slot: Int, _ atomId: UInt32) -> JSValue {
        promiseReadSlot(rec, expectedShape: ctx.recShapeId, slot: slot) ?? getProperty(rec, atomId: atomId)
    }

    // @ref LLP 0007#promise-jobs -- the record itself is the job in the main realm
    private func promiseQueueReaction(_ ctx: PromiseRealmContext, rec: JSValue, state: Int, result: JSValue) throws {
        let rejectedFlag = state == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
        if rec.isClosure {
            queueMicrotaskWithFlags(rec, arg0: result, swallowJSException: true, flags: rejectedFlag)
            return
        }
        if promiseReactionSlot(ctx, rec, 2, ctx.atomChild).isUndefined {
            let handler = state == 1 ? promiseReactionSlot(ctx, rec, 0, ctx.atomF) : promiseReactionSlot(ctx, rec, 1, ctx.atomR)
            if isCallable(handler) {
                queueMicrotask(handler, arg0: result, swallowJSException: true)
            }
            return
        }
        if ctx.isMainRealm {
            queueMicrotaskWithFlags(rec, arg0: result, flags: CH_MICROTASK_FLAG_REACTION | rejectedFlag)
            return
        }
        let recIdx = pushTempRoot(rec)
        let resIdx = pushTempRoot(result)
        defer { popTempRoots(to: recIdx) }
        let jobBox = try allocObjectCell(inlineCap: 4, proto: .null)
        let boxIdx = pushTempRoot(.object(jobBox))
        try defineOwnProperty(tempRoot(at: boxIdx), atomId: ctx.atomS, value: .number(Double(state)), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: boxIdx), atomId: ctx.atomV, value: tempRoot(at: resIdx), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: boxIdx), atomId: ctx.atomR, value: tempRoot(at: recIdx), attrs: .defaultData)
        queueMicrotask(getOldIntrinsicRoot(ctx.reactionRunnerRoot), arg0: tempRoot(at: boxIdx))
    }

    private func promiseIsSingleReactionRecord(_ ctx: PromiseRealmContext, _ val: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_OBJECT && hdr.extra == ctx.recShapeId
    }

    private func promiseAppendReaction(_ ctx: PromiseRealmContext, promiseIdx: Int, recIdx: Int) throws {
        let rx = promiseReadSlot(tempRoot(at: promiseIdx), expectedShape: ctx.promiseShapeId, slot: 2)
            ?? getProperty(tempRoot(at: promiseIdx), atomId: ctx.reactionsAtom)
        if rx.isUndefined {
            if !(try promiseWriteSlot(objRootIdx: promiseIdx, expectedShape: ctx.promiseShapeId, slot: 2, value: tempRoot(at: recIdx))) {
                try defineOwnProperty(tempRoot(at: promiseIdx), atomId: ctx.reactionsAtom, value: tempRoot(at: recIdx), attrs: [.writable])
            }
            return
        }
        if rx.isClosure || promiseIsSingleReactionRecord(ctx, rx) {
            let oldIdx = pushTempRoot(rx)
            let arr = try allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = pushTempRoot(arr)
            defer { popTempRoots(to: oldIdx) }
            try arrayPush(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: oldIdx))
            try arrayPush(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: recIdx))
            if !(try promiseWriteSlot(objRootIdx: promiseIdx, expectedShape: ctx.promiseShapeId, slot: 2, value: tempRoot(at: arrIdx))) {
                try defineOwnProperty(tempRoot(at: promiseIdx), atomId: ctx.reactionsAtom, value: tempRoot(at: arrIdx), attrs: [.writable])
            }
            return
        }
        let rxIdx = pushTempRoot(rx)
        defer { popTempRoots(to: rxIdx) }
        try arrayPush(arrayVal: tempRoot(at: rxIdx), element: tempRoot(at: recIdx))
    }

    // @ref LLP 0007#promise-rejections -- the code in C reads the same mark
    private func promiseUnhandledMark(_ ctx: PromiseRealmContext, _ promise: JSValue) -> Bool? {
        (promiseReadSlot(promise, expectedShape: ctx.promiseShapeId, slot: 2) ?? getProperty(promise, atomId: ctx.reactionsAtom)).asBool
    }

    private func promiseSetUnhandledMark(_ ctx: PromiseRealmContext, promiseIdx: Int, _ value: JSValue) throws {
        if !(try promiseWriteSlot(objRootIdx: promiseIdx, expectedShape: ctx.promiseShapeId, slot: 2, value: value)) {
            try defineOwnProperty(tempRoot(at: promiseIdx), atomId: ctx.reactionsAtom, value: value, attrs: [.writable])
        }
    }

    private func promiseTrackHandler(_ ctx: PromiseRealmContext, promiseIdx: Int) throws {
        guard let mark = promiseUnhandledMark(ctx, tempRoot(at: promiseIdx)) else { return }
        try promiseSetUnhandledMark(ctx, promiseIdx: promiseIdx, .undefined)
        if !mark, uncaughtErrorHandler != nil { lateHandledPromises.append(tempRoot(at: promiseIdx)) }
        try callPromiseRejectionHook(.promiseHandleHook, args: promiseIdx)
    }

    private func promiseSettle(_ ctx: PromiseRealmContext, promise: JSValue, newState: Int, value: JSValue) throws {
        let mark = pushTempRoot(promise)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }

        let curStateVal = promiseReadSlot(tempRoot(at: mark), expectedShape: ctx.promiseShapeId, slot: 0)
            ?? getProperty(tempRoot(at: mark), atomId: ctx.stateAtom)
        if (curStateVal.asNumber ?? 0) != 0 { return }

        if newState == 1 {
            let curVal = tempRoot(at: valIdx)
            if curVal == tempRoot(at: mark) {
                let err = try makeError(name: "TypeError", message: "Chaining cycle detected for promise")
                try promiseSettle(ctx, promise: tempRoot(at: mark), newState: 2, value: err)
                return
            }
            if ctx.isMainRealm, promiseIsPristineWithDefaultThen(ctx, curVal, defaultCtor: getOldIntrinsicRoot(ctx.promiseCtorRoot)) {
                queueMicrotaskWithFlags(tempRoot(at: mark), arg0: curVal, flags: CH_MICROTASK_FLAG_ADOPT)
                return
            }
            if curVal.isObject || curVal.isClosure {
                let skipThenLookup = ch_promise_absent_then_hit(statePtr, curVal.raw, ctx.thenAtom) != 0
                if !skipThenLookup {
                    let (okThen, thenVal) = getPropertyPreservingException(curVal, atomId: ctx.thenAtom)
                    if !okThen {
                        try promiseSettle(ctx, promise: tempRoot(at: mark), newState: 2, value: thenVal)
                        return
                    }
                    if isCallable(thenVal) {
                        let thenIdx = pushTempRoot(thenVal)
                        let jobPtr = try allocObjectCell(inlineCap: 4, proto: .null)
                        let jobIdx = pushTempRoot(.object(jobPtr))
                        try defineOwnProperty(tempRoot(at: jobIdx), atomId: ctx.atomP, value: tempRoot(at: mark), attrs: .defaultData)
                        try defineOwnProperty(tempRoot(at: jobIdx), atomId: ctx.atomV, value: tempRoot(at: valIdx), attrs: .defaultData)
                        try defineOwnProperty(tempRoot(at: jobIdx), atomId: ctx.atomF, value: tempRoot(at: thenIdx), attrs: .defaultData)
                        queueMicrotask(getOldIntrinsicRoot(ctx.thenableRunnerRoot), arg0: tempRoot(at: jobIdx))
                        return
                    }
                    if thenVal.isUndefined, curVal.isObject, let ptr = curVal.asPtr, !ptr.isNull {
                        let oc = heap.rawPtr(ptr).load(as: ChObjectCell.self)
                        if UInt32(oc.header.kind) == CH_CELL_OBJECT,
                           (oc.header.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0,
                           oc.proto != 0,
                           !shapes.hasLazyProps(oc.header.extra),
                           shapes.lookupSlot(shapeId: oc.header.extra, atomId: ctx.thenAtom) == nil {
                            _ = recordProtoAbsentPIC(ic: nil, receiverShape: oc.header.extra, proto: oc.proto, atomId: ctx.thenAtom)
                        } else if UInt32(oc.header.kind) == CH_CELL_ARRAY, !arrayProto.isNull {
                            let ap = heap.rawPtr(arrayProto).load(as: ChObjectCell.self)
                            if UInt32(ap.header.kind) == CH_CELL_OBJECT, ap.proto != 0,
                               !shapes.hasLazyProps(ap.header.extra),
                               shapes.lookupSlot(shapeId: ap.header.extra, atomId: ctx.thenAtom) == nil {
                                _ = recordProtoAbsentPIC(ic: nil, receiverShape: ap.header.extra, proto: ap.proto, atomId: ctx.thenAtom)
                            }
                        }
                    }
                }
            }
        }

        let reactions: JSValue
        if try promiseWriteSlot(objRootIdx: mark, expectedShape: ctx.promiseShapeId, slot: 0, value: .number(Double(newState))) {
            _ = try promiseWriteSlot(objRootIdx: mark, expectedShape: ctx.promiseShapeId, slot: 1, value: tempRoot(at: valIdx))
            reactions = promiseReadSlot(tempRoot(at: mark), expectedShape: ctx.promiseShapeId, slot: 2) ?? .undefined
            if !reactions.isUndefined {
                _ = try promiseWriteSlot(objRootIdx: mark, expectedShape: ctx.promiseShapeId, slot: 2, value: .undefined)
            }
        } else {
            try defineOwnProperty(tempRoot(at: mark), atomId: ctx.stateAtom, value: .number(Double(newState)), attrs: [.writable])
            try defineOwnProperty(tempRoot(at: mark), atomId: ctx.resultAtom, value: tempRoot(at: valIdx), attrs: [.writable])
            reactions = getProperty(tempRoot(at: mark), atomId: ctx.reactionsAtom)
            if !reactions.isUndefined {
                try defineOwnProperty(tempRoot(at: mark), atomId: ctx.reactionsAtom, value: .undefined, attrs: [.writable])
            }
        }

        if reactions.isUndefined {
            if newState == 2, tracksPromiseRejections {
                try promiseSetUnhandledMark(ctx, promiseIdx: mark, .bool(true))
                addRejectedPromise(at: mark)
                try callPromiseRejectionHook(.promiseRejectHook, args: mark, valIdx)
            }
            return
        }
        let rxIdx = pushTempRoot(reactions)
        if reactions.isClosure || promiseIsSingleReactionRecord(ctx, reactions) {
            try promiseQueueReaction(ctx, rec: reactions, state: newState, result: tempRoot(at: valIdx))
            return
        }
        for i in 0..<getArrayLikeLength(reactions) {
            let rec = getIndexedElement(tempRoot(at: rxIdx), index: i)
            try promiseQueueReaction(ctx, rec: rec, state: newState, result: tempRoot(at: valIdx))
        }
    }

    private func promiseSettleBox(_ ctx: PromiseRealmContext, boxIdx: Int, state: Int, valueIdx: Int) throws {
        guard promiseReadSlot(tempRoot(at: boxIdx), expectedShape: ctx.boxShapeId, slot: 1) == .bool(false) else { return }
        let pIdx = pushTempRoot(promiseReadSlot(tempRoot(at: boxIdx), expectedShape: ctx.boxShapeId, slot: 0) ?? .undefined)
        defer { popTempRoots(to: pIdx) }
        _ = try promiseWriteSlot(objRootIdx: boxIdx, expectedShape: ctx.boxShapeId, slot: 0, value: .undefined)
        _ = try promiseWriteSlot(objRootIdx: boxIdx, expectedShape: ctx.boxShapeId, slot: 1, value: .bool(true))
        try promiseSettle(ctx, promise: tempRoot(at: pIdx), newState: state, value: tempRoot(at: valueIdx))
    }

    private func promiseRunReaction(_ ctx: PromiseRealmContext, rec: JSValue, state: Int, value: JSValue) throws {
        let mark = pushTempRoot(rec)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        if let index = promiseReadSlot(rec, expectedShape: ctx.recShapeId, slot: 3)?.asNumber {
            let boxIdx = pushTempRoot(promiseReactionSlot(ctx, rec, 2, ctx.atomChild))
            try promiseCombinatorStep(ctx, boxIdx: boxIdx, index: Int(index), state: state, valueIdx: valIdx)
            return
        }
        let handler = state == 1 ? promiseReactionSlot(ctx, rec, 0, ctx.atomF) : promiseReactionSlot(ctx, rec, 1, ctx.atomR)
        let childIdx = pushTempRoot(promiseReactionSlot(ctx, rec, 2, ctx.atomChild))
        var outState = state
        var outIdx = valIdx
        if isCallable(handler) {
            let (ok, out) = callPreservingException(handler, thisVal: .undefined, args: [tempRoot(at: valIdx)])
            outState = ok ? 1 : 2
            outIdx = pushTempRoot(out)
        }
        if promiseIsNative(ctx, tempRoot(at: childIdx)) {
            try promiseSettle(ctx, promise: tempRoot(at: childIdx), newState: outState, value: tempRoot(at: outIdx))
            return
        }
        let cb = getProperty(tempRoot(at: childIdx), atomId: outState == 1 ? ctx.atomCapRes : ctx.atomCapRej)
        if isCallable(cb) {
            _ = try call(cb, thisVal: .undefined, args: [tempRoot(at: outIdx)])
        }
    }

    private func promiseCallThen(_ ctx: PromiseRealmContext, then: JSValue, thenableIdx: Int, promiseIdx: Int) throws {
        let fIdx = pushTempRoot(then)
        defer { popTempRoots(to: fIdx) }
        let (resFn, rejFn) = try promiseMakeResolveRejectPair(ctx, promise: tempRoot(at: promiseIdx))
        let r1 = pushTempRoot(resFn)
        let r2 = pushTempRoot(rejFn)
        let (okCall, callErr) = callPreservingException(
            tempRoot(at: fIdx),
            thisVal: tempRoot(at: thenableIdx),
            args: [tempRoot(at: r1), tempRoot(at: r2)]
        )
        if !okCall {
            let errIdx = pushTempRoot(callErr)
            _ = try call(tempRoot(at: r2), thisVal: .undefined, args: [tempRoot(at: errIdx)])
        }
    }

    private func promiseCaptureThrown(_ error: Error) -> JSValue {
        if hasPendingJSException {
            hasPendingJSException = false
            return JSValue(raw: statePtr.pointee.exception)
        }
        if case VMError.jsException(let msg) = error,
           let errObj = try? makeErrorFromExceptionMessage(msg) {
            return errObj
        }
        return (try? allocString(String(describing: error))) ?? .undefined
    }

    private func promiseBuildKeyedResult(keysArr: JSValue, valsArr: JSValue) throws -> JSValue {
        let mark = pushTempRoot(keysArr)
        let vIdx = pushTempRoot(valsArr)
        defer { popTempRoots(to: mark) }
        let count = getArrayLikeLength(tempRoot(at: mark))
        let objPtr = try allocObjectCell(inlineCap: UInt16(min(max(count, 4), 16)), proto: .null)
        let objIdx = pushTempRoot(.object(objPtr))
        for i in 0..<count {
            let kVal = getIndexedElement(tempRoot(at: mark), index: i)
            let val = getIndexedElement(tempRoot(at: vIdx), index: i)
            let valRoot = pushTempRoot(val)
            let keyStr = try toPropertyKey(kVal)
            try defineOwnProperty(
                tempRoot(at: objIdx),
                atomId: internAtom(keyStr),
                value: tempRoot(at: valRoot),
                attrs: .defaultData
            )
            popTempRoots(to: valRoot)
        }
        return tempRoot(at: objIdx)
    }

    // MARK: - Promise Combinators
    // @ref LLP 0007#promise-combinators -- C (ch_interp_promise_combinator) uses the same objects

    private func promiseCombSlot(_ ctx: PromiseRealmContext, boxIdx: Int, _ slot: UInt32) -> JSValue {
        promiseReadSlot(tempRoot(at: boxIdx), expectedShape: ctx.boxShapeId, slot: Int(slot)) ?? .undefined
    }

    private func promiseSetCombSlot(_ ctx: PromiseRealmContext, boxIdx: Int, _ slot: UInt32, _ value: JSValue) throws {
        _ = try promiseWriteSlot(objRootIdx: boxIdx, expectedShape: ctx.boxShapeId, slot: Int(slot), value: value)
    }

    private func promiseSettledEntry(_ ctx: PromiseRealmContext, state: Int, valueIdx: Int) throws -> JSValue {
        func make(_ value: JSValue, oldGen: Bool) throws -> JSValue {
            let valIdx = pushTempRoot(value)
            defer { popTempRoots(to: valIdx) }
            let entryIdx = pushTempRoot(.object(try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: oldGen)))
            let status = try allocString(state == 1 ? "fulfilled" : "rejected", oldGen: oldGen)
            try defineOwnProperty(tempRoot(at: entryIdx), atomId: internAtom("status"), value: status, attrs: .defaultData)
            try defineOwnProperty(tempRoot(at: entryIdx), atomId: internAtom(state == 1 ? "value" : "reason"),
                value: tempRoot(at: valIdx), attrs: .defaultData)
            return tempRoot(at: entryIdx)
        }
        if ctx.isMainRealm, (state == 1 ? promiseSettledEntries.0 : promiseSettledEntries.1).isUndefined {
            let model = try make(.undefined, oldGen: true)
            if state == 1 { promiseSettledEntries.0 = model } else { promiseSettledEntries.1 = model }
            cStateDirty = true
        }
        return try make(tempRoot(at: valueIdx), oldGen: false)
    }

    private func promiseCombinatorStep(_ ctx: PromiseRealmContext, boxIdx: Int, index: Int, state: Int, valueIdx: Int) throws {
        guard promiseCombSlot(ctx, boxIdx: boxIdx, CH_COMB_DONE) != .bool(true) else { return }
        let kind = UInt32(promiseCombSlot(ctx, boxIdx: boxIdx, CH_COMB_KIND).asNumber ?? 0)
        let decides = switch kind {
        case CH_COMB_KIND_ALL, CH_COMB_KIND_ALL_KEYED: state == 2
        case CH_COMB_KIND_ANY: state == 1
        case CH_COMB_KIND_RACE: true
        default: false
        }
        if decides {
            try promiseSetCombSlot(ctx, boxIdx: boxIdx, CH_COMB_VALUES, .undefined)
            try promiseSetCombSlot(ctx, boxIdx: boxIdx, CH_COMB_KEYS, .undefined)
            try promiseSettleBox(ctx, boxIdx: boxIdx, state: state, valueIdx: valueIdx)
            return
        }
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }
        let isSettled = kind == CH_COMB_KIND_ALL_SETTLED || kind == CH_COMB_KIND_ALL_SETTLED_KEYED
        let storedIdx = isSettled ? pushTempRoot(try promiseSettledEntry(ctx, state: state, valueIdx: valueIdx)) : valueIdx
        syncFromC()
        let sv = try heap.packSmallValue(tempRoot(at: storedIdx), roots: self)
        if let values = promiseCombSlot(ctx, boxIdx: boxIdx, CH_COMB_VALUES).asPtr, !values.isNull {
            let storage = HeapPtr32(unchecked: heap.rawPtr(values).load(as: ChArrayCell.self).storage)
            let raw = heap.rawPtr(storage)
            if index < Int(raw.load(as: ChSmallValueArrayCell.self).len) {
                raw.storeBytes(of: sv.raw, toByteOffset: MemoryLayout<ChSmallValueArrayCell>.stride + index * 4, as: UInt32.self)
                heap.writeBarrier(container: storage.raw, stored: sv)
            }
        }
        syncToC()
        try promiseCountCombinatorElement(ctx, boxIdx: boxIdx, kind: kind)
    }

    private func promiseCountCombinatorElement(_ ctx: PromiseRealmContext, boxIdx: Int, kind: UInt32) throws {
        let remaining = (promiseCombSlot(ctx, boxIdx: boxIdx, CH_COMB_REMAINING).asNumber ?? 1) - 1
        try promiseSetCombSlot(ctx, boxIdx: boxIdx, CH_COMB_REMAINING, .number(remaining))
        guard remaining == 0 else { return }
        let valuesIdx = pushTempRoot(promiseCombSlot(ctx, boxIdx: boxIdx, CH_COMB_VALUES))
        defer { popTempRoots(to: valuesIdx) }
        let keysIdx = pushTempRoot(promiseCombSlot(ctx, boxIdx: boxIdx, CH_COMB_KEYS))
        try promiseSetCombSlot(ctx, boxIdx: boxIdx, CH_COMB_VALUES, .undefined)
        try promiseSetCombSlot(ctx, boxIdx: boxIdx, CH_COMB_KEYS, .undefined)
        var resultIdx = valuesIdx
        if kind == CH_COMB_KIND_ANY {
            resultIdx = pushTempRoot(try makeError(name: "AggregateError", message: "All promises were rejected"))
            try defineOwnProperty(tempRoot(at: resultIdx), atomId: internAtom("errors"),
                value: tempRoot(at: valuesIdx), attrs: .builtinMethod)
        } else if kind == CH_COMB_KIND_ALL_KEYED || kind == CH_COMB_KIND_ALL_SETTLED_KEYED {
            resultIdx = pushTempRoot(try promiseBuildKeyedResult(keysArr: tempRoot(at: keysIdx), valsArr: tempRoot(at: valuesIdx)))
        }
        let finish = promiseCombSlot(ctx, boxIdx: boxIdx, CH_COMB_FINISH)
        if finish.isUndefined {
            try promiseSettleBox(ctx, boxIdx: boxIdx, state: kind == CH_COMB_KIND_ANY ? 2 : 1, valueIdx: resultIdx)
        } else {
            _ = try call(finish, thisVal: .undefined, args: [tempRoot(at: resultIdx)])
        }
    }

    private func promiseNewCapability(_ ctx: PromiseRealmContext, ctor: JSValue) throws -> (pIdx: Int, resIdx: Int, rejIdx: Int) {
        guard isConstructorValue(ctor) else {
            throw VMError.jsException("TypeError: Promise constructor is not a constructor")
        }
        if sameValue(ctor, getOldIntrinsicRoot(ctx.promiseCtorRoot)) {
            let p = try promiseAlloc(ctx)
            let pIdx = pushTempRoot(p)
            let (resFn, rejFn) = try promiseMakeResolveRejectPair(ctx, promise: tempRoot(at: pIdx))
            let resIdx = pushTempRoot(resFn)
            let rejIdx = pushTempRoot(rejFn)
            return (pIdx, resIdx, rejIdx)
        }
        let ctorIdx = pushTempRoot(ctor)
        let boxPtr = try allocObjectCell(inlineCap: 4, proto: .null)
        let boxIdx = pushTempRoot(.object(boxPtr))
        try setProperty(tempRoot(at: boxIdx), atomId: ctx.atomCapRes, value: .undefined)
        try setProperty(tempRoot(at: boxIdx), atomId: ctx.atomCapRej, value: .undefined)
        let execFn = try promiseAllocClosureWithUpvalues(fnId: ctx.capExecFnId, upvalues: [tempRoot(at: boxIdx), getOldIntrinsicRoot(ctx.capExecRoot)])
        var execArg = execFn
        let p = try withUnsafePointer(to: &execArg) { ptr in
            try constructValue(tempRoot(at: ctorIdx), args: UnsafeBufferPointer(start: ptr, count: 1))
        }
        let pIdx = pushTempRoot(p)
        let resFn = getProperty(tempRoot(at: boxIdx), atomId: ctx.atomCapRes)
        let rejFn = getProperty(tempRoot(at: boxIdx), atomId: ctx.atomCapRej)
        guard isCallable(resFn) && isCallable(rejFn) else {
            throw VMError.jsException("TypeError: Promise capability resolve or reject is not callable")
        }
        let resIdx = pushTempRoot(resFn)
        let rejIdx = pushTempRoot(rejFn)
        return (pIdx, resIdx, rejIdx)
    }

    private func promiseGetResolve(_ ctor: JSValue) throws -> JSValue {
        let r = try getPropertyThrowing(ctor, atomId: internAtom("resolve"))
        guard isCallable(r) else {
            throw VMError.jsException("TypeError: Promise resolve is not a function")
        }
        return r
    }

    private func promiseAddReaction(_ ctx: PromiseRealmContext, promiseIdx: Int, onFIdx: Int, onRIdx: Int, childIdx: Int, element: Int? = nil) throws {
        let recIdx: Int
        var fastRec: UInt64 = CH_ETAG_UNDEFINED
        if !heap.gcStress && statePtr.pointee.nurseryPtr == heap.nurseryPtr &&
            ch_promise_alloc_reaction_fast(
                statePtr, ctx.recShapeId,
                tempRoot(at: onFIdx).raw, tempRoot(at: onRIdx).raw, tempRoot(at: childIdx).raw,
                Int32(element ?? -1), &fastRec
            ) != 0 {
            syncFromC()
            recIdx = pushTempRoot(JSValue(raw: fastRec))
        } else {
            let recPtr = try allocObjectCell(inlineCap: 4, proto: .null)
            recIdx = pushTempRoot(.object(recPtr))
            syncFromC()
            let svF = try heap.packSmallValue(tempRoot(at: onFIdx), roots: self)
            let svR = try heap.packSmallValue(tempRoot(at: onRIdx), roots: self)
            let svC = try heap.packSmallValue(tempRoot(at: childIdx), roots: self)
            let curRecPtr = tempRoot(at: recIdx).asPtr!
            let rawRec = heap.rawPtr(curRecPtr)
            rawRec.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = ctx.recShapeId
            let slots = rawRec.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = svF.raw
            slots[1] = svR.raw
            slots[2] = svC.raw
            if let element { slots[3] = SmallValue.smi(Int32(element))!.raw }
            heap.writeBarrier(container: curRecPtr.raw, stored: svF)
            heap.writeBarrier(container: curRecPtr.raw, stored: svR)
            heap.writeBarrier(container: curRecPtr.raw, stored: svC)
            syncToC()
        }
        defer { popTempRoots(to: recIdx) }

        let stVal = promiseReadSlot(tempRoot(at: promiseIdx), expectedShape: ctx.promiseShapeId, slot: 0)
            ?? getProperty(tempRoot(at: promiseIdx), atomId: ctx.stateAtom)
        let st = Int(stVal.asNumber ?? 0)
        if st == 0 {
            try promiseAppendReaction(ctx, promiseIdx: promiseIdx, recIdx: recIdx)
        } else {
            if st == 2 { try promiseTrackHandler(ctx, promiseIdx: promiseIdx) }
            let result = promiseReadSlot(tempRoot(at: promiseIdx), expectedShape: ctx.promiseShapeId, slot: 1)
                ?? getProperty(tempRoot(at: promiseIdx), atomId: ctx.resultAtom)
            try promiseQueueReaction(ctx, rec: tempRoot(at: recIdx), state: st, result: result)
        }
    }

    private func promisePerformOrdinaryThen(_ ctx: PromiseRealmContext, promiseIdx: Int, onFIdx: Int, onRIdx: Int) throws -> JSValue {
        let childIdx = pushTempRoot(try promiseAlloc(ctx))
        defer { popTempRoots(to: childIdx) }
        try promiseAddReaction(ctx, promiseIdx: promiseIdx, onFIdx: onFIdx, onRIdx: onRIdx, childIdx: childIdx)
        return tempRoot(at: childIdx)
    }

    private func promiseAdopt(_ ctx: PromiseRealmContext, child: JSValue, promise: JSValue) throws {
        let childIdx = pushTempRoot(child)
        let pIdx = pushTempRoot(promise)
        defer { popTempRoots(to: childIdx) }
        if promiseIsPristineWithDefaultThen(ctx, promise, defaultCtor: getOldIntrinsicRoot(ctx.promiseCtorRoot)) {
            let undefIdx = pushTempRoot(.undefined)
            try promiseAddReaction(ctx, promiseIdx: pIdx, onFIdx: undefIdx, onRIdx: undefIdx, childIdx: childIdx)
            return
        }
        try promiseCallThen(ctx, then: getOldIntrinsicRoot(ctx.defaultThenFnRoot), thenableIdx: pIdx, promiseIdx: childIdx)
    }

    private func promiseSpeciesConstructor(_ ctx: PromiseRealmContext, _ promiseVal: JSValue) throws -> JSValue {
        let mark = pushTempRoot(promiseVal)
        defer { popTempRoots(to: mark) }
        let defaultCtor = getOldIntrinsicRoot(ctx.promiseCtorRoot)
        let ctorProp = try getPropertyThrowing(tempRoot(at: mark), atomId: ctx.constructorAtom)
        if ctorProp.isUndefined { return defaultCtor }
        guard ctorProp.isObject || ctorProp.isClosure else {
            throw VMError.jsException("TypeError: Promise constructor property is not an object")
        }
        let cIdx = pushTempRoot(ctorProp)
        let species = try getPropertyThrowing(tempRoot(at: cIdx), atomId: ctx.speciesAtom)
        if species.isUndefined || species.isNull { return defaultCtor }
        guard isConstructorValue(species) else {
            throw VMError.jsException("TypeError: Promise species is not a constructor")
        }
        return species
    }

    private func promiseResolveHelper(_ ctx: PromiseRealmContext, ctor: JSValue, value: JSValue) throws -> JSValue {
        let defaultCtor = getOldIntrinsicRoot(ctx.promiseCtorRoot)
        if sameValue(ctor, defaultCtor) {
            if !value.isObject && !value.isClosure {
                return try promiseAlloc(ctx, state: 1, result: value)
            }
            if promiseIsPristineIntrinsic(ctx, value, defaultCtor: defaultCtor) {
                return value
            }
            let vIdx = pushTempRoot(value)
            defer { popTempRoots(to: vIdx) }
            if promiseIsNative(ctx, tempRoot(at: vIdx)) {
                let xCtor = try getPropertyThrowing(tempRoot(at: vIdx), atomId: ctx.constructorAtom)
                if sameValue(xCtor, defaultCtor) {
                    return tempRoot(at: vIdx)
                }
            }
            let pIdx = pushTempRoot(try promiseAlloc(ctx))
            try promiseSettle(ctx, promise: tempRoot(at: pIdx), newState: 1, value: tempRoot(at: vIdx))
            return tempRoot(at: pIdx)
        }
        let mark = pushTempRoot(ctor)
        let vIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        if promiseIsNative(ctx, tempRoot(at: vIdx)) {
            let xCtor = try getPropertyThrowing(tempRoot(at: vIdx), atomId: ctx.constructorAtom)
            if sameValue(xCtor, tempRoot(at: mark)) {
                return tempRoot(at: vIdx)
            }
        }
        let cap = try promiseNewCapability(ctx, ctor: tempRoot(at: mark))
        _ = try call(tempRoot(at: cap.resIdx), thisVal: .undefined, args: [tempRoot(at: vIdx)])
        return tempRoot(at: cap.pIdx)
    }

    private func promiseThenImpl(_ ctx: PromiseRealmContext, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        guard promiseIsNative(ctx, thisVal) else {
            throw VMError.jsException("TypeError: Method Promise.prototype.then called on incompatible receiver")
        }
        let onFulfilled = args.count > 0 ? args[0] : .undefined
        let onRejected = args.count > 1 ? args[1] : .undefined
        let mark = pushTempRoot(thisVal)
        let onFIdx = pushTempRoot(onFulfilled)
        let onRIdx = pushTempRoot(onRejected)
        defer { popTempRoots(to: mark) }

        let defaultCtor = getOldIntrinsicRoot(ctx.promiseCtorRoot)
        if promiseIsPristineWithDefaultThen(ctx, tempRoot(at: mark), defaultCtor: defaultCtor) {
            return try promisePerformOrdinaryThen(ctx, promiseIdx: mark, onFIdx: onFIdx, onRIdx: onRIdx)
        }

        let speciesCtor = try promiseSpeciesConstructor(ctx, tempRoot(at: mark))
        if sameValue(speciesCtor, defaultCtor) {
            return try promisePerformOrdinaryThen(ctx, promiseIdx: mark, onFIdx: onFIdx, onRIdx: onRIdx)
        }
        let cap = try promiseNewCapability(ctx, ctor: speciesCtor)
        let capBoxPtr = try allocObjectCell(inlineCap: 4, proto: .null)
        let capBoxIdx = pushTempRoot(.object(capBoxPtr))
        try defineOwnProperty(tempRoot(at: capBoxIdx), atomId: ctx.atomCapRes, value: tempRoot(at: cap.resIdx), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: capBoxIdx), atomId: ctx.atomCapRej, value: tempRoot(at: cap.rejIdx), attrs: .defaultData)
        try promiseAddReaction(ctx, promiseIdx: mark, onFIdx: onFIdx, onRIdx: onRIdx, childIdx: capBoxIdx)
        return tempRoot(at: cap.pIdx)
    }

    private func promiseFinallyImpl(_ ctx: PromiseRealmContext, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        guard thisVal.isObject || thisVal.isClosure else {
            throw VMError.jsException("TypeError: Promise.prototype.finally called on non-object")
        }
        let onFinally = args.isEmpty ? .undefined : args[0]
        let mark = pushTempRoot(thisVal)
        let fIdx = pushTempRoot(onFinally)
        defer { popTempRoots(to: mark) }
        let defaultCtor = getOldIntrinsicRoot(ctx.promiseCtorRoot)
        if promiseIsPristineWithDefaultThen(ctx, tempRoot(at: mark), defaultCtor: defaultCtor) {
            guard isCallable(tempRoot(at: fIdx)) else {
                return try promisePerformOrdinaryThen(ctx, promiseIdx: mark, onFIdx: fIdx, onRIdx: fIdx)
            }
            let execFn = getOldIntrinsicRoot(ctx.finallyExecRoot)
            let onFul = try promiseAllocClosureWithUpvalues(fnId: ctx.item4FnId, upvalues: [defaultCtor, tempRoot(at: fIdx), .bool(false), execFn])
            let onFulIdx = pushTempRoot(onFul)
            let onRej = try promiseAllocClosureWithUpvalues(fnId: ctx.item4FnId, upvalues: [defaultCtor, tempRoot(at: fIdx), .bool(true), execFn])
            let onRejIdx = pushTempRoot(onRej)
            return try promisePerformOrdinaryThen(ctx, promiseIdx: mark, onFIdx: onFulIdx, onRIdx: onRejIdx)
        }
        let speciesCtor = try promiseSpeciesConstructor(ctx, tempRoot(at: mark))
        let cIdx = pushTempRoot(speciesCtor)
        guard isCallable(tempRoot(at: fIdx)) else {
            let thenFn = try getPropertyThrowing(tempRoot(at: mark), atomId: ctx.thenAtom)
            return try call(thenFn, thisVal: tempRoot(at: mark), args: [tempRoot(at: fIdx), tempRoot(at: fIdx)])
        }
        let execFn = getOldIntrinsicRoot(ctx.finallyExecRoot)
        let onFul = try promiseAllocClosureWithUpvalues(fnId: ctx.item4FnId, upvalues: [tempRoot(at: cIdx), tempRoot(at: fIdx), .bool(false), execFn])
        let onFulIdx = pushTempRoot(onFul)
        let onRej = try promiseAllocClosureWithUpvalues(fnId: ctx.item4FnId, upvalues: [tempRoot(at: cIdx), tempRoot(at: fIdx), .bool(true), execFn])
        let onRejIdx = pushTempRoot(onRej)
        let thenFn = try getPropertyThrowing(tempRoot(at: mark), atomId: ctx.thenAtom)
        return try call(thenFn, thisVal: tempRoot(at: mark), args: [tempRoot(at: onFulIdx), tempRoot(at: onRejIdx)])
    }

    private func promiseAwaitDirectImpl(_ ctx: PromiseRealmContext, awaited: JSValue, resumeCl: JSValue) throws {
        if !awaited.isObject && !awaited.isClosure {
            queueMicrotask(resumeCl, arg0: awaited, swallowJSException: true)
            return
        }
        let pCtor = getOldIntrinsicRoot(ctx.promiseCtorRoot)
        if promiseIsPristineIntrinsic(ctx, awaited, defaultCtor: pCtor),
           let stVal = promiseReadSlot(awaited, expectedShape: ctx.promiseShapeId, slot: 0) {
            let st = Int(stVal.asNumber ?? 0)
            if st == 1 || (st == 2 && promiseUnhandledMark(ctx, awaited) == nil) {
                let resVal = promiseReadSlot(awaited, expectedShape: ctx.promiseShapeId, slot: 1) ?? .undefined
                queueMicrotaskWithFlags(
                    resumeCl, arg0: resVal, swallowJSException: true,
                    flags: st == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
                )
                return
            }
        }
        let mark = pushTempRoot(awaited)
        let clIdx = pushTempRoot(resumeCl)
        defer { popTempRoots(to: mark) }
        let p: JSValue
        do {
            p = try promiseResolveHelper(ctx, ctor: pCtor, value: tempRoot(at: mark))
        } catch VMError.jsException(let msg) {
            let err: JSValue
            if hasPendingJSException {
                hasPendingJSException = false
                err = JSValue(raw: statePtr.pointee.exception)
            } else {
                err = try makeErrorFromExceptionMessage(msg)
            }
            queueMicrotaskWithFlags(tempRoot(at: clIdx), arg0: err, swallowJSException: true, flags: CH_MICROTASK_FLAG_ARG1_TRUE)
            return
        }
        let pIdx = pushTempRoot(p)
        let stVal = promiseReadSlot(tempRoot(at: pIdx), expectedShape: ctx.promiseShapeId, slot: 0)
            ?? getProperty(tempRoot(at: pIdx), atomId: ctx.stateAtom)
        let st = Int(stVal.asNumber ?? 0)
        if st == 0 {
            try promiseAppendReaction(ctx, promiseIdx: pIdx, recIdx: clIdx)
        } else {
            if st == 2 { try promiseTrackHandler(ctx, promiseIdx: pIdx) }
            let resVal = promiseReadSlot(tempRoot(at: pIdx), expectedShape: ctx.promiseShapeId, slot: 1)
                ?? getProperty(tempRoot(at: pIdx), atomId: ctx.resultAtom)
            queueMicrotaskWithFlags(
                tempRoot(at: clIdx), arg0: resVal, swallowJSException: true,
                flags: st == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
            )
        }
    }

    private func promiseAwaitThenImpl(_ ctx: PromiseRealmContext, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        let awaited = args.isEmpty ? .undefined : args[0]
        let onFulfilled = args.count > 1 ? args[1] : .undefined
        let isDirectStep = args.count == 2 && onFulfilled.isClosure
        let onRejected = args.count > 2 ? args[2] : .undefined
        if !awaited.isObject && !awaited.isClosure {
            if isCallable(onFulfilled) {
                queueMicrotask(onFulfilled, arg0: awaited, swallowJSException: true)
            }
            return .undefined
        }
        let pCtor = getOldIntrinsicRoot(ctx.promiseCtorRoot)
        if promiseIsPristineIntrinsic(ctx, awaited, defaultCtor: pCtor),
           let stVal = promiseReadSlot(awaited, expectedShape: ctx.promiseShapeId, slot: 0) {
            let st = Int(stVal.asNumber ?? 0)
            if st == 1 || (st == 2 && promiseUnhandledMark(ctx, awaited) == nil) {
                let resVal = promiseReadSlot(awaited, expectedShape: ctx.promiseShapeId, slot: 1) ?? .undefined
                if isDirectStep {
                    queueMicrotaskWithFlags(
                        onFulfilled, arg0: resVal, swallowJSException: true,
                        flags: st == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
                    )
                } else {
                    let handler = (st == 1) ? onFulfilled : onRejected
                    if isCallable(handler) {
                        queueMicrotask(handler, arg0: resVal, swallowJSException: true)
                    }
                }
                return .undefined
            }
        }
        let mark = pushTempRoot(awaited)
        let onFIdx = pushTempRoot(onFulfilled)
        let onRIdx = pushTempRoot(onRejected)
        defer { popTempRoots(to: mark) }
        let p = try promiseResolveHelper(ctx, ctor: pCtor, value: tempRoot(at: mark))
        let pIdx = pushTempRoot(p)
        let stVal = promiseReadSlot(tempRoot(at: pIdx), expectedShape: ctx.promiseShapeId, slot: 0)
            ?? getProperty(tempRoot(at: pIdx), atomId: ctx.stateAtom)
        let st = Int(stVal.asNumber ?? 0)
        if st == 0 {
            if isDirectStep {
                try promiseAppendReaction(ctx, promiseIdx: pIdx, recIdx: onFIdx)
            } else {
                var fastRec: UInt64 = CH_ETAG_UNDEFINED
                let recIdx: Int
                if !heap.gcStress && statePtr.pointee.nurseryPtr == heap.nurseryPtr &&
                    ch_promise_alloc_reaction_fast(
                        statePtr, ctx.recShapeId,
                        tempRoot(at: onFIdx).raw, tempRoot(at: onRIdx).raw, CH_ETAG_UNDEFINED,
                        -1, &fastRec
                    ) != 0 {
                    syncFromC()
                    recIdx = pushTempRoot(JSValue(raw: fastRec))
                } else {
                    let recPtr = try allocObjectCell(inlineCap: 4, proto: .null)
                    recIdx = pushTempRoot(.object(recPtr))
                    syncFromC()
                    let svF = try heap.packSmallValue(tempRoot(at: onFIdx), roots: self)
                    let svR = try heap.packSmallValue(tempRoot(at: onRIdx), roots: self)
                    let curRecPtr = tempRoot(at: recIdx).asPtr!
                    let rawRec = heap.rawPtr(curRecPtr)
                    rawRec.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = ctx.recShapeId
                    let slots = rawRec.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                    slots[0] = svF.raw
                    slots[1] = svR.raw
                    slots[2] = CH_SV_UNDEFINED
                    heap.writeBarrier(container: curRecPtr.raw, stored: svF)
                    heap.writeBarrier(container: curRecPtr.raw, stored: svR)
                    syncToC()
                }
                try promiseAppendReaction(ctx, promiseIdx: pIdx, recIdx: recIdx)
            }
        } else {
            if st == 2 { try promiseTrackHandler(ctx, promiseIdx: pIdx) }
            let resVal = promiseReadSlot(tempRoot(at: pIdx), expectedShape: ctx.promiseShapeId, slot: 1)
                ?? getProperty(tempRoot(at: pIdx), atomId: ctx.resultAtom)
            if isDirectStep {
                queueMicrotaskWithFlags(
                    tempRoot(at: onFIdx), arg0: resVal, swallowJSException: true,
                    flags: st == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
                )
            } else {
                let handler = st == 1 ? tempRoot(at: onFIdx) : tempRoot(at: onRIdx)
                if isCallable(handler) {
                    queueMicrotask(handler, arg0: resVal, swallowJSException: true)
                }
            }
        }
        return .undefined
    }

    private func promiseBeginCombinator(_ ctx: PromiseRealmContext, ctorIdx: Int, kind: UInt32) throws -> PromiseCombinator {
        let isIntrinsic = sameValue(tempRoot(at: ctorIdx), getOldIntrinsicRoot(ctx.promiseCtorRoot))
        let promiseIdx, resolveIdx, rejectIdx: Int
        if isIntrinsic {
            promiseIdx = pushTempRoot(try promiseAlloc(ctx))
            resolveIdx = pushTempRoot(.undefined)
            rejectIdx = pushTempRoot(.undefined)
        } else {
            (promiseIdx, resolveIdx, rejectIdx) = try promiseNewCapability(ctx, ctor: tempRoot(at: ctorIdx))
        }
        let boxIdx = try promiseAllocBox(ctx, promiseIdx: promiseIdx, inlineCap: UInt16(CH_COMB_KEYS) + 1)
        try promiseSetCombSlot(ctx, boxIdx: boxIdx, CH_COMB_REMAINING, .number(1))
        try promiseSetCombSlot(ctx, boxIdx: boxIdx, CH_COMB_KIND, .number(Double(kind)))
        if !isIntrinsic {
            try promiseSetCombSlot(ctx, boxIdx: boxIdx, CH_COMB_FINISH, tempRoot(at: kind == CH_COMB_KIND_ANY ? rejectIdx : resolveIdx))
        }
        return PromiseCombinator(
            kind: kind, ctorIdx: ctorIdx, promiseIdx: promiseIdx, boxIdx: boxIdx,
            resolveIdx: resolveIdx, rejectIdx: rejectIdx, isIntrinsic: isIntrinsic
        )
    }

    private func promiseOpenCombinator(_ ctx: PromiseRealmContext, _ comb: inout PromiseCombinator) throws {
        let promiseResolve = try promiseGetResolve(tempRoot(at: comb.ctorIdx))
        comb.promiseResolveIdx = pushTempRoot(promiseResolve)
        comb.callsPromiseResolve = !(ctx.isMainRealm && comb.isIntrinsic && nativeFastKind(of: promiseResolve) == CH_NATIVE_FAST_PROMISE_RESOLVE)
    }

    private func promiseAddCombinatorElement(_ ctx: PromiseRealmContext, _ comb: PromiseCombinator, index: Int, item: JSValue) throws {
        let mark = pushTempRoot(item)
        defer { popTempRoots(to: mark) }
        if case let values = promiseCombSlot(ctx, boxIdx: comb.boxIdx, CH_COMB_VALUES), values.isObject {
            try arrayPush(arrayVal: values, element: .undefined)
        }
        let promise = comb.callsPromiseResolve
            ? try call(tempRoot(at: comb.promiseResolveIdx), thisVal: tempRoot(at: comb.ctorIdx), args: [tempRoot(at: mark)])
            : try promiseResolveHelper(ctx, ctor: tempRoot(at: comb.ctorIdx), value: tempRoot(at: mark))
        let pIdx = pushTempRoot(promise)
        if comb.kind != CH_COMB_KIND_RACE {
            let remaining = (promiseCombSlot(ctx, boxIdx: comb.boxIdx, CH_COMB_REMAINING).asNumber ?? 1) + 1
            try promiseSetCombSlot(ctx, boxIdx: comb.boxIdx, CH_COMB_REMAINING, .number(remaining))
        }
        if comb.isIntrinsic, promiseIsPristineWithDefaultThen(ctx, promise, defaultCtor: getOldIntrinsicRoot(ctx.promiseCtorRoot)) {
            let undefIdx = pushTempRoot(.undefined)
            try promiseAddReaction(ctx, promiseIdx: pIdx, onFIdx: undefIdx, onRIdx: undefIdx, childIdx: comb.boxIdx, element: index)
            return
        }
        if tempRoot(at: comb.resolveIdx).isUndefined {
            let (resolve, reject) = try promiseMakeResolveRejectPair(ctx, boxIdx: comb.boxIdx)
            tempRoots[comb.resolveIdx] = resolve
            tempRoots[comb.rejectIdx] = reject
        }
        var onFulfilledIdx = comb.resolveIdx
        var onRejectedIdx = comb.rejectIdx
        if comb.kind != CH_COMB_KIND_RACE {
            let calledIdx = pushTempRoot(.object(try allocObjectCell(inlineCap: 2, proto: .null)))
            try setProperty(tempRoot(at: calledIdx), atomId: ctx.atomCalled, value: .bool(false))
            if comb.kind != CH_COMB_KIND_ANY {
                onFulfilledIdx = pushTempRoot(try promiseAllocClosureWithUpvalues(fnId: ctx.item4FnId, upvalues: [
                    tempRoot(at: comb.boxIdx), .number(Double(index)), tempRoot(at: calledIdx), getOldIntrinsicRoot(ctx.combItemRoot),
                ]))
            }
            if comb.kind != CH_COMB_KIND_ALL, comb.kind != CH_COMB_KIND_ALL_KEYED {
                onRejectedIdx = pushTempRoot(try promiseAllocClosureWithUpvalues(fnId: ctx.item4FnId, upvalues: [
                    tempRoot(at: comb.boxIdx), .number(Double(-1 - index)), tempRoot(at: calledIdx), getOldIntrinsicRoot(ctx.combItemRoot),
                ]))
            }
        }
        let thenFn = try getPropertyThrowing(tempRoot(at: pIdx), atomId: ctx.thenAtom)
        _ = try call(thenFn, thisVal: tempRoot(at: pIdx), args: [tempRoot(at: onFulfilledIdx), tempRoot(at: onRejectedIdx)])
    }

    private func promiseFailCombinator(_ ctx: PromiseRealmContext, _ comb: PromiseCombinator, errorIdx: Int) throws {
        if comb.isIntrinsic {
            try promiseSettleBox(ctx, boxIdx: comb.boxIdx, state: 2, valueIdx: errorIdx)
        } else {
            _ = try call(tempRoot(at: comb.rejectIdx), thisVal: .undefined, args: [tempRoot(at: errorIdx)])
        }
    }

    private func promiseRunCombinator(_ ctx: PromiseRealmContext, thisVal: JSValue, iterableArg: JSValue, kind: UInt32) throws -> JSValue {
        guard thisVal.isObject || thisVal.isClosure else {
            throw VMError.jsException("TypeError: Promise combinator called on non-object")
        }
        let mark = pushTempRoot(thisVal)
        let argIdx = pushTempRoot(iterableArg)
        defer { popTempRoots(to: mark) }
        var comb = try promiseBeginCombinator(ctx, ctorIdx: mark, kind: kind)

        var iterIdx = -1
        var iterDone = true
        do {
            try promiseOpenCombinator(ctx, &comb)
            let src = tempRoot(at: argIdx)
            if src.isNull || src.isUndefined {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let iterMethod = try getPropertyThrowing(src, atomId: ctx.iterSymAtom)
            guard isCallable(iterMethod) else {
                throw VMError.jsException("TypeError: Argument is not iterable")
            }
            let nextIdx: Int
            (iterIdx, nextIdx) = try openIterator(itemsIdx: argIdx, methodIdx: pushTempRoot(iterMethod))
            if kind != CH_COMB_KIND_RACE {
                try promiseSetCombSlot(ctx, boxIdx: comb.boxIdx, CH_COMB_VALUES, allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
            }
            var index = 0
            while let item = try iteratorStepValue(iterIdx: iterIdx, nextIdx: nextIdx) {
                iterDone = false
                try promiseAddCombinatorElement(ctx, comb, index: index, item: item)
                iterDone = true
                index += 1
            }
            if kind != CH_COMB_KIND_RACE { try promiseCountCombinatorElement(ctx, boxIdx: comb.boxIdx, kind: kind) }
        } catch {
            let errorIdx = pushTempRoot(promiseCaptureThrown(error))
            if !iterDone { iteratorCloseAbrupt(tempRoot(at: iterIdx)) }
            try promiseFailCombinator(ctx, comb, errorIdx: errorIdx)
        }
        return tempRoot(at: comb.promiseIdx)
    }

    private func promiseRunKeyedCombinator(_ ctx: PromiseRealmContext, thisVal: JSValue, promisesArg: JSValue, settled: Bool) throws -> JSValue {
        guard thisVal.isObject || thisVal.isClosure else {
            throw VMError.jsException("TypeError: Promise combinator called on non-object")
        }
        let mark = pushTempRoot(thisVal)
        let argIdx = pushTempRoot(promisesArg)
        defer { popTempRoots(to: mark) }
        let kind = settled ? CH_COMB_KIND_ALL_SETTLED_KEYED : CH_COMB_KIND_ALL_KEYED
        var comb = try promiseBeginCombinator(ctx, ctorIdx: mark, kind: kind)

        do {
            try promiseOpenCombinator(ctx, &comb)
            let src = tempRoot(at: argIdx)
            guard src.isObject || src.isClosure else {
                throw VMError.jsException("TypeError: Argument to keyed Promise combinator must be an object")
            }

            let allKeys: JSValue
            if isProxyValue(src) {
                allKeys = try proxyOwnKeys(proxy: src)
            } else {
                let names = try ownPropertyNamesArray(src, onlyEnumerable: false)
                let nIdx = pushTempRoot(names)
                let syms = try ownPropertySymbolsArray(tempRoot(at: argIdx))
                let sIdx = pushTempRoot(syms)
                let slen = getArrayLikeLength(syms)
                for i in 0..<slen {
                    let s = getIndexedElement(tempRoot(at: sIdx), index: i)
                    try arrayPush(arrayVal: tempRoot(at: nIdx), element: s)
                }
                allKeys = tempRoot(at: nIdx)
                popTempRoots(to: nIdx)
            }
            let allKeysIdx = pushTempRoot(allKeys)
            let keyCount = getArrayLikeLength(allKeys)

            try promiseSetCombSlot(ctx, boxIdx: comb.boxIdx, CH_COMB_KEYS, allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
            try promiseSetCombSlot(ctx, boxIdx: comb.boxIdx, CH_COMB_VALUES, allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
            var index = 0
            for ki in 0..<keyCount {
                let kVal = getIndexedElement(tempRoot(at: allKeysIdx), index: ki)
                let kValIdx = pushTempRoot(kVal)
                let keyStr = try toPropertyKey(tempRoot(at: kValIdx))
                guard let desc = try getOwnPropertyDescriptorInfo(tempRoot(at: argIdx), key: keyStr) else {
                    popTempRoots(to: kValIdx)
                    continue
                }
                let isEnum: Bool
                switch desc {
                case .data(_, let attrs), .accessor(_, _, let attrs):
                    isEnum = attrs.contains(.enumerable)
                }
                if !isEnum {
                    popTempRoots(to: kValIdx)
                    continue
                }
                let propVal = try getPropertyThrowing(tempRoot(at: argIdx), atomId: internAtom(keyStr))
                let propIdx = pushTempRoot(propVal)
                if case let keys = promiseCombSlot(ctx, boxIdx: comb.boxIdx, CH_COMB_KEYS), keys.isObject {
                    try arrayPush(arrayVal: keys, element: tempRoot(at: kValIdx))
                }
                try promiseAddCombinatorElement(ctx, comb, index: index, item: tempRoot(at: propIdx))
                popTempRoots(to: kValIdx)
                index += 1
            }
            try promiseCountCombinatorElement(ctx, boxIdx: comb.boxIdx, kind: kind)
        } catch {
            try promiseFailCombinator(ctx, comb, errorIdx: pushTempRoot(promiseCaptureThrown(error)))
        }
        return tempRoot(at: comb.promiseIdx)
    }

    // MARK: - Install Promise Built-in

    func installPromiseBuiltin() throws {
        try defineMethod(.object(globalObject), "queueMicrotask", length: 1) { vm, _, args in
            guard let cb = args.first, cb.isClosure || vm.isNativeFunction(cb) else {
                throw VMError.jsException("TypeError: queueMicrotask callback must be a function")
            }
            vm.queueMicrotask(cb)
            return .undefined
        }

        let stateAtom = internAtom(JSVM.promiseStateAtomName)
        let resultAtom = internAtom(JSVM.promiseResultAtomName)
        let reactionsAtom = internAtom(JSVM.promiseReactionsAtomName)
        let atomS = internAtom("s")
        let atomV = internAtom("v")
        let atomF = internAtom("f")
        let atomR = internAtom("r")
        let atomChild = internAtom("c")
        let atomP = internAtom("p")
        let atomDone = internAtom("done")

        let promiseHelperMod = BytecodeModule(
            functions: [
                // 0: resolve(v) -> uv[1](uv[0], 1, v)
                FunctionBytecode(
                    name: "", numRegs: 5, numParams: 1, formalLength: 1, isNonConstructor: true, numUpvalues: 2, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.asbx(CH_OP_LOAD_INT, a: 3, sbx: 1),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 3),
                        Insn.abc(CH_OP_RET, a: 1),
                    ], consts: []
                ),
                // 1: reject(r) -> uv[1](uv[0], 2, r)
                FunctionBytecode(
                    name: "", numRegs: 5, numParams: 1, formalLength: 1, isNonConstructor: true, numUpvalues: 2, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.asbx(CH_OP_LOAD_INT, a: 3, sbx: 2),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 3),
                        Insn.abc(CH_OP_RET, a: 1),
                    ], consts: []
                ),
                // 2: finallyFul(v) -> uv[0](); return v
                FunctionBytecode(
                    name: "", numRegs: 2, numParams: 1, formalLength: 1, isNonConstructor: true, numUpvalues: 1, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 0),
                        Insn.abc(CH_OP_RET, a: 0),
                    ], consts: []
                ),
                // 3: finallyRej(e) -> uv[0](); throw e
                FunctionBytecode(
                    name: "", numRegs: 2, numParams: 1, formalLength: 1, isNonConstructor: true, numUpvalues: 1, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 0),
                        Insn.abc(CH_OP_THROW, a: 0),
                    ], consts: []
                ),
                // 4: allItem(v) -> uv[2](uv[0], uv[1], v)
                FunctionBytecode(
                    name: "", numRegs: 5, numParams: 1, formalLength: 1, isNonConstructor: true, numUpvalues: 3, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 2),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 1),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 3),
                        Insn.abc(CH_OP_RET, a: 1),
                    ], consts: []
                ),
                // 5: capExec(res, rej) -> uv[1](uv[0], res, rej)
                FunctionBytecode(
                    name: "", numRegs: 6, numParams: 2, formalLength: 2, isNonConstructor: true, numUpvalues: 2, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 0),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_MOVE, a: 5, b: 1),
                        Insn.abc(CH_OP_CALL, a: 2, b: 2, c: 3),
                        Insn.abc(CH_OP_RET, a: 2),
                    ], consts: []
                ),
                // 6: item4(v) -> uv[3](uv[0], uv[1], uv[2], v)
                FunctionBytecode(
                    name: "", numRegs: 6, numParams: 1, formalLength: 1, isNonConstructor: true, numUpvalues: 4, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 3),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 4, b: 2),
                        Insn.abc(CH_OP_MOVE, a: 5, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 4),
                        Insn.abc(CH_OP_RET, a: 1),
                    ], consts: []
                ),
                // 7: valueThunk() -> return uv[0]
                FunctionBytecode(
                    name: "", numRegs: 1, numParams: 0, formalLength: 0, isNonConstructor: true, numUpvalues: 1, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 0, b: 0),
                        Insn.abc(CH_OP_RET, a: 0),
                    ], consts: []
                ),
                // 8: thrower() -> throw uv[0]
                FunctionBytecode(
                    name: "", numRegs: 1, numParams: 0, formalLength: 0, isNonConstructor: true, numUpvalues: 1, numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 0, b: 0),
                        Insn.abc(CH_OP_THROW, a: 0),
                    ], consts: []
                ),
            ],
            strings: [], atoms: [], entryFunctionId: 0
        )
        let loadedPromiseMod = try loadModule(promiseHelperMod, sourceURL: "<chamois:promise>")

        let pS1 = shapes.transitionAdd(from: shapes.rootShapeId, atomId: stateAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        let pS2 = shapes.transitionAdd(from: pS1, atomId: resultAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        let promiseShapeId = shapes.transitionAdd(from: pS2, atomId: reactionsAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape

        let bS1 = shapes.transitionAdd(from: shapes.rootShapeId, atomId: atomP, inlineCap: ShapeTable.allInline).nextShape
        let boxShapeId = shapes.transitionAdd(from: bS1, atomId: atomDone, inlineCap: ShapeTable.allInline).nextShape

        let recS1 = shapes.transitionAdd(from: shapes.rootShapeId, atomId: atomF, inlineCap: ShapeTable.allInline).nextShape
        let recS2 = shapes.transitionAdd(from: recS1, atomId: atomR, inlineCap: ShapeTable.allInline).nextShape
        let recShapeId = shapes.transitionAdd(from: recS2, atomId: atomChild, inlineCap: ShapeTable.allInline).nextShape

        // @ref LLP 0006#stateless-snapshot-keys-and-module-namespaces -- no `HostRoot` here: forks and restored VMs share `ctx`
        let ctx = PromiseRealmContext(
            isMainRealm: activeRealmId == 0,
            stateAtom: stateAtom, resultAtom: resultAtom, reactionsAtom: reactionsAtom,
            atomS: atomS, atomV: atomV, atomF: atomF, atomR: atomR, atomChild: atomChild, atomP: atomP, atomDone: atomDone,
            thenAtom: internAtom("then"),
            constructorAtom: internAtom("constructor"),
            resolveAtom: internAtom("resolve"),
            speciesAtom: internAtom("\(JSVM.symPrefix)species"),
            atomCapRes: internAtom("\(JSVM.internalPrefix)capRes"),
            atomCapRej: internAtom("\(JSVM.internalPrefix)capRej"),
            atomCalled: internAtom("\(JSVM.internalPrefix)called"),
            iterSymAtom: internAtom(JSVM.symIterator),
            resolveFnId: loadedPromiseMod.baseFnId + 0,
            rejectFnId: loadedPromiseMod.baseFnId + 1,
            capExecFnId: loadedPromiseMod.baseFnId + 5,
            item4FnId: loadedPromiseMod.baseFnId + 6,
            valueThunkFnId: loadedPromiseMod.baseFnId + 7,
            throwerFnId: loadedPromiseMod.baseFnId + 8,
            promiseShapeId: promiseShapeId, boxShapeId: boxShapeId, recShapeId: recShapeId
        )

        let settleBoxNative = try registerNativeFunction({ vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let valIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            try vm.promiseSettleBox(ctx, boxIdx: mark, state: Int(args[1].asNumber ?? 1), valueIdx: valIdx)
            return .undefined
        }, name: "", length: 3)
        ctx.settleBoxRoot = pinOldIntrinsicRoot(settleBoxNative)
        if ctx.isMainRealm { setNativeFastKind(settleBoxNative, CH_NATIVE_FAST_PROMISE_SETTLE) }

        let reactionRunnerNative = try registerNativeFunction({ vm, _, args in
            guard let box = args.first else { return .undefined }
            let mark = vm.pushTempRoot(box)
            defer { vm.popTempRoots(to: mark) }
            let state = Int(vm.getProperty(box, atomId: ctx.atomS).asNumber ?? 0)
            let value = vm.getProperty(vm.tempRoot(at: mark), atomId: ctx.atomV)
            try vm.promiseRunReaction(ctx, rec: vm.getProperty(vm.tempRoot(at: mark), atomId: ctx.atomR), state: state, value: value)
            return .undefined
        }, name: "", length: 1)
        ctx.reactionRunnerRoot = pinOldIntrinsicRoot(reactionRunnerNative)

        let thenableRunnerNative = try registerNativeFunction({ vm, _, args in
            guard let box = args.first else { return .undefined }
            let mark = vm.pushTempRoot(box)
            defer { vm.popTempRoots(to: mark) }
            let b = vm.tempRoot(at: mark)
            let pIdx = vm.pushTempRoot(vm.getProperty(b, atomId: ctx.atomP))
            let tIdx = vm.pushTempRoot(vm.getProperty(b, atomId: ctx.atomV))
            try vm.promiseCallThen(ctx, then: vm.getProperty(b, atomId: ctx.atomF), thenableIdx: tIdx, promiseIdx: pIdx)
            return .undefined
        }, name: "", length: 1)
        ctx.thenableRunnerRoot = pinOldIntrinsicRoot(thenableRunnerNative)

        let capExecNative = try registerNativeFunction({ vm, _, args in
            guard args.count >= 1 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let r1 = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let r2 = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            if !vm.getProperty(vm.tempRoot(at: mark), atomId: ctx.atomCapRes).isUndefined ||
                !vm.getProperty(vm.tempRoot(at: mark), atomId: ctx.atomCapRej).isUndefined {
                throw VMError.jsException("TypeError: Promise resolve or reject function already set")
            }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: ctx.atomCapRes, value: vm.tempRoot(at: r1))
            try vm.setProperty(vm.tempRoot(at: mark), atomId: ctx.atomCapRej, value: vm.tempRoot(at: r2))
            return .undefined
        }, name: "", length: 2)
        ctx.capExecRoot = pinOldIntrinsicRoot(capExecNative)

        let combItemNative = try registerNativeFunction({ vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let gIdx = vm.pushTempRoot(args[2])
            let vIdx = vm.pushTempRoot(args.count > 3 ? args[3] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let index = Int(args[1].asNumber ?? 0)
            if vm.isTruthy(vm.getProperty(vm.tempRoot(at: gIdx), atomId: ctx.atomCalled)) { return .undefined }
            try vm.setProperty(vm.tempRoot(at: gIdx), atomId: ctx.atomCalled, value: .bool(true))
            try vm.promiseCombinatorStep(ctx, boxIdx: mark, index: index < 0 ? -1 - index : index, state: index < 0 ? 2 : 1, valueIdx: vIdx)
            return .undefined
        }, name: "", length: 4)
        ctx.combItemRoot = pinOldIntrinsicRoot(combItemNative)

        let promiseCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Promise constructor cannot be invoked without 'new'")
        }, name: "Promise", length: 1, isConstructor: true, constructor: { vm, _, args in
            guard let executor = args.first, vm.isCallable(executor) else {
                throw VMError.jsException("TypeError: Promise resolver is not a function")
            }
            let mark = vm.pushTempRoot(executor)
            defer { vm.popTempRoots(to: mark) }
            let pIdx = vm.pushTempRoot(try vm.promiseAlloc(ctx))
            let (resFn, rejFn) = try vm.promiseMakeResolveRejectPair(ctx, promise: vm.tempRoot(at: pIdx))
            let r1 = vm.pushTempRoot(resFn)
            let r2 = vm.pushTempRoot(rejFn)
            let (ok, errVal) = vm.callPreservingException(vm.tempRoot(at: mark), thisVal: .undefined, args: [vm.tempRoot(at: r1), vm.tempRoot(at: r2)])
            if !ok {
                _ = try vm.call(vm.tempRoot(at: r2), thisVal: .undefined, args: [errVal])
            }
            return vm.tempRoot(at: pIdx)
        }, prototype: promiseProto)
        if ctx.isMainRealm { setNativeFastKind(promiseCtor, CH_NATIVE_FAST_PROMISE_CTOR) }

        let promiseSpeciesGetter: NativeFunction = { _, thisVal, _ in thisVal }
        try defineAccessorValue(
            on: promiseCtor,
            name: "\(JSVM.symPrefix)species",
            getter: promiseSpeciesGetter,
            setter: nil,
            getterValue: try registerNativeFunction(promiseSpeciesGetter, name: "get [Symbol.species]", length: 0),
            attrs: [.configurable]
        )

        let pProtoVal = JSValue.object(promiseProto)
        ctx.promiseCtorRoot = pinOldIntrinsicRoot(promiseCtor)
        try defineBuiltin(pProtoVal, name: "constructor", value: promiseCtor, attrs: .builtinMethod)
        try defineBuiltin(pProtoVal, name: JSVM.symToStringTag, value: try allocString("Promise", oldGen: true), attrs: .builtinMeta)

        let finallyExecNative = try registerNativeFunction({ vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let fIdx = vm.pushTempRoot(args[1])
            let vIdx = vm.pushTempRoot(args[3])
            defer { vm.popTempRoots(to: mark) }
            let isReject = vm.isTruthy(args[2])
            let result = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [])
            let resIdx = vm.pushTempRoot(result)
            let pIdx = vm.pushTempRoot(try vm.promiseResolveHelper(ctx, ctor: vm.tempRoot(at: mark), value: vm.tempRoot(at: resIdx)))
            let thunk = try vm.promiseAllocClosureWithUpvalues(fnId: isReject ? ctx.throwerFnId : ctx.valueThunkFnId, upvalues: [vm.tempRoot(at: vIdx)])
            let thIdx = vm.pushTempRoot(thunk)
            let defaultCtor = vm.getOldIntrinsicRoot(ctx.promiseCtorRoot)
            if vm.promiseIsPristineWithDefaultThen(ctx, vm.tempRoot(at: pIdx), defaultCtor: defaultCtor) {
                let undefIdx = vm.pushTempRoot(.undefined)
                return try vm.promisePerformOrdinaryThen(ctx, promiseIdx: pIdx, onFIdx: thIdx, onRIdx: undefIdx)
            }
            let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: ctx.thenAtom)
            return try vm.call(thenFn, thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: thIdx)])
        }, name: "", length: 4)
        ctx.finallyExecRoot = pinOldIntrinsicRoot(finallyExecNative)

        let promiseThenFn = try registerNativeFunction({ vm, thisVal, args in
            try vm.promiseThenImpl(ctx, thisVal: thisVal, args: args)
        }, name: "then", length: 2)
        ctx.defaultThenFnRoot = pinOldIntrinsicRoot(promiseThenFn)
        if ctx.isMainRealm { setNativeFastKind(promiseThenFn, CH_NATIVE_FAST_PROMISE_THEN) }
        try defineBuiltin(pProtoVal, name: "then", value: promiseThenFn, attrs: .builtinMethod)

        try defineMethod(pProtoVal, "catch", length: 1) { vm, thisVal, args in
            let onRejected = args.isEmpty ? .undefined : args[0]
            let mark = vm.pushTempRoot(thisVal)
            let rIdx = vm.pushTempRoot(onRejected)
            defer { vm.popTempRoots(to: mark) }
            let defaultCtor = vm.getOldIntrinsicRoot(ctx.promiseCtorRoot)
            if vm.promiseIsPristineWithDefaultThen(ctx, vm.tempRoot(at: mark), defaultCtor: defaultCtor) {
                let undefIdx = vm.pushTempRoot(.undefined)
                return try vm.promisePerformOrdinaryThen(ctx, promiseIdx: mark, onFIdx: undefIdx, onRIdx: rIdx)
            }
            let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: ctx.thenAtom)
            return try vm.call(thenFn, thisVal: vm.tempRoot(at: mark), args: [.undefined, vm.tempRoot(at: rIdx)])
        }
        if ctx.isMainRealm { setNativeFastKind(getProperty(pProtoVal, atomId: internAtom("catch")), CH_NATIVE_FAST_PROMISE_CATCH) }

        try defineMethod(pProtoVal, "finally", length: 1) { vm, thisVal, args in
            try vm.promiseFinallyImpl(ctx, thisVal: thisVal, args: args)
        }

        try defineMethod(promiseCtor, "resolve", length: 1) { vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise.resolve called on non-object")
            }
            return try vm.promiseResolveHelper(ctx, ctor: thisVal, value: args.isEmpty ? .undefined : args[0])
        }
        setNativeFastKind(getProperty(promiseCtor, atomId: internAtom("resolve")), CH_NATIVE_FAST_PROMISE_RESOLVE)

        try defineMethod(promiseCtor, "reject", length: 1) { vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise.reject called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let vIdx = vm.pushTempRoot(args.isEmpty ? .undefined : args[0])
            defer { vm.popTempRoots(to: mark) }
            let cap = try vm.promiseNewCapability(ctx, ctor: vm.tempRoot(at: mark))
            _ = try vm.call(vm.tempRoot(at: cap.rejIdx), thisVal: .undefined, args: [vm.tempRoot(at: vIdx)])
            return vm.tempRoot(at: cap.pIdx)
        }
        if ctx.isMainRealm {
            setNativeFastKind(
                getProperty(promiseCtor, atomId: internAtom("reject")),
                CH_NATIVE_FAST_PROMISE_EXT | (CH_PROMISE_EXT_REJECT << 8)
            )
        }

        // Intrinsic Promise helpers for async/await lowering
        try setGlobal("__ch_promise_new", try registerNativeFunction({ vm, _, args in
            guard let exec = args.first, vm.isCallable(exec) else {
                throw VMError.jsException("TypeError: Promise resolver is not a function")
            }
            let mark = vm.pushTempRoot(exec)
            defer { vm.popTempRoots(to: mark) }
            let pIdx = vm.pushTempRoot(try vm.promiseAlloc(ctx))
            let (resFn, rejFn) = try vm.promiseMakeResolveRejectPair(ctx, promise: vm.tempRoot(at: pIdx))
            let r1 = vm.pushTempRoot(resFn)
            let r2 = vm.pushTempRoot(rejFn)
            var callArgs = (vm.tempRoot(at: r1), vm.tempRoot(at: r2))
            let ok: Bool
            var errVal: JSValue = .undefined
            do {
                _ = try withUnsafeBytes(of: &callArgs) { raw in
                    let buf = raw.bindMemory(to: JSValue.self)
                    return try vm.callLocked(vm.tempRoot(at: mark), thisVal: .undefined, args: buf)
                }
                ok = true
            } catch VMError.jsException(let msg) {
                ok = false
                if vm.hasPendingJSException {
                    vm.hasPendingJSException = false
                    errVal = JSValue(raw: vm.statePtr.pointee.exception)
                } else {
                    errVal = (try? vm.makeErrorFromExceptionMessage(msg)) ?? .undefined
                }
            }
            if !ok {
                let eIdx = vm.pushTempRoot(errVal)
                var eArg = vm.tempRoot(at: eIdx)
                _ = try withUnsafePointer(to: &eArg) { ptr in
                    try vm.callLocked(vm.tempRoot(at: r2), thisVal: .undefined, args: UnsafeBufferPointer(start: ptr, count: 1))
                }
            }
            return vm.tempRoot(at: pIdx)
        }, name: "", length: 1))

        let asyncPromiseFn = try registerNativeFunction({ vm, _, _ in
            try vm.promiseAlloc(ctx)
        }, name: "", length: 0)
        setNativeFastKind(asyncPromiseFn, CH_NATIVE_FAST_ASYNC_PROMISE)
        try setGlobal("__ch_async_promise", asyncPromiseFn)

        let asyncResolveFn = try registerNativeFunction({ vm, _, args in
            guard let p = args.first else { return .undefined }
            try vm.promiseSettle(ctx, promise: p, newState: 1, value: args.count > 1 ? args[1] : .undefined)
            return .undefined
        }, name: "", length: 2)
        setNativeFastKind(asyncResolveFn, CH_NATIVE_FAST_ASYNC_RESOLVE)
        try setGlobal("__ch_async_resolve", asyncResolveFn)

        if ctx.isMainRealm {
            self.settlePromiseHook = { vm, p, st, v in try vm.promiseSettle(ctx, promise: p, newState: st, value: v) }
            self.allocPromiseHook = { vm in try vm.promiseAlloc(ctx) }
            self.runReactionHook = { vm, rec, st, v in try vm.promiseRunReaction(ctx, rec: rec, state: st, value: v) }
            self.adoptPromiseHook = { vm, child, p in try vm.promiseAdopt(ctx, child: child, promise: p) }
            self.awaitDirectHook = { vm, awaited, resumeCl in try vm.promiseAwaitDirectImpl(ctx, awaited: awaited, resumeCl: resumeCl) }
        }

        let asyncRejectFn = try registerNativeFunction({ vm, _, args in
            guard let p = args.first else { return .undefined }
            try vm.promiseSettle(ctx, promise: p, newState: 2, value: args.count > 1 ? args[1] : .undefined)
            return .undefined
        }, name: "", length: 2)
        setNativeFastKind(asyncRejectFn, CH_NATIVE_FAST_ASYNC_REJECT)
        try setGlobal("__ch_async_reject", asyncRejectFn)

        let asyncPromiseResolveFn = try registerNativeFunction({ vm, _, args in
            let val = args.isEmpty ? .undefined : args[0]
            if !val.isObject && !val.isClosure {
                return try vm.promiseAlloc(ctx, state: 1, result: val)
            }
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: vIdx) }
            let pIdx = vm.pushTempRoot(try vm.promiseAlloc(ctx))
            try vm.promiseSettle(ctx, promise: vm.tempRoot(at: pIdx), newState: 1, value: vm.tempRoot(at: vIdx))
            return vm.tempRoot(at: pIdx)
        }, name: "", length: 1)
        setNativeFastKind(asyncPromiseResolveFn, CH_NATIVE_FAST_ASYNC_PROMISE_RESOLVE)
        try setGlobal("__ch_promise_resolve", asyncPromiseResolveFn)

        try setGlobal("__ch_promise_reject", try registerNativeFunction({ vm, _, args in
            let mark = vm.pushTempRoot(args.isEmpty ? .undefined : args[0])
            defer { vm.popTempRoots(to: mark) }
            let pIdx = vm.pushTempRoot(try vm.promiseAlloc(ctx))
            try vm.promiseSettle(ctx, promise: vm.tempRoot(at: pIdx), newState: 2, value: vm.tempRoot(at: mark))
            return vm.tempRoot(at: pIdx)
        }, name: "", length: 1))

        let awaitThenFn = try registerNativeFunction({ vm, _, args in
            try vm.promiseAwaitThenImpl(ctx, args: args)
        }, name: "", length: 3)
        setNativeFastKind(awaitThenFn, CH_NATIVE_FAST_AWAIT_THEN)
        try setGlobal("__ch_await_then", awaitThenFn)

        try setGlobal("__ch_perform_promise_then", try registerNativeFunction({ vm, _, args in
            let mark = vm.pushTempRoot(args.isEmpty ? .undefined : args[0])
            let onFIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let onRIdx = vm.pushTempRoot(args.count > 2 ? args[2] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            return try vm.promisePerformOrdinaryThen(ctx, promiseIdx: mark, onFIdx: onFIdx, onRIdx: onRIdx)
        }, name: "", length: 3))

        try defineMethod(promiseCtor, "withResolvers", length: 0) { vm, thisVal, _ in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise.withResolvers called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let cap = try vm.promiseNewCapability(ctx, ctor: vm.tempRoot(at: mark))
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("promise"), value: vm.tempRoot(at: cap.pIdx))
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("resolve"), value: vm.tempRoot(at: cap.resIdx))
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("reject"), value: vm.tempRoot(at: cap.rejIdx))
            return vm.tempRoot(at: outIdx)
        }

        for (name, kind, fastKind) in [
            ("all", CH_COMB_KIND_ALL, CH_NATIVE_FAST_PROMISE_ALL),
            ("allSettled", CH_COMB_KIND_ALL_SETTLED, CH_NATIVE_FAST_PROMISE_ALL_SETTLED),
            ("any", CH_COMB_KIND_ANY, CH_NATIVE_FAST_PROMISE_ANY),
            ("race", CH_COMB_KIND_RACE, CH_NATIVE_FAST_PROMISE_RACE),
        ] {
            let function = try registerNativeFunction({ vm, thisVal, args in
                try vm.promiseRunCombinator(ctx, thisVal: thisVal, iterableArg: args.first ?? .undefined, kind: kind)
            }, name: name, length: 1)
            try defineBuiltin(promiseCtor, name: name, value: function, attrs: .builtinMethod)
            if ctx.isMainRealm { setNativeFastKind(function, fastKind) }
        }

        try defineMethod(promiseCtor, "allKeyed", length: 1) { vm, thisVal, args in
            try vm.promiseRunKeyedCombinator(ctx, thisVal: thisVal, promisesArg: args.first ?? .undefined, settled: false)
        }

        try defineMethod(promiseCtor, "allSettledKeyed", length: 1) { vm, thisVal, args in
            try vm.promiseRunKeyedCombinator(ctx, thisVal: thisVal, promisesArg: args.first ?? .undefined, settled: true)
        }

        try defineMethod(promiseCtor, "try", length: 1) { vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise.try called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            let cb = argRoots.isEmpty ? .undefined : vm.tempRoot(at: argRoots[0])
            let callArgs: [JSValue] = argRoots.count > 1 ? argRoots[1...].map { vm.tempRoot(at: $0) } : []
            let (ok, out) = vm.callPreservingException(cb, thisVal: .undefined, args: callArgs)
            let outIdx = vm.pushTempRoot(out)
            if ok {
                return try vm.promiseResolveHelper(ctx, ctor: vm.tempRoot(at: mark), value: vm.tempRoot(at: outIdx))
            }
            let cap = try vm.promiseNewCapability(ctx, ctor: vm.tempRoot(at: mark))
            _ = try vm.call(vm.tempRoot(at: cap.rejIdx), thisVal: .undefined, args: [vm.tempRoot(at: outIdx)])
            return vm.tempRoot(at: cap.pIdx)
        }

        try defineBuiltin(.object(globalObject), name: "Promise", value: promiseCtor, attrs: .builtinMethod)
        let finalProtoShape = heap.rawPtr(promiseProto).load(as: ChCellHeader.self).extra
        let finalCtorSlot = shapes.lookupSlot(shapeId: finalProtoShape, atomId: ctx.constructorAtom) ?? .max
        let finalThenSlot = shapes.lookupSlot(shapeId: finalProtoShape, atomId: ctx.thenAtom) ?? .max
        ctx.realmPristinePromiseProtoShape = finalProtoShape
        ctx.realmPromiseProtoCtorSlot = finalCtorSlot
        ctx.realmPromiseProtoThenSlot = finalThenSlot
        if let ctorPtr = promiseCtor.asPtr, !ctorPtr.isNull {
            let nf = heap.rawPtr(ctorPtr).load(as: ChNativeFnCell.self)
            if nf.hostId != 0 {
                let propsPtr = HeapPtr32(unchecked: nf.hostId)
                let cPropsShape = heap.rawPtr(propsPtr).load(as: ChCellHeader.self).extra
                ctx.realmPristinePromiseCtorShape = cPropsShape
                let spSlot = shapes.lookupSlot(shapeId: cPropsShape, atomId: ctx.speciesAtom) ?? .max
                ctx.realmPromiseCtorSpeciesSlot = spSlot
                if spSlot != .max, let spSv = promiseReadObjSlotRaw(objPtr: propsPtr, slot: spSlot),
                   (spSv & CH_STAG_MASK) == CH_STAG_OBJECT {
                    let accOff = spSv & ~UInt32(7)
                    if accOff != 0 {
                        let acc = heap.rawPtr(HeapPtr32(unchecked: accOff)).load(as: ChAccessorCell.self)
                        if UInt32(acc.header.kind) == CH_CELL_ACCESSOR &&
                            (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) == 0 {
                            ctx.realmPromiseCtorSpeciesGetterId = acc.getterFnId
                        }
                    }
                }
            }
        }
        if ctx.isMainRealm {
            self.defaultPromiseCtor = promiseCtor
            self.promiseShapeId = promiseShapeId
            self.promiseRecShapeId = recShapeId
            self.promiseBoxShapeId = boxShapeId
            self.promiseSettleFn = settleBoxNative
            self.pristinePromiseProtoThenSlot = finalThenSlot
            self.pristinePromiseCtorSpeciesSlot = ctx.realmPromiseCtorSpeciesSlot
            self.pristinePromiseCtorSpeciesGetterId = ctx.realmPromiseCtorSpeciesGetterId
            self.pristinePromiseProtoShape = finalProtoShape
            self.pristinePromiseProtoCtorSlot = finalCtorSlot
            if let ctorPtr = promiseCtor.asPtr, !ctorPtr.isNull {
                let nf = heap.rawPtr(ctorPtr).load(as: ChNativeFnCell.self)
                if nf.hostId != 0 {
                    let cPropsShape = heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).load(as: ChCellHeader.self).extra
                    self.pristinePromiseCtorShape = cPropsShape
                    self.pristinePromiseCtorResolveSlot = shapes.lookupSlot(shapeId: cPropsShape, atomId: ctx.resolveAtom) ?? .max
                }
            }
            syncToC()
        }
    }
}
