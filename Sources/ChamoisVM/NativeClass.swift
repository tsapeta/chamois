import CChamoisABI
import ChamoisCore

extension JSVM {
    /// Returns the `[[Prototype]]` value of a `CH_CELL_NATIVE_FN` cell (including custom
    /// prototypes set on both Swift native functions and JSI host functions / native classes).
    @inline(__always)
    func nativeFnPrototype(_ nf: ChNativeFnCell) -> JSValue {
        if (nf.header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
            if nf.hostId != 0 {
                let pOff = heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).load(as: ChObjectCell.self).proto
                return wrapProtoPtr(pOff)
            }
            return .object(functionProto)
        }
        if let custom = nativeFnCustomProto[nf.header.extra] {
            return custom
        }
        return .object(functionProto)
    }

    /// Returns the `[[Prototype]]` heap pointer (`.null` for `null`) of a `CH_CELL_NATIVE_FN` cell.
    @inline(__always)
    func nativeFnPrototypePtr(_ nf: ChNativeFnCell) -> HeapPtr32 {
        if (nf.header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
            if nf.hostId != 0 {
                return HeapPtr32(unchecked: heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).load(as: ChObjectCell.self).proto)
            }
            return functionProto
        }
        if let custom = nativeFnCustomProto[nf.header.extra] {
            return custom.asPtr ?? .null
        }
        return functionProto
    }

    /// Validates `superClass` per ES6 `ClassDefinitionEvaluation` and resolves the instance
    /// prototype parent pointer and whether the constructor inherits statically from `superClass`.
    /// Caller must hold `superIdx` as a temp root containing `superClass`.
    private func resolveNativeClassSuper(
        superIdx: Int,
        nullPrototype: Bool
    ) throws -> (parentProto: HeapPtr32, inheritStatic: Bool) {
        let curSuper = tempRoot(at: superIdx)
        if curSuper.isUndefined {
            return (nullPrototype ? .null : objectProto, false)
        }
        if curSuper.isNull {
            return (.null, false)
        }
        guard isConstructorValue(curSuper) else {
            throw VMError.jsException("TypeError: Class extends value is not a constructor or null")
        }
        let superProto = try getPropertyThrowing(curSuper, atomId: internAtom("prototype"))
        if superProto.isNull {
            return (.null, true)
        }
        if (superProto.isObject || superProto.isClosure), let pp = superProto.asPtr, !pp.isNull {
            return (pp, true)
        }
        throw VMError.jsException("TypeError: Class extends value does not have valid prototype property")
    }

    /// Creates a native ES6-compatible class constructor without evaluating JavaScript source.
    ///
    /// Instances created via `new Cls(...)`, `class Sub extends Cls`, or `Reflect.construct` are
    /// normal JS objects (`CH_CELL_OBJECT`) whose prototype is `newTarget.prototype` (or
    /// `Cls.prototype`). When `constructor` returns an object or function, `new` returns that
    /// value; otherwise `new` returns the newly allocated `this` instance.
    ///
    /// - Parameters:
    ///   - name: The constructor's `.name` property.
    ///   - length: Formal parameter count exposed as `.length` (default `0`).
    ///   - superClass: Optional superclass constructor (JS class, function, or native class).
    ///     Pass `.null` (or `nullPrototype: true`) for `class extends null` semantics.
    ///   - nullPrototype: When `true` and `superClass == nil`, `Cls.prototype` has `null` prototype.
    ///   - allowCallWithoutNew: When `false` (default, ES6 `class` semantics), invoking `Cls()`
    ///     without `new` throws a `TypeError`.
    ///   - constructor: Invoked with `(vm, thisVal, args)` during construction (and on direct calls
    ///     when `allowCallWithoutNew` is `true`).
    public func createClass(
        name: String,
        length: Int = 0,
        superClass: JSValue? = nil,
        nullPrototype: Bool = false,
        allowCallWithoutNew: Bool = false,
        constructor: @escaping NativeFunction
    ) throws -> JSValue {
        try withBoundary {
            let superVal = superClass ?? .undefined
            if validateForeignValues && !superVal.isUndefined && !superVal.isNull {
                try validateValue(superVal)
            }
            let rootMark = tempRoots.count
            let superIdx = pushTempRoot(superVal)
            defer { popTempRoots(to: rootMark) }

            let (parentProto, inheritStatic) = try resolveNativeClassSuper(
                superIdx: superIdx,
                nullPrototype: nullPrototype
            )
            let protoPtr = try allocObjectCell(inlineCap: 8, proto: parentProto)
            let protoIdx = pushTempRoot(.object(protoPtr))

            let callHandler: NativeFunction = { vm, thisVal, args in
                if !allowCallWithoutNew {
                    throw VMError.jsException("TypeError: Class constructor \(name) cannot be invoked without 'new'")
                }
                return try constructor(vm, thisVal, args)
            }
            let ctorHandler: NativeFunction = { vm, _, args in
                let mark = vm.tempRoots.count
                var argRoots: [Int] = []
                argRoots.reserveCapacity(args.count)
                for a in args { argRoots.append(vm.pushTempRoot(a)) }
                defer { vm.popTempRoots(to: mark) }

                let calleeVal = vm.activeConstructCalleeRootIdx >= 0
                    ? vm.tempRoot(at: vm.activeConstructCalleeRootIdx)
                    : .undefined
                let ntVal = vm.activeNewTargetRootIdx >= 0
                    ? vm.tempRoot(at: vm.activeNewTargetRootIdx)
                    : calleeVal
                vm.ctorResolvedNewTargetProto = true

                let instProto: HeapPtr32
                if !ntVal.isUndefined && ntVal != calleeVal {
                    let ntProto = try vm.getPropertyThrowing(ntVal, atomId: vm.internAtom("prototype"))
                    if (ntProto.isObject || ntProto.isClosure), let np = ntProto.asPtr, !np.isNull {
                        instProto = np
                    } else if let cp = vm.activeConstructCalleeRootIdx >= 0 ? vm.tempRoot(at: vm.activeConstructCalleeRootIdx).asPtr : nil, !cp.isNull {
                        let ownProto = vm.heap.rawPtr(cp).load(as: ChNativeFnCell.self).proto
                        instProto = ownProto != 0 ? HeapPtr32(unchecked: ownProto) : vm.objectProto
                    } else {
                        instProto = vm.objectProto
                    }
                } else if let cp = calleeVal.asPtr, !cp.isNull {
                    let ownProto = vm.heap.rawPtr(cp).load(as: ChNativeFnCell.self).proto
                    instProto = ownProto != 0 ? HeapPtr32(unchecked: ownProto) : vm.objectProto
                } else {
                    instProto = vm.objectProto
                }

                let instPtr = try vm.allocObjectCell(inlineCap: 8, proto: instProto)
                let instIdx = vm.pushTempRoot(.object(instPtr))
                let argVals = argRoots.map { vm.tempRoot(at: $0) }
                let ret = try argVals.withUnsafeBufferPointer { buf in
                    try constructor(vm, vm.tempRoot(at: instIdx), buf)
                }
                if ret.isObject || ret.isClosure {
                    return ret
                }
                return vm.tempRoot(at: instIdx)
            }

            let clsVal = try registerNativeFunction(
                callHandler,
                name: name,
                length: length,
                isConstructor: true,
                constructor: ctorHandler,
                prototype: tempRoot(at: protoIdx).asPtr!
            )
            let clsIdx = pushTempRoot(clsVal)

            try defineOwnProperty(
                tempRoot(at: protoIdx),
                atomId: internAtom("constructor"),
                value: tempRoot(at: clsIdx),
                attrs: [.writable, .configurable]
            )

            if inheritStatic {
                let latestClsPtr = tempRoot(at: clsIdx).asPtr!
                let hdrPtr = heap.rawPtr(latestClsPtr).assumingMemoryBound(to: ChCellHeader.self)
                let fnId = hdrPtr.pointee.extra
                hdrPtr.pointee.flags |= UInt8(CH_FLAG_NATIVE_CUSTOM_PROTO)
                setNativeFnCustomProto(fnId, tempRoot(at: superIdx), invalidate: false)
            }

            return tempRoot(at: clsIdx)
        }
    }

    /// Allocates a GC-collectible native class constructor backed by a C/JSI callback
    /// (`CH_FLAG_JSI_HOST_FN` with `CH_JSI_FN_AUX_CLASS`).
    ///
    /// Ownership of `context` is always taken by this function: if an error occurs before the
    /// constructor cell is registered with the GC finalizer, `release(context)` is invoked before
    /// throwing.
    public func allocJsiClass(
        name: String,
        paramCount: Int,
        superClass: JSValue,
        allowCallWithoutNew: Bool,
        context: UnsafeMutableRawPointer,
        constructor: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn
    ) throws -> JSValue {
        try allocJsiClass(
            nameAtomId: internAtom(name),
            paramCount: paramCount,
            superClass: superClass,
            allowCallWithoutNew: allowCallWithoutNew,
            context: context,
            constructor: constructor,
            release: release
        )
    }

    func allocJsiClass(
        nameAtomId: UInt32,
        paramCount: Int,
        superClass: JSValue,
        allowCallWithoutNew: Bool,
        context: UnsafeMutableRawPointer,
        constructor: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn
    ) throws -> JSValue {
        var ownershipTransferred = false
        defer {
            if !ownershipTransferred {
                release(context)
            }
        }
        return try withBoundary {
            if validateForeignValues && !superClass.isUndefined && !superClass.isNull {
                try validateValue(superClass)
            }
            let rootMark = tempRoots.count
            let superIdx = pushTempRoot(superClass)
            defer { popTempRoots(to: rootMark) }

            let (parentProto, inheritStatic) = try resolveNativeClassSuper(
                superIdx: superIdx,
                nullPrototype: false
            )
            let protoPtr = try allocObjectCell(inlineCap: 8, proto: parentProto)
            let protoIdx = pushTempRoot(.object(protoPtr))

            syncFromC()
            let fnPtr = try heap.alloc(bytes: MemoryLayout<ChNativeFnCell>.stride, roots: self)
            syncToC()

            let entry = JsiHostFunctionEntry(
                nameAtomId: nameAtomId,
                isClassConstructor: true,
                allowCallWithoutNew: allowCallWithoutNew,
                paramCount: paramCount,
                context: context,
                call: constructor,
                release: release
            )
            let id: UInt32
            if let recycled = freeJsiHostFunctionIds.popLast() {
                id = recycled
                jsiHostFunctions[Int(id)] = entry
            } else {
                id = UInt32(jsiHostFunctions.count)
                jsiHostFunctions.append(entry)
            }
            setJsiHostFnCtx(id: id, ctx: context)

            let resolvedProto = tempRoot(at: protoIdx).asPtr!
            let isOld = !heap.isInNursery(fnPtr.raw)
            let cell = heap.rawPtr(fnPtr).assumingMemoryBound(to: ChNativeFnCell.self)
            // @ref LLP 0008#native-classes-and-batched-property-extensions -- CH_JSI_FN_AUX_CLASS rejects call-without-new and excludes ctors from isHostFunction/CH_XOP_CALL_METHOD_JSI
            cell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_NATIVE_FN),
                flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_JSI_HOST_FN),
                aux: UInt16(allowCallWithoutNew ? CH_JSI_FN_AUX_CLASS_CALLABLE : CH_JSI_FN_AUX_CLASS),
                extra: id
            )
            cell.pointee.hostId = 0
            cell.pointee.proto = resolvedProto.raw
            if isOld {
                heap.writeBarrier(container: fnPtr.raw, stored: .object(resolvedProto))
            }
            heap.registerFinalizer(fnPtr)
            ownershipTransferred = true

            let clsIdx = pushTempRoot(.object(fnPtr))

            try defineOwnProperty(
                tempRoot(at: protoIdx),
                atomId: internAtom("constructor"),
                value: tempRoot(at: clsIdx),
                attrs: [.writable, .configurable]
            )

            if inheritStatic {
                let propsPtr = try ensureNativeFnProps(tempRoot(at: clsIdx))
                let latestSuper = tempRoot(at: superIdx)
                let superOff = latestSuper.asPtr?.raw ?? 0
                heap.rawPtr(propsPtr).assumingMemoryBound(to: ChObjectCell.self).pointee.proto = superOff
                if superOff != 0 {
                    heap.writeBarrier(container: propsPtr.raw, stored: .object(HeapPtr32(unchecked: superOff)))
                }
            }

            return tempRoot(at: clsIdx)
        }
    }
}
