import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - Bound functions (Function.prototype.bind)

/// A bound function is a `CH_CELL_NATIVE_FN` cell with fast kind `CH_NATIVE_FAST_BOUND` (header.aux).
/// Its own-property object (`ChNativeFnCell.hostId`) holds [[BoundTargetFunction]],
/// [[BoundThis]], and [[BoundArguments]] (an array, or undefined when there are none) under
/// internal atoms in slots 0 to 2, then `length` and `name`. The GC traces all of them through
/// hostId, so nothing is pinned and an unreachable bound function is freed like any object.
///
/// When the target's [[Prototype]] is Function.prototype and the VM has one realm, bound functions
/// share the native id `boundFnCallId`, or `boundFnCtorId` when the target is a constructor, so
/// `nativeConstructors` and the default prototype work without a new id per bind. Other bound
/// functions get their own id with a custom prototype (`registerBoundFnId`), which costs a few
/// table entries per bind but holds no JS values except that prototype. `Object.setPrototypeOf`
/// moves a function off a shared id first (`unshareBoundFunctionId`).
///
/// Calls from Swift go through `callBoundFunction` and `constructBoundFunction`. The interpreter
/// pushes the target's frame directly when the target is a plain closure (`ch_interp_bound_frame`),
/// which reads the slots while the object still has `boundFnShape`.
extension JSVM {
    static let boundTargetAtomName = "\(internalPrefix)bt"
    static let boundThisAtomName = "\(internalPrefix)bth"
    static let boundArgsAtomName = "\(internalPrefix)ba"

    /// Function.prototype.bind with a callable `target`.
    @_spi(ChamoisInternal)
    public func bindFunction(_ target: JSValue, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }
        let targetIdx = pushTempRoot(target)
        let thisIdx = pushTempRoot(args.isEmpty ? .undefined : args[0])
        let argBase = tempRoots.count
        if args.count > 1 {
            for i in 1..<args.count { _ = pushTempRoot(args[i]) }
        }
        let argc = tempRoots.count - argBase
        var length = 0.0
        let protoIdx: Int
        let nameIdx: Int
        if target.isClosure, let p = target.asPtr, heap.rawPtr(p).load(as: ChClosureCell.self).pad == 0 {
            // No own-property object: `name`, `length`, and the prototype are the function's
            // defaults, and reading them runs no user code.
            let fnId = heap.rawPtr(p).load(as: ChCellHeader.self).extra
            protoIdx = pushTempRoot(.object(closureDefaultProto(fnId: Int(fnId))))
            let rest = Double(closureFormalLength(fnId: Int(fnId))) - Double(argc)
            length = rest > 0 ? rest : 0
            nameIdx = pushTempRoot(try boundNameForClosure(fnId: fnId))
        } else {
            // Spec order: BoundFunctionCreate reads the prototype, then CopyNameAndLength.
            protoIdx = pushTempRoot(try getPrototypeOfThrowing(tempRoot(at: targetIdx)))
            if try getOwnPropertyDescriptorInfo(tempRoot(at: targetIdx), key: "length") != nil {
                let lenVal = try getPropertyThrowing(tempRoot(at: targetIdx), atomId: internAtom("length"))
                if let d = lenVal.asNumber {
                    if d.isInfinite {
                        length = d > 0 ? .infinity : 0
                    } else if !d.isNaN {
                        let rest = d.rounded(.towardZero) - Double(argc)
                        length = rest > 0 ? rest : 0
                    }
                }
            }
            let nameVal = try getPropertyThrowing(tempRoot(at: targetIdx), atomId: internAtom("name"))
            let name = (nameVal.isString && !isSymbolValue(nameVal)) ? (readString(nameVal) ?? "") : ""
            nameIdx = pushTempRoot(try allocString("bound " + name))
        }
        let argsIdx = pushTempRoot(.undefined)
        if argc > 0 {
            let arr = try allocArray(capacity: argc, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            tempRoots[argsIdx] = arr
            for i in 0..<argc {
                try arrayPush(arrayVal: tempRoot(at: argsIdx), element: tempRoot(at: argBase + i))
            }
        }
        return try makeBoundFunction(
            targetIdx: targetIdx, thisIdx: thisIdx, argsIdx: argsIdx, length: length, nameIdx: nameIdx, protoIdx: protoIdx)
    }

