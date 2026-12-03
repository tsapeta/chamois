import CChamoisABI
import ChamoisCore
import Foundation

extension JSVM {
    /// Convert any JS value to a Swift Bool using JS ToBoolean semantics.
    @inline(__always)
    func isTruthy(_ val: JSValue) -> Bool {
        if val.isUndefined || val.isNull { return false }
        if let b = val.asBool { return b }
        if let n = val.asNumber { return n != 0.0 && !n.isNaN }
        if let buf = readStringBytes(val) { return buf.count > 0 }
        return true
    }

    /// Convert any JS value to a JS string, invoking `.toString()` on objects when callable.
    func toJSString(_ val: JSValue) throws -> String {
        if let s = readString(val) { return s }
        if val.isUndefined { return "undefined" }
        if val.isNull { return "null" }
        if let b = val.asBool { return b ? "true" : "false" }
        if val.isNumber { return toDisplayString(val) }
        if val.isObject || val.isClosure {
            let mark = tempRoots.count
            let valIdx = pushTempRoot(val)
            defer { popTempRoots(to: mark) }
            let toStrFn = try getPropertyThrowing(tempRoot(at: valIdx), atomId: internAtom("toString"))
            if toStrFn.isClosure || isNativeFunction(toStrFn) {
                let res = try call(toStrFn, thisVal: tempRoot(at: valIdx), args: [])
                if let s = readString(res) { return s }
                return toDisplayString(res)
            }
        }
        return toDisplayString(val)
    }

    @inline(__always)
    func isNativeFunction(_ val: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_NATIVE_FN
    }

    @inline(__always)
    func isArrayValue(_ val: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_ARRAY
    }