    /// "bound <name>" for a closure target without its own-property object (old gen, cached).
    private func boundNameForClosure(fnId: UInt32) throws -> JSValue {
        let slot = Int(fnId & 63)
        if boundNameCache[slot].fnId == fnId { return boundNameCache[slot].name }
        let s = try allocString("bound " + closureIntrinsicName(fnId: Int(fnId)), oldGen: true)
        boundNameCache[slot] = (fnId, s)
        return s
    }

    /// Registers the shared ids and builds `boundFnShape` on first use.
    func ensureBoundFunctionSupport() throws {
        if boundFnShape != 0 { return }
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }
        let tmpl = try allocObjectCell(inlineCap: 5, proto: .null)
        let tIdx = pushTempRoot(.object(tmpl))
        let fields: [(String, PropAttrs)] = [
            (JSVM.boundTargetAtomName, []),
            (JSVM.boundThisAtomName, []),
            (JSVM.boundArgsAtomName, []),
            ("length", .builtinMeta),
            ("name", .builtinMeta),
        ]
        for (name, attrs) in fields {
            try defineOwnProperty(tempRoot(at: tIdx), atomId: internAtom(name), value: .undefined, attrs: attrs)
        }
        let shapeId = heap.rawPtr(tempRoot(at: tIdx).asPtr!).load(as: ChCellHeader.self).extra
        for (i, (name, _)) in fields.enumerated() {
            guard shapes.lookupSlot(shapeId: shapeId, atomId: internAtom(name)) == UInt32(i) else {
                throw VMError.runtimeError("unexpected bound function slot layout")
            }
        }
        boundFnCallId = registerBoundFnId(isConstructor: false)
        boundFnCtorId = registerBoundFnId(isConstructor: true)
        // The shared ids stand for the main realm's Function.prototype.
        nativeFnRealm[boundFnCallId] = nil
        nativeFnRealm[boundFnCtorId] = nil
        boundFnShape = shapeId
        statePtr.pointee.boundFnShape = shapeId
    }

    /// Allocates a bound function. The target, bound this, bound arguments array (or undefined),
    /// name string, and the target's prototype are the temp roots at the given indices.
    private func makeBoundFunction(targetIdx: Int, thisIdx: Int, argsIdx: Int, length: Double, nameIdx: Int, protoIdx: Int) throws -> JSValue {
        try ensureBoundFunctionSupport()
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }
        let isCtor = isConstructorValue(tempRoot(at: targetIdx))
        let objBytes = MemoryLayout<ChObjectCell>.stride + 5 * 4

        let gcCount = heap.minorGCs &+ heap.majorGCs
        syncFromC()
        let objPtr = try heap.alloc(bytes: objBytes, roots: self)
        let objRaw = heap.rawPtr(objPtr)
        let obj = objRaw.assumingMemoryBound(to: ChObjectCell.self)
        obj.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_OBJECT),
            flags: heap.isInNursery(objPtr.raw) ? 0 : UInt8(CH_FLAG_OLD_GEN),
            aux: 5,
            extra: boundFnShape
        )
        obj.pointee.overflow = 0
        obj.pointee.proto = 0
        let slotBase = MemoryLayout<ChObjectCell>.stride
        for i in 0..<5 {
            objRaw.advanced(by: slotBase + i * 4).storeBytes(of: CH_SV_UNDEFINED, as: UInt32.self)
        }
        let propsIdx = pushTempRoot(.object(objPtr))

        let fnPtr = try heap.alloc(bytes: MemoryLayout<ChNativeFnCell>.stride, roots: self)
        let props = tempRoot(at: propsIdx).asPtr!
        let cell = heap.rawPtr(fnPtr).assumingMemoryBound(to: ChNativeFnCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_NATIVE_FN),
            flags: heap.isInNursery(fnPtr.raw) ? 0 : UInt8(CH_FLAG_OLD_GEN),
            aux: UInt16(CH_NATIVE_FAST_BOUND),
            extra: isCtor ? boundFnCtorId : boundFnCallId
        )
        cell.pointee.hostId = props.raw
        cell.pointee.proto = 0
        heap.writeBarrier(container: fnPtr.raw, stored: .object(props))
        let fnIdx = pushTempRoot(.object(fnPtr))

        // Slot values. Usually none of them allocates, and the new object is in the nursery, so no
        // write barrier is needed.
        let cur = tempRoot(at: propsIdx).asPtr!
        var vals = (tempRoot(at: targetIdx).raw, tempRoot(at: thisIdx).raw, tempRoot(at: argsIdx).raw,
                    JSValue.number(length).raw, tempRoot(at: nameIdx).raw)
        let stored = withUnsafeBytes(of: &vals) { buf in
            ch_try_store_svs_noalloc(heap.rawPtr(cur).advanced(by: slotBase).assumingMemoryBound(to: UInt8.self),
                                     buf.baseAddress!.assumingMemoryBound(to: UInt64.self), 5)
        }
        if stored != 0 {
            if !heap.isInNursery(cur.raw) {
                let slots = heap.rawPtr(cur).advanced(by: slotBase)
                for i in 0..<5 {
                    heap.writeBarrier(container: cur.raw, stored: SmallValue(raw: slots.load(fromByteOffset: i * 4, as: UInt32.self)))
                }
            }
        } else {
            // A heap double can run a GC, so read the object from its root again after each store.
            func store(_ slot: Int, _ value: JSValue) throws {
                let sv = try heap.packSmallValue(value, roots: self)
                let cur = tempRoot(at: propsIdx).asPtr!
                heap.rawPtr(cur).advanced(by: slotBase + slot * 4).storeBytes(of: sv.raw, as: UInt32.self)
                heap.writeBarrier(container: cur.raw, stored: sv)
            }
            try store(Int(CH_BOUND_SLOT_TARGET), tempRoot(at: targetIdx))
            try store(Int(CH_BOUND_SLOT_THIS), tempRoot(at: thisIdx))
            try store(Int(CH_BOUND_SLOT_ARGS), tempRoot(at: argsIdx))
            try store(3, .number(length))
            try store(4, tempRoot(at: nameIdx))
        }
        if heap.minorGCs &+ heap.majorGCs == gcCount {
            // No GC ran, so only the nursery pointer changed (see syncToC).
            statePtr.pointee.nurseryPtr = heap.nurseryPtr
        } else {
            syncToC()
        }

        let proto = tempRoot(at: protoIdx)
        if !(realms.isEmpty && proto == .object(functionProto)) {
            let fn = tempRoot(at: fnIdx).asPtr!
            let id = registerBoundFnId(isConstructor: isCtor)
            heap.rawPtr(fn).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = id
            setNativeFnCustomProto(id, proto, invalidate: false)
        }
        return tempRoot(at: fnIdx)
    }

    /// [[BoundTargetFunction]], [[BoundThis]], and the [[BoundArguments]] array (or undefined) of a
    /// bound function cell, or nil for any other cell.
    func boundFunctionParts(_ ptr: HeapPtr32) -> (target: JSValue, thisVal: JSValue, args: JSValue)? {
        let nf = heap.rawPtr(ptr).load(as: ChNativeFnCell.self)
        guard UInt32(nf.header.kind) == CH_CELL_NATIVE_FN, (nf.header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) == 0,
              nf.header.aux == UInt16(CH_NATIVE_FAST_BOUND), nf.hostId != 0 else { return nil }
        let props = JSValue.object(HeapPtr32(unchecked: nf.hostId))
        let pHdr = heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).load(as: ChCellHeader.self)
        if pHdr.extra == boundFnShape {
            let slots = heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).advanced(by: MemoryLayout<ChObjectCell>.stride)
            func slot(_ i: UInt32) -> JSValue {
                heap.unpackSmallValue(SmallValue(raw: slots.load(fromByteOffset: Int(i) * 4, as: UInt32.self)))
            }
            return (slot(CH_BOUND_SLOT_TARGET), slot(CH_BOUND_SLOT_THIS), slot(CH_BOUND_SLOT_ARGS))
        }
        guard let target = readOwnInternalSlot(props, atomId: internAtom(JSVM.boundTargetAtomName)),
              let thisVal = readOwnInternalSlot(props, atomId: internAtom(JSVM.boundThisAtomName)),
              let args = readOwnInternalSlot(props, atomId: internAtom(JSVM.boundArgsAtomName)) else { return nil }
        return (target, thisVal, args)
    }

    /// [[BoundTargetFunction]] of a bound function, or nil.
    func boundTargetFunction(_ ptr: HeapPtr32) -> JSValue? {
        boundFunctionParts(ptr)?.target
    }

    /// The values of a [[BoundArguments]] array. No allocation in the cage.
    private func boundArgumentValues(_ arr: JSValue) -> [JSValue] {
        guard arr.isObject, let p = arr.asPtr, !p.isNull else { return [] }
        let ac = heap.rawPtr(p).load(as: ChArrayCell.self)
        let n = Int(ac.header.extra)
        guard n > 0, ac.storage != 0 else { return [] }
        let st = heap.rawPtr(HeapPtr32(unchecked: ac.storage))
        var out: [JSValue] = []
        out.reserveCapacity(n)
        if UInt32(ac.header.aux) == CH_ELEM_PACKED_DOUBLE {
            let base = st.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride)
            for i in 0..<n { out.append(.number(base.load(fromByteOffset: i * 8, as: Double.self))) }
        } else {
            let base = st.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
            for i in 0..<n {
                out.append(heap.unpackSmallValue(SmallValue(raw: base.load(fromByteOffset: i * 4, as: UInt32.self))))
            }
        }
        return out
    }

    /// [[Call]] of a bound function cell.
    func callBoundFunction(_ ptr: HeapPtr32, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        guard let parts = boundFunctionParts(ptr) else {
            throw VMError.jsException("TypeError: Bound function is missing its target")
        }
        var all = boundArgumentValues(parts.args)
        if all.isEmpty {
            return try callLocked(parts.target, thisVal: parts.thisVal, args: args)
        }
        all.append(contentsOf: args)
        return try all.withUnsafeBufferPointer { buf in
            try callLocked(parts.target, thisVal: parts.thisVal, args: buf)
        }
    }

    /// [[Construct]] of a bound function `callee` whose target is a constructor. A new.target equal
    /// to the bound function becomes its target.
    func constructBoundFunction(_ callee: JSValue, args: UnsafeBufferPointer<JSValue>, newTarget: JSValue?) throws -> JSValue {
        guard let ptr = callee.asPtr, let parts = boundFunctionParts(ptr) else {
            throw VMError.jsException("TypeError: Bound function is missing its target")
        }
        let nt: JSValue
        if let newTarget, newTarget != callee, !newTarget.isUndefined {
            nt = newTarget
        } else {
            nt = parts.target
        }
        var all = boundArgumentValues(parts.args)
        all.append(contentsOf: args)
        return try all.withUnsafeBufferPointer { buf in
            try constructValue(parts.target, args: buf, newTarget: nt)
        }
    }

    /// The native id of the function cell at `ptr`, first moving a bound function off a shared id,
    /// so that per-id state (a custom prototype) applies to this function only.
    func unshareBoundFunctionId(_ ptr: HeapPtr32) -> UInt32 {
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard hdr.aux == UInt16(CH_NATIVE_FAST_BOUND), hdr.extra == boundFnCallId || hdr.extra == boundFnCtorId else {
            return hdr.extra
        }
        let id = registerBoundFnId(isConstructor: hdr.extra == boundFnCtorId)
        heap.rawPtr(ptr).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = id
        invalidatePICs()
        return id
    }
}