    func getIndexedElement(_ obj: JSValue, index: Int) -> JSValue {
        if obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_ARRAY || UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
                var out: UInt64 = CH_ETAG_UNDEFINED
                if ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, obj.raw, JSValue.number(Double(index)).raw, &out) != 0 {
                    return JSValue(raw: out)
                }
                return .undefined
            }
        }
        return getProperty(obj, atomId: internAtom(String(index)))
    }

    func getArrayLikeLength(_ obj: JSValue) -> Int {
        if obj.isObject, let ptr = obj.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_ARRAY || UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
                return Int(hdr.extra)
            }
        }
        let lenVal = getProperty(obj, atomId: internAtom("length"))
        let n = toNumber(lenVal)
        return clampIndex(n, limit: 1 << 24)
    }

    func installBuiltins() throws {
        // 0. Core global constants & functions
        try setGlobal("Infinity", .number(.infinity))
        try setGlobal("NaN", .nan)
        try setGlobal("undefined", .undefined)
        try setGlobal("globalThis", .object(globalObject))

        try setGlobal("isNaN", try registerNativeFunction { vm, _, args in
            .bool((args.isEmpty ? Double.nan : vm.toNumber(args[0])).isNaN)
        })
        try setGlobal("isFinite", try registerNativeFunction { vm, _, args in
            .bool((args.isEmpty ? Double.nan : vm.toNumber(args[0])).isFinite)
        })
        try setGlobal("parseInt", try registerNativeFunction { vm, _, args in
            guard !args.isEmpty else { return .nan }
            let mark = vm.tempRoots.count
            let rIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let rawStr = try vm.toJSString(args[0])
            let radixArg = rIdx >= 0 ? vm.toNumber(vm.tempRoot(at: rIdx)) : 0.0
            return .number(jsParseInt(rawStr, radixArg: radixArg))
        })
        try setGlobal("parseFloat", try registerNativeFunction { vm, _, args in
            guard !args.isEmpty else { return .nan }
            let rawStr = try vm.toJSString(args[0])
            return .number(jsParseFloat(rawStr))
        })

        // 1. Function & Function.prototype
        let fnProtoVal = JSValue.object(functionProto)
        try setProperty(fnProtoVal, atomId: internAtom("call"), value: try registerNativeFunction { vm, thisVal, args in
            let targetThis = args.isEmpty ? .undefined : args[0]
            let callArgs: [JSValue] = args.count > 1 ? Array(args[1...]) : []
            return try vm.call(thisVal, thisVal: targetThis, args: callArgs)
        })
        try setProperty(fnProtoVal, atomId: internAtom("apply"), value: try registerNativeFunction { vm, thisVal, args in
            let targetThis = args.isEmpty ? .undefined : args[0]
            var callArgs: [JSValue] = []
            if args.count > 1 && !args[1].isUndefined && !args[1].isNull {
                let argList = args[1]
                let len = vm.getArrayLikeLength(argList)
                callArgs.reserveCapacity(len)
                for i in 0..<len {
                    callArgs.append(vm.getIndexedElement(argList, index: i))
                }
            }
            return try vm.call(thisVal, thisVal: targetThis, args: callArgs)
        })
        try setProperty(fnProtoVal, atomId: internAtom("bind"), value: try registerNativeFunction { vm, thisVal, args in
            let fnRoot = vm.pinRoot(thisVal)
            let thisRoot = vm.pinRoot(args.isEmpty ? .undefined : args[0])
            var boundRoots: [HostRoot] = []
            if args.count > 1 {
                for i in 1..<args.count {
                    boundRoots.append(vm.pinRoot(args[i]))
                }
            }
            return try vm.registerNativeFunction { vm2, _, callArgs in
                var allArgs: [JSValue] = []
                allArgs.reserveCapacity(boundRoots.count + callArgs.count)
                for r in boundRoots {
                    allArgs.append(vm2.getRoot(r))
                }
                for a in callArgs { allArgs.append(a) }
                let fnVal = vm2.getRoot(fnRoot)
                let boundThis = vm2.getRoot(thisRoot)
                return try vm2.call(fnVal, thisVal: boundThis, args: allArgs)
            }
        })
        try setProperty(fnProtoVal, atomId: internAtom("toString"), value: try registerNativeFunction { vm, _, _ in
            try vm.allocString("function () { [native code] }")
        })
        let fnCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("EvalError: Dynamic Function constructor is not supported in zero-JIT mode")
        }, isConstructor: true, prototype: functionProto)
        try setProperty(fnCtor, atomId: internAtom("name"), value: try allocString("Function", oldGen: true))
        try setProperty(fnProtoVal, atomId: internAtom("constructor"), value: fnCtor)
        try setGlobal("Function", fnCtor)

        // 2. Error hierarchy (Error, TypeError, SyntaxError, ReferenceError, RangeError, URIError, EvalError)
        let errProtoVal = JSValue.object(errorProto)
        try setProperty(errProtoVal, atomId: internAtom("name"), value: try allocString("Error", oldGen: true))
        try setProperty(errProtoVal, atomId: internAtom("message"), value: try allocString("", oldGen: true))
        try setProperty(errProtoVal, atomId: internAtom("toString"), value: try registerNativeFunction { vm, thisVal, _ in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Error.prototype.toString requires an object")
            }
            let mark = vm.tempRoots.count
            let thisIdx = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let nameVal = try vm.getPropertyThrowing(vm.tempRoot(at: thisIdx), atomId: vm.internAtom("name"))
            let nameStr = nameVal.isUndefined ? "Error" : try vm.toJSString(nameVal)
            let msgVal = try vm.getPropertyThrowing(vm.tempRoot(at: thisIdx), atomId: vm.internAtom("message"))
            let msgStr = msgVal.isUndefined ? "" : try vm.toJSString(msgVal)
            if nameStr.isEmpty { return try vm.allocString(msgStr) }
            if msgStr.isEmpty { return try vm.allocString(nameStr) }
            return try vm.allocString("\(nameStr): \(msgStr)")
        })

        func installErrorType(_ name: String, protoPtr: HeapPtr32) throws {
            let protoVal = JSValue.object(protoPtr)
            let ctor = try registerNativeFunction({ vm, _, args in
                let msg = (args.isEmpty || args[0].isUndefined) ? "" : try vm.toJSString(args[0])
                return try vm.makeError(name: name, message: msg)
            }, isConstructor: true, prototype: protoPtr)
            try setProperty(ctor, atomId: internAtom("name"), value: try allocString(name, oldGen: true))
            try setProperty(protoVal, atomId: internAtom("name"), value: try allocString(name, oldGen: true))
            try setProperty(protoVal, atomId: internAtom("message"), value: try allocString("", oldGen: true))
            try setProperty(protoVal, atomId: internAtom("constructor"), value: ctor)
            errorCtors[name] = ctor
            errorProtos[name] = protoPtr
            try setGlobal(name, ctor)
        }

        try installErrorType("Error", protoPtr: errorProto)
        for subName in ["TypeError", "SyntaxError", "ReferenceError", "RangeError", "URIError", "EvalError"] {
            let subProto = try allocObjectCell(inlineCap: 6, proto: errorProto, oldGen: true)
            try installErrorType(subName, protoPtr: subProto)
        }

        // 3. Math namespace (full ES2024 constants & functions)
        let mathPtr = try allocObjectCell(inlineCap: 48, proto: objectProto, oldGen: true)
        let mathObj = JSValue.object(mathPtr)
        try setProperty(mathObj, atomId: internAtom("E"), value: .number(M_E))
        try setProperty(mathObj, atomId: internAtom("LN2"), value: .number(M_LN2))
        try setProperty(mathObj, atomId: internAtom("LN10"), value: .number(M_LN10))
        try setProperty(mathObj, atomId: internAtom("LOG2E"), value: .number(M_LOG2E))
        try setProperty(mathObj, atomId: internAtom("LOG10E"), value: .number(M_LOG10E))
        try setProperty(mathObj, atomId: internAtom("PI"), value: .number(.pi))
        try setProperty(mathObj, atomId: internAtom("SQRT1_2"), value: .number(0.5.squareRoot()))
        try setProperty(mathObj, atomId: internAtom("SQRT2"), value: .number(2.0.squareRoot()))

        try setProperty(mathObj, atomId: internAtom("abs"), value: try registerNativeFunction { vm, _, args in
            .number(fabs(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("acos"), value: try registerNativeFunction { vm, _, args in
            .number(acos(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("acosh"), value: try registerNativeFunction { vm, _, args in
            .number(acosh(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("asin"), value: try registerNativeFunction { vm, _, args in
            .number(asin(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("asinh"), value: try registerNativeFunction { vm, _, args in
            .number(asinh(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("atan"), value: try registerNativeFunction { vm, _, args in
            .number(atan(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("atanh"), value: try registerNativeFunction { vm, _, args in
            .number(atanh(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("atan2"), value: try registerNativeFunction { vm, _, args in
            let y = args.count > 0 ? vm.toNumber(args[0]) : .nan
            let x = args.count > 1 ? vm.toNumber(args[1]) : .nan
            return .number(atan2(y, x))
        })
        try setProperty(mathObj, atomId: internAtom("cbrt"), value: try registerNativeFunction { vm, _, args in
            .number(cbrt(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("ceil"), value: try registerNativeFunction { vm, _, args in
            .number(ceil(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("clz32"), value: try registerNativeFunction { vm, _, args in
            let x = args.isEmpty ? 0.0 : vm.toNumber(args[0])
            let u = UInt32(bitPattern: ch_f64_to_i32(x))
            return .number(Double(u.leadingZeroBitCount))
        })
        try setProperty(mathObj, atomId: internAtom("cos"), value: try registerNativeFunction { vm, _, args in
            .number(cos(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("cosh"), value: try registerNativeFunction { vm, _, args in
            .number(cosh(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("exp"), value: try registerNativeFunction { vm, _, args in
            .number(exp(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("expm1"), value: try registerNativeFunction { vm, _, args in
            .number(expm1(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("floor"), value: try registerNativeFunction { vm, _, args in
            .number(floor(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("fround"), value: try registerNativeFunction { vm, _, args in
            let x = args.isEmpty ? .nan : vm.toNumber(args[0])
            return .number(Double(Float(x)))
        })
        try setProperty(mathObj, atomId: internAtom("hypot"), value: try registerNativeFunction { vm, _, args in
            if args.isEmpty { return .number(0.0) }
            var vals: [Double] = []
            vals.reserveCapacity(args.count)
            var hasInf = false
            var hasNaN = false
            var maxAbs = 0.0
            for a in args {
                let n = vm.toNumber(a)
                if n.isInfinite { hasInf = true }
                else if n.isNaN { hasNaN = true }
                else {
                    let av = fabs(n)
                    if av > maxAbs { maxAbs = av }
                }
                vals.append(n)
            }
            if hasInf { return .number(.infinity) }
            if hasNaN { return .nan }
            if maxAbs == 0.0 { return .number(0.0) }
            var sum = 0.0
            var comp = 0.0
            for v in vals {
                let scaled = v / maxAbs
                let sq = scaled * scaled
                let y = sq - comp
                let t = sum + y
                comp = (t - sum) - y
                sum = t
            }
            return .number(maxAbs * sqrt(sum))
        })
        try setProperty(mathObj, atomId: internAtom("imul"), value: try registerNativeFunction { vm, _, args in
            let a = args.count > 0 ? ch_f64_to_i32(vm.toNumber(args[0])) : 0
            let b = args.count > 1 ? ch_f64_to_i32(vm.toNumber(args[1])) : 0
            return .number(Double(a &* b))
        })
        try setProperty(mathObj, atomId: internAtom("log"), value: try registerNativeFunction { vm, _, args in
            .number(log(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("log1p"), value: try registerNativeFunction { vm, _, args in
            .number(log1p(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("log10"), value: try registerNativeFunction { vm, _, args in
            .number(log10(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("log2"), value: try registerNativeFunction { vm, _, args in
            .number(log2(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("max"), value: try registerNativeFunction { vm, _, args in
            var m = -Double.infinity
            var sawNaN = false
            for a in args {
                let n = vm.toNumber(a)
                if n.isNaN { sawNaN = true; continue }
                if !sawNaN {
                    if n > m || (n == 0.0 && m == 0.0 && n.sign == .plus && m.sign == .minus) {
                        m = n
                    }
                }
            }
            return sawNaN ? .nan : .number(m)
        })
        try setProperty(mathObj, atomId: internAtom("min"), value: try registerNativeFunction { vm, _, args in
            var m = Double.infinity
            var sawNaN = false
            for a in args {
                let n = vm.toNumber(a)
                if n.isNaN { sawNaN = true; continue }
                if !sawNaN {
                    if n < m || (n == 0.0 && m == 0.0 && n.sign == .minus && m.sign == .plus) {
                        m = n
                    }
                }
            }
            return sawNaN ? .nan : .number(m)
        })
        try setProperty(mathObj, atomId: internAtom("pow"), value: try registerNativeFunction { vm, _, args in
            let base = args.count > 0 ? vm.toNumber(args[0]) : .nan
            let exponent = args.count > 1 ? vm.toNumber(args[1]) : .nan
            if exponent.isNaN { return .nan }
            if exponent == 0.0 { return .number(1.0) }
            if base.isNaN { return .nan }
            if fabs(base) == 1.0 && exponent.isInfinite { return .nan }
            return .number(pow(base, exponent))
        })
        try setProperty(mathObj, atomId: internAtom("random"), value: try registerNativeFunction { _, _, _ in
            .number(Double.random(in: 0.0..<1.0))
        })
        try setProperty(mathObj, atomId: internAtom("round"), value: try registerNativeFunction { vm, _, args in
            let x = args.isEmpty ? .nan : vm.toNumber(args[0])
            if !x.isFinite || x == 0.0 { return .number(x) }
            if x < 0.0 && x >= -0.5 { return .number(-0.0) }
            if x > 0.0 && x < 0.5 { return .number(0.0) }
            let f = floor(x)
            if x - f >= 0.5 { return .number(f + 1.0) }
            return .number(f)
        })
        try setProperty(mathObj, atomId: internAtom("sign"), value: try registerNativeFunction { vm, _, args in
            let x = args.isEmpty ? .nan : vm.toNumber(args[0])
            if x.isNaN || x == 0.0 { return .number(x) }
            return .number(x > 0.0 ? 1.0 : -1.0)
        })
        try setProperty(mathObj, atomId: internAtom("sin"), value: try registerNativeFunction { vm, _, args in
            .number(sin(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("sinh"), value: try registerNativeFunction { vm, _, args in
            .number(sinh(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("sqrt"), value: try registerNativeFunction { vm, _, args in
            .number(sqrt(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("tan"), value: try registerNativeFunction { vm, _, args in
            .number(tan(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("tanh"), value: try registerNativeFunction { vm, _, args in
            .number(tanh(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("trunc"), value: try registerNativeFunction { vm, _, args in
            .number(trunc(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setGlobal("Math", mathObj)

        // 4. console.log
        let consolePtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let consoleObj = JSValue.object(consolePtr)
        try setProperty(consoleObj, atomId: internAtom("log"), value: try registerNativeFunction { vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            vm.consoleOutput.append(line)
            vm.onConsoleLog?(line)
            return .undefined
        })
        try setGlobal("console", consoleObj)

        // 5. ArrayBuffer & TypedArray constructors
        func safeTypedLength(_ arg: JSValue?) throws -> Int {
            guard let arg else { return 0 }
            let n = toNumber(arg)
            if n.isNaN || n == 0.0 { return 0 }
            if !n.isFinite || n < 0 || n > Double(1 << 26) {
                throw VMError.jsException("RangeError: Invalid typed array length")
            }
            return Int(trunc(n))
        }

        try setGlobal("ArrayBuffer", try registerNativeFunction({ vm, _, args in
            let len = try safeTypedLength(args.first)
            return try vm.allocArrayBuffer(byteLength: len)
        }, isConstructor: true))

        try setGlobal("Uint8Array", try registerNativeFunction({ vm, _, args in
            let len = try safeTypedLength(args.first)
            return try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: len).typedArray
        }, isConstructor: true, prototype: typedArrayProto))

        try setGlobal("Int32Array", try registerNativeFunction({ vm, _, args in
            let len = try safeTypedLength(args.first)
            return try vm.allocTypedArray(kind: UInt16(CH_TA_INT32), length: len).typedArray
        }, isConstructor: true, prototype: typedArrayProto))

        try setGlobal("Float64Array", try registerNativeFunction({ vm, _, args in
            let len = try safeTypedLength(args.first)
            return try vm.allocTypedArray(kind: UInt16(CH_TA_FLOAT64), length: len).typedArray
        }, isConstructor: true, prototype: typedArrayProto))

        // TypedArray.prototype.fill
        let taProtoVal = JSValue.object(typedArrayProto)
        try setProperty(taProtoVal, atomId: internAtom("fill"), value: try registerNativeFunction { vm, thisVal, args in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else { return thisVal }
            let raw = vm.heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY else { return thisVal }
            let ta = raw.load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else { return thisVal }
            let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0, let data = ab.data else { return thisVal }
            let valNum = args.isEmpty ? 0.0 : vm.toNumber(args[0])
            let len = Int(ta.header.extra)
            let base = data.advanced(by: Int(ta.byteOffset))
            if hdr.aux == UInt16(CH_TA_UINT8) {
                memset(base, Int32(ch_f64_to_i32(valNum) & 0xff), len)
            } else if hdr.aux == UInt16(CH_TA_INT32) {
                let p = UnsafeMutableRawPointer(base).assumingMemoryBound(to: Int32.self)
                let v = ch_f64_to_i32(valNum)
                for i in 0..<len { p[i] = v }
            } else if hdr.aux == UInt16(CH_TA_FLOAT64) {
                let p = UnsafeMutableRawPointer(base).assumingMemoryBound(to: Double.self)
                for i in 0..<len { p[i] = valNum }
            }
            return thisVal
        })

        // 6. Array & Array.prototype
        let arrCtor = try registerNativeFunction({ vm, _, args in
            if args.count == 1, let n = args[0].asNumber {
                if !n.isFinite || n < 0 || n.rounded() != n || n > 4294967295.0 {
                    throw VMError.jsException("RangeError: Invalid array length")
                }
                let len = Int(n)
                let arr = try vm.allocArray(capacity: max(len, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                if len > 0, let ptr = arr.asPtr {
                    let ac = vm.heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self)
                    let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
                    let sa = vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                    let slots = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for i in 0..<len { slots[i] = CH_SV_UNDEFINED }
                    sa.pointee.len = UInt32(len)
                    ac.pointee.header.extra = UInt32(len)
                }
                return arr
            }
            let mark = vm.tempRoots.count
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            let arr = try vm.allocArray(capacity: max(args.count, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            for r in argRoots {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: r))
            }
            return vm.tempRoot(at: arrIdx)
        }, isConstructor: true, prototype: arrayProto)
        try setProperty(arrCtor, atomId: internAtom("name"), value: try allocString("Array", oldGen: true))
        try setProperty(arrCtor, atomId: internAtom("isArray"), value: try registerNativeFunction { vm, _, args in
            .bool(!args.isEmpty && vm.isArrayValue(args[0]))
        })
        try setGlobal("Array", arrCtor)

        let arrProtoVal = JSValue.object(arrayProto)
        try setProperty(arrProtoVal, atomId: internAtom("constructor"), value: arrCtor)
        try setProperty(arrProtoVal, atomId: internAtom("push"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            for r in argRoots {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: vm.tempRoot(at: r))
            }
            if let p = vm.tempRoot(at: mark).asPtr {
                let hdr = vm.heap.rawPtr(p).load(as: ChCellHeader.self)
                return .number(Double(hdr.extra))
            }
            return .number(0)
        })
        try setProperty(arrProtoVal, atomId: internAtom("pop"), value: try registerNativeFunction { vm, thisVal, _ in
            guard thisVal.isObject, let ptr = thisVal.asPtr, !ptr.isNull else { return .undefined }
            let ac = vm.heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayCell.self)
            guard UInt32(ac.pointee.header.kind) == CH_CELL_ARRAY else { return .undefined }
            let len = Int(ac.pointee.header.extra)
            guard len > 0 else { return .undefined }
            let idx = len - 1
            var out: UInt64 = CH_ETAG_UNDEFINED
            _ = ch_get_elem_fast(vm.statePtr, vm.statePtr.pointee.cageBase, thisVal.raw, JSValue.number(Double(idx)).raw, &out)
            ac.pointee.header.extra = UInt32(idx)
            let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
            if ac.pointee.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChDoubleArrayCell.self).pointee.len = UInt32(idx)
            } else {
                vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self).pointee.len = UInt32(idx)
            }
            return JSValue(raw: out)
        })
        try setProperty(arrProtoVal, atomId: internAtom("map"), value: try registerNativeFunction { vm, thisVal, args in
            guard !args.isEmpty else {
                throw VMError.jsException("TypeError: Array.prototype.map requires a callback")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(args[0])
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            let outArr = try vm.allocArray(capacity: len, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let mapped = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: mapped)
            }
            return vm.tempRoot(at: outIdx)
        })
        try setProperty(arrProtoVal, atomId: internAtom("forEach"), value: try registerNativeFunction { vm, thisVal, args in
            guard !args.isEmpty else {
                throw VMError.jsException("TypeError: Array.prototype.forEach requires a callback")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(args[0])
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                _ = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
            }
            return .undefined
        })
        try setProperty(arrProtoVal, atomId: internAtom("filter"), value: try registerNativeFunction { vm, thisVal, args in
            guard !args.isEmpty else {
                throw VMError.jsException("TypeError: Array.prototype.filter requires a callback")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(args[0])
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            let outArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let elemRoot = vm.pushTempRoot(elem)
                let keep = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [vm.tempRoot(at: elemRoot), .number(Double(i)), vm.tempRoot(at: mark)]
                )
                if vm.isTruthy(keep) {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: elemRoot))
                }
                vm.popTempRoots(to: elemRoot)
            }
            return vm.tempRoot(at: outIdx)
        })
        try setProperty(arrProtoVal, atomId: internAtom("reduce"), value: try registerNativeFunction { vm, thisVal, args in
            guard !args.isEmpty else {
                throw VMError.jsException("TypeError: Array.prototype.reduce requires a callback")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(args[0])
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            var startIdx = 0
            let accVal: JSValue
            if args.count > 1 {
                accVal = args[1]
            } else {
                if len == 0 {
                    vm.popTempRoots(to: mark)
                    throw VMError.jsException("TypeError: Reduce of empty array with no initial value")
                }
                accVal = vm.getIndexedElement(vm.tempRoot(at: mark), index: 0)
                startIdx = 1
            }
            let accIdx = vm.pushTempRoot(accVal)
            defer { vm.popTempRoots(to: mark) }
            for i in startIdx..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let next = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: .undefined,
                    args: [vm.tempRoot(at: accIdx), elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
                vm.tempRoots[accIdx] = next
            }
            return vm.tempRoot(at: accIdx)
        })
        try setProperty(arrProtoVal, atomId: internAtom("some"), value: try registerNativeFunction { vm, thisVal, args in
            guard !args.isEmpty else {
                throw VMError.jsException("TypeError: Array.prototype.some requires a callback")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(args[0])
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let res = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
                if vm.isTruthy(res) { return .bool(true) }
            }
            return .bool(false)
        })
        try setProperty(arrProtoVal, atomId: internAtom("every"), value: try registerNativeFunction { vm, thisVal, args in
            guard !args.isEmpty else {
                throw VMError.jsException("TypeError: Array.prototype.every requires a callback")
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(args[0])
            let thisArgIdx = vm.pushTempRoot(args.count > 1 ? args[1] : .undefined)
            defer { vm.popTempRoots(to: mark) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                let res = try vm.call(
                    vm.tempRoot(at: cbIdx),
                    thisVal: vm.tempRoot(at: thisArgIdx),
                    args: [elem, .number(Double(i)), vm.tempRoot(at: mark)]
                )
                if !vm.isTruthy(res) { return .bool(false) }
            }
            return .bool(true)
        })
        try setProperty(arrProtoVal, atomId: internAtom("join"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let sepStr: String
            if args.isEmpty || args[0].isUndefined {
                sepStr = ","
            } else {
                sepStr = try vm.toJSString(args[0])
            }
            defer { vm.popTempRoots(to: mark) }
            let len = vm.getArrayLikeLength(vm.tempRoot(at: mark))
            var parts: [String] = []
            parts.reserveCapacity(len)
            for i in 0..<len {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                if elem.isUndefined || elem.isNull {
                    parts.append("")
                } else {
                    parts.append(try vm.toJSString(elem))
                }
            }
            return try vm.allocString(parts.joined(separator: sepStr))
        })
        try setProperty(arrProtoVal, atomId: internAtom("toString"), value: try registerNativeFunction { vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let joinFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("join"))
            if joinFn.isClosure || vm.isNativeFunction(joinFn) {
                return try vm.call(joinFn, thisVal: vm.tempRoot(at: mark), args: [])
            }
            return try vm.allocString("[object Object]")
        })
        try setProperty(arrProtoVal, atomId: internAtom("slice"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let len = vm.getArrayLikeLength(thisVal)
            let startD = args.count > 0 && !args[0].isUndefined ? vm.toNumber(args[0]) : 0.0
            let endD = args.count > 1 && !args[1].isUndefined ? vm.toNumber(args[1]) : Double(len)
            let s = resolveRelativeIndex(startD, length: len)
            let e = resolveRelativeIndex(endD, length: len)
            let count = max(e - s, 0)
            let outArr = try vm.allocArray(capacity: count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            for i in s..<max(s, e) {
                let elem = vm.getIndexedElement(vm.tempRoot(at: mark), index: i)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: elem)
            }
            return vm.tempRoot(at: outIdx)
        })
        try setProperty(arrProtoVal, atomId: internAtom("indexOf"), value: try registerNativeFunction { vm, thisVal, args in
            let len = vm.getArrayLikeLength(thisVal)
            if len == 0 { return .number(-1) }
            let search = args.isEmpty ? .undefined : args[0]
            let fromD = args.count > 1 ? vm.toNumber(args[1]) : 0.0
            let from = resolveRelativeIndex(fromD, length: len)
            if from >= len { return .number(-1) }
            for i in from..<len {
                let elem = vm.getIndexedElement(thisVal, index: i)
                if vm.strictEqual(elem, search) { return .number(Double(i)) }
            }
            return .number(-1)
        })
        try setProperty(arrProtoVal, atomId: internAtom("includes"), value: try registerNativeFunction { vm, thisVal, args in
            let len = vm.getArrayLikeLength(thisVal)
            if len == 0 { return .bool(false) }
            let search = args.isEmpty ? .undefined : args[0]
            let fromD = args.count > 1 ? vm.toNumber(args[1]) : 0.0
            let from = resolveRelativeIndex(fromD, length: len)
            if from >= len { return .bool(false) }
            for i in from..<len {
                let elem = vm.getIndexedElement(thisVal, index: i)
                if vm.sameValueZero(elem, search) { return .bool(true) }
            }
            return .bool(false)
        })
        try setProperty(arrProtoVal, atomId: internAtom("concat"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            let outArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }

            func appendItem(_ itemIdx: Int) throws {
                let item = vm.tempRoot(at: itemIdx)
                if vm.isArrayValue(item) {
                    let n = vm.getArrayLikeLength(item)
                    for i in 0..<n {
                        let elem = vm.getIndexedElement(vm.tempRoot(at: itemIdx), index: i)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: elem)
                    }
                } else {
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: item)
                }
            }
            try appendItem(mark)
            for r in argRoots { try appendItem(r) }
            return vm.tempRoot(at: outIdx)
        })
        try setProperty(arrProtoVal, atomId: internAtom("reverse"), value: try registerNativeFunction { vm, thisVal, _ in
            guard vm.isArrayValue(thisVal), let ptr = thisVal.asPtr else { return thisVal }
            let len = vm.getArrayLikeLength(thisVal)
            if len <= 1 { return thisVal }
            let ac = vm.heap.rawPtr(ptr).load(as: ChArrayCell.self)
            let stPtr = HeapPtr32(unchecked: ac.storage)
            if ac.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                let elems = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                var lo = 0, hi = len - 1
                while lo < hi {
                    let tmp = elems[lo]; elems[lo] = elems[hi]; elems[hi] = tmp
                    lo += 1; hi -= 1
                }
            } else {
                let elems = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                var lo = 0, hi = len - 1
                while lo < hi {
                    let tmp = elems[lo]; elems[lo] = elems[hi]; elems[hi] = tmp
                    lo += 1; hi -= 1
                }
            }
            return thisVal
        })

        // 7. String & String.prototype
        let strCtor = try registerNativeFunction({ vm, _, args in
            if args.isEmpty { return try vm.allocString("") }
            let s = try vm.toJSString(args[0])
            return try vm.allocString(s)
        }, isConstructor: true, prototype: stringProto)
        try setProperty(strCtor, atomId: internAtom("name"), value: try allocString("String", oldGen: true))
        try setProperty(strCtor, atomId: internAtom("fromCharCode"), value: try registerNativeFunction { vm, _, args in
            var units: [UInt16] = []
            units.reserveCapacity(args.count)
            for a in args {
                let n = ch_f64_to_i32(vm.toNumber(a))
                units.append(UInt16(truncatingIfNeeded: n))
            }
            let s = String(decoding: units, as: UTF16.self)
            return try vm.allocString(s)
        })
        try setGlobal("String", strCtor)

        let strProtoVal = JSValue.object(stringProto)
        try setProperty(strProtoVal, atomId: internAtom("constructor"), value: strCtor)
        try setProperty(strProtoVal, atomId: internAtom("toString"), value: try registerNativeFunction { vm, thisVal, _ in
            if thisVal.isString { return thisVal }
            return try vm.allocString(vm.toDisplayString(thisVal))
        })
        try setProperty(strProtoVal, atomId: internAtom("valueOf"), value: try registerNativeFunction { vm, thisVal, _ in
            if thisVal.isString { return thisVal }
            return try vm.allocString(vm.toDisplayString(thisVal))
        })
        try setProperty(strProtoVal, atomId: internAtom("charCodeAt"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let units = Array(s.utf16)
            let idxD = a0 >= 0 ? vm.toNumber(vm.tempRoot(at: a0)) : 0.0
            let idx = idxD.isNaN ? 0 : safeBoundedInt(idxD, min: -1, max: units.count)
            guard idx >= 0 && idx < units.count else { return .nan }
            return .number(Double(units[idx]))
        })
        try setProperty(strProtoVal, atomId: internAtom("charAt"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let units = Array(s.utf16)
            let idxD = a0 >= 0 ? vm.toNumber(vm.tempRoot(at: a0)) : 0.0
            let idx = idxD.isNaN ? 0 : safeBoundedInt(idxD, min: -1, max: units.count)
            guard idx >= 0 && idx < units.count else { return try vm.allocString("") }
            return try vm.allocString(String(decoding: [units[idx]], as: UTF16.self))
        })
        try setProperty(strProtoVal, atomId: internAtom("slice"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let units = Array(s.utf16)
            let n = units.count
            let startD = a0 >= 0 && !vm.tempRoot(at: a0).isUndefined ? vm.toNumber(vm.tempRoot(at: a0)) : 0.0
            let endD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? vm.toNumber(vm.tempRoot(at: a1)) : Double(n)
            let start = resolveRelativeIndex(startD, length: n)
            let end = resolveRelativeIndex(endD, length: n)
            if start >= end { return try vm.allocString("") }
            return try vm.allocString(String(decoding: units[start..<end], as: UTF16.self))
        })
        try setProperty(strProtoVal, atomId: internAtom("substring"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let units = Array(s.utf16)
            let n = units.count
            let startD = a0 >= 0 && !vm.tempRoot(at: a0).isUndefined ? vm.toNumber(vm.tempRoot(at: a0)) : 0.0
            let endD = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined ? vm.toNumber(vm.tempRoot(at: a1)) : Double(n)
            var start = clampIndex(startD, limit: n)
            var end = clampIndex(endD, limit: n)
            if start > end { swap(&start, &end) }
            if start == end { return try vm.allocString("") }
            return try vm.allocString(String(decoding: units[start..<end], as: UTF16.self))
        })
        try setProperty(strProtoVal, atomId: internAtom("indexOf"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let needle = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let sUnits = Array(s.utf16)
            let nUnits = Array(needle.utf16)
            let posD = a1 >= 0 ? vm.toNumber(vm.tempRoot(at: a1)) : 0.0
            let start = clampIndex(posD, limit: sUnits.count)
            if nUnits.isEmpty { return .number(Double(start)) }
            if nUnits.count > sUnits.count { return .number(-1) }
            let limit = sUnits.count - nUnits.count
            if start > limit { return .number(-1) }
            for i in start...limit {
                var match = true
                for j in 0..<nUnits.count {
                    if sUnits[i + j] != nUnits[j] { match = false; break }
                }
                if match { return .number(Double(i)) }
            }
            return .number(-1)
        })
        try setProperty(strProtoVal, atomId: internAtom("lastIndexOf"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let needle = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let sUnits = Array(s.utf16)
            let nUnits = Array(needle.utf16)
            let posD = a1 >= 0 ? vm.toNumber(vm.tempRoot(at: a1)) : Double.infinity
            let maxStart = sUnits.count - nUnits.count
            if maxStart < 0 { return .number(-1) }
            let start = posD.isNaN ? maxStart : clampIndex(posD, limit: maxStart)
            if nUnits.isEmpty { return .number(Double(start)) }
            for i in stride(from: start, through: 0, by: -1) {
                var match = true
                for j in 0..<nUnits.count {
                    if sUnits[i + j] != nUnits[j] { match = false; break }
                }
                if match { return .number(Double(i)) }
            }
            return .number(-1)
        })
        try setProperty(strProtoVal, atomId: internAtom("includes"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let needle = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let sUnits = Array(s.utf16)
            let nUnits = Array(needle.utf16)
            let pos = a1 >= 0 ? clampIndex(vm.toNumber(vm.tempRoot(at: a1)), limit: sUnits.count) : 0
            if nUnits.isEmpty { return .bool(true) }
            if pos + nUnits.count > sUnits.count { return .bool(false) }
            for i in pos...(sUnits.count - nUnits.count) {
                var match = true
                for j in 0..<nUnits.count {
                    if sUnits[i + j] != nUnits[j] { match = false; break }
                }
                if match { return .bool(true) }
            }
            return .bool(false)
        })
        try setProperty(strProtoVal, atomId: internAtom("startsWith"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let needle = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let sUnits = Array(s.utf16)
            let nUnits = Array(needle.utf16)
            let pos = a1 >= 0 ? clampIndex(vm.toNumber(vm.tempRoot(at: a1)), limit: sUnits.count) : 0
            if pos + nUnits.count > sUnits.count { return .bool(false) }
            for j in 0..<nUnits.count {
                if sUnits[pos + j] != nUnits[j] { return .bool(false) }
            }
            return .bool(true)
        })
        try setProperty(strProtoVal, atomId: internAtom("endsWith"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let needle = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let sUnits = Array(s.utf16)
            let nUnits = Array(needle.utf16)
            let endPos = a1 >= 0 && !vm.tempRoot(at: a1).isUndefined
                ? clampIndex(vm.toNumber(vm.tempRoot(at: a1)), limit: sUnits.count)
                : sUnits.count
            let start = endPos - nUnits.count
            if start < 0 { return .bool(false) }
            for j in 0..<nUnits.count {
                if sUnits[start + j] != nUnits[j] { return .bool(false) }
            }
            return .bool(true)
        })
        try setProperty(strProtoVal, atomId: internAtom("split"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let sepOpt: String? = (a0 < 0 || vm.tempRoot(at: a0).isUndefined) ? nil : try vm.toJSString(vm.tempRoot(at: a0))
            let arr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(arr)
            guard let sep = sepOpt else {
                let sv = try vm.allocString(s)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: sv)
                return vm.tempRoot(at: arrIdx)
            }
            let parts: [String]
            if sep.isEmpty {
                parts = s.utf16.map { String(decoding: [$0], as: UTF16.self) }
            } else {
                parts = s.components(separatedBy: sep)
            }
            for p in parts {
                let sv = try vm.allocString(p)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: sv)
            }
            return vm.tempRoot(at: arrIdx)
        })
        try setProperty(strProtoVal, atomId: internAtom("toLowerCase"), value: try registerNativeFunction { vm, thisVal, _ in
            try vm.allocString(try vm.toJSString(thisVal).lowercased())
        })
        try setProperty(strProtoVal, atomId: internAtom("toUpperCase"), value: try registerNativeFunction { vm, thisVal, _ in
            try vm.allocString(try vm.toJSString(thisVal).uppercased())
        })
        try setProperty(strProtoVal, atomId: internAtom("trim"), value: try registerNativeFunction { vm, thisVal, _ in
            try vm.allocString(try vm.toJSString(thisVal).trimmingCharacters(in: .whitespacesAndNewlines))
        })
        try setProperty(strProtoVal, atomId: internAtom("repeat"), value: try registerNativeFunction { vm, thisVal, args in
            let s = try vm.toJSString(thisVal)
            let n = args.isEmpty ? 0.0 : vm.toNumber(args[0])
            if n < 0 || n.isInfinite || n > Double(1 << 22) {
                throw VMError.jsException("RangeError: Invalid count value")
            }
            let count = n.isNaN ? 0 : Int(trunc(n))
            return try vm.allocString(String(repeating: s, count: count))
        })
        try setProperty(strProtoVal, atomId: internAtom("concat"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            var result = try vm.toJSString(thisVal)
            for r in argRoots { result += try vm.toJSString(vm.tempRoot(at: r)) }
            return try vm.allocString(result)
        })
        try setProperty(strProtoVal, atomId: internAtom("replace"), value: try registerNativeFunction { vm, thisVal, args in
            let mark = vm.tempRoots.count
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let s = try vm.toJSString(thisVal)
            let search = a0 >= 0 ? try vm.toJSString(vm.tempRoot(at: a0)) : "undefined"
            let replacement = a1 >= 0 ? try vm.toJSString(vm.tempRoot(at: a1)) : "undefined"
            if let range = s.range(of: search) {
                var out = s
                out.replaceSubrange(range, with: replacement)
                return try vm.allocString(out)
            }
            return try vm.allocString(s)
        })

        // 8. Number & Number.prototype
        let numCtor = try registerNativeFunction({ vm, _, args in
            if args.isEmpty { return .number(0.0) }
            return .number(vm.toNumber(args[0]))
        }, isConstructor: true, prototype: numberProto)
        try setProperty(numCtor, atomId: internAtom("name"), value: try allocString("Number", oldGen: true))
        try setProperty(numCtor, atomId: internAtom("MAX_VALUE"), value: .number(Double.greatestFiniteMagnitude))
        try setProperty(numCtor, atomId: internAtom("MIN_VALUE"), value: .number(Double.leastNonzeroMagnitude))
        try setProperty(numCtor, atomId: internAtom("MAX_SAFE_INTEGER"), value: .number(9007199254740991.0))
        try setProperty(numCtor, atomId: internAtom("MIN_SAFE_INTEGER"), value: .number(-9007199254740991.0))
        try setProperty(numCtor, atomId: internAtom("EPSILON"), value: .number(Double.ulpOfOne))
        try setProperty(numCtor, atomId: internAtom("POSITIVE_INFINITY"), value: .number(.infinity))
        try setProperty(numCtor, atomId: internAtom("NEGATIVE_INFINITY"), value: .number(-.infinity))
        try setProperty(numCtor, atomId: internAtom("NaN"), value: .nan)
        try setProperty(numCtor, atomId: internAtom("isNaN"), value: try registerNativeFunction { _, _, args in
            guard let n = args.first?.asNumber else { return .bool(false) }
            return .bool(n.isNaN)
        })
        try setProperty(numCtor, atomId: internAtom("isFinite"), value: try registerNativeFunction { _, _, args in
            guard let n = args.first?.asNumber else { return .bool(false) }
            return .bool(n.isFinite)
        })
        try setProperty(numCtor, atomId: internAtom("isInteger"), value: try registerNativeFunction { _, _, args in
            guard let n = args.first?.asNumber else { return .bool(false) }
            return .bool(n.isFinite && trunc(n) == n)
        })
        try setProperty(numCtor, atomId: internAtom("isSafeInteger"), value: try registerNativeFunction { _, _, args in
            guard let n = args.first?.asNumber else { return .bool(false) }
            return .bool(n.isFinite && trunc(n) == n && fabs(n) <= 9007199254740991.0)
        })
        try setProperty(numCtor, atomId: internAtom("parseInt"), value: getGlobal("parseInt"))
        try setProperty(numCtor, atomId: internAtom("parseFloat"), value: getGlobal("parseFloat"))
        try setGlobal("Number", numCtor)

        let numProtoVal = JSValue.object(numberProto)
        try setProperty(numProtoVal, atomId: internAtom("constructor"), value: numCtor)
        try setProperty(numProtoVal, atomId: internAtom("valueOf"), value: try registerNativeFunction { _, thisVal, _ in
            guard thisVal.isNumber else {
                throw VMError.jsException("TypeError: Number.prototype.valueOf requires a number")
            }
            return thisVal
        })
        try setProperty(numProtoVal, atomId: internAtom("toString"), value: try registerNativeFunction { vm, thisVal, args in
            guard let n = thisVal.asNumber else {
                throw VMError.jsException("TypeError: Number.prototype.toString requires a number")
            }
            let radix: Int
            if args.isEmpty || args[0].isUndefined {
                radix = 10
            } else {
                let rd = vm.toNumber(args[0])
                radix = safeBoundedInt(rd, min: 0, max: 100)
            }
            if radix < 2 || radix > 36 {
                throw VMError.jsException("RangeError: toString() radix must be between 2 and 36")
            }
            if radix == 10 || !n.isFinite {
                return try vm.allocString(vm.toDisplayString(thisVal))
            }
            if n == 0.0 { return try vm.allocString("0") }
            if trunc(n) == n && fabs(n) < Double(Int64.max / 2) {
                return try vm.allocString(String(Int64(n), radix: radix))
            }
            return try vm.allocString(vm.toDisplayString(thisVal))
        })

        // 9. Boolean & Boolean.prototype
        let boolCtor = try registerNativeFunction({ vm, _, args in
            .bool(!args.isEmpty && vm.isTruthy(args[0]))
        }, isConstructor: true, prototype: booleanProto)
        try setProperty(boolCtor, atomId: internAtom("name"), value: try allocString("Boolean", oldGen: true))
        try setGlobal("Boolean", boolCtor)

        let boolProtoVal = JSValue.object(booleanProto)
        try setProperty(boolProtoVal, atomId: internAtom("constructor"), value: boolCtor)
        try setProperty(boolProtoVal, atomId: internAtom("valueOf"), value: try registerNativeFunction { _, thisVal, _ in
            guard thisVal.isBool else {
                throw VMError.jsException("TypeError: Boolean.prototype.valueOf requires a boolean")
            }
            return thisVal
        })
        try setProperty(boolProtoVal, atomId: internAtom("toString"), value: try registerNativeFunction { vm, thisVal, _ in
            guard let b = thisVal.asBool else {
                throw VMError.jsException("TypeError: Boolean.prototype.toString requires a boolean")
            }
            return try vm.allocString(b ? "true" : "false")
        })

        // 10. Object & Object.prototype
        let objCtor = try registerNativeFunction({ vm, _, args in
            if args.isEmpty || args[0].isUndefined || args[0].isNull {
                let p = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
                return .object(p)
            }
            return args[0]
        }, isConstructor: true, prototype: objectProto)
        try setProperty(objCtor, atomId: internAtom("name"), value: try allocString("Object", oldGen: true))

        let objProtoVal = JSValue.object(objectProto)
        try setProperty(objProtoVal, atomId: internAtom("constructor"), value: objCtor)
        try setProperty(objProtoVal, atomId: internAtom("valueOf"), value: try registerNativeFunction { _, thisVal, _ in
            thisVal
        })
        try setProperty(objProtoVal, atomId: internAtom("toString"), value: try registerNativeFunction { vm, thisVal, _ in
            if thisVal.isUndefined { return try vm.allocString("[object Undefined]") }
            if thisVal.isNull { return try vm.allocString("[object Null]") }
            if thisVal.isBool { return try vm.allocString("[object Boolean]") }
            if thisVal.isNumber { return try vm.allocString("[object Number]") }
            if thisVal.isString { return try vm.allocString("[object String]") }
            if thisVal.isClosure || vm.isNativeFunction(thisVal) { return try vm.allocString("[object Function]") }
            if vm.isArrayValue(thisVal) { return try vm.allocString("[object Array]") }
            if let errCtor = vm.errorCtors["Error"], vm.instanceOf(thisVal, errCtor) {
                return try vm.allocString("[object Error]")
            }
            return try vm.allocString("[object Object]")
        })
        try setProperty(objProtoVal, atomId: internAtom("hasOwnProperty"), value: try registerNativeFunction { vm, thisVal, args in
            let key = args.isEmpty ? "undefined" : try vm.toJSString(args[0])
            return .bool(vm.hasOwnProperty(thisVal, key: key))
        })
        try setProperty(objProtoVal, atomId: internAtom("propertyIsEnumerable"), value: try registerNativeFunction { vm, thisVal, args in
            let key = args.isEmpty ? "undefined" : try vm.toJSString(args[0])
            return .bool(vm.hasOwnProperty(thisVal, key: key))
        })
        try setProperty(objProtoVal, atomId: internAtom("isPrototypeOf"), value: try registerNativeFunction { vm, thisVal, args in
            guard let target = args.first, target.isObject || target.isClosure else { return .bool(false) }
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Object.prototype.isPrototypeOf called on null or undefined")
            }
            var cur = vm.getPrototypeOfValue(target)
            var steps = 0
            while !cur.isNull && !cur.isUndefined && steps < 64 {
                if cur == thisVal { return .bool(true) }
                cur = vm.getPrototypeOfValue(cur)
                steps += 1
            }
            return .bool(false)
        })

        try setProperty(objCtor, atomId: internAtom("keys"), value: try registerNativeFunction { vm, _, args in
            guard let arg = args.first else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            if arg.isUndefined || arg.isNull {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            return try vm.ownPropertyNamesArray(arg, onlyEnumerable: true)
        })
        try setProperty(objCtor, atomId: internAtom("values"), value: try registerNativeFunction { vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(arg)
            let keysArr = try vm.ownPropertyNamesArray(arg, onlyEnumerable: true)
            let keysIdx = vm.pushTempRoot(keysArr)
            let len = vm.getArrayLikeLength(keysArr)
            let outArr = try vm.allocArray(capacity: len, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            for i in 0..<len {
                let k = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                if let ks = vm.readString(k) {
                    let val = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(ks))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: val)
                }
            }
            return vm.tempRoot(at: outIdx)
        })
        try setProperty(objCtor, atomId: internAtom("entries"), value: try registerNativeFunction { vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(arg)
            let keysArr = try vm.ownPropertyNamesArray(arg, onlyEnumerable: true)
            let keysIdx = vm.pushTempRoot(keysArr)
            let len = vm.getArrayLikeLength(keysArr)
            let outArr = try vm.allocArray(capacity: len, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            for i in 0..<len {
                let k = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                let kIdx = vm.pushTempRoot(k)
                if let ks = vm.readString(k) {
                    let val = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(ks))
                    let valIdx = vm.pushTempRoot(val)
                    let pair = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let pairIdx = vm.pushTempRoot(pair)
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: pairIdx), element: vm.tempRoot(at: kIdx))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: pairIdx), element: vm.tempRoot(at: valIdx))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: vm.tempRoot(at: pairIdx))
                }
                vm.popTempRoots(to: kIdx)
            }
            return vm.tempRoot(at: outIdx)
        })
        try setProperty(objCtor, atomId: internAtom("getOwnPropertyNames"), value: try registerNativeFunction { vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            return try vm.ownPropertyNamesArray(arg, onlyEnumerable: false)
        })
        try setProperty(objCtor, atomId: internAtom("create"), value: try registerNativeFunction { vm, _, args in
            let protoArg = args.isEmpty ? .undefined : args[0]
            let protoPtr: HeapPtr32
            if protoArg.isNull {
                protoPtr = .null
            } else if protoArg.isObject, let p = protoArg.asPtr {
                protoPtr = p
            } else {
                throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
            }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: protoPtr)
            return .object(objPtr)
        })
        try setProperty(objCtor, atomId: internAtom("getPrototypeOf"), value: try registerNativeFunction { vm, _, args in
            guard let arg = args.first, !arg.isUndefined && !arg.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            return vm.getPrototypeOfValue(arg)
        })
        try setProperty(objCtor, atomId: internAtom("setPrototypeOf"), value: try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: Object.setPrototypeOf requires 2 arguments")
            }
            vm.setProto(args[0], args[1])
            return args[0]
        })
        try setProperty(objCtor, atomId: internAtom("defineProperty"), value: try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else {
                throw VMError.jsException("TypeError: Object.defineProperty requires 3 arguments")
            }
            let target = args[0]
            guard target.isObject || target.isClosure else {
                throw VMError.jsException("TypeError: Object.defineProperty called on non-object")
            }
            let mark = vm.pushTempRoot(target)
            let descIdx = vm.pushTempRoot(args[2])
            let keyStr = try vm.toJSString(args[1])
            defer { vm.popTempRoots(to: mark) }
            let desc = vm.tempRoot(at: descIdx)
            let getter = vm.getProperty(desc, atomId: vm.internAtom("get"))
            let setter = vm.getProperty(desc, atomId: vm.internAtom("set"))
            if !getter.isUndefined || !setter.isUndefined {
                if let ptr = vm.tempRoot(at: mark).asPtr {
                    let gRoot = getter.isUndefined ? nil : vm.pinRoot(getter)
                    let sRoot = setter.isUndefined ? nil : vm.pinRoot(setter)
                    try vm.defineAccessor(
                        on: ptr,
                        name: keyStr,
                        getter: gRoot.map { r in { vm2, tv, _ in try vm2.call(vm2.getRoot(r), thisVal: tv, args: []) } },
                        setter: sRoot.map { r in { vm2, tv, a in try vm2.call(vm2.getRoot(r), thisVal: tv, args: Array(a)) } }
                    )
                }
                return vm.tempRoot(at: mark)
            }
            if vm.hasOwnProperty(desc, key: "value") {
                let val = vm.getProperty(desc, atomId: vm.internAtom("value"))
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr), value: val)
            } else if !vm.hasOwnProperty(vm.tempRoot(at: mark), key: keyStr) {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr), value: .undefined)
            }
            return vm.tempRoot(at: mark)
        })
        try setProperty(objCtor, atomId: internAtom("getOwnPropertyDescriptor"), value: try registerNativeFunction { vm, _, args in
            guard let obj = args.first, !obj.isUndefined && !obj.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(obj)
            let keyStr = args.count > 1 ? try vm.toJSString(args[1]) : "undefined"
            defer { vm.popTempRoots(to: mark) }
            guard vm.hasOwnProperty(vm.tempRoot(at: mark), key: keyStr) else { return .undefined }
            let val = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(keyStr))
            let valIdx = vm.pushTempRoot(val)
            let descPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let descIdx = vm.pushTempRoot(.object(descPtr))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("value"), value: vm.tempRoot(at: valIdx))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("writable"), value: .bool(true))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("enumerable"), value: .bool(true))
            try vm.setProperty(vm.tempRoot(at: descIdx), atomId: vm.internAtom("configurable"), value: .bool(true))
            return vm.tempRoot(at: descIdx)
        })
        try setProperty(objCtor, atomId: internAtom("is"), value: try registerNativeFunction { vm, _, args in
            let a = args.count > 0 ? args[0] : .undefined
            let b = args.count > 1 ? args[1] : .undefined
            return .bool(vm.sameValue(a, b))
        })
        try setProperty(objCtor, atomId: internAtom("assign"), value: try registerNativeFunction { vm, _, args in
            guard let target = args.first, !target.isUndefined && !target.isNull else {
                throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
            }
            let mark = vm.pushTempRoot(target)
            var srcRoots: [Int] = []
            if args.count > 1 {
                for i in 1..<args.count { srcRoots.append(vm.pushTempRoot(args[i])) }
            }
            defer { vm.popTempRoots(to: mark) }
            for sr in srcRoots {
                let src = vm.tempRoot(at: sr)
                if src.isUndefined || src.isNull { continue }
                let keysArr = try vm.ownPropertyNamesArray(src, onlyEnumerable: true)
                let keysIdx = vm.pushTempRoot(keysArr)
                let len = vm.getArrayLikeLength(keysArr)
                for i in 0..<len {
                    let k = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                    if let ks = vm.readString(k) {
                        let atom = vm.internAtom(ks)
                        let v = try vm.getPropertyThrowing(vm.tempRoot(at: sr), atomId: atom)
                        try vm.setProperty(vm.tempRoot(at: mark), atomId: atom, value: v)
                    }
                }
                vm.popTempRoots(to: keysIdx)
            }
            return vm.tempRoot(at: mark)
        })
        try setGlobal("Object", objCtor)

        // 11. Reflect (minimal Reflect.construct for isConstructor.js & ES6)
        let reflectPtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let reflectObj = JSValue.object(reflectPtr)
        try setProperty(reflectObj, atomId: internAtom("construct"), value: try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else {
                throw VMError.jsException("TypeError: Reflect.construct requires target and argumentsList")
            }
            let target = args[0]
            let argList = args[1]
            let newTarget = args.count > 2 ? args[2] : target
            guard vm.isConstructorValue(target) && vm.isConstructorValue(newTarget) else {
                throw VMError.jsException("TypeError: Target is not a constructor")
            }
            let len = vm.getArrayLikeLength(argList)
            var argVals: [JSValue] = []
            argVals.reserveCapacity(len)
            for i in 0..<len {
                argVals.append(vm.getIndexedElement(argList, index: i))
            }
            return try argVals.withUnsafeBufferPointer { buf in
                try vm.constructValue(target, args: buf)
            }
        })
        try setGlobal("Reflect", reflectObj)

        // 12. Internal compiler runtime helpers (__ch_delete, __ch_in, __ch_for_in_keys)
        try setGlobal("__ch_delete", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .bool(true) }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            let key = try vm.toJSString(args[1])
            return .bool(vm.deleteProperty(vm.tempRoot(at: mark), atomId: vm.internAtom(key)))
        })
        try setGlobal("__ch_in", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .bool(false) }
            let obj = args[1]
            guard obj.isObject || obj.isClosure else {
                throw VMError.jsException("TypeError: Cannot use 'in' operator to search for key in non-object")
            }
            let mark = vm.pushTempRoot(obj)
            defer { vm.popTempRoots(to: mark) }
            let key = try vm.toJSString(args[0])
            return .bool(vm.hasPropertyIn(vm.tempRoot(at: mark), key: key))
        })
        try setGlobal("__ch_for_in_keys", try registerNativeFunction { vm, _, args in
            guard let target = args.first, !target.isUndefined && !target.isNull else {
                return try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            }
            let mark = vm.pushTempRoot(target)
            let curIdx = mark
            let outArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            var seen: Set<String> = []
            var steps = 0
            while steps < 64 {
                let cur = vm.tempRoot(at: curIdx)
                if cur.isNull || cur.isUndefined { break }
                // Stop at root built-in prototypes (their methods are non-enumerable in ES spec)
                if cur == .object(vm.objectProto) || cur == .object(vm.arrayProto) ||
                   cur == .object(vm.stringProto) || cur == .object(vm.functionProto) ||
                   cur == .object(vm.numberProto) || cur == .object(vm.booleanProto) ||
                   cur == .object(vm.errorProto) {
                    break
                }
                let keysArr = try vm.ownPropertyNamesArray(cur, onlyEnumerable: true)
                let keysIdx = vm.pushTempRoot(keysArr)
                let len = vm.getArrayLikeLength(keysArr)
                for i in 0..<len {
                    let k = vm.getIndexedElement(vm.tempRoot(at: keysIdx), index: i)
                    if let ks = vm.readString(k), !seen.contains(ks) {
                        seen.insert(ks)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: k)
                    }
                }
                vm.popTempRoots(to: keysIdx)
                let nextProto = vm.getPrototypeOfValue(vm.tempRoot(at: curIdx))
                vm.tempRoots[curIdx] = nextProto
                steps += 1
            }
            return vm.tempRoot(at: outIdx)
        })

        // 13. JSON (native C11 JSON.parse & JSON.stringify)
        try installJSONBuiltin()
    }

    // MARK: - Comparison & Introspection Helpers

    func strictEqual(_ a: JSValue, _ b: JSValue) -> Bool {
        if a.isString && b.isString { return stringsEqual(a, b) }
        if let na = a.asNumber, let nb = b.asNumber { return na == nb }
        return a == b
    }

    func sameValueZero(_ a: JSValue, _ b: JSValue) -> Bool {
        if let na = a.asNumber, let nb = b.asNumber {
            if na.isNaN && nb.isNaN { return true }
            return na == nb
        }
        return strictEqual(a, b)
    }

    func sameValue(_ a: JSValue, _ b: JSValue) -> Bool {
        if let na = a.asNumber, let nb = b.asNumber {
            if na.isNaN && nb.isNaN { return true }
            if na == 0.0 && nb == 0.0 { return na.sign == nb.sign }
            return na == nb
        }
        return strictEqual(a, b)
    }

    func hasOwnProperty(_ obj: JSValue, key: String) -> Bool {
        if obj.isString {
            if key == "length" { return true }
            if let idx = Int(key), idx >= 0, let ptr = obj.asPtr, !ptr.isNull {
                let len = Int(ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw))
                return idx < len
            }
            return false
        }
        if obj.isClosure, let ptr = obj.asPtr, !ptr.isNull {
            if key == "prototype" || key == "name" || key == "length" { return true }
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if cl.pad != 0 {
                return hasOwnProperty(.object(HeapPtr32(unchecked: cl.pad)), key: key)
            }
            return false
        }
        guard obj.isObject, let ptr = obj.asPtr, !ptr.isNull else { return false }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            return shapes.lookupSlot(shapeId: hdr.extra, atomId: internAtom(key)) != nil
        case CH_CELL_ARRAY:
            if key == "length" { return true }
            if let idx = Int(key), idx >= 0 && idx < Int(hdr.extra) { return true }
            return false
        case CH_CELL_NATIVE_FN:
            if key == "prototype" { return raw.load(as: ChNativeFnCell.self).proto != 0 }
            let nf = raw.load(as: ChNativeFnCell.self)
            if nf.hostId != 0 {
                return hasOwnProperty(.object(HeapPtr32(unchecked: nf.hostId)), key: key)
            }
            return false
        case CH_CELL_HOST_OBJECT:
            let ho = raw.load(as: ChHostObjectCell.self)
            if ho.expando != 0 {
                return hasOwnProperty(.object(HeapPtr32(unchecked: ho.expando)), key: key)
            }
            return false
        default:
            return false
        }
    }

    func getPrototypeOfValue(_ val: JSValue) -> JSValue {
        if val.isString { return .object(stringProto) }
        if val.isNumber { return .object(numberProto) }
        if val.isBool { return .object(booleanProto) }
        if val.isClosure { return .object(functionProto) }
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return .null }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            let p = raw.load(as: ChObjectCell.self).proto
            return p != 0 ? .object(HeapPtr32(unchecked: p)) : .null
        case CH_CELL_ARRAY:
            let p = raw.load(as: ChArrayCell.self).proto
            return p != 0 ? .object(HeapPtr32(unchecked: p)) : .null
        case CH_CELL_NATIVE_FN:
            return .object(functionProto)
        case CH_CELL_HOST_OBJECT:
            let p = raw.load(as: ChHostObjectCell.self).proto
            return p != 0 ? .object(HeapPtr32(unchecked: p)) : .null
        case CH_CELL_TYPED_ARRAY:
            return .object(typedArrayProto)
        default:
            return .null
        }
    }

    func ownPropertyNamesArray(_ obj: JSValue, onlyEnumerable: Bool) throws -> JSValue {
        if obj.isString, let ptr = obj.asPtr, !ptr.isNull {
            let len = Int(ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw))
            let arr = try allocArray(capacity: len + (onlyEnumerable ? 0 : 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: mark) }
            for i in 0..<len {
                let s = try allocString(String(i))
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            if !onlyEnumerable {
                let s = try allocString("length")
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            return tempRoot(at: mark)
        }
        if obj.isClosure, let ptr = obj.asPtr, !ptr.isNull {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            let entries: [(atomId: UInt32, slot: UInt16)] = cl.pad != 0
                ? shapes.orderedEntries(of: heap.rawPtr(HeapPtr32(unchecked: cl.pad)).load(as: ChCellHeader.self).extra)
                : []
            let arr = try allocArray(capacity: entries.count + (onlyEnumerable ? 0 : 3), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: mark) }
            for (atomId, _) in entries {
                let s = try allocString(atomName(atomId))
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            if !onlyEnumerable {
                for n in ["length", "name", "prototype"] {
                    let s = try allocString(n)
                    try arrayPush(arrayVal: tempRoot(at: mark), element: s)
                }
            }
            return tempRoot(at: mark)
        }
        guard obj.isObject, let ptr = obj.asPtr, !ptr.isNull else {
            return try allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            let entries = shapes.orderedEntries(of: hdr.extra)
            let arr = try allocArray(capacity: entries.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: mark) }
            for (atomId, _) in entries {
                let s = try allocString(atomName(atomId))
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            return tempRoot(at: mark)
        case CH_CELL_ARRAY:
            let len = Int(hdr.extra)
            let arr = try allocArray(capacity: len + (onlyEnumerable ? 0 : 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: mark) }
            for i in 0..<len {
                let s = try allocString(String(i))
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            if !onlyEnumerable {
                let s = try allocString("length")
                try arrayPush(arrayVal: tempRoot(at: mark), element: s)
            }
            return tempRoot(at: mark)
        case CH_CELL_NATIVE_FN:
            let nf = raw.load(as: ChNativeFnCell.self)
            let arr = try allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = pushTempRoot(arr)
            defer { popTempRoots(to: mark) }
            if nf.hostId != 0 {
                let pHdr = heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).load(as: ChCellHeader.self)
                let entries = shapes.orderedEntries(of: pHdr.extra)
                for (atomId, _) in entries {
                    let s = try allocString(atomName(atomId))
                    try arrayPush(arrayVal: tempRoot(at: mark), element: s)
                }
            }
            return tempRoot(at: mark)
        default:
            return try allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        }
    }
}

private func clampIndex(_ d: Double, limit: Int) -> Int {
    if d.isNaN || d <= 0.0 { return 0 }
    if !d.isFinite || d >= Double(limit) { return limit }
    return Int(trunc(d))
}

private func safeBoundedInt(_ d: Double, min minVal: Int, max maxVal: Int) -> Int {
    if d.isNaN { return 0 }
    if !d.isFinite { return d < 0 ? minVal : maxVal }
    let t = trunc(d)
    if t <= Double(minVal) { return minVal }
    if t >= Double(maxVal) { return maxVal }
    return Int(t)
}

private func resolveRelativeIndex(_ d: Double, length: Int) -> Int {
    if d.isNaN { return 0 }
    if !d.isFinite { return d < 0 ? 0 : length }
    let t = trunc(d)
    if t < 0 {
        let shifted = Double(length) + t
        return shifted <= 0 ? 0 : Int(shifted)
    }
    return t >= Double(length) ? length : Int(t)
}

private func jsParseInt(_ input: String, radixArg: Double) -> Double {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .nan }
    let chars = Array(trimmed)
    var idx = 0
    var sign = 1.0
    if chars[idx] == "-" { sign = -1.0; idx += 1 }
    else if chars[idx] == "+" { idx += 1 }

    var radix = Int(ch_f64_to_i32(radixArg))
    var stripPrefix = true
    if radix != 0 {
        if radix < 2 || radix > 36 { return .nan }
        if radix != 16 { stripPrefix = false }
    } else {
        radix = 10
    }
    if stripPrefix && idx + 1 < chars.count && chars[idx] == "0" && (chars[idx + 1] == "x" || chars[idx + 1] == "X") {
        radix = 16
        idx += 2
    }
    var result = 0.0
    var sawDigit = false
    while idx < chars.count {
        let ch = chars[idx]
        let digit: Int
        if ch >= "0" && ch <= "9" { digit = Int(ch.asciiValue! - Character("0").asciiValue!) }
        else if ch >= "a" && ch <= "z" { digit = Int(ch.asciiValue! - Character("a").asciiValue!) + 10 }
        else if ch >= "A" && ch <= "Z" { digit = Int(ch.asciiValue! - Character("A").asciiValue!) + 10 }
        else { break }
        if digit >= radix { break }
        sawDigit = true
        result = result * Double(radix) + Double(digit)
        idx += 1
    }
    return sawDigit ? sign * result : .nan
}

private func jsParseFloat(_ input: String) -> Double {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .nan }
    if trimmed.hasPrefix("Infinity") || trimmed.hasPrefix("+Infinity") { return .infinity }
    if trimmed.hasPrefix("-Infinity") { return -.infinity }
    let bytes = Array(trimmed.utf8)
    var i = 0
    if i < bytes.count && (bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-")) { i += 1 }
    var sawDigit = false
    while i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") {
        sawDigit = true; i += 1
    }
    if i < bytes.count && bytes[i] == UInt8(ascii: ".") {
        i += 1
        while i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") {
            sawDigit = true; i += 1
        }
    }
    guard sawDigit else { return .nan }
    let beforeExp = i
    if i < bytes.count && (bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E")) {
        i += 1
        if i < bytes.count && (bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-")) { i += 1 }
        var sawExpDigit = false
        while i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") {
            sawExpDigit = true; i += 1
        }
        if !sawExpDigit { i = beforeExp }
    }
    let slice = String(decoding: bytes[0..<i], as: UTF8.self)
    return Double(slice) ?? .nan
}
